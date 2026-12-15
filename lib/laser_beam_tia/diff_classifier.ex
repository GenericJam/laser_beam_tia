defmodule LaserBeamTia.DiffClassifier do
  @moduledoc """
  AST-based diff classifier that turns changed git files into concrete runtime & compile-time
  breakers: modules, config keys (`app:key`), Postgres tables, repo files, and direct test files.

  Uses `LaserBeamTia.GitBlobs.batch_read/2` to read all before/after file versions in a single
  `git cat-file --batch` subprocess, parses Elixir ASTs for `config/*.exs` (with variable binding
  propagation and `import_config` fallback) and `priv/*/migrations/*.exs`, and avoids blind
  full-suite fallbacks wherever a narrower breaker can be proven.
  """

  alias LaserBeamTia.{FunctionDiff, GitBlobs, Recorder}

  @type classification :: %{
          full_fallback_reason: String.t() | nil,
          modules: [String.t()],
          functions: [String.t()],
          config_keys: [String.t()],
          db_tables: [String.t()],
          files: [String.t()],
          test_files: [String.t()],
          changed_files: [String.t()]
        }

  @doc """
  Classifies `changed_files` relative to `cwd`, reading before/after file contents in one batch
  from `base_ref` and `head_ref` (or the working tree when `head_ref` is `nil`).

  Options:
  - `:cwd` — git repo root directory (defaults to `File.cwd!()`).
  - `:base_ref` — base git ref for reading before-state file contents.
  - `:head_ref` — head git ref for reading after-state file contents (`nil` reads working tree).
  - `:subdir` — optional monorepo subdirectory (e.g. `"apps/engine"`). Files inside `subdir` have
    the `subdir/` prefix stripped so breakers match manifests recorded from inside `subdir`, while
    git blobs and working-tree files are still read using full repo-relative paths. Files outside
    `subdir` are ignored unless they match `:fallback_paths`.
  - `:fallback_paths` — extra repo-relative exact file paths or directory prefixes (ending with `"/"`)
    that trigger a full-suite fallback when changed.
  """
  @spec classify([String.t()], keyword()) :: classification()
  def classify(changed_files, opts \\ []) when is_list(changed_files) do
    cwd = Keyword.get(opts, :cwd, File.cwd!())
    base_ref = Keyword.get(opts, :base_ref)
    head_ref = Keyword.get(opts, :head_ref)
    subdir = normalize_subdir(Keyword.get(opts, :subdir))
    extra_fallbacks = Keyword.get(opts, :fallback_paths, [])

    scoped_pairs = scope_files_to_subdir(changed_files, subdir, extra_fallbacks)
    blobs = prefetch_blobs(scoped_pairs, base_ref, head_ref, cwd, extra_fallbacks)

    initial = %{
      full_fallback_reason: nil,
      modules: MapSet.new(),
      functions: MapSet.new(),
      config_keys: MapSet.new(),
      db_tables: MapSet.new(),
      files: MapSet.new(),
      test_files: MapSet.new(),
      changed_files: scoped_pairs |> Enum.map(&elem(&1, 1)) |> Enum.sort()
    }

    state =
      Enum.reduce(scoped_pairs, initial, fn {repo_path, local_path}, acc ->
        classify_file(repo_path, local_path, acc, blobs, cwd, base_ref, head_ref, extra_fallbacks)
      end)

    %{
      full_fallback_reason: state.full_fallback_reason,
      modules: state.modules |> Enum.sort(),
      functions: state.functions |> Enum.sort(),
      config_keys: state.config_keys |> Enum.sort(),
      db_tables: state.db_tables |> Enum.sort(),
      files: state.files |> Enum.sort(),
      test_files: state.test_files |> Enum.sort(),
      changed_files: state.changed_files
    }
  end

  @doc """
  Extracts `defmodule`, `defprotocol`, and `defimpl` names declared in Elixir source text via AST
  (with regex fallback). Safely handles nested modules and dynamic alias segments like
  `__MODULE__`.
  """
  @spec extract_modules(String.t()) :: [String.t()]
  def extract_modules(source) when is_binary(source) do
    case Code.string_to_quoted(source) do
      {:ok, ast} ->
        {_, {_, mods}} =
          Macro.prewalk(ast, {[], []}, fn
            {def_kind, _, [{:__aliases__, _, parts}, [do: body]]}, {prefix, acc}
            when def_kind in [:defmodule, :defprotocol] ->
              case alias_parts(parts, prefix) do
                {:ok, full} ->
                  mod_name = Enum.join(full, ".")
                  {_, {_, nested}} = collect_nested_modules(body, full)
                  {:ok, {prefix, [mod_name | nested ++ acc]}}

                :skip ->
                  {body, {prefix, acc}}
              end

            {:defimpl, _, [{:__aliases__, _, proto_parts}, opts | rest]}, {prefix, acc}
            when is_list(opts) ->
              impl_mods = extract_defimpl_modules(proto_parts, opts, prefix)
              body = Keyword.get(opts, :do) || extract_do_block(rest)
              {body, {prefix, impl_mods ++ acc}}

            node, acc ->
              {node, acc}
          end)

        mods |> Enum.uniq() |> Enum.sort()

      {:error, _} ->
        ~r/^\s*(?:defmodule|defprotocol)\s+([A-Z][A-Za-z0-9_.]+)/m
        |> Regex.scan(source)
        |> Enum.map(fn [_, name] -> name end)
        |> Enum.uniq()
        |> Enum.sort()
    end
  end

  def extract_modules(_), do: []

  defp alias_parts(parts, prefix) do
    resolved =
      Enum.reduce_while(parts, prefix, fn
        part, acc when is_atom(part) -> {:cont, acc ++ [Atom.to_string(part)]}
        {:__MODULE__, _, _}, acc when acc != [] -> {:cont, acc}
        _other, _acc -> {:halt, :skip}
      end)

    case resolved do
      :skip -> :skip
      [] -> :skip
      full -> {:ok, full}
    end
  end

  defp extract_defimpl_modules(proto_parts, opts, prefix) do
    with {:ok, proto_full} <- alias_parts(proto_parts, []),
         for_opt when not is_nil(for_opt) <- Keyword.get(opts, :for) do
      proto = Enum.join(proto_full, ".")

      for_opt
      |> List.wrap()
      |> Enum.flat_map(fn
        {:__aliases__, _, target_parts} ->
          case alias_parts(target_parts, prefix) do
            {:ok, target_full} -> ["#{proto}.#{Enum.join(target_full, ".")}"]
            :skip -> []
          end

        _ ->
          []
      end)
    else
      _ -> []
    end
  end

  defp extract_do_block([[do: body]]), do: body
  defp extract_do_block(_), do: :ok

  @doc """
  Extracts a map of `"app:key" => canonical_ast_string` from a `config/*.exs` file so two versions
  of a config file can be diffed to the exact changed `{app, key}` breakers.

  Returns `{:ok, %{key => value_fingerprint}}` or `{:fallback, reason}` if the file is unparseable.
  Use `extract_config_snapshot/1` to also inspect `import_config` calls and epochs.
  """
  @spec extract_config_entries(String.t()) ::
          {:ok, %{String.t() => String.t()}} | {:fallback, String.t()}
  def extract_config_entries(source) when is_binary(source) do
    case extract_config_snapshot(source) do
      {:ok, %{entries: entries}} -> {:ok, entries}
      {:fallback, reason} -> {:fallback, reason}
    end
  end

  def extract_config_entries(_), do: {:ok, %{}}

  @doc """
  Extracts both config key fingerprints (tagged with their `import_config` epoch so moving a key
  across an `import_config` boundary is detected) and the ordered list of `import_config` call
  fingerprints. Only changes to `import_config` calls themselves force a full-suite fallback —
  an untouched `import_config "\#{config_env()}.exs"` at the bottom of `config/config.exs` does not.
  """
  @spec extract_config_snapshot(String.t()) ::
          {:ok, %{entries: %{String.t() => String.t()}, imports: [String.t()]}}
          | {:fallback, String.t()}
  def extract_config_snapshot(source) when is_binary(source) do
    case Code.string_to_quoted(source) do
      {:ok, ast} ->
        {:ok, collect_config_snapshot(ast)}

      {:error, _} ->
        {:fallback, "unparseable config file"}
    end
  end

  def extract_config_snapshot(_), do: {:ok, %{entries: %{}, imports: []}}

  @doc """
  Extracts SQL table names touched by an Ecto migration file (`create/alter/drop/rename table`,
  `index`, `unique_index`, `constraint`, and raw `execute "..."` SQL).
  """
  @spec extract_migration_tables(String.t()) :: [String.t()]
  def extract_migration_tables(source) when is_binary(source) do
    case Code.string_to_quoted(source) do
      {:ok, ast} ->
        {_, tables} =
          Macro.prewalk(ast, MapSet.new(), fn
            {:table, _, [name | _]} = node, acc when is_atom(name) or is_binary(name) ->
              {node, MapSet.put(acc, name |> to_string() |> String.downcase())}

            {fn_name, _, [name | _]} = node, acc
            when fn_name in [:index, :unique_index, :constraint] and
                   (is_atom(name) or is_binary(name)) ->
              {node, MapSet.put(acc, name |> to_string() |> String.downcase())}

            {:execute, _, [sql | _]} = node, acc when is_binary(sql) ->
              acc = Enum.reduce(Recorder.extract_tables(sql), acc, &MapSet.put(&2, &1))
              {node, acc}

            node, acc ->
              {node, acc}
          end)

        tables |> Enum.sort()

      {:error, _} ->
        Recorder.extract_tables(source)
    end
  end

  def extract_migration_tables(_), do: []

  # --- subdir scoping & batch blob prefetch -----------------------------------

  defp normalize_subdir(nil), do: nil
  defp normalize_subdir(""), do: nil
  defp normalize_subdir("."), do: nil
  defp normalize_subdir(dir), do: dir |> String.trim_leading("./") |> String.trim_trailing("/")

  defp scope_files_to_subdir(changed_files, nil, _extra_fallbacks) do
    Enum.map(changed_files, &{&1, &1})
  end

  defp scope_files_to_subdir(changed_files, subdir, extra_fallbacks) do
    prefix = subdir <> "/"

    Enum.flat_map(changed_files, fn repo_path ->
      cond do
        String.starts_with?(repo_path, prefix) ->
          [{repo_path, String.replace_prefix(repo_path, prefix, "")}]

        Enum.any?(extra_fallbacks, &matches_fallback_path?(repo_path, &1)) ->
          [{repo_path, repo_path}]

        true ->
          []
      end
    end)
  end

  defp prefetch_blobs(scoped_pairs, base_ref, head_ref, cwd, extra_fallbacks) do
    needs_content =
      Enum.filter(scoped_pairs, fn {repo_path, local_path} ->
        needs_ast_read?(repo_path, local_path, extra_fallbacks)
      end)

    specs =
      Enum.flat_map(needs_content, fn {repo_path, _local_path} ->
        base_spec = if is_binary(base_ref), do: [{base_ref, repo_path}], else: []
        head_spec = if is_binary(head_ref), do: [{head_ref, repo_path}], else: []
        base_spec ++ head_spec
      end)

    GitBlobs.batch_read(specs, cwd)
  end

  defp needs_ast_read?(repo_path, local_path, extra_fallbacks) do
    is_nil(fallback_reason_for(repo_path, local_path, extra_fallbacks)) and
      (elixir_source_file?(local_path) or config_file?(local_path) or migration_file?(local_path))
  end

  # --- per-file routing -------------------------------------------------------

  defp classify_file(repo_path, local_path, acc, blobs, cwd, base_ref, head_ref, extra_fallbacks) do
    acc = %{acc | files: MapSet.put(acc.files, local_path)}

    case fallback_reason_for(repo_path, local_path, extra_fallbacks) do
      nil -> dispatch_file(repo_path, local_path, acc, blobs, cwd, base_ref, head_ref)
      reason -> set_fallback(acc, reason)
    end
  end

  defp fallback_reason_for(repo_path, local_path, extra_fallbacks) do
    cond do
      local_path in ["mix.exs", "mix.lock", "test/test_helper.exs"] or
          umbrella_root_file?(local_path) ->
        "repo-wide file changed: #{local_path}"

      String.starts_with?(repo_path, ".github/workflows/") or
          String.starts_with?(repo_path, "scripts/ci/") ->
        "CI wiring changed: #{repo_path}"

      Enum.any?(
        extra_fallbacks,
        &(matches_fallback_path?(repo_path, &1) or matches_fallback_path?(local_path, &1))
      ) ->
        "configured fallback path changed: #{repo_path}"

      true ->
        nil
    end
  end

  defp umbrella_root_file?(file) do
    case String.split(file, "/") do
      ["apps", _app, "mix.exs"] -> true
      ["apps", _app, "test", "test_helper.exs"] -> true
      _ -> false
    end
  end

  defp matches_fallback_path?(file, pattern) when is_binary(pattern) do
    if String.ends_with?(pattern, "/") do
      String.starts_with?(file, pattern)
    else
      file == pattern
    end
  end

  defp dispatch_file(repo_path, local_path, acc, blobs, cwd, base_ref, head_ref) do
    cond do
      test_file?(local_path) ->
        %{acc | test_files: MapSet.put(acc.test_files, local_path)}

      elixir_source_file?(local_path) ->
        add_file_modules(repo_path, local_path, acc, blobs, cwd, base_ref, head_ref)

      config_file?(local_path) ->
        classify_config_file(repo_path, local_path, acc, blobs, cwd, base_ref, head_ref)

      migration_file?(local_path) ->
        classify_migration_file(repo_path, local_path, acc, blobs, cwd, base_ref, head_ref)

      true ->
        # Data files, .heex templates, priv/, docs, plugin scripts, fixtures: matched via `files_read`.
        acc
    end
  end

  defp test_file?(file) do
    String.ends_with?(file, "_test.exs") and
      (String.starts_with?(file, "test/") or
         match?(["apps", _, "test" | _], String.split(file, "/")))
  end

  defp elixir_source_file?(file) do
    String.ends_with?(file, ".ex") and
      (String.starts_with?(file, "lib/") or String.starts_with?(file, "packages/") or
         String.starts_with?(file, "test/support/") or umbrella_elixir_source?(file))
  end

  defp umbrella_elixir_source?(file) do
    case String.split(file, "/") do
      ["apps", _app, "lib" | _] -> true
      ["apps", _app, "test", "support" | _] -> true
      _ -> false
    end
  end

  defp config_file?(file),
    do: String.starts_with?(file, "config/") and String.ends_with?(file, ".exs")

  defp migration_file?(file),
    do: String.contains?(file, "/migrations/") and String.ends_with?(file, ".exs")

  defp add_file_modules(repo_path, local_path, acc, blobs, cwd, base_ref, head_ref) do
    before_src = read_at(repo_path, base_ref, blobs, cwd)
    after_src = read_at(repo_path, head_ref, blobs, cwd)

    diff =
      if is_binary(base_ref) do
        FunctionDiff.diff_sources(before_src, after_src)
      else
        :module_fallback
      end

    case diff do
      {:ok, %{modules: mods, functions: funs}} ->
        %{
          acc
          | modules: Enum.reduce(mods, acc.modules, &MapSet.put(&2, &1)),
            functions: Enum.reduce(funs, acc.functions, &MapSet.put(&2, &1))
        }

      :module_fallback ->
        mods = Enum.uniq(extract_modules(before_src) ++ extract_modules(after_src))

        if mods == [] do
          set_fallback(acc, "could not extract module name from #{local_path}")
        else
          %{acc | modules: Enum.reduce(mods, acc.modules, &MapSet.put(&2, &1))}
        end
    end
  end

  defp classify_config_file(repo_path, local_path, acc, blobs, cwd, base_ref, head_ref) do
    before_src = read_at(repo_path, base_ref, blobs, cwd)
    after_src = read_at(repo_path, head_ref, blobs, cwd)

    with {:ok, before_snap} <- extract_config_snapshot(before_src),
         {:ok, after_snap} <- extract_config_snapshot(after_src) do
      diff_config_snapshots(before_snap, after_snap, before_src, after_src, local_path, acc)
    else
      {:fallback, reason} -> set_fallback(acc, "#{reason}: #{local_path}")
    end
  end

  defp diff_config_snapshots(before_snap, after_snap, before_src, after_src, local_path, acc) do
    if before_snap.imports != after_snap.imports do
      set_fallback(acc, "import_config changed: #{local_path}")
    else
      before_map = before_snap.entries
      after_map = after_snap.entries
      all_keys = MapSet.union(MapSet.new(Map.keys(before_map)), MapSet.new(Map.keys(after_map)))

      changed_keys =
        Enum.filter(all_keys, fn k -> Map.get(before_map, k) != Map.get(after_map, k) end)

      if changed_keys == [] and before_src != after_src do
        set_fallback(acc, "non-key top-level logic changed in #{local_path}")
      else
        %{acc | config_keys: Enum.reduce(changed_keys, acc.config_keys, &MapSet.put(&2, &1))}
      end
    end
  end

  defp classify_migration_file(repo_path, local_path, acc, blobs, cwd, base_ref, head_ref) do
    before_src = read_at(repo_path, base_ref, blobs, cwd)
    after_src = read_at(repo_path, head_ref, blobs, cwd)

    tables =
      Enum.uniq(extract_migration_tables(before_src) ++ extract_migration_tables(after_src))

    if tables == [] do
      set_fallback(acc, "migration has no identifiable table name: #{local_path}")
    else
      %{acc | db_tables: Enum.reduce(tables, acc.db_tables, &MapSet.put(&2, &1))}
    end
  end

  defp set_fallback(%{full_fallback_reason: nil} = acc, reason),
    do: %{acc | full_fallback_reason: reason}

  defp set_fallback(acc, _reason), do: acc

  defp collect_nested_modules(body, prefix) do
    Macro.prewalk(body, {prefix, []}, fn
      {def_kind, _, [{:__aliases__, _, parts}, [do: inner]]}, {cur_prefix, acc}
      when def_kind in [:defmodule, :defprotocol] ->
        case alias_parts(parts, cur_prefix) do
          {:ok, full} ->
            mod_name = Enum.join(full, ".")
            {_, {_, nested}} = collect_nested_modules(inner, full)
            {:ok, {cur_prefix, [mod_name | nested ++ acc]}}

          :skip ->
            {inner, {cur_prefix, acc}}
        end

      node, acc ->
        {node, acc}
    end)
  end

  defp collect_config_snapshot(ast) do
    bindings = collect_bindings(ast)

    {_, {entries, imports, _epoch}} =
      Macro.prewalk(ast, {%{}, [], 0}, fn
        {:import_config, _, _} = node, {acc, imps, epoch} ->
          {node, {acc, [Macro.to_string(node) | imps], epoch + 1}}

        {:config, _, [app, key, value]} = node, {acc, imps, epoch} when is_atom(app) ->
          k = "#{app}:#{format_config_key(key)}"
          fp = "e#{epoch}:" <> fingerprint_with_bindings(value, bindings)
          {node, {append_entry(acc, k, fp), imps, epoch}}

        {:config, _, [app, kw]} = node, {acc, imps, epoch}
        when is_atom(app) and is_list(kw) ->
          {node, {collect_kw_entries(app, kw, bindings, epoch, acc), imps, epoch}}

        node, state ->
          {node, state}
      end)

    %{entries: entries, imports: Enum.reverse(imports)}
  end

  defp collect_kw_entries(app, kw, bindings, epoch, acc) do
    if Keyword.keyword?(kw) do
      Enum.reduce(kw, acc, fn {k, v}, inner ->
        append_entry(
          inner,
          "#{app}:#{format_config_key(k)}",
          "e#{epoch}:" <> fingerprint_with_bindings(v, bindings)
        )
      end)
    else
      acc
    end
  end

  defp collect_bindings(ast) do
    {_, bindings} =
      Macro.prewalk(ast, %{}, fn
        {:=, _, [{var, _, ctx}, rhs]} = node, acc when is_atom(var) and is_atom(ctx) ->
          entry = %{str: Macro.to_string(rhs), refs: referenced_vars(rhs)}

          updated =
            Map.update(acc, var, entry, fn existing ->
              %{
                str: existing.str <> "\n" <> entry.str,
                refs: MapSet.union(existing.refs, entry.refs)
              }
            end)

          {node, updated}

        node, acc ->
          {node, acc}
      end)

    bindings
  end

  defp fingerprint_with_bindings(value_ast, bindings) when map_size(bindings) == 0,
    do: Macro.to_string(value_ast)

  defp fingerprint_with_bindings(value_ast, bindings) do
    seeds =
      value_ast
      |> referenced_vars()
      |> Enum.filter(&Map.has_key?(bindings, &1))

    all_vars = expand_binding_vars(seeds, bindings, MapSet.new(seeds))

    bound_ctx =
      all_vars
      |> Enum.sort()
      |> Enum.map_join("\n", fn var -> "#{var}=#{Map.fetch!(bindings, var).str}" end)

    Macro.to_string(value_ast) <> "\n" <> bound_ctx
  end

  defp referenced_vars(ast) do
    {_, vars} =
      Macro.prewalk(ast, MapSet.new(), fn
        {var, _, ctx} = node, acc when is_atom(var) and is_atom(ctx) ->
          {node, MapSet.put(acc, var)}

        node, acc ->
          {node, acc}
      end)

    vars
  end

  defp expand_binding_vars([], _bindings, visited), do: visited

  defp expand_binding_vars([var | rest], bindings, visited) do
    refs = Map.fetch!(bindings, var).refs

    {next_queue, next_visited} =
      Enum.reduce(refs, {rest, visited}, fn ref_var, {q, seen} ->
        if Map.has_key?(bindings, ref_var) and not MapSet.member?(seen, ref_var) do
          {[ref_var | q], MapSet.put(seen, ref_var)}
        else
          {q, seen}
        end
      end)

    expand_binding_vars(next_queue, bindings, next_visited)
  end

  defp append_entry(map, key, value_str) do
    Map.update(map, key, value_str, fn existing -> existing <> "\n" <> value_str end)
  end

  defp format_config_key({:__aliases__, _, parts}), do: Enum.map_join(parts, ".", &to_string/1)
  defp format_config_key(atom) when is_atom(atom), do: Atom.to_string(atom)
  defp format_config_key(other), do: Macro.to_string(other)

  defp read_at(file, nil, _blobs, cwd) do
    case File.read(Path.join(cwd, file)) do
      {:ok, content} -> content
      _ -> ""
    end
  end

  defp read_at(file, ref, blobs, _cwd) when is_binary(ref) do
    Map.get(blobs, {ref, file}, "")
  end
end

defmodule LaserBeamTia.FunctionDiff do
  @moduledoc """
  Sound, fail-closed Elixir AST function-level differ.

  Compares two versions of an Elixir `.ex` source file and determines whether edits are confined
  strictly to specific `def`/`defp` bodies (narrowing to exact `"Mod.fun/arity"` breakers) or
  touched module-level structure (`use`, `import`, `alias`, `require`, `@attr`, `@moduledoc`,
  `defstruct`, `defmacro`, `defguard`, Ash/Ecto DSL blocks, etc. — failing closed to the whole
  module).

  Default-argument definitions (`def foo(a, b \\\\ 1)`) automatically attribute changes to every
  generated arity (`foo/1` and `foo/2`). Attributes attached directly above a function (`@doc`,
  `@spec`, `@impl`) bind to that function so editing a doctest still triggers callers of that
  function.
  """

  @type diff_result ::
          {:ok, %{modules: [String.t()], functions: [String.t()]}}
          | :module_fallback

  @doc """
  Diffs `before_src` and `after_src` at the function level.

  Returns `{:ok, %{modules: whole_modules, functions: mfa_strings}}` when both versions parse
  cleanly, or `:module_fallback` when either version is empty, unparseable, or changes top-level
  non-module code (e.g. `defprotocol`, `defimpl`, or top-level expressions).
  """
  @spec diff_sources(String.t(), String.t()) :: diff_result()
  def diff_sources(before_src, after_src)
      when is_binary(before_src) and is_binary(after_src) and before_src != "" and after_src != "" do
    with {:ok, before_ast} <- Code.string_to_quoted(before_src),
         {:ok, after_ast} <- Code.string_to_quoted(after_src),
         {:ok, before_file} <- analyze_file(before_ast),
         {:ok, after_file} <- analyze_file(after_ast) do
      compare_files(before_file, after_file)
    else
      _ -> :module_fallback
    end
  end

  def diff_sources(_before_src, _after_src), do: :module_fallback

  defp analyze_file(ast) do
    stmts = unwrap_block(ast)

    Enum.reduce_while(stmts, {:ok, %{modules: %{}, other: []}}, fn stmt, {:ok, acc} ->
      case extract_module(stmt, []) do
        {:module, mods} ->
          {:cont, {:ok, %{acc | modules: Map.merge(acc.modules, mods)}}}

        :other ->
          {:cont, {:ok, %{acc | other: [Macro.to_string(stmt) | acc.other]}}}

        :unsupported ->
          {:halt, :unsupported}
      end
    end)
  end

  defp extract_module({:defmodule, _, [{:__aliases__, _, parts}, [do: body]]}, prefix) do
    case resolve_alias(parts, prefix) do
      {:ok, full} ->
        mod_name = Enum.join(full, ".")
        {header, funs, nested_mods} = analyze_module_body(body, full)

        case nested_mods do
          :unsupported ->
            :unsupported

          nested_map ->
            entry = %{header: Enum.reverse(header), functions: funs}
            {:module, Map.put(nested_map, mod_name, entry)}
        end

      :skip ->
        :unsupported
    end
  end

  defp extract_module(_node, _prefix), do: :other

  defp analyze_module_body(body, full_prefix) do
    stmts = unwrap_block(body)
    walk_module_stmts(stmts, full_prefix, [], [], %{}, %{})
  end

  defp walk_module_stmts([], _prefix, pending_attrs, header, funs, nested) do
    # Any trailing pending attrs that weren't followed by a def/defp belong to module header.
    {pending_attrs ++ header, funs, nested}
  end

  defp walk_module_stmts([stmt | rest], prefix, pending_attrs, header, funs, nested) do
    case classify_module_stmt(stmt, prefix) do
      {:fn_attr, fp} ->
        walk_module_stmts(rest, prefix, [fp | pending_attrs], header, funs, nested)

      {:def_fn, arity_keys, fp} ->
        combined =
          (Enum.reverse(pending_attrs) ++ [fp])
          |> Enum.join("\n")

        updated_funs =
          Enum.reduce(arity_keys, funs, fn key, acc ->
            Map.update(acc, key, combined, &(&1 <> "\n" <> combined))
          end)

        walk_module_stmts(rest, prefix, [], header, updated_funs, nested)

      {:nested_module, nested_mods} ->
        walk_module_stmts(
          rest,
          prefix,
          [],
          pending_attrs ++ header,
          funs,
          Map.merge(nested, nested_mods)
        )

      :unsupported ->
        {header, funs, :unsupported}

      {:header, fp} ->
        walk_module_stmts(rest, prefix, [], [fp | pending_attrs ++ header], funs, nested)
    end
  end

  defp classify_module_stmt({:@, _, [{attr, _, _}]} = node, _prefix)
       when attr in [:doc, :spec, :impl] do
    {:fn_attr, Macro.to_string(node)}
  end

  defp classify_module_stmt({def_kind, _, [head | _]} = node, _prefix)
       when def_kind in [:def, :defp] do
    case extract_head_arities(head) do
      {:ok, keys} -> {:def_fn, keys, Macro.to_string(node)}
      :error -> {:header, Macro.to_string(node)}
    end
  end

  defp classify_module_stmt({:defmodule, _, _} = node, prefix) do
    case extract_module(node, prefix) do
      {:module, nested_mods} -> {:nested_module, nested_mods}
      _ -> :unsupported
    end
  end

  defp classify_module_stmt(node, _prefix) do
    {:header, Macro.to_string(node)}
  end

  defp extract_head_arities({:when, _, [call, _guard]}), do: extract_head_arities(call)

  defp extract_head_arities({name, _, args}) when is_atom(name) and is_list(args) do
    max_arity = length(args)
    defaults = Enum.count(args, &match?({:\\, _, _}, &1))
    min_arity = max_arity - defaults
    keys = for a <- min_arity..max_arity, do: "#{name}/#{a}"
    {:ok, keys}
  end

  defp extract_head_arities({name, _, ctx}) when is_atom(name) and is_atom(ctx) do
    {:ok, ["#{name}/0"]}
  end

  defp extract_head_arities(_), do: :error

  defp compare_files(before_file, after_file) do
    if before_file.other != after_file.other or map_size(before_file.modules) == 0 do
      :module_fallback
    else
      all_mod_names =
        MapSet.union(
          MapSet.new(Map.keys(before_file.modules)),
          MapSet.new(Map.keys(after_file.modules))
        )

      {changed_mods, changed_funs} =
        Enum.reduce(all_mod_names, {[], []}, fn mod_name, {mods_acc, funs_acc} ->
          compare_module(
            mod_name,
            Map.get(before_file.modules, mod_name),
            Map.get(after_file.modules, mod_name),
            mods_acc,
            funs_acc
          )
        end)

      {:ok, %{modules: Enum.sort(changed_mods), functions: Enum.sort(changed_funs)}}
    end
  end

  defp compare_module(mod_name, nil, _after_mod, mods_acc, funs_acc),
    do: {[mod_name | mods_acc], funs_acc}

  defp compare_module(mod_name, _before_mod, nil, mods_acc, funs_acc),
    do: {[mod_name | mods_acc], funs_acc}

  defp compare_module(mod_name, before_mod, after_mod, mods_acc, funs_acc) do
    if before_mod.header != after_mod.header do
      {[mod_name | mods_acc], funs_acc}
    else
      all_funs =
        MapSet.union(
          MapSet.new(Map.keys(before_mod.functions)),
          MapSet.new(Map.keys(after_mod.functions))
        )

      edited =
        for fun_key <- all_funs,
            Map.get(before_mod.functions, fun_key) != Map.get(after_mod.functions, fun_key) do
          "#{mod_name}.#{fun_key}"
        end

      {mods_acc, edited ++ funs_acc}
    end
  end

  defp unwrap_block({:__block__, _, stmts}) when is_list(stmts), do: stmts
  defp unwrap_block(nil), do: []
  defp unwrap_block(single), do: [single]

  defp resolve_alias(parts, prefix) do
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
end

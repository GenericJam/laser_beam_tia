defmodule LaserBeamTia.FunctionDiff do
  @moduledoc """
  Sound, fail-closed Elixir AST function-level differ.

  Compares two versions of an Elixir `.ex` source file and narrows edits to exact
  `\"Mod.fun/arity\"` signals whenever changes are confined strictly to existing `def`/`defp`
  bodies (or their non-doctest `@doc`, `@spec`, `@impl` attributes).

  Automatically fails closed to whole-module invalidation when any of the following occurs:
  - Module headers change (`use`, `import`, `alias`, `require`, `@attr`, `@moduledoc`,
    `defstruct`, `defmacro`, `defguard`, Ash/Ecto DSL blocks, etc.).
  - A `def`/`defp` is reordered across lexical directives (`@attr`, `alias`, `defoverridable`).
  - A new `def`/`defp` is added or removed (protects `function_exported?/3` optional callbacks).
  - The module declares `@compile :inline` or `@compile {:inline, ...}` (inlined functions are
    not attributed to their own JIT counter).
  - A `@doc` attribute contains an `iex>` doctest (protects `doctest Mod` files).
  - A function head uses `unquote/1` or `unquote_splicing/1`.
  - A file contains `defprotocol` / `defimpl` or top-level expressions that changed.
  """

  alias LaserBeamTia.DiffClassifier.AstHelpers

  @type diff_result ::
          {:ok, %{modules: [String.t()], functions: [String.t()]}}
          | :module_fallback

  @doc """
  Diffs `before_src` and `after_src` at the function level.

  Returns `{:ok, %{modules: whole_modules, functions: mfa_strings}}` when both versions parse
  cleanly, or `:module_fallback` when either version is empty, unparseable, or edits non-module
  or protocol definitions.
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
    ast
    |> AstHelpers.unwrap_block()
    |> Enum.reduce_while({:ok, %{modules: %{}, other: []}}, fn stmt, {:ok, acc} ->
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
    case AstHelpers.resolve_alias(parts, prefix) do
      {:ok, full} ->
        mod_name = Enum.join(full, ".")
        analyze_module_entry(mod_name, body, full)

      :skip ->
        :unsupported
    end
  end

  defp extract_module({kind, _, _}, _prefix) when kind in [:defprotocol, :defimpl],
    do: :unsupported

  defp extract_module(_node, _prefix), do: :other

  defp analyze_module_entry(mod_name, body, full) do
    case analyze_module_body(body, full) do
      {:ok, entry, nested_map} -> {:module, Map.put(nested_map, mod_name, entry)}
      :unsupported -> :unsupported
    end
  end

  defp analyze_module_body(body, full_prefix) do
    stmts = AstHelpers.unwrap_block(body)
    walk_module_stmts(stmts, full_prefix, [], [], %{}, %{}, false)
  end

  defp walk_module_stmts([], _prefix, pending_attrs, header, funs, nested, has_inline?) do
    entry = %{
      header: Enum.reverse(pending_attrs ++ header),
      functions: funs,
      has_inline?: has_inline?
    }

    {:ok, entry, nested}
  end

  defp walk_module_stmts([stmt | rest], prefix, pending_attrs, header, funs, nested, has_inline?) do
    case classify_module_stmt(stmt, prefix) do
      {:fn_attr, fp} ->
        walk_module_stmts(rest, prefix, [fp | pending_attrs], header, funs, nested, has_inline?)

      {:def_fn, arity_keys, fp} ->
        combined = (Enum.reverse(pending_attrs) ++ [fp]) |> Enum.join("\n")

        updated_funs =
          Enum.reduce(arity_keys, funs, fn key, acc ->
            Map.update(acc, key, combined, &(&1 <> "\n" <> combined))
          end)

        # Preserve lexical position relative to `@attr`/`alias`/`import`/`defoverridable`
        # by recording a slot marker in `header`. Reordering a `def` across a directive
        # changes `header` and safely fails closed to whole-module invalidation.
        slot_marker = {:fn_slot, arity_keys}

        walk_module_stmts(
          rest,
          prefix,
          [],
          [slot_marker | header],
          updated_funs,
          nested,
          has_inline?
        )

      {:nested_module, nested_mods} ->
        walk_module_stmts(
          rest,
          prefix,
          [],
          pending_attrs ++ header,
          funs,
          Map.merge(nested, nested_mods),
          has_inline?
        )

      :unsupported ->
        :unsupported

      {:header, fp, inline_stmt?} ->
        walk_module_stmts(
          rest,
          prefix,
          [],
          [fp | pending_attrs ++ header],
          funs,
          nested,
          has_inline? or inline_stmt?
        )
    end
  end

  defp classify_module_stmt({:@, _, [{:doc, _, [doc_val]}]} = node, _prefix) do
    # Doctests (`iex>`) are executed by `doctest MyMod` test files even when the documented
    # function was never previously called by any unit test; fail closed to whole-module.
    if is_binary(doc_val) and String.contains?(doc_val, "iex>") do
      {:header, Macro.to_string(node), false}
    else
      {:fn_attr, Macro.to_string(node)}
    end
  end

  defp classify_module_stmt({:@, _, [{attr, _, _}]} = node, _prefix)
       when attr in [:doc, :spec, :impl] do
    {:fn_attr, Macro.to_string(node)}
  end

  defp classify_module_stmt({:@, _, [{:compile, _, [arg]}]} = node, _prefix) do
    {:header, Macro.to_string(node), inline_compile_opt?(arg)}
  end

  defp classify_module_stmt({def_kind, _, [head | _]} = node, _prefix)
       when def_kind in [:def, :defp] do
    case extract_head_arities(head) do
      {:ok, keys} -> {:def_fn, keys, Macro.to_string(node)}
      :error -> {:header, Macro.to_string(node), false}
    end
  end

  defp classify_module_stmt({:defmodule, _, _} = node, prefix) do
    case extract_module(node, prefix) do
      {:module, nested_mods} -> {:nested_module, nested_mods}
      _ -> :unsupported
    end
  end

  defp classify_module_stmt({kind, _, _}, _prefix) when kind in [:defprotocol, :defimpl],
    do: :unsupported

  defp classify_module_stmt(node, _prefix) do
    {:header, Macro.to_string(node), false}
  end

  defp inline_compile_opt?(:inline), do: true
  defp inline_compile_opt?({:inline, _}), do: true
  defp inline_compile_opt?(list) when is_list(list), do: Enum.any?(list, &inline_compile_opt?/1)
  defp inline_compile_opt?(_), do: false

  defp extract_head_arities({:when, _, [call, _guard]}), do: extract_head_arities(call)

  defp extract_head_arities({:unquote, _, _}), do: :error

  defp extract_head_arities({name, _, args}) when is_atom(name) and is_list(args) do
    if Enum.any?(args, &match?({:unquote_splicing, _, _}, &1)) do
      :error
    else
      max_arity = length(args)
      defaults = Enum.count(args, &match?({:\\, _, _}, &1))
      min_arity = max_arity - defaults
      keys = for a <- min_arity..max_arity, do: "#{name}/#{a}"
      {:ok, keys}
    end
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
    before_keys = MapSet.new(Map.keys(before_mod.functions))
    after_keys = MapSet.new(Map.keys(after_mod.functions))

    cond do
      before_mod.header != after_mod.header ->
        {[mod_name | mods_acc], funs_acc}

      # Adding/removing functions can change `function_exported?/3` optional callbacks.
      before_keys != after_keys ->
        {[mod_name | mods_acc], funs_acc}

      true ->
        edited =
          for fun_key <- before_keys,
              Map.get(before_mod.functions, fun_key) != Map.get(after_mod.functions, fun_key) do
            "#{mod_name}.#{fun_key}"
          end

        if edited != [] and (before_mod.has_inline? or after_mod.has_inline?) do
          {[mod_name | mods_acc], funs_acc}
        else
          {mods_acc, edited ++ funs_acc}
        end
    end
  end
end

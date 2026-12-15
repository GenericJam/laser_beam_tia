defmodule LaserBeamTia.DiffClassifier.AstHelpers do
  @moduledoc false

  alias LaserBeamTia.Identifiers

  @doc "Unwraps a `{:__block__, _, stmts}` AST node into a flat list of statements."
  @spec unwrap_block(Macro.t()) :: [Macro.t()]
  def unwrap_block({:__block__, _, stmts}) when is_list(stmts), do: stmts
  def unwrap_block(nil), do: []
  def unwrap_block(single), do: [single]

  @doc """
  Resolves an AST alias segment list against an enclosing module `prefix`, handling leading
  `Elixir` roots (`defmodule Elixir.Foo`) and `__MODULE__` references cleanly.
  """
  @spec resolve_alias([term()], [String.t()]) :: {:ok, [String.t()]} | :skip
  def resolve_alias([:"Elixir" | rest], _prefix) when rest != [] do
    resolve_alias_parts(rest, [])
  end

  def resolve_alias(parts, prefix) when is_list(parts) do
    resolve_alias_parts(parts, prefix)
  end

  defp resolve_alias_parts(parts, initial) do
    resolved =
      Enum.reduce_while(parts, initial, fn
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

  @doc """
  Extracts all module, protocol, and protocol-implementation names defined in an Elixir source
  file (handling nested `defmodule`, `defprotocol`, and `defimpl` including implicit `for:` and
  `for: __MODULE__`).
  """
  @spec extract_modules(String.t()) :: [String.t()]
  def extract_modules(source) when is_binary(source) do
    case Code.string_to_quoted(source) do
      {:ok, ast} -> ast |> collect_modules([]) |> Identifiers.sort_uniq()
      {:error, _} -> []
    end
  end

  def extract_modules(_), do: []

  defp collect_modules(ast, prefix) do
    ast
    |> unwrap_block()
    |> Enum.flat_map(&collect_stmt_modules(&1, prefix))
  end

  defp collect_stmt_modules({kind, _, [{:__aliases__, _, parts}, [do: body]]}, prefix)
       when kind in [:defmodule, :defprotocol] do
    case resolve_alias(parts, prefix) do
      {:ok, full} -> [Enum.join(full, ".") | collect_modules(body, full)]
      :skip -> collect_modules(body, prefix)
    end
  end

  defp collect_stmt_modules({:defimpl, _, [proto_ast, opts]}, prefix) when is_list(opts) do
    extract_defimpl_modules(proto_ast, opts, prefix)
  end

  defp collect_stmt_modules({:defimpl, _, [proto_ast, opts, [do: _body]]}, prefix)
       when is_list(opts) do
    extract_defimpl_modules(proto_ast, opts, prefix)
  end

  defp collect_stmt_modules({_, _, args}, prefix) when is_list(args) do
    Enum.flat_map(args, &collect_nested_arg(&1, prefix))
  end

  defp collect_stmt_modules(_other, _prefix), do: []

  defp collect_nested_arg({:do, body}, prefix), do: collect_modules(body, prefix)

  defp collect_nested_arg(node, prefix) when is_tuple(node),
    do: collect_stmt_modules(node, prefix)

  defp collect_nested_arg(list, prefix) when is_list(list) do
    Enum.flat_map(list, &collect_nested_arg(&1, prefix))
  end

  defp collect_nested_arg(_, _prefix), do: []

  defp extract_defimpl_modules(proto_ast, opts, prefix) do
    case resolve_proto_name(proto_ast) do
      {:ok, proto_name} ->
        for_targets = resolve_for_targets(Keyword.get(opts, :for), prefix)
        impl_mods = Enum.map(for_targets, &"#{proto_name}.#{&1}")
        # Always include the protocol itself alongside concrete impl modules so adding a new
        # `defimpl` on a `@fallback_to_any` protocol triggers protocol callers too.
        [proto_name | impl_mods]

      :skip ->
        []
    end
  end

  defp resolve_proto_name({:__aliases__, _, parts}) do
    case resolve_alias(parts, []) do
      {:ok, full} -> {:ok, Enum.join(full, ".")}
      :skip -> :skip
    end
  end

  defp resolve_proto_name(_), do: :skip

  defp resolve_for_targets(nil, prefix) when prefix != [], do: [Enum.join(prefix, ".")]
  defp resolve_for_targets(nil, _prefix), do: []

  defp resolve_for_targets(for_ast, prefix) do
    for_ast
    |> List.wrap()
    |> Enum.flat_map(&resolve_single_for(&1, prefix))
  end

  defp resolve_single_for({:__MODULE__, _, _}, prefix) when prefix != [],
    do: [Enum.join(prefix, ".")]

  defp resolve_single_for({:__aliases__, _, parts}, prefix) do
    case resolve_alias(parts, prefix) do
      {:ok, full} -> [Enum.join(full, ".")]
      :skip -> []
    end
  end

  defp resolve_single_for(atom, _prefix) when is_atom(atom),
    do: [Identifiers.module_name(atom)]

  defp resolve_single_for(_, _prefix), do: []
end

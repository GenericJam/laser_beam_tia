defmodule LaserBeamTia.DiffClassifier.MigrationDiff do
  @moduledoc false

  alias LaserBeamTia.{Identifiers, SqlTables}

  @type result :: {:ok, [String.t()]} | :dynamic_fallback

  @doc """
  Extracts referenced database table names from an Ecto migration file (`priv/*/migrations/*.exs`
  or AshPostgres `priv/*/tenant_migrations/*.exs`).

  Returns `:dynamic_fallback` if the migration cannot be parsed or contains interpolated/dynamic
  SQL (`execute/1,2` with non-binary arg), dynamic `table(var)`, or `repo().query`/`query!` calls.
  """
  @spec extract_tables(String.t()) :: result()
  def extract_tables(source) when is_binary(source) do
    case Code.string_to_quoted(source) do
      {:ok, ast} -> walk_migration_ast(ast)
      {:error, _} -> :dynamic_fallback
    end
  end

  def extract_tables(_), do: :dynamic_fallback

  defp walk_migration_ast(ast) do
    {_ast, {tables, dynamic?}} =
      Macro.prewalk(ast, {[], false}, fn node, {acc, dyn} ->
        classify_node(node, acc, dyn)
      end)

    cond do
      dynamic? -> :dynamic_fallback
      tables == [] -> :dynamic_fallback
      true -> {:ok, Identifiers.sort_uniq(tables)}
    end
  end

  defp classify_node({:table, _, [name | _]} = node, acc, dyn) when is_atom(name) do
    {node, {[Atom.to_string(name) | acc], dyn}}
  end

  defp classify_node({:table, _, [name | _]} = node, acc, dyn) when is_binary(name) do
    {node, {[String.downcase(name) | acc], dyn}}
  end

  defp classify_node({:table, _, [_non_literal | _]} = node, acc, _dyn) do
    {node, {acc, true}}
  end

  defp classify_node({kind, _, [name | _]} = node, acc, dyn)
       when kind in [:index, :unique_index, :constraint] and is_atom(name) do
    {node, {[Atom.to_string(name) | acc], dyn}}
  end

  defp classify_node({kind, _, [name | _]} = node, acc, dyn)
       when kind in [:index, :unique_index, :constraint] and is_binary(name) do
    {node, {[String.downcase(name) | acc], dyn}}
  end

  defp classify_node({:execute, _, args} = node, acc, dyn) when is_list(args) do
    if Enum.all?(args, &is_binary/1) do
      extracted = Enum.flat_map(args, &SqlTables.extract/1)
      {node, {extracted ++ acc, dyn}}
    else
      {node, {acc, true}}
    end
  end

  defp classify_node({{:., _, [_repo, fun]}, _, _args} = node, acc, _dyn)
       when fun in [:query, :query!] do
    {node, {acc, true}}
  end

  defp classify_node(node, acc, dyn), do: {node, {acc, dyn}}
end

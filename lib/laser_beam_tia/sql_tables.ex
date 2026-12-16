defmodule LaserBeamTia.SqlTables do
  @moduledoc false

  # Matches SQL table/view references across queries and DDL, including quoted or unquoted
  # schema prefixes containing hyphens/UUIDs (e.g. AshPostgres tenant schemas like
  # `"org_550e8400-e29b-41d4-a716-446655440000"."users"` or `"tenant-1"."invoices"`).
  @table_re ~r/(?:FROM|JOIN|INTO|UPDATE|TRUNCATE(?:\s+TABLE)?|TABLE(?:\s+IF\s+(?:NOT\s+)?EXISTS)?|(?:MATERIALIZED\s+)?VIEW(?:\s+IF\s+(?:NOT\s+)?EXISTS)?|INDEX(?:\s+CONCURRENTLY)?(?:\s+IF\s+(?:NOT\s+)?EXISTS)?\s+(?:"?[a-zA-Z0-9_-]+"?\s+)?ON|POLICY\s+(?:"?[a-zA-Z0-9_-]+"?\s+)?ON|TRIGGER\s+"?[a-zA-Z0-9_-]+"?\s+(?:BEFORE|AFTER|INSTEAD\s+OF)\s+(?:INSERT|UPDATE|DELETE|TRUNCATE)(?:\s+OR\s+(?:INSERT|UPDATE|DELETE|TRUNCATE))*\s+ON)\s+(?:ONLY\s+)?(?:"[^"]+"\.)?(?:[a-zA-Z][a-zA-Z0-9_-]*\.)?"?([a-zA-Z][a-zA-Z0-9_]*)"?/i

  @ignored_tables [
    "pg_class",
    "pg_namespace",
    "pg_tables",
    "pg_index",
    "pg_attribute",
    "pg_timezone_names",
    "information_schema",
    "schema_migrations",
    "lateral"
  ]

  @doc "Extracts lowercase SQL table names referenced by a binary or iodata SQL statement."
  @spec extract(iodata() | term()) :: [String.t()]
  def extract(sql) when is_binary(sql) do
    @table_re
    |> Regex.scan(sql)
    |> Enum.map(fn [_, tbl] -> String.downcase(tbl) end)
    |> Enum.reject(&(&1 in @ignored_tables))
    |> Enum.uniq()
  end

  def extract(sql) when is_list(sql) do
    sql |> IO.iodata_to_binary() |> extract()
  rescue
    ArgumentError -> []
  end

  def extract(_), do: []
end

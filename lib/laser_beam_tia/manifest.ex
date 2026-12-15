defmodule LaserBeamTia.Manifest do
  @moduledoc """
  Versioned JSON manifest (schema v2) storing per-unit/per-file runtime dependency maps and
  compile-time dependency edges recorded inside the BEAM.

  Each unit entry records all breakers touched while running its tests:
  - `modules`: application modules entered during the test run
  - `config_keys`: `["app:key", ...]` from both runtime `Application.get_env` and compile-time `compile_env`
  - `db_tables`: SQL table names touched via Ecto Telemetry queries (schema prefix stripped)
  - `files_read`: repo-relative paths from both runtime `File.*` calls and `@external_resource` attributes
  - `test_files`: test files executed in this unit

  The manifest also carries `compile_dependents` (`%{source_mod => [dependent_mods]}`) so the
  selector transitively expands changed macros, structs, behaviours, and compile-time constants.
  """

  @schema_version 3

  @type unit_entry :: %{
          modules: [String.t()],
          functions: [String.t()],
          config_keys: [String.t()],
          db_tables: [String.t()],
          files_read: [String.t()],
          test_files: [String.t()],
          duration_ms: non_neg_integer() | nil
        }

  @type t :: %{
          version: pos_integer(),
          recorded_at: String.t(),
          git_sha: String.t() | nil,
          compile_dependents: %{String.t() => [String.t()]},
          units: %{String.t() => unit_entry()}
        }

  @spec new(%{String.t() => unit_entry()}, keyword()) :: t()
  def new(units, opts \\ []) when is_map(units) do
    compile_dependents =
      opts
      |> Keyword.get(:compile_dependents, %{})
      |> normalize_dependents()

    %{
      version: @schema_version,
      recorded_at: Keyword.get(opts, :recorded_at) || DateTime.utc_now() |> DateTime.to_iso8601(),
      git_sha: Keyword.get(opts, :git_sha),
      compile_dependents: compile_dependents,
      units: Map.new(units, fn {name, entry} -> {to_string(name), normalize_entry(entry)} end)
    }
  end

  @spec write!(t(), Path.t()) :: :ok
  def write!(manifest, path) do
    path |> Path.dirname() |> File.mkdir_p!()
    encoded = manifest |> to_wire() |> :json.encode() |> IO.iodata_to_binary()
    File.write!(path, encoded <> "\n")
  end

  @spec read(Path.t()) :: {:ok, t()} | {:error, term()}
  def read(path) do
    with {:ok, raw} <- File.read(path),
         {:ok, decoded} <- decode_json(raw) do
      parse_wire(decoded)
    end
  end

  @doc """
  Merges a list of partial manifests (e.g., one per CI shard or test file) into one manifest.
  Unions duplicate unit entries and merges `compile_dependents` cleanly.
  """
  @spec merge([t()], keyword()) :: t()
  def merge(manifests, opts \\ []) when is_list(manifests) do
    git_sha =
      Keyword.get(opts, :git_sha) ||
        Enum.find_value(manifests, &Map.get(&1, :git_sha))

    units =
      Enum.reduce(manifests, %{}, fn manifest, acc ->
        Enum.reduce(Map.get(manifest, :units, %{}), acc, fn {unit, entry}, inner ->
          Map.update(inner, unit, normalize_entry(entry), &union_entries(&1, entry))
        end)
      end)

    compile_dependents =
      Enum.reduce(manifests, %{}, fn manifest, acc ->
        deps = Map.get(manifest, :compile_dependents, %{})
        Map.merge(acc, deps, fn _k, a, b -> sort_uniq(a ++ b) end)
      end)

    new(units, git_sha: git_sha, compile_dependents: compile_dependents)
  end

  defp normalize_entry(entry) do
    %{
      modules: entry |> field(:modules) |> sort_uniq(),
      functions: entry |> field(:functions) |> sort_uniq(),
      config_keys: entry |> field(:config_keys) |> sort_uniq(),
      db_tables: entry |> field(:db_tables) |> sort_uniq(),
      files_read: entry |> field(:files_read) |> sort_uniq(),
      test_files: entry |> field(:test_files) |> sort_uniq(),
      duration_ms:
        normalize_duration(Map.get(entry, :duration_ms) || Map.get(entry, "duration_ms"))
    }
  end

  defp normalize_duration(n) when is_integer(n) and n >= 0, do: n
  defp normalize_duration(_), do: nil

  defp normalize_dependents(deps) when is_map(deps) do
    Map.new(deps, fn {k, v} -> {to_string(k), sort_uniq(List.wrap(v))} end)
  end

  defp normalize_dependents(_), do: %{}

  defp union_entries(a, b) do
    b = normalize_entry(b)

    %{
      modules: sort_uniq(a.modules ++ b.modules),
      functions: sort_uniq(a.functions ++ b.functions),
      config_keys: sort_uniq(a.config_keys ++ b.config_keys),
      db_tables: sort_uniq(a.db_tables ++ b.db_tables),
      files_read: sort_uniq(a.files_read ++ b.files_read),
      test_files: sort_uniq(a.test_files ++ b.test_files),
      duration_ms: sum_durations(a.duration_ms, b.duration_ms)
    }
  end

  defp sum_durations(nil, nil), do: nil
  defp sum_durations(a, nil), do: a
  defp sum_durations(nil, b), do: b
  defp sum_durations(a, b), do: a + b

  defp field(map, key) do
    Map.get(map, key) || Map.get(map, Atom.to_string(key)) || []
  end

  defp sort_uniq(list) do
    list
    |> Enum.map(&to_string/1)
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp to_wire(manifest) do
    %{
      "version" => manifest.version,
      "recorded_at" => manifest.recorded_at,
      "git_sha" => manifest.git_sha,
      "compile_dependents" => manifest.compile_dependents,
      "units" =>
        Map.new(manifest.units, fn {unit, entry} ->
          {unit,
           %{
             "modules" => entry.modules,
             "functions" => entry.functions,
             "config_keys" => entry.config_keys,
             "db_tables" => entry.db_tables,
             "files_read" => entry.files_read,
             "test_files" => entry.test_files,
             "duration_ms" => entry.duration_ms
           }}
        end)
    }
  end

  defp parse_wire(%{"version" => version, "units" => units} = data)
       when is_integer(version) and is_map(units) do
    {:ok,
     %{
       version: version,
       recorded_at: Map.get(data, "recorded_at", ""),
       git_sha: Map.get(data, "git_sha"),
       compile_dependents: normalize_dependents(Map.get(data, "compile_dependents", %{})),
       units: Map.new(units, fn {unit, entry} -> {unit, normalize_entry(entry)} end)
     }}
  end

  defp parse_wire(_other), do: {:error, :invalid_manifest}

  defp decode_json(raw) do
    {:ok, :json.decode(raw)}
  rescue
    error -> {:error, {:invalid_json, error}}
  end
end

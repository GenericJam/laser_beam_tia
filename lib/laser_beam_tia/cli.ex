defmodule LaserBeamTia.CLI do
  @moduledoc false

  alias LaserBeamTia.Identifiers

  @doc "Parses CLI options strictly and raises `Mix.Error` on unknown or invalid flags."
  @spec parse_strict!([String.t()], keyword()) :: {keyword(), [String.t()]}
  def parse_strict!(args, strict) do
    case OptionParser.parse(args, strict: strict) do
      {opts, rest, []} ->
        {opts, rest}

      {_opts, _rest, invalid} ->
        bad = Enum.map_join(invalid, ", ", fn {k, _} -> k end)
        Mix.raise("unknown or invalid option(s): #{bad}")
    end
  end

  @doc "Splits args on the first `--` separator into `{before_dash, after_dash}`."
  @spec split_on_double_dash([String.t()]) :: {[String.t()], [String.t()]}
  def split_on_double_dash(args) do
    case Enum.split_while(args, &(&1 != "--")) do
      {left, ["--" | right]} -> {left, right}
      {left, []} -> {left, []}
    end
  end

  @doc "Collects comma-separated values across repeated `key` options."
  @spec split_csv(keyword(), atom()) :: [String.t()]
  def split_csv(opts, key) do
    opts
    |> Keyword.get_values(key)
    |> Enum.flat_map(&String.split(&1, ",", trim: true))
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  @doc "Resolves default OTP app atoms for single-app and umbrella Mix projects."
  @spec default_apps() :: [atom()]
  def default_apps do
    if mix_project_loaded?() do
      resolve_project_apps()
    else
      []
    end
  end

  defp mix_project_loaded? do
    Code.ensure_loaded?(Mix.Project) and Mix.Project.get() != nil
  end

  defp resolve_project_apps do
    if Mix.Project.umbrella?() do
      Mix.Project.apps_paths() |> Map.keys() |> Enum.sort()
    else
      case Mix.Project.config()[:app] do
        app when is_atom(app) and not is_nil(app) -> [app]
        _ -> []
      end
    end
  end

  @doc "Resolves default test directories for single-app and umbrella Mix projects."
  @spec default_test_paths() :: [String.t()]
  def default_test_paths do
    if Code.ensure_loaded?(Mix.Project) and Mix.Project.get() != nil and Mix.Project.umbrella?() do
      Mix.Project.apps_paths()
      |> Map.values()
      |> Enum.map(&Path.join(&1, "test"))
      |> Enum.filter(&File.dir?/1)
      |> Enum.sort()
    else
      Mix.Project.config()[:test_paths] || ["test"]
    end
  end

  @doc "Discovers repo-relative paths of all ExUnit test modules currently loaded in the VM."
  @spec discover_loaded_test_files(String.t()) :: [String.t()]
  def discover_loaded_test_files(cwd) do
    for {mod, _} <- :code.all_loaded(),
        function_exported?(mod, :__ex_unit__, 0),
        src = safe_compile_source(mod),
        is_binary(src),
        rel = Identifiers.normalize_path(src, cwd),
        String.ends_with?(rel, "_test.exs") do
      rel
    end
  end

  @doc "Builds a fail-closed classification map for a git/environment fallback reason."
  @spec fallback_classification(String.t()) :: map()
  def fallback_classification(reason) do
    %{
      full_fallback_reason: reason,
      modules: [],
      functions: [],
      config_keys: [],
      db_tables: [],
      files: [],
      test_files: [],
      changed_files: []
    }
  end

  defp safe_compile_source(mod) do
    case mod.__info__(:compile)[:source] do
      src when is_list(src) -> List.to_string(src)
      src when is_binary(src) -> src
      _ -> nil
    end
  rescue
    _ -> nil
  end
end

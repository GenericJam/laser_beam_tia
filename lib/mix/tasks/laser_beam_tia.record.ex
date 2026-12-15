defmodule Mix.Tasks.LaserBeamTia.Record do
  @shortdoc "Runs ExUnit tests while recording a LaserBeamTia manifest"

  @moduledoc """
  Runs `mix test` (unit mode) or executes each `*_test.exs` file sequentially in a single booted
  BEAM VM (`--per-file` mode) while recording a `LaserBeamTia.Manifest`.

  Enables OTP 27+ native JIT `:function_counters` before `app.start` so modules load with native
  counters attached from birth, and auto-discovers Ecto Repo telemetry events from `:ecto_repos`
  unless `--ecto-event` is passed explicitly.

  ## Per-file mode (recommended)

      mix laser_beam_tia.record --per-file --out tmp/tia/shard.json -- test/my_app/

  ## Unit mode

      mix laser_beam_tia.record --unit unit_a --out tmp/tia/unit_a.json -- test/my_app/
  """

  use Mix.Task

  alias LaserBeamTia.{Manifest, PerFile, Recorder}
  alias Mix.Tasks.Test, as: MixTest

  @preferred_cli_env :test

  @impl Mix.Task
  def run(args) do
    {tia_args, test_args} = split_on_double_dash(args)

    {opts, extra_args, _invalid} =
      OptionParser.parse(tia_args,
        strict: [
          unit: :string,
          out: :string,
          failed_out: :string,
          per_file: :boolean,
          apps: :keep,
          ecto_event: :keep,
          git_sha: :string,
          no_deps_check: :boolean,
          no_compile: :boolean
        ]
      )

    out = Keyword.get(opts, :out) || Mix.raise("--out is required")
    per_file? = Keyword.get(opts, :per_file, false)
    apps = parse_apps(opts)
    git_sha = Keyword.get(opts, :git_sha) || current_git_sha()
    forwarded = extra_args ++ test_args

    # Enable OTP 27+ native JIT counters BEFORE app.start so every app module loads with native
    # counters attached from birth (avoiding reloads on already-running GenServers/Supervisors).
    Recorder.enable_coverage_mode()
    start_app(opts)

    ecto_events =
      case parse_ecto_events(opts) do
        [] -> Recorder.discover_ecto_events(apps)
        explicit -> explicit
      end

    if per_file? do
      run_per_file(out, Keyword.get(opts, :failed_out), apps, ecto_events, git_sha, forwarded)
    else
      unit = Keyword.get(opts, :unit) || Mix.raise("--unit is required unless --per-file is set")
      run_unit(unit, out, apps, ecto_events, git_sha, forwarded)
    end
  end

  defp run_unit(unit, out, apps, ecto_events, git_sha, forwarded) do
    test_files = Enum.filter(forwarded, &String.ends_with?(&1, "_test.exs"))
    Application.ensure_all_started(:ex_unit)

    session = Recorder.start(apps: apps, ecto_events: ecto_events, test_files: test_files)

    ExUnit.after_suite(fn _results ->
      record = Recorder.stop(session)

      merged_test_files =
        (record.test_files ++ discover_loaded_test_files(session.cwd))
        |> Enum.uniq()
        |> Enum.sort()

      record = %{record | test_files: merged_test_files}

      manifest =
        Manifest.new(%{unit => record},
          git_sha: git_sha,
          compile_dependents: session.compiler_graph.compile_dependents
        )

      Manifest.write!(manifest, out)

      Mix.shell().info(
        "[laser_beam_tia] recorded unit=#{unit} backend=#{session.backend} " <>
          "modules=#{length(record.modules)} config_keys=#{length(record.config_keys)} " <>
          "db_tables=#{length(record.db_tables)} files=#{length(record.files_read)} " <>
          "test_files=#{length(record.test_files)} -> #{out}"
      )
    end)

    MixTest.run(["--no-deps-check", "--no-compile" | forwarded])
  end

  defp discover_loaded_test_files(cwd) do
    for {mod, _} <- :code.all_loaded(),
        function_exported?(mod, :__ex_unit__, 0),
        src = safe_compile_source(mod),
        is_binary(src),
        rel = src |> Path.expand(cwd) |> Path.relative_to(cwd),
        String.ends_with?(rel, "_test.exs") do
      rel
    end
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

  defp run_per_file(out, failed_out, apps, ecto_events, git_sha, forwarded) do
    {ex_unit_opts, partitions, path_args} = parse_ex_unit_forwarded_args(forwarded)
    cwd = File.cwd!()
    default_paths = Mix.Project.config()[:test_paths] || ["test"]
    pattern = Mix.Project.config()[:test_pattern] || "*_test.exs"

    target_paths = if path_args == [], do: default_paths, else: path_args

    test_files =
      target_paths
      |> PerFile.expand_test_files(cwd: cwd, pattern: pattern)
      |> apply_partition(partitions)

    if test_files == [] do
      Mix.raise("no test files matched #{inspect(target_paths)}")
    end

    result =
      PerFile.record_files(test_files,
        apps: apps,
        ecto_events: ecto_events,
        cwd: cwd,
        git_sha: git_sha,
        ex_unit_opts: ex_unit_opts
      )

    Manifest.write!(result.manifest, out)

    if is_binary(failed_out) and failed_out != "" do
      failed_out |> Path.dirname() |> File.mkdir_p!()
      File.write!(failed_out, Enum.join(result.failed_files, "\n") <> "\n")
    end

    Mix.shell().info(
      "[laser_beam_tia] recorded per_file files=#{map_size(result.manifest.units)} " <>
        "backend=#{result.backend} tests=#{result.counts.total} " <>
        "failures=#{result.counts.failures} " <>
        "compile_edges=#{map_size(result.manifest.compile_dependents)} -> #{out}"
    )

    if result.counts.failures > 0 do
      System.at_exit(fn _ -> exit({:shutdown, 2}) end)
    end
  end

  defp start_app(opts) do
    app_start_args =
      []
      |> maybe_flag(Keyword.get(opts, :no_deps_check, false), "--no-deps-check")
      |> maybe_flag(Keyword.get(opts, :no_compile, false), "--no-compile")

    Mix.Task.run("app.start", app_start_args)
  end

  defp parse_ex_unit_forwarded_args(args) do
    {parsed, rest, _invalid} =
      OptionParser.parse(args,
        strict: [
          exclude: :keep,
          include: :keep,
          only: :keep,
          seed: :integer,
          trace: :boolean,
          max_failures: :integer,
          timeout: :integer,
          color: :boolean,
          partitions: :integer
        ]
      )

    ex_opts =
      []
      |> maybe_put_tags(:exclude, Keyword.get_values(parsed, :exclude))
      |> maybe_put_tags(:include, Keyword.get_values(parsed, :include))
      |> maybe_put_only(Keyword.get_values(parsed, :only))
      |> maybe_put(:seed, Keyword.get(parsed, :seed))
      |> maybe_put(:trace, Keyword.get(parsed, :trace))
      |> maybe_put(:max_failures, Keyword.get(parsed, :max_failures))
      |> maybe_put(:timeout, Keyword.get(parsed, :timeout))
      |> maybe_put_color(Keyword.get(parsed, :color))

    {ex_opts, Keyword.get(parsed, :partitions), rest}
  end

  defp apply_partition(files, nil), do: files
  defp apply_partition(files, partitions) when partitions <= 1, do: files

  defp apply_partition(files, partitions) when is_integer(partitions) and partitions > 1 do
    partition =
      case System.get_env("MIX_TEST_PARTITION") do
        nil ->
          Mix.raise("--partitions #{partitions} requires MIX_TEST_PARTITION=1..#{partitions}")

        raw ->
          case Integer.parse(raw) do
            {n, ""} when n >= 1 and n <= partitions -> n
            _ -> Mix.raise("MIX_TEST_PARTITION must be 1..#{partitions}, got: #{inspect(raw)}")
          end
      end

    files
    |> Enum.with_index()
    |> Enum.filter(fn {_file, idx} -> rem(idx, partitions) == partition - 1 end)
    |> Enum.map(&elem(&1, 0))
  end

  defp maybe_put_tags(opts, _key, []), do: opts

  defp maybe_put_tags(opts, key, values) do
    parsed = Enum.map(values, &parse_tag/1)
    Keyword.put(opts, key, parsed)
  end

  defp maybe_put_only(opts, []), do: opts

  defp maybe_put_only(opts, values) do
    parsed = Enum.map(values, &parse_tag/1)
    opts |> Keyword.put(:exclude, [:test]) |> Keyword.put(:include, parsed)
  end

  defp parse_tag(raw) do
    case String.split(raw, ":", parts: 2) do
      [k, v] -> {String.to_atom(k), v}
      [k] -> String.to_atom(k)
    end
  end

  defp maybe_put_color(opts, nil), do: opts
  defp maybe_put_color(opts, enabled), do: Keyword.put(opts, :colors, enabled: enabled)

  defp maybe_put(opts, _key, nil), do: opts
  defp maybe_put(opts, key, value), do: Keyword.put(opts, key, value)

  defp maybe_flag(args, true, flag), do: [flag | args]
  defp maybe_flag(args, false, _flag), do: args

  defp parse_apps(opts) do
    case Keyword.get_values(opts, :apps) do
      [] ->
        [Mix.Project.config()[:app]]

      raw ->
        raw
        |> Enum.flat_map(&String.split(&1, ",", trim: true))
        |> Enum.map(&String.to_atom/1)
    end
  end

  defp parse_ecto_events(opts) do
    opts
    |> Keyword.get_values(:ecto_event)
    |> Enum.map(fn spec ->
      spec |> String.split(",", trim: true) |> Enum.map(&String.to_atom/1)
    end)
  end

  defp split_on_double_dash(args) do
    case Enum.split_while(args, &(&1 != "--")) do
      {left, ["--" | right]} -> {left, right}
      {left, []} -> {left, []}
    end
  end

  defp current_git_sha do
    case System.cmd("git", ["rev-parse", "HEAD"], stderr_to_stdout: true) do
      {sha, 0} -> String.trim(sha)
      _ -> nil
    end
  end
end

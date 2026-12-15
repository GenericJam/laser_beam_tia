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

  alias LaserBeamTia.{CLI, Git, Identifiers, Manifest, PerFile, Recorder}
  alias Mix.Tasks.Test, as: MixTest

  @preferred_cli_env :test

  @tia_switches [
    unit: :string,
    out: :string,
    failed_out: :string,
    files_from: :string,
    per_file: :boolean,
    apps: :keep,
    ecto_event: :keep,
    git_sha: :string,
    no_deps_check: :boolean,
    no_compile: :boolean
  ]

  @ex_unit_switches [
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

  @impl Mix.Task
  def run(args) do
    {tia_args, test_args} = CLI.split_on_double_dash(args)

    {opts, extra_args} = CLI.parse_strict!(tia_args, @tia_switches ++ @ex_unit_switches)

    out = Keyword.get(opts, :out) || Mix.raise("--out is required")
    per_file? = Keyword.get(opts, :per_file, false)
    apps = parse_apps(opts)
    git_sha = Keyword.get(opts, :git_sha) || Git.head_sha()
    file_list = read_files_from(Keyword.get(opts, :files_from))
    forwarded_ex_unit = reserialize_ex_unit_opts(opts)
    forwarded = forwarded_ex_unit ++ extra_args ++ test_args ++ file_list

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
        Identifiers.sort_uniq(record.test_files ++ CLI.discover_loaded_test_files(session.cwd))

      record = %{record | test_files: merged_test_files}

      manifest =
        Manifest.new(%{unit => record},
          git_sha: git_sha,
          compile_dependents: session.compiler_graph.compile_dependents,
          runtime_dependents: Map.get(session.compiler_graph, :runtime_dependents, %{})
        )

      Manifest.write!(manifest, out)

      Mix.shell().info(
        "[laser_beam_tia] recorded unit=#{unit} backend=#{session.backend} " <>
          "modules=#{length(record.modules)} functions=#{length(record.functions)} " <>
          "config_keys=#{length(record.config_keys)} db_tables=#{length(record.db_tables)} " <>
          "files=#{length(record.files_read)} test_files=#{length(record.test_files)} -> #{out}"
      )
    end)

    MixTest.run(["--no-deps-check", "--no-compile" | forwarded])
  end

  defp run_per_file(out, failed_out, apps, ecto_events, git_sha, forwarded) do
    {ex_unit_opts, partitions, path_args} = parse_ex_unit_forwarded_args(forwarded)
    cwd = Identifiers.canonical_path(File.cwd!())
    default_paths = CLI.default_test_paths()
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
    write_failed_out(failed_out, result.failed_files)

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

  defp write_failed_out(out, failed_files) when is_binary(out) and out != "" do
    out |> Path.dirname() |> File.mkdir_p!()
    content = if failed_files == [], do: "", else: Enum.join(failed_files, "\n") <> "\n"
    File.write!(out, content)
  end

  defp write_failed_out(_out, _failed_files), do: :ok

  defp start_app(opts) do
    app_start_args =
      []
      |> maybe_flag(Keyword.get(opts, :no_deps_check, false), "--no-deps-check")
      |> maybe_flag(Keyword.get(opts, :no_compile, false), "--no-compile")

    Mix.Task.run("app.start", app_start_args)
  end

  defp parse_ex_unit_forwarded_args(args) do
    {parsed, rest} = CLI.parse_strict!(args, @ex_unit_switches)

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
    Keyword.put(opts, key, Enum.map(values, &parse_tag/1))
  end

  defp maybe_put_only(opts, []), do: opts

  defp maybe_put_only(opts, values) do
    opts
    |> Keyword.put(:exclude, [:test])
    |> Keyword.put(:include, Enum.map(values, &parse_tag/1))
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
    case CLI.split_csv(opts, :apps) do
      [] -> CLI.default_apps()
      list -> Enum.map(list, &String.to_atom/1)
    end
  end

  defp parse_ecto_events(opts) do
    opts
    |> Keyword.get_values(:ecto_event)
    |> Enum.map(fn spec ->
      spec |> String.split(",", trim: true) |> Enum.map(&String.to_atom/1)
    end)
  end

  defp reserialize_ex_unit_opts(opts) do
    ex_keys = Keyword.keys(@ex_unit_switches)

    Enum.flat_map(opts, fn {key, value} ->
      if key in ex_keys do
        serialize_flag(key, value)
      else
        []
      end
    end)
  end

  defp serialize_flag(key, true), do: ["--#{flag_name(key)}"]
  defp serialize_flag(key, false), do: ["--no-#{flag_name(key)}"]
  defp serialize_flag(key, value), do: ["--#{flag_name(key)}", to_string(value)]

  defp flag_name(key), do: key |> Atom.to_string() |> String.replace("_", "-")

  defp read_files_from(nil), do: []
  defp read_files_from(""), do: []

  defp read_files_from(path) when is_binary(path) do
    case File.read(path) do
      {:ok, raw} ->
        raw
        |> String.split(~r/\r?\n/, trim: true)
        |> Enum.map(&String.trim/1)
        |> Enum.reject(&(&1 == ""))

      {:error, reason} ->
        Mix.raise("cannot read --files-from #{path}: #{inspect(reason)}")
    end
  end
end

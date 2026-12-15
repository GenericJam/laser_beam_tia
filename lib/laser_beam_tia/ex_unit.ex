defmodule LaserBeamTia.ExUnit do
  @moduledoc """
  One-line ExUnit integration hook for `test/test_helper.exs`.

  Complete no-op unless `LASER_BEAM_TIA_OUT` and `LASER_BEAM_TIA_UNIT` environment variables are
  set, so normal local `mix test` runs pay zero overhead. When set, starts `LaserBeamTia.Recorder`
  after `test_helper.exs` finishes global setup and writes the recorded unit + compile graph
  manifest cleanly inside `ExUnit.after_suite/1`.

  Both startup and finish are wrapped in non-fatal `rescue`/`catch` handlers so recorder errors
  only log a warning and can never fail a test suite.
  """

  require Logger

  alias LaserBeamTia.{CLI, FailureFormatter, Git, Identifiers, Manifest, Recorder}

  @doc """
  Starts opt-in TIA recording when `LASER_BEAM_TIA_OUT` and `LASER_BEAM_TIA_UNIT` are set in the
  environment; complete no-op otherwise.

  ## Options
  - `:apps` — OTP app atoms to track (defaults to current Mix app or all umbrella child apps).
  - `:ecto_events` — Ecto Telemetry query events (auto-discovered from `:ecto_repos` by default).
  - `:test_files` — explicit test file paths for this unit.
  """
  @spec maybe_record(keyword()) :: :ok
  def maybe_record(opts \\ []) do
    if Application.get_env(:laser_beam_tia, :per_file_active, false) do
      :ok
    else
      case {System.get_env("LASER_BEAM_TIA_OUT"), System.get_env("LASER_BEAM_TIA_UNIT")} do
        {out, unit} when is_binary(out) and out != "" and is_binary(unit) and unit != "" ->
          safe_start_recording(unit, out, opts)

        _ ->
          :ok
      end
    end
  end

  defp safe_start_recording(unit, out, opts) do
    start_recording(unit, out, opts)
  rescue
    error ->
      Logger.warning(
        "[laser_beam_tia] recorder failed to start (non-fatal): #{Exception.message(error)}"
      )

      :ok
  catch
    kind, reason ->
      Logger.warning("[laser_beam_tia] recorder start #{kind} (non-fatal): #{inspect(reason)}")
      :ok
  end

  defp start_recording(unit, out, opts) do
    apps = Keyword.get_lazy(opts, :apps, &CLI.default_apps/0)

    ecto_events =
      Keyword.get_lazy(opts, :ecto_events, fn -> Recorder.discover_ecto_events(apps) end)

    test_files = Keyword.get_lazy(opts, :test_files, &discover_argv_test_files/0)
    git_sha = System.get_env("LASER_BEAM_TIA_GIT_SHA") || Git.head_sha()

    Application.ensure_all_started(:ex_unit)
    maybe_attach_failure_formatter()
    session = Recorder.start(apps: apps, ecto_events: ecto_events, test_files: test_files)

    ExUnit.after_suite(fn _results ->
      safe_finish_recording(session, unit, out, git_sha)
    end)

    :ok
  end

  defp safe_finish_recording(session, unit, out, git_sha) do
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

    IO.puts(
      "[laser_beam_tia] recorded unit=#{unit} backend=#{session.backend} " <>
        "modules=#{length(record.modules)} functions=#{length(record.functions)} " <>
        "config_keys=#{length(record.config_keys)} db_tables=#{length(record.db_tables)} " <>
        "files=#{length(record.files_read)} test_files=#{length(record.test_files)} " <>
        "compile_edges=#{map_size(session.compiler_graph.compile_dependents)} -> #{out}"
    )
  rescue
    error ->
      Logger.warning(
        "[laser_beam_tia] recorder failed to finish (non-fatal): #{Exception.message(error)}"
      )

      :ok
  catch
    kind, reason ->
      Logger.warning("[laser_beam_tia] recorder finish #{kind} (non-fatal): #{inspect(reason)}")

      :ok
  end

  defp maybe_attach_failure_formatter do
    case System.get_env("LASER_BEAM_TIA_FAILED_OUT") do
      out when is_binary(out) and out != "" ->
        current = ExUnit.configuration()[:formatters] || [ExUnit.CLIFormatter]

        unless FailureFormatter in current do
          ExUnit.configure(formatters: current ++ [FailureFormatter])
        end

      _ ->
        :ok
    end
  end

  defp discover_argv_test_files do
    case System.get_env("LASER_BEAM_TIA_TEST_FILES") do
      raw when is_binary(raw) and raw != "" ->
        raw |> String.split(["\n", ","], trim: true) |> Enum.map(&String.trim/1)

      _ ->
        System.argv() |> Enum.filter(&String.ends_with?(&1, "_test.exs"))
    end
  end
end

defmodule LaserBeamTia.ExUnit do
  @moduledoc """
  One-line ExUnit integration hook for `test/test_helper.exs`.

  Complete no-op unless `LASER_BEAM_TIA_OUT` and `LASER_BEAM_TIA_UNIT` environment variables are
  set, so normal local `mix test` runs pay zero overhead. When set, starts `LaserBeamTia.Recorder`
  after `test_helper.exs` finishes global setup and writes the recorded unit + compile graph
  manifest cleanly inside `ExUnit.after_suite/1`.
  """

  require Logger

  alias LaserBeamTia.{FailureFormatter, Manifest, Recorder}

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
    apps = Keyword.get_lazy(opts, :apps, fn -> [Mix.Project.config()[:app]] end)
    ecto_events = Keyword.get(opts, :ecto_events, [])
    test_files = Keyword.get_lazy(opts, :test_files, &discover_argv_test_files/0)
    git_sha = System.get_env("LASER_BEAM_TIA_GIT_SHA") || current_git_sha()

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

  defp discover_argv_test_files do
    case System.get_env("LASER_BEAM_TIA_TEST_FILES") do
      raw when is_binary(raw) and raw != "" ->
        raw |> String.split(["\n", ","], trim: true) |> Enum.map(&String.trim/1)

      _ ->
        System.argv() |> Enum.filter(&String.ends_with?(&1, "_test.exs"))
    end
  end

  defp current_git_sha do
    case System.cmd("git", ["rev-parse", "HEAD"], stderr_to_stdout: true) do
      {sha, 0} -> String.trim(sha)
      _ -> nil
    end
  end
end

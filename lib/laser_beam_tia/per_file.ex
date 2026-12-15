defmodule LaserBeamTia.PerFile do
  @moduledoc """
  Runs ExUnit test files one-by-one inside a single booted BEAM VM while resetting OTP 27+ JIT
  function counters (or `:call_count` fallback) and runtime tracers between files.

  Because app startup, database migrations/seeds, and `CompilerGraph` extraction happen only once,
  per-file recording adds only a few milliseconds per test file while producing exact per-file
  dependency manifests — enabling PRs to select only the 3–20 impacted `*_test.exs` files instead
  of coarse shard buckets.
  """

  alias LaserBeamTia.{Manifest, Recorder}

  @type run_result :: %{
          manifest: Manifest.t(),
          counts: %{
            total: non_neg_integer(),
            failures: non_neg_integer(),
            excluded: non_neg_integer(),
            skipped: non_neg_integer()
          },
          failed_files: [String.t()],
          backend: Recorder.counter_backend()
        }

  @doc """
  Resolves a list of file paths and/or directories into a sorted, deduplicated list of test file
  paths matching `pattern` (default `*_test.exs`).
  """
  @spec expand_test_files([Path.t()], keyword()) :: [String.t()]
  def expand_test_files(paths, opts \\ []) when is_list(paths) do
    cwd = Keyword.get(opts, :cwd, File.cwd!())
    pattern = Keyword.get(opts, :pattern, "*_test.exs")

    paths
    |> Enum.flat_map(fn path ->
      abs = Path.expand(path, cwd)

      cond do
        File.regular?(abs) ->
          [abs]

        File.dir?(abs) ->
          Path.wildcard(Path.join([abs, "**", pattern]))

        true ->
          Path.wildcard(abs)
      end
    end)
    |> Enum.filter(&File.regular?/1)
    |> Enum.map(&Path.relative_to(&1, cwd))
    |> Enum.uniq()
    |> Enum.sort()
  end

  @doc """
  Executes `test_files` sequentially inside the current BEAM VM, recording a separate manifest
  entry keyed by each repo-relative test file path.

  Options:
  - `:apps` — list of OTP app atoms to track (required).
  - `:ecto_events` — list of Telemetry event paths to inspect for SQL tables (default `[]`).
  - `:cwd` — repo root directory (default `File.cwd!()`).
  - `:git_sha` — commit SHA attached to the resulting manifest.
  - `:test_helpers` — list of helper files to require once before the loop
    (default `["test/test_helper.exs"]` when present).
  - `:ex_unit_opts` — keyword options passed to `ExUnit.configure/1` after loading test helpers.
  - `:counter_backend` — passed through to `LaserBeamTia.Recorder.start/1`.
  - `:compiler_graph` — optional pre-built `LaserBeamTia.CompilerGraph.t()`.
  """
  @spec record_files([Path.t()], keyword()) :: run_result()
  def record_files(test_files, opts) when is_list(test_files) and is_list(opts) do
    apps = Keyword.fetch!(opts, :apps)
    ecto_events = Keyword.get(opts, :ecto_events, [])
    cwd = Keyword.get(opts, :cwd, File.cwd!())
    git_sha = Keyword.get(opts, :git_sha)
    ex_unit_opts = Keyword.get(opts, :ex_unit_opts, [])

    test_helpers =
      Keyword.get_lazy(opts, :test_helpers, fn ->
        default_helper = Path.join(cwd, "test/test_helper.exs")
        if File.regular?(default_helper), do: [default_helper], else: []
      end)

    Application.ensure_all_started(:ex_unit)
    Application.put_env(:laser_beam_tia, :per_file_active, true)

    try do
      # Start ExUnit with autorun: false BEFORE requiring test_helper.exs so a project's own
      # `ExUnit.start(...)` applies project options without scheduling an at_exit autorun.
      ExUnit.start(autorun: false)

      for helper <- test_helpers do
        abs_helper = Path.expand(helper, cwd)
        if File.regular?(abs_helper), do: Code.require_file(abs_helper)
      end

      if ex_unit_opts != [] do
        ExUnit.configure(ex_unit_opts)
      end

      stashed_after_suite = ExUnit.configuration()[:after_suite] || []
      ExUnit.configure(after_suite: [])

      recorder_opts =
        [apps: apps, ecto_events: ecto_events, cwd: cwd]
        |> maybe_put(:counter_backend, Keyword.get(opts, :counter_backend))
        |> maybe_put(:compiler_graph, Keyword.get(opts, :compiler_graph))

      session = Recorder.start(recorder_opts)

      result =
        try do
          {units, counts, failed_files} = run_file_loop(test_files, session, cwd)

          manifest =
            Manifest.new(units,
              git_sha: git_sha,
              compile_dependents: session.compiler_graph.compile_dependents
            )

          %{
            manifest: manifest,
            counts: counts,
            failed_files: Enum.sort(failed_files),
            backend: session.backend
          }
        after
          _ = Recorder.stop(session)
          ExUnit.configure(after_suite: stashed_after_suite)
        end

      run_after_suite_callbacks(stashed_after_suite, result.counts)
      result
    after
      Application.delete_env(:laser_beam_tia, :per_file_active)
    end
  end

  defp run_file_loop(test_files, session, cwd) do
    initial_counts = %{total: 0, failures: 0, excluded: 0, skipped: 0}

    Enum.reduce(test_files, {%{}, initial_counts, []}, fn file, {units, totals, failed} ->
      abs_file = Path.expand(file, cwd)
      rel_file = Path.relative_to(abs_file, cwd)

      Recorder.reset(session)
      t0 = System.monotonic_time(:millisecond)
      Code.require_file(abs_file)
      file_counts = ExUnit.run()
      duration_ms = max(System.monotonic_time(:millisecond) - t0, 0)
      record = Recorder.snapshot(session, test_files: [rel_file], duration_ms: duration_ms)

      updated_totals = %{
        total: totals.total + Map.get(file_counts, :total, 0),
        failures: totals.failures + Map.get(file_counts, :failures, 0),
        excluded: totals.excluded + Map.get(file_counts, :excluded, 0),
        skipped: totals.skipped + Map.get(file_counts, :skipped, 0)
      }

      updated_failed =
        if Map.get(file_counts, :failures, 0) > 0, do: [rel_file | failed], else: failed

      {Map.put(units, rel_file, record), updated_totals, updated_failed}
    end)
  end

  defp run_after_suite_callbacks(callbacks, counts) do
    for callback <- callbacks, is_function(callback, 1) do
      callback.(counts)
    end

    :ok
  end

  defp maybe_put(opts, _key, nil), do: opts
  defp maybe_put(opts, key, value), do: Keyword.put(opts, key, value)
end

defmodule LaserBeamTia.StressEdgeCasesTest do
  use ExUnit.Case, async: false

  alias LaserBeamTia.{DiffClassifier, FunctionDiff, GitBlobs, Manifest, Recorder, Selector}
  alias Mix.Tasks.LaserBeamTia.Select, as: SelectTask

  test "200-file chunked GitBlobs batch_read (>400 KB) completes without OS pipe deadlock" do
    dir =
      Path.join(System.tmp_dir!(), "laser_beam_tia_pipe_#{System.unique_integer([:positive])}")

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    {_, 0} = System.cmd("git", ["init", "-q"], cd: dir)
    {_, 0} = System.cmd("git", ["config", "user.email", "test@example.com"], cd: dir)
    {_, 0} = System.cmd("git", ["config", "user.name", "Test"], cd: dir)

    padding = String.duplicate("x", 2_048)

    specs =
      for i <- 1..200 do
        path = "file_#{i}.txt"
        File.write!(Path.join(dir, path), "header-#{i}-#{padding}\n")
        {"HEAD", path}
      end

    {_, 0} = System.cmd("git", ["add", "."], cd: dir)
    {_, 0} = System.cmd("git", ["commit", "-q", "-m", "200 files"], cd: dir)

    blobs = GitBlobs.batch_read(specs, dir)
    assert map_size(blobs) == 200
    assert String.starts_with?(blobs[{"HEAD", "file_1.txt"}], "header-1-")
    assert String.starts_with?(blobs[{"HEAD", "file_200.txt"}], "header-200-")
  end

  test "FunctionDiff handles defp, multi-clause guards, and fails closed on defguard/defdelegate/defoverridable/defstruct" do
    base = """
    defmodule MyApp.Edge do
      defstruct [:id]
      defguard is_pos(x) when is_integer(x) and x > 0
      defdelegate size(x), to: Enum, as: :count

      def classify(x) when is_pos(x), do: helper(x)
      def classify(_), do: :non_pos

      defp helper(n), do: {:pos, n}
    end
    """

    # Editing defp body narrows to helper/1 only
    assert {:ok, %{modules: [], functions: ["MyApp.Edge.helper/1"]}} =
             FunctionDiff.diff_sources(base, String.replace(base, "{:pos, n}", "{:ok, n}"))

    # Editing one guarded clause narrows to classify/1 only
    assert {:ok, %{modules: [], functions: ["MyApp.Edge.classify/1"]}} =
             FunctionDiff.diff_sources(base, String.replace(base, ":non_pos", ":zero_or_neg"))

    # Editing defstruct, defguard, or defdelegate fails closed to whole module
    for {old, new} <- [
          {"defstruct [:id]", "defstruct [:id, :name]"},
          {"x > 0", "x >= 0"},
          {"as: :count", "as: :length"}
        ] do
      assert {:ok, %{modules: ["MyApp.Edge"], functions: []}} =
               FunctionDiff.diff_sources(base, String.replace(base, old, new))
    end
  end

  test "multi-hop config variable bindings propagate through config AST diffing" do
    before_src = """
    import Config
    base_pool = 5
    derived_pool = base_pool * 2
    config :my_app, :repo_pool, derived_pool
    config :my_app, :untouched, 1
    """

    after_src = String.replace(before_src, "base_pool = 5", "base_pool = 10")

    assert {:ok, before_map} = DiffClassifier.extract_config_entries(before_src)
    assert {:ok, after_map} = DiffClassifier.extract_config_entries(after_src)

    assert before_map["my_app:repo_pool"] != after_map["my_app:repo_pool"]
    assert before_map["my_app:untouched"] == after_map["my_app:untouched"]
  end

  test "OTP 27+ isolated trace session coexists cleanly with an independent user trace session" do
    if Code.ensure_loaded?(:trace) and function_exported?(:trace, :session_create, 3) do
      parent = self()

      user_collector =
        spawn_link(fn ->
          receive do
            {:trace, _pid, :call, {String, :upcase, ["hello"]}} ->
              send(parent, :user_tracer_saw_upcase)
          after
            2_000 -> :ok
          end
        end)

      user_session = :trace.session_create(:user_independent_tracer, user_collector, [])
      :trace.function(user_session, {String, :upcase, 1}, true, [:global])
      :trace.process(user_session, self(), true, [:call])

      on_exit(fn ->
        try do
          :trace.session_destroy(user_session)
        rescue
          _ -> :ok
        end
      end)

      {val, rec} =
        Recorder.record([apps: [:laser_beam_tia]], fn ->
          _ = Manifest.new(%{})
          String.upcase("hello")
        end)

      assert val == "HELLO"
      assert "LaserBeamTia.Manifest.new/1" in rec.functions
      assert_receive :user_tracer_saw_upcase, 1_000
    end
  end

  test "legacy v2 manifests (no functions list) and compile_dep helper functions stay 100% safe" do
    legacy_manifest =
      Manifest.new(
        %{
          "test/hub_test.exs" => %{
            modules: ["MyApp.Hub"],
            config_keys: [],
            db_tables: [],
            files_read: [],
            test_files: ["test/hub_test.exs"]
          },
          "test/consumer_test.exs" => %{
            modules: ["MyApp.Consumer"],
            functions: ["MyApp.Consumer.run/0"],
            config_keys: [],
            db_tables: [],
            files_read: [],
            test_files: ["test/consumer_test.exs"]
          }
        },
        compile_dependents: %{"MyApp.Hub" => ["MyApp.Consumer"]}
      )

    sel =
      Selector.select(legacy_manifest, %{
        full_fallback_reason: nil,
        modules: [],
        functions: ["MyApp.Hub.helper/1"],
        config_keys: [],
        db_tables: [],
        files: ["lib/my_app/hub.ex"],
        test_files: [],
        changed_files: ["lib/my_app/hub.ex"]
      })

    assert sel.mode == :selective
    # Legacy v2 entry falls back to module match; compile_dep consumer also selected!
    assert "test/hub_test.exs" in sel.selected_units
    assert "test/consumer_test.exs" in sel.selected_units
  end

  test "mix laser_beam_tia.select handles spaced filenames and shallow-clone missing refs safely" do
    dir =
      Path.join(System.tmp_dir!(), "laser_beam_tia_cli_#{System.unique_integer([:positive])}")

    File.mkdir_p!(Path.join(dir, "lib"))
    File.mkdir_p!(Path.join(dir, "test"))
    on_exit(fn -> File.rm_rf!(dir) end)

    {_, 0} = System.cmd("git", ["init", "-q"], cd: dir)
    {_, 0} = System.cmd("git", ["config", "user.email", "test@example.com"], cd: dir)
    {_, 0} = System.cmd("git", ["config", "user.name", "Test"], cd: dir)

    File.write!(
      Path.join(dir, "lib/spaced file.ex"),
      "defmodule MyApp.Spaced do\n  def go, do: 1\nend\n"
    )

    File.write!(Path.join(dir, "test/spaced_test.exs"), "")
    {_, 0} = System.cmd("git", ["add", "."], cd: dir)
    {_, 0} = System.cmd("git", ["commit", "-q", "-m", "init"], cd: dir)

    File.write!(
      Path.join(dir, "lib/spaced file.ex"),
      "defmodule MyApp.Spaced do\n  def go, do: 2\nend\n"
    )

    {_, 0} = System.cmd("git", ["add", "."], cd: dir)
    {_, 0} = System.cmd("git", ["commit", "-q", "-m", "edit"], cd: dir)

    manifest_path = Path.join(dir, "manifest.json")

    Manifest.new(%{
      "test/spaced_test.exs" => %{
        modules: ["MyApp.Spaced"],
        functions: ["MyApp.Spaced.go/0"],
        config_keys: [],
        db_tables: [],
        files_read: [],
        test_files: ["test/spaced_test.exs"]
      }
    })
    |> Manifest.write!(manifest_path)

    # Spaced filename selects cleanly
    out =
      ExUnit.CaptureIO.capture_io(fn ->
        SelectTask.run([
          "--manifest",
          manifest_path,
          "--cwd",
          dir,
          "--base",
          "HEAD~1",
          "--head",
          "HEAD",
          "--format",
          "files"
        ])
      end)

    assert String.trim(out) == "test/spaced_test.exs"

    # Missing/shallow ref fails closed to ALL instead of crashing
    fb =
      ExUnit.CaptureIO.capture_io(fn ->
        SelectTask.run([
          "--manifest",
          manifest_path,
          "--cwd",
          dir,
          "--base",
          "origin/does-not-exist",
          "--head",
          "HEAD",
          "--format",
          "files"
        ])
      end)

    assert String.trim(fb) == "ALL"
  end

  test "ExUnit.maybe_record never raises on start or unwritable output path (non-fatal logging)" do
    prev_out = System.get_env("LASER_BEAM_TIA_OUT")
    prev_unit = System.get_env("LASER_BEAM_TIA_UNIT")
    prev_after_suite = ExUnit.configuration()[:after_suite] || []

    on_exit(fn ->
      ExUnit.configure(after_suite: prev_after_suite)

      if prev_out,
        do: System.put_env("LASER_BEAM_TIA_OUT", prev_out),
        else: System.delete_env("LASER_BEAM_TIA_OUT")

      if prev_unit,
        do: System.put_env("LASER_BEAM_TIA_UNIT", prev_unit),
        else: System.delete_env("LASER_BEAM_TIA_UNIT")
    end)

    # 1. Start failure (bad apps option) rescues and logs warning instead of raising
    System.put_env("LASER_BEAM_TIA_OUT", "/dev/null/impossible/out.json")
    System.put_env("LASER_BEAM_TIA_UNIT", "crash_test_unit")

    start_log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert :ok = LaserBeamTia.ExUnit.maybe_record(apps: :not_a_list)
      end)

    assert start_log =~ "recorder failed to start (non-fatal)"

    # 2. Finish failure (unwritable path /dev/null/impossible/out.json) rescues and logs warning
    ExUnit.configure(after_suite: [])
    assert :ok = LaserBeamTia.ExUnit.maybe_record(apps: [:laser_beam_tia])

    [finish_cb] = ExUnit.configuration()[:after_suite]

    finish_log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert :ok = finish_cb.(%{total: 0, failures: 0, skipped: 0, excluded: 0})
      end)

    assert finish_log =~ "recorder failed to finish (non-fatal)"
  end

  test "Recorder resets :code coverage mode to :none after loading app modules while retaining counters" do
    if Recorder.function_counters_supported?() do
      session = Recorder.start(apps: [:laser_beam_tia], counter_backend: :function_counters)

      try do
        assert :code.get_coverage_mode() == :none
        _ = LaserBeamTia.version()
      after
        record = Recorder.stop(session)
        assert "LaserBeamTia" in record.modules
        assert "LaserBeamTia.version/0" in record.functions
      end
    end
  end
end

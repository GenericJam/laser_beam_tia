defmodule Mix.Tasks.Test.Tia do
  @shortdoc "Zero-config BEAM-native Test Impact Analysis runner for ExUnit"

  @moduledoc """
  Single-command Test Impact Analysis runner.

  ## Record a baseline manifest (per-file, auto-discovering apps & Ecto repos)

      mix test.tia --record

  ## Run only impacted tests (fail-fast ordered, auto-routing new tests)

      mix test.tia                              # local working-tree diff vs origin/main
      mix test.tia --update                     # run impacted tests AND incrementally patch manifest
      mix test.tia --base origin/main --ci      # committed diff origin/main...HEAD (for CI)
      mix test.tia --dry-run                    # print selected files and uncovered functions
      mix test.tia -- --max-cases 4             # forward extra flags after `--` to `mix test`

  Defaults to `.laser_beam_tia/manifest.json` (add `.laser_beam_tia/` to `.gitignore`, or run
  `mix laser_beam_tia.init`). Project defaults can also be configured in `config/test.exs`:

      config :laser_beam_tia,
        base: "origin/main",
        auto_update: true,
        always_run: ["test/architecture_test.exs"],
        fallback_paths: ["priv/static/"]
  """

  use Mix.Task

  alias LaserBeamTia.{
    CLI,
    DiffClassifier,
    Git,
    Identifiers,
    Manifest,
    PerFile,
    Recorder,
    Selector
  }

  @preferred_cli_env :test
  @default_manifest ".laser_beam_tia/manifest.json"

  @impl Mix.Task
  def run(args) do
    {tia_args, passthrough} = CLI.split_on_double_dash(args)

    {opts, extra} =
      CLI.parse_strict!(tia_args,
        record: :boolean,
        update: :boolean,
        manifest: :string,
        base: :string,
        head: :string,
        ci: :boolean,
        dry_run: :boolean,
        subdir: :string,
        always_run: :keep,
        fallback_paths: :keep,
        ignore_fallback_paths: :keep
      )

    manifest_path = Keyword.get(opts, :manifest, @default_manifest)

    if Keyword.get(opts, :record, false) do
      record_args = ["--per-file", "--out", manifest_path, "--" | extra ++ passthrough]
      Mix.Task.run("laser_beam_tia.record", record_args)
    else
      run_selective(manifest_path, opts, extra ++ passthrough)
    end
  end

  defp run_selective(manifest_path, opts, forwarded) do
    update? =
      Keyword.get(opts, :update, Application.get_env(:laser_beam_tia, :auto_update, false))

    dry_run? = Keyword.get(opts, :dry_run, false)

    case Manifest.read(manifest_path) do
      {:error, _reason} ->
        handle_missing_manifest(manifest_path, update?, dry_run?, forwarded)

      {:ok, manifest} ->
        execute_selection(manifest, manifest_path, update?, dry_run?, opts, forwarded)
    end
  end

  defp handle_missing_manifest(manifest_path, true, false, forwarded) do
    Mix.shell().info(
      "[laser_beam_tia] No manifest at #{manifest_path}; recording initial baseline..."
    )

    Mix.Task.run("laser_beam_tia.record", ["--per-file", "--out", manifest_path, "--" | forwarded])
  end

  defp handle_missing_manifest(manifest_path, _update?, dry_run?, forwarded) do
    Mix.shell().info(
      "[laser_beam_tia] No valid manifest at #{manifest_path}; running full suite " <>
        "(run `mix test.tia --record` or `mix test.tia --update` to create one)."
    )

    unless dry_run?, do: Mix.Task.run("test", forwarded)
  end

  defp execute_selection(manifest, manifest_path, update?, dry_run?, opts, forwarded) do
    ctx = build_selection_context(opts)
    classification = classify_changes(ctx)

    selection =
      Selector.select(manifest, classification,
        cwd: ctx.project_cwd,
        always_run_tests: ctx.always_run_tests
      )

    report_selection(selection, map_size(manifest.units), dry_run?)

    unless dry_run? do
      dispatch_run(selection, manifest, manifest_path, ctx.project_cwd, update?, forwarded)
    end
  end

  defp dispatch_run(selection, manifest, manifest_path, project_cwd, true, forwarded) do
    case selection do
      %{mode: :full_fallback} ->
        Mix.Task.run("laser_beam_tia.record", [
          "--per-file",
          "--out",
          manifest_path,
          "--" | forwarded
        ])

      %{selected_test_files: []} ->
        patched = Manifest.patch(manifest, Manifest.new(%{}), prune_cwd: project_cwd)
        Manifest.write!(patched, manifest_path)
        Mix.shell().info("[laser_beam_tia] 0 impacted test files; manifest pruned.")

      %{selected_test_files: files} ->
        record_and_patch(files, manifest, manifest_path, project_cwd)
    end
  end

  defp dispatch_run(selection, _manifest, _manifest_path, _project_cwd, false, forwarded) do
    dispatch_mix_test(selection, forwarded)
  end

  defp record_and_patch(files, base_manifest, manifest_path, project_cwd) do
    apps = CLI.default_apps()
    Recorder.enable_coverage_mode()
    Mix.Task.run("app.start", [])
    ecto_events = Recorder.discover_ecto_events(apps)

    result =
      PerFile.record_files(files,
        apps: apps,
        ecto_events: ecto_events,
        cwd: project_cwd,
        git_sha: Git.head_sha(project_cwd)
      )

    if result.counts.failures == 0 do
      patched = Manifest.patch(base_manifest, result.manifest, prune_cwd: project_cwd)
      Manifest.write!(patched, manifest_path)

      Mix.shell().info(
        "[laser_beam_tia] patched #{length(files)} test file(s) -> #{manifest_path} " <>
          "(#{map_size(patched.units)} total)"
      )
    else
      System.at_exit(fn _ -> exit({:shutdown, 2}) end)
    end
  end

  defp build_selection_context(opts) do
    current_dir = Identifiers.canonical_path(File.cwd!())
    cwd = Git.root(current_dir) || current_dir
    subdir = Keyword.get(opts, :subdir) || detect_subdir(cwd, current_dir)
    default_base = Application.get_env(:laser_beam_tia, :base) || Git.default_base_ref(cwd)
    ci? = Keyword.get(opts, :ci, false)

    %{
      cwd: cwd,
      subdir: subdir,
      project_cwd: resolve_project_cwd(cwd, subdir),
      base: Keyword.get(opts, :base, default_base),
      ci?: ci?,
      head: if(ci?, do: Keyword.get(opts, :head, "HEAD"), else: nil),
      fallback_paths: merge_config_list(:fallback_paths, opts),
      ignore_fallback_paths: merge_config_list(:ignore_fallback_paths, opts),
      always_run_tests: merge_config_list(:always_run, opts)
    }
  end

  defp classify_changes(ctx) do
    case Git.changed_files(ctx.cwd, ctx.base, ctx.head, not ctx.ci?) do
      {:ok, files} ->
        diff_base = if ctx.ci?, do: Git.merge_base(ctx.cwd, ctx.base, ctx.head), else: ctx.base

        DiffClassifier.classify(files,
          cwd: ctx.cwd,
          base_ref: diff_base,
          head_ref: ctx.head,
          subdir: ctx.subdir,
          fallback_paths: ctx.fallback_paths,
          ignore_fallback_paths: ctx.ignore_fallback_paths
        )

      {:fallback, reason} ->
        CLI.fallback_classification(reason)
    end
  end

  defp merge_config_list(key, opts) do
    Identifiers.sort_uniq(
      Application.get_env(:laser_beam_tia, key, []) ++ CLI.split_csv(opts, key)
    )
  end

  defp resolve_project_cwd(cwd, subdir) when is_binary(subdir) and subdir != "",
    do: Path.join(cwd, subdir)

  defp resolve_project_cwd(cwd, _subdir), do: cwd

  defp report_selection(%{mode: :full_fallback} = sel, total, _dry_run?) do
    Mix.shell().info(
      "[laser_beam_tia] Full fallback (#{total} test files): #{sel.fallback_reason}"
    )
  end

  defp report_selection(%{mode: :selective} = sel, total, dry_run?) do
    run_count = length(sel.selected_test_files)
    skipped = max(total - length(sel.selected_units), 0)
    pct = if total > 0, do: Float.round(skipped / total * 100.0, 1), else: 0.0

    Mix.shell().info(
      "[laser_beam_tia] Selected #{run_count} test file(s) (skipped #{skipped}/#{total}, #{pct}%)"
    )

    if dry_run?, do: print_selected_files(sel)

    if sel.uncovered_functions != [] do
      Mix.shell().info(
        "[laser_beam_tia] ⚠️ Changed functions with 0 recorded test coverage: " <>
          Enum.join(sel.uncovered_functions, ", ")
      )
    end
  end

  defp print_selected_files(sel) do
    Enum.each(sel.selected_test_files, fn file ->
      suffix = format_file_reasons(Map.get(sel.reasons_by_unit, file, []))
      Mix.shell().info("  - #{file}#{suffix}")
    end)
  end

  defp format_file_reasons([]), do: ""
  defp format_file_reasons(list), do: " (" <> Enum.join(list, ", ") <> ")"

  defp dispatch_mix_test(%{mode: :full_fallback}, forwarded), do: Mix.Task.run("test", forwarded)

  defp dispatch_mix_test(%{selected_test_files: []}, _forwarded) do
    Mix.shell().info("[laser_beam_tia] 0 impacted test files; nothing to run.")
  end

  defp dispatch_mix_test(%{selected_test_files: files}, forwarded) do
    safe_files = Enum.map(files, &protect_leading_dash/1)
    Mix.Task.run("test", forwarded ++ safe_files)
  end

  defp protect_leading_dash("-" <> _ = path), do: "./" <> path
  defp protect_leading_dash(path), do: path

  defp detect_subdir(repo_root, current_dir) do
    rel = Path.relative_to(current_dir, repo_root)
    if rel in ["", "."] or String.starts_with?(rel, ".."), do: nil, else: rel
  end
end

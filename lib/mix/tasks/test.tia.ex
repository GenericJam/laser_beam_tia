defmodule Mix.Tasks.Test.Tia do
  @shortdoc "Zero-config BEAM-native Test Impact Analysis runner for ExUnit"

  @moduledoc """
  Single-command Test Impact Analysis runner.

  ## Record a baseline manifest (per-file, auto-discovering apps & Ecto repos)

      mix test.tia --record

  ## Run only impacted tests (fail-fast ordered, auto-routing new tests)

      mix test.tia                              # local working-tree diff vs origin/main
      mix test.tia --base origin/main --ci      # committed diff origin/main...HEAD (for CI)
      mix test.tia --dry-run                    # print selected files and uncovered functions
      mix test.tia -- --max-cases 4             # forward extra flags after `--` to `mix test`

  Defaults to `.laser_beam_tia/manifest.json` (override with `--manifest <path>`). If no
  manifest exists yet, fails closed to running the full `mix test` suite.
  """

  use Mix.Task

  alias LaserBeamTia.{DiffClassifier, Manifest, Selector}
  alias Mix.Tasks.LaserBeamTia.Record, as: RecordTask
  alias Mix.Tasks.Test, as: MixTest

  @preferred_cli_env :test
  @default_manifest ".laser_beam_tia/manifest.json"

  @impl Mix.Task
  def run(args) do
    {tia_args, passthrough} = split_on_double_dash(args)

    {opts, extra, _invalid} =
      OptionParser.parse(tia_args,
        strict: [
          record: :boolean,
          manifest: :string,
          base: :string,
          head: :string,
          ci: :boolean,
          dry_run: :boolean,
          subdir: :string,
          always_run: :keep,
          fallback_paths: :keep
        ]
      )

    manifest_path = Keyword.get(opts, :manifest, @default_manifest)

    if Keyword.get(opts, :record, false) do
      record_args = ["--per-file", "--out", manifest_path, "--" | extra ++ passthrough]
      RecordTask.run(record_args)
    else
      run_selective(manifest_path, opts, extra ++ passthrough)
    end
  end

  defp run_selective(manifest_path, opts, forwarded) do
    case Manifest.read(manifest_path) do
      {:error, _reason} ->
        Mix.shell().info(
          "[laser_beam_tia] No manifest at #{manifest_path}; running full suite (run `mix test.tia --record` to create one)."
        )

        unless Keyword.get(opts, :dry_run, false), do: MixTest.run(forwarded)

      {:ok, manifest} ->
        execute_selection(manifest, opts, forwarded)
    end
  end

  defp execute_selection(manifest, opts, forwarded) do
    cwd = git_root() || File.cwd!()
    subdir = Keyword.get(opts, :subdir) || detect_subdir(cwd, File.cwd!())
    base = Keyword.get(opts, :base, "origin/main")
    ci? = Keyword.get(opts, :ci, false)
    head = if ci?, do: Keyword.get(opts, :head, "HEAD"), else: nil

    classification =
      case collect_changed_files(cwd, base, head, not ci?) do
        {:ok, files} ->
          DiffClassifier.classify(files,
            cwd: cwd,
            base_ref: base,
            head_ref: head,
            subdir: subdir,
            fallback_paths: split_csv(opts, :fallback_paths)
          )

        {:fallback, reason} ->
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

    project_cwd = if is_binary(subdir) and subdir != "", do: Path.join(cwd, subdir), else: cwd

    selection =
      Selector.select(manifest, classification,
        cwd: project_cwd,
        always_run_tests: split_csv(opts, :always_run)
      )

    report_selection(selection, map_size(manifest.units))

    unless Keyword.get(opts, :dry_run, false) do
      dispatch_mix_test(selection, forwarded)
    end
  end

  defp report_selection(%{mode: :full_fallback} = sel, total) do
    Mix.shell().info(
      "[laser_beam_tia] Full fallback (#{total} test files): #{sel.fallback_reason}"
    )
  end

  defp report_selection(%{mode: :selective} = sel, total) do
    run_count = length(sel.selected_test_files)
    skipped = max(total - length(sel.selected_units), 0)
    pct = if total > 0, do: Float.round(skipped / total * 100.0, 1), else: 0.0

    Mix.shell().info(
      "[laser_beam_tia] Selected #{run_count} test file(s) (skipped #{skipped}/#{total}, #{pct}%)"
    )

    if sel.uncovered_functions != [] do
      Mix.shell().info(
        "[laser_beam_tia] ⚠️ Changed functions with 0 recorded test coverage: " <>
          Enum.join(sel.uncovered_functions, ", ")
      )
    end
  end

  defp dispatch_mix_test(%{mode: :full_fallback}, forwarded), do: MixTest.run(forwarded)

  defp dispatch_mix_test(%{selected_test_files: []}, _forwarded) do
    Mix.shell().info("[laser_beam_tia] 0 impacted test files; nothing to run.")
  end

  defp dispatch_mix_test(%{selected_test_files: files}, forwarded) do
    MixTest.run(forwarded ++ files)
  end

  defp collect_changed_files(cwd, base, _head, true) do
    with {diff_out, 0} <-
           System.cmd("git", ["diff", "--name-only", "--no-renames", "-z", base],
             cd: cwd,
             stderr_to_stdout: true
           ),
         {untracked_out, 0} <-
           System.cmd("git", ["ls-files", "--others", "--exclude-standard", "-z"],
             cd: cwd,
             stderr_to_stdout: true
           ) do
      {:ok, (split_nul(diff_out) ++ split_nul(untracked_out)) |> Enum.uniq() |> Enum.sort()}
    else
      {_out, code} -> {:fallback, "git diff failed against #{base} (exit #{code})"}
    end
  end

  defp collect_changed_files(cwd, base, head, false) do
    case System.cmd("git", ["diff", "--name-only", "--no-renames", "-z", "#{base}...#{head}"],
           cd: cwd,
           stderr_to_stdout: true
         ) do
      {diff_out, 0} -> {:ok, diff_out |> split_nul() |> Enum.uniq() |> Enum.sort()}
      {_out, code} -> {:fallback, "git diff #{base}...#{head} failed (exit #{code})"}
    end
  end

  defp git_root do
    case System.cmd("git", ["rev-parse", "--show-toplevel"], stderr_to_stdout: true) do
      {root, 0} -> String.trim(root)
      _ -> nil
    end
  end

  defp detect_subdir(repo_root, current_dir) do
    rel = Path.relative_to(current_dir, repo_root)
    if rel in ["", "."] or String.starts_with?(rel, ".."), do: nil, else: rel
  end

  defp split_csv(opts, key) do
    opts
    |> Keyword.get_values(key)
    |> Enum.flat_map(&String.split(&1, ",", trim: true))
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp split_on_double_dash(args) do
    case Enum.split_while(args, &(&1 != "--")) do
      {left, ["--" | right]} -> {left, right}
      {left, []} -> {left, []}
    end
  end

  defp split_nul(raw), do: String.split(raw, <<0>>, trim: true)
end

defmodule Mix.Tasks.LaserBeamTia.Select do
  @shortdoc "Selects test units or files impacted by a git diff using a LaserBeamTia manifest"

  @moduledoc """
  Classifies `git diff --name-only --no-renames <base>...<head>` (or uncommitted + untracked
  changes when `--working-tree` is passed) via `LaserBeamTia.DiffClassifier` and selects affected
  units and concrete test files from a merged `LaserBeamTia.Manifest`.

  ## Usage

      mix laser_beam_tia.select --manifest tia-manifest.json --base origin/main --format markdown
      mix laser_beam_tia.select --manifest tia-manifest.json --base origin/main --format json
      mix laser_beam_tia.select --manifest tia-manifest.json --base origin/main --format files

      # Monorepo subdirectory + local pre-push mode with always-run invariant tests:
      mix laser_beam_tia.select --manifest tia-manifest.json --cwd /repo --subdir apps/my_app \\
        --base origin/main --working-tree --always-run test/architecture_test.exs --format files
  """

  use Mix.Task

  alias LaserBeamTia.{CLI, DiffClassifier, Git, Identifiers, Manifest, Selector}

  @preferred_cli_env :test

  @impl Mix.Task
  def run(args) do
    {opts, _rest} =
      CLI.parse_strict!(args,
        manifest: :string,
        base: :string,
        head: :string,
        cwd: :string,
        subdir: :string,
        working_tree: :boolean,
        format: :string,
        failed_units: :string,
        fallback_token: :string,
        fallback_paths: :keep,
        always_run: :keep
      )

    manifest_path = Keyword.get(opts, :manifest) || Mix.raise("--manifest is required")
    base = Keyword.get(opts, :base, "origin/main")
    working_tree? = Keyword.get(opts, :working_tree, false)
    head = if working_tree?, do: nil, else: Keyword.get(opts, :head, "HEAD")
    cwd = opts |> Keyword.get(:cwd, File.cwd!()) |> Identifiers.canonical_path()
    subdir = Keyword.get(opts, :subdir)
    format = Keyword.get(opts, :format, "markdown")
    fallback_token = Keyword.get(opts, :fallback_token, "ALL")

    fallback_paths = CLI.split_csv(opts, :fallback_paths)
    always_run_tests = CLI.split_csv(opts, :always_run)

    failed_units =
      opts
      |> Keyword.get(:failed_units, "")
      |> String.split(",", trim: true)
      |> Enum.map(&String.trim/1)

    manifest = read_manifest!(manifest_path)

    classification =
      case Git.changed_files(cwd, base, head, working_tree?) do
        {:ok, changed_files} ->
          # In three-dot `base...head` mode, read before-blobs from `merge-base(base, head)`
          # so edits merged onto `base` after branching do not pollute the PR diff.
          diff_base = if working_tree?, do: base, else: Git.merge_base(cwd, base, head)

          DiffClassifier.classify(changed_files,
            cwd: cwd,
            base_ref: diff_base,
            head_ref: head,
            subdir: subdir,
            fallback_paths: fallback_paths
          )

        {:fallback, reason} ->
          CLI.fallback_classification(reason)
      end

    selection =
      Selector.select(manifest, classification,
        cwd: resolve_project_cwd(cwd, subdir),
        always_run_tests: always_run_tests
      )

    IO.puts(format_output(format, selection, failed_units, fallback_token))
  end

  defp read_manifest!(manifest_path) do
    case Manifest.read(manifest_path) do
      {:ok, m} -> m
      {:error, reason} -> Mix.raise("cannot read manifest #{manifest_path}: #{inspect(reason)}")
    end
  end

  defp resolve_project_cwd(cwd, subdir) when is_binary(subdir) and subdir != "",
    do: Path.join(cwd, subdir)

  defp resolve_project_cwd(cwd, _subdir), do: cwd

  defp format_output("json", selection, _failed_units, _fallback_token),
    do: Selector.to_json(selection)

  defp format_output("markdown", selection, failed_units, _fallback_token),
    do: Selector.format_markdown(selection, failed_units: failed_units)

  defp format_output("files", selection, _failed_units, fallback_token),
    do: Selector.format_files(selection, fallback_token: fallback_token)

  defp format_output(other, _selection, _failed_units, _fallback_token),
    do: Mix.raise("unknown --format #{other}; expected markdown, json, or files")
end

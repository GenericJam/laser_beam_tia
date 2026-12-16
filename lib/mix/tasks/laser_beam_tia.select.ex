defmodule Mix.Tasks.LaserBeamTia.Select do
  @shortdoc "Selects test units or files impacted by a git diff using a LaserBeamTia manifest"

  @moduledoc """
  Classifies `git diff --name-only --no-renames <base>...<head>` (or uncommitted + untracked
  changes when `--working-tree` is passed) via `LaserBeamTia.DiffClassifier` and selects affected
  units and concrete test files from a merged `LaserBeamTia.Manifest`.

  Also reads optional project defaults from `config :laser_beam_tia` (`:base`, `:always_run`,
  `:fallback_paths`, `:ignore_fallback_paths`).

  ## Usage

      mix laser_beam_tia.select --manifest tia-manifest.json --base origin/main --format markdown
      mix laser_beam_tia.select --manifest tia-manifest.json --base origin/main --format json
      mix laser_beam_tia.select --manifest tia-manifest.json --base origin/main --format files

      # Single-pass CI mode: emit file list to stdout AND Markdown summary to GitHub Step Summary,
      # failing closed to `ALL` if the cached manifest is missing or corrupt:
      mix laser_beam_tia.select --manifest .laser_beam_tia/manifest.json --fail-closed \\
        --base origin/main --summary-out "$GITHUB_STEP_SUMMARY" --format files

      # Self-healing post-merge mode: diff from `manifest.git_sha` to `HEAD`:
      mix laser_beam_tia.select --manifest .laser_beam_tia/manifest.json --fail-closed \\
        --base-from-manifest --head HEAD --format files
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
        base_from_manifest: :boolean,
        head: :string,
        cwd: :string,
        subdir: :string,
        working_tree: :boolean,
        format: :string,
        summary_out: :string,
        fail_closed: :boolean,
        failed_units: :string,
        fallback_token: :string,
        fallback_paths: :keep,
        ignore_fallback_paths: :keep,
        always_run: :keep
      )

    manifest_path = Keyword.get(opts, :manifest) || Mix.raise("--manifest is required")
    cwd = opts |> Keyword.get(:cwd, File.cwd!()) |> Identifiers.canonical_path()
    format = Keyword.get(opts, :format, "markdown")
    fallback_token = Keyword.get(opts, :fallback_token, "ALL")
    summary_out = Keyword.get(opts, :summary_out)
    failed_units = parse_failed_units(opts)

    case read_manifest(manifest_path, Keyword.get(opts, :fail_closed, false)) do
      {:ok, manifest} ->
        selection = compute_selection(manifest, cwd, opts)
        maybe_write_summary(summary_out, selection, failed_units)
        IO.puts(format_output(format, selection, failed_units, fallback_token))

      {:fallback, reason} ->
        selection =
          Selector.select(Manifest.new(%{}), CLI.fallback_classification(reason))

        maybe_write_summary(summary_out, selection, failed_units)
        IO.puts(format_output(format, selection, failed_units, fallback_token))
    end
  end

  defp compute_selection(manifest, cwd, opts) do
    working_tree? = Keyword.get(opts, :working_tree, false)
    head = if working_tree?, do: nil, else: Keyword.get(opts, :head, "HEAD")
    subdir = Keyword.get(opts, :subdir)
    base = resolve_base(manifest, cwd, opts)

    fallback_paths =
      Identifiers.sort_uniq(
        Application.get_env(:laser_beam_tia, :fallback_paths, []) ++
          CLI.split_csv(opts, :fallback_paths)
      )

    ignore_fallback_paths =
      Identifiers.sort_uniq(
        Application.get_env(:laser_beam_tia, :ignore_fallback_paths, []) ++
          CLI.split_csv(opts, :ignore_fallback_paths)
      )

    always_run_tests =
      Identifiers.sort_uniq(
        Application.get_env(:laser_beam_tia, :always_run, []) ++
          CLI.split_csv(opts, :always_run)
      )

    classification =
      classify_git_diff(
        cwd,
        base,
        head,
        working_tree?,
        subdir,
        fallback_paths,
        ignore_fallback_paths
      )

    Selector.select(manifest, classification,
      cwd: resolve_project_cwd(cwd, subdir),
      always_run_tests: always_run_tests
    )
  end

  defp resolve_base(manifest, cwd, opts) do
    cond do
      Keyword.get(opts, :base_from_manifest, false) and is_binary(manifest.git_sha) and
          manifest.git_sha != "" ->
        manifest.git_sha

      is_binary(Keyword.get(opts, :base)) ->
        Keyword.fetch!(opts, :base)

      true ->
        Application.get_env(:laser_beam_tia, :base) || Git.default_base_ref(cwd)
    end
  end

  defp classify_git_diff(
         cwd,
         base,
         head,
         working_tree?,
         subdir,
         fallback_paths,
         ignore_fallback_paths
       ) do
    case Git.changed_files(cwd, base, head, working_tree?) do
      {:ok, changed_files} ->
        diff_base = if working_tree?, do: base, else: Git.merge_base(cwd, base, head)

        DiffClassifier.classify(changed_files,
          cwd: cwd,
          base_ref: diff_base,
          head_ref: head,
          subdir: subdir,
          fallback_paths: fallback_paths,
          ignore_fallback_paths: ignore_fallback_paths
        )

      {:fallback, reason} ->
        CLI.fallback_classification(reason)
    end
  end

  defp read_manifest(manifest_path, fail_closed?) do
    case Manifest.read(manifest_path) do
      {:ok, m} ->
        {:ok, m}

      {:error, reason} when fail_closed? ->
        {:fallback, "manifest unreadable (#{manifest_path}: #{inspect(reason)})"}

      {:error, reason} ->
        Mix.raise("cannot read manifest #{manifest_path}: #{inspect(reason)}")
    end
  end

  defp maybe_write_summary(nil, _selection, _failed_units), do: :ok
  defp maybe_write_summary("", _selection, _failed_units), do: :ok

  defp maybe_write_summary(path, selection, failed_units) when is_binary(path) do
    path |> Path.dirname() |> File.mkdir_p!()
    md = Selector.format_markdown(selection, failed_units: failed_units)
    File.write!(path, md <> "\n", [:append])
  end

  defp parse_failed_units(opts) do
    opts
    |> Keyword.get(:failed_units, "")
    |> String.split(",", trim: true)
    |> Enum.map(&String.trim/1)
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

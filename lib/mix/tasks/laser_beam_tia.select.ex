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

      # Monorepo subdirectory + local pre-push mode with always-run ratchet tests:
      mix laser_beam_tia.select --manifest tia-manifest.json --cwd /repo --subdir apps/engine \\
        --base origin/main --working-tree --always-run test/tenancy_net_test.exs --format files
  """

  use Mix.Task

  alias LaserBeamTia.{DiffClassifier, Manifest, Selector}

  @impl Mix.Task
  def run(args) do
    {opts, _rest, _invalid} =
      OptionParser.parse(args,
        strict: [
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
        ]
      )

    manifest_path = Keyword.get(opts, :manifest) || Mix.raise("--manifest is required")
    base = Keyword.get(opts, :base, "origin/main")
    working_tree? = Keyword.get(opts, :working_tree, false)
    head = if working_tree?, do: nil, else: Keyword.get(opts, :head, "HEAD")
    cwd = Keyword.get(opts, :cwd, File.cwd!())
    subdir = Keyword.get(opts, :subdir)
    format = Keyword.get(opts, :format, "markdown")
    fallback_token = Keyword.get(opts, :fallback_token, "ALL")

    fallback_paths = split_csv_values(opts, :fallback_paths)
    always_run_tests = split_csv_values(opts, :always_run)

    failed_units =
      opts
      |> Keyword.get(:failed_units, "")
      |> String.split(",", trim: true)
      |> Enum.map(&String.trim/1)

    manifest = read_manifest!(manifest_path)

    classification =
      case collect_changed_files(cwd, base, head, working_tree?) do
        {:ok, changed_files} ->
          DiffClassifier.classify(changed_files,
            cwd: cwd,
            base_ref: base,
            head_ref: head,
            subdir: subdir,
            fallback_paths: fallback_paths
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
      files =
        (split_nul(diff_out) ++ split_nul(untracked_out))
        |> Enum.uniq()
        |> Enum.sort()

      {:ok, files}
    else
      {_out, code} ->
        {:fallback,
         "git diff failed against #{base} (exit #{code}; shallow clone or missing ref?)"}
    end
  end

  defp collect_changed_files(cwd, base, head, false) do
    case System.cmd("git", ["diff", "--name-only", "--no-renames", "-z", "#{base}...#{head}"],
           cd: cwd,
           stderr_to_stdout: true
         ) do
      {diff_out, 0} ->
        {:ok, diff_out |> split_nul() |> Enum.uniq() |> Enum.sort()}

      {_out, code} ->
        {:fallback,
         "git diff #{base}...#{head} failed (exit #{code}; shallow clone with fetch-depth: 1?)"}
    end
  end

  defp split_nul(raw), do: String.split(raw, <<0>>, trim: true)

  defp split_csv_values(opts, key) do
    opts
    |> Keyword.get_values(key)
    |> Enum.flat_map(&String.split(&1, ",", trim: true))
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end
end

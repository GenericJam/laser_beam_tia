defmodule Mix.Tasks.LaserBeamTia.Init do
  @shortdoc "Drop-in setup for LaserBeamTia (.gitignore + optional self-updating CI workflow)"

  @moduledoc """
  Sets up `LaserBeamTia` in a single command:

  1. Adds `.laser_beam_tia/` to `.gitignore` (idempotent).
  2. With `--ci github`, generates `.github/workflows/laser_beam_tia.yml` with:
     - **Pull requests:** single-machine selective execution (fails closed to full `mix test` if
       no manifest exists yet, the cached manifest is corrupt, or a repo-wide file changed) +
       single-pass Markdown Step Summary report.
     - **Merges to base branch:** serialized (`concurrency: cancel-in-progress: false`) incremental
       post-merge patch that diffs from `manifest.git_sha` (automatically healing any previously
       failed/skipped merge), records only impacted files via `--files-from` (immune to `ARG_MAX`
       and spaces), patches with `--prune-missing`, and saves to a unique cache key.
     - **Auto-detected Postgres / Ecto setup:** automatically adds a `postgres:17` service and
       `mix ecto.create --quiet && mix ecto.migrate --quiet` when `ecto_sql` or `ash_postgres`
       is detected in `mix.exs` (override with `--postgres` / `--no-postgres`).
     - **Configurable clean full rebuild:** `--rebuild-schedule weekly` (default, Sunday off-minute
       cron `23 8 * * 0` so GitHub does not drop top-of-hour `:00` jobs), `nightly` (`23 8 * * *`),
       or `off` (manual `workflow_dispatch` only).

  ## Usage

      mix laser_beam_tia.init
      mix laser_beam_tia.init --ci github
      mix laser_beam_tia.init --ci github --rebuild-schedule nightly --always-run test/arch_test.exs
      mix laser_beam_tia.init --ci github --dry-run
  """

  use Mix.Task

  alias LaserBeamTia.CLI

  @gitignore_entry ".laser_beam_tia/"
  @workflow_rel_path ".github/workflows/laser_beam_tia.yml"

  @impl Mix.Task
  def run(args) do
    {opts, _rest} =
      CLI.parse_strict!(args,
        ci: :string,
        rebuild_schedule: :string,
        base: :string,
        always_run: :keep,
        postgres: :boolean,
        elixir: :string,
        otp: :string,
        cwd: :string,
        dry_run: :boolean,
        force: :boolean
      )

    cwd = Keyword.get(opts, :cwd, File.cwd!())
    dry_run? = Keyword.get(opts, :dry_run, false)
    force? = Keyword.get(opts, :force, false)
    ci = Keyword.get(opts, :ci)
    schedule = validate_schedule!(Keyword.get(opts, :rebuild_schedule, "weekly"))

    ensure_gitignore(cwd, dry_run?)
    maybe_write_ci(ci, cwd, opts, schedule, dry_run?, force?)
    print_next_steps(ci, schedule)
  end

  defp ensure_gitignore(cwd, dry_run?) do
    path = Path.join(cwd, ".gitignore")
    existing = if File.regular?(path), do: File.read!(path), else: ""
    lines = String.split(existing, ~r/\r?\n/)

    if Enum.any?(lines, &(String.trim(&1) == @gitignore_entry)) do
      Mix.shell().info("[laser_beam_tia] .gitignore already ignores #{@gitignore_entry}")
    else
      updated = append_gitignore_line(existing)

      if dry_run? do
        Mix.shell().info("[laser_beam_tia] [dry-run] would add #{@gitignore_entry} to #{path}")
      else
        File.write!(path, updated)
        Mix.shell().info("[laser_beam_tia] added #{@gitignore_entry} to .gitignore")
      end
    end
  end

  defp append_gitignore_line(""), do: "# LaserBeamTia local index\n#{@gitignore_entry}\n"

  defp append_gitignore_line(existing) do
    sep = if String.ends_with?(existing, "\n"), do: "\n", else: "\n\n"
    existing <> sep <> "# LaserBeamTia local index\n#{@gitignore_entry}\n"
  end

  defp maybe_write_ci(nil, _cwd, _opts, _schedule, _dry_run?, _force?), do: :ok

  defp maybe_write_ci("github", cwd, opts, schedule, dry_run?, force?) do
    target = Path.join(cwd, @workflow_rel_path)
    yaml = render_github_workflow(cwd, opts, schedule)

    cond do
      File.regular?(target) and not force? ->
        Mix.shell().info(
          "[laser_beam_tia] #{@workflow_rel_path} already exists (pass --force to overwrite)"
        )

      dry_run? ->
        Mix.shell().info("[laser_beam_tia] [dry-run] would write #{@workflow_rel_path}:\n")
        Mix.shell().info(yaml)

      true ->
        target |> Path.dirname() |> File.mkdir_p!()
        File.write!(target, yaml)
        Mix.shell().info("[laser_beam_tia] wrote #{@workflow_rel_path} (rebuild: #{schedule})")
    end
  end

  defp maybe_write_ci(other, _cwd, _opts, _schedule, _dry_run?, _force?) do
    Mix.raise("unsupported --ci provider #{inspect(other)}; supported: github")
  end

  defp validate_schedule!(val) when val in ["weekly", "nightly", "off"], do: val

  defp validate_schedule!(other) do
    Mix.raise("invalid --rebuild-schedule #{inspect(other)}; expected weekly, nightly, or off")
  end

  defp detect_postgres?(cwd, opts) do
    case Keyword.fetch(opts, :postgres) do
      {:ok, explicit} ->
        explicit

      :error ->
        mix_exs = Path.join(cwd, "mix.exs")

        if File.regular?(mix_exs) do
          src = File.read!(mix_exs)
          String.contains?(src, ":ecto_sql") or String.contains?(src, ":ash_postgres")
        else
          false
        end
    end
  end

  defp render_github_workflow(cwd, opts, schedule) do
    base = Keyword.get(opts, :base, "main")
    elixir = Keyword.get(opts, :elixir, System.version())
    otp = Keyword.get(opts, :otp, :erlang.system_info(:otp_release) |> List.to_string())
    always_run = CLI.split_csv(opts, :always_run)
    postgres? = detect_postgres?(cwd, opts)

    always_flag =
      if always_run == [],
        do: "",
        else: " \\\n            --always-run \"#{Enum.join(always_run, ",")}\""

    schedule_block = render_schedule_block(schedule)
    postgres_service = render_postgres_service(postgres?)
    db_setup_step = render_db_setup_step(postgres?)
    cache_prefix = "laser-beam-tia-v3-${{ runner.os }}-#{elixir}-#{otp}-#{base}"

    """
    name: LaserBeamTia

    on:
      pull_request:
        branches: [#{base}]
      push:
        branches: [#{base}]
      workflow_dispatch:
    #{schedule_block}
    permissions:
      contents: read

    # Cancel superseded PR runs; serialize base-branch pushes so incremental manifest patches never race.
    concurrency:
      group: laser-beam-tia-${{ github.event_name == 'pull_request' && github.ref || '#{base}' }}
      cancel-in-progress: ${{ github.event_name == 'pull_request' }}

    jobs:
      test:
        name: Selective tests (PR) / Incremental index patch (#{base})
        runs-on: ubuntu-latest
    #{postgres_service}    env:
          MIX_ENV: test
        steps:
          - uses: actions/checkout@v4
            with:
              fetch-depth: 0
          - uses: erlef/setup-beam@v1
            with:
              elixir-version: "#{elixir}"
              otp-version: "#{otp}"
          - uses: actions/cache@v4
            with:
              path: |
                deps
                _build
              key: mix-tia-${{ runner.os }}-#{elixir}-#{otp}-${{ hashFiles('mix.lock') }}
              restore-keys: |
                mix-tia-${{ runner.os }}-#{elixir}-#{otp}-
          - name: Compile
            run: |
              mix deps.get
              mix compile
    #{db_setup_step}      - name: Restore LaserBeamTia manifest
            uses: actions/cache/restore@v4
            with:
              path: .laser_beam_tia/manifest.json
              key: #{cache_prefix}-${{ github.sha }}-${{ github.run_id }}
              restore-keys: |
                #{cache_prefix}-
          - name: Run impacted tests on PR (single machine)
            if: github.event_name == 'pull_request'
            run: |
              set -euo pipefail
              mkdir -p .laser_beam_tia
              mix laser_beam_tia.select \\
                --manifest .laser_beam_tia/manifest.json \\
                --fail-closed \\
                --base "origin/${{ github.base_ref }}"#{always_flag} \\
                --summary-out "${GITHUB_STEP_SUMMARY}" \\
                --format files > .laser_beam_tia/selected.txt
              if grep -qx "ALL" .laser_beam_tia/selected.txt; then
                mix test
              elif [[ -s .laser_beam_tia/selected.txt ]]; then
                mapfile -t selected_files < .laser_beam_tia/selected.txt
                mix test "${selected_files[@]}"
              else
                echo "No impacted tests."
              fi
          - name: Refresh LaserBeamTia manifest on #{base} (incremental patch or full rebuild)
            if: github.ref == 'refs/heads/#{base}' && github.event_name != 'pull_request'
            run: |
              set -euo pipefail
              mkdir -p .laser_beam_tia
              full_rebuild=false
              if [[ "${GITHUB_EVENT_NAME}" == "schedule" || "${GITHUB_EVENT_NAME}" == "workflow_dispatch" || ! -f .laser_beam_tia/manifest.json ]]; then
                full_rebuild=true
              fi
              if [[ "${full_rebuild}" == "true" ]]; then
                mix laser_beam_tia.record --per-file --no-deps-check --no-compile --out .laser_beam_tia/manifest.json
              else
                mix laser_beam_tia.select \\
                  --manifest .laser_beam_tia/manifest.json \\
                  --fail-closed \\
                  --base-from-manifest \\
                  --head "${GITHUB_SHA}"#{always_flag} \\
                  --format files > .laser_beam_tia/selected.txt
                if grep -qx "ALL" .laser_beam_tia/selected.txt; then
                  mix laser_beam_tia.record --per-file --no-deps-check --no-compile --out .laser_beam_tia/manifest.json
                elif [[ -s .laser_beam_tia/selected.txt ]]; then
                  mix laser_beam_tia.record --per-file --no-deps-check --no-compile \\
                    --files-from .laser_beam_tia/selected.txt \\
                    --out .laser_beam_tia/delta.json
                  mix laser_beam_tia.merge --patch \\
                    --base .laser_beam_tia/manifest.json \\
                    --prune-missing \\
                    --git-sha "${GITHUB_SHA}" \\
                    --out .laser_beam_tia/manifest.json \\
                    .laser_beam_tia/delta.json
                else
                  mix laser_beam_tia.merge --patch \\
                    --base .laser_beam_tia/manifest.json \\
                    --prune-missing \\
                    --git-sha "${GITHUB_SHA}" \\
                    --out .laser_beam_tia/manifest.json
                fi
              fi
          - name: Save refreshed LaserBeamTia manifest
            if: github.ref == 'refs/heads/#{base}' && github.event_name != 'pull_request'
            uses: actions/cache/save@v4
            with:
              path: .laser_beam_tia/manifest.json
              key: #{cache_prefix}-${{ github.sha }}-${{ github.run_id }}-${{ github.run_attempt }}
    """
  end

  defp render_postgres_service(false), do: ""

  defp render_postgres_service(true) do
    """
        services:
          postgres:
            image: postgres:17
            env:
              POSTGRES_USER: postgres
              POSTGRES_PASSWORD: postgres
              POSTGRES_DB: postgres
            ports:
              - 5432:5432
            options: >-
              --health-cmd pg_isready
              --health-interval 10s
              --health-timeout 5s
              --health-retries 5
    """
  end

  defp render_db_setup_step(false), do: ""

  defp render_db_setup_step(true) do
    """
          - name: Prepare test database
            run: |
              mix ecto.create --quiet
              mix ecto.migrate --quiet
    """
  end

  defp render_schedule_block("weekly") do
    "  schedule:\n    # Weekly full clean rebuild (Sunday 08:23 UTC; off-minute avoids GitHub :00 drops).\n    - cron: \"23 8 * * 0\"\n"
  end

  defp render_schedule_block("nightly") do
    "  schedule:\n    # Nightly full clean rebuild (08:23 UTC; off-minute avoids GitHub :00 drops).\n    - cron: \"23 8 * * *\"\n"
  end

  defp render_schedule_block("off"), do: ""

  defp print_next_steps(ci, schedule) do
    Mix.shell().info("""

    Next steps:
      1. Record your initial local index once:
           mix test.tia --update
      2. Run impacted tests automatically while coding:
           mix test.tia --update
    #{if ci == "github", do: "  3. Commit #{@workflow_rel_path} (incremental patch on merge + #{schedule} clean rebuild).", else: "  3. Optional: generate a self-updating GitHub workflow with `mix laser_beam_tia.init --ci github`."}
    """)
  end
end

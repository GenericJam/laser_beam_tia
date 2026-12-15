defmodule Mix.Tasks.LaserBeamTia.Merge do
  @shortdoc "Merges or incrementally patches LaserBeamTia unit manifests"

  @moduledoc """
  Merges multiple per-unit or per-shard JSON manifests into a single manifest file, or
  incrementally patches an existing baseline manifest (`--patch --base existing.json`) by
  replacing updated unit entries and optionally pruning deleted test files (`--prune-missing`).

  ## Full merge

      mix laser_beam_tia.merge --out tia-manifest.json tmp/tia/*.json

  ## Incremental patch (self-updating baseline after merge)

      mix laser_beam_tia.merge --patch --base tia-manifest.json --prune-missing \\
        --out tia-manifest.json tmp/tia/delta.json
  """

  use Mix.Task

  alias LaserBeamTia.{CLI, Identifiers, Manifest}

  @preferred_cli_env :test

  @impl Mix.Task
  def run(args) do
    {opts, paths} =
      CLI.parse_strict!(args,
        out: :string,
        git_sha: :string,
        patch: :boolean,
        base: :string,
        prune_missing: :boolean,
        cwd: :string
      )

    out = Keyword.get(opts, :out) || Mix.raise("--out is required")
    patch? = Keyword.get(opts, :patch, false)
    base_path = Keyword.get(opts, :base)

    if patch? and not is_binary(base_path) do
      Mix.raise("--base <manifest.json> is required when --patch is set")
    end

    expanded = expand_input_paths(paths)

    if expanded == [] and not patch? do
      Mix.raise("at least one manifest input path is required")
    end

    manifests = Enum.map(expanded, &read_manifest!/1)
    delta = Manifest.merge(manifests, git_sha: Keyword.get(opts, :git_sha))

    result =
      if patch? do
        apply_patch(base_path, delta, opts)
      else
        delta
      end

    Manifest.write!(result, out)
    verb = if patch?, do: "patched", else: "merged"

    Mix.shell().info(
      "[laser_beam_tia] #{verb} #{length(manifests)} file(s) covering #{map_size(result.units)} unit(s) " <>
        "and #{map_size(result.compile_dependents)} compile-graph node(s) -> #{out}"
    )
  end

  defp apply_patch(base_path, delta, opts) do
    prune_cwd =
      if Keyword.get(opts, :prune_missing, false) do
        opts |> Keyword.get(:cwd, File.cwd!()) |> Identifiers.canonical_path()
      else
        nil
      end

    case Manifest.read(base_path) do
      {:ok, base} ->
        Manifest.patch(base, delta, git_sha: Keyword.get(opts, :git_sha), prune_cwd: prune_cwd)

      {:error, :enoent} ->
        Manifest.patch(Manifest.new(%{}), delta,
          git_sha: Keyword.get(opts, :git_sha),
          prune_cwd: prune_cwd
        )

      {:error, reason} ->
        Mix.raise("failed to read base manifest #{base_path}: #{inspect(reason)}")
    end
  end

  defp expand_input_paths(paths) do
    paths
    |> Enum.flat_map(fn p ->
      case Path.wildcard(p) do
        [] -> [p]
        matches -> matches
      end
    end)
    |> Identifiers.sort_uniq()
  end

  defp read_manifest!(path) do
    case Manifest.read(path) do
      {:ok, m} -> m
      {:error, reason} -> Mix.raise("failed to read manifest #{path}: #{inspect(reason)}")
    end
  end
end

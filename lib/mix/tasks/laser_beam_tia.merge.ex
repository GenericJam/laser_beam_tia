defmodule Mix.Tasks.LaserBeamTia.Merge do
  @shortdoc "Merges partial LaserBeamTia unit manifests into one unified manifest"

  @moduledoc """
  Merges multiple per-unit or per-shard JSON manifests into a single manifest file.

  ## Usage

      mix laser_beam_tia.merge --out tia-manifest.json tmp/tia/*.json
  """

  use Mix.Task

  alias LaserBeamTia.{CLI, Identifiers, Manifest}

  @preferred_cli_env :test

  @impl Mix.Task
  def run(args) do
    {opts, paths} = CLI.parse_strict!(args, out: :string, git_sha: :string)

    out = Keyword.get(opts, :out) || Mix.raise("--out is required")

    expanded =
      paths
      |> Enum.flat_map(fn p ->
        case Path.wildcard(p) do
          [] -> [p]
          matches -> matches
        end
      end)
      |> Identifiers.sort_uniq()

    if expanded == [] do
      Mix.raise("at least one manifest input path is required")
    end

    manifests =
      Enum.map(expanded, fn path ->
        case Manifest.read(path) do
          {:ok, m} -> m
          {:error, reason} -> Mix.raise("failed to read manifest #{path}: #{inspect(reason)}")
        end
      end)

    merged = Manifest.merge(manifests, git_sha: Keyword.get(opts, :git_sha))
    Manifest.write!(merged, out)

    Mix.shell().info(
      "[laser_beam_tia] merged #{length(manifests)} file(s) covering #{map_size(merged.units)} unit(s) " <>
        "and #{map_size(merged.compile_dependents)} compile-graph node(s) -> #{out}"
    )
  end
end

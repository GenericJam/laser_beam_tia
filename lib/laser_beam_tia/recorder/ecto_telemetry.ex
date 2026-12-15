defmodule LaserBeamTia.Recorder.EctoTelemetry do
  @moduledoc false

  alias LaserBeamTia.SqlTables

  @doc "Auto-discovers Ecto Telemetry query event prefixes via each app's `:ecto_repos` env."
  @spec discover_events([atom()]) :: [[atom()]]
  def discover_events(apps) when is_list(apps) do
    apps
    |> Enum.flat_map(fn app -> Application.get_env(app, :ecto_repos, []) end)
    |> Enum.uniq()
    |> Enum.flat_map(&repo_query_events/1)
    |> Enum.uniq()
  end

  @doc "Attaches a Telemetry handler for Ecto SQL events if `:telemetry` is loaded."
  @spec attach(String.t(), [[atom()]], pid()) :: :ok
  def attach(_handler_id, [], _collector), do: :ok

  def attach(handler_id, ecto_events, collector) do
    mod = telemetry_module()

    if Code.ensure_loaded?(mod) do
      _ = mod.attach_many(handler_id, ecto_events, &__MODULE__.handle_event/4, collector)
    end

    :ok
  end

  @doc "Detaches a previously attached Telemetry handler."
  @spec detach(String.t(), [[atom()]]) :: :ok
  def detach(_handler_id, []), do: :ok

  def detach(handler_id, _ecto_events) do
    mod = telemetry_module()

    if Code.ensure_loaded?(mod) do
      _ = mod.detach(handler_id)
    end

    :ok
  end

  defp telemetry_module, do: Application.get_env(:laser_beam_tia, :telemetry_module, :telemetry)

  @doc false
  def handle_event(_event, _measurements, %{query: sql}, collector) do
    for tbl <- SqlTables.extract(sql) do
      send(collector, {:table, tbl})
    end

    :ok
  end

  def handle_event(_event, _measurements, _meta, _collector), do: :ok

  defp repo_query_events(repo) when is_atom(repo) do
    if Code.ensure_loaded?(repo) and function_exported?(repo, :config, 0) do
      prefix =
        case Keyword.get(repo.config(), :telemetry_prefix) do
          list when is_list(list) and list != [] -> list
          _ -> default_telemetry_prefix(repo)
        end

      [prefix ++ [:query]]
    else
      []
    end
  rescue
    _ -> []
  end

  defp repo_query_events(_), do: []

  defp default_telemetry_prefix(repo) do
    repo
    |> Module.split()
    |> Enum.map(fn part -> part |> Macro.underscore() |> String.to_atom() end)
  end
end

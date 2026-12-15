defmodule LaserBeamTia.FailureFormatter do
  @moduledoc """
  Lightweight ExUnit formatter that records repo-relative paths of any failing or invalid
  `*_test.exs` files into `LASER_BEAM_TIA_FAILED_OUT` (or `:out` option) for shadow-mode
  `CAUGHT` vs `MISSED` verification.
  """

  use GenServer

  alias LaserBeamTia.Identifiers

  @impl GenServer
  def init(opts) do
    out =
      (is_list(opts) && Keyword.get(opts, :out)) ||
        System.get_env("LASER_BEAM_TIA_FAILED_OUT")

    {:ok, %{cwd: Identifiers.canonical_path(File.cwd!()), out: out, failed: MapSet.new()}}
  end

  @impl GenServer
  def handle_cast({:test_finished, %ExUnit.Test{state: state, tags: %{file: file}}}, state_acc)
      when is_binary(file) do
    if failed_state?(state) do
      {:noreply, record_file(state_acc, file)}
    else
      {:noreply, state_acc}
    end
  end

  def handle_cast({:module_finished, %ExUnit.TestModule{state: state, file: file}}, state_acc)
      when is_binary(file) do
    if failed_state?(state) do
      {:noreply, record_file(state_acc, file)}
    else
      {:noreply, state_acc}
    end
  end

  def handle_cast({:suite_finished, _times_us}, state) do
    write_failed(state)
    {:noreply, state}
  end

  def handle_cast(_event, state) do
    {:noreply, state}
  end

  defp failed_state?({:failed, _}), do: true
  defp failed_state?({:invalid, _}), do: true
  defp failed_state?(_), do: false

  defp record_file(state, file) do
    rel = Identifiers.normalize_path(file, state.cwd)
    %{state | failed: MapSet.put(state.failed, rel)}
  end

  defp write_failed(%{out: out, failed: failed}) when is_binary(out) and out != "" do
    out |> Path.dirname() |> File.mkdir_p!()
    lines = failed |> Enum.sort() |> Enum.join("\n")
    content = if lines == "", do: "", else: lines <> "\n"
    File.write!(out, content)
  rescue
    _ -> :ok
  end

  defp write_failed(_state), do: :ok
end

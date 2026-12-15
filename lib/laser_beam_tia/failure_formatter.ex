defmodule LaserBeamTia.FailureFormatter do
  @moduledoc """
  Lightweight ExUnit formatter that records repo-relative paths of any failing `*_test.exs` files
  (both test failures and `setup_all` module failures) into `LASER_BEAM_TIA_FAILED_OUT`.

  Used during CI shadow mode so normal parallel `async: true` PR test runs report exact failing
  test file paths for per-file `CAUGHT` vs `MISSED` accuracy verification.
  """

  use GenServer

  @impl GenServer
  def init(_opts) do
    {:ok,
     %{cwd: File.cwd!(), out: System.get_env("LASER_BEAM_TIA_FAILED_OUT"), failed: MapSet.new()}}
  end

  @impl GenServer
  def handle_cast({:test_finished, %ExUnit.Test{state: {:failed, _}, tags: %{file: file}}}, state)
      when is_binary(file) do
    {:noreply, record_file(state, file)}
  end

  def handle_cast({:module_finished, %ExUnit.TestModule{state: {:failed, _}, file: file}}, state)
      when is_binary(file) do
    {:noreply, record_file(state, file)}
  end

  def handle_cast({:suite_finished, _times_us}, state) do
    write_failed(state)
    {:noreply, state}
  end

  def handle_cast(_event, state) do
    {:noreply, state}
  end

  defp record_file(state, file) do
    rel = file |> Path.expand(state.cwd) |> Path.relative_to(state.cwd)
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

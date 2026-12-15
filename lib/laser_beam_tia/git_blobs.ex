defmodule LaserBeamTia.GitBlobs do
  @moduledoc """
  Reads many git object blobs in a single `git cat-file --batch` subprocess instead of forking
  one `git show` process per changed file — keeping diff classification sub-second even on
  500-file pull requests.

  Requests are written in bounded chunks (`@chunk_size = 64`) and drained before writing the next
  chunk so large diffs never deadlock the OS pipe buffer.
  """

  @chunk_size 64

  @doc """
  Fetches a list of `{ref, path}` pairs from `cwd` in a single `git cat-file --batch` invocation,
  returning `%{{ref, path} => content}` (missing objects map to `""`).
  """
  @spec batch_read([{String.t(), String.t()}], Path.t()) :: %{
          {String.t(), String.t()} => String.t()
        }
  def batch_read([], _cwd), do: %{}

  def batch_read(specs, cwd) when is_list(specs) do
    unique_specs = Enum.uniq(specs)

    port =
      Port.open(
        {:spawn_executable, System.find_executable("git")},
        [
          :binary,
          :exit_status,
          :use_stdio,
          {:cd, to_charlist(cwd)},
          {:args, ["cat-file", "--batch"]}
        ]
      )

    try do
      {results, _buf} =
        unique_specs
        |> Enum.chunk_every(@chunk_size)
        |> Enum.reduce({%{}, <<>>}, fn chunk, {acc, buf} ->
          input = Enum.map_join(chunk, "\n", fn {ref, path} -> "#{ref}:#{path}" end) <> "\n"
          Port.command(port, input)

          Enum.reduce(chunk, {acc, buf}, fn spec, {inner_acc, inner_buf} ->
            {content, rest} = read_entry(port, inner_buf)
            {Map.put(inner_acc, spec, content), rest}
          end)
        end)

      results
    after
      if Port.info(port) != nil, do: Port.close(port)
    end
  end

  defp read_entry(port, buf) do
    {header, after_header} = read_line(port, buf)

    case String.split(header, " ") do
      [_sha, _type, size_str] ->
        case Integer.parse(size_str) do
          {size, ""} when size >= 0 ->
            {payload, rest} = read_exact(port, after_header, size + 1)
            safe_size = min(size, byte_size(payload))
            {binary_part(payload, 0, safe_size), rest}

          _ ->
            {"", after_header}
        end

      _missing ->
        {"", after_header}
    end
  end

  defp read_line(port, buf) do
    case :binary.split(buf, "\n") do
      [line, rest] ->
        {line, rest}

      [_incomplete] ->
        case recv_chunk(port) do
          {:ok, chunk} -> read_line(port, buf <> chunk)
          :eof -> {buf, <<>>}
        end
    end
  end

  defp read_exact(_port, buf, needed) when byte_size(buf) >= needed do
    <<head::binary-size(needed), rest::binary>> = buf
    {head, rest}
  end

  defp read_exact(port, buf, needed) do
    case recv_chunk(port) do
      {:ok, chunk} -> read_exact(port, buf <> chunk, needed)
      :eof -> {buf, <<>>}
    end
  end

  defp recv_chunk(port) do
    receive do
      {^port, {:data, chunk}} -> {:ok, chunk}
      {^port, {:exit_status, _}} -> :eof
    end
  end
end

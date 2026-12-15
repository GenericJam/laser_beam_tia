defmodule LaserBeamTia.GitBlobs do
  @moduledoc """
  Batched NUL-delimited Git blob reader (`git cat-file --batch -Z`) used during AST diffing.
  """

  alias LaserBeamTia.Git

  @doc """
  Reads git blobs in batch for `{ref, path}` tuple specs (returning `%{spec => binary()}`)
  or `"ref:path"` string specs using a single NUL-delimited `git cat-file --batch -Z` subprocess.
  """
  @spec batch_read([{String.t(), String.t()} | String.t()], String.t()) ::
          %{{String.t(), String.t()} => binary() | :missing}
          | %{String.t() => {:ok, binary()} | :missing}
  def batch_read([], _cwd), do: %{}

  def batch_read([{_ref, _path} | _] = tuple_specs, cwd) when is_binary(cwd) do
    str_specs = Enum.map(tuple_specs, fn {ref, path} -> "#{ref}:#{path}" end)
    raw = Git.batch_read_blobs(str_specs, cwd)

    Map.new(tuple_specs, fn {ref, path} = key ->
      case Map.get(raw, "#{ref}:#{path}", :missing) do
        {:ok, content} -> {key, content}
        :missing -> {key, ""}
      end
    end)
  end

  def batch_read(str_specs, cwd) when is_list(str_specs) and is_binary(cwd) do
    Git.batch_read_blobs(str_specs, cwd)
  end
end

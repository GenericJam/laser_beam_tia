defmodule LaserBeamTia.Identifiers do
  @moduledoc false

  @doc "Formats an Elixir or Erlang module atom without the leading `Elixir.` prefix."
  @spec module_name(module() | String.t()) :: String.t()
  def module_name(atom) when is_atom(atom), do: atom |> Atom.to_string() |> strip_elixir_prefix()
  def module_name(str) when is_binary(str), do: strip_elixir_prefix(str)

  @doc "Formats any OTP application env key safely (never raises on non-`String.Chars` terms)."
  @spec format_key(term()) :: String.t()
  def format_key(key) when is_atom(key), do: module_name(key)
  def format_key(key) when is_binary(key), do: key
  def format_key(key), do: inspect(key)

  @doc "Formats a `{app, key}` application environment identifier."
  @spec config_key(atom() | String.t(), term()) :: String.t()
  def config_key(app, key) when is_atom(app), do: "#{app}:#{format_key(key)}"
  def config_key(app, key) when is_binary(app), do: "#{app}:#{format_key(key)}"

  @doc "Formats a `{module, fun, arity}` identifier as `\"Mod.fun/arity\"`."
  @spec format_mfa(module() | String.t(), atom() | String.t(), non_neg_integer()) :: String.t()
  def format_mfa(mod, fun, arity) when is_integer(arity) and arity >= 0 do
    "#{module_name(mod)}.#{fun}/#{arity}"
  end

  @doc """
  Extracts the module prefix from an MFA string (`\"MyApp.Mod.fun/2\"` -> `\"MyApp.Mod\"`),
  handling operator functions like `\"MyApp.Math.//2\"` and `\"MyApp.Range.../2\"`.
  """
  @spec mfa_module(String.t()) :: String.t() | nil
  def mfa_module(mfa) when is_binary(mfa) do
    case split_last(mfa, "/") do
      {mod_and_fun, arity_str} ->
        case Integer.parse(arity_str) do
          {arity, ""} when arity >= 0 -> extract_module_before_fun(mod_and_fun)
          _ -> nil
        end

      nil ->
        nil
    end
  end

  def mfa_module(_), do: nil

  defp extract_module_before_fun(mod_and_fun) do
    # For operator functions like `MyApp.Range..` (function `..`), strip trailing dots
    # belonging to the operator name before locating the module separator `.`.
    trimmed = strip_operator_dots(mod_and_fun)

    case split_last(trimmed, ".") do
      {mod, fun} when mod != "" and fun != "" -> mod
      _ -> nil
    end
  end

  defp strip_operator_dots(str) do
    cond do
      String.ends_with?(str, "...") -> String.replace_suffix(str, "...", ".op")
      String.ends_with?(str, "..") -> String.replace_suffix(str, "..", ".op")
      true -> str
    end
  end

  defp split_last(str, sep) do
    case :binary.matches(str, sep) do
      [] ->
        nil

      matches ->
        {pos, len} = List.last(matches)
        left = binary_part(str, 0, pos)
        right = binary_part(str, pos + len, byte_size(str) - pos - len)
        {left, right}
    end
  end

  @doc """
  Canonicalizes symlinked parent directories (e.g. macOS `/tmp` -> `/private/tmp`) while
  preserving non-existent leaf paths.
  """
  @spec canonical_path(String.t()) :: String.t()
  def canonical_path(path) when is_binary(path) do
    expanded = Path.expand(path)
    resolve_existing_prefix(expanded, [])
  end

  defp resolve_existing_prefix(path, suffix) do
    if File.exists?(path) do
      real = realpath(path)
      Path.join([real | suffix])
    else
      parent = Path.dirname(path)

      if parent == path do
        Path.join([path | suffix])
      else
        resolve_existing_prefix(parent, [Path.basename(path) | suffix])
      end
    end
  end

  defp realpath(path) do
    case :file.read_link_info(path) do
      {:ok, _} -> follow_links(path, 0)
      _ -> path
    end
  end

  defp follow_links(path, depth) when depth >= 16, do: path

  defp follow_links(path, depth) do
    parts = Path.split(path)
    resolve_components(parts, "", depth)
  end

  defp resolve_components([], acc, _depth), do: acc

  defp resolve_components([part | rest], "", depth) do
    resolve_components(rest, part, depth)
  end

  defp resolve_components([part | rest], acc, depth) do
    candidate = Path.join(acc, part)

    case :file.read_link(candidate) do
      {:ok, target} ->
        target_str = List.to_string(target)
        next = Path.expand(target_str, acc)
        resolved = follow_links(next, depth + 1)
        resolve_components(rest, resolved, depth + 1)

      {:error, _} ->
        resolve_components(rest, candidate, depth)
    end
  end

  @doc "Normalizes `path` relative to `cwd`, canonicalizing symlinks on both sides."
  @spec normalize_path(String.t(), String.t()) :: String.t()
  def normalize_path(path, cwd) when is_binary(path) and is_binary(cwd) do
    canon_cwd = canonical_path(cwd)
    canon_path = path |> Path.expand(canon_cwd) |> canonical_path()
    Path.relative_to(canon_path, canon_cwd)
  end

  @doc "Returns a sorted list of unique elements."
  @spec sort_uniq(Enumerable.t()) :: list()
  def sort_uniq(enum), do: enum |> Enum.uniq() |> Enum.sort()

  defp strip_elixir_prefix("Elixir." <> rest), do: rest
  defp strip_elixir_prefix(other), do: other
end

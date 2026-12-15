defmodule LaserBeamTia.Recorder.Counters do
  @moduledoc false

  alias LaserBeamTia.Identifiers

  # Matches all BEAM compiler-generated synthetic helpers: anonymous functions
  # (`-unzip/1-anonymous-4-`, `-foo/2-fun-0-`), lifted comprehensions (`-lc`, `-bc`, `-mc`, `-lbc`),
  # SSA/core-fold lifted loops (`-take_random/2-lists^foldl/2-1-`), and inlined helpers.
  @anon_helper_re ~r/^-(?:inlined-)?(.+?)\/(\d+)-/
  @ignored_meta_funs [
    {:__info__, 1},
    {:__mock_for__, 0},
    {:behaviour_info, 1},
    {:module_info, 0},
    {:module_info, 1}
  ]

  @type backend :: :function_counters | :call_count

  @doc "Returns whether OTP 27+ native JIT `:function_counters` coverage is supported."
  @spec function_counters_supported?() :: boolean()
  def function_counters_supported? do
    cond do
      function_exported?(:code, :coverage_support, 0) ->
        :code.coverage_support() == true

      function_exported?(:code, :set_coverage_mode, 1) and
          function_exported?(:code, :get_coverage, 2) ->
        :erlang.system_info(:emu_flavor) == :jit

      true ->
        false
    end
  end

  @doc "Enables OTP 27+ `:function_counters` coverage mode prior to application startup."
  @spec enable_coverage_mode() :: :ok
  def enable_coverage_mode do
    if function_counters_supported?() do
      :code.set_coverage_mode(:function_counters)
    end

    :ok
  end

  @doc "Selects the coverage counter backend."
  @spec choose_backend(:auto | backend()) :: backend()
  def choose_backend(:function_counters), do: :function_counters
  def choose_backend(:call_count), do: :call_count

  def choose_backend(:auto) do
    if function_counters_supported?(), do: :function_counters, else: :call_count
  end

  @doc "Attaches counters to `app_mods` and resets global coverage mode to `:none` afterwards."
  @spec enable(backend(), [module()]) :: :ok
  def enable(:function_counters, app_mods) do
    :code.set_coverage_mode(:function_counters)

    try do
      Enum.each(app_mods, &ensure_counter_loaded/1)
    after
      # Already-loaded app modules retain their native JIT counters after switching back to :none,
      # while dynamically compiled test/mock modules stop allocating asmjit coverage blocks
      # (preventing OTP 28 asmjit JitAllocator assertion aborts on 4,000+ module suites).
      :code.set_coverage_mode(:none)
    end

    :ok
  end

  def enable(:call_count, app_mods) do
    for mod <- app_mods do
      :code.ensure_loaded(mod)
      :erlang.trace_pattern({mod, :_, :_}, true, [:call_count])
    end

    :ok
  end

  @doc "Resets counters for `app_mods` in place without tearing down coverage."
  @spec reset(backend(), [module()]) :: :ok
  def reset(:function_counters, app_mods) do
    Enum.each(app_mods, &safe_reset_coverage/1)
    :ok
  end

  def reset(:call_count, app_mods) do
    for mod <- app_mods do
      :erlang.trace_pattern({mod, :_, :_}, :restart, [:call_count])
    end

    :ok
  end

  @doc "Disables counters for `app_mods`."
  @spec disable(backend(), [module()]) :: :ok
  def disable(:function_counters, _app_mods) do
    :code.set_coverage_mode(:none)
    :ok
  end

  def disable(:call_count, app_mods) do
    for mod <- app_mods do
      :erlang.trace_pattern({mod, :_, :_}, false, [:call_count])
    end

    :ok
  end

  @doc """
  Harvests executed modules and normalized `\"Mod.fun/arity\"` strings.

  Under `:call_count` fallback, returns `[]` for functions (module-only) because
  `mod.__info__(:functions)` omits private `defp` functions; returning `[]` makes
  `LaserBeamTia.Selector` fail closed to whole-module matching instead of missing `defp` edits.
  """
  @spec harvest(backend(), [module()]) :: {[module()], [String.t()]}
  def harvest(:function_counters, app_mods) do
    Enum.reduce(app_mods, {[], []}, fn mod, {mods_acc, funs_acc} ->
      case called_functions_jit(mod) do
        [] ->
          {mods_acc, funs_acc}

        funs ->
          mod_str = Identifiers.module_name(mod)
          formatted = Enum.flat_map(funs, &normalize_mfa(mod_str, &1))
          {[mod | mods_acc], formatted ++ funs_acc}
      end
    end)
  end

  def harvest(:call_count, app_mods) do
    hit_mods = Enum.filter(app_mods, &called_any_call_count?/1)
    {hit_mods, []}
  end

  defp ensure_counter_loaded(mod) do
    if loaded_with_function_counters?(mod) do
      safe_reset_coverage(mod)
    else
      # Soft-purge any stale old code first so `:code.load_file/1` does not silently return
      # `{:error, :not_purged}` when a module was already reloaded earlier in the VM.
      _ = :code.soft_purge(mod)
      _ = :code.load_file(mod)
      :ok
    end
  end

  defp loaded_with_function_counters?(mod) do
    if function_exported?(:code, :get_coverage_mode, 1) do
      try do
        :code.get_coverage_mode(mod) == :function_counters
      rescue
        _ -> false
      end
    else
      case safe_get_coverage(mod) do
        {:ok, [{_fa, count} | _]} -> is_integer(count)
        {:ok, []} -> true
        _ -> false
      end
    end
  end

  defp safe_reset_coverage(mod) do
    :code.reset_coverage(mod)
  rescue
    _ -> :ok
  end

  defp called_functions_jit(mod) do
    case safe_get_coverage(mod) do
      {:ok, list} ->
        for {fa, count} <- list, is_integer(count) and count > 0, do: fa

      :error ->
        []
    end
  end

  defp called_any_call_count?(mod) do
    mod.module_info(:functions)
    |> Enum.reject(&(&1 in @ignored_meta_funs))
    |> Enum.any?(fn {f, a} ->
      case :erlang.trace_info({mod, f, a}, :call_count) do
        {:call_count, n} when is_integer(n) and n > 0 -> true
        _ -> false
      end
    end)
  rescue
    _ -> false
  end

  defp safe_get_coverage(mod) do
    {:ok, :code.get_coverage(:function, mod)}
  rescue
    _ -> :error
  end

  defp normalize_mfa(_mod_str, fa) when fa in @ignored_meta_funs, do: []

  defp normalize_mfa(mod_str, {fun, arity}) when is_atom(fun) and is_integer(arity) do
    fun_str = Atom.to_string(fun)

    case Regex.run(@anon_helper_re, fun_str) do
      [_, parent_fun, parent_arity] ->
        ["#{mod_str}.#{parent_fun}/#{parent_arity}"]

      nil ->
        ["#{mod_str}.#{fun_str}/#{arity}"]
    end
  end
end

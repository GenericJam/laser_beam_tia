defmodule LaserBeamTia.Recorder do
  @moduledoc """
  Records all seven runtime and compile-time dependency signals of an Elixir test run inside the
  BEAM:

  1. **Modules executed** — uses OTP 27+ native JIT `:code.set_coverage_mode(:function_counters)`
     (reading hundreds of modules in ~4 ms with near-zero runtime overhead), automatically falling
     back to `:erlang.trace_pattern(:call_count)` on older OTP / non-JIT runtimes.
  2. **Runtime config keys** — global call trace (with `:set_on_spawn`) on
     `Application.{get_env,fetch_env,fetch_env!}`.
  3. **Compile-time config keys** — `Application.compile_env` entries from `CompilerGraph` for
     every executed module.
  4. **Database tables queried** — Ecto Telemetry handler extracting SQL table names (stripping
     optional `"schema".` prefixes like `"public"."users"`).
  5. **Runtime repo files & directories** — global call trace (with `:set_on_spawn`) on
     `File.{read,read!,ls,ls!,open,open!,stream!}`.
  6. **Compile-time `@external_resource` files** — from `CompilerGraph` / module attributes for
     every executed module.
  7. **Compile-time/macro dependents** — attached to the manifest via `CompilerGraph`.
  """

  @compile {:no_warn_undefined, [:telemetry, :trace, Postgrex]}

  alias LaserBeamTia.CompilerGraph

  @table_re ~r/(?:FROM|JOIN|INTO|UPDATE|TRUNCATE(?:\s+TABLE)?|TABLE(?:\s+IF\s+(?:NOT\s+)?EXISTS)?|INDEX(?:\s+CONCURRENTLY)?(?:\s+IF\s+NOT\s+EXISTS)?\s+(?:"?[a-zA-Z0-9_]+"?\s+)?ON)\s+(?:ONLY\s+)?(?:"?[a-zA-Z][a-zA-Z0-9_]*"?\.)?"?([a-zA-Z][a-zA-Z0-9_]*)"?/i
  @excluded_prefixes ["_build/", "deps/", ".git/", "/"]
  @ignored_tables [
    "pg_class",
    "pg_namespace",
    "pg_tables",
    "information_schema",
    "schema_migrations"
  ]
  @ignored_config_apps [:elixir, :ex_unit, :kernel, :stdlib, :logger, :mix]

  @type counter_backend :: :function_counters | :call_count

  @type session :: %{
          app_mods: [module()],
          backend: counter_backend(),
          compiler_graph: CompilerGraph.t(),
          collector: pid(),
          trace_session: term() | nil,
          handler_id: String.t(),
          ecto_events: [[atom()]],
          cwd: String.t(),
          test_files: [String.t()]
        }

  @type record :: %{
          modules: [String.t()],
          functions: [String.t()],
          config_keys: [String.t()],
          db_tables: [String.t()],
          files_read: [String.t()],
          test_files: [String.t()],
          duration_ms: non_neg_integer() | nil
        }

  @doc """
  Starts a recording session and returns an opaque session handle for `stop/1`.

  Options:
  - `:apps` — list of OTP app atoms whose modules should be tracked (required).
  - `:ecto_events` — list of Telemetry event paths to inspect for SQL queries
    (e.g. `[[:grimoire, :repo, :query]]`).
  - `:cwd` — repo root for normalizing `files_read` (defaults to `File.cwd!()`).
  - `:test_files` — test file paths recorded alongside this unit.
  - `:counter_backend` — `:auto` (default: `:function_counters` on OTP 27+ JIT, else `:call_count`),
    `:function_counters`, or `:call_count`.
  - `:compiler_graph` — optional pre-built `CompilerGraph.t()` (built once when recording many files).
  """
  @spec start(keyword()) :: session()
  def start(opts) when is_list(opts) do
    apps = Keyword.fetch!(opts, :apps)
    ecto_events = Keyword.get(opts, :ecto_events, [])
    cwd = Keyword.get(opts, :cwd, File.cwd!())
    test_files = Keyword.get(opts, :test_files, [])
    app_mods = collect_app_modules(apps)

    compiler_graph =
      Keyword.get_lazy(opts, :compiler_graph, fn ->
        CompilerGraph.build(cwd: cwd, app_mods: app_mods)
      end)

    backend = choose_backend(Keyword.get(opts, :counter_backend, :auto))

    collector =
      spawn_link(fn ->
        collect_loop(%{
          cwd: cwd,
          config_keys: MapSet.new(),
          db_tables: MapSet.new(),
          files_read: MapSet.new()
        })
      end)

    handler_id = "laser-beam-tia-#{System.unique_integer([:positive])}"
    attach_telemetry(handler_id, ecto_events, collector)
    enable_counters(backend, app_mods)
    trace_session = enable_global_tracing(collector)

    %{
      app_mods: app_mods,
      backend: backend,
      compiler_graph: compiler_graph,
      collector: collector,
      trace_session: trace_session,
      handler_id: handler_id,
      ecto_events: ecto_events,
      cwd: cwd,
      test_files: test_files
    }
  end

  @doc """
  Enables OTP 27+ native JIT `:function_counters` coverage mode before application startup so
  every module loads with native counters attached from birth (avoiding `:code.load_file/1`
  reloads on running OTP processes). No-op when native coverage is unavailable.
  """
  @spec enable_coverage_mode() :: :ok
  def enable_coverage_mode do
    if function_counters_supported?() do
      :code.set_coverage_mode(:function_counters)
    end

    :ok
  end

  @doc """
  Auto-discovers Ecto Telemetry query event prefixes for `apps` via each app's `:ecto_repos`
  application environment (e.g. `[[:my_app, :repo, :query]]`).
  """
  @spec discover_ecto_events([atom()]) :: [[atom()]]
  def discover_ecto_events(apps) when is_list(apps) do
    apps
    |> Enum.flat_map(fn app -> Application.get_env(app, :ecto_repos, []) end)
    |> Enum.uniq()
    |> Enum.flat_map(&repo_query_events/1)
    |> Enum.uniq()
  end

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

  @doc """
  Resets all runtime counters and collected breakers in-place without tearing down tracing,
  telemetry, or JIT coverage mode — designed for fast, zero-cross-talk per-file recording
  inside a single BEAM VM.
  """
  @spec reset(session()) :: :ok
  def reset(%{app_mods: app_mods, backend: backend, collector: collector} = session) do
    sync_traces(session.trace_session)
    reset_counters(backend, app_mods)
    reset_collector(collector)
  end

  @doc """
  Snapshots all breakers captured since `start/1` or the last `reset/1` without stopping the
  recording session. Accepts optional `:test_files` and `:duration_ms`.
  """
  @spec snapshot(session(), keyword()) :: record()
  def snapshot(
        %{app_mods: app_mods, backend: backend, collector: collector} = session,
        opts \\ []
      ) do
    sync_traces(session.trace_session)
    {hit_mods, hit_funs} = harvest_called(backend, app_mods)
    collected = snapshot_collector(collector)
    test_files = Keyword.get(opts, :test_files, session.test_files)
    duration_ms = Keyword.get(opts, :duration_ms)
    build_record(hit_mods, hit_funs, collected, session, test_files, duration_ms)
  end

  @doc "Stops a recording session, detaches counters/tracing/telemetry, and returns the record."
  @spec stop(session()) :: record()
  def stop(%{app_mods: app_mods, backend: backend, collector: collector} = session) do
    {hit_mods, hit_funs} =
      try do
        sync_traces(session.trace_session)
        harvest_called(backend, app_mods)
      after
        disable_global_tracing(session.trace_session)
        disable_counters(backend, app_mods)
        detach_telemetry(session.handler_id, session.ecto_events)
      end

    collected = drain_collector(collector)
    build_record(hit_mods, hit_funs, collected, session, session.test_files, nil)
  end

  defp build_record(hit_mods, hit_funs, collected, session, test_files, duration_ms) do
    mod_names = hit_mods |> Enum.map(&module_name/1) |> Enum.uniq() |> Enum.sort()
    graph = session.compiler_graph

    compile_env_keys =
      Enum.flat_map(mod_names, &Map.get(graph.compile_env_by_module, &1, []))

    external_files =
      Enum.flat_map(mod_names, &Map.get(graph.external_resources_by_module, &1, []))

    %{
      modules: mod_names,
      functions: sort_uniq(hit_funs),
      config_keys: (Enum.to_list(collected.config_keys) ++ compile_env_keys) |> sort_uniq(),
      db_tables: collected.db_tables |> Enum.sort(),
      files_read: (Enum.to_list(collected.files_read) ++ external_files) |> sort_uniq(),
      test_files:
        test_files
        |> Enum.map(&normalize_path(&1, session.cwd))
        |> sort_uniq(),
      duration_ms: duration_ms
    }
  end

  @doc "Executes `fun` while recording all breakers, returning `{result, record}`."
  @spec record(keyword(), (-> result)) :: {result, record()} when result: term()
  def record(opts, fun) when is_list(opts) and is_function(fun, 0) do
    session = start(opts)

    try do
      res = fun.()
      {res, stop(session)}
    rescue
      error ->
        _ = stop(session)
        reraise error, __STACKTRACE__
    catch
      kind, reason ->
        _ = stop(session)
        :erlang.raise(kind, reason, __STACKTRACE__)
    end
  end

  @doc "Extracts SQL table names referenced by a query string, stripping optional schema prefixes."
  @spec extract_tables(String.t()) :: [String.t()]
  def extract_tables(sql) when is_binary(sql) do
    @table_re
    |> Regex.scan(sql)
    |> Enum.map(fn [_, tbl] -> String.downcase(tbl) end)
    |> Enum.reject(&(&1 in @ignored_tables))
    |> Enum.uniq()
  end

  def extract_tables(_), do: []

  @doc "Returns whether OTP 27+ native JIT `:function_counters` coverage is supported on this VM."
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

  defp choose_backend(:function_counters), do: :function_counters
  defp choose_backend(:call_count), do: :call_count

  defp choose_backend(:auto) do
    if function_counters_supported?(), do: :function_counters, else: :call_count
  end

  defp enable_counters(:function_counters, app_mods) do
    :code.set_coverage_mode(:function_counters)

    try do
      for mod <- app_mods do
        ensure_counter_loaded(mod)
      end
    after
      # Already-loaded app modules retain their native JIT counters after switching back to :none,
      # while dynamically compiled test/Mox modules stop allocating asmjit coverage blocks
      # (preventing OTP 28 asmjit JitAllocator assertion aborts on 4,000+ module suites).
      :code.set_coverage_mode(:none)
    end
  end

  defp enable_counters(:call_count, app_mods) do
    for mod <- app_mods do
      :code.ensure_loaded(mod)
      :erlang.trace_pattern({mod, :_, :_}, true, [:call_count])
    end
  end

  defp ensure_counter_loaded(mod) do
    case safe_get_coverage(mod) do
      {:ok, _} ->
        :code.reset_coverage(mod)

      :error ->
        # Reload from its .beam file so the JIT attaches native function counters, without
        # purging old code that live processes may still be executing.
        case :code.load_file(mod) do
          {:module, ^mod} -> :ok
          _ -> :ok
        end
    end
  end

  defp reset_counters(:function_counters, app_mods) do
    for mod <- app_mods do
      safe_reset_coverage(mod)
    end

    :ok
  end

  defp reset_counters(:call_count, app_mods) do
    for mod <- app_mods do
      :erlang.trace_pattern({mod, :_, :_}, :restart, [:call_count])
    end

    :ok
  end

  defp safe_reset_coverage(mod) do
    :code.reset_coverage(mod)
  rescue
    _ -> :ok
  end

  defp disable_counters(:function_counters, _app_mods) do
    :code.set_coverage_mode(:none)
  end

  defp disable_counters(:call_count, app_mods) do
    for mod <- app_mods do
      :erlang.trace_pattern({mod, :_, :_}, false, [:call_count])
    end
  end

  @anon_helper_re ~r/^-(?:inlined-)?(.+?)\/(\d+)-(?:fun|lc|bc|inlined)/
  @ignored_meta_funs [{:__info__, 1}, {:module_info, 0}, {:module_info, 1}]

  defp harvest_called(backend, app_mods) do
    Enum.reduce(app_mods, {[], []}, fn mod, {mods_acc, funs_acc} ->
      case called_functions_of(backend, mod) do
        [] ->
          {mods_acc, funs_acc}

        funs ->
          mod_str = module_name(mod)

          formatted =
            funs
            |> Enum.flat_map(&normalize_mfa(mod_str, &1))

          {[mod | mods_acc], formatted ++ funs_acc}
      end
    end)
  end

  defp called_functions_of(:function_counters, mod) do
    case safe_get_coverage(mod) do
      {:ok, list} ->
        for {fa, count} <- list, is_integer(count) and count > 0, do: fa

      :error ->
        []
    end
  end

  defp called_functions_of(:call_count, mod) do
    mod.__info__(:functions)
    |> Enum.filter(fn {f, a} ->
      case :erlang.trace_info({mod, f, a}, :call_count) do
        {:call_count, n} when is_integer(n) and n > 0 -> true
        _ -> false
      end
    end)
  rescue
    _ -> []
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

  defp safe_get_coverage(mod) do
    case :code.get_coverage(:function, mod) do
      list when is_list(list) -> {:ok, list}
      _ -> :error
    end
  rescue
    _ -> :error
  end

  defp enable_global_tracing(collector) do
    if trace_sessions_supported?() do
      name = :"laser_beam_tia_#{System.unique_integer([:positive])}"
      session = :trace.session_create(name, collector, [])

      for {mod, fun} <- traced_global_funs() do
        :trace.function(session, {mod, fun, :_}, true, [:global])
      end

      :trace.process(session, :all, true, [:call, :set_on_spawn])
      session
    else
      for {mod, fun} <- traced_global_funs() do
        :erlang.trace_pattern({mod, fun, :_}, true, [:global])
      end

      :erlang.trace(:all, true, [:call, :set_on_spawn, {:tracer, collector}])
      nil
    end
  end

  defp disable_global_tracing(nil) do
    :erlang.trace(:all, false, [:call, :set_on_spawn])

    for {mod, fun} <- traced_global_funs() do
      :erlang.trace_pattern({mod, fun, :_}, false, [:global])
    end

    :ok
  end

  defp disable_global_tracing(session) do
    :trace.session_destroy(session)
    :ok
  rescue
    _ -> :ok
  end

  defp sync_traces(nil) do
    ref = :erlang.trace_delivered(:all)
    await_trace_delivered(ref)
  end

  defp sync_traces(session) do
    ref = :trace.delivered(session, :all)
    await_trace_delivered(ref)
  rescue
    _ -> :ok
  end

  defp await_trace_delivered(ref) do
    receive do
      {:trace_delivered, :all, ^ref} -> :ok
    after
      500 -> :ok
    end
  end

  defp trace_sessions_supported? do
    Code.ensure_loaded?(:trace) and function_exported?(:trace, :session_create, 3)
  end

  defp reset_collector(collector) do
    ref = Process.monitor(collector)
    send(collector, {:reset, ref, self()})

    receive do
      {:reset_ok, ^ref} ->
        Process.demonitor(ref, [:flush])
        :ok

      {:DOWN, ^ref, :process, ^collector, _reason} ->
        :ok
    end
  end

  defp snapshot_collector(collector) do
    ref = Process.monitor(collector)
    send(collector, {:snapshot, ref, self()})

    receive do
      {:snapshot_ok, ^ref, state} ->
        Process.demonitor(ref, [:flush])
        state

      {:DOWN, ^ref, :process, ^collector, _reason} ->
        empty_collected()
    end
  end

  defp drain_collector(collector) do
    ref = Process.monitor(collector)
    send(collector, {:done, self()})

    receive do
      {:collected, state} ->
        Process.demonitor(ref, [:flush])
        state

      {:DOWN, ^ref, :process, ^collector, _reason} ->
        empty_collected()
    end
  end

  defp empty_collected do
    %{config_keys: MapSet.new(), db_tables: MapSet.new(), files_read: MapSet.new()}
  end

  defp collect_app_modules(apps) do
    apps
    |> Enum.flat_map(fn app ->
      case :application.get_key(app, :modules) do
        {:ok, mods} -> mods
        _ -> []
      end
    end)
    |> Enum.uniq()
  end

  defp traced_global_funs do
    base = [
      {Application, :get_env},
      {Application, :fetch_env},
      {Application, :fetch_env!},
      {Application, :get_all_env},
      {Code, :require_file},
      {Code, :eval_file},
      {File, :read},
      {File, :read!},
      {File, :ls},
      {File, :ls!},
      {File, :open},
      {File, :open!},
      {File, :stream!},
      {File, :exists?},
      {File, :regular?},
      {File, :dir?}
    ]

    if Code.ensure_loaded?(Postgrex) do
      base ++ [{Postgrex, :query}, {Postgrex, :query!}]
    else
      base
    end
  end

  defp attach_telemetry(_handler_id, [], _collector), do: :ok

  defp attach_telemetry(handler_id, ecto_events, collector) do
    if Code.ensure_loaded?(:telemetry) do
      :telemetry.attach_many(handler_id, ecto_events, &__MODULE__.handle_ecto_event/4, collector)
    end
  end

  defp detach_telemetry(_handler_id, []), do: :ok

  defp detach_telemetry(handler_id, _ecto_events) do
    if Code.ensure_loaded?(:telemetry) do
      :telemetry.detach(handler_id)
    end
  end

  @doc false
  def handle_ecto_event(_event, _measurements, %{query: sql}, collector) when is_binary(sql) do
    for tbl <- extract_tables(sql) do
      send(collector, {:table, tbl})
    end
  end

  def handle_ecto_event(_event, _measurements, _meta, _collector), do: :ok

  defp collect_loop(state) do
    receive do
      {:trace, _pid, :call, {Application, fun, [app, key | _]}}
      when fun in [:get_env, :fetch_env, :fetch_env!] and is_atom(app) and
             app not in @ignored_config_apps ->
        entry = "#{app}:#{format_key(key)}"
        collect_loop(%{state | config_keys: MapSet.put(state.config_keys, entry)})

      {:trace, _pid, :call, {Application, :get_all_env, [app]}}
      when is_atom(app) and app not in @ignored_config_apps ->
        entry = "#{app}:*"
        collect_loop(%{state | config_keys: MapSet.put(state.config_keys, entry)})

      {:trace, _pid, :call, {Code, fun, [path | _]}}
      when fun in [:require_file, :eval_file] and is_binary(path) ->
        rel = normalize_path(path, state.cwd)

        state =
          if repo_file?(rel),
            do: %{state | files_read: MapSet.put(state.files_read, rel)},
            else: state

        collect_loop(state)

      {:trace, _pid, :call, {File, fun, [path | _]}}
      when fun in [:read, :read!, :ls, :ls!, :open, :open!, :stream!, :exists?, :regular?, :dir?] and
             is_binary(path) ->
        rel = normalize_path(path, state.cwd)

        state =
          if repo_file?(rel),
            do: %{state | files_read: MapSet.put(state.files_read, rel)},
            else: state

        collect_loop(state)

      {:trace, _pid, :call, {Postgrex, fun, [_conn, sql | _]}}
      when fun in [:query, :query!] and is_binary(sql) ->
        db_tables =
          Enum.reduce(extract_tables(sql), state.db_tables, &MapSet.put(&2, &1))

        collect_loop(%{state | db_tables: db_tables})

      {:table, tbl} ->
        collect_loop(%{state | db_tables: MapSet.put(state.db_tables, tbl)})

      {:reset, ref, from} ->
        fresh = %{
          state
          | config_keys: MapSet.new(),
            db_tables: MapSet.new(),
            files_read: MapSet.new()
        }

        send(from, {:reset_ok, ref})
        collect_loop(fresh)

      {:snapshot, ref, from} ->
        send(from, {:snapshot_ok, ref, state})
        collect_loop(state)

      {:done, from} ->
        send(from, {:collected, state})

      _other ->
        collect_loop(state)
    end
  end

  defp repo_file?(""), do: false
  defp repo_file?("."), do: false

  defp repo_file?(rel) do
    not Enum.any?(@excluded_prefixes, &String.starts_with?(rel, &1)) and
      not String.starts_with?(rel, "..")
  end

  defp normalize_path(path, cwd), do: path |> Path.expand(cwd) |> Path.relative_to(cwd)

  defp format_key(key) when is_atom(key), do: module_name(key)
  defp format_key(key), do: to_string(key)

  defp sort_uniq(list), do: list |> Enum.uniq() |> Enum.sort()

  defp module_name(atom) do
    case Atom.to_string(atom) do
      "Elixir." <> rest -> rest
      other -> other
    end
  end
end

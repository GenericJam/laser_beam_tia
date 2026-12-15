defmodule LaserBeamTia.CompilerGraph do
  @moduledoc """
  Extracts compile-time dependency intelligence straight from Elixir's Mix compiler manifest
  (`compile.elixir`) and loaded BEAM module attributes — with zero subprocesses:

  1. **Compile-time & export dependents** (`compile_dependents`: `%{source_mod => [dependent_mods]}`):
     When a macro, struct, behaviour, Ash DSL extension, or compile-time constant in `ModA` changes,
     every module that compiled against `ModA` is transitively expanded — catching inlined values
     without forcing a full-suite fallback on macro files.
  2. **Compile-time config keys** (`compile_env_by_module`: `%{mod => ["app:key", ...]}`):
     Captures `Application.compile_env/2,3` keys baked into modules at compile time (which never
     call `Application.get_env` at test runtime).
  3. **`@external_resource` files** (`external_resources_by_module`: `%{mod => [rel_path, ...]}`):
     Captures templates, `.tsv`, `.md`, and fixture files embedded at compile time.
  """

  @compile {:no_warn_undefined, [Mix.Compilers.Elixir, Mix.Project]}

  alias Mix.Compilers.Elixir, as: ElixirCompiler

  @type t :: %{
          compile_dependents: %{String.t() => [String.t()]},
          compile_env_by_module: %{String.t() => [String.t()]},
          external_resources_by_module: %{String.t() => [String.t()]}
        }

  @doc """
  Reads the compile-time dependency graph for `manifest_paths` (defaults to the current Mix
  project's `compile.elixir` manifest when running under Mix) and merges `@external_resource`
  attributes from `app_mods`.
  """
  @spec build(keyword()) :: t()
  def build(opts \\ []) do
    cwd = Keyword.get(opts, :cwd, File.cwd!())
    app_mods = Keyword.get(opts, :app_mods, [])
    manifest_paths = Keyword.get_lazy(opts, :manifest_paths, &default_manifest_paths/0)

    raw_sources =
      manifest_paths
      |> Enum.filter(&File.regular?/1)
      |> Enum.map(&read_raw_sources/1)
      |> Enum.reject(&(&1 == %{}))

    all_app_mods =
      raw_sources
      |> Enum.flat_map(&Map.values/1)
      |> Enum.flat_map(&source_defined_modules/1)
      |> MapSet.new()

    from_manifests =
      raw_sources
      |> Enum.map(&extract_from_sources(&1, cwd, all_app_mods))
      |> merge_graphs()

    attr_externals = collect_module_external_resources(app_mods, cwd)

    %{
      from_manifests
      | external_resources_by_module:
          merge_list_maps(from_manifests.external_resources_by_module, attr_externals)
    }
  end

  @doc """
  Expands `seed_modules` transitively through `compile_dependents` so editing a macro, struct, or
  compile-time constant automatically includes every module compiled against it.
  """
  @spec expand_compile_dependents([String.t()], %{String.t() => [String.t()]}) :: [String.t()]
  def expand_compile_dependents(seed_modules, compile_dependents)
      when is_list(seed_modules) and is_map(compile_dependents) do
    seed_set = MapSet.new(seed_modules)
    bfs(seed_modules, compile_dependents, seed_set) |> Enum.sort()
  end

  defp bfs([], _graph, visited), do: visited

  defp bfs([mod | rest], graph, visited) do
    dependents = Map.get(graph, mod, [])

    {new_queue, new_visited} =
      Enum.reduce(dependents, {rest, visited}, fn dep, {q, seen} ->
        if MapSet.member?(seen, dep) do
          {q, seen}
        else
          {[dep | q], MapSet.put(seen, dep)}
        end
      end)

    bfs(new_queue, graph, new_visited)
  end

  @doc "Merges multiple compiler graphs into one normalized graph."
  @spec merge_graphs([t()]) :: t()
  def merge_graphs(graphs) do
    empty = %{
      compile_dependents: %{},
      compile_env_by_module: %{},
      external_resources_by_module: %{}
    }

    Enum.reduce(graphs, empty, fn g, acc ->
      %{
        compile_dependents: merge_list_maps(acc.compile_dependents, g.compile_dependents),
        compile_env_by_module:
          merge_list_maps(acc.compile_env_by_module, g.compile_env_by_module),
        external_resources_by_module:
          merge_list_maps(acc.external_resources_by_module, g.external_resources_by_module)
      }
    end)
  end

  @doc false
  def read_elixir_manifest(path, cwd) do
    sources = read_raw_sources(path)

    app_mod_set =
      sources
      |> Map.values()
      |> Enum.flat_map(&source_defined_modules/1)
      |> MapSet.new()

    extract_from_sources(sources, cwd, app_mod_set)
  end

  defp read_raw_sources(path) do
    if Code.ensure_loaded?(ElixirCompiler) and
         function_exported?(ElixirCompiler, :read_manifest, 1) do
      case ElixirCompiler.read_manifest(path) do
        {_modules, sources} when is_map(sources) -> sources
        _ -> %{}
      end
    else
      %{}
    end
  rescue
    _ -> %{}
  end

  defp extract_from_sources(sources, cwd, app_mod_set) do
    Enum.reduce(sources, empty_graph(), fn {_src_path, tuple}, acc ->
      defined = source_defined_modules(tuple)

      if defined == [] do
        acc
      else
        defined_names = Enum.map(defined, &module_name/1)
        compile_refs = source_compile_and_export_refs(tuple, app_mod_set)
        compile_env_keys = source_compile_env_keys(tuple)
        external_paths = source_external_paths(tuple, cwd)

        acc
        |> add_dependents(compile_refs, defined_names)
        |> add_per_module(:compile_env_by_module, defined_names, compile_env_keys)
        |> add_per_module(:external_resources_by_module, defined_names, external_paths)
      end
    end)
  end

  defp add_dependents(acc, refs, defined_names) do
    updated =
      Enum.reduce(refs, acc.compile_dependents, fn ref_mod, map ->
        ref_name = module_name(ref_mod)
        others = Enum.reject(defined_names, &(&1 == ref_name))

        if others == [] do
          map
        else
          Map.update(map, ref_name, others, &sort_uniq(&1 ++ others))
        end
      end)

    %{acc | compile_dependents: updated}
  end

  defp add_per_module(acc, _field, _mods, []), do: acc

  defp add_per_module(acc, field, defined_names, values) do
    updated =
      Enum.reduce(defined_names, Map.fetch!(acc, field), fn mod_name, map ->
        Map.update(map, mod_name, values, &sort_uniq(&1 ++ values))
      end)

    Map.put(acc, field, updated)
  end

  # Elixir 1.18/1.19 `:source` record layout in `compile.elixir`:
  #   4: compile_references, 5: export_references, 7: compile_env, 8: external, 11: modules
  defp source_defined_modules(tuple) when is_tuple(tuple) and tuple_size(tuple) >= 12 do
    case elem(tuple, 11) do
      mods when is_list(mods) -> Enum.filter(mods, &is_atom/1)
      _ -> []
    end
  end

  defp source_defined_modules(_), do: []

  defp source_compile_and_export_refs(tuple, app_mod_set)
       when is_tuple(tuple) and tuple_size(tuple) >= 6 do
    compile_refs = safe_list(elem(tuple, 4))
    export_refs = safe_list(elem(tuple, 5))

    (compile_refs ++ export_refs)
    |> Enum.filter(&(is_atom(&1) and MapSet.member?(app_mod_set, &1)))
    |> Enum.uniq()
  end

  defp source_compile_and_export_refs(_, _), do: []

  defp source_compile_env_keys(tuple) when is_tuple(tuple) and tuple_size(tuple) >= 8 do
    tuple
    |> elem(7)
    |> safe_list()
    |> Enum.flat_map(fn
      {app, [key | _], _val} when is_atom(app) -> ["#{app}:#{format_key(key)}"]
      {app, key, _val} when is_atom(app) and is_atom(key) -> ["#{app}:#{format_key(key)}"]
      _ -> []
    end)
    |> sort_uniq()
  end

  defp source_compile_env_keys(_), do: []

  defp source_external_paths(tuple, cwd) when is_tuple(tuple) and tuple_size(tuple) >= 9 do
    tuple
    |> elem(8)
    |> safe_list()
    |> Enum.flat_map(fn
      {path, _, _} when is_binary(path) -> [normalize_path(path, cwd)]
      path when is_binary(path) -> [normalize_path(path, cwd)]
      _ -> []
    end)
    |> Enum.reject(&outside_repo?/1)
    |> sort_uniq()
  end

  defp source_external_paths(_, _), do: []

  defp collect_module_external_resources(app_mods, cwd) do
    Enum.reduce(app_mods, %{}, fn mod, acc ->
      paths =
        mod
        |> external_resources_of()
        |> Enum.map(&normalize_path(&1, cwd))
        |> Enum.reject(&outside_repo?/1)
        |> sort_uniq()

      if paths == [], do: acc, else: Map.put(acc, module_name(mod), paths)
    end)
  end

  defp external_resources_of(mod) do
    case mod.__info__(:attributes) do
      attrs when is_list(attrs) ->
        attrs
        |> Keyword.get_values(:external_resource)
        |> List.flatten()
        |> Enum.filter(&is_binary/1)

      _ ->
        []
    end
  rescue
    _ -> []
  end

  defp default_manifest_paths do
    if Code.ensure_loaded?(Mix.Project) and Mix.Project.get() != nil do
      if Mix.Project.umbrella?() do
        build_lib = Path.join(Mix.Project.build_path(), "lib")

        Mix.Project.apps_paths()
        |> Map.keys()
        |> Enum.map(fn app ->
          Path.join([build_lib, Atom.to_string(app), ".mix", "compile.elixir"])
        end)
      else
        [Path.join(Mix.Project.manifest_path(), "compile.elixir")]
      end
    else
      []
    end
  end

  defp empty_graph do
    %{
      compile_dependents: %{},
      compile_env_by_module: %{},
      external_resources_by_module: %{}
    }
  end

  defp merge_list_maps(a, b) do
    Map.merge(a, b, fn _k, v1, v2 -> sort_uniq(v1 ++ v2) end)
  end

  defp safe_list(list) when is_list(list), do: list
  defp safe_list(_), do: []

  defp sort_uniq(list), do: list |> Enum.uniq() |> Enum.sort()

  defp normalize_path(path, cwd), do: path |> Path.expand(cwd) |> Path.relative_to(cwd)

  defp outside_repo?(rel),
    do: rel == "" or String.starts_with?(rel, "/") or String.starts_with?(rel, "..")

  defp format_key(key) when is_atom(key), do: module_name(key)
  defp format_key(key), do: to_string(key)

  defp module_name(atom) do
    case Atom.to_string(atom) do
      "Elixir." <> rest -> rest
      other -> other
    end
  end
end

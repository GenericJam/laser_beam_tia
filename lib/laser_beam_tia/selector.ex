defmodule LaserBeamTia.Selector do
  @moduledoc """
  Matches classified git diff breakers against a recorded `LaserBeamTia.Manifest` — supporting
  exact function-level (`"Mod.fun/arity"`) JIT matching, transitive `compile_dependents`
  expansion, Untested-Diff X-Ray (`uncovered_functions`), fail-fast risk & duration ordering,
  and `disjoint?/2` proofs for concurrent merge-queue batching.
  """

  alias LaserBeamTia.{CompilerGraph, DiffClassifier, Manifest}

  # Display-only caps for GitHub Step Summary Markdown tables (never truncate selection data).
  # Keeps per-file reports for 300+ test suites phone-scannable and well below GitHub's 1 MB limit.
  @max_selected_table_rows 50
  @max_fallback_table_rows 20
  @max_skipped_table_rows 15

  @type selection :: %{
          mode: :selective | :full_fallback,
          fallback_reason: String.t() | nil,
          selected_units: [String.t()],
          skipped_units: [String.t()],
          new_test_files: [String.t()],
          always_run_tests: [String.t()],
          selected_test_files: [String.t()],
          expanded_modules: [String.t()],
          uncovered_functions: [String.t()],
          reasons_by_unit: %{String.t() => [String.t()]},
          changed_files: [String.t()]
        }

  @doc """
  Selects impacted units and concrete test files (ordered fail-fast by risk tier and recorded
  `duration_ms`) from `manifest` given a `DiffClassifier.classification()`.

  Options:
  - `:cwd` — when provided, filters `new_test_files`, `always_run_tests`, and
    `selected_test_files` to files that currently exist on disk so deleted test files are never
    passed to `mix test`.
  - `:always_run_tests` — list of test file paths (e.g. repo-wide ratchet or architecture tests)
    that must run on every selective invocation regardless of the diff.
  """
  @spec select(Manifest.t(), DiffClassifier.classification(), keyword()) :: selection()
  def select(%{units: units} = manifest, classification, opts \\ []) when is_map(units) do
    cwd = Keyword.get(opts, :cwd)
    all_units = units |> Map.keys() |> Enum.sort()
    new_test_files = find_new_test_files(units, classification.test_files, cwd)

    always_run_tests =
      opts
      |> Keyword.get(:always_run_tests, [])
      |> filter_existing(cwd)
      |> Enum.uniq()
      |> Enum.sort()

    case classification.full_fallback_reason do
      reason when is_binary(reason) ->
        build_fallback_selection(
          units,
          all_units,
          reason,
          new_test_files,
          always_run_tests,
          classification.changed_files,
          cwd
        )

      nil ->
        compile_deps = Map.get(manifest, :compile_dependents, %{})

        select_units(
          units,
          all_units,
          compile_deps,
          classification,
          new_test_files,
          always_run_tests,
          cwd
        )
    end
  end

  @doc """
  Returns `true` iff two selections are both `:selective` and touch completely disjoint sets of
  units and test files — proving two concurrent PRs cannot collide in a merge queue.
  """
  @spec disjoint?(selection(), selection()) :: boolean()
  def disjoint?(%{mode: :selective} = a, %{mode: :selective} = b) do
    MapSet.disjoint?(MapSet.new(a.selected_units), MapSet.new(b.selected_units)) and
      MapSet.disjoint?(MapSet.new(a.selected_test_files), MapSet.new(b.selected_test_files))
  end

  def disjoint?(_a, _b), do: false

  @doc "Formats a `selection()` as a concise GitHub Step Summary Markdown report."
  @spec format_markdown(selection(), keyword()) :: String.t()
  def format_markdown(selection, opts \\ []) do
    selected_count = length(selection.selected_units)
    skipped_count = length(selection.skipped_units)
    total = selected_count + skipped_count
    failed_units = Keyword.get(opts, :failed_units, [])

    header = format_header(selection, selected_count, skipped_count, total)
    accuracy_line = format_accuracy(selection, failed_units)
    table = format_table(selection, selected_count, skipped_count)
    truncated_selected = format_truncated_selected(selection.mode, selected_count)
    skipped_summary = format_skipped_summary(skipped_count)
    new_tests_line = format_new_tests(selection.new_test_files)
    uncovered_line = format_uncovered(Map.get(selection, :uncovered_functions, []))

    header <>
      accuracy_line <>
      table <> truncated_selected <> skipped_summary <> new_tests_line <> uncovered_line
  end

  @doc """
  Formats a `selection()` as newline-separated test file paths (fail-fast ordered) ready to pass
  to `mix test`. Returns `fallback_token` (default `"ALL"`) when `selection.mode == :full_fallback`.
  """
  @spec format_files(selection(), keyword()) :: String.t()
  def format_files(selection, opts \\ []) do
    fallback_token = Keyword.get(opts, :fallback_token, "ALL")

    case selection.mode do
      :full_fallback -> fallback_token
      :selective -> Enum.join(selection.selected_test_files, "\n")
    end
  end

  @doc "Encodes a `selection()` to JSON."
  @spec to_json(selection()) :: String.t()
  def to_json(selection) do
    %{
      "mode" => Atom.to_string(selection.mode),
      "fallback_reason" => selection.fallback_reason,
      "selected_units" => selection.selected_units,
      "skipped_units" => selection.skipped_units,
      "new_test_files" => selection.new_test_files,
      "always_run_tests" => selection.always_run_tests,
      "selected_test_files" => selection.selected_test_files,
      "expanded_modules" => selection.expanded_modules,
      "uncovered_functions" => Map.get(selection, :uncovered_functions, []),
      "reasons_by_unit" => selection.reasons_by_unit,
      "changed_files" => selection.changed_files
    }
    |> :json.encode()
    |> IO.iodata_to_binary()
  end

  # --- selection internals ----------------------------------------------------

  defp build_fallback_selection(
         units,
         all_units,
         reason,
         new_test_files,
         always_run_tests,
         changed_files,
         cwd
       ) do
    selected_test_files =
      collect_selected_test_files(units, all_units, %{}, new_test_files, always_run_tests, cwd)

    %{
      mode: :full_fallback,
      fallback_reason: reason,
      selected_units: all_units,
      skipped_units: [],
      new_test_files: new_test_files,
      always_run_tests: always_run_tests,
      selected_test_files: selected_test_files,
      expanded_modules: [],
      uncovered_functions: [],
      reasons_by_unit: Map.new(all_units, &{&1, ["fallback:#{reason}"]}),
      changed_files: changed_files
    }
  end

  defp select_units(
         units,
         all_units,
         compile_deps,
         classification,
         new_test_files,
         always_run_tests,
         cwd
       ) do
    case unmapped_config_keys(classification.config_keys, units) do
      [] ->
        build_selective_result(
          units,
          all_units,
          compile_deps,
          classification,
          new_test_files,
          always_run_tests,
          cwd
        )

      unmapped ->
        reason = "unmapped config key changed: #{Enum.join(unmapped, ", ")}"

        build_fallback_selection(
          units,
          all_units,
          reason,
          new_test_files,
          always_run_tests,
          classification.changed_files,
          cwd
        )
    end
  end

  defp build_selective_result(
         units,
         all_units,
         compile_deps,
         classification,
         new_test_files,
         always_run_tests,
         cwd
       ) do
    direct_mods = MapSet.new(classification.modules)
    changed_funs = Map.get(classification, :functions, [])
    direct_funs = MapSet.new(changed_funs)
    fun_mods = changed_funs |> Enum.map(&mfa_module/1) |> Enum.reject(&is_nil/1) |> MapSet.new()

    # Expand compile_dependents for edited whole modules AND for any edited function whose module
    # appears as a compile-time dependency of downstream modules (e.g., macro helper functions).
    compile_seeds =
      (classification.modules ++ Enum.filter(fun_mods, &Map.has_key?(compile_deps, &1)))
      |> Enum.uniq()

    expanded_list = CompilerGraph.expand_compile_dependents(compile_seeds, compile_deps)

    transitive_mods =
      expanded_list
      |> Enum.reject(&MapSet.member?(direct_mods, &1))
      |> MapSet.new()

    cfg_set = MapSet.new(classification.config_keys)

    cfg_apps =
      classification.config_keys
      |> Enum.map(&config_app_prefix/1)
      |> Enum.reject(&is_nil/1)
      |> MapSet.new()

    breakers = %{
      direct_mods: direct_mods,
      direct_funs: direct_funs,
      fun_mods: fun_mods,
      transitive_mods: transitive_mods,
      cfg_set: cfg_set,
      cfg_apps: cfg_apps,
      tbl_set: MapSet.new(classification.db_tables),
      test_set: MapSet.new(classification.test_files),
      always_set: MapSet.new(always_run_tests),
      changed_files: classification.files
    }

    reasons_by_unit =
      Enum.reduce(all_units, %{}, fn unit, acc ->
        entry = Map.fetch!(units, unit)
        reasons = unit_reasons(entry, breakers)
        if reasons == [], do: acc, else: Map.put(acc, unit, reasons)
      end)

    selected = reasons_by_unit |> Map.keys() |> Enum.sort()
    skipped = all_units -- selected

    selected_test_files =
      collect_selected_test_files(
        units,
        selected,
        reasons_by_unit,
        new_test_files,
        always_run_tests,
        cwd
      )

    uncovered_functions = find_uncovered_functions(changed_funs, units)

    %{
      mode: :selective,
      fallback_reason: nil,
      selected_units: selected,
      skipped_units: skipped,
      new_test_files: new_test_files,
      always_run_tests: always_run_tests,
      selected_test_files: selected_test_files,
      expanded_modules: MapSet.to_list(transitive_mods) |> Enum.sort(),
      uncovered_functions: uncovered_functions,
      reasons_by_unit: reasons_by_unit,
      changed_files: classification.changed_files
    }
  end

  defp unit_reasons(entry, breakers) do
    always_hits =
      entry.test_files
      |> Enum.filter(&MapSet.member?(breakers.always_set, &1))
      |> Enum.map(&"always_run:#{&1}")

    direct_tests =
      entry.test_files
      |> Enum.filter(&MapSet.member?(breakers.test_set, &1))
      |> Enum.map(&"test:#{&1}")

    mods =
      entry.modules
      |> Enum.filter(&MapSet.member?(breakers.direct_mods, &1))
      |> Enum.map(&"module:#{&1}")

    funs = match_functions(entry, breakers.direct_funs, breakers.fun_mods)

    compile_mods =
      entry.modules
      |> Enum.filter(&MapSet.member?(breakers.transitive_mods, &1))
      |> Enum.map(&"compile_dep:#{&1}")

    cfgs =
      entry.config_keys
      |> Enum.filter(&config_breaker_hit?(&1, breakers.cfg_set, breakers.cfg_apps))
      |> Enum.map(&"config:#{&1}")

    tbls =
      entry.db_tables
      |> Enum.filter(&MapSet.member?(breakers.tbl_set, &1))
      |> Enum.map(&"table:#{&1}")

    files =
      entry.files_read
      |> Enum.filter(&file_breaker_hit?(&1, breakers.changed_files))
      |> Enum.map(&"file:#{&1}")

    Enum.uniq(
      always_hits ++ direct_tests ++ funs ++ mods ++ compile_mods ++ cfgs ++ tbls ++ files
    )
  end

  defp match_functions(_entry, direct_funs, _fun_mods) when map_size(direct_funs) == 0, do: []

  defp match_functions(entry, direct_funs, fun_mods) do
    recorded_funs = Map.get(entry, :functions, [])

    if recorded_funs == [] do
      # Backwards-compatibility with v2 manifests that recorded modules only.
      entry.modules
      |> Enum.filter(&MapSet.member?(fun_mods, &1))
      |> Enum.map(&"module:#{&1}")
    else
      recorded_funs
      |> Enum.filter(&MapSet.member?(direct_funs, &1))
      |> Enum.map(&"fn:#{&1}")
    end
  end

  defp find_uncovered_functions([], _units), do: []

  defp find_uncovered_functions(changed_funs, units) do
    has_function_data? =
      units |> Map.values() |> Enum.any?(fn e -> Map.get(e, :functions, []) != [] end)

    if has_function_data? do
      covered =
        units
        |> Map.values()
        |> Enum.flat_map(&Map.get(&1, :functions, []))
        |> MapSet.new()

      changed_funs
      |> Enum.reject(&MapSet.member?(covered, &1))
      |> Enum.uniq()
      |> Enum.sort()
    else
      []
    end
  end

  defp unmapped_config_keys([], _units), do: []

  defp unmapped_config_keys(changed_keys, units) do
    recorded =
      units
      |> Map.values()
      |> Enum.flat_map(& &1.config_keys)
      |> MapSet.new()

    Enum.reject(changed_keys, fn key ->
      app = config_app_prefix(key)
      MapSet.member?(recorded, key) or (is_binary(app) and MapSet.member?(recorded, "#{app}:*"))
    end)
    |> Enum.sort()
  end

  defp find_new_test_files(units, changed_test_files, cwd) do
    known_test_files =
      units
      |> Map.values()
      |> Enum.flat_map(& &1.test_files)
      |> MapSet.new()

    changed_test_files
    |> Enum.reject(&MapSet.member?(known_test_files, &1))
    |> filter_existing(cwd)
    |> Enum.uniq()
    |> Enum.sort()
  end

  # Fail-fast ordering: direct test/new tests -> direct fn/module hits -> transitive/config/table/file
  # -> always_run, sorting fastest (lowest duration_ms) first within each tier.
  defp collect_selected_test_files(
         units,
         selected_units,
         reasons_by_unit,
         new_test_files,
         always_run_tests,
         cwd
       ) do
    file_ranks =
      Enum.reduce(selected_units, %{}, fn unit, acc ->
        entry = Map.fetch!(units, unit)
        tier = unit_priority_tier(Map.get(reasons_by_unit, unit, []))
        dur = Map.get(entry, :duration_ms) || 0

        Enum.reduce(entry.test_files, acc, fn file, inner ->
          Map.update(inner, file, {tier, dur}, fn cur -> min(cur, {tier, dur}) end)
        end)
      end)

    file_ranks =
      Enum.reduce(new_test_files, file_ranks, fn file, acc ->
        Map.update(acc, file, {0, 0}, fn cur -> min(cur, {0, 0}) end)
      end)

    file_ranks =
      Enum.reduce(always_run_tests, file_ranks, fn file, acc ->
        Map.put_new(acc, file, {3, 0})
      end)

    file_ranks
    |> Map.keys()
    |> filter_existing(cwd)
    |> Enum.sort_by(fn file ->
      {tier, dur} = Map.fetch!(file_ranks, file)
      {tier, dur, file}
    end)
  end

  defp unit_priority_tier([]), do: 3

  defp unit_priority_tier(reasons) do
    reasons
    |> Enum.map(&reason_tier/1)
    |> Enum.min()
  end

  defp reason_tier("test:" <> _), do: 0
  defp reason_tier("fn:" <> _), do: 1
  defp reason_tier("module:" <> _), do: 1
  defp reason_tier("always_run:" <> _), do: 3
  defp reason_tier(_), do: 2

  defp filter_existing(files, nil), do: files

  defp filter_existing(files, cwd) when is_binary(cwd) do
    Enum.filter(files, fn rel -> File.regular?(Path.join(cwd, rel)) end)
  end

  defp config_breaker_hit?(recorded_key, cfg_set, cfg_apps) do
    if String.ends_with?(recorded_key, ":*") do
      app = String.trim_trailing(recorded_key, ":*")
      MapSet.member?(cfg_apps, app)
    else
      MapSet.member?(cfg_set, recorded_key)
    end
  end

  defp config_app_prefix(key) do
    case String.split(key, ":", parts: 2) do
      [app, _] -> app
      _ -> nil
    end
  end

  defp mfa_module(mfa) do
    case String.split(mfa, "/") do
      [mod_fun, _arity] ->
        parts = String.split(mod_fun, ".")
        if length(parts) >= 2, do: parts |> Enum.drop(-1) |> Enum.join("."), else: nil

      _ ->
        nil
    end
  end

  defp file_breaker_hit?(recorded_path, changed_files) do
    dir_prefix = String.trim_trailing(recorded_path, "/") <> "/"

    Enum.any?(changed_files, fn changed ->
      changed == recorded_path or String.starts_with?(changed, dir_prefix)
    end)
  end

  # --- Markdown formatting ----------------------------------------------------

  defp format_header(%{mode: :full_fallback} = selection, selected_count, _skipped, total) do
    "### LaserBeamTia Shadow Report — Full Fallback (`#{selected_count}/#{total}` targets)\n\n" <>
      "**Fallback reason:** `#{selection.fallback_reason}`\n"
  end

  defp format_header(%{mode: :selective} = selection, selected_count, skipped_count, total) do
    new_count = length(selection.new_test_files)

    if new_count > 0 do
      total_with_new = total + new_count
      run_with_new = selected_count + new_count

      pct =
        if total_with_new > 0,
          do: Float.round(skipped_count / total_with_new * 100.0, 1),
          else: 0.0

      "### LaserBeamTia Shadow Report — Selective (`#{run_with_new}/#{total_with_new}` targets: " <>
        "#{selected_count} existing + #{new_count} new, would skip **#{pct}%**)\n"
    else
      pct = if total > 0, do: Float.round(skipped_count / total * 100.0, 1), else: 0.0

      "### LaserBeamTia Shadow Report — Selective (`#{selected_count}/#{total}` targets, would skip **#{pct}%**)\n"
    end
  end

  defp format_accuracy(_selection, []), do: ""

  defp format_accuracy(selection, failed) do
    selected_all =
      MapSet.new(
        selection.selected_units ++ selection.new_test_files ++ selection.always_run_tests
      )

    missed = Enum.reject(failed, &MapSet.member?(selected_all, &1))

    if missed == [] do
      "\n**Shadow accuracy:** ✅ CAUGHT all #{length(failed)} failing target(s): `#{Enum.join(failed, ", ")}`\n"
    else
      "\n**Shadow accuracy:** ❌ MISSED #{length(missed)} failing target(s): `#{Enum.join(missed, ", ")}`\n"
    end
  end

  defp format_table(selection, selected_count, skipped_count) do
    rows = format_selected_rows(selection, selected_count)
    new_rows = format_new_test_rows(selection)
    skipped_rows = format_skipped_rows(selection.skipped_units, skipped_count)
    body_rows = [rows, new_rows, skipped_rows] |> Enum.reject(&(&1 == "")) |> Enum.join("\n")

    if body_rows == "" do
      ""
    else
      """

      | Target | Decision | Breakers Hit |
      |---|---|---|
      #{body_rows}
      """
    end
  end

  defp format_new_test_rows(%{mode: :full_fallback}), do: ""

  defp format_new_test_rows(%{new_test_files: files}) do
    Enum.map_join(files, "\n", fn file -> "| `#{file}` | Run | new_test |" end)
  end

  defp format_selected_rows(%{mode: :full_fallback}, selected_count)
       when selected_count > @max_fallback_table_rows,
       do: ""

  defp format_selected_rows(selection, _selected_count) do
    selection.selected_units
    |> Enum.take(@max_selected_table_rows)
    |> Enum.map_join("\n", fn unit ->
      reasons = selection.reasons_by_unit |> Map.get(unit, []) |> Enum.join(", ")
      "| `#{unit}` | Run | #{reasons} |"
    end)
  end

  defp format_skipped_rows(_skipped, skipped_count) when skipped_count > @max_skipped_table_rows,
    do: ""

  defp format_skipped_rows(skipped, _skipped_count) do
    Enum.map_join(skipped, "\n", fn unit -> "| `#{unit}` | Skip | no breaker hit |" end)
  end

  defp format_truncated_selected(:full_fallback, _count), do: ""

  defp format_truncated_selected(_mode, count) when count > @max_selected_table_rows,
    do: "\n_...and #{count - @max_selected_table_rows} more selected target(s)._\n"

  defp format_truncated_selected(_mode, _count), do: ""

  defp format_skipped_summary(count) when count > @max_skipped_table_rows,
    do: "\n_Skipped #{count} unchanged target(s)._\n"

  defp format_skipped_summary(_count), do: ""

  defp format_new_tests([]), do: ""

  defp format_new_tests(files),
    do: "\n**New/unmapped test files (always run):** `#{Enum.join(files, ", ")}`\n"

  defp format_uncovered([]), do: ""

  defp format_uncovered(funs),
    do: "\n**⚠️ Untested diff (0 recorded tests cover):** `#{Enum.join(funs, ", ")}`\n"
end

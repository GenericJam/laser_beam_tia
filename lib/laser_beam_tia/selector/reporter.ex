defmodule LaserBeamTia.Selector.Reporter do
  @moduledoc false

  # Display-only caps for GitHub Step Summary Markdown tables (never truncate selection data).
  # Keeps per-file reports for 300+ test suites phone-scannable and well below GitHub's 1 MB limit.
  @max_selected_table_rows 50
  @max_fallback_table_rows 20
  @max_skipped_table_rows 15

  @doc "Formats a selection as a concise GitHub Step Summary Markdown report."
  @spec format_markdown(map(), keyword()) :: String.t()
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

  @doc "Formats a selection as newline-separated test file paths or `fallback_token`."
  @spec format_files(map(), keyword()) :: String.t()
  def format_files(selection, opts \\ []) do
    fallback_token = Keyword.get(opts, :fallback_token, "ALL")

    case selection.mode do
      :full_fallback -> fallback_token
      :selective -> Enum.join(selection.selected_test_files, "\n")
    end
  end

  @doc "Encodes a selection to JSON."
  @spec to_json(map()) :: String.t()
  def to_json(selection) do
    %{
      "mode" => Atom.to_string(selection.mode),
      "fallback_reason" => selection.fallback_reason || :null,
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

  defp format_header(%{mode: :full_fallback} = selection, selected_count, _skipped, total) do
    "### LaserBeamTia Report — Full Fallback (`#{selected_count}/#{total}` targets)\n\n" <>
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

      "### LaserBeamTia Report — Selective (`#{run_with_new}/#{total_with_new}` targets: " <>
        "#{selected_count} existing + #{new_count} new, would skip **#{pct}%**)\n"
    else
      pct = if total > 0, do: Float.round(skipped_count / total * 100.0, 1), else: 0.0

      "### LaserBeamTia Report — Selective (`#{selected_count}/#{total}` targets, would skip **#{pct}%**)\n"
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

      | Target | Decision | Signals Hit |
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
    Enum.map_join(skipped, "\n", fn unit -> "| `#{unit}` | Skip | no signal hit |" end)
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

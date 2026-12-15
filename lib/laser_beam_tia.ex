defmodule LaserBeamTia do
  @moduledoc """
  BEAM-native Test Impact Analysis (TIA) for ExUnit — zero runtime dependencies,
  pure Elixir 1.18+ / OTP 27+.

  `LaserBeamTia` captures **seven deterministic runtime and compile-time dependency signals**
  directly inside the BEAM:

  1. **Modules executed** — OTP 27+ native JIT `:code.set_coverage_mode(:function_counters)`
     (~4 ms to read 800+ modules, near-zero runtime overhead), with automatic
     `:erlang.trace_pattern(:call_count)` fallback on non-JIT runtimes.
  2. **Compile-time & macro dependencies** — reads Elixir's `compile.elixir` manifest
     (single-app or umbrella) to expand changed macros, structs, protocols, behaviours, and
     Ash/Phoenix DSL extensions transitively without forcing a full-suite fallback.
  3. **Compile-time config keys (`Application.compile_env`)** — captured from `compile.elixir`.
  4. **Runtime config keys (`Application.{get_env,fetch_env,fetch_env!,get_all_env}`)** —
     captured via isolated OTP 27+ `:trace` sessions and paired with epoch-aware AST diffing
     of `config/*.exs`.
  5. **Database tables queried** — auto-discovered Ecto Telemetry SQL extraction plus raw
     `Postgrex.query/query!` tracing, paired with AST extraction of `priv/*/migrations/*.exs`.
  6. **Compile-time `@external_resource` files** — `.heex` templates, fixtures, `.tsv`, `.json`.
  7. **Runtime files & scripts** — `File.*` and `Code.{require_file,eval_file}` across spawned
     processes.

  See `Mix.Tasks.LaserBeamTia.Record`, `Mix.Tasks.LaserBeamTia.Merge`, and
  `Mix.Tasks.LaserBeamTia.Select` for CLI usage.
  """

  alias LaserBeamTia.{DiffClassifier, Manifest, Recorder, Selector}

  @doc "Returns the `LaserBeamTia` package version."
  @spec version() :: String.t()
  def version, do: "0.2.0"

  @doc "Delegates to `LaserBeamTia.Recorder.record/2`."
  @spec record(keyword(), (-> result)) :: {result, Recorder.record()} when result: term()
  defdelegate record(opts, fun), to: Recorder

  @doc "Delegates to `LaserBeamTia.Selector.select/3`."
  @spec select(Manifest.t(), DiffClassifier.classification(), keyword()) :: Selector.selection()
  defdelegate select(manifest, classification, opts \\ []), to: Selector
end

# Changelog

All notable changes to `laser_beam_tia` will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.2.2] - 2026-12-14

### Fixed
- **Prevent OTP 28 `asmjit` `JitAllocator` abort on 4,000+ module suites (`LaserBeamTia.Recorder`):** Immediately resets `:code.set_coverage_mode(:none)` after ensuring app modules have counters attached. Already-loaded app modules retain their native JIT function counters, while dynamically compiled `*_test.exs` and mock modules stop allocating JIT coverage blocks.

## [0.2.1] - 2026-12-14

### Fixed
- **Crash-proof `LaserBeamTia.ExUnit.maybe_record/1` and `LaserBeamTia.FailureFormatter`:** Wrapped both recorder startup and `ExUnit.after_suite` manifest writing in `rescue`/`catch` logging non-fatal warnings (`Logger.warning`) so recording errors (e.g., unwritable output paths or unexpected runtime states) can never fail a CI test partition.
- Added function count (`functions=...`) to `LaserBeamTia.ExUnit.maybe_record/1` completion log line.

## [0.2.0] - 2026-12-14

### Added
- **Function-level `{Module, fun, arity}` (MFA) JIT coverage (`Recorder`, `Manifest` v3, `FunctionDiff`, `Selector`):**
  - Retains exact `{fun, arity}` counters from OTP 27+ `:code.get_coverage(:function, mod)` (mapping compiler-generated anonymous/comprehension helpers back to their parent function) instead of collapsing to coarse module booleans.
  - Sound, fail-closed Elixir AST function differ (`LaserBeamTia.FunctionDiff`): isolates edits inside `def`/`defp` bodies (expanding default arguments across all generated arities and binding `@doc`/`@spec`/`@impl` to their target function), while failing closed to whole-module + `compile_dependents` whenever module headers (`use`, `@attr`, `@moduledoc`, `defstruct`, `defmacro`, Ash/Ecto DSL blocks) change.
  - Pure `#` comment edits emit no module/function breakers while still preserving `files` so any source-reading test still executes.
  - Full backwards compatibility with v2 module-only manifests.
- **Untested-Diff X-Ray (`uncovered_functions`):** Surfaces edited functions with 0 recorded covering tests in JSON, Markdown reports, and `mix test.tia`.
- **Fail-fast risk & duration ordering:** `PerFile` records `duration_ms` per test file; `Selector` orders `selected_test_files` by risk tier (direct tests → direct fn/module hits → transitive/config/table/file → always-run) and fastest-first within each tier.
- **Disjoint merge-queue proofs (`Selector.disjoint?/2`):** Proves when two concurrent selective PRs touch non-overlapping test closures.
- **Zero-config `mix test.tia`:** One-command local & CI runner (`mix test.tia --record`, `mix test.tia`, `mix test.tia --ci`, `mix test.tia --dry-run`).

## [0.1.0] - 2026-12-14

### Added
- **OTP 27+ native JIT function coverage (`LaserBeamTia.Recorder`)** with automatic `:call_count` fallback, isolated OTP 27+ `:trace` sessions (`:trace.session_create/3`), and race-free `:trace.delivered/2` drain barriers.
- **Single-VM per-file recording (`LaserBeamTia.PerFile` & `mix laser_beam_tia.record --per-file`)** with `--partitions`, `--failed-out`, `--no-deps-check`, `--no-compile`, ExUnit flag forwarding, and automatic Ecto Repo telemetry discovery.
- **Compile-time dependency graph (`LaserBeamTia.CompilerGraph`)** reading Elixir's `compile.elixir` manifests (single-app and umbrella) for transitive compile/export dependents, `Application.compile_env` keys, and `@external_resource` paths.
- **AST diff classification (`LaserBeamTia.DiffClassifier`)** with single-pass chunked `git cat-file --batch` (`LaserBeamTia.GitBlobs`), `defmodule`/`defprotocol`/`defimpl` extraction, epoch-aware `config/*.exs` diffing (ignoring untouched `import_config`), Ecto migration table extraction, monorepo `--subdir` scoping, and `--working-tree` local diffing.
- **Selector (`LaserBeamTia.Selector` & `mix laser_beam_tia.select`)** with transitive compile-dep expansion, unmapped boot-time config safety fallback, `--always-run` ratchet tests, new-test auto-routing, deleted-test filtering, shallow-clone safety, and `markdown` / `json` / `files` output formats.
- **ExUnit integration (`LaserBeamTia.ExUnit` & `LaserBeamTia.FailureFormatter`)** for zero-overhead opt-in recording and exact failing-file shadow accuracy verification.

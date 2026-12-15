# LaserBeamTia

[![CI](https://github.com/Trellys-LLC/laser_beam_tia/actions/workflows/ci.yml/badge.svg)](https://github.com/Trellys-LLC/laser_beam_tia/actions/workflows/ci.yml)

**BEAM-native Test Impact Analysis (TIA) for ExUnit** — zero runtime dependencies, pure Elixir 1.18+ / OTP 27+.

`LaserBeamTia` replaces blind full-suite CI runs and brittle static-only test pickers with **seven deterministic BEAM signals** captured directly inside the Erlang VM:

1. **Exact functions executed (`{Module, fun, arity}`)** — OTP 27+ native JIT `:code.set_coverage_mode(:function_counters)` (~4 ms to read 800+ modules, near-zero runtime overhead) paired with sound Elixir AST function diffing (`LaserBeamTia.FunctionDiff`). Editing one helper inside a large hub module selects only tests that actually reached that function (failing closed to the whole module on `@attr`/`use`/`defmacro`/Ash DSL edits), with automatic `:erlang.trace_pattern(:call_count)` fallback on non-JIT runtimes.
2. **Compile-time, macro & protocol dependencies** — reads Elixir's `compile.elixir` manifest (single-app or umbrella) to expand changed macros, structs, behaviours, protocols, and Ash/Phoenix DSL extensions transitively without forcing a full-suite fallback.
3. **Compile-time config keys (`Application.compile_env`)** — captured per module from `compile.elixir`, even when a test never calls `Application.get_env` at runtime.
4. **Runtime config keys (`Application.{get_env,fetch_env,fetch_env!,get_all_env}`)** — captured through isolated OTP 27+ `:trace` sessions (`:trace.session_create/3`, never interfering with `:dbg` or user tracers) and paired with epoch-aware AST diffing of `config/*.exs` (untouched `import_config "#{config_env()}.exs"` does *not* trigger a false fallback; unmapped boot-time or dependency config keys safely fall back).
5. **Database tables queried** — auto-discovered Ecto Telemetry SQL table extraction (stripping `"schema".` prefixes) plus automatic raw `Postgrex.query`/`query!` tracing, paired with AST extraction of `priv/*/migrations/*.exs`.
6. **Compile-time `@external_resource` files** — `.heex` templates, `.tsv`, `.json`, and `.md` files embedded at compile time.
7. **Runtime files & scripts** — `File.{read,read!,ls,ls!,open,open!,stream!,exists?,regular?,dir?}` and `Code.{require_file,eval_file}` across all spawned processes (`:set_on_spawn`).

---

## Real-World Benchmarks (Dogfooded on Production Ash + Ecto Repos)

Measured on two production Elixir 1.19 / OTP 28 Ash + Ecto repositories — **Grimoire** (`368` test files, `181,267` recorded MFA call edges, `204` compile-graph nodes) and **Trellys Engine** (`4,792` BEAM modules, `2,306` test files, `1,180` compile-graph nodes):

| Metric | Measured Result |
|---|---|
| JIT counter read across 872 loaded modules | **~4.5 ms** |
| ExUnit runtime overhead (`120` files / `1,452` tests on `4,792`-module app) | **+0.2 s (+1.4%)** with pre-boot `:function_counters` |
| Manifest merge (`11` shard files → `368` per-file MFA entries) | **<0.5 s** |
| Real PR skip rates across 8 consecutive PRs (`0` missed failures) | **65.8% – 99.7%** skipped (**71.3%** avg) |

Head-to-head **v2 (module-level)** vs **v3 (function-level MFA)** on real merged PRs (`0` missed failures):

| PR | Change | v2 (Module) | v3 (Function MFA) | Sequential Test Time |
|---|---|---|---|---|
| `#321` | CLI script + new test | `1/368` (`99.7%` skip) | **`1/368` (`99.7%` skip)** | **0.3 s** |
| `#319` | `Walk.Trigger` confidence spectrum | `59/368` (`84.0%` skip) | **`5/368` (`98.6%` skip, -54)** | **15.5 s** |
| `#313` | System 1 fallback chain | `6/368` (`98.4%` skip) | **`6/368` (`98.4%` skip)** | **12.5 s** |
| `#314` | `report_broken_check` Findings | `204/368` (`44.6%` skip) | **`108/368` (`70.7%` skip, -96)** | `788.0 s` |
| `#320` | `Walk.Brief` lean briefs | `111/368` (`69.8%` skip) | **`111/368` (`69.8%` skip)** + caught 2 untested fns | `788.5 s` |
| `#322` | `SpecialistCouncil` validation | `123/368` (`66.6%` skip) | **`119/368` (`67.7%` skip, -4)** | `678.1 s` |
| `#317` | 45-file `DecisionModel` refactor | `126/368` (`65.8%` skip) | **`126/368` (`65.8%` skip)** | `869.3 s` |

---

## Why Not `mix test --stale` (or Other TIA Tools)?

| Tool | Mechanism | Runtime Dispatch & Macros | Config Keys | DB Tables | `.heex` & Files | Deterministic? |
|---|---|---|---|---|---|---|
| **`mix test --stale`** | Static `mix xref` | Static compile/export only | ❌ | ❌ | Partial | Yes |
| **`pytest-testmon`** (Python) | `coverage.py` + SQLite | 15–40% runtime overhead | ❌ | ❌ | ❌ | Yes |
| **Ekstazi** (Java) | Class bytecode deps | Class-level only | ❌ | ❌ | ❌ | Yes |
| **Meta PTS / Launchable** | ML on CI history | Probabilistic | Probabilistic | Probabilistic | Probabilistic | **No** (false negatives) |
| **`LaserBeamTia`** | **OTP 27+ JIT + `compile.elixir` + AST + Telemetry + `:trace`** | **✅ JIT + compile graph** | **✅ compile + runtime** | **✅ Ecto + Postgrex + migrations** | **✅ `@external_resource` + `File.*`** | **100% Yes** |

---

## Installation

Add `laser_beam_tia` to your `deps` in `mix.exs` (zero transitive runtime dependencies):

```elixir
def deps do
  [
    {:laser_beam_tia, "~> 0.2", only: [:dev, :test]}
  ]
end
```

For opt-in unit recording from any existing `mix test` invocation, optionally add one line to the bottom of `test/test_helper.exs` (complete no-op unless `LASER_BEAM_TIA_OUT` and `LASER_BEAM_TIA_UNIT` are set):

```elixir
LaserBeamTia.ExUnit.maybe_record(
  apps: [:my_app],
  ecto_events: [[:my_app, :repo, :query]]
)
```

---

## Mix Tasks

### Zero-config runner (`mix test.tia`)

```console
mix test.tia --record          # Record per-file MFA manifest to .laser_beam_tia/manifest.json
mix test.tia                   # Run impacted tests for local working-tree edits (fail-fast ordered)
mix test.tia --ci              # Run impacted tests for origin/main...HEAD
mix test.tia --dry-run         # Print selected files + any untested changed functions
```

### 1. Per-file recording (finest granularity, single BEAM VM)

Enables OTP 27+ `:function_counters` before `app.start`, auto-discovers Ecto repos from `:ecto_repos`, and resets JIT counters and trace sessions synchronously between each `*_test.exs` file (paying app startup and DB seeding only once):

```console
mix laser_beam_tia.record --per-file --out tmp/tia/manifest.json -- test/
```

Supports `--partitions N` (with `MIX_TEST_PARTITION`), `--failed-out <path>`, `--no-deps-check`, `--no-compile`, and standard ExUnit flags (`--exclude`, `--include`, `--only`, `--seed`, `--timeout`).

### 2. Merge partial shard manifests

```console
mix laser_beam_tia.merge --out tmp/tia/manifest.json tmp/tia/*.json
```

### 3. Select impacted tests

```console
# Markdown report for GitHub Step Summary (includes CAUGHT/MISSED shadow accuracy)
mix laser_beam_tia.select --manifest tmp/tia/manifest.json --base origin/main --format markdown

# Structured JSON (selected_units, selected_test_files, new_test_files, always_run_tests, reasons_by_unit)
mix laser_beam_tia.select --manifest tmp/tia/manifest.json --base origin/main --format json

# Newline-separated test files ready for `mix test` (auto-routes new tests, drops deleted tests,
# and outputs `ALL` on repo-wide fallbacks or shallow-clone errors)
mix laser_beam_tia.select --manifest tmp/tia/manifest.json --base origin/main --format files

# Monorepo subdirectory + local pre-push working-tree diff + always-run ratchet tests
mix laser_beam_tia.select --manifest tmp/tia/manifest.json --cwd /path/to/repo \
  --subdir apps/engine --base origin/main --working-tree \
  --always-run test/tenancy_net_test.exs --format files
```

---

## GitHub Actions Quick Start

> **Important:** Always use `fetch-depth: 0` in `actions/checkout@v4` so `git diff origin/<base>...HEAD` can inspect base commit blobs. If a shallow clone is detected, `laser_beam_tia.select` fails closed to `ALL`.

```yaml
# 1. Record per-file manifest on main (or nightly schedule) and cache it:
- name: Record LaserBeamTia baseline
  if: github.ref == 'refs/heads/main'
  run: mix laser_beam_tia.record --per-file --out tmp/tia/manifest.json

- uses: actions/cache/save@v4
  if: github.ref == 'refs/heads/main'
  with:
    path: tmp/tia/manifest.json
    key: laser-beam-tia-${{ github.sha }}

# 2. On pull requests, restore baseline and run only impacted test files:
- uses: actions/cache/restore@v4
  if: github.event_name == 'pull_request'
  with:
    path: tmp/tia/manifest.json
    key: laser-beam-tia-${{ github.base_ref }}
    restore-keys: |
      laser-beam-tia-

- name: Run impacted tests
  if: github.event_name == 'pull_request'
  run: |
    files=$(mix laser_beam_tia.select \
      --manifest tmp/tia/manifest.json \
      --base "origin/${{ github.base_ref }}" \
      --format files)
    if [[ "$files" == "ALL" ]]; then
      mix test
    elif [[ -n "$files" ]]; then
      echo "$files" | xargs mix test
    else
      echo "No impacted tests."
    fi
```

---

## Limitations & Tradeoffs (Read Before Adopting)

We believe TIA tools should be candid about their boundaries:

1. **Fail-closed module boundaries:** `LaserBeamTia.FunctionDiff` narrows edits strictly to `{Module, fun, arity}` when only `def`/`defp` bodies (or their attached `@doc`/`@spec`) change. Any edit to module headers (`use`, `@attr`, `@moduledoc`, `defstruct`, `defmacro`, Ash/Ecto DSL blocks) intentionally fails closed to the whole module and its transitive `compile_dependents` (safe over-selection, never a false negative). Pure `#` comment edits trigger zero function breakers while still running any test that reads the `.ex` source file via `File.*`.
2. **Sequential per-file recording:** Because OTP 27+ JIT coverage counters are VM-global, `--per-file` executes test files sequentially inside each shard (paying VM boot & DB seeding once per shard). Run `--per-file` on `main` or nightly across your existing CI shards, while PRs execute selected files with full `async: true` parallelism.
3. **Indirect runtime couplings:** Couplings mediated purely through opaque external side effects (e.g. a remote HTTP service, OS environment variables mutated outside `config/*.exs`, or raw `:ets`/`:persistent_term` mutations without calling a shared app module) are outside runtime module/config/SQL/file tracing. Keep critical repo-wide invariants in `--always-run` and keep a nightly full-suite run on `main`.
4. **Shadow-first rollout recommended:** Run `laser_beam_tia.select --failed-units ... --format markdown` in non-blocking shadow mode for 24–48 hours of real PRs to verify `0 MISSED` failures before switching PRs to selective execution.

## License

MIT — Copyright (c) 2026 Trellys LLC.

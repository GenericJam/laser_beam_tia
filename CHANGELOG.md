# Changelog

All notable changes to `laser_beam_tia` will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.1.0] - 2026-12-14

### Added
- **OTP 27+ native JIT function coverage (`LaserBeamTia.Recorder`)** with automatic `:call_count` fallback, isolated OTP 27+ `:trace` sessions (`:trace.session_create/3`), and race-free `:trace.delivered/2` drain barriers.
- **Single-VM per-file recording (`LaserBeamTia.PerFile` & `mix laser_beam_tia.record --per-file`)** with `--partitions`, `--failed-out`, `--no-deps-check`, `--no-compile`, ExUnit flag forwarding, and automatic Ecto Repo telemetry discovery.
- **Compile-time dependency graph (`LaserBeamTia.CompilerGraph`)** reading Elixir's `compile.elixir` manifests (single-app and umbrella) for transitive compile/export dependents, `Application.compile_env` keys, and `@external_resource` paths.
- **AST diff classification (`LaserBeamTia.DiffClassifier`)** with single-pass chunked `git cat-file --batch` (`LaserBeamTia.GitBlobs`), `defmodule`/`defprotocol`/`defimpl` extraction, epoch-aware `config/*.exs` diffing (ignoring untouched `import_config`), Ecto migration table extraction, monorepo `--subdir` scoping, and `--working-tree` local diffing.
- **Selector (`LaserBeamTia.Selector` & `mix laser_beam_tia.select`)** with transitive compile-dep expansion, unmapped boot-time config safety fallback, `--always-run` ratchet tests, new-test auto-routing, deleted-test filtering, shallow-clone safety, and `markdown` / `json` / `files` output formats.
- **ExUnit integration (`LaserBeamTia.ExUnit` & `LaserBeamTia.FailureFormatter`)** for zero-overhead opt-in recording and exact failing-file shadow accuracy verification.

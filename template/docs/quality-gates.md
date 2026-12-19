# Quality gates

The rule: **start strict, relax only on evidence.** Every check starts at its strictest setting, and a relaxation needs a recorded reason next to it. Quality is enforced by deterministic checks so fast iteration does not depend on anyone's attention. This file says what each gate catches and what it costs; `scripts/gate.sh` is the definition.

## One gate, every surface

`scripts/gate.sh <mode>` is the only definition of the gate. `lefthook.yml` runs `pre-commit` on every commit (with no `pre-push` hook, so branch pushes stay fast), branch and agent workflows run `merge` before landing, CI runs `full`, and `release.sh` runs `release`. Because every surface calls the same script, hooks, branches, and CI cannot drift. Steps run in order and stop at the first failure, naming the step. Any mode accepts `--plan` to list its steps without running them.

- `pre-commit`: fast per-commit checks run against a snapshot of the staged git index (formatting, manifest sorting, typos, staged secret scan, architecture rules, clippy, frontend typecheck, eslint, and frontend unit tests).
- `merge`: the branch/PR landing gate — static checks, conditional checker selftests (when checker inputs change), plain uninstrumented Rust tests, clean Rust line coverage floor, doctests, unused-dependency and licence audits, frontend unit tests, uninstrumented Playwright e2e with axe, and `vite build`.
- `pre-push`: kept as a manual mode matching `full` with a docs-only skip; no git hook runs it.
- `full`: everything except mutation testing, never skipped — adds timezone/locale and ambient-state test reruns, `pnpm audit`, Playwright e2e with axe accessibility checks, frontend coverage floor, and `vite build`.
- `release`: `full` plus mutation testing over the whole core with zero survivors (`release.sh` runs it).

### Hooks check, never fix

Every step is a checker; none rewrites a file. When `fmt` fails, run `cargo fmt --all` yourself and commit again. A fixer hook (`--fix`, a formatter in write mode) mutates files and exits non-zero on its first run, which breaks single-shot commits and leaves work half-formatted. A checker fails cleanly and leaves the tree alone. Never use `--no-verify`.

### Pre-commit checks the staged index, not the working tree

`gate.sh pre-commit` materialises the staged git index into a private temporary checkout (handling both initial commits on an unborn `HEAD` and normal commits) and runs the checks there while reusing this checkout's own `target/` directories. Unstaged edits on disk can never mask a broken staged commit.

### Docs-only changes skip the heavy steps

A change that touches only `docs/**` and top-level `*.md` skips clippy, tests, coverage and the rest in `pre-commit` and manual `pre-push`; `scripts/docs-only.sh` decides. It fails safe: any other path, an unreadable diff or an unknown base re-enables everything. The cheap checkers (`fmt`, `cargo-sort`, `typos`, `gitleaks`) always run. `merge`, `full`, and `release` never skip steps.

## The gate table

| Step | What it catches | Modes |
| --- | --- | --- |
| `cargo fmt --check`, `cargo sort --grouped --check` (both workspaces) | Style and manifest drift that turns diffs into noise | all |
| `typos` | Misspelled identifiers and docs, which become permanent API | all |
| `gitleaks` | Secrets committed once and public forever (`--staged` on commit, `dir .` otherwise) | all |
| `check-architecture.sh` | Violations of layering rules (Tauri or async in core, logic in adapter, `@tauri-apps` outside `bridge.ts`, `#[allow]`) | all (non-docs) |
| `selftest-checks.sh` | A custom check that silently stopped catching violations | `merge` (when checker inputs change), `pre-push`, `full`, `release` |
| `clippy` (both workspaces, `-D warnings`, `--locked`) | Bug classes the compiler accepts, plus the strict lint table | all (non-docs) |
| Frontend static + unit: `pnpm install --frozen-lockfile`, `svelte-check`, `eslint`, Playwright unit tests | Type errors, lint debt, broken pure-TS logic | all (non-docs) |
| `cargo nextest run` (uninstrumented) | Fast Rust regression check before coverage instrumentation | `merge` |
| `cargo llvm-cov clean --workspace` + instrumented `nextest` | Fresh line coverage without stale test-binary double counting | `merge`, `pre-push`, `full`, `release` |
| Timezone/locale rerun (`TZ=Pacific/Chatham LANG=de_DE.UTF-8`) | Hidden dependence on the host's time zone or decimal separator | `pre-push`, `full`, `release` |
| Ambient-state isolation rerun (nonexistent `HOME` / `XDG_CONFIG_HOME`, `GIT_CONFIG_NOSYSTEM=1`) | Tests that silently depend on machine-local config or dotfiles | `pre-push`, `full`, `release` |
| Doctests (`cargo test --doc --workspace --locked`) | Documentation examples that no longer compile (`nextest` skips doctests) | `merge`, `pre-push`, `full`, `release` |
| `cargo machete`, `cargo deny check` (both workspaces, Linux + macOS targets) | Unused dependencies, licences, advisories, duplicate crate versions | `merge`, `pre-push`, `full`, `release` |
| Playwright e2e + axe (uninstrumented), `vite build` | UI/accessibility regressions and a broken bundle before a branch lands | `merge` |
| `pnpm audit --prod`, Playwright e2e + axe with the frontend coverage floor, `vite build` | Vulnerable frontend packages, UI/accessibility regressions, untested UI code, broken bundle | `pre-push`, `full`, `release` |
| `cargo mutants` over the core, zero survivors (`CARGO_PROFILE_{DEV,TEST}_DEBUG=0`) | Tests that execute lines without asserting behaviour | `release` |

### Why these are worth their cost

**Fast commits and merges, thorough nightlies and releases.** Heavy gates on every commit or `git push` slow iteration without catching more bugs than running them at the right boundary. `pre-commit` validates the staged index in seconds; `merge` proves tests, Rust coverage, doctests, dependency audits, browser e2e, and the production build before landing a branch; `full` adds timezone/locale, ambient-state, and frontend coverage in CI; `release` runs mutation testing once per version.

**Clean workspace before measuring coverage.** `cargo llvm-cov` clears old `.profraw` files, but stale instrumented test binaries left in a reused checkout can cause coverage maps to double-count lines and drop coverage below the floor even when every test passes. Running `cargo llvm-cov clean --workspace` first rebuilds only workspace crates (keeping dependencies cached) and lets `full` share one instrumented build across standard, timezone/locale, and ambient-state runs before checking `cargo llvm-cov report` once.

**One-shot build hygiene (`CARGO_INCREMENTAL=0` and lean mutants).** Gate runs are one-shot, so incremental compilation artifacts only bloat `target/`. For `release` mutation testing, disabling debuginfo (`CARGO_PROFILE_DEV_DEBUG=0` and `CARGO_PROFILE_TEST_DEBUG=0`) prevents large `.rcgu.o` buildup on macOS, and `.cargo/mutants.toml` sets `minimum_test_timeout = 60` so fast test suites do not time out on busy hosts.

**Coverage floors only ratchet up.** The floor starts at the measured value (at least 98 for Rust) and is raised whenever coverage climbs, never lowered. A floor that can move down is a suggestion. The frontend floor works the same way, measured from Playwright runs with the mock excluded so the mock cannot inflate it.

**`#[expect(lint, reason = "...")]` instead of `#[allow]`.** `clippy::allow_attributes` and `allow_attributes_without_reason` are denied, so every exception carries a written reason, and an exception that stops being needed fails the build instead of lingering. `check-architecture.sh` also bans a bare `#[allow]` anywhere.

**The self-test proves custom checks fail.** A custom check that greps for a violation is only as good as its pattern. `scripts/selftest-checks.sh` plants one violation of each rule in a scratch copy and asserts the check exits non-zero. Every new `check-*.sh` gets a selftest case in the same commit. In `merge`, selftests run only when checker scripts or policy files changed; `full` and `release` always run them.

**Nextest hard timeouts and macOS spawn caps.** `.config/nextest.toml` sets `slow-timeout = { period = "30s", terminate-after = 4 }` so a hung test is killed after two minutes, and caps `spawn_heavy` tests to 4 threads on macOS to prevent subprocess starvation on high-core machines.

**Frozen lockfiles and dual-target audits.** `--locked` for cargo and `--frozen-lockfile` for pnpm ensure the gate builds exactly what is committed. `deny.toml` sets `targets = ["aarch64-apple-darwin", "x86_64-unknown-linux-gnu"]` so both macOS and Linux dependency graphs are audited from either host.

## The lint table

The core runs the strictest table we know, as `[workspace.lints]` in the root `Cargo.toml`; `src-tauri` is a separate workspace and carries its own copy, relaxed only where Tauri's generated code trips a lint, with a `reason`.

- **`unsafe_code = forbid`.** Memory safety is the reason to use Rust. Isolating unsafe behind a dependency is a decision, not a convenience.
- **`missing_docs`, `unreachable_pub` deny.** Public items explain themselves, and visibility is as narrow as it can be, which keeps the surface a refactor must respect small.
- **`unused_results`, `let_underscore_must_use`.** A discarded `Result` or return value is a dropped error; the lint makes the discard explicit.
- **`clippy::all` and `pedantic`.** Broad bug and clarity coverage; pedantic's noisier members are the ones that find real defects in a young codebase.
- **`unwrap_used`, `expect_used`, `panic`, `todo`, `unimplemented`, `unreachable`.** Production paths return errors; they do not abort. Tests may unwrap, via `clippy.toml`.
- **`indexing_slicing`, `string_slice`.** Out-of-range indexing and slicing mid-character panic at runtime; use `get` and checked boundaries.
- **`arithmetic_side_effects`, `as_conversions`.** Silent overflow and truncating casts produce wrong numbers with no error. This forces `checked_` and `saturating_` operations and `try_from`, and release profiles keep `overflow-checks = true` for whatever remains.
- **`wildcard_enum_match_arm`.** Adding an enum variant must force every match to decide what it means, instead of falling into a catch-all.
- **`dbg_macro`, `print_stdout`, `print_stderr`.** Debug output and stray prints do not ship; use the app's logging.
- **`shadow_unrelated`.** A shadowed name that means something else is a bug waiting for an edit.
- **`missing_assert_message`.** A failing assertion says what was being checked.
- **`tests_outside_test_module`.** Tests live where the test attributes and lint relaxations apply.
- **`clippy.toml` `disallowed-methods`** bans `std::process::exit` (skips destructors and lifecycle handlers) and `std::env::set_var` / `remove_var` (unsound with threads).

## Relaxing a gate

Start strict and keep the setting there. Relax a gate only when you have evidence that it is wrong for this code: a measured false-positive rate, a lint that fires on generated code you cannot change, or a check that costs more than the defects it has caught. Then relax the narrowest thing (one lint on one item, not the table; one file in a mutants exclusion, not the step), and write the reason next to the setting where the next reader will see it: the `reason = "..."` on the `#[expect]`, a comment above the line in `deny.toml`, `gate.sh` or `lefthook.yml`, or the measured number beside a coverage floor. A relaxation with no recorded reason gets reverted. Never relax a gate to get a single commit through; fix the cause, or record why the gate is wrong.

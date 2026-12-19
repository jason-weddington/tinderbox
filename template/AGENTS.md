# Emberly

macOS desktop app: Rust core, Tauri 2 shell, Svelte 5 frontend. `docs/design.md` is the spec and the bridge contract (command names, argument names, JSON shapes, events). Read it before changing behaviour, and change it in the same commit when reality disagrees.

## Layout

- `crates/emberly-core` (root cargo workspace): all logic. No Tauri, no async runtime, no direct I/O: every effect is a trait in `src/ports.rs`. Fakes for every port are in `tests/common`.
- `apps/desktop/src-tauri`: its OWN cargo workspace (`apps/desktop/Cargo.toml`, own `Cargo.lock`). A thin adapter: the real port implementations and one `#[tauri::command]` per contract entry, each forwarding to the core.
- `apps/desktop/src`: Svelte 5 + TypeScript. `src/lib/bridge.ts` is the only file that imports `@tauri-apps/*`; outside Tauri it answers from `src/lib/mock.ts`.
- `apps/desktop/tests/unit` (pure TS) and `tests/e2e` (the app in Chromium against the mock), both Playwright.

## Commands

```sh
bash scripts/gate.sh pre-commit      # fast per-commit hook on the staged index
bash scripts/gate.sh merge           # branch/PR gate: static checks, tests, Rust coverage, doctests, audits, e2e, build
bash scripts/gate.sh full            # everything but mutants: tz/locale/ambient reruns, e2e coverage, build
bash scripts/gate.sh release         # full plus mutation testing (release.sh runs it)
cargo nextest run --workspace        # core tests while iterating
cd apps/desktop && pnpm test         # frontend unit + e2e while iterating
cd apps/desktop && pnpm dev          # the frontend in a browser, on the mock
bash scripts/install.sh              # release build, verify the signature, install to /Applications
./release.sh                         # cut a release (cog bump --auto, tag, push)
```

## Rules

- **`scripts/gate.sh` is the definition of done.** Git hooks run `pre-commit` on the staged index; run `bash scripts/gate.sh merge` before landing a branch and `bash scripts/gate.sh full` for comprehensive verification.
- **Hooks check, never fix.** When `fmt` or `cargo-sort` fails, run `cargo fmt --all` or `cargo sort --workspace --grouped` yourself (in both workspaces) and commit again. Never commit with `--no-verify`.
- **Keep each checkout's `target/` private.** Never share `CARGO_TARGET_DIR` across concurrent worktrees or parallel agent sessions; cargo's build lock and instrumented coverage files collide across checkouts.
- **Coverage floors only go up.** They are literals at the top of `scripts/gate.sh` (Rust lines, at least 98; frontend lines). When coverage climbs, raise them; never lower one to get a change through.
- **Zero surviving mutants at release.** `gate.sh release` mutates the whole core and blocks `release.sh` on any survivor. A survivor is a behaviour no test pins: add the test. Feature work does not run it.
- **Tests that bind a Unix socket use a short tempdir base** (`tempfile::tempdir_in("/tmp")`, not the default). The gate points `TMPDIR` under `target/`, and in a long checkout path the socket path passes the `sun_path` limit (104 bytes on macOS, 108 on Linux) and the test hangs until its timeout. Code that binds a socket checks the path length and fails with a clear error.
- **No `#[allow(...)]`.** Use `#[expect(lint, reason = "...")]`, which fails once it is no longer needed.
- **No logic in `src-tauri`**, and no `@tauri-apps` import outside `bridge.ts`. `scripts/check-architecture.sh` enforces both.
- **The mock answers like the core.** When a core rule or JSON shape changes, change `mock.ts`, `tests/unit/mock.spec.ts` and `crates/emberly-core/tests/fixtures/bridge-shapes.json` with it.
- **Never launch the GUI app from an agent session**: no `pnpm tauri dev`, no `open` on the bundle, no osascript, no screen capture. macOS attributes the app's permission prompts to whatever launched it. Build and install with `scripts/install.sh`, and let the human open it. Browser tests through Playwright against the mock are fine.
- **Log process friction in `docs/friction-log.md`.** When a build, gate, or workflow hiccup wastes time, record what happened, what it cost, and the workaround instead of patching around it silently.
- **Markdown prose:** keep one physical line per paragraph or bullet; never hard-wrap prose.
- Every list that can grow scrolls, and gets an `expectEveryItemReachable` test (`tests/e2e/helpers.ts`). Every screen state gets an axe check (`tests/e2e/a11y.spec.ts`).

## Replacing the example feature

The folder summary exists to show each seam working. To replace it: write the new rule in `crates/emberly-core/src` with its ports in `ports.rs` and its fakes in `tests/common`; pin its JSON shapes in `model.rs`, `tests/serde_shapes.rs` and the fixture; add one command per contract entry in `src-tauri/src/lib.rs`; add the bridge function in `bridge.ts` and its mock in `mock.ts`; update `tests/e2e/contract.spec.ts`'s `CALLS`; build the screen; then delete `scan.rs`, `SummaryList.svelte` and their tests, and rewrite `docs/design.md`.

More: `docs/quality-gates.md` (what each gate catches and why), `docs/tauri-design-notes.md` (patterns for Tauri 2 apps on macOS), `docs/friction-log.md` (process friction log).

#!/usr/bin/env bash
# The ONE definition of the quality gate (docs/quality-gates.md). lefthook
# calls `pre-commit` on every commit, branches and agent workflows call `merge`
# before landing, CI calls `full`, and release.sh calls `release`. `pre-push`
# is kept as a manual mode; no git hook runs it.
#
#   scripts/gate.sh pre-commit   fast per-commit checks on the staged index (docs-only skips heavy steps)
#   scripts/gate.sh merge        branch/PR gate: pre-commit checks + plain tests, Rust coverage, doctests, audits, e2e, build
#   scripts/gate.sh pre-push     manual pre-push check (same bar as full, with docs-only skip)
#   scripts/gate.sh full         everything except mutation testing, never skipped
#   scripts/gate.sh release      full plus mutation testing over the whole core (release.sh runs it)
#
# Any mode accepts `--plan` to list its steps on stderr without running them.
# Every step CHECKS; none rewrites a tracked file. Steps run in order and the
# script stops at the first failure, naming the step that failed.
set -euo pipefail
cd "$(dirname "$0")/.."

# Ensure rustup/cargo binaries are reachable in non-login automation shells.
if [ -d "${HOME:-}/.cargo/bin" ]; then
  case ":${PATH:-}:" in
    *":$HOME/.cargo/bin:"*) ;;
    *) export PATH="$HOME/.cargo/bin:$PATH" ;;
  esac
fi

mode=${1:?usage: gate.sh pre-commit|merge|pre-push|full|release [--plan]}
case "$mode" in
  pre-commit|merge|pre-push|full|release) ;;
  *) echo "unknown mode: $mode" >&2; exit 2 ;;
esac
shift

plan=false
while [ "$#" -gt 0 ]; do
  case "$1" in
    --plan)
      $plan && { echo "duplicate --plan" >&2; exit 2; }
      plan=true
      ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
  shift
done

# Materialise the staged index into a private temporary checkout for pre-commit
# so unstaged working-tree edits can never mask a broken staged commit.
if [ "$mode" = pre-commit ] && ! $plan && [ -z "${_GATE_STAGED_CHECKOUT:-}" ]; then
  outer_repo=$PWD
  snapshot=$(mktemp -d "${TMPDIR:-/tmp}/gate-staged.XXXXXX")
  trap 'rm -rf "$snapshot"' EXIT
  trap 'exit 129' HUP
  trap 'exit 130' INT
  trap 'exit 143' TERM
  snapshot=$(cd "$snapshot" && pwd -P)

  if ! (
    head=$(git rev-parse --verify --quiet HEAD 2>/dev/null) || head=
    object_format=$(git rev-parse --show-object-format) &&
    objects=$(git rev-parse --path-format=absolute --git-path objects) &&
    active_index=$(git rev-parse --path-format=absolute --git-path index) &&
    cp "$active_index" "$snapshot/index" &&
    mkdir "$snapshot/objects" "$snapshot/tmp" || exit 1
    main=$(git rev-parse --verify --quiet refs/remotes/origin/main 2>/dev/null) || main=
    tree=$(GIT_INDEX_FILE="$snapshot/index" GIT_OBJECT_DIRECTORY="$snapshot/objects" \
      GIT_ALTERNATE_OBJECT_DIRECTORIES="$objects${GIT_ALTERNATE_OBJECT_DIRECTORIES:+:$GIT_ALTERNATE_OBJECT_DIRECTORIES}" \
      git -c core.splitIndex=false write-tree) || exit 1
    # Clear hook-provided git variables before operating on the snapshot repo.
    for name in $(git rev-parse --local-env-vars); do unset "$name"; done
    git init -q --template= --object-format="$object_format" "$snapshot/staged" || exit 1
    cd "$snapshot/staged" || exit 1
    mkdir -p .git/info .git/objects/info &&
    printf '%s\n' "$objects" "$snapshot/objects" > .git/objects/info/alternates &&
    { [ -z "$head" ] || git update-ref --no-deref HEAD "$head"; } &&
    { [ -z "$main" ] || git update-ref refs/remotes/origin/main "$main"; } &&
    git read-tree "$tree" &&
    # Treat staged blobs as source bytes, bypassing checkout filter conversions.
    printf '%s\n' '* -text -crlf -filter -ident !eol !working-tree-encoding' > .git/info/attributes &&
    git -c core.symlinks=true checkout-index --all
  ); then
    echo "gate: could not materialise the staged tree" >&2
    exit 1
  fi

  for name in $(git rev-parse --local-env-vars); do unset "$name"; done
  cd "$snapshot/staged"
  export _GATE_STAGED_CHECKOUT="$snapshot"
  export TMPDIR="$snapshot/tmp" TMP="$snapshot/tmp" TEMP="$snapshot/tmp"
  # Reuse this checkout's own target directories so warm commits stay fast
  # without sharing build artifacts across separate checkouts.
  if [ -z "${CARGO_TARGET_DIR:-}" ]; then
    export CARGO_TARGET_DIR="$outer_repo/target"
    export _GATE_APP_TARGET_DIR="$outer_repo/apps/desktop/target"
  fi
  unset CARGO_BUILD_TARGET_DIR
  bash scripts/gate.sh pre-commit
  exit $?
fi
if [ "$mode" = pre-commit ] && ! $plan; then
  [ "$PWD" = "${_GATE_STAGED_CHECKOUT:-}/staged" ] || {
    echo "gate: staged checkout context is unavailable" >&2
    exit 1
  }
  unset _GATE_STAGED_CHECKOUT
fi

# Coverage floors. RATCHET UP as coverage climbs, never down.
# Rust: line coverage of the core, at least 98.
RUST_COVERAGE_FLOOR=100
# Frontend: line coverage of src/ (unit + e2e; the mock is excluded, see
# apps/desktop/tests/coverage/options.ts), whole-number percent.
FRONTEND_COVERAGE_FLOOR=96

# Scratch space on disk: /tmp is a small tmpfs on some hosts and concurrent
# gates can fill it. Unless TMPDIR already points elsewhere, use target/gate-tmp
# (gitignored) for every step.
if ! $plan; then
  case "${TMPDIR:-/tmp}" in
    /tmp|/tmp/*) mkdir -p target/gate-tmp; export TMPDIR="$PWD/target/gate-tmp" ;;
  esac
fi

# Gate runs are one-shot, so incremental state only bloats target/.
export CARGO_INCREMENTAL="${CARGO_INCREMENTAL:-0}"

step() {
  local name=$1; shift
  if $plan; then
    echo "plan: $name" >&2
    return 0
  fi
  echo "gate: $name" >&2
  if ! "$@"; then
    echo "gate: FAILED at step '$name'" >&2
    exit 1
  fi
}

in_app() {
  (
    cd apps/desktop
    if [ -n "${_GATE_APP_TARGET_DIR:-}" ]; then
      export CARGO_TARGET_DIR="$_GATE_APP_TARGET_DIR"
    elif [ -n "${CARGO_TARGET_DIR:-}" ]; then
      export CARGO_TARGET_DIR="$CARGO_TARGET_DIR/app"
    fi
    "$@"
  )
}

finish() {
  if $plan; then
    echo "gate: $mode plan listed" >&2
  else
    echo "gate: $mode passed" >&2
  fi
  exit 0
}

docs_only=false
if ! $plan; then
  case "$mode" in
    pre-commit) scripts/docs-only.sh staged 2>/dev/null && docs_only=true ;;
    pre-push) scripts/docs-only.sh push 2>/dev/null && docs_only=true ;;
    merge|full|release) ;;
  esac
fi

# ---- cheap checks: always, even for docs ------------------------------------
step fmt cargo fmt --all -- --check
step fmt-app in_app cargo fmt --all -- --check
step cargo-sort cargo sort --workspace --grouped --check
step cargo-sort-app in_app cargo sort --workspace --grouped --check
step typos typos
case "$mode" in
  pre-commit) step gitleaks gitleaks git --staged --redact --no-banner ;;
  merge|pre-push|full|release) step gitleaks gitleaks dir . --redact --no-banner ;;
esac

if $docs_only; then
  echo "gate: docs-only change, heavy steps skipped" >&2
  exit 0
fi

# ---- static checks and fast unit suites -------------------------------------
step pnpm-install in_app pnpm install --frozen-lockfile --prefer-offline --silent
step architecture scripts/check-architecture.sh

# In merge mode, run checker selftests only when a checker or policy file
# changed (failing safe if the diff cannot be computed). Full and release
# always run them.
run_selftest=false
case "$mode" in
  pre-push|full|release) run_selftest=true ;;
  merge)
    checker_inputs=(
      scripts/check-architecture.sh
      scripts/docs-only.sh
      scripts/selftest-checks.sh
      scripts/gate.sh
      deny.toml
      .gitleaks.toml
    )
    if $plan; then
      run_selftest=true
    elif base=$(git merge-base HEAD origin/main 2>/dev/null); then
      if ! git --literal-pathspecs diff --quiet --no-ext-diff --no-textconv --no-renames "$base" -- "${checker_inputs[@]}"; then
        run_selftest=true
      fi
    else
      run_selftest=true
    fi
    ;;
esac
if $run_selftest; then
  step checks-selftest scripts/selftest-checks.sh
fi

step clippy cargo clippy --workspace --all-targets --all-features --locked -- -D warnings
step clippy-app in_app cargo clippy --workspace --all-targets --all-features --locked -- -D warnings
step svelte-check in_app pnpm check
step eslint in_app pnpm lint
step unit-tests in_app pnpm exec playwright test --project unit

if [ "$mode" = pre-commit ]; then
  finish
fi

# ---- merge gate: plain tests, Rust line coverage, doctests, audits ----------
if [ "$mode" = merge ]; then
  step tests-plain cargo nextest run --workspace --all-features --locked
  # Clean workspace instrumented binaries first so stale coverage maps from an
  # earlier commit on a reused checkout cannot double line counts.
  step coverage-clean cargo llvm-cov clean --workspace
  step coverage cargo llvm-cov nextest --workspace --all-features --locked \
    --fail-under-lines "$RUST_COVERAGE_FLOOR" --show-missing-lines
  # nextest does not run doctests; without this they silently never run.
  step doctests cargo test --doc --workspace --locked
  step machete cargo machete
  step deny cargo deny check
  step deny-app in_app cargo deny check
  # The browser suite (unit + e2e with axe) and the production bundle, without
  # coverage instrumentation: UI regressions must not land unseen.
  step browsers in_app pnpm exec playwright install chromium
  step e2e in_app pnpm exec playwright test
  step vite-build in_app pnpm build
  finish
fi

# ---- pre-push (manual), full and release ------------------------------------
# Clean workspace instrumented binaries first, then share one instrumented
# build across the standard, timezone/locale, and ambient-state test passes
# before checking the coverage floor once.
step coverage-clean cargo llvm-cov clean --workspace
step tests cargo llvm-cov nextest --workspace --all-features --locked --no-report
# The same suite under an odd time zone and a decimal-comma locale: nothing
# may depend on the machine's zone or language.
step tests-tz-locale env TZ=Pacific/Chatham LANG=de_DE.UTF-8 LC_ALL=de_DE.UTF-8 \
  cargo llvm-cov nextest --workspace --all-features --locked --no-report
# The same suite with no ambient HOME or config dir: nothing may silently read
# machine-local configuration. Preserve CARGO_HOME and RUSTUP_HOME so the
# toolchain resolves.
step tests-ambient env \
  CARGO_HOME="${CARGO_HOME:-$HOME/.cargo}" \
  RUSTUP_HOME="${RUSTUP_HOME:-$HOME/.rustup}" \
  HOME=/nonexistent/gate-ambient/home \
  XDG_CONFIG_HOME=/nonexistent/gate-ambient/config \
  GIT_CONFIG_NOSYSTEM=1 \
  cargo llvm-cov nextest --workspace --all-features --locked --no-report
step coverage cargo llvm-cov report \
  --fail-under-lines "$RUST_COVERAGE_FLOOR" --show-missing-lines
# nextest does not run doctests; without this they silently never run.
step doctests cargo test --doc --workspace --locked

# Mutation testing runs only at release time: it is the slowest step by far,
# and while features iterate on branches the coverage floors and tests carry
# the gate. release.sh runs `gate.sh release`, which mutates the whole core and
# requires zero survivors. Disabling debuginfo avoids huge .rcgu.o buildup on
# macOS during mutation runs.
if [ "$mode" = release ]; then
  if ! $plan; then mkdir -p target/mutants-tmp; fi
  step mutants env \
    TMPDIR="$PWD/target/mutants-tmp" \
    CARGO_PROFILE_DEV_DEBUG=0 \
    CARGO_PROFILE_TEST_DEBUG=0 \
    cargo mutants --no-shuffle
fi

step machete cargo machete
step deny cargo deny check
step deny-app in_app cargo deny check
step pnpm-audit in_app pnpm audit --prod
step browsers in_app pnpm exec playwright install chromium
# The whole Playwright suite (unit + e2e with the axe checks), instrumented,
# with the frontend coverage floor enforced in its global teardown.
step e2e-coverage env COVERAGE=1 COVERAGE_MIN="$FRONTEND_COVERAGE_FLOOR" \
  bash -c 'cd apps/desktop && pnpm exec playwright test'
step vite-build in_app pnpm build
finish

#!/usr/bin/env bash
#
# Local CI mirror of the `zig` job in .github/workflows/ci.yml.
#
# Run it before opening a pull request to catch what GitHub Actions would catch,
# without waiting on remote runners. The git pre-push hook (.githooks/pre-push)
# invokes this automatically; you can also run it by hand or via `make ci`.
#
# Environment toggles:
#   ZIG=...                 Override the zig binary (default: zig).
#   LOCAL_CI_CROSS=1        Also cross-compile the release targets (slower).
#   LOCAL_CI_DOCS=1         Also build the mdBook docs (needs mdbook installed).
#   SKIP_LOCAL_CI=1         Skip everything (handled by the hook, not here).
#
# Exits non-zero on the first failing step so problems surface immediately.

set -euo pipefail

ZIG="${ZIG:-zig}"
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root"

bold() { printf '\033[1m%s\033[0m\n' "$*"; }
step() { printf '\n\033[1;34m==>\033[0m \033[1m%s\033[0m\n' "$*"; }
fail() { printf '\033[1;31mlocal-ci: %s\033[0m\n' "$*" >&2; exit 1; }

if ! command -v "$ZIG" >/dev/null 2>&1; then
  fail "zig not found (set ZIG=/path/to/zig or install Zig 0.17.0)"
fi

bold "local CI — mirroring the GitHub Actions zig job"
"$ZIG" version

# 1. Format check — matches CI `zig fmt --check build.zig src examples`.
step "zig fmt --check"
if ! "$ZIG" fmt --check build.zig src examples; then
  fail "formatting issues above — run 'make fmt' (or 'zig fmt build.zig src examples') to fix"
fi

# 2. Debug build.
step "zig build (Debug)"
"$ZIG" build

# 3. Tests.
step "zig build test"
"$ZIG" build test

# 4. Clean Git archive smoke.
#
# This catches regressions where the checked-out worktree builds only because an
# untracked file exists locally. GitHub Actions starts from tracked files only, so
# local CI should prove that the committed tree is self-contained too.
step "clean git archive build/test"
clean_tmp="$(mktemp -d "${TMPDIR:-/tmp}/scoot-local-ci-clean.XXXXXX")"
cleanup_clean_tmp() {
  rm -rf "$clean_tmp"
}
trap cleanup_clean_tmp EXIT
git archive HEAD | tar -x -C "$clean_tmp"
(
  cd "$clean_tmp"
  "$ZIG" build
  "$ZIG" build test
)

# 5. ReleaseSmall build.
step "zig build -Doptimize=ReleaseSmall"
"$ZIG" build -Doptimize=ReleaseSmall

step "Offline one-shot session smoke"
python3 eval/session_smoke.py
python3 eval/agent_smoke.py
python3 eval/recovery_smoke.py
python3 eval/p3_smoke.py
python3 eval/p4_smoke.py
python3 eval/p5_smoke.py
python3 eval/fork_smoke.py
python3 eval/profile_ab_test.py
python3 eval/p6_protocol_smoke.py
python3 eval/p6_history_smoke.py
python3 eval/p7_session_smoke.py
python3 eval/p7_gateway_smoke.py
python3 eval/p8_project_smoke.py
python3 eval/p8_steer_smoke.py
python3 eval/p8_tui_smoke.py
python3 eval/p8_review_test.py
python3 eval/p9_gateway_smoke.py
python3 eval/p9_context_smoke.py
python3 eval/p9_tui_smoke.py
python3 eval/p11_interaction_smoke.py

# 6. CLI smoke — matches CI `zig build run -- --version`.
step "CLI smoke (--version)"
"$ZIG" build run -- --version

# Optional: cross-compile the release targets (CI release-smoke job).
if [ "${LOCAL_CI_CROSS:-0}" = "1" ]; then
  for target in x86_64-linux-musl aarch64-linux-musl thumb-linux-musleabihf aarch64-macos; do
    step "cross-compile ReleaseSmall ($target)"
    args=(-Doptimize=ReleaseSmall -Dtarget="$target")
    if [[ "$target" == thumb-linux-musleabihf ]]; then args+=(-Dcpu=cortex_a7); fi
    "$ZIG" build "${args[@]}"
    if [[ "$target" == *-linux-musl* ]]; then
      file zig-out/bin/scoot | grep -q "statically linked"
      size=$(wc -c < zig-out/bin/scoot)
      if [ "$size" -gt 1000000 ]; then
        echo "$target exceeds 1 MB ($size bytes)" >&2
        exit 1
      fi
    fi
  done
fi

printf '\n\033[1;32mlocal CI passed\033[0m\n'

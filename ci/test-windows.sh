#!/usr/bin/env bash
#
# The Windows leg of the test matrix: `dub test` for the sub-packages that pass
# on native Windows, twice each — `-t 1`, then `-t 0` (the runner's auto width).
#
#   ci/test-windows.sh              # the allowlist below
#   ci/test-windows.sh wsi base     # just these
#
# Every other leg runs `ci test`, the repo's own D helper. Its closure needs
# tree-sitter through pkg-config (sparkles:syntax, behind ci docs fences-audit), which
# the hosted Windows runner cannot supply — no Nix there — so this is the
# helper's `ci test` command reduced to what a plain LDC + dub install can do. The
# two legs per package are kept for the helper's reason: a stack-heavy test
# cannot hide on the main thread. Coverage is not: it is a report, not a gate.
#
# `tls`, `content-coding` and what stands on them need C libraries: ci/install-libs-windows.sh first.
#
# Run with `shell: bash` (Git Bash on the GitHub runner, bash.exe on CircleCI)
# so this shares lib/common.sh with every other platform.
#
# Which packages: sparkles:wsi is why the leg exists — its Win32 backend had
# only ever been certified under Wine — so it runs first; the rest is best
# effort, in dependency order. A package is listed once its suite passes and
# left out with its reason otherwise; enabling one is adding it to the list.
# The reasons, from a sweep of every sub-package cross-built in the `.#win32`
# shell and run under Wine (2026-09-05):
#
#   syntax, tree-sitter, twoslash, twoslash-d, twoslash-extract, docs,
#   source-view, ci, hue, dmd-fmt, dmd-lsp, ghostty, terminal-view
#       C libraries via pkg-config (tree-sitter, libghostty-vt) or the DMD
#       frontend as a git dependency — nothing the runner has a toolchain for.
#       The frontend consumers also crash at startup under Wine, untriaged.
#   raylib-text, ui-raylib, ui-sdl3, vulkan, vulkan-wsi, terminal,
#   ui-app, ui-gallery, diagram
#       raylib / SDL3 / Vulkan headers and libraries the runner does not ship;
#       ui-app and its two consumers also reach ui-tui.
#   ui-tui       sparkles.tui's `PosixEvents`/`Terminal` are POSIX-only
#                (ui_tui/session.d:33).
#   core-cli     9 of 98: process_utils spawns POSIX shells; common_dirs
#                expects XDG directories.
#   release      3 of 102: agents.resolveBinary / runAgent assume a POSIX
#                PATH and file shape.
#   test-utils   1 of 4: diff_tools shells out to `delta`, absent here.
#   terminal-benchmark
#                1 of 4: bench.workload.streams reads /proc.
set -euo pipefail

# shellcheck source=ci/lib/common.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

default_packages=(
  wsi
  reflection
  base
  wired
  event-horizon-sys
  event-horizon
  math
  input
  test-attributes
  test-harness
  test-runner-core
  test-runner
  test-runner-impl
  build-primitives
  code-instrumentation
  diff
  dsv
  fuzzy
  dql
  versions
  twoslash-protocol
  ui
  tui
  http
  http-legacy
  websocket
  tls
  tls-event-horizon
  content-coding
  http-event-horizon
  websocket-event-horizon
)

packages=("$@")
[ "${#packages[@]}" -gt 0 ] || packages=("${default_packages[@]}")
compiler=${DC:-ldc2}

cd "$(ci_repo_root)"

# The test runner executable, from the revision nix/test-runner-pin.json names
# (test-runner process-model TRN1) — or, while it names none, from this tree.
# No Nix here, so the leg builds it itself and points every test binary at it.
runner_rev=$(sed -n 's/^ *"rev": *"\([0-9a-f]*\)".*/\1/p' nix/test-runner-pin.json)
runner_root=$PWD
if [ -n "$runner_rev" ]; then
  runner_root=$(mktemp -d)
  git fetch --depth=1 origin "$runner_rev"
  git worktree add --detach "$runner_root" "$runner_rev"
fi
ci_group "dub build :test-runner-impl (${runner_rev:-this tree})"
dub build --root="$runner_root" :test-runner-impl --compiler="$compiler" -b checked
ci_endgroup
export SPARKLES_TEST_RUNNER="$runner_root/libs/test-runner-impl/build/sparkles-test-runner.exe"

# A test that runs past this fails and its worker is killed (TRP29), so a
# hung test ends the leg with its name instead of at the job's time limit.
# The `@slow` tests are left to the Linux slow legs, as `ci test` leaves them.
test_timeout=600

for pkg in "${packages[@]}"; do
  for threads in 1 0; do
    ci_group "dub test :$pkg -- -t $threads --test-timeout=$test_timeout --skip-slow"
    if ! dub test ":$pkg" --compiler="$compiler" -- -t "$threads" --test-timeout="$test_timeout" --skip-slow </dev/null; then
      ci_endgroup
      ci_die "sparkles:$pkg failed under $compiler with -t $threads"
    fi
    ci_endgroup
  done
done
printf 'ok: %d sub-package(s) tested on %s\n' "${#packages[@]}" "$(uname -s)"

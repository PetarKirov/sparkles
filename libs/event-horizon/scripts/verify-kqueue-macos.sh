#!/usr/bin/env bash
# Compile the kqueue backend's data-path unittest and run it on macOS — the
# M10 gate (SPEC §3.5, backend/kqueue.d). kqueue is macOS/BSD-only, so this
# must run on a Mac (e.g. over ssh to the build host). It uses `nix shell
# nixpkgs#ldc` for the compiler because `dub build`/`dub run` fork-ENOMEM on
# recent macOS — build via ldc2 directly.
#
#     # on macOS, from a repo checkout:
#     libs/event-horizon/scripts/verify-kqueue-macos.sh
#
# Two-step like the Wine/IOCP script: the module closure builds into a static
# lib WITHOUT -unittest (so only the kqueue backend's own tests run), then
# kqueue.d links WITH -unittest -main and the exe runs natively.
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
ehm="$repo/libs/event-horizon/src/sparkles/event_horizon"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
cd "$work"

flags="-preview=in -preview=dip1000"
for lib in event-horizon event-horizon-sys base reflection test-attributes test-harness; do
  flags+=" -I'$repo/libs/$lib/src'"
done
run() { nix shell nixpkgs#ldc -c bash -c "$1"; }

# `-i` compiles whatever kqueue.d imports, so the closure follows the code
# instead of a hand-kept file list. The root is a stub importing kqueue.d,
# which `-i=-…` leaves out: the test links its own `-unittest` build of it.
# `skip.d` is named because only kqueue.d's tests import it.
echo ">> building dependency closure (no -unittest) ..."
echo "module deps; import sparkles.event_horizon.backend.kqueue;" > deps.d
run "ldc2 -lib -i -i=-sparkles.event_horizon.backend.kqueue $flags \
  deps.d '$repo/libs/test-harness/src/sparkles/test_runner/skip.d' \
  -of=deps.a"

echo ">> linking the kqueue data-path test ..."
run "ldc2 -unittest -main -g $flags '$ehm/backend/kqueue.d' deps.a -of=kqtest"

echo ">> running natively ..."
./kqtest
echo ">> kqueue backend verified on macOS."

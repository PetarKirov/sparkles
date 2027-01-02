#!/usr/bin/env bash
# P9: a Metal 4 presenter over CAMetalLayer, on macOS 26 or later.
#
#   ./run.sh build            the burn metallib and `dub build -b run`
#   ./run.sh all              every scenario, without and with validation
#   ./run.sh raw|presenter    one group, without and with validation
#   ./run.sh misuse           calls out of order, under validation, a process each
#   ./run.sh threads          the layer off the main thread, under Xcode's Main
#                             Thread Checker
#   ./run.sh asleep           three scenarios with the display left asleep
#
# Every group but `asleep` asks for the display with `caffeinate -u`; it does not
# unlock anything. Validation is MTL_DEBUG_LAYER=1 and MTL_SHADER_VALIDATION=1,
# as in P4. The windows are an accessory's: they take no focus. Results go to
# results/. Every result names the session's state (locked, display asleep) at
# both ends.
set -euo pipefail
cd "$(dirname "$0")"
repo=$(git rev-parse --show-toplevel)
p9=$PWD/build/p9
mkdir -p results

one() { # name, scenario...
    local name=$1; shift
    local status=0
    if [ -z "${ASLEEP:-}" ]; then
        # Per scenario: one declaration did not outlast a group of them.
        caffeinate -u -d -t 60 & keeper=$!
        sleep 1
    fi
    "$p9" "$@" > "results/$name.txt" 2>&1 || status=$?
    [ -n "${ASLEEP:-}" ] || kill $keeper
    echo "exit $status" >> "results/$name.txt"
    echo "$name: exit $status"
}
both() {
    one "$1" "$1"
    MTL_DEBUG_LAYER=1 MTL_SHADER_VALIDATION=1 one "$1-validation" "$1"
}
asleep() { for s in hold frames order; do ASLEEP=1 one "$s-asleep" "$s"; done; }
raw() { for s in feedback hold frames lifetime order discards resize visibility two pacing; do both "$s"; done; }
presenter() { for s in acquire exits losses run; do both "$s"; done; }
misuse() {
    for s in no-signal double-signal signal-after-present double-present; do
        MTL_DEBUG_LAYER=1 one "misuse-$s" "$s"
    done
}
threads() {
    local checker=/Applications/Xcode.app/Contents/Developer/usr/lib/libMainThreadChecker.dylib
    DYLD_INSERT_LIBRARIES=$checker MTL_DEBUG_LAYER=1 one threads threads
}

case "${1:-}" in
build)
    nix develop "$repo" -c bash -c "shaders/build.sh
        SPARKLES_DUB_PASSTHROUGH=1 dub build -b run --compiler=ldc2 --skip-registry=all -q" ;;
raw | presenter | misuse | threads | asleep) "$1" ;;
all) for g in raw presenter misuse threads; do $g; done ;;
*) sed -n '2,18p' "$0"; exit 2 ;;
esac

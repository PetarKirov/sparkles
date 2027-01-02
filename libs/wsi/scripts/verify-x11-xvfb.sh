#!/usr/bin/env bash
# Build and run the native XCB/Event Horizon foreign-fd smoke under Xvfb.
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
expected="$(find "$HOME/.dub/packages/expected" -name expected.d -path '*source*' | sort -V | tail -1)"
expected_src="$(dirname "$expected")"
during="$(find "$HOME/.dub/packages/during" -path '*/source/during/package.d' | sort -V | tail -1)"
during_src="$(dirname "$(dirname "$during")")"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# `during` declares `syscall(int, ...)` and druntime (reached through
# event-horizon-sys) `syscall(long, ...)`; one ldc2 invocation rejects the
# pair, so `during` is built on its own and linked.
ldc2 -lib -preview=in -preview=dip1000 -g -I"$during_src" \
  $(find "$during_src/during" -name '*.d') -of="$work/libduring.a"

echo ">> building sparkles:wsi X11 foreign-fd smoke ..."
ldc2 -preview=in -preview=dip1000 -g -i \
  -I"$repo/libs/wsi/src" \
  -I"$repo/libs/wsi/examples" \
  -I"$repo/libs/event-horizon/src" \
  -I"$repo/libs/event-horizon-sys/src" \
  -I"$repo/libs/input/src" \
  -I"$repo/libs/reflection/src" \
  -I"$repo/libs/math/src" \
  -I"$repo/libs/base/src" \
  -I"$repo/libs/test-runner/src" \
  -I"$repo/libs/test-attributes/src" \
  -I"$expected_src" \
  -i=-during \
  -I"$during_src" \
  "$work/libduring.a" \
  "$repo/libs/wsi/examples/x11-hosted-smoke.d" \
  "$repo/libs/wsi/src/xcb_native.c" \
  -L-lxcb -L-lxcb-xkb -L-lxcb-xtest -L-lxcb-xinput -L-lxcb-xfixes -L-lxcb-randr -L-lxcb-imdkit \
  -L-lxkbcommon -L-lxkbcommon-x11 \
  -of="$work/wsi-x11-smoke"

echo ">> building the test XIM server ..."
ldc2 -preview=in -preview=dip1000 -g -i \
  -I"$repo/libs/wsi/src" \
  -I"$repo/libs/wsi/examples" \
  "$repo/libs/wsi/examples/xim-test-server.d" \
  "$repo/libs/wsi/src/xcb_native.c" \
  -L-lxcb -L-lxcb-xkb -L-lxcb-xtest -L-lxcb-xinput -L-lxcb-xfixes -L-lxcb-randr -L-lxcb-imdkit \
  -L-lxkbcommon -L-lxkbcommon-x11 \
  -of="$work/xim-test-server"

cat >"$work/lane.sh" <<EOF
set -euo pipefail
"$work/xim-test-server" >"$work/xim-server.log" 2>&1 &
server_pid=\$!
trap 'kill "\$server_pid" 2>/dev/null || true' EXIT
for _ in \$(seq 1 100); do
  grep -q 'ready' "$work/xim-server.log" 2>/dev/null && break
  sleep 0.05
done
grep -q 'ready' "$work/xim-server.log"
XMODIFIERS=@im=test WSI_XIM_LANE=1 "$work/wsi-x11-smoke"
EOF

echo ">> running under Xvfb with the test XIM server ..."
xvfb-run -d -s "-screen 0 1024x768x24" bash "$work/lane.sh" \
  | tee "$work/output.log"
grep -q '^ok: X11 WSI conformance (19 checked, 3 skipped)' "$work/output.log"
grep -q '^ok: X11 raw motion is one event per device motion' "$work/output.log"
grep -q '^ok: X11 motion flood merged' "$work/output.log"
grep -q '^ok: X11 queue overflow reported, not fatal' "$work/output.log"
grep -q '^ok: X11 clipboard conformance (4 checked, 32 MiB' "$work/output.log"
grep -q "^ok: X11 reads another client's clipboard" "$work/output.log"
echo ">> sparkles:wsi X11 foreign-fd smoke verified under Xvfb."

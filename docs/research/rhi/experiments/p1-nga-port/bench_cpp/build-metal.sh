#!/usr/bin/env bash
# P4: builds the C++ benchmark against the original's Metal 4 backend
# (src/NoGraphicsAPIMetal.mm), with the original's own Apple flags (CMakeLists.txt:
# -O3 -DNDEBUG -std=gnu++20 -fno-exceptions -fno-rtti, -fno-objc-arc for the
# backend, the Metal, Foundation and QuartzCore frameworks) plus -mcpu=native,
# which the D build's -mcpu=native matches. Xcode's clang and SDK (the original
# needs the macOS 26+ SDK, which Nix's Apple SDK predates). Two binaries:
#   build/bench-metal      the backend as a separate translation unit
#   build/bench-metal-lto  the same with -flto
# Usage: bench_cpp/build-metal.sh [path to NoGraphicsAPI checkout at ffd9f2ab]
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
nga=${1:-$HOME/code/tmp/rhi-p4/NoGraphicsAPI}
test "$(git -C "$nga" rev-parse HEAD)" = ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89
mkdir -p "$here/build"
cxx() { env -u DEVELOPER_DIR -u SDKROOT -u NIX_CFLAGS_COMPILE -u NIX_LDFLAGS /usr/bin/xcrun -sdk macosx clang++ "$@"; }
flags=(-O3 -DNDEBUG -mcpu=native -std=gnu++20 -fno-exceptions -fno-rtti -mmacosx-version-min=26.0)
inc=(-I"$nga/include" -I"$nga/utility/include")
frameworks=(-framework Metal -framework Foundation -framework QuartzCore)
for lto in "" -flto; do
    out=$here/build/bench-metal${lto:+-lto}
    cxx "${flags[@]}" $lto "${inc[@]}" -fno-objc-arc -c "$nga/src/NoGraphicsAPIMetal.mm" -o "$out-backend.o"
    cxx "${flags[@]}" $lto "${inc[@]}" -c "$here/bench.cpp" -o "$out-bench.o"
    cxx "${flags[@]}" $lto "$out-backend.o" "$out-bench.o" "${frameworks[@]}" -o "$out"
    rm -f "$out-backend.o" "$out-bench.o"
    echo "built $out"
done

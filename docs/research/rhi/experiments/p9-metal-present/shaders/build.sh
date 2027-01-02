#!/usr/bin/env bash
# Compiles P6's burn job for Metal with P1's exact slangc and metal flags (see
# ../../p1-nga-port/shaders/build.sh). Needs slangc and Xcode's Metal toolchain.
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p metallib
p1=../../p1-nga-port/shaders
p6=../../p6-present/shaders
out=metallib/burn.comp.metallib
xcrun_metal() { env -u DEVELOPER_DIR -u SDKROOT /usr/bin/xcrun -sdk macosx "$@"; }
slangc "$p6/burn.slang" -target metal -DNOGRAPHICSAPI_METAL \
    -entry computeMain -stage compute \
    -fvk-use-c-layout -matrix-layout-row-major \
    -I "$p6" -I "$p1/include" -o "$out.metal"
xcrun_metal metal -std=metal4.0 -target "air64-apple-macos${MACOSX_DEPLOYMENT_TARGET:-26.0}" -c "$out.metal" -o "$out.air"
xcrun_metal metallib "$out.air" -o "$out"
rm -f "$out.air" "$out.metal"
echo "$out"

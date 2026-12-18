#!/usr/bin/env bash
# Compiles P5's D shaders to SPIR-V with the patched LDC (fork branch
# p5/root-pointers, built against the LLVM fork branch of the same name), and
# validates each module as P1's shaders/build.sh validates Slang's. One module
# holds a unit's vertex and fragment entry points; P1's loaders take a file per
# stage, so the module is written under both names.
#
#   LDC2=/path/to/patched/bin/ldc2 ./build.sh
set -euo pipefail
cd "$(dirname "$0")"
here=$PWD
ldc2=${LDC2:?set LDC2 to the patched ldc2 (see README, How to run)}
caps=shader,vertexStage,fragmentStage,uniformBlocks,pushConstants,intVertexInputs,bufferDeviceAddress
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p spv

compile() { # module
    # The prefix is relative to the working directory, so compile from $tmp.
    (cd "$tmp" && "$ldc2" -c -m64 -O --mdcompute-targets=vulkan-140 -capabilities=shader:$caps \
        -mdcompute-file-prefix="$1" "$here/shaders/$1.d")
    spirv-val --target-env vulkan1.4 --scalar-block-layout "$tmp/$1_vulkan140_64.spv"
}

compile bench_quad
cp "$tmp/bench_quad_vulkan140_64.spv" spv/bench_quad.vert.spv
cp "$tmp/bench_quad_vulkan140_64.spv" spv/bench_quad.frag.spv
compile bench_instanced
cp "$tmp/bench_instanced_vulkan140_64.spv" spv/bench_instanced.vert.spv
cp "$tmp/bench_instanced_vulkan140_64.spv" spv/bench_instanced.frag.spv
compile root_data
cp "$tmp/root_data_vulkan140_64.spv" spv/root_data.comp.spv
# The disassembly, one per module, unindented (the repository's editorconfig).
for m in bench_quad.vert bench_instanced.vert root_data.comp; do
    spirv-dis --no-indent "spv/$m.spv" -o "spv/${m%.*}.spvasm"
done
ls spv

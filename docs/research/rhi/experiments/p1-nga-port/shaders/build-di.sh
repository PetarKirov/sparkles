#!/usr/bin/env bash
# P4a: compiles P1's shaders for the descriptor-indexing binding model (the
# backend's heap emulation, NGA_HEAP_EMULATION=1) into spv-di/, under the
# same names as build.sh's spv/. The flags are build.sh's, except:
#   -I include-di (ahead of include)   the emulation's NoGraphicsAPI/shader.slang
#   no -capability spvDescriptorHeapEXT
#   -bindless-space-index 0            the global set is set 0
# See include-di/NoGraphicsAPI/shader.slang for the ABI.
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p spv-di

compile() { # output source entry stage [extra slangc options...]
    local output=$1 source=$2 entry=$3 stage=$4
    shift 4
    slangc "$source" -target spirv -profile spirv_1_5 \
        -emit-spirv-directly -fvk-use-entrypoint-name \
        -entry "$entry" -stage "$stage" \
        -fvk-use-c-layout -matrix-layout-row-major \
        -I . -I include-di -I include -bindless-space-index 0 \
        "$@" -o "spv-di/$output"
    spirv-val --target-env vulkan1.3 --scalar-block-layout "spv-di/$output"
    echo "spv-di/$output"
}

compile render_continuation.vert.spv render_continuation.slang vertexMain vertex
compile render_continuation.frag.spv render_continuation.slang fragmentMain fragment
compile root_data.comp.spv root_data.slang computeMain compute
compile root_data_aligned.comp.spv root_data.slang computeMain compute -DROOT_DATA_ALIGNMENT=16
compile root_data_generate.comp.spv root_data_generate.slang computeMain compute
compile shader_abi.comp.spv shader_abi.slang computeMain compute
compile bench_quad.vert.spv bench_quad.slang vertexMain vertex
compile bench_quad.frag.spv bench_quad.slang fragmentMain fragment
compile bench_instanced.vert.spv bench_instanced.slang vertexMain vertex
compile bench_instanced.frag.spv bench_instanced.slang fragmentMain fragment

/**
The shaders of the draw benchmark, `tools/draw-bench.d`, which as a single-file
program cannot name the folder they are in.
*/
module sparkles.rhi_oracle.bench_shaders;

import sparkles.rhi.types : ShaderStage;

@safe pure nothrow @nogc:

/// The stages of `quad`, one draw for each quad, and of `instanced`, one for all.
ShaderStage benchVertex(bool instanced) => instanced
    ? stage!"bench_instanced.vert"("vertexMain") : stage!"bench_quad.vert"("vertexMain");

/// ditto
ShaderStage benchFragment(bool instanced) => instanced
    ? stage!"bench_instanced.frag"("fragmentMain") : stage!"bench_quad.frag"("fragmentMain");

private ShaderStage stage(string name)(string entry)
{
    static immutable code = cast(immutable(ubyte)[]) import(name ~ ".spv");
    return ShaderStage(code, entry);
}

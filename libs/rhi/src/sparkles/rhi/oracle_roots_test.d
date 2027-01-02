/**
What the shaders of `sparkles:rhi-oracle` read: the painter's and the
benchmark's, whose Slang is with the tests' in `test/shaders`.

In a module of its own because both packages compile it. It holds no test.
*/
module sparkles.rhi.oracle_roots_test;

import sparkles.rhi.wire;

/// The reference canvas's record of a quad, `sparkles.ui_vulkan.shading.Instance`.
struct QuadRecord
{
    Float4 box;
    Float4 fill;
    Float4 edge;
    Float4 shape;
    Float4 texRect;
}

/// What the painter binds for a run of them.
struct PainterRoot
{
    GpuPointer!QuadRecord records;
    Float2 extent; /// The display's, in pixels.
    float srgb; /// 1 on an sRGB target.
    float turn; /// Quarter turns, 0 to 3.
    uint coverageTexture;
    uint colourTexture;
    uint imageTexture;
    uint nearestSampler;
    uint linearSampler;
    uint padding;
}

/// P1's benchmark: the root of one draw for each quad.
struct BenchQuadRoot
{
    GpuPointer!Float2 vertices; /// Six corners.
    Float2 offset; /// In clip space.
    Float4 color;
    Float2 scale; /// ditto
    uint[2] padding;
}

/// ditto: a quad of one draw for all
struct BenchInstance
{
    Float4 color;
    Float2 offset;
    Float2 padding;
}

/// ditto: that draw's root
struct BenchInstancedRoot
{
    GpuPointer!Float2 vertices;
    GpuPointer!BenchInstance instances;
    Float2 scale;
    uint[2] padding;
}

mixin assertWire!PainterRoot;
mixin assertWire!BenchQuadRoot;
mixin assertWire!BenchInstancedRoot;

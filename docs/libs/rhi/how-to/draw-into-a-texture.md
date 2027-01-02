# Draw into a texture

This page draws one triangle into a texture and reads it back. It needs
`slangc`, which the development shell has.

## Write the root

A draw takes one argument, the address of its root. The root is a D struct, and
its Slang declaration is generated from it, so the two cannot drift apart.
`assertWire` refuses a struct whose padding is not spelled out.

```d
import sparkles.rhi.wire : assertWire, Float4, GpuPointer, slangOf;

struct Root
{
    GpuPointer!Float4 corners;
    uint[2] padding; // the next field starts at a multiple of 16
    Float4 color;
}

mixin assertWire!Root;
```

`slangOf!Root` is the text of `roots.slang`. The shader includes it, and finds
the root at set 0 and binding 0:

```slang
#include "roots.slang"

[[vk::binding(0, 0)]] ConstantBuffer<Root> root;

[shader("vertex")]
float4 vertexMain(uint vertex : SV_VulkanVertexID) : SV_Position
{
    return root.corners[vertex];
}

[shader("fragment")]
float4 fragmentMain() : SV_Target0
{
    return root.color;
}
```

Compile each entry point for descriptor heaps, with C layout:

```bash
for stage in vertex fragment; do
    slangc triangle.slang -target spirv -profile spirv_1_5 \
        -emit-spirv-directly -fvk-use-entrypoint-name -fvk-use-c-layout \
        -capability spvDescriptorHeapEXT \
        -entry "${stage}Main" -stage "$stage" -o "triangle.$stage.spv"
done
```

## Make the objects

Clip space has y = −1 at the top of the image, and a triangle whose corners run
counter-clockwise there shows its front. A
texture is placed in a heap the program makes, and a view names the level a pass
draws into.

```d
import sparkles.rhi;

enum uint side = 64;
enum Float4 red = Float4([1, 0, 0, 1]);

auto made = createDevice();
assert(made.error == GpuError.none);
auto device = made.device;

TextureDesc desc = { extent: Uint32x3(side, side, 1),
    usage: TextureUsage.colorAttachment | TextureUsage.transferSource };
const room = getTextureSizeAlign(device, desc);
auto textures = createTextureHeap(device, room.size);
auto target = createTexture(device, desc, textures, 0);
auto view = createRenderView(target);

const ColorTargetDesc[1] targets = [{ format: desc.format }];
RasterPsoDesc pipeline = {
    vertex: { code: cast(immutable(ubyte)[]) import("triangle.vertex.spv"), entryPoint: "vertexMain" },
    fragment: { code: cast(immutable(ubyte)[]) import("triangle.fragment.spv"), entryPoint: "fragmentMain" },
    colorTargets: targets[],
};
auto pso = createRasterPso(device, pipeline);

// The root, and the corners behind it.
auto upload = createGpuHeap(device, 4096);
auto corners = cast(Float4*)(upload.cpu + 256);
corners[0] = Float4([-1, -1, 0, 1]);
corners[1] = Float4([-1, 1, 0, 1]);
corners[2] = Float4([1, -1, 0, 1]);
*cast(Root*) upload.cpu = Root(GpuPointer!Float4(upload.address + 256), [0, 0], red);

auto back = createGpuHeap(device, side * side * 4, MemoryType.readback);
auto timeline = createTimeline(device);
auto pool = createCommandPool(device);
```

A creation that fails returns null, or an empty heap, and tells the diagnostic
callback why. Commands on a null object poison their buffer, so a program may
look at `endCommands` alone. Roots lie at multiples of
`deviceCaps(device).rootAlignment`.

## Record

`initializeTexture` is a texture's first use and counts as a transfer write, so
a barrier from the transfer stage orders the pass after it. Nothing else names a
layout.

```d
auto commands = beginCommands(pool);
initializeTexture(commands, target);
barrier(commands, Stage.transfer, Access.transferWrite, Stage.colorOutput, Access.colorWrite);

const ColorAttachment[1] colors = [{ view: view, load: LoadOp.clear }];
RenderPassDesc pass = { colors: colors[] };
beginRenderPass(commands, pass);
bindPso(commands, pso);
draw(commands, upload.address, DrawDesc(vertexCount: 3));
endRenderPass(commands);

barrier(commands, Stage.colorOutput, Access.colorWrite, Stage.transfer, Access.transferRead);
copyTextureToMemory(commands, back.range, target, TextureRegion(extent: desc.extent), MemoryLayout.init);
barrier(commands, Stage.transfer, Access.transferWrite, Stage.host, Access.hostRead);
assert(endCommands(commands) == GpuError.none);
```

Every pass begins with a viewport and a scissor over its render area, no depth
or stencil test, and blend constants of zero, whatever the pass before it set.

## Submit and read

```d
SubmitDesc work = { commandBuffers: [commands], completion: TimelinePoint(timeline, 1) };
assert(submit(device, work) == GpuError.none);
assert(waitTimeline(work.completion) == GpuError.none);

// The upper left corner is inside the triangle, the lower right one outside.
ubyte[4] texel(uint x, uint y) => back.cpu[(y * side + x) * 4 .. (y * side + x) * 4 + 4][0 .. 4];
assert(texel(1, 1) == [255, 0, 0, 255] && texel(side - 2, side - 2) == [0, 0, 0, 255]);
```

Destroy the objects once the GPU is done with them, the texture before its heap
and the device last.

## Textures in shaders

A shader reaches a texture by the number of its slot, which the program puts in
the root:

- Make a heap of slots with `createTextureDescriptorHeap`, and write one with
  `writeTextureDescriptor`. The texture needs `TextureUsage.sampled`, or
  `storage` for a slot of kind `TextureDescriptorKind.storage`.
- Name the heap with `setTextureDescriptorHeap` before the draws that read it.
  It holds until another takes its place, across passes too.
- A write is the CPU's, and is seen by the submissions after it. Rewrite a slot
  only when no submitted work may read it.

Samplers work the same way, in a heap of their own.
[`slots.slang`](../../../../libs/rhi/test/shaders/slots.slang)
reads both.

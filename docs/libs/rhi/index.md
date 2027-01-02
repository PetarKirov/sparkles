# `sparkles:rhi`

`sparkles:rhi` is a graphics library for programs that manage their own GPU
memory. A shader reads buffers by address, a barrier names stages and access
kinds and no resource, and a [timeline](../../glossary.md#timeline-point) is
the one way the CPU learns that the GPU is done. Failures are values: nothing
throws, and recording and submission allocate nothing.

The backend is Vulkan 1.4 with descriptor heaps. Opening a device on a driver
without them fails with `unsupported` and tells the diagnostic callback every
extension and feature that is missing.

## What works

| Part                                                                              | State                                                               |
| --------------------------------------------------------------------------------- | ------------------------------------------------------------------- |
| Device selection, capabilities, diagnostics                                       | works                                                               |
| GPU heaps, addresses, byte copies between them                                    | works                                                               |
| Textures in heaps the program makes: copies, blits, aliasing                      | works                                                               |
| Descriptor heaps of textures and of samplers                                      | works                                                               |
| Pipelines from SPIR-V, render passes, draws, dispatches, mesh shading, timestamps | works                                                               |
| Queues, timelines, submissions, device loss, the retire queue                     | works                                                               |
| Windows                                                                           | not yet: a device that asks for presentation is refused             |
| The debug mode, which reports a program's races and misuse                        | not yet: use the Khronos validation layer (`DeviceDesc.validation`) |

## A copy through the GPU

```d
import sparkles.rhi;

void copyThroughTheGpu()
{
    auto made = createDevice();
    assert(made.error == GpuError.none);
    auto device = made.device;
    auto upload = createGpuHeap(device, 4096);
    auto back = createGpuHeap(device, 4096, MemoryType.readback);
    auto timeline = createTimeline(device);
    auto pool = createCommandPool(device);
    upload.cpu[0 .. 4096] = 7;

    auto commands = beginCommands(pool);
    copyMemory(commands, back.range, upload.range);
    // The CPU reads the result, so the writes end with a barrier to it.
    barrier(commands, Stage.transfer, Access.transferWrite, Stage.host, Access.hostRead);
    assert(endCommands(commands) == GpuError.none);

    SubmitDesc work = { commandBuffers: [commands], completion: TimelinePoint(timeline, 1) };
    assert(submit(device, work) == GpuError.none);
    assert(waitTimeline(work.completion) == GpuError.none && back.cpu[0] == 7);

    destroyCommandPool(pool);
    destroyTimeline(timeline);
    destroyGpuHeap(back);
    destroyGpuHeap(upload);
    destroyDevice(device);
}
```

A mistake in a recording poisons its command buffer: the diagnostic callback is
told at the call, `endCommands` returns the error, and a submission of that
buffer is rejected.

## Shaders

A shader's argument is one address, its root, and a root is a D struct.
`sparkles.rhi.wire` checks that every path lays the struct out alike and writes
its Slang declaration. Textures and samplers are numbers of slots.
[Draw into a texture](./how-to/draw-into-a-texture.md) shows the whole way from
a struct to a pixel.

The binaries a pipeline takes are SPIR-V for descriptor heaps. One that is cut
short, lacks its entry point, declares a capability of descriptor arrays, or has
another workgroup size than the program states, is refused before the driver
sees it; so is one whose workgroup size is a specialization constant or is
computed from some. A module built for emulated descriptor heaps mostly declares such a
capability. One that does not is not told apart, and goes to the driver.

## Testing

`dub test :rhi` runs the models on any machine. The tests on a driver need the
Mesa the development shell names in `$SPARKLES_RHI_MESA` and the validation
layers, and each skips where its GPU is missing. `SPARKLES_RHI_REQUIRE` names
GPUs whose tests fail instead: `discrete`, `integrated` or `lavapipe`, or several
with commas between; any other name fails them all. CI runs them on lavapipe, on x86_64 Linux alone, and its
shell requires that one; the tests on a hardware GPU skip there. A test that keeps a
device open for a minute is taken to hang, says so by name and ends. Under a
debugger, set `SPARKLES_RHI_NO_TIME_LIMIT=1`.

`dub test :rhi -b bench -- -i litmus` runs the counter bound's litmus test
optimized, which proves something only on an Arm host.

Run AddressSanitizer as `ci test :rhi --sanitize address`. It turns off
`detect_stack_use_after_return`, which gives every fiber a second stack: with it
the interleaving model's tests need gigabytes, and without it some tens of
megabytes. The whole suite with its three drivers takes more than 3.8 GiB on 32
threads, which is what `ci` leaves it under `ci host-run --mem 5900M`. There,
run it in parts: `-- -i "corpus|traces"`, `-- -i "profile|ported|textures"`,
and `-- -e` with all five names.

The tests' shaders are committed as SPIR-V beside their Slang in
`libs/rhi/test/shaders`, with the hashes of both. One test holds them to the
hashes and needs no tool, so a source that changes alone fails everywhere. Where
`slangc` is installed, another compiles each again and fails when it differs.

## Documentation

- [How to draw into a texture](./how-to/draw-into-a-texture.md)
- [Explanation: how the library is built](./explanation/design.md)

The [specification](../../specs/rhi/SPEC.md) is normative, and its
[plan](../../specs/rhi/PLAN.md) says what comes next.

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

| Part                                                                                  | State                                                              |
| ------------------------------------------------------------------------------------- | ------------------------------------------------------------------ |
| Device selection, capabilities, diagnostics                                           | works                                                              |
| GPU heaps, addresses, byte copies between them                                        | works                                                              |
| Texture heaps and placed textures                                                     | works, but no command fills or reads a texture yet                 |
| Queues, timelines, submissions, device loss, the retire queue                         | works                                                              |
| Render views, descriptor heaps, pipelines, draws, dispatches, texture copies, queries | declared; they report `unsupported`, or return a null or empty one |
| Windows                                                                               | not yet: a device that asks for presentation is refused            |

A command that is only declared poisons its command buffer: `endCommands`
returns `unsupported`, and a submission of that buffer is rejected.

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

## Testing

`dub test :rhi` runs the models on any machine. The tests on a driver need the
Mesa the development shell names in `$SPARKLES_RHI_MESA` and the validation
layers, and each skips where its GPU is missing. `dub test :rhi -b bench -- -i
litmus` runs the counter bound's litmus test optimized, which proves something
only on an Arm host. A test that keeps a device open for a minute is taken to
hang, says so by name and ends. Under a debugger, set
`SPARKLES_RHI_NO_TIME_LIMIT=1`.

Run AddressSanitizer as `ci test :rhi --sanitize address`. It turns off
`detect_stack_use_after_return`, which gives every fiber a second stack: with it
the interleaving model's tests need gigabytes, and without it some tens of
megabytes.

## Documentation

- [Explanation: how a submission's outcome is decided](./explanation/design.md)

The [specification](../../specs/rhi/SPEC.md) is normative, and its
[plan](../../specs/rhi/PLAN.md) says what comes next.

/**
Port of `tests/texture_copy_test.cpp`: 3D, array, cube and BC7 pitch
round trips through `copyMemoryToTexture` / `copyTextureToMemory`, checked
byte by byte.
*/
module tests_texture_copy;

import core.stdc.stdio : fprintf, stderr;
import core.stdc.string : memset;

import tests_common;
import nga;

private bool check(Device* device, TimelineSemaphore* timeline, ref ulong value, TextureType type, Format format)
    @system
{
    const bool compressed = format == Format.bc7Unorm;
    const bool volume = type == TextureType.threeD;
    const desc = TextureDesc(type: type, extent: Uint32x3(8, 8, volume ? 4u : 1u),
        layerCount: volume ? 1u : type == TextureType.cube ? 6u : 3u,
        format: format, usage: TextureUsage.transferSource | TextureUsage.transferDestination);
    const SizeAlign required = getTextureSizeAlign(device, desc);
    CommandPool* pool = createCommandPool(device);
    CommandBuffer* commands = beginCommands(pool);
    TextureHeap heap = createTextureHeap(device, required.size);
    Texture* texture = createTexture(device, desc, heap, 0);
    initializeTexture(commands, texture);
    GpuHeap upload = createGpuHeap(device, 4096);
    GpuHeap readback = createGpuHeap(device, 4096, MemoryType.readback);
    foreach (uint i; 0 .. 4096) upload.range.cpu[i] = cast(ubyte)(i * 17 + i / 16);
    memset(readback.range.cpu, 0xa5, 4096);
    const uint rowPitch = compressed ? 48 : 16;
    const uint slicePitch = compressed ? 144 : 64;
    const uint rowBytes = compressed ? 32 : 3;
    const copy = TextureCopyDesc(baseSlice: volume ? 0u : 1u, sliceCount: volume ? 1u : 2u,
        offset: Uint32x3(compressed ? 0u : 1u, compressed ? 0u : 1u, volume ? 1u : 0u),
        extent: Uint32x3(compressed ? 8u : 3u, compressed ? 8u : 2u, volume ? 2u : 1u),
        rowPitchBytes: rowPitch, slicePitchBytes: slicePitch);
    copyMemoryToTexture(commands, gpuRange(upload), texture, copy);
    // NVIDIA 596.99 needs a timeline wait before address-based image readback.
    endCommands(commands);
    submit(device, SubmitDesc(commands: (&commands)[0 .. 1], completion: TimelinePoint(timeline, ++value)));
    waitTimeline(TimelinePoint(timeline, value));
    commands = beginCommands(pool);
    barrier(commands, Stage.transfer, Access.transferWrite, Stage.transfer, Access.transferRead);
    copyTextureToMemory(commands, texture, gpuRange(readback), copy);
    endCommands(commands);
    submit(device, SubmitDesc(commands: (&commands)[0 .. 1], completion: TimelinePoint(timeline, ++value)));
    waitTimeline(TimelinePoint(timeline, value));
    bool valid = true;
    foreach (uint i; 0 .. 4096)
    {
        const uint slice = i / slicePitch;
        const uint inSlice = i % slicePitch;
        const bool copied = slice < 2 && inSlice / rowPitch < 2 && inSlice % rowPitch < rowBytes;
        const ubyte expected = copied ? cast(ubyte)(i * 17 + i / 16) : cast(ubyte) 0xa5;
        if (readback.range.cpu[i] != expected)
        {
            fprintf(stderr, "Texture copy type=%u format=%u at byte %u: got %u, expected %u.\n",
                cast(uint) type, cast(uint) format, i, readback.range.cpu[i], expected);
            valid = false;
            break;
        }
    }
    destroyCommandPool(pool);
    destroyGpuHeap(upload);
    destroyGpuHeap(readback);
    destroyTexture(texture);
    destroyTextureHeap(heap);
    return valid;
}

@("nga.textureCopy.pitchRoundTrips")
@system unittest
{
    onBigStack(() {
        Device* device = deviceOrSkip(DeviceDesc(timestampQueryCount: 0));
        TimelineSemaphore* timeline = createTimelineSemaphore(device);
        ulong value = 0;
        const bool valid = check(device, timeline, value, TextureType.threeD, Format.r8Unorm)
            && check(device, timeline, value, TextureType.twoDArray, Format.r8Unorm)
            && check(device, timeline, value, TextureType.cube, Format.r8Unorm)
            && (!supportsTextureFormat(device, Format.bc7Unorm, TextureUsage.transferSource | TextureUsage.transferDestination)
                || check(device, timeline, value, TextureType.twoDArray, Format.bc7Unorm));
        waitIdle(device);
        destroyTimelineSemaphore(timeline);
        destroyDevice(device);
        assert(valid, "3D/array/cube/BC7 pitch roundtrips: failed");
    });
}

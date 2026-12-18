/**
What the ported tests share: a device or a skip, shader loading, a bump
allocator, and a big stack to run on.

The C++ tests return 77 (CTest's skip code) when `create_device` reports
`unsupported`; here that is `skipTest` with the backend's own diagnostic.

GPU test bodies run on a fresh thread with an 8 MiB stack. The backend keeps
the original's stack arrays (`inspect_candidate` alone holds 512
`VkExtensionProperties`, 133 KB), and driver pipeline compilers recurse
deeply; together they can cross the test runner's 384 KiB worker budget,
which is a property of the runner, not of the port.
*/
module tests_common;

import core.stdc.stdlib : free, malloc;
import core.stdc.string : memcmp, memcpy, strncpy;
import core.thread : Thread;

import sparkles.test_runner.skip : skipTest;

import nga;

/// The extension of the compiled test shaders for this backend: SPIR-V for
/// Vulkan (`shaders/spv/`), metallibs for Metal (`shaders/metallib/`). Both
/// come from the same Slang sources (`shaders/build.sh`).
version (NgaMetal)
    enum shaderExtension = ".metallib";
else
    enum shaderExtension = ".spv";

/// The compiled shader `name` (`"root_data.comp"`) for this backend.
enum string shader(string name) = import(name ~ shaderExtension);

/// The last error-callback message on this thread.
private char[2048] lastMessage = 0;

private void recordError(const(char)* message, bool fatal) nothrow @nogc
{
    strncpy(lastMessage.ptr, message, lastMessage.length - 1);
}

/// The last error-callback message on this thread (`deviceOrSkip` installs
/// the recorder), and a way to clear it before a call.
const(char)[] lastErrorMessage() @system nothrow @nogc
{
    import core.stdc.string : strlen;
    return lastMessage[0 .. strlen(lastMessage.ptr)];
}

/// ditto
void clearLastErrorMessage() @system nothrow @nogc
{
    lastMessage[0] = 0;
}

/// Runs `body` on a thread with an 8 MiB stack and rethrows what it threw
/// (a failed assertion or a `skipTest`) on the caller's thread.
void onBigStack(scope void delegate() body) @system
{
    Throwable failure;
    auto thread = new Thread(() {
        try
            body();
        catch (Throwable t)
            failure = t;
    }, 8 * 1024 * 1024);
    thread.start();
    thread.join(false);
    if (failure !is null)
        throw failure;
}

/**
`create_device(desc)`, or skip the test with the reason the backend gave.

P4a: the `unittest-di` configuration (`version (NgaHeapEmulation)`) imports
the descriptor-indexing SPIR-V, so it asks for the heap emulation; a device
whose binding model does not match the imported shaders is skipped, never run.
*/
Device* deviceOrSkip(in DeviceDesc desc = DeviceDesc.init) @system
{
    version (NgaHeapEmulation)
    {
        import core.sys.posix.stdlib : setenv;
        setenv("NGA_HEAP_EMULATION", "1", 1);
    }
    setErrorCallback(&recordError);
    lastMessage[0] = 0;
    auto init = createDevice(desc);
    if (init.error == GpuError.unsupported)
    {
        import core.stdc.string : strlen;
        skipTest(lastMessage[0] ? lastMessage[0 .. strlen(lastMessage.ptr)].idup
            : "no Vulkan device with VK_EXT_descriptor_heap and VK_KHR_device_address_commands "
                ~ "(set VK_DRIVER_FILES to Mesa 26.2's RADV or lavapipe ICD), or no Metal 4 GPU");
    }
    assert(init.error == GpuError.none, "create_device failed");
    version (NgaHeapEmulation)
        enum bool emulatedShaders = true;
    else
        enum bool emulatedShaders = false;
    if (usesHeapEmulation(init.device) != emulatedShaders)
    {
        destroyDevice(init.device);
        skipTest(emulatedShaders ? "the device uses descriptor heaps, these shaders the heap emulation"
            : "the device emulates the heaps (NGA_HEAP_EMULATION=1); test with -c unittest-di");
    }
    return init.device;
}

/**
`load_test_shader` (tests/shader_code.h): a heap copy of the SPIR-V, so the
words are 4-byte aligned as `assert_spirv` requires (a string import is not),
or of the metallib, which begins with `MTLB`. Free with `free(code.ptr)`, as
the C++ tests free theirs.
*/
const(ubyte)[] loadShader(string bytes) @system nothrow @nogc
{
    version (NgaMetal)
        assert(bytes.length >= 4);
    else
        assert(bytes.length >= 20 && bytes.length % 4 == 0);
    auto data = cast(ubyte*) malloc(bytes.length);
    memcpy(data, bytes.ptr, bytes.length);
    version (NgaMetal)
        assert(memcmp(data, "MTLB".ptr, 4) == 0, "invalid test shader (not a metallib)");
    else
        assert(*cast(const(uint)*) data == 0x07230203u, "invalid test shader");
    return data[0 .. bytes.length];
}

/// `gpu::BumpAllocator` (utility/src/bump_allocator.cpp), single-threaded.
struct BumpAllocator
{
    enum ulong alignment = 16;
    GpuCpuRange!ubyte storage;
    ulong offset;

    GpuCpuRange!T allocate(T)(ulong count = 1) nothrow @nogc @system
    {
        const size = count * T.sizeof;
        assert(size != 0 && size <= storage.size - offset, "bump allocator exhausted");
        auto result = GpuCpuRange!T(cast(T*)(storage.cpu ? storage.cpu + offset : null),
            cast(T*)(storage.gpu + offset), size);
        offset += (size + alignment - 1) / alignment * alignment;
        return result;
    }

    void reset() nothrow @nogc @safe { offset = 0; }
}

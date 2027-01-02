/**
What the tests on a driver share: which driver, a device on it with the
validation layers on, and the count of what they said.

The pinned Mesa is `$SPARKLES_RHI_MESA`, which the development shell sets; a
test whose driver or GPU is missing skips. `$SPARKLES_RHI_REQUIRE` names the
members of `Gpu` whose tests must run, separated by commas: there a missing one
fails, and so does every test on a driver where it names none of them. CI sets
it to `lavapipe`, so that CI cannot pass without a driver.
*/
module sparkles.rhi.vulkan.fixture_test;

version (unittest):

import core.atomic : atomicExchange, atomicLoad, atomicOp;
import std.array : array;

import sparkles.rhi;
import sparkles.rhi.vulkan.device : createDeviceWithHooks;
import sparkles.rhi.vulkan.hooks : TestHooks;
import sparkles.test_runner.skip : skipTest;

/// The devices the tests run on, by a part of their names.
enum Gpu : string
{
    discrete = "RX 9070", /// RADV, one general and four compute-only queues.
    integrated = "610M", /// RADV on an older architecture.
    lavapipe = "llvmpipe", /// Mesa's software driver, one general queue.
}

/// Whether `required`, which names some members of `Gpu`, names this one. A name
/// of none of them is a slip, which would otherwise require nothing.
private bool namesGpu(string required, Gpu gpu) @safe pure
{
    import std.algorithm.iteration : filter, map, splitter;
    import std.algorithm.searching : canFind;
    import std.conv : to;
    import std.string : strip;
    import std.traits : EnumMembers;

    static immutable string[] members = [EnumMembers!Gpu].map!(g => g.to!string).array;
    bool found;
    foreach (name; required.splitter(',').map!strip.filter!(n => n.length != 0))
    {
        assert(members.canFind(name), "$SPARKLES_RHI_REQUIRE names " ~ name ~ ", which is no member of Gpu");
        found |= name == gpu.to!string;
    }
    return found;
}

@("rhi.vulkan.fixture.namesGpu")
@safe pure unittest
{
    assert(namesGpu("lavapipe", Gpu.lavapipe) && !namesGpu("lavapipe", Gpu.discrete));
    assert(namesGpu("discrete, lavapipe", Gpu.lavapipe) && namesGpu("discrete, lavapipe", Gpu.discrete));
    assert(!namesGpu("", Gpu.lavapipe));
}

@("rhi.vulkan.fixture.namesGpu.slip")
@system pure unittest
{
    import core.exception : AssertError;
    import std.exception : assertThrown;

    foreach (slip; ["lava", "lvp", "lavapipe, lvp", "Lavapipe"])
        assertThrown!AssertError(namesGpu(slip, Gpu.lavapipe), slip);
}

/// Skips a test for the lack of something its driver needs, or fails it where
/// that is `required`.
private noreturn missing(bool required, string what)
{
    if (required)
        assert(false, "$SPARKLES_RHI_REQUIRE names this driver, and the test " ~ what);
    skipTest(what);
}

/**
Throws every failed assertion as an object of its own. druntime keeps one for
each thread: a second assertion that fails while the first one unwinds, in the
destructor of a fixture or of a `RetireQueue`, would take the first one's message
and be chained to itself, and druntime would follow that chain for ever.
*/
private void failAlone(string file, size_t line, string message) nothrow @system
{
    import core.exception : AssertError;

    throw new AssertError(message.length ? message : "assertion failure", file, line);
}

shared static this()
{
    import core.exception : assertHandler;
    import std.file : exists;
    import std.process : environment;

    assertHandler = &failAlone;

    environment["MESA_VK_IGNORE_CONFORMANCE_WARNING"] = "1";
    // The loader reads this when an instance is made. A child process that
    // tests another driver sets its own.
    const mesa = environment.get("SPARKLES_RHI_MESA");
    if (mesa.length == 0 || "VK_DRIVER_FILES" in environment)
        return;
    version (AArch64)
        enum arch = "aarch64";
    else
        enum arch = "x86_64";
    string files;
    foreach (name; ["radeon", "lvp"])
    {
        const path = mesa ~ "/share/vulkan/icd.d/" ~ name ~ "_icd." ~ arch ~ ".json";
        if (path.exists)
            files ~= (files.length ? ":" : "") ~ path;
    }
    if (files.length)
        environment["VK_DRIVER_FILES"] = files;
}

/**
A test that opens a device, or has one open, for longer than this has hung, in
the driver or on a wait nobody ends. The alarm then names the test and ends the
process, and the runner reports the test that was running: neither
`dub test :rhi` nor `ci test` waits for anything else. A test under a debugger
takes longer: `SPARKLES_RHI_NO_TIME_LIMIT=1` turns the alarm off.
*/
private enum uint testSeconds = 60;

private shared uint openDevices;
private __gshared char[256] openedAt; // what the alarm says; written before it is set
private __gshared size_t openedAtLength; // ditto

version (Posix)
{
    private extern (C) void onAlarm(int) nothrow @nogc @system
    {
        import core.stdc.signal : raise, signal, SIG_DFL;
        import core.sys.posix.signal : SIGALRM;
        import core.sys.posix.unistd : write;

        cast(void) write(2, openedAt.ptr, openedAtLength);
        signal(SIGALRM, SIG_DFL);
        raise(SIGALRM);
    }

    /// A device is about to be opened at `file`'s `line`.
    private void startLimit(string file, size_t line) @system
    {
        import core.stdc.signal : signal;
        import core.stdc.stdio : snprintf;
        import core.sys.posix.signal : SIGALRM;
        import core.sys.posix.unistd : alarm;
        import std.process : environment;

        atomicOp!"+="(openDevices, 1);
        if ("SPARKLES_RHI_NO_TIME_LIMIT" in environment)
            return;
        const name = testAt(file, line);
        const length = snprintf(openedAt.ptr, openedAt.length,
            "%.*s is taken to hang: %u s ago it opened a device, at %.*s:%zu\n", cast(int) name.length, name.ptr,
            testSeconds, cast(int) file.length, file.ptr, line);
        openedAtLength = length < openedAt.length ? length : openedAt.length;
        signal(SIGALRM, &onAlarm);
        alarm(testSeconds);
    }

    /// The last one is closed.
    private void endLimit() @system
    {
        import core.sys.posix.unistd : alarm;

        if (atomicOp!"-="(openDevices, 1) == 0)
            alarm(0);
    }
}
else
{
    private void startLimit(string, size_t) {}
    private void endLimit() {}
}

/// The name of the test that `line` of `file` is in, read from the source; the
/// part before a `~` of a name put together there.
private string testAt(string file, size_t line)
{
    import std.algorithm.searching : findSplit;
    import std.file : readText;
    import std.string : lineSplitter;

    string name;
    try
        foreach (text; readText(file).lineSplitter)
        {
            if (auto split = text.findSplit(`@("`))
                name = split[2].findSplit(`"`)[0];
            if (line-- == 1)
                break;
        }
    catch (Exception)
        return "a test"; // the source is elsewhere
    return name.length ? name : "a test";
}

@("rhi.vulkan.fixture.testAt")
@system unittest
{
    assert(testAt(__FILE__, __LINE__) == "rhi.vulkan.fixture.testAt");
    assert(testAt("nowhere.d", 1) == "a test");
}

/// Collects what a device reports.
struct Sink
{
    private shared uint validations; /// From the layers.
    private shared uint others; /// From the library.
    private char[2048] text; /// The last one.
    private size_t length;
    private char[2048] bad; /// The first from the layers.
    private size_t badLength;
    bool expected; /// A validation message is what the test wants.

    Diagnostics diagnostics() return => Diagnostics(&hear, &this);

    private static void hear(void* context, scope const(char)[] message) nothrow @nogc
    {
        import std.algorithm.searching : startsWith;

        auto sink = cast(Sink*) context;
        const layer = message.startsWith("validation: ");
        if (layer)
        {
            if (atomicOp!"+="(sink.validations, 1) != 1)
                return;
            sink.badLength = message.length;
            sink.bad[0 .. message.length] = message;
            return;
        }
        atomicOp!"+="(sink.others, 1);
        sink.length = message.length;
        sink.text[0 .. message.length] = message;
    }

    /// What the library reported last.
    const(char)[] last() const return => text[0 .. length];

    /// Forgets that.
    void forget()
    {
        length = 0;
    }

    /// How often it reported.
    uint count() const => atomicLoad(others);

    /// Whether the last report holds `part`.
    bool said(string part) const
    {
        import std.algorithm.searching : canFind;

        return last.canFind(part);
    }

    /// Fails if the layers said anything (RHV6).
    void checkSilent() const
    {
        assert(atomicLoad(validations) == 0, bad[0 .. badLength].idup);
    }
}

/// A device for one test, closed and checked with the test.
struct Fixture
{
    Device* device;
    Sink* sink;
    TestHooks* hooks;
    DeviceCaps caps;
    bool leaves; /// The test closes the device itself.

    @disable this(this);

    /**
    Closes the device and checks what was said, also while a failed assertion
    of the test unwinds.

    A call the test left at a gate goes on, so that its thread ends and the
    process can. Its device then stays open.
    */
    ~this()
    {
        if (device is null)
            return;
        const stopped = hooks !is null && hooks.releaseAll();
        scope (exit)
            endLimit();
        if (!leaves && !stopped)
            destroyDevice(device);
        assert(!stopped, "the test ended with a call held at a gate");
        sink.checkSilent();
        assert(sink.last != "destroyDevice: objects made from the device are still alive", "a test leaked an object");
    }

    /// Submits `record`'s commands, signalling `point`.
    GpuError run(CommandPool* pool, TimelinePoint point, scope void delegate(CommandBuffer*) record,
        uint queue = 0, scope const(TimelinePoint)[] waits = null)
    {
        auto buffer = beginCommands(pool);
        record(buffer);
        const ended = endCommands(buffer);
        if (ended != GpuError.none)
            return ended;
        SubmitDesc desc = { commandBuffers: [buffer], waits: waits, completion: point };
        return submit(device, desc, queue);
    }
}

/// Makes a device that may fail, within the time a test has.
DeviceInit create(DeviceDesc desc, TestHooks* hooks = null, string file = __FILE__, size_t line = __LINE__)
{
    startLimit(file, line);
    scope (exit)
        endLimit();
    return hooks is null ? createDevice(desc) : createDeviceWithHooks(desc, hooks);
}

/// Opens `gpu`, or skips the test. `hooks` stands before the driver.
Fixture open(Gpu gpu, TestHooks* hooks = null, DeviceDesc desc = DeviceDesc.init, string file = __FILE__,
    size_t line = __LINE__)
{
    import std.process : environment;

    const required = namesGpu(environment.get("SPARKLES_RHI_REQUIRE"), gpu);
    if (environment.get("SPARKLES_RHI_MESA").length == 0)
        missing(required, "needs the pinned Mesa: $SPARKLES_RHI_MESA is unset");
    startLimit(file, line);
    scope (failure)
        endLimit();
    auto sink = new Sink;
    desc.adapter = gpu;
    desc.validation = Validation.synchronization;
    desc.diagnostics = sink.diagnostics;
    const made = hooks is null ? createDevice(desc) : createDeviceWithHooks(desc, hooks);
    if (made.error == GpuError.unsupported && (sink.said("no Vulkan GPU") || sink.said("validation layer is missing")))
        missing(required, "needs a driver for " ~ gpu ~ " and the validation layers: " ~ sink.last.idup);
    assert(made.error == GpuError.none, sink.last.idup);
    return Fixture(cast(Device*) made.device, sink, hooks, deviceCaps(cast(Device*) made.device));
}

/// A test that ends with a thread's call held lets it go, and says so.
@("rhi.vulkan.fixture.releasesHeldCalls")
@system
unittest
{
    import core.exception : AssertError;
    import core.thread : Thread;
    import sparkles.rhi.vulkan.hooks : Gate;

    string first, second;
    Thread other;
    bool returned;
    try
    {
        auto hooks = new TestHooks;
        auto f = open(Gpu.lavapipe, hooks);
        auto timeline = createTimeline(f.device);
        hooks.arm(Gate.entering);
        other = new Thread({
            ulong value;
            returned = queryTimeline(timeline, value) == GpuError.none;
        }).start();
        hooks.awaitArrival(Gate.entering);
        assert(false, "the test's own");
    }
    catch (AssertError error)
    {
        first = error.msg;
        second = error.next is null ? null : error.next.msg;
    }
    other.join();
    assert(returned && first == "the test's own" && second == "the test ended with a call held at a gate");
}

/// A test that fails with its device open says both what failed and what the
/// layers said, and ends.
@("rhi.vulkan.fixture.failsWhileUnwinding")
@system
unittest
{
    import core.exception : AssertError;

    string first, second;
    try
    {
        auto f = open(Gpu.lavapipe);
        Sink.hear(f.sink, "validation: planted");
        assert(false, "the test's own");
    }
    catch (AssertError error)
    {
        first = error.msg;
        second = error.next is null ? null : error.next.msg;
    }
    assert(first == "the test's own" && second == "validation: planted");
}

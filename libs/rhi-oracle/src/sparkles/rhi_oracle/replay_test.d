/**
Every recorded frame through the painter on `sparkles:rhi` and through the
reference canvas on the same GPU, pixel by pixel
($(LINK2 ../../../../docs/specs/rhi/backends.md, backends), RHB15).

The frames are compared on whatever driver is there. `recordings/sha256.txt` is
a check of the reference itself: it names the recordings and, for each driver by
the full name Vulkan gives it, what the reference canvas draws of them: format,
size and texels of every frame. So a change of the canvas or of a driver that
moves both renderers alike does not pass unseen. The name holds the version of
LLVM and the width of its vectors, which is why a new Mesa is an unknown driver.
On an unknown one the comparison runs without that check; where
`$SPARKLES_RHI_REQUIRE` names the driver, as in CI, the test then fails and says
what to do. After a change of the canvas or of the pinned Mesa, write the file
anew for the drivers here, and look at the frames that changed:

---
SPARKLES_RHI_WRITE_REFERENCES=1 dub test :rhi-oracle
---
*/
module sparkles.rhi_oracle.replay_test;

version (unittest):

import std.conv : text;

import sparkles.base.hash.blake3 : blake3;
import sparkles.rhi;
import sparkles.rhi_oracle.canvas : ReferenceCanvas;
import sparkles.rhi_oracle.frames : Frame;
import sparkles.rhi_oracle.painter : Painter;
import sparkles.test_runner.attributes : serial;
import sparkles.test_runner.skip : skipTest;

/// The recordings: 12 of applications and a synthetic one of what none of them
/// draws (P2's README says of what each is).
immutable string[] recordings = ["gallery-decoration", "gallery-overlays", "gallery-primitives", "gallery-table",
    "source-view", "source-view-2", "synthetic", "terminal", "text-demos-bubbles", "text-demos-editorial",
    "text-demos-richtext", "text-lab", "text-lab-noloupe"];

/// Their frames in all.
enum size_t frameCount = 178;

/// How far a frame may be from the reference's (RHB15): a channel by 1, in at most
/// this many pixels, since Slang compiled the painter's shaders and LDC the
/// canvas's.
enum size_t pixelsOff = 8;

/// The drivers, by how their names begin, on which every frame has been equal. They
/// have no room to hide a fault in.
immutable string[] exact = ["AMD Radeon RX 9070 XT (RADV", "llvmpipe (LLVM"];

/// How two images of four-byte texels differ.
struct Difference
{
    size_t pixels; /// with a channel that differs
    uint most; /// of a channel

    bool tolerated() const @safe pure nothrow @nogc => most <= 1 && pixels <= pixelsOff; ///

    /// Whether `gpu` may differ so.
    bool tolerated(string gpu) const @safe pure nothrow @nogc
    {
        import std.algorithm.searching : startsWith;

        foreach (name; exact)
            if (gpu.startsWith(name))
                return pixels == 0;
        return tolerated;
    }
}

/// ditto
Difference compare(scope const(ubyte)[] a, scope const(ubyte)[] b) @safe pure nothrow @nogc
in (a.length == b.length && a.length % 4 == 0)
{
    import std.algorithm.comparison : max;

    Difference d;
    if (a == b)
        return d; // as nearly every frame
    for (size_t i; i < a.length; i += 4)
    {
        uint most;
        foreach (c; i .. i + 4)
            most = max(most, a[c] > b[c] ? a[c] - b[c] : b[c] - a[c]);
        d.pixels += most != 0;
        d.most = max(d.most, most);
    }
    return d;
}

@("rhi_oracle.compare")
@safe pure nothrow unittest
{
    auto a = new ubyte[4 * 20];
    auto b = a.dup;
    assert(compare(a, b) == Difference.init);
    foreach (i; 0 .. pixelsOff)
        b[i * 4 + i % 4] = 1;
    assert(compare(a, b) == Difference(pixelsOff, 1) && compare(b, a).tolerated);
    b[$ - 1] = 1;
    assert(!compare(a, b).tolerated, "one pixel too many");
    b[] = 0;
    b[2] = 2;
    assert(compare(a, b) == Difference(1, 2) && !compare(a, b).tolerated);

    // One pixel by one is room a driver has until it is known to need none.
    const one = Difference(1, 1);
    assert(one.tolerated("NVIDIA GeForce RTX 4090") && !one.tolerated("llvmpipe (LLVM 21.1.8, 256 bits)"));
    assert(!one.tolerated("AMD Radeon RX 9070 XT (RADV GFX1201)") && Difference.init.tolerated("llvmpipe (LLVM 22"));
}

/// What the layers and the library say of a painter's device.
private struct Sink
{
    char[1024] first;
    size_t length;

    static void hear(void* context, scope const(char)[] message) nothrow @nogc
    {
        auto sink = cast(Sink*) context;
        if (sink.length != 0)
            return;
        sink.length = message.length < sink.first.length ? message.length : sink.first.length;
        sink.first[0 .. sink.length] = message[0 .. sink.length];
    }
}

/// The file of a recording, unpacked; and its hash, as it lies there.
private const(ubyte)[] unpack(string path, out string hash)
{
    import std.digest : LetterCase, toHexString;
    import std.digest.sha : sha256Of;
    import std.file : read;
    import std.zlib : HeaderFormat, UnCompress;

    const packed = cast(const(ubyte)[]) read(path);
    hash = toHexString!(LetterCase.lower)(sha256Of(packed)).idup;
    auto z = new UnCompress(HeaderFormat.gzip);
    auto bytes = cast(const(ubyte)[]) z.uncompress(packed);
    return bytes ~ cast(const(ubyte)[]) z.flush();
}

/// A driver, as Mesa names its loader file, and as `$SPARKLES_RHI_REQUIRE` does.
private struct Driver
{
    string loader, name;
}

/// Whether `required`, which names some GPUs of `sparkles:rhi`'s tests, names
/// this one. A name of none of them is a slip, which would require nothing.
private bool namesDriver(string required, string name) @safe pure
{
    import std.algorithm.comparison : among;
    import std.algorithm.iteration : filter, map, splitter;
    import std.string : strip;

    bool found;
    foreach (one; required.splitter(',').map!strip.filter!(n => n.length != 0))
    {
        assert(one.among("discrete", "integrated", "lavapipe"),
            "$SPARKLES_RHI_REQUIRE names " ~ one ~ ", which is no GPU of the tests");
        found |= one == name;
    }
    return found;
}

@("rhi_oracle.replay.namesDriver")
@system pure unittest
{
    import core.exception : AssertError;
    import std.exception : assertThrown;

    assert(namesDriver("discrete, lavapipe", "lavapipe") && !namesDriver("integrated", "lavapipe"));
    assert(!namesDriver("", "lavapipe"));
    foreach (slip; ["lvp", "lavapipe, lvp"])
        assertThrown!AssertError(namesDriver(slip, "lavapipe"), slip);
}

/// Draws every frame on `driver`, and compares.
private void replay(Driver driver)
{
    import std.algorithm.iteration : filter;
    import std.algorithm.searching : canFind, startsWith;
    import std.array : array;
    import std.digest : LetterCase, toHexString;
    import std.digest.sha : sha256Of;
    import std.file : exists, readText, write;
    import std.path : buildPath, dirName;
    import std.process : environment;
    import std.stdio : writeln;
    import std.string : lineSplitter;

    const required = namesDriver(environment.get("SPARKLES_RHI_REQUIRE"), driver.name);
    noreturn missing(string what)
    {
        if (required)
            assert(false, "$SPARKLES_RHI_REQUIRE names " ~ driver.name ~ ", and the test lacks " ~ what);
        skipTest("lacks " ~ what);
    }

    const folder = __FILE_FULL_PATH__.dirName.buildPath("../../../recordings");
    if (!folder.exists)
        missing("the recordings, which are elsewhere");
    const mesa = environment.get("SPARKLES_RHI_MESA");
    version (AArch64)
        enum arch = "aarch64";
    else
        enum arch = "x86_64";
    const loader = mesa ~ "/share/vulkan/icd.d/" ~ driver.loader ~ "_icd." ~ arch ~ ".json";
    if (mesa.length == 0 || !loader.exists)
        missing("the pinned Mesa: $SPARKLES_RHI_MESA");
    if (environment.get("SPARKLES_FONTS_PATH").length == 0)
        missing("the recordings' fonts: $SPARKLES_FONTS_PATH");
    environment["MESA_VK_IGNORE_CONFORMANCE_WARNING"] = "1";
    environment["VK_DRIVER_FILES"] = loader;
    scope (exit)
        environment.remove("VK_DRIVER_FILES");

    const update = environment.get("SPARKLES_RHI_WRITE_REFERENCES") == "1";
    const hashes = folder.buildPath("sha256.txt");
    const known = hashes.exists ? hashes.readText : "";
    string lines, problems, gpu, worstAt;
    Difference worst;
    bool referenced;
    size_t frames;
    Device* device;
    auto sink = new Sink;
    scope (exit)
        if (device !is null)
            destroyDevice(device);
    Painter painter;
    scope (exit)
        if (painter !is null)
            painter.destroy();
    foreach (name; recordings)
    {
        string hash;
        const recording = unpack(folder.buildPath(name ~ ".spkrec.gz"), hash);
        const ofRecording = text("recording ", name, " ", hash, "\n");
        auto canvas = ReferenceCanvas.open(recording);
        if (canvas is null)
            missing("a GPU for " ~ driver.loader);
        scope (exit)
            canvas.destroy();
        if (device is null)
        {
            gpu = canvas.deviceName;
            DeviceDesc desc = { adapter: gpu, validation: Validation.synchronization,
                diagnostics: Diagnostics(&Sink.hear, sink) };
            const made = createDevice(desc);
            assert(made.error == GpuError.none, sink.first[0 .. sink.length].idup);
            device = cast(Device*) made.device;
            painter = new Painter(device);
            referenced = known.canFind(text("drawn ", gpu, ": "));
        }
        ubyte[] drawn; // of each frame, what it is and a hash of its texels
        Frame frame;
        const(ubyte)[] expected;
        for (uint i; canvas.next(frame, expected); ++i, ++frames)
        {
            const uint[4] about = [i, frame.format, frame.drawnWidth, frame.drawnHeight];
            const texels = blake3(expected);
            drawn ~= cast(const(ubyte)[]) about[] ~ texels[];
            const d = compare(painter.draw(frame), expected);
            if (worstAt.length == 0 || d.most > worst.most || d.most == worst.most && d.pixels > worst.pixels)
            {
                worst = d;
                worstAt = text(name, " ", i);
            }
            if (!d.tolerated(gpu))
                problems ~= text(name, " ", i, ": ", d.pixels, " pixels differ, by up to ", d.most, "\n");
        }
        const ofDrawn = text("drawn ", gpu, ": ", name, " ", toHexString!(LetterCase.lower)(sha256Of(drawn)), "\n");
        assert(update || known.canFind(ofRecording), "not what recordings/sha256.txt says: " ~ ofRecording);
        assert(update || !referenced || known.canFind(ofDrawn), "the reference canvas does not draw what "
            ~ "recordings/sha256.txt says: " ~ ofDrawn);
        lines ~= ofRecording ~ ofDrawn;
    }
    writeln(gpu, ": ", frames, " frames; the worst is ", worstAt, ", ", worst.pixels, " pixels off by up to ",
        worst.most, referenced || update ? "" : "; recordings/sha256.txt does not know this driver");
    assert(frames == frameCount, text(frames, " frames"));
    assert(problems.length == 0, problems);
    assert(sink.length == 0, sink.first[0 .. sink.length].idup);
    if (update)
    {
        string all;
        foreach (line; known.lineSplitter.filter!(l => l.startsWith("drawn ") && !l.startsWith(text("drawn ", gpu, ": "))))
            all ~= line ~ "\n";
        foreach (kind; ["recording ", "drawn "])
            foreach (line; lines.lineSplitter.filter!(l => l.startsWith(kind)))
                all ~= line ~ "\n";
        write(hashes, all);
    }
    // Last: the frames agree, and only what they agree with is unknown.
    assert(referenced || update || !required, text("recordings/sha256.txt has no references of ", gpu,
        ", which $SPARKLES_RHI_REQUIRE names as ", driver.name, ". The painter draws what the canvas does, but ",
        "nothing says that the canvas draws what it did. If the pinned Mesa or LLVM changed, run ",
        "SPARKLES_RHI_WRITE_REFERENCES=1 dub test :rhi-oracle on a host with this driver, look at the recordings ",
        "whose line differs from the old driver's, and commit the file."));
}

// Alone: the loader takes its driver from the environment.
static foreach (driver; [Driver("radeon", "discrete"), Driver("lvp", "lavapipe")])
{
    @("rhi_oracle.replay." ~ driver.loader)
    @serial @system unittest
    {
        replay(driver);
    }
}

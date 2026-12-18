/**
The recorder's readback tests: frames recorded from one canvas and replayed on
another draw the same pixels.
*/
module sparkles.ui_vulkan.recorder_test;

version (unittest):

import std.file : dirEntries, mkdirRecurse, read, rmdirRecurse, SpanMode, tempDir;
import std.format : format;
import std.path : buildPath;
import std.process : environment, thisProcessID;
import std.string : toStringz;

import sparkles.base.term_color : RgbColor;
import sparkles.shaders : v4;
import sparkles.test_runner.attributes : serial;
import sparkles.test_runner.skip : skipTest;
import sparkles.ui.geometry : Point, Rect, Size;
import sparkles.ui.image : ImageData, ImageHandle, ImageRegistry;
import sparkles.ui.style : Visual;
import sparkles.ui_vulkan.painter : Degradation, FrameMetrics, FrameReport, TextMetrics;
import sparkles.ui_vulkan.recorder;
import sparkles.ui_vulkan.testing : Canvas, readbackEnabled, readbackSkipReason, Rig, RigOptions;
import sparkles.ui_vulkan.upload : Texels;

@("ui_vulkan.recorder.replayDrawsTheRecordedPixels")
@serial @system unittest
{
    if (!readbackEnabled)
        return skipTest(readbackSkipReason);
    const fonts = environment.get("SPARKLES_FONTS_PATH");
    assert(fonts.length, "SPARKLES_FONTS_PATH is required");
    const font = cast(const(ubyte)[]) read(buildPath(fonts, "DejaVuSansMono.ttf"));

    // Three frames of shapes, clips, an image and text.
    ImageHandle handle;
    const runs = recordAndReplay("shapes", 3, (Rig* rig) {
        auto pixels = new ubyte[4 * 4 * 4];
        foreach (i, ref b; pixels)
            b = cast(ubyte)(i * 37);
        handle = rig.images.register(pixels, Size(4, 4));
        assert(rig.canvas.cellFont(font, 16, TextMetrics(ascent: 14)));
    }, (Rig* rig, ref Canvas c, size_t f) {
        c.fillPx(2, 3, 40, 10, v4(0.8f, 0.2f, 0.1f, 1));
        c.roundedPx(10 + cast(int) f, 20, 50, 30, 6, v4(0.1f, 0.5f, 0.9f, 0.7f));
        c.clipPx(0, 0, 60, 60);
        c.fillRect(Rect(1, 1, 4, 1), Visual(bg: RgbColor(20, 200, 30), hasBg: true));
        c.unclipPx();
        c.imageSourcePx(handle, 70, 5, 16, 16, 0, 0, 4, 4);
        c.textRun(Point(0, 3), "replay me", Visual(fg: RgbColor(250, 250, 250)));
        // Recorded and replayed: it may load faces and shape.
        cast(void) c.inspectTextPx("replay", 3);
    });
    assert(runs.calls >= 3 * 7, format("%s calls", runs.calls));
}

@("ui_vulkan.recorder.aReplacedImageReplaysItsNewPixels")
@serial @system unittest
{
    if (!readbackEnabled)
        return skipTest(readbackSkipReason);

    // `ImageRegistry.replace` keeps the handle and bumps the contents'
    // generation: frame 1 draws the blue that replaced frame 0's red.
    ImageHandle handle;
    const runs = recordAndReplay("replace", 2, (Rig* rig) {
        handle = rig.images.register(solid(255, 0, 0), Size(4, 4));
    }, (Rig* rig, ref Canvas c, size_t f) {
        c.imageSourcePx(handle, 10, 10, 16, 16, 0, 0, 4, 4);
    }, (Rig* rig, size_t f) {
        if (f == 0)
            rig.images.replace(handle, ImageData(rgba: solid(0, 0, 255), size: Size(4, 4)));
    });
    assert(pixelAt(runs.recorded[0], 18, 18) != pixelAt(runs.recorded[1], 18, 18),
        "the replacement drew nothing new");
}

@("ui_vulkan.recorder.twoRegistriesReplayTheirOwnImages")
@serial @system unittest
{
    if (!readbackEnabled)
        return skipTest(readbackSkipReason);

    // Two registries issue the same handle for different images, and a frame
    // draws from each in turn.
    auto second = new ImageRegistry;
    ImageHandle first, other;
    const runs = recordAndReplay("registries", 1, (Rig* rig) {
        first = rig.images.register(solid(255, 0, 0), Size(4, 4));
        other = second.register(solid(0, 0, 255), Size(4, 4));
        assert(first == other);
    }, (Rig* rig, ref Canvas c, size_t f) {
        c.imageSourcePx(first, 10, 10, 16, 16, 0, 0, 4, 4);
        c.images(second);
        c.imageSourcePx(other, 40, 10, 16, 16, 0, 0, 4, 4);
        c.images(&rig.images);
    });
    assert(pixelAt(runs.recorded[0], 18, 18) != pixelAt(runs.recorded[0], 48, 18),
        "both registries drew the same image");
}

@("ui_vulkan.recorder.aRemovedImageReplaysAsMissing")
@serial @system unittest
{
    if (!readbackEnabled)
        return skipTest(readbackSkipReason);

    // Removed between frames, the handle draws nothing in frame 1; the
    // removal is recorded before frame 1 begins, when the canvas evicts.
    ImageHandle handle;
    const runs = recordAndReplay("remove", 2, (Rig* rig) {
        handle = rig.images.register(solid(255, 0, 0), Size(4, 4));
    }, (Rig* rig, ref Canvas c, size_t f) {
        c.imageSourcePx(handle, 10, 10, 16, 16, 0, 0, 4, 4);
    }, (Rig* rig, size_t f) {
        rig.images.remove(handle);
    });
    assert(pixelAt(runs.recorded[0], 18, 18) != pixelAt(runs.recorded[1], 18, 18),
        "the removed image was drawn");
    assert(pixelAt(runs.recorded[1], 18, 18) == pixelAt(runs.recorded[1], 2, 2),
        "the removed image was drawn");
    assert(kindsBefore(runs.recording, 2, RecordKind.imageGone) == 1,
        "the removal is not recorded before frame 1 begins");
}

@("ui_vulkan.recorder.anEmptyReplacementReplaysAsMissing")
@serial @system unittest
{
    if (!readbackEnabled)
        return skipTest(readbackSkipReason);

    // Replaced with no pixels, the handle stays valid and draws nothing.
    ImageHandle handle;
    const runs = recordAndReplay("empty", 2, (Rig* rig) {
        handle = rig.images.register(solid(255, 0, 0), Size(4, 4));
    }, (Rig* rig, ref Canvas c, size_t f) {
        c.imageSourcePx(handle, 10, 10, 16, 16, 0, 0, 4, 4);
    }, (Rig* rig, size_t f) {
        rig.images.replace(handle, ImageData(size: Size(4, 4)));
    });
    assert(pixelAt(runs.recorded[1], 18, 18) == pixelAt(runs.recorded[1], 2, 2),
        "the emptied image was drawn");
    assert(pixelAt(runs.recorded[0], 18, 18) != pixelAt(runs.recorded[1], 18, 18));
}

@("ui_vulkan.recorder.aReusedSlotReplaysTheNewImageOnly")
@serial @system unittest
{
    if (!readbackEnabled)
        return skipTest(readbackSkipReason);

    // Removed, and its slot given to a new image under a newer generation:
    // the old handle draws nothing, the new one the new pixels.
    ImageHandle old, next;
    const runs = recordAndReplay("reuse", 2, (Rig* rig) {
        old = rig.images.register(solid(255, 0, 0), Size(4, 4));
    }, (Rig* rig, ref Canvas c, size_t f) {
        c.imageSourcePx(old, 10, 10, 16, 16, 0, 0, 4, 4);
        if (f == 1)
            c.imageSourcePx(next, 40, 10, 16, 16, 0, 0, 4, 4);
    }, (Rig* rig, size_t f) {
        if (f != 0)
            return;
        rig.images.remove(old);
        next = rig.images.register(solid(0, 0, 255), Size(4, 4));
        assert(next.index == old.index && next.generation != old.generation);
    });
    assert(pixelAt(runs.recorded[1], 18, 18) == pixelAt(runs.recorded[1], 2, 2),
        "the old handle drew");
    assert(pixelAt(runs.recorded[1], 48, 18) != pixelAt(runs.recorded[1], 2, 2),
        "the new handle drew nothing");
}

@("ui_vulkan.recorder.changesWithinAFrameReplayInOrder")
@serial @system unittest
{
    if (!readbackEnabled)
        return skipTest(readbackSkipReason);

    // One frame draws a handle red, replaces it with blue and draws it,
    // removes it and draws it, and registers another into the same slot;
    // the next frame draws both handles again.
    ImageHandle handle, next;
    const runs = recordAndReplay("in-frame", 2, (Rig* rig) {
        handle = rig.images.register(solid(255, 0, 0), Size(4, 4));
    }, (Rig* rig, ref Canvas c, size_t f) {
        if (f == 0)
        {
            c.imageSourcePx(handle, 10, 10, 16, 16, 0, 0, 4, 4);
            rig.images.replace(handle, ImageData(rgba: solid(0, 0, 255), size: Size(4, 4)));
            c.imageSourcePx(handle, 40, 10, 16, 16, 0, 0, 4, 4);
            rig.images.remove(handle);
            c.imageSourcePx(handle, 70, 10, 16, 16, 0, 0, 4, 4);
            next = rig.images.register(solid(0, 255, 0), Size(4, 4));
            c.imageSourcePx(next, 10, 40, 16, 16, 0, 0, 4, 4);
        }
        else
        {
            c.imageSourcePx(handle, 40, 40, 16, 16, 0, 0, 4, 4);
            c.imageSourcePx(next, 70, 40, 16, 16, 0, 0, 4, 4);
        }
    });
    const ground = pixelAt(runs.recorded[0], 2, 2);
    // A replacement takes over its handle's texture slot, so both draws
    // before the removal show the last revision.
    const a = pixelAt(runs.recorded[0], 18, 18), b = pixelAt(runs.recorded[0], 48, 18);
    assert(a != ground && a == b, format("%s and %s on %s", a, b, ground));
    assert(pixelAt(runs.recorded[0], 78, 18) == ground, "the removed image was drawn");
    assert(pixelAt(runs.recorded[0], 18, 48) != ground, "the slot's new image drew nothing");
    assert(pixelAt(runs.recorded[1], 48, 48) == ground, "the removed image was drawn");
    assert(pixelAt(runs.recorded[1], 78, 48) != ground, "the slot's new image drew nothing");
}

@("ui_vulkan.recorder.anEvictedImageFreesItsSlotOnReplayToo")
@serial @system unittest
{
    if (!readbackEnabled)
        return skipTest(readbackSkipReason);

    // Removed between frames, an image's texture is evicted as frame 1
    // begins, and the image frame 1 uploads takes its slot: on replay too,
    // which the lowered frames' image numbers show.
    ImageHandle a, b, c;
    const runs = recordAndReplay("evict", 2, (Rig* rig) {
        a = rig.images.register(solid(255, 0, 0), Size(4, 4));
        b = rig.images.register(solid(0, 255, 0), Size(4, 4));
    }, (Rig* rig, ref Canvas canvas, size_t f) {
        canvas.imageSourcePx(f == 0 ? a : c, 10, 10, 16, 16, 0, 0, 4, 4);
        canvas.imageSourcePx(b, 40, 10, 16, 16, 0, 0, 4, 4);
    }, (Rig* rig, size_t f) {
        if (f != 0)
            return;
        rig.images.remove(a);
        c = rig.images.register(solid(0, 0, 255), Size(4, 4));
    });
    assert(runs.replayedImages == [runs.recordedImages] && runs.recordedImages == 2,
        format("%s live on replay, %s recorded", runs.replayedImages, runs.recordedImages));
}

@("ui_vulkan.recorder.warmUpFramesLeaveTheirTexturesBehind")
@serial @system unittest
{
    if (!readbackEnabled)
        return skipTest(readbackSkipReason);

    // A 64-byte upload budget holds one 4 × 4 image a frame. Frame 0, a
    // warm-up, uploads A; frame 1 draws A from its texture and uploads B.
    // A replay that left the warm-up's drawing out would upload A in frame 1
    // and defer B.
    ImageHandle a, b;
    RigOptions options;
    options.config.uploadBudget = 64;
    const runs = recordAndReplay("warm-up", 2, (Rig* rig) {
        a = rig.images.register(solid(255, 0, 0), Size(4, 4));
        b = rig.images.register(solid(0, 0, 255), Size(4, 4));
    }, (Rig* rig, ref Canvas c, size_t f) {
        c.imageSourcePx(a, 10, 10, 16, 16, 0, 0, 4, 4);
        if (f == 1)
            c.imageSourcePx(b, 40, 10, 16, 16, 0, 0, 4, 4);
    }, null, options, 1);
    const ground = pixelAt(runs.recorded[1], 2, 2);
    assert(pixelAt(runs.recorded[1], 18, 18) != ground && pixelAt(runs.recorded[1], 48, 18) != ground,
        "frame 1 did not draw both images");
    assert(runs.reports[1][Degradation.imageDeferred] == 0);
}

@("ui_vulkan.recorder.aCanvasReplaysWithItsOwnFrameSlots")
@serial @system unittest
{
    if (!readbackEnabled)
        return skipTest(readbackSkipReason);

    // The replay's canvas takes the recorded number of frame slots, and its
    // host the slots that canvas has: one, and three.
    foreach (slots; [1u, 3u])
    {
        RigOptions options;
        options.config.frameSlots = slots;
        recordAndReplay(format("slots-%s", slots), 4, (Rig* rig) {}, (Rig* rig, ref Canvas c, size_t f) {
            c.fillPx(2 + cast(int) f, 3, 40, 10, v4(0.8f, 0.2f, 0.1f, 1));
        }, null, options);
    }
}

// What `recordAndReplay` saw: each frame as recorded, the calls replayed and
// the recording's bytes.
private struct Runs
{
    ubyte[][] recorded;
    FrameReport[] reports;
    size_t calls;
    const(ubyte)[] recording;
    size_t recordedImages;    // live in the recording rig's registry at the end
    size_t[] replayedImages;  // live in each replay registry at the end
}

// The images a canvas uploads and the image each draw run binds, frame by
// frame: what a painter on another API is handed, compared on replay.
private final class ImageLowering : FrameTap
{
    string[] events;

    override void upload(TapTexture which, uint index, uint textureWidth, uint textureHeight,
        uint x, uint y, uint width, uint height, uint texelBytes, Texels texels,
        scope const(ubyte)[] data) @system
    {
        if (which == TapTexture.image)
            events ~= format("upload %s: %sx%s, first texel %s", index, width, height,
                data[0 .. 4]);
    }

    override void frame(in LoweredFrame f) @system
    {
        string runs;
        foreach (ref run; f.runs)
            runs ~= format(" %s", run.images.image);
        events ~= "frame:" ~ runs;
    }
}

// How many records of `kind` come before frame `frame`'s `beginFrame`.
private size_t kindsBefore(const(ubyte)[] recording, size_t frame, RecordKind kind) @system
{
    auto reader = RecordingReader(recording);
    size_t frames, count;
    const(ubyte)[] payload;
    while (!reader.empty)
    {
        const k = reader.next(payload);
        if (k == RecordKind.beginFrame && ++frames == frame)
            return count;
        count += k == kind;
    }
    return count;
}

/*
Records `frames` frames on a canvas of its own — `setup` once, then `paint`
in each frame and `between` after it — replays the recording on another
canvas, and asserts that each frame draws the same bytes.
*/
private Runs recordAndReplay(string name, size_t frames, scope void delegate(Rig*) setup,
    scope void delegate(Rig*, ref Canvas, size_t) paint,
    scope void delegate(Rig*, size_t) between = null, RigOptions options = RigOptions.init,
    uint warmup = 0) @system
{
    const dir = buildPath(tempDir, format("ui-vulkan-recorder-%s-%s", name, thisProcessID));
    mkdirRecurse(dir);
    scope (exit) rmdirRecurse(dir);

    const metrics = FrameMetrics(cellW: 10, cellH: 20, originX: 3, originY: 2);
    auto recordedLowering = new ImageLowering, replayedLowering = new ImageLowering;
    Runs runs;
    {
        auto rig = new Rig;
        {
            // Only this canvas records, every frame from the first: the
            // variables are as they were after.
            string[recordVariables.length] previous;
            foreach (i, n; recordVariables)
                previous[i] = variable(n);
            scope (exit)
                foreach (i, n; recordVariables)
                    setVariable(n, previous[i]);
            setVariable(recordVariables[0], dir);
            setVariable(recordVariables[1], null);
            setVariable(recordVariables[2], warmup ? format("%s", warmup) : null);
            rig.open("ui-vulkan-recorder-" ~ name, 120, 80, options);
        }
        scope (success) rig.close();
        rig.canvas.frameTap(recordedLowering);
        setup(rig);
        foreach (f; 0 .. frames)
        {
            FrameReport report;
            runs.recorded ~= rig.draw((ref Canvas c) { paint(rig, c, f); }, metrics,
                RgbColor(10, 10, 30), report);
            runs.reports ~= report;
            if (between !is null)
                between(rig, f);
        }
        runs.recordedImages = rig.images.length;
    }

    string file;
    foreach (e; dirEntries(dir, "*.spkrec", SpanMode.shallow))
        file = e.name;
    assert(file.length, "no recording was written");

    // Replayed on a canvas of its own, created as the recorded one was: the
    // same pixels and degradations, frame for frame.
    runs.recording = cast(const(ubyte)[]) read(file);
    auto replay = CanvasReplay(runs.recording);
    assert(replay.config == options.config, format("%s: the configuration was not recorded", name));
    assert(replay.reader.warmupFrames == warmup);
    auto rig = new Rig;
    auto replayOptions = options;
    replayOptions.config = replay.config;
    rig.open("ui-vulkan-recorder-" ~ name ~ "-replay", 120, 80, replayOptions);
    scope (success) rig.close();
    rig.canvas.frameTap(replayedLowering);
    size_t replayed;
    FrameRecord frame;
    while (replay.nextFrame(rig.canvas, frame))
    {
        assert(frame.frame == replayed && frame.extent.width == 120);
        assert(replay.warmup(frame) == (replayed < warmup));
        FrameReport report;
        const got = rig.draw((ref Canvas c) { replay.frameCalls(c); }, frame.metrics, frame.ground,
            report);
        assert(got == runs.recorded[replayed], format("%s: frame %s differs", name, replayed));
        assert(report == runs.reports[replayed],
            format("%s: frame %s reported %s, recorded %s", name, replayed, report, runs.reports[replayed]));
        ++replayed;
    }
    foreach (registry; replay.registries)
        runs.replayedImages ~= registry is null ? 0 : registry.length;
    assert(replayed == frames, format("%s: %s frames replayed of %s", name, replayed, frames));
    assert(replayedLowering.events == recordedLowering.events,
        format("%s: lowered as\n%-(  %s\n%)\nreplayed as\n%-(  %s\n%)", name,
            recordedLowering.events, replayedLowering.events));
    runs.calls = replay.calls;
    return runs;
}

// The environment the recorder reads: its directory, frame limit and skip.
private static immutable string[3] recordVariables = ["SPARKLES_UI_VULKAN_RECORD",
    "SPARKLES_UI_VULKAN_RECORD_FRAMES", "SPARKLES_UI_VULKAN_RECORD_SKIP"];

// A 4 × 4 image of one opaque colour.
private ubyte[] solid(ubyte r, ubyte g, ubyte b) @safe pure nothrow
{
    auto pixels = new ubyte[4 * 4 * 4];
    foreach (i; 0 .. 16)
        pixels[4 * i .. 4 * i + 4] = [r, g, b, 255];
    return pixels;
}

// The 4 bytes of pixel (`x`, `y`) in a 120-pixel-wide readback.
private const(ubyte)[] pixelAt(return scope const(ubyte)[] frame, size_t x, size_t y)
    @safe pure nothrow @nogc
    => frame[4 * (y * 120 + x) .. 4 * (y * 120 + x) + 4];

// Variable `name` in the C runtime's environment, the one `getenv` reads,
// copied; null when it is not set.
private string variable(string name) @system nothrow
{
    import core.stdc.stdlib : getenv;
    import std.string : fromStringz;

    auto value = getenv(name.toStringz);
    return value is null ? null : value.fromStringz.idup;
}

// Sets variable `name` there to `value`; null removes it.
private void setVariable(string name, string value) @system nothrow
{
    const n = name.toStringz;
    version (Windows)
    {
        extern (C) static int _putenv_s(const(char)*, const(char)*) nothrow @nogc;

        // An empty value removes a variable on Windows.
        assert(_putenv_s(n, value is null ? "" : value.toStringz) == 0);
    }
    else
    {
        import core.sys.posix.stdlib : setenv, unsetenv;

        assert((value !is null ? setenv(n, value.toStringz, 1) : unsetenv(n)) == 0);
    }
}

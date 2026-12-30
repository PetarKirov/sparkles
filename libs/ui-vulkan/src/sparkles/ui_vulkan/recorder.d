/**
An opt-in recorder of everything a $(D VulkanCanvas) is asked to do, so a
frame can be drawn again without the application that drew it (RHI P2).

It is off unless the environment names a directory:

---
SPARKLES_UI_VULKAN_RECORD=/some/dir   # one file per canvas created
SPARKLES_UI_VULKAN_RECORD_FRAMES=8    # optional: stop after 8 frames
SPARKLES_UI_VULKAN_RECORD_SKIP=120    # optional: frames before 120 are a warm-up
---

The frames before the skip are recorded in full, since they leave state
behind that later frames depend on (cached image textures and the upload
budget they spare, the glyph atlas, shaping caches), and are only marked as
a warm-up ($(LREF RecordingReader.warmupFrames)): a replay draws them like
any other, and a tool that wants only the frames asked for leaves their
output out.

Each canvas then writes `canvas-<pid>-<generation>.spkrec` there. Off, the
canvas pays one null test per call and draws exactly what it drew before.

$(H3 What is recorded)

Every public call that draws or changes what later calls draw: the drawing
methods the canvas forwards to its painter (`fillPx`, `textRun`, `image`,
`pushClip`, …, $(LREF forwardedCalls)), the text methods it implements
itself (`interfaceTextPx`, `flowTextPx`, `naturalTextPx`, …), the bindings
(`cellFont`, `interfaceFont`, `flowFace`, `specimenFont`, …) and every frame's
`beginFrame` (its target's format, extent, turn and transparency, the cell
metrics, the ground) and `endFrame`. Font files and other large byte arrays
are stored once, as blobs, and named by a storage id: two calls handing the
same storage with the same contents get the same id, so the canvas sees the
same identity on replay. Contents are hashed in full (BLAKE3) every time, so
storage reused with other bytes, even one changed byte of a large array, is a
new storage with its own blob rather than the old bytes replayed.
An image is recorded as the canvas looks it up: its registry (numbered in
the order the canvas first saw each), its handle (slot and generation), and
either what the handle resolves to — the generation of its contents, which
`ImageRegistry.replace` bumps under the same handle, its extent and its
pixels, which may be empty — or that it resolves to nothing (`imageGone`:
removed, or its slot reused under a newer generation). It is written each
time that changes: when a call resolves the handle, and, for every image
the canvas holds a texture for, before each frame's `beginFrame` record, so
a replay's registries are as the canvas found them when it evicted stale
textures. The setters that take what cannot be recorded (an
image or effect registry) or change every frame (`effectClock`) are not
hooked: their state is compared before each recorded call and written when
it changed ($(LREF Ambient)).

The canvas's configuration ($(LREF RecordKind.config)) is recorded first,
so a replay can create its canvas alike: its upload budget decides which
images a frame defers. `inspectTextPx` is recorded although it draws
nothing, since it may load fallback faces and shape, as drawing does.

Not recorded: effect programs (a replay binds no effect registry, so a
bracket draws unaffected and counts), and the queries that change nothing
(`measure`, `interfaceStep`, `isFlowStep`). Nor the device: a replay on
another device has its own limits (`maxImageExtent`, the rendering path).

$(H3 The file format, version 4)

Little-endian throughout. A 16-byte header — `SPKCANVS`, a `uint` version
($(LREF recordingVersion)), a `uint` count of warm-up frames — and then records, each a
`ubyte` kind ($(LREF RecordKind)), a `uint` payload length and the payload.
A call's payload is a `ushort` index into $(LREF recordedCalls) and then
its parameters, encoded by $(LREF encodeValue): scalars as their bytes,
arrays as a `uint` length and their elements, structs field by field, a byte
array of $(LREF blobThreshold) bytes or more as a tag byte 1 and a storage id
(shorter ones: tag 0, inline). A call is written when it returns, so the
images it resolved and the blobs it named come before it; a call made
inside another recorded call (`flowTextAtBaselinePx` calling `flowTextPx`)
is not written, since replaying the outer one makes it again. A blob may
also be left out and named (`externalBlob`): a tool rewrites a recording so
fonts from a pinned directory are found there rather than carried.

Version 3 had no configuration record, its header's last `uint` was 0,
and it left the drawing calls of skipped frames out. Version 2 had no
`imageGone` record, and wrote an image only when it
resolved to drawable pixels. Version 1 had one image registry: its ambient
record held a `bool` for whether one was bound, and its image records no
registry number or contents generation. $(LREF RecordingReader) reads all
four, a version 1 recording as registry 1 throughout, and one without a
configuration record as made with `CanvasConfig.init`.

$(H3 Lowering)

$(LREF FrameTap) is a second, separate opt-in: a replay tool hands the canvas
one (`VulkanCanvas.frameTap`) to be told what each frame lowered to — its
quad records, draw runs and the texels it uploaded — which is what a GPU
painter on another API draws (RHI P2).
*/
module sparkles.ui_vulkan.recorder;

import std.meta : AliasSeq;
import std.traits : isDynamicArray, isFunctionPointer, isPointer, isStaticArray, Parameters,
    ParameterDefaults, Unqual;

import sparkles.base.buffer : BufferStorage = Storage, HeapBuffer;
import sparkles.base.hash.blake3 : blake3;
import sparkles.base.term_color : RgbColor;
import sparkles.ui.image : ImageData;
import sparkles.ui_vulkan.canvas : CanvasConfig;
import sparkles.ui_vulkan.painter : BoundImages, DrawRun, EffectBracket, FrameMetrics, FrameReport;
import sparkles.ui_vulkan.shading : CanvasView, Instance;
import sparkles.ui_vulkan.upload : Texels;
import sparkles.vulkan : VkExtent2D, VkFormat, VkImageLayout, VkImageUsageFlags;

/// The format version this module writes and reads.
enum uint recordingVersion = 4;

/// The file's first eight bytes.
enum string recordingMagic = "SPKCANVS";

/// Byte arrays this long or longer are stored once, as blobs.
enum size_t blobThreshold = 256;

/// What a record holds.
enum RecordKind : ubyte
{
    call = 1,       /// `ushort` call index, then its parameters
    blob = 2,       /// `uint` blob id, `ulong` length, the bytes
    storage = 3,    /// `uint` storage id, `uint` blob id
    image = 4,      /// `ImageRecord`: a registry entry as the canvas looked it up
    ambient = 5,    /// `Ambient`: the pure setters' state, from here on
    beginFrame = 6, /// `FrameRecord`
    endFrame = 7,   /// nothing
    /// `uint` blob id, `ulong` length, `ulong` FNV-1a hash, the file's name:
    /// a blob left out of the file, found by name in the reader's search
    /// path (a recording made with `--font-dir` names the pinned fonts)
    externalBlob = 8,
    /// `ImageGone`: a handle that resolves to nothing from here on
    imageGone = 9,
    /// `CanvasConfig`: the configuration the canvas was created with, first
    config = 10,
}

/// The drawing methods the canvas forwards to its painter, by name: their
/// parameters are the painter's.
static immutable string[] forwardedCalls = ["fillRect", "textRun", "textRunIn", "glyph", "line",
    "rule", "scrollbar", "fillSpan", "image", "pushClip", "popClip", "pushShift", "popShift",
    "pushEffect", "popEffect", "fillPx", "outlinePx", "roundedPx", "shadowPx", "eraseOutsidePx",
    "clipPx", "unclipPx", "resetClips", "pushOffsetPx", "popOffsetPx", "imageQuadPx",
    "imageSourcePx", "imageMappedPx", "clusterPx", "labelPx", "naturalTextPx", "naturalTextWidthPx"];

/// The methods the canvas implements and records itself: `name` and which of
/// its overloads (in declaration order).
struct OwnCall
{
    string name;    ///
    ubyte overload; ///
}

/// ditto
static immutable OwnCall[] ownCalls = [
    OwnCall("cellFont", 0), OwnCall("cellFont", 1), OwnCall("interfaceFont"),
    OwnCall("interfaceSizeStep"), OwnCall("interfaceSizeMetrics"), OwnCall("interfaceTextPx"),
    OwnCall("interfaceMaps"), OwnCall("interfaceWidthPx"), OwnCall("flowFace"),
    OwnCall("flowSizeStep"), OwnCall("flowSizeMetrics"), OwnCall("flowWidthPx"),
    OwnCall("flowTextPx"), OwnCall("flowTextAtBaselinePx"), OwnCall("flowMaps"),
    OwnCall("specimenFont"), OwnCall("beginSpecimen"), OwnCall("endSpecimen"),
    OwnCall("beginGlyphPreparation"), OwnCall("finishGlyphPreparation"),
    OwnCall("textRendering", 0), OwnCall("releaseCaches"), OwnCall("releaseTargets"),
    OwnCall("loupe"), OwnCall("interfaceFaces"), OwnCall("specimenTextRendering"),
    OwnCall("inspectTextPx"), OwnCall("flowGlyphsPx"), OwnCall("glyphRun"),
];

/// Every recorded call: the forwarded ones first, then the canvas's own.
enum size_t recordedCalls = forwardedCalls.length + ownCalls.length;

/// The index a forwarded call `name` is recorded under.
template forwardedOp(string name)
{
    enum ushort forwardedOp = () {
        foreach (i, n; forwardedCalls)
            if (n == name)
                return cast(ushort) i;
        assert(0, "not a forwarded call: " ~ name);
    }();
}

/// The index the canvas's own call `name` (overload `overload`) is recorded under.
template ownOp(string name, ubyte overload = 0)
{
    enum ushort ownOp = () {
        foreach (i, c; ownCalls)
            if (c.name == name && c.overload == overload)
                return cast(ushort)(forwardedCalls.length + i);
        assert(0, "not a recorded call: " ~ name);
    }();
}

/// Whether call `op` only draws.
bool isDrawing(size_t op) @safe pure nothrow @nogc
{
    if (op < forwardedCalls.length)
        return forwardedCalls[op] != "naturalTextWidthPx";
    const name = callName(op);
    return name == "interfaceTextPx" || name == "flowTextPx" || name == "flowTextAtBaselinePx"
        || name == "flowGlyphsPx" || name == "glyphRun";
}

/// The name a call index stands for.
string callName(size_t op) @safe pure nothrow @nogc
    => op < forwardedCalls.length ? forwardedCalls[op]
        : op < recordedCalls ? ownCalls[op - forwardedCalls.length].name : "?";

/// The state of the setters that take what cannot be recorded (a registry)
/// or are called every frame, as the canvas hands it to the recorder.
struct Ambient
{
    float effectTime = 0;  /// `effectClock`
    bool effectsBound;     /// `effects` named a registry
    const(void)* images;   /// the image registry `images` bound, or null
}

/// $(LREF Ambient) as recorded, whenever it changes: the image registry by
/// number.
struct AmbientRecord
{
    float effectTime = 0; /// `effectClock`
    bool effectsBound;    /// `effects` named a registry
    uint images;          /// the image registry's number from 1, or 0 for none
}

/// A registry entry as the canvas resolved it.
struct ImageRecord
{
    uint registry;   /// the registry's number, as in $(LREF AmbientRecord.images)
    uint index;      /// the handle's
    uint generation; /// ditto
    uint revision;   /// the contents' generation (`ImageData.generation`)
    int width;       ///
    int height;      ///
    uint storage;    /// the pixels' storage id (8-bit RGBA, straight)
}

/// A handle the canvas looked up and found nothing at: removed, or its slot
/// reused under a newer generation.
struct ImageGone
{
    uint registry;   /// the registry's number, as in $(LREF AmbientRecord.images)
    uint index;      /// the handle's
    uint generation; /// ditto
}

// Version 1's records, read and converted.
private struct AmbientRecordV1
{
    float effectTime = 0;
    bool effectsBound;
    bool imagesBound;
}

private struct ImageRecordV1
{
    uint index, generation;
    int width, height;
    uint storage;
}

/// A frame's `beginFrame`, without the device handles.
struct FrameRecord
{
    uint frame;                  /// numbered from 0 in the recording
    VkFormat format;             ///
    VkExtent2D extent;           ///
    VkImageUsageFlags usage;     ///
    VkImageLayout initialLayout; ///
    VkImageLayout finalLayout;   ///
    uint turn;                   ///
    bool transparent;            ///
    VkExtent2D drawn;            ///
    uint slot;                   ///
    FrameMetrics metrics;        ///
    RgbColor ground;             ///
}

// -----------------------------------------------------------------------
// Bytes
// -----------------------------------------------------------------------

// The recorder's byte buffers: one owner, on the heap.
private alias RecordBytes = HeapBuffer!(ubyte, BufferStorage.unique);

// Appends `v`'s bytes to `sink`, an output range of bytes.
private void putRaw(Sink, T)(ref Sink sink, in T v)
{
    const ubyte[T.sizeof] raw = () @trusted { return *cast(const(ubyte[T.sizeof])*) &v; }();
    sink.put(raw[]);
}

/// 64-bit FNV-1a of `bytes`.
ulong fnv1a(scope const(ubyte)[] bytes, ulong h = 0xcbf29ce484222325) @safe pure nothrow @nogc
{
    foreach (b; bytes)
        h = (h ^ b) * 0x100000001b3;
    return h;
}

/// Writes `v` into `sink` (an output range of `const(ubyte)[]`) as the format
/// says, large byte arrays through `blobs` (any type with
/// `uint storageOf(const(ubyte)[])`).
void encodeValue(Sink, T, Blobs)(ref Sink sink, ref Blobs blobs, ref const T v)
{
    alias U = Unqual!T;
    static if (is(U == enum) || __traits(isScalar, U))
    {
        static assert(!isPointer!U, "a pointer cannot be recorded: " ~ T.stringof);
        sink.putRaw(cast(const U) v);
    }
    else static if (isStaticArray!U)
    {
        foreach (ref e; v)
            encodeValue(sink, blobs, e);
    }
    else static if (isDynamicArray!U)
    {
        alias E = Unqual!(typeof(v[0]));
        static if (is(E == ubyte))
        {
            if (v.length >= blobThreshold)
            {
                sink.putRaw(ubyte(1));
                sink.putRaw(blobs.storageOf(v));
                return;
            }
            sink.putRaw(ubyte(0));
        }
        sink.putRaw(cast(uint) v.length);
        static if (is(E == enum) || __traits(isScalar, E))
        {
            static assert(!isPointer!E, "a pointer cannot be recorded: " ~ T.stringof);
            sink.put(cast(const(ubyte)[]) v);
        }
        else
            foreach (ref e; v)
                encodeValue(sink, blobs, e);
    }
    else static if (is(U == struct))
    {
        foreach (ref f; v.tupleof)
            encodeValue(sink, blobs, f);
    }
    else
        static assert(0, "cannot record a " ~ T.stringof);
}

// -----------------------------------------------------------------------
// The recorder
// -----------------------------------------------------------------------

/**
Records one canvas's calls into a file. The canvas owns it from `create`
(when the environment asks) to `destroy`.

Everything a call does is `pure nothrow @nogc`: records collect in memory
and reach the file at `endFrame` ($(LREF flush)), which is neither.
*/
struct CanvasRecorder
{
    import core.stdc.stdio : FILE;

    // A storage handed to the recorder: where it was, how long, and what it
    // held (its BLAKE3 digest). The address is an identity, never read through.
    private static struct StorageEntry
    {
        size_t address;
        size_t length;
        ubyte[32] digest;
        uint id;
    }

    private static struct Blob
    {
        ubyte[32] digest;
        size_t length;
        uint id;
    }

    // A handle's state as last recorded: resolving to contents at
    // `revision`, or (`present` false) to nothing.
    private static struct SeenImage
    {
        const(void)* registry;
        uint index, generation, revision;
        bool present;
    }

    private FILE* file_;
    private RecordBytes records_; // whole records, waiting for the file
    private RecordBytes scratch_; // the call being encoded
    private HeapBuffer!(StorageEntry, BufferStorage.unique) storages_;
    private HeapBuffer!(Blob, BufferStorage.unique) blobs_;
    private HeapBuffer!(SeenImage, BufferStorage.unique) images_;
    // The image registries seen, each numbered by its place here from 1.
    private HeapBuffer!(const(void)*, BufferStorage.unique) registries_;
    private uint depth_;
    private uint frames_, frameLimit_;
    private bool stopped_;
    private Ambient ambient_;
    private bool ambientWritten_;

    @disable this(this);

    // `open` takes zeroed memory for one.
    static assert(__traits(isZeroInit, CanvasRecorder));

    /**
    A recorder writing to `dir/canvas-<pid>-<generation>.spkrec`, or null
    where the file cannot be made, for a canvas created with `config`.
    `frameLimit` frames are recorded (0: all), the first `warmup` of them
    marked a warm-up.
    */
    static CanvasRecorder* open(scope const(char)* dir, ulong generation, uint frameLimit,
        uint warmup = 0, in CanvasConfig config = CanvasConfig.init) @system nothrow @nogc
    {
        import core.stdc.stdio : fclose, fopen, fwrite, snprintf;
        import core.stdc.stdlib : calloc;
        import std.process : thisProcessID;

        char[4096] path;
        const n = snprintf(path.ptr, path.length, "%s/canvas-%d-%llu.spkrec", dir, thisProcessID,
            cast(ulong) generation);
        if (n <= 0 || n >= path.length)
            return null;
        auto f = fopen(path.ptr, "wb");
        if (f is null)
            return null;
        auto r = cast(CanvasRecorder*) calloc(1, CanvasRecorder.sizeof);
        if (r is null)
        {
            fclose(f);
            return null;
        }
        r.file_ = f;
        r.frameLimit_ = frameLimit;
        ubyte[16] header;
        header[0 .. 8] = cast(const(ubyte)[]) recordingMagic;
        const uint ver = recordingVersion;
        header[8 .. 12] = (cast(const(ubyte)*) &ver)[0 .. 4];
        header[12 .. 16] = (cast(const(ubyte)*) &warmup)[0 .. 4];
        fwrite(header.ptr, 1, header.length, f);
        Unrecorded none;
        encodeValue(r.scratch_, none, config);
        r.record(RecordKind.config, r.scratch_[]);
        return r;
    }

    /// The environment's recorder for a new canvas created with `config`, or
    /// null when it asks for none.
    static CanvasRecorder* fromEnvironment(ulong generation, in CanvasConfig config = CanvasConfig.init)
        @system nothrow @nogc
    {
        import core.stdc.stdlib : atoi, getenv;

        auto dir = getenv("SPARKLES_UI_VULKAN_RECORD");
        if (dir is null || *dir == 0)
            return null;
        auto limit = getenv("SPARKLES_UI_VULKAN_RECORD_FRAMES");
        auto skip = getenv("SPARKLES_UI_VULKAN_RECORD_SKIP");
        return open(dir, generation, limit is null ? 0 : cast(uint) atoi(limit),
            skip is null ? 0 : cast(uint) atoi(skip), config);
    }

    /// Writes what is pending and closes the file; `r` is freed.
    static void close(CanvasRecorder* r) @system nothrow @nogc
    {
        import core.stdc.stdio : fclose;
        import core.stdc.stdlib : free;

        if (r is null)
            return;
        r.flush();
        if (r.file_ !is null)
            fclose(r.file_);
        destroy(*r);
        free(r);
    }

    /// Whether calls are being recorded (not past the frame limit).
    bool active() const pure nothrow @nogc @safe => !stopped_;

    /// A hooked call begins; `ambient` is the setters' state now.
    void enter(in Ambient ambient) pure nothrow @nogc @system
    {
        if (depth_++ == 0 && !stopped_ && (!ambientWritten_ || ambient != ambient_))
        {
            ambient_ = ambient;
            ambientWritten_ = true;
            const rec = AmbientRecord(ambient.effectTime, ambient.effectsBound,
                registryNumber(ambient.images));
            scratch_.clear(releaseStorage: false);
            Unrecorded none;
            encodeValue(scratch_, none, rec);
            record(RecordKind.ambient, scratch_[]);
        }
    }

    /// A hooked call returns: recorded as call `op` with `args` when it is
    /// the outermost.
    void leave(ushort op, Args...)(ref Args args) pure nothrow @nogc @system
    {
        if (--depth_ != 0 || stopped_)
            return;
        scratch_.clear(releaseStorage: false);
        scratch_.putRaw(op);
        foreach (ref a; args)
            encodeValue(scratch_, this, a);
        record(RecordKind.call, scratch_[]);
    }

    /// A frame begins on a target described by `f` (its `frame` filled in here).
    void beginFrame(FrameRecord f, in Ambient ambient) pure nothrow @nogc @system
    {
        if (stopped_)
            return;
        enter(ambient);
        --depth_;
        f.frame = frames_;
        scratch_.clear(releaseStorage: false);
        Unrecorded none;
        encodeValue(scratch_, none, f);
        record(RecordKind.beginFrame, scratch_[]);
    }

    /// The frame ends: everything so far goes to the file.
    void endFrame() @system nothrow @nogc
    {
        if (stopped_)
            return;
        record(RecordKind.endFrame, null);
        flush();
        if (frameLimit_ && ++frames_ >= frameLimit_)
            stopped_ = true;
        else if (!frameLimit_)
            ++frames_;
    }

    /**
    The canvas looked up image `index` at `generation` in `registry` and
    found `data` (null: nothing). Recorded when that differs from what was
    last recorded for the handle: an `image` record for contents at a new
    revision, pixels and all, or an `imageGone` record for a handle that
    resolved to contents and now resolves to none.
    */
    void image(const(void)* registry, uint index, uint generation, scope const(ImageData)* data)
        pure nothrow @nogc @system
    {
        if (stopped_ || registry is null)
            return;
        SeenImage* seen;
        foreach (ref s; images_[])
            if (s.registry is registry && s.index == index && s.generation == generation)
                seen = &s;
        scratch_.clear(releaseStorage: false);
        Unrecorded none;
        if (data is null)
        {
            // Never recorded: a replay's registry resolves it to nothing too.
            if (seen is null || !seen.present)
                return;
            seen.present = false;
            const gone = ImageGone(registryNumber(registry), index, generation);
            encodeValue(scratch_, none, gone);
            record(RecordKind.imageGone, scratch_[]);
            return;
        }
        if (seen !is null && seen.present && seen.revision == data.generation)
            return;
        if (seen is null)
        {
            images_.put(SeenImage(registry, index, generation));
            seen = &images_[images_.length - 1];
        }
        seen.present = true;
        seen.revision = data.generation;
        const rec = ImageRecord(registryNumber(registry), index, generation, data.generation,
            data.size.width, data.size.height, storageOf(data.rgba));
        encodeValue(scratch_, none, rec);
        record(RecordKind.image, scratch_[]);
    }

    /**
    The storage id of `bytes`, writing its blob and storage records first
    when it is new: the same id for the same storage (address and length)
    holding the same contents. The contents are hashed in full each time, so
    storage that now holds other bytes, however few changed, is a new storage
    and its bytes a new blob.
    */
    uint storageOf(scope const(ubyte)[] bytes) pure nothrow @nogc @safe
    {
        const address = () @trusted { return cast(size_t) bytes.ptr; }();
        const digest = blake3(bytes);
        foreach (ref s; storages_[])
            if (s.address == address && s.length == bytes.length && s.digest == digest)
                return s.id;
        uint blob = uint.max;
        foreach (ref b; blobs_[])
            if (b.digest == digest && b.length == bytes.length)
                blob = b.id;
        if (blob == uint.max)
        {
            blob = cast(uint) blobs_.length;
            blobs_.put(Blob(digest, bytes.length, blob));
            records_.putRaw(RecordKind.blob);
            records_.putRaw(cast(uint)(4 + 8 + bytes.length));
            records_.putRaw(blob);
            records_.putRaw(ulong(bytes.length));
            records_.put(bytes);
        }
        const id = cast(uint) storages_.length;
        storages_.put(StorageEntry(address, bytes.length, digest, id));
        records_.putRaw(RecordKind.storage);
        records_.putRaw(uint(8));
        records_.putRaw(id);
        records_.putRaw(blob);
        return id;
    }

    // `registry`'s number from 1, numbering it when it is new; 0 for null.
    private uint registryNumber(const(void)* registry) pure nothrow @nogc @safe
    {
        if (registry is null)
            return 0;
        foreach (i, r; registries_[])
            if (r is registry)
                return cast(uint)(i + 1);
        registries_.put(registry);
        return cast(uint) registries_.length;
    }

    /// Writes the pending records to the file.
    void flush() @system nothrow @nogc
    {
        import core.stdc.stdio : fflush, fwrite;

        if (file_ is null || !records_.length)
            return;
        fwrite(records_[].ptr, 1, records_.length, file_);
        fflush(file_);
        records_.clear(releaseStorage: false);
    }

    private void record(RecordKind kind, scope const(ubyte)[] payload) pure nothrow @nogc @safe
    {
        records_.putRaw(kind);
        records_.putRaw(cast(uint) payload.length);
        records_.put(payload);
    }
}

// For records that hold no byte arrays.
private struct Unrecorded
{
    uint storageOf(scope const(ubyte)[]) pure nothrow @nogc @safe
    {
        assert(0, "this record holds no byte arrays");
    }
}

/**
The canvas's own call `name` (overload `overload`), recorded around its
body: put `mixin(recordOwn!("name"))` first in a method that has a
`recorder_` and an `ambient()`.
*/
template recordOwn(string name, ubyte overload = 0)
{
    enum recordOwn = "if (recorder_ !is null) recorder_.enter(ambient());"
        ~ "scope (exit) if (recorder_ !is null) recorder_.leave!(sparkles.ui_vulkan.recorder.ownOp!(\""
        ~ name ~ "\", " ~ overload.stringof ~ "))(__traits(parameters));";
}

/**
ditto, for a `@safe` setter with no nested calls: recorded on entry, its
parameters named, since a lambda cannot see `__traits(parameters)`.
*/
template recordSetter(string name, params...)
{
    enum recordSetter = () {
        string list;
        foreach (i, p; params)
            list ~= (i ? ", " : "") ~ p;
        return "if (recorder_ !is null) () @trusted { recorder_.enter(ambient());"
            ~ "recorder_.leave!(sparkles.ui_vulkan.recorder.ownOp!\"" ~ name ~ "\")(" ~ list ~ "); }();";
    }();
}

/// `args` as the full parameter list of `fn`, its defaults filling the rest.
auto fullParameters(alias fn, Args...)(auto ref Args args)
{
    import std.typecons : Tuple;

    alias P = Parameters!fn;
    alias D = ParameterDefaults!fn;
    Tuple!(staticMapUnqual!P) t;
    static foreach (i; 0 .. P.length)
    {
        static if (i < Args.length)
            t[i] = args[i];
        else
            t[i] = D[i];
    }
    return t;
}

private template staticMapUnqual(T...)
{
    alias staticMapUnqual = AliasSeq!();
    static foreach (U; T)
        staticMapUnqual = AliasSeq!(staticMapUnqual, Unqual!U);
}

// -----------------------------------------------------------------------
// The frame tap
// -----------------------------------------------------------------------

/// The textures a frame tap is told about, by role.
enum TapTexture : ubyte
{
    coveragePage, /// a coverage atlas page, `R8_UNORM`, its number from 0
    colourPage,   /// a colour atlas page, premultiplied `R8G8B8A8_UNORM`, from 0
    image,        /// a cached image, by its draw-run number from 1 (straight RGBA, see `Texels`)
    geometry,     /// the frame's glyph-geometry edges, `R32G32B32A32_SFLOAT`, by slot
}

/// A frame as the canvas lowered it: what a painter on another API draws.
struct LoweredFrame
{
    VkFormat format;                    /// the target's
    VkExtent2D extent;                  /// ditto
    VkExtent2D drawn;                   /// the part drawn
    uint turn;                          ///
    bool transparent;                   ///
    RgbColor ground;                    ///
    CanvasView view;                    /// the push constants the canvas draws with
    const(Instance)[] instances;        /// the quad records, in order
    const(DrawRun)[] runs;              /// ranges of them, each a draw
    const(EffectBracket)[] brackets;    /// effect brackets over the runs
    FrameReport report;                 /// the painter's degradations so far
    uint directCoverageFlag;            /// set in `BoundImages.coveragePage` for geometry glyphs
}

/**
Told what each frame of the canvas it is handed to lowers to. Off unless a
tool sets one (`VulkanCanvas.frameTap`).
*/
abstract class FrameTap
{
    /**
    Texels uploaded to texture `which` number `index`: a `width` × `height`
    region at (`x`, `y`) of a texture `textureWidth` × `textureHeight`,
    `texelBytes` a texel, converted as `texels` says on upload. A region
    covering a whole new texture (re)creates it.
    */
    abstract void upload(TapTexture which, uint index, uint textureWidth, uint textureHeight,
        uint x, uint y, uint width, uint height, uint texelBytes, Texels texels,
        scope const(ubyte)[] data) @system;

    /// The frame's records, at `endFrame`, before they are drawn.
    abstract void frame(in LoweredFrame f) @system;
}

// -----------------------------------------------------------------------
// Reading
// -----------------------------------------------------------------------

/// Reads a recording.
struct RecordingReader
{
    private const(ubyte)[] data_;
    private size_t at_;
    private const(ubyte)[][] blobs_;
    private const(ubyte)[][] storages_;
    private uint version_;
    private uint warmupFrames_;

    /// The configuration the canvas was created with (`CanvasConfig.init`
    /// for a recording that does not say).
    CanvasConfig config;

    /// Where an external blob is looked for, by its file name: the
    /// directories in `SPARKLES_FONTS_PATH` and `P2_BLOB_PATH` (`:`-separated).
    string[] blobSearchPath;

    /// Over `data`, a whole file; throws if its header is not of a version
    /// from 1 to this one's.
    this(const(ubyte)[] data)
    {
        import std.exception : enforce;

        enforce(data.length >= 16 && data[0 .. 8] == cast(const(ubyte)[]) recordingMagic,
            "not a canvas recording");
        const v = *cast(const(uint)*) &data[8];
        enforce(v >= 1 && v <= recordingVersion, "a canvas recording of another version");
        version_ = v;
        warmupFrames_ = *cast(const(uint)*) &data[12];
        data_ = data;
        at_ = 16;
        // The configuration comes first, so a replay can create its canvas.
        if (at_ + 5 <= data_.length && data_[at_] == RecordKind.config)
        {
            const len = *cast(const(uint)*) &data_[at_ + 1];
            enforce(at_ + 5 + len <= data_.length, "a truncated recording");
            auto payload = data_[at_ + 5 .. at_ + 5 + len];
            config = decodeValue!CanvasConfig(payload, this);
            at_ += 5 + len;
        }
        import std.process : environment;
        import std.array : split;
        foreach (variable; ["SPARKLES_FONTS_PATH", "P2_BLOB_PATH"])
            foreach (dir; environment.get(variable, "").split(":"))
                if (dir.length)
                    blobSearchPath ~= dir;
    }

    /// The recording's format version.
    uint formatVersion() const => version_;

    /// How many frames, from the first, are a warm-up
    /// (`SPARKLES_UI_VULKAN_RECORD_SKIP`): recorded and replayed like any
    /// other, for the state they leave, but not the frames asked for.
    uint warmupFrames() const => warmupFrames_;

    /// An ambient record's payload, in this recording's version.
    AmbientRecord ambient(const(ubyte)[] payload) const
    {
        if (version_ == 1)
        {
            const a = decodeValue!AmbientRecordV1(payload, this);
            return AmbientRecord(a.effectTime, a.effectsBound, a.imagesBound ? 1 : 0);
        }
        return decodeValue!AmbientRecord(payload, this);
    }

    /// An image record's payload, in this recording's version.
    ImageRecord image(const(ubyte)[] payload) const
    {
        if (version_ == 1)
        {
            const r = decodeValue!ImageRecordV1(payload, this);
            return ImageRecord(registry: 1, index: r.index, generation: r.generation,
                width: r.width, height: r.height, storage: r.storage);
        }
        return decodeValue!ImageRecord(payload, this);
    }

    /// Whether every record has been read.
    bool empty() const => at_ >= data_.length;

    /// The next record that is not a blob or storage one (those are taken
    /// in), with its payload.
    RecordKind next(out const(ubyte)[] payload)
    {
        import std.exception : enforce;

        while (true)
        {
            enforce(at_ + 5 <= data_.length, "a truncated recording");
            const kind = cast(RecordKind) data_[at_];
            const len = *cast(const(uint)*) &data_[at_ + 1];
            enforce(at_ + 5 + len <= data_.length, "a truncated recording");
            payload = data_[at_ + 5 .. at_ + 5 + len];
            at_ += 5 + len;
            if (kind == RecordKind.config)
            {
                auto p = payload;
                config = decodeValue!CanvasConfig(p, this);
                continue;
            }
            if (kind == RecordKind.blob)
            {
                const id = *cast(const(uint)*) payload.ptr;
                const n = *cast(const(ulong)*) &payload[4];
                if (blobs_.length <= id)
                    blobs_.length = id + 1;
                blobs_[id] = payload[12 .. 12 + n];
                continue;
            }
            if (kind == RecordKind.externalBlob)
            {
                const id = *cast(const(uint)*) payload.ptr;
                const n = *cast(const(ulong)*) &payload[4];
                const hash = *cast(const(ulong)*) &payload[12];
                const name = cast(const(char)[]) payload[20 .. $];
                if (blobs_.length <= id)
                    blobs_.length = id + 1;
                blobs_[id] = findBlob(name, n, hash);
                continue;
            }
            if (kind == RecordKind.storage)
            {
                const id = *cast(const(uint)*) payload.ptr;
                const blob = *cast(const(uint)*) &payload[4];
                if (storages_.length <= id)
                    storages_.length = id + 1;
                // Each storage its own copy, so the canvas sees distinct
                // storages as distinct, as it did when they were recorded.
                storages_[id] = blobs_[blob].idup;
                continue;
            }
            return kind;
        }
    }

    private const(ubyte)[] findBlob(in char[] name, ulong length, ulong hash)
    {
        import std.exception : enforce;
        import std.file : exists, getSize, read;
        import std.path : buildPath;

        foreach (dir; blobSearchPath)
        {
            const path = buildPath(dir, name);
            if (exists(path) && getSize(path) == length)
            {
                auto bytes = cast(const(ubyte)[]) read(path);
                if (fnv1a(bytes) == hash)
                    return bytes;
            }
        }
        enforce(false, "the recording's blob " ~ name.idup
            ~ " is in none of SPARKLES_FONTS_PATH and P2_BLOB_PATH, at its length and hash");
        assert(0);
    }

    /// The bytes of storage `id`.
    const(ubyte)[] storage(uint id) const => storages_[id];

    /// The blobs and storages read so far, and their bytes.
    size_t blobBytes() const
    {
        size_t n;
        foreach (b; blobs_)
            n += b.length;
        return n;
    }
}

/// Decodes a `T` from the front of `payload`, as `encodeValue` wrote it.
T decodeValue(T)(ref const(ubyte)[] payload, in RecordingReader reader)
{
    alias U = Unqual!T;
    U v;
    decodeInto(v, payload, reader);
    return cast(T) v;
}

private void decodeInto(U)(ref U v, ref const(ubyte)[] p, in RecordingReader reader)
{
    static if (is(U == enum) || __traits(isScalar, U))
    {
        // Byte by byte: the payload is unaligned, and a SIMD vector's load
        // would fault on it.
        (cast(ubyte*) &v)[0 .. U.sizeof] = p[0 .. U.sizeof];
        p = p[U.sizeof .. $];
    }
    else static if (isStaticArray!U)
    {
        foreach (ref e; v)
            decodeInto(*cast(Unqual!(typeof(e))*) &e, p, reader);
    }
    else static if (isDynamicArray!U)
    {
        alias E = Unqual!(typeof(v[0]));
        static if (is(E == ubyte))
        {
            const tag = p[0];
            p = p[1 .. $];
            if (tag == 1)
            {
                const id = *cast(const(uint)*) p.ptr;
                p = p[4 .. $];
                v = cast(U) reader.storage(id);
                return;
            }
        }
        const n = *cast(const(uint)*) p.ptr;
        p = p[4 .. $];
        auto a = new E[n];
        static if (is(E == enum) || __traits(isScalar, E))
        {
            (cast(ubyte[]) a)[] = p[0 .. n * E.sizeof];
            p = p[n * E.sizeof .. $];
        }
        else
            foreach (ref e; a)
                decodeInto(e, p, reader);
        v = cast(U) a;
    }
    else static if (is(U == struct))
    {
        foreach (i, ref f; v.tupleof)
            decodeInto(*cast(Unqual!(typeof(f))*) &f, p, reader);
    }
    else
        static assert(0, "cannot decode a " ~ U.stringof);
}

/**
Replays call record `payload` on `canvas` (a `VulkanCanvas`): the call it
names with the parameters it was made with. Returns its index.
*/
ushort replayCall(C)(ref C canvas, const(ubyte)[] payload, in RecordingReader reader) @system
{
    ushort op;
    prepareCall(&canvas, payload, reader, op)();
    return op;
}

/**
ditto, decoded now and made later: the call as a delegate, its parameters
decoded into it, so a tool can time the calls without their decoding.
*/
void delegate() @system prepareCall(C)(C* canvas, const(ubyte)[] payload, in RecordingReader reader,
    out ushort op) @system
{
    import sparkles.ui_vulkan.painter : NoImages, Painter;

    op = decodeValue!ushort(payload, reader);
    switch (op)
    {
        static foreach (i, name; forwardedCalls)
        {
            case i:
            {
                alias fn = __traits(getMember, Painter!NoImages, name);
                staticMapUnqual!(Parameters!fn) args;
                foreach (ref a; args)
                    a = decodeValue!(typeof(a))(payload, reader);
                return makeCall!name(canvas, args);
            }
        }
        static foreach (j, c; ownCalls)
        {
            case forwardedCalls.length + j:
            {
                alias fn = __traits(getOverloads, C, c.name)[c.overload];
                staticMapUnqual!(Parameters!fn) args;
                foreach (ref a; args)
                    a = decodeValue!(typeof(a))(payload, reader);
                return makeCall!(c.name)(canvas, args);
            }
        }
        default:
            throw new Exception("an unknown call in the recording");
    }
}

// The call `name` on `canvas` with `args`, as a delegate: a closure over
// this function's parameters, which are its own for each call.
private void delegate() @system makeCall(string name, C, Args...)(C* canvas, ref Args args) @system
{
    // A class holds the call: a closure over a parameter tuple is not
    // reliably captured.
    static final class Call
    {
        C* canvas;
        Args args;
        void run() @system { cast(void) __traits(getMember, *canvas, name)(args); }
    }
    auto call = new Call;
    call.canvas = canvas;
    static foreach (i; 0 .. Args.length)
        call.args[i] = args[i];
    return &call.run;
}

/**
Replays a recording on a canvas, frame by frame: the records between frames
(bindings, images, measuring calls) as they come, each frame's calls between
the caller's `beginFrame` and `endFrame`. Images resolve against
`registries`, one for each the canvas bound, which the replay fills in at the
recorded handles and revisions as the calls that resolved them come.
*/
struct CanvasReplay
{
    import sparkles.ui.image : ImageData, ImageRegistry;
    import sparkles.ui.geometry : Size;

    RecordingReader reader;        ///
    ImageRegistry*[] registries;   /// what the recorded handles resolve to, by number from 1
    size_t calls;                  /// calls replayed so far

    /// The configuration to create the replay's canvas with.
    CanvasConfig config() const => reader.config;

    /// Whether `frame` is a warm-up frame ($(LREF RecordingReader.warmupFrames)).
    bool warmup(in FrameRecord frame) const => frame.frame < reader.warmupFrames;

    /// Over a whole recording file's bytes.
    this(const(ubyte)[] data)
    {
        reader = RecordingReader(data);
    }

    /**
    Replays what comes before the next frame on `canvas` and returns that
    frame's `beginFrame`; false at the end of the recording.
    */
    bool nextFrame(C)(ref C canvas, out FrameRecord frame) @system
    {
        while (!reader.empty)
        {
            const(ubyte)[] payload;
            const kind = reader.next(payload);
            if (kind == RecordKind.beginFrame)
            {
                frame = decodeValue!FrameRecord(payload, reader);
                return true;
            }
            apply(canvas, kind, payload);
        }
        return false;
    }

    /// Replays the open frame's calls, up to its `endFrame`, on `canvas`.
    void frameCalls(C)(ref C canvas) @system
    {
        foreach (call; prepareFrame(&canvas))
            call();
    }

    /**
    The open frame's calls, up to its `endFrame`, decoded for `canvas` and
    not yet made: the frame is the delegates called in order, the images it
    resolves placed in `registries` among them, in their place.
    */
    void delegate() @system[] prepareFrame(C)(C* canvas) @system
    {
        void delegate() @system[] calls;
        while (!reader.empty)
        {
            const(ubyte)[] payload;
            const kind = reader.next(payload);
            if (kind == RecordKind.endFrame)
                break;
            if (auto call = prepare(canvas, kind, payload))
                calls ~= call;
        }
        return calls;
    }

    private void apply(C)(ref C canvas, RecordKind kind, const(ubyte)[] payload) @system
    {
        if (auto call = prepare(&canvas, kind, payload))
            call();
    }

    private void delegate() @system prepare(C)(C* canvas, RecordKind kind, const(ubyte)[] payload) @system
    {
        import std.exception : enforce;

        final switch (kind)
        {
            case RecordKind.call:
                ushort op;
                ++calls;
                return prepareCall(canvas, payload, reader, op);
            case RecordKind.ambient:
                const a = reader.ambient(payload);
                auto registry = a.images ? registryNumbered(a.images) : null;
                return () @system {
                    canvas.effectClock(a.effectTime);
                    canvas.effects(null); // effect programs are not recorded
                    canvas.images(registry);
                };
            case RecordKind.image:
                // Placed when the call that resolved it is made: a later
                // revision under the same handle replaces it then.
                const r = reader.image(payload);
                auto registry = registryNumbered(r.registry);
                const data = ImageData(rgba: reader.storage(r.storage), size: Size(r.width, r.height),
                    generation: r.revision);
                return () @system { place(*registry, r.index, r.generation, data); };
            case RecordKind.imageGone:
                const g = decodeValue!ImageGone(payload, reader);
                auto registry = registryNumbered(g.registry);
                return () @system { unplace(*registry, g.index, g.generation); };
            case RecordKind.beginFrame:
            case RecordKind.endFrame:
                enforce(false, "a frame record out of place in the recording");
                return null;
            case RecordKind.blob:
            case RecordKind.storage:
            case RecordKind.externalBlob:
            case RecordKind.config:
                assert(0, "taken in by the reader");
        }
    }

    // Registry `number` (from 1), made when it is new.
    private ImageRegistry* registryNumbered(uint number) @safe
    {
        import std.exception : enforce;

        enforce(number > 0, "an image record with no registry");
        if (registries.length < number)
            registries.length = number;
        if (registries[number - 1] is null)
            registries[number - 1] = new ImageRegistry;
        return registries[number - 1];
    }

    // Makes handle (`index`, `generation`) resolve to `data` in `registry`.
    private static void place(ref ImageRegistry registry, uint index, uint generation, ImageData data)
    {
        import sparkles.ui.image : ImageHandle;

        registry.restore(ImageHandle(index, generation), data);
    }

    // Makes handle (`index`, `generation`) resolve to nothing in `registry`,
    // leaving a newer generation in its slot alone.
    private static void unplace(ref ImageRegistry registry, uint index, uint generation)
    {
        import sparkles.ui.image : ImageHandle;

        registry.remove(ImageHandle(index, generation));
    }
}

///
@("ui_vulkan.recorder.encodeDecode.roundTrip")
@system unittest
{
    import sparkles.ui.geometry : Rect;
    import sparkles.ui.style : Visual;

    static struct Blobs
    {
        const(ubyte)[][] seen;
        uint storageOf(scope const(ubyte)[] b) { seen ~= b.idup; return cast(uint)(seen.length - 1); }
    }

    Blobs blobs;
    RecordBytes sink;
    auto v = Visual(fg: RgbColor(1, 2, 3), borderRadius: 7);
    const r = Rect(1, 2, 3, 4);
    const(char)[] text = "héllo";
    auto big = new ubyte[300];
    big[299] = 9;
    const(ubyte)[] small = [1, 2, 3];
    encodeValue(sink, blobs, v);
    encodeValue(sink, blobs, r);
    encodeValue(sink, blobs, text);
    encodeValue(sink, blobs, big);
    encodeValue(sink, blobs, small);
    assert(blobs.seen.length == 1);

    // A reader over a file holding storage 0 with `big`'s bytes.
    RecordBytes file;
    file.put(cast(const(ubyte)[]) recordingMagic);
    file.putRaw(recordingVersion);
    file.putRaw(0u);
    file.putRaw(RecordKind.blob);
    file.putRaw(cast(uint)(12 + 300));
    file.putRaw(0u);
    file.putRaw(300UL);
    file.put(big);
    file.putRaw(RecordKind.storage);
    file.putRaw(8u);
    file.putRaw(0u);
    file.putRaw(0u);
    file.putRaw(RecordKind.endFrame);
    file.putRaw(0u);
    auto reader = RecordingReader(file[].dup);
    const(ubyte)[] payload;
    assert(reader.next(payload) == RecordKind.endFrame && reader.empty);

    const(ubyte)[] p = sink[];
    assert(decodeValue!Visual(p, reader) == v);
    assert(decodeValue!Rect(p, reader) == r);
    assert(decodeValue!(const(char)[])(p, reader) == text);
    assert(decodeValue!(const(ubyte)[])(p, reader) == big);
    assert(decodeValue!(const(ubyte)[])(p, reader) == small);
    assert(p.length == 0);
}

///
@("ui_vulkan.recorder.storageOf.seesEveryByte")
@system unittest
{
    import sparkles.ui.geometry : Size;

    // A registry that reuses an image's 64 KiB of pixels for its next
    // revision (`ImageRegistry.replace`), one byte changed where a sample of the array's ends and of
    // 64 strides (1 KiB apart, 64 bytes each) would not look.
    auto pixels = new ubyte[64 * 1024];
    foreach (i, ref b; pixels)
        b = cast(ubyte)(i * 7);
    const first = pixels.idup;
    CanvasRecorder r;
    int registry;
    auto data = ImageData(rgba: pixels, size: Size(128, 128));
    r.image(&registry, 0, 1, &data);
    pixels[4096 + 100] ^= 0xff;
    data.generation = 1;
    r.image(&registry, 0, 1, &data);
    const second = pixels.idup;

    // The same storage and bytes keep their id; a copy of them is another
    // storage of the same blob.
    const again = r.storageOf(pixels);
    assert(r.storageOf(pixels) == again);
    assert(r.storageOf(pixels.dup) != again);
    assert(r.blobs_.length == 2 && r.storages_.length == 3);

    // Read back, each revision holds its own pixels.
    RecordBytes file;
    file.put(cast(const(ubyte)[]) recordingMagic);
    file.putRaw(recordingVersion);
    file.putRaw(0u);
    file.put(r.records_[]);
    file.putRaw(RecordKind.endFrame);
    file.putRaw(0u);
    auto reader = RecordingReader(file[].dup);
    ImageRecord[] images;
    const(ubyte)[] payload;
    while (reader.next(payload) == RecordKind.image)
        images ~= reader.image(payload);
    assert(reader.empty && images.length == 2);
    assert(images[0].registry == 1 && images[1].registry == 1);
    assert(images[0].revision == 0 && reader.storage(images[0].storage) == first);
    assert(images[1].revision == 1 && reader.storage(images[1].storage) == second);
}

///
@("ui_vulkan.recorder.image.recordsEachChangeOfState")
@system unittest
{
    import sparkles.ui.geometry : Size;

    // One handle through every state a lookup can find it in, and what each
    // look writes.
    auto red = new ubyte[64];
    CanvasRecorder r;
    int registry, other;
    RecordKind[] kinds()
    {
        RecordBytes file;
        file.put(cast(const(ubyte)[]) recordingMagic);
        file.putRaw(recordingVersion);
        file.putRaw(0u);
        file.put(r.records_[]);
        file.putRaw(RecordKind.endFrame);
        file.putRaw(0u);
        auto reader = RecordingReader(file[].dup);
        RecordKind[] seen;
        const(ubyte)[] payload;
        for (auto k = reader.next(payload); k != RecordKind.endFrame; k = reader.next(payload))
            seen ~= k;
        return seen;
    }

    auto data = ImageData(rgba: red, size: Size(4, 4));
    r.image(&registry, 0, 1, null);   // never resolved: nothing to write
    r.image(&registry, 0, 1, &data);  // registered
    r.image(&registry, 0, 1, &data);  // unchanged
    assert(kinds == [RecordKind.image]);
    data.generation = 1;
    data.rgba = null;                 // replaced with no pixels
    r.image(&registry, 0, 1, &data);
    r.image(&registry, 0, 1, null);   // removed
    r.image(&registry, 0, 1, null);   // still removed
    r.image(&registry, 0, 2, &data);  // its slot reused, a newer generation
    r.image(&other, 0, 1, &data);     // the same handle in another registry
    assert(kinds == [RecordKind.image, RecordKind.image, RecordKind.imageGone, RecordKind.image,
        RecordKind.image]);
    assert(r.registries_.length == 2);
}

///
@("ui_vulkan.recorder.reader.readsVersion1")
@system unittest
{
    // A version 1 recording: an ambient record with a registry bound, and an
    // image record without a registry number or revision.
    RecordBytes file;
    file.put(cast(const(ubyte)[]) recordingMagic);
    file.putRaw(1u);
    file.putRaw(0u);
    file.putRaw(RecordKind.ambient);
    file.putRaw(6u);
    file.putRaw(0.5f);
    file.putRaw(false);
    file.putRaw(true);
    file.putRaw(RecordKind.image);
    file.putRaw(20u);
    foreach (v; [3u, 2u, 4u, 5u, 7u])
        file.putRaw(v);
    auto reader = RecordingReader(file[].dup);
    assert(reader.formatVersion == 1);
    const(ubyte)[] payload;
    assert(reader.next(payload) == RecordKind.ambient);
    assert(reader.ambient(payload) == AmbientRecord(0.5f, false, 1));
    assert(reader.next(payload) == RecordKind.image && reader.empty);
    assert(reader.image(payload) == ImageRecord(registry: 1, index: 3, generation: 2, revision: 0,
        width: 4, height: 5, storage: 7));
}

///
@("ui_vulkan.recorder.fullParameters.defaults")
@safe unittest
{
    static int f(int a, float b = 2, string c = "x") => a;
    auto t = fullParameters!f(1);
    assert(t[0] == 1 && t[1] == 2 && t[2] == "x");
}

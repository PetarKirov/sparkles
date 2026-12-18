/**
Lowered frames: what `VulkanCanvas` turned a recorded frame into — its quad
records, draw runs and the texels it uploaded — as `p2-replay` writes them
through the canvas's `FrameTap` and the RHI painter reads them.

A `.p2l` file is `SPKLOWER`, a `uint` version, then records: a `ubyte` kind
(1 upload, 2 frame), a `ulong` payload length and the payload. An upload is
an `UploadHeader` and its texel bytes; a frame a `FrameHeader` and its
instances, runs and brackets, each array as raw structs (the writer's and
the reader's build share the struct layouts: one checkout, one compiler).
*/
module lowered;

import std.exception : enforce;

import sparkles.base.term_color : RgbColor;
import sparkles.ui_vulkan.painter : DrawRun, EffectBracket;
import sparkles.ui_vulkan.recorder : LoweredFrame, TapTexture;
import sparkles.ui_vulkan.shading : CanvasView, Instance;
import sparkles.ui_vulkan.upload : Texels;
import sparkles.vulkan : VkExtent2D, VkFormat;

enum uint loweredVersion = 1;

/// An upload, before its bytes.
struct UploadHeader
{
    TapTexture which;
    uint index, textureWidth, textureHeight, x, y, width, height, texelBytes;
    Texels texels;
    ulong bytes;
}

/// A frame, before its arrays.
struct FrameHeader
{
    uint frame;
    VkFormat format;
    VkExtent2D extent, drawn;
    uint turn;
    bool transparent;
    RgbColor ground;
    CanvasView view;
    uint directCoverageFlag;
    ulong instances, runs, brackets;
}

/// An upload as read.
struct Upload
{
    UploadHeader header;
    const(ubyte)[] data;
}

/// A frame as read.
struct Frame
{
    FrameHeader header;
    const(Instance)[] instances;
    const(DrawRun)[] runs;
    const(EffectBracket)[] brackets;
    /// The uploads that came before it since the previous frame.
    Upload[] uploads;
}

/// Writes a `.p2l` file.
struct LoweredWriter
{
    import std.stdio : File;

    private File file_;
    private uint frames_;

    this(string path)
    {
        file_ = File(path, "wb");
        file_.rawWrite("SPKLOWER");
        file_.rawWrite([loweredVersion]);
    }

    void upload(TapTexture which, uint index, uint tw, uint th, uint x, uint y, uint w, uint h,
        uint texelBytes, Texels texels, scope const(ubyte)[] data)
    {
        auto h_ = UploadHeader(which, index, tw, th, x, y, w, h, texelBytes, texels, data.length);
        record(1, UploadHeader.sizeof + data.length);
        file_.rawWrite((&h_)[0 .. 1]);
        file_.rawWrite(data);
    }

    void frame(in LoweredFrame f)
    {
        const h = FrameHeader(frames_++, f.format, f.extent, f.drawn, f.turn, f.transparent, f.ground,
            f.view, f.directCoverageFlag, f.instances.length, f.runs.length, f.brackets.length);
        record(2, FrameHeader.sizeof + f.instances.length * Instance.sizeof
            + f.runs.length * DrawRun.sizeof + f.brackets.length * EffectBracket.sizeof);
        file_.rawWrite((&h)[0 .. 1]);
        file_.rawWrite(f.instances);
        file_.rawWrite(f.runs);
        file_.rawWrite(f.brackets);
    }

    void close() { file_.close(); }

    private void record(ubyte kind, ulong length)
    {
        file_.rawWrite([kind]);
        file_.rawWrite([length]);
    }
}

/// Every frame of a `.p2l` file, its uploads with it.
Frame[] readLowered(const(ubyte)[] data)
{
    enforce(data.length >= 12 && data[0 .. 8] == "SPKLOWER", "not a lowered-frame file");
    enforce(*cast(const(uint)*) &data[8] == loweredVersion, "a lowered-frame file of another version");
    size_t at = 12;
    Frame[] frames;
    Upload[] pending;
    while (at < data.length)
    {
        const kind = data[at];
        const length = *cast(const(ulong)*) &data[at + 1];
        auto p = data[at + 9 .. at + 9 + length];
        at += 9 + length;
        if (kind == 1)
        {
            const h = *cast(const(UploadHeader)*) p.ptr;
            pending ~= Upload(h, p[UploadHeader.sizeof .. UploadHeader.sizeof + h.bytes]);
        }
        else
        {
            enforce(kind == 2, "an unknown lowered record");
            Frame f;
            f.header = *cast(const(FrameHeader)*) p.ptr;
            size_t o = FrameHeader.sizeof;
            T[] take(T)(ulong n)
            {
                // Copied: the payload is not aligned for the records.
                auto a = new T[n];
                (cast(ubyte[]) a)[] = p[o .. o + n * T.sizeof];
                o += n * T.sizeof;
                return a;
            }
            f.instances = take!Instance(f.header.instances);
            f.runs = take!DrawRun(f.header.runs);
            f.brackets = take!EffectBracket(f.header.brackets);
            f.uploads = pending;
            pending = null;
            frames ~= f;
        }
    }
    return frames;
}

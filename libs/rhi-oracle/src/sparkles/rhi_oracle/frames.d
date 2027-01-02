/// A frame as the reference canvas lowered it: what the painter draws.
module sparkles.rhi_oracle.frames;

import sparkles.rhi.format : Format;
import sparkles.ui_vulkan.painter : DrawRun;
import sparkles.ui_vulkan.recorder : TapTexture;
import sparkles.ui_vulkan.shading : CanvasView, Instance;
import sparkles.ui_vulkan.text_rendering : Loupe;

/// Texels for a region of one of the canvas's textures, ready to copy.
struct Upload
{
    TapTexture which;
    uint index;
    Format format;
    uint textureWidth;
    uint textureHeight;
    uint x;
    uint y;
    uint width;
    uint height;
    const(ubyte)[] bytes;

    /// Whether it covers its whole texture, which it then makes anew.
    bool whole() const @safe pure nothrow @nogc
        => x == 0 && y == 0 && width == textureWidth && height == textureHeight;
}

/// Everything a frame needs.
struct Frame
{
    Format format; /// The target's.
    uint width; /// ditto
    uint height; /// ditto
    uint drawnWidth; /// The corner that is drawn.
    uint drawnHeight; /// ditto
    float[4] clear;
    CanvasView view;
    Upload[] uploads; /// Before the frame's draws, in order.
    Instance[] records;
    DrawRun[] runs;
    Loupe loupe; /// After them, from the target's origin.
}

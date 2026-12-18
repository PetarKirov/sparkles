// P2's painter shaders: the ui-vulkan canvas's vertex and fragment functions
// (`libs/ui-vulkan/src/sparkles/ui_vulkan/shading.d`, `canvas_fragment.d`,
// `coverage_fragment.d`, `coverage_shading.d`), ported line for line to Slang
// with the record read through the root pointer instead of vertex attributes
// and the textures from the descriptor heaps instead of a descriptor set.
#include <NoGraphicsAPI/shader.slang>
#include "painter_shared.h"

GPU_ROOT(PainterRoot, root);

struct Varyings
{
    float4 position : SV_Position;
    float4 vBox : BOX;
    float4 vFill : FILL;
    float4 vEdge : EDGE;
    float4 vShape : SHAPE;
    float2 vTexCoord : TEXCOORD;
    float4 vMeta : META;
};

float2 displayToTarget(float2 p, float2 display, float turn)
{
    if (turn > 2.5f) return float2(p.y, display.x - p.x);
    if (turn > 1.5f) return float2(display.x - p.x, display.y - p.y);
    if (turn > 0.5f) return float2(display.y - p.y, p.x);
    return p;
}

float2 targetToDisplay(float2 q, float2 display, float turn)
{
    if (turn > 2.5f) return float2(display.x - q.y, q.x);
    if (turn > 1.5f) return float2(display.x - q.x, display.y - q.y);
    if (turn > 0.5f) return float2(q.y, display.y - q.x);
    return q;
}

float2 targetExtent(float2 display, float turn)
{
    if ((turn > 0.5f && turn < 1.5f) || turn > 2.5f) return float2(display.y, display.x);
    return display;
}

bool isMappedImage(float4 shape) { return shape.x > 4.5f && shape.x < 5.5f && shape.y > 0.5f; }

// The canvas draws a 4-vertex strip; a triangle list of the same two
// triangles (0,1,2) and (2,1,3) shares its diagonal.
static const int stripCorner[6] = { 0, 1, 2, 2, 1, 3 };

[shader("vertex")]
Varyings vertexMain(uint vertexIndex : SV_VertexID, uint instanceIndex : SV_VulkanInstanceID)
{
    const Instance q = root.instances[instanceIndex];
    const int index = stripCorner[vertexIndex];
    const float cx = float(index % 2);
    const float cy = float(index / 2);
    const float outset = q.shape.w;
    const float outsetY = isMappedImage(q.shape) ? q.shape.z : outset;
    const float lx = q.box.x - outset + cx * (q.box.z + 2.0f * outset);
    const float ly = q.box.y - outsetY + cy * (q.box.w + 2.0f * outsetY);
    float px = lx;
    float py = ly;
    float tx = cx;
    float ty = cy;
    if (isMappedImage(q.shape))
    {
        const float mx = q.box.x + q.box.z * 0.5f;
        const float my = q.box.y + q.box.w * 0.5f;
        const float ox = (2.0f * cx - 1.0f) * (q.box.z * 0.5f + outset);
        const float oy = (2.0f * cy - 1.0f) * (q.box.w * 0.5f + outsetY);
        px = mx + q.edge.x * ox + q.edge.y * oy;
        py = my + q.edge.z * ox + q.edge.w * oy;
        tx = cx + (2.0f * cx - 1.0f) * (outset / q.box.z);
        ty = cy + (2.0f * cy - 1.0f) * (outsetY / q.box.w);
    }
    const float2 t = displayToTarget(float2(px, py), root.extent, root.turn);
    const float2 target = targetExtent(root.extent, root.turn);
    Varyings v;
    v.position = float4(t.x / target.x * 2.0f - 1.0f, t.y / target.y * 2.0f - 1.0f, 0.0f, 1.0f);
    v.vBox = q.box;
    v.vFill = q.fill;
    v.vEdge = q.edge;
    v.vShape = q.shape;
    v.vMeta = q.texRect;
    v.vTexCoord = float2(q.texRect.x + tx * (q.texRect.z - q.texRect.x),
        q.texRect.y + ty * (q.texRect.w - q.texRect.y));
    return v;
}

static const float minMappedArea = 1.0f / 1024.0f;

float2 mappedHalfX(float hw, float4 m) { return float2(m.x * hw, m.z * hw); }
float2 mappedHalfY(float hh, float4 m) { return float2(m.y * hh, m.w * hh); }
bool mappedBoxCollapses(float2 a, float2 b) { return !(abs(a.x * b.y - a.y * b.x) * 4.0f >= minMappedArea); }

float2 imageSampleCoord(float2 tex, float4 rect, float4 fill, float4 shape)
{
    if (!isMappedImage(shape)) return tex;
    return float2(clamp(tex.x, rect.x + fill.x, max(rect.x + fill.x, rect.z - fill.x)),
        clamp(tex.y, rect.y + fill.y, max(rect.y + fill.y, rect.w - fill.y)));
}

float heightInPixel(float y) { return clamp(y, -0.5f, 0.5f) + 0.5f; }

float clampedColumnArea(float width, float y0, float y1)
{
    const float dy = y1 - y0;
    if (dy == 0.0f) return width * heightInPixel(y0);
    const float ta = clamp((-0.5f - y0) / dy, 0.0f, 1.0f);
    const float tb = clamp((0.5f - y0) / dy, 0.0f, 1.0f);
    const float t1 = min(ta, tb);
    const float t2 = max(ta, tb);
    return width * (t1 * heightInPixel(y0 + dy * (t1 * 0.5f))
        + (t2 - t1) * heightInPixel(y0 + dy * ((t1 + t2) * 0.5f))
        + (1.0f - t2) * heightInPixel(y0 + dy * ((t2 + 1.0f) * 0.5f)));
}

float edgeUnderPixel(float2 p, float2 q)
{
    const float dx = q.x - p.x;
    if (dx == 0.0f) return 0.0f;
    const float x0 = clamp(p.x, -0.5f, 0.5f);
    const float x1 = clamp(q.x, -0.5f, 0.5f);
    if (x0 == x1) return 0.0f;
    const float slope = (q.y - p.y) / dx;
    return clampedColumnArea(x1 - x0, p.y + (x0 - p.x) * slope, p.y + (x1 - p.x) * slope);
}

float mappedBoxCrossing(float2 centre, float2 a, float2 b)
{
    const float2 c0 = float2(centre.x - a.x - b.x, centre.y - a.y - b.y);
    const float2 c1 = float2(centre.x + a.x - b.x, centre.y + a.y - b.y);
    const float2 c2 = float2(centre.x + a.x + b.x, centre.y + a.y + b.y);
    const float2 c3 = float2(centre.x - a.x + b.x, centre.y - a.y + b.y);
    const float sum = edgeUnderPixel(c0, c1) + edgeUnderPixel(c1, c2) + edgeUnderPixel(c2, c3)
        + edgeUnderPixel(c3, c0);
    const float area = a.x * b.y - a.y * b.x > 0.0f ? -sum : sum;
    return clamp(area, 0.0f, 1.0f);
}

float mappedBoxCoverage(float2 p, float4 box, float4 m)
{
    const float hw = box.z * 0.5f;
    const float hh = box.w * 0.5f;
    const float2 a = mappedHalfX(hw, m);
    const float2 b = mappedHalfY(hh, m);
    if (mappedBoxCollapses(a, b)) return 0.0f;
    const float cross = a.x * b.y - a.y * b.x;
    const float dx = p.x - (box.x + hw);
    const float dy = p.y - (box.y + hh);
    const float2 ix = float2(b.y / cross, -b.x / cross);
    const float2 iy = float2(-a.y / cross, a.x / cross);
    const float nx = length(ix);
    const float ny = length(iy);
    const float tx = abs(ix.x * dx + ix.y * dy) / nx;
    const float ty = abs(iy.x * dx + iy.y * dy) / ny;
    const float ex = 1.0f / nx;
    const float ey = 1.0f / ny;
    const float rx = (abs(ix.x) + abs(ix.y)) / nx * 0.5f;
    const float ry = (abs(iy.x) + abs(iy.y)) / ny * 0.5f;
    if (tx - rx >= ex || ty - ry >= ey) return 0.0f;
    if (tx + rx <= ex && ty + ry <= ey) return 1.0f;
    return mappedBoxCrossing(float2(-dx, -dy), a, b);
}

float coverageOf(float d) { return clamp(0.5f - d, 0.0f, 1.0f); }

float roundedBoxDistance(float2 p, float4 box, float r)
{
    const float hw = box.z * 0.5f;
    const float hh = box.w * 0.5f;
    const float qx = abs(p.x - (box.x + hw)) - hw + r;
    const float qy = abs(p.y - (box.y + hh)) - hh + r;
    const float outside = length(float2(max(qx, 0.0f), max(qy, 0.0f)));
    return outside + min(max(qx, qy), 0.0f) - r;
}

static const int subSamples = 4;

float roundedBoxCoverage(float2 p, float4 box, float r)
{
    const float d = roundedBoxDistance(p, box, r);
    if (abs(d) >= 1.0f) return coverageOf(d);
    const float pitch = 1.0f / subSamples;
    float sum = 0.0f;
    for (int j = 0; j < subSamples; ++j)
        for (int i = 0; i < subSamples; ++i)
        {
            const float2 s = float2(p.x - 0.5f + (i + 0.5f) * pitch, p.y - 0.5f + (j + 0.5f) * pitch);
            sum += coverageOf(roundedBoxDistance(s, box, r) * subSamples);
        }
    return sum / (subSamples * subSamples);
}

float erfApprox(float x)
{
    const float s = x < 0.0f ? -1.0f : 1.0f;
    const float a = abs(x);
    float t = 1.0f + (0.278393f + (0.230389f + 0.078108f * (a * a)) * a) * a;
    t = t * t;
    return s - s / (t * t);
}

static const int shadowRows = 6;

float blurredBoxCoverage(float2 p, float4 box, float r, float sigma)
{
    if (sigma < 0.25f) return roundedBoxCoverage(p, box, r);
    const float hw = box.z * 0.5f;
    const float hh = box.w * 0.5f;
    const float cx = p.x - (box.x + hw);
    const float cy = p.y - (box.y + hh);
    const float corner = min(r, min(hw, hh));
    const float reach = 3.0f * sigma;
    const float start = clamp(-reach, cy - hh, cy + hh);
    const float end = clamp(reach, cy - hh, cy + hh);
    const float pitch = (end - start) / shadowRows;
    const float k = 0.70710678f / sigma;
    float sum = 0.0f;
    for (int i = 0; i < shadowRows; ++i)
    {
        const float y = start + (i + 0.5f) * pitch;
        const float inset = min(hh - corner - abs(cy - y), 0.0f);
        const float half = hw - corner + sqrt(max(0.0f, corner * corner - inset * inset));
        const float across = 0.5f * (erfApprox((cx + half) * k) - erfApprox((cx - half) * k));
        sum += across * exp(-(y * y) / (2.0f * sigma * sigma)) * pitch;
    }
    return sum / (2.5066283f * sigma);
}

float2 arrowApex(float4 box, float dir)
{
    if (dir > 2.5f) return float2(box.x + box.z, box.y + box.w * 0.5f);
    if (dir > 1.5f) return float2(box.x, box.y + box.w * 0.5f);
    if (dir > 0.5f) return float2(box.x + box.z * 0.5f, box.y + box.w);
    return float2(box.x + box.z * 0.5f, box.y);
}

float2 arrowBaseA(float4 box, float dir)
{
    if (dir > 2.5f) return float2(box.x, box.y);
    if (dir > 1.5f) return float2(box.x + box.z, box.y);
    if (dir > 0.5f) return float2(box.x, box.y);
    return float2(box.x, box.y + box.w);
}

float2 arrowBaseB(float4 box, float dir)
{
    if (dir > 2.5f) return float2(box.x, box.y + box.w);
    if (dir > 1.5f) return float2(box.x + box.z, box.y + box.w);
    if (dir > 0.5f) return float2(box.x + box.z, box.y);
    return float2(box.x + box.z, box.y + box.w);
}

float edgeDistance(float2 p, float2 a, float2 b, float2 inside)
{
    const float dx = b.x - a.x;
    const float dy = b.y - a.y;
    const float len = sqrt(dx * dx + dy * dy);
    const float nx = -dy / len;
    const float ny = dx / len;
    const float s = (inside.x - a.x) * nx + (inside.y - a.y) * ny > 0.0f ? -1.0f : 1.0f;
    return s * ((p.x - a.x) * nx + (p.y - a.y) * ny);
}

float arrowDistance(float2 p, float4 box, float dir)
{
    const float2 apex = arrowApex(box, dir);
    const float2 a = arrowBaseA(box, dir);
    const float2 b = arrowBaseB(box, dir);
    const float2 centre = float2(apex.x + ((a.x + b.x) * 0.5f - apex.x) * 0.6f,
        apex.y + ((a.y + b.y) * 0.5f - apex.y) * 0.6f);
    return max(max(edgeDistance(p, a, b, centre), edgeDistance(p, a, apex, centre)),
        edgeDistance(p, apex, b, centre));
}

float arrowCoverage(float2 p, float4 box, float dir)
{
    const float d = arrowDistance(p, box, dir);
    if (abs(d) >= 1.0f) return coverageOf(d);
    const float pitch = 1.0f / subSamples;
    float sum = 0.0f;
    for (int j = 0; j < subSamples; ++j)
        for (int i = 0; i < subSamples; ++i)
        {
            const float2 s = float2(p.x - 0.5f + (i + 0.5f) * pitch, p.y - 0.5f + (j + 0.5f) * pitch);
            sum += coverageOf(arrowDistance(s, box, dir) * subSamples);
        }
    return sum / (subSamples * subSamples);
}

float strokeCoverage(float2 p, float2 a, float2 b)
{
    const float dx = b.x - a.x;
    const float dy = b.y - a.y;
    const float len = sqrt(dx * dx + dy * dy);
    const float along = ((p.x - a.x) * dx + (p.y - a.y) * dy) / len;
    const float across = abs(((p.x - a.x) * -dy + (p.y - a.y) * dx) / len);
    const float band = coverageOf(across - 0.5f);
    return band * coverageOf(-along) * coverageOf(along - len);
}

float4 over(float4 c, float4 under) { return c + under * (1.0f - c.w); }

float srgbToLinear(float c) { return c <= 0.04045f ? c / 12.92f : pow((c + 0.055f) / 1.055f, 2.4f); }
float linearToSrgb(float c) { return c <= 0.0031308f ? c * 12.92f : 1.055f * pow(c, 1.0f / 2.4f) - 0.055f; }
float luminance(float r, float g, float b) { return 0.2126f * r + 0.7152f * g + 0.0722f * b; }

float4 premultiplied(float4 c, float coverage, float srgb)
{
    const float a = c.w * coverage;
    if (srgb > 0.5f) return float4(srgbToLinear(c.x) * a, srgbToLinear(c.y) * a, srgbToLinear(c.z) * a, a);
    return float4(c.x * a, c.y * a, c.z * a, a);
}

float4 fromPremultiplied(float4 c, float coverage, float srgb)
{
    if (srgb < 0.5f) return c * coverage;
    const float a = c.w;
    const float4 straight = a > 0.0f ? float4(c.x / a, c.y / a, c.z / a, a) : float4(0.0f);
    return premultiplied(straight, coverage, srgb);
}

float4 glyphColour(float4 fill, float4 background, float coverage, float mode, float contrast, float srgb)
{
    if (mode < 0.5f || background.w < 0.5f || srgb > 0.5f) return premultiplied(fill, coverage, srgb);
    const float fr = srgbToLinear(fill.x), fg = srgbToLinear(fill.y), fb = srgbToLinear(fill.z);
    const float br = srgbToLinear(background.x), bg = srgbToLinear(background.y), bb = srgbToLinear(background.z);
    float a = coverage * fill.w;
    if (mode > 1.5f)
    {
        a = a + (a * a * (3.0f - 2.0f * a) - a) * contrast;
        const float fy = luminance(fr, fg, fb), by = luminance(br, bg, bb);
        if (abs(fy - by) > 0.0001f)
        {
            const float want = srgbToLinear(linearToSrgb(by) + (linearToSrgb(fy) - linearToSrgb(by)) * a);
            a = clamp((want - by) / (fy - by), 0.0f, 1.0f);
        }
    }
    const float keep = 1.0f - a;
    return float4(linearToSrgb(br + (fr - br) * a) - background.x * keep,
        linearToSrgb(bg + (fg - bg) * a) - background.y * keep,
        linearToSrgb(bb + (fb - bb) * a) - background.z * keep, a);
}

float4 shade(float2 p, float4 box, float4 fill, float4 edge, float4 shape, float4 coverageTexel,
    float4 colourTexel, float4 imageTexel, float srgb)
{
    const float kind = shape.x;
    if (kind < 0.5f) return premultiplied(fill, 1.0f, srgb);
    if (kind < 1.5f)
    {
        const float t = shape.z;
        const float inner = roundedBoxCoverage(p, box, shape.y);
        const float outer = t > 0.0f
            ? roundedBoxCoverage(p, float4(box.x - t, box.y - t, box.z + 2.0f * t, box.w + 2.0f * t), shape.y + t)
            : inner;
        return over(premultiplied(edge, outer - inner, srgb), premultiplied(fill, inner, srgb));
    }
    if (kind < 2.5f)
    {
        const float2 apex = arrowApex(box, shape.y);
        const float2 a = arrowBaseA(box, shape.y);
        const float2 b = arrowBaseB(box, shape.y);
        const float stroke = max(strokeCoverage(p, a, apex), strokeCoverage(p, apex, b));
        return over(premultiplied(edge, stroke, srgb), premultiplied(fill, arrowCoverage(p, box, shape.y), srgb));
    }
    if (kind < 3.5f) return glyphColour(fill, edge, coverageTexel.x, shape.y, shape.z, srgb);
    if (kind < 4.5f) return fromPremultiplied(colourTexel, fill.w, srgb);
    if (kind < 5.5f)
    {
        const float cover = shape.y > 0.5f ? mappedBoxCoverage(p, box, edge) : 1.0f;
        return fromPremultiplied(imageTexel, fill.w * cover, srgb);
    }
    if (kind < 6.5f)
    {
        const float hole = roundedBoxCoverage(p, box, shape.y);
        if (hole >= 1.0f) return float4(0.0f);
        const float spread = edge.y;
        const float4 thrown = float4(box.x - spread + edge.z, box.y - spread + edge.w,
            box.z + 2.0f * spread, box.w + 2.0f * spread);
        const float r = shape.y > 0.0f ? max(shape.y + spread, 0.0f) : 0.0f;
        return premultiplied(fill, blurredBoxCoverage(p, thrown, r, edge.x) * (1.0f - hole), srgb);
    }
    return premultiplied(fill, 1.0f - roundedBoxCoverage(p, box, shape.y), srgb);
}

[shader("fragment")]
float4 fragmentMain(Varyings v) : SV_Target0
{
    Texture2D<float4> coveragePage = gpu_texture<Texture2D<float4>>(root.coverageTexture);
    Texture2D<float4> colourPage = gpu_texture<Texture2D<float4>>(root.colourTexture);
    Texture2D<float4> boundImage = gpu_texture<Texture2D<float4>>(root.imageTexture);
    SamplerState nearest = gpu_sampler(root.nearestSampler);
    SamplerState linear = gpu_sampler(root.linearSampler);
    const float4 coverageTexel = coveragePage.Sample(nearest, v.vTexCoord);
    const float4 colourTexel = colourPage.Sample(nearest, v.vTexCoord);
    const float4 imageTexel = boundImage.Sample(linear, imageSampleCoord(v.vTexCoord, v.vMeta, v.vFill, v.vShape));
    const float2 at = targetToDisplay(v.position.xy, root.extent, root.turn);
    return shade(at, v.vBox, v.vFill, v.vEdge, v.vShape, coverageTexel, colourTexel, imageTexel, root.srgb);
}

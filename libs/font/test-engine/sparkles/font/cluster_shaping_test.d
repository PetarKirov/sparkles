/**
The narrow cluster-shaping seam (`sparkles.font.cluster_shaping`) tested
directly: its documented failure paths (no shaper, no instance, a bad
ppem, too little room, more glyphs than the seam's cap) publish nothing,
and a shaped cluster agrees with the face's character map.
*/
module sparkles.font.cluster_shaping_test;

import sparkles.font;
import sparkles.font.cluster_shaping;
import sparkles.font.corpus : bundled, fontsPath;
import sparkles.test_runner.skip : skipTest;

@("cluster_shaping.shapesOneClusterInPixels")
@system unittest
{
    if (fontsPath() is null)
        return skipTest("SPARKLES_FONTS_PATH is unset");
    const bytes = bundled("DejaVuSansMono.ttf");
    const face = openFace(bytes).value;
    auto inst = face.instance(InstanceSize.pixels(Ppem.fromInteger(16).value), null).value;
    auto shaper = openClusterShaper(&inst);
    if (shaper is null)
        return skipTest("the engine cannot shape this face");
    scope (exit)
        closeClusterShaper(shaper);

    ClusterGlyph[64] glyphs;
    const map = face.charMap.value;
    const one = shapeCluster(shaper, "a", 16, 1, glyphs[]);
    assert(one == 1 && glyphs[0].glyph == map.glyph('a'), "one glyph, the map's");
    assert(glyphs[0].advance > 0, "with a pixel advance");

    // `q` + combining acute (no precomposed form): two glyphs, one cluster.
    const two = shapeCluster(shaper, "q\u0301", 16, 1, glyphs[]);
    assert(two == 2 && glyphs[0].glyph == map.glyph('q') && glyphs[1].glyph != 0);
    assert(glyphs[0].cluster == 0 && glyphs[1].cluster == 1,
        "the character-cluster shaper retains each source UTF-8 offset");
    assert(shapeCluster(shaper, "ab", 16, 1, glyphs[]) == 2);
    assert(glyphs[0].cluster == 0 && glyphs[1].cluster == 1);
}

@("cluster_shaping.failurePathsPublishNothing")
@system unittest
{
    if (fontsPath() is null)
        return skipTest("SPARKLES_FONTS_PATH is unset");
    const bytes = bundled("DejaVuSansMono.ttf");
    const face = openFace(bytes).value;
    auto inst = face.instance(InstanceSize.pixels(Ppem.fromInteger(16).value), null).value;
    auto shaper = openClusterShaper(&inst);
    if (shaper is null)
        return skipTest("the engine cannot shape this face");
    scope (exit)
        closeClusterShaper(shaper);

    ClusterGlyph[64] glyphs;
    glyphs[0].glyph = 4242;
    assert(shapeCluster(null, "a", 16, 1, glyphs[]) == 0, "no shaper");
    assert(shapeCluster(shaper, "", 16, 1, glyphs[]) == 0, "no text");
    assert(shapeCluster(shaper, "a", 16, 0, glyphs[]) == 0, "a ppem with no denominator");
    assert(shapeCluster(shaper, "a", 0, 1, glyphs[]) == 0, "a zero ppem");
    assert(glyphs[0].glyph == 4242, "a failure writes nothing");

    // Room for one glyph, a cluster of two: refused whole, not truncated.
    assert(shapeCluster(shaper, "q\u0301", 16, 1, glyphs[0 .. 1]) == 0, "too short");

    // More glyphs than the seam's cap, however much room the caller has.
    ClusterGlyph[128] wide;
    char[100] run = 'a';
    assert(shapeCluster(shaper, run[], 16, 1, wide[]) == 0, "past the cap");
    assert(maxClusterGlyphs == 64, "the seam's named cap");
}

/// A run of 64 scalars can need 65 glyphs: a mark at the text's start gets
/// a dotted circle. The call says so, distinct from a failure, and the run
/// shaped in two halves between its clusters has every glyph.
@("cluster_shaping.tooManyGlyphsIsRecoverable")
@system unittest
{
    if (fontsPath() is null)
        return skipTest("SPARKLES_FONTS_PATH is unset");
    const face = openFace(bundled("DejaVuSansMono.ttf")).value;
    auto inst = face.instance(InstanceSize.pixels(Ppem.fromInteger(16).value), null).value;
    auto shaper = openClusterShaper(&inst);
    if (shaper is null)
        return skipTest("the engine cannot shape this face");
    scope (exit)
        closeClusterShaper(shaper);

    char[65] run = 'a';
    run[0 .. 2] = "́";
    ClusterGlyph[maxClusterGlyphs] glyphs;
    ClusterShapeStatus status;
    assert(shapeCluster(shaper, run[], 16, 1, glyphs[], ClusterDirection.automatic, &status) == 0);
    assert(status == ClusterShapeStatus.tooManyGlyphs);
    assert(shapeCluster(shaper, run[0 .. 33], 16, 1, glyphs[], ClusterDirection.automatic, &status) == 33);
    assert(status == ClusterShapeStatus.shaped, "a dotted circle, the mark and 31 letters");
    assert(shapeCluster(shaper, run[33 .. $], 16, 1, glyphs[], ClusterDirection.automatic, &status) == 32);
    assert(shapeCluster(null, "a", 16, 1, glyphs[], ClusterDirection.automatic, &status) == 0);
    assert(status == ClusterShapeStatus.failed);
}

@("cluster_shaping.nullInstanceOpensNothing")
@system unittest
{
    assert(openClusterShaper(null) is null);
    closeClusterShaper(null); // ignored, and must not crash
}

// A face with no space glyph has the shaper delete a hidden scalar. One
// that leads the run would be a source span with no glyphs before the
// glyphs' own, one more span than glyphs — but the shaper merges a deleted
// glyph's cluster into its neighbour's, so the first glyph starts the run
// and a full call of glyphs still fits its spans.
@("cluster_shaping.aDeletedLeadingScalarLeavesRoomForAFullCall")
@system unittest
{
    if (fontsPath() is null)
        return skipTest("SPARKLES_FONTS_PATH is unset");
    // Maps U+11FC0 to U+11FFF and nothing else; no U+0020.
    const bytes = bundled("NotoSansTamilSupplement-Regular.otf");
    const face = openFace(bytes).value;
    auto inst = face.instance(InstanceSize.pixels(Ppem.fromInteger(16).value), null).value;
    auto shaper = openClusterShaper(&inst);
    if (shaper is null)
        return skipTest("the engine cannot shape this face");
    scope (exit)
        closeClusterShaper(shaper);

    char[3 + maxClusterGlyphs * 4] text;
    text[0 .. 3] = "\u2060";
    foreach (i; 0 .. maxClusterGlyphs)
        text[3 + 4 * i .. 7 + 4 * i] = "\U00011FC0";
    ClusterGlyph[maxClusterGlyphs] glyphs;
    ClusterShapeStatus status;
    const n = shapeCluster(shaper, text[], 16, 1, glyphs[], ClusterDirection.automatic, &status);
    assert(status == ClusterShapeStatus.shaped && n == maxClusterGlyphs);
    assert(glyphs[0].cluster == 0 && glyphs[1].cluster == 7,
        "the joiner's cluster merged into the first letter's: no glyphless span");
}

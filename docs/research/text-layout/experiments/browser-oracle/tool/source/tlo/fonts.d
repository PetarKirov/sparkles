/**
 * The fonts both sides lay out with: a directory of files taken from the
 * bundled Noto set (`$SPARKLES_FONTS_PATH`), served to the browsers as web
 * fonts and opened by `sparkles:text-layout` from the same bytes.
 *
 * Noto Sans CJK ships as one collection (`NotoSansCJK-VF.otf.ttc`), which
 * `@font-face` cannot address by member, so the SC and JP members are
 * extracted into fonts of their own: the table directory is rewritten, every
 * table copied byte for byte.
 */
module tlo.fonts;

import std.algorithm : canFind, map;
import std.array : array;
import std.conv : to;
import std.digest.sha : sha256Of, toHexString;
import std.exception : enforce;
import std.file : exists, mkdirRecurse, read, write;
import std.format : format;
import std.json : JSONValue;
import std.path : buildPath;

/// One face of the stack: its role, the file served, and where it comes from.
struct FaceFile
{
    string role;
    string file; /// the served file's name
    string family; /// the CSS family name
    string source; /// the bundle's file
    int member = -1; /// a collection member, or -1
    bool emoji;
}

immutable FaceFile[] faceFiles = [
    FaceFile("latin", "NotoSans.ttf", "TLO Latin", "NotoSans.ttf"),
    FaceFile("hebrew", "NotoSansHebrew.ttf", "TLO Hebrew", "NotoSansHebrew.ttf"),
    FaceFile("arabic", "NotoSansArabic.ttf", "TLO Arabic", "NotoSansArabic.ttf"),
    FaceFile("devanagari", "NotoSansDevanagari.ttf", "TLO Devanagari", "NotoSansDevanagari.ttf"),
    FaceFile("thai", "NotoSansThai.ttf", "TLO Thai", "NotoSansThai.ttf"),
    FaceFile("lao", "NotoSansLao.ttf", "TLO Lao", "NotoSansLao.ttf"),
    FaceFile("khmer", "NotoSansKhmer.ttf", "TLO Khmer", "NotoSansKhmer.ttf"),
    FaceFile("cjk-sc", "NotoSansCJKsc-VF.otf", "TLO CJK SC", "NotoSansCJK-VF.otf.ttc", 2),
    FaceFile("cjk-jp", "NotoSansCJKjp-VF.otf", "TLO CJK JP", "NotoSansCJK-VF.otf.ttc", 0),
    FaceFile("emoji", "NotoColorEmoji.ttf", "TLO Emoji", "NotoColorEmoji.ttf", -1, true),
];

/// The face of `role`.
FaceFile face(string role)
{
    foreach (f; faceFiles)
        if (f.role == role)
            return f;
    throw new Exception("unknown face role " ~ role);
}

/**
 * The stack a fixture is set in: its primary face, then Latin, Hebrew,
 * Arabic, Devanagari, Thai, one CJK member (JP when the primary is, else SC)
 * and emoji. Lao and Khmer appear only as a primary: `FontStack` holds eight.
 */
string[] stackFor(string primary)
{
    const cjk = primary == "cjk-jp" ? "cjk-jp" : "cjk-sc";
    string[] s = [primary];
    foreach (r; ["latin", "hebrew", "arabic", "devanagari", "thai", cjk, "emoji"])
        if (!s.canFind(r))
            s ~= r;
    return s;
}

/// The stack as a CSS `font-family` value.
string cssFamilies(in string[] stack) => stack.map!(r => format!`"%s"`(face(r).family)).array.joinComma;

private string joinComma(string[] xs)
{
    import std.array : join;

    return xs.join(", ");
}

/// Copies (or extracts) every face into `dir` and returns the manifest: each file's source and SHA-256.
JSONValue prepareFonts(string bundle, string dir)
{
    mkdirRecurse(dir);
    JSONValue[string] files;
    foreach (f; faceFiles)
    {
        const src = buildPath(bundle, f.source);
        enforce(exists(src), src ~ " is missing from the font bundle");
        auto bytes = cast(const(ubyte)[]) read(src);
        const(ubyte)[] outBytes = f.member >= 0 ? extractMember(bytes, f.member) : bytes;
        write(buildPath(dir, f.file), outBytes);
        JSONValue e = [
            "source": JSONValue(f.source),
            "sha256": JSONValue(toHexString(sha256Of(outBytes)).idup),
            "bytes": JSONValue(outBytes.length),
        ];
        if (f.member >= 0)
            e["member"] = JSONValue(f.member);
        files[f.file] = e;
    }
    return JSONValue(files);
}

/// The SHA-256 of the served file `file` in `dir`.
string fileSha(string dir, string file)
    => toHexString(sha256Of(cast(const(ubyte)[]) read(buildPath(dir, file)))).idup;

/**
 * Member `index` of the OpenType collection `ttc` as a font of its own: its
 * offset table and table records, every table copied whole at a 4-byte
 * aligned offset. (`head.checkSumAdjustment` is left as it was; neither side
 * checks it.)
 */
ubyte[] extractMember(const(ubyte)[] ttc, uint index)
{
    uint be32(size_t o) => (uint(ttc[o]) << 24) | (uint(ttc[o + 1]) << 16) | (uint(ttc[o + 2]) << 8) | ttc[o + 3];
    ushort be16(size_t o) => cast(ushort)((ttc[o] << 8) | ttc[o + 1]);

    enforce(ttc.length > 16 && ttc[0 .. 4] == cast(const(ubyte)[]) "ttcf", "not an OpenType collection");
    enforce(index < be32(8), format!"collection has %s members, not %s"(be32(8), index + 1));
    const off = be32(12 + 4 * index);
    const n = be16(off + 4);
    ubyte[] o = new ubyte[](12 + 16 * n); // the offset table and the table records
    o[0 .. 12] = ttc[off .. off + 12];
    void put32(size_t at, uint v)
    {
        o[at] = cast(ubyte)(v >> 24);
        o[at + 1] = cast(ubyte)(v >> 16);
        o[at + 2] = cast(ubyte)(v >> 8);
        o[at + 3] = cast(ubyte) v;
    }

    foreach (t; 0 .. n)
    {
        const rec = off + 12 + 16 * t;
        const tOff = be32(rec + 8), tLen = be32(rec + 12);
        const at = 12 + 16 * t;
        o[at .. at + 8] = ttc[rec .. rec + 8]; // tag, checksum
        put32(at + 8, cast(uint) o.length);
        put32(at + 12, tLen);
        o ~= ttc[tOff .. tOff + tLen];
        while (o.length % 4)
            o ~= 0;
    }
    return o;
}

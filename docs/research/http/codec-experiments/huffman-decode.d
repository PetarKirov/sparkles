#!/usr/bin/env dub
/+ dub.sdl:
    name "http_huffman_decode"
    platforms "linux"
    targetPath "build"
    dflags "-preview=in"
    buildType "checked" {
        buildOptions "optimize" "inline" "debugInfo"
    }
    buildType "checked-native" {
        buildOptions "optimize" "inline" "debugInfo"
        dflags "-mcpu=native" "-O3" platform="ldc"
    }
+/
/**
 * HPACK Huffman decoding: how much table does the speed need?
 *
 * Eight decoders of the RFC 7541 Appendix B code, from a tree walk to the
 * 65,536-entry table of ls-hpack. All of them are built from the 257 code
 * lengths alone, because the code is canonical.
 *
 * The corpus is every Huffman-coded string literal in the wire data that
 * nghttp2 produced for http2jp/hpack-test-case (`$REPOS/http-suites`), or a
 * small embedded one when the clone is missing.
 *
 * Before timing, the program checks that every decoder
 *   1. reproduces RFC 7541 C.4.1's `www.example.com`;
 *   2. decodes each literal to a string that the test case lists as a field
 *      name or value, and that re-encodes to the same octets;
 *   3. rejects EOS, padding longer than seven bits and padding of zeros;
 *   4. agrees with the tree walk, accept or reject, on 400,000 random and
 *      mutated inputs.
 *
 * It then times each one twice: with its table already in the L1 or L2 cache,
 * and with the caches flushed by unrelated work before every field block, which
 * is closer to what a client that waits on the network between responses sees.
 *
 * Companion to docs/research/http/hpack.md § "Measured".
 *
 * Run with: `dub run --single --compiler=ldc2 -b checked huffman-decode.d`
 *       or: `dub run --single --compiler=ldc2 -b checked-native huffman-decode.d`
 */
module http_huffman_decode;

import core.bitop : bswap;
import core.time : MonoTime;
import std.algorithm : canFind, map, sum;
import std.stdio : writefln, writeln;

/// RFC 7541 Appendix B, the code lengths of symbols 0 to 256 (EOS).
immutable ubyte[257] codeLength = [
    13, 23, 28, 28, 28, 28, 28, 28, 28, 24, 30, 28, 28, 30, 28, 28, 28, 28, 28, 28,
    28, 28, 30, 28, 28, 28, 28, 28, 28, 28, 28, 28, 6, 10, 10, 12, 13, 6, 8, 11,
    10, 10, 8, 11, 8, 6, 6, 6, 5, 5, 5, 6, 6, 6, 6, 6, 6, 6, 7, 8,
    15, 6, 12, 10, 13, 6, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7,
    7, 7, 7, 7, 7, 7, 7, 7, 8, 7, 8, 13, 19, 13, 14, 6, 15, 5, 6, 5,
    6, 5, 6, 6, 6, 5, 7, 7, 6, 6, 6, 5, 6, 7, 6, 5, 5, 6, 7, 7,
    7, 7, 7, 15, 11, 14, 13, 28, 20, 22, 20, 20, 22, 22, 22, 23, 22, 23, 23, 23,
    23, 23, 24, 23, 24, 24, 22, 23, 24, 23, 23, 23, 23, 21, 22, 23, 22, 23, 23, 24,
    22, 21, 20, 22, 22, 23, 23, 21, 23, 22, 22, 24, 21, 22, 23, 23, 21, 21, 22, 21,
    23, 22, 23, 23, 20, 22, 22, 22, 23, 22, 22, 23, 26, 26, 20, 19, 22, 23, 22, 25,
    26, 26, 26, 27, 27, 26, 24, 25, 19, 21, 26, 27, 27, 26, 27, 24, 21, 21, 26, 26,
    28, 27, 27, 27, 20, 24, 20, 21, 22, 21, 21, 23, 22, 22, 25, 25, 24, 24, 26, 23,
    26, 27, 26, 26, 27, 27, 27, 27, 27, 28, 27, 27, 27, 27, 27, 26, 30,
];

enum minLength = 5, maxLength = 30, eos = 256;

// ─── Canonical code: codes, and decoding by comparing against each length ────

/// First code of each length, how many there are, and where their symbols start.
struct Canonical
{
    uint[257] code;
    uint[maxLength + 2] first, count, start;
    ushort[257] symbols;
}

immutable Canonical canonical = () {
    Canonical c;
    foreach (l; codeLength)
        c.count[l]++;
    uint code, at;
    foreach (len; 1 .. maxLength + 1)
    {
        code <<= 1;
        c.first[len] = code;
        c.start[len] = at;
        foreach (s, l; codeLength)
            if (l == len)
            {
                c.code[s] = code++;
                c.symbols[at++] = cast(ushort) s;
            }
    }
    return c;
}();

nothrow @nogc
{

/// Decodes one code of any length from the top of `acc`. Returns the symbol
/// and sets `used`; EOS comes back as 256.
pragma(inline, true)
uint decodeOne(ulong acc, uint from, out uint used)
{
    const top = cast(uint)(acc >> 32);
    foreach (len; from .. maxLength + 1)
    {
        const offset = (top >> (32 - len)) - canonical.first[len];
        if (offset < canonical.count[len])
        {
            used = len;
            return canonical.symbols[canonical.start[len] + offset];
        }
    }
    assert(false, "the code is complete");
}

size_t encode(scope const(ubyte)[] src, ubyte* dst)
{
    ulong acc;
    uint bits;
    const base = dst;
    foreach (c; src)
    {
        acc = (acc << codeLength[c]) | canonical.code[c];
        bits += codeLength[c];
        while (bits >= 8)
            *dst++ = cast(ubyte)(acc >> (bits -= 8));
    }
    if (bits)
        *dst++ = cast(ubyte)((acc << (8 - bits)) | (0xFF >> bits));
    return dst - base;
}

// ─── The decoders. Each returns the decoded length or -1. ────────────────────

/// 1. One bit at a time down an explicit tree.
__gshared short[2][256] tree; /// child: >= 0 inner node, < 0 is ~symbol

ptrdiff_t decodeTree(const(ubyte)[] src, ubyte* dst)
{
    const base = dst;
    int node;
    uint depth;
    bool allOnes = true;
    foreach (b; src)
        foreach_reverse (k; 0 .. 8)
        {
            const bit = (b >> k) & 1;
            const child = tree[node][bit];
            allOnes &= bit;
            depth++;
            if (child >= 0)
            {
                node = child;
                continue;
            }
            const symbol = ~child;
            if (symbol == eos)
                return -1;
            *dst++ = cast(ubyte) symbol;
            node = 0;
            depth = 0;
            allOnes = true;
        }
    return depth < 8 && allOnes ? dst - base : -1;
}

/// 2. By length comparison only: no table but the ~0.7 KiB canonical one.
ptrdiff_t decodeCanonical(const(ubyte)[] src, ubyte* dst) => decodeWide!0(src, dst, null);

/// 3. and 4. Finite automaton over 4-bit or 8-bit input units. The state is the
/// inner tree node reached so far; an entry carries up to two symbols.
struct Step
{
    ubyte state, flags, first, second;
}

enum ubyte countMask = 3, accepting = 4, failing = 8;

__gshared Step[16][256] nibbleSteps;
__gshared Step[256][256] byteSteps;

ptrdiff_t decodeNibbles(const(ubyte)[] src, ubyte* dst)
{
    const base = dst;
    Step s = {flags: accepting};
    ubyte failed;
    foreach (b; src)
        static foreach (shift; [4, 0])
        {
            s = nibbleSteps[s.state][(b >> shift) & 15];
            failed |= s.flags;
            if (s.flags & countMask)
                *dst++ = s.first;
        }
    return (failed & failing) || !(s.flags & accepting) ? -1 : dst - base;
}

ptrdiff_t decodeBytes(const(ubyte)[] src, ubyte* dst)
{
    const base = dst;
    Step s = {flags: accepting};
    ubyte failed;
    foreach (b; src)
    {
        s = byteSteps[s.state][b];
        failed |= s.flags;
        dst[0] = s.first;
        dst[1] = s.second;
        dst += s.flags & countMask;
    }
    return (failed & failing) || !(s.flags & accepting) ? -1 : dst - base;
}

/// 5. Chained 256-entry tables indexed by the next octet of input (the layout
/// of .NET, Go and h2's slow path): 15 tables of `ushort`.
__gshared ushort[256][15] chained;

ptrdiff_t decodeChained(const(ubyte)[] src, ubyte* dst)
{
    const base = dst;
    uint acc, bits, table;
    foreach (b; src)
    {
        acc = (acc << 8) | b;
        bits += 8;
        do
        {
            const e = chained[table][cast(ubyte)(acc >> (bits - 8))];
            if (e < 0x8000)
            {
                *dst++ = cast(ubyte) e;
                bits -= e >> 8;
                table = 0;
            }
            else
            {
                table = (e >> 8) & 0x7F;
                if (!table)
                    return -1;
                bits -= 8;
            }
        }
        while (bits >= 8);
    }
    while (bits)
    {
        const ones = (1u << bits) - 1;
        if (!table && (acc & ones) == ones)
            break;
        const e = chained[table][cast(ubyte)(acc << (8 - bits))];
        if (e >= 0x8000 || (e >> 8) > bits)
            return -1;
        *dst++ = cast(ubyte) e;
        bits -= e >> 8;
        table = 0;
    }
    return table ? -1 : dst - base;
}

/// 6. to 8. A 64-bit accumulator and one lookup per `width` bits. An entry holds
/// up to three symbols in its low 24 bits, their number in bits 24-25 and the
/// bits they used in 26-30; 0 means the next code is longer than `width`.
__gshared uint[1 << 10] wide10;
__gshared uint[1 << 12] wide12;
__gshared uint[1 << 16] wide16;

pragma(inline, true)
ptrdiff_t decodeWide(uint width)(const(ubyte)[] src, ubyte* dst, const(uint)* table)
{
    const base = dst;
    const(ubyte)* p = src.ptr;
    const end = p + src.length;
    ulong acc;
    uint bits;

    for (;;)
    {
        if (end - p >= 8)
        {
            acc |= bswap(*cast(const(ulong)*) p) >> bits;
            p += (63 - bits) >> 3;
            bits |= 56;
        }
        else
            for (; bits <= 56 && p < end; bits += 8)
                acc |= cast(ulong)*p++ << (56 - bits);

        static if (width)
            while (bits >= width)
            {
                const e = table[acc >> (64 - width)];
                if (e == 0)
                    break;
                *cast(uint*) dst = e;
                dst += (e >> 24) & 3;
                const used = e >> 26;
                acc <<= used;
                bits -= used;
            }

        // One long code, or the last few bits.
        if (bits < maxLength && p < end)
            continue;
        if (bits < 8 && (bits == 0 || (acc >> (64 - bits)) == (1 << bits) - 1))
        {
            if (p == end)
                return dst - base;
            continue;
        }
        uint used;
        const symbol = decodeOne(acc, minLength, used);
        if (symbol == eos || used > bits)
            return -1;
        *dst++ = cast(ubyte) symbol;
        acc <<= used;
        bits -= used;
    }
}

ptrdiff_t decode10(const(ubyte)[] src, ubyte* dst) => decodeWide!10(src, dst, wide10.ptr);
ptrdiff_t decode12(const(ubyte)[] src, ubyte* dst) => decodeWide!12(src, dst, wide12.ptr);
ptrdiff_t decode16(const(ubyte)[] src, ubyte* dst) => decodeWide!16(src, dst, wide16.ptr);

// ─── Building the tables ─────────────────────────────────────────────────────

void buildTables()
{
    int nodes = 1;
    foreach (s, len; codeLength)
    {
        int node;
        foreach_reverse (k; 1 .. len)
        {
            const bit = (canonical.code[s] >> k) & 1;
            if (!tree[node][bit])
                tree[node][bit] = cast(short) nodes++;
            node = tree[node][bit];
        }
        tree[node][canonical.code[s] & 1] = cast(short) ~cast(int) s;
    }
    assert(nodes == 256, "257 leaves have 256 inner nodes");

    // A node accepts when its path from the root is at most seven 1 bits.
    bool[256] accepts;
    for (int depth, node; depth < 8; depth++, node = tree[node][1])
        accepts[node] = true;

    Step step(int node, uint input, uint width)
    {
        Step s;
        foreach_reverse (k; 0 .. width)
        {
            const child = tree[node][(input >> k) & 1];
            if (child >= 0)
            {
                node = child;
                continue;
            }
            if (~child == eos)
                return Step(0, failing);
            (s.flags++ ? s.second : s.first) = cast(ubyte) ~child;
            node = 0;
        }
        s.state = cast(ubyte) node;
        if (accepts[node])
            s.flags |= accepting;
        return s;
    }

    foreach (node; 0 .. 256)
    {
        foreach (input; 0 .. 16)
            nibbleSteps[node][input] = step(node, input, 4);
        foreach (input; 0 .. 256)
            byteSteps[node][input] = step(node, input, 8);
    }

    uint tables = 1;
    void chain(uint table, int root)
    {
        foreach (input; 0 .. 256)
        {
            int node = root;
            uint used;
            while (used < 8 && node >= 0)
                node = tree[node][(input >> (7 - used++)) & 1];
            if (node == ~eos)
                chained[table][input] = 0x8000;
            else if (node < 0)
                chained[table][input] = cast(ushort)(used << 8 | ~node);
            else
            {
                const next = tables++;
                chained[table][input] = cast(ushort)(0x8000 | next << 8);
                chain(next, node);
            }
        }
    }

    chain(0, 0);
    assert(tables == chained.length);

    static void fill(uint width)(ref uint[1 << width] table)
    {
        foreach (index, ref e; table)
        {
            ulong acc = cast(ulong) index << (64 - width);
            uint total, count, symbols;
            while (count < 3 && total + minLength <= width)
            {
                uint used;
                const symbol = decodeOne(acc, minLength, used);
                if (total + used > width)
                    break;
                symbols |= symbol << (8 * count++);
                total += used;
                acc <<= used;
            }
            e = count ? symbols | count << 24 | total << 26 : 0;
        }
    }

    fill!10(wide10);
    fill!12(wide12);
    fill!16(wide16);
}

alias Decode = ptrdiff_t function(const(ubyte)[] src, ubyte* dst);

struct Decoder
{
    string name;
    size_t tableBytes;
    Decode decode;
}

enum canonicalBytes = 3 * maxLength * uint.sizeof + 257 * ushort.sizeof;

immutable Decoder[8] decoders = [
    Decoder("bit by bit, tree", tree.sizeof, &decodeTree),
    Decoder("canonical, length by length", canonicalBytes, &decodeCanonical),
    Decoder("4-bit automaton", nibbleSteps.sizeof, &decodeNibbles),
    Decoder("8-bit automaton, <= 2 symbols", byteSteps.sizeof, &decodeBytes),
    Decoder("chained 8-bit tables", chained.sizeof, &decodeChained),
    Decoder("10-bit table, <= 2 symbols", wide10.sizeof + canonicalBytes, &decode10),
    Decoder("12-bit table, <= 2 symbols", wide12.sizeof + canonicalBytes, &decode12),
    Decoder("16-bit table, <= 3 symbols", wide16.sizeof + canonicalBytes, &decode16),
];

/// Room for the longest output (5 bits a symbol) and for a 4-byte store.
size_t bound(size_t encoded) => encoded * 8 / 5 + 4;

} // nothrow @nogc

// ─── Corpus ──────────────────────────────────────────────────────────────────

/// The Huffman-coded literals of one field block, and what they must decode to.
struct Block
{
    immutable(ubyte)[][] coded;
}

struct Corpus
{
    string origin;
    Block[] blocks;
    size_t strings, codedBytes, plainBytes;
}

/// Walks the representations of a field block, collecting H=1 literals. The
/// dynamic table is not needed: indexes say nothing about string boundaries.
immutable(ubyte)[][] huffmanLiterals(immutable(ubyte)[] wire) pure @safe
{
    immutable(ubyte)[][] found;
    size_t at;

    size_t integer(uint prefix)
    {
        const mask = (1u << prefix) - 1;
        size_t value = wire[at++] & mask;
        if (value < mask)
            return value;
        for (uint shift;; shift += 7)
        {
            const b = wire[at++];
            value += cast(size_t)(b & 127) << shift;
            if (b < 128)
                return value;
        }
    }

    void literal()
    {
        const coded = (wire[at] & 0x80) != 0;
        const len = integer(7);
        if (coded)
            found ~= wire[at .. at + len];
        at += len;
    }

    while (at < wire.length)
    {
        const b = wire[at];
        if (b & 0x80)
            integer(7);
        else if ((b & 0xE0) == 0x20)
            integer(5);
        else
        {
            if (integer(b & 0x40 ? 6 : 4) == 0)
                literal();
            literal();
        }
    }
    return found;
}

Corpus loadCorpus()
{
    import std.algorithm : sort;
    import std.array : array;
    import std.file : dirEntries, exists, readText, SpanMode;
    import std.json : parseJSON;
    import std.path : buildPath;
    import std.process : environment;

    Corpus corpus;
    ubyte[] scratch;

    void add(immutable(ubyte)[][] coded, scope bool delegate(const(char)[]) known)
    {
        foreach (c; coded)
        {
            scratch.length = bound(c.length);
            const n = decodeTree(c, scratch.ptr);
            assert(n >= 0, "corpus literal does not decode");
            assert(known(cast(const(char)[]) scratch[0 .. n]), "decoded to a string the case does not list");
            corpus.strings++;
            corpus.codedBytes += c.length;
            corpus.plainBytes += n;
        }
        if (coded.length)
            corpus.blocks ~= Block(coded);
    }

    const dir = buildPath(environment.get("REPOS", ""), "http-suites/hpack-test-case/nghttp2");
    if (dir.exists)
    {
        import std.conv : hexString, to;
        import std.range : chunks;

        corpus.origin = "http2jp/hpack-test-case, nghttp2 wire data";
        foreach (name; dirEntries(dir, "*.json", SpanMode.shallow).map!(e => e.name).array.sort)
            foreach (c; parseJSON(name.readText)["cases"].array)
            {
                immutable(ubyte)[] wire;
                foreach (pair; c["wire"].str.chunks(2))
                    wire ~= pair.to!string.to!ubyte(16);
                bool[string] known;
                foreach (h; c["headers"].array)
                    foreach (key, value; h.object)
                        known[key] = known[value.str] = true;
                add(huffmanLiterals(wire), s => (s in known) !is null);
            }
        return corpus;
    }

    writeln("SKIP: no $REPOS/http-suites/hpack-test-case, using embedded strings");
    corpus.origin = "embedded";
    static immutable plain = ["www.example.com", "text/html; charset=utf-8", "gzip, deflate, br",
        "/wp-content/uploads/2010/03/hello-kitty-darth-vader-pink.jpg", "Wed, 30 Dec 2026 12:00:00 GMT",
        "max-age=31536000; includeSubDomains; preload", "session=0123456789abcdef0123456789abcdef; Path=/"];
    immutable(ubyte)[][] coded;
    foreach (s; plain)
    {
        auto buffer = new ubyte[](s.length * 4);
        coded ~= buffer[0 .. encode(cast(const(ubyte)[]) s, buffer.ptr)].idup;
    }
    add(coded, s => plain.canFind(s));
    return corpus;
}

void verify(in Corpus corpus)
{
    import std.random : Random, uniform;

    static immutable ubyte[] example = [0xf1, 0xe3, 0xc2, 0xe5, 0xf2, 0x3a, 0x6b, 0xa0, 0xab, 0x90, 0xf4, 0xff];
    auto a = new ubyte[](1 << 17), b = new ubyte[](1 << 17);

    void agree(const(ubyte)[] src)
    {
        const n = decodeTree(src, a.ptr);
        foreach (ref d; decoders[1 .. $])
        {
            const m = d.decode(src, b.ptr);
            assert(m == n && (n < 0 || a[0 .. n] == b[0 .. n]), d.name);
        }
    }

    foreach (ref d; decoders)
    {
        const n = d.decode(example, a.ptr);
        assert(n > 0 && cast(const(char)[]) a[0 .. n] == "www.example.com", d.name);
        foreach (bad; [
                [0xff, 0xff, 0xff, 0xff], // EOS
                [0xff], // eight bits of padding
                [0x1f, 0xff], // 'a', then eleven
                [0x18], // 'a', then zeros
            ])
        {
            ubyte[4] octets;
            foreach (k, v; bad)
                octets[k] = cast(ubyte) v;
            assert(d.decode(octets[0 .. bad.length], a.ptr) == -1, d.name);
        }
        assert(d.decode(null, a.ptr) == 0, d.name);
    }

    foreach (block; corpus.blocks)
        foreach (c; block.coded)
        {
            agree(c);
            const n = decodeTree(c, a.ptr);
            assert(encode(a[0 .. n], b.ptr) == c.length && b[0 .. c.length] == c);
        }

    auto random = Random(7541);
    ubyte[64] junk;
    foreach (round; 0 .. 400_000)
    {
        const len = uniform(1, 40, random);
        if (round & 1)
            foreach (ref j; junk[0 .. len])
                j = cast(ubyte) uniform(0, 256, random);
        else
        {
            // Valid text, one octet of the encoding overwritten, so that the
            // error (or a long code) lands at every alignment.
            ubyte[12] text;
            foreach (ref t; text)
                t = cast(ubyte) uniform(0x20, 0x7F, random);
            const n = encode(text, junk.ptr);
            junk[uniform(0, n, random)] = cast(ubyte)(uniform(0, 3, random) ? 0xFF : uniform(0, 256, random));
            agree(junk[0 .. n]);
            continue;
        }
        agree(junk[0 .. len]);
    }
    writefln("verified: %d decoders agree on %d literals and 400000 hostile inputs\n", decoders.length, corpus.strings);
}

// ─── Timing ──────────────────────────────────────────────────────────────────

__gshared ulong sink;

T median(T)(T[] samples)
{
    import std.algorithm : sort;

    samples.sort;
    return samples[$ / 2];
}

void main()
{
    buildTables();
    const corpus = loadCorpus();
    writefln("corpus: %s\n  %d field blocks with %d Huffman literals, %d octets coded (mean %.1f), %d decoded",
        corpus.origin, corpus.blocks.length, corpus.strings, corpus.codedBytes,
        cast(double) corpus.codedBytes / corpus.strings, corpus.plainBytes);
    verify(corpus);

    auto dst = new ubyte[](1 << 17);
    auto unrelated = new ulong[](4 << 20 >> 3);

    writefln("%-32s %9s | %9s %9s | %9s", "", "table", "warm", "warm", "cold");
    writefln("%-32s %9s | %9s %9s | %9s", "decoder", "bytes", "ns/string", "GB/s out", "ns/string");
    foreach (ref d; decoders)
    {
        double[31] warm;
        foreach (ref sample; warm)
        {
            enum rounds = 8;
            const t0 = MonoTime.currTime;
            foreach (_; 0 .. rounds)
                foreach (ref block; corpus.blocks)
                    foreach (c; block.coded)
                        sink += d.decode(c, dst.ptr);
            sample = cast(double)(MonoTime.currTime - t0).total!"nsecs" / rounds / corpus.strings;
        }

        // The literals themselves are touched first: after a receive they are in
        // cache, the decoder's tables are not.
        double[7] cold;
        foreach (ref sample; cold)
        {
            long total;
            size_t strings;
            for (size_t k; k < corpus.blocks.length; k += 7)
            {
                foreach (ref u; unrelated)
                    u += k;
                foreach (c; corpus.blocks[k].coded)
                    foreach (octet; c)
                        sink += octet;
                const t0 = MonoTime.currTime;
                foreach (c; corpus.blocks[k].coded)
                    sink += d.decode(c, dst.ptr);
                total += (MonoTime.currTime - t0).total!"nsecs";
                strings += corpus.blocks[k].coded.length;
            }
            sample = cast(double) total / strings;
        }

        const ns = median(warm[]);
        writefln("%-32s %9d | %9.1f %9.2f | %9.1f", d.name, d.tableBytes, ns,
            corpus.plainBytes / (ns * corpus.strings), median(cold[]));
    }
}

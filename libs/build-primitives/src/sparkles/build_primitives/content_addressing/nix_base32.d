/**
Nix's base-32 (CPD15): the encoding of store path hashes, `NarHash`,
`FileHash` and lockfile hashes.

It is not RFC 4648 base32. The alphabet is the digits and the letters but
`e`, `o`, `u` and `t`; there is no padding; and the bits are taken least
significant first: the last character holds bits 0–4 of byte 0, the one
before it bits 5–9, and so on, so the first character holds the most
significant (and, when the bit count is not a multiple of 5, partial) group.

Modelled on Snix's `nix-compat` `nixbase32` (commit
3d654fce02a83feb1a7f09451cd4bc2574203c74), whose vectors the tests port.
*/
module sparkles.build_primitives.content_addressing.nix_base32;

import sparkles.base.text.errors : ParseErrorCode, ParseExpected, parseErr, parseOk;

/// A SHA-256 in Nix's base-32, `encodeNix32` to `decodeNix32` and back.
@("content_addressing.nix_base32.roundTrip")
@safe pure nothrow @nogc
unittest
{
    static immutable ubyte[32] digest = [
        0xb3, 0xa2, 0x4d, 0xe9, 0x7a, 0x8f, 0xdb, 0xc8, 0x35, 0xb9, 0x83, 0x31, 0x69, 0x50, 0x10, 0x30,
        0xb8, 0x97, 0x70, 0x31, 0xbc, 0xb5, 0x4b, 0x3b, 0x3a, 0xc1, 0x37, 0x40, 0xf8, 0x46, 0xab, 0x30,
    ];
    const text = toNix32(digest);
    assert(text[] == "0c5b8vw40dy178xlpddw65q9gf1h2186jcc3p4swinwggbllv8mk");
    assert(parseNix32!32(text[]).value == digest);
}

/// Nix's base-32 alphabet: the digits and the letters but `e`, `o`, `u`, `t`.
enum string nix32Alphabet = "0123456789abcdfghijklmnpqrsvwxyz";

/// The number of characters `n` bytes take in Nix's base-32: `ceil(8n / 5)`.
size_t nix32Length(size_t n) @safe pure nothrow @nogc => (n * 8 + 4) / 5;

/// The number of bytes `n` characters of Nix's base-32 carry: `floor(5n / 8)`.
size_t nix32DecodedLength(size_t n) @safe pure nothrow @nogc => n * 5 / 8;

///
@("content_addressing.nix_base32.nix32Length")
@safe pure nothrow @nogc
unittest
{
    assert(nix32Length(0) == 0);
    assert(nix32Length(1) == 2);
    assert(nix32Length(20) == 32);
    assert(nix32Length(32) == 52);
    assert(nix32Length(64) == 103);
    assert(nix32DecodedLength(32) == 20);
    assert(nix32DecodedLength(52) == 32);
    assert(nix32DecodedLength(3) == 1);
}

/// Whether `c` is in Nix's base-32 alphabet.
bool isNix32Char(char c) @safe pure nothrow @nogc => decodeTable[c] >= 0;

/// Whether every character of `text` is in Nix's base-32 alphabet.
bool isNix32(scope const(char)[] text) @safe pure nothrow @nogc
{
    foreach (c; text)
        if (!isNix32Char(c))
            return false;
    return true;
}

///
@("content_addressing.nix_base32.isNix32")
@safe pure nothrow @nogc
unittest
{
    assert(isNix32("0123456789abcdfghijklmnpqrsvwxyz"));
    foreach (c; "eotuA-/ ")
        assert(!isNix32Char(c));
}

/**
`bytes` in Nix's base-32, `nix32Length(n)` characters long, in a static
array: no allocation.
*/
char[nix32Length(n)] toNix32(size_t n)(in ubyte[n] bytes) @safe pure nothrow @nogc
{
    char[nix32Length(n)] s;
    foreach (k, ref c; s)
        c = nix32Alphabet[group(bytes[], s.length - 1 - k)];
    return s;
}

/// SHA-256 of nothing, as `nix hash convert --to nix32` prints it.
@("content_addressing.nix_base32.toNix32.emptySha256")
@safe pure nothrow @nogc
unittest
{
    static immutable ubyte[32] empty = [
        0xe3, 0xb0, 0xc4, 0x42, 0x98, 0xfc, 0x1c, 0x14, 0x9a, 0xfb, 0xf4, 0xc8, 0x99, 0x6f, 0xb9, 0x24,
        0x27, 0xae, 0x41, 0xe4, 0x64, 0x9b, 0x93, 0x4c, 0xa4, 0x95, 0x99, 0x1b, 0x78, 0x52, 0xb8, 0x55,
    ];
    assert(toNix32(empty)[] == "0mdqa9w1p6cmli6976v4wi0sw9r4p5prkj7lzfd1877wk11c9c73");
    static immutable ubyte[20] zero;
    assert(toNix32(zero)[] == "00000000000000000000000000000000");
}

/// Writes `bytes` in Nix's base-32 to the `char` output range `w`.
void encodeNix32(Writer)(ref Writer w, scope const(ubyte)[] bytes)
{
    import std.range.primitives : put;

    const length = nix32Length(bytes.length);
    foreach (k; 0 .. length)
        put(w, nix32Alphabet[group(bytes, length - 1 - k)]);
}

/// Snix's encoding vectors.
@("content_addressing.nix_base32.encodeNix32.snixVectors")
@safe pure nothrow @nogc
unittest
{
    import sparkles.base.buffer : checkWriter;

    static immutable ubyte[1] oneByte = [0x1f];
    static immutable ubyte[20] storePath = [
        0x8a, 0x12, 0x32, 0x15, 0x22, 0xfd, 0x91, 0xef, 0xbd, 0x60,
        0xeb, 0xb2, 0x48, 0x1a, 0xf8, 0x85, 0x80, 0xf6, 0x16, 0x00,
    ];
    checkWriter!((ref w) => encodeNix32(w, null))("");
    checkWriter!((ref w) => encodeNix32(w, oneByte[]))("0z");
    checkWriter!((ref w) => encodeNix32(w, storePath[]))("00bgd045z0d4icpbc2yyz4gx48ak44la");
}

/**
Decodes `text` into `output`, which must be exactly `nix32DecodedLength`
of it.

Fails with `widthMismatch` when `text` is not `nix32Length(output.length)`
characters, with `unexpectedCharacter` at the offset of a character outside
the alphabet, and with `nonCanonicalTrailing` when the first character
carries bits beyond the last byte. On failure `output`'s contents are
unspecified.
*/
ParseExpected!void decodeNix32(scope const(char)[] text, scope ubyte[] output) @safe pure nothrow @nogc
{
    if (text.length != nix32Length(output.length))
        return parseErr!void(ParseErrorCode.widthMismatch, text.length);
    output[] = 0;
    foreach (k, ch; text)
    {
        const digit = decodeTable[ch];
        if (digit < 0)
            return parseErr!void(ParseErrorCode.unexpectedCharacter, k);
        const b = (text.length - 1 - k) * 5;
        const i = b / 8, j = b % 8;
        output[i] |= cast(ubyte)(digit << j);
        const carry = digit >> (8 - j);
        if (i + 1 < output.length)
            output[i + 1] |= cast(ubyte) carry;
        else if (carry)
            return parseErr!void(ParseErrorCode.nonCanonicalTrailing, k);
    }
    return parseOk();
}

/// Snix's decoding vectors: the valid ones decode, the others are refused.
@("content_addressing.nix_base32.decodeNix32.snixVectors")
@safe pure nothrow @nogc
unittest
{
    ubyte[1] one;
    assert(!decodeNix32("0z", one[]).hasError && one[0] == 0x1f);
    ubyte[0] none;
    assert(!decodeNix32("", none[]).hasError);
    // Ten 1-bits: two more than one byte holds.
    assert(decodeNix32("zz", one[]).error.code == ParseErrorCode.nonCanonicalTrailing);
    // `00000000 11`
    assert(decodeNix32("c0", one[]).error.code == ParseErrorCode.nonCanonicalTrailing);
    assert(decodeNix32("0", one[]).error.code == ParseErrorCode.widthMismatch);
    assert(decodeNix32("0zz", one[]).error.code == ParseErrorCode.widthMismatch);
}

/**
Decodes `text` as `n` bytes, as $(LREF decodeNix32) does: a store path hash
is `parseNix32!20`, a SHA-256 `parseNix32!32`.
*/
ParseExpected!(ubyte[n]) parseNix32(size_t n)(scope const(char)[] text) @safe pure nothrow @nogc
{
    ubyte[n] bytes;
    auto r = decodeNix32(text, bytes[]);
    if (r.hasError)
        return parseErr!(ubyte[n])(r.error);
    return parseOk(bytes);
}

/// A hash of the wrong length, or with a character outside the alphabet, is refused.
@("content_addressing.nix_base32.parseNix32.rejects")
@safe pure nothrow @nogc
unittest
{
    static immutable ubyte[20] digest = [
        0x8a, 0x12, 0x32, 0x15, 0x22, 0xfd, 0x91, 0xef, 0xbd, 0x60,
        0xeb, 0xb2, 0x48, 0x1a, 0xf8, 0x85, 0x80, 0xf6, 0x16, 0x00,
    ];
    assert(parseNix32!20("00bgd045z0d4icpbc2yyz4gx48ak44la").value == digest);

    const short_ = parseNix32!20("00bgd045z0d4icpbc2yy");
    assert(short_.error.code == ParseErrorCode.widthMismatch && short_.error.offset == 20);
    assert(parseNix32!32("00bgd045z0d4icpbc2yyz4gx48ak44la").error.code == ParseErrorCode.widthMismatch);

    // `u` is not in the alphabet.
    const bad = parseNix32!20("00bgd045z0d4icpbc2yyz4gx48aku4la");
    assert(bad.error.code == ParseErrorCode.unexpectedCharacter && bad.error.offset == 28);
    assert(parseNix32!20("00BGD045Z0D4ICPBC2YYZ4GX48AK44LA").error.code
        == ParseErrorCode.unexpectedCharacter, "the alphabet is lower case");
}

/// Every 32-byte value that encodes decodes back to itself.
@("content_addressing.nix_base32.parseNix32.roundTripsEveryByte")
@safe pure nothrow @nogc
unittest
{
    foreach (seed; 0 .. 256)
    {
        ubyte[32] digest;
        foreach (i, ref b; digest)
            b = cast(ubyte)(seed * 31 + i * 97 + (i >> 1) * seed);
        assert(parseNix32!32(toNix32(digest)[]).value == digest);

        ubyte[20] hash = digest[0 .. 20];
        assert(parseNix32!20(toNix32(hash)[]).value == hash);
    }
}

private:

/// The 5-bit group `g` of `bytes`, counted from the least significant.
uint group(scope const(ubyte)[] bytes, size_t g) @safe pure nothrow @nogc
{
    const b = g * 5;
    const i = b / 8, j = b % 8;
    uint c = bytes[i] >> j;
    if (i + 1 < bytes.length)
        c |= bytes[i + 1] << (8 - j);
    return c & 0x1f;
}

/// Each character's value in the alphabet, or -1.
static immutable byte[256] decodeTable = () {
    byte[256] t = -1;
    foreach (i, c; nix32Alphabet)
        t[c] = cast(byte) i;
    return t;
}();

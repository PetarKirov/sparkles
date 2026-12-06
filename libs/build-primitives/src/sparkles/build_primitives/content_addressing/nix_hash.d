/**
Nix's typed hashes and content addresses (CPD15), as narinfo files carry
them: `NarHash: sha256:<nix32>`, `CA: fixed:r:sha256:<nix32>`.

A hash is `<algorithm>:<digest>` with the digest in base-16, Nix's base-32
or base-64, told apart by length as Nix's `Hash::parseAnyPrefixed` does, or
an SRI hash, `<algorithm>-<base-64>`. It renders as Nix writes it,
`<algorithm>:<nix32>`.
*/
module sparkles.build_primitives.content_addressing.nix_hash;

import sparkles.base.expected : Expected, err, ok;
import sparkles.base.text.errors : NoGcHook;

import sparkles.build_primitives.content_addressing.nix_base32 : decodeNix32, encodeNix32, nix32Length;

/// One hash in each of the forms Nix reads, all naming the same digest.
@("content_addressing.nix_hash.forms")
@safe pure nothrow @nogc
unittest
{
    const nix32 = parseNixHash("sha256:0k8cwb9i02mp6zi35ip898zwnd16xj89mbipw1fvrklpd9qmm7xv").value;
    const sri = parseNixHash("sha256-u59acWqXzrxd4DeumpDsJjTLP0roxjLiN7cKENPiDE0=").value;
    const hex = parseNixHash("sha256:bb9f5a716a97cebc5de037ae9a90ec2634cb3f4ae8c632e237b70a10d3e20c4d").value;
    const b64 = parseNixHash("sha256:u59acWqXzrxd4DeumpDsJjTLP0roxjLiN7cKENPiDE0=").value;
    assert(nix32 == sri && nix32 == hex && nix32 == b64);
    assert(nix32.algorithm == HashAlgorithm.sha256 && nix32.digest.length == 32);
}

/// A hash algorithm Nix names.
enum HashAlgorithm : ubyte
{
    md5,
    sha1,
    sha256,
    sha512,
    blake3,
}

/// The name Nix gives `algorithm`: `sha256`, …
string algorithmName(HashAlgorithm algorithm) @safe pure nothrow @nogc
{
    final switch (algorithm)
    {
        case HashAlgorithm.md5: return "md5";
        case HashAlgorithm.sha1: return "sha1";
        case HashAlgorithm.sha256: return "sha256";
        case HashAlgorithm.sha512: return "sha512";
        case HashAlgorithm.blake3: return "blake3";
    }
}

/// The length in bytes of a digest of `algorithm`.
size_t digestLength(HashAlgorithm algorithm) @safe pure nothrow @nogc
{
    final switch (algorithm)
    {
        case HashAlgorithm.md5: return 16;
        case HashAlgorithm.sha1: return 20;
        case HashAlgorithm.sha256: return 32;
        case HashAlgorithm.sha512: return 64;
        case HashAlgorithm.blake3: return 32;
    }
}

/// A digest and the algorithm that made it.
struct NixHash
{
    /// The algorithm.
    HashAlgorithm algorithm;
    /// The digest, in its first `digestLength(algorithm)` bytes.
    ubyte[64] bytes;

    /// The digest.
    const(ubyte)[] digest() const return @safe pure nothrow @nogc => bytes[0 .. digestLength(algorithm)];

    /// Writes `<algorithm>:<nix32>`, as Nix renders a hash in a narinfo.
    void toString(Writer)(ref Writer w) const
    {
        import std.range.primitives : put;

        put(w, algorithmName(algorithm));
        put(w, ':');
        encodeNix32(w, digest);
    }
}

/// A hash renders with its algorithm and in Nix's base-32.
@("content_addressing.nix_hash.NixHash.toString")
@safe pure nothrow @nogc
unittest
{
    import sparkles.base.buffer : checkToString;

    checkToString(parseNixHash("sha1:5cba3c77236ae4f9650270a27fbad375551fa60a").value,
        "sha1:1ak1ymbmsfx7z8kh09jzkr3a4dvkrfjw");
}

/// A hash, or why it is not one.
alias NixHashExpected = Expected!(NixHash, string, NoGcHook);

/**
Parses `<algorithm>:<digest>` (base-16, Nix's base-32 or base-64, by
length) or `<algorithm>-<base-64>`, as Nix's `Hash::parseAnyPrefixed` does.
*/
NixHashExpected parseNixHash(scope const(char)[] text) @safe pure nothrow @nogc
{
    size_t sep = 0;
    while (sep < text.length && text[sep] != ':' && text[sep] != '-')
        sep++;
    if (sep == text.length)
        return err!(NixHash, NoGcHook)("a hash names its algorithm: `<algorithm>:<digest>`");
    NixHash hash;
    if (!parseAlgorithm(text[0 .. sep], hash.algorithm))
        return err!(NixHash, NoGcHook)("an unknown hash algorithm");
    const sri = text[sep] == '-';
    const digest = text[sep + 1 .. $];
    const n = digestLength(hash.algorithm);
    auto output = hash.bytes[0 .. n];

    if (!sri && digest.length == 2 * n)
        return decodeHex(digest, output) ? ok!(string, NoGcHook)(hash)
            : err!(NixHash, NoGcHook)("a base-16 digest holds only hexadecimal digits");
    if (!sri && digest.length == nix32Length(n))
        return !decodeNix32(digest, output).hasError ? ok!(string, NoGcHook)(hash)
            : err!(NixHash, NoGcHook)("a base-32 digest holds only Nix's base-32 alphabet");
    if (digest.length == (n + 2) / 3 * 4)
        return decodeBase64Exactly(digest, output) ? ok!(string, NoGcHook)(hash)
            : err!(NixHash, NoGcHook)("a base-64 digest is not valid base-64");
    return err!(NixHash, NoGcHook)("a digest of the wrong length for its algorithm");
}

/// Malformed hashes are refused, saying why.
@("content_addressing.nix_hash.parseNixHash.rejects")
@safe pure nothrow @nogc
unittest
{
    assert(parseNixHash("0k8cwb9i02mp6zi35ip898zwnd16xj89mbipw1fvrklpd9qmm7xv").hasError, "no algorithm");
    assert(parseNixHash("sha3:0k8cwb9i02mp6zi35ip898zwnd16xj89mbipw1fvrklpd9qmm7xv").hasError);
    assert(parseNixHash("sha256:0k8cwb9i02mp6zi35ip898zwnd16xj89mbipw1fvrklpd9qmm7x").hasError, "short");
    assert(parseNixHash("sha256:0k8cwb9i02mp6zi35ip898zwnd16xj89mbipw1fvrklpd9qmm7xe").hasError, "`e`");
    assert(parseNixHash("sha256-0k8cwb9i02mp6zi35ip898zwnd16xj89mbipw1fvrklpd9qmm7xv").hasError,
        "an SRI digest is base-64");
    assert(parseNixHash("sha256:zz9f5a716a97cebc5de037ae9a90ec2634cb3f4ae8c632e237b70a10f3e20c4d").hasError);
    assert(parseNixHash("sha256:u59acWqXzrxd4DeumpDsJjTLP0roxjLiN7cKENPiDE!=").hasError);
    assert(parseNixHash("md5:00000000000000000000000000").hasValue);
}

/// How a content-addressed path's hash covers it.
enum ContentAddressMethod : ubyte
{
    text,      /// `text:`: a flat file with references to other paths (`builtins.toFile`, `.drv`).
    flat,      /// `fixed:`: the file's own bytes.
    nar,       /// `fixed:r:`: the NAR serialisation.
    git,       /// `fixed:git:`: the git object hash.
}

/// The content address of a path: a narinfo's `CA`.
struct ContentAddress
{
    /// What the hash covers.
    ContentAddressMethod method;
    /// The hash.
    NixHash hash;

    /// Writes the address as Nix renders it: `fixed:r:sha256:<nix32>`.
    void toString(Writer)(ref Writer w) const
    {
        import std.range.primitives : put;

        final switch (method)
        {
            case ContentAddressMethod.text: put(w, "text:"); break;
            case ContentAddressMethod.flat: put(w, "fixed:"); break;
            case ContentAddressMethod.nar: put(w, "fixed:r:"); break;
            case ContentAddressMethod.git: put(w, "fixed:git:"); break;
        }
        hash.toString(w);
    }
}

/// A content address, or why it is not one.
alias ContentAddressExpected = Expected!(ContentAddress, string, NoGcHook);

/// Parses a content address, as Nix's `ContentAddress::parse` does.
ContentAddressExpected parseContentAddress(scope const(char)[] text) @safe pure nothrow @nogc
{
    ContentAddress ca;
    if (skipPrefix(text, "text:"))
        ca.method = ContentAddressMethod.text;
    else if (skipPrefix(text, "fixed:"))
        ca.method = skipPrefix(text, "r:") ? ContentAddressMethod.nar
            : skipPrefix(text, "git:") ? ContentAddressMethod.git
            : ContentAddressMethod.flat;
    else
        return err!(ContentAddress, NoGcHook)("a content address starts with `text:` or `fixed:`");
    auto hash = parseNixHash(text);
    if (hash.hasError)
        return err!(ContentAddress, NoGcHook)(hash.error);
    if (ca.method == ContentAddressMethod.text && hash.value.algorithm != HashAlgorithm.sha256)
        return err!(ContentAddress, NoGcHook)("a `text:` content address is SHA-256");
    ca.hash = hash.value;
    return ok!(string, NoGcHook)(ca);
}

/// Each method parses, and renders back as Nix wrote it.
@("content_addressing.nix_hash.parseContentAddress")
@safe pure nothrow @nogc
unittest
{
    import sparkles.base.buffer : checkToString;

    static immutable texts = [
        "fixed:r:sha256:0f7vjd1w00ld6q6hm1vs2bcjbvkn15vcjb5adf0aixdqnzx418jl",
        "fixed:sha256:1aqq1379syjckf0wdn9vs6wfbapnj9zfikhiykf29k4jq9nrk6js",
        "fixed:r:sha1:1ak1ymbmsfx7z8kh09jzkr3a4dvkrfjw",
        "fixed:git:sha1:1ak1ymbmsfx7z8kh09jzkr3a4dvkrfjw",
        "text:sha256:1aqq1379syjckf0wdn9vs6wfbapnj9zfikhiykf29k4jq9nrk6js",
    ];
    foreach (text; texts)
        checkToString(parseContentAddress(text).value, text);

    assert(parseContentAddress("fixed:r:sha1:1ak1ymbmsfx7z8kh09jzkr3a4dvkrfjw").value.method
        == ContentAddressMethod.nar);
    assert(parseContentAddress("text:sha1:1ak1ymbmsfx7z8kh09jzkr3a4dvkrfjw").hasError);
    assert(parseContentAddress("sha256:1aqq1379syjckf0wdn9vs6wfbapnj9zfikhiykf29k4jq9nrk6js").hasError);
    assert(parseContentAddress("fixed:r:").hasError);
}

private:

bool parseAlgorithm(scope const(char)[] name, out HashAlgorithm algorithm) @safe pure nothrow @nogc
{
    import std.traits : EnumMembers;

    static foreach (a; EnumMembers!HashAlgorithm)
        if (name == algorithmName(a))
        {
            algorithm = a;
            return true;
        }
    return false;
}

/// Whether `text` starts with `prefix`, advancing past it when it does.
bool skipPrefix(ref scope const(char)[] text, string prefix) @safe pure nothrow @nogc
{
    if (text.length < prefix.length || text[0 .. prefix.length] != prefix)
        return false;
    text = text[prefix.length .. $];
    return true;
}

bool decodeHex(scope const(char)[] text, scope ubyte[] output) @safe pure nothrow @nogc
{
    static int nibble(char c) @safe pure nothrow @nogc
        => c >= '0' && c <= '9' ? c - '0'
        : c >= 'a' && c <= 'f' ? c - 'a' + 10
        : c >= 'A' && c <= 'F' ? c - 'A' + 10
        : -1;

    foreach (i, ref b; output)
    {
        const hi = nibble(text[2 * i]), lo = nibble(text[2 * i + 1]);
        if (hi < 0 || lo < 0)
            return false;
        b = cast(ubyte)(hi << 4 | lo);
    }
    return true;
}

bool decodeBase64Exactly(scope const(char)[] text, scope ubyte[] output) @safe pure nothrow @nogc
{
    import sparkles.base.text.base_codecs : decodeBase64;

    static struct Sink
    {
        ubyte[] rest;
        bool overflowed;

        void put(ubyte b) @safe pure nothrow @nogc
        {
            if (rest.length == 0)
            {
                overflowed = true;
                return;
            }
            rest[0] = b;
            rest = rest[1 .. $];
        }
    }

    auto sink = Sink(output);
    const written = decodeBase64(sink, text);
    return written.hasValue && !sink.overflowed && sink.rest.length == 0;
}

/**
The Nix store path a tree would be copied to (CAP1, CAP2): the path
`builtins.path`, `nix-store --add` and `lib.fileset.toSource` give a tree
with no references, computed from its `NarHash` and a store name.

The path is `<store>/<hash>-<name>`, where `<hash>` is Nix's base-32 of a
20-byte digest: SHA-256 over `source:sha256:<NarHash in hex>:<store>:<name>`,
folded to 20 bytes by XOR. `nix-store --print-fixed-path --recursive` is
the oracle (`content_addressing.store_path.printFixedPath`).

$(LREF parseStorePath) reads a store path back (CPD15): the absolute
`<store>/<hash>-<name>`, the basename `<hash>-<name>` a narinfo's
`References` and `Deriver` hold, or a path inside a store path
($(LREF parseStorePathPrefix)), into its 20-byte digest and its name, with
the checks Nix's `StorePath` makes. Modelled on Snix's `nix-compat`
`store_path` (commit 3d654fce02a83feb1a7f09451cd4bc2574203c74), whose cases
the tests port.
*/
module sparkles.build_primitives.content_addressing.store_path;

import std.digest.sha : sha256Of;

import sparkles.base.expected : Expected, err, ok;
import sparkles.base.text.errors : NoGcHook;

import sparkles.build_primitives.content_addressing.nix_base32 : parseNix32, toNix32;

/// Nix's default store directory.
enum string defaultStoreDir = "/nix/store";

/// The store name `lib.fileset.toSource` gives what it copies.
enum string defaultStoreName = "source";

/// The longest store name Nix accepts.
enum size_t maxStoreNameLength = 211;

/// A store path, or why Nix would refuse its name.
alias StorePathExpected = Expected!(string, string, NoGcHook);

/**
The store path of a tree whose NAR has SHA-256 `narSha256`, under `name` in
the store `storeDir` (CAP1). Fails, saying why, for a name Nix refuses
(CAP2).
*/
StorePathExpected nixStorePath(in ubyte[32] narSha256, scope const(char)[] name,
    scope const(char)[] storeDir = defaultStoreDir) @safe pure
{
    import std.digest : LetterCase, toHexString;

    if (string why = storeNameProblem(name))
        return err!(string, NoGcHook)(why);
    const hex = toHexString!(LetterCase.lower)(narSha256);
    const digest = sha256Of("source:sha256:" ~ hex[] ~ ":" ~ storeDir ~ ":" ~ name);
    ubyte[20] folded;
    foreach (i, b; digest)
        folded[i % 20] ^= b;
    return ok!(string, NoGcHook)((storeDir ~ "/" ~ toNix32(folded)[] ~ "-" ~ name).idup);
}

/// Why Nix refuses `name` as a store name, or `null` (CAP2).
string storeNameProblem(scope const(char)[] name) @safe pure nothrow @nogc
{
    if (name.length == 0)
        return "a store name must not be empty";
    if (name.length > maxStoreNameLength)
        return "a store name is at most 211 bytes";
    if (name == "." || name == "..")
        return "a store name must not be `.` or `..`";
    if (name.length >= 2 && name[0 .. 2] == ".-" || name.length >= 3 && name[0 .. 3] == "..-")
        return "a store name's first dash-separated part must not be `.` or `..`";
    foreach (c; name)
    {
        const ok = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')
            || c == '+' || c == '-' || c == '.' || c == '_' || c == '?' || c == '=';
        if (!ok)
            return "a store name holds only letters, digits and `+-._?=`";
    }
    return null;
}

/// A directory holding one file `a` with `hi`, as `nix-store
/// --print-fixed-path --recursive sha256` names it.
@("content_addressing.store_path.CAP1.vector")
@safe pure unittest
{
    static immutable ubyte[32] nar = [
        0x9c, 0x8c, 0xe2, 0x1f, 0x90, 0x30, 0x58, 0x6f, 0x74, 0x4b, 0xac, 0x93, 0x23, 0x4e, 0x1d, 0x13,
        0x53, 0xc7, 0x18, 0xd1, 0x0e, 0xd1, 0x27, 0x6b, 0x20, 0x51, 0xe5, 0x7b, 0x3e, 0xe4, 0xdb, 0x87,
    ];
    const p = nixStorePath(nar, "source");
    assert(p.hasValue && p.value == "/nix/store/30hx62n8wkglnwb3050aazhzcjy1i0sw-source", p.value);
}

/// The names Nix refuses are refused, and the ones it accepts accepted (CAP2).
@("content_addressing.store_path.CAP2.names")
@safe pure unittest
{
    ubyte[32] nar;
    char[212] long_ = 'a';
    foreach (bad; ["", ".", "..", "a b", "a/b", "é", long_[].idup])
        assert(nixStorePath(nar, bad).hasError, bad);
    foreach (bad; [".-a", "..-a"])
        assert(nixStorePath(nar, bad).hasError, bad);
    foreach (good; [".a", "..a", ".gitignore", "a.-", "source", "a+-._?=", long_[0 .. 211].idup])
        assert(nixStorePath(nar, good).hasValue, good);
}

/// The length of a store path's hash part, in characters.
enum size_t storePathHashLength = 32;

/// The length of a store path's digest, in bytes.
enum size_t storePathDigestLength = 20;

/**
A store path: its digest and its name, without the store directory. The
basename is `<toNix32(digest)>-<name>`.
*/
struct StorePath
{
    /// The 20-byte digest the hash part encodes.
    ubyte[storePathDigestLength] digest;
    /// The name after the hash part's dash; Nix's checks hold for it.
    string name;

    /// The hash part: the digest in Nix's base-32.
    char[storePathHashLength] hashPart() const @safe pure nothrow @nogc => toNix32(digest);

    /// Writes the basename, `<hash>-<name>`.
    void toString(Writer)(ref Writer w) const
    {
        import std.range.primitives : put;

        put(w, hashPart[]);
        put(w, '-');
        put(w, name);
    }

    /// The absolute path in the store `storeDir`.
    string absolutePath(scope const(char)[] storeDir = defaultStoreDir) const @safe pure nothrow
        => storeDir ~ "/" ~ hashPart[] ~ "-" ~ name;
}

/// A store path, or why Nix would refuse it.
alias ParsedStorePathExpected = Expected!(StorePath, string, NoGcHook);

/**
Parses the basename `<hash>-<name>`: a hash part of 32 characters in Nix's
base-32, a dash, and a name $(LREF storeNameProblem) accepts. The name is
a slice of `baseName`.
*/
ParsedStorePathExpected parseStorePathBaseName(string baseName) @safe pure nothrow @nogc
{
    if (baseName.length < storePathHashLength + 1)
        return err!(StorePath, NoGcHook)("a store path basename is a 32-character hash, a dash and a name");
    if (baseName[storePathHashLength] != '-')
        return err!(StorePath, NoGcHook)("a store path's hash part is followed by a dash");
    auto digest = parseNix32!storePathDigestLength(baseName[0 .. storePathHashLength]);
    if (digest.hasError)
        return err!(StorePath, NoGcHook)("a store path's hash part is in Nix's base-32");
    const name = baseName[storePathHashLength + 1 .. $];
    if (string why = storeNameProblem(name))
        return err!(StorePath, NoGcHook)(why);
    return ok!(string, NoGcHook)(StorePath(digest.value, name));
}

/// Snix's store path cases.
@("content_addressing.store_path.parseStorePathBaseName.snixCases")
@safe pure nothrow @nogc
unittest
{
    static immutable ubyte[20] digest = [
        0x8a, 0x12, 0x32, 0x15, 0x22, 0xfd, 0x91, 0xef, 0xbd, 0x60,
        0xeb, 0xb2, 0x48, 0x1a, 0xf8, 0x85, 0x80, 0xf6, 0x16, 0x00,
    ];
    const p = parseStorePathBaseName("00bgd045z0d4icpbc2yyz4gx48ak44la-net-tools-1.60_p20170221182432").value;
    assert(p.digest == digest && p.name == "net-tools-1.60_p20170221182432");
    assert(p.hashPart == "00bgd045z0d4icpbc2yyz4gx48ak44la");

    // Nix 2.4 let `nix-store --add` accept a name starting with a dot.
    assert(parseStorePathBaseName("fli4bwscgna7lpm7v5xgnjxrxh0yc7ra-.gitignore").hasValue);

    static immutable refused = [
        "00bgd045z0d4icpbc2yy-",                                              // empty name
        "00bgd045z0d4icpbc2yyz4gx48ak44la-",                                  // empty name
        "00bgd045z0d4icpbc2yy-net-tools-1.60_p20170221182432",                // hash too short
        "00bgd045z0d4icpbc2yyz4gx48aku4la-net-tools-1.60_p20170221182432",    // `u`
        "00bgd045z0d4icpbc2yyz4gx48ak44la-net-tools-1.60_p20170221182432/bin/arp",
        "00bgd045z0d4icpbc2yyz4gx48ak44lanet-tools-1.60_p20170221182432",     // no dash
        "00bgd045z0d4icpbc2yyz4gx48ak44la-..",
    ];
    foreach (s; refused)
        assert(parseStorePathBaseName(s).hasError, s);
}

/// A name over 211 bytes is refused.
@("content_addressing.store_path.parseStorePathBaseName.excessiveLength")
@safe pure nothrow
unittest
{
    char[211] name = 'a';
    const prefix = "00bgd045z0d4icpbc2yyz4gx48ak44la-";
    assert(parseStorePathBaseName(prefix ~ name[].idup).hasValue);
    assert(parseStorePathBaseName(prefix ~ name[].idup ~ "a").hasError);
}

/// A store path and what follows it inside the path.
struct StorePathPrefix
{
    /// The store path.
    StorePath storePath;
    /// What follows the store path's `/`, possibly empty: `bin/arp`.
    string rest;
}

/// A store path prefix, or why Nix would refuse it.
alias StorePathPrefixExpected = Expected!(StorePathPrefix, string, NoGcHook);

/**
Parses `<storeDir>/<hash>-<name>[/<rest>]`: a path inside a store path, or
the store path itself.
*/
StorePathPrefixExpected parseStorePathPrefix(string path, scope const(char)[] storeDir = defaultStoreDir)
    @safe pure nothrow @nogc
{
    if (path.length <= storeDir.length || path[0 .. storeDir.length] != storeDir || path[storeDir.length] != '/')
        return err!(StorePathPrefix, NoGcHook)("a store path is in the store directory");
    const rest = path[storeDir.length + 1 .. $];
    size_t slash = 0;
    while (slash < rest.length && rest[slash] != '/')
        slash++;
    auto storePath = parseStorePathBaseName(rest[0 .. slash]);
    if (storePath.hasError)
        return err!(StorePathPrefix, NoGcHook)(storePath.error);
    const inside = slash < rest.length ? rest[slash + 1 .. $] : null;
    return ok!(string, NoGcHook)(StorePathPrefix(storePath.value, inside));
}

/// Snix's cases: the store path and what follows it.
@("content_addressing.store_path.parseStorePathPrefix.snixCases")
@safe pure nothrow @nogc
unittest
{
    enum base = "/nix/store/00bgd045z0d4icpbc2yyz4gx48ak44la-net-tools-1.60_p20170221182432";
    static immutable string[2][4] cases = [
        [base, ""], [base ~ "/", ""], [base ~ "/bin/arp", "bin/arp"], [base ~ "/bin/arp/", "bin/arp/"],
    ];
    foreach (c; cases)
    {
        const p = parseStorePathPrefix(c[0]).value;
        assert(p.storePath.name == "net-tools-1.60_p20170221182432" && p.rest == c[1], c[0]);
    }
    assert(parseStorePathPrefix("/nix/store/").hasError);
    assert(parseStorePathPrefix("/nix/store/foo").hasError);
    assert(parseStorePathPrefix("/nix/storefoo/00bgd045z0d4icpbc2yyz4gx48ak44la-a").hasError);
    assert(parseStorePathPrefix("00bgd045z0d4icpbc2yyz4gx48ak44la-net-tools-1.60_p20170221182432").hasError);
    assert(parseStorePathPrefix("/gnu/store/00bgd045z0d4icpbc2yyz4gx48ak44la-a", "/gnu/store").hasValue);
}

/**
Parses the absolute store path `<storeDir>/<hash>-<name>`, nothing inside
it.
*/
ParsedStorePathExpected parseStorePath(string path, scope const(char)[] storeDir = defaultStoreDir)
    @safe pure nothrow @nogc
{
    auto prefix = parseStorePathPrefix(path, storeDir);
    if (prefix.hasError)
        return err!(StorePath, NoGcHook)(prefix.error);
    if (prefix.value.rest.length || path[$ - 1] == '/')
        return err!(StorePath, NoGcHook)("a store path names no path inside it");
    return ok!(string, NoGcHook)(prefix.value.storePath);
}

/// An absolute store path parses, and prints back as it was.
@("content_addressing.store_path.parseStorePath.absolute")
@safe pure nothrow
unittest
{
    enum path = "/nix/store/00bgd045z0d4icpbc2yyz4gx48ak44la-net-tools-1.60_p20170221182432";
    const p = parseStorePath(path).value;
    assert(p == parseStorePathBaseName(path["/nix/store/".length .. $]).value);
    assert(p.absolutePath == path);
    assert(parseStorePath(path ~ "/bin/arp").hasError);
    assert(parseStorePath(path ~ "/").hasError);
    assert(parseStorePath("foobar-123").hasError);
}

/// A store path prints as its basename.
@("content_addressing.store_path.StorePath.toString")
@safe pure nothrow @nogc
unittest
{
    import sparkles.base.buffer : checkToString;

    checkToString(parseStorePathBaseName("00bgd045z0d4icpbc2yyz4gx48ak44la-net-tools").value,
        "00bgd045z0d4icpbc2yyz4gx48ak44la-net-tools");
}

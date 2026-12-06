/**
Narinfo files (CPD15): what a binary cache says about a store path, served
at `<cache>/<hash part>.narinfo`.

A narinfo is `Key: value` lines. $(LREF parseNarInfo) reads every field
Nix writes (`StorePath`, `URL`, `Compression`, `FileHash`, `FileSize`,
`NarHash`, `NarSize`, `References`, `Deriver`, `Sig`, `CA`) and `System`,
which older tools wrote; any other key is kept, in order, and otherwise
ignored. It fails, naming the line, on a malformed line or value and on a
field given twice, and, as Nix does, without a `StorePath`, a `NarHash`, a
`URL`, or a `NarSize` above zero. $(LREF NarInfo.toString) writes it back
as Nix's `NarInfo::to_string` does.

Modelled on Snix's `nix-compat` `narinfo` (commit
3d654fce02a83feb1a7f09451cd4bc2574203c74), whose cases the tests port; the
oracle is `nix path-info --json` for the narinfo fixtures under
`test/data/narinfo/`.
*/
module sparkles.build_primitives.content_addressing.narinfo;

import std.typecons : Nullable;

import sparkles.base.expected : Expected, err, ok;

import sparkles.build_primitives.content_addressing.nix_hash :
    ContentAddress, HashAlgorithm, NixHash, parseContentAddress, parseNixHash;
import sparkles.build_primitives.content_addressing.store_path :
    StorePath, defaultStoreDir, parseStorePath, parseStorePathBaseName;

/// A narinfo as cache.nixos.org serves it.
@("content_addressing.narinfo.parseNarInfo.hello")
@safe pure
unittest
{
    const text = "StorePath: /nix/store/18bbdvag5v2f3d4y37pdbkzvh7s71cw4-hello-2.12.2\n"
        ~ "URL: nar/06pvw92pavva86lsmnshlavij031fq8j4r6ffnalc85b86xpg87q.nar.xz\n"
        ~ "Compression: xz\n"
        ~ "FileHash: sha256:06pvw92pavva86lsmnshlavij031fq8j4r6ffnalc85b86xpg87q\n"
        ~ "FileSize: 57592\n"
        ~ "NarHash: sha256:0k8cwb9i02mp6zi35ip898zwnd16xj89mbipw1fvrklpd9qmm7xv\n"
        ~ "NarSize: 274568\n"
        ~ "References: 18bbdvag5v2f3d4y37pdbkzvh7s71cw4-hello-2.12.2 7nbi22pcc92y2fqbkyp7h3srvvklmckb-glibc-2.40-224\n"
        ~ "Deriver: 8550ijfw8imvqnky30gwdvwlidq3g42b-hello-2.12.2.drv\n"
        ~ "Sig: cache.nixos.org-1:J7sRMSF390KtgHAfn7duSeE9LpOTaeD4rb5Q2mXa6lQDYZ9rNLpnynBiPG6RbtMXltUDywrE3jO+8rRCw8yABg==\n";
    const info = parseNarInfo(text).value;
    assert(info.storePath.name == "hello-2.12.2");
    assert(info.url == "nar/06pvw92pavva86lsmnshlavij031fq8j4r6ffnalc85b86xpg87q.nar.xz");
    assert(info.compression == "xz" && info.fileSize.get == 57592 && info.narSize == 274568);
    assert(info.references.length == 2 && info.references[1].hashPart == "7nbi22pcc92y2fqbkyp7h3srvvklmckb");
    assert(info.deriver.get.name == "hello-2.12.2.drv");
    assert(info.signatures.length == 1 && info.signatures[0].keyName == "cache.nixos.org-1");
    assert(info.ca.isNull && info.system is null);
    assert(renderNarInfo(info) == text, "it writes back as Nix wrote it");
}

/// A key and value the parser does not know, kept as the file had them.
struct NarInfoField
{
    string key;   /// The key, before the `: `.
    string value; /// The value, after it.
}

/// A `Sig` line: an Ed25519 signature over the path's fingerprint.
struct NarInfoSignature
{
    /// The name of the key that signed, `cache.nixos.org-1`.
    string keyName;
    /// The signature.
    ubyte[64] bytes;

    /// Writes `<key name>:<base-64>`, as the narinfo has it.
    void toString(Writer)(ref Writer w) const
    {
        import std.range.primitives : put;

        import sparkles.base.text.base_codecs : encodeBase64;

        put(w, keyName);
        put(w, ':');
        encodeBase64(w, bytes[]);
    }
}

/// What a narinfo says about a store path.
struct NarInfo
{
    /// `StorePath`: the path described.
    StorePath storePath;
    /// `URL`: the file holding the (compressed) NAR, relative to the cache.
    string url;
    /// `Compression`: how that file is compressed; `none`, or Nix's default, `bzip2`.
    string compression = "bzip2";
    /// `FileHash`: the hash of that file.
    Nullable!NixHash fileHash;
    /// `FileSize`: its size in bytes.
    Nullable!ulong fileSize;
    /// `NarHash`: the hash of the NAR serialisation.
    NixHash narHash;
    /// `NarSize`: its size in bytes.
    ulong narSize;
    /// `References`: the store paths the path refers to.
    StorePath[] references;
    /// `Deriver`: the derivation that built the path, its name ending in `.drv`.
    Nullable!StorePath deriver;
    /// `System`: the deriver's system, which only older tools wrote; `null` when absent.
    string system;
    /// `Sig`: the signatures, in the file's order.
    NarInfoSignature[] signatures;
    /// `CA`: the content address of a content-addressed path.
    Nullable!ContentAddress ca;
    /// Every other key, in the file's order.
    NarInfoField[] unknownFields;

    /**
    Writes the narinfo as Nix's `NarInfo::to_string` does: hashes in Nix's
    base-32, `Compression` always, `System` after `Deriver`, and no unknown
    field.
    */
    void toString(Writer)(ref Writer w) const
    {
        import std.range.primitives : put;

        import sparkles.base.text.writers : writeInteger;

        void line(scope const(char)[] key)
        {
            put(w, key);
            put(w, ": ");
        }

        line("StorePath");
        put(w, storePath.absolutePath);
        line("\nURL");
        put(w, url);
        line("\nCompression");
        put(w, compression);
        if (!fileHash.isNull)
        {
            line("\nFileHash");
            fileHash.get.toString(w);
        }
        if (!fileSize.isNull)
        {
            line("\nFileSize");
            writeInteger(w, fileSize.get);
        }
        line("\nNarHash");
        narHash.toString(w);
        line("\nNarSize");
        writeInteger(w, narSize);
        line("\nReferences");
        foreach (i, r; references)
        {
            if (i)
                put(w, ' ');
            r.toString(w);
        }
        if (!deriver.isNull)
        {
            line("\nDeriver");
            deriver.get.toString(w);
        }
        if (system !is null)
        {
            line("\nSystem");
            put(w, system);
        }
        foreach (s; signatures)
        {
            line("\nSig");
            s.toString(w);
        }
        if (!ca.isNull)
        {
            line("\nCA");
            ca.get.toString(w);
        }
        put(w, '\n');
    }
}

/// A narinfo, or why it is not one (naming the line).
alias NarInfoExpected = Expected!(NarInfo, string);

/**
Parses the narinfo `text`, whose `StorePath` is in the store `storeDir`.
Strings in the result are slices of `text`.
*/
NarInfoExpected parseNarInfo(string text, scope const(char)[] storeDir = defaultStoreDir) @safe pure
{
    import std.conv : to;

    NarInfo info;
    uint seen;
    size_t lineNumber;
    string rest = text;
    while (rest.length)
    {
        lineNumber++;
        size_t eol = 0;
        while (eol < rest.length && rest[eol] != '\n')
            eol++;
        const line = rest[0 .. eol];
        rest = eol < rest.length ? rest[eol + 1 .. $] : null;

        string why = parseLine(info, seen, line, storeDir);
        if (why !is null)
            return err!NarInfo("line " ~ lineNumber.to!string ~ ": " ~ why);
    }
    if (!(seen & Field.storePath))
        return err!NarInfo("a narinfo names its StorePath");
    if (!(seen & Field.narHash))
        return err!NarInfo("a narinfo has a NarHash");
    if (!(seen & Field.narSize) || info.narSize == 0)
        return err!NarInfo("a narinfo has a NarSize above zero");
    if (!(seen & Field.url))
        return err!NarInfo("a narinfo has a URL");
    return ok(info);
}

/// Every field in a narinfo Nix wrote (Snix's `explicit_unknown_deriver` case, with `System` added).
@("content_addressing.narinfo.parseNarInfo.everyField")
@safe pure
unittest
{
    const text = "StorePath: /nix/store/00bgd045z0d4icpbc2yyz4gx48ak44la-net-tools-1.60_p20170221182432\n"
        ~ "URL: nar/1094wph9z4nwlgvsd53abfz8i117ykiv5dwnq9nnhz846s7xqd7d.nar.xz\n"
        ~ "Compression: xz\n"
        ~ "FileHash: sha256:1094wph9z4nwlgvsd53abfz8i117ykiv5dwnq9nnhz846s7xqd7d\n"
        ~ "FileSize: 114980\n"
        ~ "NarHash: sha256:0lxjvvpr59c2mdram7ympy5ay741f180kv3349hvfc3f8nrmbqf6\n"
        ~ "NarSize: 464152\n"
        ~ "References: 7gx4kiv5m0i7d7qkixq2cwzbr10lvxwc-glibc-2.27\n"
        ~ "Deriver: unknown-deriver\n"
        ~ "System: x86_64-linux\n"
        ~ "Sig: cache.nixos.org-1:sn5s/RrqEI+YG6/PjwdbPjcAC7rcta7sJU4mFOawGvJBLsWkyLtBrT2EuFt/LJjWkTZ+ZWOI9NTtjo/woMdvAg==\n"
        ~ "Sig: hydra.other.net-1:JXQ3Z/PXf0EZSFkFioa4FbyYpbbTbHlFBtZf4VqU0tuMTWzhMD7p9Q7acJjLn3jofOtilAAwRILKIfVuyrbjAA==\n"
        ~ "CA: fixed:r:sha1:1ak1ymbmsfx7z8kh09jzkr3a4dvkrfjw\n";
    const info = parseNarInfo(text).value;
    assert(info.deriver.isNull, "`unknown-deriver` is no deriver");
    assert(info.system == "x86_64-linux");
    assert(info.signatures.length == 2 && info.signatures[1].keyName == "hydra.other.net-1");
    assert(info.ca.get.hash.algorithm == HashAlgorithm.sha1);
    // Nix drops `unknown-deriver` when it writes the narinfo back.
    import std.array : replace;
    assert(renderNarInfo(info) == text.replace("Deriver: unknown-deriver\n", ""));
}

/// Snix's format quirks: a hex `NarHash`, a hex `FileHash`, no `References`, no `Compression`.
@("content_addressing.narinfo.parseNarInfo.snixQuirks")
@safe pure
unittest
{
    enum head = "StorePath: /nix/store/0vpqfxbkx0ffrnhbws6g9qwhmliksz7f-perl-HTTP-Cookies-6.01\n"
        ~ "URL: nar/1rv1m9inydm1r4krw8hmwg1hs86d0nxddd1pbhihx7l7fycjvfk3.nar.xz\n";
    enum narSize = "NarSize: 45840\n";

    const hex = parseNarInfo(head ~ "Compression: xz\n"
        ~ "FileHash: sha256:89adb48876927a7d0f228749f10009a37787af99477470580e8dc225466247fc\n"
        ~ "NarHash: sha256:60adfd293a4d81ad7cd7e47263cbb3fc846309ef91b154a08ba672b558f94ff3\n" ~ narSize).value;
    assert(hex.narHash.digest[0 .. 4] == [0x60, 0xad, 0xfd, 0x29]);
    assert(hex.fileHash.get.digest[0 .. 4] == [0x89, 0xad, 0xb4, 0x88]);
    assert(hex.references.length == 0, "harmonia writes no References");
    assert(hex.compression == "xz");

    const noCompression = parseNarInfo(head
        ~ "NarHash: sha256:0lxjvvpr59c2mdram7ympy5ay741f180kv3349hvfc3f8nrmbqf6\n" ~ narSize).value;
    assert(noCompression.compression == "bzip2", "Nix's default");
    assert(noCompression.fileHash.isNull && noCompression.fileSize.isNull);
}

/// References in any order, as old cache.nixos.org paths have them (Snix's `references_out_of_order`).
@("content_addressing.narinfo.parseNarInfo.referencesOutOfOrder")
@safe pure
unittest
{
    const text = "StorePath: /nix/store/xi429w4ddvb1r77978hm7jfb2jsn559r-gcc-3.4.6\n"
        ~ "URL: nar/1hr09cgkyw1hcsfkv5qp5jlpmf2mqrkrqs3xj5zklq9c1h9544ff.nar.bz2\n"
        ~ "Compression: bzip2\n"
        ~ "FileHash: sha256:1hr09cgkyw1hcsfkv5qp5jlpmf2mqrkrqs3xj5zklq9c1h9544ff\n"
        ~ "FileSize: 4006\n"
        ~ "NarHash: sha256:0ik9mpqxpd9hv325hdblj2nawqj5w7951qdyy8ikxgwr6fq7m11c\n"
        ~ "NarSize: 21264\n"
        ~ "References: a8922c0h87iilxzzvwn2hmv8x210aqb9-glibc-2.7 7w2acjgalb0cm7b3bg8yswza4l7iil9y-binutils-2.18 "
        ~ "mm631h09mj964hm9q04l5fd8vw12j1mm-bash-3.2-p39 nx2zs2qd6snfcpzw4a0jnh26z9m0yihz-gcc-3.4.6 "
        ~ "xi429w4ddvb1r77978hm7jfb2jsn559r-gcc-3.4.6\n"
        ~ "Deriver: 2dzpn70c1hawczwhg9aavqk18zp9zsva-gcc-3.4.6.drv\n"
        ~ "Sig: cache.nixos.org-1:o1DTsjCz0PofLJ216P2RBuSulI8BAb6zHxWE4N+tzlcELk5Uk/GO2SCxWTRN5wJutLZZ+cHTMdWqOHF88KGQDg==\n";
    const info = parseNarInfo(text).value;
    assert(info.references.length == 5 && info.references[0].name == "glibc-2.7");
    assert(renderNarInfo(info) == text);
}

/// Unknown keys are kept, in order, and otherwise ignored.
@("content_addressing.narinfo.parseNarInfo.unknownKeys")
@safe pure
unittest
{
    const info = parseNarInfo("StorePath: /nix/store/00bgd045z0d4icpbc2yyz4gx48ak44la-a\n"
        ~ "X-Future: one\nURL: nar/a.nar\nNarHash: sha256:0lxjvvpr59c2mdram7ympy5ay741f180kv3349hvfc3f8nrmbqf6\n"
        ~ "NarSize: 1\nX-Future: two\nEmpty: \n").value;
    assert(info.unknownFields == [NarInfoField("X-Future", "one"), NarInfoField("X-Future", "two"),
        NarInfoField("Empty", "")]);
    assert(info.url == "nar/a.nar");
}

/// A missing `StorePath`, `NarHash`, `NarSize` or `URL` is an error, not a default.
@("content_addressing.narinfo.parseNarInfo.requiredFields")
@safe pure
unittest
{
    enum storePath = "StorePath: /nix/store/00bgd045z0d4icpbc2yyz4gx48ak44la-a\n";
    enum url = "URL: nar/a.nar\n";
    enum narHash = "NarHash: sha256:0lxjvvpr59c2mdram7ympy5ay741f180kv3349hvfc3f8nrmbqf6\n";
    enum narSize = "NarSize: 1\n";
    assert(parseNarInfo(storePath ~ url ~ narHash ~ narSize).hasValue);
    assert(parseNarInfo(url ~ narHash ~ narSize).error == "a narinfo names its StorePath");
    assert(parseNarInfo(storePath ~ url ~ narSize).error == "a narinfo has a NarHash");
    assert(parseNarInfo(storePath ~ url ~ narHash).error == "a narinfo has a NarSize above zero");
    assert(parseNarInfo(storePath ~ url ~ narHash ~ "NarSize: 0\n").error == "a narinfo has a NarSize above zero");
    assert(parseNarInfo(storePath ~ narHash ~ narSize).error == "a narinfo has a URL");
    assert(parseNarInfo("").hasError);
}

/// Malformed lines and values are refused, naming the line, never asserted on.
@("content_addressing.narinfo.parseNarInfo.malformed")
@safe pure
unittest
{
    import std.algorithm.searching : startsWith;

    enum storePath = "StorePath: /nix/store/00bgd045z0d4icpbc2yyz4gx48ak44la-a\n";
    enum good = "URL: nar/a.nar\nNarHash: sha256:0lxjvvpr59c2mdram7ympy5ay741f180kv3349hvfc3f8nrmbqf6\nNarSize: 1\n";
    static immutable string[] bad = [
        "no colon",
        "References:",                       // no space after the colon
        "",                                  // an empty line
        "StorePath: /nix/store/00bgd045z0d4icpbc2yyz4gx48ak44la-b",  // twice
        "URL: ",
        "Compression: ",
        "FileSize: 12a",
        "FileSize: -1",
        "FileSize: 99999999999999999999999",
        "NarSize: ",
        "FileHash: 1094wph9z4nwlgvsd53abfz8i117ykiv5dwnq9nnhz846s7xqd7d",
        "FileHash: sha256:1094wph9z4nwlgvsd53abfz8i117ykiv5dwnq9nnhz846s7xqd7",
        "References: 7gx4kiv5m0i7d7qkixq2cwzbr10lvxwc",
        "References: /nix/store/7gx4kiv5m0i7d7qkixq2cwzbr10lvxwc-glibc-2.27",
        "Deriver: 7gx4kiv5m0i7d7qkixq2cwzbr10lvxwe-glibc.drv",
        "Sig: cache.nixos.org-1",
        "Sig: :sn5s/RrqEI+YG6/PjwdbPjcAC7rcta7sJU4mFOawGvJBLsWkyLtBrT2EuFt/LJjWkTZ+ZWOI9NTtjo/woMdvAg==",
        "Sig: cache.nixos.org-1:c24=",
        "CA: sha256:1aqq1379syjckf0wdn9vs6wfbapnj9zfikhiykf29k4jq9nrk6js",
        "System: ",
    ];
    foreach (line; bad)
    {
        const r = parseNarInfo(storePath ~ line ~ "\n" ~ good);
        assert(r.hasError && r.error.startsWith("line 2: "), line);
    }
    assert(parseNarInfo("StorePath: /nix/store/a\n" ~ good).error.startsWith("line 1: "));
    assert(parseNarInfo("StorePath: /gnu/store/00bgd045z0d4icpbc2yyz4gx48ak44la-a\n" ~ good).hasError);
    assert(parseNarInfo("StorePath: /gnu/store/00bgd045z0d4icpbc2yyz4gx48ak44la-a\n" ~ good, "/gnu/store").hasValue);
}

/// The last line needs no newline.
@("content_addressing.narinfo.parseNarInfo.noFinalNewline")
@safe pure
unittest
{
    assert(parseNarInfo("StorePath: /nix/store/00bgd045z0d4icpbc2yyz4gx48ak44la-a\nURL: nar/a.nar\n"
        ~ "NarHash: sha256:0lxjvvpr59c2mdram7ympy5ay741f180kv3349hvfc3f8nrmbqf6\nNarSize: 1").value.narSize == 1);
}

/// `info` as Nix writes it, in a new string.
string renderNarInfo(const ref NarInfo info) @safe pure
{
    import std.array : appender;

    auto w = appender!string;
    info.toString(w);
    return w[];
}

private:

/// The fields a narinfo may give once, as bits of `seen`.
enum Field : uint
{
    storePath = 1 << 0,
    url = 1 << 1,
    compression = 1 << 2,
    fileHash = 1 << 3,
    fileSize = 1 << 4,
    narHash = 1 << 5,
    narSize = 1 << 6,
    references = 1 << 7,
    deriver = 1 << 8,
    system = 1 << 9,
    ca = 1 << 10,
}

/// Reads one line into `info`; `null`, or why the line is malformed.
string parseLine(ref NarInfo info, ref uint seen, string line, scope const(char)[] storeDir) @safe pure
{
    size_t colon = 0;
    while (colon < line.length && line[colon] != ':')
        colon++;
    if (colon + 1 >= line.length || line[colon + 1] != ' ')
        return "a narinfo line is `Key: value`";
    const key = line[0 .. colon];
    const value = line[colon + 2 .. $];

    string once(Field field)
    {
        if (seen & field)
            return "`" ~ key ~ "` is given twice";
        seen |= field;
        return null;
    }

    string nonEmpty()
        => value.length ? null : "`" ~ key ~ "` is empty";

    switch (key)
    {
        case "StorePath":
        {
            if (auto why = once(Field.storePath))
                return why;
            auto p = parseStorePath(value, storeDir);
            if (p.hasError)
                return p.error;
            info.storePath = p.value;
            return null;
        }
        case "URL":
        {
            if (auto why = once(Field.url))
                return why;
            info.url = value;
            return nonEmpty;
        }
        case "Compression":
        {
            if (auto why = once(Field.compression))
                return why;
            info.compression = value;
            return nonEmpty;
        }
        case "FileHash":
        {
            if (auto why = once(Field.fileHash))
                return why;
            auto h = parseNixHash(value);
            if (h.hasError)
                return h.error;
            info.fileHash = h.value;
            return null;
        }
        case "FileSize":
        {
            if (auto why = once(Field.fileSize))
                return why;
            ulong n;
            if (!parseSize(value, n))
                return "`FileSize` is a decimal number of bytes";
            info.fileSize = n;
            return null;
        }
        case "NarHash":
        {
            if (auto why = once(Field.narHash))
                return why;
            auto h = parseNixHash(value);
            if (h.hasError)
                return h.error;
            info.narHash = h.value;
            return null;
        }
        case "NarSize":
        {
            if (auto why = once(Field.narSize))
                return why;
            if (!parseSize(value, info.narSize))
                return "`NarSize` is a decimal number of bytes";
            return null;
        }
        case "References":
        {
            if (auto why = once(Field.references))
                return why;
            return parseReferences(value, info.references);
        }
        case "Deriver":
        {
            if (auto why = once(Field.deriver))
                return why;
            if (value == "unknown-deriver")
                return null;
            auto p = parseStorePathBaseName(value);
            if (p.hasError)
                return p.error;
            info.deriver = p.value;
            return null;
        }
        case "System":
        {
            if (auto why = once(Field.system))
                return why;
            info.system = value;
            return nonEmpty;
        }
        case "Sig":
        {
            NarInfoSignature s;
            if (auto why = parseSignature(value, s))
                return why;
            info.signatures ~= s;
            return null;
        }
        case "CA":
        {
            if (auto why = once(Field.ca))
                return why;
            auto ca = parseContentAddress(value);
            if (ca.hasError)
                return ca.error;
            info.ca = ca.value;
            return null;
        }
        default:
            info.unknownFields ~= NarInfoField(key, value);
            return null;
    }
}

bool parseSize(scope const(char)[] value, out ulong size) @safe pure nothrow @nogc
{
    import sparkles.base.text.readers : readInteger;

    auto r = readInteger!ulong(value);
    if (r.hasError || value.length)
        return false;
    size = r.value;
    return true;
}

/// The space-separated basenames of `value`; as Nix does, runs of spaces separate one.
string parseReferences(string value, ref StorePath[] references) @safe pure
{
    while (value.length)
    {
        size_t end = 0;
        while (end < value.length && value[end] != ' ')
            end++;
        if (end)
        {
            auto p = parseStorePathBaseName(value[0 .. end]);
            if (p.hasError)
                return p.error;
            references ~= p.value;
        }
        value = end < value.length ? value[end + 1 .. $] : null;
    }
    return null;
}

/// `<key name>:<base-64 of 64 bytes>`.
string parseSignature(string value, out NarInfoSignature signature) @safe pure nothrow @nogc
{
    import sparkles.base.text.base_codecs : decodeBase64;

    size_t colon = 0;
    while (colon < value.length && value[colon] != ':')
        colon++;
    if (colon == 0 || colon == value.length)
        return "a `Sig` is `<key name>:<signature>`";
    signature.keyName = value[0 .. colon];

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

    auto sink = Sink(signature.bytes[]);
    const decoded = decodeBase64(sink, value[colon + 1 .. $]);
    if (decoded.hasError || sink.overflowed || sink.rest.length)
        return "a `Sig` signature is 64 bytes in base-64";
    return null;
}

/*
The oracle (CPD15; testing.md §1): `nix` itself. Each fixture under
`test/data/narinfo/` is a narinfo as a cache served it, beside what `nix
path-info --json --store <cache>` (Nix 2.32.8) reported for the same path,
fetched on 2026-12-06: four paths of nixpkgs' `hello` closure from
cache.nixos.org (a fixed-output tarball with `CA: fixed:`), a flake source
from the R2 cache (`CA: fixed:r:`, no `Deriver`), and a path from
sparkles.cachix.org (a UUID `URL` and a hex `FileHash`). Every field must
match, and a narinfo Nix wrote must write back byte for byte.
*/
@("content_addressing.narinfo.parseNarInfo.nixPathInfoOracle")
@system
unittest
{
    static foreach (fixture; [
        "18bbdvag5v2f3d4y37pdbkzvh7s71cw4", "7nbi22pcc92y2fqbkyp7h3srvvklmckb",
        "dw402azxjrgrzrk6j0p66wkqrab5mwgw", "lfbzxs5wyqd2122mpbj5azkxhxspw9cd",
        "v18d7sbkm3f85gdgskn10dbv1hz327m7", "45iz365bm9kwm02x4ll7njn7vfqphq8h",
    ])
        checkAgainstPathInfo(fixture, import("narinfo/" ~ fixture ~ ".narinfo"),
            import("narinfo/" ~ fixture ~ ".path-info.json"));
}

version (unittest) void checkAgainstPathInfo(string fixture, string text, string pathInfo) @system
{
    import std.algorithm.iteration : map;
    import std.algorithm.searching : canFind;
    import std.array : array;
    import std.base64 : Base64;
    import std.conv : to;
    import std.json : JSONType, parseJSON;

    const info = parseNarInfo(text).value;
    const all = parseJSON(pathInfo).object;
    assert(all.length == 1, fixture);
    const path = all.keys[0];
    const nix = all[path].object;

    assert(info.storePath.hashPart == fixture && info.storePath.absolutePath == path, fixture);
    assert(info.url == nix["url"].str, fixture);
    assert(info.compression == nix["compression"].str, fixture);
    assert(info.narSize == nix["narSize"].integer, fixture);
    assert(info.fileSize.get == nix["downloadSize"].integer, fixture);

    // Nix reports hashes as SRI; std.base64 decodes them independently of Nix's base-32.
    const narHash = nix["narHash"].str, fileHash = nix["downloadHash"].str;
    assert(info.narHash.algorithm == HashAlgorithm.sha256 && narHash[0 .. 7] == "sha256-", fixture);
    assert(info.narHash.digest == Base64.decode(narHash[7 .. $]), fixture);
    assert(info.fileHash.get.digest == Base64.decode(fileHash[7 .. $]), fixture);

    assert(info.references.map!(r => r.absolutePath).array
        == nix["references"].array.map!(r => r.str).array, fixture);
    if (nix["deriver"].type == JSONType.null_)
        assert(info.deriver.isNull, fixture);
    else
        assert(info.deriver.get.absolutePath == nix["deriver"].str, fixture);
    if (nix["ca"].type == JSONType.null_)
        assert(info.ca.isNull, fixture);
    else
        assert(info.ca.get.to!string == nix["ca"].str, fixture);
    assert(info.signatures.map!(s => s.to!string).array == nix["signatures"].array.map!(s => s.str).array,
        fixture);
    assert(info.unknownFields.length == 0 && info.system is null, fixture);

    // Nix wrote every fixture but Cachix's, whose `FileHash` is hex where Nix writes base-32.
    if (!text.canFind("FileHash: sha256:9afb37a6"))
        assert(renderNarInfo(info) == text, fixture);
    else
        assert(renderNarInfo(parseNarInfo(renderNarInfo(info)).value) == renderNarInfo(info), fixture);
}

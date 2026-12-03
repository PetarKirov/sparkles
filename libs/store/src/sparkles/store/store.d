/**
The shared store (build-graph SPEC §6): published results, the manifest lists
of declared keys, and the leases of the processes using them, on the VFS
beneath the store's own root (BGF4).

$(LREF Store) is one store's layout version directory, `<store>`:

$(LIST
    * `results/<key>/` a published result: `out/`, the action's outputs and
        its `output.log`, and `record`, their digests and the action's status;
        * `manifests/<key>` the manifest list of a declared key, most recently
        used first (BGK3);
        * `holders/<holder>` one file per process that has the store open, its
        lease journal: each result it leased, a line each (BGS4); with
        `last-used`, touched by each, they date the layout and keep it in use
        (BGS10);
        * `ended/` the journals of processes that ended, which date what they
        leased until eviction folds them into `recency.log` (BGS5);
        * `eviction-due` present while the store grew since an eviction began
        (BGS5);
        * `leases/<key>/.moving-<holder>` the mark of a process that moves the
        result, which a lookup misses on (BGS5);
        * `staging/` entries being written, published by one rename (BGS2);
        * `trash/` entries a loser, a corruption or a removal moved aside;
        * `probes/<digest>` a probe block, which every manifest naming it shares (BGK2);
        * `fast/<run key>` the whole-run record of a run that reused every keyed
        action (BGS12);
        * `pruned` present while no manifest list holds a manifest whose
        result is neither published nor recorded (BGS5).
)

A result's key is its declared key for an action without a manifest, and,
for a compile, the digest of its declared key and its manifest's entries
($(LREF resultKey)). Every file the store writes records its format version
(BGS10), and one in another format is a miss.

Lookup ($(LREF Store.find)) leases the result, a line appended to the
process's journal, misses while another process marks it as moving it, and
checks that each recorded output exists with its size (BGS6); one that does
not is moved to `trash/` and is a miss. Publication ($(LREF Store.publish))
moves an action's output directory into a staging entry beside its record, publishes
the entry by one rename, and leaves a relative link in the output directory's
place, so the run reads the result where the store holds it. When another
producer published the key first, the entry goes to `trash/` and the link
names the winner's (BGS3); the outputs that differ are reported.

Eviction with digest records (BGS5), verification (BGS6), inspection and
repair, replacement among them (BGS7), and the preimages miss explanations
compare (BGS8) are here too; older layouts go with
$(LREF collectOlderLayouts) (BGS10). The determinism check (BGS9) is the executor's.
*/
module sparkles.store.store;

import std.algorithm.iteration : splitter;
import std.algorithm.searching : canFind, startsWith;
import std.array : array, replicate;
import std.conv : text;
import std.string : indexOf;

import sparkles.base.io.errors : ErrorKind;
import sparkles.base.vfs.types : Access, Disposition, EntryKind, isReadOnly, OpenMode, Rights, Stat, StatMask;
import sparkles.store.probes : parseProbes, Probes;

/**
A function body a compile never read, as byte offsets into the module's
text (BGK10): `first` to `end`, both inclusive. The store keeps the spans a
manifest lists; finding and masking them is the build graph's
(`sparkles.d_source.bodies`), so the store depends on no D source tools.
*/
struct MaskedSpan
{
    uint first; ///
    uint end;   /// inclusive
}

version (Posix)
{
    // The system's random source (glibc 2.36 and later, the BSDs, macOS).
    private extern (C) void arc4random_buf(void* buf, size_t nbytes) nothrow @nogc;
}
else version (Windows)
{
    pragma(lib, "advapi32");
    private extern (Windows) ubyte SystemFunction036(void* buf, uint len) nothrow @nogc;
}

private void fillRandomBytes(scope ubyte[] buf) @trusted nothrow @nogc
{
    if (buf.length == 0)
        return;
    version (Posix)
    {
        arc4random_buf(buf.ptr, buf.length);
    }
    else version (Windows)
    {
        const ok = SystemFunction036(buf.ptr, cast(uint) buf.length) != 0;
        assert(ok, "SystemFunction036 (RtlGenRandom) failed");
    }
    else
    {
        static assert(false, "fillRandomBytes requires an OS CSPRNG on this platform");
    }
}

/// The store's layout version: the name of its directory, `v7` (BGS1, BGS10).
/// 3: a key is marked while its result moves (BGS5). 4: a lease is a line in
/// its holder's journal, and recency comes from the journals (BGS4, BGS5).
/// 5: a record ends with an `end` line (format 3), and a result whose record is
/// broken is replaced; format 2's maintenance would drop format 3's lists.
/// 6: canonicalized tool flags and single-file blobs (BGS1, BGS10).
/// 7: a manifest keys a module the compile imported by its text with the
/// bodies it never read masked (format 5, BGK10); format 4's parser would
/// skip those entries, and match on the rest.
enum uint layoutVersion = 7;

/// Every field a file's identity is compared by (BGK5, BGS12): its device
/// and inode, size, and modification and status-change times.
enum StatMask identityMask = cast(StatMask)(StatMask.mtime | StatMask.identity | StatMask.change);

/// The layout directory's name beneath the store's top directory.
enum string layoutDir = text("v", layoutVersion);

/// The format version of every record and manifest list (BGS10, BGK1): it
/// changes with any change to how a key, a manifest or a record is made.
/// 3: a record ends with an `end` line, so one cut short is corrupt (BGS6).
/// 5: a manifest's `masked` entries (BGK10).
enum uint formatVersion = 5;

/**
BGS4: whether the store accepts `key` as a result key. A key names a
directory under `results/` and is one line of a lease journal, so it must
be a plain file name that no journal can misread: 1 to 128 characters from
`[0-9A-Za-z._-]`, not starting with `.`. A journal's own header line starts
with `#`, which no key can.
*/
bool isValidKey(scope const(char)[] key) @safe pure nothrow @nogc
{
    if (key.length == 0 || key.length > 128 || key[0] == '.')
        return false;
    foreach (c; key)
        if (!(c >= '0' && c <= '9' || c >= 'A' && c <= 'Z' || c >= 'a' && c <= 'z'
            || c == '.' || c == '_' || c == '-'))
            return false;
    return true;
}

///
@("store.isValidKey")
@safe pure nothrow @nogc unittest
{
    assert(isValidKey("a-key"));
    assert(isValidKey("0123abcdef"));
    assert(!isValidKey(""));
    assert(!isValidKey("#payload"));
    assert(!isValidKey(".hidden"));
    assert(!isValidKey("a/b"));
    assert(!isValidKey("a\nb"));
    assert(!isValidKey("a b"));
}

/// How many manifests a declared key keeps (BGK3).
enum size_t manifestBound = 16;

/// How many ended lease journals a closing process leaves before it folds
/// them into `recency.log` (BGS5).
enum size_t endedJournalBound = 64;

// A remover's reading of one holder's lease journal (BGS4): its generation
// (its first line), how much of it, and the keys its complete lines lease.
private struct JournalSeen
{
    string generation;
    size_t size;
    bool[string] keys;
}

// The keys a lease journal's complete lines name, past its generation line.
private string[] journalKeys(const(ubyte)[] bytes) @safe pure
{
    size_t end = bytes.length;
    while (end > 0 && bytes[end - 1] != '\n')
        --end;
    string[] keys;
    size_t start;
    foreach (i; 0 .. end)
        if (bytes[i] == '\n')
        {
            if (i > start && bytes[start] != '#')
                keys ~= (cast(const(char)[]) bytes[start .. i]).idup;
            start = i + 1;
        }
    return keys;
}

/// How many whole-run records the store keeps (BGS12): one per plan and
/// selection a run made, the least recently written going first.
enum size_t fastRecordBound = 64;

/// The marker that no manifest list holds a prunable manifest (BGS5): the
/// prune token a prune started with, written once it scanned every list.
private enum prunedMarker = "pruned";

/// BGS5: when a lease on each result was last written, as folds record it.
enum recencyLog = "recency.log";

/// BGS5: present from when the store last grew (a publication, a probe block, a
/// preimage or a manifest list written) until an eviction that began after it
/// left the store within its bounds: a run that published nothing evicts
/// only while it is there, so a publisher that crashed before its own
/// eviction, or a leased overshoot, is evicted by the next run.
enum evictionDueMarker = "eviction-due";

/// The token every change that can make a manifest prunable replaces
/// (BGS5): a prune whose marker holds another token runs.
private enum pruneToken = "prune-token";

/// One published result, as inspection lists it (BGS7).
struct StoreEntry
{
    string key;       ///
    string task;      /// the task that published it
    string toolchain; ///
    ulong bytes;      /// its outputs' bytes
    long recency;     /// when a lease on it was last created, in ns since the epoch
}

/// What an eviction did (BGS5).
struct EvictionReport
{
    string[] evicted;      /// the result keys evicted, their records kept
    string[] leased;       /// the ones a live lease held back: the overshoot
    size_t recordsDropped; /// records and preimages dropped for the second bound
    ulong resultBytes;     /// the results' bytes afterwards
    ulong recordBytes;     /// the records' bytes afterwards
}

/// One output of a result: a regular file beneath its `out/`.
struct OutputRecord
{
    string path;     /// relative to `out/`, `/`-separated
    ulong size;      ///
    bool executable; ///
    ubyte[32] digest; /// BLAKE3 (D48)
    /// An object's or archive's `pragma(lib)` names (BGK9), read from its
    /// bytes when it was published, so a link's key needs no read of it.
    string[] libraries;
    bool librariesKnown; /// whether `libraries` was read; false for a record that predates them
}

/**
One file a compile read, with the digest of what it read (BGK2).

BGK10: a module the compile imported without compiling it, whose function
bodies it parsed but some of which it never read, is keyed by `masked`, the
digest of its text with those bodies masked
(the build graph's `sparkles.d_source.bodies.maskBodies`), and not by its bytes:
`unread` lists the masks, as they lay in the file the compile read, and
`digest` that file's bytes, which a lookup compares first.
*/
struct ManifestEntry
{
    string path;      /// root-relative, or absolute for a store path
    ubyte[32] digest; ///
    MaskedSpan[] unread; /// the bodies the compile never read; none keys `digest`
    ubyte[32] masked;  /// with `unread`: the digest of the masked text

    /// Whether `masked` keys it, rather than `digest` (BGK10).
    bool isMasked() const @safe pure nothrow @nogc => unread.length > 0;
}

/// A list of masks as a manifest writes it: `<first>-<end>`, joined by `,`.
string spansText(const(MaskedSpan)[] spans) @safe pure
{
    string s;
    foreach (i, span; spans)
        s ~= (i ? "," : "") ~ text(span.first, "-", span.end);
    return s;
}

/// ditto, back; false for malformed text, or spans out of order.
bool parseSpans(const(char)[] source, out MaskedSpan[] spans) @safe pure
{
    import std.conv : ConvException, to;

    uint after;
    foreach (part; source.splitter(','))
    {
        const dash = part.indexOf('-');
        if (dash <= 0)
            return false;
        MaskedSpan span;
        try
        {
            span.first = part[0 .. dash].to!uint;
            span.end = part[dash + 1 .. $].to!uint;
        }
        catch (ConvException)
            return false;
        if (span.end <= span.first || spans.length && span.first < after)
            return false;
        spans ~= span;
        after = span.end + 1;
    }
    return spans.length > 0;
}

/// What a compile resolved (BGK2): the files it read, and the absent
/// candidates its searches probed: as the digest of its probe block, which
/// the store keeps once for every manifest that names it
/// ($(LREF Store.putProbes)), and as the paths no probe rule covers.
struct Manifest
{
    ManifestEntry[] files; ///
    string[] absent;       /// the absent candidates outside `probes`
    string probes;         /// the digest of its probe block, or null
    /// The block `probes` names, when this process made or read it; not
    /// part of $(LREF Manifest.text), which names it by its digest.
    const(Probes)* block;
    /// The result key $(LREF resultKey) gives this manifest under its list's
    /// declared key, when known: a list records it beside each manifest, so
    /// pruning and recording a list compare keys and hash no manifest text
    /// (BGS5). It is not part of $(LREF Manifest.text); a lookup that serves
    /// a result computes the key it leases (BGK3).
    string resultKey;

    /// The canonical text a result key covers, one entry per line, files
    /// first: a masked entry by its masked digest alone (BGK10), so every
    /// manifest of the same masked text leads to one result.
    string text() const @safe pure
    {
        string s = probes.length ? "probes " ~ probes ~ "\n" : null;
        foreach (ref f; files)
            s ~= f.isMasked ? "masked " ~ hexOf(f.masked) ~ " " ~ f.path ~ "\n"
                : "file " ~ hexOf(f.digest) ~ " " ~ f.path ~ "\n";
        foreach (a; absent)
            s ~= "absent " ~ a ~ "\n";
        return s;
    }

    /// The text a manifest list keeps: $(LREF Manifest.text), with each masked
    /// entry's bytes and bodies, which a lookup locates the bodies by.
    string listText() const @safe pure
    {
        string s = probes.length ? "probes " ~ probes ~ "\n" : null;
        foreach (ref f; files)
            s ~= f.isMasked ? "masked " ~ hexOf(f.masked) ~ " " ~ hexOf(f.digest) ~ " " ~ spansText(f.unread) ~ " "
                    ~ f.path ~ "\n"
                : "file " ~ hexOf(f.digest) ~ " " ~ f.path ~ "\n";
        foreach (a; absent)
            s ~= "absent " ~ a ~ "\n";
        return s;
    }
}

/// A published result's record.
struct ResultRecord
{
    string task;          /// the task id that published it
    string toolchain;     /// the toolchain identity it was built with (§8)
    string declaredKey;   ///
    string resultKey;     ///
    int status;           /// the exit status
    OutputRecord[] outputs; /// sorted by path

    /// The record's text.
    string text() const @safe pure
    {
        string s = "format " ~ formatVersion.text ~ "\ntask " ~ task ~ "\ntoolchain " ~ toolchain ~ "\ndeclared " ~ declaredKey
            ~ "\nresult " ~ resultKey ~ "\nstatus " ~ status.text ~ "\n";
        foreach (ref o; outputs)
        {
            s ~= "output " ~ hexOf(o.digest) ~ " " ~ o.size.text ~ " " ~ (o.executable ? "x" : "-")
                ~ " " ~ o.path ~ "\n";
            // `libraries`, then each name after a tab: the output's above.
            if (o.librariesKnown)
            {
                s ~= "libraries";
                foreach (name; o.libraries)
                    s ~= "\t" ~ name;
                s ~= "\n";
            }
        }
        // The record is whole only with its last line (BGS6).
        s ~= "end\n";
        return s;
    }

    /// The digest of the outputs alone: what a consumer's key holds of
    /// them (BGK1), the same for every producer that made the same bytes.
    string outputsDigest() const @safe pure
    {
        import sparkles.base.hash.blake3 : blake3;

        string s;
        foreach (ref o; outputs)
            s ~= hexOf(o.digest) ~ " " ~ o.size.text ~ " " ~ (o.executable ? "x" : "-") ~ " " ~ o.path ~ "\n";
        return hexOf(blake3(s));
    }
}

// Whether a record's first line names a format other than this build's
// (BGS10): `format <number>`, the number another; anything else is no
// format at all.
private bool otherFormat(scope const(char)[] source) @safe pure nothrow @nogc
{
    enum prefix = "format ";
    if (source.length <= prefix.length || source[0 .. prefix.length] != prefix)
        return false;
    size_t end = prefix.length;
    while (end < source.length && source[end] >= '0' && source[end] <= '9')
        ++end;
    if (end == prefix.length || end >= source.length || source[end] != '\n')
        return false;
    enum string ours = text(formatVersion);
    return source[prefix.length .. end] != ours;
}

/// Parses a record; false for another format or a malformed one.
bool parseRecord(scope const(char)[] source, out ResultRecord r) @safe pure
{
    import std.conv : ConvException, to;
    import std.string : lineSplitter;

    bool formatSeen, ended, statusSeen, taskSeen, declaredSeen;
    foreach (line; source.lineSplitter)
    {
        string rest;
        // Nothing follows the last line: a record is cut short, or not.
        if (ended)
            return false;
        if (line == "end")
        {
            ended = true;
            continue;
        }
        if (word(line, "format", rest))
            formatSeen = rest == formatVersion.text;
        else if (word(line, "task", rest))
        {
            taskSeen = true;
            r.task = rest;
        }
        else if (word(line, "toolchain", rest))
            r.toolchain = rest;
        else if (word(line, "declared", rest))
        {
            declaredSeen = true;
            r.declaredKey = rest;
        }
        else if (word(line, "result", rest))
            r.resultKey = rest;
        else if (word(line, "status", rest))
        {
            statusSeen = true;
            try
                r.status = rest.to!int;
            catch (ConvException)
                return false;
        }
        else if (word(line, "output", rest))
        {
            // <digest> <size> <x|-> <path>
            OutputRecord o;
            if (rest.length < 64 + 1 || !parseHex(rest[0 .. 64], o.digest))
                return false;
            rest = rest[65 .. $];
            size_t space = 0;
            while (space < rest.length && rest[space] != ' ')
                ++space;
            try
                o.size = rest[0 .. space].to!ulong;
            catch (ConvException)
                return false;
            if (space + 3 > rest.length)
                return false;
            o.executable = rest[space + 1] == 'x';
            o.path = rest[space + 3 .. $];
            r.outputs ~= o;
        }
        else if (line == "libraries" || line.startsWith("libraries\t"))
        {
            if (!r.outputs.length || r.outputs[$ - 1].librariesKnown)
                return false;
            string[] names;
            if (line.length > 10)
            {
                const string tail = line[10 .. $].idup;
                foreach (name; tail.splitter('\t'))
                    names ~= name;
            }
            r.outputs[$ - 1].libraries = names;
            r.outputs[$ - 1].librariesKnown = true;
        }
    }
    // The lines `text` writes for every result, which outputs may not follow.
    return formatSeen && ended && statusSeen && taskSeen && declaredSeen && r.resultKey.length;
}

/// Parses a manifest list: manifests separated by `--` lines, after a
/// `format` line; empty for another format. A manifest's `key` line, which
/// lists written before it lack, is its cached result key.
Manifest[] parseManifestList(const(char)[] source) @safe pure
{
    Manifest[] list;
    Manifest current;
    bool any, formatSeen;
    // LF only: a path the compiler read or probed may hold a CR.
    foreach (line; source.splitter('\n'))
    {
        string rest;
        if (word(line, "format", rest))
        {
            if (rest != formatVersion.text)
                return null;
            formatSeen = true;
        }
        else if (line == "--")
        {
            if (any)
                list ~= current;
            current = Manifest.init;
            any = false;
        }
        else if (word(line, "file", rest))
        {
            ManifestEntry e;
            if (rest.length < 66 || !parseHex(rest[0 .. 64], e.digest))
                return null;
            e.path = rest[65 .. $];
            current.files ~= e;
            any = true;
        }
        else if (word(line, "masked", rest))
        {
            // <masked> <digest> <spans> <path>
            ManifestEntry e;
            if (rest.length < 64 + 1 + 64 + 1 + 4 || !parseHex(rest[0 .. 64], e.masked)
                    || !parseHex(rest[65 .. 129], e.digest) || rest[64] != ' ' || rest[129] != ' ')
                return null;
            const spans = rest[130 .. $];
            const space = spans.indexOf(' ');
            if (space <= 0 || !parseSpans(spans[0 .. space], e.unread))
                return null;
            e.path = spans[space + 1 .. $];
            current.files ~= e;
            any = true;
        }
        else if (word(line, "absent", rest))
        {
            current.absent ~= rest;
            any = true;
        }
        else if (word(line, "key", rest))
            current.resultKey = rest.idup;
        else if (word(line, "probes", rest))
        {
            current.probes = rest.idup;
            any = true;
        }
    }
    if (any)
        list ~= current;
    return formatSeen ? list : null;
}

/// A manifest list's text.
string manifestListText(const Manifest[] list) @safe pure
{
    string s = "format " ~ formatVersion.text ~ "\n";
    foreach (ref m; list)
        s ~= "--\n" ~ (m.resultKey.length ? "key " ~ m.resultKey ~ "\n" : "") ~ m.listText;
    return s;
}

/**
The version of the manifest extraction: how a compiler's dependency output
becomes a manifest (BGK2). It enters every compile's result key, so a
change to the extraction alone, which no declared key sees, still changes
them (BGK1, oracle 9). The masking of unread bodies is part of it (BGK10): its rules
(`sparkles.d_source.bodies`) and the parse check's DMD parser (the `dmd`
pin of `sparkles:unittest-layout`). Mutable only so the oracle can play
another.
*/
__gshared uint manifestExtraction = 3;

/// A compile's result key: the digest of its declared key and its
/// manifest's entries (BGK3), under the manifest extraction's version.
string resultKey(string declaredKey, const ref Manifest m, uint extraction = manifestExtraction) @safe pure
{
    import std.digest.sha : sha256Of;

    return hexOf(sha256Of("result " ~ formatVersion.text ~ "\nmanifest " ~ extraction.text ~ "\n" ~ declaredKey
        ~ "\n" ~ m.text));
}

/// A declared key: the SHA-256 of its preimage, the text naming each
/// component BGK1 lists, one per line (BGS8 keeps it to explain a miss).
string declaredKeyOf(scope const(char)[] preimage) @safe pure
{
    import std.digest.sha : sha256Of;

    return hexOf(sha256Of(preimage));
}

/**
One store: its layout version directory, opened through a directory handle
of a root that also holds the run directories, so a publication renames and
never copies.
*/
struct Store(D)
{
    /// True when the store's directory handle is read-only: lookups never write
    /// leases, journals, manifests, or move corrupt entries to `trash/`.
    enum bool readOnly = D.rights.isReadOnly;

    private D v;           // `<store>`
    private D digestsDir;  // `<store>/digests`, once a cached digest was looked for
    private bool digestsHeld;
    private string holder; // this process's lease name
    private string[] leased;
    private bool[string] leasedNow; // `leased`, by key
    private size_t staged;
    // BGS4: this process's lease journal, `holders/<holder>`, one leased key
    // a line, appended as each is leased; `journaling` while it is open and
    // whole (a failed append ends every later lease).
    private size_t journalsEnded;
    // A remover's reading of each other holder's journal, by holder.
    private JournalSeen[string] journalsSeen;

    static if (!readOnly)
    {
        private enum journalMode = OpenMode(Access.write, Disposition.createNew);
        private static auto openJournal(ref D d, string name) => d.openFile!journalMode(name);
        private alias JournalFile = typeof(openJournal(*cast(D*) null, "").value);
        private JournalFile journal;
        private bool journaling;
    }

    // Single compile-time gate for store mutations: a read-only Store holds a
    // read-only handle and fails to compile if any write path omits
    // `static if (!readOnly)`.
    private ref D writeV()() return
    {
        static assert(!readOnly, "Store: write attempted on a read-only Store");
        return v;
    }

    /// Why a publication failed, or what it found; null when nothing.
    string note;
    /// Whether the last publication, a replacement (BGS7), left the result
    /// in place because another live process leases it.
    bool replaceWaits;
    /// Whether the last publication, a replacement (BGS7), moved the result
    /// published before it to `trash/`.
    bool trashedOld;
    /// What each corrupt entry a lookup or a verification moved to `trash/`
    /// said (BGS6), `corrupt result <key>: <why>`, oldest first, until the
    /// caller takes them.
    string[] discarded;
    /// Called with a result's key once a removal, replacement or eviction
    /// marked it and found no live lease on it, just before it moves the
    /// result to `trash/`: a test looks it up there from another store, as
    /// another process could. Null in every real run.
    void delegate(string key) beforeTrash;
    /// Called by a repair between its check of the entry and its move: for
    /// tests of what may happen there (BGS6).
    void delegate(string key) beforeRepairRename;
    /// Called with a key once a removal, replacement or eviction marked it,
    /// before it reads the leases: a test looks it up from another store in
    /// that window. Null in every real run.
    void delegate(string key) afterMark;
    /// Whether a holder still runs, which lets a lookup reclaim a dead
    /// process's mark (BGS5); null counts every mark as live, and the mark
    /// waits for garbage collection or the next mark on its key.
    bool function(string holder) @safe nothrow holderAlive;

    /**
    BGS12: what a lookup's answer rests on, for a run that records it: called
    with each store path a lookup read or found missing, relative to
    `<store>`, and its metadata as read (the open file's, for one it read),
    or null for one that is missing, and for one whose bytes the lookup
    parsed (a probe block, a manifest list, a record), those bytes. Null
    records nothing.
    */
    void delegate(string path, const(Stat)* st, scope const(ubyte)[] content = null) evidence;
    /// BGS12: set when a lookup's answer rested on what does not last: a
    /// lease that could not be made, another process's mark, or an entry
    /// found corrupt. Only the caller clears it.
    bool unsettled;

    /// BGS6: the fraction of hits whose every recorded digest a lookup
    /// rehashes, chosen at random; one rehashes every hit.
    double hashSample = 1.0 / 64;

    private ubyte[32] secret_;

    /**
    BGS8: the key a redacted value is digested with in a preimage, private to
    this store (`<store>/secret`), so the preimage shows that the value
    changed without letting it be guessed and checked.
    */
    ref const(ubyte[32]) secret() const return @safe pure nothrow @nogc => secret_;

    // Whether this hit is among the sampled `fraction`, from the system's
    // random source.
    private static bool sampled(double fraction) @trusted
    {
        uint r;
        fillRandomBytes((cast(ubyte*) &r)[0 .. r.sizeof]);
        return r < fraction * uint.max;
    }

    // Reads the store's secret, making it from the system's random source
    // on first use. Two processes that make it at once both read the one
    // whose write landed last.
    private void loadSecret()
    {
        static if (!readOnly)
        {
            string text_;
            if (!readAll(v, "secret", text_) || text_.length != 64 || !parseHex(text_, secret_))
            {
                ubyte[32] fresh;
                fillRandomBytes(fresh[]);
                cast(void) writeV().writeFileAtomic("secret", hexOf(fresh));
                if (!readAll(v, "secret", text_) || !parseHex(text_, secret_))
                    secret_ = fresh;
            }
        }
    }

    @disable this(this);

    static if (!readOnly)
    /**
    The store in `dir`, the store's top directory (`build`): its layout
    directory `v<layout>` (BGS10) is created with its subdirectories, and the
    top directory holds a `CACHEDIR.TAG` (BGS7). `holder` names this
    process's leases, and its holder file, `holders/<holder>`, says the
    layout is in use until `close` (BGS10). `layout` is this build's layout
    version unless a test plays another build's.
    */
    static bool open(ref D dir, string holder, out Store s, uint layout = layoutVersion)
    {
        import core.lifetime : move;

        string tag;
        if ((!readAll(dir, "CACHEDIR.TAG", tag) || tag != cacheDirTag)
            && dir.writeFileAtomic("CACHEDIR.TAG", cacheDirTag).hasError)
            return false;
        auto v = dir.walkAll("v" ~ layout.text);
        if (v.hasError)
            return false;
        enum mode = OpenMode(Access.write, Disposition.createOrTruncate);
        // BGS10: the holder file first, so a collection of this layout that
        // has yet to look at its holders sees it. It is the lease journal too
        // (BGS4).
        {
            auto holders = v.value.walkAll("holders");
            if (holders.hasError)
                return false;
            // Its own: a journal of the name another store made is no one's to
            // take over.
            s.holder = holder;
            if (!s.beginJournal(holders.value))
                return false;
        }
        foreach (sub; ["results", "manifests", "leases", "staging", "trash", "preimages", "records", "digests",
                "probes", "fast", "ended"])
            if (v.value.walkAll(sub).hasError)
                return false;
        // BGS10: the layout's last use. A truncating create and a one-byte
        // write, as a lease's recency is: no fsync, and the size changes, so
        // the modification time moves on every file system.
        {
            auto stamp = v.value.openFile!mode(layoutStamp);
            if (!stamp.hasError)
            {
                static immutable ubyte[1] mark = ['\n'];
                cast(void) stamp.value.write(mark[]);
            }
        }
        s.v = move(v.value);
        s.loadSecret();
        s.holder = holder;
        return true;
    }

    /**
    Opens an existing store read-only: creates no directories, writes no
    `CACHEDIR.TAG`, no lease journal, and no `last-used` stamp. Returns false
    when the layout directory does not exist.
    */
    static bool openReadOnly(D2)(auto ref D2 dir, out Store s, uint layout = layoutVersion)
    if (readOnly && is(typeof(dir.attenuate!(Rights.readOnly)())))
    {
        import core.lifetime : move;

        auto ro = dir.attenuate!(Rights.readOnly)();
        auto v = ro.walk("v" ~ layout.text);
        if (v.hasError)
            return false;
        s.v = move(v.value);
        string text_;
        if (readAll(s.v, "secret", text_) && text_.length == 64)
            parseHex(text_, s.secret_);
        return true;
    }

    /*
    BGS5's manifests: drops from each manifest list every manifest whose
    result is neither published nor recorded, removing a list left empty,
    and records each kept manifest's result key in its list. Counts each list
    removed in `dropped`.

    A manifest is recorded only for a result just published or served, so
    one becomes prunable only when a result leaves `results/` without a
    digest record, or a digest record is dropped. Each of those first
    replaces the store's prune token (`unpruned`). A prune reads the token,
    scans every list, and only when the scan read and wrote each one writes
    the token into `pruned`. So a prune is skipped exactly while `pruned`
    holds the current token: no list can have changed since a complete scan.
    A removal during a scan, a crash in one, or a failed read or write leaves
    the marker behind the token, and the next prune runs.
    */
    private void pruneManifests(ref size_t dropped)
    {
        static if (!readOnly)
        {
            auto dir = writeV().walk("manifests");
        if (dir.hasError)
            return;
        string token, done;
        if (!readAll(v, pruneToken, token))
        {
            unpruned();
            if (!readAll(v, pruneToken, token))
                return;
        }
        if (readAll(v, prunedMarker, done) && done == token)
            return;
        bool complete;
        foreach (declared; names("manifests", complete))
        {
            string source;
            if (!readAll(v, "manifests/" ~ declared, source))
            {
                complete = false;
                continue;
            }
            Manifest[] kept;
            foreach (ref m; parseManifestList(source))
            {
                if (!m.resultKey.length)
                    m.resultKey = resultKey(declared, m);
                if (published(m.resultKey) || !statPath(v, "records/" ~ m.resultKey).hasError)
                    kept ~= m;
            }
            const text_ = kept.length ? manifestListText(kept) : null;
            if (text_ == source)
                continue;
            if (kept.length ? dir.value.writeFileAtomic(declared, text_).hasError : dir.value.unlinkAt(declared).hasError)
            {
                complete = false;
                continue;
            }
            if (!kept.length)
                ++dropped;
        }
        if (complete)
            cast(void) writeV().writeFileAtomic(prunedMarker, token);
        }
    }

    // BGS5: a manifest may have become prunable; the next eviction prunes.
    private void unpruned()
    {
        static if (!readOnly)
        {
            ubyte[8] fresh;
            fillRandomBytes(fresh[]);
            cast(void) writeV().writeFileAtomic(pruneToken, hexOf(fresh[]));
        }
    }

    /**
    BGK2: keeps the probe block `p` under its digest `digest`, once for
    every manifest that names it. It is written whenever a list that names
    it is: that refreshes its age, which the sweep's grace reads, and
    replaces a block whose bytes were lost or damaged. False when it cannot
    be written.
    */
    bool putProbes(const ref Probes p, string digest)
    {
        static if (readOnly)
            return false;
        else
        {
            auto dir = writeV().walk("probes");
            if (dir.hasError)
                return false;
            const there = !dir.value.statAt(digest).hasError;
            if (dir.value.writeFileAtomic(digest, p.text).hasError)
                return false;
            if (!there)
                grew();
            probeBlocks.remove(digest);
            return true;
        }
    }

    /// The probe block `digest` names, read once per process; null when the
    /// store has none, or holds bytes of another digest (a lookup through
    /// it then misses). A failed read is not remembered, so a block a later
    /// compile writes again serves the next lookup.
    const(Probes)* probes(string digest)
    {
        if (auto cached = digest in probeBlocks)
            return *cached;
        ubyte[] bytes;
        Stat st;
        Probes* p = new Probes;
        string[] rest;
        if (!readBytes(v, "probes/" ~ digest, bytes, st, identityMask))
        {
            if (evidence !is null)
                evidence("probes/" ~ digest, null);
            return null;
        }
        const source = (() @trusted => cast(string) bytes)();
        if (!parseProbes(source, *p, rest) || rest.length || p.digest != digest)
        {
            unsettled = true;
            return null;
        }
        if (evidence !is null)
            evidence("probes/" ~ digest, &st, bytes);
        probeBlocks[digest] = p;
        return p;
    }

    /// Forgets the probe blocks read so far: the next lookup through each
    /// reads it again, and says what it rests on (`evidence`).
    void forgetProbes() @safe pure nothrow @nogc
    {
        probeBlocks = null;
    }

    private const(Probes)*[string] probeBlocks;

    /*
    BGS5: removes each probe block no manifest list names, unless it was
    written within the last hour: a list naming it may be on its way, and
    a list that reuses a block writes it again first (`putProbes`), so a
    block in use is always young. A scan of the lists that could not read
    one removes nothing. A lookup through a list whose block went misses,
    and the compile records it anew.
    */
    private size_t sweepProbes()
    {
        static if (readOnly)
            return 0;
        else
        {
        import std.datetime.systime : Clock;

        bool[string] named;
        bool complete;
        foreach (declared; names("manifests", complete))
        {
            string source;
            if (!readAll(v, "manifests/" ~ declared, source))
                return 0;
            foreach (ref m; parseManifestList(source))
                if (m.probes.length)
                    named[m.probes] = true;
        }
        if (!complete)
            return 0;
        auto dir = writeV().walk("probes");
        if (dir.hasError)
            return 0;
        const young = Clock.currStdTime - 36_000_000_000L; // an hour, in hnsecs
        size_t n;
        foreach (name; names("probes"))
        {
            if (name in named)
                continue;
            auto st = dir.value.statAt(name, StatMask.mtime);
            if (st.hasError || (st.value.mtimeNs / 100 + 621_355_968_000_000_000L) > young)
                continue;
            if (!dir.value.unlinkAt(name).hasError)
                ++n;
        }
        return n;
        }
    }

    /// The manifests recorded for `declaredKey`, most recently used first.
    Manifest[] manifests(string declaredKey)
    {
        if (!isValidKey(declaredKey))
            return null;
        ubyte[] bytes;
        Stat st;
        const read = readBytes(v, "manifests/" ~ declaredKey, bytes, st, identityMask);
        if (evidence !is null)
            evidence("manifests/" ~ declaredKey, read ? &st : null, bytes);
        if (!read)
            return null;
        return parseManifestList((() @trusted => cast(string) bytes)());
    }

    /// Records `m`, whose result key is `key`, as the most recently used
    /// manifest of `declaredKey`, keeping at most `manifestBound` (BGK3);
    /// a list that already starts with it is left as it is. A concurrent
    /// update may lose an entry (BGS3).
    void useManifest(string declaredKey, const ref Manifest m, string key)
    {
        cast(void) useManifest(declaredKey, m, key, manifests(declaredKey));
    }

    /// ditto, with `current` the list a lookup just read for `declaredKey`.
    /// With `refreshed`, `m` is another manifest of a key the list holds: its
    /// masked entries name the bytes and bodies a lookup found (BGK10). It
    /// goes first, and the most recent other one of that key stays, so two
    /// worktrees whose files differ only in such bodies each keep a manifest
    /// naming theirs, and repeated edits take no more of the list. Whether the
    /// list there now starts with `m`.
    bool useManifest(string declaredKey, const ref Manifest m, string key, Manifest[] current,
        bool refreshed = false)
    {
        static if (readOnly)
            return false;
        else
        {
            if (!isValidKey(declaredKey) || !isValidKey(key))
                return false;
            if (current.length && current[0].resultKey == key && !refreshed)
            {
                // The list stands; its block may not, and the hit's own copy of it
                // restores it.
                if (m.block !is null && statPath(v, "probes/" ~ m.probes).hasError)
                    cast(void) putProbes(*m.block, m.probes);
                // The first may be another manifest of `key`, with other bodies.
                return current[0].listText == m.listText;
            }
            if (m.block !is null && !putProbes(*m.block, m.probes))
                return false;
            Manifest[] list = [cast(Manifest) m];
            list[0].resultKey = key;
            bool sameKeyKept; // with `refreshed`: one other manifest of `key`, the most recent
            foreach (ref other; current)
            {
                if (!other.resultKey.length)
                    other.resultKey = resultKey(declaredKey, other);
                bool keep = other.resultKey != key;
                if (!keep && refreshed && !sameKeyKept && other.listText != m.listText)
                    keep = sameKeyKept = true;
                if (keep && list.length < manifestBound)
                    list ~= other;
            }
            auto dir = writeV().walk("manifests");
            const written = manifestListText(list);
            if (dir.hasError || dir.value.writeFileAtomic(declaredKey, written).hasError)
                return false;
            // An order changed is no growth (BGS5).
            if (list.length > current.length)
                grew();
            // BGS12: what a lookup read here is no longer what is here: the next
            // finds this list, whose first manifest is the one this hit held to.
            // Another process's list in its place leaves the one that was read,
            // which the next run finds changed.
            if (evidence !is null)
            {
                ubyte[] bytes;
                Stat st;
                if (readBytes(v, "manifests/" ~ declaredKey, bytes, st, identityMask)
                        && bytes == cast(const(ubyte)[]) written)
                {
                    evidence("manifests/" ~ declaredKey, &st, bytes);
                    return true;
                }
            }
            return false;
        }
    }

    /**
    Leases `resultKey`, then reads its record: null when it is not
    published, is in another format, or fails the lookup's check that each
    recorded output exists with its size, in which case it is moved to
    `trash/` (BGS4, BGS6). Null too when no lease could be made, or another
    process marks the key while it moves the result (BGS5).

    A read-only store cannot lease, so it borrows instead (BGS4): it reads
    the entry through one handle to its directory, then checks that no
    process marks the key and that `results/<key>` is still that
    directory. If either check fails the lookup misses, and nothing it saw
    is reported as corrupt. The answer is only good for this one read: the
    entry may move as soon as it returns.
    */
    ResultRecord* find(string resultKey, scope const string[] required = null)
    {
        if (!isValidKey(resultKey))
            return null;
        // BGS4: the lease first, then the mark, so a removal either sees the
        // lease or this sees its mark. A read-only store checks the mark
        // before and after its read instead.
        static if (readOnly)
            const leased = true;
        else
            const leased = lease(resultKey);
        if (!leased || markedByOthers(resultKey))
        {
            unsettled = true;
            return null;
        }
        // The entry examined, the one a corruption found in it moves (BGS6).
        ulong[2] seen;
        Stat entry;
        const entryPath = "results/" ~ resultKey;
        if (!identityOf(resultKey, seen, entry))
        {
            if (evidence !is null)
                evidence(entryPath, null);
            return null;
        }
        // A borrowed read is still good when nothing marks the key and the
        // key still names the directory it read (BGS4).
        bool stillCurrent()
        {
            ulong[2] now;
            return !markedByOthers(resultKey) && identityOf(resultKey, now) && now == seen;
        }
        // A miss in place of an answer the entry may have changed under.
        ResultRecord* moved()
        {
            unsettled = true;
            return null;
        }
        // Corruption, reported only for an entry still at the key: what a
        // borrowed read saw of an entry that moved meanwhile says nothing.
        ResultRecord* corrupt(string why)
        {
            static if (readOnly)
                if (!stillCurrent())
                    return moved();
            return discard(resultKey, why, seen);
        }
        // What is gone or of another kind is corrupt; what cannot be read
        // for another reason is a miss.
        ResultRecord* unreadable()
        {
            unsettled = true;
            brokenSeen = true;
            return null;
        }
        if (evidence !is null)
            evidence(entryPath, &entry);
        // A record that cannot be read or parsed beside a published entry is
        // no answer to keep. Publication renames a directory in whole, its
        // record a regular file written first and ending in its `end` line,
        // and the key names the record's format (BGK1); so an entry that is no
        // directory, a record that is missing, no regular file, malformed,
        // cut short or another key's is corrupt, whichever build left it. It
        // goes, and the action that runs in its place publishes. A record in
        // another format is another build's to judge, and one this process
        // cannot read (a permission, an I/O error) is only a miss: nothing
        // says either is wrong.
        if (entry.kind != EntryKind.directory)
            return corrupt("it is no directory");
        // Everything below is read through one handle to the directory examined,
        // so no read reaches an entry published in its place meanwhile.
        auto here = v.walk(entryPath);
        if (here.hasError)
            return here.error.kind == ErrorKind.notFound ? moved()
                : here.error.kind == ErrorKind.notADirectory ? corrupt("it is no directory") : unreadable();
        {
            auto id = here.value.stat(StatMask.identity);
            if (id.hasError || id.value.device != seen[0] || id.value.inode != seen[1])
                return moved();
        }
        {
            auto st = statPath(here.value, "record");
            if (st.hasError && st.error.kind == ErrorKind.notFound)
                return corrupt("its record is missing");
            if (!st.hasError && st.value.kind != EntryKind.regular)
                return corrupt("its record is no regular file");
        }
        ubyte[] recordBytes;
        Stat held;
        if (!readBytes(here.value, "record", recordBytes, held, identityMask))
        {
            unsettled = true;
            brokenSeen = true;
            return null;
        }
        auto r = new ResultRecord;
        const source = (() @trusted => cast(string) recordBytes)();
        if (!parseRecord(source, *r) || r.resultKey != resultKey)
        {
            if (otherFormat(source))
            {
                unsettled = true;
                return null;
            }
            return corrupt("its record does not parse as this key's");
        }
        // A success records every output its action must leave.
        if (r.status == 0)
            foreach (want; required)
                if (!r.outputs.canFind!(o => o.path == want))
                    return corrupt("its record lacks output " ~ want);
        if (evidence !is null)
            evidence(entryPath ~ "/record", &held, recordBytes);
        // BGF4: the store refuses links, so every component an output's path
        // crosses is checked before anything is read through it.
        if (const link = linkIn(entryPath ~ "/out"))
            return corrupt(link);
        auto out_ = here.value.walk("out");
        if (out_.hasError)
            return out_.error.kind == ErrorKind.notFound || out_.error.kind == ErrorKind.notADirectory
                ? corrupt("its out directory is missing") : unreadable();
        if (evidence !is null)
        {
            auto st = out_.value.stat(identityMask);
            if (st.hasError)
                unsettled = true;
            else
            {
                const s = st.value;
                evidence(entryPath ~ "/out", &s);
            }
        }
        foreach (ref o; r.outputs)
        {
            auto st = statPath(out_.value, o.path, identityMask);
            // An output of the directory itself crosses nothing but its own
            // entry, which that stat does not follow.
            if (o.path.canFind('/') || !st.hasError && st.value.kind == EntryKind.symlink)
                if (const link = linkIn(entryPath ~ "/out/" ~ o.path))
                    return corrupt(link);
            if (st.hasError && st.error.kind != ErrorKind.notFound && st.error.kind != ErrorKind.notADirectory)
                return unreadable();
            if (st.hasError || st.value.kind != EntryKind.regular || st.value.size != o.size)
                return corrupt("output " ~ o.path ~ " is missing or changed size");
            // A program that lost its execute bit, or a file that gained one,
            // is not what was published.
            if (st.value.executable != o.executable)
                return corrupt("output " ~ o.path ~ " changed its execute bit");
            if (evidence !is null)
            {
                const s = st.value;
                evidence(entryPath ~ "/out/" ~ o.path, &s);
            }
        }
        // BGS6: a sample of hits is rehashed.
        if (hashSample > 0 && (hashSample >= 1 || sampled(hashSample)))
        {
            import sparkles.base.hash.blake3 : blake3;

            foreach (ref o; r.outputs)
            {
                ubyte[] bytes;
                if (!readBytes(out_.value, o.path, bytes))
                    return unreadable();
                if (bytes.length != o.size || blake3(bytes) != o.digest)
                    return corrupt("output " ~ o.path ~ " does not match its digest");
            }
        }
        static if (readOnly)
            if (!stillCurrent())
                return moved();
        return r;
    }

    /*
    BGF4, VFP4: why `path`, beneath the store's top directory, crosses a
    link, or null. Each component is stat-ed where it lies, and a stat
    never follows the entry it names (VFO2), so a link planted in an entry
    is found without reading anything it points to, inside the store or out.
    A component that does not exist is no link; the lookup reports it.
    */
    private string linkIn(string path)
    {
        import sparkles.base.vfs.types : StatMask;

        size_t end;
        while (end < path.length)
        {
            end = path.indexOf('/', end + 1);
            if (end == size_t.max)
                end = path.length;
            const prefix = path[0 .. end];
            auto st = statPath(v, prefix, StatMask.basic);
            if (st.hasError)
                return null;
            if (st.value.kind == EntryKind.symlink)
                return prefix ~ " is a link, which the store refuses (symlinkRefused)";
        }
        return null;
    }

    // Creates `staging/<stage>` and opens it; sets `note` and returns false on error.
    private bool prepareStage(string stage, out D staging, out D entry)
    {
        static if (readOnly)
            return false;
        else
        {
            import core.lifetime : move;

            auto s = writeV().walk("staging");
            if (s.hasError)
                return failed("no staging directory") !is null;
            if (s.value.mkdirAt(stage).hasError)
                return failed("cannot create a staging entry") !is null;
            auto e = s.value.walk(stage);
            if (e.hasError)
                return failed("cannot open the staging entry") !is null;
            staging = move(s.value);
            entry = move(e.value);
            return true;
        }
    }

    // Moves an existing unleased result at `key` to `trash/` for replacement.
    private void trashExistingForReplace(string key, scope bool delegate(string holder) alive, bool noteWait)
    {
        static if (!readOnly)
        {
            final switch (trashUnleased(key, alive, () => unpruned(), keep: true))
            {
            case Trashed.leased:
                replaceWaits = true;
                if (noteWait)
                    note = "replacing " ~ key ~ " waits for a live lease another process holds on it";
                break;
            case Trashed.moved:
                trashedOld = true;
                break;
            case Trashed.failed:
                note = "cannot move the published result " ~ key ~ " to trash/";
                break;
            }
        }
    }

    /**
    Publishes the directory `name` in `parent`, which must lie beneath the
    same root, under `record.resultKey` (BGS2): it moves to a staging entry
    beside its record, the entry is renamed into `results/`, and `name`
    becomes a link to the published `out/`, written as `linkTarget`, the
    path from `parent` to `<store>/results/<key>/out` (`{}` standing for the
    key). Returns the record of what `name` names afterwards: this one
    (`&record`), or the one a concurrent producer published first (BGS3),
    with `note` naming the outputs that differ. Null when nothing was
    published, with `note` saying why: `name` is then as it was.

    With `replacing` (BGS7), a result already published under the key moves
    to `trash/` first, unless a live process other than this one leases it,
    which `alive` decides (BGS5): then it stays, and `note` names the lease
    the replacement waits for. The key stays marked until this entry took
    the old one's place, so no lookup reads the key in between.
    */
    const(ResultRecord)* publish(P)(ref P parent, string name, const ref ResultRecord record,
        string linkTarget, bool replacing = false, scope bool delegate(string holder) alive = null)
    {
        import std.array : replace;

        static if (readOnly)
            return failed("store is read-only");
        else
        {
        note = null;
        replaceWaits = false;
        trashedOld = false;
        const key = record.resultKey;
        if (!isValidKey(key))
            return failed("the result key is not one the store accepts");
        const stage = text(key[0 .. key.length < 16 ? $ : 16], "-", holder, "-", staged++);
        D staging, entry;
        if (!prepareStage(stage, staging, entry))
            return null;
        // BGS5: marked before the store grows, so a crash after the rename
        // still leaves the next run its eviction.
        grew();
        if (entry.writeFileAtomic("record", record.text).hasError)
            return failed("cannot write the record");
        if (parent.renameAt(name, entry, "out").hasError)
            return failed("cannot move the outputs into staging");
        if (beforePublication !is null)
            beforePublication(key);

        // BGS4: a published result this run reads unleased could move under it.
        if (!lease(key))
        {
            cast(void) entry.renameAt("out", parent, name);
            return failed("cannot lease the result");
        }
        scope (exit)
            unmark(key);
        if (replacing && published(key))
            trashExistingForReplace(key, alive, noteWait: true);
        auto results = v.walk("results");
        const(ResultRecord)* published = &record;
        // A replacement that waits publishes nothing, and nothing is published
        // while another process moves the key's result (BGS5): this lease came
        // first, or that process's leases scan would have seen it. Once this
        // moved the old result the key is its own: a later mark meets this
        // lease and moves nothing.
        if (replaceWaits || !trashedOld && markedByOthers(key) || results.hasError
            || !install(staging, stage, results.value, key))
        {
            // BGS3: the first rename won; adopt its entry, if it is whole. A
            // corrupt one goes to `discarded`; the note stays this one's.
            const kept = note;
            lastDiscardMoved = false;
            string[] required;
            foreach (ref o; record.outputs)
                required ~= o.path;
            const(ResultRecord)* winner = find(key, required);
            note = kept;
            // A corrupt entry the lookup moved aside (BGS6) leaves the key to
            // this one: published by a second rename, or, when another
            // publication took it first, adopted.
            if (winner is null && lastDiscardMoved && !replaceWaits && !markedByOthers(key) && !results.hasError)
            {
                if (install(staging, stage, results.value, key))
                    winner = &record;
                else
                    winner = find(key, required);
                note = kept;
            }
            if (winner is null)
            {
                // Put the outputs back: they serve this run (BGS2). No
                // published result waits for a lease any more, unless
                // another process marks it while it moves it.
                replaceWaits = replaceWaits && markedByOthers(key);
                cast(void) entry.renameAt("out", parent, name);
                return failed("cannot publish the entry");
            }
            const differing = differences(*winner, record);
            if (differing.length)
                note ~= (note.length ? "; " : "") ~ "nondeterministic: result " ~ key ~ " differs in " ~ differing;
            auto trash = v.walk("trash");
            if (!trash.hasError)
                cast(void) staging.renameAt(stage, trash.value, stage);
            published = winner;
        }
        if (parent.symlinkAt(name, linkTarget.replace("{}", key)).hasError)
            note ~= (note.length ? "; " : "") ~ "cannot link " ~ name ~ " to the result";
        return published;
        }
    }

    /**
    Publishes a single-file blob under caller-chosen `key` (BGS13) with
    BLAKE3 digest recording, atomic staging rename, lease journaling, and
    eviction tracking, without requiring a caller run directory or symlink.
    */
    bool putBlob(string key, string task, scope const(ubyte)[] bytes,
        string toolchain = "blob", bool replacing = false,
        scope bool delegate(string holder) alive = null)
    {
        import sparkles.base.hash.blake3 : blake3;

        static if (readOnly)
            return failed("store is read-only") !is null;
        else
        {
        note = null;
        replaceWaits = false;
        trashedOld = false;
        if (!isValidKey(key))
            return failed("the blob key is not one the store accepts") !is null;
        const stage = text("blob-", key[0 .. key.length < 16 ? $ : 16], "-", holder, "-", staged++);
        D staging, entry;
        if (!prepareStage(stage, staging, entry))
            return false;
        if (entry.mkdirAt("out").hasError)
            return failed("cannot create staging out directory") !is null;
        auto outDir = entry.walk("out");
        if (outDir.hasError || outDir.value.writeFileAtomic("blob", bytes).hasError)
            return failed("cannot write blob") !is null;

        ResultRecord record;
        record.task = task;
        record.toolchain = toolchain;
        record.declaredKey = key;
        record.resultKey = key;
        record.status = 0;
        record.outputs = [OutputRecord("blob", bytes.length, false, blake3(bytes))];

        grew();
        if (entry.writeFileAtomic("record", record.text).hasError)
            return failed("cannot write the record") !is null;
        if (!lease(key))
            return failed("cannot lease the result") !is null;

        scope (exit)
            unmark(key);
        if (replacing && published(key))
            trashExistingForReplace(key, alive, noteWait: false);
        auto results = v.walk("results");
        if (replaceWaits || (!trashedOld && markedByOthers(key)) || results.hasError
            || !install(staging, stage, results.value, key))
        {
            auto trash = v.walk("trash");
            if (!trash.hasError)
                cast(void) staging.renameAt(stage, trash.value, stage);
            if (replaceWaits || replacing)
                return false;
            return find(key, ["blob"]) !is null;
        }
        return true;
        }
    }

    /**
    Reads a single blob previously published with $(LREF putBlob) under `key`,
    looking it up as `find` does and verifying its BLAKE3 digest (BGS13).
    Sets `corrupt = true` only when the lookup found the entry corrupt
    (BGS6) or the bytes read do not match the recorded digest. A blob that
    is absent, marked, or gone by the time it is read is a plain miss.
    */
    bool readBlob(string key, out ubyte[] bytes, out bool corrupt)
    {
        import std.array : appender;
        import sparkles.base.hash.blake3 : blake3;

        corrupt = false;
        const found = discarded.length;
        const rec = find(key, ["blob"]);
        if (rec is null)
        {
            corrupt = discarded.length > found;
            return false;
        }
        auto dir = v.walk("results/" ~ key ~ "/out");
        if (dir.hasError)
            return false;
        auto sink = appender!(ubyte[])();
        if (dir.value.readFile("blob", sink).hasError)
            return false;
        auto data = sink[];
        foreach (ref const o; rec.outputs)
            if (o.path == "blob" && blake3(data) != o.digest)
            {
                corrupt = true;
                return false;
            }
        bytes = data;
        return true;
    }

    /// ditto
    bool readBlob(string key, out ubyte[] bytes)
    {
        bool corrupt;
        return readBlob(key, bytes, corrupt);
    }

    /// Records `preimage`, the declared key's, as the one `task` last
    /// published (BGS8); a newer one replaces it.
    void recordPreimage(string task, scope const(char)[] preimage)
    {
        static if (!readOnly)
        {
            auto dir = writeV().walkAll("preimages");
            if (!dir.hasError && !dir.value.writeFileAtomic(taskFileName(task),
                    "format " ~ formatVersion.text ~ "\ntask " ~ task ~ "\n" ~ preimage).hasError)
                grew();
        }
    }

    /// The preimage `task` last published, without its header; null when
    /// none is recorded.
    string preimage(string task)
    {
        string source;
        if (!readAll(v, "preimages/" ~ taskFileName(task), source))
            return null;
        const header = "format " ~ formatVersion.text ~ "\ntask " ~ task ~ "\n";
        return source.startsWith(header) ? source[header.length .. $] : null;
    }

    /**
    BGK5: the file system's clock, as the store's directory holds it: the
    modification time of a probe file written now, and the device it lies
    on. False when no probe can be written.
    */
    bool probeClock(out long nowNs, out ulong device)
    {
        import sparkles.base.vfs.types : StatMask;

        static if (readOnly)
            return false;
        else
        {
            if (writeV().writeFileAtomic("clock-probe", holder).hasError)
                return false;
            auto st = v.statAt("clock-probe", StatMask.mtime);
            if (st.hasError || !st.value.hasMtime)
                return false;
            nowNs = st.value.mtimeNs;
            device = st.value.device;
            return true;
        }
    }

    /**
    BGK5: the digest cached for `path`, if its identity tuple (`st`: device,
    inode, size, modification and change times) is the one recorded with it
    and neither time is later than the recording time minus two seconds,
    git's rule for racily clean entries. A file whose times are not old
    enough is rehashed by the caller.
    */
    bool cachedDigest(string path, const ref Stat st, out ubyte[32] digest)
    {
        import std.conv : ConvException, parse;
        import std.algorithm.iteration : splitter;

        // The directory is held: a tree's digest reads one file here for each
        // file in it, and what they hold vouches for itself.
        if (!digestsHeld)
        {
            import core.lifetime : move;

            auto d = v.walk("digests");
            if (d.hasError)
                return false;
            digestsDir = move(d.value);
            digestsHeld = true;
        }
        string source;
        if (!readAll(digestsDir, taskFileName(path), source))
            return false;
        enum head = "format " ~ formatVersion.text ~ "\n";
        if (!source.startsWith(head))
            return false;
        static immutable fields = ["dev", "ino", "size", "mtime", "ctime", "recorded"];
        long[fields.length] n;
        bool[fields.length] have;
        const(char)[] hex, recordedPath;
        foreach (line; source[head.length .. $].splitter('\n'))
        {
            static const(char)[] after(const(char)[] line, string keyword)
                => line.length > keyword.length && line[0 .. keyword.length] == keyword && line[keyword.length] == ' '
                    ? line[keyword.length + 1 .. $] : null;

            foreach (i, field; fields)
                if (auto rest = after(line, field))
                {
                    try
                        n[i] = parse!long(rest);
                    catch (ConvException)
                        return false;
                    if (rest.length)
                        return false;
                    have[i] = true;
                }
            if (auto rest = after(line, "digest"))
                hex = rest;
            if (auto rest = after(line, "path"))
                recordedPath = rest;
        }
        enum long margin = 2_000_000_000;
        const recorded = n[5];
        if (recordedPath != path || !have[5] || !have[0] || !have[1] || !have[2] || !have[3] || !have[4])
            return false;
        if (n[0] != cast(long) st.device || n[1] != cast(long) st.inode || n[2] != cast(long) st.size
            || n[3] != st.mtimeNs || n[4] != st.ctimeNs)
            return false;
        if (st.mtimeNs >= recorded - margin || st.ctimeNs >= recorded - margin)
            return false;
        return parseHex(hex, digest);
    }

    /// Records `digest` for `path` with its identity tuple and the
    /// recording time `recordedNs`, the probe's (BGK5).
    void cacheDigest(string path, const ref Stat st, long recordedNs, const ref ubyte[32] digest)
    {
        static if (!readOnly)
        {
            auto dir = writeV().walkAll("digests");
            if (!dir.hasError)
                cast(void) dir.value.writeFileAtomic(taskFileName(path), text("format ", formatVersion, "\npath ", path,
                    "\ndev ", st.device, "\nino ", st.inode, "\nsize ", st.size, "\nmtime ", st.mtimeNs, "\nctime ",
                    st.ctimeNs, "\nrecorded ", recordedNs, "\ndigest ", hexOf(digest), "\n"));
        }
    }

    /// BGS12: the whole-run record kept under `key`, or null.
    string fastRecord(string key)
    {
        string source;
        return readAll(v, "fast/" ~ key, source) ? source : null;
    }

    /// BGS12: keeps `text` as the whole-run record under `key`, replacing
    /// the one there; past `fastRecordBound`, the least recently written go.
    void keepFastRecord(string key, string text_)
    {
        static if (!readOnly)
        {
            auto dir = writeV().walkAll("fast");
            if (dir.hasError || dir.value.writeFileAtomic(key, text_).hasError)
                return;
            auto all = oldestFirst("fast");
            foreach (ref e; all.length > fastRecordBound ? all[0 .. $ - fastRecordBound] : null)
                if (e.name != key)
                    cast(void) dir.value.unlinkAt(e.name);
        }
    }

    /// BGS12: removes the whole-run record under `key`, if any.
    void dropFastRecord(string key)
    {
        static if (!readOnly)
        {
            auto dir = writeV().walk("fast");
            if (!dir.hasError)
                cast(void) dir.value.unlinkAt(key);
        }
    }

    /// The digest record an evicted `resultKey` left (BGS5), or null.
    ResultRecord* record(string resultKey)
    {
        if (!isValidKey(resultKey))
            return null;
        string source;
        if (!readAll(v, "records/" ~ resultKey, source))
            return null;
        auto r = new ResultRecord;
        if (!parseRecord(source, *r) || r.resultKey != resultKey)
            return null;
        return r;
    }

    /// BGS12: the metadata of `path`, beneath `<store>`, under `identityMask`;
    /// false with `missing` when there is none, false alone when it cannot be
    /// read.
    bool entryStat(string path, out Stat st, out bool missing)
    {
        auto s = statPath(v, path, identityMask);
        if (s.hasError)
        {
            missing = s.error.kind == ErrorKind.notFound;
            return false;
        }
        st = s.value;
        return true;
    }

    /// BGS12: the record of the result published under `resultKey`, read
    /// without a lease or a check; null when there is none to parse.
    ResultRecord* publishedRecord(string resultKey)
    {
        if (!isValidKey(resultKey))
            return null;
        string source;
        auto r = new ResultRecord;
        if (!readAll(v, "results/" ~ resultKey ~ "/record", source) || !parseRecord(source, *r)
            || r.resultKey != resultKey)
            return null;
        return r;
    }

    /// Whether `resultKey`'s result is published.
    bool published(string resultKey)
    {
        if (!isValidKey(resultKey))
            return false;
        string source;
        return readAll(v, "results/" ~ resultKey ~ "/record", source);
    }

    /**
    Leases `resultKey` for the rest of this process's run (BGS4): appends
    it to this process's lease journal, one `write`. The journal's
    modification time is the result's recency (BGS5, D38). False when the
    key is not one the store accepts (`isValidKey`), when the store is
    read-only (it holds nothing, and its lookups borrow instead, `find`),
    or when the journal is not open or an append to it failed: every later
    lease then fails too, so no lease is half written.
    */
    bool lease(string resultKey)
    {
        static if (readOnly)
            return false; // a read-only store holds nothing; its lookups borrow (`find`)
        else
        {
            if (!isValidKey(resultKey))
                return false;
            if (resultKey in leasedNow)
                return true;
            if (!appendJournal(resultKey ~ "\n") && !leaseFile(resultKey))
                return false;
            leasedNow[resultKey] = true;
            leased ~= resultKey;
            return true;
        }
    }

    /// BGS12: leases every key of `keys` as `lease` does, in one append.
    bool leaseAll(const string[] keys)
    {
        static if (readOnly)
            return false;
        else
        {
            foreach (k; keys)
                if (!isValidKey(k))
                    return false;
            string lines;
            foreach (k; keys)
                if (k !in leasedNow)
                    lines ~= k ~ "\n";
            if (lines.length && !appendJournal(lines))
                foreach (k; keys)
                    if (k !in leasedNow && !leaseFile(k))
                        return false;
            foreach (k; keys)
                if (k !in leasedNow)
                {
                    leasedNow[k] = true;
                    leased ~= k;
                }
            return true;
        }
    }

    // BGS4: a lease the journal could not take (a full file system takes no
    // byte): an empty file, `leases/<key>/<holder>`, which a remover reads
    // beside the marks. Removed when the leases end.
    private bool leaseFile(string key)
    {
        static if (readOnly)
            return false;
        else
        {
            enum mode = OpenMode(Access.write, Disposition.createOrTruncate);
            // Another holder's mark may remove the key's directory once it is
            // empty, between making it and creating the file: made again.
            foreach (attempt; 0 .. 3)
            {
                auto dir = writeV().walkAll("leases/" ~ key);
                if (!dir.hasError && !dir.value.openFile!mode(holder).hasError)
                {
                    fileLeased ~= key;
                    return true;
                }
            }
            return false;
        }
    }

    private string[] fileLeased; // the keys `leaseFile` leased

    // Whether this store's own current leases name `key` (BGS5).
    private bool holdsItself(string key) const => (key in leasedNow) !is null || fileLeased.canFind(key);

    // Appends `lines` to the lease journal, whole or not at all.
    private bool appendJournal(string lines)
    {
        static if (readOnly)
            return false;
        else
        {
            if (!journaling)
                return false;
            auto rest = cast(const(ubyte)[]) lines;
            while (rest.length)
            {
                auto n = journal.write(rest);
                if (n.hasError || n.value == 0)
                {
                    // A partial line would run into the next: no more leases.
                    journaling = false;
                    return false;
                }
                rest = rest[n.value .. $];
            }
            return true;
        }
    }

    // BGS5: the store grew; the next run evicts, whatever it publishes.
    private void grew()
    {
        static if (!readOnly)
        {
            enum mode = OpenMode(Access.write, Disposition.createOrTruncate);
            if (statPath(v, evictionDueMarker).hasError)
                cast(void) writeV().openFile!mode(evictionDueMarker);
        }
    }

    /// BGS12: leases `resultKey` as a lookup does, then checks that no other
    /// process marks it (BGS4): false when either says the lookup would miss.
    bool hold(string resultKey) => lease(resultKey) && !markedByOthers(resultKey);

    /// BGS12: `hold` for every key of `keys`, leased in one append before any
    /// mark is read: the first key a lookup would miss on, or null.
    string holdAll(const string[] keys)
    {
        if (!leaseAll(keys))
            return keys.length ? keys[0] : null;
        // The marks from one listing of `leases/`, read after the append: a
        // key with no directory there has no mark (BGS5's mark makes it).
        bool complete;
        bool[string] marked;
        foreach (k; names("leases", complete))
            marked[k] = true;
        foreach (k; keys)
            if ((!complete || k in marked) && markedByOthers(k))
                return k;
        return null;
    }

    /// BGS6: whether this hit is among those rehashed, drawn as a lookup
    /// draws it.
    bool sampledHit() => hashSample > 0 && (hashSample >= 1 || sampled(hashSample));

    /// Every published result, with its output bytes and recency (BGS7).
    StoreEntry[] entries()
    {
        import sparkles.base.vfs.types : StatMask;

        StoreEntry[] all;
        // BGS5: when a lease on each was last written: the fold's log, and
        // the journals since it.
        const leasedAt = journalRecency();
        auto results = v.walk("results");
        foreach (key; names("results"))
        {
            string source;
            ResultRecord r;
            if (!readAll(v, "results/" ~ key ~ "/record", source) || !parseRecord(source, r))
                continue;
            StoreEntry e = StoreEntry(key, r.task, r.toolchain);
            foreach (ref o; r.outputs)
                e.bytes += o.size;
            // A result no lease names is dated by its publication.
            if (!results.hasError)
            {
                auto st = results.value.statAt(key, StatMask.mtime);
                if (!st.hasError)
                    e.recency = st.value.mtimeNs;
            }
            if (auto t = key in leasedAt)
                if (*t > e.recency)
                    e.recency = *t;
            all ~= e;
        }
        return all;
    }

    /// The bytes of the records the store keeps: manifest lists, probe
    /// blocks, digest records and preimages (BGS5's second bound).
    ulong recordBytes()
    {
        ulong n;
        foreach (dir; ["manifests", "records", "preimages", "probes"])
        {
            auto d = v.walk(dir);
            if (d.hasError)
                continue;
            foreach (name; names(dir))
            {
                auto st = d.value.statAt(name);
                if (!st.hasError)
                    n += st.value.size;
            }
        }
        return n;
    }

    /// Whether another process holds a live lease or mark on `resultKey`:
    /// `alive` says whether a holder still runs. A mark is read first, then
    /// every other live holder's lease journal (BGS4, BGS5). A dead holder's
    /// mark is reclaimed, by its own name. A lease directory, a journal or
    /// the holders' listing that cannot be read counts as held.
    bool leasedByOthers(string resultKey, scope bool delegate(string holder) alive)
    {
        if (marksByOthers(resultKey, alive))
            return true;
        return journalsLease(resultKey, alive);
    }

    // Whether another live process marks `key` (BGS5), reclaiming a dead
    // one's mark by its name; an unreadable lease directory counts as one.
    private bool marksByOthers(string key, scope bool delegate(string holder) alive)
    {
        auto dir = v.walk("leases/" ~ key);
        if (dir.hasError)
            return dir.error.kind != ErrorKind.notFound;
        bool complete;
        const all = names("leases/" ~ key, complete);
        bool live = !complete;
        foreach (h; all)
        {
            // A repair's lock (BGS6) is live while its holder runs; only the
            // next repair takes over a dead one.
            if (h.startsWith(repairLock) && h != repairLock)
                continue; // a lock a takeover set aside: its taker's to remove
            if (h == repairLock)
            {
                string owner;
                if (!readAll(dir.value, h, owner) || owner != holder && alive(owner))
                    live = true;
                continue;
            }
            const who = h.startsWith(markPrefix) ? h[markPrefix.length .. $] : h;
            if (who == holder)
                continue;
            if (alive(who))
                live = true;
            else static if (!readOnly)
                cast(void) dir.value.unlinkAt(h);
        }
        return live;
    }

    /**
    Garbage collection (BGS5): empties `trash/`, removes the staging entries
    and marks of holders that no longer run, moves their journals to
    `ended/`, and folds the ended journals into `recency.log`. Returns how many
    entries went.
    */
    size_t collectGarbage(scope bool delegate(string holder) alive)
    {
        static if (readOnly)
            return 0;
        else
        {
        size_t n;
        auto trash = v.walk("trash");
        if (!trash.hasError)
            foreach (name; names("trash"))
                if (!trash.value.removeTree(name).hasError)
                    ++n;
        auto staging = v.walk("staging");
        if (!staging.hasError)
            foreach (name; names("staging"))
            {
                // `<key prefix>-<pid>-<start>-<n>`: its producer's holder name.
                const parts = name.splitter('-').array;
                if (parts.length >= 4 && !alive(parts[$ - 3] ~ "-" ~ parts[$ - 2]) && !staging.value.removeTree(name).hasError)
                    ++n;
            }
        auto leases = v.walk("leases");
        foreach (key; names("leases"))
        {
            cast(void) marksByOthers(key, alive);
            if (!leases.hasError && key != marking)
                cast(void) leases.value.rmdirAt(key); // only when nothing is left in it
        }
        // BGS10: the holder files of processes that ended, which are their
        // journals: kept in `ended/` for their recency until folded.
        auto holders = v.walk("holders");
        auto ended = v.walk("ended");
        if (!holders.hasError)
            foreach (h; names("holders"))
                if (h != holder && !alive(h))
                    if (ended.hasError || holders.value.renameAt(h, ended.value, h ~ ".dead").hasError)
                        cast(void) holders.value.unlinkAt(h);
        foldJournals();
        n += sweepProbes();
        return n;
        }
    }

    /**
    Verification (BGS6, BGS7): rehashes every recorded output of the results
    `keys` names, or of every result when null, each leased while it is
    rehashed. A result that differs is moved to `trash/`, unless another
    entry took its place meanwhile. Returns the keys found corrupt. A
    read-only store borrows each result instead (BGS4), and reports one
    corrupt only if nothing marks it and the key still names the entry it
    read once it has read it.
    */
    string[] verify(const string[] keys = null)
    {
        import sparkles.base.hash.blake3 : blake3;

        string[] corrupt;
        foreach (key; keys !is null ? keys.dup : names("results"))
        {
            // Leased as a lookup is (BGS4): no eviction or removal moves it
            // while it is rehashed, and one being moved is not examined.
            ulong[2] seen;
            static if (readOnly)
                const leased = isValidKey(key);
            else
                const leased = lease(key);
            if (!leased || markedByOthers(key) || !identityOf(key, seen))
                continue;
            // A borrowed result is judged only while it is still the one read.
            bool current()
            {
                static if (readOnly)
                {
                    ulong[2] now;
                    return !markedByOthers(key) && identityOf(key, now) && now == seen;
                }
                else
                    return true;
            }
            // A record missing, of another kind, malformed or another key's is
            // corrupt, as a lookup finds it (`find`); one in another format or
            // unreadable is left.
            string source;
            ResultRecord r;
            auto st = statPath(v, "results/" ~ key ~ "/record");
            string broken;
            if (st.hasError ? st.error.kind == ErrorKind.notFound : st.value.kind != EntryKind.regular)
                broken = "its record is missing or no regular file";
            else if (!readAll(v, "results/" ~ key ~ "/record", source))
                continue;
            else if ((!parseRecord(source, r) || r.resultKey != key) && !otherFormat(source))
                broken = "its record does not parse as this key's";
            else if (!r.resultKey.length || r.resultKey != key)
                continue;
            if (broken.length)
            {
                if (!current())
                    continue;
                corrupt ~= key;
                discard(key, broken, seen);
                continue;
            }
            foreach (ref o; r.outputs)
            {
                ubyte[] bytes;
                // An output gone or of another kind is corrupt; one this process
                // cannot read (a permission, an I/O error) is left, as a lookup
                // leaves it.
                const at = "results/" ~ key ~ "/out/" ~ o.path;
                bool gone;
                if (!readBytes(v, at, bytes))
                {
                    auto there = statPath(v, at);
                    // Gone or of another kind is corrupt; anything else (a
                    // permission on the file or a directory above it) is not.
                    if (there.hasError ? there.error.kind != ErrorKind.notFound
                            && there.error.kind != ErrorKind.notADirectory : there.value.kind == EntryKind.regular)
                        continue;
                    gone = true;
                }
                if (gone || bytes.length != o.size || blake3(bytes) != o.digest)
                {
                    if (!current())
                        break;
                    corrupt ~= key;
                    discard(key, "output " ~ o.path ~ " does not match its digest", seen);
                    break;
                }
            }
        }
        return corrupt;
    }

    /**
    Removal (BGS7): moves to `trash/` every result whose record `which`
    selects, waiting for none: a result another live process leases (BGS5)
    is left, and reported in `held`. Returns the keys removed.
    */
    string[] remove(scope bool delegate(const ref ResultRecord) which,
        scope bool delegate(string holder) alive, out string[] held)
    {
        static if (readOnly)
            return null;
        else
        {
        string[] removed;
        foreach (key; names("results"))
        {
            string source;
            ResultRecord r;
            if (!readAll(v, "results/" ~ key ~ "/record", source) || !parseRecord(source, r) || !which(r))
                continue;
            final switch (trashUnleased(key, alive, () => unpruned()))
            {
            case Trashed.leased:
                held ~= key;
                break;
            case Trashed.moved:
                removed ~= key;
                break;
            case Trashed.failed:
                break;
            }
        }
        return removed;
        }
    }

    /// Whether the store has a digest record of the result `key`.
    bool hasRecord(string key) => !statPath(v, "records/" ~ key).hasError;

    /// Drops the digest record that eviction leaves of the result `key`
    /// (BGS5), so no later run is served its digests; whether there was one.
    /// A read-only store drops nothing.
    bool forgetRecord(string key)
    {
        static if (readOnly)
            return false;
        else
        {
            auto records = writeV().walk("records");
            return !records.hasError && !records.value.unlinkAt(key).hasError;
        }
    }

    /**
    Eviction (BGS5): while the results' output bytes exceed `resultsBound`,
    or the records' bytes `recordsBound`, removes the least recently used
    first, down to 90 % of the bound. A result with a live lease is skipped
    and its overshoot reported. An evicted result keeps its record under
    `records/<key>`: its outputs' digests and sizes and its status. With
    `reclaim`, each result evicted is also removed from `trash/`, so its
    bytes are free when this returns; another evictor's entries there are
    left to it (ci CIC23's disk gate).
    */
    EvictionReport evict(ulong resultsBound, ulong recordsBound, scope bool delegate(string holder) alive,
        bool reclaim = false)
    {
        import std.algorithm.sorting : sort;

        static if (readOnly)
            return EvictionReport.init;
        else
        {

        // The mark is claimed before the scan: whatever grows the store from
        // now on marks it again, and a crash before the scan ends leaves the
        // claim, which the next run evicts for as for the mark.
        const claim = evictionDueMarker ~ "." ~ holder;
        cast(void) v.renameAt(evictionDueMarker, v, claim);
        // A crashed evictor's claim: this scan covers it.
        foreach (name; names(""))
            if (name.startsWith(evictionDueMarker ~ ".") && name != claim
                && (alive is null || !alive(name[evictionDueMarker.length + 1 .. $])))
                cast(void) v.unlinkAt(name);

        EvictionReport report;
        auto all = entries().sort!((a, b) => a.recency < b.recency).release;
        ulong total;
        foreach (ref e; all)
            total += e.bytes;
        report.resultBytes = total;
        if (total > resultsBound)
        {
            const target = resultsBound / 10 * 9;
            foreach (ref e; all)
            {
                if (total <= target)
                    break;
                void record()
                {
                    // The digest record first, so a crash between the two
                    // leaves a record beside a published result, never
                    // neither (BGS5).
                    string source;
                    cast(void) readAll(v, "results/" ~ e.key ~ "/record", source);
                    auto records = v.walkAll("records");
                    if (!source.length || records.hasError || records.value.writeFileAtomic(e.key, source).hasError)
                        unpruned(); // no digest record will serve its manifests
                }
                // BGS5: this process's own leases hold too: it may have handed
                // the result's path to a compiler or a linker that still runs.
                // Only removal and replacement pass over them (BGS7).
                const moved = holdsItself(e.key) ? Trashed.leased
                    : trashUnleased(e.key, alive, &record, keep: true);
                if (moved == Trashed.leased)
                    report.leased ~= e.key;
                if (moved != Trashed.moved)
                    continue;
                unmark(e.key);
                if (reclaim)
                {
                    auto trash = v.walk("trash");
                    if (!trash.hasError)
                        cast(void) trash.value.removeTree(lastTrashed);
                }
                total -= e.bytes;
                report.evicted ~= e.key;
            }
        }
        report.resultBytes = total;
        // The records' bound, cheapest loss first: the manifests no result
        // serves; the probe blocks no list names; the least recently written
        // preimages, which only explain misses; the least recently written
        // digest records, then the manifests those left without a result; and
        // last the least recently used manifest lists themselves (a hit
        // leases its result, which dates the list), and the blocks those
        // named. A compile whose list went misses once and records it anew.
        ulong records = recordBytes();
        if (records > recordsBound)
        {
            const target = recordsBound / 10 * 9;
            pruneManifests(report.recordsDropped);
            records = recordBytes();
            if (records > target)
            {
                report.recordsDropped += sweepProbes();
                records = recordBytes();
            }
            size_t listsDropped;
            foreach (dir; ["preimages", "records", "manifests"])
            {
                if (records <= target)
                    break;
                if (dir == "manifests")
                {
                    pruneManifests(report.recordsDropped);
                    records = recordBytes();
                }
                auto d = v.walk(dir);
                if (d.hasError)
                    continue;
                foreach (ref e; oldestFirst(dir))
                {
                    if (records <= target)
                        break;
                    if (dir == "records")
                        unpruned();
                    if (!d.value.unlinkAt(e.name).hasError)
                    {
                        // Another process may have published since the count:
                        // never wrap it, count again.
                        records = e.size > records ? recordBytes() : records - e.size;
                        ++report.recordsDropped;
                        if (dir == "manifests")
                            ++listsDropped;
                    }
                }
            }
            if (listsDropped)
            {
                report.recordsDropped += sweepProbes();
                records = recordBytes();
            }
        }
        report.recordBytes = records;
        // BGS5: the journals of runs that ended, folded into `recency.log`.
        foldJournals();
        // A leased overshoot waits for the next eviction.
        if (report.resultBytes > resultsBound || report.recordBytes > recordsBound)
            grew();
        cast(void) writeV().unlinkAt(claim);
        return report;
        }
    }

    // The entries of `<store>/<dir>` with their sizes, least recently
    // modified first; a manifest list dated by the later of its own write and
    // its leading manifest's result's last lease (BGS5), so a list a
    // hit used, which the hit does not rewrite, counts as used then (BGS5).
    private auto oldestFirst(string dir)
    {
        import std.algorithm.sorting : sort;

        static struct Aged
        {
            string name;
            ulong size;
            long mtime;
        }
        Aged[] all;
        auto d = v.walk(dir);
        if (d.hasError)
            return all;
        const leasedAt = dir == "manifests" ? journalRecency() : null;
        foreach (name; names(dir))
        {
            auto st = d.value.statAt(name, StatMask.mtime);
            if (st.hasError)
                continue;
            long mtime = st.value.mtimeNs;
            if (dir == "manifests")
            {
                string source;
                if (readAll(d.value, name, source))
                {
                    const lead = parseManifestList(source);
                    if (lead.length && lead[0].resultKey.length)
                    {
                        if (auto t = lead[0].resultKey in leasedAt)
                            if (*t > mtime)
                                mtime = *t;
                    }
                }
            }
            all ~= Aged(name, st.value.size, mtime);
        }
        return all.sort!((a, b) => a.mtime < b.mtime || a.mtime == b.mtime && a.name < b.name).release;
    }

    // The names in `<store>/<dir>`, sorted.
    private string[] names(string dir)
    {
        bool complete;
        return names(dir, complete);
    }

    // ditto, and whether the listing ended rather than failed.
    private string[] names(string dir, out bool complete)
    {
        import std.algorithm.sorting : sort;

        string[] result;
        auto d = v.walk(dir);
        if (d.hasError)
            return null;
        auto listing = d.value.list();
        if (listing.hasError)
            return null;
        while (true)
        {
            auto more = listing.value.next();
            if (more.hasError)
                return null;
            if (!more.value)
                break;
            result ~= listing.value.front.name.idup;
        }
        complete = true;
        return result.sort.release;
    }

    private string lastTrashed;

    private enum Trashed { moved, leased, failed }

    /// The prefix of the mark a removal, replacement or eviction makes in a
    /// key's lease directory while it moves the result,
    /// `.moving-<holder>` (BGS4, BGS5).
    enum markPrefix = ".moving-";
    enum repairLock = ".repair"; // BGS6: one repair of a key at a time

    private string marking; // the key this process marks, if any
    private bool lastDiscardMoved; // the last `discard` moved its entry to `trash/`
    /// Whether a lookup since this was cleared met an entry that is corrupt, or
    /// that it could not read (BGS6), as against a mark or a lease.
    bool brokenSeen;

    /*
    BGS5 steps 1 to 5, which removal and replacement share (BGS7): moves
    `results/<key>` into `trash/` unless another live process leases or
    marks it, as `alive` decides. `beforeMove` runs once none does. The
    mark is made before the leases are read, and a lookup reads the marks
    after it made its lease (BGS4): either this sees the lookup's lease, or
    the lookup sees the mark and misses. So no process reads the entry that
    moves, and none needs moving back. Two that mark at once both see the
    other and both wait. With `keep`, the mark of a result that moved stays,
    for the caller to end with `unmark`.
    */
    private Trashed trashUnleased(string key, scope bool delegate(string holder) alive,
        scope void delegate() beforeMove, bool keep = false)
    {
        bool everyone(string) => true;
        if (alive is null)
            alive = &everyone; // none is known to have ended
        if (!mark(key))
            return Trashed.failed;
        bool moved;
        scope (exit)
            if (!keep || !moved)
                unmark(key);
        if (afterMark !is null)
            afterMark(key);
        if (leasedByOthers(key, alive))
            return Trashed.leased;
        if (beforeTrash !is null)
            beforeTrash(key);
        beforeMove();
        moved = moveToTrash(key);
        return moved ? Trashed.moved : Trashed.failed;
    }

    // Makes this process's mark on `key`: its own name, so no other process
    // ever removes it but as a dead holder's.
    private bool mark(string key)
    {
        static if (readOnly)
            return false;
        else
        {
            enum mode = OpenMode(Access.write, Disposition.createOrTruncate);
            foreach (attempt; 0 .. 3) // another holder's release removed the directory
            {
                auto dir = writeV().walkAll("leases/" ~ key);
                if (!dir.hasError && !dir.value.openFile!mode(markPrefix ~ holder).hasError)
                {
                    marking = key;
                    return true;
                }
            }
            return false;
        }
    }

    // Ends this process's mark on `key`.
    private void unmark(string key)
    {
        static if (!readOnly)
        {
            if (marking != key)
                return;
            marking = null;
            auto dir = writeV().walk("leases/" ~ key);
            if (!dir.hasError)
                cast(void) dir.value.unlinkAt(markPrefix ~ holder);
            auto top = writeV().walk("leases");
            if (!top.hasError)
                cast(void) top.value.rmdirAt(key); // only when no other mark is left
        }
    }

    /*
    Whether another process marks `key` as moving its result (BGS5): any
    mark but this process's, unless `holderAlive` says its holder ended,
    when it is removed. A lease directory that cannot be read counts as
    marked.
    */
    private bool markedByOthers(string key)
    {
        auto dir = v.walk("leases/" ~ key);
        if (dir.hasError)
            return dir.error.kind != ErrorKind.notFound;
        bool complete;
        bool marked;
        foreach (h; names("leases/" ~ key, complete))
        {
            if (!h.startsWith(markPrefix) || h == markPrefix ~ holder)
                continue;
            if (holderAlive is null || holderAlive(h[markPrefix.length .. $]))
                marked = true;
            else static if (!readOnly)
                cast(void) dir.value.unlinkAt(h);
        }
        return marked || !complete;
    }

    // Renames `results/<key>` into `trash/` under a unique name.
    private bool moveToTrash(string key)
    {
        static if (readOnly)
            return false;
        else
        {
            auto results = writeV().walk("results");
            auto trash = writeV().walk("trash");
            if (results.hasError || trash.hasError)
                return false;
            lastTrashed = text(key, "-", holder, "-", staged++);
            return !results.value.renameAt(key, trash.value, lastTrashed).hasError;
        }
    }

    /**
    Ends every lease this process holds (BGS4): its journal moves to
    `ended/`, where it keeps dating what it leased until eviction folds it
    into `recency.log` (BGS5), and a new one takes its place.
    */
    void releaseLeases()
    {
        static if (!readOnly)
        {
            endJournal();
            auto holders = writeV().walk("holders");
            if (holders.hasError)
                return;
            cast(void) beginJournal(holders.value);
        }
    }

    /// Ends every lease this process holds, and its holder file, which is its
    /// journal: the layout is no longer in use by it (BGS4, BGS10).
    void close()
    {
        static if (!readOnly)
        {
            endJournal();
            // BGS5: ended journals beyond the bound are folded now, so warm runs
            // that evict nothing do not pile them up.
            if (names("ended").length > endedJournalBound)
                foldJournals();
        }
    }

    // Moves this process's journal to `ended/`, under a name no other
    // journal there has, and forgets what it leased; one that leased nothing
    // dates nothing, and goes. Its holder file goes from `holders/` either way.
    private void endJournal()
    {
        static if (!readOnly)
        {
            foreach (k; fileLeased)
            {
                auto dir = writeV().walk("leases/" ~ k);
                if (!dir.hasError)
                    cast(void) dir.value.unlinkAt(holder);
                auto top = writeV().walk("leases");
                if (!top.hasError)
                    cast(void) top.value.rmdirAt(k); // only when nothing else is left in it
            }
            fileLeased = null;
            destroy(journal);
            journaling = false;
            auto holders = writeV().walk("holders");
            if (!holders.hasError)
            {
                auto ended = writeV().walk("ended");
                const name = text(holder, ".", journalsEnded++);
                if (!leased.length || ended.hasError || holders.value.renameAt(holder, ended.value, name).hasError)
                    cast(void) holders.value.unlinkAt(holder);
            }
            leased = null;
            leasedNow = null;
        }
    }

    // Creates this process's journal, `holders/<holder>`, which must not
    // exist, and writes its first line: the generation that tells it from
    // every journal of the name before it (BGS4).
    private bool beginJournal(ref D holders)
    {
        static if (readOnly)
            return false;
        else
        {
            import core.lifetime : move;

            auto j = openJournal(holders, holder);
            if (j.hasError)
                return false;
            journal = move(j.value);
            journaling = true;
            ubyte[8] generation;
            fillRandomBytes(generation[]);
            // A journal that takes no byte (a full file system) is the holder
            // file still; its leases are files (`leaseFile`).
            cast(void) appendJournal("#" ~ hexOf(generation[]) ~ "\n");
            return true;
        }
    }

    /*
    BGS4: whether another live process leases `key`: whether its journal
    lists it, read after the caller marked the key (BGS5), whole and through
    one handle. Its key set is parsed again only when its generation (its
    first line) or its length changed since this process last read it: a
    journal only grows within a generation. A line not yet ended by a line
    break is not yet a lease, and the lookup that is writing it will meet
    the mark. A holder that has ended (by `alive`) leases nothing. A journal
    or listing that cannot be read counts as a lease.
    */
    private bool journalsLease(string key, scope bool delegate(string holder) alive)
    {
        bool complete;
        const all = names("holders", complete);
        if (!complete)
            return true;
        auto holders = v.walk("holders");
        if (holders.hasError)
            return true;
        foreach (h; all)
        {
            if (h == holder || !alive(h))
                continue;
            // A regular file, read whole; only one gone ended meanwhile, and
            // anything else that cannot be read is held.
            auto st = holders.value.statAt(h);
            if (st.hasError && st.error.kind == ErrorKind.notFound)
                continue;
            if (st.hasError || st.value.kind != EntryKind.regular)
                return true;
            ubyte[] bytes;
            if (!readBytes(holders.value, h, bytes))
            {
                auto again = holders.value.statAt(h);
                if (again.hasError && again.error.kind == ErrorKind.notFound)
                    continue;
                return true;
            }
            size_t first;
            while (first < bytes.length && bytes[first] != '\n')
                ++first;
            const generation = (cast(const(char)[]) bytes[0 .. first]).idup;
            auto seen = h in journalsSeen;
            if (seen is null || seen.generation != generation || seen.size != bytes.length)
            {
                JournalSeen s = JournalSeen(generation, bytes.length);
                foreach (line; journalKeys(bytes))
                    s.keys[line] = true;
                journalsSeen[h] = s;
                seen = h in journalsSeen;
            }
            if (key in seen.keys)
                return true;
        }
        return false;
    }

    /*
    BGS5: when a lease on each result was last written: the latest of the
    time `recency.log` holds for it, which folds record, and of the
    modification time of each journal, live or ended, that lists it.
    */
    private long[string] journalRecency()
    {
        // The journals first, then the log: a fold writes the log before it
        // removes the journals, so each time is seen in one or the other.
        long[string] at;
        foreach (dir; ["holders", "ended"])
        {
            auto d = v.walk(dir);
            if (d.hasError)
                continue;
            foreach (name; names(dir))
            {
                auto st = d.value.statAt(name, StatMask.mtime);
                ubyte[] bytes;
                if (st.hasError || !readBytes(d.value, name, bytes))
                    continue;
                foreach (k; journalKeys(bytes))
                    if (auto t = k in at)
                    {
                        if (st.value.mtimeNs > *t)
                            *t = st.value.mtimeNs;
                    }
                    else
                        at[k] = st.value.mtimeNs;
            }
        }
        foreach (k, t; foldedRecency())
            if (auto have = k in at)
            {
                if (t > *have)
                    *have = t;
            }
            else
                at[k] = t;
        return at;
    }

    // The times `recency.log` holds, by result key: a line each, the time in
    // nanoseconds, a space, the key.
    private long[string] foldedRecency()
    {
        import std.conv : ConvException, to;

        long[string] at;
        string source;
        if (!readAll(v, recencyLog, source))
            return at;
        foreach (line; source.splitter('\n'))
        {
            const space = line.indexOf(' ');
            if (space <= 0)
                continue;
            try
                at[line[space + 1 .. $]] = line[0 .. space].to!long;
            catch (ConvException)
                continue;
        }
        return at;
    }

    /*
    BGS5: folds the ended journals into `recency.log`: each published result
    one lists keeps the later of the time the log held and the time of the
    latest journal listing it, so a fold changes no result's recency; a
    result no longer published leaves the log. The journals go only once the
    log that holds them is written. Two folds at once may lose one's
    journals' times, which only reorders eviction (D38).
    */
    private void foldJournals()
    {
        static if (!readOnly)
        {
            auto ended = writeV().walk("ended");
            if (ended.hasError)
                return;
            long[string] at = foldedRecency();
            string[] folded;
            foreach (name; names("ended"))
            {
                auto st = ended.value.statAt(name, StatMask.mtime);
                ubyte[] bytes;
                if (st.hasError || !readBytes(ended.value, name, bytes))
                    continue;
                folded ~= name;
                foreach (k; journalKeys(bytes))
                    if (auto t = k in at)
                    {
                        if (st.value.mtimeNs > *t)
                            *t = st.value.mtimeNs;
                    }
                    else
                        at[k] = st.value.mtimeNs;
            }
            // A result leaves the log only once it is known gone.
            auto results = v.walk("results");
            if (results.hasError)
                return;
            string log;
            foreach (k, t; at)
            {
                auto st = results.value.statAt(k);
                if (!st.hasError || st.error.kind != ErrorKind.notFound)
                    log ~= text(t, " ", k, "\n");
            }
            if (writeV().writeFileAtomic(recencyLog, log).hasError)
                return;
            foreach (name; folded)
                cast(void) ended.value.unlinkAt(name);
        }
    }


    private const(ResultRecord)* failed(string why)
    {
        note ~= (note.length ? "; " : "") ~ why; // after the lease a replacement waits for
        return null;
    }

    // BGS6: moves a corrupt entry to `trash/` before it goes.
    // Under the key's mark, and only when `results/<key>` is still `seen`,
    // the entry that was examined: one published in its place meanwhile
    // stays (BGS5), and a lookup meanwhile misses rather than reading what
    // moves.
    private ResultRecord* discard(string key, string why, const ulong[2] seen)
    {
        unsettled = true;
        brokenSeen = true;
        note = "corrupt result " ~ key ~ ": " ~ why;
        discarded ~= note;
        static if (readOnly)
            return null;
        else
        {
        unpruned();
        // A mark this process already holds (a replacement's) stays its own.
        const held = marking == key;
        if (!held && !mark(key))
            return null;
        scope (exit)
            if (!held)
                unmark(key);
        // One repair of a key at a time: two that both examined the entry
        // would otherwise move it and then what a publication put in its
        // place. A publication never replaces an entry (`install`), so the
        // entry this repair examined is the one at the key until it moves it.
        if (!lockRepair(key))
            return null;
        scope (exit)
            unlockRepair(key);
        if (beforeTrash !is null)
            beforeTrash(key);
        ulong[2] now;
        if (!identityOf(key, now) || now != seen)
            return null;
        if (beforeRepairRename !is null)
            beforeRepairRename(key);
        auto results = v.walk("results");
        auto trash = v.walk("trash");
        if (results.hasError || trash.hasError)
            return null;
        const name = text(key, "-", holder, "-", staged++);
        if (results.value.renameAt(key, trash.value, name).hasError)
            return null;
        lastDiscardMoved = true;
        // The entry moved must be the one examined, which the repair lock and
        // `install` ensure; should a backend without a no-replace rename have
        // let a publication in, the entry goes back, unless the key is taken
        // again.
        auto st = statPath(trash.value, name, identityMask);
        if (!st.hasError && (st.value.device != seen[0] || st.value.inode != seen[1]))
            lastDiscardMoved = trash.value.renameAt(name, results.value, key).hasError;
        return null;
        }
    }

    // BGS2, BGS6: publishes the staging entry `stage` as `results/<key>`, never
    // in place of an entry there, an empty directory included: a rename
    // that cannot refuse to replace (a backend or file system without one)
    // goes ahead only while the key has no entry, which leaves a window a
    // no-replace rename closes.
    private bool install(S, R)(ref S staging, string stage, ref R results, string key)
    {
        auto r = staging.renameNoReplaceAt(stage, results, key);
        if (!r.hasError)
            return true;
        if (r.error.kind != ErrorKind.unsupported)
            return false;
        ulong[2] taken;
        return !identityOf(key, taken) && !staging.renameAt(stage, results, key).hasError;
    }

    // BGS6: this process's repair of `key`, exclusive: `leases/<key>/.repair`,
    // made new, holding the holder's name. One a process that ended left is
    // taken over once.
    private bool lockRepair(string key)
    {
        static if (readOnly)
            return false;
        else
        {
            import sparkles.base.vfs.types : AtomicDisposition, AtomicMode;

            // Written whole, then linked in without replacing: never empty.
            enum fresh = AtomicMode(AtomicDisposition.createNew);
            foreach (attempt; 0 .. 2)
            {
                auto dir = writeV().walkAll("leases/" ~ key);
                if (dir.hasError)
                    return false;
                auto f = dir.value.writeFileAtomic!fresh(repairLock, holder);
                if (!f.hasError)
                    return true;
                if (f.error.kind != ErrorKind.exists)
                    return false;
                string owner;
                if (!readAll(dir.value, repairLock, owner) || owner == holder
                    || holderAlive is null || holderAlive(owner))
                    return false;
                // A dead holder's lock: moved aside by one rename, which only one
                // taker wins, then removed; the loser tries again.
                const aside = text(repairLock, "-", holder, "-", staged++);
                if (!dir.value.renameAt(repairLock, dir.value, aside).hasError)
                {
                    // Another taker's fresh lock, moved by mistake, goes back.
                    string moved;
                    if (readAll(dir.value, aside, moved) && moved != owner)
                    {
                        cast(void) dir.value.renameNoReplaceAt(aside, dir.value, repairLock);
                        return false;
                    }
                    cast(void) dir.value.unlinkAt(aside);
                }
            }
            return false;
        }
    }

    // Only this process's own lock goes.
    private void unlockRepair(string key)
    {
        static if (!readOnly)
        {
            auto dir = writeV().walk("leases/" ~ key);
            string owner;
            if (!dir.hasError && readAll(dir.value, repairLock, owner) && owner == holder)
                cast(void) dir.value.unlinkAt(repairLock);
        }
    }

    // The identity of `results/<key>`, its device and inode: which entry
    // is there.
    private bool identityOf(string key, out ulong[2] id)
    {
        Stat ignored;
        return identityOf(key, id, ignored);
    }

    // ditto, with the entry's metadata under `identityMask`.
    private bool identityOf(string key, out ulong[2] id, out Stat st)
    {
        auto s = statPath(v, "results/" ~ key, identityMask);
        if (s.hasError || !s.value.hasIdentity)
            return false;
        st = s.value;
        id = [st.device, st.inode];
        return true;
    }
}

/// BGS10: how long an older layout goes unused before a run collects it on
/// its own: a week, so revisions that take turns keep theirs.
enum long defaultLayoutIdleNs = 7L * 24 * 3600 * 1_000_000_000;

/// BGS10: how recent a layout's last use keeps it from any collection but a
/// forced one: an hour, whatever the age asked for.
enum long recentLayoutUseNs = 3600L * 1_000_000_000;

/// The file in a layout directory each run that opens the store touches,
/// whose modification time is the layout's last use (BGS10).
enum layoutStamp = "last-used";

/// A layout directory beneath the store's top directory (BGS10).
struct LayoutInfo
{
    string name;     /// `v<N>`
    uint version_;   /// `N`
    ulong bytes;     /// of the regular files beneath it, when asked for
    /**
    Its last use, in ns since the epoch: the latest modification time of
    its directory and of each entry in it: its `last-used` stamp and its
    clock probe, which every run that opens the store writes, and its
    `holders/`, `leases/`, `staging/`, `results/` and other directories,
    which any entry made or removed in them moves. So a revision that writes
    no stamp or holder file dates it too, from its opening on. 0 when none
    could be read.
    */
    long lastUsedNs;
    /// Whether a live process holds it or leases or marks a key in it, as
    /// `alive` decides (every one, when `alive` is null), or what says so
    /// could not be read.
    bool live;
}

/// Every layout directory beneath `top` (`build`) older than `below`,
/// oldest first, with its size when `sizes` is set.
LayoutInfo[] layouts(D)(ref D top, scope bool delegate(string holder) alive, bool sizes = false,
    uint below = uint.max)
{
    import std.algorithm.sorting : sort;

    LayoutInfo[] all;
    bool complete;
    foreach (name; listNames(top, complete))
    {
        uint n;
        if (!parseLayoutName(name, n) || n >= below)
            continue;
        auto info = LayoutInfo(name, n);
        info.lastUsedNs = lastUseOf(top, name);
        info.live = layoutInUse(top, name, alive);
        if (sizes)
        {
            auto dir = top.walk(name);
            if (!dir.hasError)
                info.bytes = treeBytes(dir.value);
        }
        all ~= info;
    }
    return all.sort!((a, b) => a.version_ < b.version_).release;
}

// The latest modification time of the directory `name` beneath `top` and of
// each entry in it, in ns since the epoch; 0 when none could be read.
private long lastUseOf(D)(ref D top, string name)
{
    long last;
    void see(string path)
    {
        auto st = statPath(top, path, StatMask.mtime);
        if (!st.hasError && st.value.hasMtime && st.value.mtimeNs > last)
            last = st.value.mtimeNs;
    }
    see(name);
    auto dir = top.walk(name);
    if (!dir.hasError)
    {
        bool complete;
        foreach (entry; listNames(dir.value, complete))
            see(name ~ "/" ~ entry);
    }
    return last;
}

// `v<N>`, in its one spelling.
private bool parseLayoutName(string name, out uint n) @safe pure
{
    import std.conv : to;

    if (name.length < 2 || name[0] != 'v' || name.length > 11)
        return false;
    foreach (c; name[1 .. $])
        if (c < '0' || c > '9')
            return false;
    if (name.length > 2 && name[1] == '0')
        return false;
    const wide = name[1 .. $].to!ulong;
    if (wide > uint.max)
        return false;
    n = cast(uint) wide;
    return true;
}

@("build_graph.store.parseLayoutName")
@safe pure unittest
{
    uint n;
    assert(parseLayoutName("v3", n) && n == 3 && parseLayoutName("v12", n) && n == 12);
    assert(!parseLayoutName("v", n) && !parseLayoutName("v03", n) && !parseLayoutName("vx", n));
    assert(!parseLayoutName(".collecting-v2", n) && !parseLayoutName("v99999999999", n));
}

// Whether a live process holds the layout `name` beneath `top`, or leases or
// marks a key in it; true too when what says so cannot be read.
private bool layoutInUse(D)(ref D top, string name, scope bool delegate(string holder) alive)
{
    bool live(string h) => alive is null || alive(h);
    auto holders = top.walk(name ~ "/holders");
    if (holders.hasError)
    {
        if (holders.error.kind != ErrorKind.notFound)
            return true;
        // A revision that makes no holder file writes its holder into the
        // clock probe as it opens the store (BGK5): the latest to open it.
        string probe;
        if (readAll(top, name ~ "/clock-probe", probe) && probe.length && live(probe))
            return true;
    }
    else
    {
        bool read;
        foreach (h; listNames(holders.value, read))
            if (live(h))
                return true;
        if (!read)
            return true;
    }
    auto leases = top.walk(name ~ "/leases");
    if (leases.hasError)
        return leases.error.kind != ErrorKind.notFound;
    bool listed;
    foreach (key; listNames(leases.value, listed))
    {
        auto entries = leases.value.walk(key);
        if (entries.hasError)
        {
            if (entries.error.kind != ErrorKind.notFound)
                return true;
            continue;
        }
        bool read;
        foreach (h; listNames(entries.value, read))
            if (live(h.startsWith(Store!D.markPrefix) ? h[Store!D.markPrefix.length .. $] : h))
                return true;
        if (!read)
            return true;
    }
    return !listed;
}

/**
BGS10: removes, from the store's top directory `top` (`build`), each layout
directory older than `layout` (`v<N>`, N < `layout`) that has gone unused
for `idleNs` (its `lastUsedNs` that long before the file system's clock
now) and that no live process holds, leases a result in or marks a key in
(BGS5), as `alive` decides of each holder: another revision of the build
graph may still be using it. However small `idleNs` is, a layout used
within `recentLayoutUseNs` (an hour) stays unless `force` is set: a revision
that writes no holder file is in use from its opening, before its first
lease, only by what it writes. With `force`, an `idleNs` of 0 or less takes
every such layout however recently used, never one a live process holds.
A layout is renamed aside before its holders and its last use are read
again, so a run that opened it meanwhile keeps it; only then is it removed.
Returns the directories removed.
*/
string[] collectOlderLayouts(D)(ref D top, scope bool delegate(string holder) alive, uint layout = layoutVersion,
    long idleNs = defaultLayoutIdleNs, bool force = false)
{
    import std.process : thisProcessID;

    // What a collection that ended set aside and never removed.
    bool listed;
    foreach (name; listNames(top, listed))
    {
        import std.string : lastIndexOf;

        if (!name.startsWith(".collecting-"))
            continue;
        const by = name[name.lastIndexOf('-') + 1 .. $];
        if (by != text(thisProcessID) && alive !is null && !alive(by) && !layoutInUse(top, name, alive))
            cast(void) top.removeTree(name);
    }
    auto candidates = layouts(top, alive, false, layout);
    if (!candidates.length)
        return null;
    const floor = force || idleNs >= recentLayoutUseNs ? idleNs : recentLayoutUseNs;
    long now;
    if (floor > 0)
    {
        // The file system's clock, which the stamps' times are on.
        const probe = text(".layout-clock-", thisProcessID);
        enum mode = OpenMode(Access.write, Disposition.createOrTruncate);
        if (top.openFile!mode(probe).hasError)
            return null;
        auto st = top.statAt(probe, StatMask.mtime);
        cast(void) top.unlinkAt(probe);
        if (st.hasError || !st.value.hasMtime)
            return null;
        now = st.value.mtimeNs;
    }
    string[] removed;
    foreach (ref l; candidates)
    {
        if (l.live)
            continue;
        bool recent(long last) => floor > 0 && (!last || now - last < floor);
        if (recent(l.lastUsedNs))
            continue;
        // Aside first, then the holders and the last use again: a run that
        // opened it before the rename made its holder file or wrote its
        // clock probe there, and one after makes a new directory.
        const aside = text(".collecting-", l.name, "-", thisProcessID);
        if (top.renameAt(l.name, top, aside).hasError)
            continue;
        if (layoutInUse(top, aside, alive) || recent(lastUseOf(top, aside)))
        {
            cast(void) top.renameAt(aside, top, l.name);
            continue;
        }
        if (!top.removeTree(aside).hasError)
            removed ~= l.name;
    }
    return removed;
}

// The names in `dir`, sorted, and whether the listing ended rather than
// failed.
private string[] listNames(E)(ref E dir, out bool complete)
{
    import std.algorithm.sorting : sort;

    string[] result;
    auto listing = dir.list();
    if (listing.hasError)
        return null;
    while (true)
    {
        auto more = listing.value.next();
        if (more.hasError)
            return result.sort.release;
        if (!more.value)
            break;
        result ~= listing.value.front.name.idup;
    }
    complete = true;
    return result.sort.release;
}

// The bytes of the regular files beneath `dir`, through no link.
private ulong treeBytes(E)(ref E dir)
{
    ulong n;
    bool complete;
    foreach (name; listNames(dir, complete))
    {
        auto st = dir.statAt(name);
        if (st.hasError)
            continue;
        if (st.value.kind == EntryKind.regular)
            n += st.value.size;
        else if (st.value.kind == EntryKind.directory)
        {
            auto sub = dir.walk(name);
            if (!sub.hasError)
                n += treeBytes(sub.value);
        }
    }
    return n;
}

/**
Called with the key of each publication once its staging entry is written,
just before the rename that publishes it: oracle 7 pauses a producer there
to kill it between its write and its rename. Null in every real run.
*/
__gshared void function(string key) @safe beforePublication;

/// The `CACHEDIR.TAG` a store's top directory and the runs' directory hold
/// (BGS7), so backup tools skip them.
enum cacheDirTag = "Signature: 8a477f597d28d172789f06886806bc55\n"
    ~ "# This directory is a cache of sparkles' build graph: results anyone can rebuild.\n"
    ~ "# For information about cache directory tags, see https://bford.info/cachedir/\n";

// A task id as one file name: its digest, since an id holds `:`.
private string taskFileName(string task) @safe pure
{
    import sparkles.base.hash.blake3 : blake3;

    return hexOf(blake3(task));
}

/**
BGS8: the components two preimages disagree on, by name (`arg`, `env`,
`input libs/a.d`, …), in the newer's order, comma-separated: each line of
one that the other lacks.
*/
string preimageDifferences(scope const(char)[] older, scope const(char)[] newer) @safe pure
{
    import std.string : lineSplitter;

    bool[string] before, after;
    foreach (line; older.lineSplitter)
        before[line.idup] = true;
    foreach (line; newer.lineSplitter)
        after[line.idup] = true;
    string s;
    bool[string] named;
    void name(scope const(char)[] line)
    {
        // `input <digest> <path>` names its path; any other, its keyword.
        string n;
        if (line.startsWith("input ") && line.length > 6 + 65)
            n = ("input " ~ line[6 + 65 .. $]).idup;
        else
        {
            size_t space = 0;
            while (space < line.length && line[space] != ' ')
                ++space;
            n = line[0 .. space].idup;
        }
        if (n !in named)
        {
            named[n] = true;
            s ~= (s.length ? ", " : "") ~ n;
        }
    }
    foreach (line; newer.lineSplitter)
        if (line !in before)
            name(line);
    foreach (line; older.lineSplitter)
        if (line !in after)
            name(line);
    return s;
}

/// The outputs two records disagree on, comma-separated; empty when none.
string differences(const ref ResultRecord a, const ref ResultRecord b) @safe pure
{
    string s;
    if (a.status != b.status)
        s = "its exit status";
    foreach (ref x; a.outputs)
    {
        bool same;
        foreach (ref y; b.outputs)
            if (y.path == x.path && y.digest == x.digest && y.size == x.size && y.executable == x.executable)
                same = true;
        if (!same)
            s ~= (s.length ? ", " : "") ~ x.path;
    }
    foreach (ref y; b.outputs)
    {
        bool present;
        foreach (ref x; a.outputs)
            if (x.path == y.path)
                present = true;
        if (!present)
            s ~= (s.length ? ", " : "") ~ y.path;
    }
    return s;
}

/// Lowercase hexadecimal.
string hexOf(scope const(ubyte)[] bytes) @safe pure nothrow
{
    static immutable digits = "0123456789abcdef";
    auto s = new char[bytes.length * 2];
    foreach (i, b; bytes)
    {
        s[2 * i] = digits[b >> 4];
        s[2 * i + 1] = digits[b & 0xF];
    }
    return (() @trusted => cast(string) s)();
}

/// Parses 64 hexadecimal digits.
bool parseHex(scope const(char)[] s, out ubyte[32] digest) @safe pure nothrow @nogc
{
    static int nibble(char c) @safe pure nothrow @nogc
        => c >= '0' && c <= '9' ? c - '0' : c >= 'a' && c <= 'f' ? c - 'a' + 10 : -1;

    if (s.length != 64)
        return false;
    foreach (i; 0 .. 32)
    {
        const hi = nibble(s[2 * i]), lo = nibble(s[2 * i + 1]);
        if (hi < 0 || lo < 0)
            return false;
        digest[i] = cast(ubyte)(hi << 4 | lo);
    }
    return true;
}

/**
`path` beneath `root` with every link it crosses replaced by its target,
one component at a time, as planning's tree resolves one (BGF3): the path a
handle on `root` reads without crossing a link, for a link whose target
climbs out of its own directory but not out of the root. Null when a link
leaves the root, is absolute, or the chain is longer than 40 links.
*/
string resolvedPath(D)(ref D root, string path)
{
    import std.array : join, split;

    string[] done;
    string[] rest = path.split("/");
    size_t links;
    while (rest.length)
    {
        const c = rest[0];
        rest = rest[1 .. $];
        if (c.length == 0 || c == ".")
            continue;
        if (c == "..")
        {
            if (!done.length)
                return null;
            done = done[0 .. $ - 1];
            continue;
        }
        const here = (done ~ c).join("/");
        auto st = statPath(root, here);
        if (!st.hasError && st.value.kind == EntryKind.symlink)
        {
            if (++links > 40)
                return null;
            char[4096] buffer;
            string target;
            if (done.length)
            {
                auto dir = root.walk(done.join("/"));
                if (dir.hasError)
                    return null;
                auto t = dir.value.readlinkAt(c, buffer[]);
                if (t.hasError)
                    return null;
                target = t.value.idup;
            }
            else
            {
                auto t = root.readlinkAt(c, buffer[]);
                if (t.hasError)
                    return null;
                target = t.value.idup;
            }
            if (target.length == 0 || target[0] == '/')
                return null;
            rest = target.split("/") ~ rest;
            continue;
        }
        done ~= c;
    }
    return done.join("/");
}

/// Reads the whole file at the `/`-separated `path` beneath `dir`.
bool readAll(D)(ref D dir, scope const(char)[] path, out string text_)
{
    ubyte[] bytes;
    if (!readBytes(dir, path, bytes))
        return false;
    text_ = (() @trusted => cast(string) bytes)();
    return true;
}

/// ditto, as bytes.
bool readBytes(D)(ref D dir, scope const(char)[] path, out ubyte[] bytes)
{
    Stat ignored;
    return readBytes(dir, path, bytes, ignored, StatMask.basic);
}

/// ditto, with `identity` the open file's metadata under `mask`: what was
/// read, whatever replaced the name since.
bool readBytes(D)(ref D dir, scope const(char)[] path, out ubyte[] bytes, out Stat identity, StatMask mask)
{
    size_t slash = path.length;
    while (slash > 0 && path[slash - 1] != '/')
        --slash;
    bool from(E)(ref E d, scope const(char)[] name)
    {
        import std.array : uninitializedArray;

        // A regular file only: a FIFO left where a record was would block the
        // open, and a lookup with it (BGS6, VFO12).
        auto file = d.openFile!(OpenMode.regularRead)(name);
        if (file.hasError)
            return false;
        // Sized from the open file, one byte over so the read that finds the
        // end needs no growth, and never zeroed: an archive is megabytes.
        static ubyte[] fresh(size_t n) @trusted => uninitializedArray!(ubyte[])(n);
        enum size_t initial = 64 * 1024;
        const st = file.value.stat(mask);
        // A plain read sizes its buffer by guess without it.
        if (st.hasError && mask != StatMask.basic)
            return false;
        if (!st.hasError)
            identity = st.value;
        ubyte[] buffer = fresh(st.hasError || st.value.size >= size_t.max / 2 ? initial
            : cast(size_t) st.value.size + 1);
        size_t n;
        for (;;)
        {
            if (n == buffer.length)
            {
                if (buffer.length > size_t.max / 2)
                    return false;
                auto grown = fresh(buffer.length * 2);
                grown[0 .. n] = buffer[0 .. n];
                buffer = grown;
            }
            auto r = file.value.read(buffer[n .. $]);
            if (r.hasError)
                return false;
            if (r.value == 0)
                break;
            n += r.value;
        }
        bytes = buffer[0 .. n];
        return true;
    }
    if (slash == 0)
        return from(dir, path);
    auto sub = dir.walk(path[0 .. slash - 1]);
    return !sub.hasError && from(sub.value, path[slash .. $]);
}

/// Stats the `/`-separated `path` beneath `dir`, the entry itself, never a
/// link's target.
auto statPath(D)(ref D dir, scope const(char)[] path,
    StatMask mask = StatMask.basic)
{
    import sparkles.base.vfs.types : StatMask;

    size_t slash = path.length;
    while (slash > 0 && path[slash - 1] != '/')
        --slash;
    if (slash == 0)
        return dir.statAt(path, mask);
    auto sub = dir.walk(path[0 .. slash - 1]);
    alias R = typeof(dir.statAt(path, mask));
    if (sub.hasError)
        return R(sub.error);
    return sub.value.statAt(path[slash .. $], mask);
}

private bool word(scope const(char)[] line, string keyword, out string rest) @safe pure
{
    if (line.length > keyword.length && line[0 .. keyword.length] == keyword && line[keyword.length] == ' ')
    {
        rest = line[keyword.length + 1 .. $].idup;
        return true;
    }
    return false;
}

/// A record and a manifest list read back as written; another format is
/// a miss.
@("build_graph.store.encodings")
@safe pure unittest
{
    static ubyte[32] digestOf(ubyte b) @safe pure nothrow @nogc
    {
        ubyte[32] d;
        d[0] = b;
        return d;
    }

    ResultRecord r;
    r.task = "compile:r.leaf:library:ldc:abc";
    r.declaredKey = "d";
    r.resultKey = "k";
    r.outputs = [OutputRecord("libleaf.a", 12, false, digestOf(3))];
    ResultRecord back;
    assert(parseRecord(r.text, back) && back == r);
    assert(!parseRecord("format 0\nresult k\n", back));
    // An archive's library names (BGK9) round-trip, none included; a record
    // without them leaves them unknown, and a stray line fails it.
    r.outputs = [OutputRecord("a.o", 1, false, digestOf(1), null, true),
        OutputRecord("libleaf.a", 12, false, digestOf(3), ["z", "ssl"], true)];
    assert(parseRecord(r.text, back) && back == r && back.outputs[1].libraries == ["z", "ssl"]);
    r.outputs = [OutputRecord("libleaf.a", 12, false, digestOf(3))];
    assert(parseRecord(r.text, back) && !back.outputs[0].librariesKnown);
    assert(!parseRecord(r.text ~ "libraries\tz\nlibraries\tz\n", back), "two lines for one output");

    Manifest m;
    m.files = [ManifestEntry("libs/a.d", digestOf(9))];
    m.absent = ["libs/b.d"];
    const list = parseManifestList(manifestListText([m, Manifest([ManifestEntry("x.d", digestOf(1))])]));
    assert(list.length == 2 && list[0] == m && list[1].files[0].path == "x.d");
    assert(parseManifestList("format 0\n--\nabsent a\n") is null);
    Manifest withProbes = m;
    withProbes.probes = "ab12";
    const listed = parseManifestList(manifestListText([withProbes]));
    assert(listed.length == 1 && listed[0].probes == "ab12" && listed[0].files == m.files);
    assert(resultKey("d", withProbes) != resultKey("d", m), "the block's digest enters the key");
    assert(resultKey("d", m) != resultKey("e", m));

    // BGK10: a masked entry keeps its bytes and bodies, and keys only its
    // masked digest: one with other bytes or bodies leads to the same result.
    Manifest masked;
    masked.files = [ManifestEntry("libs/a.d", digestOf(9), [MaskedSpan(3, 9), MaskedSpan(12, 40)], digestOf(7))];
    const keptList = parseManifestList(manifestListText([masked]));
    assert(keptList.length == 1 && keptList[0] == masked, manifestListText([masked]));
    Manifest moved = masked;
    moved.files = [ManifestEntry("libs/a.d", digestOf(8), [MaskedSpan(3, 11), MaskedSpan(14, 42)], digestOf(7))];
    assert(resultKey("d", moved) == resultKey("d", masked));
    moved.files[0].masked = digestOf(6);
    assert(resultKey("d", moved) != resultKey("d", masked));
    assert(resultKey("d", masked) != resultKey("d", m), "a masked entry keys otherwise than its bytes");
    assert(parseManifestList("format 5\n--\nmasked " ~ hexOf(digestOf(1)) ~ " " ~ hexOf(digestOf(2)) ~ " 9-3 a.d\n") is null,
        "spans out of order");
}

/// BGS8: a declared miss names the components whose lines differ, an input
/// by its path.
@("build_graph.store.preimageDifferences")
@safe pure unittest
{
    enum d1 = "0000000000000000000000000000000000000000000000000000000000000001";
    enum d2 = "0000000000000000000000000000000000000000000000000000000000000002";
    const older = "format 1\nkind compile\narg -O\nenv PATH=\ninput " ~ d1 ~ " libs/a.d\n";
    const newer = "format 1\nkind compile\narg -O3\nenv PATH=\ninput " ~ d2 ~ " libs/a.d\n";
    assert(preimageDifferences(older, newer) == "arg, input libs/a.d");
    assert(preimageDifferences(older, older) == "");
}

/// BGF4: a link planted in a published entry, at its output or at any
/// directory above it, makes the entry corrupt: the lookup misses, names the
/// link, and moves the entry to `trash/`.
@("build_graph.store.find.refusesLinks")
@system unittest
{
    import sparkles.base.hash.blake3 : blake3;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.types : DotDotPolicy, ResolvePolicy, SymlinkPolicy;
    import sparkles.event_horizon.sys : BlockingVfs;
    import std.algorithm.searching : canFind;
    import std.process : environment, thisProcessID;

    auto vfs = new BlockingVfs;
    auto tmp = openRoot!(Rights.all)(vfs, environment.get("TMPDIR", "/tmp"), ambientAuthority(),
        ResolvePolicy(SymlinkPolicy.beneath, DotDotPolicy.reject));
    assert(!tmp.hasError);
    const name = text("sparkles-store-links-", thisProcessID);
    cast(void) tmp.value.removeTree(name);
    auto top = tmp.value.walkAll(name);
    assert(!top.hasError);
    scope (exit)
        cast(void) tmp.value.removeTree(name);
    auto build = top.value.walkAll("build");
    Store!(typeof(build.value)) store;
    assert(Store!(typeof(build.value)).open(build.value, "1-1", store));
    auto out_ = top.value.walkAll("runs/r/out");

    // Publishes `task` with the output `sub/f`, returning its key.
    string publishOne(string task)
    {
        auto dir = out_.value.walkAll(task ~ "/sub");
        char[8] bytes = 'x';
        assert(!dir.value.writeFileAtomic("f", bytes[]).hasError);
        ResultRecord r;
        r.task = task;
        r.resultKey = task ~ "-key";
        r.outputs = [OutputRecord("sub/f", 8, false, blake3(cast(const(ubyte)[]) bytes[]))];
        assert(store.publish(out_.value, task, r, "../../../build/" ~ layoutDir ~ "/results/{}/out") !is null, store.note);
        return r.resultKey;
    }

    // The output itself replaced by a link to a file of the same size.
    const a = publishOne("a");
    assert(store.find(a) !is null);
    auto sub = build.value.walk(layoutDir ~ "/results/" ~ a ~ "/out/sub");
    assert(!sub.hasError);
    assert(!sub.value.renameAt("f", sub.value, "g").hasError);
    assert(!sub.value.symlinkAt("f", "g").hasError);
    assert(store.find(a) is null);
    assert(store.note.canFind("out/sub/f is a link"), store.note);
    assert(!store.published(a));

    // A directory above it replaced by a link to a copy.
    const b = publishOne("b");
    auto out2 = build.value.walk(layoutDir ~ "/results/" ~ b ~ "/out");
    assert(!out2.hasError);
    assert(!out2.value.renameAt("sub", out2.value, "real").hasError);
    assert(!out2.value.symlinkAt("sub", "real").hasError);
    assert(store.find(b) is null);
    assert(store.note.canFind("out/sub is a link"), store.note);
}

/// BGS4, BGS5, BGS7: a removal or replacement marks the key before it reads
/// the leases, and a lookup reads the mark after it made its lease. So a
/// lookup in another process between the check and the move misses rather
/// than reading what moves; one leased before the check holds the result in
/// place; another live process's mark holds it too; and a dead one's mark is
/// reclaimed.
@("build_graph.store.leaseRacesTheMove")
@system unittest
{
    import sparkles.base.hash.blake3 : blake3;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.types : DotDotPolicy, ResolvePolicy, SymlinkPolicy;
    import sparkles.event_horizon.sys : BlockingVfs;
    import std.process : environment, thisProcessID;

    auto vfs = new BlockingVfs;
    auto tmp = openRoot!(Rights.all)(vfs, environment.get("TMPDIR", "/tmp"), ambientAuthority(),
        ResolvePolicy(SymlinkPolicy.beneath, DotDotPolicy.reject));
    assert(!tmp.hasError);
    const name = text("sparkles-store-race-", thisProcessID);
    cast(void) tmp.value.removeTree(name);
    auto top = tmp.value.walkAll(name);
    assert(!top.hasError);
    scope (exit)
        cast(void) tmp.value.removeTree(name);
    auto build = top.value.walkAll("build");
    alias S = Store!(typeof(build.value));
    // The process that moves results, and a reader in another.
    S store, reader;
    assert(S.open(build.value, "1-1", store));
    assert(S.open(build.value, "2-2", reader));
    bool alive(string h) => h != "9-9"; // every holder runs but `9-9`
    auto out_ = top.value.walkAll("runs/r/out");

    // Publishes the bytes `b` as `task`, under one key whatever the bytes.
    const(ResultRecord)* publishOne(string task, char b, bool replacing)
    {
        cast(void) out_.value.removeTree(task); // the link the last one left
        auto dir = out_.value.walkAll(task);
        char[8] bytes = b;
        assert(!dir.value.writeFileAtomic("f", bytes[]).hasError);
        ResultRecord r;
        r.task = task;
        r.resultKey = task ~ "-key";
        r.outputs = [OutputRecord("f", 8, false, blake3(cast(const(ubyte)[]) bytes[]))];
        return store.publish(out_.value, task, r, "../../../build/" ~ layoutDir ~ "/results/{}/out", replacing, &alive);
    }
    string bytesOf(string key)
    {
        string s;
        assert(readAll(build.value, layoutDir ~ "/results/" ~ key ~ "/out/f", s));
        return s;
    }
    // A lookup between the check and the move: it misses.
    size_t raced;
    void lookUp(string key)
    {
        ++raced;
        assert(reader.find(key) is null, "a lookup reads what moves");
        assert(store.published(key), "the move has not begun");
    }

    // A replacement: the lookup in its window misses, and the replacement
    // goes ahead; once it ends, the lookup reads the new result.
    assert(publishOne("a", 'x', false) !is null, store.note);
    store.beforeTrash = &lookUp;
    const replaced = publishOne("a", 'y', true);
    assert(raced == 1 && replaced !is null && store.trashedOld && !store.replaceWaits, store.note);
    assert(bytesOf("a-key") == "yyyyyyyy");
    assert(reader.find("a-key") !is null, reader.note);

    // A removal: the same.
    assert(publishOne("b", 'x', false) !is null, store.note);
    string[] held;
    assert(store.remove((ref const ResultRecord r) => r.task == "b", &alive, held) == ["b-key"]);
    assert(raced == 2 && !held.length && !store.published("b-key"));
    assert(reader.find("b-key") is null);

    // The reader holds a lease on `a` from its lookup: the replacement waits
    // and never reaches the move.
    store.beforeTrash = null;
    const kept = publishOne("a", 'z', true);
    assert(store.replaceWaits && !store.trashedOld && store.note.canFind("waits for a live lease"), store.note);
    assert(kept !is null && kept.outputs[0].digest == blake3(cast(const(ubyte)[]) "yyyyyyyy"));
    assert(bytesOf("a-key") == "yyyyyyyy", "the leased bytes stay");
    reader.releaseLeases();

    // Another live process's mark holds it too: the replacement waits and
    // publishes nothing, a plain publication of the key publishes nothing,
    // and a lookup misses.
    // The key's directory holds only marks, and goes with its last one.
    void markAs(string h)
    {
        enum mode = OpenMode(Access.write, Disposition.createNew);
        auto leases = build.value.walkAll(layoutDir ~ "/leases/a-key");
        assert(!leases.value.openFile!mode(S.markPrefix ~ h).hasError);
    }
    void unmarkAs(string h)
    {
        auto leases = build.value.walk(layoutDir ~ "/leases/a-key");
        assert(!leases.hasError && !leases.value.unlinkAt(S.markPrefix ~ h).hasError);
    }
    markAs("7-7");
    assert(publishOne("a", 'z', true) is null && store.replaceWaits, store.note);
    assert(bytesOf("a-key") == "yyyyyyyy");
    assert(publishOne("a", 'z', false) is null, store.note);
    assert(bytesOf("a-key") == "yyyyyyyy");
    assert(reader.find("a-key") is null, "a marked key misses");
    reader.releaseLeases();

    // A dead holder's mark is reclaimed by its name: by garbage collection,
    // by a lookup that knows its holder ended, and by a replacement.
    unmarkAs("7-7");
    markAs("9-9");
    assert(reader.find("a-key") is null, "a lookup that cannot tell misses");
    reader.releaseLeases();
    cast(void) store.collectGarbage(&alive);
    assert(reader.find("a-key") !is null, "garbage collection took the dead mark");
    reader.releaseLeases();
    static bool runs(string h) @safe nothrow => h != "9-9";
    markAs("9-9");
    reader.holderAlive = &runs;
    assert(reader.find("a-key") !is null, "the lookup took the dead mark");
    reader.releaseLeases();
    markAs("9-9");
    assert(publishOne("a", 'z', true) !is null && store.trashedOld && !store.replaceWaits, store.note);
    assert(bytesOf("a-key") == "zzzzzzzz");
    foreach (h; ["9-9", "1-1"])
        assert(statPath(build.value, layoutDir ~ "/leases/a-key/" ~ S.markPrefix ~ h).hasError, h);

    // Reclaiming a dead mark leaves a live one beside it.
    assert(reader.mark("a-key"));
    markAs("9-9");
    cast(void) store.collectGarbage(&alive);
    assert(!statPath(build.value, layoutDir ~ "/leases/a-key/" ~ S.markPrefix ~ "2-2").hasError, "a live mark stays");
    assert(statPath(build.value, layoutDir ~ "/leases/a-key/" ~ S.markPrefix ~ "9-9").hasError, "the dead one went");
    assert(store.find("a-key") is null, "the reader's mark holds lookups off");
    // This store's lease holds the reader's move off, which ends its mark.
    assert(reader.trashUnleased("a-key", &alive, () {}) == S.Trashed.leased);
    assert(store.find("a-key") !is null);

    // A mark made after the replacement's scan, by a removal that has yet
    // to scan, does not stop the replacement taking the place it emptied;
    // that removal then meets the replacement's lease.
    reader.releaseLeases();
    void lateMark(string key) { assert(reader.mark(key)); }
    store.beforeTrash = &lateMark;
    const late = publishOne("a", 'w', true);
    store.beforeTrash = null;
    assert(late !is null && store.trashedOld && !store.replaceWaits, store.note);
    assert(bytesOf("a-key") == "wwwwwwww");
    assert(reader.trashUnleased("a-key", &alive, () {}) == S.Trashed.leased);
    assert(bytesOf("a-key") == "wwwwwwww");

    // BGS10: an older layout in which a live process marks a key stays.
    auto older = build.value.walkAll("v1/leases/k");
    {
        enum mode = OpenMode(Access.write, Disposition.createNew);
        assert(!older.value.openFile!mode(S.markPrefix ~ "2-2").hasError);
    }
    assert(!collectOlderLayouts(build.value, &alive, layoutVersion, 0, force: true).length, "a live mark keeps v1");
    assert(!older.value.unlinkAt(S.markPrefix ~ "2-2").hasError);
    assert(!older.value.openFile!(OpenMode(Access.write, Disposition.createNew))(S.markPrefix ~ "9-9").hasError);
    assert(collectOlderLayouts(build.value, &alive, layoutVersion, 0, force: true) == ["v1"], "a dead one does not");
}

/// BGS4, BGS5: the handshake through the lease journals. A lookup appends
/// its lease, then reads the marks; a removal marks, then reads the journals.
/// A lookup in between misses on the mark and the removal waits on its lease;
/// a journal is read again once it grows or is replaced; a line not yet ended
/// is no lease; a dead holder's journal leases nothing and goes to `ended/`.
@("build_graph.store.leaseJournalRacesTheMove")
@system unittest
{
    import sparkles.base.hash.blake3 : blake3;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.types : DotDotPolicy, ResolvePolicy, SymlinkPolicy;
    import sparkles.event_horizon.sys : BlockingVfs;
    import std.process : environment, thisProcessID;

    auto vfs = new BlockingVfs;
    auto tmp = openRoot!(Rights.all)(vfs, environment.get("TMPDIR", "/tmp"), ambientAuthority(),
        ResolvePolicy(SymlinkPolicy.beneath, DotDotPolicy.reject));
    assert(!tmp.hasError);
    const name = text("sparkles-store-journal-", thisProcessID);
    cast(void) tmp.value.removeTree(name);
    auto top = tmp.value.walkAll(name);
    assert(!top.hasError);
    scope (exit)
        cast(void) tmp.value.removeTree(name);
    auto build = top.value.walkAll("build");
    alias S = Store!(typeof(build.value));
    S store, reader;
    assert(S.open(build.value, "1-1", store));
    assert(S.open(build.value, "2-2", reader));
    bool alive(string h) => h != "9-9";
    auto out_ = top.value.walkAll("runs/r/out");
    void publishOne(string task)
    {
        cast(void) out_.value.removeTree(task); // the link the last one left
        auto dir = out_.value.walkAll(task);
        char[4] bytes = task[0];
        assert(!dir.value.writeFileAtomic("f", bytes[]).hasError);
        ResultRecord r;
        r.task = task;
        r.resultKey = task ~ "-key";
        r.outputs = [OutputRecord("f", 4, false, blake3(cast(const(ubyte)[]) bytes[]))];
        assert(store.publish(out_.value, task, r, "../../../build/" ~ layoutDir ~ "/results/{}/out") !is null,
            store.note);
    }
    foreach (t; ["a", "b", "c", "d", "e"])
        publishOne(t);
    store.releaseLeases(); // the publisher holds none
    string[] held;
    string[] removing(string key) => store.remove((ref const ResultRecord r) => r.resultKey == key, &alive, held);

    // A lookup after the mark, before the journals are read: it appends its
    // lease and then meets the mark, so it misses, and the removal meets the
    // lease, so it waits.
    bool missed;
    store.afterMark = (string key) { missed = reader.find(key) is null; };
    assert(removing("a-key") == [] && held == ["a-key"] && missed, text(held));
    store.afterMark = null;
    assert(reader.find("a-key") !is null, "once the mark is gone the lookup hits");

    // The removal read the reader's journal once; a lease appended since is
    // seen, for the journal grew.
    held = null;
    assert(removing("b-key") == ["b-key"], "nothing leases b");
    assert(reader.find("c-key") !is null);
    assert(removing("c-key") == [] && held == ["c-key"], text(held));
    // A journal replaced (its leases ended, a new one begun) is read again.
    reader.releaseLeases();
    held = null;
    assert(reader.find("d-key") !is null);
    assert(removing("c-key") == ["c-key"], "the ended journal leases nothing");
    assert(removing("d-key") == [] && held == ["d-key"], text(held));
    reader.releaseLeases();

    // Another live holder's journal: a line not yet ended is no lease, an
    // ended one is.
    auto holders = build.value.walk(layoutDir ~ "/holders");
    assert(!holders.value.writeFileAtomic("3-3", "e-ke").hasError);
    held = null;
    store.afterMark = (string key) { assert(!holders.value.writeFileAtomic("3-3", "e-key\n").hasError); };
    assert(removing("e-key") == [] && held == ["e-key"], "the line ended after the mark");
    store.afterMark = null;
    assert(!holders.value.writeFileAtomic("3-3", "e-ke").hasError);
    assert(removing("e-key") == ["e-key"], "an unended line is no lease");
    publishOne("e");
    store.releaseLeases();
    // A dead holder's journal leases nothing, and garbage collection keeps it
    // in `ended/` for its recency.
    assert(!holders.value.unlinkAt("3-3").hasError);
    assert(!holders.value.writeFileAtomic("9-9", "e-key\n").hasError);
    assert(removing("e-key") == ["e-key"]);
    cast(void) store.collectGarbage(&alive);
    assert(statPath(holders.value, "9-9").hasError);
    assert(statPath(build.value, layoutDir ~ "/ended/9-9.dead").hasError, "folded once it was ended");
}

/// BGS5: a publication marks the store as due an eviction, and so does an
/// eviction that a live lease held over its bound; one that ends within it
/// leaves no mark: a run that publishes nothing evicts only while it is there.
@("build_graph.store.evict.evictionDueMarker")
@system unittest
{
    import sparkles.base.hash.blake3 : blake3;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.types : DotDotPolicy, ResolvePolicy, SymlinkPolicy;
    import sparkles.event_horizon.sys : BlockingVfs;
    import std.process : environment, thisProcessID;

    auto vfs = new BlockingVfs;
    auto tmp = openRoot!(Rights.all)(vfs, environment.get("TMPDIR", "/tmp"), ambientAuthority(),
        ResolvePolicy(SymlinkPolicy.beneath, DotDotPolicy.reject));
    assert(!tmp.hasError);
    const name = text("sparkles-store-overshot-", thisProcessID);
    cast(void) tmp.value.removeTree(name);
    auto top = tmp.value.walkAll(name);
    scope (exit)
        cast(void) tmp.value.removeTree(name);
    auto build = top.value.walkAll("build");
    alias S = Store!(typeof(build.value));
    S store, reader;
    assert(S.open(build.value, "1-1", store));
    assert(S.open(build.value, "2-2", reader));
    auto out_ = top.value.walkAll("runs/r/out");
    auto dir = out_.value.walkAll("a");
    char[100] bytes = 'a';
    assert(!dir.value.writeFileAtomic("f", bytes[]).hasError);
    ResultRecord r;
    r.task = "a";
    r.resultKey = "a-key";
    r.outputs = [OutputRecord("f", 100, false, blake3(cast(const(ubyte)[]) bytes[]))];
    assert(store.publish(out_.value, "a", r, "../../../build/" ~ layoutDir ~ "/results/{}/out") !is null);
    store.releaseLeases();
    bool everyone(string) => true;
    bool due() => !statPath(build.value, layoutDir ~ "/" ~ evictionDueMarker).hasError;

    assert(due(), "the publication grew the store");
    assert(reader.find("a-key") !is null);
    auto report = store.evict(50, 1UL << 30, &everyone);
    assert(report.leased == ["a-key"] && due(), "the reader's lease holds it over the bound");
    reader.releaseLeases();
    report = store.evict(50, 1UL << 30, &everyone);
    assert(report.evicted == ["a-key"] && !due(), "once the lease ended it went");
    report = store.evict(1UL << 30, 1UL << 30, &everyone);
    assert(!due(), "an eviction within the bounds leaves none");
}

/// BGS5: a fold keeps each result's time as its journals gave it, not the
/// fold's: a result leased long ago stays older than one leased since.
@("build_graph.store.foldJournals.keepsTheirTimes")
@system unittest
{
    import sparkles.base.hash.blake3 : blake3;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.types : DotDotPolicy, ResolvePolicy, SymlinkPolicy;
    import sparkles.event_horizon.sys : BlockingVfs;
    import std.datetime.systime : Clock, SysTime;
    import std.file : dirEntries, setTimes, SpanMode, timeLastModified;
    import std.path : buildPath;
    import std.process : environment, thisProcessID;

    auto vfs = new BlockingVfs;
    const tmpPath = environment.get("TMPDIR", "/tmp");
    auto tmp = openRoot!(Rights.all)(vfs, tmpPath, ambientAuthority(),
        ResolvePolicy(SymlinkPolicy.beneath, DotDotPolicy.reject));
    assert(!tmp.hasError);
    const name = text("sparkles-store-fold-", thisProcessID);
    cast(void) tmp.value.removeTree(name);
    auto top = tmp.value.walkAll(name);
    scope (exit)
        cast(void) tmp.value.removeTree(name);
    auto build = top.value.walkAll("build");
    alias S = Store!(typeof(build.value));
    S store;
    assert(S.open(build.value, "1-1", store));
    auto out_ = top.value.walkAll("runs/r/out");
    foreach (t; ["a", "b"])
    {
        auto dir = out_.value.walkAll(t);
        char[4] bytes = t[0];
        assert(!dir.value.writeFileAtomic("f", bytes[]).hasError);
        ResultRecord r;
        r.task = t;
        r.resultKey = t ~ "-key";
        r.outputs = [OutputRecord("f", 4, false, blake3(cast(const(ubyte)[]) bytes[]))];
        assert(store.publish(out_.value, t, r, "../../../build/" ~ layoutDir ~ "/results/{}/out") !is null);
    }
    // Both leased an hour ago, then `b` alone a minute ago.
    store.releaseLeases();
    const ended = buildPath(tmpPath, name, "build", layoutDir, "ended");
    const hourAgo = SysTime(Clock.currStdTime - 36_000_000_000L);
    // As the file system keeps it: a coarse one (whole seconds) truncates.
    long hourAgoNs;
    foreach (e; dirEntries(ended, SpanMode.shallow))
    {
        setTimes(e.name, hourAgo, hourAgo);
        hourAgoNs = (timeLastModified(e.name).stdTime - 621_355_968_000_000_000L) * 100;
    }
    store.lease("b-key");
    store.releaseLeases();
    const minuteAgo = SysTime(Clock.currStdTime - 600_000_000L);
    foreach (e; dirEntries(ended, SpanMode.shallow))
        if (e.timeLastModified > hourAgo)
            setTimes(e.name, minuteAgo, minuteAgo);
    // Published before either lease, so the leases date them.
    const twoHoursAgo = SysTime(Clock.currStdTime - 72_000_000_000L);
    foreach (t; ["a-key", "b-key"])
        setTimes(buildPath(tmpPath, name, "build", layoutDir, "results", t), twoHoursAgo, twoHoursAgo);
    bool everyone(string) => true;
    cast(void) store.collectGarbage(&everyone);
    assert(dirEntries(ended, SpanMode.shallow).empty, "folded");
    long[string] at;
    foreach (e; store.entries)
        at[e.key] = e.recency;
    assert(at["a-key"] == hourAgoNs, text(at, " ", hourAgoNs));
    assert(at["a-key"] < at["b-key"] && at["b-key"] < Clock.currStdTime * 100 - 621_355_968_000_000_000L * 100 - 1,
        "the fold's own time dates neither");
}

/// BGS4, BGS6: verification leases each result it rehashes, so another
/// process's eviction leaves it; a corruption it finds moves under the
/// key's mark, and only the entry it examined: one published in its place
/// meanwhile stays.
@("build_graph.store.verify.movesOnlyWhatItExamined")
@system unittest
{
    import sparkles.base.hash.blake3 : blake3;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.types : DotDotPolicy, ResolvePolicy, SymlinkPolicy;
    import sparkles.event_horizon.sys : BlockingVfs;
    import std.process : environment, thisProcessID;

    auto vfs = new BlockingVfs;
    auto tmp = openRoot!(Rights.all)(vfs, environment.get("TMPDIR", "/tmp"), ambientAuthority(),
        ResolvePolicy(SymlinkPolicy.beneath, DotDotPolicy.reject));
    assert(!tmp.hasError);
    const name = text("sparkles-store-verify-", thisProcessID);
    cast(void) tmp.value.removeTree(name);
    auto top = tmp.value.walkAll(name);
    scope (exit)
        cast(void) tmp.value.removeTree(name);
    auto build = top.value.walkAll("build");
    alias S = Store!(typeof(build.value));
    S store, other;
    assert(S.open(build.value, "1-1", store));
    assert(S.open(build.value, "2-2", other));
    bool alive(string) => true;
    auto out_ = top.value.walkAll("runs/r/out");
    void publishOne(string task, string key)
    {
        cast(void) out_.value.removeTree(task);
        auto dir = out_.value.walkAll(task);
        char[8] bytes = 'x';
        assert(!dir.value.writeFileAtomic("f", bytes[]).hasError);
        ResultRecord r;
        r.task = task;
        r.resultKey = key;
        r.outputs = [OutputRecord("f", 8, false, blake3(cast(const(ubyte)[]) bytes[]))];
        assert(other.publish(out_.value, task, r, "../../../build/" ~ layoutDir ~ "/results/{}/out") !is null,
            other.note);
    }
    auto results = build.value.walk(layoutDir ~ "/results");
    void corrupt(string key)
    {
        auto dir = results.value.walk(key ~ "/out");
        assert(!dir.value.writeFileAtomic("f", "yyyyyyyy").hasError);
    }

    // A correct entry takes the corrupt one's place before the move.
    publishOne("a", "a-key");
    publishOne("good", "good-key");
    other.releaseLeases();
    corrupt("a-key");
    void swap(string key)
    {
        assert(!results.value.renameAt(key, results.value, "old-" ~ key).hasError);
        assert(!results.value.renameAt("good-key", results.value, key).hasError);
    }
    store.beforeTrash = &swap;
    assert(store.verify(["a-key"]) == ["a-key"]);
    store.beforeTrash = null;
    string kept;
    assert(readAll(results.value, "a-key/out/f", kept) && kept == "xxxxxxxx", "the entry in its place stays");
    // The result it rehashed is leased: another process's eviction leaves it.
    assert(other.leasedByOthers("a-key", &alive));

    // Without one, the corrupt entry moves.
    corrupt("a-key");
    assert(store.verify(["a-key"]) == ["a-key"]);
    assert(!store.published("a-key"));
}

/// BGS10: an older layout is collected on its own only once idle for the
/// threshold, its last use the latest of its stamp, its clock probe and its
/// holder and lease directories; an age of 0 takes it at once; a live
/// holder file or lease keeps it either way; a newer layout and this one
/// stay; and the listing reports each layout's size and last use.
@("build_graph.store.layouts.idle")
@system unittest
{
    import core.time : days;
    import std.datetime.systime : Clock, SysTime, unixTimeToStdTime;
    import std.file : exists, mkdirRecurse, remove, rmdirRecurse, setTimes, write;
    import std.path : buildPath;
    import std.process : environment, thisProcessID;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.types : DotDotPolicy, ResolvePolicy, SymlinkPolicy;
    import sparkles.event_horizon.sys : BlockingVfs;

    const tmp = environment.get("TMPDIR", "/tmp");
    const name = text("sparkles-store-layouts-", thisProcessID);
    const top = buildPath(tmp, name, "build");
    scope (exit)
        rmdirRecurse(buildPath(tmp, name));
    auto vfs = new BlockingVfs;
    auto root = openRoot!(Rights.all)(vfs, tmp, ambientAuthority(),
        ResolvePolicy(SymlinkPolicy.beneath, DotDotPolicy.reject));
    auto build = root.value.walkAll(name ~ "/build");
    alias S = Store!(typeof(build.value));
    S store;
    assert(S.open(build.value, "1-1", store));
    bool alive(string h) => h == "2-2";
    bool none(string) => false;
    const older = text("v", layoutVersion - 1), oldest = text("v", layoutVersion - 2);
    const newer = text("v", layoutVersion + 1);
    const old = Clock.currTime - 8.days, recent = Clock.currTime - 6.days;
    // To the second: an ext4 with 128-byte inodes, among others, keeps no finer.
    static long secondOf(SysTime t) => (t.stdTime - unixTimeToStdTime(0)) / 10_000_000;
    static long secondOfNs(long ns) => ns / 1_000_000_000;
    void make(string layout, string[] files, SysTime[] times)
    {
        foreach (i, file; files)
        {
            mkdirRecurse(buildPath(top, layout, file == "leases" || file == "holders" ? file : "."));
            if (file != "leases" && file != "holders")
                write(buildPath(top, layout, file), "12345");
            setTimes(buildPath(top, layout, file), times[i], times[i]);
        }
        // The directory itself as old as its oldest entry: nothing else ran in it.
        setTimes(buildPath(top, layout), times[0], times[0]);
    }

    // `oldest`, with no stamp or holder files, dated by its clock probe
    // alone: its leases are older still. `older`, by its stamp: its leases
    // are a week old, so the stamp is what keeps it.
    make(oldest, ["leases", "clock-probe"], [old - 30.days, old]);
    make(older, ["leases", layoutStamp], [old, recent]);
    make(newer, ["leases"], [old - 30.days]);

    const all = layouts(build.value, &alive, sizes: true);
    assert(all.length == 4 && all[0].name == oldest && all[1].name == older && all[2].name == layoutDir
        && all[3].name == newer, text(all));
    assert(all[0].bytes == 5, text("bytes ", all[0].bytes));
    assert(!all[0].live, "nothing holds it");
    assert(secondOfNs(all[0].lastUsedNs) == secondOf(old), text("last used ", all[0].lastUsedNs, ", not ", old));
    assert(secondOfNs(all[1].lastUsedNs) == secondOf(recent),
        text("the stamp dates it: last used ", all[1].lastUsedNs, ", not ", recent));
    bool self(string h) => h == "1-1";
    assert(layouts(build.value, &self)[2].live && !all[2].live, "this store's holder file holds this layout");

    // A week idle: `oldest` goes; `older`, stamped six days ago, stays.
    assert(collectOlderLayouts(build.value, &alive) == [oldest]);
    // A live holder file keeps `older` even at an age of 0, and so does a
    // live lease; once neither is live, it goes. `newer` and this layout
    // stay whatever the age.
    mkdirRecurse(buildPath(top, older, "holders"));
    write(buildPath(top, older, "holders", "2-2"), "");
    assert(!collectOlderLayouts(build.value, &alive, layoutVersion, 0, force: true).length);
    remove(buildPath(top, older, "holders", "2-2"));
    mkdirRecurse(buildPath(top, older, "leases", "k"));
    write(buildPath(top, older, "leases", "k", "2-2"), "");
    assert(!collectOlderLayouts(build.value, &alive, layoutVersion, 0, force: true).length);
    assert(!collectOlderLayouts(build.value, &none, layoutVersion, 0).length, "used within the hour, it stays");
    assert(collectOlderLayouts(build.value, &none, layoutVersion, 0, force: true) == [older]);
    assert(!collectOlderLayouts(build.value, &none, layoutVersion, 0, force: true).length);
    assert(exists(buildPath(top, newer)) && exists(buildPath(top, layoutDir)));
    // A collection that ended set its layout aside and never removed it:
    // it goes though no older layout is left.
    mkdirRecurse(buildPath(top, text(".collecting-", older, "-99999999")));
    assert(!collectOlderLayouts(build.value, &none, layoutVersion, 0, force: true).length);
    assert(!exists(buildPath(top, text(".collecting-", older, "-99999999"))));
    // A layout without holder files names the last process to open it in
    // its clock probe: while that runs, even a forced collection keeps it.
    make(oldest, ["leases", "clock-probe"], [old, old]);
    write(buildPath(top, oldest, "clock-probe"), "2-2");
    setTimes(buildPath(top, oldest, "clock-probe"), old, old);
    setTimes(buildPath(top, oldest), old, old);
    assert(!collectOlderLayouts(build.value, &alive, layoutVersion, 0, force: true).length);
    assert(collectOlderLayouts(build.value, &none, layoutVersion, 0, force: true) == [oldest]);
    // Closing the store ends its holder file.
    store.close();
    assert(!exists(buildPath(top, layoutDir, "holders", "1-1")));
}

/// BGS5: a list records each manifest's result key, and a list already led
/// by the manifest used is not rewritten; pruning is skipped until a result
/// leaves without a digest record; and over the records' bound the least
/// recently used manifest lists go last, oldest first.
@("build_graph.store.evict.manifests")
@system unittest
{
    import core.thread : Thread;
    import core.time : msecs;
    import sparkles.base.hash.blake3 : blake3;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.types : DotDotPolicy, ResolvePolicy, SymlinkPolicy;
    import sparkles.event_horizon.sys : BlockingVfs;
    import std.algorithm.searching : canFind;
    import std.array : replicate;
    import std.process : environment, thisProcessID;

    auto vfs = new BlockingVfs;
    auto tmp = openRoot!(Rights.all)(vfs, environment.get("TMPDIR", "/tmp"), ambientAuthority(),
        ResolvePolicy(SymlinkPolicy.beneath, DotDotPolicy.reject));
    assert(!tmp.hasError);
    const name = text("sparkles-store-manifests-", thisProcessID);
    cast(void) tmp.value.removeTree(name);
    auto top = tmp.value.walkAll(name);
    assert(!top.hasError);
    scope (exit)
        cast(void) tmp.value.removeTree(name);
    auto build = top.value.walkAll("build");
    Store!(typeof(build.value)) store;
    assert(Store!(typeof(build.value)).open(build.value, "1-1", store));
    auto out_ = top.value.walkAll("runs/r/out");
    auto lists = build.value.walk(layoutDir ~ "/manifests");
    assert(!lists.hasError);
    bool dead(string) => false;

    string publishOne(string task, string key = null)
    {
        auto dir = out_.value.walkAll(task);
        char[8] bytes = 'x';
        assert(!dir.value.writeFileAtomic("f", bytes[]).hasError);
        ResultRecord r;
        r.task = task;
        r.resultKey = key.length ? key : task ~ "-key";
        r.outputs = [OutputRecord("f", 8, false, blake3(cast(const(ubyte)[]) bytes[]))];
        assert(store.publish(out_.value, task, r, "../../../build/" ~ layoutDir ~ "/results/{}/out") !is null, store.note);
        return r.resultKey;
    }
    string listOf(string declared)
    {
        string s;
        return readAll(lists.value, declared, s) ? s : null;
    }
    ubyte[32] zero;
    const a = publishOne("a");
    store.releaseLeases();

    // The key beside the manifest; used again, the list is left as it is.
    const m = Manifest([ManifestEntry("x.d", zero)], ["y.d"]);
    store.useManifest("d", m, a);
    assert(listOf("d").canFind("--\nkey " ~ a ~ "\nfile "), listOf("d"));
    assert(!lists.value.writeFileAtomic("d", listOf("d") ~ "untouched\n").hasError);
    store.useManifest("d", m, a);
    assert(listOf("d").canFind("untouched"));

    // BGK10: a refreshed manifest of a key the list holds goes first, and
    // keeps only the most recent other one of that key: repeated edits take
    // no more of the list.
    foreach (i; 0 .. 5)
    {
        ubyte[32] now;
        now[0] = cast(ubyte) (i + 1);
        auto refreshed = Manifest([ManifestEntry("x.d", now, [MaskedSpan(1, 9)], zero)]);
        store.useManifest("d", refreshed, a, store.manifests("d"), true);
    }
    const refreshedList = store.manifests("d");
    assert(refreshedList.length == 2 && refreshedList[0].files[0].digest[0] == 5
        && refreshedList[1].files[0].digest[0] == 4, listOf("d"));
    store.useManifest("d", m, a);

    // A list without keys, as written before them, gets them on a prune;
    // one whose result is gone is dropped.
    publishOne("o", resultKey("old", m));
    store.releaseLeases();
    assert(!lists.value.writeFileAtomic("old", manifestListText([m])).hasError);
    auto gone = cast(Manifest) m;
    gone.resultKey = "gone-key";
    assert(!lists.value.writeFileAtomic("stale", manifestListText([gone])).hasError);
    size_t dropped;
    store.pruneManifests(dropped);
    assert(dropped == 1 && listOf("stale") is null);
    assert(listOf("old").canFind("--\nkey " ~ resultKey("old", m) ~ "\n"), listOf("old"));

    // While nothing left, a prune reads nothing: a stale list planted now stays.
    assert(!lists.value.writeFileAtomic("stale", manifestListText([gone])).hasError);
    store.pruneManifests(dropped);
    assert(listOf("stale") !is null);
    // A removal makes the next prune run.
    string[] held;
    assert(store.remove((ref const ResultRecord r) => r.task == "a", &dead, held) == [a]);
    assert(listOf("old") !is null);
    store.pruneManifests(dropped);
    assert(listOf("stale") is null && listOf("d") is null, text(dropped));

    // Over the records' bound with every manifest served, the least recently
    // used list goes.
    cast(void) lists.value.unlinkAt("old");
    const b = publishOne("b");
    store.releaseLeases();
    auto big = Manifest([ManifestEntry("x.d", zero)], "absent.d".replicate(1).repeatLines(200));
    store.useManifest("older", big, b);
    long mtimeOf(string declared)
    {
        auto st = lists.value.statAt(declared, StatMask.mtime);
        assert(!st.hasError);
        return st.value.mtimeNs;
    }
    foreach (attempt; 0 .. 1000)
    {
        store.useManifest("newer", m, b);
        if (mtimeOf("newer") > mtimeOf("older"))
            break;
        cast(void) lists.value.unlinkAt("newer");
        Thread.sleep(1.msecs);
    }
    assert(mtimeOf("newer") > mtimeOf("older"));
    const report = store.evict(1UL << 30, 2 * listOf("newer").length, &dead);
    assert(listOf("older") is null && listOf("newer") !is null, text(report));
    assert(report.recordsDropped == 1 && report.recordBytes == listOf("newer").length, text(report));
}

// `n` lines of `s`, each made distinct by its number.
private string[] repeatLines(string s, size_t n) @safe pure
{
    string[] lines;
    foreach (i; 0 .. n)
        lines ~= text(i, "/", s);
    return lines;
}

/// BGK2: a probe block is kept once under its digest, and read back through
/// it; a manifest naming a block it lacks writes it with its list; bytes of
/// another digest are no block.
@("build_graph.store.probeBlocks")
@system unittest
{
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.types : DotDotPolicy, ResolvePolicy, SymlinkPolicy;
    import sparkles.store.probes : parseProbes;
    import sparkles.event_horizon.sys : BlockingVfs;
    import std.process : environment, thisProcessID;

    auto vfs = new BlockingVfs;
    auto tmp = openRoot!(Rights.all)(vfs, environment.get("TMPDIR", "/tmp"), ambientAuthority(),
        ResolvePolicy(SymlinkPolicy.beneath, DotDotPolicy.reject));
    assert(!tmp.hasError);
    const name = text("sparkles-store-probes-", thisProcessID);
    cast(void) tmp.value.removeTree(name);
    auto top = tmp.value.walkAll(name);
    assert(!top.hasError);
    scope (exit)
        cast(void) tmp.value.removeTree(name);
    auto build = top.value.walkAll("build");
    Store!(typeof(build.value)) store;
    assert(Store!(typeof(build.value)).open(build.value, "1-1", store));

    Probes p;
    string[] rest;
    assert(parseProbes("format 1\ncandidates .di .d\nroot src\nprobe 0 1 app\n", p, rest));
    const digest = p.digest;
    Manifest m;
    m.probes = digest;
    m.block = &p;
    store.useManifest("d", m, "k");
    string kept;
    assert(readAll(build.value, layoutDir ~ "/probes/" ~ digest, kept) && kept == p.text);
    assert(store.manifests("d")[0].probes == digest);
    const back = store.probes(digest);
    assert(back !is null && *back == p);
    assert(store.probes(digest) is back, "read once per process");

    auto blocks = build.value.walk(layoutDir ~ "/probes");
    assert(!blocks.hasError);
    const other = "0".replicate(64);
    assert(!blocks.value.writeFileAtomic(other, p.text).hasError);
    assert(store.probes(other) is null, "its bytes are another digest's");
    assert(store.recordBytes >= kept.length * 2);
}

/// BGS5's review cases: a prune that could not read a list leaves the marker
/// behind the token; a hit restores a lost probe block; a failed block read
/// is not remembered; the sweep keeps young and named blocks; a list a hit
/// used counts as used then; and preimages go before digest records.
@("build_graph.store.evict.reviewCases")
@system unittest
{
    import core.sys.posix.unistd : geteuid;
    import sparkles.base.hash.blake3 : blake3;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.types : DotDotPolicy, ResolvePolicy, SymlinkPolicy;
    import sparkles.store.probes : parseProbes;
    import sparkles.event_horizon.sys : BlockingVfs;
    import std.conv : octal;
    import std.datetime.systime : Clock, SysTime;
    import std.file : dirEntries, setAttributes, setTimes, SpanMode;
    import std.path : buildPath;
    import std.process : environment, thisProcessID;

    const tmpdir = environment.get("TMPDIR", "/tmp");
    auto vfs = new BlockingVfs;
    auto tmp = openRoot!(Rights.all)(vfs, tmpdir, ambientAuthority(),
        ResolvePolicy(SymlinkPolicy.beneath, DotDotPolicy.reject));
    assert(!tmp.hasError);
    const name = text("sparkles-store-review-", thisProcessID);
    cast(void) tmp.value.removeTree(name);
    auto top = tmp.value.walkAll(name);
    assert(!top.hasError);
    scope (exit)
        cast(void) tmp.value.removeTree(name);
    auto build = top.value.walkAll("build");
    Store!(typeof(build.value)) store;
    assert(Store!(typeof(build.value)).open(build.value, "1-1", store));
    const v = buildPath(tmpdir, name, "build", "v" ~ layoutVersion.text);
    auto out_ = top.value.walkAll("runs/r/out");
    auto lists = build.value.walk("v" ~ layoutVersion.text ~ "/manifests");
    assert(!lists.hasError);
    bool dead(string) => false;
    string publishOne(string task)
    {
        auto dir = out_.value.walkAll(task);
        char[8] bytes = 'x';
        assert(!dir.value.writeFileAtomic("f", bytes[]).hasError);
        ResultRecord r;
        r.task = task;
        r.resultKey = task ~ "-key";
        r.outputs = [OutputRecord("f", 8, false, blake3(cast(const(ubyte)[]) bytes[]))];
        assert(store.publish(out_.value, task, r, "../../../build/v" ~ layoutVersion.text ~ "/results/{}/out") !is null,
            store.note);
        store.releaseLeases();
        return r.resultKey;
    }
    string read(string path)
    {
        string s;
        return readAll(build.value, "v" ~ layoutVersion.text ~ "/" ~ path, s) ? s : null;
    }
    ubyte[32] zero;

    // A prune that cannot read a list writes no marker, so the next runs.
    if (geteuid() != 0)
    {
        assert(!lists.value.writeFileAtomic("locked", manifestListText([Manifest([ManifestEntry("x.d", zero)])])).hasError);
        setAttributes(buildPath(v, "manifests", "locked"), octal!0);
        size_t dropped;
        store.pruneManifests(dropped);
        assert(read("pruned") is null || read("pruned") != read("prune-token"), "an incomplete scan is not complete");
        setAttributes(buildPath(v, "manifests", "locked"), octal!644);
        store.pruneManifests(dropped);
        assert(read("pruned") == read("prune-token") && read("pruned").length, "a complete scan is");
    }

    // A hit whose list stands restores the block it names.
    const a = publishOne("a");
    Probes p;
    string[] rest;
    assert(parseProbes("format 1\ncandidates .di .d\nroot src\nprobe 0 1 app\n", p, rest));
    Manifest m;
    m.files = [ManifestEntry("x.d", zero)];
    m.probes = p.digest;
    m.block = &p;
    store.useManifest("d", m, a);
    auto blocks = build.value.walk("v" ~ layoutVersion.text ~ "/probes");
    assert(!blocks.hasError && !blocks.value.unlinkAt(p.digest).hasError);
    assert(store.probes(p.digest) is null);
    store.useManifest("d", m, a);
    assert(read("probes/" ~ p.digest) == p.text, "the hit wrote the lost block again");
    assert(store.probes(p.digest) !is null, "the earlier failed read was not remembered");

    // The sweep: an old block no list names goes; an old named one and a
    // young unnamed one stay.
    Probes q;
    assert(parseProbes("format 1\ncandidates .di .d\nroot src\nprobe 0 1 other\n", q, rest));
    assert(store.putProbes(q, q.digest));
    Probes r;
    assert(parseProbes("format 1\ncandidates .di .d\nroot src\nprobe 0 1 young\n", r, rest));
    assert(store.putProbes(r, r.digest));
    const old = SysTime(Clock.currStdTime - 2 * 36_000_000_000L);
    setTimes(buildPath(v, "probes", q.digest), old, old);
    setTimes(buildPath(v, "probes", p.digest), old, old);
    assert(store.sweepProbes() == 1);
    assert(read("probes/" ~ q.digest) is null && read("probes/" ~ p.digest) !is null && read("probes/" ~ r.digest) !is null);

    // A list a hit used, written before another, is the later used: the other
    // goes first. (The hit leases the result, which dates the list.)
    cast(void) lists.value.unlinkAt("d");
    cast(void) lists.value.unlinkAt("locked");
    const b = publishOne("b");
    // `b`'s publication dated it, in the journal it ended, moments before the
    // hit on `a` below, in a journal of its own; on a kernel whose file clock
    // ticks coarsely (HZ 100: 10 ms) the two can share a timestamp, and the
    // tie then goes by name. Date it earlier.
    store.releaseLeases();
    foreach (e; dirEntries(buildPath(v, "ended"), SpanMode.shallow))
        setTimes(e.name, SysTime(Clock.currStdTime - 200_000_000L), SysTime(Clock.currStdTime - 200_000_000L));
    const mFirst = Manifest([ManifestEntry("first.d", zero)]), mSecond = Manifest([ManifestEntry("second.d", zero)]);
    store.useManifest("first", mFirst, a);
    const earlier = SysTime(Clock.currStdTime - 100_000_000L);
    setTimes(buildPath(v, "manifests", "first"), earlier, earlier);
    store.useManifest("second", mSecond, b);
    setTimes(buildPath(v, "manifests", "second"), SysTime(Clock.currStdTime - 50_000_000L),
        SysTime(Clock.currStdTime - 50_000_000L));
    store.lease(a); // the hit on `first`
    store.releaseLeases();
    // A bound whose target drops one list and no more (after the sweep, which
    // comes first, has taken the block the removed list `d` named).
    cast(void) store.sweepProbes();
    const total = store.recordBytes, second = read("manifests/second").length;
    const report = store.evict(1UL << 30, (total - second / 2) * 10 / 9 + 10, &dead);
    assert(read("manifests/first") !is null && read("manifests/second") is null, text(report));

    // Preimages go before digest records.
    import std.array : replicate;

    store.recordPreimage("task:p", "arg x\n".replicate(10_000)); // most of the records' bytes
    assert(!build.value.walkAll("v" ~ layoutVersion.text ~ "/records").value.writeFileAtomic("gone-key", "x").hasError);
    const preimageFile = "preimages/" ~ taskFileName("task:p");
    cast(void) store.evict(1UL << 30, store.recordBytes - 1, &dead);
    assert(read(preimageFile) is null && read("records/gone-key") !is null);
}

/// BGS6: one repair of a key at a time, and no publication in place of an
/// entry. Between a repair's check of a corrupt entry and its move, another
/// process's repair of the key moves nothing and a publication of it
/// replaces nothing; after the move, the publication takes the key, and the
/// repair moved exactly the entry it examined.
@("build_graph.store.repairRacesThePublication")
@system unittest
{
    import std.file : dirEntries, exists, SpanMode;
    import std.path : buildPath;
    import sparkles.base.hash.blake3 : blake3;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.types : DotDotPolicy, ResolvePolicy, SymlinkPolicy;
    import sparkles.event_horizon.sys : BlockingVfs;
    import std.process : environment, thisProcessID;

    auto vfs = new BlockingVfs;
    const tmpDir = environment.get("TMPDIR", "/tmp");
    auto tmp = openRoot!(Rights.all)(vfs, tmpDir, ambientAuthority(),
        ResolvePolicy(SymlinkPolicy.beneath, DotDotPolicy.reject));
    assert(!tmp.hasError);
    const name = text("sparkles-store-repair-", thisProcessID);
    cast(void) tmp.value.removeTree(name);
    auto top = tmp.value.walkAll(name);
    assert(!top.hasError);
    scope (exit)
        cast(void) tmp.value.removeTree(name);
    auto build = top.value.walkAll("build");
    alias S = Store!(typeof(build.value));
    // A repair, another process's repair, and a publisher.
    S repair, other, publisher;
    assert(S.open(build.value, "1-1", repair));
    assert(S.open(build.value, "2-2", other));
    assert(S.open(build.value, "3-3", publisher));
    foreach (s; [&repair, &other, &publisher])
        s.holderAlive = (string h) => true;
    auto out_ = top.value.walkAll("runs/r/out");
    const(ResultRecord)* publishAs(ref S s, char b)
    {
        cast(void) out_.value.removeTree("t");
        auto dir = out_.value.walkAll("t");
        char[8] bytes = b;
        assert(!dir.value.writeFileAtomic("f", bytes[]).hasError);
        ResultRecord r;
        r.task = "t";
        r.resultKey = "t-key";
        r.outputs = [OutputRecord("f", 8, false, blake3(cast(const(ubyte)[]) bytes[]))];
        return s.publish(out_.value, "t", r, "../../../build/" ~ layoutDir ~ "/results/{}/out");
    }
    const entry = buildPath(tmpDir, name, "build", layoutDir, "results", "t-key");
    string bytesOf()
    {
        string s;
        return readAll(build.value, layoutDir ~ "/results/t-key/out/f", s) ? s : null;
    }

    assert(publishAs(publisher, 'x') !is null, publisher.note);
    publisher.releaseLeases();
    // The entry turns corrupt: its record goes.
    assert(!build.value.walk(layoutDir ~ "/results/t-key").value.unlinkAt("record").hasError);

    size_t windows;
    repair.beforeRepairRename = (string key) {
        ++windows;
        // Another repair examines the same entry: it holds no lock, moves
        // nothing.
        assert(other.find(key) is null);
        assert(statPath(build.value, layoutDir ~ "/results/" ~ key).hasError == false, "the other repair moved it");
        // Another process's collection and lease scan leave the live lock.
        cast(void) other.collectGarbage((string h) => h == "1-1" || h == "2-2" || h == "3-3");
        assert(exists(buildPath(tmpDir, name, "build", layoutDir, "leases", key, ".repair")),
            "a scan removed a live repair's lock");
        // A publication: it may not replace the corrupt entry.
        assert(publishAs(publisher, 'y') is null, "a publication replaced the entry under repair");
        assert(bytesOf() == "xxxxxxxx", "the examined entry is still the one at the key");
    };
    assert(repair.find("t-key") is null);
    assert(windows == 1, text(windows));
    repair.beforeRepairRename = null;
    // The key is free: the publication takes it, and the repair moved only
    // the corrupt entry.
    assert(publishAs(publisher, 'y') !is null, publisher.note);
    assert(bytesOf() == "yyyyyyyy");
    assert(other.find("t-key") !is null, other.note);
    size_t trashed;
    foreach (e; dirEntries(buildPath(tmpDir, name, "build", layoutDir, "trash"), SpanMode.shallow))
        ++trashed;
    assert(trashed >= 1);
    assert(!exists(buildPath(tmpDir, name, "build", layoutDir, "leases", "t-key", ".repair")), "the lock is released");

    size_t trashCount()
    {
        size_t n;
        foreach (e; dirEntries(buildPath(tmpDir, name, "build", layoutDir, "trash"), SpanMode.shallow))
            ++n;
        return n;
    }
    // Another live process's repair lock: this repair moves nothing, and the
    // lookup misses. One a process that ended left is taken over.
    assert(!build.value.walk(layoutDir ~ "/results/t-key").value.unlinkAt("record").hasError);
    auto leases = build.value.walkAll(layoutDir ~ "/leases/t-key");
    assert(!leases.value.writeFileAtomic(".repair", "9-9").hasError);
    const before = trashCount();
    assert(repair.find("t-key") is null);
    assert(trashCount() == before && bytesOf() == "yyyyyyyy", "a repair moved an entry another holds the lock on");
    repair.holderAlive = (string h) => h != "9-9";
    assert(repair.find("t-key") is null);
    assert(trashCount() == before + 1 && bytesOf() is null, "a dead holder's lock was not taken over");

    // An empty directory at the key, as a crashed copy could leave: a
    // publication never renames over it (a plain rename would, silently).
    // It fails, the lookup in it moves the directory aside, and the second
    // rename publishes.
    assert(!build.value.walkAll(layoutDir ~ "/results/t-key").hasError);
    assert(publishAs(publisher, 'z') !is null, publisher.note);
    assert(bytesOf() == "zzzzzzzz");
    assert(trashCount() == before + 2, "the empty directory was replaced, not moved aside");

    // Verification: an output this process cannot read is left, not taken for
    // corruption; a missing one is corrupt.
    import core.sys.posix.unistd : geteuid;
    import std.file : remove, setAttributes;
    import std.conv : octal;

    const f = buildPath(tmpDir, name, "build", layoutDir, "results", "t-key", "out", "f");
    if (geteuid() != 0) // permissions do not bind root: this case only
    {
        setAttributes(f, octal!0);
        assert(!repair.verify(["t-key"]).length, "an unreadable output was taken for corruption");
        setAttributes(f, octal!644);
        assert(bytesOf() == "zzzzzzzz");
    }
    remove(f);
    assert(repair.verify(["t-key"]) == ["t-key"]);
    if (geteuid() == 0)
    {
        import sparkles.test_runner.skip : skipTest;

        skipTest("the unreadable-output case: permissions do not bind root");
    }
}

/// A read-only `Store` holds a `Rights.readOnly` handle and leaves the store
/// directory byte-for-byte unchanged across lookups, `readBlob`, and
/// explain-style reads, including on corrupt entries.
@("store.readOnly.leavesDirectoryUnchanged")
@system unittest
{
    import std.algorithm.sorting : sort;
    import std.file : dirEntries, read, readLink, SpanMode, write;
    import std.path : buildPath, relativePath;
    import std.process : environment, thisProcessID;
    import sparkles.base.hash.blake3 : blake3;
    import sparkles.base.vfs.handles : ambientAuthority, Dir, openRoot;
    import sparkles.base.vfs.types : DotDotPolicy, ResolvePolicy, SymlinkPolicy;
    import sparkles.event_horizon.sys : BlockingVfs;
    import sparkles.store.probes : ModuleProbe, Probes;

    auto vfs = new BlockingVfs;
    const tmpDir = environment.get("TMPDIR", "/tmp");
    auto tmp = openRoot!(Rights.all)(vfs, tmpDir, ambientAuthority(),
        ResolvePolicy(SymlinkPolicy.beneath, DotDotPolicy.reject));
    assert(!tmp.hasError);
    const name = text("sparkles-store-ro-", thisProcessID);
    cast(void) tmp.value.removeTree(name);
    auto top = tmp.value.walkAll(name);
    assert(!top.hasError);
    scope (exit)
        cast(void) tmp.value.removeTree(name);
    auto build = top.value.walkAll("build");
    assert(!build.hasError);

    alias RWStore = Store!(Dir!(BlockingVfs, Rights.all));
    alias ROStore = Store!(Dir!(BlockingVfs, Rights.readOnly));
    static assert(ROStore.readOnly);
    static assert(!RWStore.readOnly);
    static assert(!__traits(compiles, ROStore.open(build.value, "1-1", *cast(ROStore*) null)));
    static assert(!__traits(compiles, RWStore.openReadOnly(build.value, *cast(RWStore*) null)));

    RWStore rw;
    assert(RWStore.open(build.value, "1-1", rw));
    auto out_ = top.value.walkAll("runs/r/out");
    assert(!out_.hasError);

    const(ResultRecord)* pub(string task, string key, string content)
    {
        cast(void) out_.value.removeTree(task);
        auto dir = out_.value.walkAll(task);
        assert(!dir.hasError);
        assert(!dir.value.writeFileAtomic("f", content).hasError);
        ResultRecord r;
        r.task = task;
        r.resultKey = key;
        r.outputs = [OutputRecord("f", content.length, false, blake3(cast(const(ubyte)[]) content))];
        return rw.publish(out_.value, task, r, "../../../build/" ~ layoutDir ~ "/results/{}/out");
    }

    assert(pub("t1", "good-key", "good-bytes") !is null, rw.note);
    assert(pub("t2", "bad-key", "bad-bytes") !is null, rw.note);
    Probes p;
    p.candidates = [".d"];
    p.roots = ["src"];
    p.modules = [ModuleProbe("absent", 0, 0)];
    const probeDigest = p.digest();
    Manifest m;
    m.files = [ManifestEntry("main.d", blake3(cast(const(ubyte)[]) "src"))];
    m.probes = probeDigest;
    m.block = &p;
    rw.useManifest("decl-key", m, "good-key", null);
    rw.recordPreimage("t1", "input main.d\n");
    assert(rw.putBlob("blob-good", "t-blob", cast(const(ubyte)[]) "hello-blob"), rw.note);
    assert(rw.putBlob("blob-bad", "t-blob-bad", cast(const(ubyte)[]) "hello-bad"), rw.note);
    rw.close();

    // Corrupt `bad-key` and `blob-bad` on disk after closing the writable store.
    const buildRoot = buildPath(tmpDir, name, "build");
    write(buildPath(buildRoot, layoutDir, "results", "bad-key", "out", "f"), "tampered!");
    write(buildPath(buildRoot, layoutDir, "results", "blob-bad", "out", "blob"), "tampered!");

    string[] snapshot()
    {
        string[] lines;
        foreach (e; dirEntries(buildRoot, SpanMode.depth, followSymlink: false))
        {
            const rel = relativePath(e.name, buildRoot);
            // A link by its target (its own times say nothing about it), the
            // rest by modification time too.
            if (e.isSymlink)
            {
                lines ~= text("L ", rel, " -> ", readLink(e.name));
                continue;
            }
            const mtime = e.timeLastModified.stdTime;
            if (e.isDir)
                lines ~= text("D ", rel, " ", mtime);
            else if (e.isFile)
                lines ~= text("F ", rel, " ", mtime, " ", hexOf(blake3(cast(const(ubyte)[]) read(e.name))));
        }
        lines.sort();
        return lines;
    }

    const before = snapshot();

    ROStore ro;
    assert(ROStore.openReadOnly(build.value, ro));
    ro.hashSample = 1;
    assert(ro.find("good-key", ["f"]) !is null);
    assert(ro.find("missing-key") is null);
    ro.discarded = null;
    assert(ro.find("bad-key", ["f"]) is null);
    assert(ro.discarded.length == 1);

    ubyte[] blob;
    bool corrupt;
    assert(ro.readBlob("blob-good", blob, corrupt) && !corrupt && cast(string) blob == "hello-blob");
    assert(!ro.readBlob("blob-bad", blob, corrupt) && corrupt);

    // Explain-style reads and no-op writes on a read-only store.
    auto list = ro.manifests("decl-key");
    assert(list.length == 1);
    ro.useManifest("decl-key", m, "good-key", list);
    assert(ro.probes(probeDigest) !is null);
    assert(ro.preimage("t1") == "input main.d\n");
    assert(ro.publishedRecord("good-key") !is null);
    Stat st;
    bool missing;
    assert(ro.entryStat("results/good-key/out/f", st, missing) && !missing);
    cast(void) ro.secret();
    assert(ro.verify(["bad-key"]) == ["bad-key"]);
    assert(ro.collectGarbage((string) => false) == 0);
    cast(void) ro.evict(0, 0, (string) => false);
    // A read-only store holds nothing, so it never claims a lease (BGS4).
    assert(!ro.lease("good-key") && !ro.leaseAll(["good-key"]));
    ro.close();

    assert(snapshot() == before, "read-only store modified the store directory");

    // The snapshot sees the writes a read-only store must not make: a file
    // touched without changing its bytes, and a link pointed elsewhere.
    import core.time : hours;
    import std.datetime.systime : Clock;
    import std.file : remove, setTimes, symlink;

    const stamp = buildPath(buildRoot, layoutDir, "last-used");
    const later = Clock.currTime + 1.hours;
    setTimes(stamp, later, later);
    assert(snapshot() != before, "a touched file must change the snapshot");
    symlink("a", buildPath(buildRoot, "probe-link"));
    const withLink = snapshot();
    remove(buildPath(buildRoot, "probe-link"));
    symlink("b", buildPath(buildRoot, "probe-link"));
    assert(snapshot() != withLink, "a link pointed elsewhere must change the snapshot");
}

@("store.keys.unsafeRejected")
@system unittest
{
    import std.path : buildPath;
    import std.process : environment, thisProcessID;
    import sparkles.base.vfs.handles : ambientAuthority, Dir, openRoot;
    import sparkles.base.vfs.types : DotDotPolicy, ResolvePolicy, SymlinkPolicy;
    import sparkles.event_horizon.sys : BlockingVfs;

    auto vfs = new BlockingVfs;
    auto tmp = openRoot!(Rights.all)(vfs, environment.get("TMPDIR", "/tmp"), ambientAuthority(),
        ResolvePolicy(SymlinkPolicy.beneath, DotDotPolicy.reject));
    assert(!tmp.hasError);
    const name = text("sparkles-store-keys-", thisProcessID);
    cast(void) tmp.value.removeTree(name);
    auto build = tmp.value.walkAll(name ~ "/build");
    assert(!build.hasError);
    scope (exit)
        cast(void) tmp.value.removeTree(name);

    Store!(Dir!(BlockingVfs, Rights.all)) store;
    assert(Store!(Dir!(BlockingVfs, Rights.all)).open(build.value, "1-1", store));
    scope (exit)
        store.close();
    // A key starting with `#` would read as a journal's header line, so its
    // lease would be invisible to eviction (review 1, finding 1).
    foreach (bad; ["#payload", ".hidden", "a/b", "a\nb", ""])
    {
        assert(!store.putBlob(bad, "t", cast(const(ubyte)[]) "x"), bad);
        assert(!store.lease(bad), bad);
        assert(!store.leaseAll(["ok-key", bad]), bad);
        assert(store.find(bad) is null, bad);
        assert(store.holdAll(["ok-key", bad]) !is null, bad);
    }
    assert(store.putBlob("ok-key", "t", cast(const(ubyte)[]) "x"), store.note);
}

@("store.evict.ownLeasesHold")
@system unittest
{
    import std.process : environment, thisProcessID;
    import sparkles.base.vfs.handles : ambientAuthority, Dir, openRoot;
    import sparkles.base.vfs.types : DotDotPolicy, ResolvePolicy, SymlinkPolicy;
    import sparkles.event_horizon.sys : BlockingVfs;

    auto vfs = new BlockingVfs;
    auto tmp = openRoot!(Rights.all)(vfs, environment.get("TMPDIR", "/tmp"), ambientAuthority(),
        ResolvePolicy(SymlinkPolicy.beneath, DotDotPolicy.reject));
    assert(!tmp.hasError);
    const name = text("sparkles-store-own-", thisProcessID);
    cast(void) tmp.value.removeTree(name);
    auto build = tmp.value.walkAll(name ~ "/build");
    assert(!build.hasError);
    scope (exit)
        cast(void) tmp.value.removeTree(name);

    alias S = Store!(Dir!(BlockingVfs, Rights.all));
    S store;
    assert(S.open(build.value, "1-1", store));
    scope (exit)
        store.close();
    bool dead(string) => false;
    // `putBlob` leases its key: this process may still hand its path out.
    assert(store.putBlob("held-key", "t", cast(const(ubyte)[]) "held bytes"), store.note);
    auto report = store.evict(0, 1UL << 30, &dead);
    assert(report.leased == ["held-key"] && !report.evicted.length, text(report));
    ubyte[] bytes;
    assert(store.readBlob("held-key", bytes) && cast(string) bytes == "held bytes");
    // Once its leases end, the same eviction moves it.
    store.releaseLeases();
    report = store.evict(0, 1UL << 30, &dead);
    assert(report.evicted == ["held-key"], text(report));
}

@("store.readOnly.borrowedReadMisses")
@system unittest
{
    import std.file : rename, write;
    import std.path : buildPath;
    import std.process : environment, thisProcessID;
    import sparkles.base.hash.blake3 : blake3;
    import sparkles.base.vfs.handles : ambientAuthority, Dir, openRoot;
    import sparkles.base.vfs.types : DotDotPolicy, ResolvePolicy, SymlinkPolicy;
    import sparkles.event_horizon.sys : BlockingVfs;

    auto vfs = new BlockingVfs;
    const tmpDir = environment.get("TMPDIR", "/tmp");
    auto tmp = openRoot!(Rights.all)(vfs, tmpDir, ambientAuthority(),
        ResolvePolicy(SymlinkPolicy.beneath, DotDotPolicy.reject));
    assert(!tmp.hasError);
    const name = text("sparkles-store-borrow-", thisProcessID);
    cast(void) tmp.value.removeTree(name);
    auto build = tmp.value.walkAll(name ~ "/build");
    assert(!build.hasError);
    scope (exit)
        cast(void) tmp.value.removeTree(name);

    alias RW = Store!(Dir!(BlockingVfs, Rights.all));
    alias RO = Store!(Dir!(BlockingVfs, Rights.readOnly));
    RW rw;
    assert(RW.open(build.value, "1-1", rw));
    assert(rw.putBlob("whole-key", "t", cast(const(ubyte)[]) "whole"), rw.note);
    assert(rw.putBlob("bad-key", "t", cast(const(ubyte)[]) "bytes"), rw.note);
    rw.close();
    const results = buildPath(tmpDir, name, "build", layoutDir, "results");
    write(buildPath(results, "bad-key", "out", "blob"), "tampered");

    RO ro;
    assert(RO.openReadOnly(build.value, ro));
    scope (exit)
        ro.close();
    ro.hashSample = 1;
    // The entry moves away after its record was read: the borrowed read
    // misses, though everything it read through its handle was whole.
    int n;
    ro.evidence = (string path, const(Stat)* st, scope const(ubyte)[] content) {
        if (path == "results/whole-key/record" && n++ == 0)
            rename(buildPath(results, "whole-key"), buildPath(results, "..", "trash", "moved-whole"));
    };
    assert(ro.find("whole-key", ["blob"]) is null);
    assert(ro.unsettled && !ro.discarded.length);
    // A corrupt entry that moves while it is read is a miss too, not a
    // report of corruption: what was read is not at the key any more.
    ro.unsettled = false;
    n = 0;
    ro.evidence = (string path, const(Stat)* st, scope const(ubyte)[] content) {
        if (path == "results/bad-key/record" && n++ == 0)
            rename(buildPath(results, "bad-key"), buildPath(results, "..", "trash", "moved-bad"));
    };
    assert(ro.find("bad-key", ["blob"]) is null);
    assert(ro.unsettled && !ro.discarded.length, text(ro.discarded));
}

/// Two failures that leave the same outputs differ when they exit with
/// different statuses (BGS9).
@("store.differences.exitStatus")
@safe pure unittest
{
    ResultRecord a, b;
    assert(!differences(a, b).length);
    b.status = 1;
    assert(differences(a, b) == "its exit status");
    // An output whose bytes are the same differs by its executable bit.
    b.status = 0;
    a.outputs = [OutputRecord("script", 1)];
    b.outputs = [OutputRecord("script", 1, true)];
    assert(differences(a, b) == "script");
}

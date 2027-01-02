/**
The shared store (build-graph SPEC §6): published results, the manifest lists
of declared keys, and the leases of the processes using them, on the VFS
beneath the store's own root (BGF4).

$(LREF Store) is one store's layout version directory, `<store>`:

$(LIST
    * `results/<key>/` a published result: `out/`, the action's outputs;
        `diagnostics`, its standard output and error (BGA7), beside `out/`
        and never in it; and `record`, their digests and sizes and the
        action's status;
        * `manifests/<key>` the manifest list of a declared key, most recently
        used first (BGK3);
        * `owners/<owner>` one file per open store, locked by it (store ST3);
        * `journals/<owner>-<gen>` an owner's journals: its holds, a line each
        (store ST12);
        * `ended/` the journals of released holds and of owners that ended,
        which date what they held until eviction folds them into
        `recency.log` (BGS5);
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

import std.algorithm.iteration : filter, splitter;
import std.algorithm.searching : canFind, startsWith;
import std.array : array, join, replace, replicate;
import std.conv : text;
import std.string : indexOf, strip;

import sparkles.base.io.errors : ErrorKind, ioErr, IoError, IoErrorStage, ioOk, OpKind;
import sparkles.base.random : fillSecureRandom;
import sparkles.base.vfs.types : Access, Disposition, EntryKind, isReadOnly, LockKind, OpenMode, Rights, Stat, StatMask;
import sparkles.store.fork_guard : enterOperation, ForkGuard, ForkIdentity, IdentitySource, processIdentity;
import sparkles.store.gated : Exempt, exempt, Gate, GatedDir, gated, insidePrimitive, moveIn;
import sparkles.base.sync : Mutex;
import sparkles.store.holds : AcquisitionGate, Created, createInLeases, Holds, OperationCount;
import sparkles.store.journal : ParseCache;
import sparkles.store.layout : LayoutLock;
import sparkles.store.owners : isOwnerName, Liveness, newOwnerPrefix, Owner, probe, removeAbandonedNew, systemRandom;
import sparkles.store.probes : parseProbes, Probes;
import sparkles.store.mounts : deviceOf, inTheTree, onAllowlist;
import sparkles.store.seal : Expected, removeSealed, removeStoreTree, seal, Sealed, sealDiagnostics, sealRecord, unseal,
    unsealPath;
import sparkles.test_runner.attributes : serial, slow;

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

private void fillRandomBytes(scope ubyte[] bytes) @safe nothrow @nogc
{
    if (!fillSecureRandom(bytes))
        assert(false, "the system gave no random bytes");
}

/// The store's layout version: the name of its directory, `v9` (BGS1, BGS10).
/// 3: a key is marked while its result moves (BGS5). 4: a lease is a line in
/// its holder's journal, and recency comes from the journals (BGS4, BGS5).
/// 5: a record ends with an `end` line (format 3), and a result whose record is
/// broken is replaced; format 2's maintenance would drop format 3's lists.
/// 6: canonicalized tool flags and single-file blobs (BGS1, BGS10).
/// 7: a manifest keys a module the compile imported by its text with the
/// bodies it never read masked (format 5, BGK10); format 4's parser would
/// skip those entries, and match on the rest.
/// 8: the store memory model (`docs/specs/store/memory-model.md`), reached
/// in steps: so far its owners (ST2-ST5, ST34) and its layout lock (ST28).
/// 9: a result keeps its diagnostics in `diagnostics` beside `out/`, never in
/// it, so an action may declare `output.log` (format 7, build graph BGA7).
enum uint layoutVersion = 9;

/// Every field a file's identity is compared by (BGK5, BGS12): its device
/// and inode, size, and modification and status-change times.
enum StatMask identityMask = cast(StatMask)(StatMask.mtime | StatMask.identity | StatMask.change);

/// The layout directory's name beneath the store's top directory.
enum string layoutDir = text("v", layoutVersion);

/// The format version of every record and manifest list (BGS10, BGK1): it
/// changes with any change to how a key, a manifest or a record is made.
/// 3: a record ends with an `end` line, so one cut short is corrupt (BGS6).
/// 5: a manifest's `masked` entries (BGK10).
/// 6: a result record names its generation, and its `end` line carries the
/// digest of every byte before it (store ST7, ST35).
/// 7: a result record names its diagnostics' size and digest, and a digest
/// record holds a copy of them (build graph BGA7, BGS5).
/// 8: those diagnostics are a transcript, each line tagged with its stream
/// and whether it ended, where format 7 kept the plain text: bytes that
/// read as both (`e hello`) mean another thing to each (build graph BGA7;
/// codex review 28, finding 4).
/// 9: an object's library names are recorded only when read whole by the
/// parser that reports what it could not read, and diagnostics past 64 MiB
/// are no record: a format-8 record's names may be a list read in part,
/// taken for a known one, and its diagnostics were bounded by no cap
/// (build graph BGK9, BGA7; codex review 30, blocker 2).
/// 10: a record names the version of the reader that read its outputs'
/// library names (`library-reader`), so names a reader read are never
/// taken by another; format 9's are another reader's (build graph BGK9;
/// codex review 32, blocker 1).
enum uint formatVersion = 10;

/// BGA7: the most diagnostics a result keeps, in bytes. A record naming more
/// is no record of this format, and a reader reads no more of a
/// `diagnostics` file than its record names and one byte over, so neither
/// an action's output nor a damaged file can make a reader hold more
/// (codex review 29, finding 5).
enum ulong maxDiagnosticsBytes = 64UL << 20;

/// BGA7, ST16: the most a record file holds, in bytes, a digest record's
/// copy of its diagnostics included. Publication refuses a record that,
/// with that copy, would be longer, and a reader reads no more of a record
/// file than this and one byte over, so a damaged one far longer is no
/// record, found without holding it (codex review 30, finding 6; agy review
/// 30, finding 7).
enum ulong maxRecordBytes = 4 * maxDiagnosticsBytes;

/// The bytes the `diagnostics-copy` line of a digest record of `r` takes.
package ulong copyLineBytes(const ref ResultRecord r) @safe pure nothrow @nogc
    => r.hasDiagnostics ? "diagnostics-copy \n".length + 2 * r.diagnosticsSize : 0;

// ST35: a preimage's framing, which ends its payload with one line feed of
// its own; a preimage written before it has none, so its last line feed was
// data, and it reads as absent rather than one byte short (codex review 19,
// finding 19).
private enum preimageFraming = "/framed";

/**
ST1: whether the store accepts `key`, which must match
`[0-9a-z][0-9a-z-]{0,127}`. A key names a directory under `results/` and is
one line of a journal, so the grammar leaves out `#` (a journal's header),
line breaks, `.` and `/` (a hidden or relative entry) and upper case (two
keys that a case-insensitive file system would fold into one).
*/
bool isValidKey(scope const(char)[] key) @safe pure nothrow @nogc
{
    static bool lowerAlnum(char c) @safe pure nothrow @nogc => c >= '0' && c <= '9' || c >= 'a' && c <= 'z';
    if (key.length == 0 || key.length > 128 || !lowerAlnum(key[0]))
        return false;
    foreach (c; key[1 .. $])
        if (!lowerAlnum(c) && c != '-')
            return false;
    return true;
}

///
@("store.ST1.isValidKey")
@safe pure nothrow @nogc unittest
{
    assert(isValidKey("a-key"));
    assert(isValidKey("0123abcdef"));
    assert(isValidKey("7"));
    char[129] long_ = 'a';
    assert(isValidKey(long_[0 .. 128]));
    assert(!isValidKey(long_[]));
    assert(!isValidKey(""));
    assert(!isValidKey("#payload"));
    assert(!isValidKey(".hidden"));
    assert(!isValidKey("a/b"));
    assert(!isValidKey("a\nb"));
    assert(!isValidKey("a b"));
    assert(!isValidKey("a\0b"));
    // ST1: no upper case (a case-insensitive file system would fold two
    // keys into one), no `.` or `_`, and no leading `-`.
    assert(!isValidKey("Abc"));
    assert(!isValidKey("abC"));
    assert(!isValidKey("a.b"));
    assert(!isValidKey("a_b"));
    assert(!isValidKey("-ab"));
}

/// The owner a journal's name (`<owner>-<gen>`, ST12) or a lease file's name
// (`<owner>-<n>`, ST11) names: what precedes its last `-`, or the whole name.
private string journalOwner(string name) @safe pure nothrow @nogc
{
    foreach_reverse (i, c; name)
        if (c == '-')
            return name[0 .. i];
    return name;
}

// ST23: the generations this process refused, for as long as it runs, in
// every store value of it: by the layout directory's identity, the key and
// the generation id. ST36 (codex reviews 17 to 20, finding 18): one set per
// process, an immutable owner (the store's whole fork identity: marker,
// epoch and pid, so a child in a new PID namespace keeping its parent's pid
// is another process) beside its own lock and maps, published by one atomic
// pointer. A process that finds the pointer naming another owner makes a
// fresh set and swaps it in; nothing ever resets a set in place, so no
// thread reads an owner being written or uses a map being cleared, and a
// child never takes a lock a vanished parent's thread held: the old set's.
private final class RefusalSet
{
    immutable ForkIdentity owner;
    Mutex lock;
    bool[string] refusals;
    bool[string] refusedKeys; // scope/key, for `isRefusedKey`

    this(ForkIdentity owner) @safe pure nothrow
    {
        this.owner = owner;
    }
}

private shared RefusalSet refusalSet_;

// ST36 (codex review 17, finding 9): a forked child that runs handlers drops
// the parent's set; its first use makes its own.
private extern (C) void freshRefusals() nothrow @nogc
{
    import core.atomic : atomicStore;

    atomicStore(refusalSet_, cast(shared RefusalSet) null);
}

version (Posix) shared static this()
{
    import core.sys.posix.pthread : pthread_atfork;

    const failed = pthread_atfork(null, null, &freshRefusals);
    assert(failed == 0, "pthread_atfork failed");
}

/*
ST32: whether the file system under `v` offers what a writable store relies
on: an exclusive `flock` another open file description cannot take (its own
owner file, `owner`, refuses a shared lock through a second description); a
no-replace rename that refuses an existing name; and a directory rename from
`staging/` to `results/`. The probes live in `staging/probe-<owner>-1/`, which
ST6 reclaims from a dead owner, and in `results/.probe-<owner>`, no key.
*/
private bool probeWritingPrimitives(D, I)(ref D v, ref D owners, string owner, I ownerIdentity)
{
    import sparkles.base.io.errors : ErrorKind;
    import sparkles.store.owners : Liveness, probe, readRegular;

    // Its lock holds another description off: a second open of the owner
    // file, in the tree, cannot take a shared lock, and fails would-block,
    // nothing else (codex review 20): `probe`'s `alive` also stands for
    // errors, which prove nothing here.
    {
        auto second = owners.openFile!readRegular(owner);
        if (second.hasError)
            return false;
        // The very file this owner locked, in the tree: a file substituted
        // at its name (another one, already locked) proves nothing (codex
        // review 21).
        {
            ulong device;
            auto mine = ownerIdentity;
            auto theirs = second.value.stat(StatMask.identity);
            if (!deviceOf(owners, device) || !inTheTree(second.value, device) || mine.hasError || theirs.hasError
                || !mine.value.hasIdentity || !theirs.value.hasIdentity || mine.value.device != theirs.value.device
                || mine.value.inode != theirs.value.inode)
                return false;
        }
        auto l = second.value.lock(LockKind.shared_, false);
        if (!l.hasError)
        {
            cast(void) second.value.unlock();
            return false; // taken: the owner's lock held nothing off
        }
        if (l.error.kind != ErrorKind.wouldBlock)
            return false;
    }
    auto staging = v.walk("staging");
    auto results = v.openDir("results"); // never through a link (agy review 29)
    if (staging.hasError || results.hasError)
        return false;
    const dirName = "probe-" ~ owner ~ "-1";
    cast(void) staging.value.exempt!(Exempt.open).removeTree(dirName);
    auto probes = staging.value.exempt!(Exempt.open).walkAll(dirName);
    if (probes.hasError)
        return false;
    scope (exit)
        cast(void) staging.value.exempt!(Exempt.open).removeTree(dirName);
    enum mode = OpenMode(Access.write, Disposition.createNew);
    {
        auto a = probes.value.exempt!(Exempt.open).openFile!mode("st32-probe");
        auto b = probes.value.exempt!(Exempt.open).openFile!mode("st32-target");
        if (a.hasError || b.hasError)
            return false;
    }
    // No-replace: refuses the existing name, and replaces nothing.
    auto r = probes.value.exempt!(Exempt.open).renameNoReplaceAt("st32-probe", probes.value, "st32-target");
    if (!r.hasError || r.error.kind != ErrorKind.exists)
        return false;
    // A directory, from `staging/` into `results/` and back.
    const inResults = ".probe-" ~ owner;
    if (probes.value.exempt!(Exempt.open).mkdirAt("st32-dir").hasError
        || probes.value.exempt!(Exempt.open).renameNoReplaceAt("st32-dir", results.value, inResults).hasError)
        return false;
    return !results.value.exempt!(Exempt.open).renameAt(inResults, probes.value, "st32-dir").hasError;
}

// The ids opened stores draw for their per-thread results, from 1.
private shared ulong lastResultsId;
private ulong nextResultsId() @trusted nothrow @nogc
{
    import core.atomic : atomicOp;

    return atomicOp!"+="(lastResultsId, 1);
}

/// A test seam: the identity `refusalsOfThisProcess` reads.
private __gshared IdentitySource refusalsIdentity = &processIdentity;
/// A test seam: called by a thread that made a fresh set, before it swaps it
/// in.
private __gshared void delegate() beforeRefusalSwap;

// This process's refusal set: the one published, when its owner is this
// process; else a fresh one, swapped in (a thread that loses the swap uses
// the winner's).
private RefusalSet refusalsOfThisProcess() @trusted
{
    import core.atomic : atomicLoad, cas;

    const me = refusalsIdentity();
    while (true)
    {
        auto current = cast(RefusalSet) atomicLoad(refusalSet_);
        if (current !is null && current.owner == me)
            return current;
        auto fresh = new RefusalSet(me);
        if (beforeRefusalSwap !is null)
            beforeRefusalSwap();
        if (cas(&refusalSet_, cast(shared) current, cast(shared) fresh))
            return fresh;
    }
}

private void refuse(string where, string key, string gen) @trusted
{
    auto set = refusalsOfThisProcess();
    auto g = set.lock.guard();
    set.refusals[where ~ "/" ~ key ~ "/" ~ gen] = true;
    set.refusedKeys[where ~ "/" ~ key] = true;
}

// Whether this process refused any generation of `key`.
private bool isRefusedKey(string where, string key) @trusted
{
    auto set = refusalsOfThisProcess();
    auto g = set.lock.guard();
    return ((where ~ "/" ~ key) in set.refusedKeys) !is null;
}

private bool isRefused(string where, string key, string gen) @trusted
{
    if (!gen.length)
        return false;
    auto set = refusalsOfThisProcess();
    auto g = set.lock.guard();
    return ((where ~ "/" ~ key ~ "/" ~ gen) in set.refusals) !is null;
}

// How many manifests a declared key keeps (BGK3).
enum size_t manifestBound = 16;

/// How many ended lease journals a closing process leaves before it folds
/// them into `recency.log` (BGS5).
enum size_t endedJournalBound = 64;

// ST26: the latest use of each key the journal `name`'s complete `U` lines
// name, in nanoseconds since the epoch: a hold alone dates nothing.
private long[string] journalUses(scope const(char)[] name, const(ubyte)[] bytes) @safe
{
    import sparkles.store.journal : JournalParse, readJournal;

    JournalParse p;
    const view = readJournal(name, bytes, p);
    long[string] at;
    if (view.parse is null)
        return at;
    foreach (k, s; view.parse.uses)
        at[k] = s * 1_000_000_000L;
    return at;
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
    ulong bytes;      /// its outputs' bytes and its diagnostics' (BGA7)
    long recency;     /// its last use (ST26), or its publication when none, in ns since the epoch
    string generation; /// ST7: the generation listed, which an eviction chose
    /// ST19: a whole record in a format this build does not know: `bytes`
    /// is its tree's, and only eviction lists it.
    bool other;
    /// No record of its key could be read: `bytes` is its tree's, and only
    /// eviction lists it.
    bool damaged;
    /// For an `other` or `damaged` entry: its directory's identity as
    /// listed (`-<device>:<inode>:<ctime>`), so an eviction moves that
    /// object and no other put there since (codex review 20, on finding 4).
    string pinned;
}

/// What an eviction did (BGS5).
/// ST16: what a lookup found, exactly one, the first that applies in this
/// order.
/// What a removal (BGS7) did with one key, decided under its mark (ST21).
enum Removal : ubyte
{
    removed,      /// its selected generation moved, or its selected digest record went
    notSelected,  /// what is there is not selected
    otherFormat,  /// what is there is another format's, left to it
    nothingThere, /// neither a result nor a digest record, under the mark
    held,         /// a hold or another collection's mark kept it
    failed,       /// a step failed or could not be decided: `why` says which
}

/// ditto
struct RemovalOutcome
{
    string key;
    Removal what;
    string why;
}

enum LookupOutcome : ubyte
{
    busy,       /// a live mark, a hold not taken, or leases that cannot be read
    absent,     /// no generation at the key, or it moved during the read
    unreadable, /// a permission or I/O error on something that exists
    other,      /// a whole record in a format this build does not know
    corrupt,    /// a generation still in place that fails a check
    hit,        /// a complete, valid generation
}

struct EvictionReport
{
    string[] evicted;      /// the result keys evicted, their records kept
    string[] leased;       /// the ones a live lease held back: the overshoot
    size_t recordsDropped; /// records and preimages dropped for the second bound
    ulong resultBytes;     /// the results' bytes afterwards
    ulong recordBytes;     /// the records' bytes afterwards
    /// ST22: with `reclaim`, the output and diagnostics bytes of the
    /// evicted trees actually deleted from `trash/`; one whose deletion
    /// failed counts nothing.
    ulong reclaimedBytes;
    /// ST19: the keys whose inspection was inconclusive, left in place.
    string[] inconclusive;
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
    /// BGK9: the version of the reader that read its outputs' library
    /// names, zero when none was read: names another reader read are not
    /// this one's, whatever the record's format, so a change to the reader
    /// changes its version and no format (codex review 32, blocker 1).
    uint libraryReader;
    /// ST7: the generation's id, 32 hexadecimal digits drawn when it was
    /// published; a condemnation and a digest record name it.
    string generation;
    /// BGA7: whether the result keeps diagnostics: the action's standard
    /// output and error, in the generation's `diagnostics` file beside
    /// `record` and `out/`, never among its outputs. A blob has none (BGS13).
    bool hasDiagnostics;
    /// BGA7: their size, zero for an empty stream, and their BLAKE3 digest.
    ulong diagnosticsSize;
    /// ditto
    ubyte[32] diagnosticsDigest = emptyDigest;
    /**
    BGA7: the diagnostics' bytes, when known: those a publisher hands
    $(LREF Store.publish), those a lookup read whole, and a digest record's
    copy (BGS5). Only a digest record's text holds them
    (`diagnosticsCopied`); a generation's record names their size and
    digest alone.
    */
    const(ubyte)[] diagnostics;
    /// BGS5: whether this is a digest record's, which holds a copy of the
    /// diagnostics.
    bool diagnosticsCopied;

    /// BGA7: keeps `bytes` as the result's diagnostics, their size and
    /// digest recorded.
    void keepDiagnostics(const(ubyte)[] bytes) @safe pure nothrow @nogc
    {
        import sparkles.base.hash.blake3 : blake3;

        hasDiagnostics = true;
        diagnostics = bytes;
        diagnosticsSize = bytes.length;
        diagnosticsDigest = blake3(bytes);
    }

    /// The record's text.
    string text() const @safe pure => textAs(generation);

    /// The record's text, naming the generation `id` (ST7) in place of its own.
    string textAs(string id) const @safe pure
    {
        string s = "format " ~ formatVersion.text ~ "\ngeneration " ~ id ~ "\ntask " ~ task
            ~ "\ntoolchain " ~ toolchain ~ "\ndeclared " ~ declaredKey
            ~ "\nresult " ~ resultKey ~ "\nstatus " ~ status.text ~ "\n";
        // BGA7: `diagnostics <digest> <size>`; a digest record's copy of
        // their bytes follows it in hexadecimal, so a record stays lines.
        if (hasDiagnostics)
        {
            s ~= "diagnostics " ~ hexOf(diagnosticsDigest) ~ " " ~ diagnosticsSize.text ~ "\n";
            if (diagnosticsCopied)
                s ~= "diagnostics-copy " ~ hexBytes(diagnostics) ~ "\n";
        }
        // BGK9: after `status` and its `diagnostics`, which keep together.
        if (libraryReader)
            s ~= "library-reader " ~ libraryReader.text ~ "\n";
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
        // ST35: whole only with its last line, the digest of all before it.
        return withEnd(s);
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

// ST35: `body` and its last line, `end <digest>`, the store's BLAKE3 digest of
// every byte of `body`.
private string withEnd(string body) @safe pure
{
    import sparkles.base.hash.blake3 : blake3;

    return body ~ "end " ~ hexOf(blake3(cast(const(ubyte)[]) body)) ~ "\n";
}

/**
ST35: `body` made a whole record, ended by `end <digest>`. For tests and
tools that write a record in another format, or edit one, and must keep it
whole: a record cut short or edited without it reads as damaged, never as
another format.
*/
string wholeRecord(string body) @safe pure => withEnd(body);

/**
BGS5: the digest record an eviction writes for the generation whose record
is `record` and whose diagnostics are `diagnostics`: the record with a copy
of them. Null when `record` does not parse, or names other diagnostics. For
tests and tools that stand in for an eviction.
*/
string digestRecordText(scope const(char)[] record, const(ubyte)[] diagnostics) @safe pure
{
    import sparkles.base.hash.blake3 : blake3;

    ResultRecord r;
    if (!parseRecord(record, r))
        return null;
    if (r.hasDiagnostics)
    {
        if (diagnostics.length != r.diagnosticsSize || blake3(diagnostics) != r.diagnosticsDigest)
            return null;
        r.diagnostics = diagnostics;
        r.diagnosticsCopied = true;
    }
    return r.text;
}

/// BGS12, ST35: a whole-run record's file for `payload`, framed by one line
/// feed before its `end` line, so any payload reads back as written.
string fastRecordFile(string payload) @safe pure => wholeRecord(payload ~ "\n");

/// ditto: the payload a whole-run record's file holds, or null when it is
/// cut short.
const(char)[] fastRecordPayload(scope return const(char)[] file) @safe pure
{
    const body = recordBody(file);
    return body is null || !body.length || body[$ - 1] != '\n' ? null : body[0 .. $ - 1];
}

/// ST35: the bytes of a whole record before its `end` line, or null when it
/// is cut short.
const(char)[] recordBody(scope return const(char)[] source) @safe pure => wholeBody(source);

// BGS6: an entry with no readable generation id, named by the identity of
// its directory as a lookup pinned it: `-<device>:<inode>:<ctime>`, the
// change time telling a directory made since at a reused inode (codex review
// 20, on finding 5). Never a
// generation id, which holds no `-` first.
private string pinnedName(const ulong[2] seen, long ctimeNs) @safe pure => text("-", seen[0], ":", seen[1], ":", ctimeNs);

// ST35: the bytes before a whole record's `end <digest>` line, or null when
// its last line is missing or its digest does not match: cut short.
private const(char)[] wholeBody(scope return const(char)[] source) @safe pure
{
    import sparkles.base.hash.blake3 : blake3;
    import std.string : lastIndexOf;

    if (!source.length || source[$ - 1] != '\n')
        return null;
    const start = source[0 .. $ - 1].lastIndexOf('\n') + 1;
    const last = source[start .. $ - 1];
    if (last.length != 4 + 64 || last[0 .. 4] != "end ")
        return null;
    const body = source[0 .. start];
    if (last[4 .. $] != hexOf(blake3(cast(const(ubyte)[]) body)))
        return null;
    return body;
}

// BGS10, ST16: a record's first line, its version line, as every reader
// reads it: `format `, one digit or more, as many as there are, and a line
// feed; any other first line names no format. Taken a byte at a time, so a
// reader of a record held whole (`formatNamed`) and one streaming a record
// longer than its bound (`longerRecord`) read it by one grammar, however
// long the line is and wherever the bytes in hand end: no record is another
// format to one and damaged to the other (codex review 32, finding 11;
// codex review 33, finding 14; agy review 33, finding 17).
private struct VersionLine
{
    enum State : ubyte
    {
        reading, /// not yet known
        named,   /// a version line: `count` digits, the first `keptAtMost` held
        none,    /// no version line
    }

    // More digits than this build's version has, so a number held in part
    // is still known not to be this build's.
    enum size_t keptAtMost = 20;
    enum prefix = "format ";

    State state;
    ulong count; /// the digits taken
    private char[keptAtMost] digits;
    private size_t at; // the bytes of `prefix` taken

    /// Takes `c`, the line's next byte, while it is not yet known.
    void put(char c) @safe pure nothrow @nogc
    {
        if (state != State.reading)
            return;
        if (at < prefix.length)
        {
            if (c != prefix[at++])
                state = State.none;
            return;
        }
        if (c >= '0' && c <= '9')
        {
            if (count < keptAtMost)
                digits[cast(size_t) count] = c;
            ++count;
            return;
        }
        state = c == '\n' && count ? State.named : State.none;
    }

    /// ditto, each of `bytes` until it is known.
    void put(scope const(ubyte)[] bytes) @safe pure nothrow @nogc
    {
        foreach (b; bytes)
        {
            if (state != State.reading)
                return;
            put(cast(char) b);
        }
    }

    /// The digits held: all of them when there are at most `keptAtMost`.
    const(char)[] held() const return @safe pure nothrow @nogc
        => digits[0 .. count < keptAtMost ? cast(size_t) count : keptAtMost];

    /// Whether it names this build's format.
    bool ours() const @safe pure nothrow @nogc
    {
        enum string version_ = text(formatVersion);
        return state == State.named && count == version_.length && held == version_;
    }
}

// The number `source`'s version line names, a slice of it; null when its
// first line names no format (`VersionLine`).
private const(char)[] formatNamed(scope return const(char)[] source) @safe pure nothrow @nogc
{
    VersionLine line;
    line.put(cast(const(ubyte)[]) source);
    return line.state == VersionLine.State.named
        ? source[VersionLine.prefix.length .. VersionLine.prefix.length + cast(size_t) line.count] : null;
}

// Whether a record's first line names a format other than this build's
// (BGS10): `format <number>`, the number another; anything else is no
// format at all.
private bool otherFormat(scope const(char)[] whole) @safe pure
{
    // ST16: only a whole record (ST35) is judged by its format.
    const source = wholeBody(whole);
    if (source is null)
        return false;
    const named = formatNamed(source);
    enum string ours = text(formatVersion);
    return named !is null && named != ours;
}

/// Parses a record; false for another format or a malformed one.
bool parseRecord(scope const(char)[] source, out ResultRecord r) @safe pure
{
    import std.conv : ConvException, to;
    import std.string : lineSplitter;

    // ST35: whole first, by its last line; nothing else is read before.
    const body = wholeBody(source);
    if (body is null)
        return false;
    // ST16: its first line, and only it, names its format: this build's,
    // or it is no record of this format (codex review 17, finding 20).
    {
        const nl = body.indexOf('\n');
        string first;
        if (nl == size_t.max || !word(body[0 .. nl], "format", first) || first != formatVersion.text)
            return false;
    }
    bool formatSeen, statusSeen, taskSeen, declaredSeen, generationSeen, toolchainSeen, resultSeen;
    bool diagnosticsSeen;
    // BGA7: `diagnostics` right after `status`, and a digest record's
    // `diagnostics-copy` right after it, as `text` writes them (codex review
    // 27, finding 13). BGK9: `library-reader` right after the last of them,
    // before any `output`, as `text` writes it too (agy review 33, finding 26).
    enum Line : ubyte { other, status, diagnostics, copy }
    enum copyPrefix = "diagnostics-copy ";
    Line previous;
    // Each singleton field once; a second is malformed, never a later
    // value read over the first (codex review 20, on finding 19).
    // LF only: a recorded name may hold a CR, never an LF.
    for (size_t at = 0, end = 0; at < body.length; at = end + 1)
    {
        end = body.indexOf('\n', at);
        if (end == size_t.max)
            end = body.length;
        const line = body[at .. end];
        string rest;
        const before = previous;
        previous = Line.other;
        if (word(line, "format", rest))
        {
            if (formatSeen)
                return false; // a second version line
            formatSeen = rest == formatVersion.text;
        }
        else if (word(line, "library-reader", rest))
        {
            import std.conv : ConvException, to;

            if (before == Line.other || r.libraryReader || !rest.length || rest[0] == '0' || rest.length > 9)
                return false;
            foreach (c; rest)
                if (c < '0' || c > '9')
                    return false;
            r.libraryReader = rest.to!uint;
        }
        else if (word(line, "generation", rest))
        {
            import sparkles.store.owners : isOwnerName;

            // ST7: 32 hexadecimal digits, as an owner's name is.
            if (!isOwnerName(rest) || generationSeen)
                return false;
            generationSeen = true;
            r.generation = rest;
        }
        else if (word(line, "task", rest))
        {
            if (taskSeen)
                return false;
            taskSeen = true;
            r.task = rest;
        }
        else if (word(line, "toolchain", rest))
        {
            if (toolchainSeen)
                return false;
            toolchainSeen = true;
            r.toolchain = rest;
        }
        else if (word(line, "declared", rest))
        {
            if (declaredSeen)
                return false;
            declaredSeen = true;
            r.declaredKey = rest;
        }
        else if (word(line, "result", rest))
        {
            if (resultSeen)
                return false;
            resultSeen = true;
            r.resultKey = rest;
        }
        else if (word(line, "status", rest))
        {
            if (statusSeen)
                return false;
            statusSeen = true;
            previous = Line.status;
            try
                r.status = rest.to!int;
            catch (ConvException)
                return false;
        }
        else if (word(line, "diagnostics", rest))
        {
            // BGA7: <digest> <size>, once, right after the status.
            if (before != Line.status || diagnosticsSeen || r.outputs.length || rest.length < 64 + 2
                || !parseHex(rest[0 .. 64], r.diagnosticsDigest) || rest[64] != ' ')
                return false;
            diagnosticsSeen = true;
            r.hasDiagnostics = true;
            previous = Line.diagnostics;
            try
                r.diagnosticsSize = rest[65 .. $].to!ulong;
            catch (ConvException)
                return false;
            if (r.diagnosticsSize > maxDiagnosticsBytes)
                return false;
        }
        else if (line.length >= copyPrefix.length && line[0 .. copyPrefix.length] == copyPrefix)
        {
            import sparkles.base.hash.blake3 : blake3;

            // BGS5: a digest record's copy, once, right after the line it
            // copies, and whole: of the size and digest that line records.
            // Read in place, and its length judged before it is decoded, so
            // a copy longer than the size recorded is held no second time
            // (codex review 30, finding 6).
            const hex = line[copyPrefix.length .. $];
            ubyte[] bytes;
            if (before != Line.diagnostics || r.diagnosticsCopied || r.outputs.length
                || hex.length != 2 * r.diagnosticsSize || !parseHexBytes(hex, bytes)
                || bytes.length != r.diagnosticsSize || blake3(bytes) != r.diagnosticsDigest)
                return false;
            r.diagnostics = bytes;
            r.diagnosticsCopied = true;
            previous = Line.copy;
        }
        else if (word(line, "output", rest))
        {
            // <digest> <size> <x|-> <path>
            OutputRecord o;
            // The digest, then exactly one space (codex review 21).
            if (rest.length < 64 + 1 || !parseHex(rest[0 .. 64], o.digest) || rest[64] != ' ')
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
            // Exactly `x` or `-`, a space after (codex review 20).
            if ((rest[space + 1] != 'x' && rest[space + 1] != '-') || rest[space + 2] != ' ')
                return false;
            o.executable = rest[space + 1] == 'x';
            o.path = rest[space + 3 .. $];
            r.outputs ~= o;
        }
        else if (line == "libraries" || line.startsWith("libraries\t"))
        {
            // `libraries` alone is no name; a tab, then nothing, is no list
            // `text` writes: one empty name, which reads back as none, is
            // never published (agy review 33, finding 26).
            if (!r.outputs.length || r.outputs[$ - 1].librariesKnown || line.length == 10)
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
    return formatSeen && generationSeen && statusSeen && taskSeen && toolchainSeen && declaredSeen
        && r.resultKey.length;
}

/// Parses a manifest list: manifests separated by `--` lines, after a
/// `format` line; empty for another format. A manifest's `key` line, which
/// lists written before it lack, is its cached result key.
Manifest[] parseManifestList(const(char)[] whole) @safe pure
{
    // ST35: a list cut short reads as absent.
    const source = recordBody(whole);
    if (source is null)
        return null;
    Manifest[] list;
    Manifest current;
    bool any, formatSeen;
    // LF only: a path the compiler read or probed may hold a CR.
    foreach (line; source.splitter('\n'))
    {
        string rest;
        if (word(line, "format", rest))
        {
            // Its first line, and only it (codex review 18, finding 19).
            if (rest != formatVersion.text || formatSeen || any || list.length)
                return null;
            formatSeen = true;
        }
        else if (!formatSeen)
            return null;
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
    return wholeRecord(s); // ST35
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
// ST32: why the calling thread's last open refused a store it found, or
// null; the caller reports it (codex review 20).
private string openRefusal_;
/// ditto
string lastOpenRefusal() @safe nothrow @nogc => openRefusal_;

// ST32: whether `name` in `parent` is absent by its own no-follow stat: a
// dangling link, or a stat that fails otherwise (EIO), is not (codex
// review 23).
private bool absentName(P)(ref P parent, scope const(char)[] name)
{
    auto st = parent.statAt(name);
    return st.hasError && st.error.kind == ErrorKind.notFound;
}

// ST32: the directory `name` in `parent` is itself a directory, by its own
// no-follow stat, and is the directory `opened` names: a protocol directory
// that is a link, to another directory of the same tree say, is refused
// (codex review 21).
private bool itself(P, O)(ref P parent, scope const(char)[] name, ref O opened)
{
    import sparkles.base.vfs.types : EntryKind;

    auto st = parent.statAt(name, identityMask);
    auto id = opened.stat(identityMask);
    return !st.hasError && !id.hasError && st.value.kind == EntryKind.directory && st.value.hasIdentity
        && id.value.hasIdentity && st.value.device == id.value.device && st.value.inode == id.value.inode;
}

// ST32: the layout's fixed directories, which both openers check lie in the
// top directory's one tree (`owners/` is opened apart).
private immutable string[] protocolDirs = ["results", "manifests", "leases", "staging", "trash", "preimages",
    "records", "digests", "probes", "fast", "ended", "journals", "retiring"];

struct Store(D)
{
    /// True when the store's directory handle is read-only: lookups never write
    /// leases, journals, manifests, or move corrupt entries to `trash/`.
    enum bool readOnly = D.rights.isReadOnly;

    // ST36: the process that opened the store; every operation checks it
    // first, after counting itself in progress (`forkCheck`).
    private ForkGuard guard;
    // ST34: every operation in flight, which close drains; none after it.
    private OperationCount operations;
    // The results a publication reports (BGS3, ST18), cleared as each one
    // begins.
    private void clearPublicationResults()
    {
        note = null;
        replaceWaits = trashedOld = false;
        installed = installedDurably = handedOff = outputsLost = outputsUnflushed = false;
    }

    private enum string forkCheck = q{
        auto inProgress_ = enterOperation();
        // ST31: no operation from inside a primitive (a backend's hook that
        // reenters the store), refused before any I/O (codex review 20).
        if (!guard.stillOwner || insidePrimitive(gate31))
        {
            static if (is(typeof(return) == void))
                return;
            else
                return typeof(return).init;
        }
        auto admitted_ = operations.admit();
        if (!admitted_.admitted)
        {
            static if (is(typeof(return) == void))
                return;
            else
                return typeof(return).init;
        }
    };
    // `forkCheck` for an operation whose refusal is `refusal`, where its
    // return type's initial value would read as success.
    private enum string forkCheckOr(string refusal) = q{
        auto inProgress_ = enterOperation();
        if (!guard.stillOwner || insidePrimitive(gate31)) // ST31, as `forkCheck` (codex review 21)
            return } ~ refusal ~ q{;
        auto admitted_ = operations.admit();
        if (!admitted_.admitted)
            return } ~ refusal ~ q{;
    };

    private GatedDir!D v;  // `<store>`, every change admitted (ST31)
    private GatedDir!D digestsDir; // `<store>/digests`, once a cached digest was looked for; gated (ST31)
    private bool digestsHeld;
    // ST23: what scopes this process's refusals: the layout directory's
    // identity, its device and inode.
    private string refusalScope;
    private string holder; // this process's lease name: its owner's (ST2)
    // ST28: the shared lock on `v<N>.lock`, held while the store is open.
    private LayoutLock!D layoutLock;
    // `owners/` (ST3, ST4), when it could be opened.
    private GatedDir!D ownersDir;
    private bool ownersOpen;
    static if (!readOnly)
        private Owner!(GatedDir!D) owner; // ST3: registered before any journal
    private string[] leased;
    private bool[string] leasedNow; // `leased`, by key
    private size_t staged;
    // ST13: a collector's parses of other owners' journals, by name.
    private ParseCache journalCache;

    // ST11, ST12, ST14: this owner's holds: its journals, `journals/<owner>-<gen>`,
    // its lease files, and the in-memory set its own collections read.
    static if (!readOnly)
        private Holds!(GatedDir!D) holds;
    // ST14: acquisitions in flight, which a release waits for and excludes.
    private AcquisitionGate gate;
    // `leased` and `leasedNow`, which concurrent acquisitions update.
    private Mutex leasedLock;

    // Single compile-time gate for store mutations: a read-only Store holds a
    // read-only handle and fails to compile if any write path omits
    // `static if (!readOnly)`.
    private ref GatedDir!D writeV()() return
    {
        static assert(!readOnly, "Store: write attempted on a read-only Store");
        return v;
    }

    // The results below are the calling thread's: each describes the last
    // operation this thread ran on this store (an operation is one thread,
    // DB4). Another thread's operations neither see nor overwrite them
    // (codex review 17, finding 8).
    /// The calling thread's results of its last operations on this store:
    /// opaque, for `takeResults` and `putResults` alone.
    static struct Results
    {
        string note;
        bool replaceWaits, trashedOld, unsettled, brokenSeen, lastDiscardMoved;
        string lookedUp; // the generation the last lookup read
        ubyte[32] lookedUpDigest; // the digest of the record bytes it read
        bool replaceFailed; // a replacement could not move what it replaces
        bool outputsUnflushed;
        string[] removalProblems;
        RemovalOutcome[] removalOutcomes;
        string[] unverified;
        bool installed, installedDurably, handedOff, outputsLost;
        string[] discarded;
    }
    // Keyed by an id each opened store draws, never reused, so a store
    // opened later at the same address sees none of an earlier one's
    // results on any thread (codex review 18, on review 17's finding 8).
    private static Results[ulong] resultsHere; // thread-local
    private ulong resultsId;
    private ref Results results() @trusted => resultsHere.require(resultsId);

    /**
    The calling thread's results on this store, and their return: for a
    caller that runs one store operation on another thread (a blocking pool
    job, its fiber parked meanwhile) and reads its results on its own. It
    takes its results before the job, puts them on the job's thread before
    the operation, takes them there after it, and puts them back on its own
    thread. The operation still runs whole on one thread, as ST36 requires.
    */
    Results takeResults() => results;
    /// ditto
    void putResults(Results r) @trusted
    {
        resultsHere[resultsId] = r;
    }

    /// Why a publication failed, or what it found; null when nothing.
    ref string note() return => results.note;
    /// Whether the last publication, a replacement (BGS7), left the result
    /// in place because another live process leases it.
    ref bool replaceWaits() return => results.replaceWaits;
    /// Whether the last publication, a replacement (BGS7), moved the result
    /// published before it to `trash/`.
    ref bool trashedOld() return => results.trashedOld;
    /// What the last removal could not do: a listing it could not read
    /// whole, a key it chose and could not move, a flush that failed. Empty
    /// when it did all it chose.
    ref string[] removalProblems() return => results.removalProblems;
    /// Every key the last removal decided, with its outcome (ST21's table).
    ref RemovalOutcome[] removalOutcomes() return => results.removalOutcomes;
    /// What the last verification could not check: each key it left with
    /// something unread, and what (codex review 27, finding 6). Empty when
    /// it read everything it judged.
    ref string[] unverified() return => results.unverified;
    /// Whether the last publication installed its own entry, as against
    /// adopting another's (BGS3).
    ref bool installed() return => results.installed;
    /// Whether that install is known durable: `results/` flushed after its
    /// rename (ST31). False when nothing was installed.
    ref bool installedDurably() return => results.installedDurably;
    /// Whether the last publication handed a generation (its own or one it
    /// adopted) to its caller: linked, and counted (ST18). Installation,
    /// durability and hand-off are three facts (codex review 19, finding 11).
    ref bool handedOff() return => results.handedOff;
    /// Whether the last publication found an output whose flush failed: its
    /// bytes may never have reached the disk, wherever they are now, so the
    /// action that wrote them failed (BGS2; codex review 18, finding 2).
    ref bool outputsUnflushed() return => results.outputsUnflushed;
    /// Whether the last publication left its outputs neither where the
    /// action wrote them nor reachable through its link: the caller's run
    /// lacks them (BGS2).
    ref bool outputsLost() return => results.outputsLost;
    /// What each corrupt entry a lookup or a verification moved to `trash/`
    /// said (BGS6), `corrupt result <key>: <why>`, oldest first, until the
    /// caller takes them.
    ref string[] discarded() return => results.discarded;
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
    /// Called by a digest-record lookup after it read the record, before it
    /// looks for a generation at the key (ST16). Null in every real run.
    void delegate(string key) afterDigestRecordRead;
    /// Called by a replacement after its announcement, before its scan
    /// (ST18): a test starts a release there. Null in every real run.
    void delegate(string key) beforeReplacing;
    /// Called by a verification after it read a result's record, before it
    /// rehashes the outputs. Null in every real run.
    void delegate(string key) duringVerify;
    /// Called by a publication just before its install. Null in every real
    /// run.
    void delegate(string key) beforeInstall;
    /// Called by a removal once a key only a digest record holds was chosen,
    /// before its mark. Null in every real run.
    void delegate(string key) chosenBeforeMark;
    /// Called by a removal under a key's mark, before it reads the key, and
    /// before it drops a selected digest record. Null in every real run.
    void delegate(string key) underRemovalMark, beforeRecordDrop;
    /// Called by `readBlob` after its lookup, before it reads the bytes.
    /// Null in every real run.
    void delegate(string key) beforeBlobRead;
    /// Called by a read-only `readBlob` before its final checks. Null in
    /// every real run.
    void delegate(string key) beforeBorrowEnds;
    /// Called by a lookup before it lists the key's condemnations. Null in
    /// every real run.
    void delegate(string key) beforeCondemnationListing;
    /// Called by a lookup before it opens the entry it stat-ed. Null in every
    /// real run.
    void delegate(string key) beforeEntryOpen;
    /// Called by garbage collection just before it deletes anything from
    /// `trash/` (ST20): a test checks there what is durable. Null in every
    /// real run.
    void delegate() beforeEmptyingTrash;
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
    /// found corrupt. Only the caller clears it. The calling thread's.
    ref bool unsettled() return => results.unsettled;

    /// BGS6: the fraction of hits whose every recorded digest a lookup
    /// rehashes, chosen at random; one rehashes every hit.
    double hashSample = 1.0 / 64;

    /// BGA7, ST16: the most a record file holds here, which publication
    /// and every read of a record keep to: `maxRecordBytes`, lower in a
    /// test only, so a record past it needs no 256 MiB.
    package ulong recordBytesAtMost = maxRecordBytes;

    // BGA7: whether `text_`, the text of `r`, fits a record file here with
    // the copy of its diagnostics a digest record of it would add: the one
    // judgement of every writer of a result's record, so none installs a
    // record its readers refuse (codex review 31, finding 6).
    private bool fitsARecordFile(scope const(char)[] text_, const ref ResultRecord r) const scope
        => text_.length + copyLineBytes(r) <= recordBytesAtMost;

    private ubyte[32] secret_;

    /**
    BGS8: the key a redacted value is digested with in a preimage, private to
    this store (`<store>/secret`), so the preimage shows that the value
    changed without letting it be guessed and checked.
    */
    ref const(ubyte[32]) secret() const return @safe pure nothrow @nogc => secret_;

    /// This store's owner name (ST2): what names its leases, marks and asides.
    string ownerName() const @safe pure nothrow @nogc => holder;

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
                cast(void) writeV().exempt!(Exempt.open).writeFileAtomic("secret", hexOf(fresh));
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
    top directory holds a `CACHEDIR.TAG` (BGS7). The layout's lock
    `v<layout>.lock` is held shared until `close` (ST28), and an owner is
    registered in `owners/` (ST3) under a random name (ST2), which names this
    process's holds and its journals, `journals/<owner>-<gen>`. `label` is
    written into the owner file for people to read. `layout` is this build's
    layout version unless a test plays another build's.
    */
    static bool open(ref D dir, string label, out Store s, uint layout = layoutVersion)
    {
        import core.lifetime : move;
        import sparkles.base.io.errors : IoError;

        s.resultsId = nextResultsId(); // its own results, on every thread
        openRefusal_ = null;
        auto inProgress_ = enterOperation(); // ST36: a child forked meanwhile exits

        // ST32: the top directory is on the allowlist, and its device known,
        // before anything is written in it: an open refused for its file
        // system leaves it as it was (agy review 25, finding 14).
        ulong topDevice;
        string notAllowed;
        if (!onAllowlist(dir, notAllowed) || !deviceOf(dir, topDevice))
        {
            openRefusal_ = notAllowed.length ? notAllowed : "its top directory cannot be looked at (ST32)";
            return false;
        }
        string tag;
        if ((!readAll(dir, "CACHEDIR.TAG", tag) || tag != cacheDirTag)
            && dir.writeFileAtomic("CACHEDIR.TAG", cacheDirTag).hasError) // the caller's top directory
        {
            openRefusal_ = "its CACHEDIR.TAG cannot be written"; // every refusal says why (codex review 23)
            return false;
        }
        s.guard = ForkGuard.make();
        IoError error;
        if (!LayoutLock!D.take(dir, layout, true, s.layoutLock, error))
        {
            openRefusal_ = "its layout lock could not be taken: " ~ error.text; // ST28, ST32
            return false;
        }
        // A refusal from here releases the layout lock it took: no half-made
        // store keeps it (codex review 23).
        bool opened;
        scope (exit)
            if (!opened)
                cast(void) s.layoutLock.close();
        // ST31: from here every handle on the layout is gated; the opener's
        // changes are exempt until it returns the store.
        s.gate31 = new Gate(null);
        auto vRaw = dir.walkAll("v" ~ layout.text); // the caller's top directory, not yet the store's
        if (vRaw.hasError)
        {
            openRefusal_ = "its layout directory cannot be opened or made: " ~ vRaw.error.text;
            return false;
        }
        // ST32: the layout and `owners/` are themselves, by their own
        // no-follow stats, before the owner registers there: a link to
        // another layout (`v7 -> v8`) or another directory is refused
        // (codex review 22).
        if (!itself(dir, "v" ~ layout.text, vRaw.value))
        {
            openRefusal_ = "its layout directory is not itself (a link?) (ST32)";
            return false;
        }
        auto v = ioOk(gated(move(vRaw.value), s.gate31));
        // ST32: the layout lies in the top directory's one tree before
        // anything is made in it.
        if (!inTheTree(v.value, topDevice))
        {
            openRefusal_ = "its layout does not lie in one tree (ST32)";
            return false;
        }
        // ST32: every protocol directory already there is itself and in the
        // one tree before anything is made in the layout, `owners/`
        // included, and before the owner registers: an open it refuses
        // makes nothing (agy review 25, finding 14; codex review 26). Each
        // name by its own no-follow stat first: a link there, dangling or
        // not, is refused, never followed.
        foreach (sub; protocolDirs)
        {
            auto named = v.value.statAt(sub, identityMask);
            if (named.hasError && named.error.kind == ErrorKind.notFound)
                continue;
            if (named.hasError || named.value.kind != EntryKind.directory)
            {
                openRefusal_ = sub ~ "/ is not a directory of its own (a link?) (ST32)";
                return false;
            }
            auto there = v.value.walk(sub);
            if (there.hasError || !inTheTree(there.value, topDevice) || !itself(v.value, sub, there.value))
            {
                openRefusal_ = sub ~ "/ cannot be opened or found in the one tree (ST32)";
                return false;
            }
        }
        auto owners = v.value.exempt!(Exempt.open).walkAll("owners");
        if (owners.hasError)
        {
            openRefusal_ = "owners/ cannot be opened or made: " ~ owners.error.text;
            return false;
        }
        if (!itself(v.value, "owners", owners.value))
        {
            openRefusal_ = "owners/ is not itself (a link?) (ST32)";
            return false;
        }
        // ST32: the layout and `owners/` lie in the top directory's one tree
        // (on its device, the root of no mount) before the owner registers
        // there: no registration lands in a directory the open then refuses
        // (codex review 24, on review 23).
        if (!inTheTree(owners.value, topDevice))
        {
            openRefusal_ = "its layout does not lie in one tree (ST32)";
            return false;
        }
        s.ownersDir = move(owners.value);
        s.ownersOpen = true;
        // ST3: registered before anything of the owner's is made.
        if (!Owner!(GatedDir!D).register(s.ownersDir, (ref ubyte[16] b) => systemRandom(b), s.owner, error,
                text("label ", label, "\n")))
        {
            openRefusal_ = "its owner cannot register: " ~ error.text;
            return false;
        }
        // A throw from here ends the owner it registered, as a refusal does
        // (`abandonOpen`): no half-made store keeps its owner file (codex
        // review 26).
        scope (failure)
            cast(void) s.owner.close(s.ownersDir);
        enum mode = OpenMode(Access.write, Disposition.createOrTruncate);
        // ST12: the owner's journals are begun as it first holds a key.
        s.holder = s.owner.name;
        s.holds = Holds!(GatedDir!D)(s.holder);
        s.gate31.owner_ = s.holder; // its journals stay its own after a stop
        // ST31: every writable opener, not only the creator, flushes each
        // fixed directory, `v<N>/` and the top directory once before it
        // relies on them: an opener that raced the creator cannot know the
        // creator's flush finished. Only then are they durable.
        // ST32: each lies in the top directory's one tree (checked above for
        // the layout and `owners/`): on its device, the root of no mount.
        foreach (sub; protocolDirs)
        {
            auto made = v.value.exempt!(Exempt.open).walkAll(sub);
            if (made.hasError || !inTheTree(made.value, topDevice) || !itself(v.value, sub, made.value)
                || made.value.sync().hasError)
            {
                openRefusal_ = sub ~ "/ cannot be made, flushed or found in the one tree (ST31, ST32)";
                return s.abandonOpen();
            }
        }
        // `owners/` too, a fixed directory opened apart (codex review 18,
        // finding 11).
        if (v.value.sync().hasError || dir.sync().hasError || s.ownersDir.sync().hasError)
        {
            // Every refusal says why (codex review 26).
            openRefusal_ = "its layout, its top directory or owners/ could not be flushed (ST31)";
            return s.abandonOpen();
        }
        // ST32: the writing primitives this store relies on, probed.
        if (!probeWritingPrimitives(v.value, s.ownersDir, s.holder, s.owner.fileIdentity()))
        {
            openRefusal_ = "its writing primitives failed the probe (ST32)";
            return s.abandonOpen();
        }
        // BGS10: the layout's last use. A truncating create and a one-byte
        // write, as a lease's recency is: no fsync, and the size changes, so
        // the modification time moves on every file system.
        {
            auto stamp = v.value.exempt!(Exempt.open).openFile!mode(layoutStamp);
            if (!stamp.hasError)
            {
                static immutable ubyte[1] mark = ['\n'];
                cast(void) stamp.value.write(mark[]);
            }
        }
        s.v = move(v.value);
        {
            auto id = s.v.stat(StatMask.identity);
            // ST24: refusals are filed under the store's identity; without one
            // the open fails (codex review 17, finding 9).
            if (id.hasError || !id.value.hasIdentity) // codex review 18, finding 18
            {
                openRefusal_ = "its layout directory has no identity to file refusals under (ST24)";
                cast(void) s.close();
                return false;
            }
            s.refusalScope = text(id.value.device, ":", id.value.inode);
        }
        s.loadSecret();
        s.gate31.opened(); // ST31: the opener's exemption ends
        opened = true;
        return true;
    }

    ~this()
    {
        // ST36: destroying a value inherited by a forked child operates on
        // no descriptor; they close when the child exits or runs another
        // program. (Owner and LayoutLock abandon theirs on their own.)
        if (guard.inForkedChild)
        {
            static if (__traits(hasMember, D, "abandon"))
            {
                v.abandon();
                ownersDir.abandon();
            }
            static if (!readOnly)
                holds.abandon();
        }
    }

    // An open that failed after registering: the owner ends as a close ends
    // it (ST34), and garbage collection takes what it made (ST6).
    private bool abandonOpen()
    {
        static if (!readOnly)
            cast(void) owner.close(ownersDir);
        cast(void) layoutLock.close();
        return false;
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

        s.resultsId = nextResultsId(); // its own results, on every thread
        openRefusal_ = null;
        auto inProgress_ = enterOperation(); // ST36: a child forked meanwhile exits

        import sparkles.base.io.errors : IoError;

        auto ro = dir.attenuate!(Rights.readOnly)();
        // ST28: a read-only opener holds the layout lock too, and without a
        // lock file there is no store.
        s.guard = ForkGuard.make();
        IoError error;
        if (!LayoutLock!D.take(ro, layout, false, s.layoutLock, error))
        {
            openRefusal_ = "its layout lock could not be taken: " ~ error.text; // ST28, ST32
            return false;
        }
        // A refusal from here releases the layout lock it took: no half-made
        // store keeps it (codex review 23).
        bool opened;
        scope (exit)
            if (!opened)
                cast(void) s.layoutLock.close();
        auto v = ro.walk("v" ~ layout.text);
        if (v.hasError)
        {
            openRefusal_ = "its layout directory cannot be opened: " ~ v.error.text;
            return false;
        }
        if (!itself(ro, "v" ~ layout.text, v.value))
        {
            openRefusal_ = "its layout directory is not itself (a link?) (ST32)";
            return false;
        }
        // ST32: a read-only opener checks the tree too.
        ulong topDevice;
        {
            string notAllowed;
            if (!onAllowlist(ro, notAllowed) || !deviceOf(ro, topDevice) || !inTheTree(v.value, topDevice))
            {
                openRefusal_ = notAllowed.length ? notAllowed : "its layout does not lie in one tree (ST32)";
                return false;
            }
            // Every protocol directory, as the writable opener checks them
            // (codex review 20).
            foreach (sub; protocolDirs ~ "owners")
            {
                // Absent is fine for a read-only opener; any other failure
                // to open it (a mount crossing refused) is not.
                auto d = v.value.walk(sub);
                // Absent only when its own name is absent too: a dangling
                // link is no absent directory (codex review 22).
                if (d.hasError ? d.error.kind != ErrorKind.notFound || !absentName(v.value, sub)
                        : !inTheTree(d.value, topDevice) || !itself(v.value, sub, d.value))
                {
                    openRefusal_ = sub ~ "/ is not in the layout's one tree (ST32)";
                    return false;
                }
            }
        }
        auto owners = v.value.walk("owners");
        // The handle kept is the one checked (codex review 22): in the tree,
        // itself, and absent only when its name is (codex review 23).
        if (owners.hasError ? owners.error.kind != ErrorKind.notFound || !absentName(v.value, "owners")
                : !inTheTree(owners.value, topDevice) || !itself(v.value, "owners", owners.value))
        {
            openRefusal_ = "owners/ is not itself (a link?) (ST32)";
            return false;
        }
        if (!owners.hasError)
        {
            s.ownersDir = gated(move(owners.value), null); // read-only: nothing to admit
            s.ownersOpen = true;
        }
        s.v = gated(move(v.value), null); // read-only: nothing to admit
        {
            auto id = s.v.stat(StatMask.identity);
            // ST24: refusals are filed under the store's identity; without one
            // the open fails (codex review 17, finding 9).
            if (id.hasError || !id.value.hasIdentity) // codex review 18, finding 18
            {
                openRefusal_ = "its layout directory has no identity to file refusals under (ST24)";
                cast(void) s.close();
                return false;
            }
            s.refusalScope = text(id.value.device, ":", id.value.inode);
        }
        string text_;
        if (readAll(s.v, "secret", text_) && text_.length == 64)
            parseHex(text_, s.secret_);
        opened = true;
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
        // ST21: a skip only when `retiring/` lists nothing, then `pruned` is
        // read, and last of all the token, equal to it.
        {
            string certified, now;
            if (retiringEmpty() && readAll(v, prunedMarker, certified) && readAll(v, pruneToken, now)
                    && certified == now)
                return;
        }
        string token;
        if (!readAll(v, pruneToken, token))
        {
            if (!unpruned() || !readAll(v, pruneToken, token))
                return;
        }
        bool complete;
        foreach (declared; names("manifests", complete))
        {
            string source;
            if (!readAll(v, "manifests/" ~ declared, source))
            {
                complete = false;
                continue;
            }
            // A list that does not parse whole in this format (cut short,
            // another format's) is left, and the scan certifies nothing: an
            // empty parse proves no manifest droppable (codex review 17,
            // finding 19).
            auto listed = parseManifestList(source);
            if (!listed.length)
            {
                complete = false;
                continue;
            }
            Manifest[] kept;
            foreach (ref m; listed)
            {
                if (!m.resultKey.length)
                    m.resultKey = resultKey(declared, m);
                // Kept unless both its result and its digest record are
                // proven absent; a failed look is no proof, and leaves the
                // scan uncertified.
                const result = presence("results/" ~ m.resultKey);
                const record = presence("records/" ~ m.resultKey);
                if (result == Presence.unknown || record == Presence.unknown)
                    complete = false;
                if (result != Presence.absent || record != Presence.absent)
                    kept ~= m;
            }
            const text_ = kept.length ? manifestListText(kept) : null;
            if (text_ == source)
                continue;
            if (kept.length ? !stagedWrite(dir.value, declared, text_)
                    : !durably(() => !dir.value.unlinkAt(declared).hasError))
            {
                complete = false;
                continue;
            }
            if (!kept.length)
                ++dropped;
        }
        // ST21: certified only when, after the scan, `retiring/` lists
        // nothing and then the token is still the one read before it; the
        // lists rewritten, and `manifests/`, flushed first.
        string after;
        if (complete && !durableStopped && retiringEmpty() && readAll(v, pruneToken, after) && after == token
                && flushDir(dir.value, "manifests/"))
            cast(void) stagedWrite(writeV(), prunedMarker, token); // its sync outside the lock, its rename in it
        }
    }

    /*
    ST35: writes the record file `name` in `dir` as a new file in `staging/`
    (`rec-<owner>-<n>`, so ST6 reclaims a dead owner's), flushed, then
    renamed over the old: no listing of `dir` ever sees a writer's file in
    progress, which a sweep would take for one of its own (codex review 17,
    finding 19).
    */
    private bool stagedWrite(E)(ref E dir, string name, scope const(char)[] content, bool flushDest = true)
    {
        static if (readOnly)
            return false;
        else
        {
            if (durableStopped)
                return false; // ST31: no record written
            auto staging = writeV().exempt!(Exempt.fixed).walkAll("staging");
            if (staging.hasError)
                return false;
            const temp = text("rec-", holder, "-", nextStaged());
            enum mode = OpenMode(Access.write, Disposition.createNew);
            bool written;
            {
                auto f = staging.value.exempt!(Exempt.private_).openFile!mode(temp);
                if (f.hasError)
                    return false;
                const(ubyte)[] rest = cast(const(ubyte)[]) content;
                written = true;
                while (rest.length)
                {
                    auto n = f.value.write(rest);
                    if (n.hasError || n.value == 0)
                    {
                        written = false;
                        break;
                    }
                    rest = rest[n.value .. $];
                }
                written = written && !f.value.sync().hasError;
            }
            if (!written || !durably(() => !staging.value.renameAt(temp, dir, name).hasError))
            {
                cast(void) staging.value.exempt!(Exempt.private_).unlinkAt(temp);
                return false;
            }
            // ST31: its directory flushed before any step relies on it
            // (codex review 18, finding 14); a cache whose loss is a miss
            // only (BGK5's digests) skips it.
            return !flushDest || flushDir(dir, "a record's directory");
        }
    }

    private enum Presence { present, absent, unknown }

    // Whether `path` beneath the layout exists: `absent` only on `ENOENT`.
    private Presence presence(string path)
    {
        auto st = statPath(v, path);
        if (!st.hasError)
            return Presence.present;
        return st.error.kind == ErrorKind.notFound ? Presence.absent : Presence.unknown;
    }

    // ST21: writes a new prune token, 32 random hexadecimal digits never
    // used before, and flushes it: whatever certificate named the old one
    // authorizes no skip from now on.
    private bool unpruned()
    {
        static if (readOnly)
            return false;
        else
        {
            if (durableStopped)
                return false; // ST31
            const fresh = newGeneration();
            return fresh.length && stagedWrite(writeV(), pruneToken, fresh); // the layout flushed in it
        }
    }

    // ST21: begins a change that can make a manifest droppable: its entry,
    // `retiring/<owner>-<n>`, created exclusively and flushed. Null, and
    // the change must not be made, when that fails.
    private string beginRetiring()
    {
        static if (readOnly)
            return null;
        else
        {
            if (durableStopped)
                return null; // ST31: no `retiring/` entry
            enum mode = OpenMode(Access.write, Disposition.createNew);
            auto dir = writeV().exempt!(Exempt.fixed).walkAll("retiring");
            if (dir.hasError)
                return null;
            const name = text(holder, "-", nextStaged());
            // Made while this owner makes durable changes (ST31); then the
            // entry, then the directory, flushed (codex review 17, finding 18).
            if (!durably(() {
                    auto f = dir.value.openFile!mode(name);
                    return !f.hasError;
                }))
                return null;
            if (!flushFile("retiring", name) || !flushDir(dir.value, "retiring/"))
            {
                // Not begun: the entry goes, so it blocks no prune.
                // (A stopped owner leaves it: it keeps every prune off until
                // garbage collection settles it, ST31.)
                cast(void) durably(() => !dir.value.unlinkAt(name).hasError);
                return null;
            }
            return name;
        }
    }

    // ST21: ends the change `name` began: a new token, flushed, and only
    // then the entry removed. A token that cannot be replaced leaves the
    // entry, so prunes neither certify nor skip until garbage collection
    // settles it.
    private bool endRetiring(string name)
    {
        static if (readOnly)
            return true;
        else
        {
            if (name is null)
                return true;
            if (!unpruned())
            {
                // Left: prunes neither certify nor skip until it is settled.
                note ~= (note.length ? "; " : "") ~ "the prune token could not be replaced";
                return false;
            }
            auto dir = writeV().walk("retiring");
            if (dir.hasError || !durably(() => !dir.value.unlinkAt(name).hasError))
            {
                note ~= (note.length ? "; " : "") ~ "cannot remove its retiring/ entry "
                    ~ name ~ " (prunes neither certify nor skip until garbage collection settles it)";
                return false;
            }
            return true;
        }
    }

    // ST21: writes `records/<key>` from `source` for a generation about to
    // move: `results/` flushed first, then the record, then `records/`.
    private bool writeDigestRecord(string key, string source)
    {
        static if (readOnly)
            return false;
        else
        {
            if (durableStopped)
                return false; // ST31
            auto results = v.openDir("results"); // never through a link (agy review 29)
            auto records = writeV().exempt!(Exempt.fixed).walkAll("records");
            return !results.hasError && flushDir(results.value, "results/") && !records.hasError
                && stagedWrite(records.value, key, source);
        }
    }

    // ST18, ST21: a replacement of a key with no result, under its mark: its
    // digest record, which the replacement supersedes, goes inside a
    // retirement the caller ends after its unmark, as a move's would (codex
    // review 19, finding 7). Nothing there: nothing to do. A failure is the
    // pre-move abort (`replaceFailed`).
    private void settleRecordOnly(string key, scope bool delegate(string holder) alive, string* retiringOut)
    {
        static if (!readOnly)
        {
            final switch (presence("records/" ~ key))
            {
            case Presence.absent:
                return;
            case Presence.unknown:
                results.replaceFailed = true;
                note ~= (note.length ? "; " : "") ~ "the digest record of " ~ key ~ " could not be read";
                return;
            case Presence.present:
                break;
            }
            // Another collection marking the key goes first: the replacement
            // waits, its record untouched (codex review 20, on finding 7).
            if (markedByOthers(key, markNameOf(key)))
            {
                replaceWaits = true;
                note = "replacing " ~ key ~ " waits: another collection marks it";
                return;
            }
            // The full scan, as any collector's (ST17, ST18): another live
            // owner's hold on the key waits too (codex review 21, on
            // finding 7).
            bool everyone(string) => true;
            if (leasedByOthers(key, alive is null ? &everyone : alive))
            {
                replaceWaits = true;
                note = "replacing " ~ key ~ " waits for a live lease another process holds on it";
                return;
            }
            const retiring = beginRetiring();
            if (retiring is null)
            {
                results.replaceFailed = true;
                return;
            }
            *retiringOut = retiring;
            if (!dropDigestRecord(key))
                results.replaceFailed = true;
        }
    }

    // ST21: before a move that leaves no digest record, the key's old one
    // goes, `records/` flushed; false, and the move skipped, when that fails.
    private bool dropDigestRecord(string key)
    {
        static if (readOnly)
            return false;
        else
        {
            if (durableStopped)
                return false; // ST31
            auto records = writeV().walk("records");
            if (records.hasError)
                return records.error.kind == ErrorKind.notFound;
            bool gone;
            if (!durably(() { auto u = records.value.unlinkAt(key); gone = !u.hasError || u.error.kind == ErrorKind.notFound; return true; }) || !gone)
                return false;
            return flushDir(records.value, "records/");
        }
    }

    // ST21: whether `retiring/` lists no entry; one that cannot be listed
    // counts as one.
    private bool retiringEmpty()
    {
        bool complete;
        const all = names("retiring", complete);
        return complete && !all.length;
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
        mixin(forkCheck);
        static if (readOnly)
            return false;
        else
        {
            auto dir = writeV().walk("probes");
            if (dir.hasError)
                return false;
            const there = !dir.value.statAt(digest).hasError;
            if (!there)
                grew(); // ST10: before the rename, and again after it
            if (!stagedWrite(dir.value, digest, p.text))
                return false;
            if (!there)
                grew();
            auto g = probeLock.guard();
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
        mixin(forkCheck);
        {
            auto g = probeLock.guard();
            if (auto cached = digest in probeBlocks)
                return *cached;
        }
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
        auto g = probeLock.guard();
        probeBlocks[digest] = p;
        return p;
    }

    /// Forgets the probe blocks read so far: the next lookup through each
    /// reads it again, and says what it rests on (`evidence`).
    void forgetProbes() @safe nothrow @nogc
    {
        auto g = probeLock.guard();
        probeBlocks = null;
    }

    private const(Probes)*[string] probeBlocks; // under `probeLock`
    private Mutex probeLock;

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
            if (durably(() => !dir.value.unlinkAt(name).hasError))
                ++n;
        }
        return n;
        }
    }

    /// The manifests recorded for `declaredKey`, most recently used first.
    Manifest[] manifests(string declaredKey)
    {
        mixin(forkCheck);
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
        mixin(forkCheck);
        static if (readOnly)
            return false;
        else
        {
            if (!isValidKey(declaredKey) || !isValidKey(key))
                return false;
            // ST35: no line of a list may hold a line feed (codex review 17,
            // finding 20): a manifest naming such a path is not kept.
            foreach (ref e; m.files)
                if (e.path.canFind('\n'))
                    return false;
            foreach (a; m.absent)
                if (a.canFind('\n'))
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
            // An order changed is no growth (BGS5); growth is signalled
            // before the rename, and again after it (ST10).
            const grows = list.length > current.length;
            if (grows)
                grew();
            if (dir.hasError || !stagedWrite(dir.value, declaredKey, written))
                return false;
            if (grows)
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
        mixin(forkCheck);
        LookupOutcome outcome;
        return findAs(resultKey, required, 1, outcome);
    }

    /// ditto, saying what the lookup found (ST16): `hit` exactly when it
    /// returns a record.
    ResultRecord* find(string resultKey, scope const string[] required, out LookupOutcome outcome)
    {
        mixin(forkCheck);
        return findAs(resultKey, required, 1, outcome);
    }

    // `find` for an operation that relies on `mine` of this owner's holds of
    // the key (1 for a lookup; 2 for a publication's adoption lookup, which
    // runs under the publication's own hold, BGS3): a corruption it finds
    // moves nothing while more than those rely on it (ST17).
    private ResultRecord* findAs(string resultKey, scope const string[] required, size_t mine,
        ref LookupOutcome outcome, bool handsOff = true)
    {
        auto acquiring_ = gate.enter(); // ST14
        static if (readOnly)
            return lookUp(resultKey, required, outcome);
        else
        {
            if (!isValidKey(resultKey))
                return null;
            // ST11: the lookup relies on the hold while it runs, and for good
            // once it hits; one that misses withdraws the hold when nothing
            // else relies on it.
            {
                auto g = leasedLock.guard();
                ++relying.require(resultKey, 0);
            }
            auto r = lookUp(resultKey, required, outcome, mine);
            // A publication's adoption counts its hand-off itself, once it
            // hands the result out (agy review 29).
            if (r !is null && handsOff)
                handedOut(resultKey);
            if (r is null)
            {
                auto g = leasedLock.guard();
                if (--relying[resultKey] == 0)
                {
                    relying.remove(resultKey);
                    if (resultKey in leasedNow)
                        withdrawHoldLocked(resultKey);
                }
            }
            return r;
        }
    }

    // ST11: ends the calling acquisition's reliance on `key`'s hold, and
    // withdraws the hold when nothing else relies on it.
    private void dropReliance(string key)
    {
        static if (!readOnly)
        {
            auto g = leasedLock.guard();
            if (auto n = key in relying)
                if (--*n == 0)
                {
                    relying.remove(key);
                    if (key in leasedNow)
                        withdrawHoldLocked(key);
                }
        }
    }

    // ST11: withdraws this owner's hold of `key`, under `leasedLock`; one
    // that cannot be withdrawn stays until release.
    private void withdrawHoldLocked(string key)
    {
        static if (!readOnly)
            if (holds.withdraw(writeV(), key))
            {
                import std.algorithm.mutation : remove;
                import std.algorithm.searching : countUntil;

                leasedNow.remove(key);
                const i = leased.countUntil(key);
                if (i >= 0)
                    leased = leased.remove(i);
            }
    }

    // `find`, the hold kept whatever it finds.
    private ResultRecord* lookUp(string resultKey, scope const string[] required, ref LookupOutcome outcome, size_t mine = 1,
        bool retry = true)
    {
        outcome = LookupOutcome.busy;
        results.lookedUp = null;
        if (!isValidKey(resultKey))
            return null;
        // BGS4: the lease first, then the mark, so a removal either sees the
        // lease or this sees its mark. A read-only store checks the mark
        // before and after its read instead.
        static if (readOnly)
            const leased = true;
        else
            const leased = holdKey(resultKey);
        if (!leased || markedByOthers(resultKey))
        {
            unsettled = true;
            return null;
        }
        // The entry examined, the one a corruption found in it moves (BGS6).
        ulong[2] seen;
        Stat entry;
        const entryPath = "results/" ~ resultKey;
        string pinHere; // this lookup's own pin, whatever its callbacks look up
        {
            auto s = keyStat(resultKey, identityMask);
            if (s.hasError || !s.value.hasIdentity)
            {
                // ST16: nothing at the key is `absent`; anything else that
                // fails is `unreadable`.
                outcome = s.hasError && s.error.kind == ErrorKind.notFound ? LookupOutcome.absent
                    : LookupOutcome.unreadable;
                // Evidence of absence only for an absence: an unreadable key
                // is no observation a record may rest on, so it unsettles the
                // lookup instead (codex review 24, major 6). It also closes the
                // digest fallback, as a corrupt one does (codex review 23).
                if (outcome == LookupOutcome.absent)
                {
                    if (evidence !is null)
                        evidence(entryPath, null);
                }
                else
                {
                    brokenSeen = true;
                    unsettled = true;
                }
                return null;
            }
            entry = s.value;
            seen = [entry.device, entry.inode];
            // Until a record names its generation: the entry's own identity,
            // which a repair compares under its mark (codex review 19,
            // finding 5).
            results.lookedUp = pinHere = pinnedName(seen, entry.ctimeNs);
        }
        // A borrowed read is still good when nothing marks the key and the
        // key still names the directory it read (BGS4). Otherwise what it
        // observed (ST16; codex review 17, finding 11): a mark, `busy`; the
        // key naming another entry or none, `absent`; a failed read,
        // `unreadable`.
        LookupOutcome staleness()
        {
            if (markedByOthers(resultKey))
                return LookupOutcome.busy;
            auto s = keyStat(resultKey, StatMask.identity);
            if (s.hasError)
                return s.error.kind == ErrorKind.notFound ? LookupOutcome.absent : LookupOutcome.unreadable;
            // An identity not reported is no observed move (codex review 19,
            // finding 17).
            if (!s.value.hasIdentity)
                return LookupOutcome.unreadable;
            return s.value.device == seen[0] && s.value.inode == seen[1] ? LookupOutcome.hit : LookupOutcome.absent;
        }
        // The lookup ends with what `staleness` observed.
        ResultRecord* stale(LookupOutcome why)
        {
            unsettled = true;
            if (why == LookupOutcome.unreadable)
                brokenSeen = true;
            outcome = why;
            return null;
        }
        // A miss in place of an answer the entry may have changed under.
        // For a borrow, after the final check, which a mark, first in ST16's
        // order, or a failed read decides instead (codex review 22).
        ResultRecord* moved()
        {
            static if (readOnly)
            {
                const s = staleness();
                if (s == LookupOutcome.busy || s == LookupOutcome.unreadable)
                    return stale(s);
            }
            unsettled = true;
            outcome = LookupOutcome.absent;
            return null;
        }
        // Corruption, reported only for an entry still at the key: what a
        // borrowed read saw of an entry that moved meanwhile says nothing.
        // The generation's id once its record parsed; null before (ST23).
        string gen;
        ResultRecord* corrupt(string why)
        {
            static if (readOnly)
            {
                const s = staleness();
                if (s != LookupOutcome.hit)
                    return stale(s);
            }
            outcome = LookupOutcome.corrupt;
            // This lookup's own generation, or its pin, again: a lookup run from
            // one of its callbacks overwrites them (codex review 23).
            results.lookedUp = gen !is null ? gen : pinHere;
            return discard(resultKey, why, gen);
        }
        // What is gone or of another kind is corrupt; what cannot be read
        // for another reason is a miss.
        ResultRecord* unreadable()
        {
            // A borrow reports a move or a mark first, as ST16 orders them:
            // a read that failed because the generation moved under it is
            // `absent` (codex review 20, on finding 17).
            static if (readOnly)
            {
                const s = staleness();
                if (s != LookupOutcome.hit && s != LookupOutcome.unreadable)
                    return stale(s);
            }
            unsettled = true;
            brokenSeen = true;
            outcome = LookupOutcome.unreadable;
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
        {
            // Judged only of the entry stat-ed: the key must still name it
            // (codex review 17, finding 11).
            auto again = keyStat(resultKey, identityMask);
            if (again.hasError)
                return again.error.kind == ErrorKind.notFound ? moved() : unreadable();
            // A directory now: the key took a generation meanwhile; the
            // lookup starts again, once (codex review 18, finding 17).
            if (again.value.kind == EntryKind.directory && retry)
                return lookUp(resultKey, required, outcome, mine, false);
            if (!again.value.hasIdentity)
                return unreadable(); // no observed move (codex review 19, finding 17)
            if (again.value.device != seen[0] || again.value.inode != seen[1] || again.value.kind == EntryKind.directory)
                return moved();
            return corrupt("it is no directory");
        }
        // Everything below is read through one handle to the directory examined,
        // so no read reaches an entry published in its place meanwhile.
        if (beforeEntryOpen !is null)
            beforeEntryOpen(resultKey);
        auto here = v.walk(entryPath);
        if (here.hasError)
            return here.error.kind == ErrorKind.notFound ? moved()
                : here.error.kind == ErrorKind.notADirectory ? corrupt("it is no directory") : unreadable();
        {
            auto id = here.value.stat(StatMask.identity);
            // A failed read, or an identity not reported, is no move (ST16;
            // codex review 20, on finding 17).
            if (id.hasError || !id.value.hasIdentity)
                return unreadable();
            if (id.value.device != seen[0] || id.value.inode != seen[1])
                return moved();
        }
        {
            auto st = statPath(here.value, "record");
            if (st.hasError && st.error.kind == ErrorKind.notFound)
                return corrupt("its record is missing");
            // Any other failure is `unreadable`, never read past (ST16;
            // codex review 21, on finding 17).
            if (st.hasError)
                return unreadable();
            if (st.value.kind != EntryKind.regular)
                return corrupt("its record is no regular file");
        }
        ubyte[] recordBytes;
        Stat held;
        bool standIn;
        if (!readBytes(here.value, "record", recordBytes, held, identityMask, recordBytesAtMost, true, &standIn))
            return unreadable();
        // BGA7: no record of this format is longer, so a longer file is
        // damaged, read no further (codex review 30, finding 6), but for a
        // whole one of another format, which reads as one (agy review 31,
        // finding 5), its stand-in however long (agy review 32, finding 11).
        if (recordBytes.length > recordBytesAtMost && !standIn)
            return corrupt("its record is longer than a record holds");
        {
            import sparkles.base.hash.blake3 : blake3;

            // The bytes read, which a second borrow of the record must
            // match (ST15; codex review 21, on finding 16).
            results.lookedUpDigest = blake3(recordBytes);
        }
        // This lookup's own, again at its hit: a lookup run from inside one of
        // its callbacks (an evidence hook) overwrites the results meanwhile
        // (codex review 22).
        const ubyte[32] digestHere = results.lookedUpDigest;
        auto r = new ResultRecord;
        const source = (() @trusted => cast(string) recordBytes)();
        if (!parseRecord(source, *r) || r.resultKey != resultKey)
        {
            if (otherFormat(source))
            {
                static if (readOnly)
                {
                    const s = staleness();
                    if (s != LookupOutcome.hit)
                        return stale(s);
                }
                unsettled = true;
                outcome = LookupOutcome.other;
                return null;
            }
            return corrupt("its record does not parse as this key's");
        }
        gen = r.generation;
        results.lookedUp = gen;
        // ST23, ST24: a generation this process refused, or one a
        // condemnation names, is never served; a refused one is condemned
        // again, as a later detection would.
        if (isRefused(refusalScope, resultKey, gen))
            return corrupt("this process refused it");
        // ST23: the condemnations are listed once the outputs are validated,
        // so one made meanwhile is seen (codex review 17, finding 11).
        ResultRecord* condemnation()
        {
            if (beforeCondemnationListing !is null)
                beforeCondemnationListing(resultKey);
            final switch (condemnedState(resultKey, gen))
            {
            case Condemned.no:
                return r;
            case Condemned.unknown:
                // ST16 item 1: leases that cannot be read are `busy` (codex
                // review 18, finding 17).
                unsettled = true;
                outcome = LookupOutcome.busy;
                return null;
            case Condemned.yes:
                // A borrow reports what its final check observes first: a
                // mark made after its earlier check, or a move (codex review
                // 19, finding 17).
                static if (readOnly)
                {
                    const s = staleness();
                    if (s != LookupOutcome.hit)
                        return stale(s);
                }
                unsettled = true;
                brokenSeen = true;
                outcome = LookupOutcome.corrupt;
                note = "corrupt result " ~ resultKey ~ ": a condemnation names it";
                // This lookup's own generation, as `corrupt` sets it: a
                // lookup run from one of its callbacks overwrites it (codex
                // review 24, on review 23's nested lookup).
                results.lookedUp = gen !is null ? gen : pinHere;
                return null;
            }
        }
        // A success records every output its action must leave.
        if (r.status == 0)
            foreach (want; required)
                if (!r.outputs.canFind!(o => o.path == want))
                    return corrupt("its record lacks output " ~ want);
        if (evidence !is null)
            evidence(entryPath ~ "/record", &held, recordBytes);
        // BGA7: the diagnostics the record names, read whole and checked
        // against its size and digest, so a hit, a failure's above all, is
        // served only with them: missing, cut short or of another digest is
        // corrupt; one that cannot be read, `unreadable`. A generation's
        // record holds no copy of them; only a digest record does (BGS5).
        if (r.diagnosticsCopied)
            return corrupt("its record holds a digest record's copy of its diagnostics");
        // An empty file is read through its end too: a read that fails is
        // never an empty stream (codex review 27, finding 6).
        if (r.hasDiagnostics)
        {
            ubyte[] bytes;
            Stat read;
            final switch (readDiagnostics(here.value, *r, bytes, read, identityMask))
            {
                case DiagnosticsRead.whole:
                    break;
                case DiagnosticsRead.missing:
                    return corrupt("its diagnostics are missing");
                case DiagnosticsRead.wrongKind:
                    return corrupt("its diagnostics are no regular file");
                case DiagnosticsRead.mismatch:
                    return corrupt("its diagnostics do not match their digest");
                case DiagnosticsRead.unreadable:
                    return unreadable();
            }
            r.diagnostics = bytes;
            if (evidence !is null)
                evidence(entryPath ~ "/diagnostics", &read, bytes);
        }
        // BGF4: the store refuses links, so every component an output's path
        // crosses is checked before anything is read through it.
        if (const link = linkIn(entryPath ~ "/out"))
            return link == linkUnknown ? unreadable() : corrupt(link);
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
                    return link == linkUnknown ? unreadable() : corrupt(link);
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
        // A borrow's final check first: what it observes there (a mark, a
        // move) comes before what the entry said (codex review 18,
        // finding 17).
        static if (readOnly)
        {
            const s = staleness();
            if (s != LookupOutcome.hit)
                return stale(s);
        }
        if (condemnation() is null)
            return null;
        static if (readOnly)
        {
            // And last for a hit: the name still the directory read (ST15).
            const last = staleness();
            if (last != LookupOutcome.hit)
                return stale(last);
        }
        outcome = LookupOutcome.hit;
        results.lookedUp = r.generation;
        results.lookedUpDigest = digestHere;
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
        bool unknown;
        const link = linkIn(path, unknown);
        return link !is null ? link : unknown ? linkUnknown : null;
    }

    // What `linkIn` returns when a component could not be stat-ed: no proof
    // that it is no link (codex review 18, finding 17).
    private enum string linkUnknown = "a component could not be checked for a link";

    // ditto; `unknown` when a stat failed other than as `ENOENT`.
    private string linkIn(string path, out bool unknown)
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
            {
                unknown = st.error.kind != ErrorKind.notFound && st.error.kind != ErrorKind.notADirectory;
                return null;
            }
            if (st.value.kind == EntryKind.symlink)
                return prefix ~ " is a link, which the store refuses (symlinkRefused)";
        }
        return null;
    }

    // Creates `staging/<stage>` and opens it; sets `note` and returns false on error.
    private bool prepareStage(string stage, out GatedDir!D staging, out GatedDir!D entry)
    {
        static if (readOnly)
            return false;
        else
        {
            import core.lifetime : move;

            auto s = writeV().walk("staging");
            if (s.hasError)
                return failed("no staging directory") !is null;
            if (s.value.exempt!(Exempt.private_).mkdirAt(stage).hasError)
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
    private void trashExistingForReplace(string key, scope bool delegate(string holder) alive, bool noteWait,
        ulong word = noWord, string repairs = null, string* retiringOut = null)
    {
        static if (!readOnly)
        {
            // A repair (`repairs`: the generation found corrupt, or
            // `unidentifiedGeneration`) moves only that generation: under the
            // mark, a key that now holds another, another process's repair,
            // is left to be adopted (codex review 17, finding 12).
            bool superseded, inconclusive, absentUnderMark;
            bool decide()
            {
                // ST19: inspected under the mark; a replacement moves whatever
                // is there but an inconclusive reading, which it leaves and
                // reports (codex review 17, finding 13).
                string source, pinned;
                ResultRecord now;
                // A pin only where it decides: a repair matched by its entry's
                // identity. Others need no change time (codex and agy review
                // 25: asking for one always refused every replacement on a
                // backend without change times).
                const byIdentityRepair = repairs.startsWith("-") && repairs != unidentifiedGeneration;
                const found = inspect(key, now, source, byIdentityRepair ? &pinned : null);
                final switch (found)
                {
                case Inspection.inconclusive:
                    inconclusive = true;
                    return false;
                case Inspection.absent:
                    superseded = absentUnderMark = true; // nothing to move: the install takes the key
                    return false;
                case Inspection.valid:
                case Inspection.condemned:
                case Inspection.invalid:
                case Inspection.wrongKind:
                case Inspection.other:
                    break;
                }
                // A repair moves only on positive evidence that the generation
                // there is the one found corrupt: its id, or none readable
                // when none was; never one in another format (codex review
                // 18, finding 5). Anything else was put there since: left to
                // be adopted or judged by a later lookup.
                // A repair of a generation whose id was not read moves
                // nothing: no id is a class of objects, and the one at the key
                // now may not be the one seen (codex review 19, finding 5);
                // ST24's unidentified condemnation and collection take it.
                // One whose id was not read is matched by the entry's own
                // identity (`-<device>:<inode>`, as the lookup pinned it):
                // the same directory, still holding no readable id.
                if (repairs.length)
                {
                    const unidentified = repairs == unidentifiedGeneration;
                    const byIdentity = repairs.startsWith("-") && !unidentified;
                    const matches = found == Inspection.other || unidentified ? false
                        : byIdentity ? !now.generation.length && pinned == repairs
                        : now.generation == repairs;
                    if (!matches)
                    {
                        superseded = true;
                        return false;
                    }
                }
                return true; // ST21: the digest record goes inside the retirement
            }
            const trashed = trashUnleased(key, alive, () {}, true, word, held: true,
                decide: &decide, retires: () => true, mine: 1, retiringOut: retiringOut);
            // Found absent under its mark: the key is as a record-only one,
            // its digest record settled as such (codex review 23).
            if (absentUnderMark)
                settleRecordOnly(key, alive, retiringOut);
            if (superseded)
                return;
            if (inconclusive)
            {
                replaceWaits = true;
                note = "replacing " ~ key ~ " waits: what is published there cannot be read";
                return;
            }
            final switch (trashed)
            {
            case Trashed.leased:
                replaceWaits = true;
                if (noteWait)
                    note = "replacing " ~ key ~ " waits for a live lease another process holds on it";
                break;
            case Trashed.moved:
                trashedOld = true;
                // ST18, ST24: under its mark, the key found absent, every
                // condemnation of it is stale; each goes once `results/` and
                // `trash/` are flushed, before the install, by the one
                // cleanup every collector runs (codex review 20). What it
                // leaves keeps the store due.
                // The move made durable first, whatever is stale: a failed
                // flush stops the owner, and nothing is installed (ST31).
                if (!flushForTrashDeletion())
                    break;
                if (!dropStaleCondemnations(key))
                    grew();
                break;
            case Trashed.failed:
                note = "cannot move the published result " ~ key ~ " to trash/";
                results.replaceFailed = true; // ST18: its pre-move abort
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

    With `accepts`, a winner (BGS3) is adopted only when it accepts the
    winner's record, read whole, its diagnostics included: the caller's
    own eligibility, as it judges a lookup's hit. One it refuses is not
    adopted: the outputs go back to `name`, as when the winner is no hit,
    and `note` says so (codex review 28, finding 5). One that throws an
    `Exception` refuses; an `Error` unwinds, leaving the staged outputs.
    */
    const(ResultRecord)* publish(P)(ref P parent, string name, const ref ResultRecord record,
        string linkTarget, bool replacing = false, scope bool delegate(string holder) alive = null,
        ulong word = noWord, string repairs = null,
        scope bool delegate(const ref ResultRecord winner) accepts = null)
    {
        // Every result of this call, cleared before any exit, a refused
        // admission's too (codex reviews 20 and 21, on finding 11); not by
        // a call refused from inside a primitive, whose clearing would be
        // the outer operation's results.
        if (!insidePrimitive(gate31))
            clearPublicationResults();
        mixin(forkCheck);
        // ST18: a replacement marks the key and excludes this owner's
        // acquisitions before it announces anything, and keeps both until its
        // mark goes, after its hand-off. Its exclusion begins outside the
        // gate, so it never waits on a release that waits for it (review 17,
        // finding 3).
        // ST21: a replacement's retirement ends last, after its unmark (codex
        // review 17, finding 18).
        string retiringHere;
        scope (exit)
            if (retiringHere !is null)
                endRetiring(retiringHere);
        static if (!readOnly)
        {
            bool replacementMarked, excluding;
            scope (exit)
            {
                if (replacementMarked)
                    unmark(record.resultKey);
                if (excluding)
                    gate.endRelease();
            }
            if (replacing && isValidKey(record.resultKey))
            {
                if (!mark(record.resultKey))
                    return failed("cannot mark the key it replaces");
                replacementMarked = true;
                if (!gate.beginRelease())
                    return failed("cannot exclude this owner's lookups to replace");
                excluding = true;
            }
        }
        auto acquiring_ = gate.enter(); // ST14
        import std.array : replace;

        static if (readOnly)
            return failed("store is read-only");
        else
        {
        note = null;
        replaceWaits = false;
        installed = installedDurably = handedOff = outputsLost = outputsUnflushed = false;
        trashedOld = false;
        const key = record.resultKey;
        if (!isValidKey(key))
            return failed("the result key is not one the store accepts");
        // ST31: the caller's directory is the caller's; the layout or one of
        // its fixed directories (`results/`, say) is refused before anything
        // moves (codex review 22).
        if (oneOfTheLayouts(parent))
            return failed("the caller's directory is one of the store's own");
        // ST35: a record line ends at a line feed, so a name holding one
        // could not be read back (codex review 17, finding 20).
        foreach (ref o; record.outputs)
            if (o.path.canFind('\n'))
                return failed("output " ~ o.path ~ " has a line feed in its name, which no record can hold");
        const stage = text(key[0 .. key.length < 16 ? $ : 16], "-", holder, "-", nextStaged());
        GatedDir!D staging, entry;
        if (!prepareStage(stage, staging, entry))
            return null;
        // BGS5: marked before the store grows, so a crash after the rename
        // still leaves the next run its eviction.
        grew();
        // ST7: the generation's id, drawn now, so no two publications share one.
        const generation = newGeneration();
        // ST35: the record must read back as the record meant: a field that
        // the grammar cannot hold (a line feed in a task, a toolchain, a
        // library name) is refused, not misread later (codex review 18,
        // finding 19).
        // Compared as values, not as text: a library name holding a tab
        // serializes to the same bytes as two names (codex review 19,
        // finding 19).
        // BGA7: the diagnostics the caller hands over are the ones its record
        // names, and go beside `record`, never into `out/`; a digest
        // record's copy is no generation's. Judged before the record reads
        // back, which refuses a record naming more than a result keeps under
        // a message of its own (agy review 30, finding 7).
        {
            import sparkles.base.hash.blake3 : blake3;

            if (record.diagnosticsCopied)
                return failed("a digest record is not published");
            if (record.diagnosticsSize > maxDiagnosticsBytes)
                return failed("the diagnostics are more than a result keeps");
            if (record.hasDiagnostics ? record.diagnostics.length != record.diagnosticsSize
                    || blake3(record.diagnostics) != record.diagnosticsDigest
                : record.diagnostics.length != 0)
                return failed("the diagnostics are not the ones its record names");
        }
        {
            ResultRecord back, meant = cast(ResultRecord) record;
            meant.generation = generation;
            meant.diagnostics = null; // the generation's file holds them (BGA7)
            const text_ = record.textAs(generation);
            // BGA7: no longer than a record file holds, with the copy of its
            // diagnostics a digest record of it would add (codex review 30,
            // finding 6).
            if (!fitsARecordFile(text_, record))
                return failed("the record is longer than a record holds");
            if (!parseRecord(text_, back) || back != meant)
                return failed("the record would not read back as written");
        }
        if (!generation.length || entry.exempt!(Exempt.private_).writeFileAtomic("record", record.textAs(generation)).hasError)
            return failed("cannot write the record");
        if (record.hasDiagnostics
            && entry.exempt!(Exempt.private_).writeFileAtomic("diagnostics", record.diagnostics).hasError)
            return failed("cannot write the diagnostics");
        if (moveIn(parent, name, entry, "out").hasError)
            return failed("cannot move the outputs into staging");
        if (beforePublication !is null)
            beforePublication(key);

        // BGS2: the outputs back where the action left them, for this run; a
        // failure is the caller's to know (codex review 17, finding 14).
        void putBack()
        {
            // ST9: their directories writable again first; files stay
            // read-only. One left read-only is reported (codex review 18,
            // finding 10).
            if (!unseal(entry, "out"))
            {
                outputsLost = true;
                note ~= (note.length ? "; " : "") ~ "the outputs of " ~ name ~ " went back with a directory read-only";
            }
            if (entry.exempt!(Exempt.caller).renameAt("out", parent, name).hasError)
            {
                outputsLost = true;
                note ~= (note.length ? "; " : "") ~ "the outputs of " ~ name ~ " could not be put back";
            }
        }
        // ST31: a store that stopped making durable changes publishes nothing.
        if (durableStopped)
        {
            putBack();
            return failed("this store makes no durable change any more (ST31)");
        }
        // ST8, ST31: sealed and flushed before the rename that publishes it:
        // every output hashed and flushed through one description and checked
        // against the record, read-only, every directory flushed; then the
        // entry itself.
        {
            Expected[] expected;
            foreach (ref o; record.outputs)
                expected ~= Expected(o.path, o.size, o.executable, o.digest);
            string why;
            auto outDir = entry.openDir("out"); // the staged tree, never a link put in its place (codex review 27)
            auto sealed = outDir.hasError ? Sealed.refused : seal(outDir.value, expected, why);
            // BGS2 (codex review 19, finding 2): only a failed flush of an
            // output file fails the action: its bytes may never reach the
            // disk. The record is the store's own file, and a directory's
            // failed flush leaves the files' bytes flushed and the outputs,
            // given back, usable in the run: either is a publication's
            // failure only, reported.
            if (sealed == Sealed.fileFlush)
                outputsUnflushed = true;
            if (sealed == Sealed.done)
                sealed = sealRecord(entry, why);
            // BGA7: the diagnostics as the record names them, sealed as an
            // output is: hashed, read-only and flushed through one open.
            if (sealed == Sealed.done && record.hasDiagnostics)
                sealed = sealDiagnostics(entry, record.diagnosticsSize, record.diagnosticsDigest, why);
            final switch (sealed)
            {
            case Sealed.done:
                break;
            case Sealed.dirFlush:
                stopDurable(why);
                goto case Sealed.refused;
            case Sealed.fileFlush: // abandoned: never published (ST31)
                goto case Sealed.refused;
            case Sealed.refused:
                putBack();
                return failed(why.length ? why : "cannot open the staged outputs");
            }
            if (!flushDir(entry, "the staging entry"))
            {
                putBack();
                return failed("cannot flush the staging entry");
            }
        }
        // BGS4: a published result this run reads unleased could move under it.
        if (!leaseQuietly(key))
        {
            putBack();
            return failed("cannot lease the result");
        }
        if (replacing && beforeReplacing !is null)
            beforeReplacing(key);
        results.replaceFailed = false;
        if (replacing && occupied(key))
            trashExistingForReplace(key, alive, true, word, repairs, &retiringHere);
        else if (replacing)
            settleRecordOnly(key, alive, &retiringHere);
        // ST18: a replacement that could not move what it replaces stops at
        // its pre-move abort: its hold withdrawn, its outputs given back, no
        // adoption (codex review 18, finding 7).
        if (results.replaceFailed)
        {
            dropReliance(key);
            putBack();
            return null;
        }
        // ST31: an owner that stopped meanwhile (a flush of the replacement
        // failed) installs nothing: its post-move abort, the outputs given
        // back, the retirement and any condemnation left as they are (codex
        // review 18, finding 3).
        if (durableStopped)
        {
            dropReliance(key);
            putBack();
            return failed("this store makes no durable change any more (ST31)");
        }
        auto results = v.openDir("results"); // never through a link (agy review 29)
        if (beforeInstall !is null)
            beforeInstall(key);
        const(ResultRecord)* published = &record;
        bool adoptedHere; // another publication's entry, this one's in staging
        AcquisitionGate.Entered adopting_; // a replacement's adoption (ST14)
        // A replacement that waits publishes nothing, and nothing is published
        // while another process moves the key's result (BGS5): this lease came
        // first, or that process's leases scan would have seen it. Once this
        // moved the old result the key is its own: a later mark meets this
        // lease and moves nothing.
        // Before a move, another collection's mark stops the install; after
        // one, a later mark meets this hold and moves nothing, but a listing
        // that cannot be read still stops it (codex review 18, finding 7).
        const blocked = replaceWaits || (trashedOld ? marksUnreadable(key)
                : markedByOthers(key, replacementMarked ? markNameOf(key) : null)) || results.hasError;
        if (blocked || !install(staging, stage, results.value, key))
        {
            // ST18: a replacement that skipped, as another owner holds or
            // marks the key, publishes nothing: no adoption, no hand-off; its
            // hold goes and its caller gets the new outputs back (codex
            // review 17, finding 4). So does one that moved the old
            // generation and then could not install for any reason but
            // another publication's install at the key, which alone it may
            // adopt (codex review 19, finding 7).
            // Superseded only on evidence of another install at the key: a
            // failed look is no winner (codex review 20, on finding 7).
            if (replacing && (replaceWaits || (trashedOld && (blocked || presence("results/" ~ key) != Presence.present))))
            {
                if (!replaceWaits)
                    note ~= (note.length ? "; " : "") ~ "the replacement moved " ~ key
                        ~ " but could not install its own; nothing adopted";
                dropReliance(key);
                putBack();
                return null;
            }
            // BGS3: the first rename won; adopt its entry, if it is whole. A
            // corrupt one goes to `discarded`; the note stays this one's.
            const kept = note;
            lastDiscardMoved = false;
            // No path of its own record is required of the winner: a winner
            // whose outputs differ is no corrupt entry, and is judged by the
            // caller's `accepts` and BGS3's comparison, never moved aside for
            // lacking this one's paths (codex review 29).
            const string[] required = null;
            // A replacement that stops before its install ends its mark and
            // its exclusion first (ST18), then adopts as any lookup does.
            static if (!readOnly)
                if (replacementMarked)
                {
                    unmark(key);
                    replacementMarked = false;
                    gate.endRelease();
                    excluding = false;
                    // One acquisition from here to the hand-off, so no
                    // release goes on between the adoption and its link
                    // (codex review 17, finding 4).
                    adopting_ = gate.enter();
                }
            LookupOutcome adopted;
            const(ResultRecord)* winner = findAs(key, required, 2, adopted, false);
            note = kept;
            // A corrupt entry the lookup moved aside (BGS6) leaves the key to
            // this one: published by a second rename, or, when another
            // publication took it first, adopted.
            if (winner is null && lastDiscardMoved && !replaceWaits && !markedByOthers(key, replacementMarked ? markNameOf(key) : null) && !results.hasError)
            {
                if (install(staging, stage, results.value, key))
                    winner = &record;
                else
                    winner = findAs(key, required, 2, adopted, false);
                note = kept;
            }
            // The caller's eligibility, before anything is handed off: a winner
            // it would not serve as a hit is not adopted, its own outputs go
            // back (codex review 28, finding 5).
            // A check that throws an `Exception` refuses: the refusal's cleanup
            // runs, never an unwinding past the staged outputs (codex review
            // 29). An `Error` is a defect, which unwinds as any does, its
            // staged outputs left (codex review 32, finding 14).
            bool acceptable(const ref ResultRecord w)
            {
                try
                    return accepts(w);
                catch (Exception e)
                {
                    note ~= (note.length ? "; " : "") ~ "its eligibility check threw: " ~ e.msg;
                    return false;
                }
            }
            if (winner !is null && winner !is &record && accepts !is null && !acceptable(*winner))
            {
                dropReliance(key); // the adoption lookup's, which hit
                note ~= (note.length ? "; " : "") ~ "the result published first under " ~ key
                    ~ " is not one this publisher serves; not adopted";
                winner = null;
            }
            if (winner is null)
            {
                // Put the outputs back: they serve this run (BGS2). No
                // published result waits for a lease any more, unless
                // another process marks it while it moves it. Its own hold
                // on the key goes with it (codex review 19, finding 7).
                replaceWaits = replaceWaits && (occupied(key)
                    || markedByOthers(key, replacementMarked ? markNameOf(key) : null));
                dropReliance(key);
                putBack();
                return failed("cannot publish the entry");
            }
            const differing = differences(*winner, record);
            if (differing.length)
                note ~= (note.length ? "; " : "") ~ "nondeterministic: result " ~ key ~ " differs in " ~ differing;
            published = winner;
            adoptedHere = winner !is &record;
        }
        // ST31: `results/` flushed right after the install, whatever the
        // hand-off does next; a failure stops this owner's durable changes,
        // though the generation is in place. ST10: `eviction-due` again after
        // the rename (codex review 18, finding 11).
        if (published is &record)
        {
            // Installed at the rename, whatever follows: the generation is
            // in place (codex review 19, finding 11).
            installed = true;
            installedDurably = flushDir(results.value, "results/");
            if (!installedDurably)
                note ~= (note.length ? "; " : "") ~ "installed, but not known to be durable";
            grew();
        }
        // BGS2: the run reaches the outputs through its link. An adoption
        // keeps its own outputs in staging until the link exists, and puts
        // them back without one; an install without a link leaves them only
        // in the store, which the caller must know (codex review 17,
        // finding 14).
        if (parent.exempt!(Exempt.caller).symlinkAt(name, linkTarget.replace("{}", key)).hasError)
        {
            if (adoptedHere)
            {
                // Its own reliance and the adoption lookup's (agy review 29).
                dropReliance(key);
                dropReliance(key);
                putBack();
            }
            else
            {
                outputsLost = true;
                note ~= (note.length ? "; " : "") ~ "the outputs of " ~ name ~ " are only in the store";
            }
            return failed("cannot link " ~ name ~ " to the result");
        }
        if (adoptedHere)
        {
            auto trash = v.walk("trash");
            if (trash.hasError || staging.exempt!(Exempt.private_).renameAt(stage, trash.value, stage).hasError)
                note ~= (note.length ? "; " : "") ~ "its own outputs stay in staging/"; // after the hand-off
        }
        // ST18: the publication hands its generation out to its caller.
        handedOut(key);
        handedOff = true;
        noteUse(key); // ST26: published, installed or adopted
        if (published is &record)
        {
            // The record as installed, its generation's id included.
            auto mine = new ResultRecord;
            if (parseRecord(record.textAs(generation), *mine))
            {
                // With the diagnostics it installed, checked against the
                // record, as an adopted winner's lookup returns them (agy
                // review 27, finding 9).
                mine.diagnostics = record.diagnostics;
                published = mine;
            }
        }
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
        scope bool delegate(string holder) alive = null, ulong word = noWord)
    {
        // Every result of this call, cleared before any exit, a refused
        // admission's too (codex reviews 20 and 21, on finding 11); not by
        // a call refused from inside a primitive, whose clearing would be
        // the outer operation's results.
        if (!insidePrimitive(gate31))
            clearPublicationResults();
        mixin(forkCheck);
        // ST18: a replacement marks the key and excludes this owner's
        // acquisitions before it announces anything, and keeps both until its
        // mark goes, after its hand-off. Its exclusion begins outside the
        // gate, so it never waits on a release that waits for it (review 17,
        // finding 3).
        // ST21: a replacement's retirement ends last, after its unmark (codex
        // review 17, finding 18).
        string retiringHere;
        scope (exit)
            if (retiringHere !is null)
                endRetiring(retiringHere);
        static if (!readOnly)
        {
            bool replacementMarked, excluding;
            scope (exit)
            {
                if (replacementMarked)
                    unmark(key);
                if (excluding)
                    gate.endRelease();
            }
            if (replacing && isValidKey(key))
            {
                if (!mark(key))
                    return failed("cannot mark the key it replaces") !is null;
                replacementMarked = true;
                if (!gate.beginRelease())
                    return failed("cannot exclude this owner's lookups to replace") !is null;
                excluding = true;
            }
        }
        auto acquiring_ = gate.enter(); // ST14
        import sparkles.base.hash.blake3 : blake3;

        static if (readOnly)
            return failed("store is read-only") !is null;
        else
        {
        note = null;
        replaceWaits = false;
        trashedOld = false;
        installed = installedDurably = handedOff = false;
        if (!isValidKey(key))
            return failed("the blob key is not one the store accepts") !is null;
        const stage = text("blob-", key[0 .. key.length < 16 ? $ : 16], "-", holder, "-", nextStaged());
        GatedDir!D staging, entry;
        if (!prepareStage(stage, staging, entry))
            return false;
        if (entry.exempt!(Exempt.private_).mkdirAt("out").hasError)
            return failed("cannot create staging out directory") !is null;
        auto outDir = entry.openDir("out"); // never a link put in its place (codex review 27)
        if (outDir.hasError || outDir.value.exempt!(Exempt.private_).writeFileAtomic("blob", bytes).hasError)
            return failed("cannot write blob") !is null;

        ResultRecord record;
        record.task = task;
        record.toolchain = toolchain;
        record.declaredKey = key;
        record.resultKey = key;
        record.status = 0;
        record.outputs = [OutputRecord("blob", bytes.length, false, blake3(bytes))];
        record.generation = newGeneration(); // ST7
        if (!record.generation.length)
            return failed("cannot draw a generation id") !is null;

        grew();
        {
            // BGA7: no longer than a record file holds, as a result's
            // record (codex review 31, finding 6).
            if (!fitsARecordFile(record.text, record))
                return failed("the record is longer than a record holds") !is null;
            // ST35: it reads back as meant (codex review 18, finding 19).
            ResultRecord back;
            if (!parseRecord(record.text, back) || back != record)
                return failed("the record would not read back as written") !is null;
        }
        if (entry.exempt!(Exempt.private_).writeFileAtomic("record", record.text).hasError)
            return failed("cannot write the record") !is null;
        // ST31: a store that stopped making durable changes publishes nothing.
        if (durableStopped)
            return failed("this store makes no durable change any more (ST31)") !is null;
        // ST8, ST31: the blob was flushed through the description that wrote
        // it (`writeFileAtomic`) and is recorded by the caller's bytes; it is
        // then sealed, checked against them, and its directories flushed.
        {
            string why;
            auto sealed = seal(outDir.value, [Expected("blob", bytes.length, false, blake3(bytes))], why);
            if (sealed == Sealed.done)
                sealed = sealRecord(entry, why);
            final switch (sealed)
            {
            case Sealed.done:
                break;
            case Sealed.dirFlush:
                stopDurable(why);
                goto case Sealed.refused;
            case Sealed.fileFlush:
            case Sealed.refused:
                return failed(why) !is null;
            }
            if (!flushDir(entry, "the staging entry"))
                return failed("cannot flush the staging entry") !is null;
        }
        if (!leaseQuietly(key))
            return failed("cannot lease the result") !is null;

        if (replacing && beforeReplacing !is null)
            beforeReplacing(key);
        results.replaceFailed = false;
        if (replacing && occupied(key))
            // ST18: the caller's word, as for any replacement: a blob's path
            // can be handed out by a lookup like any result's, so the store
            // never gives one for it (codex review 17, finding 2).
            trashExistingForReplace(key, alive, false, word, null, &retiringHere);
        else if (replacing)
            settleRecordOnly(key, alive, &retiringHere);
        // ST18: a move that failed is the pre-move abort (codex review 19,
        // finding 7).
        if (results.replaceFailed)
        {
            dropReliance(key);
            return false;
        }
        // ST31: stopped meanwhile: no install (codex review 18, finding 3).
        if (durableStopped)
        {
            dropReliance(key);
            return failed("this store makes no durable change any more (ST31)") !is null;
        }
        auto results = v.openDir("results"); // never through a link (agy review 29)
        if (beforeInstall !is null)
            beforeInstall(key);
        if (replaceWaits || (trashedOld ? marksUnreadable(key)
                : markedByOthers(key, replacementMarked ? markNameOf(key) : null)) || results.hasError
            || !install(staging, stage, results.value, key))
        {
            auto trash = v.walk("trash");
            if (!trash.hasError)
                cast(void) staging.exempt!(Exempt.private_).renameAt(stage, trash.value, stage);
            if (replaceWaits || replacing)
            {
                // ST18: it publishes nothing, so its hold goes (codex review
                // 17, finding 4).
                dropReliance(key);
                return false;
            }
            // BGS3: adopted, it is true only if the winner holds these bytes:
            // a caller keeps no payload the store does not (codex review
            // 17, finding 10).
            LookupOutcome adopted;
            // Its hand-off counted only once the winner passes, as an
            // action's adoption counts it (codex review 32, finding 14).
            // No path required: a result of another shape under the key
            // is refused below, never condemned for lacking `blob` (codex
            // review 33, finding 13; agy review 33, finding 16).
            const winner = findAs(key, null, 2, adopted, false);
            // A blob's shape, as `readBlob` requires it, and these bytes; a
            // loss adopts nothing else, and holds nothing (codex review 20,
            // on findings 7 and 11).
            // A winner found relies on the key once more (its lookup's hold):
            // a rejection drops that one too, leaving no hold behind (codex
            // review 21, on finding 7).
            if (winner is null)
            {
                dropReliance(key);
                return false;
            }
            if (winner.status != 0 || winner.outputs.length != 1
                || winner.outputs[0].path != "blob" || winner.declaredKey != key || winner.resultKey != key)
            {
                dropReliance(key);
                dropReliance(key);
                return false;
            }
            if (differences(*winner, record).length)
            {
                note ~= (note.length ? "; " : "") ~ "nondeterministic: blob " ~ key ~ " differs from the one published";
                dropReliance(key);
                dropReliance(key);
                return false;
            }
            handedOut(key); // ST18: the adopted winner, handed to its caller
            noteUse(key); // ST26: adopted, its bytes the caller's
            handedOff = true; // adopted, not installed (codex review 19, finding 11)
            return true;
        }
        // ST31: `results/` flushed after the install. ST10: `eviction-due`
        // again after the rename. Installed, durably or not, are separate
        // facts from the true returned (codex review 19, finding 11).
        installed = true;
        installedDurably = flushDir(results.value, "results/");
        if (!installedDurably)
            note ~= (note.length ? "; " : "") ~ "installed, but not known to be durable";
        grew();
        noteUse(key); // ST26
        handedOff = true;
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
        mixin(forkCheck);
        auto acquiring_ = gate.enter(); // ST14
        import std.array : appender;
        import sparkles.base.hash.blake3 : blake3;

        // The lookup's own outcome (ST16): a condemnation it saw is
        // corruption though it discarded nothing (codex review 17, finding 10).
        corrupt = false;
        LookupOutcome outcome;
        const rec = find(key, ["blob"], outcome);
        if (rec is null)
        {
            corrupt = outcome == LookupOutcome.corrupt;
            return false;
        }
        // A blob's record: a success holding exactly `blob` (codex review 18,
        // finding 16); anything else is no blob, and its bytes go unread.
        // Both keys the blob's (BGS13; codex review 19, finding 16).
        if (rec.status != 0 || rec.outputs.length != 1 || rec.outputs[0].path != "blob" // BGS13: no diagnostics
            || rec.resultKey != key || rec.declaredKey != key || rec.hasDiagnostics)
            return false;
        // One pinned directory for the record and the bytes, never a fresh
        // pathname per read (codex review 19, finding 16).
        auto entryDir = v.walk("results/" ~ key);
        if (entryDir.hasError)
            return false;
        auto pinned = entryDir.value.stat(StatMask.identity);
        if (pinned.hasError || !pinned.value.hasIdentity)
            return false;
        static if (readOnly)
        {
            // The record this handle holds is the one the lookup read.
            string again;
            ResultRecord here;
            // The whole record, not its generation id alone: two records of
            // one id and other metadata are two borrows' (codex review 20,
            // on finding 16).
            if (!readRecord(entryDir.value, "record", again, recordBytesAtMost) || !parseRecord(again, here) || here != *rec
                || blake3(cast(const(ubyte)[]) again) != results.lookedUpDigest)
                return false;
        }
        if (beforeBlobRead !is null)
            beforeBlobRead(key);
        auto dir = entryDir.value.walk("out");
        if (dir.hasError)
            return false;
        auto sink = appender!(ubyte[])();
        if (dir.value.readFile("blob", sink).hasError)
            return false;
        auto data = sink[];
        // ST15's end for a borrow: no mark, no condemnation, then the key's
        // name still naming the pinned directory, last.
        bool stillPinned()
        {
            if (beforeBorrowEnds !is null)
                beforeBorrowEnds(key);
            if (markedByOthers(key) || condemnedState(key, rec.generation) != Condemned.no)
                return false;
            auto now = statPath(v, "results/" ~ key, StatMask.identity);
            return !now.hasError && now.value.hasIdentity && now.value.device == pinned.value.device
                && now.value.inode == pinned.value.inode;
        }
        foreach (ref const o; rec.outputs)
            if (o.path == "blob" && (data.length != o.size || blake3(data) != o.digest))
            {
                static if (readOnly)
                {
                    // A borrow: the bytes are judged only if the key still
                    // names the directory pinned, unmarked.
                    if (!stillPinned())
                        return false;
                    corrupt = true;
                }
                else
                {
                    // Held: the generation could not move. Condemned before
                    // the acquisition ends (ST23).
                    corrupt = true;
                    discard(key, "output blob does not match its digest", rec.generation);
                }
                return false;
            }
        // A borrow ends as ST15 ends one: the key still names the generation
        // read, unmarked and uncondemned, whatever the bytes said (codex
        // review 18, finding 16).
        static if (readOnly)
            if (!stillPinned())
                return false;
        bytes = data;
        noteUse(key); // ST26: served to its caller
        return true;
    }

    /// ditto
    bool readBlob(string key, out ubyte[] bytes)
    {
        mixin(forkCheck);
        bool corrupt;
        return readBlob(key, bytes, corrupt);
    }

    /// Records `preimage`, the declared key's, as the one `task` last
    /// published (BGS8); a newer one replaces it.
    void recordPreimage(string task, scope const(char)[] preimage)
    {
        mixin(forkCheck);
        static if (!readOnly)
        {
            auto dir = writeV().exempt!(Exempt.fixed).walkAll("preimages");
            grew(); // ST10: before the rename, and again after it
            // Its payload framed by one line feed before the `end` line, so
            // any preimage reads back as written; a task naming a line feed
            // would make another header (codex review 18, finding 19).
            if (task.canFind('\n'))
                return;
            if (!dir.hasError && stagedWrite(dir.value, taskFileName(task),
                    wholeRecord(text("format ", formatVersion, preimageFraming, "\ntask ", task, "\n", preimage, "\n"))))
                grew();
        }
    }

    /// The preimage `task` last published, without its header; null when
    /// none is recorded.
    string preimage(string task)
    {
        mixin(forkCheck);
        string whole;
        if (!readAll(v, "preimages/" ~ taskFileName(task), whole))
            return null;
        // ST35: a preimage cut short reads as absent.
        const source = recordBody(whole);
        if (source is null)
            return null;
        const header = "format " ~ formatVersion.text ~ preimageFraming ~ "\ntask " ~ task ~ "\n";
        if (!source.startsWith(header) || source.length == header.length || source[$ - 1] != '\n')
            return null;
        return source[header.length .. $ - 1].idup; // the framing line feed removed
    }

    /**
    BGK5: the file system's clock, as the store's directory holds it: the
    modification time of a probe file written now, and the device it lies
    on. False when no probe can be written.
    */
    bool probeClock(out long nowNs, out ulong device)
    {
        mixin(forkCheck);
        import sparkles.base.vfs.types : StatMask;

        static if (readOnly)
            return false;
        else
        {
            // The owner's own probe (codex review 20): no other owner writes
            // or reads it; it goes once read, its directory's time moved.
            const probe = "clock-probe-" ~ holder;
            if (writeV().exempt!(Exempt.private_).writeFileAtomic(probe, holder).hasError)
                return false;
            auto st = v.statAt(probe, StatMask.mtime);
            cast(void) writeV().exempt!(Exempt.private_).unlinkAt(probe);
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
        mixin(forkCheck);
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
        mixin(forkCheck);
        static if (!readOnly)
        {
            auto dir = writeV().exempt!(Exempt.fixed).walkAll("digests");
            // Staged and renamed under the ST31 gate like any record; its
            // directory unflushed, as a lost digest is a miss only.
            if (!dir.hasError)
                cast(void) stagedWrite(dir.value, taskFileName(path), text("format ", formatVersion, "\npath ", path,
                    "\ndev ", st.device, "\nino ", st.inode, "\nsize ", st.size, "\nmtime ", st.mtimeNs, "\nctime ",
                    st.ctimeNs, "\nrecorded ", recordedNs, "\ndigest ", hexOf(digest), "\n"), flushDest: false);
        }
    }

    /// BGS12: the whole-run record kept under `key`, or null.
    string fastRecord(string key)
    {
        mixin(forkCheck);
        string source;
        if (!readAll(v, "fast/" ~ key, source))
            return null;
        // ST35: cut short reads as absent. The payload is framed, so one with
        // or without its own final newline reads back as it was written
        // (codex review 17, finding 20).
        const payload = fastRecordPayload(source);
        return payload is null ? null : payload.idup;
    }

    /// BGS12: keeps `text` as the whole-run record under `key`, replacing
    /// the one there; past `fastRecordBound`, the least recently written go.
    void keepFastRecord(string key, string text_)
    {
        mixin(forkCheck);
        static if (!readOnly)
        {
            auto dir = writeV().exempt!(Exempt.fixed).walkAll("fast");
            if (dir.hasError || !stagedWrite(dir.value, key, fastRecordFile(text_))) // ST35
                return;
            auto all = oldestFirst("fast");
            foreach (ref e; all.length > fastRecordBound ? all[0 .. $ - fastRecordBound] : null)
                if (e.name != key)
                    cast(void) durably(() => !dir.value.unlinkAt(e.name).hasError);
        }
    }

    /// BGS12: removes the whole-run record under `key`, if any.
    void dropFastRecord(string key)
    {
        mixin(forkCheck);
        static if (!readOnly)
        {
            auto dir = writeV().walk("fast");
            if (!dir.hasError)
                cast(void) durably(() => !dir.value.unlinkAt(key).hasError);
        }
    }

    /// The digest record an evicted `resultKey` left (BGS5), or null.
    ResultRecord* record(string resultKey)
    {
        mixin(forkCheck);
        if (!isValidKey(resultKey))
            return null;
        // ST16: one instant at which the key had no generation and this
        // record: the record file opened, pinned and read whole, then the
        // key found empty, then the name found still naming the file pinned.
        // A record file is never renamed back, and a pinned file's identity
        // is not reused, so the record was in place at the absence.
        auto records = v.walk("records");
        if (records.hasError)
            return null;
        auto f = records.value.openFile!(OpenMode.regularRead)(resultKey);
        if (f.hasError)
            return null;
        auto pinned = f.value.stat(StatMask.identity);
        if (pinned.hasError)
            return null;
        // No more than a record file holds and one byte over: a longer one
        // is no record, found without holding it (codex review 30, finding
        // 6; agy review 30, finding 7). Each read asks no more than that
        // allowance leaves (codex review 31, finding 6).
        ubyte[] bytes;
        {
            ubyte[4096] buffer;
            while (bytes.length <= recordBytesAtMost)
            {
                const left = recordBytesAtMost + 1 - bytes.length;
                auto n = f.value.read(buffer[0 .. left < buffer.length ? cast(size_t) left : buffer.length]);
                if (n.hasError)
                    return null;
                if (n.value == 0)
                    break;
                bytes ~= buffer[0 .. n.value];
            }
            if (bytes.length > recordBytesAtMost)
                return null;
        }
        auto r = new ResultRecord;
        if (!parseRecord((() @trusted => cast(const(char)[]) bytes)(), *r) || r.resultKey != resultKey)
            return null;
        // BGS5: a digest record of a result with diagnostics holds their copy,
        // checked against their size and digest as it parsed.
        if (r.hasDiagnostics && !r.diagnosticsCopied)
            return null;
        if (afterDigestRecordRead !is null)
            afterDigestRecordRead(resultKey);
        {
            // The key's own absence, at an opened `results/`: one that
            // cannot be opened says nothing of the key (codex review 24,
            // major 6).
            auto at = keyStat(resultKey, StatMask.identity);
            if (!at.hasError || at.error.kind != ErrorKind.notFound)
                return null;
        }
        auto named = records.value.statAt(resultKey, StatMask.identity);
        if (named.hasError || !named.value.hasIdentity || !pinned.value.hasIdentity // codex review 18, finding 17
            || named.value.device != pinned.value.device || named.value.inode != pinned.value.inode)
            return null;
        // ST16, ST23: last of all, the refusal check: a record of a
        // generation this process refused never serves. Refusals only
        // accumulate, so one not refused now was not at the absence either.
        if (isRefused(refusalScope, resultKey, r.generation))
            return null;
        return r;
    }

    /// BGS12: the metadata of `path`, beneath `<store>`, under `identityMask`;
    /// false with `missing` when there is none, false alone when it cannot be
    /// read.
    bool entryStat(string path, out Stat st, out bool missing)
    {
        mixin(forkCheck);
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
        mixin(forkCheck);
        if (!isValidKey(resultKey))
            return null;
        string source;
        auto r = new ResultRecord;
        if (!readRecord(v, "results/" ~ resultKey ~ "/record", source, recordBytesAtMost) || !parseRecord(source, *r)
            || r.resultKey != resultKey)
            return null;
        return r;
    }

    /**
    BGA7, BGS12: the diagnostics of the result published under `resultKey`,
    read whole through the one opened entry and checked against its record,
    as a lookup reads them; false when there are none to read so, so a
    whole-run hit replays its diagnostics as an ordinary hit does (codex
    review 27, finding 4).
    */
    bool publishedDiagnostics(string resultKey, out const(ubyte)[] bytes)
    {
        ResultRecord r;
        if (!publishedDiagnostics(resultKey, r))
            return false;
        bytes = r.diagnostics;
        return true;
    }

    /// ditto, with the record they were read against, its `diagnostics`
    /// the bytes read, so a caller judges the whole result as it judges a
    /// lookup's hit (codex review 28, finding 5).
    bool publishedDiagnostics(string resultKey, out ResultRecord record)
    {
        mixin(forkCheck);
        if (!isValidKey(resultKey))
            return false;
        // One entry beneath the opened `results/`, never through a link at
        // the key, and a generation's record, never a digest record's
        // copy, as a lookup takes them (agy review 28).
        auto results = v.openDir("results"); // never through a link (agy review 29)
        if (results.hasError)
            return false;
        auto here = results.value.openDir(resultKey);
        if (here.hasError)
            return false;
        string source;
        ResultRecord r;
        if (!readRecord(here.value, "record", source, recordBytesAtMost) || !parseRecord(source, r) || r.resultKey != resultKey
            || !r.hasDiagnostics || r.diagnosticsCopied)
            return false;
        ubyte[] read_;
        Stat read;
        if (readDiagnostics(here.value, r, read_, read) != DiagnosticsRead.whole)
            return false;
        r.diagnostics = read_;
        record = r;
        return true;
    }

    /// Whether `resultKey`'s result is published.
    bool published(string resultKey)
    {
        mixin(forkCheck);
        if (!isValidKey(resultKey))
            return false;
        string source;
        return readRecord(v, "results/" ~ resultKey ~ "/record", source, recordBytesAtMost);
    }

    /**
    Leases `resultKey` for the rest of this process's run (BGS4): appends
    it to this process's lease journal, one `write`. A lease dates nothing:
    a result's recency is its last use (ST26, `noteUse`). False when the
    key is not one the store accepts (`isValidKey`), when the store is
    read-only (it holds nothing, and its lookups borrow instead, `find`),
    or when the journal is not open or an append to it failed: every later
    lease then fails too, so no lease is half written.

    An announcement, not a checked hold: it reads no mark, so a collection
    that scanned before it may still move the result. It refreshes recency;
    a caller that will use the result's paths takes `hold`, `holdAll` or a
    lookup instead, and only those count a hand-off (ST18; codex review 17,
    finding 5).
    */
    bool lease(string resultKey)
    {
        mixin(forkCheck);
        auto acquiring_ = gate.enter(); // ST14
        static if (readOnly)
            return false; // a read-only store holds nothing; its lookups borrow (`find`)
        else
        {
            if (!isValidKey(resultKey))
                return false;
            auto g = leasedLock.guard();
            if (!holdKeyLocked(resultKey))
                return false;
            ++relying.require(resultKey, 0); // until release
            return true;
        }
    }

    // `lease` for an operation that hands the result out only at its end,
    // and counts that hand-off itself (a publication), or never (a
    // verification, which reads bytes): no hand-off is counted here.
    private bool leaseQuietly(string resultKey)
    {
        static if (readOnly)
            return false;
        else
        {
            if (!isValidKey(resultKey))
                return false;
            auto g = leasedLock.guard();
            if (!holdKeyLocked(resultKey))
                return false;
            ++relying.require(resultKey, 0); // until release
            return true;
        }
    }

    // ST11: announces this owner's hold of `key` unless it has one; under
    // `leasedLock`. Changes no reliance on it.
    private bool holdKeyLocked(string key)
    {
        static if (readOnly)
            return false;
        else
        {
            if (key in leasedNow)
                return true;
            bool[] announced;
            if (!holds.announce(writeV(), [key], announced))
                return false;
            leasedNow[key] = true;
            leased ~= key;
            return true;
        }
    }

    // `holdKeyLocked`, taking the lock.
    private bool holdKey(string key)
    {
        auto g = leasedLock.guard();
        return holdKeyLocked(key);
    }

    // How many callers rely on each of this owner's holds: one for each
    // `lease` or `leaseAll` of it, until release, and one for each lookup of
    // it while it runs. A lookup that misses withdraws the hold only when
    // nothing relies on it (ST11).
    private size_t[string] relying;

    // Whether an acquisition of this owner other than the calling one relies
    // on its hold of `key` (the calling one counts once).
    private bool othersOfMineRely(string key, size_t mine)
    {
        auto g = leasedLock.guard();
        return relying.get(key, 0) > mine;
    }

    // ST18: per key, how many of this owner's acquisitions handed a result
    // out: a lookup's hit, a publication's.
    private size_t[string] handOffs;

    /**
    ST26: records that `key`'s result was used: served to the build (a hit
    it adopted, an action a whole-run record served) or published. One use
    line per key an hour at most; one that cannot be written fails nothing.
    A hold alone, a borrow, a verification or a listing is no use, and a
    read-only store writes none.
    */
    void noteUse(string key) => noteUses([key]);

    /// ditto, for each of `keys`, in one append: a whole run's uses at its
    /// end, each dated now.
    void noteUses(scope const string[] keys) => noteUsesAt(keys, null);

    /// ditto, `seconds[i]` the wall-clock time `keys[i]` was used, as the
    /// caller observed it when it served the result (codex review 18,
    /// finding 20); null dates each now.
    void noteUsesAt(scope const string[] keys, scope const long[] seconds)
    {
        mixin(forkCheck);
        static if (!readOnly)
        {
            import core.time : MonoTime;
            import std.datetime.systime : Clock;

            const wall = useWallSeconds !is null ? useWallSeconds() : Clock.currTime.toUnixTime;
            string[] valid;
            long[] at;
            foreach (i, k; keys)
                if (isValidKey(k))
                {
                    valid ~= k;
                    at ~= seconds !is null ? seconds[i] : wall;
                }
            if (!valid.length)
                return;
            const mono = useMonoNs !is null ? useMonoNs() : (MonoTime.currTime - MonoTime.zero).total!"nsecs";
            auto g = leasedLock.guard();
            cast(void) holds.useAll(writeV(), valid, at, mono);
        }
    }

    /// Test seams for `noteUse`'s clocks: the wall clock in seconds and the
    /// monotonic clock in nanoseconds. Null in every real run.
    long delegate() useWallSeconds, useMonoNs;

    /// ST18: no caller's word: the owner's own holds count as holds.
    enum ulong noWord = ulong.max;

    /// A repair's target when the generation found corrupt had no record
    /// that could be read: any generation that has one supersedes it.
    enum string unidentifiedGeneration = "-";

    /// The generation the calling thread's last lookup read the record of,
    /// whatever it found (ST16); null when it read none.
    string lookedUpGeneration() => results.lookedUp;

    /**
    ST18: this owner's hand-off count for `key`, which a caller reads when it
    gives its word that no consumer it started still uses the key's
    generation, and passes to `remove`: a hand-off after the word makes the
    removal skip the key. A hand-off is counted before its acquisition
    returns, so the word covers each one the count includes, whether or not
    its path has reached its caller yet: give it only once every such path
    reached its consumer and that consumer finished, or will start none.
    */
    ulong handOffCount(string key)
    {
        mixin(forkCheck);
        return handOffsOf(key);
    }

    private size_t handOffsOf(string key)
    {
        auto g = leasedLock.guard();
        return handOffs.get(key, 0);
    }

    private void handedOut(string key)
    {
        auto g = leasedLock.guard();
        ++handOffs.require(key, 0);
    }

    /// BGS12: leases every key of `keys` as `lease` does, in one append.
    bool leaseAll(const string[] keys)
    {
        string[] relied;
        return leaseAll(keys, relied);
    }

    // ditto; `relied`: each key this call added a reliance on, once per time
    // it did, which a caller that fails withdraws (`dropReliance`).
    private bool leaseAll(const string[] keys, out string[] relied)
    {
        mixin(forkCheck);
        auto acquiring_ = gate.enter(); // ST14
        static if (readOnly)
            return false;
        else
        {
            foreach (k; keys)
                if (!isValidKey(k))
                    return false;
            auto g = leasedLock.guard();
            string[] fresh;
            foreach (k; keys)
                if (k !in leasedNow && !fresh.canFind(k))
                    fresh ~= k;
            bool[] announced;
            const all = !fresh.length || holds.announce(writeV(), fresh, announced);
            foreach (i, k; fresh)
                if (announced[i])
                {
                    leasedNow[k] = true;
                    leased ~= k;
                }
            foreach (k; keys)
                if (k in leasedNow)
                {
                    ++relying.require(k, 0); // until release
                    relied ~= k;
                }
            return all;
        }
    }

    // ST13: whether this owner holds `key`: its in-memory set, read under
    // the set's lock.
    private bool holdsItself(string key)
    {
        static if (readOnly)
            return false;
        else
            return holds.holdsOwn(key);
    }

    // BGS5: the store grew; the next run evicts, whatever it publishes.
    // False when the marker is neither there nor could be made: the signal
    // may be lost, which a caller holding a claim keeps it for (codex review
    // 19, finding 12).
    private bool grew()
    {
        static if (readOnly)
            return false;
        else
        {
            enum mode = OpenMode(Access.write, Disposition.createOrTruncate);
            auto there = statPath(v, evictionDueMarker);
            if (!there.hasError)
                return true;
            return !writeV().exempt!(Exempt.signal).openFile!mode(evictionDueMarker).hasError;
        }
    }

    /// BGS12: leases `resultKey` as a lookup does, then checks that no other
    /// process marks it (BGS4): false when either says the lookup would miss.
    bool hold(string resultKey)
    {
        // One acquisition, announcement and check together (ST11, ST14).
        mixin(forkCheck);
        auto acquiring_ = gate.enter();
        if (!lease(resultKey) || markedByOthers(resultKey))
            return false;
        handedOut(resultKey); // ST18: checked, inside the acquisition
        return true;
    }

    /// BGS12: `hold` for every key of `keys`, leased in one append before any
    /// mark is read: the first key a lookup would miss on, or null.
    string holdAll(const string[] keys)
    {
        // A refusal names a key it missed: null would read as a hit of all.
        mixin(forkCheckOr!"keys.length ? keys[0] : null");
        auto acquiring_ = gate.enter(); // ST14
        // A batch that fails withdraws what it announced, so no hold of a
        // key it will not use outlives it (codex review 17, finding 15).
        string[] relied;
        bool failedBatch = true;
        scope (exit)
            if (failedBatch)
                foreach (k; relied)
                    dropReliance(k);
        if (!leaseAll(keys, relied))
            return keys.length ? keys[0] : null;
        // The marks from one listing of `leases/`, read after the append: a
        // key with no directory there has no mark (BGS5's mark makes it).
        bool complete;
        bool[string] marked;
        foreach (k; names("leases", complete))
            marked[k] = true;
        foreach (k; keys)
        {
            if ((!complete || k in marked) && markedByOthers(k))
                return k;
            // ST24: no generation condemned on disk, or refused by this
            // process, is served whole-run. The record, for its generation,
            // is read only for a key with either: the usual run reads none.
            string[] condemnations;
            bool unknown;
            if (!complete || k in marked)
                condemnations = condemnationsOf(k, unknown);
            if (unknown || condemnations.length || isRefusedKey(refusalScope, k))
            {
                const r = unknown ? null : publishedRecord(k);
                // `unidentified` names only a generation without an id: a
                // stale one beside an identified generation is no veto
                // (codex review 18, on review 17's finding 3).
                if (r is null || !r.generation.length || isRefused(refusalScope, k, r.generation)
                    || condemnations.canFind(condemnedPrefix ~ r.generation))
                    return k;
            }
        }
        foreach (k; keys)
            handedOut(k); // ST18: checked, inside the acquisition
        failedBatch = false;
        return null;
    }

    // The condemnations in `leases/<key>/`; `unknown` when it cannot be
    // listed whole.
    private string[] condemnationsOf(string key, out bool unknown)
    {
        auto dir = v.walk("leases/" ~ key);
        if (dir.hasError)
        {
            unknown = dir.error.kind != ErrorKind.notFound;
            return null;
        }
        bool complete;
        auto all = names("leases/" ~ key, complete);
        unknown = !complete;
        return all.filter!(n => n.startsWith(condemnedPrefix)).array;
    }

    /// BGS6: whether this hit is among those rehashed, drawn as a lookup
    /// draws it.
    bool sampledHit() => hashSample > 0 && (hashSample >= 1 || sampled(hashSample));

    /// Every published result, with its output bytes and recency (BGS7).
    StoreEntry[] entries()
    {
        bool complete;
        return entries(complete);
    }

    /// ditto, and whether `results/` was listed whole and every result
    /// measured whole: a caller that counts or lists them says when not
    /// (codex review 26).
    StoreEntry[] entries(out bool complete)
    {
        string[] unmeasured;
        return entries(false, complete, unmeasured);
    }

    // `withOther`: also each generation whose record is in another format,
    // charged its tree's bytes (ST19; codex review 17, finding 13).
    // `complete`: whether this one listing of `results/` was read whole and
    // every tree it charged was measured whole; `unmeasured`, the keys whose
    // trees were not (codex review 19, finding 13).
    private StoreEntry[] entries(bool withOther, out bool complete, out string[] unmeasured)
    {
        mixin(forkCheck);
        import sparkles.base.vfs.types : StatMask;

        StoreEntry[] all;
        // BGS5: when a lease on each was last written: the fold's log, and
        // the journals since it.
        const leasedAt = journalRecency();
        auto results = v.openDir("results"); // never through a link (agy review 29)
        // Every key is observed, measured and dated through this one opened
        // `results/`, by its own no-follow stat first: one that cannot be
        // opened observes no key, and none is walked by its path, which
        // could follow a link (codex review 24, on review 23).
        // Complete only when there is no `results/` at all (agy review 25):
        // one that exists but cannot be opened lists nothing whole.
        if (results.hasError)
        {
            // Absent by the name's own no-follow stat: a dangling link there
            // walks as not found too, and is no empty store (codex review 28).
            complete = results.error.kind == ErrorKind.notFound && absentDir("results"); // one stat (agy review 29)
            return all;
        }
        // Its keys are listed through that same handle, so the names and
        // what is stat-ed beneath them come from one directory (agy review
        // 25, finding 15).
        bool listed;
        const keys = listNames(results.value, listed);
        complete = listed;
        foreach (key; keys)
        {
            // No key, no generation: an opener's ST32 probe directory, which
            // its opener renames back (codex review 20).
            if (!isValidKey(key))
                continue;
            string source;
            ResultRecord r;
            StoreEntry e;
            // A record of another key charges nothing of its own: the tree is
            // measured, as for a damaged one (codex review 20).
            // The record, the identity and the charge all through one opened
            // directory, so the object listed is the one measured and pinned
            // (codex review 21, on finding 4).
            // A link at the key, by its name's own no-follow stat, is an
            // entry of another kind: never followed, so its target is neither
            // read, measured nor pinned (codex review 22).
            bool isLink;
            {
                auto named = results.value.statAt(key, identityMask);
                isLink = !named.hasError && named.value.kind == EntryKind.symlink;
                // A name whose own stat fails is never walked, which could
                // follow a link: left, unmeasured, the listing incomplete
                // (codex review 23).
                if (named.hasError && named.error.kind != ErrorKind.notFound)
                {
                    complete = false;
                    unmeasured ~= key;
                    continue;
                }
            }
            // One entry beneath the opened `results/`, opened without following
            // a link: a link at the key fails to open, never walked to its
            // target (codex review 24, on review 23).
            auto tree = results.value.openDir(key);
            const readOk = !isLink && !tree.hasError && readRecord(tree.value, "record", source, recordBytesAtMost);
            if (readOk && parseRecord(source, r) && r.resultKey == key)
            {
                e = StoreEntry(key, r.task, r.toolchain);
                e.generation = r.generation;
                foreach (ref o; r.outputs)
                    e.bytes += o.size;
                // BGA7: its diagnostics are outputs, charged as they are, so
                // a failure with none else still counts (codex review 27,
                // finding 7).
                e.bytes += r.diagnosticsSize;
            }
            else if (withOther)
            {
                // Another format's, or one whose record is missing, malformed
                // or unreadable: charged the bytes its tree holds, so no
                // generation falls out of the bound (codex review 18,
                // finding 13); eviction's inspection decides what it is.
                e = StoreEntry(key);
                e.other = otherFormat(source);
                e.damaged = !e.other;
                bool wrongKindMeasured;
                if (isLink)
                {
                    auto id = results.value.statAt(key, identityMask);
                    if (!id.hasError && id.value.hasIdentity && id.value.hasCtime && id.value.kind == EntryKind.symlink)
                    {
                        e.pinned = pinnedName([id.value.device, id.value.inode], id.value.ctimeNs);
                        e.bytes = id.value.size;
                        wrongKindMeasured = true;
                    }
                }
                else if (!tree.hasError)
                {
                    auto id = tree.value.stat(identityMask);
                    if (!id.hasError && id.value.hasIdentity && id.value.hasCtime)
                        e.pinned = pinnedName([id.value.device, id.value.inode], id.value.ctimeNs);
                }
                else if (tree.error.kind == ErrorKind.notADirectory)
                {
                    // Of another kind: no directory to open, and none needed:
                    // it is corrupt whichever object it is (ST16), so its
                    // name's identity pins it.
                    auto id = results.value.statAt(key, identityMask);
                    if (!id.hasError && id.value.hasIdentity && id.value.hasCtime && id.value.kind != EntryKind.directory)
                    {
                        e.pinned = pinnedName([id.value.device, id.value.inode], id.value.ctimeNs);
                        // Charged its own size, measured (codex review 21):
                        // a charge of nothing left it last, never evicted.
                        e.bytes = id.value.size;
                        wrongKindMeasured = true;
                    }
                }
                bool measured = wrongKindMeasured;
                if (!isLink && !tree.hasError)
                    e.bytes = treeBytes(tree.value, measured);
                if (!measured && (!tree.hasError || tree.error.kind != ErrorKind.notFound))
                {
                    complete = false;
                    unmeasured ~= key;
                }
            }
            else
            {
                // Not listed, but not unseen: a result whose directory or
                // record could not be read leaves the listing in part (codex
                // review 27). One of another format, damaged or a link is
                // read and is no result of this build's to list.
                bool recordUnread()
                {
                    // A record proven missing, or of another kind, is a
                    // damaged result, read (agy review 28).
                    auto rs = tree.value.statAt("record");
                    return rs.hasError ? rs.error.kind != ErrorKind.notFound : rs.value.kind == EntryKind.regular;
                }
                if (!isLink && (tree.hasError ? tree.error.kind != ErrorKind.notFound
                        && tree.error.kind != ErrorKind.notADirectory : !readOk && recordUnread()))
                {
                    complete = false;
                    unmeasured ~= key;
                }
                continue;
            }
            // A result no use names is dated by its publication: the change
            // time its install's rename set, not the modification time it
            // had in staging (codex review 18, finding 20).
            e.recency = publishedAt(results.value, key);
            // ST26: its last use; its publication only when no use names it.
            if (auto t = key in leasedAt)
                e.recency = *t;
            all ~= e;
        }
        return all;
    }

    // ST26: when the generation at `results/<key>` was installed, in ns: its
    // change time, which the install's rename set (its modification time
    // where the change time is unknown); 0 when it cannot be read.
    private long publishedAt(E)(ref E results, string key)
    {
        auto st = results.statAt(key, cast(StatMask)(StatMask.change | StatMask.mtime));
        if (st.hasError)
            return 0;
        return st.value.hasCtime ? st.value.ctimeNs : st.value.mtimeNs;
    }

    /// The bytes of the records the store keeps: manifest lists, probe
    /// blocks, digest records and preimages (BGS5's second bound).
    ulong recordBytes()
    {
        bool complete;
        return recordBytes(complete);
    }

    /// ditto; `complete` whether every listing and stat succeeded, so the
    /// count is all there is (codex review 20, on finding 13).
    ulong recordBytes(out bool complete)
    {
        mixin(forkCheck);
        ulong n;
        complete = true;
        foreach (dir; ["manifests", "records", "preimages", "probes"])
        {
            auto d = v.walk(dir);
            if (d.hasError)
            {
                if (d.error.kind != ErrorKind.notFound)
                    complete = false;
                continue;
            }
            bool listed;
            // Through the one directory opened (agy review 26).
            foreach (name; listNames(d.value, listed))
            {
                auto st = d.value.statAt(name);
                if (st.hasError)
                    complete = false;
                else
                    n += st.value.size;
            }
            complete = complete && listed;
        }
        return n;
    }

    // Whether the holder `h` still runs. An owner's name (layout 8) is judged
    // by ST4's probe of `owners/<h>`, whatever `alive` says; any other name
    // by `alive`, which null counts as running.
    private bool runs(scope const(char)[] h, scope bool delegate(string holder) alive)
    {
        if (isOwnerName(h))
            return ownerRuns(h);
        return alive is null || alive(h.idup);
    }

    // As `runs`, with `holderAlive` for the names that are not owners'.
    private bool runs(scope const(char)[] h)
    {
        if (isOwnerName(h))
            return ownerRuns(h);
        return holderAlive is null || holderAlive(h.idup);
    }

    // ST4 for an owner's name; alive when `owners/` could not be opened.
    private bool ownerRuns(scope const(char)[] h)
    {
        return !ownersOpen || probe(ownersDir, h) == Liveness.alive;
    }

    /// Whether another process holds a live lease or mark on `resultKey`:
    /// `alive` says whether a holder still runs. A mark is read first, then
    /// every other live owner's journals (ST13). A dead holder's mark is
    /// reclaimed, by its own name. A lease directory, a journal or the
    /// listing of `journals/` that cannot be read counts as held.
    bool leasedByOthers(string resultKey, scope bool delegate(string holder) alive)
    {
        mixin(forkCheck);
        if (marksByOthers(resultKey, alive))
            return true;
        return journalsLease(resultKey, alive);
    }

    // Whether another live process marks `key` (BGS5), reclaiming a dead
    // one's mark by its name; an unreadable lease directory counts as one.
    private bool marksByOthers(string key, scope bool delegate(string holder) alive, bool reclaim = false)
    {
        auto dir = v.walk("leases/" ~ key);
        if (dir.hasError)
            return dir.error.kind != ErrorKind.notFound;
        bool complete;
        const all = names("leases/" ~ key, complete);
        bool live = !complete;
        foreach (h; all)
        {
            // A condemnation is no hold (ST23): collectors decide on it by
            // their inspection.
            if (h.startsWith(condemnedPrefix))
                continue;
            // A mark `.moving-<owner>-<n>` (ST17), or a lease file
            // `<owner>-<n>` (ST11).
            const who = journalOwner(h.startsWith(markPrefix) ? h[markPrefix.length .. $] : h);
            if (who == holder)
                continue;
            if (runs(who, alive))
                live = true;
            else static if (!readOnly)
                if (reclaim) // ST6: only garbage collection removes a dead owner's
                    cast(void) dir.value.exempt!(Exempt.reclaim).unlinkAt(h);
        }
        return live;
    }

    /**
    Garbage collection (BGS5): empties `trash/`, removes the staging entries
    and marks of holders that no longer run, moves their journals to
    `ended/`, removes their owner files and abandoned `.new-` files (ST6),
    and folds the ended journals into `recency.log`. Returns how many
    entries went.
    */
    size_t collectGarbage(scope bool delegate(string holder) alive)
    {
        mixin(forkCheck);
        static if (readOnly)
            return 0;
        else
        {
        // ST25: condemned generations first.
        size_t n = collectCondemned(alive);
        // ST21: a dead owner's retirements, settled: a new token, flushed,
        // and only then the entry removed. A live owner's are its own.
        {
            auto retiring = v.walk("retiring");
            if (!retiring.hasError)
                foreach (r; names("retiring"))
                {
                    const who = journalOwner(r);
                    if (who != holder && !runs(who, alive) && unpruned() && durably(() => !retiring.value.unlinkAt(r).hasError))
                        ++n;
                }
        }
        auto trash = v.walk("trash");
        // ST20: deleted only once the moves into `trash/` are durable, and
        // only what was there before the flush: a tree moved in since may
        // not be durably out of `results/` yet.
        const inTrash = trash.hasError ? null : names("trash");
        if (inTrash.length && flushForTrashDeletion())
        {
            if (beforeEmptyingTrash !is null)
                beforeEmptyingTrash();
            foreach (name; inTrash)
                if (durably(() => !removeSealed(trash.value, name).hasError))
                    ++n;
        }
        auto staging = v.walk("staging");
        if (!staging.hasError)
            foreach (name; names("staging"))
            {
                // `<key prefix>-<owner>-<n>`: its producer's owner name (ST2);
                // a layout-6 name has a holder `<pid>-<start>` there.
                const parts = name.splitter('-').array;
                const who = parts.length >= 3 && isOwnerName(parts[$ - 2]) ? parts[$ - 2]
                    : parts.length >= 4 ? parts[$ - 3] ~ "-" ~ parts[$ - 2] : null;
                if (who !is null && !runs(who, alive) && !removeSealed!(Exempt.reclaim)(staging.value, name).hasError)
                    ++n;
            }
        // ST32: a dead opener's probe directory, `results/.probe-<owner>`,
        // which a crash between its two renames leaves (no key, so no
        // collector moves it).
        {
            auto results = v.openDir("results"); // never through a link (agy review 29)
            enum probePrefix = ".probe-";
            if (!results.hasError)
                foreach (name; names("results"))
                    if (name.startsWith(probePrefix) && isOwnerName(name[probePrefix.length .. $])
                        && !runs(name[probePrefix.length .. $], alive)
                        && durably(() => !results.value.removeTree(name).hasError))
                        ++n;
        }
        auto leases = v.walk("leases");
        foreach (key; names("leases"))
        {
            cast(void) marksByOthers(key, alive, reclaim: true);
            if (!leases.hasError && markNameOf(key) is null)
                cast(void) leases.value.exempt!(Exempt.reclaim).rmdirAt(key); // only when nothing is left in it
        }
        // ST6: the journals of owners that died, `journals/<owner>-<gen>`,
        // kept in `ended/` for their recency until folded.
        auto journals = v.walk("journals");
        auto ended = v.walk("ended");
        if (!journals.hasError)
            foreach (j; names("journals"))
            {
                const who = journalOwner(j);
                if (who != holder && !runs(who, alive))
                {
                    if (ended.hasError || journals.value.exempt!(Exempt.reclaim).renameAt(j, ended.value, j).hasError)
                        cast(void) journals.value.exempt!(Exempt.reclaim).unlinkAt(j);
                {
                    auto c = cacheLock.guard();
                    journalCache.forget(j);
                }
                }
            }
        // Whether every journal of `o` is gone from `journals/`; not when that
        // cannot be told.
        bool journalGone(string o)
        {
            bool listedJournals;
            const left = names("journals", listedJournals);
            return listedJournals && !left.canFind!(j => journalOwner(j) == o);
        }
        // Whether nothing `o` made is left: its staging trees and its marks,
        // read whole (ST6; codex review 17, finding 24).
        bool madeGone(string o)
        {
            bool listed;
            foreach (s; names("staging", listed))
            {
                const parts = s.splitter('-').array;
                if (parts.length >= 3 && parts[$ - 2] == o)
                    return false;
            }
            // Unlisted: gone only if it does not exist.
            bool missing(string dir)
            {
                auto d = v.walk(dir);
                return d.hasError && d.error.kind == ErrorKind.notFound;
            }
            if (!listed && !missing("staging"))
                return false;
            bool keysListed;
            foreach (key; names("leases", keysListed))
            {
                bool marksListed;
                // Its marks and its lease files, `<owner>-<n>` (codex
                // review 18, on review 17's finding 24).
                foreach (m; names("leases/" ~ key, marksListed))
                    if (m.startsWith(markPrefix ~ o ~ "-") || m.startsWith(o ~ "-"))
                        return false;
                if (!marksListed)
                    return false;
            }
            return keysListed || missing("leases");
        }
        // ST6: a dead owner's file last, once what it made is gone; and a
        // `.new-` file whose lock this can take (a registration that failed).
        if (ownersOpen)
        {
            bool listedOwners;
            foreach (o; listNames(ownersDir, listedOwners))
            {
                if (o.startsWith(newOwnerPrefix))
                {
                    if (removeAbandonedNew(ownersDir, o))
                        ++n;
                }
                else if (o != holder && isOwnerName(o) && !ownerRuns(o)
                    && journalGone(o) && madeGone(o) && !ownersDir.exempt!(Exempt.reclaim).unlinkAt(o).hasError)
                    ++n;
            }
        }
        foldJournals();
        n += sweepProbes();
        return n;
        }
    }

    /**
    Verification (BGS6, BGS7): rehashes every recorded output of the results
    `keys` names, or of every result when null, each leased while it is
    rehashed. A result that differs is moved to `trash/`, unless another
    entry took its place meanwhile. Returns the keys found corrupt; what it
    could not read, a key's diagnostics included, it leaves and names in
    $(LREF unverified), so an incomplete verification never passes for a
    clean one. A read-only store borrows each result instead (BGS4), and reports one
    corrupt only if nothing marks it and the key still names the entry it
    read once it has read it.
    */
    string[] verify(const string[] keys = null)
    {
        mixin(forkCheck);
        import sparkles.base.hash.blake3 : blake3;

        string[] corrupt;
        // What it could not read is said, never taken for a match (codex
        // review 27, finding 6).
        unverified = null;
        void left(string key, string what) { unverified ~= key ~ ": " ~ what ~ " could not be read"; }
        // Every result, read whole or said not to be (codex and agy review
        // 28): a listing in part is no "0 corrupt".
        bool listed = true;
        auto all = keys !is null ? keys.dup : names("results", listed);
        if (!listed && !absentDir("results"))
            left("results/", "its listing");
        foreach (key; all)
        {
            // One acquisition per key, condemnation included (ST14; codex
            // review 17, finding 6): neither a release nor its owner's
            // replacement goes on while it reads.
            auto acquiring_ = gate.enter();
            // Leased as a lookup is (BGS4): no eviction or removal moves it
            // while it is rehashed, and one being moved is not examined.
            ulong[2] seen;
            static if (readOnly)
                const leased = isValidKey(key);
            else
                const leased = leaseQuietly(key);
            // A key left unread is named, unless it is proven gone (codex and
            // agy review 28).
            // Gone: absent beneath a `results/` that is there, opened
            // without a link; a `results/` itself gone leaves the key, said
            // (codex review 31, finding 7).
            bool keyGone()
            {
                auto results = v.openDir("results");
                if (results.hasError)
                    return false;
                auto st = results.value.statAt(key);
                return st.hasError && st.error.kind == ErrorKind.notFound;
            }
            if (!leased)
            {
                left(key, "its lease");
                continue;
            }
            if (markedByOthers(key))
            {
                unverified ~= key ~ ": another collection was moving it";
                continue;
            }
            if (!identityOf(key, seen))
            {
                if (!keyGone())
                    left(key, "its identity");
                continue;
            }
            // Every read through one handle to the directory examined, which
            // pins it: its inode cannot be reused while it is open, so the
            // identity check below is no numeric coincidence (codex review
            // 18, finding 16). Opened beneath `results/`, never through a link.
            auto results = v.openDir("results"); // never through a link (agy review 29)
            auto here = results.hasError ? ioErr!(typeof(results.value.openDir(key).value))(results.error.kind,
                OpKind.openAt) : results.value.openDir(key);
            if (here.hasError)
            {
                if (!keyGone())
                    left(key, "its directory");
                continue;
            }
            {
                auto id = here.value.stat(StatMask.identity);
                if (id.hasError || !id.value.hasIdentity || id.value.device != seen[0] || id.value.inode != seen[1])
                {
                    unverified ~= key ~ ": it changed while it was read";
                    continue;
                }
            }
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
            auto st = here.value.statAt("record");
            string broken;
            if (st.hasError ? st.error.kind == ErrorKind.notFound : st.value.kind != EntryKind.regular)
                broken = "its record is missing or no regular file";
            else if (st.hasError || !readRecord(here.value, "record", source, recordBytesAtMost))
            {
                // Inconclusive: left, nothing read past it (codex review 22).
                left(key, "its record");
                continue;
            }
            else if ((!parseRecord(source, r) || r.resultKey != key) && !otherFormat(source))
                broken = "its record does not parse as this key's";
            else if (!r.resultKey.length || r.resultKey != key)
            {
                // Another format's record: left in place, and said, so a
                // verification of it is no clean one (codex review 32,
                // finding 10).
                if (otherFormat(source))
                    unverified ~= key ~ ": a record of another format, left unread";
                continue;
            }
            if (broken.length)
            {
                if (!current())
                {
                    unverified ~= key ~ ": it changed while it was read"; // agy review 29
                    continue;
                }
                corrupt ~= key;
                discard(key, broken, null);
                continue;
            }
            if (duringVerify !is null)
                duringVerify(key);
            const decidedBefore = corrupt.length + unverified.length;
            // BGA7: the diagnostics the record names, rehashed as an output
            // is: missing, cut short or of another digest is corrupt; one
            // that cannot be read leaves the key, said.
            if (r.hasDiagnostics || r.diagnosticsCopied)
            {
                ubyte[] bytes;
                Stat read;
                string wrong;
                if (r.diagnosticsCopied)
                    wrong = "its record holds a digest record's copy of its diagnostics";
                else
                    final switch (readDiagnostics(here.value, r, bytes, read))
                    {
                        case DiagnosticsRead.whole:
                            break;
                        case DiagnosticsRead.missing:
                            wrong = "its diagnostics are missing";
                            break;
                        case DiagnosticsRead.wrongKind:
                            wrong = "its diagnostics are no regular file";
                            break;
                        case DiagnosticsRead.mismatch:
                            wrong = "its diagnostics do not match their digest";
                            break;
                        case DiagnosticsRead.unreadable:
                            left(key, "its diagnostics");
                            continue;
                    }
                if (wrong.length)
                {
                    if (!current())
                    {
                        unverified ~= key ~ ": it changed while it was read"; // agy review 29
                        continue;
                    }
                    corrupt ~= key;
                    discard(key, wrong, r.generation);
                    continue;
                }
            }
            // `out/` itself, as a lookup checks it, whatever the outputs:
            // with none, the loop below would check nothing (codex review
            // 21, on finding 16).
            {
                const root = "results/" ~ key ~ "/out";
                const link = linkIn(root);
                if (link == linkUnknown)
                {
                    left(key, "its out directory");
                    continue;
                }
                auto outDir = here.value.walk("out");
                const missing = outDir.hasError && (outDir.error.kind == ErrorKind.notFound
                    || outDir.error.kind == ErrorKind.notADirectory);
                if (link !is null || missing)
                {
                    if (!current())
                    {
                        unverified ~= key ~ ": it changed while it was read"; // agy review 29
                        continue;
                    }
                    corrupt ~= key;
                    discard(key, link !is null ? link : "its out directory is missing", r.generation);
                    continue;
                }
                // Any other failure to open it is inconclusive: the generation
                // is left, its outputs unread (codex review 22).
                if (outDir.hasError)
                {
                    left(key, "its out directory");
                    continue;
                }
            }
            foreach (ref o; r.outputs)
            {
                ubyte[] bytes;
                // An output gone or of another kind is corrupt; one this process
                // cannot read (a permission, an I/O error) is left, as a lookup
                // leaves it.
                const at = "out/" ~ o.path; // through the pinned directory
                // As a lookup judges it (BGF4): a link on the output's path is
                // corrupt, never followed; one that cannot be checked leaves
                // the key, as a lookup leaves it (codex review 20, on
                // finding 16).
                if (const link = linkIn("results/" ~ key ~ "/" ~ at))
                {
                    if (link == linkUnknown)
                    {
                        left(key, "output " ~ o.path);
                        break;
                    }
                    if (!current())
                    {
                        unverified ~= key ~ ": it changed while it was read"; // agy review 29
                        break;
                    }
                    corrupt ~= key;
                    discard(key, link, r.generation);
                    break;
                }
                bool gone;
                Stat read;
                if (!readBytes(here.value, at, bytes, read, identityMask))
                {
                    auto there = statPath(here.value, at);
                    // Gone or of another kind is corrupt; anything else (a
                    // permission on the file or a directory above it) is not.
                    if (there.hasError ? there.error.kind != ErrorKind.notFound
                            && there.error.kind != ErrorKind.notADirectory : there.value.kind == EntryKind.regular)
                    {
                        left(key, "output " ~ o.path);
                        continue;
                    }
                    gone = true;
                }
                if (gone || bytes.length != o.size || blake3(bytes) != o.digest)
                {
                    if (!current())
                    {
                        unverified ~= key ~ ": it changed while it was read"; // agy review 29
                        break;
                    }
                    corrupt ~= key;
                    discard(key, "output " ~ o.path ~ " does not match its digest", r.generation);
                    break;
                }
                // As a lookup judges it: a changed execute bit is corrupt.
                if (read.executable != o.executable)
                {
                    if (!current())
                    {
                        unverified ~= key ~ ": it changed while it was read"; // agy review 29
                        break;
                    }
                    corrupt ~= key;
                    discard(key, "output " ~ o.path ~ " changed its execute bit", r.generation);
                    break;
                }
            }
            // A generation found whole is credited only while it is still
            // the one the name holds (codex review 30, finding 4).
            if (corrupt.length + unverified.length == decidedBefore && !current())
                unverified ~= key ~ ": it changed while it was read";
        }
        return corrupt;
    }

    /**
    Removal (BGS7): moves to `trash/` every result whose record `which`
    selects, waiting for none: a result another live process leases (BGS5)
    is left, and reported in `held`. Returns the keys removed. With
    `onlyKey`, that key alone is decided, both its sides under its mark, and
    nothing is listed: no listing can miss it, and no other key's outcome is
    among this removal's problems (codex and agy review 26).
    */
    string[] remove(scope bool delegate(const ref ResultRecord) which,
        scope bool delegate(string holder) alive, out string[] held,
        scope ulong delegate(string key) word = null, string onlyKey = null)
    {
        mixin(forkCheck);
        static if (readOnly)
            return null;
        else
        {
        string[] removed;
        // What it could not do, for its caller (codex review 17, finding 17),
        // and every key's outcome (codex review 19, finding 6).
        removalProblems = null;
        removalOutcomes = null;
        void problem(string what) { removalProblems ~= what; }
        void outcome(string key, Removal what, string why = null)
        {
            removalOutcomes ~= RemovalOutcome(key, what, why);
            final switch (what)
            {
            case Removal.removed:
                removed ~= key;
                break;
            case Removal.held:
                held ~= key;
                break;
            case Removal.failed:
                problem(key ~ ": " ~ why);
                break;
            case Removal.notSelected:
            case Removal.otherFormat:
            case Removal.nothingThere:
                break;
            }
        }
        // One side of a key, read under its mark (ST21): what is there, told
        // apart from a failure to read it.
        enum Side : ubyte { absent, selected, notSelected, otherFormat, failed }
        Side judge(string source, ref ResultRecord r, string key)
        {
            if (parseRecord(source, r) && r.resultKey == key)
                return which(r) ? Side.selected : Side.notSelected;
            return otherFormat(source) ? Side.otherFormat : Side.failed;
        }
        Side publishedSide(string key, out ResultRecord r)
        {
            final switch (presence("results/" ~ key))
            {
            case Presence.absent:
                return Side.absent;
            case Presence.unknown:
                return Side.failed;
            case Presence.present:
                string source;
                return readRecord(v, "results/" ~ key ~ "/record", source, recordBytesAtMost) ? judge(source, r, key) : Side.failed;
            }
        }
        Side recordSide(string key)
        {
            string source;
            if (!readRecord(v, "records/" ~ key, source, recordBytesAtMost))
                final switch (presence("records/" ~ key))
                {
                case Presence.absent:
                    return Side.absent;
                case Presence.present:
                case Presence.unknown:
                    return Side.failed;
                }
            ResultRecord r;
            return judge(source, r, key);
        }
        // ST21: the digest record dropped inside a retirement, under the mark.
        string dropRecord(string key)
        {
            const retiring = beginRetiring();
            if (retiring is null)
                return "its digest record could not be retired";
            const dropped = dropDigestRecord(key);
            // One policy with a moved result's: removed, and the retirement
            // that did not end a problem of its own (codex review 20).
            if (!endRetiring(retiring))
                problem(key ~ ": its retirement could not end");
            return dropped ? null : "its digest record could not be removed";
        }
        // BGS7, ST21: one key, decided under its mark, to one outcome.
        void decide(string key)
        {
            if (chosenBeforeMark !is null)
                chosenBeforeMark(key);
            if (!mark(key))
                return outcome(key, Removal.failed, "it could not be marked");
            if (!gate.beginRelease())
            {
                unmark(key);
                return outcome(key, Removal.failed, "its acquisitions could not be excluded");
            }
            bool unmarked;
            string retiring;
            scope (exit)
            {
                if (!unmarked && !unmark(key))
                    problem(key ~ ": its mark could not be removed");
                gate.endRelease();
                if (retiring !is null && !endRetiring(retiring)) // ST21: after the unmark
                    problem(key ~ ": its retirement could not end");
            }
            // Marks that cannot be listed show no competing collection:
            // reported as such, not as one (codex review 20).
            final switch (marksOf(key, markNameOf(key)))
            {
            case Marks.unknown:
                return outcome(key, Removal.failed, "its marks could not be listed");
            case Marks.other:
                return outcome(key, Removal.held, "another collection marks it");
            case Marks.clear:
                break;
            }
            if (underRemovalMark !is null)
                underRemovalMark(key);
            ResultRecord r;
            const published = publishedSide(key, r);
            const recorded = recordSide(key);
            // A side that could not be read is decided first: nothing moves,
            // whatever the other side selects (codex review 20, blocker).
            if (recorded == Side.failed)
                return outcome(key, Removal.failed, published == Side.failed
                    ? "neither what is published there nor its digest record could be read"
                    : "its digest record could not be read");
            final switch (published)
            {
            case Side.selected:
                // ST19: inspected again under the mark; the retirement drops
                // `records/<key>` before the move, whatever it selects.
                bool chosen, inconclusive;
                bool stillChosen()
                {
                    ResultRecord now;
                    string again;
                    final switch (inspect(key, now, again))
                    {
                    case Inspection.valid:
                    case Inspection.condemned:
                    case Inspection.invalid:
                        chosen = now.generation.length && which(now);
                        return chosen;
                    case Inspection.inconclusive:
                        inconclusive = true;
                        return false;
                    case Inspection.wrongKind:
                    case Inspection.other:
                    case Inspection.absent:
                        return false;
                    }
                }
                final switch (trashUnleased(key, alive, () {}, true, word is null ? noWord : word(key),
                    true, null, &stillChosen, () => true, retiringOut: &retiring))
                {
                case Trashed.leased:
                    return outcome(key, Removal.held, "held");
                case Trashed.moved:
                    if (!dropStaleCondemnations(key)) // under its mark (ST24)
                        problem(key ~ ": its stale condemnations could not all be removed");
                    return outcome(key, Removal.removed);
                case Trashed.failed:
                    return outcome(key, chosen || inconclusive ? Removal.failed : Removal.notSelected,
                        chosen ? "chosen, but could not be moved"
                            : inconclusive ? "what is published there could not be inspected" : null);
                }
            case Side.failed:
                break; // its digest record still judged, as for an absent result
            case Side.absent:
            case Side.notSelected:
            case Side.otherFormat:
                break;
            }
            final switch (recorded)
            {
            case Side.selected:
                if (beforeRecordDrop !is null)
                    beforeRecordDrop(key);
                // A result found published meanwhile, or none told apart from
                // a failed look (codex review 21).
                if (published == Side.absent)
                    final switch (presence("results/" ~ key))
                    {
                    case Presence.present:
                        return outcome(key, Removal.failed, "published while it was being removed");
                    case Presence.unknown:
                        return outcome(key, Removal.failed, "whether a result was published meanwhile could not be told");
                    case Presence.absent:
                        break;
                    }
                if (const why = dropRecord(key))
                    return outcome(key, Removal.failed, why);
                // A result of another format stays published under the key:
                // the key is not removed (agy review 26).
                if (published == Side.otherFormat)
                    return outcome(key, Removal.otherFormat, "removed its digest record; what is published there "
                        ~ "is of another format and stays");
                return published == Side.failed ? outcome(key, Removal.failed,
                    "removed its digest record; what is published there could not be read")
                    : outcome(key, Removal.removed);
            case Side.failed:
                return outcome(key, Removal.failed, "its digest record could not be read");
            case Side.absent:
            case Side.notSelected:
            case Side.otherFormat:
                break;
            }
            if (published == Side.failed)
                return outcome(key, Removal.failed, "what is published there could not be read");
            if (published == Side.absent && recorded == Side.absent)
                return outcome(key, Removal.nothingThere);
            if (published == Side.otherFormat || (published == Side.absent && recorded == Side.otherFormat))
                return outcome(key, Removal.otherFormat);
            return outcome(key, Removal.notSelected);
        }
        // BGS7, ST21: `results/` listed, then `records/`, and each key of either
        // decided under its own mark (codex review 18, finding 6): a result
        // evicted between the listings is in the second; a key only a digest
        // record holds is judged by it.
        if (onlyKey !is null)
        {
            if (isValidKey(onlyKey))
                decide(onlyKey);
        }
        else
        {
        bool resultsListed, recordsListed;
        const published = names("results", resultsListed);
        if (!resultsListed && !absentDir("results"))
            problem("results/ could not be listed whole");
        const recorded = names("records", recordsListed);
        if (!recordsListed && !absentDir("records"))
            problem("records/ could not be listed whole");
        {
            bool[string] seenKey;
            foreach (k; published ~ recorded)
                if (k !in seenKey && isValidKey(k)) // a probe directory is no key (ST32)
                {
                    seenKey[k] = true;
                    decide(k);
                }
        }
        }
        // ST21: what it removed, and what it found gone, is durable before it
        // reports: `records/`, `results/` and `trash/` flushed after the last key.
        {
            auto records = v.walk("records");
            if (!flushForTrashDeletion() || (records.hasError ? !absentDir("records")
                    : !flushDir(records.value, "records/")))
            {
                note = "the removal could not flush what it changed";
                problem(note);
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
    Eviction (BGS5): while the results' output and diagnostics bytes exceed
    `resultsBound`, or the records' bytes `recordsBound`, removes the least recently used
    first, down to 90 % of the bound. A result with a live lease is skipped
    and its overshoot reported. An evicted result keeps its record under
    `records/<key>`: its outputs' digests and sizes, its status, and a copy of its
    diagnostics, checked against its record first (ST19). With
    `reclaim`, each result evicted is also removed from `trash/`, so its
    bytes are free when this returns; another evictor's entries there are
    left to it (ci CIC23's disk gate).
    */
    EvictionReport evict(ulong resultsBound, ulong recordsBound, scope bool delegate(string holder) alive,
        bool reclaim = false)
    {
        mixin(forkCheck);
        import std.algorithm.sorting : sort;

        static if (readOnly)
            return EvictionReport.init;
        else
        {
        // The mark is claimed before every scan it covers, the condemned
        // generations' first (codex review 18, finding 12): whatever grows
        // the store or condemns from now on marks it again, and a crash
        // before the scan ends leaves the claim, which the next run evicts
        // for as for the mark.
        const claim = evictionDueMarker ~ "." ~ holder;
        cast(void) v.exempt!(Exempt.signal).renameAt(evictionDueMarker, v, claim);

        // ST25: condemned generations first, whatever their recency.
        size_t condemnedLeft;
        cast(void) collectCondemned(alive, condemnedLeft);
        // A crashed evictor's claim: this scan covers it.
        foreach (name; names(""))
            if (name.startsWith(evictionDueMarker ~ ".") && name != claim
                && (isOwnerName(name[evictionDueMarker.length + 1 .. $])
                    ? !ownerRuns(name[evictionDueMarker.length + 1 .. $])
                    : alive is null || !alive(name[evictionDueMarker.length + 1 .. $])))
            {
                // ST10: a dead evictor's claim is renamed back, not removed:
                // its scan may not have covered what it was due for. One that
                // cannot be renamed back stays, a signal still (codex review
                // 18, finding 12).
                cast(void) writeV().exempt!(Exempt.signal).renameAt(name, writeV(), evictionDueMarker);
            }

        EvictionReport report;
        bool enumerated;
        string[] unmeasured;
        auto all = entries(true, enumerated, unmeasured).sort!((a, b) => a.recency < b.recency).release;
        // A listing read only in part, or a tree not measured whole, leaves
        // the store due: from the same traversal that charged the bytes
        // (codex reviews 18 and 19, finding 13).
        if (!enumerated)
        {
            report.inconclusive ~= "results/";
            foreach (k; unmeasured)
                report.inconclusive ~= "results/" ~ k ~ " (its size could not be measured)";
        }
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
                // ST19: decided again under the mark, on what is at the key
                // now. Not the generation chosen: it stays. Condemned, or an
                // output gone or changed: it moves, with no digest record.
                // Valid: its digest record is written from this reading.
                string inspected;
                bool valid, decided;
                bool chosen()
                {
                    ResultRecord now;
                    string pinnedNow;
                    // BGS5: the diagnostics its digest record copies, read
                    // whole and checked against its record first (ST19).
                    ubyte[] diagnosticsNow;
                    // A pin only for an entry chosen damaged or of another
                    // format, whose identity decides (review 25).
                    const found = inspect(e.key, now, inspected, e.damaged || e.other ? &pinnedNow : null,
                        &diagnosticsNow);
                    // An entry chosen damaged or of another format is the
                    // object listed, by its directory's identity, or none
                    // (codex review 20, on finding 4).
                    if ((e.damaged || e.other) && (!e.pinned.length || pinnedNow != e.pinned))
                    {
                        // Inconclusive when either reading had no change
                        // time, as ST19 says: the selection's too (codex
                        // review 26).
                        if (found == Inspection.inconclusive || !e.pinned.length)
                            report.inconclusive ~= e.key;
                        return false;
                    }
                    final switch (found)
                    {
                    case Inspection.valid:
                        // Another valid generation is not the one chosen.
                        if (e.other || e.damaged || now.generation != e.generation)
                            return false;
                        valid = true;
                        break;
                    case Inspection.condemned:
                    case Inspection.invalid:
                        // The object chosen, and no other: the generation
                        // chosen by its id, or, chosen damaged, one still
                        // without a readable id (codex review 19, finding 4).
                        if (e.damaged ? now.generation.length != 0 : now.generation != e.generation)
                            return false;
                        valid = false;
                        break;
                    case Inspection.wrongKind:
                        // Only an entry chosen as damaged (one with no
                        // record): a generation chosen by its id is gone.
                        if (!e.damaged)
                            return false;
                        valid = false;
                        break;
                    case Inspection.other:
                        // Chosen as one: moved with no digest record. One
                        // chosen by its record is another generation now.
                        if (!e.other)
                            return false;
                        valid = false;
                        break;
                    case Inspection.absent:
                        return false;
                    case Inspection.inconclusive:
                        report.inconclusive ~= e.key; // left, and reported
                        return false;
                    }
                    // ST21: a valid generation's digest record is written
                    // before it moves: `results/` flushed first, so the
                    // install it describes is durable, then the record and
                    // `records/`; a step that fails leaves it in place. Any
                    // other generation moves with no digest record, the
                    // key's old one removed first.
                    // BGS5: a digest record is the generation's record with
                    // a copy of its diagnostics, checked above.
                    if (valid && now.hasDiagnostics)
                    {
                        now.diagnostics = diagnosticsNow;
                        now.diagnosticsCopied = true;
                        inspected = now.text;
                    }
                    // BGA7: a digest record longer than a record file
                    // holds is one every reader refuses: a generation
                    // whose record and its copy would be longer, one the
                    // store's own publication refuses but a lower bound or
                    // a hand left, moves with none (agy review 32, finding
                    // 11).
                    if (valid && inspected.length > recordBytesAtMost)
                        valid = false;
                    if (valid && !writeDigestRecord(e.key, inspected))
                    {
                        // Chosen, but its digest record could not be
                        // settled: left, and reported (codex review 19,
                        // finding 4).
                        report.inconclusive ~= e.key ~ " (its digest record could not be written)";
                        return false;
                    }
                    decided = true;
                    return true;
                }
                void record()
                {
                }
                // BGS5: this process's own leases hold too: it may have handed
                // the result's path to a compiler or a linker that still runs.
                // Only removal and replacement pass over them (BGS7).
                string trashedName, retiring;
                scope (exit)
                    if (retiring !is null)
                        endRetiring(retiring); // ST21: after the unmark
                const moved = holdsItself(e.key) ? Trashed.leased
                    : trashUnleased(e.key, alive, &record, keep: true, trashedAs: &trashedName, decide: &chosen,
                        retires: () => !valid, retiringOut: &retiring);
                if (moved == Trashed.leased)
                    report.leased ~= e.key;
                if (moved == Trashed.failed && decided)
                    report.inconclusive ~= e.key ~ " (chosen, but could not be moved)";
                if (moved != Trashed.moved)
                    continue;
                if (!dropStaleCondemnations(e.key))
                    report.inconclusive ~= e.key ~ " (its stale condemnations could not all be removed)";
                unmark(e.key);
                if (reclaim && flushForTrashDeletion()) // ST20
                {
                    auto trash = v.walk("trash");
                    // ST22: only a tree actually removed counts as freed, and
                    // what it held, not what its record says it held.
                    if (!trash.hasError)
                    {
                        ulong bytes;
                        {
                            auto tree = trash.value.walk(trashedName ~ "/out");
                            if (!tree.hasError)
                                bytes = treeBytes(tree.value);
                            // Its diagnostics too, as they are charged
                            // (BGA7; codex review 27, finding 7).
                            auto ds = statPath(trash.value, trashedName ~ "/diagnostics");
                            if (!ds.hasError && ds.value.kind == EntryKind.regular)
                                bytes += ds.value.size;
                        }
                        if (durably(() => !removeSealed(trash.value, trashedName).hasError))
                            report.reclaimedBytes += bytes;
                    }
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
        // A count read only in part leaves the store due (codex review 20).
        // Every count, the first and each recount, carries its completeness;
        // one read only in part leaves the store due (codex reviews 20 and
        // 21, on finding 13).
        bool recordsWhole = true;
        ulong recount()
        {
            bool whole;
            const n = recordBytes(whole);
            recordsWhole = recordsWhole && whole;
            return n;
        }
        ulong records = recount();
        if (records > recordsBound)
        {
            const target = recordsBound / 10 * 9;
            pruneManifests(report.recordsDropped);
            records = recount();
            if (records > target)
            {
                report.recordsDropped += sweepProbes();
                records = recount();
            }
            size_t listsDropped;
            foreach (dir; ["preimages", "records", "manifests"])
            {
                if (records <= target)
                    break;
                if (dir == "manifests")
                {
                    pruneManifests(report.recordsDropped);
                    records = recount();
                }
                auto d = v.walk(dir);
                if (d.hasError)
                    continue;
                foreach (ref e; oldestFirst(dir))
                {
                    if (records <= target)
                        break;
                    // ST21: dropping a digest record is a retirement, made
                    // under the key's mark like any collection of it: a key
                    // another collection marks (an eviction between its
                    // digest record and its move) is left (codex review 17,
                    // finding 16).
                    string retiring;
                    bool marked;
                    scope (exit)
                        if (marked)
                            unmark(e.name);
                    if (dir == "records")
                    {
                        if (!isValidKey(e.name) || !mark(e.name))
                            continue;
                        marked = true;
                        if (markedByOthers(e.name, markNameOf(e.name)))
                            continue;
                        retiring = beginRetiring();
                        if (retiring is null)
                            continue;
                    }
                    const gone = durably(() => !d.value.unlinkAt(e.name).hasError);
                    if (retiring !is null)
                        endRetiring(retiring);
                    if (gone)
                    {
                        // Another process may have published since the count:
                        // never wrap it, count again.
                        records = e.size > records ? recount() : records - e.size;
                        ++report.recordsDropped;
                        if (dir == "manifests")
                            ++listsDropped;
                    }
                }
            }
            if (listsDropped)
            {
                report.recordsDropped += sweepProbes();
                records = recount();
            }
        }
        report.recordBytes = records;
        // BGS5: the journals of runs that ended, folded into `recency.log`.
        foldJournals();
        // A leased overshoot waits for the next eviction, and so do a
        // condemned generation it could not collect and a generation whose
        // inspection was inconclusive (codex review 17, finding 15).
        if (!recordsWhole)
            report.inconclusive ~= "the records (their size could not be measured whole)";
        // ST10: work left undone, a held or marked key's included, re-arms
        // the store; when the marker cannot be made, the claim stays, a
        // signal still (codex review 19, finding 12).
        if (report.resultBytes > resultsBound || report.recordBytes > recordsBound || condemnedLeft
            || report.inconclusive.length || report.leased.length)
        {
            if (!grew())
            {
                report.inconclusive ~= evictionDueMarker ~ " (could not be made again; the claim stays)";
                return report;
            }
        }
        cast(void) writeV().exempt!(Exempt.signal).unlinkAt(claim);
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
        bool listed; // a partial listing ages what it read
        foreach (name; listNames(d.value, listed)) // the one directory opened (agy review 26)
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
                    auto lead = parseManifestList(source);
                    // An older list's lead caches no result key: derived
                    // from it, as the prune derives it (codex review 19,
                    // finding 20).
                    if (lead.length && !lead[0].resultKey.length && isValidKey(name))
                        lead[0].resultKey = resultKey(name, lead[0]);
                    if (lead.length && lead[0].resultKey.length)
                    {
                        // ST27: the lead's recency as ST26 has it: its last
                        // use, or its publication when no use names it
                        // (codex review 18, finding 20).
                        long leadAt;
                        if (auto t = lead[0].resultKey in leasedAt)
                            leadAt = *t;
                        else
                        {
                            auto results = v.openDir("results"); // never through a link (agy review 29)
                            if (!results.hasError)
                                leadAt = publishedAt(results.value, lead[0].resultKey);
                        }
                        if (leadAt > mtime)
                            mtime = leadAt;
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
            // A listing cut short keeps what it read, `complete` false:
            // each name seen is still decided (codex review 20).
            if (more.hasError)
                return result.sort.release;
            if (!more.value)
                break;
            result ~= listing.value.front.name.idup;
        }
        complete = true;
        return result.sort.release;
    }

    // A number no other entry this store names in `staging/`, `trash/` or a
    // lease directory has used; concurrent operations draw it under a lock.
    private size_t nextStaged()
    {
        auto g = leasedLock.guard();
        return staged++;
    }

    // ST7: a new generation id, 32 hexadecimal digits from the system's
    // random source, as an owner's name is (ST2); null when there is none.
    private static string newGeneration() @safe
    {
        import sparkles.store.owners : ownerName, systemRandom;

        ubyte[16] bytes;
        return systemRandom(bytes) ? ownerName(bytes) : null;
    }

    // ST13: the journal parse cache, read and changed by concurrent
    // collections, under its own lock.
    private Mutex cacheLock;

    private enum Trashed { moved, leased, failed }

    /// The prefix of the mark a removal, replacement or eviction makes in a
    /// key's lease directory while it moves the result,
    /// `.moving-<holder>` (BGS4, BGS5).
    enum markPrefix = ".moving-";
    /// ST23: the prefix of a condemnation, `.condemned-<generation id>`.
    enum condemnedPrefix = ".condemned-";

    private string[string] markOf; // ST17: this owner's marks, by key, under `marksLock`
    private Mutex marksLock;

    // The name of this owner's mark on `key`, or null.
    private string markNameOf(string key)
    {
        auto g = marksLock.guard();
        return markOf.get(key, null);
    }
    private ulong nextMark = 1;    // ST17: the counter its marks are named by
    // The last `discard` moved its entry to `trash/`: the calling thread's.
    private ref bool lastDiscardMoved() return => results.lastDiscardMoved;
    /// Whether a lookup since this was cleared met an entry that is corrupt, or
    /// that it could not read (BGS6), as against a mark or a lease. The
    /// calling thread's.
    ref bool brokenSeen() return => results.brokenSeen;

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
        scope void delegate() beforeMove, bool keep = false, ulong word = noWord, bool held = false,
        string* trashedAs = null, scope bool delegate() decide = null, scope bool delegate() retires = null,
        size_t mine = 0, string* retiringOut = null)
    {
        bool everyone(string) => true;
        if (alive is null)
            alive = &everyone; // none is known to have ended
        // `held`: the caller (a replacement) made the mark and holds the
        // exclusion already, and ends both itself.
        if (!held && !mark(key))
            return Trashed.failed;
        if (!held && !gate.beginRelease())
        {
            unmark(key);
            return Trashed.failed;
        }
        // ST18: this owner's own holds are passed over only on the caller's
        // word that no consumer it started still uses the generation, which
        // carries the owner's hand-off count for the key read when the word
        // was given, and only while its acquisitions are excluded, from
        // before the scan until the mark goes. A hand-off since the word is a
        // consumer the word did not cover. Without a word they are holds.
        bool moved;
        scope (exit)
            if (!held)
            {
                if (!keep || !moved)
                    unmark(key);
                gate.endRelease();
            }
        if (afterMark !is null)
            afterMark(key);
        // Without a word, every hold of this owner counts but the calling
        // operation's own (`mine`: a replacement's publication holds one).
        if (word == noWord ? (mine == 0 ? holdsItself(key) : othersOfMineRely(key, mine)) : handOffsOf(key) != word)
            return Trashed.leased;
        if (leasedByOthers(key, alive))
            return Trashed.leased;
        // ST19: a collector that chose the generation by its record decides
        // again under its mark, on what is at the key now.
        if (decide !is null && !decide())
            return Trashed.failed;
        // ST21: a move that can make a manifest droppable runs inside a
        // retirement, or not at all: the retirement begins, then the key's
        // digest record goes, then the generation moves. A caller given
        // `retiringOut` ends it itself, once its whole operation (install,
        // hand-off, unmark) is over (codex review 17, finding 18).
        string retiring;
        scope (exit)
            if (retiring !is null)
            {
                // Handed to the caller on every exit, so it ends after the
                // caller's unmark (codex review 19, finding 7).
                if (retiringOut !is null)
                    *retiringOut = retiring;
                else
                    endRetiring(retiring);
            }
        if (retires !is null && retires())
        {
            retiring = beginRetiring();
            if (retiring is null)
                return Trashed.failed;
            if (!dropDigestRecord(key))
                return Trashed.failed;
        }
        if (beforeTrash !is null)
            beforeTrash(key);
        beforeMove();
        string name;
        moved = moveToTrash(key, name);
        if (moved && trashedAs !is null)
            *trashedAs = name;
        return moved ? Trashed.moved : Trashed.failed;
    }

    // ST17: makes this collection's mark on `key`, `.moving-<owner>-<n>`,
    // created exclusively under a counter value no other collection of this
    // owner uses. False when this owner already collects the key (its
    // collections of one key run one at a time) or the mark cannot be made.
    private bool mark(string key)
    {
        static if (readOnly)
            return false;
        else
        {
            // Under `marksLock` throughout: one collection of a key at a time
            // for this owner, however many threads collect.
            auto g = marksLock.guard();
            if (key in markOf)
                return false;
            foreach (attempt; 0 .. 4)
            {
                const name = text(markPrefix, holder, "-", nextMark++);
                final switch (createInLeases!(Exempt.mark)(writeV(), key, name))
                {
                    case Created.made:
                        markOf[key] = name;
                        return true;
                    case Created.exists:
                        continue;
                    case Created.failed:
                        return false;
                }
            }
            return false;
        }
    }

    // ST17: removes this collection's mark on `key`; only its maker does.
    private bool unmark(string key)
    {
        static if (readOnly)
            return true;
        else
        {
            auto g = marksLock.guard();
            auto name = key in markOf;
            if (name is null)
                return true;
            bool done = true;
            auto dir = writeV().walk("leases/" ~ key);
            if (dir.hasError || dir.value.exempt!(Exempt.mark).unlinkAt(*name).hasError)
            {
                note ~= (note.length ? "; " : "") ~ "cannot remove its mark on " ~ key
                    ~ " (a dead owner's, garbage collection takes it)";
                done = false;
            }
            markOf.remove(key);
            auto top = writeV().walk("leases");
            if (!top.hasError)
                cast(void) top.value.exempt!(Exempt.mark).rmdirAt(key); // only when nothing else is left
            return done;
        }
    }

    /*
    ST11's check: whether a live owner marks `key`, this owner's other
    collections included, but for `except`, the mark of the very operation
    that checks. A dead owner's mark is ignored and left for garbage
    collection (ST4). A lease directory that cannot be read counts as
    marked.
    */
    private bool markedByOthers(string key, string except = null) => marksOf(key, except) != Marks.clear;

    // One scan of the key's marks, with three answers: no other collection's,
    // another's, or a listing that could not be read whole (codex review 21:
    // two scans told an unreadable second apart from the first nowhere).
    private enum Marks : ubyte { clear, other, unknown }
    private Marks marksOf(string key, string except = null)
    {
        auto dir = v.walk("leases/" ~ key);
        if (dir.hasError)
            return dir.error.kind == ErrorKind.notFound ? Marks.clear : Marks.unknown;
        bool complete;
        bool marked;
        foreach (h; names("leases/" ~ key, complete))
        {
            if (!h.startsWith(markPrefix) || h == except)
                continue;
            const who = journalOwner(h[markPrefix.length .. $]);
            if (who == holder || runs(who))
                marked = true;
        }
        return marked ? Marks.other : complete ? Marks.clear : Marks.unknown;
    }

    // ST20: flushes `results/` and `trash/`, so every move into `trash/` so
    // far is durable before anything in it is deleted. False, deleting
    // nothing, when either flush fails.
    private bool flushForTrashDeletion()
    {
        foreach (dir; ["results", "trash"])
        {
            auto d = v.walk(dir);
            // A fixed directory that cannot be opened to flush is as unknown
            // as one whose flush failed: the owner stops (ST31; codex review
            // 19, finding 12).
            if (d.hasError)
            {
                stopDurable("cannot open " ~ dir ~ "/ to flush it");
                return false;
            }
            if (!flushDir(d.value, dir ~ "/"))
                return false;
        }
        return true;
    }

    // Renames `results/<key>` into `trash/` under a unique name.
    private bool moveToTrash(string key, out string trashedAs)
    {
        static if (readOnly)
            return false;
        else
        {
            if (durableStopped)
                return false; // ST31: no move
            auto results = writeV().walk("results");
            auto trash = writeV().walk("trash");
            if (results.hasError || trash.hasError)
                return false;
            trashedAs = text(key, "-", holder, "-", nextStaged());
            return durably(() => !results.value.renameAt(key, trash.value, trashedAs).hasError);
        }
    }

    /**
    ST14: ends every hold this owner has: its journals move to `ended/`,
    where they keep dating what they held until eviction folds them into
    `recency.log` (BGS5), its lease files go, and its next hold begins a new
    journal.
    */
    void releaseLeases()
    {
        mixin(forkCheck);
        endJournal();
    }

    /// Ends every lease this process holds, and its holder file, which is its
    /// journal: the layout is no longer in use by it (BGS4, BGS10).
    bool close()
    {
        // ST34 (codex review 17, finding 1): never from inside an operation
        // of this store on this thread: the owner would die while that
        // operation goes on. Refused: false, and nothing changes.
        if (guard.stillOwner && operations.insideHere())
            return false;
        // Nor from inside one of its primitives (a backend's callback during
        // its teardown): refused before any lock (codex review 21).
        if (insidePrimitive(gate31))
            return false;
        auto inProgress_ = enterOperation(); // ST36: a child forked meanwhile exits
        // ST36: a forked child's copy takes no lock (an inherited one may be
        // held) and touches nothing of the owner's.
        if (guard.inForkedChild)
        {
            static if (!readOnly)
                cast(void) owner.close(ownersDir);
            cast(void) layoutLock.close();
            return true;
        }
        // ST34: every operation in flight ends first, collections included,
        // and none starts after; the drain holds no lock (SYK9). Then one
        // teardown at a time: a second close finds the owner ended.
        if (guard.stillOwner)
            operations.closeAndDrain();
        auto closing_ = closeLock.guard();
        // ST34: the owner file goes, then the layout's lock, however the
        // journal work before them ends, a throw included (codex review 25).
        scope (exit)
            cast(void) layoutLock.close();
        static if (!readOnly)
        {
            if (!owner.usable)
            {
                // A forked child's copy (ST36), or a store closed already:
                // nothing of the owner's is touched.
                cast(void) owner.close(ownersDir);
                return true;
            }
            // What the owner's close could not do is said, never dropped
            // (codex review 26).
            scope (exit)
            {
                const ended = owner.close(ownersDir);
                if (ended != IoError.init)
                    note ~= (note.length ? "; " : "") ~ "its owner file could not be closed: " ~ ended.text;
            }
            endJournal();
            // BGS5: ended journals beyond the bound are folded now, so warm runs
            // that evict nothing do not pile them up.
            if (names("ended").length > endedJournalBound)
                foldJournals();
        }
        return true;
    }

    // ST34: one close at a time.
    private Mutex closeLock;

    // ST31: the gate every change to this store's layout passes, in
    // `sparkles.store.gated`: its handles hold the raw ones privately.
    private Gate gate31;

    /// ST31: whether this owner stopped making durable changes.
    bool durableStopped() const @trusted => gate31 !is null && gate31.stopped;

    // ST31: stops this owner's durable changes, saying why: once it
    // returns, no durable change is admitted on any thread.
    private void stopDurable(string why) @trusted
    {
        if (gate31 !is null)
            cast(void) gate31.stop(); // never from inside a primitive: `done`
        note ~= (note.length ? "; " : "") ~ why ~ ": this store makes no durable change any more (ST31)";
    }

    // ST31: `change`, its durable primitives each admitted by the gate on
    // its own (`sparkles.store.gated`); false, and not run, once stopped.
    // It holds no lock: the admission is the primitive's.
    private bool durably(scope bool delegate() change) @trusted
    {
        if (durableStopped)
            return false;
        return change();
    }

    // ST31: flushes the directory `d`; a failure stops durable changes.
    private bool flushDir(E)(ref E d, string what)
    {
        if (!d.sync().hasError)
            return true;
        stopDurable("cannot flush " ~ what);
        return false;
    }

    // ST14: releases this owner's holds and forgets what it leased, once
    // every acquisition in flight ended, and with none starting meanwhile.
    // It waits holding no lock those acquisitions need.
    private void endJournal()
    {
        if (!gate.beginRelease())
            return; // asked for from inside an acquisition: the holds stay
        scope (exit)
            gate.endRelease();
        auto g = leasedLock.guard();
        static if (!readOnly)
            holds.release(writeV());
        leased = null;
        leasedNow = null;
        relying = null;
    }

    /*
    ST13: whether another live owner's journal holds `key`, read after the
    caller marked it (BGS5): `journals/` listed, and each journal of an owner
    not judged dead read whole through one handle and parsed through the
    parse cache. A journal gone meanwhile was released; one that cannot be
    read, or a listing that cannot, counts as a hold.
    */
    private bool journalsLease(string key, scope bool delegate(string holder) alive)
    {
        bool complete;
        const all = names("journals", complete);
        if (!complete)
            return true;
        auto journals = v.walk("journals");
        if (journals.hasError)
            return true;
        foreach (j; all)
        {
            const who = journalOwner(j);
            if (who == holder || !runs(who, alive))
                continue;
            ubyte[] bytes;
            if (!readBytes(journals.value, j, bytes))
            {
                auto again = journals.value.statAt(j);
                if (again.hasError && again.error.kind == ErrorKind.notFound)
                    continue;
                return true;
            }
            bool holdsKey;
            {
                auto c = cacheLock.guard();
                holdsKey = journalCache.read(j, bytes).holds(key);
            }
            if (holdsKey)
                return true;
        }
        return false;
    }

    /*
    ST26: when each result was last used: the latest of the time
    `recency.log` holds for it, which folds record, and of the `U` lines of
    each journal, live or ended. A hold alone dates nothing.
    */
    private long[string] journalRecency()
    {
        // The journals first, then the log: a fold writes the log before it
        // removes the journals, so each time is seen in one or the other.
        long[string] at;
        foreach (dir; ["journals", "ended"])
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
                foreach (k, used; journalUses(name, bytes))
                    if (auto t = k in at)
                    {
                        if (used > *t)
                            *t = used;
                    }
                    else
                        at[k] = used;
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
        string whole;
        if (!readAll(v, recencyLog, whole))
            return at;
        // ST35: a log cut short reads as absent.
        const source = recordBody(whole);
        if (source is null)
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
                foreach (k, used; journalUses(name, bytes))
                    if (auto t = k in at)
                    {
                        if (used > *t)
                            *t = used;
                    }
                    else
                        at[k] = used;
            }
            // A result leaves the log only once it is known gone.
            auto results = v.openDir("results"); // never through a link (agy review 29)
            if (results.hasError)
                return;
            string log;
            foreach (k, t; at)
            {
                auto st = results.value.statAt(k);
                if (!st.hasError || st.error.kind != ErrorKind.notFound)
                    log ~= text(t, " ", k, "\n");
            }
            if (!stagedWrite(writeV(), recencyLog, wholeRecord(log))) // ST35
                return;
            foreach (name; folded)
                cast(void) ended.value.exempt!(Exempt.journal).unlinkAt(name);
        }
    }


    private const(ResultRecord)* failed(string why)
    {
        note ~= (note.length ? "; " : "") ~ why; // after the lease a replacement waits for
        return null;
    }

    /*
    ST23: condemns in place the generation at `key` found corrupt, `gen` its
    id, or null when it has none that can be read (`.condemned-unidentified`).
    The caller holds the key from before the reading that found it. The
    generation is refused by this process from now on, before anything is
    reported, and named by `leases/<key>/.condemned-<gen>`, flushed with
    `leases/<key>/` and `leases/`; it is never moved here (collectors move
    it, ST25). A read-only store reports and writes nothing. Returns null:
    the lookup misses.
    */
    private ResultRecord* discard(string key, string why, string gen)
    {
        unsettled = true;
        brokenSeen = true;
        if (gen.length)
            refuse(refusalScope, key, gen);
        note = "corrupt result " ~ key ~ ": " ~ why;
        discarded ~= note;
        lastDiscardMoved = false;
        static if (!readOnly)
        {
            const name = condemnedPrefix ~ (gen.length ? gen : "unidentified");
            if (durableStopped)
            {
                // ST31: no condemnation; this process still refuses it (ST24).
                discarded[$ - 1] = note = note ~ "; it could not be condemned";
                return null;
            }
            // ST23: the condemnation, then its directories, flushed (codex
            // review 17, finding 18).
            if (!durably(() => createInLeases!(Exempt.none)(writeV(), key, name) != Created.failed) || !flushFile("leases/" ~ key, name)
                || !flushLeases(key))
                discarded[$ - 1] = note = note ~ "; it could not be condemned";
            // ST25: the next eviction collects it (codex review 17, finding 15).
            grew();
        }
        return null;
    }

    /*
    ST25: collects every condemned generation nobody holds, before anything
    else a collection does, and removes stale condemnations (ST24). Each key
    with a condemnation is taken under this collection's mark and inspected
    there (ST19): absent, its condemnations are stale; another format, it is
    left; a generation no condemnation names (an `unidentified` one names
    only a generation without an id), its condemnations are stale; one a
    condemnation names moves by ST17's scan, which a hold of any owner,
    this one's included, stops. A stale condemnation, and the condemnation
    of a generation moved, goes only once `results/` and `trash/` are
    flushed, and before the mark. Returns how many generations moved.
    */
    private size_t collectCondemned(scope bool delegate(string holder) alive)
    {
        size_t left;
        return collectCondemned(alive, left);
    }

    // ditto; `left`: the condemned generations it could not collect, which
    // the next eviction tries again (codex review 17, finding 15).
    private size_t collectCondemned(scope bool delegate(string holder) alive, out size_t left)
    {
        static if (readOnly)
            return 0;
        else
        {
        import std.algorithm.iteration : filter;

        size_t moved;
        // A listing read only in part, or a mark not made, leaves work for
        // the next eviction (codex review 18, finding 12).
        bool keysListed;
        const keys = names("leases", keysListed);
        if (!keysListed && !absentDir("leases"))
            ++left;
        foreach (key; keys)
        {
            if (!isValidKey(key))
                continue;
            bool listed;
            const condemnations = names("leases/" ~ key, listed).filter!(n => n.startsWith(condemnedPrefix)).array;
            if (!listed && !absentDir("leases/" ~ key))
            {
                ++left;
                continue;
            }
            if (!condemnations.length)
                continue;
            if (!mark(key))
            {
                ++left;
                continue;
            }
            string retiring;
            scope (exit)
                if (retiring !is null)
                    endRetiring(retiring); // ST21: after the unmark
            scope (exit)
                unmark(key);
            // ST19: one typed inspection (codex review 17, finding 13).
            ResultRecord r;
            string source;
            const found = inspect(key, r, source);
            const gen = r.generation;
            const name = condemnedPrefix ~ (gen.length ? gen : "unidentified");
            // Each failure counts as work left, so the store stays due
            // (codex review 19, finding 12).
            void removeCondemnations(bool delegate(string) which)
            {
                if (durableStopped || !flushForTrashDeletion())
                {
                    ++left; // ST31: none removed once stopped
                    return;
                }
                auto dir = v.walk("leases/" ~ key);
                if (dir.hasError)
                {
                    ++left;
                    return;
                }
                bool all = true;
                foreach (c; condemnations)
                    if (which(c))
                        all = durably(() => !dir.value.unlinkAt(c).hasError) && all;
                if (!flushLeases(key) || !all)
                    ++left;
            }
            final switch (found)
            {
            case Inspection.absent:
                removeCondemnations((string) => true);
                continue;
            case Inspection.other: // ST19: a format this build does not know is left
                continue;
            case Inspection.inconclusive: // left, as nothing about it is known
                ++left;
                continue;
            case Inspection.valid:
                // No condemnation names it: each names another generation,
                // or only an id-less one while this one has an id (ST24).
                removeCondemnations((string) => true);
                continue;
            case Inspection.condemned:
                break;
            case Inspection.invalid:
            case Inspection.wrongKind:
                // Moved only on a condemnation naming it: its id, or
                // `unidentified` when it has none. Condemnations of other
                // ids are stale once its own id is known.
                if (!condemnations.canFind(name))
                {
                    if (gen.length)
                        removeCondemnations((string) => true);
                    continue;
                }
                break;
            }
            // ST17, ST19: moved only if it is still the generation inspected.
            bool same()
            {
                ResultRecord again;
                string s;
                return inspect(key, again, s) == found && again.generation == gen; // ST21: record inside the retirement
            }
            const how = trashUnleased(key, alive, () {}, true, noWord, held: true, decide: &same, retires: () => true,
                retiringOut: &retiring);
            if (how != Trashed.moved)
            {
                ++left;
                continue;
            }
            ++moved;
            // Every condemnation of the key is stale once it is found absent,
            // the others' too, by the one cleanup (codex reviews 19 and 20).
            if (!dropStaleCondemnations(key))
                ++left;
        }
        return moved;
        }
    }

    // Whether `leases/<key>/` exists and cannot be listed whole.
    private bool marksUnreadable(string key)
    {
        bool complete;
        cast(void) names("leases/" ~ key, complete);
        return !complete && !absentDir("leases/" ~ key);
    }

    // ST24: once a collection moved the generation at `key`, under its mark,
    // every condemnation of the key is stale: they go before the mark, once
    // `results/` and `trash/` are flushed (codex review 17, finding 15).
    // The one cleanup every collector runs after its move (codex review 20,
    // on finding 12): true once nothing stale is left; false, the caller
    // keeping the store due, when the key is not found absent, a listing
    // is partial, or a removal or flush fails.
    private bool dropStaleCondemnations(string key)
    {
        static if (readOnly)
            return false;
        else
        {
            if (durableStopped)
                return false; // ST31: no condemnation removed
            // ST24: inspected, and found absent, before any goes (codex
            // review 18, finding 12): not inferred from the move alone, and
            // by ST19's inspection, whose `absent` needs `results/` itself
            // opened (codex review 21, on finding 12).
            {
                ResultRecord gone;
                string source;
                if (inspect(key, gone, source) != Inspection.absent)
                    return false;
            }
            auto dir = writeV().walk("leases/" ~ key);
            if (dir.hasError)
                return dir.error.kind == ErrorKind.notFound;
            bool complete;
            const all = names("leases/" ~ key, complete);
            if (!all.canFind!(c => c.startsWith(condemnedPrefix)))
                return complete;
            if (!flushForTrashDeletion())
                return false;
            bool removed = true;
            foreach (c; all)
                if (c.startsWith(condemnedPrefix))
                    removed = !dir.value.unlinkAt(c).hasError && removed;
            return flushLeases(key) && removed && complete;
        }
    }

    // Whether `dir` beneath the layout does not exist.
    private bool absentDir(string dir)
    {
        // By the name's own no-follow stat: a dangling link there is no
        // absence (agy review 29). A nested name's parents are opened one
        // at a time without following a link; a parent proven absent makes
        // the name absent (codex and agy review 30).
        import std.string : lastIndexOf;

        const slash = dir.lastIndexOf('/');
        if (slash < 0)
        {
            auto d = v.statAt(dir);
            return d.hasError && d.error.kind == ErrorKind.notFound;
        }
        if (absentDir(dir[0 .. slash]))
            return true;
        auto parent = v.walk(dir[0 .. slash]); // without a link, at any depth (agy review 31)
        if (parent.hasError)
            return false;
        auto d = parent.value.statAt(dir[slash + 1 .. $]);
        return d.hasError && d.error.kind == ErrorKind.notFound;
    }

    // ST19: what an inspection found at `results/<key>`.
    private enum Inspection { valid, condemned, invalid, wrongKind, other, absent, inconclusive }

    /*
    ST19: one inspection of the generation at `key`, which every collector
    makes under its mark and judges by its own policy (codex review 17,
    finding 13): a borrow's steps, each output's type, size and execute bit
    against the record, reporting what it found. A generation this process
    refused counts as condemned. `r` and `source` are its record when one
    parsed as this key's; `r.generation` is empty otherwise. With
    `diagnostics`, the generation's diagnostics are read whole and checked
    against the record's size and digest, and kept there (BGS5).
    */
    private Inspection inspect(string key, out ResultRecord r, out string source, string* pinned = null,
        ubyte[]* diagnostics = null)
    {
        const at = "results/" ~ key;
        // ST19: `absent` only under an opened `results/`; a missing or
        // unreadable parent observes nothing of the key (codex review 20, on
        // finding 4).
        auto parent = v.walk("results");
        if (parent.hasError)
            return Inspection.inconclusive;
        auto st = parent.value.statAt(key, identityMask);
        if (st.hasError)
            return st.error.kind == ErrorKind.notFound ? Inspection.absent : Inspection.inconclusive;
        if (!st.value.hasIdentity)
            return Inspection.inconclusive;
        // A pin names a change time, as selection's do: an entry without one
        // cannot be pinned, and is not moved (codex review 24, on review 23).
        if (pinned !is null && !st.value.hasCtime)
            return Inspection.inconclusive;
        const ulong[2] seen = [st.value.device, st.value.inode];
        if (pinned !is null)
            *pinned = pinnedName(seen, st.value.ctimeNs);
        if (st.value.kind != EntryKind.directory)
        {
            // Pinned: the key must still name the entry stat-ed (ST16).
            auto again = statPath(v, at, identityMask);
            return !again.hasError && again.value.hasIdentity && again.value.device == seen[0]
                && again.value.inode == seen[1] && again.value.kind != EntryKind.directory
                ? Inspection.wrongKind : Inspection.inconclusive;
        }
        auto here = v.walk(at);
        if (here.hasError)
            return Inspection.inconclusive;
        {
            auto id = here.value.stat(StatMask.identity);
            if (id.hasError || !id.value.hasIdentity || id.value.device != seen[0] || id.value.inode != seen[1])
                return Inspection.inconclusive;
        }
        // ST19 (codex review 19, finding 4): a provisional outcome, then the
        // condemnations, then the key still naming the directory pinned,
        // for every outcome that decides anything.
        Inspection judge()
        {
        {
            auto rs = statPath(here.value, "record");
            if (rs.hasError)
                return rs.error.kind == ErrorKind.notFound ? Inspection.invalid : Inspection.inconclusive;
            if (rs.value.kind != EntryKind.regular)
                return Inspection.invalid;
        }
        if (!readRecord(here.value, "record", source, recordBytesAtMost))
            return Inspection.inconclusive;
        if (!parseRecord(source, r) || r.resultKey != key)
        {
            const other = otherFormat(source);
            r = ResultRecord.init;
            return other ? Inspection.other : Inspection.invalid;
        }
        if (isRefused(refusalScope, key, r.generation))
            return Inspection.condemned;
        // BGA7: the diagnostics the record names, present with their size; an
        // eviction, which copies them, reads them whole and checks their
        // digest too (BGS5, ST19): one it cannot read is inconclusive.
        if (r.diagnosticsCopied)
            return Inspection.invalid;
        // Read through their end, an empty file too, by every inspection, not
        // only an eviction's (codex review 27, finding 6).
        if (r.hasDiagnostics)
        {
            ubyte[] bytes;
            Stat read;
            final switch (readDiagnostics(here.value, r, bytes, read))
            {
                case DiagnosticsRead.whole:
                    break;
                case DiagnosticsRead.missing:
                case DiagnosticsRead.wrongKind:
                case DiagnosticsRead.mismatch:
                    return Inspection.invalid;
                case DiagnosticsRead.unreadable:
                    return Inspection.inconclusive;
            }
            if (diagnostics !is null)
                *diagnostics = bytes;
        }
        // A lookup's checks, in its order: no component of an output's path
        // is a link (BGF4), whatever the root's policy would follow (codex
        // review 18, finding 4).
        if (const link = linkIn(at ~ "/out"))
            return link == linkUnknown ? Inspection.inconclusive : Inspection.invalid;
        auto out_ = here.value.walk("out");
        if (out_.hasError)
            return out_.error.kind == ErrorKind.notFound || out_.error.kind == ErrorKind.notADirectory
                ? Inspection.invalid : Inspection.inconclusive;
        foreach (ref o; r.outputs)
        {
            if (const link = linkIn(at ~ "/out/" ~ o.path))
                return link == linkUnknown ? Inspection.inconclusive : Inspection.invalid;
            auto os = statPath(out_.value, o.path, identityMask);
            if (os.hasError)
                return os.error.kind == ErrorKind.notFound || os.error.kind == ErrorKind.notADirectory
                    ? Inspection.invalid : Inspection.inconclusive;
            if (os.value.kind != EntryKind.regular || os.value.size != o.size || os.value.executable != o.executable)
                return Inspection.invalid;
        }
        return Inspection.valid;
        }
        auto found = judge();
        if (found == Inspection.inconclusive)
            return found;
        // Last, as a lookup ends (ST16): the condemnations, listed after the
        // outputs were judged, a condemnation outranking what they showed;
        // then the key still naming the directory pinned at the start.
        if (found != Inspection.other)
            final switch (condemnedState(key, r.generation))
            {
            case Condemned.yes:
                found = Inspection.condemned;
                break;
            case Condemned.unknown:
                return Inspection.inconclusive;
            case Condemned.no:
                break;
            }
        {
            auto again = statPath(v, at, StatMask.identity);
            if (again.hasError || !again.value.hasIdentity || again.value.device != seen[0]
                || again.value.inode != seen[1])
                return Inspection.inconclusive;
        }
        return found;
    }

    // ST31: whether `dir` is the layout or one of its fixed directories, by
    // identity; one that cannot be stat-ed counts as one.
    private bool oneOfTheLayouts(P)(ref P dir)
    {
        auto id = dir.stat(identityMask);
        if (id.hasError || !id.value.hasIdentity)
            return true;
        bool same(const ref Stat s) => s.hasIdentity && s.device == id.value.device && s.inode == id.value.inode;
        {
            auto top = v.stat(identityMask);
            if (top.hasError || same(top.value))
                return true;
        }
        foreach (sub; protocolDirs ~ "owners")
        {
            auto st = v.statAt(sub, identityMask);
            // A fixed directory that cannot be stat-ed (but is absent) is
            // no proof the caller's is another: refused (codex review 23).
            if (st.hasError ? st.error.kind != ErrorKind.notFound : !st.value.hasIdentity || same(st.value))
                return true;
        }
        return false;
    }

    // ST16: `key`'s no-follow stat at an opened `results/`. Only the key's
    // own `notFound` is its absence: `results/` that cannot be opened, for
    // any reason, is an unknown, never an absent key (codex review 23).
    private auto keyStat(string key, StatMask mask)
    {
        auto parent = v.walk("results");
        if (parent.hasError)
        {
            return ioErr!Stat(ErrorKind.other, OpKind.openAt, parent.error.code, IoErrorStage.completion,
                "results/ cannot be opened");
        }
        return parent.value.statAt(key, mask);
    }

    // Whether anything is at `results/<key>`: a generation whose record is
    // missing or broken included, which a replacement moves (ST18).
    // Absence is decided at an opened `results/`: a parent that cannot be
    // opened, `notFound` included, says nothing of the key, and the
    // replacement then inspects it (ST19) instead of settling a digest
    // record alone (codex review 22).
    private bool occupied(string key)
    {
        auto parent = v.walk("results");
        if (parent.hasError)
            return true;
        auto at = parent.value.statAt(key);
        return !at.hasError || at.error.kind != ErrorKind.notFound;
    }

    // ST24: whether `leases/<key>/` holds a condemnation naming `gen`; an
    // unreadable listing counts as one.
    private enum Condemned { no, yes, unknown }

    // ST23: whether a condemnation names `gen` at `key`: `unknown` when
    // `leases/<key>/` cannot be listed whole.
    private Condemned condemnedState(string key, string gen)
    {
        auto dir = v.walk("leases/" ~ key);
        if (dir.hasError)
            return dir.error.kind == ErrorKind.notFound ? Condemned.no : Condemned.unknown;
        bool complete;
        const all = names("leases/" ~ key, complete);
        // A generation with no readable id is named `unidentified`, as its
        // condemnation is written (codex review 20, on finding 4).
        return !complete ? Condemned.unknown
            : all.canFind(condemnedPrefix ~ (gen.length ? gen : "unidentified")) ? Condemned.yes : Condemned.no;
    }

    private bool condemned(string key, string gen)
    {
        auto dir = v.walk("leases/" ~ key);
        if (dir.hasError)
            return dir.error.kind != ErrorKind.notFound;
        bool complete;
        const all = names("leases/" ~ key, complete);
        return !complete || all.canFind(condemnedPrefix ~ gen);
    }

    // Flushes the regular file `name` in `dir`; an existing one only.
    private bool flushFile(string dir, string name)
    {
        static if (readOnly)
            return false;
        else
        {
            auto d = writeV().walk(dir);
            if (d.hasError)
                return false;
            auto f = d.value.exempt!(Exempt.flush).openFile!(OpenMode(Access.write, Disposition.existing))(name);
            return !f.hasError && !f.value.sync().hasError;
        }
    }

    // ST23: flushes `leases/<key>/` and `leases/`, so a condemnation made in
    // them, and the directory it is in, are durable.
    private bool flushLeases(string key)
    {
        auto dir = v.walk("leases/" ~ key);
        auto top = v.walk("leases");
        return !dir.hasError && flushDir(dir.value, "leases/" ~ key) && !top.hasError && flushDir(top.value, "leases/");
    }

    // BGS2, BGS6: publishes the staging entry `stage` as `results/<key>`, never
    // in place of an entry there, an empty directory included: a rename
    // that cannot refuse to replace (a backend or file system without one)
    // goes ahead only while the key has no entry, which leaves a window a
    // no-replace rename closes.
    private bool install(S, R)(ref S staging, string stage, ref R results, string key)
    {
        // ST7: only a no-replace rename publishes; a backend without one
        // publishes nothing (codex review 17, finding 14).
        return durably(() => !staging.renameNoReplaceAt(stage, results, key).hasError);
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
    // ST28: a layout of version 8 or later with a lock file is in use exactly
    // while a process, this one included, holds that lock; its holders are
    // owners, whose names `alive` cannot judge. An older layout's processes take
    // no lock, so a lock file beside it says nothing.
    uint n;
    if (parseLayoutName(name, n) && n >= firstLockedLayout)
    {
        auto lockFile = top.openFile!(OpenMode(Access.read))(name ~ ".lock");
        if (!lockFile.hasError)
            return lockFile.value.lock(LockKind.exclusive, false).hasError;
        if (lockFile.error.kind != ErrorKind.notFound)
            return true;
    }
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
    long idleNs = defaultLayoutIdleNs, bool force = false, string owner = null, bool unlockedToo = false,
    string[]* notRestored = null)
{
    import core.atomic : atomicOp;
    import std.process : thisProcessID;
    import sparkles.store.layout : deleteAside, SetAside, setAside;

    // ST28: the asides this process makes are numbered apart.
    static shared ulong asides;
    const who = owner.length ? owner : text("p", thisProcessID);

    // What a collection that ended set aside and never removed.
    bool listed;
    foreach (name; listNames(top, listed))
    {
        import std.string : lastIndexOf;

        if (!name.startsWith(".collecting-"))
            continue;
        // ST28: an aside of a layout with a lock is unreachable once made,
        // so any collector deletes it.
        if (asideOfLockedLayout(name))
        {
            cast(void) deleteAside(top, name);
            continue;
        }
        // ST29: an older layout's aside, only on a person's request.
        if (!unlockedToo)
            continue;
        const by = name[name.lastIndexOf('-') + 1 .. $];
        if (by != text(thisProcessID) && alive !is null && !alive(by) && !layoutInUse(top, name, alive))
            cast(void) removeSealed!(Exempt.layout)(top, name);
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
        if (top.exempt!(Exempt.layout).openFile!mode(probe).hasError)
            return null;
        auto st = top.statAt(probe, StatMask.mtime);
        cast(void) top.exempt!(Exempt.layout).unlinkAt(probe);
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
        // ST28: a layout of version 8 or later has a lock, and is set aside
        // under its exclusive lock, deciding again while it holds it; it is
        // judged by its version, so a lock that cannot be looked up never
        // sends it down the path without one (codex review 17, finding 23).
        if (l.version_ >= firstLockedLayout)
        {
            if (top.statAt(l.name ~ ".lock").hasError)
                continue; // no lock to take: left, as a live one could hold it
            string aside;
            const how = setAside(top, l.version_, who, atomicOp!"+="(asides, 1),
                () => !recent(lastUseOf(top, l.name)), aside);
            if (how == SetAside.setAside && deleteAside(top, aside))
                removed ~= l.name;
            continue;
        }
        // ST29: a layout without one, only on a person's request.
        if (!unlockedToo)
            continue;
        // Aside first, then the holders and the last use again: a run that
        // opened it before the rename made its holder file or wrote its
        // clock probe there, and one after makes a new directory.
        const aside = text(".collecting-", l.name, "-", thisProcessID);
        if (top.exempt!(Exempt.layout).renameAt(l.name, top, aside).hasError)
            continue;
        if (layoutInUse(top, aside, alive) || recent(lastUseOf(top, aside)))
        {
            // Put back; one that cannot be is reported, as its users lost it.
            if (top.exempt!(Exempt.layout).renameAt(aside, top, l.name).hasError && notRestored !is null)
                *notRestored ~= l.name;
            continue;
        }
        if (!removeSealed!(Exempt.layout)(top, aside).hasError)
            removed ~= l.name;
    }
    return removed;
}

/// ST29: the layouts beneath `top` that no run collects on its own, having no
/// layout lock, unused for `idleNs` and held by no live process: a run names
/// them to its reader, whose request alone removes them.
string[] idleUnlockedLayouts(D)(ref D top, scope bool delegate(string holder) alive, long idleNs)
{
    import std.datetime.systime : Clock, unixTimeToStdTime;

    const now = (Clock.currStdTime - unixTimeToStdTime(0)) * 100;
    string[] idle;
    foreach (ref l; layouts(top, alive, false, firstLockedLayout))
        if (!l.live && l.lastUsedNs && now - l.lastUsedNs >= idleNs)
            idle ~= l.name;
    return idle;
}

// ST28: the first layout with a layout lock.
private enum uint firstLockedLayout = 8;

// Whether `name` is the aside of a layout of version 8 or later
// (`.collecting-v<N>-<owner>-<n>`), which has a layout lock (ST28).
private bool asideOfLockedLayout(scope const(char)[] name) @safe pure nothrow @nogc
{
    enum prefix = ".collecting-v";
    if (name.length <= prefix.length || name[0 .. prefix.length] != prefix)
        return false;
    uint n;
    size_t i = prefix.length;
    for (; i < name.length && name[i] >= '0' && name[i] <= '9'; ++i)
        n = n * 10 + (name[i] - '0');
    return i > prefix.length && i < name.length && name[i] == '-' && n >= firstLockedLayout;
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

// The bytes of the regular files beneath `dir`, through no link;
// `complete` whether every listing, stat and walk beneath it succeeded
// (codex review 19, finding 13).
private ulong treeBytes(E)(ref E dir)
{
    bool complete; // a report's size, where a partial one is all there is
    return treeBytes(dir, complete);
}

/// ditto
private ulong treeBytes(E)(ref E dir, out bool complete)
{
    ulong n;
    bool listed;
    const names = listNames(dir, listed);
    complete = listed;
    foreach (name; names)
    {
        auto st = dir.statAt(name);
        if (st.hasError)
        {
            complete = false;
            continue;
        }
        if (st.value.kind == EntryKind.regular)
            n += st.value.size;
        else if (st.value.kind == EntryKind.directory)
        {
            auto sub = dir.walk(name);
            bool whole;
            if (!sub.hasError)
                n += treeBytes(sub.value, whole);
            if (sub.hasError || !whole)
                complete = false;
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

/// BGA7: the BLAKE3 digest of no bytes: an empty stream's.
enum ubyte[32] emptyDigest = [0xaf, 0x13, 0x49, 0xb9, 0xf5, 0xf9, 0xa1, 0xa6, 0xa0, 0x40, 0x4d, 0xea, 0x36, 0xdc,
    0xc9, 0x49, 0x9b, 0xcb, 0x25, 0xc9, 0xad, 0xc1, 0x12, 0xb7, 0xcc, 0x9a, 0x93, 0xca, 0xe4, 0x1f, 0x32, 0x62];

///
@("store.BGA7.emptyDigest")
@safe pure nothrow @nogc unittest
{
    import sparkles.base.hash.blake3 : blake3;

    assert(blake3(cast(const(ubyte)[]) null) == emptyDigest);
    assert(ResultRecord.init.diagnosticsDigest == emptyDigest);
}

// BGS5: any number of bytes as lowercase hexadecimal, a digest record's
// copy of diagnostics.
private string hexBytes(scope const(ubyte)[] bytes) @safe pure nothrow => bytes.length ? hexOf(bytes) : "";

// ditto, back; false for text that is not.
private bool parseHexBytes(scope const(char)[] s, out ubyte[] bytes) @safe pure nothrow
{
    static int nibble(char c) @safe pure nothrow @nogc
        => c >= '0' && c <= '9' ? c - '0' : c >= 'a' && c <= 'f' ? c - 'a' + 10 : -1;

    if (s.length % 2)
        return false;
    bytes = new ubyte[s.length / 2];
    foreach (i, ref b; bytes)
    {
        const hi = nibble(s[2 * i]), lo = nibble(s[2 * i + 1]);
        if (hi < 0 || lo < 0)
            return false;
        b = cast(ubyte)(hi << 4 | lo);
    }
    return true;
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

/**
BGA7, ST16: reads the record file at `path` beneath `dir` as `readAll`
does, but no more of it than `atMost` (`maxRecordBytes`) and one byte
over: a longer file reads as `""`, which is no record, so a damaged record
far longer is found without holding it (codex review 30, finding 6; agy
review 30, finding 7). A longer whole record of another format, whose
bytes are streamed through its digest without being held, reads as
another format's (agy review 31, finding 5), whatever `atMost` is, though
its stand-in be longer (agy review 32, finding 11).
*/
bool readRecord(D)(ref D dir, scope const(char)[] path, out string text_, ulong atMost = maxRecordBytes)
{
    ubyte[] bytes;
    Stat ignored;
    bool standIn;
    if (!readBytes(dir, path, bytes, ignored, StatMask.basic, atMost, true, &standIn))
        return false;
    text_ = bytes.length > atMost && !standIn ? "" : (() @trusted => cast(string) bytes)();
    return true;
}

/// Reads the whole file at the `/`-separated `path` beneath `dir`, as bytes.
bool readBytes(D)(ref D dir, scope const(char)[] path, out ubyte[] bytes)
{
    Stat ignored;
    return readBytes(dir, path, bytes, ignored, StatMask.basic);
}

/// ditto, with `identity` the open file's metadata under `mask`: what was
/// read, whatever replaced the name since. No more than `atMost` bytes and
/// one over are read or held: a longer file reads as that much, so a
/// caller that knows the length it wants sees it differ, having allocated
/// no more (codex review 29, finding 5). A longer record file (`record`)
/// that is a whole record of another format reads as its stand-in
/// (`longerRecord`), and `standIn` says so, so no caller takes the stand-in
/// for a longer file by its length (agy review 32, finding 11).
bool readBytes(D)(ref D dir, scope const(char)[] path, out ubyte[] bytes, out Stat identity, StatMask mask,
    ulong atMost = ulong.max, bool record = false, bool* standIn = null)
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
        const size_t cap = atMost >= size_t.max / 2 ? size_t.max / 2 : cast(size_t) atMost + 1;
        size_t want = st.hasError || st.value.size >= size_t.max / 2 ? initial : cast(size_t) st.value.size + 1;
        ubyte[] buffer = fresh(want < cap ? want : cap);
        size_t n;
        for (;;)
        {
            if (n == buffer.length)
            {
                if (n >= cap)
                    break; // longer than `atMost`: read as `atMost + 1` bytes
                if (buffer.length > size_t.max / 2)
                    return false;
                auto grown = fresh(buffer.length * 2 < cap ? buffer.length * 2 : cap);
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
        if (record && n >= cap && atMost < size_t.max / 2)
        {
            bool failed;
            const whole = longerRecord(file.value, buffer[0 .. n], failed);
            if (failed)
                return false;
            if (whole !is null)
            {
                bytes = cast(ubyte[]) whole.dup;
                if (standIn !is null)
                    *standIn = true;
                return true;
            }
        }
        bytes = buffer[0 .. n];
        return true;
    }
    if (slash == 0)
        return from(dir, path);
    auto sub = dir.walk(path[0 .. slash - 1]);
    return !sub.hasError && from(sub.value, path[slash .. $]);
}

/*
BGA7, ST16: a record file longer than a record of this format holds, read
as far as `prefix` from `file`, which is open past it (agy review 31,
finding 5). A file whose version line names another format, and whose
`end` line is the digest of every byte before it (ST35), is a whole record
of that format, which no bound of this format's limits: it reads as the
whole record of that version line alone, which every reader judges as it
would the file, another format, nothing else in it judged. Its bytes are
streamed through the digest, never held, its version line included: read
by the grammar every reader reads one by (`VersionLine`), however much of
it `prefix` holds, so a bound shorter than the line leaves it no less a
record of another format (codex review 33, finding 14; agy review 33,
finding 17). A version line of more digits than are held stands in as
the first of them, which name another format too. Any other file reads as
`null`: one naming this format or no format is damaged. `failed`: a read
failed, and nothing is known of the file.
*/
private string longerRecord(F)(ref F file, scope const(ubyte)[] prefix, out bool failed)
{
    import sparkles.base.hash.blake3 : Blake3;

    VersionLine line;
    // Whether the version line is known to name no format, or this one's.
    bool damaged() => line.state == VersionLine.State.none || line.ours;
    line.put(prefix);
    if (damaged)
        return null;
    // The last `tail` bytes seen are held back from the digest: at the end
    // they are the `end` line, after the body's own last line feed.
    enum size_t tail = "end \n".length + 64;
    Blake3 hasher;
    ubyte[tail] kept;
    size_t held;
    ubyte lastHashed;
    bool hashedAny;
    void feed(scope const(ubyte)[] b)
    {
        if (held + b.length <= tail)
        {
            kept[held .. held + b.length] = b[];
            held += b.length;
            return;
        }
        const out_ = held + b.length - tail; // from the front of `kept ~ b`
        if (out_ <= held)
        {
            hasher.put(kept[0 .. out_]);
            lastHashed = kept[out_ - 1];
            ubyte[tail] next;
            next[0 .. held - out_] = kept[out_ .. held];
            next[held - out_ .. $] = b[];
            kept = next;
        }
        else
        {
            hasher.put(kept[0 .. held]);
            hasher.put(b[0 .. out_ - held]);
            lastHashed = b[out_ - held - 1];
            kept[] = b[$ - tail .. $];
        }
        held = tail;
        hashedAny = true;
    }
    feed(prefix);
    ubyte[64 * 1024] buffer;
    for (;;)
    {
        auto r = file.read(buffer[]);
        if (r.hasError)
        {
            failed = true;
            return null;
        }
        if (r.value == 0)
            break;
        line.put(buffer[0 .. r.value]);
        if (damaged)
            return null;
        feed(buffer[0 .. r.value]);
    }
    if (line.state != VersionLine.State.named)
        return null; // it ended within its first line
    const last = (() @trusted => cast(const(char)[]) kept[])();
    if (held != tail || !hashedAny || lastHashed != '\n' || last[0 .. 4] != "end " || last[$ - 1] != '\n'
        || last[4 .. $ - 1] != hexOf(hasher.finish()))
        return null;
    return wholeRecord(VersionLine.prefix ~ line.held.idup ~ "\n");
}

// BGA7: what reading a generation's `diagnostics` found.
package enum DiagnosticsRead : ubyte
{
    whole,      /// read through its end, of the size and digest recorded
    missing,    /// no such name (or a component above it is no directory)
    wrongKind,  /// no regular file
    mismatch,   /// another size or digest than the record names
    unreadable, /// a stat, open or read failed: nothing is known of them
}

/*
BGA7: the one reader of a generation's diagnostics, for a lookup, a
borrow, an inspection and verification alike (codex review 27, finding 6):
stat-ed without following a link, then read through their end, an empty file
too, so a read failure is never taken for an empty stream; but never past
the size their record names and one byte more, so a file longer than that
is a mismatch, found without holding it (codex review 29, finding 5). A
name missing or of another kind is told apart from a
read that failed. `bytes` holds them when `whole` (non-null, even empty);
`read` the open file's metadata under `mask`.
*/
package DiagnosticsRead readDiagnostics(D)(ref D here, const ref ResultRecord r, out ubyte[] bytes, out Stat read,
    StatMask mask = StatMask.basic)
{
    import sparkles.base.hash.blake3 : blake3;

    DiagnosticsRead named()
    {
        auto st = statPath(here, "diagnostics", mask);
        if (st.hasError)
            return st.error.kind == ErrorKind.notFound || st.error.kind == ErrorKind.notADirectory
                ? DiagnosticsRead.missing : DiagnosticsRead.unreadable;
        return st.value.kind != EntryKind.regular ? DiagnosticsRead.wrongKind : DiagnosticsRead.whole;
    }
    {
        const before = named();
        if (before != DiagnosticsRead.whole)
            return before;
    }
    // No more than the record names, and one byte over to find them longer
    // (codex review 29, finding 5); a record names no more than a result
    // keeps.
    if (r.diagnosticsSize > maxDiagnosticsBytes)
        return DiagnosticsRead.mismatch;
    if (!readBytes(here, "diagnostics", bytes, read, mask, r.diagnosticsSize))
    {
        // What replaced the name, if anything did, decides; else the read
        // failed.
        bytes = null;
        const after = named();
        return after == DiagnosticsRead.whole ? DiagnosticsRead.unreadable : after;
    }
    if (bytes.length != r.diagnosticsSize || blake3(bytes) != r.diagnosticsDigest)
        return DiagnosticsRead.mismatch;
    return DiagnosticsRead.whole;
}

/// BGA7 (codex review 29, finding 5): a reader holds no more of a
/// `diagnostics` file than its record names and one byte over, so a damaged
/// file far longer than recorded is a mismatch found without reading it
/// whole. A record naming more than a result keeps is no record of this
/// format.
@("store.BGA7.diagnosticsAreReadNoFurtherThanRecorded")
@system unittest
{
    import core.memory : GC;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : MemNode, MemVfs;

    auto vfs = new MemVfs(new MemNode[64], new ubyte[24 << 20]);
    vfs.mkdirs("g");
    auto g = openRoot!(Rights.all)(vfs, "g", ambientAuthority());
    ResultRecord r;
    r.task = "t";
    r.declaredKey = "d";
    r.resultKey = "k";
    r.generation = "0123456789abcdef0123456789abcdef";
    r.keepDiagnostics(cast(const(ubyte)[]) "o said\n");
    auto damaged = new ubyte[](8 << 20);
    damaged[] = 'o';
    assert(!g.value.writeFileAtomic("diagnostics", damaged).hasError);
    ubyte[] bytes;
    Stat read;
    const before = GC.allocatedInCurrentThread;
    assert(readDiagnostics(g.value, r, bytes, read) == DiagnosticsRead.mismatch);
    assert(GC.allocatedInCurrentThread - before < 1 << 20, "a damaged file was read whole");
    assert(!g.value.writeFileAtomic("diagnostics", "o said\n").hasError);
    assert(readDiagnostics(g.value, r, bytes, read) == DiagnosticsRead.whole && cast(const(char)[]) bytes == "o said\n");
    assert(!g.value.writeFileAtomic("diagnostics", "o said\no more\n").hasError);
    assert(readDiagnostics(g.value, r, bytes, read) == DiagnosticsRead.mismatch, "a longer file read as whole");
    // The cap: a record naming more is none; one naming the cap is.
    ResultRecord back;
    r.diagnosticsSize = maxDiagnosticsBytes + 1;
    assert(!parseRecord(r.text, back), "a record naming more than a result keeps parsed");
    assert(readDiagnostics(g.value, r, bytes, read) == DiagnosticsRead.mismatch);
    r.diagnosticsSize = maxDiagnosticsBytes;
    assert(parseRecord(r.text, back) && back.diagnosticsSize == maxDiagnosticsBytes);
}

/// BGA7 (codex review 30, finding 6; agy review 30, finding 7): no reader
/// holds more of a file than the bound it reads under. The seal hashes a
/// staged `diagnostics` file grown past its record as it reads it, and
/// stops one byte over; a digest record's copy longer than its recorded
/// size is refused before it is decoded; a record file longer than a
/// record holds reads as none.
@("store.BGA7.aLongerFileIsHeldByNoReader")
@system unittest
{
    import core.memory : GC;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : MemNode, MemVfs;

    auto vfs = new MemVfs(new MemNode[64], new ubyte[40 << 20]);
    vfs.mkdirs("g");
    auto g = openRoot!(Rights.all)(vfs, "g", ambientAuthority());
    ResultRecord r;
    r.task = "t";
    r.declaredKey = "d";
    r.resultKey = "k";
    r.generation = "0123456789abcdef0123456789abcdef";
    r.keepDiagnostics(cast(const(ubyte)[]) "o said\n");
    auto damaged = new ubyte[](8 << 20);
    damaged[] = 'o';
    assert(!g.value.writeFileAtomic("diagnostics", damaged).hasError);

    // The seal.
    string why;
    // What a reader holds: the GC's pages in use, none collected meanwhile;
    // growth in place, which no allocation count sees, included.
    GC.disable();
    scope (exit)
        GC.enable();
    long before = GC.stats.usedSize;
    assert(sealDiagnostics(g.value, r.diagnosticsSize, r.diagnosticsDigest, why) == Sealed.refused);
    assert(cast(long) GC.stats.usedSize - before < 1 << 20, "the seal held a grown file whole");
    assert(why == "the diagnostics are not the ones recorded", why);

    // A digest record's copy, whole by its last line, of 4 MiB where its
    // size says 7 bytes.
    ResultRecord copied = r;
    copied.diagnosticsCopied = true;
    copied.diagnostics = new ubyte[](4 << 20);
    const text_ = copied.text;
    ResultRecord back;
    before = GC.stats.usedSize;
    assert(!parseRecord(text_, back), "a copy longer than its size parsed");
    assert(cast(long) GC.stats.usedSize - before < 1 << 20, "a copy longer than its size was decoded");

    // A record file.
    assert(!g.value.writeFileAtomic("record", damaged).hasError);
    string source;
    before = GC.stats.usedSize;
    assert(readRecord(g.value, "record", source, 4096) && source == "");
    assert(cast(long) GC.stats.usedSize - before < 1 << 20, "a record file longer than a record was read whole");
    assert(!g.value.writeFileAtomic("record", r.text).hasError);
    assert(readRecord(g.value, "record", source, r.text.length) && source == r.text);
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
    r.generation = "0123456789abcdef0123456789abcdef";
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
    // BGA7: the diagnostics' size and digest round-trip; their bytes only in
    // a digest record's copy (BGS5), which must be the bytes it names.
    r.keepDiagnostics(cast(const(ubyte)[]) "warning\n");
    assert(parseRecord(r.text, back) && back.hasDiagnostics && back.diagnosticsSize == 8
        && back.diagnosticsDigest == r.diagnosticsDigest && back.diagnostics is null && !back.diagnosticsCopied);
    r.diagnosticsCopied = true;
    assert(parseRecord(r.text, back) && back == r);
    r.keepDiagnostics(null);
    assert(r.text.canFind("diagnostics-copy \n") && parseRecord(r.text, back) && back == r, r.text);
    r.diagnostics = cast(const(ubyte)[]) "x";
    assert(!parseRecord(r.text, back), "a copy of other bytes than the record names");
    r.diagnosticsCopied = false;
    assert(parseRecord(r.text, back) && back.hasDiagnostics && !back.diagnosticsSize);
    // In the order `text` writes them, whole records all (codex review 27,
    // finding 13): `diagnostics` right after `status`, and the copy right
    // after it.
    {
        import std.string : lineSplitter;

        r.keepDiagnostics(cast(const(ubyte)[]) "warning\n");
        r.diagnosticsCopied = true;
        string[] lines;
        foreach (l; recordBody(r.text).lineSplitter)
            lines ~= l.idup;
        size_t at(string prefix)
        {
            foreach (i, l; lines)
                if (l.startsWith(prefix))
                    return i;
            assert(false, prefix);
        }
        string reordered(size_t from, size_t to)
        {
            auto moved = lines.dup;
            const l = moved[from];
            moved = moved[0 .. from] ~ moved[from + 1 .. $];
            moved = moved[0 .. to] ~ l ~ moved[to .. $];
            return wholeRecord(moved.join("\n") ~ "\n");
        }
        assert(parseRecord(reordered(0, 0), back), "the unchanged order parses");
        const status = at("status "), diagnostics = at("diagnostics "), copy = at("diagnostics-copy ");
        assert(!parseRecord(reordered(status, diagnostics), back), "diagnostics before the status");
        assert(!parseRecord(reordered(at("result "), diagnostics - 1), back),
            "another line between the status and the diagnostics");
        assert(!parseRecord(reordered(at("toolchain "), copy - 1), back),
            "another line between the diagnostics and their copy");
        r.diagnosticsCopied = false;
    }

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
    cast(void) removeSealed(tmp.value, name);
    auto top = tmp.value.walkAll(name);
    assert(!top.hasError);
    scope (exit)
        cast(void) removeSealed(tmp.value, name);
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

    // The output itself replaced by a link to a file of the same size. (The
    // store releases first: a repair moves no generation it holds, ST17.)
    const a = publishOne("a");
    assert(store.find(a) !is null);
    store.releaseLeases();
    unsealPath(environment.get("TMPDIR", "/tmp") ~ "/" ~ name); // ST8: edited by hand
    auto sub = build.value.walk(layoutDir ~ "/results/" ~ a ~ "/out/sub");
    assert(!sub.hasError);
    assert(!sub.value.renameAt("f", sub.value, "g").hasError);
    assert(!sub.value.symlinkAt("f", "g").hasError);
    assert(store.find(a) is null);
    assert(store.note.canFind("out/sub/f is a link"), store.note);
    assert(store.published(a), "a corrupt generation is condemned in place (ST23)");

    // A directory above it replaced by a link to a copy.
    const b = publishOne("b");
    store.releaseLeases();
    unsealPath(environment.get("TMPDIR", "/tmp") ~ "/" ~ name); // ST8: edited by hand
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
    cast(void) removeSealed(tmp.value, name);
    auto top = tmp.value.walkAll(name);
    assert(!top.hasError);
    scope (exit)
        cast(void) removeSealed(tmp.value, name);
    auto build = top.value.walkAll("build");
    alias S = Store!(typeof(build.value));
    // The process that moves results, and a reader in another.
    S store, reader;
    assert(S.open(build.value, "1-1", store));
    assert(S.open(build.value, "2-2", reader));
    bool alive(string h) => h != "9-9" && h != "9"; // every holder runs but `9-9` (layout 6) and `9`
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
        // A replacement gives its word (ST18): no consumer of the result it
        // published before still runs.
        return store.publish(out_.value, task, r, "../../../build/" ~ layoutDir ~ "/results/{}/out", replacing, &alive,
            replacing ? store.handOffCount(r.resultKey) : S.noWord);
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
    // The remover's word (ST18): no consumer of its own publication runs.
    assert(store.remove((ref const ResultRecord r) => r.task == "b", &alive, held,
        (string key) => store.handOffCount(key)) == ["b-key"]);
    assert(raced == 2 && !held.length && !store.published("b-key"));
    assert(reader.find("b-key") is null);

    // The reader holds a lease on `a` from its lookup: the replacement waits
    // and never reaches the move.
    store.beforeTrash = null;
    string s_;
    const kept = publishOne("a", 'z', true);
    assert(store.replaceWaits && !store.trashedOld && store.note.canFind("waits for a live lease"), store.note);
    // ST18: it publishes nothing and adopts nothing; its outputs are back.
    assert(kept is null, "a waiting replacement adopted the result it meant to replace");
    assert(readAll(out_.value, "a/f", s_) && s_ == "zzzzzzzz");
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
        assert(!leases.value.openFile!mode(S.markPrefix ~ h ~ "-1").hasError);
    }
    void unmarkAs(string h)
    {
        auto leases = build.value.walk(layoutDir ~ "/leases/a-key");
        assert(!leases.hasError && !leases.value.unlinkAt(S.markPrefix ~ h ~ "-1").hasError);
    }
    bool markedAs(string h) => !statPath(build.value, layoutDir ~ "/leases/a-key/" ~ S.markPrefix ~ h ~ "-1").hasError;
    markAs("7");
    assert(publishOne("a", 'z', true) is null && store.replaceWaits, store.note);
    assert(bytesOf("a-key") == "yyyyyyyy");
    assert(publishOne("a", 'z', false) is null, store.note);
    assert(bytesOf("a-key") == "yyyyyyyy");
    assert(reader.find("a-key") is null, "a marked key misses");
    reader.releaseLeases();

    // A dead owner's mark (owner `9`) is ignored by a lookup that knows its
    // owner ended, and by a replacement, which both leave it (ST4); only
    // garbage collection removes it (ST6, ST17).
    unmarkAs("7");
    markAs("9");
    assert(reader.find("a-key") is null, "a lookup that cannot tell misses");
    reader.releaseLeases();
    cast(void) store.collectGarbage(&alive);
    assert(!markedAs("9") && reader.find("a-key") !is null, "garbage collection took the dead mark");
    reader.releaseLeases();
    static bool runs(string h) @safe nothrow => h != "9";
    markAs("9");
    reader.holderAlive = &runs;
    assert(reader.find("a-key") !is null, "the lookup ignores the dead mark");
    assert(markedAs("9"), "a lookup removed a mark");
    reader.releaseLeases();
    store.holderAlive = &runs;
    assert(publishOne("a", 'z', true) !is null && store.trashedOld && !store.replaceWaits, store.note);
    store.holderAlive = null;
    assert(bytesOf("a-key") == "zzzzzzzz");
    assert(markedAs("9"), "a replacement removed a mark");
    assert(statPath(build.value, layoutDir ~ "/leases/a-key/" ~ S.markPrefix ~ store.holder ~ "-1").hasError,
        "the replacement left its own mark");

    // Reclaiming a dead mark leaves a live one beside it.
    assert(reader.mark("a-key"));
    cast(void) store.collectGarbage(&alive);
    assert(!statPath(build.value, layoutDir ~ "/leases/a-key/" ~ reader.markOf["a-key"]).hasError, "a live mark stays");
    assert(!markedAs("9"), "the dead one went");
    assert(store.find("a-key") is null, "the reader's mark holds lookups off");
    // This store's lease holds a move of the reader's off (a collection of
    // its own, after the one that marked ends: ST17), which ends its mark.
    reader.unmark("a-key");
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
    reader.unmark("a-key");
    assert(reader.trashUnleased("a-key", &alive, () {}) == S.Trashed.leased);
    assert(bytesOf("a-key") == "wwwwwwww");

    // BGS10: an older layout in which a live process marks a key stays.
    auto older = build.value.walkAll("v1/leases/k");
    {
        enum mode = OpenMode(Access.write, Disposition.createNew);
        assert(!older.value.openFile!mode(S.markPrefix ~ "2-2").hasError);
    }
    assert(!collectOlderLayouts(build.value, &alive, layoutVersion, 0, force: true, unlockedToo: true).length, "a live mark keeps v1");
    assert(!older.value.unlinkAt(S.markPrefix ~ "2-2").hasError);
    assert(!older.value.openFile!(OpenMode(Access.write, Disposition.createNew))(S.markPrefix ~ "9-9").hasError);
    assert(collectOlderLayouts(build.value, &alive, layoutVersion, 0, force: true, unlockedToo: true) == ["v1"], "a dead one does not");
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
    cast(void) removeSealed(tmp.value, name);
    auto top = tmp.value.walkAll(name);
    assert(!top.hasError);
    scope (exit)
        cast(void) removeSealed(tmp.value, name);
    auto build = top.value.walkAll("build");
    alias S = Store!(typeof(build.value));
    S store, reader;
    assert(S.open(build.value, "1-1", store));
    assert(S.open(build.value, "2-2", reader));
    bool alive(string h) => h != "9-9" && h != "9";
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

    // A lookup after the mark, before the journals are read: it announces
    // its hold and then meets the mark, so it misses, uses nothing and
    // withdraws its hold (ST11); the removal reads the withdrawal and moves
    // the result.
    bool missed;
    store.afterMark = (string key) { missed = reader.find(key) is null; };
    assert(removing("a-key") == ["a-key"] && !held.length && missed, text(held));
    store.afterMark = null;
    assert(reader.find("a-key") is null, "the result was moved");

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

    // Another live owner's journal (named `3`, which `alive` judges): a
    // line not yet ended is no hold, an ended one is (ST12).
    auto journals = build.value.walk(layoutDir ~ "/journals");
    enum header3 = "#sparkles-journal 1 3 1\n";
    assert(!journals.value.writeFileAtomic("3-1", header3 ~ "H e-ke").hasError);
    held = null;
    store.afterMark = (string key) {
        assert(!journals.value.writeFileAtomic("3-1", header3 ~ "H e-key\n").hasError);
    };
    assert(removing("e-key") == [] && held == ["e-key"], "the line ended after the mark");
    store.afterMark = null;
    assert(!journals.value.unlinkAt("3-1").hasError);
    assert(!journals.value.writeFileAtomic("3-2", "#sparkles-journal 1 3 2\nH e-ke").hasError);
    assert(removing("e-key") == ["e-key"], "an unended line is no hold");
    publishOne("e");
    store.releaseLeases();
    // A dead owner's journal holds nothing, and garbage collection keeps it
    // in `ended/` for its recency.
    assert(!journals.value.unlinkAt("3-2").hasError);
    assert(!journals.value.writeFileAtomic("9-1", "#sparkles-journal 1 9 1\nH e-key\n").hasError);
    assert(removing("e-key") == ["e-key"]);
    cast(void) store.collectGarbage(&alive);
    assert(statPath(journals.value, "9-1").hasError);
    assert(statPath(build.value, layoutDir ~ "/ended/9-1").hasError, "folded once it was ended");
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
    cast(void) removeSealed(tmp.value, name);
    auto top = tmp.value.walkAll(name);
    scope (exit)
        cast(void) removeSealed(tmp.value, name);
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
    cast(void) removeSealed(tmp.value, name);
    auto top = tmp.value.walkAll(name);
    scope (exit)
        cast(void) removeSealed(tmp.value, name);
    auto build = top.value.walkAll("build");
    alias S = Store!(typeof(build.value));
    S store;
    assert(S.open(build.value, "1-1", store));
    const t0 = Clock.currTime.toUnixTime - 3600;
    store.useWallSeconds = () => t0;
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
    // ST26: both used at publication, an hour ago; `b` again a minute ago;
    // `a` held since, which dates nothing.
    store.releaseLeases();
    store.useMonoNs = () => long.max / 2; // past the hour's throttle
    store.useWallSeconds = () => t0 + 3540;
    store.noteUse("b-key");
    assert(store.hold("a-key"));
    store.releaseLeases();
    const ended = buildPath(tmpPath, name, "build", layoutDir, "ended");
    bool everyone(string) => true;
    cast(void) store.collectGarbage(&everyone);
    assert(dirEntries(ended, SpanMode.shallow).empty, "folded");
    long[string] at;
    foreach (e; store.entries)
        at[e.key] = e.recency;
    assert(at["a-key"] == t0 * 1_000_000_000L && at["b-key"] == (t0 + 3540) * 1_000_000_000L, text(at));
}

/// BGS4, BGS6: verification leases each result it rehashes, so another
/// process's eviction leaves it; a corruption it finds is condemned in
/// place (ST23).
@("build_graph.store.verify.condemnsInPlace")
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
    cast(void) removeSealed(tmp.value, name);
    auto top = tmp.value.walkAll(name);
    scope (exit)
        cast(void) removeSealed(tmp.value, name);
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
        unsealPath(environment.get("TMPDIR", "/tmp") ~ "/" ~ name); // ST8: edited by hand
        auto dir = results.value.walk(key ~ "/out");
        assert(!dir.value.writeFileAtomic("f", "yyyyyyyy").hasError);
    }

    // ST23: a corruption verification finds is condemned in place: the
    // generation stays, a condemnation names it, and lookups miss it.
    publishOne("a", "a-key");
    other.releaseLeases();
    const gen = other.publishedRecord("a-key").generation;
    other.releaseLeases();
    corrupt("a-key");
    assert(store.verify(["a-key"]) == ["a-key"]);
    string kept;
    assert(readAll(results.value, "a-key/out/f", kept) && kept == "yyyyyyyy", "the corrupt generation moved");
    assert(!statPath(build.value, layoutDir ~ "/leases/a-key/" ~ S.condemnedPrefix ~ gen).hasError);
    assert(other.find("a-key") is null, "a condemned generation was served");
    // The result it rehashed is leased: another process's eviction leaves it.
    assert(other.leasedByOthers("a-key", &alive));

    // An output this process cannot read is left, not taken for corruption;
    // a missing one is corrupt.
    import core.sys.posix.unistd : geteuid;
    import std.conv : octal;
    import std.file : remove, setAttributes;
    import std.path : buildPath;

    publishOne("b", "b-key");
    other.releaseLeases();
    const f = buildPath(environment.get("TMPDIR", "/tmp"), name, "build", layoutDir, "results", "b-key", "out", "f");
    if (geteuid() != 0) // permissions do not bind root
    {
        setAttributes(f, octal!0);
        assert(!store.verify(["b-key"]).length, "an unreadable output was taken for corruption");
        setAttributes(f, octal!644);
    }
    unsealPath(environment.get("TMPDIR", "/tmp") ~ "/" ~ name); // ST8: edited by hand
    remove(f);
    assert(store.verify(["b-key"]) == ["b-key"]);
}

/// ST7: an empty directory at a key, as a crashed copy could leave, is never
/// replaced by a publication: the install fails and the directory stays. A
/// lookup condemns it as unidentified (ST23).
@("store.ST7.emptyDirectoryAtTheKeyStays")
@system unittest
{
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : MemNode, MemVfs;

    auto vfs = new MemVfs(new MemNode[512], new ubyte[1 << 18]);
    vfs.mkdirs("build/" ~ layoutDir ~ "/results/k");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
    alias S = Store!(typeof(build.value));
    S store;
    assert(S.open(build.value, "test", store));
    scope (exit)
        store.close();
    assert(!store.putBlob("k", "t", cast(const(ubyte)[]) "x"));
    assert(vfs.exists("build/" ~ layoutDir ~ "/results/k") && !vfs.exists("build/" ~ layoutDir ~ "/results/k/record"));
    assert(vfs.exists("build/" ~ layoutDir ~ "/leases/k/" ~ S.condemnedPrefix ~ "unidentified"));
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
    import std.file : exists, mkdirRecurse, remove, setTimes, write;
    import sparkles.store.seal : removeStoreTree;
    import std.path : buildPath;
    import std.process : environment, thisProcessID;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.types : DotDotPolicy, ResolvePolicy, SymlinkPolicy;
    import sparkles.event_horizon.sys : BlockingVfs;

    const tmp = environment.get("TMPDIR", "/tmp");
    const name = text("sparkles-store-layouts-", thisProcessID);
    const top = buildPath(tmp, name, "build");
    scope (exit)
        removeStoreTree(buildPath(tmp, name));
    auto vfs = new BlockingVfs;
    auto root = openRoot!(Rights.all)(vfs, tmp, ambientAuthority(),
        ResolvePolicy(SymlinkPolicy.beneath, DotDotPolicy.reject));
    auto build = root.value.walkAll(name ~ "/build");
    alias S = Store!(typeof(build.value));
    S store;
    assert(S.open(build.value, "1-1", store));
    bool alive(string h) => h == "2-2";
    bool none(string) => false;
    // Layouts before the layout lock (ST29): one with a lock goes by it (ST28).
    const older = text("v", firstLockedLayout - 1), oldest = text("v", firstLockedLayout - 2);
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
    // ST28: this layout is in use while a store holds its lock, this one's
    // included, whatever `alive` says of its owners.
    assert(all[2].live, "this store's layout lock holds this layout");

    // A week idle: `oldest` goes; `older`, stamped six days ago, stays.
    assert(collectOlderLayouts(build.value, &alive, unlockedToo: true) == [oldest]);
    // A live holder file keeps `older` even at an age of 0, and so does a
    // live lease; once neither is live, it goes. `newer` and this layout
    // stay whatever the age.
    mkdirRecurse(buildPath(top, older, "holders"));
    write(buildPath(top, older, "holders", "2-2"), "");
    assert(!collectOlderLayouts(build.value, &alive, layoutVersion, 0, force: true, unlockedToo: true).length);
    remove(buildPath(top, older, "holders", "2-2"));
    mkdirRecurse(buildPath(top, older, "leases", "k"));
    write(buildPath(top, older, "leases", "k", "2-2"), "");
    assert(!collectOlderLayouts(build.value, &alive, layoutVersion, 0, force: true, unlockedToo: true).length);
    assert(!collectOlderLayouts(build.value, &none, layoutVersion, 0, unlockedToo: true).length, "used within the hour, it stays");
    assert(collectOlderLayouts(build.value, &none, layoutVersion, 0, force: true, unlockedToo: true) == [older]);
    assert(!collectOlderLayouts(build.value, &none, layoutVersion, 0, force: true, unlockedToo: true).length);
    assert(exists(buildPath(top, newer)) && exists(buildPath(top, layoutDir)));
    // A collection that ended set its layout aside and never removed it:
    // it goes though no older layout is left.
    mkdirRecurse(buildPath(top, text(".collecting-", older, "-99999999")));
    assert(!collectOlderLayouts(build.value, &none, layoutVersion, 0, force: true, unlockedToo: true).length);
    assert(!exists(buildPath(top, text(".collecting-", older, "-99999999"))));
    // A layout without holder files names the last process to open it in
    // its clock probe: while that runs, even a forced collection keeps it.
    make(oldest, ["leases", "clock-probe"], [old, old]);
    write(buildPath(top, oldest, "clock-probe"), "2-2");
    setTimes(buildPath(top, oldest, "clock-probe"), old, old);
    setTimes(buildPath(top, oldest), old, old);
    assert(!collectOlderLayouts(build.value, &alive, layoutVersion, 0, force: true, unlockedToo: true).length);
    assert(collectOlderLayouts(build.value, &none, layoutVersion, 0, force: true, unlockedToo: true) == [oldest]);
    // Closing the store ends its holder file.
    store.close();
    assert(!exists(buildPath(top, layoutDir, "holders", store.holder)));
    // And its layout lock: nothing holds this layout now.
    assert(!layouts(build.value, &alive).canFind!(l => l.name == layoutDir && l.live));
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
    cast(void) removeSealed(tmp.value, name);
    auto top = tmp.value.walkAll(name);
    assert(!top.hasError);
    scope (exit)
        cast(void) removeSealed(tmp.value, name);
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
    // Kept whole (ST35): a marker inside the list, before its `end` line.
    assert(!lists.value.writeFileAtomic("d", wholeRecord(recordBody(listOf("d")).idup ~ "untouched\n")).hasError);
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
    cast(void) removeSealed(tmp.value, name);
    auto top = tmp.value.walkAll(name);
    assert(!top.hasError);
    scope (exit)
        cast(void) removeSealed(tmp.value, name);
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
    cast(void) removeSealed(tmp.value, name);
    auto top = tmp.value.walkAll(name);
    assert(!top.hasError);
    scope (exit)
        cast(void) removeSealed(tmp.value, name);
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
    // The hit on `first` uses `a` (ST26), after every use so far.
    store.useWallSeconds = () => Clock.currTime.toUnixTime + 10;
    store.useMonoNs = () => long.max / 2; // past the hour's throttle
    store.noteUse(a);
    store.useWallSeconds = store.useMonoNs = null;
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
    cast(void) removeSealed(tmp.value, name);
    auto top = tmp.value.walkAll(name);
    assert(!top.hasError);
    scope (exit)
        cast(void) removeSealed(tmp.value, name);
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
    unsealPath(buildRoot); // ST8: edited by hand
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

@("store.ST1.unsafeKeysRejected")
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
    cast(void) removeSealed(tmp.value, name);
    auto build = tmp.value.walkAll(name ~ "/build");
    assert(!build.hasError);
    scope (exit)
        cast(void) removeSealed(tmp.value, name);

    Store!(Dir!(BlockingVfs, Rights.all)) store;
    assert(Store!(Dir!(BlockingVfs, Rights.all)).open(build.value, "1-1", store));
    scope (exit)
        store.close();
    // A key starting with `#` would read as a journal's header line, so its
    // lease would be invisible to eviction (review 1, finding 1).
    // ST1: upper case, `.`, `_` and a leading `-` are refused as well, and a
    // refused key creates nothing.
    foreach (bad; ["#payload", ".hidden", "a/b", "a\nb", "", "Upper", "a.b", "a_b", "-ab"])
    {
        assert(!store.putBlob(bad, "t", cast(const(ubyte)[]) "x"), bad);
        assert(!store.lease(bad), bad);
        assert(!store.leaseAll(["ok-key", bad]), bad);
        assert(store.find(bad) is null, bad);
        assert(store.holdAll(["ok-key", bad]) !is null, bad);
        ubyte[] bytes;
        assert(!store.readBlob(bad, bytes), bad);
        assert(!store.published(bad), bad);
        assert(store.manifests(bad) is null, bad);
        ResultRecord r;
        r.resultKey = bad;
        r.declaredKey = bad;
        assert(store.publish(build.value, "t", r, "x") is null, bad);
        foreach (dir; ["results", "leases", "staging", "manifests", "records"])
        {
            auto sub = build.value.walk(layoutDir ~ "/" ~ dir);
            bool complete;
            const names = sub.hasError ? null : listNames(sub.value, complete);
            assert(!names.canFind!(n => n.canFind(bad.length ? bad : "\x01")), text(dir, " ", bad));
        }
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
    cast(void) removeSealed(tmp.value, name);
    auto build = tmp.value.walkAll(name ~ "/build");
    assert(!build.hasError);
    scope (exit)
        cast(void) removeSealed(tmp.value, name);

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
    cast(void) removeSealed(tmp.value, name);
    auto build = tmp.value.walkAll(name ~ "/build");
    assert(!build.hasError);
    scope (exit)
        cast(void) removeSealed(tmp.value, name);

    alias RW = Store!(Dir!(BlockingVfs, Rights.all));
    alias RO = Store!(Dir!(BlockingVfs, Rights.readOnly));
    RW rw;
    assert(RW.open(build.value, "1-1", rw));
    assert(rw.putBlob("whole-key", "t", cast(const(ubyte)[]) "whole"), rw.note);
    assert(rw.putBlob("bad-key", "t", cast(const(ubyte)[]) "bytes"), rw.note);
    rw.close();
    const results = buildPath(tmpDir, name, "build", layoutDir, "results");
    unsealPath(results); // ST8: edited by hand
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

/// ST3, ST28, ST34 through the store: opening takes the layout lock and
/// registers an owner before its journal; another process judges the owner
/// alive; a mark of an owner that closed is judged dead by its name, and a
/// close removes the owner file and drops both locks.
@("store.ST3.openRegistersAnOwner")
@system unittest
{
    import std.file : exists;
    import std.path : buildPath;
    import std.process : environment, thisProcessID;
    import sparkles.base.vfs.handles : ambientAuthority, Dir, openRoot;
    import sparkles.base.vfs.types : DotDotPolicy, ResolvePolicy, SymlinkPolicy;
    import sparkles.event_horizon.sys : BlockingVfs;
    import sparkles.store.owners : isOwnerName, Liveness, probe;

    auto vfs = new BlockingVfs;
    const tmpDir = environment.get("TMPDIR", "/tmp");
    auto tmp = openRoot!(Rights.all)(vfs, tmpDir, ambientAuthority(),
        ResolvePolicy(SymlinkPolicy.beneath, DotDotPolicy.reject));
    assert(!tmp.hasError);
    const name = text("sparkles-store-owners-", thisProcessID);
    cast(void) removeSealed(tmp.value, name);
    auto build = tmp.value.walkAll(name ~ "/build");
    assert(!build.hasError);
    scope (exit)
        cast(void) removeSealed(tmp.value, name);
    const top = buildPath(tmpDir, name, "build");

    alias S = Store!(Dir!(BlockingVfs, Rights.all));
    S a, b;
    assert(S.open(build.value, "test a", a));
    assert(S.open(build.value, "test b", b));
    assert(isOwnerName(a.holder) && isOwnerName(b.holder) && a.holder != b.holder);
    assert(exists(buildPath(top, layoutDir ~ ".lock")));
    assert(exists(buildPath(top, layoutDir, "owners", a.holder)));
    auto owners = build.value.walk(layoutDir ~ "/owners");
    assert(probe(owners.value, a.holder) == Liveness.alive);

    // `b` marks a key and closes without unmarking: its mark's owner is
    // dead, so the mark holds no lookup of `a`'s off.
    assert(b.mark("k"));
    const bName = b.holder;
    b.close();
    assert(!exists(buildPath(top, layoutDir, "owners", bName)));
    assert(probe(owners.value, bName) == Liveness.dead);
    assert(!a.markedByOthers("k"), "a dead owner's mark");

    a.close();
    assert(!exists(buildPath(top, layoutDir, "owners", a.holder)));
    assert(probe(owners.value, a.holder) == Liveness.dead);
    // Closing twice touches nothing more.
    a.close();
}

/// ST36: in a child forked without `exec`, every operation of an inherited
/// store fails without touching the store, and the parent's owner stays
/// alive and unchanged.
@("store.ST36.forkedChildTouchesNothing")
@system unittest
{
    version (Posix)
    {
        import std.file : exists, readText;
        import std.path : buildPath;
        import std.process : environment, thisProcessID;
        import core.sys.posix.sys.wait : waitpid, WEXITSTATUS, WIFEXITED;
        import core.sys.posix.unistd : _exit, fork;
        import sparkles.base.vfs.handles : ambientAuthority, Dir, openRoot;
        import sparkles.base.vfs.types : DotDotPolicy, ResolvePolicy, SymlinkPolicy;
        import sparkles.event_horizon.sys : BlockingVfs;
        import sparkles.store.owners : Liveness, probe;

        auto vfs = new BlockingVfs;
        const tmpDir = environment.get("TMPDIR", "/tmp");
        auto tmp = openRoot!(Rights.all)(vfs, tmpDir, ambientAuthority(),
            ResolvePolicy(SymlinkPolicy.beneath, DotDotPolicy.reject));
        assert(!tmp.hasError);
        const name = text("sparkles-store-fork-", thisProcessID);
        cast(void) removeSealed(tmp.value, name);
        auto build = tmp.value.walkAll(name ~ "/build");
        assert(!build.hasError);
        scope (exit)
            cast(void) removeSealed(tmp.value, name);
        const v7 = buildPath(tmpDir, name, "build", layoutDir);

        alias S = Store!(Dir!(BlockingVfs, Rights.all));
        S store;
        assert(S.open(build.value, "test", store));
        assert(store.putBlob("kept", "t", cast(const(ubyte)[]) "bytes"), store.note);
        const journal = readText(buildPath(v7, "journals", store.ownerName ~ "-1"));

        const pid = fork();
        if (pid == 0)
        {
            // The child: nothing here allocates before the checks refuse.
            ubyte[] bytes;
            string[] held;
            const refused = !store.lease("other")
                && store.find("kept") is null
                && !store.readBlob("kept", bytes)
                && !store.putBlob("made", "t", cast(const(ubyte)[]) "x")
                && store.remove((ref const ResultRecord r) => true, null, held) is null;
            store.close();
            _exit(refused ? 0 : 1);
        }
        assert(pid > 0);
        int status;
        assert(waitpid(pid, &status, 0) == pid && WIFEXITED(status));
        assert(WEXITSTATUS(status) == 0, "an operation in the child acted");
        assert(readText(buildPath(v7, "journals", store.ownerName ~ "-1")) == journal, "the child wrote the journal");
        assert(!exists(buildPath(v7, "results", "made")));
        assert(exists(buildPath(v7, "results", "kept")));
        assert(exists(buildPath(v7, "owners", store.holder)), "the child's close removed the owner file");
        auto owners = build.value.walk(layoutDir ~ "/owners");
        assert(probe(owners.value, store.holder) == Liveness.alive);
        store.close();
    }
}

/// ST29: a layout older than 7 has no layout lock, so a run's own pruning
/// never collects it, however idle; only a person's request does
/// (`unlockedToo`, `ci cache prune-layouts`).
@("store.ST29.unlockedLayoutsOnlyOnRequest")
@system unittest
{
    import core.time : days;
    import std.datetime.systime : Clock;
    import std.file : exists, mkdirRecurse, setTimes, write;
    import sparkles.store.seal : removeStoreTree;
    import std.path : buildPath;
    import std.process : environment, thisProcessID;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.types : DotDotPolicy, ResolvePolicy, SymlinkPolicy;
    import sparkles.event_horizon.sys : BlockingVfs;

    const tmp = environment.get("TMPDIR", "/tmp");
    const name = text("sparkles-store-st29-", thisProcessID);
    const top = buildPath(tmp, name, "build");
    scope (exit)
        removeStoreTree(buildPath(tmp, name));
    auto vfs = new BlockingVfs;
    auto root = openRoot!(Rights.all)(vfs, tmp, ambientAuthority(),
        ResolvePolicy(SymlinkPolicy.beneath, DotDotPolicy.reject));
    auto build = root.value.walkAll(name ~ "/build");
    alias S = Store!(typeof(build.value));
    S store;
    assert(S.open(build.value, "test", store));
    scope (exit)
        store.close();
    bool none(string) => false;
    const v6 = buildPath(top, "v6");
    mkdirRecurse(buildPath(v6, "leases"));
    write(buildPath(v6, "last-used"), "\n");
    const old = Clock.currTime - 30.days;
    setTimes(buildPath(v6, "last-used"), old, old);
    setTimes(buildPath(v6, "leases"), old, old);
    setTimes(v6, old, old);
    assert(!collectOlderLayouts(build.value, &none, layoutVersion, 0, force: true, owner: store.holder).length);
    assert(exists(v6), "a run's pruning took a layout without a lock");
    assert(collectOlderLayouts(build.value, &none, layoutVersion, 0, force: true, owner: store.holder,
        unlockedToo: true) == ["v6"]);
    assert(!exists(v6));

    // Layout 7's own processes take no lock, so a `v7.lock` some other
    // revision left says nothing of whether one runs: its holders do.
    const last = text("v", firstLockedLayout - 1);
    bool runs(string h) => h == "77-1";
    mkdirRecurse(buildPath(top, last, "holders"));
    write(buildPath(top, last, "holders", "77-1"), "");
    write(buildPath(top, last ~ ".lock"), "");
    assert(!collectOlderLayouts(build.value, &runs, layoutVersion, 0, force: true, owner: store.holder,
        unlockedToo: true).length, "a stale lock file hid a live holder");
    assert(layouts(build.value, &runs)[0].live);
    assert(idleUnlockedLayouts(build.value, &runs, 0) == null, "a layout in use is not idle");
    assert(idleUnlockedLayouts(build.value, &none, recentLayoutUseNs) == null, "just used");
    assert(idleUnlockedLayouts(build.value, &none, 0) == [last]);
}

/// ST28: a layout with a lock file is collected by setting it aside under
/// its exclusive lock, never while a store holds it; its aside goes too.
@("store.ST28.lockedLayoutSetAside")
@system unittest
{
    import core.time : days;
    import std.datetime.systime : Clock;
    import std.file : dirEntries, exists, setTimes, SpanMode;
    import sparkles.store.seal : removeStoreTree;
    import std.path : buildPath;
    import std.process : environment, thisProcessID;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.types : DotDotPolicy, ResolvePolicy, SymlinkPolicy;
    import sparkles.event_horizon.sys : BlockingVfs;

    const tmp = environment.get("TMPDIR", "/tmp");
    const name = text("sparkles-store-st28-", thisProcessID);
    const top = buildPath(tmp, name, "build");
    scope (exit)
        removeStoreTree(buildPath(tmp, name));
    auto vfs = new BlockingVfs;
    auto root = openRoot!(Rights.all)(vfs, tmp, ambientAuthority(),
        ResolvePolicy(SymlinkPolicy.beneath, DotDotPolicy.reject));
    auto build = root.value.walkAll(name ~ "/build");
    alias S = Store!(typeof(build.value));
    bool none(string) => false;
    // This layout, used and closed; a later build's store collects it.
    S old_;
    assert(S.open(build.value, "old", old_));
    S newer;
    assert(S.open(build.value, "newer", newer, layoutVersion + 1));
    scope (exit)
        newer.close();
    void age()
    {
        const t = Clock.currTime - 30.days;
        foreach (e; dirEntries(buildPath(top, layoutDir), SpanMode.shallow))
            setTimes(e.name, t, t);
        setTimes(buildPath(top, layoutDir), t, t);
    }
    age();
    assert(!collectOlderLayouts(build.value, &none, layoutVersion + 1, 0, force: true, owner: newer.holder).length,
        "a layout a store holds went");
    old_.close();
    age();
    assert(collectOlderLayouts(build.value, &none, layoutVersion + 1, 0, force: true, owner: newer.holder)
        == [layoutDir]);
    assert(!exists(buildPath(top, layoutDir)) && exists(buildPath(top, layoutDir ~ ".lock")));
    foreach (e; dirEntries(top, SpanMode.shallow))
        assert(!e.name.canFind(".collecting-"), e.name);
}

/// ST6: garbage collection removes a dead owner's file, after its journal,
/// and a `.new-` file whose lock it can take; a live owner's file and one
/// whose registration holds its lock stay.
@("store.ST6.reclaimsDeadOwners")
@system unittest
{
    import std.file : exists, mkdirRecurse, write;
    import sparkles.store.seal : removeStoreTree;
    import std.path : buildPath;
    import std.process : environment, thisProcessID;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.types : DotDotPolicy, ResolvePolicy, SymlinkPolicy;
    import sparkles.event_horizon.sys : BlockingVfs;

    const tmp = environment.get("TMPDIR", "/tmp");
    const name = text("sparkles-store-st6-", thisProcessID);
    scope (exit)
        removeStoreTree(buildPath(tmp, name));
    auto vfs = new BlockingVfs;
    auto root = openRoot!(Rights.all)(vfs, tmp, ambientAuthority(),
        ResolvePolicy(SymlinkPolicy.beneath, DotDotPolicy.reject));
    auto build = root.value.walkAll(name ~ "/build");
    alias S = Store!(typeof(build.value));
    S live, collector;
    assert(S.open(build.value, "live", live));
    assert(S.open(build.value, "collector", collector));
    scope (exit)
    {
        live.close();
        collector.close();
    }
    const v7 = buildPath(tmp, name, "build", layoutDir);
    // A dead owner: its file and journal, unlocked, as a crash leaves them.
    const dead = "0123456789abcdef0123456789abcdef";
    write(buildPath(v7, "owners", dead), "");
    write(buildPath(v7, "journals", dead ~ "-1"), "#sparkles-journal 1 " ~ dead ~ " 1\n");
    // A registration that failed before its lock, and one that holds it.
    write(buildPath(v7, "owners", ".new-fedcba9876543210fedcba9876543210"), "");
    auto owners = build.value.walk(layoutDir ~ "/owners");
    auto held = owners.value.openFile!(OpenMode(Access.write, Disposition.createNew))(
        ".new-00000000000000000000000000000001");
    assert(!held.value.lock(LockKind.exclusive, false).hasError);

    cast(void) collector.collectGarbage(null);
    assert(!exists(buildPath(v7, "owners", dead)), "the dead owner's file stayed");
    assert(!exists(buildPath(v7, "journals", dead ~ "-1")), "its journal stayed");
    assert(!exists(buildPath(v7, "owners", ".new-fedcba9876543210fedcba9876543210")));
    assert(exists(buildPath(v7, "owners", ".new-00000000000000000000000000000001")), "a held .new- file went");
    assert(exists(buildPath(v7, "owners", live.ownerName)) && exists(buildPath(v7, "owners", collector.ownerName)));

    // A dead owner whose journal cannot leave `journals/` (here: a
    // directory in its place, and a full one where it would go) keeps its
    // owner file until it does.
    const stuck = "abcdefabcdefabcdefabcdefabcdef01";
    write(buildPath(v7, "owners", stuck), "");
    mkdirRecurse(buildPath(v7, "journals", stuck ~ "-1", "x"));
    mkdirRecurse(buildPath(v7, "ended", stuck ~ "-1", "y"));
    cast(void) collector.collectGarbage(null);
    assert(exists(buildPath(v7, "owners", stuck)), "the owner file went before its journal");
}

/// ST11: a lookup that announced its hold and then missed withdraws it: a
/// `D` line follows its `H` line, and the owner no longer holds the key. A
/// key held before the lookup stays held.
@("store.ST11.missWithdraws")
@system unittest
{
    import std.algorithm.searching : endsWith;
    import std.file : readText;
    import sparkles.store.seal : removeStoreTree;
    import std.path : buildPath;
    import std.process : environment, thisProcessID;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.types : DotDotPolicy, ResolvePolicy, SymlinkPolicy;
    import sparkles.event_horizon.sys : BlockingVfs;

    const tmp = environment.get("TMPDIR", "/tmp");
    const name = text("sparkles-store-st11-", thisProcessID);
    scope (exit)
        removeStoreTree(buildPath(tmp, name));
    auto vfs = new BlockingVfs;
    auto root = openRoot!(Rights.all)(vfs, tmp, ambientAuthority(),
        ResolvePolicy(SymlinkPolicy.beneath, DotDotPolicy.reject));
    auto build = root.value.walkAll(name ~ "/build");
    alias S = Store!(typeof(build.value));
    S store;
    assert(S.open(build.value, "test", store));
    scope (exit)
        store.close();
    const journal = buildPath(tmp, name, "build", layoutDir, "journals", store.ownerName ~ "-1");

    assert(store.find("absent") is null);
    assert(readText(journal).endsWith("H absent\nD absent\n"), readText(journal));
    assert(!store.holdsItself("absent"));

    // Held before: a miss withdraws nothing.
    assert(store.lease("kept"));
    assert(store.find("kept") is null);
    assert(store.holdsItself("kept"));
    assert(readText(journal).endsWith("H kept\n"), readText(journal));
}

/// ST14: a release made from another thread while a lookup is between its
/// announcement and its answer waits for the lookup to end, so the hold
/// the lookup hands out is in place when it returns.
@("store.ST14.releaseWaitsForALookup")
@system unittest
{
    import core.atomic : atomicLoad, atomicStore;
    import core.thread : Thread;
    import core.time : msecs;
    import sparkles.store.seal : removeStoreTree;
    import std.path : buildPath;
    import std.process : environment, thisProcessID;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.types : DotDotPolicy, ResolvePolicy, SymlinkPolicy;
    import sparkles.event_horizon.sys : BlockingVfs;

    const tmp = environment.get("TMPDIR", "/tmp");
    const name = text("sparkles-store-st14-", thisProcessID);
    scope (exit)
        removeStoreTree(buildPath(tmp, name));
    auto vfs = new BlockingVfs;
    auto root = openRoot!(Rights.all)(vfs, tmp, ambientAuthority(),
        ResolvePolicy(SymlinkPolicy.beneath, DotDotPolicy.reject));
    auto build = root.value.walkAll(name ~ "/build");
    alias S = Store!(typeof(build.value));
    S store;
    assert(S.open(build.value, "test", store));
    scope (exit)
        store.close();
    assert(store.putBlob("k", "t", cast(const(ubyte)[]) "bytes"), store.note);
    store.releaseLeases();

    shared bool released;
    Thread releaser;
    bool started;
    store.evidence = (string path, const(Stat)* st, scope const(ubyte)[] content) {
        if (started)
            return;
        started = true;
        releaser = new Thread({
            store.releaseLeases();
            atomicStore(released, true);
        });
        releaser.start();
        Thread.sleep(100.msecs);
        assert(!atomicLoad(released), "the release ran while the lookup was in flight");
    };
    assert(store.find("k") !is null);
    store.evidence = null;
    releaser.join();
    assert(started && atomicLoad(released));
}

/// ST17, ST11, ST4: each collection makes a mark of its own,
/// `.moving-<owner>-<n>`; the owner's own lookups of a key it is collecting
/// miss on that mark; a lookup ignores a dead owner's mark and leaves it,
/// for garbage collection to remove.
@("store.ST17.marksPerCollection")
@system unittest
{
    import std.algorithm.searching : all, startsWith;
    import std.file : dirEntries, exists, mkdirRecurse, SpanMode, write;
    import sparkles.store.seal : removeStoreTree;
    import std.path : baseName, buildPath;
    import std.process : environment, thisProcessID;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.types : DotDotPolicy, ResolvePolicy, SymlinkPolicy;
    import sparkles.event_horizon.sys : BlockingVfs;

    const tmp = environment.get("TMPDIR", "/tmp");
    const name = text("sparkles-store-st17-", thisProcessID);
    scope (exit)
        removeStoreTree(buildPath(tmp, name));
    auto vfs = new BlockingVfs;
    auto root = openRoot!(Rights.all)(vfs, tmp, ambientAuthority(),
        ResolvePolicy(SymlinkPolicy.beneath, DotDotPolicy.reject));
    auto build = root.value.walkAll(name ~ "/build");
    alias S = Store!(typeof(build.value));
    S pub, store;
    assert(S.open(build.value, "publisher", pub));
    assert(S.open(build.value, "collector", store));
    scope (exit)
    {
        pub.close();
        store.close();
    }
    foreach (k; ["a", "b", "c"])
        assert(pub.putBlob(k, "t", cast(const(ubyte)[]) k), pub.note);
    pub.releaseLeases();
    const leases = buildPath(tmp, name, "build", layoutDir, "leases");

    string[] marks;
    bool ownMissed;
    store.afterMark = (string key) {
        foreach (e; dirEntries(buildPath(leases, key), SpanMode.shallow))
            if (baseName(e.name).startsWith(S.markPrefix))
                marks ~= baseName(e.name);
        ownMissed = store.find(key) is null;
    };
    string[] held;
    assert(store.remove((ref const ResultRecord r) => r.resultKey == "a", null, held) == ["a"]);
    assert(store.remove((ref const ResultRecord r) => r.resultKey == "b", null, held) == ["b"]);
    store.afterMark = null;
    // One mark per collection, each named by a counter value of its own
    // (removal marks every key it decides, so the values are not 1 and 2).
    assert(marks.length == 2 && marks[0] != marks[1]
        && marks.all!(m => m.startsWith(S.markPrefix ~ store.ownerName ~ "-")), text(marks));
    assert(ownMissed, "the owner's own lookup used a key it was collecting");

    // A dead owner's mark: ignored by a lookup, which leaves it.
    enum dead = "99999999999999999999999999999999";
    mkdirRecurse(buildPath(leases, "c"));
    write(buildPath(leases, "c", S.markPrefix ~ dead ~ "-7"), "");
    assert(store.find("c") !is null, "a dead owner's mark held a lookup off");
    assert(exists(buildPath(leases, "c", S.markPrefix ~ dead ~ "-7")), "a lookup removed a mark");
    cast(void) store.collectGarbage(null);
    assert(!exists(buildPath(leases, "c", S.markPrefix ~ dead ~ "-7")), "garbage collection left a dead mark");
}

/// ST18: a removal that ignores its owner's own holds waits for the owner's
/// acquisitions of the key in flight, and skips the key when one of them
/// handed a result out meanwhile: the caller's word did not cover that
/// consumer.
@("store.ST18.removalSkipsAHandOffItWaitedFor")
@system unittest
{
    import core.thread : Thread;
    import core.time : msecs;
    import sparkles.store.seal : removeStoreTree;
    import std.path : buildPath;
    import std.process : environment, thisProcessID;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.types : DotDotPolicy, ResolvePolicy, SymlinkPolicy;
    import sparkles.event_horizon.sys : BlockingVfs;

    const tmp = environment.get("TMPDIR", "/tmp");
    const name = text("sparkles-store-st18-", thisProcessID);
    scope (exit)
        removeStoreTree(buildPath(tmp, name));
    auto vfs = new BlockingVfs;
    auto root = openRoot!(Rights.all)(vfs, tmp, ambientAuthority(),
        ResolvePolicy(SymlinkPolicy.beneath, DotDotPolicy.reject));
    auto build = root.value.walkAll(name ~ "/build");
    alias S = Store!(typeof(build.value));
    S store;
    assert(S.open(build.value, "test", store));
    scope (exit)
        store.close();
    assert(store.putBlob("k", "t", cast(const(ubyte)[]) "bytes"), store.note);
    store.releaseLeases();

    string[] removed, held;
    Thread remover;
    bool started;
    // The caller's word, given before the lookup began.
    const word = store.handOffCount("k");
    store.evidence = (string path, const(Stat)* st, scope const(ubyte)[] content) {
        if (started)
            return;
        started = true;
        // The lookup is between its announcement and its hand-off: the
        // removal starts on another thread.
        remover = new Thread({
            removed = store.remove((ref const ResultRecord r) => r.resultKey == "k", null, held,
                (string key) => word);
        });
        remover.start();
        Thread.sleep(100.msecs);
    };
    assert(store.find("k") !is null);
    store.evidence = null;
    remover.join();
    assert(started && !removed.length && held == ["k"], text(removed, " ", held));
    assert(store.published("k"), "the removal moved a result handed out while it waited");
}

/// ST20: garbage collection deletes from `trash/` only once `results/` and
/// `trash/` were flushed after the move: no crash image keeps a deletion
/// inside a generation and loses the move that took it out of `results/`.
@("store.ST20.trashDeletedAfterFlush")
@system unittest
{
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : MemNode, MemVfs;

    auto vfs = new MemVfs(new MemNode[512], new ubyte[1 << 18]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
    assert(!build.hasError);
    alias S = Store!(typeof(build.value));
    S store;
    assert(S.open(build.value, "test", store));
    scope (exit)
        store.close();
    assert(store.putBlob("k", "t", cast(const(ubyte)[]) "bytes"), store.note);
    assert(store.putBlob("k2", "t", cast(const(ubyte)[]) "bytes"), store.note);
    store.releaseLeases();
    S other;
    assert(S.open(build.value, "other", other));
    scope (exit)
        other.close();
    // Everything so far durable: the log starts here.
    vfs.startCrashLog();
    string[] held;
    assert(store.remove((ref const ResultRecord r) => r.resultKey == "k", null, held) == ["k"]);
    // When the deletion begins, the move is durable: even an image that
    // keeps nothing unflushed has no `results/k`.
    bool checked;
    store.beforeEmptyingTrash = () {
        checked = true;
        bool keepNone(size_t) @safe nothrow @nogc => false;
        auto image = new MemVfs(new MemNode[512], new ubyte[1 << 18]);
        assert(vfs.buildCrashImage(*image, &keepNone));
        assert(!image.exists("build/" ~ layoutDir ~ "/results/k"),
            "trash/ was emptied before the move out of results/ was durable");
        // Another owner moves `k2` into `trash/` after the flush (review 17,
        // finding 4): this collection must not delete it.
        string[] otherHeld;
        assert(other.remove((ref const ResultRecord r) => r.resultKey == "k2", null, otherHeld) == ["k2"]);
    };
    cast(void) store.collectGarbage(null);
    assert(checked);
    bool listed;
    auto trash = build.value.walk(layoutDir ~ "/trash");
    assert(listNames(trash.value, listed).length == 1, "a tree moved after the flush was deleted");
}

/// ST18 (review 16, finding 1): the caller's word carries the owner's
/// hand-off count for the key, read when the word was given. A hand-off
/// after the word and before the removal begins (no wait at all) makes the
/// removal skip; a removal given no count treats the owner's holds as holds.
@("store.ST18.wordCarriesTheCount")
@system unittest
{
    import sparkles.store.seal : removeStoreTree;
    import std.path : buildPath;
    import std.process : environment, thisProcessID;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.types : DotDotPolicy, ResolvePolicy, SymlinkPolicy;
    import sparkles.event_horizon.sys : BlockingVfs;

    const tmp = environment.get("TMPDIR", "/tmp");
    const name = text("sparkles-store-st18w-", thisProcessID);
    scope (exit)
        removeStoreTree(buildPath(tmp, name));
    auto vfs = new BlockingVfs;
    auto root = openRoot!(Rights.all)(vfs, tmp, ambientAuthority(),
        ResolvePolicy(SymlinkPolicy.beneath, DotDotPolicy.reject));
    auto build = root.value.walkAll(name ~ "/build");
    alias S = Store!(typeof(build.value));
    S store;
    assert(S.open(build.value, "test", store));
    scope (exit)
        store.close();
    assert(store.putBlob("k", "t", cast(const(ubyte)[]) "bytes"), store.note);
    store.releaseLeases();
    bool isK(ref const ResultRecord r) => r.resultKey == "k";

    // The word is given; then a lookup hands `k` out.
    const word = store.handOffCount("k");
    assert(store.find("k") !is null);
    string[] held;
    assert(!store.remove(&isK, null, held, (string key) => word).length && held == ["k"],
        "a removal moved a result handed out after its caller's word");
    // No word: the owner's own hold counts.
    held = null;
    assert(!store.remove(&isK, null, held).length && held == ["k"], "a removal passed over its own hold unasked");
    // A word given after the hand-off: the removal passes over the hold.
    const later = store.handOffCount("k");
    held = null;
    assert(store.remove(&isK, null, held, (string key) => later) == ["k"], text(held));
}

/// ST17, ST23 (review 17, finding 1): a lookup that finds a generation
/// corrupt moves it only by a collection: never while another owner holds
/// it. The lookup misses; the holder's generation stays.
@("store.ST17.corruptionFoundMovesNothingHeld")
@system unittest
{
    import std.file : append;
    import sparkles.store.seal : removeStoreTree;
    import std.path : buildPath;
    import std.process : environment, thisProcessID;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.types : DotDotPolicy, ResolvePolicy, SymlinkPolicy;
    import sparkles.event_horizon.sys : BlockingVfs;

    const tmp = environment.get("TMPDIR", "/tmp");
    const name = text("sparkles-store-discard-", thisProcessID);
    scope (exit)
        removeStoreTree(buildPath(tmp, name));
    auto vfs = new BlockingVfs;
    auto root = openRoot!(Rights.all)(vfs, tmp, ambientAuthority(),
        ResolvePolicy(SymlinkPolicy.beneath, DotDotPolicy.reject));
    auto build = root.value.walkAll(name ~ "/build");
    alias S = Store!(typeof(build.value));
    S a, r;
    assert(S.open(build.value, "a", a));
    assert(S.open(build.value, "r", r));
    scope (exit)
    {
        a.close();
        r.close();
    }
    assert(a.putBlob("k", "t", cast(const(ubyte)[]) "bytes"), a.note);
    a.releaseLeases();
    assert(r.find("k") !is null); // R holds `k` and has its path
    unsealPath(buildPath(tmp, name)); // ST8: edited by hand
    append(buildPath(tmp, name, "build", layoutDir, "results", "k", "out", "blob"), "x");
    assert(a.find("k") is null, "a corrupt generation was served");
    assert(r.published("k"), "a held generation was moved without a scan");
    // Once R releases, a lookup still moves nothing: the generation is
    // condemned in place (ST23), for a collection to move (ST25).
    r.releaseLeases();
    assert(a.find("k") is null);
    assert(a.published("k"), "a lookup moved a corrupt generation");
}

/// ST14, ST18 (review 17, finding 3): a replacement marks and excludes
/// before it announces, so a release started during it waits for it
/// instead of the two waiting on each other.
@("store.ST18.replacementAndReleaseDoNotDeadlock")
@system unittest
{
    import core.atomic : atomicLoad, atomicStore;
    import core.thread : Thread;
    import core.time : msecs;
    import sparkles.store.seal : removeStoreTree;
    import std.path : buildPath;
    import std.process : environment, thisProcessID;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.types : DotDotPolicy, ResolvePolicy, SymlinkPolicy;
    import sparkles.event_horizon.sys : BlockingVfs;

    const tmp = environment.get("TMPDIR", "/tmp");
    const name = text("sparkles-store-st18d-", thisProcessID);
    scope (exit)
        removeStoreTree(buildPath(tmp, name));
    auto vfs = new BlockingVfs;
    auto root = openRoot!(Rights.all)(vfs, tmp, ambientAuthority(),
        ResolvePolicy(SymlinkPolicy.beneath, DotDotPolicy.reject));
    auto build = root.value.walkAll(name ~ "/build");
    alias S = Store!(typeof(build.value));
    S store;
    assert(S.open(build.value, "test", store));
    scope (exit)
        store.close();
    assert(store.putBlob("k", "t", cast(const(ubyte)[]) "one"), store.note);
    store.releaseLeases();

    shared bool released, replaced;
    Thread releaser;
    store.beforeReplacing = (string key) {
        if (releaser !is null)
            return;
        releaser = new Thread({
            store.releaseLeases();
            atomicStore(released, true);
        });
        releaser.start();
        Thread.sleep(50.msecs);
    };
    auto worker = new Thread({
        atomicStore(replaced, store.putBlob("k", "t", cast(const(ubyte)[]) "two", "blob", true));
    });
    worker.start();
    foreach (i; 0 .. 100)
    {
        if (atomicLoad(released))
            break;
        Thread.sleep(50.msecs);
    }
    assert(atomicLoad(released), "the release and the replacement wait on each other");
    worker.join();
    releaser.join();
    store.beforeReplacing = null;
    ubyte[] bytes;
    assert(atomicLoad(replaced) && store.readBlob("k", bytes) && bytes == cast(const(ubyte)[]) "two");
}

/// ST17 (review 17, finding 2): only the collection that made a mark removes
/// it. A publication of the key that fails while another collection of its
/// owner marks it leaves that mark in place.
@("store.ST17.publicationLeavesAnotherCollectionsMark")
@system unittest
{
    import std.file : exists;
    import sparkles.store.seal : removeStoreTree;
    import std.path : buildPath;
    import std.process : environment, thisProcessID;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.types : DotDotPolicy, ResolvePolicy, SymlinkPolicy;
    import sparkles.event_horizon.sys : BlockingVfs;

    const tmp = environment.get("TMPDIR", "/tmp");
    const name = text("sparkles-store-marksteal-", thisProcessID);
    scope (exit)
        removeStoreTree(buildPath(tmp, name));
    auto vfs = new BlockingVfs;
    auto root = openRoot!(Rights.all)(vfs, tmp, ambientAuthority(),
        ResolvePolicy(SymlinkPolicy.beneath, DotDotPolicy.reject));
    auto build = root.value.walkAll(name ~ "/build");
    alias S = Store!(typeof(build.value));
    S store;
    assert(S.open(build.value, "test", store));
    scope (exit)
        store.close();
    assert(store.putBlob("k", "t", cast(const(ubyte)[]) "one"), store.note);
    store.releaseLeases();
    const markPath = buildPath(tmp, name, "build", layoutDir, "leases", "k", S.markPrefix ~ store.ownerName ~ "-1");
    bool stayed;
    store.afterMark = (string key) {
        // A publication of the key during the removal: it fails (the key is
        // taken and marked), and must not take the removal's mark with it.
        assert(!store.putBlob("k", "t", cast(const(ubyte)[]) "two"));
        stayed = exists(markPath);
    };
    string[] held;
    cast(void) store.remove((ref const ResultRecord r) => r.resultKey == "k", null, held,
        (string key) => store.handOffCount(key));
    store.afterMark = null;
    assert(stayed, "a failed publication removed another collection's mark");
}

/// ST34 (review 17, finding 5): close waits for every operation of its
/// owner in flight, a collection included, before the owner file goes; and
/// once closed, the store refuses every operation.
@("store.ST34.closeWaitsForCollections")
@system unittest
{
    import core.atomic : atomicLoad, atomicStore;
    import core.thread : Thread;
    import core.time : msecs;
    import std.file : exists;
    import sparkles.store.seal : removeStoreTree;
    import std.path : buildPath;
    import std.process : environment, thisProcessID;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.types : DotDotPolicy, ResolvePolicy, SymlinkPolicy;
    import sparkles.event_horizon.sys : BlockingVfs;

    const tmp = environment.get("TMPDIR", "/tmp");
    const name = text("sparkles-store-st34c-", thisProcessID);
    scope (exit)
        removeStoreTree(buildPath(tmp, name));
    auto vfs = new BlockingVfs;
    auto root = openRoot!(Rights.all)(vfs, tmp, ambientAuthority(),
        ResolvePolicy(SymlinkPolicy.beneath, DotDotPolicy.reject));
    auto build = root.value.walkAll(name ~ "/build");
    alias S = Store!(typeof(build.value));
    S store;
    assert(S.open(build.value, "test", store));
    assert(store.putBlob("k", "t", cast(const(ubyte)[]) "one"), store.note);
    store.releaseLeases();
    const ownerFile = buildPath(tmp, name, "build", layoutDir, "owners", store.ownerName);

    shared bool inside, ownerWhileCollecting = true;
    store.afterMark = (string key) {
        atomicStore(inside, true);
        Thread.sleep(200.msecs);
        // Still the owner's collection: its owner file must still be there.
        atomicStore(ownerWhileCollecting, exists(ownerFile));
    };
    auto collector = new Thread({
        string[] held;
        cast(void) store.remove((ref const ResultRecord r) => r.resultKey == "k", null, held,
            (string key) => store.handOffCount(key));
    });
    collector.start();
    while (!atomicLoad(inside))
        Thread.sleep(5.msecs);
    store.close();
    collector.join();
    assert(atomicLoad(ownerWhileCollecting), "close removed the owner file while a collection ran");
    assert(!exists(ownerFile));
    // Closed: every operation refuses, and makes no journal.
    assert(store.find("k") is null && !store.lease("k"));
    assert(!exists(buildPath(tmp, name, "build", layoutDir, "journals", store.ownerName ~ "-2")));
}

/// ST18 (review 17, finding 8): a hold taken by `lease` hands the result
/// out as a lookup's does, so it moves the hand-off count: a removal given
/// a word read before it skips the key.
@("store.ST18.leaseCountsAsAHandOff")
@system unittest
{
    import sparkles.store.seal : removeStoreTree;
    import std.path : buildPath;
    import std.process : environment, thisProcessID;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.types : DotDotPolicy, ResolvePolicy, SymlinkPolicy;
    import sparkles.event_horizon.sys : BlockingVfs;

    const tmp = environment.get("TMPDIR", "/tmp");
    const name = text("sparkles-store-st18l-", thisProcessID);
    scope (exit)
        removeStoreTree(buildPath(tmp, name));
    auto vfs = new BlockingVfs;
    auto root = openRoot!(Rights.all)(vfs, tmp, ambientAuthority(),
        ResolvePolicy(SymlinkPolicy.beneath, DotDotPolicy.reject));
    auto build = root.value.walkAll(name ~ "/build");
    alias S = Store!(typeof(build.value));
    S store;
    assert(S.open(build.value, "test", store));
    scope (exit)
        store.close();
    assert(store.putBlob("k", "t", cast(const(ubyte)[]) "bytes"), store.note);
    store.releaseLeases();
    bool isK(ref const ResultRecord r) => r.resultKey == "k";
    foreach (take; [(ref S s) => s.holdAll(["k"]) is null, (ref S s) => s.hold("k")])
    {
        const word = store.handOffCount("k");
        assert(take(store));
        string[] held;
        assert(!store.remove(&isK, null, held, (string key) => word).length && held == ["k"],
            "a hold taken after the word was not counted");
        store.releaseLeases();
    }
    // Codex review 17, finding 5: an announcement alone (`lease`,
    // `leaseAll`) is no checked hold and hands nothing out: it counts none.
    foreach (announce; [(ref S s) => s.lease("k"), (ref S s) => s.leaseAll(["k"])])
    {
        const word = store.handOffCount("k");
        assert(announce(store));
        assert(store.handOffCount("k") == word, "an unchecked announcement counted as a hand-off");
        store.releaseLeases();
    }
}

/// ST36 (review 17, finding 9): destroying a store value in a forked child
/// touches no descriptor. A child made by a raw `clone` with `CLONE_FILES`
/// shares the parent's descriptor table; were its copy to close what it
/// holds, the parent's journal would be closed under it, its next append
/// would fail, and the journal would be sealed.
@("store.ST36.forkedChildDestroysNothing")
@system unittest
{
    version (linux)
    {
        import core.stdc.config : c_long;
        import core.sys.linux.unistd : syscall;
        import core.sys.posix.signal : SIGCHLD;
        import core.sys.posix.sys.wait : waitpid, WEXITSTATUS, WIFEXITED;
        import core.sys.posix.unistd : _exit;
        import std.file : exists;
        import sparkles.store.seal : removeStoreTree;
        import std.path : buildPath;
        import std.process : environment, thisProcessID;
        import sparkles.base.vfs.handles : ambientAuthority, openRoot;
        import sparkles.base.vfs.types : DotDotPolicy, ResolvePolicy, SymlinkPolicy;
        import sparkles.event_horizon.sys : BlockingVfs;
        import sparkles.test_runner.skip : skipTest;

        version (X86_64) enum c_long sysClone = 56;
        else version (AArch64) enum c_long sysClone = 220;
        else
            return skipTest("no raw clone number for this architecture");
        enum c_long cloneFiles = 0x400;

        const tmp = environment.get("TMPDIR", "/tmp");
        const name = text("sparkles-store-st36d-", thisProcessID);
        scope (exit)
            removeStoreTree(buildPath(tmp, name));
        auto vfs = new BlockingVfs;
        auto root = openRoot!(Rights.all)(vfs, tmp, ambientAuthority(),
            ResolvePolicy(SymlinkPolicy.beneath, DotDotPolicy.reject));
        auto build = root.value.walkAll(name ~ "/build");
        alias S = Store!(typeof(build.value));
        auto store = new S;
        assert(S.open(build.value, "test", *store));
        assert(store.lease("a")); // the journal is open
        const journals = buildPath(tmp, name, "build", layoutDir, "journals");

        const pid = syscall(sysClone, SIGCHLD | cloneFiles, null, null, null, null);
        if (pid == 0)
        {
            destroy(*store); // the child's copy of the value
            _exit(0);
        }
        assert(pid > 0);
        int status;
        assert(waitpid(cast(int) pid, &status, 0) == pid && WIFEXITED(status) && WEXITSTATUS(status) == 0);
        // The parent's journal still takes lines.
        assert(store.lease("b"));
        assert(!exists(buildPath(journals, store.ownerName ~ "-2")), "the child closed the parent's journal");
        store.close();
    }
}

/// ST22: an eviction that reclaims counts only the bytes of trees it
/// actually removed: one whose flush before the deletion fails (ST20)
/// evicts the result but frees, and reports, nothing.
@("store.ST22.reclaimCountsOnlyWhatWent")
@system unittest
{
    import sparkles.base.io.errors : ErrorKind, OpKind;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : Fault, MemNode, MemVfs;

    auto vfs = new MemVfs(new MemNode[512], new ubyte[1 << 18]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
    alias S = Store!(typeof(build.value));
    S store;
    assert(S.open(build.value, "test", store));
    scope (exit)
        store.close();
    assert(store.putBlob("a", "t", cast(const(ubyte)[]) "aaaa"), store.note);
    assert(store.putBlob("b", "t", cast(const(ubyte)[]) "bbbbbb"), store.note);
    store.releaseLeases();
    bool none(string) => false;

    // The flush of `trash/` fails: what moved is evicted, nothing is freed,
    // and the owner stops making durable changes (ST31): nothing more moves.
    assert(vfs.injectFault(Fault(OpKind.fsync, "trash", 0, uint.max, ErrorKind.other, 5)));
    auto report = store.evict(0, 1UL << 30, &none, reclaim: true);
    vfs.clearFaults();
    assert(report.evicted.length == 1 && report.reclaimedBytes == 0 && store.durableStopped, text(report));
    assert(store.evict(0, 1UL << 30, &none, reclaim: true).evicted.length == 0);

    // Another owner, whose flushes succeed: what is deleted is counted.
    S fresh;
    assert(S.open(build.value, "fresh", fresh));
    scope (exit)
        fresh.close();
    assert(fresh.putBlob("c", "t", cast(const(ubyte)[]) "cc"), fresh.note);
    fresh.releaseLeases();
    report = fresh.evict(0, 1UL << 30, &none, reclaim: true);
    assert(report.evicted.canFind("c") && report.reclaimedBytes >= 2, text(report));
}

/// ST19: a removal that chose a generation by its record decides again
/// under its mark: when another generation took the key meanwhile (the
/// first moved, a new one installed), one its selector does not match, it
/// moves nothing.
@("store.ST19.removalDecidesAgainUnderItsMark")
@system unittest
{
    import sparkles.store.seal : removeStoreTree;
    import std.path : buildPath;
    import std.process : environment, thisProcessID;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.types : DotDotPolicy, ResolvePolicy, SymlinkPolicy;
    import sparkles.event_horizon.sys : BlockingVfs;

    const tmp = environment.get("TMPDIR", "/tmp");
    const name = text("sparkles-store-st19-", thisProcessID);
    scope (exit)
        removeStoreTree(buildPath(tmp, name));
    auto vfs = new BlockingVfs;
    auto root = openRoot!(Rights.all)(vfs, tmp, ambientAuthority(),
        ResolvePolicy(SymlinkPolicy.beneath, DotDotPolicy.reject));
    auto build = root.value.walkAll(name ~ "/build");
    alias S = Store!(typeof(build.value));
    S store, other;
    assert(S.open(build.value, "remover", store));
    assert(S.open(build.value, "other", other));
    scope (exit)
    {
        store.close();
        other.close();
    }
    assert(other.putBlob("k", "old-task", cast(const(ubyte)[]) "one"), other.note);
    assert(other.putBlob("staged", "new-task", cast(const(ubyte)[]) "two"), other.note);
    other.releaseLeases();
    // After the removal chose `k` by its task and marked it, the generation
    // it chose leaves and another, of another task, takes the key: as a
    // publication whose check came before the mark installs after it.
    auto results = build.value.walk(layoutDir ~ "/results");
    store.afterMark = (string key) {
        if (key != "k")
            return;
        assert(!results.value.renameAt("k", results.value, "k-gone").hasError);
        assert(!results.value.renameAt("staged", results.value, "k").hasError);
    };
    string[] held;
    const removed = store.remove((ref const ResultRecord r) => r.task == "old-task", null, held);
    store.afterMark = null;
    assert(!removed.length, text("the removal moved a generation it did not choose: ", removed));
    string record;
    assert(readAll(build.value, layoutDir ~ "/results/k/record", record) && record.canFind("new-task"));
}

/// BGK9, BGA7 (codex review 30, blocker 2): a format-8 record is another
/// format's: its library names were read by a parser that took a list read
/// in part for a known one, so none of it is trusted, and a lookup serves
/// none of it.
@("store.formatVersion.formatEightIsAnotherFormat")
@safe pure unittest
{
    ResultRecord r;
    r.task = "t";
    r.resultKey = "k";
    r.generation = "00000000000000000000000000000000";
    r.keepDiagnostics(null);
    const current = r.text;
    ResultRecord back;
    assert(parseRecord(current, back));
    const old = wholeRecord(recordBody(current).idup.replace(text("format ", formatVersion, "\n"), "format 8\n"));
    assert(!parseRecord(old, back) && otherFormat(old), "a format-8 record was read as this format's");
}

/// ST7, ST35: a result record names its generation, 32 hexadecimal digits,
/// and ends with `end <digest>`, BLAKE3 of every byte before that line.
/// A record whose last line is missing or whose digest does not match is
/// cut short; one whole but in another format is `other`, and only a whole
/// one is ever judged by its format.
@("store.ST35.recordSaysItIsWhole")
@safe unittest
{
    import std.string : lastIndexOf;
    import sparkles.base.hash.blake3 : blake3;
    import sparkles.store.owners : isOwnerName;

    ResultRecord r;
    r.task = "t";
    r.declaredKey = "d";
    r.resultKey = "k";
    r.generation = "0123456789abcdef0123456789abcdef";
    const text_ = r.text;
    ResultRecord back;
    assert(parseRecord(text_, back) && back == r);
    // The last line is the digest of everything before it.
    const cut = text_[0 .. $ - 1].lastIndexOf('\n') + 1;
    assert(text_[cut .. $] == "end " ~ hexOf(blake3(cast(const(ubyte)[]) text_[0 .. cut])) ~ "\n");
    // Cut short, or a byte changed: not a record.
    assert(!parseRecord(text_[0 .. cut], back));
    auto changed = text_.dup;
    changed[cut - 3] = changed[cut - 3] == 'a' ? 'b' : 'a';
    assert(!parseRecord(changed, back));
    // No generation: not a record of this format.
    ResultRecord none = r;
    none.generation = null;
    assert(!parseRecord(none.text, back));
    // Another format, whole: `other`; cut short, it is not judged by format.
    import std.array : replace;
    const body_ = text_[0 .. cut].replace(text("format ", formatVersion, "\n"), "format 99\n");
    const whole = body_ ~ "end " ~ hexOf(blake3(cast(const(ubyte)[]) body_)) ~ "\n";
    assert(!parseRecord(whole, back) && otherFormat(whole));
    assert(!otherFormat(body_));
}

/// ST7: each publication draws a new generation id.
@("store.ST7.publicationsCarryNewGenerations")
@system unittest
{
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : MemNode, MemVfs;
    import sparkles.store.owners : isOwnerName;

    auto vfs = new MemVfs(new MemNode[512], new ubyte[1 << 18]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
    alias S = Store!(typeof(build.value));
    S store;
    assert(S.open(build.value, "test", store));
    scope (exit)
        store.close();
    assert(store.putBlob("a", "t", cast(const(ubyte)[]) "x"), store.note);
    assert(store.putBlob("b", "t", cast(const(ubyte)[]) "x"), store.note);
    auto a = store.publishedRecord("a"), b = store.publishedRecord("b");
    assert(a !is null && b !is null);
    assert(isOwnerName(a.generation) && isOwnerName(b.generation) && a.generation != b.generation);
}

/// ST16: a lookup reports exactly one outcome, the first that applies:
/// `busy` (a live mark), `absent`, `unreadable`, `other`, `corrupt`, `hit`.
@("store.ST16.lookupOutcomes")
@system unittest
{
    import std.conv : octal;
    import std.file : append, setAttributes, write;
    import sparkles.store.seal : removeStoreTree;
    import std.path : buildPath;
    import std.process : environment, thisProcessID;
    import core.sys.posix.unistd : geteuid;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.types : DotDotPolicy, ResolvePolicy, SymlinkPolicy;
    import sparkles.event_horizon.sys : BlockingVfs;

    const tmp = environment.get("TMPDIR", "/tmp");
    const name = text("sparkles-store-st16-", thisProcessID);
    scope (exit)
        removeStoreTree(buildPath(tmp, name));
    auto vfs = new BlockingVfs;
    auto root = openRoot!(Rights.all)(vfs, tmp, ambientAuthority(),
        ResolvePolicy(SymlinkPolicy.beneath, DotDotPolicy.reject));
    auto build = root.value.walkAll(name ~ "/build");
    alias S = Store!(typeof(build.value));
    S store, other;
    assert(S.open(build.value, "lookups", store));
    assert(S.open(build.value, "other", other));
    scope (exit)
    {
        store.close();
        other.close();
    }
    const results = buildPath(tmp, name, "build", layoutDir, "results");
    foreach (k; ["hit", "marked", "cut", "foreign", "lost", "locked"])
        assert(other.putBlob(k, "t", cast(const(ubyte)[]) "bytes"), other.note);
    other.releaseLeases();
    LookupOutcome outcome;

    assert(store.find("hit", null, outcome) !is null && outcome == LookupOutcome.hit);
    assert(store.find("never", null, outcome) is null && outcome == LookupOutcome.absent);
    assert(other.mark("marked"));
    assert(store.find("marked", null, outcome) is null && outcome == LookupOutcome.busy);
    // Cut short: the record's last line is gone.
    {
        import std.file : readText;

        const rec = buildPath(results, "cut", "record");
        const text_ = readText(rec);
    unsealPath(buildPath(tmp, name)); // ST8: edited by hand
        write(rec, text_[0 .. $ - 10]);
    }
    assert(store.find("cut", null, outcome) is null && outcome == LookupOutcome.corrupt);
    // A whole record in another format: `other`, left in place.
    {
        import std.array : replace;
        import std.file : readText;

        const rec = buildPath(results, "foreign", "record");
        write(rec, wholeRecord(recordBody(readText(rec)).idup.replace(text("format ", formatVersion, "\n"), "format 99\n")));
    }
    assert(store.find("foreign", null, outcome) is null && outcome == LookupOutcome.other);
    assert(store.published("foreign"));
    append(buildPath(results, "lost", "out", "blob"), "x");
    assert(store.find("lost", null, outcome) is null && outcome == LookupOutcome.corrupt);
    if (geteuid() != 0)
    {
        const rec = buildPath(results, "locked", "record");
        setAttributes(rec, 0);
        scope (exit)
            setAttributes(rec, octal!644);
        assert(store.find("locked", null, outcome) is null && outcome == LookupOutcome.unreadable);
    }
}

/// BGA7, ST16 (codex review 31, finding 6; agy review 31, finding 5): a
/// record file holds no more than the store's bound, here lowered. A blob
/// whose record would be longer is not published, so no reader refuses
/// what was installed. A longer whole record of another format, which
/// that format may allow, is another format, left in place; one of this
/// format, or one cut short, is damaged.
@("store.BGA7.aLongerRecordIsJudgedByItsFormat")
@system unittest
{
    import std.array : replace;
    import std.file : readText, write;
    import sparkles.store.seal : removeStoreTree;
    import std.path : buildPath;
    import std.process : environment, thisProcessID;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.types : DotDotPolicy, ResolvePolicy, SymlinkPolicy;
    import sparkles.event_horizon.sys : BlockingVfs;

    const tmp = environment.get("TMPDIR", "/tmp");
    const name = text("sparkles-store-long-record-", thisProcessID);
    scope (exit)
        removeStoreTree(buildPath(tmp, name));
    auto vfs = new BlockingVfs;
    auto root = openRoot!(Rights.all)(vfs, tmp, ambientAuthority(),
        ResolvePolicy(SymlinkPolicy.beneath, DotDotPolicy.reject));
    auto build = root.value.walkAll(name ~ "/build");
    alias S = Store!(typeof(build.value));
    S store, other;
    assert(S.open(build.value, "lookups", store));
    assert(S.open(build.value, "other", other));
    scope (exit)
    {
        store.close();
        other.close();
    }
    enum ulong bound = 4096;
    store.recordBytesAtMost = bound;

    // Publication keeps to the bound.
    assert(!store.putBlob("long-task", "t" ~ replicate("x", bound), cast(const(ubyte)[]) "bytes"),
        "a record longer than its readers take was published");
    assert(store.note.canFind("longer than a record holds"), store.note);
    assert(!store.published("long-task"));

    const results = buildPath(tmp, name, "build", layoutDir, "results");
    foreach (k; ["foreign", "ours", "cut"])
        assert(other.putBlob(k, "t", cast(const(ubyte)[]) "bytes"), other.note);
    other.releaseLeases();
    unsealPath(buildPath(tmp, name)); // ST8: edited by hand
    const pad = "pad " ~ replicate("y", 2 * bound) ~ "\n";
    string body_(string k)
        => recordBody(readText(buildPath(results, k, "record"))).idup ~ pad;
    const foreign = wholeRecord(body_("foreign").replace(text("format ", formatVersion, "\n"), "format 8\n"));
    write(buildPath(results, "foreign", "record"), foreign);
    write(buildPath(results, "ours", "record"), wholeRecord(body_("ours")));
    const cut = wholeRecord(body_("cut").replace(text("format ", formatVersion, "\n"), "format 8\n"));
    write(buildPath(results, "cut", "record"), cut[0 .. $ - 10]);

    LookupOutcome outcome;
    assert(store.find("foreign", null, outcome) is null && outcome == LookupOutcome.other,
        text("a longer whole record of another format was ", outcome));
    assert(store.find("ours", null, outcome) is null && outcome == LookupOutcome.corrupt, text(outcome));
    assert(store.find("cut", null, outcome) is null && outcome == LookupOutcome.corrupt, text(outcome));
    // Verification condemns neither another format's record nor moves it.
    store.releaseLeases();
    assert(!store.verify(["foreign"]).length, "verification condemned another format's record");
    assert(readText(buildPath(results, "foreign", "record")) == foreign);
}

/// BGS10, ST16 (codex review 32, finding 11): a record's version line is
/// read by one grammar whether the record is within the bound or longer:
/// a whole record naming a format of 21 digits is another format either
/// side of it, never damaged on one side and another format on the other.
@("store.BGA7.oneFormatGrammarEitherSideOfTheBound")
@system unittest
{
    import std.array : replace;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : MemNode, MemVfs;

    auto vfs = new MemVfs(new MemNode[512], new ubyte[1 << 18]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
    alias S = Store!(typeof(build.value));
    S store, other;
    assert(S.open(build.value, "lookups", store));
    assert(S.open(build.value, "other", other));
    scope (exit)
    {
        store.close();
        other.close();
    }
    enum ulong bound = 4096;
    store.recordBytesAtMost = bound;
    foreach (k; ["short", "long"])
        assert(other.putBlob(k, "t", cast(const(ubyte)[]) "bytes"), other.note);
    other.releaseLeases();
    const results = "build/" ~ layoutDir ~ "/results/";
    string wide(string k, string pad)
        => wholeRecord(recordBody(cast(string) vfs.contents(results ~ k ~ "/record")).idup
            .replace(text("format ", formatVersion, "
"), "format 123456789012345678901
") ~ pad);
    assert(vfs.writeFile(results ~ "short/record", cast(const(ubyte)[]) wide("short", "")));
    assert(vfs.writeFile(results ~ "long/record",
        cast(const(ubyte)[]) wide("long", "pad " ~ replicate("y", 2 * bound) ~ "
")));
    LookupOutcome outcome;
    assert(store.find("short", null, outcome) is null && outcome == LookupOutcome.other, text(outcome));
    assert(store.find("long", null, outcome) is null && outcome == LookupOutcome.other,
        text("a longer whole record of another format was ", outcome));
}

/// BGA7, ST16 (agy review 32, finding 11): a longer whole record of another
/// format reads as its version line's stand-in whatever bound the reader
/// asks for, one below the stand-in's own length too: never as damaged.
@("store.BGA7.aStandInIsReadUnderAnyBound")
@system unittest
{
    import std.array : replace;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : MemNode, MemVfs;

    auto vfs = new MemVfs(new MemNode[512], new ubyte[1 << 18]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
    alias S = Store!(typeof(build.value));
    S other;
    assert(S.open(build.value, "other", other));
    scope (exit)
        other.close();
    assert(other.putBlob("eight", "t", cast(const(ubyte)[]) "bytes"), other.note);
    other.releaseLeases();
    const path = "build/" ~ layoutDir ~ "/results/eight/record";
    const eight = wholeRecord(recordBody(cast(string) vfs.contents(path)).idup
        .replace(text("format ", formatVersion, "
"), "format 8
"));
    assert(vfs.writeFile(path, cast(const(ubyte)[]) eight));
    auto dir = build.value.walk(layoutDir ~ "/results/eight");
    assert(!dir.hasError);
    enum ulong atMost = 50; // below the stand-in's own length
    assert(eight.length > atMost && wholeRecord("format 8
").length > atMost);
    string got;
    assert(readRecord(dir.value, "record", got, atMost));
    assert(otherFormat(got), text("a longer record of another format read as damaged: ", got.length, " bytes"));
    // A bound shorter than the version line itself, and a version line
    // longer than the bytes first read, or than the digits a stand-in holds
    // (codex review 33, finding 14; agy review 33, finding 17).
    const body_ = recordBody(eight).idup;
    const rest = body_[body_.indexOf('\n') .. $];
    foreach (number; ["8", replicate("8", 25), replicate("9", 70_000)])
    {
        const record = wholeRecord("format " ~ number ~ rest);
        assert(vfs.writeFile(path, cast(const(ubyte)[]) record));
        foreach (bound; [0UL, 4, 7, 8, 9, 50])
        {
            assert(readRecord(dir.value, "record", got, bound));
            assert(otherFormat(got), text("a longer record of format ", number.length, " digits long read as damaged under ",
                bound, ": ", got.length, " bytes"));
        }
    }
    // This format's, or no format, stays damaged under any bound.
    foreach (first; [text("format ", formatVersion), "format ", "format x", "formats 8"])
    {
        assert(vfs.writeFile(path, cast(const(ubyte)[]) wholeRecord(first ~ rest)));
        foreach (bound; [0UL, 4, 7, 8, 9, 50])
        {
            assert(readRecord(dir.value, "record", got, bound));
            assert(!otherFormat(got), text(first, " read as another format under ", bound));
        }
    }
}

/// BGS10, ST16 (codex review 33, finding 14): one grammar reads a version
/// line, whether it is in hand whole or arrives a byte at a time.
@("store.BGS10.aVersionLineIsReadByOneGrammar")
@safe pure unittest
{
    foreach (source; ["format 8\nx", "format 10\n", "format \n", "format 8", "format 8 \n", "Format 8\n",
        "format 0010\n", "format 123456789012345678901234567890\n", ""])
    {
        VersionLine piecewise;
        foreach (c; source)
            piecewise.put(c);
        const named = formatNamed(source);
        assert((named !is null) == (piecewise.state == VersionLine.State.named), source);
        if (named !is null)
            assert(named.length == piecewise.count && named.startsWith(piecewise.held), source);
    }
    VersionLine ours;
    ours.put(cast(const(ubyte)[]) text("format ", formatVersion, "\n"));
    assert(ours.ours);
}

/// BGA7, ST21 (agy review 32, finding 11): eviction writes no digest record
/// longer than a record file holds. A generation whose record, with the
/// copy of its diagnostics, would be longer than the evicting store's
/// bound moves with none, so no reader is left a record it refuses.
@("store.BGA7.evictionWritesNoDigestRecordPastTheBound")
@system unittest
{
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : MemNode, MemVfs;

    auto vfs = new MemVfs(new MemNode[1024], new ubyte[1 << 19]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
    auto run = build.value.walkAll("run");
    alias S = Store!(typeof(build.value));
    S store, evictor;
    assert(S.open(build.value, "publisher", store));
    assert(S.open(build.value, "evictor", evictor));
    scope (exit)
    {
        store.close();
        evictor.close();
    }
    {
        auto dir = run.value.walkAll("t");
        ResultRecord r;
        r.task = "t";
        r.resultKey = "k";
        r.status = 1;
        r.keepDiagnostics(cast(const(ubyte)[]) ("error: " ~ replicate("x", 2000) ~ "
"));
        assert(store.publish(run.value, "t", r, "x") !is null, store.note);
        store.releaseLeases();
    }
    const v = "build/" ~ layoutDir;
    const recordLength = vfs.contents(v ~ "/results/k/record").length;
    // The record fits the evicting store's bound; with its copy it would not.
    evictor.recordBytesAtMost = recordLength + 100;
    bool none(string) => false;
    const report = evictor.evict(0, 1UL << 30, &none, true);
    assert(report.evicted == ["k"], text(report));
    assert(!vfs.exists(v ~ "/records/k"), text("a digest record of ", vfs.contents(v ~ "/records/k").length,
        " bytes was written past the bound of ", evictor.recordBytesAtMost));
    assert(evictor.record("k") is null);
}

/// ST16: a digest record serves a key only at one instant with no
/// generation at the key and that record in place: one read while a
/// generation is published at the key, or replaced after it was read, is
/// a miss.
@("store.ST16.digestRecordDoubleCollect")
@system unittest
{
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : MemNode, MemVfs;

    auto vfs = new MemVfs(new MemNode[512], new ubyte[1 << 18]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
    alias S = Store!(typeof(build.value));
    S store, other;
    assert(S.open(build.value, "reader", store));
    assert(S.open(build.value, "other", other));
    scope (exit)
    {
        store.close();
        other.close();
    }
    // Evicted: `k` has a digest record and no generation.
    assert(other.putBlob("k", "t", cast(const(ubyte)[]) "bytes"), other.note);
    other.releaseLeases();
    bool none(string) => false;
    assert(other.evict(0, 1UL << 30, &none).evicted == ["k"]);
    assert(store.record("k") !is null, "the digest record serves an evicted key");

    // A generation published at the key after the record was read: no
    // instant had both, so the record does not serve.
    store.afterDigestRecordRead = (string key) {
        assert(other.putBlob("k", "t", cast(const(ubyte)[]) "again"), other.note);
        other.releaseLeases();
    };
    assert(store.record("k") is null, "a digest record served beside a generation");
    store.afterDigestRecordRead = null;

    // Evicted again, then the record replaced after it was read.
    assert(other.evict(0, 1UL << 30, &none).evicted == ["k"]);
    auto records = build.value.walk(layoutDir ~ "/records");
    store.afterDigestRecordRead = (string key) {
        string source;
        assert(readAll(records.value, "k", source));
        assert(!records.value.unlinkAt("k").hasError);
        assert(!records.value.writeFileAtomic("k", source).hasError);
    };
    assert(store.record("k") is null, "a replaced digest record served");
    store.afterDigestRecordRead = null;
    assert(store.record("k") !is null);
}

/// ST23, ST24: a generation found corrupt is condemned in place: it stays
/// at the key, `.condemned-<generation>` names it, every lookup of every
/// owner misses it, and the finder refuses it for as long as it runs, its
/// digest record included. A generation without a readable id is condemned
/// as `.condemned-unidentified`. A read-only store reports and writes
/// nothing.
@("store.ST23.condemnInPlace")
@system unittest
{
    import std.file : append, exists, readText, remove, rename, write;
    import sparkles.store.seal : removeStoreTree;
    import std.path : buildPath;
    import std.process : environment, thisProcessID;
    import sparkles.base.vfs.handles : ambientAuthority, Dir, openRoot;
    import sparkles.base.vfs.types : DotDotPolicy, ResolvePolicy, SymlinkPolicy;
    import sparkles.event_horizon.sys : BlockingVfs;

    const tmp = environment.get("TMPDIR", "/tmp");
    const name = text("sparkles-store-st23-", thisProcessID);
    scope (exit)
        removeStoreTree(buildPath(tmp, name));
    auto vfs = new BlockingVfs;
    auto root = openRoot!(Rights.all)(vfs, tmp, ambientAuthority(),
        ResolvePolicy(SymlinkPolicy.beneath, DotDotPolicy.reject));
    auto build = root.value.walkAll(name ~ "/build");
    alias S = Store!(typeof(build.value));
    S pub, finder, third;
    assert(S.open(build.value, "publisher", pub));
    assert(S.open(build.value, "finder", finder));
    assert(S.open(build.value, "third", third));
    scope (exit)
    {
        pub.close();
        finder.close();
        third.close();
    }
    const v7 = buildPath(tmp, name, "build", layoutDir);
    foreach (k; ["k", "nameless", "ro"])
        assert(pub.putBlob(k, "t", cast(const(ubyte)[]) "bytes"), pub.note);
    pub.releaseLeases();
    const gen = pub.publishedRecord("k").generation;
    pub.releaseLeases();

    unsealPath(buildPath(tmp, name)); // ST8: edited by hand
    append(buildPath(v7, "results", "k", "out", "blob"), "x");
    LookupOutcome outcome;
    assert(finder.find("k", null, outcome) is null && outcome == LookupOutcome.corrupt);
    assert(exists(buildPath(v7, "results", "k")), "the corrupt generation moved");
    assert(exists(buildPath(v7, "leases", "k", ".condemned-" ~ gen)), "no condemnation names it");
    assert(third.find("k", null, outcome) is null && outcome == LookupOutcome.corrupt, "another owner used it");
    assert(finder.find("k", null, outcome) is null && outcome == LookupOutcome.corrupt);

    // The finder's process refuses the generation's digest record, in every
    // store value of it (another process, which never saw the corruption,
    // may use it).
    const record = readText(buildPath(v7, "results", "k", "record"));
    rename(buildPath(v7, "results", "k"), buildPath(v7, "trash", "k-test"));
    unsealPath(buildPath(tmp, name)); // ST8: edited by hand
    write(buildPath(v7, "records", "k"), record);
    assert(finder.record("k") is null, "a refused generation's digest record served");
    assert(third.record("k") is null, "another store value of the process served it");

    // No readable record: unidentified.
    remove(buildPath(v7, "results", "nameless", "record"));
    assert(finder.find("nameless", null, outcome) is null && outcome == LookupOutcome.corrupt);
    assert(exists(buildPath(v7, "leases", "nameless", ".condemned-unidentified")));
    assert(exists(buildPath(v7, "results", "nameless")));

    // A read-only store reports, and writes nothing.
    append(buildPath(v7, "results", "ro", "out", "blob"), "x");
    {
        alias RO = Store!(Dir!(BlockingVfs, Rights.readOnly));
        RO ro;
        assert(RO.openReadOnly(build.value, ro));
        scope (exit)
            ro.close();
        assert(ro.find("ro", null, outcome) is null && outcome == LookupOutcome.corrupt);
    }
    assert(!exists(buildPath(v7, "leases", "ro")), "a read-only store condemned");
}

/// ST25, ST24: garbage collection moves a condemned generation nobody
/// holds, then, after flushing `results/` and `trash/`, removes its
/// condemnation, so the key takes a new publication. One held by another
/// owner stays, condemned. A stale condemnation (no generation at the key)
/// goes too.
@("store.ST25.condemnedMovesWhenFree")
@system unittest
{
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : MemNode, MemVfs;

    auto vfs = new MemVfs(new MemNode[1024], new ubyte[1 << 18]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
    alias S = Store!(typeof(build.value));
    S store, holder;
    assert(S.open(build.value, "collector", store));
    assert(S.open(build.value, "holder", holder));
    scope (exit)
    {
        store.close();
        holder.close();
    }
    const v7 = "build/" ~ layoutDir;
    foreach (k; ["free", "held"])
        assert(holder.putBlob(k, "t", cast(const(ubyte)[]) "bytes"), holder.note);
    holder.releaseLeases();
    assert(holder.find("held") !is null); // the holder keeps `held`
    const freeGen = store.publishedRecord("free").generation;
    store.releaseLeases();
    foreach (k; ["free", "held"])
        vfs.writeFile(v7 ~ "/results/" ~ k ~ "/out/blob", cast(const(ubyte)[]) "changed");
    assert(store.find("free") is null && store.find("held") is null);
    store.releaseLeases();
    assert(vfs.exists(v7 ~ "/leases/free/" ~ S.condemnedPrefix ~ freeGen));
    // A stale condemnation: no generation at its key.
    vfs.writeFile(v7 ~ "/leases/stale/" ~ S.condemnedPrefix ~ "0123456789abcdef0123456789abcdef", null);

    cast(void) store.collectGarbage(null);
    assert(!vfs.exists(v7 ~ "/results/free"), "a free condemned generation stayed");
    assert(!vfs.exists(v7 ~ "/leases/free/" ~ S.condemnedPrefix ~ freeGen), "its condemnation stayed");
    assert(vfs.exists(v7 ~ "/results/held"), "a held condemned generation moved");
    assert(!vfs.exists(v7 ~ "/leases/stale/" ~ S.condemnedPrefix ~ "0123456789abcdef0123456789abcdef"));
    // The key takes a new publication.
    assert(holder.putBlob("free", "t", cast(const(ubyte)[]) "new"), holder.note);
}

/// ST19, ST23: an eviction decides again under its mark. A generation that
/// is not the one it chose stays; one condemned meanwhile moves without a
/// digest record; a valid one leaves the record it read there.
/// ST19 (codex review 24, on review 23's future-format pin; review 25): an
/// entry of another format is pinned by the change time it names, and one
/// inspected under its mark without a change time is not moved. A valid
/// generation, decided by its id, needs none, and is evicted on a backend
/// that reports none.
@("store.ST19.noPinWithoutAChangeTime")
@system unittest
{
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : MemNode, MemVfs;

    auto vfs = new MemVfs(new MemNode[1024], new ubyte[1 << 18]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
    alias S = Store!(typeof(build.value));
    S store;
    assert(S.open(build.value, "evictor", store));
    scope (exit)
        store.close();
    const v7 = "build/" ~ layoutDir;
    foreach (k; ["k", "f"])
        assert(store.putBlob(k, "t", cast(const(ubyte)[]) "bytes"), store.note);
    store.releaseLeases();
    // `f` of another format: chosen while change times are reported.
    {
        string record;
        assert(readAll(build.value, layoutDir ~ "/results/f/record", record));
        const other = wholeRecord(recordBody(record).idup.replace(text("format ", formatVersion, "\n"), "format 99\n"));
        assert(vfs.remove(v7 ~ "/results/f/record"));
        assert(vfs.writeFile(v7 ~ "/results/f/record", cast(const(ubyte)[]) other));
    }
    // Inspected under its mark, without them.
    store.afterMark = (string key) { vfs.omitsCtime = true; };
    scope (exit)
        store.afterMark = null;
    bool dead(string) => false;
    const r = store.evict(0, 1UL << 40, &dead);
    vfs.omitsCtime = false;
    assert(r.evicted.canFind("k"), text("a valid generation without a change time was kept: ", r.evicted, " ",
        store.note));
    assert(!r.evicted.canFind("f") && vfs.exists(v7 ~ "/results/f"),
        text("an entry of another format was moved without the change time its pin names: ", r.evicted));
    // Chosen without change times, inspected with them: left, and said to be
    // inconclusive, as either reading without one is (codex review 26).
    store.afterMark = (string key) { vfs.omitsCtime = false; };
    vfs.omitsCtime = true;
    const again = store.evict(0, 1UL << 40, &dead);
    vfs.omitsCtime = false;
    assert(!again.evicted.canFind("f") && vfs.exists(v7 ~ "/results/f"), text(again.evicted));
    assert(again.inconclusive.canFind("f"), text("an entry chosen without a change time was left unreported: ",
        again.inconclusive));
}

@("store.ST19.evictionDecidesUnderItsMark")
@system unittest
{
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : MemNode, MemVfs;

    auto vfs = new MemVfs(new MemNode[1024], new ubyte[1 << 18]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
    alias S = Store!(typeof(build.value));
    S store, other;
    assert(S.open(build.value, "evictor", store));
    assert(S.open(build.value, "other", other));
    scope (exit)
    {
        store.close();
        other.close();
    }
    const v7 = "build/" ~ layoutDir;
    auto results = build.value.walk(layoutDir ~ "/results");
    auto staging = build.value.walk(layoutDir ~ "/staging");
    // Two generations of `swapped`, both of whose records name it: the
    // second waits in `staging/`, out of the eviction's sight.
    assert(other.putBlob("swapped", "t", cast(const(ubyte)[]) "later"), other.note);
    assert(!results.value.renameAt("swapped", staging.value, "spare").hasError);
    foreach (k; ["swapped", "condemned", "valid"])
        assert(other.putBlob(k, "t", cast(const(ubyte)[]) "bytes"), other.note);
    other.releaseLeases();
    string condemnedFile;
    store.afterMark = (string key) {
        if (key == "swapped")
        {
            // Another generation took the key after the eviction chose it.
            assert(!results.value.renameAt("swapped", staging.value, "swapped-old").hasError);
            assert(!staging.value.renameAt("spare", results.value, "swapped").hasError);
        }
        else if (key == "condemned")
        {
            condemnedFile = v7 ~ "/leases/condemned/" ~ S.condemnedPrefix
                ~ other.publishedRecord("condemned").generation;
            vfs.writeFile(condemnedFile, null);
        }
    };
    bool none(string) => false;
    const report = store.evict(0, 1UL << 30, &none);
    store.afterMark = null;
    assert(!report.evicted.canFind("swapped") && vfs.exists(v7 ~ "/results/swapped"), text(report));
    assert(report.evicted.canFind("condemned") && !vfs.exists(v7 ~ "/records/condemned"),
        "a condemned generation left a digest record");
    // Its condemnation went with it, before the mark (codex review 17,
    // finding 15).
    assert(condemnedFile.length && !vfs.exists(condemnedFile), "a moved generation's condemnation stayed");
    assert(report.evicted.canFind("valid") && vfs.exists(v7 ~ "/records/valid"));
}

/// ST35: every record file the store writes ends with `end <digest>`, and
/// one cut short reads as absent: a manifest list, a preimage, a whole-run
/// record and `recency.log`.
@("store.ST35.everyRecordFileIsWhole")
@system unittest
{
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : MemNode, MemVfs;

    auto vfs = new MemVfs(new MemNode[1024], new ubyte[1 << 18]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
    alias S = Store!(typeof(build.value));
    S store;
    assert(S.open(build.value, "test", store));
    scope (exit)
        store.close();
    const v7 = "build/" ~ layoutDir;
    bool whole(string path) => recordBody(cast(const(char)[]) vfs.contents(path)) !is null;
    void cut(string path)
    {
        const c = vfs.contents(path);
        vfs.writeFile(path, c[0 .. $ - 3]);
    }

    Manifest m;
    m.files = [ManifestEntry("libs/a.d")];
    store.useManifest("declared", m, "result");
    assert(whole(v7 ~ "/manifests/declared"));
    assert(store.manifests("declared").length == 1);
    cut(v7 ~ "/manifests/declared");
    assert(!store.manifests("declared").length, "a manifest list cut short was read");

    store.recordPreimage("task:a", "preimage bytes\n");
    assert(store.preimage("task:a") == "preimage bytes\n");
    bool listed;
    auto preimageDir = build.value.walk(layoutDir ~ "/preimages");
    auto preimages = listNames(preimageDir.value, listed);
    assert(preimages.length == 1 && whole(v7 ~ "/preimages/" ~ preimages[0]));
    cut(v7 ~ "/preimages/" ~ preimages[0]);
    assert(store.preimage("task:a") is null, "a preimage cut short was read");

    store.keepFastRecord("run", "the record\n");
    assert(store.fastRecord("run") == "the record\n" && whole(v7 ~ "/fast/run"));
    cut(v7 ~ "/fast/run");
    assert(store.fastRecord("run") is null, "a whole-run record cut short was read");
}

/// ST21: a change that can make a manifest droppable is bracketed: a
/// `retiring/` entry exists while it runs, and the prune token is replaced
/// after it. A prune neither certifies nor skips while `retiring/` lists an
/// entry, whatever `pruned` says.
@("store.ST21.retirementsAndPrunes")
@system unittest
{
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : MemNode, MemVfs;

    auto vfs = new MemVfs(new MemNode[1024], new ubyte[1 << 18]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
    alias S = Store!(typeof(build.value));
    S store;
    assert(S.open(build.value, "test", store));
    scope (exit)
        store.close();
    const v7 = "build/" ~ layoutDir;
    string token() => cast(string) vfs.contents(v7 ~ "/" ~ pruneToken).idup;
    size_t retiringEntries()
    {
        bool listed;
        auto dir = build.value.walk(layoutDir ~ "/retiring");
        return dir.hasError ? 0 : listNames(dir.value, listed).length;
    }

    foreach (k; ["a", "b"])
        assert(store.putBlob(k, "t", cast(const(ubyte)[]) k), store.note);
    store.releaseLeases();
    size_t dropped;
    store.pruneManifests(dropped); // a first token, certified
    const before = token();

    // The removal of `a`: its entry is listed while it moves, gone after,
    // and the token is new.
    size_t during;
    store.beforeTrash = (string key) { during = retiringEntries(); };
    string[] held;
    assert(store.remove((ref const ResultRecord r) => r.resultKey == "a", null, held,
        (string key) => store.handOffCount(key)) == ["a"]);
    store.beforeTrash = null;
    assert(during == 1, "no retiring/ entry during the change");
    assert(retiringEntries() == 0, "the entry stayed");
    assert(token() != before, "the token was not replaced");

    // A manifest that is droppable, after a certified prune; then a
    // retiring/ entry of a change under way: the prune must scan, not skip.
    Manifest m;
    m.files = [ManifestEntry("x.d")];
    store.useManifest("declared", m, "b");
    store.pruneManifests(dropped); // certifies: `b` is published
    vfs.writeFile(v7 ~ "/retiring/0123456789abcdef0123456789abcdef-1", null);
    // `b` leaves with no token change, as a change still under way would.
    vfs.remove(v7 ~ "/results/b");
    dropped = 0;
    store.pruneManifests(dropped);
    assert(dropped == 1, "a prune skipped while a retiring/ entry was listed");

    // Garbage collection settles a dead owner's entry: a new token, then the
    // entry gone.
    const settledFrom = token();
    cast(void) store.collectGarbage(null);
    assert(retiringEntries() == 0, "a dead owner's retiring/ entry stayed");
    assert(token() != settledFrom, "the entry went without a new token");
}

/// ST34 (codex review 26): what the owner's close could not do is said in
/// the store's note, never dropped.
@("store.ST34.anOwnerCloseFailureIsSaid")
@system unittest
{
    import sparkles.base.io.errors : OpKind;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : Fault, MemNode, MemVfs;

    auto vfs = new MemVfs(new MemNode[1024], new ubyte[1 << 18]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
    alias S = Store!(typeof(build.value));
    S store;
    assert(S.open(build.value, "test", store));
    // The owner file's own stat at close fails: the name cannot be decided.
    assert(vfs.injectFault(Fault(OpKind.statAt, store.ownerName, 0, 1, ErrorKind.other, 5)));
    assert(store.close());
    const fired = vfs.faultsFired;
    vfs.clearFaults();
    assert(fired == 1, "the owner close's stat was not the one failed");
    assert(store.note.canFind("its owner file could not be closed"), "an owner close that failed said nothing: "
        ~ store.note);
}

/// ST34 (codex review 17, finding 1): a close asked for from inside an
/// operation of the same store (a removal's selector) is refused: the
/// owner stays alive until that operation ends. A refused operation never
/// reads as a success: `holdAll` on a closed store names a key it missed.
@("store.ST34.closeInsideAnOperationRefused")
@system unittest
{
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : MemNode, MemVfs;

    auto vfs = new MemVfs(new MemNode[1024], new ubyte[1 << 18]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
    alias S = Store!(typeof(build.value));
    S store;
    assert(S.open(build.value, "test", store));
    assert(store.putBlob("k", "t", cast(const(ubyte)[]) "x"), store.note);
    store.releaseLeases();
    const ownerFile = "build/" ~ layoutDir ~ "/owners/" ~ store.ownerName;
    bool tried, closedInside = true;
    bool selector(ref const ResultRecord r)
    {
        if (!tried)
        {
            tried = true;
            closedInside = store.close();
        }
        return true;
    }
    string[] held;
    cast(void) store.remove(&selector, null, held, (string key) => store.handOffCount(key));
    assert(tried && !closedInside, "a close inside an operation went through");
    assert(vfs.exists(ownerFile), "the owner died inside its own operation");
    assert(store.close() && !vfs.exists(ownerFile));
    assert(store.holdAll(["k"]) == "k", "a closed store's holdAll read as a success");
}

/// ST18 (codex review 17, finding 2): a blob replacement passes over its
/// owner's own holds only on its caller's word. A path to the blob handed
/// out by a lookup keeps it in place while that consumer may run.
@("store.ST18.blobReplacementNeedsTheCallersWord")
@system unittest
{
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : MemNode, MemVfs;

    auto vfs = new MemVfs(new MemNode[1024], new ubyte[1 << 18]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
    alias S = Store!(typeof(build.value));
    S store;
    assert(S.open(build.value, "test", store));
    scope (exit)
        store.close();
    assert(store.putBlob("k", "t", cast(const(ubyte)[]) "one"), store.note);
    store.releaseLeases();
    assert(store.find("k") !is null); // its path handed to a consumer

    // No word: the consumer's hold keeps it.
    assert(!store.putBlob("k", "t", cast(const(ubyte)[]) "two", "blob", true) && store.replaceWaits);
    ubyte[] bytes;
    assert(store.readBlob("k", bytes) && bytes == cast(const(ubyte)[]) "one");
    // A word given once the consumer finished: replaced.
    const word = store.handOffCount("k");
    assert(store.putBlob("k", "t", cast(const(ubyte)[]) "two", "blob", true, null, word), store.note);
    assert(store.readBlob("k", bytes) && bytes == cast(const(ubyte)[]) "two");
}

/// ST24 (codex review 17, finding 3): the whole-run path's `holdAll` serves
/// no key with a condemnation on disk (as another process leaves one), nor
/// one whose generation this process refused with no condemnation file.
@("store.ST24.holdAllRefusesCondemned")
@system unittest
{
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : MemNode, MemVfs;

    auto vfs = new MemVfs(new MemNode[1024], new ubyte[1 << 18]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
    alias S = Store!(typeof(build.value));
    S store;
    assert(S.open(build.value, "test", store));
    scope (exit)
        store.close();
    foreach (k; ["ok", "ondisk", "refused"])
        assert(store.putBlob(k, "t", cast(const(ubyte)[]) k), store.note);
    store.releaseLeases();
    assert(store.holdAll(["ok", "ondisk", "refused"]) is null);
    store.releaseLeases();
    vfs.writeFile("build/" ~ layoutDir ~ "/leases/ondisk/" ~ S.condemnedPrefix
        ~ store.publishedRecord("ondisk").generation, null);
    store.releaseLeases();
    assert(store.holdAll(["ok", "ondisk"]) == "ondisk", "a key condemned on disk was held for reuse");
    store.releaseLeases();
    // A lookup sees the file alone, with no refusal by this process.
    assert(!isRefusedKey(store.refusalScope, "ondisk"));
    LookupOutcome outcome;
    assert(store.find("ondisk", null, outcome) is null && outcome == LookupOutcome.corrupt,
        "a lookup served a generation condemned only on disk");
    store.releaseLeases();
    refuse(store.refusalScope, "refused", store.publishedRecord("refused").generation);
    store.releaseLeases();
    assert(store.holdAll(["ok", "refused"]) == "refused", "a refused generation was held for reuse");
    store.releaseLeases();
    // A replacement's new generation is neither: served again.
    assert(store.putBlob("refused", "t", cast(const(ubyte)[]) "new", "blob", true, null,
        store.handOffCount("refused")), store.note);
    store.releaseLeases();
    assert(store.holdAll(["ok", "refused"]) is null, "a replaced generation stayed refused");
}

/// Codex review 17, finding 8: an operation's results (`note`,
/// `discarded`, `brokenSeen` …) are its thread's: another thread's
/// operation on the same store neither overwrites nor sees them.
@("store.resultsAreTheCallingThreads")
@system unittest
{
    import core.thread : Thread;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : MemNode, MemVfs;

    auto vfs = new MemVfs(new MemNode[1024], new ubyte[1 << 18]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
    alias S = Store!(typeof(build.value));
    S store;
    assert(S.open(build.value, "test", store));
    scope (exit)
        store.close();
    store.note = "mine";
    store.discarded = ["corrupt result a: mine"];
    store.brokenSeen = true;
    auto other = new Thread({
        assert(store.note is null && !store.discarded.length && !store.brokenSeen);
        store.note = "theirs";
        store.discarded ~= "corrupt result b: theirs";
    });
    other.start();
    other.join();
    assert(store.note == "mine" && store.discarded == ["corrupt result a: mine"] && store.brokenSeen);
}

/// ST24 (codex review 17, finding 9): a store opens only with an identity
/// for its refusals: where its directory's cannot be read, the open fails,
/// rather than file refusals under a scope another handle never reads.
@("store.ST24.openNeedsAnIdentity")
@system unittest
{
    import sparkles.base.io.errors : OpKind;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : Fault, MemNode, MemVfs;

    auto vfs = new MemVfs(new MemNode[1024], new ubyte[1 << 18]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
    alias S = Store!(typeof(build.value));
    {
        S first;
        assert(S.open(build.value, "test", first));
        first.close();
    }
    // Each stat of the layout in turn fails, once: no open succeeds
    // without the identity.
    foreach (uint skip; 0 .. 16)
    {
        vfs.clearFaults();
        assert(vfs.injectFault(Fault(OpKind.statAt, layoutDir, skip, 1)));
        S store;
        if (S.open(build.value, "test", store))
        {
            assert(store.refusalScope.length && store.refusalScope != "?", "opened with no identity");
            store.close();
        }
    }
    vfs.clearFaults();
}

/// ST36 (codex review 17, finding 9): a child forked while another thread
/// holds the refusal set's lock can still consult it.
@("store.ST36.forkedChildReadsRefusals")
@system unittest
{
    version (linux)
    {
        import core.atomic : atomicLoad, atomicStore;
        import core.sys.posix.signal : kill, SIGKILL;
        import core.sys.posix.sys.wait : waitpid, WEXITSTATUS, WIFEXITED, WNOHANG;
        import core.sys.posix.unistd : _exit, fork;
        import core.thread : Thread;
        import core.time : msecs;

        shared bool holding, done;
        auto holder = new Thread({
            auto g = refusalsOfThisProcess().lock.guard();
            atomicStore(holding, true);
            while (!atomicLoad(done))
                Thread.sleep(1.msecs);
        });
        holder.start();
        while (!atomicLoad(holding))
            Thread.sleep(1.msecs);
        const pid = fork();
        if (pid == 0)
            _exit(isRefused("scope", "k", "g") ? 1 : 0);
        atomicStore(done, true);
        holder.join();
        assert(pid > 0);
        int status;
        foreach (_; 0 .. 500)
        {
            if (waitpid(pid, &status, WNOHANG) == pid)
                break;
            Thread.sleep(10.msecs);
        }
        if (waitpid(pid, &status, WNOHANG) == 0)
        {
            kill(pid, SIGKILL);
            waitpid(pid, &status, 0);
            assert(0, "the child waited for a lock no thread of it holds");
        }
        assert(WIFEXITED(status) && WEXITSTATUS(status) == 0);
    }
}

/// BGS6 (codex review 17, finding 6): a verification is one acquisition per
/// key: its owner's replacement waits for it, so the bytes it rehashes are
/// those of the generation whose record it read.
@("store.BGS6.verifyIsAnAcquisition")
@system unittest
{
    import core.atomic : atomicLoad, atomicStore;
    import core.thread : Thread;
    import core.time : msecs;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : MemNode, MemVfs;

    auto vfs = new MemVfs(new MemNode[1024], new ubyte[1 << 18]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
    alias S = Store!(typeof(build.value));
    S store;
    assert(S.open(build.value, "test", store));
    scope (exit)
        store.close();
    assert(store.putBlob("k", "t", cast(const(ubyte)[]) "one"), store.note);
    store.releaseLeases();
    const word = store.handOffCount("k");
    shared bool replaced;
    Thread other;
    store.duringVerify = (string key) {
        store.duringVerify = null;
        other = new Thread({
            assert(store.putBlob("k", "t", cast(const(ubyte)[]) "two!", "blob", true, null, word), store.note);
            atomicStore(replaced, true);
        });
        other.start();
        Thread.sleep(50.msecs);
        assert(!atomicLoad(replaced), "a replacement went on inside a verification");
    };
    const corrupt = store.verify(["k"]);
    other.join();
    assert(!corrupt.length, "a verification judged one generation's bytes by another's record");
    assert(atomicLoad(replaced));
}

/// BGS6 (codex review 17, finding 6): verification also compares the
/// recorded execute bit, as a lookup does.
@("store.BGS6.verifyChecksTheExecuteBit")
@system unittest
{
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : MemNode, MemVfs;

    auto vfs = new MemVfs(new MemNode[1024], new ubyte[1 << 18]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
    alias S = Store!(typeof(build.value));
    S store;
    assert(S.open(build.value, "test", store));
    scope (exit)
        store.close();
    assert(store.putBlob("k", "t", cast(const(ubyte)[]) "one"), store.note);
    store.releaseLeases();
    vfs.writeFile("build/" ~ layoutDir ~ "/results/k/out/blob", cast(const(ubyte)[]) "one", true);
    assert(store.verify(["k"]) == ["k"], "an output that gained its execute bit verified");
}

/// BGS3, ST18 (codex and agy review 29): a winner whose outputs differ from
/// the loser's is adopted, not condemned for lacking the loser's paths; and
/// a winner the loser refuses is handed nothing, so its hand-off count is
/// as it was.
@("store.BGS3.aDifferentWinnerIsAdoptedAndARefusedOneHandedNothing")
@system unittest
{
    import sparkles.base.hash.blake3 : blake3;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : MemNode, MemVfs;

    auto vfs = new MemVfs(new MemNode[2048], new ubyte[1 << 19]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
    alias S = Store!(typeof(build.value));
    S a, b;
    assert(S.open(build.value, "a", a));
    assert(S.open(build.value, "b", b));
    scope (exit)
    {
        a.close();
        b.close();
    }
    const v = "build/" ~ layoutDir;
    const(ResultRecord)* publishAs(ref S store, string run, string key, string output)
    {
        auto dir = build.value.walkAll(run);
        cast(void) dir.value.removeTree("t");
        auto t = dir.value.walkAll("t");
        assert(!t.value.writeFileAtomic(output, "v").hasError);
        ResultRecord r;
        r.task = "t";
        r.resultKey = key;
        r.outputs = [OutputRecord(output, 1, false, blake3(cast(const(ubyte)[]) "v"))];
        r.keepDiagnostics(null);
        auto p = store.publish(dir.value, "t", r, "x");
        store.releaseLeases();
        return p;
    }
    // B publishes `x`; A, the same key with `y`: A adopts B's, which stays.
    assert(publishAs(b, "rb", "k", "x") !is null, b.note);
    const adopted = publishAs(a, "ra", "k", "y");
    assert(adopted !is null && adopted.outputs.length && adopted.outputs[0].path == "x",
        "a winner with other paths was not adopted: " ~ a.note);
    assert(vfs.exists(v ~ "/results/k/out/x"), "the winner was moved aside");
    // A refuses B's winner of `m`: nothing handed off.
    assert(publishAs(b, "rb", "m", "x") !is null, b.note);
    const before = a.handOffCount("m");
    auto dir = build.value.walkAll("ra");
    cast(void) dir.value.removeTree("t");
    auto t = dir.value.walkAll("t");
    assert(!t.value.writeFileAtomic("x", "v").hasError);
    ResultRecord r;
    r.task = "t";
    r.resultKey = "m";
    r.outputs = [OutputRecord("x", 1, false, blake3(cast(const(ubyte)[]) "v"))];
    r.keepDiagnostics(null);
    bool refuse(const ref ResultRecord) => false;
    assert(a.publish(dir.value, "t", r, "x", false, null, S.noWord, null, &refuse) is null);
    a.releaseLeases();
    assert(a.handOffCount("m") == before, text("a refused winner counted a hand-off: ", before, " then ",
        a.handOffCount("m")));
    // An eligibility check that throws refuses: the outputs go back (codex
    // review 29).
    assert(vfs.exists("build/ra/t/x"), "a refused adoption kept the outputs staged");
    cast(void) dir.value.removeTree("t");
    t = dir.value.walkAll("t");
    assert(!t.value.writeFileAtomic("x", "v").hasError);
    bool throws(const ref ResultRecord) { throw new Exception("no"); }
    assert(a.publish(dir.value, "t", r, "x", false, null, S.noWord, null, &throws) is null);
    a.releaseLeases();
    assert(vfs.exists("build/ra/t/x"), "a check that threw left the outputs staged");
}

/// BGS7 (agy review 29): a dangling link where `results/` was is no store
/// with nothing to verify, whatever the root's policy follows.
@("store.BGS7.verifySeesADanglingResults")
@system unittest
{
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : MemNode, MemVfs;
    import sparkles.base.vfs.types : DotDotPolicy, ResolvePolicy, SymlinkPolicy;

    auto vfs = new MemVfs(new MemNode[1024], new ubyte[1 << 18]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority(),
        ResolvePolicy(SymlinkPolicy.beneath, DotDotPolicy.reject));
    alias S = Store!(typeof(build.value));
    S store;
    assert(S.open(build.value, "test", store));
    scope (exit)
        store.close();
    assert(store.putBlob("k", "t", cast(const(ubyte)[]) "bytes"), store.note);
    store.releaseLeases();
    const v = "build/" ~ layoutDir;
    assert(vfs.rename(v ~ "/results", v ~ "/results-away"));
    vfs.symlink(v ~ "/results", "nowhere");
    assert(!store.verify().length && store.unverified.length,
        "a verification over a dangling results/ said nothing");
    // One key, named: not taken for gone through the link (codex and agy
    // review 30).
    assert(!store.verify(["k"]).length && store.unverified.length,
        "a named key under a dangling results/ was skipped");
    // A live link to an empty directory: no clean store either.
    vfs.remove(v ~ "/results");
    vfs.mkdirs(v ~ "/results-fake");
    vfs.symlink(v ~ "/results", "results-fake");
    assert(!store.verify().length && store.unverified.length,
        "a verification through a linked results/ said nothing");
    assert(!store.verify(["k"]).length && store.unverified.length,
        "a named key under a linked results/ was skipped");
    // However the path is spelled (codex review 31, finding 7).
    vfs.mkdirs(v ~ "/results-fake/k/out");
    Stat st;
    bool missing;
    assert(!store.entryStat("./results/k/out", st, missing), "a ./ path was walked through the link");
    // A repeated slash is no absolute path (codex review 32, finding 11).
    vfs.remove(v ~ "/results");
    vfs.rename(v ~ "/results-away", v ~ "/results");
    assert(store.entryStat("results//k/out", st, missing), "a repeated slash was refused");
    vfs.rename(v ~ "/results", v ~ "/results-away");
    vfs.symlink(v ~ "/results", "results-fake");
    // `results/` gone: a named key is no key proven gone.
    vfs.remove(v ~ "/results");
    assert(!store.verify(["k"]).length && store.unverified.length, "a named key under no results/ was skipped");
}

/// BGS7 (codex review 32, finding 10): a result whose record is another
/// format's is left in place and named, so its verification is no clean one.
@("store.BGS7.verifyNamesAnotherFormat")
@system unittest
{
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : MemNode, MemVfs;

    auto vfs = new MemVfs(new MemNode[1024], new ubyte[1 << 18]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
    alias S = Store!(typeof(build.value));
    S store;
    assert(S.open(build.value, "test", store));
    scope (exit)
        store.close();
    assert(store.putBlob("k", "t", cast(const(ubyte)[]) "bytes"), store.note);
    store.releaseLeases();
    const record = "build/" ~ layoutDir ~ "/results/k/record";
    const now = cast(string) vfs.contents(record).idup;
    const old = wholeRecord(recordBody(now).idup.replace(text("format ", formatVersion, "\n"), "format 8\n"));
    assert(otherFormat(old));
    vfs.writeFile(record, cast(const(ubyte)[]) old);
    assert(!store.verify().length, "another format's record was condemned");
    assert(store.unverified.length, "another format's record was skipped in silence");
    assert(vfs.exists(record), "another format's record was moved");
}

/// BGS7 (codex and agy review 28): a verification that could not list
/// `results/` whole, or left a key unread, says so: never "0 corrupt"
/// alone.
@("store.BGS7.verifySaysWhatItLeft")
@system unittest
{
    import sparkles.base.io.errors : OpKind;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : Fault, MemNode, MemVfs;

    auto vfs = new MemVfs(new MemNode[1024], new ubyte[1 << 18]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
    alias S = Store!(typeof(build.value));
    S store;
    assert(S.open(build.value, "test", store));
    scope (exit)
        store.close();
    assert(store.putBlob("k", "t", cast(const(ubyte)[]) "bytes"), store.note);
    store.releaseLeases();
    assert(!store.verify().length && !store.unverified.length, text(store.unverified));
    // Its listing of `results/` fails.
    assert(vfs.injectFault(Fault(OpKind.readDir, "results", 0, 100)));
    const corrupt = store.verify();
    vfs.clearFaults();
    assert(!corrupt.length && store.unverified.length, "a verification that listed nothing said nothing");
}

/// BGS6 (codex review 20, on finding 16): verification follows no link on an
/// output's path, as a lookup does not: `out/sub`, replaced by a link to a
/// sibling holding the same bytes and mode, is corrupt.
@("store.BGS6.verifyFollowsNoLink")
@system unittest
{
    import sparkles.base.hash.blake3 : blake3;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : MemNode, MemVfs;
    import sparkles.base.vfs.types : DotDotPolicy, ResolvePolicy, SymlinkPolicy;

    auto vfs = new MemVfs(new MemNode[1024], new ubyte[1 << 18]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority(),
        ResolvePolicy(SymlinkPolicy.beneath, DotDotPolicy.reject));
    auto run = build.value.walkAll("run");
    alias S = Store!(typeof(build.value));
    S store;
    assert(S.open(build.value, "test", store));
    scope (exit)
        store.close();
    {
        auto dir = run.value.walkAll("t/sub");
        assert(!dir.value.writeFileAtomic("f", "ffff").hasError);
        ResultRecord r;
        r.task = "t";
        r.resultKey = "k";
        r.outputs = [OutputRecord("sub/f", 4, false, blake3(cast(const(ubyte)[]) "ffff"))];
        assert(store.publish(run.value, "t", r, "x") !is null, store.note);
        store.releaseLeases();
    }
    assert(!store.verify(["k"]).length, "a whole generation failed verification");
    const out_ = "build/" ~ layoutDir ~ "/results/k/out";
    vfs.mkdirs(out_ ~ "/sib");
    vfs.writeFile(out_ ~ "/sib/f", cast(const(ubyte)[]) "ffff");
    vfs.remove(out_ ~ "/sub/f");
    vfs.remove(out_ ~ "/sub");
    vfs.symlink(out_ ~ "/sub", "sib");
    // A following read reaches matching bytes: the fixture is the link alone.
    assert(cast(const(char)[]) vfs.contents(out_ ~ "/sib/f") == "ffff");
    assert(store.verify(["k"]) == ["k"], "verification followed a link on an output's path");

    // A success with no outputs whose `out/` is gone: verification checks
    // `out/` itself (codex review 21, on finding 16).
    {
        auto dir = run.value.walkAll("none");
        ResultRecord r;
        r.task = "none";
        r.resultKey = "k0";
        assert(store.publish(run.value, "none", r, "x") !is null, store.note);
        store.releaseLeases();
    }
    assert(!store.verify(["k0"]).length);
    vfs.remove("build/" ~ layoutDir ~ "/results/k0/out");
    assert(store.verify(["k0"]) == ["k0"], "a generation with no outputs and no out/ verified");
}

/// ST18 (codex review 17, finding 4): a replacement that skips, as another
/// owner holds the key, publishes nothing: it adopts no generation, hands
/// its caller none, withdraws its own hold and gives the new outputs back.
@("store.ST18.skippedReplacementPublishesNothing")
@system unittest
{
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : MemNode, MemVfs;

    auto vfs = new MemVfs(new MemNode[1024], new ubyte[1 << 18]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
    alias S = Store!(typeof(build.value));
    S store, other;
    assert(S.open(build.value, "test", store));
    scope (exit)
        store.close();
    assert(S.open(build.value, "other", other));
    scope (exit)
        other.close();
    assert(store.putBlob("k", "t", cast(const(ubyte)[]) "one"), store.note);
    store.releaseLeases();
    assert(other.hold("k")); // another owner's consumer
    const handOffs = store.handOffCount("k");
    assert(!store.putBlob("k", "t", cast(const(ubyte)[]) "two", "blob", true, null, handOffs),
        "a skipped replacement adopted the generation it meant to replace");
    assert(store.replaceWaits);
    assert(store.handOffCount("k") == handOffs, "a skipped replacement handed a generation out");
    assert(!store.holds.holdsOwn("k"), "a skipped replacement kept its hold");
    ubyte[] bytes;
    assert(other.readBlob("k", bytes) && bytes == cast(const(ubyte)[]) "one");
}

/// BGS13 (codex review 17, finding 10): `readBlob` reports what its lookup
/// found. A generation condemned on disk is corrupt; one whose bytes do
/// not match its record is corrupt and is condemned before the read ends.
@("store.BGS13.readBlobReportsCorruption")
@system unittest
{
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : MemNode, MemVfs;

    auto vfs = new MemVfs(new MemNode[1024], new ubyte[1 << 18]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
    alias S = Store!(typeof(build.value));
    S store;
    assert(S.open(build.value, "test", store));
    scope (exit)
        store.close();
    store.hashSample = 0; // the lookup rehashes nothing: the read finds it
    foreach (k; ["ondisk", "damaged"])
        assert(store.putBlob(k, "t", cast(const(ubyte)[]) "one"), store.note);
    store.releaseLeases();
    const dir = "build/" ~ layoutDir;
    vfs.writeFile(dir ~ "/leases/ondisk/" ~ S.condemnedPrefix ~ store.publishedRecord("ondisk").generation, null);
    ubyte[] bytes;
    bool corrupt;
    assert(!store.readBlob("ondisk", bytes, corrupt) && corrupt, "a condemned blob read as a plain miss");
    const gen = store.publishedRecord("damaged").generation;
    vfs.writeFile(dir ~ "/results/damaged/out/blob", cast(const(ubyte)[]) "two");
    assert(!store.readBlob("damaged", bytes, corrupt) && corrupt);
    assert(vfs.exists(dir ~ "/leases/damaged/" ~ S.condemnedPrefix ~ gen), "a damaged blob was not condemned");
}

/// BGS13 (codex review 17, finding 10): a read-only store's `readBlob`
/// judges bytes only against the record of the generation they came from:
/// a replacement between its lookup and its read is a miss, not corruption.
@("store.BGS13.readBlobReadOnlyReplaced")
@system unittest
{
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : MemNode, MemVfs;

    auto vfs = new MemVfs(new MemNode[1024], new ubyte[1 << 18]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
    auto ro = openRoot!(Rights.readOnly)(vfs, "build", ambientAuthority());
    alias S = Store!(typeof(build.value));
    alias R = Store!(typeof(ro.value));
    S store;
    assert(S.open(build.value, "test", store));
    scope (exit)
        store.close();
    assert(store.putBlob("k", "t", cast(const(ubyte)[]) "one"), store.note);
    store.releaseLeases();
    R reader;
    assert(R.openReadOnly(ro.value, reader));
    scope (exit)
        reader.close();
    reader.beforeBlobRead = (string key) {
        assert(store.putBlob("k", "t", cast(const(ubyte)[]) "two", "blob", true, null, store.handOffCount("k")),
            store.note);
        store.releaseLeases();
    };
    ubyte[] bytes;
    bool corrupt;
    const read = reader.readBlob("k", bytes, corrupt);
    assert(!corrupt, "a replacement read as corruption");
    assert(!read || bytes == cast(const(ubyte)[]) "one");
}

/// BGS7 (codex review 30, finding 4): a read-only verification credits a
/// generation it found whole only while the name still holds it: one
/// replaced meanwhile is left, said, not reported clean.
@("store.BGS7.readOnlyVerifyRechecksAWholeGeneration")
@system unittest
{
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : MemNode, MemVfs;

    auto vfs = new MemVfs(new MemNode[1024], new ubyte[1 << 18]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
    auto ro = openRoot!(Rights.readOnly)(vfs, "build", ambientAuthority());
    alias S = Store!(typeof(build.value));
    alias R = Store!(typeof(ro.value));
    S store;
    assert(S.open(build.value, "test", store));
    scope (exit)
        store.close();
    assert(store.putBlob("k", "t", cast(const(ubyte)[]) "one"), store.note);
    store.releaseLeases();
    R reader;
    assert(R.openReadOnly(ro.value, reader));
    scope (exit)
        reader.close();
    reader.duringVerify = (string key) {
        reader.duringVerify = null;
        assert(store.putBlob("k", "t", cast(const(ubyte)[]) "two", "blob", true, null, store.handOffCount("k")),
            store.note);
        store.releaseLeases();
    };
    assert(!reader.verify(["k"]).length);
    assert(reader.unverified.length, "a generation replaced while it was verified was credited as clean");
}

/// BGS13 (codex review 17, finding 10): `putBlob` says true only when the
/// store holds its bytes: another producer's different blob it adopted is
/// not its own.
@("store.BGS13.putBlobAdoptsOnlyItsBytes")
@system unittest
{
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : MemNode, MemVfs;

    auto vfs = new MemVfs(new MemNode[1024], new ubyte[1 << 18]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
    alias S = Store!(typeof(build.value));
    S store;
    assert(S.open(build.value, "test", store));
    scope (exit)
        store.close();
    assert(store.putBlob("k", "t", cast(const(ubyte)[]) "one"), store.note);
    const counted = store.handOffCount("k");
    assert(store.putBlob("k", "t", cast(const(ubyte)[]) "one"), "the same bytes adopted");
    assert(store.handOffCount("k") == counted + 1, "an adopted blob was counted other than once");
    assert(!store.putBlob("k", "t", cast(const(ubyte)[]) "two"), "another producer's bytes taken for these");
    // A rejected winner was handed to no one (codex review 32, finding 14).
    assert(store.handOffCount("k") == counted + 1, "a rejected blob adoption was counted as a hand-off");
}

/// BGS13 (codex review 33, finding 13): a blob refused because the key
/// holds an action's result leaves that result in place: lacking a `blob`
/// output is no corruption of it.
@("store.BGS13.putBlobLeavesAnotherShape")
@system unittest
{
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : MemNode, MemVfs;
    import sparkles.base.hash.blake3 : blake3;

    auto vfs = new MemVfs(new MemNode[1024], new ubyte[1 << 18]);
    vfs.mkdirs("build/run/t");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
    alias S = Store!(typeof(build.value));
    S store;
    assert(S.open(build.value, "test", store));
    scope (exit)
        store.close();
    auto run = build.value.walk("run");
    assert(!run.hasError);
    assert(!run.value.walkAll("t").value.writeFileAtomic("app", cast(const(ubyte)[]) "app").hasError);
    ResultRecord r;
    r.task = "t";
    r.declaredKey = "k";
    r.resultKey = "k";
    r.outputs = [OutputRecord("app", 3, false, blake3(cast(const(ubyte)[]) "app"))];
    assert(store.publish(run.value, "t", r, "x") !is null, store.note);
    store.releaseLeases();
    assert(!store.putBlob("k", "t", cast(const(ubyte)[]) "bytes"), "a blob was taken for an action's result");
    store.releaseLeases();
    assert(vfs.exists("build/" ~ layoutDir ~ "/results/k/out/app"), "the action's result was moved: " ~ store.note);
    LookupOutcome served;
    assert(store.find("k", ["app"], served) !is null, "the action's result was condemned: " ~ store.note);
}

/// ST16 (codex review 17, finding 11): each step keeps its own outcome. A
/// failed identity read of the opened entry is `unreadable`, not `absent`;
/// a failed listing of its condemnations is `unreadable`, not `corrupt`.
@("store.ST16.failuresAreUnreadable")
@system unittest
{
    import sparkles.base.io.errors : OpKind;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : Fault, MemNode, MemVfs;

    auto vfs = new MemVfs(new MemNode[1024], new ubyte[1 << 18]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
    alias S = Store!(typeof(build.value));
    S store;
    assert(S.open(build.value, "test", store));
    scope (exit)
        store.close();
    assert(store.putBlob("k", "t", cast(const(ubyte)[]) "one"), store.note);
    store.releaseLeases();
    // A stale condemnation of another generation gives `leases/k/` entries
    // to list.
    vfs.writeFile("build/" ~ layoutDir ~ "/leases/k/" ~ S.condemnedPrefix ~ "0123", null);
    // Each stat and each listing named `k` fails in turn, once: a failed
    // read is never an observation that the key is empty or corrupt.
    // Every fault that fired made the lookup miss, as `unreadable` or
    // `busy` (leases that cannot be read, ST16 item 1); one that did not
    // fire left a hit (codex review 18's note on this test).
    size_t fired;
    foreach (op; [OpKind.statAt, OpKind.readDir])
        foreach (uint skip; 0 .. 8)
        {
            vfs.clearFaults();
            assert(vfs.injectFault(Fault(op, "k", skip, 1)));
            LookupOutcome outcome;
            cast(void) store.find("k", null, outcome);
            const hit = vfs.faultsFired == 0;
            store.releaseLeases();
            if (hit)
            {
                assert(outcome == LookupOutcome.hit, text(op, " ", skip, ": ", outcome));
                continue;
            }
            ++fired;
            assert(outcome == LookupOutcome.unreadable || outcome == LookupOutcome.busy,
                text(op, " ", skip, ": ", outcome));
        }
    vfs.clearFaults();
    assert(fired >= 4, text(fired, " faults fired"));
}

/// ST16 (codex review 17, finding 11): a read-only lookup's final check
/// reports a mark that appeared as `busy`, and a condemnation made while it
/// validated keeps it from a hit.
/// ST16 (codex review 24, major 6): a digest record serves only at the key's
/// own absence. With a generation published under K beside K's digest
/// record, `results/` failing to open once, `notFound` included, says
/// nothing of K: `record(K)` serves nothing.
@("store.ST16.recordOnlyAtTheKeysOwnAbsence")
@system unittest
{
    import sparkles.base.io.errors : OpKind;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : Fault, MemNode, MemVfs;

    auto vfs = new MemVfs(new MemNode[1024], new ubyte[1 << 18]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
    alias S = Store!(typeof(build.value));
    S store;
    assert(S.open(build.value, "test", store));
    scope (exit)
        store.close();
    assert(store.putBlob("held", "t", cast(const(ubyte)[]) "h"), store.note);
    store.releaseLeases();
    // Its digest record beside it, as an eviction leaves one.
    string source;
    assert(readAll(build.value, layoutDir ~ "/results/held/record", source));
    assert(vfs.writeFile("build/" ~ layoutDir ~ "/records/held", cast(const(ubyte)[]) source));
    // Occupied: no digest record serves.
    assert(store.record("held") is null, "a digest record served while its key held a generation");
    assert(vfs.injectFault(Fault(OpKind.openAt, "results", 0, 1, ErrorKind.notFound, 2)));
    const served = store.record("held");
    vfs.clearFaults();
    assert(served is null, "a digest record served when results/ could not be opened");

    // A lookup whose key cannot be read sends no evidence of its absence: it
    // is unsettled, and its caller records nothing on it.
    string[] gone;
    store.evidence = (string path, const(Stat)* st, scope const(ubyte)[] content) {
        if (st is null)
            gone ~= path;
    };
    LookupOutcome outcome;
    store.unsettled = false;
    assert(vfs.injectFault(Fault(OpKind.openAt, "results", 0, 1, ErrorKind.other, 5)));
    assert(store.find("held", null, outcome) is null);
    vfs.clearFaults();
    assert(outcome == LookupOutcome.unreadable, outcome.text);
    assert(!gone.length, text("an unreadable key was reported gone: ", gone));
    assert(store.unsettled, "an unreadable key left the lookup settled");
    // An absent one is evidence of its absence.
    assert(store.find("never", null, outcome) is null);
    assert(outcome == LookupOutcome.absent && gone == ["results/never"], text(outcome, " ", gone));
}

@("store.ST16.readOnlyFinalCheck")
@system unittest
{
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : MemNode, MemVfs;

    auto vfs = new MemVfs(new MemNode[1024], new ubyte[1 << 18]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
    auto ro = openRoot!(Rights.readOnly)(vfs, "build", ambientAuthority());
    alias S = Store!(typeof(build.value));
    alias R = Store!(typeof(ro.value));
    S store;
    assert(S.open(build.value, "test", store));
    scope (exit)
        store.close();
    foreach (k; ["marked", "condemned"])
        assert(store.putBlob(k, "t", cast(const(ubyte)[]) "one"), store.note);
    store.releaseLeases();
    R reader;
    assert(R.openReadOnly(ro.value, reader));
    scope (exit)
        reader.close();
    // When the lookup reads the output's metadata, after every early check.
    string key;
    reader.evidence = (string path, const(Stat)* st, scope const(ubyte)[] content) {
        if (path != "results/" ~ key ~ "/out/blob")
            return;
        if (key == "marked")
            assert(store.mark("marked"));
        else
            vfs.writeFile("build/" ~ layoutDir ~ "/leases/condemned/" ~ S.condemnedPrefix
                ~ store.publishedRecord("condemned").generation, null);
    };
    LookupOutcome outcome;
    key = "marked";
    assert(reader.find("marked", null, outcome) is null);
    assert(outcome == LookupOutcome.busy, outcome.text);
    store.unmark("marked");
    key = "condemned";
    assert(reader.find("condemned", null, outcome) is null, "a condemned generation was a hit");
    assert(outcome == LookupOutcome.corrupt, outcome.text);

    // Condemned, and marked after the borrow's earlier check but before its
    // condemnation listing: the mark, first in ST16's order, is what it
    // reports (codex review 19, finding 17).
    reader.evidence = null;
    reader.beforeCondemnationListing = (string k) {
        reader.beforeCondemnationListing = null;
        assert(store.mark("condemned"));
    };
    assert(reader.find("condemned", null, outcome) is null);
    store.unmark("condemned");
    assert(outcome == LookupOutcome.busy, outcome.text);

    // Gone from the key and marked between the borrow's stat and its open:
    // the mark decides, as at the final check (codex review 22).
    assert(store.putBlob("gone", "t", cast(const(ubyte)[]) "g"), store.note);
    store.releaseLeases();
    reader.beforeEntryOpen = (string k) {
        reader.beforeEntryOpen = null;
        assert(vfs.rename("build/" ~ layoutDir ~ "/results/gone", "build/" ~ layoutDir ~ "/trash/gone-aside"));
        assert(store.mark("gone"));
    };
    assert(reader.find("gone", null, outcome) is null);
    store.unmark("gone");
    assert(outcome == LookupOutcome.busy, "an entry gone under a mark was " ~ outcome.text);

    // `results/` itself that cannot be opened, `notFound` included, says
    // nothing of the key: unreadable, never absent (codex review 23).
    {
        import sparkles.base.vfs.mem : Fault;

        assert(store.putBlob("held", "t", cast(const(ubyte)[]) "h"), store.note);
        store.releaseLeases();
        assert(vfs.injectFault(Fault(OpKind.openAt, "results", 0, 50, ErrorKind.notFound, 2)));
        assert(reader.find("held", null, outcome) is null);
        vfs.clearFaults();
        assert(outcome == LookupOutcome.unreadable, "a key behind an unopenable results/ was " ~ outcome.text);
    }

    // The generation moved while a child read fails: the move, higher in
    // ST16's order, is what the borrow reports (codex review 20, on
    // finding 17).
    import sparkles.base.io.errors : OpKind;
    import sparkles.base.vfs.mem : Fault;

    assert(store.putBlob("moving", "t", cast(const(ubyte)[]) "one"), store.note);
    store.releaseLeases();
    reader.evidence = (string path, const(Stat)* st, scope const(ubyte)[] content) {
        if (path != "results/moving/record")
            return;
        reader.evidence = null;
        string[] held;
        assert(store.remove((ref const ResultRecord r) => r.resultKey == "moving", null, held) == ["moving"],
            text(store.removalOutcomes));
        assert(vfs.injectFault(Fault(OpKind.statAt, "blob", 0, 100)));
    };
    assert(reader.find("moving", null, outcome) is null);
    assert(vfs.faultsFired > 0, "the output's read never failed");
    vfs.clearFaults();
    assert(outcome == LookupOutcome.absent, outcome.text);

    // One stat of the record fails with EIO, the read after it would
    // succeed: `unreadable`, never a hit (codex review 21, on finding 17).
    assert(store.putBlob("statfails", "t", cast(const(ubyte)[]) "one"), store.note);
    store.releaseLeases();
    assert(vfs.injectFault(Fault(OpKind.statAt, "record", 0, 1)));
    const hit = reader.find("statfails", null, outcome);
    vfs.clearFaults();
    assert(hit is null && outcome == LookupOutcome.unreadable, outcome.text);
}

/// ST19, BGS6 (codex review 17, finding 12): a repair moves only the
/// generation it found corrupt. Once another repair put a new generation
/// at the key, a later one adopts it instead of moving it.
@("store.BGS6.repairMovesOnlyItsGeneration")
@system unittest
{
    import sparkles.base.hash.blake3 : blake3;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : MemNode, MemVfs;

    auto vfs = new MemVfs(new MemNode[1024], new ubyte[1 << 18]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
    auto run = build.value.walkAll("run"); // one root: a rename crosses none
    alias S = Store!(typeof(build.value));
    S store;
    assert(S.open(build.value, "test", store));
    scope (exit)
        store.close();
    const(ResultRecord)* publishAs(string bytes, string repairs)
    {
        cast(void) run.value.removeTree("t");
        auto dir = run.value.walkAll("t");
        assert(!dir.value.writeFileAtomic("f", bytes).hasError);
        ResultRecord r;
        r.task = "t";
        r.resultKey = "k";
        r.outputs = [OutputRecord("f", bytes.length, false, blake3(cast(const(ubyte)[]) bytes))];
        auto p = store.publish(run.value, "t", r, "x", repairs !is null, null, store.handOffCount("k"), repairs);
        store.releaseLeases();
        return p;
    }
    assert(publishAs("aaaa", null) !is null, store.note);
    const corruptGen = store.publishedRecord("k").generation;
    // Another repair already replaced it.
    assert(publishAs("bbbb", corruptGen) !is null, store.note);
    const repairedGen = store.publishedRecord("k").generation;
    assert(repairedGen != corruptGen);
    // A second repair of the same corrupt generation adopts the first's.
    const adopted = publishAs("cccc", corruptGen);
    assert(store.publishedRecord("k").generation == repairedGen, "a repair moved another repair's generation");
    assert(adopted !is null && !store.trashedOld);

    // A generation in another format at the key gives no evidence it is the
    // one found corrupt: a repair leaves it (codex review 18, finding 5).
    import std.array : replace;

    const rec = "build/" ~ layoutDir ~ "/results/k/record";
    const future = wholeRecord(recordBody(cast(const(char)[]) vfs.contents(rec)).idup
        .replace("format " ~ formatVersion.text, "format 99"));
    vfs.writeFile(rec, cast(const(ubyte)[]) future);
    cast(void) publishAs("eeee", repairedGen);
    assert(cast(const(char)[]) vfs.contents(rec) == future, "a repair moved a generation in another format");

    // A repair of a generation whose id it could not read moves nothing:
    // "no id" names a class, not the object it saw, and a different
    // malformed entry put at the key since would match it (codex review 19,
    // finding 5). Condemnation and collection take an unidentified one
    // (ST24).
    vfs.writeFile(rec, cast(const(ubyte)[]) "a different malformed record");
    cast(void) publishAs("ffff", S.unidentifiedGeneration);
    assert(cast(const(char)[]) vfs.contents(rec) == "a different malformed record",
        "an unidentified repair moved an object it never saw");
    // Pinned by its directory's identity, as a lookup records it: a repair
    // of that directory moves it; of another (one put at the key since), it
    // leaves it.
    string identityOf()
    {
        auto st = statPath(build.value, layoutDir ~ "/results/k", identityMask);
        return pinnedName([st.value.device, st.value.inode], st.value.ctimeNs);
    }
    const before = identityOf();
    // Moved away, as a collector moves it (its inode lives on in `trash/`),
    // and another put in its place.
    {
        auto results = build.value.walk(layoutDir ~ "/results");
        assert(!results.value.renameAt("k", results.value, "k-moved").hasError);
    }
    vfs.mkdirs("build/" ~ layoutDir ~ "/results/k");
    vfs.writeFile(rec, cast(const(ubyte)[]) "another malformed directory");
    assert(identityOf() != before);
    cast(void) publishAs("gggg", before);
    assert(cast(const(char)[]) vfs.contents(rec) == "another malformed directory",
        "a repair moved a directory other than the one pinned");
    assert(publishAs("hhhh", identityOf()) !is null, store.note);
    assert(store.publishedRecord("k").outputs[0].size == 4 && store.trashedOld, "the pinned directory was not repaired");

    // The directory pinned is reclaimed and its inode reused by another
    // malformed one at the key, later (codex review 20, on finding 5): the
    // change time tells them apart, and the repair leaves the new one.
    vfs.mkdirs("build/" ~ layoutDir ~ "/results/u");
    vfs.writeFile("build/" ~ layoutDir ~ "/results/u/record", cast(const(ubyte)[]) "malformed");
    string pinnedOf(string key)
    {
        auto st = statPath(build.value, layoutDir ~ "/results/" ~ key, identityMask);
        return pinnedName([st.value.device, st.value.inode], st.value.ctimeNs);
    }
    import std.string : lastIndexOf;

    const seen = pinnedOf("u");
    vfs.remove("build/" ~ layoutDir ~ "/results/u/record");
    vfs.remove("build/" ~ layoutDir ~ "/results/u");
    vfs.clockNs += 1_000;
    vfs.mkdirs("build/" ~ layoutDir ~ "/results/u");
    vfs.writeFile("build/" ~ layoutDir ~ "/results/u/record", cast(const(ubyte)[]) "malformed too");
    const now = pinnedOf("u");
    assert(now[0 .. now.lastIndexOf(':')] == seen[0 .. seen.lastIndexOf(':')], "the fake did not reuse the inode: "
        ~ seen ~ " " ~ now);
    {
        cast(void) run.value.removeTree("t");
        auto dir = run.value.walkAll("t");
        assert(!dir.value.writeFileAtomic("f", "iiii").hasError);
        ResultRecord r;
        r.task = "t";
        r.resultKey = "u";
        r.outputs = [OutputRecord("f", 4, false, blake3(cast(const(ubyte)[]) "iiii"))];
        cast(void) store.publish(run.value, "t", r, "x", true, null, store.handOffCount("u"), seen);
        store.releaseLeases();
    }
    assert(cast(const(char)[]) vfs.contents("build/" ~ layoutDir ~ "/results/u/record") == "malformed too",
        "a repair moved a directory made since at the pinned one's reused inode");
}

/// ST19 (codex review 17, finding 13): every collector judges by one typed
/// inspection.
@("store.ST19.oneInspectionForEveryCollector")
@system unittest
{
    import std.array : replace;
    import sparkles.base.io.errors : ErrorKind, OpKind;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : Fault, MemNode, MemVfs;

    auto vfs = new MemVfs(new MemNode[2048], new ubyte[1 << 19]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
    alias S = Store!(typeof(build.value));
    S store;
    assert(S.open(build.value, "test", store));
    scope (exit)
        store.close();
    const v7 = "build/" ~ layoutDir;
    bool none(string) => false;
    void reset()
    {
        vfs.clearFaults();
        foreach (k; ["exec", "eio", "healthy", "wrongkey", "unreadable", "future"])
        {
            cast(void) build.value.removeTree(layoutDir ~ "/results/" ~ k);
            cast(void) build.value.removeTree(layoutDir ~ "/leases/" ~ k);
            cast(void) build.value.removeTree(layoutDir ~ "/records/" ~ k);
        }
    }

    // Eviction: an output that only gained its execute bit is invalid: it
    // moves, with no digest record; one whose stat fails is inconclusive:
    // it stays, reported.
    foreach (k; ["exec", "eio"])
        assert(store.putBlob(k, "t", cast(const(ubyte)[]) k), store.note);
    store.releaseLeases();
    vfs.writeFile(v7 ~ "/results/exec/out/blob", cast(const(ubyte)[]) "exec", true);
    // Under `eio`'s mark, every stat of an output fails.
    store.afterMark = (string key) {
        vfs.clearFaults();
        if (key == "eio")
            assert(vfs.injectFault(Fault(OpKind.statAt, "blob", 0, uint.max, ErrorKind.other, 5)));
    };
    auto report = store.evict(0, 1UL << 30, &none);
    store.afterMark = null;
    vfs.clearFaults();
    assert(report.evicted.canFind("exec") && !vfs.exists(v7 ~ "/records/exec"),
        "an output with a changed execute bit was evicted as valid");
    assert(!report.evicted.canFind("eio") && vfs.exists(v7 ~ "/results/eio") && report.inconclusive.canFind("eio"),
        text(report));
    reset();

    // Collection of condemned generations: a stale `unidentified` beside a
    // generation whose record cannot be read is left; a whole record for
    // another key, which a lookup condemns as unidentified, moves.
    foreach (k; ["healthy", "wrongkey"])
        assert(store.putBlob(k, "t", cast(const(ubyte)[]) k), store.note);
    store.releaseLeases();
    const unidentified = S.condemnedPrefix ~ "unidentified";
    vfs.writeFile(v7 ~ "/leases/healthy/" ~ unidentified, null);
    vfs.writeFile(v7 ~ "/leases/wrongkey/" ~ unidentified, null);
    vfs.writeFile(v7 ~ "/results/wrongkey/record", vfs.contents(v7 ~ "/results/healthy/record"));
    store.afterMark = (string key) {
        vfs.clearFaults();
        if (key == "healthy")
            assert(vfs.injectFault(Fault(OpKind.openAt, "record", 0, uint.max, ErrorKind.permission, 13)));
    };
    report = store.evict(1UL << 40, 1UL << 40, &none);
    store.afterMark = null;
    vfs.clearFaults();
    assert(vfs.exists(v7 ~ "/results/healthy"), "a generation whose record could not be read was collected");
    assert(!vfs.exists(v7 ~ "/results/wrongkey"), "another key's record at the key was not collected");
    reset();

    // Replacement: a generation whose record cannot be read is left; the
    // replacement waits.
    assert(store.putBlob("unreadable", "t", cast(const(ubyte)[]) "one"), store.note);
    store.releaseLeases();
    store.afterMark = (string key) {
        assert(vfs.injectFault(Fault(OpKind.openAt, "record", 0, uint.max, ErrorKind.permission, 13)));
    };
    assert(!store.putBlob("unreadable", "t", cast(const(ubyte)[]) "two", "blob", true, null,
        store.handOffCount("unreadable")));
    store.afterMark = null;
    vfs.clearFaults();
    assert(store.replaceWaits, store.note);
    ubyte[] bytes;
    assert(store.readBlob("unreadable", bytes) && bytes == cast(const(ubyte)[]) "one");
    store.releaseLeases();
    reset();

    // Eviction: a whole generation in a future format is charged its tree's
    // bytes and moved, with no digest record.
    assert(store.putBlob("future", "t", cast(const(ubyte)[]) "0123456789"), store.note);
    store.releaseLeases();
    const record = cast(const(char)[]) vfs.contents(v7 ~ "/results/future/record");
    vfs.writeFile(v7 ~ "/results/future/record",
        cast(const(ubyte)[]) wholeRecord(recordBody(record).idup.replace("format " ~ formatVersion.text, "format 99")));
    report = store.evict(0, 1UL << 30, &none);
    assert(report.evicted.canFind("future") && !vfs.exists(v7 ~ "/results/future")
        && !vfs.exists(v7 ~ "/records/future"), text(report));
}

/// ST7, BGS2 (codex review 17, finding 14): each publication exit says what
/// happened. A backend without a no-replace rename publishes nothing; a
/// publication returns the record it installed, generation included; one
/// that cannot link fails, putting an adoption's outputs back and saying
/// when they are only in the store; one that cannot put its outputs back
/// says so.
@("store.BGS2.publicationExits")
@system unittest
{
    import sparkles.base.hash.blake3 : blake3;
    import sparkles.base.io.errors : ErrorKind, OpKind;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : Fault, MemNode, MemVfs;

    auto vfs = new MemVfs(new MemNode[2048], new ubyte[1 << 19]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
    auto run = build.value.walkAll("run");
    alias S = Store!(typeof(build.value));
    S store, other;
    assert(S.open(build.value, "test", store));
    assert(S.open(build.value, "other", other));
    scope (exit)
    {
        store.close();
        other.close();
    }
    const v7 = "build/" ~ layoutDir;
    const(ResultRecord)* publishAs(string key, string bytes)
    {
        cast(void) run.value.removeTree("t");
        auto dir = run.value.walkAll("t");
        assert(!dir.value.writeFileAtomic("f", bytes).hasError);
        ResultRecord r;
        r.task = "t";
        r.resultKey = key;
        r.outputs = [OutputRecord("f", bytes.length, false, blake3(cast(const(ubyte)[]) bytes))];
        auto p = store.publish(run.value, "t", r, "x");
        store.releaseLeases();
        return p;
    }
    bool outputsAtRun() => vfs.exists("build/run/t/f");

    // No no-replace rename: nothing published, the outputs back.
    store.beforeInstall = (string key) {
        assert(vfs.injectFault(Fault(OpKind.renameAt, null, 0, 1, ErrorKind.unsupported, 95)));
    };
    assert(publishAs("a", "aaaa") is null, "published through a replacing rename");
    store.beforeInstall = null;
    vfs.clearFaults();
    assert(!vfs.exists(v7 ~ "/results/a") && outputsAtRun() && !store.outputsLost);

    // Installed: the record returned carries the generation installed.
    const p = publishAs("a", "aaaa");
    assert(p !is null && store.installed, store.note);
    assert(p.generation.length && p.generation == store.publishedRecord("a").generation);

    // Adopted, then no link: its own outputs back where the action left them.
    assert(vfs.injectFault(Fault(OpKind.symlinkAt, "t", 0, 1)));
    assert(publishAs("a", "aaaa") is null);
    vfs.clearFaults();
    assert(outputsAtRun() && !store.outputsLost, store.note);

    // Installed, then no link: the outputs are only in the store.
    assert(vfs.injectFault(Fault(OpKind.symlinkAt, "t", 0, 1)));
    assert(publishAs("b", "bbbb") is null);
    vfs.clearFaults();
    assert(store.outputsLost && vfs.exists(v7 ~ "/results/b"), store.note);

    // Refused (another owner's mark), and the outputs cannot be put back.
    assert(other.mark("c"));
    assert(vfs.injectFault(Fault(OpKind.renameAt, "out", 0, 1)));
    assert(publishAs("c", "cccc") is null);
    vfs.clearFaults();
    assert(store.outputsLost, "outputs that could not be put back went unreported");
    other.unmark("c");
}

/// BGS5, ST25 (codex review 17, finding 15): work an eviction leaves stays
/// due. A condemnation marks the store for eviction; a condemned generation
/// another owner holds stays due after an eviction below both bounds; a
/// failed batch hold withdraws what it announced; reclaim counts the bytes
/// actually deleted.
@("store.BGS5.leftWorkStaysDue")
@system unittest
{
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : MemNode, MemVfs;

    auto vfs = new MemVfs(new MemNode[2048], new ubyte[1 << 19]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
    alias S = Store!(typeof(build.value));
    S store, other;
    assert(S.open(build.value, "test", store));
    assert(S.open(build.value, "other", other));
    scope (exit)
    {
        store.close();
        other.close();
    }
    const v7 = "build/" ~ layoutDir;
    const due = v7 ~ "/" ~ evictionDueMarker;
    bool none(string) => false;
    assert(store.putBlob("k", "t", cast(const(ubyte)[]) "bytes"), store.note);
    store.releaseLeases();
    cast(void) store.evict(1UL << 40, 1UL << 40, &none);
    assert(!vfs.exists(due));

    // A lookup that condemns marks the store for eviction.
    store.hashSample = 1;
    vfs.writeFile(v7 ~ "/results/k/out/blob", cast(const(ubyte)[]) "BYTES");
    assert(store.find("k") is null);
    store.releaseLeases();
    assert(vfs.exists(due), "a condemnation left no eviction due");

    // Held by another owner, the condemned generation stays, and so does
    // the eviction it needs.
    assert(other.hold("k"));
    cast(void) store.evict(1UL << 40, 1UL << 40, &none);
    assert(vfs.exists(v7 ~ "/results/k") && vfs.exists(due), "a held condemned generation fell out of due");
    other.releaseLeases();
    cast(void) store.evict(1UL << 40, 1UL << 40, &none);
    assert(!vfs.exists(v7 ~ "/results/k") && !vfs.exists(due));

    // A batch that fails on its second key withdraws its hold on the first.
    assert(store.putBlob("a", "t", cast(const(ubyte)[]) "a"), store.note);
    assert(store.putBlob("b", "t", cast(const(ubyte)[]) "b"), store.note);
    store.releaseLeases();
    assert(other.mark("b"));
    assert(store.holdAll(["a", "b"]) == "b");
    other.unmark("b");
    assert(!store.holds.holdsOwn("a"), "a failed batch kept its hold");

    // An output recorded as 4 bytes, now empty: reclaim counts nothing.
    assert(store.putBlob("e", "t", cast(const(ubyte)[]) "eeee"), store.note);
    store.releaseLeases();
    vfs.writeFile(v7 ~ "/results/e/out/blob", null);
    const report = store.evict(0, 1UL << 40, &none, reclaim: true);
    assert(report.evicted.canFind("e") && report.reclaimedBytes == 2, text(report)); // `a` and `b`
}

/// ST28, ST29 (codex review 17, finding 23): a layout of version 7 or
/// later is collected only under its lock: when its lock cannot be looked
/// up, it is left, never collected as a layout without one.
@("store.ST29.lockedLayoutNeverTakesTheLegacyPath")
@system unittest
{
    import sparkles.base.io.errors : ErrorKind, OpKind;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : Fault, MemNode, MemVfs;

    auto vfs = new MemVfs(new MemNode[1024], new ubyte[1 << 18]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
    alias S = Store!(typeof(build.value));
    {
        S store;
        assert(S.open(build.value, "test", store));
        store.close();
    }
    bool none(string) => false;
    assert(vfs.injectFault(Fault(OpKind.statAt, layoutDir ~ ".lock", 0, uint.max, ErrorKind.other, 5)));
    const removed = collectOlderLayouts(build.value, &none, layoutVersion + 1, 0, force: true, unlockedToo: true);
    vfs.clearFaults();
    assert(!removed.length && vfs.exists("build/" ~ layoutDir), "a locked layout was collected without its lock");
}

/// ST6 (codex review 17, finding 24): a dead owner's file goes last, only
/// once its staging trees and marks are gone: a staging tree that could
/// not be removed keeps it.
@("store.ST6.ownerFileGoesLast")
@system unittest
{
    import sparkles.base.io.errors : ErrorKind, OpKind;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : Fault, MemNode, MemVfs;

    auto vfs = new MemVfs(new MemNode[1024], new ubyte[1 << 18]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
    alias S = Store!(typeof(build.value));
    S store;
    assert(S.open(build.value, "test", store));
    scope (exit)
        store.close();
    const v7 = "build/" ~ layoutDir;
    enum dead = "0123456789abcdef0123456789abcdef";
    vfs.writeFile(v7 ~ "/owners/" ~ dead, null); // unlocked: dead
    const tree = "k-" ~ dead ~ "-1";
    vfs.writeFile(v7 ~ "/staging/" ~ tree ~ "/record", cast(const(ubyte)[]) "x");
    bool none(string) => false;
    assert(vfs.injectFault(Fault(OpKind.rmdirAt, tree, 0, uint.max, ErrorKind.other, 5)));
    cast(void) store.collectGarbage(&none);
    vfs.clearFaults();
    assert(vfs.exists(v7 ~ "/owners/" ~ dead), "the owner file went before its staging tree");
    cast(void) store.collectGarbage(&none);
    assert(!vfs.exists(v7 ~ "/staging/" ~ tree) && !vfs.exists(v7 ~ "/owners/" ~ dead));
}

/// BGS7 (codex review 17, finding 17): a removal takes a key evicted to
/// its digest record too, and says what it chose and could not move.
@("store.BGS7.removalTakesRecordsAndReports")
@system unittest
{
    import sparkles.base.io.errors : ErrorKind, OpKind;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : Fault, MemNode, MemVfs;

    auto vfs = new MemVfs(new MemNode[1024], new ubyte[1 << 18]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
    alias S = Store!(typeof(build.value));
    S store;
    assert(S.open(build.value, "test", store));
    scope (exit)
        store.close();
    const v7 = "build/" ~ layoutDir;
    bool none(string) => false;
    assert(store.putBlob("k", "t", cast(const(ubyte)[]) "bytes"), store.note);
    store.releaseLeases();
    assert(store.evict(0, 1UL << 30, &none).evicted == ["k"]);
    assert(store.record("k") !is null);
    string[] held;
    assert(store.remove((ref const ResultRecord r) => r.resultKey == "k", &none, held) == ["k"],
        "a key only its digest record holds was not removed");
    assert(store.record("k") is null && !store.removalProblems.length);

    assert(store.putBlob("m", "t", cast(const(ubyte)[]) "bytes"), store.note);
    store.releaseLeases();
    assert(vfs.injectFault(Fault(OpKind.renameAt, "m", 0, uint.max, ErrorKind.other, 5)));
    const removed = store.remove((ref const ResultRecord r) => r.resultKey == "m", &none, held);
    vfs.clearFaults();
    assert(!removed.length && store.removalProblems.length && vfs.exists(v7 ~ "/results/m"),
        "a removal that could not move what it chose reported nothing");
}

/// ST21 (codex review 17, finding 16): the records bound drops a digest
/// record only under its key's mark: one an eviction in flight wrote, before
/// its move, is left, so the key keeps a record once its result goes.
@("store.ST21.recordsBoundWaitsForAnEviction")
@system unittest
{
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : MemNode, MemVfs;

    auto vfs = new MemVfs(new MemNode[1024], new ubyte[1 << 18]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
    alias S = Store!(typeof(build.value));
    S evictor, sweeper;
    assert(S.open(build.value, "evictor", evictor));
    assert(S.open(build.value, "sweeper", sweeper));
    scope (exit)
    {
        evictor.close();
        sweeper.close();
    }
    const v7 = "build/" ~ layoutDir;
    bool none(string) => false;
    assert(evictor.putBlob("k", "t", cast(const(ubyte)[]) "bytes"), evictor.note);
    evictor.releaseLeases();
    // Between the evictor's digest record and its move, a second eviction
    // sweeps the records bound to nothing.
    evictor.beforeTrash = (string key) {
        assert(vfs.exists(v7 ~ "/records/k"));
        cast(void) sweeper.evict(1UL << 40, 0, &none);
    };
    assert(evictor.evict(0, 1UL << 40, &none).evicted == ["k"]);
    evictor.beforeTrash = null;
    assert(!vfs.exists(v7 ~ "/results/k"));
    assert(vfs.exists(v7 ~ "/records/k"), "the key lost both its result and its digest record");
}

/// ST21 (codex review 17, finding 18): a replacement's retirement spans the
/// whole change. Its entry exists before the old digest record goes, so a
/// retirement that cannot begin leaves the record; and it lasts through the
/// install.
@("store.ST21.retirementSpansTheReplacement")
@system unittest
{
    import sparkles.base.io.errors : ErrorKind, OpKind;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : Fault, MemNode, MemVfs;

    auto vfs = new MemVfs(new MemNode[1024], new ubyte[1 << 18]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
    alias S = Store!(typeof(build.value));
    S store;
    assert(S.open(build.value, "test", store));
    scope (exit)
        store.close();
    const v7 = "build/" ~ layoutDir;
    bool none(string) => false;
    // A result beside a digest record of the key's earlier generation.
    assert(store.putBlob("k", "t", cast(const(ubyte)[]) "one"), store.note);
    store.releaseLeases();
    assert(store.evict(0, 1UL << 40, &none).evicted == ["k"]);
    assert(store.putBlob("k", "t", cast(const(ubyte)[]) "two"), store.note);
    store.releaseLeases();
    assert(vfs.exists(v7 ~ "/records/k") && vfs.exists(v7 ~ "/results/k"));

    // The retirement cannot begin: nothing changes, the record included.
    assert(vfs.injectFault(Fault(OpKind.fsync, "retiring", 0, uint.max, ErrorKind.other, 5)));
    cast(void) store.putBlob("k", "t", cast(const(ubyte)[]) "three", "blob", true, null, store.handOffCount("k"));
    vfs.clearFaults();
    store.releaseLeases();
    assert(vfs.exists(v7 ~ "/records/k"), "the digest record went before the retirement began");
    assert(store.durableStopped, "a failed directory flush left the owner making changes (ST31)");

    // The retirement lasts through the install: another owner.
    S fresh;
    assert(S.open(build.value, "fresh", fresh));
    scope (exit)
        fresh.close();
    bool retiringAtInstall;
    fresh.beforeInstall = (string key) {
        foreach (_; 0 .. 1)
            retiringAtInstall = !fresh.retiringEmpty();
    };
    assert(fresh.putBlob("k", "t", cast(const(ubyte)[]) "four", "blob", true, null, fresh.handOffCount("k")),
        fresh.note);
    fresh.beforeInstall = null;
    assert(retiringAtInstall, "the retirement ended before the install");
    // Only the stopped owner's entry is left (ST31: it keeps prunes off until
    // garbage collection settles it); the fresh owner's went.
    {
        bool listed;
        auto retiring = build.value.walk(layoutDir ~ "/retiring");
        foreach (e; listNames(retiring.value, listed))
            assert(e.startsWith(store.ownerName), "the fresh owner left its retirement: " ~ e);
    }
    assert(!vfs.exists(v7 ~ "/records/k"));
}

/// ST21 (codex review 17, finding 19): a prune drops a manifest only on
/// proof that its result and digest record are both absent. A failed look
/// at either keeps the manifest and certifies nothing; a list that does not
/// parse is left.
@("store.ST21.pruneNeedsProofOfAbsence")
@system unittest
{
    import sparkles.base.io.errors : ErrorKind, OpKind;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : Fault, MemNode, MemVfs;

    auto vfs = new MemVfs(new MemNode[1024], new ubyte[1 << 18]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
    alias S = Store!(typeof(build.value));
    S store;
    assert(S.open(build.value, "test", store));
    scope (exit)
        store.close();
    const v7 = "build/" ~ layoutDir;
    Manifest m;
    m.files = [ManifestEntry("libs/a.d")];
    const key = resultKey("declared", m);
    assert(store.putBlob(key, "t", cast(const(ubyte)[]) "bytes"), store.note);
    store.releaseLeases();
    store.useManifest("declared", m, key);
    assert(vfs.exists(v7 ~ "/manifests/declared"));

    // Every read of the published record, and every stat named by the key,
    // fails: kept, and no certificate.
    assert(vfs.injectFault(Fault(OpKind.statAt, key, 0, uint.max, ErrorKind.other, 5)));
    assert(vfs.injectFault(Fault(OpKind.openAt, "record", 0, uint.max, ErrorKind.other, 5)));
    size_t dropped;
    store.pruneManifests(dropped);
    vfs.clearFaults();
    assert(vfs.exists(v7 ~ "/manifests/declared") && !dropped, "a failed look dropped a manifest");
    assert(!vfs.exists(v7 ~ "/" ~ prunedMarker), "a scan with a failed look was certified");

    // A list in another format is left.
    vfs.writeFile(v7 ~ "/manifests/other", cast(const(ubyte)[]) wholeRecord("format 99\nwhatever\n"));
    store.pruneManifests(dropped);
    assert(vfs.exists(v7 ~ "/manifests/other"), "a list this build cannot read was dropped");
}

/// ST16, ST35 (codex review 17, finding 20): a record has one version
/// line, its first; what follows it never changes its format. A whole-run
/// record round-trips with or without a final newline.
@("store.ST35.unambiguousRecords")
@system unittest
{
    import std.array : replace;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : MemNode, MemVfs;

    ResultRecord r;
    r.task = "t";
    r.resultKey = "k";
    r.generation = "0123456789abcdef0123456789abcdef";
    const current = recordBody(r.text).idup;
    ResultRecord back;
    assert(parseRecord(r.text, back));
    // A future record that later says this format is still a future one.
    const future = current.replace("format " ~ formatVersion.text, "format 99") ~ "format " ~ formatVersion.text ~ "\n";
    assert(!parseRecord(wholeRecord(future), back), "a later version line was believed");
    assert(otherFormat(wholeRecord(future)));
    // A second version line, even this format's, is no record of it.
    assert(!parseRecord(wholeRecord(current ~ "format " ~ formatVersion.text ~ "\n"), back));

    auto vfs = new MemVfs(new MemNode[512], new ubyte[1 << 17]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
    alias S = Store!(typeof(build.value));
    S store;
    assert(S.open(build.value, "test", store));
    scope (exit)
        store.close();
    foreach (payload; ["abc", "abc\n", "", "a\nb"])
    {
        store.keepFastRecord("run", payload);
        assert(store.fastRecord("run") == payload, payload);
    }
}

/// ST35 (codex review 17, finding 20): an output whose name holds a line
/// feed cannot be written as a record line, so it is not published.
@("store.ST35.noLineFeedInARecordedName")
@system unittest
{
    import sparkles.base.hash.blake3 : blake3;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : MemNode, MemVfs;

    auto vfs = new MemVfs(new MemNode[512], new ubyte[1 << 17]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
    auto run = build.value.walkAll("run");
    alias S = Store!(typeof(build.value));
    S store;
    assert(S.open(build.value, "test", store));
    scope (exit)
        store.close();
    auto dir = run.value.walkAll("t");
    assert(!dir.value.writeFileAtomic("a\nb", "x").hasError);
    ResultRecord r;
    r.task = "t";
    r.resultKey = "k";
    r.outputs = [OutputRecord("a\nb", 1, false, blake3(cast(const(ubyte)[]) "x"))];
    assert(store.publish(run.value, "t", r, "x") is null && !vfs.exists("build/" ~ layoutDir ~ "/results/k"));
    assert(vfs.exists("build/run/t/a\nb"), "its outputs stay where the action left them");
}

/// ST8, ST9, ST31 (layout-7 milestone 7): publication seals the generation
/// before its rename. Its files are read-only and its directories `0555`;
/// a link, or an output other than recorded, is refused; a file whose flush
/// fails abandons the publication, its outputs given back with their
/// directories writable; a directory whose flush fails stops the owner's
/// durable changes for good.
@("store.ST8.publicationSeals")
@system unittest
{
    import std.conv : octal;
    import sparkles.base.hash.blake3 : blake3;
    import sparkles.base.io.errors : ErrorKind, OpKind;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : Fault, MemNode, MemVfs;

    auto vfs = new MemVfs(new MemNode[2048], new ubyte[1 << 19]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
    auto run = build.value.walkAll("run");
    alias S = Store!(typeof(build.value));
    S store;
    assert(S.open(build.value, "test", store));
    scope (exit)
        store.close();
    const v7 = "build/" ~ layoutDir;
    uint modeOf(string path) => statPath(build.value, path).value.permissions;
    const(ResultRecord)* publishAs(string key, string bytes, scope void delegate() damage = null)
    {
        cast(void) run.value.removeTree("t");
        auto dir = run.value.walkAll("t/sub");
        assert(!dir.value.writeFileAtomic("f", bytes).hasError);
        if (damage !is null)
            damage();
        ResultRecord r;
        r.task = "t";
        r.resultKey = key;
        r.outputs = [OutputRecord("sub/f", bytes.length, false, blake3(cast(const(ubyte)[]) bytes))];
        auto p = store.publish(run.value, "t", r, "x");
        store.releaseLeases();
        return p;
    }

    assert(publishAs("a", "aaaa") !is null, store.note);
    version (Posix)
    {
        assert(modeOf(layoutDir ~ "/results/a/out/sub/f") == octal!444);
        assert(modeOf(layoutDir ~ "/results/a/out/sub") == octal!555);
        assert(modeOf(layoutDir ~ "/results/a/out") == octal!555);
        assert(modeOf(layoutDir ~ "/results/a/record") == octal!444, "the record stayed writable");
    }

    // A link among the outputs: refused, given back.
    assert(publishAs("b", "bbbb", () { vfs.symlink("build/run/t/sub/l", "f"); }) is null);
    assert(store.note.canFind("neither a regular file nor a directory"), store.note);
    assert(!vfs.exists(v7 ~ "/results/b") && vfs.exists("build/run/t/sub/f"));

    // An output other than its record says: refused.
    assert(publishAs("c", "cccc", () { vfs.writeFile("build/run/t/sub/f", cast(const(ubyte)[]) "CCCC"); }) is null);
    assert(store.note.canFind("not the one recorded"), store.note);

    // A file's flush fails: abandoned, given back writable.
    assert(publishAs("d", "dddd", () {
        assert(vfs.injectFault(Fault(OpKind.fsync, "f", 0, 1, ErrorKind.other, 5)));
    }) is null);
    vfs.clearFaults();
    assert(!vfs.exists(v7 ~ "/results/d") && vfs.exists("build/run/t/sub/f") && !store.durableStopped);
    assert(store.outputsUnflushed, "a failed output flush left the action's verdict alone (BGS2)");
    version (Posix)
        assert(modeOf("run/t/sub") == octal!755, "given back read-only");

    // The record's flush fails after `sub` was sealed, and the stat that
    // would unseal `sub` fails: the outputs are reported lost, not given
    // back as if whole (codex review 19, finding 10).
    assert(publishAs("d2", "dddd", () {
        assert(vfs.injectFault(Fault(OpKind.fsync, "record", 0, 1, ErrorKind.other, 5)));
        assert(vfs.injectFault(Fault(OpKind.statAt, "sub", 1, 1, ErrorKind.other, 5))); // its walks open, not stat
    }) is null);
    assert(vfs.faultsFired == 2, text(vfs.faultsFired, " ", store.note));
    vfs.clearFaults();
    assert(store.outputsLost, "a failed stat counted as nothing to unseal: " ~ store.note);
    // The record's flush failing fails the publication, not the action
    // (codex review 19, finding 2).
    assert(!store.outputsUnflushed, "the record's failed flush was charged to the outputs");
    cast(void) run.value.removeTree("t");

    // A directory's flush fails: the owner stops, and publishes nothing more.
    assert(publishAs("e", "eeee", () {
        assert(vfs.injectFault(Fault(OpKind.fsync, "sub", 0, 1, ErrorKind.other, 5)));
    }) is null);
    vfs.clearFaults();
    assert(store.durableStopped && !vfs.exists(v7 ~ "/results/e"));
    assert(!store.outputsUnflushed && vfs.exists("build/run/t/sub/f"),
        "a directory's failed flush was charged to the outputs, flushed and given back");
    assert(publishAs("g", "gggg") is null && !store.putBlob("h", "t", cast(const(ubyte)[]) "h"));
}

/// BGA7, BGS12 (agy review 28): a whole-run hit's diagnostics are read as a
/// lookup reads them: through the opened `results/`, never through a link
/// at the key, whatever the root's policy follows.
@("store.BGA7.publishedDiagnosticsFollowNoLink")
@system unittest
{
    import sparkles.base.hash.blake3 : blake3;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : MemNode, MemVfs;
    import sparkles.base.vfs.types : DotDotPolicy, ResolvePolicy, SymlinkPolicy;

    auto vfs = new MemVfs(new MemNode[2048], new ubyte[1 << 19]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority(),
        ResolvePolicy(SymlinkPolicy.beneath, DotDotPolicy.reject));
    auto run = build.value.walkAll("run");
    alias S = Store!(typeof(build.value));
    S store;
    assert(S.open(build.value, "publisher", store));
    scope (exit)
        store.close();
    const v = "build/" ~ layoutDir;
    auto dir = run.value.walkAll("t");
    assert(!dir.value.writeFileAtomic("x", "x").hasError);
    ResultRecord r;
    r.task = "t";
    r.resultKey = "a";
    r.outputs = [OutputRecord("x", 1, false, blake3(cast(const(ubyte)[]) "x"))];
    r.keepDiagnostics(cast(const(ubyte)[]) "said\n");
    assert(store.publish(run.value, "t", r, "x") !is null, store.note);
    store.releaseLeases();
    const(ubyte)[] bytes;
    assert(store.publishedDiagnostics("a", bytes) && bytes == cast(const(ubyte)[]) "said\n");
    // The generation moved to a name no key has, a link at its key.
    assert(vfs.rename(v ~ "/results/a", v ~ "/results/_a"));
    vfs.symlink(v ~ "/results/a", "_a");
    assert(!store.publishedDiagnostics("a", bytes), "diagnostics were read through a link at the key");
}

/// BGA7: a result's diagnostics live in `diagnostics` beside `record` and
/// `out/`, sealed, their size and digest in the record, so an action may
/// declare `output.log`. A lookup reads them whole: missing, cut short or of
/// another digest is `corrupt`, a failed read `unreadable`. Verification
/// rehashes them, and an eviction copies them into the digest record only
/// when they match (BGS5, ST19).
@("store.BGA7.diagnosticsBesideTheOutputs")
@system unittest
{
    import std.conv : octal;
    import sparkles.base.hash.blake3 : blake3;
    import sparkles.base.io.errors : OpKind;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : Fault, MemNode, MemVfs;

    auto vfs = new MemVfs(new MemNode[2048], new ubyte[1 << 19]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
    auto run = build.value.walkAll("run");
    alias S = Store!(typeof(build.value));
    S store, reader;
    assert(S.open(build.value, "publisher", store));
    assert(S.open(build.value, "reader", reader));
    scope (exit)
    {
        store.close();
        reader.close();
    }
    const v = "build/" ~ layoutDir;
    // An action that declares `output.log` and says something else.
    const(ResultRecord)* publishAs(string key, int status, string diagnostics, string declared = "declared\n")
    {
        cast(void) run.value.removeTree("t");
        auto dir = run.value.walkAll("t");
        assert(!dir.value.writeFileAtomic("output.log", declared).hasError);
        ResultRecord r;
        r.task = "t";
        r.resultKey = key;
        r.status = status;
        r.outputs = [OutputRecord("output.log", declared.length, false, blake3(cast(const(ubyte)[]) declared))];
        r.keepDiagnostics(cast(const(ubyte)[]) diagnostics);
        auto p = store.publish(run.value, "t", r, "x");
        store.releaseLeases();
        return p;
    }
    string contents(string path) => cast(string) vfs.contents(v ~ "/" ~ path).idup;

    // Both kept, apart: the declared `output.log` among the outputs and in
    // the outputs digest, the diagnostics beside `out/`.
    assert(publishAs("both", 0, "warning: other text\n") !is null, store.note);
    assert(contents("results/both/out/output.log") == "declared\n");
    assert(contents("results/both/diagnostics") == "warning: other text\n");
    version (Posix)
        assert(statPath(build.value, layoutDir ~ "/results/both/diagnostics").value.permissions == octal!444,
            "the diagnostics stayed writable");
    LookupOutcome outcome;
    auto hit = reader.find("both", ["output.log"], outcome);
    assert(hit !is null && outcome == LookupOutcome.hit, reader.note);
    assert(hit.outputs.length == 1 && hit.outputs[0].path == "output.log");
    assert(cast(const(char)[]) hit.diagnostics == "warning: other text\n");
    // An empty stream: recorded as size 0, its file present and empty.
    assert(publishAs("quiet", 0, "") !is null, store.note);
    assert(contents("results/quiet/record").canFind("diagnostics " ~ hexOf(emptyDigest) ~ " 0\n"));
    assert(vfs.exists(v ~ "/results/quiet/diagnostics") && !contents("results/quiet/diagnostics").length);
    assert(reader.find("quiet", null, outcome) !is null && outcome == LookupOutcome.hit);
    // A failure's diagnostics read whole with it.
    assert(publishAs("failed", 1, "error: no\n") !is null, store.note);
    hit = reader.find("failed", null, outcome);
    assert(hit !is null && hit.status == 1 && cast(const(char)[]) hit.diagnostics == "error: no\n");
    // Diagnostics other than the record names are not published.
    {
        cast(void) run.value.removeTree("t");
        cast(void) run.value.walkAll("t");
        ResultRecord r;
        r.task = "t";
        r.resultKey = "mismatch";
        r.keepDiagnostics(cast(const(ubyte)[]) "one");
        r.diagnostics = cast(const(ubyte)[]) "two";
        assert(store.publish(run.value, "t", r, "x") is null && store.note.canFind("diagnostics"), store.note);
        // A record naming more than a result keeps is refused as that, not
        // as a record that would not read back (agy review 30, finding 7).
        r.resultKey = "too-long";
        r.keepDiagnostics(cast(const(ubyte)[]) "one");
        r.diagnosticsSize = maxDiagnosticsBytes + 1;
        assert(store.publish(run.value, "t", r, "x") is null);
        assert(store.note.canFind("the diagnostics are more than a result keeps"), store.note);
    }
    reader.releaseLeases();

    // Missing, cut short and of another digest, in place: corrupt.
    foreach (key; ["gone", "cut", "other", "locked", "verified", "evicted", "damaged"])
        assert(publishAs(key, 1, "error: abcdef\n") !is null, store.note);
    assert(vfs.remove(v ~ "/results/gone/diagnostics"));
    assert(reader.find("gone", null, outcome) is null && outcome == LookupOutcome.corrupt, reader.note);
    assert(reader.note.canFind("diagnostics are missing"), reader.note);
    assert(vfs.writeFile(v ~ "/results/cut/diagnostics", cast(const(ubyte)[]) "error: abc"));
    assert(reader.find("cut", null, outcome) is null && outcome == LookupOutcome.corrupt, reader.note);
    assert(vfs.writeFile(v ~ "/results/other/diagnostics", cast(const(ubyte)[]) "error: ABCDEF\n"));
    assert(reader.find("other", null, outcome) is null && outcome == LookupOutcome.corrupt, reader.note);
    assert(reader.note.canFind("do not match their digest"), reader.note);
    // One that cannot be read: `unreadable`, nothing said against it.
    assert(vfs.injectFault(Fault(OpKind.read, "diagnostics")));
    assert(reader.find("locked", null, outcome) is null && outcome == LookupOutcome.unreadable, reader.note);
    vfs.clearFaults();
    assert(reader.find("locked", null, outcome) !is null && outcome == LookupOutcome.hit, reader.note);
    reader.releaseLeases();

    // Verification rehashes them.
    assert(vfs.writeFile(v ~ "/results/verified/diagnostics", cast(const(ubyte)[]) "error: abcdeF\n"));
    assert(reader.verify(["verified"]) == ["verified"]);
    reader.releaseLeases();

    // An eviction copies matching diagnostics into the digest record; damaged
    // ones make the inspection invalid, and no digest record is written.
    assert(vfs.writeFile(v ~ "/results/damaged/diagnostics", cast(const(ubyte)[]) "error: abcdeF\n"));
    bool none(string) => false;
    const report = store.evict(0, 1UL << 30, &none);
    assert(report.evicted.canFind("evicted") && report.evicted.canFind("damaged"), text(report));
    assert(contents("records/evicted").canFind("diagnostics-copy " ~ hexOf(cast(const(ubyte)[]) "error: abcdef\n")));
    assert(!vfs.exists(v ~ "/records/damaged"), "damaged diagnostics were copied into a digest record");
    auto recorded = reader.record("evicted");
    assert(recorded !is null && recorded.diagnosticsCopied
        && cast(const(char)[]) recorded.diagnostics == "error: abcdef\n");
    // A digest record whose copy is not the one it names does not parse.
    {
        ResultRecord r = *recorded;
        r.diagnostics = cast(const(ubyte)[]) "error: abcdeF\n";
        ResultRecord back;
        assert(!parseRecord(r.text, back), "a copy of other bytes read back");
    }
}

/// BGA7 (codex review 27, findings 6 and 7; agy review 27, findings 4 and
/// 9): an empty `diagnostics` is read through its end like any other, so a
/// read that fails is `unreadable` to a lookup, inconclusive to an eviction
/// and reported by verification, never an empty stream; verification names
/// every key it could not read. A result's diagnostics are charged to the
/// results' bound and counted when reclaimed, so a failure with no outputs
/// is evicted too. A publication that installs its own entry returns its
/// diagnostics, as an adopted winner's does.
@("store.BGA7.diagnosticsReadAndCharged")
@system unittest
{
    import sparkles.base.hash.blake3 : blake3;
    import sparkles.base.io.errors : OpKind;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : Fault, MemNode, MemVfs;

    auto vfs = new MemVfs(new MemNode[2048], new ubyte[1 << 19]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
    auto run = build.value.walkAll("run");
    alias S = Store!(typeof(build.value));
    S store, reader;
    assert(S.open(build.value, "publisher", store));
    assert(S.open(build.value, "reader", reader));
    scope (exit)
    {
        store.close();
        reader.close();
    }
    const v = "build/" ~ layoutDir;
    const(ResultRecord)* publishAs(string key, int status, string diagnostics, string[] outputs = null)
    {
        cast(void) run.value.removeTree("t");
        auto dir = run.value.walkAll("t");
        ResultRecord r;
        r.task = "t";
        r.resultKey = key;
        r.status = status;
        foreach (o; outputs)
        {
            assert(!dir.value.writeFileAtomic(o, o).hasError);
            r.outputs ~= OutputRecord(o, o.length, false, blake3(cast(const(ubyte)[]) o));
        }
        r.keepDiagnostics(cast(const(ubyte)[]) diagnostics);
        auto p = store.publish(run.value, "t", r, "x");
        store.releaseLeases();
        return p;
    }

    // Installed: returned with the diagnostics it installed.
    {
        auto mine = publishAs("quiet", 0, "", ["a"]);
        assert(mine !is null && store.installed, store.note);
        assert(mine.diagnostics !is null && !mine.diagnostics.length);
        auto told = publishAs("told", 0, "warning: w\n", ["a"]);
        assert(told !is null && cast(const(char)[]) told.diagnostics == "warning: w\n");
        // As a whole-run hit reads them (BGS12).
        const(ubyte)[] d;
        assert(reader.publishedDiagnostics("told", d) && cast(const(char)[]) d == "warning: w\n");
        assert(reader.publishedDiagnostics("quiet", d) && d !is null && !d.length);
    }

    // An empty file whose read fails: no hit, no copy, no clean verification.
    assert(vfs.injectFault(Fault(OpKind.read, "diagnostics", times: 100)));
    LookupOutcome outcome;
    assert(reader.find("quiet", ["a"], outcome) is null && outcome == LookupOutcome.unreadable,
        text("an unreadable empty transcript served: ", outcome, " ", reader.note));
    {
        const(ubyte)[] d;
        assert(!reader.publishedDiagnostics("quiet", d), "a whole-run hit read an unreadable empty transcript");
    }
    assert(!reader.verify(["quiet"]).length);
    assert(reader.unverified.length == 1 && reader.unverified[0].canFind("quiet: its diagnostics"),
        text(reader.unverified));
    assert(!reader.verify(["told"]).length && reader.unverified.length == 1, text(reader.unverified));
    reader.releaseLeases();
    {
        bool none(string) => false;
        const report = store.evict(0, 1UL << 30, &none);
        assert(!report.evicted.canFind("quiet") && report.inconclusive.canFind("quiet"),
            text("an empty transcript it could not read was evicted with a copy: ", report));
        assert(!vfs.exists(v ~ "/records/quiet"));
    }
    vfs.clearFaults();
    assert(reader.find("quiet", ["a"], outcome) !is null && outcome == LookupOutcome.hit, reader.note);
    assert(!reader.verify(["quiet", "told"]).length && !reader.unverified.length, text(reader.unverified));
    reader.releaseLeases();

    // A failure with no outputs is charged its diagnostics, evicted, and
    // counted when reclaimed.
    {
        bool none(string) => false;
        assert(store.evict(0, 1UL << 30, &none, true).evicted.length >= 2); // `quiet` and `told`
        assert(publishAs("failed", 1, "error: abcdef\n") !is null, store.note);
        bool complete;
        auto all = store.entries(complete);
        assert(complete && all.length == 1 && all[0].key == "failed" && all[0].bytes == 14, text(all));
        const report = store.evict(0, 1UL << 30, &none, true);
        assert(report.evicted == ["failed"] && report.reclaimedBytes == 14 && report.resultBytes == 0,
            text("a diagnostics-only result was not charged: ", report));
        assert(vfs.contents(v ~ "/records/failed").length, "its digest record is written");
    }
}

/// ST8: a regular file with more than one link is never published: on the
/// real backend, which counts links.
@("store.ST8.hardLinkRefused")
@system unittest
{
    version (Posix)
    {
        import core.sys.posix.unistd : link;
        import std.file : mkdirRecurse, write;
        import std.path : buildPath;
        import std.process : environment, thisProcessID;
        import std.string : toStringz;
        import sparkles.base.hash.blake3 : blake3;
        import sparkles.base.vfs.handles : ambientAuthority, openRoot;
        import sparkles.event_horizon.sys : BlockingVfs;

        const top = buildPath(environment.get("TMPDIR", "/tmp"), text("sparkles-store-hardlink-", thisProcessID));
        removeStoreTree(top);
        scope (exit)
            removeStoreTree(top);
        mkdirRecurse(buildPath(top, "build/run/t"));
        write(buildPath(top, "build/run/t/f"), "ffff");
        assert(link(buildPath(top, "build/run/t/f").toStringz, buildPath(top, "build/run/other").toStringz) == 0);
        auto vfs = new BlockingVfs;
        auto build = openRoot!(Rights.all)(vfs, buildPath(top, "build"), ambientAuthority());
        alias S = Store!(typeof(build.value));
        S store;
        assert(S.open(build.value, "test", store));
        scope (exit)
            store.close();
        auto run = build.value.walk("run");
        ResultRecord r;
        r.task = "t";
        r.resultKey = "k";
        r.outputs = [OutputRecord("f", 4, false, blake3(cast(const(ubyte)[]) "ffff"))];
        assert(store.publish(run.value, "t", r, "x") is null);
        assert(store.note.canFind("more than one link"), store.note);
    }
}

/// ST10 (layout-7 milestone 7): growth is signalled after the rename as well
/// as before it, so an eviction that claimed the first marker and ended
/// before the rename leaves the store due; a dead evictor's claim is renamed
/// back to `eviction-due`, never removed.
@("store.ST10.growthIsSignalled")
@system unittest
{
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : MemNode, MemVfs;

    auto vfs = new MemVfs(new MemNode[1024], new ubyte[1 << 18]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
    alias S = Store!(typeof(build.value));
    S store;
    assert(S.open(build.value, "test", store));
    scope (exit)
        store.close();
    const due = "build/" ~ layoutDir ~ "/" ~ evictionDueMarker;
    bool none(string) => false;

    // An eviction claims and ends between the first marker and the rename;
    // that marker was there to claim.
    bool firstMarker;
    store.beforeInstall = (string key) {
        firstMarker = vfs.exists(due);
        vfs.remove(due);
    };
    assert(store.putBlob("k", "t", cast(const(ubyte)[]) "bytes"), store.note);
    store.beforeInstall = null;
    store.releaseLeases();
    assert(firstMarker, "a publication made no marker before its rename");
    assert(vfs.exists(due), "a publication left no marker after its rename");

    // A dead evictor's claim goes back to being the marker.
    cast(void) store.evict(1UL << 40, 1UL << 40, &none);
    assert(!vfs.exists(due));
    enum dead = "0123456789abcdef0123456789abcdef";
    vfs.writeFile(due ~ "." ~ dead, null);
    cast(void) store.evict(1UL << 40, 1UL << 40, &none);
    assert(vfs.exists(due) && !vfs.exists(due ~ "." ~ dead), "a dead evictor's claim was removed");
}

/// ST31, ST35, VFM8 (layout-7 milestone 7): a crash at any point leaves
/// every generation complete or absent. A crash image is cut before every
/// backend call of a publication (blob and tree), a replacement, a
/// condemnation, an eviction (its digest record and move), a removal and a
/// garbage collection: with no unflushed change kept, with each one kept on
/// its own, and with all of them kept whole, cut short or as zeros. In every
/// image each `results/<key>` holds a whole record naming its key, the
/// diagnostics it names and every output it records, each of its size and
/// digest.
@("store.ST31.crashImagesKeepGenerationsWhole")
@slow @system unittest
{
    import core.lifetime : emplace;
    import sparkles.base.hash.blake3 : blake3;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : CrashImageRefusal, MemNode, MemVfs, WriteFate;

    auto vfs = new MemVfs(new MemNode[4096], new ubyte[1 << 20]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
    auto run = build.value.walkAll("run");
    alias S = Store!(typeof(build.value));
    S store;
    const v7 = "build/" ~ layoutDir;
    size_t cuts, images;
    string[] failures;
    // What the operations acknowledged, which no image may undo (codex
    // review 18's note on this test): a removal's key gone, and a
    // condemned generation's condemnation while it stays in place.
    bool removalReturned;
    string condemnedGen;
    auto imageNodes = new MemNode[4096];
    auto imageBytes = new ubyte[1 << 20];
    auto image = new MemVfs(imageNodes, imageBytes);

    // What a reboot finds in `image`: each generation whole, or none.
    void checkImage(ref MemVfs image, string how)
    {
        ++images;
        auto top = openRoot!(Rights.readOnly)(&image, v7, ambientAuthority());
        if (top.hasError)
            return; // the layout itself not yet durable: nothing in it
        // Every record file present is whole (ST35): written in staging/,
        // flushed, renamed.
        foreach (dir; ["records", "manifests", "preimages"])
        {
            auto d = top.value.walk(dir);
            if (d.hasError)
                continue;
            bool dirListed;
            foreach (f; listNames(d.value, dirListed))
                if (recordBody(cast(const(char)[]) image.contents(v7 ~ "/" ~ dir ~ "/" ~ f)) is null)
                    failures ~= text(how, ": ", dir, "/", f, " is cut short");
        }
        auto results = top.value.walk("results");
        if (results.hasError)
            return;
        if (removalReturned && image.exists(v7 ~ "/results/gone"))
            failures ~= text(how, ": an acknowledged removal came back");
        bool listed;
        foreach (key; listNames(results.value, listed))
        {
            if (!isValidKey(key))
                continue; // no generation: an opener's ST32 probe, say
            const at = v7 ~ "/results/" ~ key;
            if (key == "rot" && condemnedGen.length)
            {
                ResultRecord rr;
                if (parseRecord(cast(string) image.contents(at ~ "/record").idup, rr) && rr.generation == condemnedGen
                    && !image.exists(v7 ~ "/leases/rot/" ~ S.condemnedPrefix ~ condemnedGen))
                    failures ~= text(how, ": a condemned generation in place lost its condemnation");
            }
            ResultRecord r;
            if (!parseRecord(cast(string) image.contents(at ~ "/record").idup, r) || r.resultKey != key)
            {
                failures ~= text(how, ": results/", key, " has no whole record of its key");
                continue;
            }
            // BGA7: the diagnostics it names, whole.
            if (r.hasDiagnostics && (!image.exists(at ~ "/diagnostics")
                || image.contents(at ~ "/diagnostics").length != r.diagnosticsSize
                || blake3(image.contents(at ~ "/diagnostics")) != r.diagnosticsDigest))
                failures ~= text(how, ": results/", key, "/diagnostics is not as recorded");
            if (key == "rot")
                continue; // damaged on purpose: its bytes are not as recorded until it moves
            foreach (ref o; r.outputs)
            {
                const bytes = image.contents(at ~ "/out/" ~ o.path);
                if (!image.exists(at ~ "/out/" ~ o.path) || bytes.length != o.size || blake3(bytes) != o.digest)
                    failures ~= text(how, ": results/", key, "/out/", o.path, " is not as recorded");
            }
        }
    }
    void checkCut(size_t call)
    {
        ++cuts;
        const n = vfs.unflushedChanges();
        bool keepNone(size_t) @safe nothrow @nogc => false;
        bool keepAll(size_t) @safe nothrow @nogc => true;
        void one(scope bool delegate(size_t) @safe nothrow @nogc keep, WriteFate fate, string how)
        {
            emplace(image, imageNodes, imageBytes); // fresh, on the same buffers
            if (vfs.buildCrashImage(*image, keep, fate))
                checkImage(*image, text("call ", call, ", ", how));
            else if (vfs.crashImageRefusal == CrashImageRefusal.arena)
                failures ~= text("call ", call, ", ", how, ": the image arena ran out"); // the test's, not a state
        }
        one(&keepNone, WriteFate.whole, "nothing unflushed kept");
        foreach (fate; [WriteFate.whole, WriteFate.cut, WriteFate.zeros])
            one(&keepAll, fate, text("all kept, ", fate));
        foreach (i; 0 .. n)
        {
            bool only(size_t c) @safe nothrow @nogc => c == i;
            one(&only, WriteFate.cut, text("only change ", i, " kept, cut"));
            // A prefix: everything up to `i`, as a flush that depends on it
            // would have kept, and nothing after.
            bool upTo(size_t c) @safe nothrow @nogc => c <= i;
            one(&upTo, WriteFate.zeros, text("changes up to ", i, " kept, zeros"));
        }
    }
    // Logged from before the store opens: its open's own changes are cut too.
    vfs.startCrashLog();
    vfs.hook = (size_t call, ref MemVfs fs) @trusted nothrow @nogc {
        alias Check = void delegate(size_t) @safe nothrow @nogc;
        (cast(Check) &checkCut)(call);
    };
    scope (exit)
        vfs.hook = null;
    assert(S.open(build.value, "test", store));
    scope (exit)
        store.close();

    // Publications: a blob, a tree, a replacement.
    assert(store.putBlob("blob", "t", cast(const(ubyte)[]) "blob bytes"), store.note);
    {
        // Written as an action writes it: no flush of its own.
        auto dir = run.value.walkAll("t/sub");
        {
            auto f = dir.value.openFile!(OpenMode(Access.write, Disposition.createNew))("f");
            assert(!f.hasError && !f.value.write(cast(const(ubyte)[]) "tree bytes").hasError);
        }
        ResultRecord r;
        r.task = "t";
        r.resultKey = "tree";
        r.outputs = [OutputRecord("sub/f", 10, false, blake3(cast(const(ubyte)[]) "tree bytes"))];
        r.keepDiagnostics(cast(const(ubyte)[]) "warning: tree\n"); // BGA7: sealed beside `out/`
        assert(store.publish(run.value, "t", r, "x") !is null, store.note);
    }
    store.releaseLeases();
    assert(store.putBlob("blob", "t", cast(const(ubyte)[]) "new bytes", "blob", true, null,
        store.handOffCount("blob")), store.note);
    store.releaseLeases();
    // A condemnation.
    assert(store.putBlob("rot", "t", cast(const(ubyte)[]) "rotting", "blob", false), store.note);
    store.releaseLeases();
    vfs.hook = null;
    vfs.writeFile(v7 ~ "/results/rot/out/blob", cast(const(ubyte)[]) "ROTTING");
    vfs.hook = (size_t call, ref MemVfs fs) @trusted nothrow @nogc {
        alias Check = void delegate(size_t) @safe nothrow @nogc;
        (cast(Check) &checkCut)(call);
    };
    store.hashSample = 1;
    const rotGen = store.publishedRecord("rot").generation;
    assert(store.find("rot") is null);
    condemnedGen = rotGen; // acknowledged: condemned and flushed
    store.releaseLeases();
    // Collections: an eviction, a removal, garbage collection.
    bool none(string) => false;
    cast(void) store.evict(0, 1UL << 40, &none);
    assert(store.putBlob("gone", "t", cast(const(ubyte)[]) "gone"), store.note);
    store.releaseLeases();
    string[] held;
    assert(store.remove((ref const ResultRecord r) => r.resultKey == "gone", &none, held) == ["gone"]);
    removalReturned = true;
    cast(void) store.collectGarbage(&none);
    // A manifest list rewritten, and a digest record replaced.
    {
        Manifest m;
        m.files = [ManifestEntry("libs/a.d")];
        store.useManifest("declared", m, "tree");
        Manifest m2;
        m2.files = [ManifestEntry("libs/b.d")];
        store.useManifest("declared", m2, "blob");
    }
    assert(store.putBlob("again", "t", cast(const(ubyte)[]) "first"), store.note);
    store.releaseLeases();
    cast(void) store.evict(0, 1UL << 40, &none);
    assert(store.putBlob("again", "t", cast(const(ubyte)[]) "second"), store.note);
    store.releaseLeases();
    cast(void) store.evict(0, 1UL << 40, &none);
    // The layout retired, as a later layout's collection retires it.
    assert(store.close());
    assert(collectOlderLayouts(build.value, &none, layoutVersion + 1, 0, force: true) == [layoutDir]);
    vfs.hook = null;

    assert(cuts > 100 && images > cuts, text(cuts, " cuts, ", images, " images"));
    assert(!failures.length, failures.length > 10 ? text(failures[0 .. 10]) : text(failures));
}

/// ST30 (layout-7 milestone 7): an owner killed at any backend call of a
/// publication, an eviction or a removal leaves every generation complete
/// or absent and every surviving owner's hold intact, and nothing of the
/// dead owner (its marks, holds or staging) keeps a survivor waiting: the
/// survivor's collection, run then, moves everything but what it holds.
@("store.ST30.processDeathAtEveryCall")
@slow @system unittest
{
    import sparkles.base.hash.blake3 : blake3;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import std.traits : lvalueOf;
    import sparkles.base.vfs.mem : MemNode, MemVfs;

    alias D = typeof(openRoot!(Rights.all)(lvalueOf!(MemVfs*), "", ambientAuthority()).value);
    alias S = Store!D;
    bool none(string) => false;
    size_t killed;
    string[] failures;
    for (size_t at = 0;; ++at)
    {
        auto vfs = new MemVfs(new MemNode[2048], new ubyte[1 << 19]);
        vfs.mkdirs("build");
        const v7 = "build/" ~ layoutDir;
        // The survivor: it holds `held` throughout.
        const q = vfs.newProcess();
        vfs.process = q;
        auto qTop = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
        S survivor;
        assert(S.open(qTop.value, "survivor", survivor));
        assert(survivor.putBlob("held", "t", cast(const(ubyte)[]) "held bytes"), survivor.note);
        assert(survivor.hold("held"));
        const heldGen = survivor.publishedRecord("held").generation;
        // The owner that dies.
        const p = vfs.newProcess();
        vfs.process = p;
        auto pTop = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
        S dying;
        assert(S.open(pTop.value, "dying", dying));
        const start = vfs.totalCalls;
        bool died;
        void checkAfterDeath()
        {
            vfs.process = q;
            scope (exit)
                vfs.process = p;
            // The survivor's held generation exactly, by its id, before
            // anything of the survivor's acquires it again (codex review
            // 18's note on this test).
            if (!vfs.exists(v7 ~ "/results/held") || survivor.publishedRecord("held").generation != heldGen)
                failures ~= text("killed at ", at, ": the survivor's held generation moved");
            // Every generation complete or absent.
            auto results = qTop.value.walk(layoutDir ~ "/results");
            bool listed;
            foreach (key; results.hasError ? null : listNames(results.value, listed))
            {
                ResultRecord r;
                const at_ = v7 ~ "/results/" ~ key;
                if (!parseRecord(cast(string) vfs.contents(at_ ~ "/record").idup, r) || r.resultKey != key)
                {
                    failures ~= text("killed at ", at, ": results/", key, " incomplete");
                    continue;
                }
                foreach (ref o; r.outputs)
                    if (blake3(vfs.contents(at_ ~ "/out/" ~ o.path)) != o.digest)
                        failures ~= text("killed at ", at, ": results/", key, "/out/", o.path, " incomplete");
            }
            // Nothing of the dead owner blocks the survivor's collection.
            cast(void) survivor.collectGarbage(&none);
            cast(void) survivor.evict(0, 1UL << 40, &none);
            foreach (key; results.hasError ? null : listNames(results.value, listed))
                if (key != "held")
                    failures ~= text("killed at ", at, ": results/", key, " left for a dead owner");
            // And its held generation survived that collection, still held.
            if (!vfs.exists(v7 ~ "/results/held") || survivor.publishedRecord("held").generation != heldGen)
                failures ~= text("killed at ", at, ": the survivor's collection moved its own held generation");
            ubyte[] bytes;
            if (!survivor.readBlob("held", bytes) || bytes != cast(const(ubyte)[]) "held bytes")
                failures ~= text("killed at ", at, ": the survivor's held generation is not served");
        }
        vfs.hook = (size_t call, ref MemVfs fs) @trusted nothrow @nogc {
            if (died || fs.totalCalls - start != at)
                return;
            died = true;
            fs.exit(p); // its descriptors closed, its locks gone (ST4)
            alias Check = void delegate() @safe nothrow @nogc;
            (cast(Check) &checkAfterDeath)();
        };
        // What it does: publishes, evicts, removes.
        cast(void) dying.putBlob("mine", "t", cast(const(ubyte)[]) "mine");
        cast(void) dying.putBlob("other", "t", cast(const(ubyte)[]) "other");
        dying.releaseLeases();
        cast(void) dying.evict(0, 1UL << 40, &none);
        string[] heldKeys;
        cast(void) dying.remove((ref const ResultRecord r) => r.resultKey == "other", &none, heldKeys);
        vfs.hook = null;
        if (!died)
            break; // it finished before call `at`: every call has been a cut
        ++killed;
        vfs.process = q;
        survivor.close();
    }
    assert(killed > 50, text(killed, " deaths"));
    assert(!failures.length, failures.length > 10 ? text(failures[0 .. 10]) : text(failures));
}

/// ST26, ST27 (layout-7 milestone 8): use dates a result, not a hold. A key
/// held early and used once late is dated by the use; one used twice two
/// hours apart by the second; a manifest list written last week whose lead
/// was used yesterday is dated yesterday.
@("store.ST26.useDatesAResult")
@system unittest
{
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : MemNode, MemVfs;

    auto vfs = new MemVfs(new MemNode[1024], new ubyte[1 << 18]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
    alias S = Store!(typeof(build.value));
    S store;
    assert(S.open(build.value, "test", store));
    scope (exit)
        store.close();
    enum long day = 86_400, hour = 3600, ns = 1_000_000_000L;
    const t0 = 1_700_000_000L;
    long wall = t0, mono = 0;
    store.useWallSeconds = () => wall;
    store.useMonoNs = () => mono;
    long recencyOf(string key)
    {
        foreach (e; store.entries)
            if (e.key == key)
                return e.recency;
        assert(0, key);
    }

    assert(store.putBlob("held", "t", cast(const(ubyte)[]) "h"), store.note); // used at t0
    assert(store.putBlob("twice", "t", cast(const(ubyte)[]) "t"), store.note); // used at t0
    assert(store.hold("held")); // held from early on
    wall = t0 + 2 * hour;
    mono = 2 * hour * ns;
    store.noteUse("twice");
    wall = t0 + 5 * hour;
    mono = 5 * hour * ns;
    store.noteUse("held"); // its one late use
    assert(recencyOf("held") == (t0 + 5 * hour) * ns, "a hold dated it, not its use");
    assert(recencyOf("twice") == (t0 + 2 * hour) * ns);

    // ST27: a list written last week, its lead used yesterday.
    Manifest m;
    m.files = [ManifestEntry("libs/a.d")];
    store.useManifest("declared", m, "held");
    Manifest other;
    other.files = [ManifestEntry("libs/b.d")];
    store.useManifest("newer", other, "unused-key");
    const v7 = "build/" ~ layoutDir;
    assert(vfs.setMtime(v7 ~ "/manifests/declared", (t0 - 7 * day) * ns));
    assert(vfs.setMtime(v7 ~ "/manifests/newer", (t0 - 3 * day) * ns));
    wall = t0 + day;
    mono = day * ns;
    store.noteUse("held");
    store.releaseLeases();
    const aged = store.oldestFirst("manifests");
    assert(aged.length == 2 && aged[0].name == "newer" && aged[1].name == "declared"
        && aged[1].mtime == (t0 + day) * ns, "a list was dated by its own write, not its lead's use");
}

/// ST31 (codex review 18, finding 3): once a flush fails the owner makes no
/// further durable change. A replacement whose flush after its move fails
/// installs nothing.
@("store.ST31.noInstallAfterAFailedFlush")
@system unittest
{
    import sparkles.base.io.errors : ErrorKind, OpKind;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : Fault, MemNode, MemVfs;

    auto vfs = new MemVfs(new MemNode[1024], new ubyte[1 << 18]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
    alias S = Store!(typeof(build.value));
    S store;
    assert(S.open(build.value, "test", store));
    scope (exit)
        store.close();
    const v7 = "build/" ~ layoutDir;
    assert(store.putBlob("k", "t", cast(const(ubyte)[]) "old"), store.note);
    store.releaseLeases();
    // The flush of `results/` after the move fails, once.
    store.beforeTrash = (string key) {
        assert(vfs.injectFault(Fault(OpKind.fsync, "results", 0, 1, ErrorKind.other, 5)));
    };
    assert(!store.putBlob("k", "t", cast(const(ubyte)[]) "new", "blob", true, null, store.handOffCount("k")));
    store.beforeTrash = null;
    vfs.clearFaults();
    assert(store.durableStopped);
    assert(!vfs.exists(v7 ~ "/results/k"), "installed after a failed flush stopped the owner");
}

/// ST31 (codex review 21, blockers): a stop waits for every primitive whose
/// permission depends on it (another owner's journal, a fixed directory
/// made), as for any durable change; and a stop from inside a durable
/// primitive of the same gate says `deferred`, the primitive completing.
@("store.ST31.stopWaitsForConditionalKinds")
@system unittest
{
    import core.atomic : atomicLoad, atomicStore;
    import core.thread : Thread;
    import core.time : msecs;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : MemNode, MemVfs;
    import sparkles.store.gated : Stop;

    auto vfs = new MemVfs(new MemNode[1024], new ubyte[1 << 18]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
    alias S = Store!(typeof(build.value));
    S store;
    assert(S.open(build.value, "test", store));
    scope (exit)
        store.close();
    const v7 = "build/" ~ layoutDir;
    enum foreign = "0123456789abcdef0123456789abcdef-1";
    vfs.writeFile(v7 ~ "/ended/" ~ foreign, null);
    auto ended = store.writeV().walk("ended");

    // Another thread's stop, while this thread is inside the unlink of
    // another owner's journal: it returns only after the unlink.
    shared bool stopReturned;
    Thread stopper;
    bool sawEarlyReturn;
    void inside()
    {
        stopper = new Thread({
            cast(void) store.gate31.stop();
            atomicStore(stopReturned, true);
        });
        stopper.start();
        Thread.sleep(50.msecs);
        sawEarlyReturn = atomicLoad(stopReturned);
    }
    vfs.hook = (size_t i, ref MemVfs fs) @trusted nothrow @nogc {
        if (!insidePrimitive(store.gate31))
            return;
        vfs.hook = null;
        (cast(void delegate() @nogc nothrow) &inside)();
    };
    assert(!ended.value.exempt!(Exempt.journal).unlinkAt(foreign).hasError);
    vfs.hook = null;
    stopper.join();
    assert(!sawEarlyReturn, "a stop returned while another owner's journal was being removed");
    assert(store.durableStopped && !vfs.exists(v7 ~ "/ended/" ~ foreign));
    // After it: another owner's journal is left; a fixed directory is not made.
    vfs.writeFile(v7 ~ "/ended/" ~ foreign, null);
    assert(ended.value.exempt!(Exempt.journal).unlinkAt(foreign).hasError && vfs.exists(v7 ~ "/ended/" ~ foreign));
    assert(store.writeV().walkAll!(Exempt.fixed)("made-late").hasError && !vfs.exists(v7 ~ "/made-late"));
    // The owner's own journal, opened under its kind, is still written: the
    // file keeps the kind (codex review 21).
    {
        enum journalMode = OpenMode(Access.append, Disposition.createNew);
        auto journals = store.writeV().walk("journals");
        auto own = journals.value.exempt!(Exempt.journal).openFile!journalMode(store.ownerName ~ "-77");
        assert(!own.hasError, "the owner's own journal could not be begun after the stop");
        static immutable ubyte[2] line = ['U', '\n'];
        assert(!own.value.write(line[]).hasError, "the owner's own journal could not be written after the stop");
    }
    // `leases/` itself is never remade by a mark or a lease (codex review
    // 21): its key's directory only.
    {
        import sparkles.store.holds : Created, createInLeases;

        vfs.remove(v7 ~ "/leases");

        assert(createInLeases!(Exempt.mark)(store.writeV(), "zz", ".moving-x") == Created.failed);
        assert(!vfs.exists(v7 ~ "/leases"), "a mark remade the fixed leases/");
        vfs.mkdirs(v7 ~ "/leases");
    }
    // Kinds bound to their names and operations (codex review 21): a signal
    // only on `eviction-due`, a close only on the owner's own file, a flush
    // never a namespace change.
    {
        vfs.writeFile(v7 ~ "/not-a-signal", null);
        auto top = store.writeV().walk("");
        assert(top.value.exempt!(Exempt.signal).unlinkAt("not-a-signal").hasError && vfs.exists(v7 ~ "/not-a-signal"));
        // A signal's rename binds both ends: a signal's name, in its own
        // directory, never `results/` (codex review 24).
        vfs.writeFile(v7 ~ "/eviction-due", null);
        assert(top.value.exempt!(Exempt.signal).renameAt("eviction-due", top.value, "not-a-signal-either").hasError
            && vfs.exists(v7 ~ "/eviction-due"), "a signal was renamed to a name that is no signal");
        {
            auto results = store.writeV().walk("results");
            assert(top.value.exempt!(Exempt.signal).renameAt("eviction-due", results.value, "eviction-due").hasError
                && vfs.exists(v7 ~ "/eviction-due"), "a signal was renamed out of its directory");
            assert(top.value.exempt!(Exempt.signal).renameNoReplaceAt("eviction-due", results.value,
                "eviction-due.k").hasError && !vfs.exists(v7 ~ "/results/eviction-due.k"));
        }
        // Its own claim is still a signal's rename.
        assert(!top.value.exempt!(Exempt.signal).renameAt("eviction-due", top.value, "eviction-due.me").hasError);
        assert(!top.value.exempt!(Exempt.signal).renameAt("eviction-due.me", top.value, "eviction-due").hasError);
        vfs.remove(v7 ~ "/eviction-due");
        auto owners = store.writeV().walk("owners");
        assert(owners.value.exempt!(Exempt.close).unlinkAt("0123456789abcdef0123456789abcdef").hasError);
        static assert(!__traits(compiles, top.value.unlinkAt!(Exempt.flush)("x")));
        // A composite change only under a kind the stop does not govern
        // (codex review 22).
        static assert(!__traits(compiles, top.value.exempt!(Exempt.fixed).writeFileAtomic("x", "y")));
        static assert(!__traits(compiles, top.value.exempt!(Exempt.journal).writeFileAtomic("x", "y")));
        // `flush` neither empties nor writes a file (codex review 22): a
        // published record opened under it keeps its bytes.
        static assert(!__traits(compiles, top.value.exempt!(Exempt.flush)
            .openFile!(OpenMode(Access.write, Disposition.createOrTruncate))("x")));
        vfs.writeFile(v7 ~ "/flushed", cast(const(ubyte)[]) "kept");
        auto f = top.value.exempt!(Exempt.flush).openFile!(OpenMode(Access.write, Disposition.existing))("flushed");
        assert(!f.hasError);
        assert(f.value.write(cast(const(ubyte)[]) "lost").hasError, "a file opened to flush was written");
        // Nor by naming another kind (codex review 23).
        assert(f.value.write!(Exempt.private_)(cast(const(ubyte)[]) "lost").hasError,
            "a file opened to flush was written as another kind");
        assert(f.value.setPermissions!(Exempt.private_)(0x180).hasError,
            "a file opened to flush was chmodded as another kind");
        static assert(!__traits(compiles, top.value.setPermissions!(Exempt.flush)(0x1ed)));
        static assert(!__traits(compiles, top.value.renameAt!(Exempt.flush)("a", top.value, "b")));
        static assert(!__traits(compiles, top.value.renameNoReplaceAt!(Exempt.flush)("a", top.value, "b")));
        assert(f.value.setPermissions(0x180).hasError, "a file opened to flush was chmodded"); // 0600
        assert(!f.value.sync().hasError);
        cast(void) f.value.close();
        assert(vfs.contents(v7 ~ "/flushed") == "kept");
    }
    // A tree whose directory cannot be made writable is not removed, and the
    // failure is returned before any child goes (codex review 21).
    {
        import sparkles.base.io.errors : OpKind;
        import sparkles.base.vfs.mem : Fault;

        vfs.mkdirs(v7 ~ "/trash/sealed");
        vfs.writeFile(v7 ~ "/trash/sealed/f", cast(const(ubyte)[]) "f");
        auto trash = store.writeV().walk("trash");
        assert(vfs.injectFault(Fault(OpKind.setPermissions, "sealed")));
        assert(trash.value.exempt!(Exempt.reclaim).removeTree("sealed").hasError, "a failed chmod was dropped");
        vfs.clearFaults();
        assert(vfs.exists(v7 ~ "/trash/sealed/f"));
        // The same through removeSealed, the store's own path: one failed
        // chmod in its unseal fails it, though removeTree's own would pass
        // (codex review 22).
        assert(vfs.injectFault(Fault(OpKind.setPermissions, "sealed"))); // once
        assert(removeSealed!(Exempt.reclaim)(trash.value, "sealed").hasError, "unseal's failed chmod was dropped");
        vfs.clearFaults();
        assert(vfs.exists(v7 ~ "/trash/sealed/f"));
    }

    // A stop from inside a durable primitive of its own gate is deferred:
    // the primitive completes.
    S second;
    assert(S.open(build.value, "second", second));
    scope (exit)
        second.close();
    Stop how = Stop.done;
    vfs.hook = (size_t i, ref MemVfs fs) @trusted nothrow @nogc {
        if (!insidePrimitive(second.gate31))
            return;
        vfs.hook = null;
        how = second.gate31.stop();
    };
    assert(!second.writeV().mkdirAt("durable-made").hasError, "the admitted primitive did not complete");
    vfs.hook = null;
    assert(how == Stop.deferred && second.durableStopped && vfs.exists(v7 ~ "/durable-made"));

    // A path of several missing components is several admitted changes: a
    // stop inside the first leaves the rest unmade (codex review 22).
    S third;
    assert(S.open(build.value, "third", third));
    scope (exit)
        third.close();
    vfs.hook = (size_t i, ref MemVfs fs) @trusted nothrow @nogc {
        if (!insidePrimitive(third.gate31))
            return;
        vfs.hook = null;
        cast(void) third.gate31.stop();
    };
    cast(void) third.writeV().exempt!(Exempt.fixed).walkAll("fa/fb");
    vfs.hook = null;
    assert(vfs.exists(v7 ~ "/fa") && !vfs.exists(v7 ~ "/fa/fb"), "one admission made a path after a stop");
    // A path is checked whole before anything is made (codex review 23).
    assert(second.writeV().exempt!(Exempt.private_).walkAll("/abs/x").hasError);
    assert(!vfs.exists(v7 ~ "/abs"), "an absolute path made a relative one");
    assert(second.writeV().exempt!(Exempt.private_).walkAll("new/../x").hasError);
    assert(!vfs.exists(v7 ~ "/new"), "a path naming .. made a component before its refusal");
}

/// ST31 (codex review 20, blocker): a store operation started from inside a
/// primitive (a backend's hook reentering the store) is refused before any
/// I/O, so no stop can be raised there; the interrupted primitive completes.
/// A tree removal stopped part way removes nothing more.
@("store.ST31.noOperationInsideAPrimitive")
@system unittest
{
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : MemNode, MemVfs;

    auto vfs = new MemVfs(new MemNode[1024], new ubyte[1 << 18]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
    alias S = Store!(typeof(build.value));
    S store;
    assert(S.open(build.value, "test", store));
    scope (exit)
        store.close();
    const v7 = "build/" ~ layoutDir;

    // A blob's install, and from inside its backend call another publication.
    bool reentered, nestedResult = true, stoppedInside;
    ulong nestedCalls = ulong.max;
    string nestedHoldAll;
    ulong holdAllCalls = ulong.max;
    S second;
    assert(S.open(build.value, "second", second));
    scope (exit)
        second.close();
    bool secondResult;
    string secondNote;
    void nested()
    {
        reentered = true;
        assert(insidePrimitive(store.gate31));
        const before = vfs.totalCalls;
        nestedResult = store.putBlob("other", "t", cast(const(ubyte)[]) "x");
        nestedCalls = vfs.totalCalls - before; // refused before any I/O
        stoppedInside = store.durableStopped;
        // Every entry point, `holdAll`'s and `close`'s included (codex
        // review 21).
        const beforeHold = vfs.totalCalls;
        nestedHoldAll = store.holdAll(["k"]);
        holdAllCalls = vfs.totalCalls - beforeHold;
        // Another store's operation is its own: not refused (a test's hook
        // acting out a second process, ST30).
        secondResult = second.putBlob("second", "t", cast(const(ubyte)[]) "y");
        secondNote = second.note;
        second.releaseLeases();
    }
    store.beforeInstall = (string key) {
        store.beforeInstall = null;
        vfs.hook = (size_t i, ref MemVfs fs) @trusted nothrow @nogc {
            if (!insidePrimitive(store.gate31))
                return; // a read: no primitive admitted yet
            vfs.hook = null;
            (cast(void delegate() @nogc nothrow) &nested)();
        };
    };
    assert(store.putBlob("k", "t", cast(const(ubyte)[]) "k"), store.note);
    vfs.hook = null;
    store.releaseLeases();
    assert(reentered && !nestedResult, "a store operation ran from inside a primitive");
    assert(nestedCalls == 0, text(nestedCalls, " backend calls by an operation from inside a primitive"));
    assert(nestedHoldAll !is null && holdAllCalls == 0, text("holdAll ran from inside a primitive: ",
        holdAllCalls, " backend calls"));

    // A close from inside its own teardown's primitive (the owner file's
    // unlink): refused before any lock, never a wait on its own (codex
    // review 21).
    {
        S third;
        assert(S.open(build.value, "third", third));
        bool innerClose = true, fired;
        void again()
        {
            fired = true;
            innerClose = third.close();
        }
        vfs.hook = (size_t i, ref MemVfs fs) @trusted nothrow @nogc {
            if (!insidePrimitive(third.gate31))
                return;
            vfs.hook = null;
            (cast(void delegate() @nogc nothrow) &again)();
        };
        cast(void) third.close();
        vfs.hook = null;
        assert(fired && !innerClose, "a close ran inside its own teardown");
    }
    assert(secondResult, "another store's operation was refused inside this one's primitive: " ~ secondNote);
    assert(!stoppedInside && !store.durableStopped);
    assert(vfs.exists(v7 ~ "/results/k") && !vfs.exists(v7 ~ "/results/other"));

    // A tree removal stopped after its first entry: what is left stays.
    vfs.mkdirs(v7 ~ "/trash/t");
    foreach (n; ["a", "b", "c"])
        vfs.writeFile(v7 ~ "/trash/t/" ~ n, cast(const(ubyte)[]) n);
    auto trash = store.writeV().walk("trash");
    import sparkles.base.io.errors : OpKind;

    const base = vfs.count(OpKind.unlinkAt);
    vfs.hook = (size_t i, ref MemVfs fs) @trusted nothrow @nogc {
        // Once the first entry is gone: the stop, from inside the backend.
        if (fs.count(OpKind.unlinkAt) == base + 1)
            cast(void) store.gate31.stop();
    };
    assert(trash.value.removeTree("t").hasError, "a removal went on after the stop");
    vfs.hook = null;
    size_t left;
    foreach (n; ["a", "b", "c"])
        left += vfs.exists(v7 ~ "/trash/t/" ~ n);
    assert(left == 2 && vfs.exists(v7 ~ "/trash/t"), text(left, " entries left"));

    // Stopped, the narrowed kinds: a fixed directory is opened, never made;
    // another owner's journal is left; the owner's own may still go.
    assert(store.writeV().walkAll!(Exempt.fixed)("not-there").hasError && !vfs.exists(v7 ~ "/not-there"));
    vfs.writeFile(v7 ~ "/ended/" ~ "0123456789abcdef0123456789abcdef-1", null);
    vfs.writeFile(v7 ~ "/ended/" ~ store.ownerName ~ "-9", null);
    auto ended = store.writeV().walk("ended");
    assert(ended.value.exempt!(Exempt.journal).unlinkAt("0123456789abcdef0123456789abcdef-1").hasError);
    assert(!ended.value.exempt!(Exempt.journal).unlinkAt(store.ownerName ~ "-9").hasError);
    // And no durable change.
    assert(store.writeV().mkdirAt("durable").hasError && !vfs.exists(v7 ~ "/durable"));
}

/// ST19 (codex review 18, finding 4): an inspection follows no link, as a
/// lookup does not. Under the build graph's `beneath` policy, an output
/// reached through a linked directory is invalid: an eviction moves it with
/// no digest record.
@("store.ST19.inspectionFollowsNoLink")
@system unittest
{
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : MemNode, MemVfs;
    import sparkles.base.vfs.types : DotDotPolicy, ResolvePolicy, SymlinkPolicy;

    auto vfs = new MemVfs(new MemNode[1024], new ubyte[1 << 18]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority(),
        ResolvePolicy(SymlinkPolicy.beneath, DotDotPolicy.reject));
    auto run = build.value.walkAll("run");
    alias S = Store!(typeof(build.value));
    S store;
    assert(S.open(build.value, "test", store));
    scope (exit)
        store.close();
    const v7 = "build/" ~ layoutDir;
    {
        import sparkles.base.hash.blake3 : blake3;

        auto dir = run.value.walkAll("t/sub");
        assert(!dir.value.writeFileAtomic("f", "ffff").hasError);
        ResultRecord r;
        r.task = "t";
        r.resultKey = "k";
        r.outputs = [OutputRecord("sub/f", 4, false, blake3(cast(const(ubyte)[]) "ffff"))];
        assert(store.publish(run.value, "t", r, "x") !is null, store.note);
    }
    store.releaseLeases();
    // `out/sub` replaced by a link to a copy elsewhere beneath the root.
    vfs.mkdirs("build/elsewhere");
    vfs.writeFile("build/elsewhere/f", cast(const(ubyte)[]) "ffff");
    auto out_ = build.value.walk(layoutDir ~ "/results/k/out");
    assert(!out_.value.renameAt("sub", out_.value, "gone").hasError);
    vfs.symlink(v7 ~ "/results/k/out/sub", "../../../../elsewhere");
    bool none(string) => false;
    const report = store.evict(0, 1UL << 40, &none);
    assert(report.evicted == ["k"] && !vfs.exists(v7 ~ "/records/k"),
        "an output reached through a link was taken for valid");
}

/// ST19 (agy review 25): a listing whose `results/` cannot be opened is not
/// complete, though the separate listing of its names finds none.
@("store.ST19.anUnopenedResultsIsNoCompleteListing")
@system unittest
{
    import sparkles.base.io.errors : OpKind;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : Fault, MemNode, MemVfs;

    auto vfs = new MemVfs(new MemNode[1024], new ubyte[1 << 18]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
    alias S = Store!(typeof(build.value));
    S store;
    assert(S.open(build.value, "test", store));
    scope (exit)
        store.close();
    assert(vfs.injectFault(Fault(OpKind.openAt, "results", 0, 1, ErrorKind.other, 5)));
    bool complete;
    string[] unmeasured;
    cast(void) store.entries(true, complete, unmeasured);
    const fired = vfs.faultsFired;
    vfs.clearFaults();
    assert(fired == 1, "the listing's open of results/ was not the one failed");
    assert(!complete, "a listing whose results/ could not be opened was complete");
}

/// ST19, BGS7 (codex review 28): a dangling link where `results/` was is no
/// empty store, whatever the root's policy follows: the listing is in part.
@("store.ST19.aDanglingResultsIsNoEmptyStore")
@system unittest
{
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : MemNode, MemVfs;
    import sparkles.base.vfs.types : DotDotPolicy, ResolvePolicy, SymlinkPolicy;

    auto vfs = new MemVfs(new MemNode[1024], new ubyte[1 << 18]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority(),
        ResolvePolicy(SymlinkPolicy.beneath, DotDotPolicy.reject));
    alias S = Store!(typeof(build.value));
    S store;
    assert(S.open(build.value, "test", store));
    scope (exit)
        store.close();
    const v = "build/" ~ layoutDir;
    assert(vfs.rename(v ~ "/results", v ~ "/results-away"));
    vfs.symlink(v ~ "/results", "nowhere");
    bool whole;
    cast(void) store.entries(whole);
    assert(!whole, "a dangling link at results/ listed as an empty store");
}

/// ST19, BGS7 (codex review 27): a result whose record cannot be read is
/// unseen, not absent: the public listing is not whole.
@("store.ST19.anUnreadRecordIsNoCompleteListing")
@system unittest
{
    import sparkles.base.io.errors : OpKind;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : Fault, MemNode, MemVfs;

    auto vfs = new MemVfs(new MemNode[1024], new ubyte[1 << 18]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
    alias S = Store!(typeof(build.value));
    S store;
    assert(S.open(build.value, "test", store));
    scope (exit)
        store.close();
    assert(store.putBlob("k", "t", cast(const(ubyte)[]) "bytes"), store.note);
    store.releaseLeases();
    bool whole;
    assert(store.entries(whole).length == 1 && whole);
    assert(vfs.injectFault(Fault(OpKind.openAt, "record", 0, 1, ErrorKind.other, 5)));
    const listed = store.entries(whole);
    const fired = vfs.faultsFired;
    vfs.clearFaults();
    assert(fired == 1, "the record's open was not the one failed");
    assert(!whole, text("a listing that could not read a record was whole: ", listed.length, " listed"));
    // A record proven gone is a damaged result, read: the listing is whole
    // (agy review 28).
    assert(vfs.remove("build/" ~ layoutDir ~ "/results/k/record"));
    assert(store.entries(whole).length == 0 && whole, "a result without a record left the listing in part");
}

/// ST19 (codex review 24, on review 23): eviction reads, measures and dates
/// a key only through one opened `results/`, and never walks a link at the
/// key to its target, whether its own stat was taken or not.
@("store.ST19.evictionWalksNoLinkedKey")
@system unittest
{
    import sparkles.base.io.errors : OpKind;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : Fault, MemNode, MemVfs;
    import sparkles.base.vfs.types : DotDotPolicy, ResolvePolicy, SymlinkPolicy;

    auto vfs = new MemVfs(new MemNode[1024], new ubyte[1 << 18]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority(),
        ResolvePolicy(SymlinkPolicy.beneath, DotDotPolicy.reject));
    alias S = Store!(typeof(build.value));
    S store;
    assert(S.open(build.value, "test", store));
    scope (exit)
        store.close();
    const v7 = "build/" ~ layoutDir;
    assert(store.putBlob("k", "t", cast(const(ubyte)[]) "bytes"), store.note);
    store.releaseLeases();
    // The generation moved to a sibling name, a link at its key: no `..`,
    // so the resolve policy alone would follow it (agy review 25).
    const target = v7 ~ "/results/_other"; // no key: eviction itself never reads it
    assert(vfs.rename(v7 ~ "/results/k", target));
    vfs.symlink(v7 ~ "/results/k", "_other");
    bool none(string) => false;
    // Its listing of the entries, with no open of `results/` failing, and
    // with its one open of `results/` failing.
    foreach (failOpen; [false, true])
    {
        vfs.clearTouched();
        if (failOpen)
            assert(vfs.injectFault(Fault(OpKind.openAt, "results", 0, 1, ErrorKind.other, 5)));
        bool complete;
        string[] unmeasured;
        cast(void) store.entries(true, complete, unmeasured);
        const fired = vfs.faultsFired;
        vfs.clearFaults();
        assert(!failOpen || fired == 1, "the listing's open of results/ was not the one failed");
        assert(!vfs.touched(target ~ "/record"),
            text("eviction read a linked key's target (results/ failing to open: ", failOpen, ")"));
        // A `results/` that cannot be opened names no key: the listing is
        // incomplete, and nothing beneath it is listed (agy review 25,
        // finding 15).
        assert(!failOpen || (!complete && unmeasured.length == 0), text(complete, " ", unmeasured));
    }
    cast(void) store.evict(0, 1UL << 40, &none);
    assert(vfs.exists(target ~ "/record"));
}

/// BGS7, ST21 (codex review 18, finding 6): a removal decides a key only
/// its digest record holds under the key's mark, reading the record and
/// applying its selector again there: another task's record written since
/// stays.
@("store.BGS7.removalRereadsUnderItsMark")
@system unittest
{
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : MemNode, MemVfs;

    auto vfs = new MemVfs(new MemNode[1024], new ubyte[1 << 18]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
    alias S = Store!(typeof(build.value));
    S store, other;
    assert(S.open(build.value, "test", store));
    assert(S.open(build.value, "other", other));
    scope (exit)
    {
        store.close();
        other.close();
    }
    bool none(string) => false;
    // A record-only key, of task A.
    assert(store.putBlob("k", "A", cast(const(ubyte)[]) "a"), store.note);
    store.releaseLeases();
    assert(store.evict(0, 1UL << 40, &none).evicted == ["k"]);
    // Under the removal's mark, task B's generation was published and evicted.
    store.chosenBeforeMark = (string key) {
        store.chosenBeforeMark = null;
        assert(other.putBlob("k", "B", cast(const(ubyte)[]) "b"), other.note);
        other.releaseLeases();
        assert(other.evict(0, 1UL << 40, &none).evicted == ["k"]);
    };
    string[] held;
    const removed = store.remove((ref const ResultRecord r) => r.task == "A", &none, held);
    assert(!removed.length, "it removed what its selector no longer chose");
    auto r = store.record("k");
    assert(r !is null && r.task == "B", "task B's digest record was dropped");
}

/// BGS7, ST21 (codex review 19, finding 6): every row of ST21's removal
/// table, each from a fresh store: the key's outcome, what is left at it,
/// and whether the removal reports a problem.
@("store.BGS7.removalOutcomeTable")
@system unittest
{
    import sparkles.base.io.errors : OpKind;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : Fault, MemNode, MemVfs;

    import sparkles.base.vfs.handles : Dir;

    alias St = Store!(Dir!(MemVfs, Rights.all));

    bool none(string) => false;
    bool everyone(string) => true;
    const v7 = "build/" ~ layoutDir;
    const ubyte[] a = cast(const(ubyte)[]) "a", b = cast(const(ubyte)[]) "b";
    const otherRecord = wholeRecord("format 99\ngeneration x\nsomething else\n"); // whole (ST35)

    // `setUp` builds the state; `during` runs under the removal's mark; the
    // removal selects task A's records.
    void row(string name, Removal want, bool fails, bool resultLeft, string recordLeft,
        scope void delegate(MemVfs* vfs, ref St store,
            ref St other) setUp,
        scope void delegate(MemVfs* vfs, ref St store,
            ref St other) during = null,
        bool delegate(string) alive = null)
    {
        auto vfs = new MemVfs(new MemNode[1024], new ubyte[1 << 18]);
        vfs.mkdirs("build");
        auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
        alias S = Store!(typeof(build.value));
        S store, other;
        assert(S.open(build.value, "test", store));
        assert(S.open(build.value, "other", other));
        scope (exit)
        {
            store.close();
            other.close();
        }
        setUp(vfs, store, other);
        if (during !is null)
            store.underRemovalMark = (string key) { during(vfs, store, other); };
        string[] held;
        const removed = store.remove((ref const ResultRecord r) => r.task == "A", alive is null ? &none : alive, held);
        store.underRemovalMark = null;
        vfs.clearFaults();
        const outcomes = store.removalOutcomes.filter!(o => o.key == "k").array;
        assert(outcomes.length == 1 && outcomes[0].what == want, text(name, ": ", outcomes, " ", store.removalProblems));
        // Every outward channel agrees with the outcome (codex review 20).
        assert(removed.canFind("k") == (want == Removal.removed), text(name, ": removed ", removed));
        assert(held.canFind("k") == (want == Removal.held), text(name, ": held ", held));
        assert(!!store.removalProblems.length == fails, text(name, ": ", store.removalProblems));
        assert(vfs.exists(v7 ~ "/results/k") == resultLeft, name ~ ": the result");
        // The file itself: `record` serves only a key with no result.
        ResultRecord left;
        assert(recordLeft is null ? !vfs.exists(v7 ~ "/records/k")
            : recordLeft == "other" ? cast(const(char)[]) vfs.contents(v7 ~ "/records/k") == otherRecord
            : vfs.exists(v7 ~ "/records/k") && parseRecord(cast(const(char)[]) vfs.contents(v7 ~ "/records/k"), left)
                && left.task == recordLeft, name ~ ": the digest record");
    }
    void publishA(MemVfs*, ref St s, ref St) { assert(s.putBlob("k", "A", a), s.note); s.releaseLeases(); }
    void publishB(MemVfs*, ref St s, ref St) { assert(s.putBlob("k", "B", b), s.note); s.releaseLeases(); }
    void recordOf(string task)(MemVfs* vfs, ref St s, ref St o)
    {
        assert(s.putBlob("k", task, a), s.note);
        s.releaseLeases();
        assert(s.evict(0, 1UL << 40, &none).evicted == ["k"]);
    }

    // The mark cannot be made: a file is in the way of `leases/k`.
    {
        auto vfs = new MemVfs(new MemNode[1024], new ubyte[1 << 18]);
        vfs.mkdirs("build");
        auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
        St store;
        assert(St.open(build.value, "test", store));
        scope (exit)
            store.close();
        publishA(vfs, store, store);
        store.chosenBeforeMark = (string key) { vfs.writeFile(v7 ~ "/leases/k", cast(const(ubyte)[]) "in the way"); };
        string[] held;
        assert(!store.remove((ref const ResultRecord r) => r.task == "A", &none, held).length);
        assert(store.removalOutcomes.length == 1 && store.removalOutcomes[0].what == Removal.failed
            && store.removalProblems.length, text(store.removalOutcomes));
        assert(vfs.exists(v7 ~ "/results/k"));
    }
    // The key's marks cannot be listed: no competing mark is ruled out, and
    // none was seen, so failed, not held (codex review 20).
    {
        auto vfs = new MemVfs(new MemNode[1024], new ubyte[1 << 18]);
        vfs.mkdirs("build");
        auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
        St store;
        assert(St.open(build.value, "test", store));
        scope (exit)
            store.close();
        publishA(vfs, store, store);
        store.chosenBeforeMark = (string key) {
            assert(vfs.injectFault(Fault(OpKind.readDir, "k", 0, 100)));
        };
        string[] held;
        assert(!store.remove((ref const ResultRecord r) => r.task == "A", &none, held).length);
        vfs.clearFaults();
        assert(!held.length && store.removalOutcomes.length == 1
            && store.removalOutcomes[0].what == Removal.failed, text(store.removalOutcomes, held));
        assert(vfs.exists(v7 ~ "/results/k"));
    }
    row("another collection marks it", Removal.held, false, true, null, (MemVfs* vfs, ref St s, ref St o) {
        publishA(vfs, s, o);
        assert(o.mark("k"));
    }, null, &everyone);
    row("published, selected", Removal.removed, false, false, null, &publishA);
    row("published, selected, held by another", Removal.held, false, true, null, (MemVfs* vfs, ref St s, ref St o) {
        publishA(vfs, s, o);
        assert(o.find("k") !is null);
    }, null, &everyone);
    row("published, selected, its digest record not", Removal.removed, false, false, null,
        (MemVfs* vfs, ref St s, ref St o) {
            recordOf!"B"(vfs, s, o);
            publishA(vfs, s, o);
        });
    row("published, inspection inconclusive", Removal.failed, true, true, null, &publishA,
        (MemVfs* vfs, ref St s, ref St o) {
            // The inspection's stat of the record fails (the selection's
            // read stats it once before).
            assert(vfs.injectFault(Fault(OpKind.statAt, "record", 1)));
        });
    row("published not selected, record selected", Removal.removed, false, true, null,
        (MemVfs* vfs, ref St s, ref St o) {
            recordOf!"A"(vfs, s, o);
            publishB(vfs, s, o);
        });
    row("published not selected, no record", Removal.notSelected, false, true, null, &publishB);
    row("published not selected, record not selected", Removal.notSelected, false, true, "B",
        (MemVfs* vfs, ref St s, ref St o) {
            recordOf!"B"(vfs, s, o);
            publishB(vfs, s, o);
        });
    row("published another format", Removal.otherFormat, false, true, null, (MemVfs* vfs, ref St s, ref St o) {
        vfs.mkdirs(v7 ~ "/results/k");
        vfs.writeFile(v7 ~ "/results/k/record", cast(const(ubyte)[]) otherRecord);
    });
    // Its digest record goes; the key is not removed: a result of another
    // format stays published under it (agy review 26).
    row("published another format, record selected", Removal.otherFormat, false, true, null,
        (MemVfs* vfs, ref St s, ref St o) {
            recordOf!"A"(vfs, s, o);
            vfs.mkdirs(v7 ~ "/results/k");
            vfs.writeFile(v7 ~ "/results/k/record", cast(const(ubyte)[]) otherRecord);
        });
    // One key alone (codex and agy review 26): another key whose record
    // cannot be read is no problem of its removal, and nothing is listed.
    {
        auto vfs = new MemVfs(new MemNode[1024], new ubyte[1 << 18]);
        vfs.mkdirs("build");
        auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
        St store;
        assert(St.open(build.value, "test", store));
        scope (exit)
            store.close();
        publishA(vfs, store, store);
        vfs.mkdirs(v7 ~ "/results/bad");
        vfs.writeFile(v7 ~ "/results/bad/record", cast(const(ubyte)[]) "not a record");
        assert(vfs.injectFault(Fault(OpKind.readDir, "results", 0, 100)));
        string[] held;
        const removed = store.remove((ref const ResultRecord r) => r.resultKey == "k", &none, held, null, "k");
        vfs.clearFaults();
        assert(removed == ["k"] && !store.removalProblems.length, text(removed, " ", store.removalProblems));
        assert(!vfs.exists(v7 ~ "/results/k") && vfs.exists(v7 ~ "/results/bad"));
    }
    row("published unreadable", Removal.failed, true, true, null, &publishA, (MemVfs* vfs, ref St s, ref St o) {
        assert(vfs.injectFault(Fault(OpKind.read, "record")));
    });
    row("published unreadable, record selected", Removal.failed, true, true, null,
        (MemVfs* vfs, ref St s, ref St o) {
            recordOf!"A"(vfs, s, o);
            publishB(vfs, s, o);
        }, (MemVfs* vfs, ref St s, ref St o) {
            assert(vfs.injectFault(Fault(OpKind.read, "record")));
        });
    row("absent, record selected", Removal.removed, false, false, null, &recordOf!"A");
    // A selected result beside a digest record that cannot be read: the
    // failed read is decided first, and nothing moves (codex review 20,
    // blocker).
    row("published selected, record unreadable", Removal.failed, true, true, "B", (MemVfs* vfs, ref St s, ref St o) {
        recordOf!"B"(vfs, s, o);
        publishA(vfs, s, o);
    }, (MemVfs* vfs, ref St s, ref St o) {
        assert(vfs.injectFault(Fault(OpKind.read, "k")));
    });
    // The published-to-record race: selected at the listing, evicted by
    // another owner before the mark; its digest record is what is left.
    {
        auto vfs = new MemVfs(new MemNode[1024], new ubyte[1 << 18]);
        vfs.mkdirs("build");
        auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
        St store, other;
        assert(St.open(build.value, "test", store));
        assert(St.open(build.value, "other", other));
        scope (exit)
        {
            store.close();
            other.close();
        }
        publishA(vfs, store, other);
        store.chosenBeforeMark = (string key) {
            store.chosenBeforeMark = null;
            assert(other.evict(0, 1UL << 40, &none).evicted == ["k"]);
        };
        string[] held;
        assert(store.remove((ref const ResultRecord r) => r.task == "A", &none, held) == ["k"],
            text(store.removalOutcomes, store.removalProblems));
        assert(!vfs.exists(v7 ~ "/records/k") && !vfs.exists(v7 ~ "/results/k"));
    }
    row("absent, record selected, published meanwhile", Removal.failed, true, true, "A", &recordOf!"A",
        (MemVfs* vfs, ref St s, ref St o) {
            // A publisher that read the marks before this removal's mark
            // installs after its reads (a publisher honouring the mark
            // would not publish): made on the fake directly.
            s.beforeRecordDrop = (string key) {
                s.beforeRecordDrop = null;
                vfs.mkdirs(v7 ~ "/results/k");
                vfs.writeFile(v7 ~ "/results/k/record", cast(const(ubyte)[]) otherRecord);
            };
        });
    // Whether a result was published meanwhile cannot be told: reported as
    // that, not as a publication (codex review 21).
    {
        auto vfs = new MemVfs(new MemNode[1024], new ubyte[1 << 18]);
        vfs.mkdirs("build");
        auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
        St store;
        assert(St.open(build.value, "test", store));
        scope (exit)
            store.close();
        recordOf!"A"(vfs, store, store);
        store.beforeRecordDrop = (string key) {
            store.beforeRecordDrop = null;
            assert(vfs.injectFault(Fault(OpKind.statAt, "k", 0, 100)));
        };
        string[] held;
        cast(void) store.remove((ref const ResultRecord r) => r.task == "A", &none, held);
        vfs.clearFaults();
        assert(store.removalOutcomes.length == 1 && store.removalOutcomes[0].what == Removal.failed
            && store.removalOutcomes[0].why.canFind("could not be told"), text(store.removalOutcomes));
        assert(vfs.exists(v7 ~ "/records/k"));
    }
    row("absent, record not selected", Removal.notSelected, false, false, "B", &recordOf!"B");
    row("absent, record another format", Removal.otherFormat, false, false, "other", (MemVfs* vfs, ref St s, ref St o) {
        vfs.mkdirs(v7 ~ "/records");
        vfs.writeFile(v7 ~ "/records/k", cast(const(ubyte)[]) otherRecord);
    });
    row("nothing there", Removal.nothingThere, false, false, null, &recordOf!"A",
        (MemVfs* vfs, ref St s, ref St o) { vfs.remove(v7 ~ "/records/k"); });
    row("record unreadable", Removal.failed, true, false, "A", &recordOf!"A", (MemVfs* vfs, ref St s, ref St o) {
        assert(vfs.injectFault(Fault(OpKind.read, "k")));
    });
    row("mark not removed", Removal.removed, true, false, null, &publishA, (MemVfs* vfs, ref St s, ref St o) {
        assert(vfs.injectFault(Fault(OpKind.unlinkAt, s.markNameOf("k"))));
    });
}

/// ST18 (codex review 18, finding 7): a replacement that cannot move the
/// generation it replaces stops at its pre-move abort: it adopts nothing,
/// hands nothing out, and gives its outputs back.
@("store.ST18.failedMoveAbortsTheReplacement")
@system unittest
{
    import sparkles.base.hash.blake3 : blake3;
    import sparkles.base.io.errors : ErrorKind, OpKind;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : Fault, MemNode, MemVfs;

    auto vfs = new MemVfs(new MemNode[1024], new ubyte[1 << 18]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
    auto run = build.value.walkAll("run");
    alias S = Store!(typeof(build.value));
    S store;
    assert(S.open(build.value, "test", store));
    scope (exit)
        store.close();
    const(ResultRecord)* publishAs(string bytes, bool replacing)
    {
        cast(void) run.value.removeTree("t");
        auto dir = run.value.walkAll("t");
        assert(!dir.value.writeFileAtomic("f", bytes).hasError);
        ResultRecord r;
        r.task = "t";
        r.resultKey = "k";
        r.outputs = [OutputRecord("f", bytes.length, false, blake3(cast(const(ubyte)[]) bytes))];
        auto p = store.publish(run.value, "t", r, "x", replacing, null, store.handOffCount("k"));
        store.releaseLeases();
        return p;
    }
    assert(publishAs("old!", false) !is null, store.note);
    const handOffs = store.handOffCount("k");
    // The move of `results/k` into `trash/` fails.
    assert(vfs.injectFault(Fault(OpKind.renameAt, "k", 0, 1, ErrorKind.other, 5)));
    assert(publishAs("new!", true) is null, "a replacement that could not move adopted the old generation");
    vfs.clearFaults();
    assert(store.handOffCount("k") == handOffs && vfs.exists("build/run/t/f"));
    // Its own new bytes came back, and the old generation is the one there
    // (codex review 19's test notes).
    const oldGen = store.publishedRecord("k").generation;
    assert(cast(const(char)[]) vfs.contents("build/run/t/f") == "new!");
    assert(oldGen.length);

    // After a move, the mark listing cannot be read: the install stops, and
    // so does everything after it: no adoption, its hold withdrawn, its
    // outputs back (codex review 19, finding 7).
    {
        cast(void) run.value.removeTree("t");
        auto dir = run.value.walkAll("t");
        assert(!dir.value.writeFileAtomic("f", "new2").hasError);
        ResultRecord r;
        r.task = "t";
        r.resultKey = "k";
        r.outputs = [OutputRecord("f", 4, false, blake3(cast(const(ubyte)[]) "new2"))];
        // Meanwhile a whole generation is put at the key (the one moved,
        // renamed back from `trash/`): a replacement that went on to adopt
        // would take it.
        store.beforeInstall = (string key) {
            store.beforeInstall = null;
            auto trash = build.value.walk(layoutDir ~ "/trash");
            auto results = build.value.walk(layoutDir ~ "/results");
            bool listed;
            const moved = listNames(trash.value, listed);
            assert(moved.length == 1, text(moved));
            assert(!trash.value.renameAt(moved[0], results.value, "k").hasError);
            assert(vfs.injectFault(Fault(OpKind.readDir, "k", 0, 100)));
        };
        assert(store.publish(run.value, "t", r, "x", true, null, store.handOffCount("k")) is null,
            "a replacement that moved and could not install adopted another generation");
        vfs.clearFaults();
        assert(!store.holdsItself("k"), "an aborted replacement kept its hold");
        store.releaseLeases();
        assert(cast(const(char)[]) vfs.contents("build/run/t/f") == "new2");
    }

    // A replacement of a key only a digest record holds drops the record,
    // inside a retirement, as a move would (codex review 19, finding 7).
    bool none(string) => false;
    assert(store.putBlob("r", "t", cast(const(ubyte)[]) "one"), store.note);
    store.releaseLeases();
    assert(store.evict(0, 1UL << 40, &none).evicted.canFind("r"));
    assert(vfs.exists("build/" ~ layoutDir ~ "/records/r"));
    assert(store.putBlob("r", "t", cast(const(ubyte)[]) "two", "blob", true, null, store.handOffCount("r")), store.note);
    store.releaseLeases();
    assert(!vfs.exists("build/" ~ layoutDir ~ "/records/r"), "a replacement left the digest record it supersedes");
    assert(store.retiringEmpty(), "its retirement did not end");

    // A record-only key another collection marks: the replacement waits,
    // the record untouched (codex review 20, on finding 7).
    assert(store.evict(0, 1UL << 40, &none).evicted.canFind("r"));
    assert(vfs.exists("build/" ~ layoutDir ~ "/records/r"));
    S other;
    assert(S.open(build.value, "other", other));
    scope (exit)
        other.close();
    assert(other.mark("r"));
    assert(!store.putBlob("r", "t", cast(const(ubyte)[]) "three", "blob", true, null, store.handOffCount("r")));
    assert(vfs.exists("build/" ~ layoutDir ~ "/records/r"), "a replacement dropped a record another collection marks");
    other.unmark("r");
    store.releaseLeases();
    // Nor one another owner holds (codex review 21, on finding 7).
    assert(other.lease("r"));
    assert(!store.putBlob("r", "t", cast(const(ubyte)[]) "four", "blob", true, null, store.handOffCount("r")));
    assert(vfs.exists("build/" ~ layoutDir ~ "/records/r"), "a replacement dropped a record another owner holds");
    other.releaseLeases();
    store.releaseLeases();
    // Nor one whose `results/` cannot be opened, `notFound` included: that
    // says nothing of the key, which the replacement inspects instead (codex
    // review 22).
    store.beforeReplacing = (string key) {
        assert(vfs.injectFault(Fault(OpKind.openAt, "results", 0, 50, ErrorKind.notFound, 2)));
    };
    assert(!store.putBlob("r", "t", cast(const(ubyte)[]) "five", "blob", true, null, store.handOffCount("r")));
    store.beforeReplacing = null;
    vfs.clearFaults();
    assert(vfs.exists("build/" ~ layoutDir ~ "/records/r"), "a replacement settled a record without seeing its key absent");
    store.releaseLeases();
    // `results/` failing to open once, then the key found absent under the
    // mark: the digest record is settled, as for a record-only key (codex
    // review 23).
    store.beforeReplacing = (string key) {
        assert(vfs.injectFault(Fault(OpKind.openAt, "results", 0, 1, ErrorKind.notFound, 2)));
    };
    assert(store.putBlob("r", "t", cast(const(ubyte)[]) "six", "blob", true, null, store.handOffCount("r")), store.note);
    store.beforeReplacing = null;
    vfs.clearFaults();
    store.releaseLeases();
    assert(!vfs.exists("build/" ~ layoutDir ~ "/records/r"), "a replacement left the digest record it supersedes");
}

/// ST8 (codex review 18, finding 10): an output its action already made
/// read-only is published like any other, on the real backend.
@("store.ST8.readOnlyOutputPublishes")
@system unittest
{
    version (Posix)
    {
        import std.conv : octal;
        import std.file : mkdirRecurse, setAttributes, write;
        import std.path : buildPath;
        import std.process : environment, thisProcessID;
        import sparkles.base.hash.blake3 : blake3;
        import sparkles.base.vfs.handles : ambientAuthority, openRoot;
        import sparkles.event_horizon.sys : BlockingVfs;

        const top = buildPath(environment.get("TMPDIR", "/tmp"), text("sparkles-store-readonly-", thisProcessID));
        removeStoreTree(top);
        scope (exit)
            removeStoreTree(top);
        mkdirRecurse(buildPath(top, "build/run/t"));
        write(buildPath(top, "build/run/t/f"), "ffff");
        setAttributes(buildPath(top, "build/run/t/f"), octal!444);
        auto vfs = new BlockingVfs;
        auto build = openRoot!(Rights.all)(vfs, buildPath(top, "build"), ambientAuthority());
        alias S = Store!(typeof(build.value));
        S store;
        assert(S.open(build.value, "test", store));
        scope (exit)
            store.close();
        auto run = build.value.walk("run");
        ResultRecord r;
        r.task = "t";
        r.resultKey = "k";
        r.outputs = [OutputRecord("f", 4, false, blake3(cast(const(ubyte)[]) "ffff"))];
        assert(store.publish(run.value, "t", r, "x") !is null, store.note);
    }
}

/// ST10, ST31 (codex review 18, finding 11): an install is flushed and
/// signalled right after its rename, so a hand-off that then fails (no
/// link) skips neither.
@("store.ST31.installBookkeepingBeforeTheLink")
@system unittest
{
    import sparkles.base.hash.blake3 : blake3;
    import sparkles.base.io.errors : ErrorKind, OpKind;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : Fault, MemNode, MemVfs;

    auto vfs = new MemVfs(new MemNode[1024], new ubyte[1 << 18]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
    auto run = build.value.walkAll("run");
    alias S = Store!(typeof(build.value));
    S store;
    assert(S.open(build.value, "test", store));
    scope (exit)
        store.close();
    const due = "build/" ~ layoutDir ~ "/" ~ evictionDueMarker;
    auto dir = run.value.walkAll("t");
    assert(!dir.value.writeFileAtomic("f", "ffff").hasError);
    ResultRecord r;
    r.task = "t";
    r.resultKey = "k";
    r.outputs = [OutputRecord("f", 4, false, blake3(cast(const(ubyte)[]) "ffff"))];
    // An eviction claims the first marker; the link then fails.
    store.beforeInstall = (string key) { vfs.remove(due); };
    assert(vfs.injectFault(Fault(OpKind.symlinkAt, "t", 0, 1)));
    assert(store.publish(run.value, "t", r, "x") is null);
    vfs.clearFaults();
    store.beforeInstall = null;
    assert(vfs.exists("build/" ~ layoutDir ~ "/results/k") && vfs.exists(due),
        "an install whose link failed left no growth signal");
    // Three facts (codex review 19, finding 11): installed, durably, and not
    // handed off.
    assert(store.installed && store.installedDurably && !store.handedOff, text(store.installed, " ",
        store.installedDurably, " ", store.handedOff));
    store.releaseLeases();

    // A blob installed whose `results/` flush fails: installed, not known
    // durable; one adopted: handed off, not installed.
    assert(vfs.injectFault(Fault(OpKind.fsync, "results", 0, 1)));
    assert(store.putBlob("b", "t", cast(const(ubyte)[]) "b"));
    vfs.clearFaults();
    assert(store.installed && !store.installedDurably && store.handedOff);
    store.releaseLeases();
}

/// BGS3 (codex review 19, finding 11): a blob adopted from another
/// publication is handed off, not installed.
@("store.BGS3.adoptedBlobIsNotInstalled")
@system unittest
{
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : MemNode, MemVfs;

    auto vfs = new MemVfs(new MemNode[1024], new ubyte[1 << 18]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
    alias S = Store!(typeof(build.value));
    S store, other;
    assert(S.open(build.value, "test", store));
    assert(S.open(build.value, "other", other));
    scope (exit)
    {
        store.close();
        other.close();
    }
    store.beforeInstall = (string key) {
        store.beforeInstall = null;
        assert(other.putBlob("b", "t", cast(const(ubyte)[]) "b"), other.note);
        other.releaseLeases();
    };
    assert(store.putBlob("b", "t", cast(const(ubyte)[]) "b"), store.note);
    assert(!store.installed && store.handedOff, text(store.installed, " ", store.handedOff));
    store.releaseLeases();

    // A call that fails early reports none of its predecessor's facts
    // (codex review 20): the replacement's mark cannot be made.
    assert(store.putBlob("c", "t", cast(const(ubyte)[]) "c"), store.note);
    store.releaseLeases();
    assert(store.installed && store.handedOff);
    vfs.writeFile("build/" ~ layoutDir ~ "/leases/c", cast(const(ubyte)[]) "in the way");
    assert(!store.putBlob("c", "t", cast(const(ubyte)[]) "c2", "blob", true, null, store.handOffCount("c")));
    assert(!store.installed && !store.installedDurably && !store.handedOff, "a failed call kept its predecessor's facts");
    vfs.remove("build/" ~ layoutDir ~ "/leases/c");

    // The winner of a lost install, the same bytes but another declared
    // key: no blob, not adopted (codex review 20).
    {
        import sparkles.base.hash.blake3 : blake3;

        auto run = build.value.walkAll("run/w");
        assert(!run.value.writeFileAtomic("blob", "w").hasError);
        store.beforeInstall = (string key) {
            store.beforeInstall = null;
            ResultRecord r;
            r.task = "t";
            r.declaredKey = "another";
            r.resultKey = "w";
            r.outputs = [OutputRecord("blob", 1, false, blake3(cast(const(ubyte)[]) "w"))];
            auto parent = build.value.walk("run");
            assert(other.publish(parent.value, "w", r, "x") !is null, other.note);
            other.releaseLeases();
        };
        assert(!store.putBlob("w", "t", cast(const(ubyte)[]) "w"), "a winner of another declared key was adopted");
        assert(!store.handedOff);
        // And it holds nothing of the key: the winner's lookup's hold went
        // too, before any release (codex review 21, on finding 7).
        assert(!store.holdsItself("w"), "a rejected winner left a hold");
        store.releaseLeases();
    }
    // A publication refused at admission, the store closed after one that
    // installed, reports none of its predecessor's facts (codex review 21,
    // on finding 11).
    assert(store.putBlob("z", "t", cast(const(ubyte)[]) "z"), store.note);
    assert(store.installed && store.handedOff);
    store.close();
    assert(!store.putBlob("z2", "t", cast(const(ubyte)[]) "z2"));
    assert(!store.installed && !store.handedOff, "a refused admission kept its predecessor's facts");
}


/// ST10, ST25 (codex review 18, finding 12): an eviction claims the growth
/// marker before it collects condemned generations, so a condemnation that
/// lands after that pass is signalled anew, never swallowed by a later
/// claim.
@("store.ST10.claimBeforeTheCondemnedPass")
@system unittest
{
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : MemNode, MemVfs;

    auto vfs = new MemVfs(new MemNode[1024], new ubyte[1 << 18]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
    alias S = Store!(typeof(build.value));
    S store;
    assert(S.open(build.value, "test", store));
    scope (exit)
        store.close();
    const v7 = "build/" ~ layoutDir;
    const due = v7 ~ "/" ~ evictionDueMarker;
    bool none(string) => false;
    assert(store.putBlob("k", "t", cast(const(ubyte)[]) "bytes"), store.note);
    store.releaseLeases();
    vfs.writeFile(v7 ~ "/leases/k/" ~ S.condemnedPrefix ~ store.publishedRecord("k").generation, null);
    vfs.writeFile(due, null);
    bool claimedFirst, marked;
    store.afterMark = (string key) {
        marked = true;
        claimedFirst = vfs.exists(due ~ "." ~ store.ownerName);
    };
    cast(void) store.evict(1UL << 40, 1UL << 40, &none);
    store.afterMark = null;
    assert(marked && claimedFirst, "the condemned generations were collected before the claim");

    // Retry signals (codex review 19, finding 12). A stale condemnation of
    // an absent key whose removal fails once: the store stays due.
    import sparkles.base.io.errors : OpKind;
    import sparkles.base.vfs.mem : Fault;

    vfs.mkdirs(v7 ~ "/leases/gone");
    vfs.writeFile(v7 ~ "/leases/gone/" ~ S.condemnedPrefix ~ "0123", null);
    vfs.writeFile(due, null);
    assert(vfs.injectFault(Fault(OpKind.unlinkAt, S.condemnedPrefix ~ "0123")));
    cast(void) store.evict(1UL << 40, 1UL << 40, &none);
    assert(vfs.faultsFired == 1);
    vfs.clearFaults();
    assert(vfs.exists(due), "a failed condemnation removal left the store not due");

    // The marker cannot be made again: the claim stays, a signal still.
    vfs.writeFile(v7 ~ "/leases/gone/" ~ S.condemnedPrefix ~ "0124", null);
    assert(vfs.injectFault(Fault(OpKind.unlinkAt, S.condemnedPrefix ~ "0124")));
    assert(vfs.injectFault(Fault(OpKind.openAt, evictionDueMarker, 0, 100)));
    const report = store.evict(1UL << 40, 1UL << 40, &none);
    vfs.clearFaults();
    assert(!vfs.exists(due) && vfs.exists(due ~ "." ~ store.ownerName),
        "the claim went though the marker could not be made again: " ~ text(report));

    // A condemned generation with stale names of other generations beside
    // its own: once it moved and the key is absent, every one goes (codex
    // review 20, on finding 12).
    vfs.remove(due ~ "." ~ store.ownerName);
    assert(store.putBlob("many", "t", cast(const(ubyte)[]) "m"), store.note);
    store.releaseLeases();
    const manyGen = store.publishedRecord("many").generation;
    foreach (c; [manyGen, "00112233445566778899aabbccddeeff", "ffeeddccbbaa99887766554433221100"])
        vfs.writeFile(v7 ~ "/leases/many/" ~ S.condemnedPrefix ~ c, null);
    cast(void) store.evict(1UL << 40, 1UL << 40, &none);
    assert(!vfs.exists(v7 ~ "/results/many"));
    foreach (c; ["00112233445566778899aabbccddeeff", "ffeeddccbbaa99887766554433221100"])
        assert(!vfs.exists(v7 ~ "/leases/many/" ~ S.condemnedPrefix ~ c), "a stale condemnation was left: " ~ c);
}

/// BGS5, ST19 (codex review 18, finding 13): a generation whose record is
/// missing counts against the bound, charged its tree, and eviction moves
/// it, with no digest record.
@("store.BGS5.damagedGenerationCounts")
@system unittest
{
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : MemNode, MemVfs;

    auto vfs = new MemVfs(new MemNode[1024], new ubyte[1 << 18]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
    alias S = Store!(typeof(build.value));
    S store;
    assert(S.open(build.value, "test", store));
    scope (exit)
        store.close();
    const v7 = "build/" ~ layoutDir;
    bool none(string) => false;
    assert(store.putBlob("big", "t", cast(const(ubyte)[]) "0123456789"), store.note);
    store.releaseLeases();
    vfs.remove(v7 ~ "/results/big/record");
    // Charged its measured tree, under a nonzero bound (codex review 19's
    // test notes): ten bytes over a bound of five.
    const report = store.evict(5, 1UL << 40, &none);
    assert(report.evicted == ["big"] && !vfs.exists(v7 ~ "/results/big") && !vfs.exists(v7 ~ "/records/big"),
        text(report));
    assert(report.resultBytes == 0, text(report)); // what is left after the move

    // A tree that cannot be measured whole is reported, and the store stays
    // due, from the same traversal that charged it (codex review 19,
    // finding 13).
    import sparkles.base.io.errors : OpKind;
    import sparkles.base.vfs.mem : Fault;

    assert(store.putBlob("big2", "t", cast(const(ubyte)[]) "0123456789"), store.note);
    store.releaseLeases();
    vfs.remove(v7 ~ "/results/big2/record");
    vfs.remove(v7 ~ "/eviction-due");
    assert(vfs.injectFault(Fault(OpKind.statAt, "blob", 0, 100)));
    const unmeasured = store.evict(1UL << 40, 1UL << 40, &none);
    vfs.clearFaults();
    assert(unmeasured.inconclusive.canFind!(s => s.canFind("big2")), text(unmeasured));
    assert(vfs.exists(v7 ~ "/eviction-due"), "an unmeasured tree left the store not due");

    // The candidate listing fails once: no later listing vouches for it.
    vfs.remove(v7 ~ "/eviction-due");
    assert(vfs.injectFault(Fault(OpKind.readDir, "results")));
    const unlisted = store.evict(0, 1UL << 40, &none);
    assert(vfs.faultsFired == 1);
    vfs.clearFaults();
    assert(unlisted.inconclusive.canFind("results/"), text(unlisted));
    assert(vfs.exists(v7 ~ "/eviction-due"), "a failed listing left the store not due");

    // The records' count read only in part (codex review 20): reported, the
    // store due.
    vfs.remove(v7 ~ "/eviction-due");
    assert(vfs.injectFault(Fault(OpKind.readDir, "records", 0, 100)));
    const recordsUnlisted = store.evict(1UL << 40, 0, &none);
    vfs.clearFaults();
    assert(recordsUnlisted.inconclusive.canFind!(s => s.startsWith("the records")), text(recordsUnlisted));
    assert(vfs.exists(v7 ~ "/eviction-due"));

    // A live opener's probe directory in results/ is no generation: not
    // charged, never moved (codex review 20).
    vfs.mkdirs(v7 ~ "/results/.probe-0123456789abcdef0123456789abcdef/st32-dir");
    const probeLeft = store.evict(0, 1UL << 40, &none);
    assert(!probeLeft.evicted.canFind!(k => k.startsWith(".probe-")) && vfs.exists(v7
        ~ "/results/.probe-0123456789abcdef0123456789abcdef"), text(probeLeft));

    // The damaged tree's measured bytes, read below the bound (codex
    // review 20's test note): ten, not one.
    assert(store.putBlob("big3", "t", cast(const(ubyte)[]) "0123456789"), store.note);
    store.releaseLeases();
    vfs.remove(v7 ~ "/results/big3/record");
    assert(store.evict(1UL << 40, 1UL << 40, &none).resultBytes == 10);

    // The first records count whole, a recount after pruning not (codex
    // review 21): reported, the store due.
    assert(store.putBlob("rec", "t", cast(const(ubyte)[]) "a digest record's worth"), store.note);
    store.releaseLeases();
    assert(store.evict(0, 1UL << 40, &none).evicted.canFind("rec"));
    assert(vfs.exists(v7 ~ "/records/rec"));
    vfs.remove(v7 ~ "/eviction-due");
    // Its fourth listing of records/ on: the first count and the
    // eviction's own listings read whole, a recount after them not.
    assert(vfs.injectFault(Fault(OpKind.readDir, "records", 3, 100)));
    const recount = store.evict(1UL << 40, 0, &none);
    const fired = vfs.faultsFired;
    vfs.clearFaults();
    assert(fired > 0, "no recount listed records/");
    assert(recount.inconclusive.canFind!(s => s.startsWith("the records")), text(recount));
    assert(vfs.exists(v7 ~ "/eviction-due"));
}

/// BGS13, ST15 (codex review 18, finding 16): `readBlob` returns bytes
/// only of a blob's record (a success holding exactly `blob`), and a
/// read-only one only while the key still names the generation it read,
/// even when another generation's bytes are the same.
@("store.BGS13.readBlobPinsItsGeneration")
@system unittest
{
    import sparkles.base.hash.blake3 : blake3;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : MemNode, MemVfs;

    auto vfs = new MemVfs(new MemNode[1024], new ubyte[1 << 18]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
    auto ro = openRoot!(Rights.readOnly)(vfs, "build", ambientAuthority());
    auto run = build.value.walkAll("run");
    alias S = Store!(typeof(build.value));
    alias R = Store!(typeof(ro.value));
    S store;
    assert(S.open(build.value, "test", store));
    scope (exit)
        store.close();
    ubyte[] bytes;

    // A failure's record, a `blob` beside it it does not record.
    {
        auto dir = run.value.walkAll("t");
        assert(!dir.value.writeFileAtomic("blob", "unrecorded").hasError);
        ResultRecord r;
        r.task = "t";
        r.resultKey = "failed";
        r.status = 1;
        assert(store.publish(run.value, "t", r, "x") !is null, store.note);
        store.releaseLeases();
    }
    assert(!store.readBlob("failed", bytes), "bytes no blob record vouches for were returned");
    store.releaseLeases();

    // Read-only: replaced between the lookup and the read by a generation of
    // the same bytes.
    assert(store.putBlob("k", "t", cast(const(ubyte)[]) "same"), store.note);
    store.releaseLeases();
    R reader;
    assert(R.openReadOnly(ro.value, reader));
    scope (exit)
        reader.close();
    reader.beforeBlobRead = (string key) {
        assert(store.putBlob("k", "other task", cast(const(ubyte)[]) "same", "blob", true, null,
            store.handOffCount("k")), store.note);
        store.releaseLeases();
    };
    assert(!reader.readBlob("k", bytes), "a borrow returned bytes of a generation it no longer names");
    reader.beforeBlobRead = null;

    // Moved, its condemnation dropped and unmarked between the read and the
    // final checks: the name check, last, sees it gone (codex review 19,
    // finding 16).
    bool none(string) => false;
    assert(reader.readBlob("k", bytes) && bytes == cast(const(ubyte)[]) "same");
    reader.beforeBorrowEnds = (string key) {
        reader.beforeBorrowEnds = null;
        assert(store.evict(0, 1UL << 40, &none).evicted.canFind("k"));
    };
    assert(!reader.readBlob("k", bytes), "a borrow returned bytes of a generation moved before it ended");

    // A record whose declared key is not the blob's: no blob.
    {
        import sparkles.base.hash.blake3 : blake3;

        auto dir = run.value.walkAll("u");
        assert(!dir.value.writeFileAtomic("blob", "decl").hasError);
        ResultRecord r;
        r.task = "u";
        r.declaredKey = "another";
        r.resultKey = "d";
        r.outputs = [OutputRecord("blob", 4, false, blake3(cast(const(ubyte)[]) "decl"))];
        assert(store.publish(run.value, "u", r, "x") !is null, store.note);
        store.releaseLeases();
    }
    assert(!store.readBlob("d", bytes), "a record of another declared key was read as a blob");
    store.releaseLeases();

    // The record rewritten after the lookup read it, its generation id kept
    // and its task changed (codex review 20, on finding 16): the second read
    // sees another record, and the borrow returns nothing.
    assert(store.putBlob("same", "t", cast(const(ubyte)[]) "s"), store.note);
    store.releaseLeases();
    {
        import std.algorithm.searching : endsWith;
        import std.array : replace;

        const rec = "build/" ~ layoutDir ~ "/results/same/record";
        const before = cast(const(char)[]) vfs.contents(rec);
        const changed = wholeRecord(recordBody(before).idup.replace("\ntask t\n", "\ntask u\n"));
        assert(changed != before);
        reader.evidence = (string path, const(Stat)* st, scope const(ubyte)[] content) {
            if (path.endsWith("/same/out/blob"))
            {
                reader.evidence = null;
                vfs.writeFile(rec, cast(const(ubyte)[]) changed);
            }
        };
        assert(!reader.readBlob("same", bytes), "a borrow accepted another record of the same generation id");
        reader.evidence = null;
    }
    // The same values in other bytes (two lines swapped): two borrows must
    // read one record byte for byte (codex review 21, on finding 16).
    assert(store.putBlob("bytes", "t", cast(const(ubyte)[]) "b"), store.note);
    store.releaseLeases();
    {
        import std.algorithm.searching : endsWith;
        import std.array : replace;

        const rec = "build/" ~ layoutDir ~ "/results/bytes/record";
        const before = cast(const(char)[]) vfs.contents(rec);
        const swapped = wholeRecord(recordBody(before).idup.replace("\ntask t\ntoolchain blob\n",
            "\ntoolchain blob\ntask t\n"));
        assert(swapped != before, "the fixture's lines were not found");
        ResultRecord a, b;
        assert(parseRecord(before, a) && parseRecord(swapped, b) && a == b);
        reader.evidence = (string path, const(Stat)* st, scope const(ubyte)[] content) {
            if (path.endsWith("/bytes/out/blob"))
            {
                reader.evidence = null;
                vfs.writeFile(rec, cast(const(ubyte)[]) swapped);
            }
        };
        assert(!reader.readBlob("bytes", bytes), "a borrow accepted the same values in other bytes");
        reader.evidence = null;
        // The same, the callback also looking the key up again, which reads
        // the new bytes: the outer lookup's own digest still decides (codex
        // review 22).
        vfs.writeFile(rec, cast(const(ubyte)[]) before);
        reader.evidence = (string path, const(Stat)* st, scope const(ubyte)[] content) {
            if (path.endsWith("/bytes/out/blob"))
            {
                reader.evidence = null;
                vfs.writeFile(rec, cast(const(ubyte)[]) swapped);
                LookupOutcome nested;
                cast(void) reader.find("bytes", null, nested);
            }
        };
        assert(!reader.readBlob("bytes", bytes), "a nested lookup's digest stood for the outer one's");
        reader.evidence = null;
    }
    // A corrupt result whose record's callback looked another key up: the
    // generation it reports is its own (codex review 23).
    assert(store.putBlob("kc", "t", cast(const(ubyte)[]) "k"), store.note);
    assert(store.putBlob("jc", "t", cast(const(ubyte)[]) "j"), store.note);
    store.releaseLeases();
    {
        import std.algorithm.searching : endsWith;

        const kGen = store.publishedRecord("kc").generation;
        vfs.remove("build/" ~ layoutDir ~ "/results/kc/out/blob");
        reader.evidence = (string path, const(Stat)* st, scope const(ubyte)[] content) {
            if (path.endsWith("/kc/record"))
            {
                reader.evidence = null;
                LookupOutcome nested;
                assert(reader.find("jc", null, nested) !is null && nested == LookupOutcome.hit);
            }
        };
        LookupOutcome outcome;
        assert(reader.find("kc", null, outcome) is null && outcome == LookupOutcome.corrupt, outcome.text);
        reader.evidence = null;
        assert(reader.lookedUpGeneration == kGen, "a corrupt result reported the nested lookup's generation");
    }
    // A condemned one, likewise: its condemnation is found after the nested
    // lookup, and the generation it reports is still its own (codex review
    // 24, on review 23's nested lookup).
    assert(store.putBlob("kd", "t", cast(const(ubyte)[]) "k"), store.note);
    store.releaseLeases();
    {
        import std.algorithm.searching : endsWith;

        const kGen = store.publishedRecord("kd").generation;
        vfs.mkdirs("build/" ~ layoutDir ~ "/leases/kd");
        vfs.writeFile("build/" ~ layoutDir ~ "/leases/kd/" ~ S.condemnedPrefix ~ kGen, null);
        reader.evidence = (string path, const(Stat)* st, scope const(ubyte)[] content) {
            if (path.endsWith("/kd/record"))
            {
                reader.evidence = null;
                LookupOutcome nested;
                assert(reader.find("jc", null, nested) !is null && nested == LookupOutcome.hit);
            }
        };
        LookupOutcome outcome;
        assert(reader.find("kd", null, outcome) is null && outcome == LookupOutcome.corrupt, outcome.text);
        reader.evidence = null;
        assert(reader.lookedUpGeneration == kGen, "a condemned result reported the nested lookup's generation");
    }
}

/// ST36 (codex reviews 19 and 20, finding 18): a process whose identity
/// changed but whose pid did not (a child in a new PID namespace) uses a set
/// of its own, never the parent's, whose lock a vanished thread holds.
@("store.ST36.samePidChildReadsRefusals")
@serial @system unittest
{
    import core.atomic : atomicLoad, atomicStore;
    import core.thread : Thread;
    import core.time : msecs;

    refuse("scope", "parent's", "g");
    auto parents = refusalsOfThisProcess();
    scope (exit)
        refusalsIdentity = &processIdentity;
    // A thread of the "parent" holds its set's lock, and never releases it.
    shared bool holding;
    auto holder = new Thread({
        parents.lock.lock();
        atomicStore(holding, true);
    });
    holder.start();
    holder.join();
    assert(atomicLoad(holding));
    // The child: the same pid, another marker.
    refusalsIdentity = () @trusted nothrow @nogc {
        auto id = processIdentity();
        id.marker ^= 0x5a5a;
        return id;
    };
    shared bool answered;
    bool sawParents = true;
    auto child = new Thread({
        sawParents = isRefused("scope", "parent's", "g");
        atomicStore(answered, true);
    });
    child.isDaemon = true; // a waiter that never wakes does not hold the process
    child.start();
    foreach (_; 0 .. 200)
    {
        if (atomicLoad(answered))
            break;
        Thread.sleep(10.msecs);
    }
    assert(atomicLoad(answered), "a same-pid child waited for a lock no thread of it holds");
    child.join();
    assert(!sawParents, "a child read its parent's refusals");
    assert(refusalsOfThisProcess() !is parents);
}

/// ST36 (codex reviews 19 and 20, finding 18): on concurrent first use, two
/// threads each make a set; one is published, and the other thread records
/// in it: no refusal is lost, and no set is reset in place. Deterministic:
/// the second thread runs whole between the first's making and its swap.
@("store.ST36.refusalsReadyBeforeUse")
@serial @system unittest
{
    import core.atomic : atomicStore;
    import core.thread : Thread;

    atomicStore(refusalSet_, cast(shared RefusalSet) null); // as before any use
    beforeRefusalSwap = () {
        beforeRefusalSwap = null;
        auto second = new Thread({ refuse("scope", "second", "g"); });
        second.start();
        second.join();
    };
    refuse("scope", "first", "g");
    assert(isRefused("scope", "first", "g"), "the first thread's refusal was lost");
    assert(isRefused("scope", "second", "g"), "the second thread's refusal was lost");
}

/// ST36 (codex review 18, finding 18): a child made by a fork that runs no
/// handlers (a raw `clone`), while another thread holds the refusal set's
/// lock, starts the set afresh as a new process and can consult it.
@("store.ST36.handlerlessForkReadsRefusals")
@system unittest
{
    version (linux)
    {
        import core.atomic : atomicLoad, atomicStore;
        import core.stdc.config : c_long;
        import core.sys.linux.unistd : syscall;
        import core.sys.posix.signal : kill, SIGCHLD, SIGKILL;
        import core.sys.posix.sys.wait : waitpid, WEXITSTATUS, WIFEXITED, WNOHANG;
        import core.sys.posix.unistd : _exit;
        import core.thread : Thread;
        import core.time : msecs;

        version (X86_64) enum c_long sysClone = 56;
        else version (AArch64) enum c_long sysClone = 220;
        else
        {
            import sparkles.test_runner.skip : skipTest;

            return skipTest("no raw clone number for this architecture");
        }
        refusalsOfThisProcess(); // this process's set, before the clone
        shared bool holding, done;
        auto holder = new Thread({
            auto g = refusalsOfThisProcess().lock.guard();
            atomicStore(holding, true);
            while (!atomicLoad(done))
                Thread.sleep(1.msecs);
        });
        holder.start();
        while (!atomicLoad(holding))
            Thread.sleep(1.msecs);
        const pid = syscall(sysClone, SIGCHLD, null, null, null, null);
        if (pid == 0)
            _exit(isRefused("scope", "k", "g") ? 1 : 0);
        atomicStore(done, true);
        holder.join();
        assert(pid > 0);
        int status;
        foreach (_; 0 .. 500)
        {
            if (waitpid(cast(int) pid, &status, WNOHANG) == pid)
                break;
            Thread.sleep(10.msecs);
        }
        if (waitpid(cast(int) pid, &status, WNOHANG) == 0)
        {
            kill(cast(int) pid, SIGKILL);
            waitpid(cast(int) pid, &status, 0);
            assert(0, "the child waited for a lock no thread of it holds");
        }
        assert(WIFEXITED(status) && WEXITSTATUS(status) == 0);
    }
}

/// ST35 (codex review 18, finding 19): every record reads back as the
/// record meant. A blob whose task holds a line feed is not published; a
/// preimage without a final newline reads back as written; a manifest whose
/// absent path holds a line feed is not kept; a manifest list whose version
/// line is not its first is no list.
@("store.ST35.everyRecordReadsBack")
@system unittest
{
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : MemNode, MemVfs;

    auto vfs = new MemVfs(new MemNode[1024], new ubyte[1 << 18]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
    alias S = Store!(typeof(build.value));
    S store;
    assert(S.open(build.value, "test", store));
    scope (exit)
        store.close();
    assert(!store.putBlob("k", "t\nformat 5", cast(const(ubyte)[]) "x"), "a task holding a line feed was published");
    store.recordPreimage("task", "abc");
    assert(store.preimage("task") == "abc", store.preimage("task"));
    store.recordPreimage("task", "abc\n");
    assert(store.preimage("task") == "abc\n");
    // A preimage of the framing before it (codex review 19, finding 19):
    // its last line feed was data, so it reads as absent, not one byte short.
    vfs.writeFile("build/" ~ layoutDir ~ "/preimages/" ~ taskFileName("old"),
        cast(const(ubyte)[]) wholeRecord(text("format ", formatVersion, "\ntask old\nabc\n")));
    assert(store.preimage("old") is null, store.preimage("old"));
    // A library name holding a tab would read back as two names: refused.
    {
        import sparkles.base.hash.blake3 : blake3;

        auto run = build.value.walkAll("run/t");
        assert(!run.value.writeFileAtomic("f.o", "obj").hasError);
        auto out_ = OutputRecord("f.o", 3, false, blake3(cast(const(ubyte)[]) "obj"));
        out_.libraries = ["a\tb"];
        out_.librariesKnown = true;
        ResultRecord r;
        r.task = "t";
        r.resultKey = "lib";
        r.outputs = [out_];
        auto parent = build.value.walk("run");
        assert(store.publish(parent.value, "t", r, "x") is null, "a library name holding a tab was published");
        assert(store.note.canFind("read back"), store.note);
        store.releaseLeases();
    }
    Manifest m;
    m.files = [ManifestEntry("libs/a.d")];
    m.absent = ["x\nabsent y"];
    store.useManifest("declared", m, "result");
    assert(!store.manifests("declared").length, "a manifest whose absent path holds a line feed was kept");
    Manifest ok;
    ok.files = [ManifestEntry("libs/a.d")];
    const list = manifestListText([ok]);
    const late = recordBody(cast(const(char)[]) list).idup;
    assert(parseManifestList(list).length == 1);
    assert(!parseManifestList(wholeRecord("--\n" ~ late)).length, "a list whose version line came second was read");
    assert(!parseManifestList(wholeRecord(late ~ late)).length, "a list with two version lines was read");

    // A singleton field twice, or an execute marker other than `x` or `-`:
    // malformed, never read leniently (codex review 20).
    {
        import std.array : replace;

        ResultRecord whole;
        whole.task = "t";
        whole.declaredKey = "d";
        whole.resultKey = "k";
        whole.generation = "0123456789abcdef0123456789abcdef";
        whole.outputs = [OutputRecord("f", 1, false)];
        const text_ = recordBody(whole.text).idup;
        ResultRecord back;
        assert(parseRecord(wholeRecord(text_), back));
        assert(!parseRecord(wholeRecord(text_ ~ "status 1\n"), back), "a second status was read");
        assert(!parseRecord(wholeRecord(text_ ~ "task u\n"), back), "a second task was read");
        assert(!parseRecord(wholeRecord(text_.replace(" 1 - f\n", " 1 y f\n")), back), "an execute marker y was read");
        // The digest's separator, and a record without its toolchain line
        // (codex review 21).
        const outputAt = text_.indexOf("output ") + "output ".length + 64;
        assert(!parseRecord(wholeRecord(text_[0 .. outputAt] ~ "!" ~ text_[outputAt + 1 .. $]), back),
            "a digest without its space was read");
        assert(!parseRecord(wholeRecord(text_.replace("toolchain \n", "")), back), "a record without its toolchain was read");
    }
}

/// BGK9 (agy review 33, finding 26): a record's `library-reader` line is
/// read only where `text` writes it, right after `status` and its
/// `diagnostics`, before the first output; and `libraries` holds a name
/// after each tab, so a tab with none after it is no list.
@("store.BGK9.theRecordGrammarIsTheWritersOnly")
@safe unittest
{
    import std.array : replace;

    ResultRecord whole;
    whole.task = "t";
    whole.declaredKey = "d";
    whole.resultKey = "k";
    whole.generation = "0123456789abcdef0123456789abcdef";
    whole.libraryReader = 2;
    auto o = OutputRecord("f.o", 1, false);
    o.librariesKnown = true;
    o.libraries = ["m"];
    whole.outputs = [o, OutputRecord("g", 1, false)];
    ResultRecord back;
    // As written: after `status`, after its `diagnostics`, after a digest
    // record's copy of them.
    foreach (diagnostics; [0, 1, 2])
    {
        auto r = whole;
        if (diagnostics)
            r.keepDiagnostics(cast(const(ubyte)[]) "o x\n");
        r.diagnosticsCopied = diagnostics == 2;
        const written = r.text;
        assert(parseRecord(written, back) && back.libraryReader == 2, written);
        const text_ = recordBody(written).idup;
        const line = "library-reader 2\n";
        const without = text_.replace(line, "");
        // After an output, or its `libraries`, or before `status`: never
        // where `text` writes it.
        assert(!parseRecord(wholeRecord(without ~ line), back), "a library-reader line after the outputs was read");
        assert(!parseRecord(wholeRecord(without.replace("libraries\tm\n", "libraries\tm\n" ~ line)), back),
            "a library-reader line between outputs was read");
        assert(!parseRecord(wholeRecord(without.replace("\nstatus ", "\n" ~ line ~ "status ")), back),
            "a library-reader line before the status was read");
    }
    const text_ = recordBody(whole.text).idup;
    assert(!parseRecord(wholeRecord(text_.replace("libraries\tm\n", "libraries\t\n")), back),
        "a libraries line of a tab alone was read");
    assert(parseRecord(wholeRecord(text_.replace("libraries\tm\n", "libraries\n")), back)
        && back.outputs[0].librariesKnown && !back.outputs[0].libraries.length);
}

/// ST26 (codex review 18, finding 20): uses written together keep the
/// times they happened, not the time of the append.
@("store.ST26.usesKeepTheirTimes")
@system unittest
{
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : MemNode, MemVfs;

    auto vfs = new MemVfs(new MemNode[1024], new ubyte[1 << 18]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
    alias S = Store!(typeof(build.value));
    S store;
    assert(S.open(build.value, "test", store));
    scope (exit)
        store.close();
    enum long ns = 1_000_000_000L;
    long mono = 0;
    store.useMonoNs = () => mono;
    store.useWallSeconds = () => 1_000L;
    foreach (k; ["a", "b"])
        assert(store.putBlob(k, "t", cast(const(ubyte)[]) k), store.note);
    mono = 2 * 3600 * ns;
    store.noteUsesAt(["a", "b"], [9_000L, 12_000L]); // served at 09:00 and 12:00, written later
    long[string] at;
    foreach (e; store.entries)
        at[e.key] = e.recency;
    assert(at["a"] == 9_000 * ns && at["b"] == 12_000 * ns, text(at));

    // One key used twice in a batch: dated by its later use (codex review
    // 19, finding 20).
    mono = 4 * 3600 * ns;
    store.noteUsesAt(["a", "a"], [20_000L, 30_000L]);
    foreach (e; store.entries)
        at[e.key] = e.recency;
    assert(at["a"] == 30_000 * ns, text(at));
}

/// ST24 (codex review 18, on review 17's finding 3): a stale
/// `.condemned-unidentified` beside an identified, healthy generation does
/// not keep the whole-run path from holding it.
@("store.ST24.unidentifiedNamesNoIdentifiedGeneration")
@system unittest
{
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : MemNode, MemVfs;

    auto vfs = new MemVfs(new MemNode[1024], new ubyte[1 << 18]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
    alias S = Store!(typeof(build.value));
    S store;
    assert(S.open(build.value, "test", store));
    scope (exit)
        store.close();
    assert(store.putBlob("k", "t", cast(const(ubyte)[]) "k"), store.note);
    store.releaseLeases();
    vfs.writeFile("build/" ~ layoutDir ~ "/leases/k/" ~ S.condemnedPrefix ~ "unidentified", null);
    assert(store.holdAll(["k"]) is null, "a stale unidentified condemnation vetoed a healthy generation");
}

/// ST32 (layout-7 milestone 9): every protocol directory and lock file lies
/// in the top directory's one tree. A mount at `v7/journals`, or a file
/// mounted over `v7.lock`, keeps the store from opening, read-only
/// included; an owner file mounted over counts its owner alive.
@("store.ST32.oneTree")
@system unittest
{
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : MemNode, MemVfs;
    import sparkles.base.vfs.types : FsType;
    import sparkles.store.owners : Liveness, probe;

    alias S = Store!(typeof(openRoot!(Rights.all)(new MemVfs(new MemNode[8], new ubyte[64]), "",
        ambientAuthority()).value));
    MemVfs* fresh()
    {
        auto vfs = new MemVfs(new MemNode[1024], new ubyte[1 << 18]);
        vfs.mkdirs("build");
        auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
        S store;
        assert(S.open(build.value, "first", store));
        store.close();
        return vfs;
    }
    const v7 = "build/" ~ layoutDir;
    // `manifests` and `preimages`: read by a read-only lookup too, and
    // checked by its opener (codex review 20).
    foreach (mounted; [v7 ~ "/journals", v7 ~ "/manifests", v7 ~ "/preimages", "build/" ~ layoutDir ~ ".lock"])
    {
        auto vfs = fresh();
        assert(vfs.mount(mounted, FsType.tmpfs));
        auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
        S store;
        assert(!S.open(build.value, "test", store), mounted ~ " a mount, and the store opened");
        auto ro = openRoot!(Rights.readOnly)(vfs, "build", ambientAuthority());
        alias R = Store!(typeof(ro.value));
        R reader;
        assert(!R.openReadOnly(ro.value, reader), mounted ~ " a mount, and a read-only store opened");
        assert(lastOpenRefusal().length, mounted ~ ": the refusal names no reason");
    }
    // A tree the open refuses (here, a file system off the allowlist): it
    // is refused before its owner registers in `owners/`, which it then
    // never touches (codex review 24, on review 23).
    {
        auto vfs = new MemVfs(new MemNode[1024], new ubyte[1 << 18]);
        vfs.mkdirs("build");
        assert(vfs.mount("build", FsType.ext4, false, "ext2"));
        vfs.mkdirs(v7 ~ "/owners");
        auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
        // Any entry made or removed in `owners/` stamps it with the clock.
        const before = statPath(build.value, layoutDir ~ "/owners", identityMask);
        assert(!before.hasError);
        vfs.clockNs = before.value.mtimeNs + 1_000_000_000;
        S store;
        assert(!S.open(build.value, "test", store), "owners/ a mount, and the store opened");
        const after = statPath(build.value, layoutDir ~ "/owners", identityMask);
        assert(!after.hasError && after.value.mtimeNs == before.value.mtimeNs,
            "a refused open made or removed an entry in owners/");
    }
    // A layout with no `owners/` yet, and a protocol directory that is a
    // mount, or a dangling link: refused before `owners/` is made (codex
    // review 26).
    foreach (dangling; [false, true])
    {
        auto vfs = new MemVfs(new MemNode[1024], new ubyte[1 << 18]);
        vfs.mkdirs(v7);
        if (dangling)
            vfs.symlink(v7 ~ "/results", "nowhere");
        else
        {
            vfs.mkdirs(v7 ~ "/results");
            assert(vfs.mount(v7 ~ "/results", FsType.tmpfs));
        }
        auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
        S store;
        assert(!S.open(build.value, "test", store), text("results/ refused (dangling ", dangling, "), and opened"));
        assert(!vfs.exists(v7 ~ "/owners"), text("owners/ was made by an open refused for results/ (dangling ",
            dangling, ")"));
        assert(lastOpenRefusal().canFind("results/"), lastOpenRefusal());
    }
    // A fresh top directory off the allowlist: nothing is written in it,
    // no tag, lock or layout (agy review 25, finding 14).
    {
        auto vfs = new MemVfs(new MemNode[1024], new ubyte[1 << 18]);
        vfs.mkdirs("build");
        assert(vfs.mount("build", FsType.ext4, false, "ext2"));
        auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
        S store;
        assert(!S.open(build.value, "test", store), "an ext2 top, and the store opened");
        foreach (made; ["build/CACHEDIR.TAG", "build/" ~ layoutDir ~ ".lock", v7])
            assert(!vfs.exists(made), made ~ " was made by an open refused for its file system");
    }
    // A protocol directory already there that is a mount: refused before
    // the owner registers, so `owners/` is left as it was (agy review 25,
    // finding 14).
    {
        auto vfs = fresh();
        assert(vfs.mount(v7 ~ "/results", FsType.tmpfs));
        auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
        const before = statPath(build.value, layoutDir ~ "/owners", identityMask);
        assert(!before.hasError);
        vfs.clockNs = before.value.mtimeNs + 1_000_000_000;
        S store;
        assert(!S.open(build.value, "test", store), "results/ a mount, and the store opened");
        const after = statPath(build.value, layoutDir ~ "/owners", identityMask);
        assert(!after.hasError && after.value.mtimeNs == before.value.mtimeNs,
            "an open refused for a mounted results/ registered in owners/ first");
    }
    // A protocol directory that is a link to another directory of the same
    // tree, on its device and no mount root: refused, by its own no-follow
    // stat (codex review 21).
    foreach (linked; ["manifests", "journals"])
    {
        auto vfs = fresh();
        vfs.remove(v7 ~ "/" ~ linked);
        vfs.symlink(v7 ~ "/" ~ linked, "preimages");
        // Under the build graph's policy, which follows a link inside the
        // tree.
        import sparkles.base.vfs.types : DotDotPolicy, ResolvePolicy, SymlinkPolicy;

        const beneath = ResolvePolicy(SymlinkPolicy.beneath, DotDotPolicy.reject);
        auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority(), beneath);
        S store;
        assert(!S.open(build.value, "test", store), linked ~ " a link, and the store opened");
        auto ro = openRoot!(Rights.readOnly)(vfs, "build", ambientAuthority(), beneath);
        alias R = Store!(typeof(ro.value));
        R reader;
        assert(!R.openReadOnly(ro.value, reader), linked ~ " a link, and a read-only store opened");
    }
    // A refusal says why: no layout to open (codex review 23).
    {
        auto vfs = fresh();
        assert(vfs.rename(v7, "build/elsewhere"));
        auto ro = openRoot!(Rights.readOnly)(vfs, "build", ambientAuthority());
        alias R = Store!(typeof(ro.value));
        R reader;
        assert(!R.openReadOnly(ro.value, reader));
        assert(lastOpenRefusal().length, "a read-only open with no layout gave no reason");
    }
    // A protocol directory missing whose own stat fails (EIO) is no absent
    // one: the read-only opener refuses (codex review 23).
    {
        import sparkles.base.io.errors : OpKind;
        import sparkles.base.vfs.mem : Fault;

        auto vfs = fresh();
        vfs.remove(v7 ~ "/manifests");
        auto ro = openRoot!(Rights.readOnly)(vfs, "build", ambientAuthority());
        alias R = Store!(typeof(ro.value));
        R reader;
        assert(vfs.injectFault(Fault(OpKind.statAt, "manifests", 0, 50)));
        assert(!R.openReadOnly(ro.value, reader), "a missing protocol directory's failed stat read as absent");
        vfs.clearFaults();
    }
    // The layout itself, or `owners/`, a link within the tree: refused before
    // the owner registers (codex review 22).
    foreach (linked; ["layout", "owners"])
    {
        import sparkles.base.vfs.types : DotDotPolicy, ResolvePolicy, SymlinkPolicy;

        auto vfs = fresh();
        if (linked == "layout")
        {
            assert(vfs.rename(v7, "build/elsewhere"));
            assert(vfs.symlink(v7, "elsewhere"));
        }
        else
        {
            assert(vfs.rename(v7 ~ "/owners", v7 ~ "/owners-elsewhere"));
            assert(vfs.symlink(v7 ~ "/owners", "owners-elsewhere"));
        }
        const beneath = ResolvePolicy(SymlinkPolicy.beneath, DotDotPolicy.reject);
        auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority(), beneath);
        S store;
        assert(!S.open(build.value, "test", store), linked ~ " a link, and the store opened");
        auto ro = openRoot!(Rights.readOnly)(vfs, "build", ambientAuthority(), beneath);
        alias R = Store!(typeof(ro.value));
        R reader;
        assert(!R.openReadOnly(ro.value, reader), linked ~ " a link, and a read-only store opened");
        // Neither refused store keeps the layout lock: layout maintenance in
        // another process takes it exclusively (codex review 23).
        {
            import sparkles.base.vfs.types : LockKind;
            import sparkles.store.layout : layoutLockName;

            const mine = vfs.process;
            vfs.process = vfs.newProcess();
            scope (exit)
                vfs.process = mine;
            auto lockFile = build.value.openFile!(OpenMode(Access.read, Disposition.existing))(
                layoutLockName(layoutVersion));
            assert(!lockFile.hasError);
            assert(!lockFile.value.lock(LockKind.exclusive, false).hasError,
                linked ~ ": a refused open kept the layout lock");
            cast(void) lockFile.value.close();
        }
    }
    // An owner's file mounted over: alive, whatever lock it takes.
    {
        auto vfs = fresh();
        enum dead = "0123456789abcdef0123456789abcdef";
        vfs.writeFile(v7 ~ "/owners/" ~ dead, null); // unlocked: would be dead
        auto owners = openRoot!(Rights.all)(vfs, v7 ~ "/owners", ambientAuthority());
        assert(probe(owners.value, dead) == Liveness.dead);
        assert(vfs.mount(v7 ~ "/owners/" ~ dead, FsType.tmpfs));
        assert(probe(owners.value, dead) == Liveness.alive, "an owner file mounted over was judged dead");
    }
}

/// ST32 (layout-7 milestone 9): a writable store opens only where its
/// writing primitives work: a file system refusing `flock`, or no-replace
/// rename, or a directory rename into `results/`, keeps a writable opener
/// out; a read-only opener, which writes nothing, still opens where only
/// the renames are refused.
@("store.ST32.writingPrimitivesProbed")
@system unittest
{
    import sparkles.base.io.errors : ErrorKind, OpKind;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : Fault, MemNode, MemVfs;

    auto vfs = new MemVfs(new MemNode[1024], new ubyte[1 << 18]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
    auto ro = openRoot!(Rights.readOnly)(vfs, "build", ambientAuthority());
    alias S = Store!(typeof(build.value));
    alias R = Store!(typeof(ro.value));
    {
        S first;
        assert(S.open(build.value, "first", first));
        first.close();
    }
    foreach (fault; [Fault(OpKind.renameAt, "st32-probe", 0, 0, ErrorKind.unsupported, 95),
            Fault(OpKind.renameAt, "st32-dir", 0, 0, ErrorKind.other, 18)])
    {
        vfs.clearFaults();
        assert(vfs.injectFault(fault));
        S store;
        assert(!S.open(build.value, "test", store), text(fault.name, " refused, and a writable store opened"));
        R reader;
        assert(R.openReadOnly(ro.value, reader), text(fault.name, " refused, and a read-only store did not open"));
        reader.close();
    }
    vfs.clearFaults();
    assert(vfs.injectFault(Fault(OpKind.lockFile, null, 0, 0, ErrorKind.unsupported, 95)));
    S store;
    assert(!S.open(build.value, "test", store), "no flock, and a writable store opened");
    R reader;
    assert(!R.openReadOnly(ro.value, reader), "no flock, and a read-only store opened");
    vfs.clearFaults();
    // An I/O error on the probe's second description, not a would-block:
    // no conflict was witnessed, so no writable open (codex review 20).
    // Its locks: the layout's, the owner's, then the probe's.
    assert(vfs.injectFault(Fault(OpKind.lockFile, null, 2, 1, ErrorKind.other, 5)));
    assert(!S.open(build.value, "test", store), "a lock error passed for a conflict");
    assert(vfs.faultsFired == 1);
    vfs.clearFaults();
    assert(S.open(build.value, "test", store));
    store.close();
}

/// ST32 (layout-7 milestone 9): the store opens only on an allowlisted file
/// system: `xfs` and `zfs` do; `nfs`, `overlay` and `fuse` do not, nor a
/// `tmpfs` mounted without `inode64`, read-only openers included.
@("store.ST32.allowlist")
@system unittest
{
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : MemNode, MemVfs;
    import sparkles.base.vfs.types : FsType;

    void check(FsType type, bool inode64, bool opens, string typeName = null)
    {
        auto vfs = new MemVfs(new MemNode[1024], new ubyte[1 << 18]);
        vfs.mkdirs("build");
        assert(vfs.mount("build", type, inode64, typeName));
        auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
        alias S = Store!(typeof(build.value));
        S store;
        assert(S.open(build.value, "test", store) == opens, text(type, " inode64=", inode64));
        if (opens)
            store.close();
        auto ro = openRoot!(Rights.readOnly)(vfs, "build", ambientAuthority());
        alias R = Store!(typeof(ro.value));
        R reader;
        if (!opens) // a read-only opener checks the type too
            assert(!R.openReadOnly(ro.value, reader), text(type, " read-only"));
    }
    check(FsType.xfs, false, true);
    check(FsType.zfs, false, true);
    // The ext family shares one magic number: only a mount listed `ext4`
    // (codex review 20).
    check(FsType.ext4, false, true);
    check(FsType.ext4, false, false, "ext2");
    check(FsType.ext4, false, false, "ext3");
    check(FsType.tmpfs, true, true);
    check(FsType.tmpfs, false, false);
    check(FsType.nfs, false, false);
    check(FsType.overlay, false, false);
    check(FsType.fuse, false, false);
}

/*
ST31 by construction (codex reviews 19 and 20): the store holds its layout
only through `sparkles.store.gated`'s handles, whose raw handle is private
to that module, so every change passes its admission. The type does that;
this checks nothing reaches around it: the store's handles are gated, no
module but `gated.d` names a raw handle's field or wraps a handle but the
openers, and the exempt kinds are exactly ST31's table.
*/
@("store.ST31.noRawHandle")
@system unittest
{
    import std.algorithm.iteration : map;
    import std.conv : to;
    import std.file : dirEntries, readText, SpanMode;
    import std.path : baseName, buildPath, dirName;
    import std.traits : EnumMembers;
    import sparkles.base.vfs.handles : Dir;
    import sparkles.base.vfs.mem : MemVfs;

    alias S = Store!(Dir!(MemVfs, Rights.all));
    static assert(is(typeof(S.v) == GatedDir!(Dir!(MemVfs, Rights.all))));
    static assert(is(typeof(S.ownersDir) == GatedDir!(Dir!(MemVfs, Rights.all))));
    static assert(!__traits(compiles, (ref GatedDir!(Dir!(MemVfs, Rights.all)) d) => d.raw),
        "a gated handle's raw handle is reachable outside its module");
    // Nor its descriptor: a file whose backend hands one out keeps it
    // behind the wrapper (codex review 21).
    {
        import sparkles.store.gated : GatedFile;

        static struct WithFd
        {
            int ownedFd() => 3;
            int intoOwnedFd() => 3;
            int close() => 0;
            int abandon() => 0;
        }

        alias Wrapped = GatedFile!(WithFd); // the type only, nothing wrapped
        static assert(!__traits(hasMember, Wrapped, "ownedFd") && !__traits(hasMember, Wrapped, "intoOwnedFd"),
            "a gated file hands out its descriptor");
    }

    const here = dirName(__FILE_FULL_PATH__);
    string[] found;
    foreach (e; dirEntries(here, "*.d", SpanMode.shallow))
    {
        if (baseName(e.name) == "gated.d")
            continue;
        size_t lineNo;
        foreach (line; readText(e.name).splitter('\n'))
        {
            ++lineNo;
            const code = line.strip;
            if (code.startsWith("//") || code.canFind("__traits(compiles") || code.canFind("code.canFind("))
                continue; // this test's own words
            // A raw handle reached into, or a handle wrapped or built.
            if (code.canFind(".raw") || code.canFind("GatedDir!D(")
                || (code.canFind("GatedFile!") && !code.canFind("the type only, nothing wrapped"))
                || (code.canFind("gated(") && !code.canFind("read-only: nothing to admit")
                    && !code.canFind("auto v = ioOk(gated(")))
                found ~= text(baseName(e.name), ":", lineNo, ": ", code);
        }
    }
    assert(!found.length, text("reaches around the gated handles (ST31):\n", found.join("\n")));

    // The exempt kinds are ST31's table's, and only those.
    string[] table;
    {
        const spec = readText(buildPath(here, "../../../../../docs/specs/store/memory-model.md"));
        bool inTable;
        foreach (line; spec.splitter('\n'))
        {
            if (line.startsWith("| Exempt kind"))
                inTable = true;
            else if (inTable && line.startsWith("| `"))
                table ~= line[3 .. 3 + line[3 .. $].indexOf('`')];
            else if (inTable && !line.startsWith("| -"))
                break;
        }
    }
    string[] kinds;
    foreach (k; EnumMembers!Exempt)
        if (k != Exempt.none)
            kinds ~= k.to!string.replace("private_", "private");
    import std.algorithm.sorting : sort;

    assert(table.dup.sort.release == kinds.dup.sort.release, text("ST31's table ", table, " and the code's kinds ", kinds));
}

/// ST19 (codex review 19, finding 4): every outcome that decides anything
/// lists the condemnations and ends with the final identity check: a
/// generation with a missing output and a condemnation is `condemned`, and
/// a damaged one whose final stat fails is `inconclusive`.
@("store.ST19.everyOutcomeEndsWithTheFinalCheck")
@system unittest
{
    import sparkles.base.io.errors : ErrorKind, OpKind;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : Fault, MemNode, MemVfs;

    auto vfs = new MemVfs(new MemNode[1024], new ubyte[1 << 18]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
    alias S = Store!(typeof(build.value));
    S store;
    assert(S.open(build.value, "test", store));
    scope (exit)
        store.close();
    const v7 = "build/" ~ layoutDir;
    ResultRecord r;
    string source;

    assert(store.putBlob("k", "t", cast(const(ubyte)[]) "k"), store.note);
    store.releaseLeases();
    const gen = store.publishedRecord("k").generation;
    vfs.remove(v7 ~ "/results/k/out/blob");
    vfs.mkdirs(v7 ~ "/leases/k");
    vfs.writeFile(v7 ~ "/leases/k/" ~ S.condemnedPrefix ~ gen, null);
    assert(store.inspect("k", r, source) == S.Inspection.condemned, "a condemnation was not listed after an invalid output");

    assert(store.putBlob("d", "t", cast(const(ubyte)[]) "d"), store.note);
    store.releaseLeases();
    vfs.remove(v7 ~ "/results/d/record");
    size_t stats;
    foreach (skip; 0 .. 8)
    {
        vfs.clearFaults();
        assert(vfs.injectFault(Fault(OpKind.statAt, "d", skip, 1)));
        const got = store.inspect("d", r, source);
        if (!vfs.faultsFired)
            break; // past the last stat of the name
        ++stats;
        assert(got == S.Inspection.inconclusive, text("stat ", skip, " of the name failed and the outcome was ", got));
    }
    vfs.clearFaults();
    assert(stats >= 2, text(stats, " stats of the name: no final check"));
    assert(store.inspect("d", r, source) == S.Inspection.invalid);

    // Eviction moves only the object it chose: a generation chosen by its id
    // and replaced, under its mark, by a damaged entry is left, as is a
    // generation that cannot be moved, reported (codex review 19, finding 4).
    bool none(string) => false;
    assert(store.putBlob("e", "t", cast(const(ubyte)[]) "e"), store.note);
    store.releaseLeases();
    store.afterMark = (string key) {
        if (key != "e")
            return;
        store.afterMark = null;
        auto results = build.value.walk(layoutDir ~ "/results");
        assert(!results.value.renameAt("e", results.value, "e-aside").hasError);
        vfs.mkdirs(v7 ~ "/results/e");
    };
    const substituted = store.evict(0, 1UL << 40, &none);
    assert(!substituted.evicted.canFind("e") && vfs.exists(v7 ~ "/results/e"),
        "eviction moved an object other than the one it chose: " ~ text(substituted));
    assert(store.putBlob("f", "t", cast(const(ubyte)[]) "f"), store.note);
    store.releaseLeases();
    assert(vfs.injectFault(Fault(OpKind.renameAt, "f", 0, 1)));
    const unmoved = store.evict(0, 1UL << 40, &none);
    vfs.clearFaults();
    assert(unmoved.inconclusive.canFind!(s => s.startsWith("f ")), text(unmoved));

    // Codex review 20, on finding 4. A malformed record with an
    // `unidentified` condemnation is condemned.
    vfs.mkdirs(v7 ~ "/results/u");
    vfs.writeFile(v7 ~ "/results/u/record", cast(const(ubyte)[]) "malformed");
    vfs.mkdirs(v7 ~ "/leases/u");
    vfs.writeFile(v7 ~ "/leases/u/" ~ S.condemnedPrefix ~ "unidentified", null);
    assert(store.inspect("u", r, source) == S.Inspection.condemned, "an unidentified condemnation was not seen");
    // `results/` itself missing observes nothing of the key: inconclusive,
    // not absent.
    assert(vfs.injectFault(Fault(OpKind.openAt, "results", 0, 100, ErrorKind.notFound, 2)));
    const parentless = store.inspect("nothing-here", r, source);
    vfs.clearFaults();
    assert(parentless == S.Inspection.inconclusive, text(parentless));
    // A damaged entry chosen, and another damaged one put at the key under
    // the mark: left, the object chosen being gone.
    vfs.remove(v7 ~ "/leases/u/" ~ S.condemnedPrefix ~ "unidentified");
    store.afterMark = (string key) {
        if (key != "u")
            return;
        store.afterMark = null;
        auto results = build.value.walk(layoutDir ~ "/results");
        assert(!results.value.renameAt("u", results.value, "u-aside").hasError);
        vfs.mkdirs(v7 ~ "/results/u");
        vfs.writeFile(v7 ~ "/results/u/record", cast(const(ubyte)[]) "another malformed");
    };
    const swapped = store.evict(0, 1UL << 40, &none);
    store.afterMark = null;
    assert(!swapped.evicted.canFind("u") && cast(const(char)[]) vfs.contents(v7 ~ "/results/u/record")
        == "another malformed", "eviction moved a damaged entry other than the one it chose: " ~ text(swapped));
    // An entry of another kind (a file at the key) has no directory to pin
    // by, and is still evicted, pinned by its name (codex review 21).
    vfs.writeFile(v7 ~ "/results/w", cast(const(ubyte)[]) "a file at a key");
    const wrong = store.evict(0, 1UL << 40, &none);
    assert(wrong.evicted.canFind("w") && !vfs.exists(v7 ~ "/results/w"), text(wrong));
    // A link at a key, under the graph's policy, which follows links beneath
    // the root: of another kind too, evicted by its name's pin, its target
    // never followed, measured or moved (codex review 22).
    {
        import sparkles.base.vfs.types : DotDotPolicy, ResolvePolicy, SymlinkPolicy;

        vfs.mkdirs(v7 ~ "/results/.probe-target/out");
        assert(vfs.symlink(v7 ~ "/results/l", ".probe-target"));
        auto beneathRoot = openRoot!(Rights.all)(vfs, "build", ambientAuthority(),
            ResolvePolicy(SymlinkPolicy.beneath, DotDotPolicy.reject));
        S linked;
        assert(S.open(beneathRoot.value, "beneath", linked));
        scope (exit)
            linked.close();
        const viaLink = linked.evict(0, 1UL << 40, &none);
        assert(viaLink.evicted.canFind("l") && !vfs.exists(v7 ~ "/results/l"), text(viaLink));
        assert(vfs.exists(v7 ~ "/results/.probe-target/out"), "eviction moved a link's target");
        // The link's own stat failing: never walked, so its target is not
        // read, measured or pinned; the listing is incomplete (codex review
        // 23).
        {
            import sparkles.base.vfs.mem : Fault;

            assert(vfs.symlink(v7 ~ "/results/l2", ".probe-target"));
            assert(vfs.injectFault(Fault(OpKind.statAt, "l2", 0, 1)));
            bool complete;
            string[] unmeasured;
            const listed = linked.entries(true, complete, unmeasured);
            vfs.clearFaults();
            import std.algorithm.searching : any;

            assert(!complete && unmeasured.canFind("l2") && !listed.any!(e => e.key == "l2"),
                text("an entry whose stat failed was walked: ", listed, " ", unmeasured));
        }
    }
}

/// ST31 (codex review 22): a publication whose caller directory is one of
/// the store's own (`results/`, naming a published key) is refused before
/// anything moves.
@("store.ST31.callerDirectoryIsTheCallers")
@system unittest
{
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : MemNode, MemVfs;

    auto vfs = new MemVfs(new MemNode[1024], new ubyte[1 << 18]);
    vfs.mkdirs("build");
    auto build = openRoot!(Rights.all)(vfs, "build", ambientAuthority());
    alias S = Store!(typeof(build.value));
    S store;
    assert(S.open(build.value, "test", store));
    scope (exit)
        store.close();
    const v7 = "build/" ~ layoutDir;
    assert(store.putBlob("k", "t", cast(const(ubyte)[]) "kept"), store.note);
    store.releaseLeases();
    auto results = build.value.walk(layoutDir ~ "/results");
    assert(!results.hasError);
    ResultRecord r;
    r.task = "t";
    r.resultKey = "other";
    assert(store.publish(results.value, "k", r, "x") is null, "a publication took the store's own directory");
    store.releaseLeases();
    // Nor when the check's stat of `results/` fails (codex review 23).
    {
        import sparkles.base.io.errors : OpKind;
        import sparkles.base.vfs.mem : Fault;

        assert(vfs.injectFault(Fault(OpKind.statAt, "results")));
        assert(store.oneOfTheLayouts(build.value), "an EIO on a fixed directory's stat let a directory through");
        vfs.clearFaults();
    }
    assert(vfs.exists(v7 ~ "/results/k/out/blob"), "the published key moved");
    assert(store.note.length, "the refusal names no reason");
}

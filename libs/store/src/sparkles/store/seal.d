/**
Store ST8 and ST31: sealing a staged generation before it is published, and
removing a tree that may hold one.

A sealed tree has every regular file read-only (`0444`, or `0555` when
executable) and every directory beneath its top read-only (`0555`), each
flushed. Deleting it needs its directories writable again, which
`removeSealed` makes them first.
*/
module sparkles.store.seal;

import std.conv : octal;

import sparkles.base.hash.blake3 : blake3, Blake3;
import sparkles.base.vfs.types : Access, Disposition, EntryKind, OpenMode, Stat, StatMask;
import sparkles.store.gated : Exempt, exempt;

/**
A test seam: when set, `seal` treats the flush of each output it names as
failed, on a backend a test cannot inject faults into (the real one, under
the build graph). Process-wide, so a test that sets it runs `@serial`.
Null in every real run.
*/
__gshared bool function(string path) failFlushOf;

/// What `seal` found (ST8, ST31).
enum Sealed : ubyte
{
    done,     /// every entry sealed and flushed
    refused,  /// an entry ST8 refuses, or one that differs from its record
    fileFlush, /// a file's flush failed: the entry is abandoned (ST31)
    dirFlush, /// a directory's flush failed: the owner stops (ST31)
}

/// One output's expected bytes, as its record has them.
struct Expected
{
    string path;
    ulong size;
    bool executable;
    ubyte[32] digest;
}

/**
ST8, ST31: seals the tree `out_` before its publication. Every entry must be
a regular file with one link, or a directory. Each regular file is opened
once, read, hashed, made read-only and flushed through that one
description, so no eviction of its inode falls between its hash and its
flush (ST8); one `expected` names must match it. Every directory beneath is
made `0555` and flushed after its entries; `out_` too. Every `expected`
path must be found. `why` says what failed.
*/
Sealed seal(D)(ref D out_, scope const Expected[] expected, out string why)
{
    bool[string] seen;
    Sealed walk(ref D dir, string prefix)
    {
        string[] names;
        {
            auto listing = dir.list();
            if (listing.hasError)
            {
                why = "cannot list " ~ (prefix.length ? prefix : "the outputs");
                return Sealed.refused;
            }
            while (true)
            {
                auto more = listing.value.next();
                if (more.hasError)
                {
                    why = "cannot list " ~ (prefix.length ? prefix : "the outputs");
                    return Sealed.refused;
                }
                if (!more.value)
                    break;
                names ~= listing.value.front.name.idup;
            }
        }
        foreach (name; names)
        {
            const path = prefix ~ name;
            auto st = dir.statAt(name, StatMask.identity);
            if (st.hasError)
            {
                why = "cannot stat output " ~ path;
                return Sealed.refused;
            }
            if (st.value.kind == EntryKind.directory)
            {
                auto sub = dir.walk(name);
                if (sub.hasError)
                {
                    why = "cannot open output directory " ~ path;
                    return Sealed.refused;
                }
                const r = walk(sub.value, path ~ "/");
                if (r != Sealed.done)
                    return r;
                const d = sealDir(sub.value, path, why);
                if (d != Sealed.done)
                    return d;
                continue;
            }
            if (st.value.kind != EntryKind.regular)
            {
                why = "output " ~ path ~ " is neither a regular file nor a directory";
                return Sealed.refused;
            }
            // One link, known: a count the backend cannot give proves
            // nothing (codex review 18, finding 9).
            if (!st.value.hasLinks || st.value.links != 1)
            {
                why = st.value.hasLinks ? "output " ~ path ~ " has more than one link"
                    : "output " ~ path ~ " has a link count the file system does not report";
                return Sealed.refused;
            }
            // Read-only: an output its action made read-only already is
            // sealed as any other (codex review 18, finding 10).
            auto f = dir.openFile!(OpenMode(Access.read, Disposition.existing, regularOnly: true))(name); // a FIFO put there since its stat never blocks the seal (codex review 27)
            if (f.hasError)
            {
                why = "cannot open output " ~ path;
                return Sealed.refused;
            }
            // What was opened is what was stat-ed: its metadata from the
            // descriptor, not the name (codex and agy review 28).
            if (const bad = notAsStated(f.value, st.value))
            {
                why = "output " ~ path ~ " " ~ bad;
                return Sealed.refused;
            }
            ubyte[] bytes;
            {
                ubyte[64 * 1024] buffer;
                while (true)
                {
                    auto n = f.value.read(buffer[]);
                    if (n.hasError)
                    {
                        why = "cannot read output " ~ path;
                        return Sealed.refused;
                    }
                    if (n.value == 0)
                        break;
                    bytes ~= buffer[0 .. n.value];
                }
            }
            foreach (ref e; expected)
                if (e.path == path)
                {
                    seen[path] = true;
                    if (bytes.length != e.size || st.value.executable != e.executable || blake3(bytes) != e.digest)
                    {
                        why = "output " ~ path ~ " is not the one recorded";
                        return Sealed.refused;
                    }
                }
            if (f.value.exempt!(Exempt.private_).setPermissions(st.value.executable ? octal!555 : octal!444).hasError)
            {
                why = "cannot make output " ~ path ~ " read-only";
                return Sealed.refused;
            }
            if (f.value.sync().hasError || (failFlushOf !is null && failFlushOf(path)))
            {
                why = "cannot flush output " ~ path;
                return Sealed.fileFlush;
            }
        }
        return Sealed.done;
    }
    const r = walk(out_, "");
    if (r != Sealed.done)
        return r;
    foreach (ref e; expected)
        if (e.path !in seen)
        {
            why = "output " ~ e.path ~ " is missing";
            return Sealed.refused;
        }
    return sealDir(out_, "out", why);
}

// ST8: null when the file `f` opened is the regular file with one link
// that `named` describes (its identity and execute bit), else what differs:
// a file swapped between the stat of its name and the open is never sealed
// under the name's metadata (codex and agy review 28).
private string notAsStated(F)(ref F f, const ref Stat named)
{
    auto now = f.stat(StatMask.identity);
    if (now.hasError)
        return "cannot be looked at once opened";
    if (now.value.kind != EntryKind.regular || !now.value.hasLinks || now.value.links != 1)
        return "is no longer a regular file with one link";
    if (!named.hasIdentity || !now.value.hasIdentity || now.value.device != named.device
        || now.value.inode != named.inode)
        return "is no longer the file stat-ed";
    if (now.value.executable != named.executable)
        return "changed its execute bit";
    return null;
}

// A directory beneath a generation: read-only, then flushed.
private Sealed sealDir(D)(ref D dir, string path, ref string why)
{
    if (dir.exempt!(Exempt.private_).setPermissions(octal!555).hasError)
    {
        // Its mode, not its durability, is what failed (codex review 18,
        // finding 10).
        why = "cannot make " ~ path ~ " read-only";
        return Sealed.refused;
    }
    if (dir.sync().hasError)
    {
        why = "cannot flush " ~ path;
        return Sealed.dirFlush;
    }
    return Sealed.done;
}

/**
ST8: makes every directory in the tree `name` beneath `parent` writable
again (`0755`), its files left read-only: before outputs go back to their
caller (ST9), and before a sealed tree is deleted. False when one cannot be.
*/
bool unseal(Exempt k = Exempt.private_, D)(ref D parent, scope const(char)[] name)
{
    import sparkles.base.io.errors : ErrorKind;

    // Nothing to unseal only when shown so: gone, or known not to be a
    // directory; a stat that fails otherwise is no evidence (codex review
    // 19, finding 10).
    auto st = parent.statAt(name);
    if (st.hasError)
        return st.error.kind == ErrorKind.notFound;
    if (st.value.kind != EntryKind.directory)
        return st.value.kind != EntryKind.unknown;
    auto dir = parent.walk(name);
    if (dir.hasError)
        return false;
    if (dir.value.exempt!k.setPermissions(octal!755).hasError)
        return false;
    string[] subdirs;
    {
        auto listing = dir.value.list();
        if (listing.hasError)
            return false;
        while (true)
        {
            auto more = listing.value.next();
            if (more.hasError)
                return false;
            if (!more.value)
                break;
            // A listing's kind may be `unknown`: each is stat-ed below.
            subdirs ~= listing.value.front.name.idup;
        }
    }
    foreach (s; subdirs)
        if (!unseal!k(dir.value, s))
            return false;
    return true;
}

/// ST8, ST20: removes the tree `name` beneath `parent`, sealed or not.
/// Each change admitted as `k` (ST31), durable by default.
/// A directory of it that cannot be made writable fails the removal before
/// anything goes (codex review 22): a later chmod that succeeds is no
/// evidence the first one's directory can be emptied as it stands.
auto removeSealed(Exempt k = Exempt.none, D)(ref D parent, scope const(char)[] name)
{
    import sparkles.base.io.errors : ErrorKind, ioErr, IoErrorStage, OpKind;

    if (!unseal!k(parent, name))
        return ioErr!void(ErrorKind.other, OpKind.rmdirAt, 0, IoErrorStage.submit,
            "a directory of the tree cannot be made writable");
    return parent.exempt!k.removeTree(name);
}

/**
ST8: makes everything beneath `path`, and `path` itself, writable by its
owner again: for a person or a test editing a store by hand, as `chmod -R
u+w` does. Nothing in the store calls it.
*/
void unsealPath(string path) @system
{
    import std.file : DirEntry, dirEntries, exists, getAttributes, isDir, isSymlink, setAttributes, SpanMode;

    if (!exists(path) || isSymlink(path))
        return;
    setAttributes(path, getAttributes(path) | octal!200);
    if (!isDir(path))
        return;
    // Parents first, so each listing below can be read and changed.
    foreach (DirEntry e; dirEntries(path, SpanMode.breadth, false))
        if (!e.isSymlink)
            setAttributes(e.name, e.attributes | octal!200);
}

/// ST8: removes the tree at `path`, sealed or not, as `rm -rf` after
/// `unsealPath`; nothing when it does not exist.
void removeStoreTree(string path) @system
{
    import std.file : exists, isDir, remove, rmdirRecurse;

    if (!exists(path))
        return;
    unsealPath(path);
    if (isDir(path))
        rmdirRecurse(path);
    else
        remove(path);
}

/**
ST8: makes the staged entry's `record` read-only (`0444`) and flushes it,
as every file of a generation is: the record is no more writable than its
outputs (codex review 18, finding 9).
*/
Sealed sealRecord(D)(ref D entry, out string why)
{
    auto f = entry.openFile!(OpenMode(Access.read, Disposition.existing, regularOnly: true))("record");
    if (f.hasError || f.value.exempt!(Exempt.private_).setPermissions(octal!444).hasError)
    {
        why = "cannot make the record read-only";
        return Sealed.refused;
    }
    if (f.value.sync().hasError)
    {
        why = "cannot flush the record";
        return Sealed.fileFlush;
    }
    return Sealed.done;
}

/**
BGA7, ST8: seals the staged entry's `diagnostics` as an output is sealed: a
regular file with one link, opened once, read and hashed, checked against
the `size` and `digest` its record names, made read-only (`0444`) and
flushed through that one description.
*/
Sealed sealDiagnostics(D)(ref D entry, ulong size, const ubyte[32] digest, out string why)
{
    auto st = entry.statAt("diagnostics", StatMask.identity);
    if (st.hasError || st.value.kind != EntryKind.regular)
    {
        why = "the diagnostics are missing or no regular file";
        return Sealed.refused;
    }
    if (!st.value.hasLinks || st.value.links != 1)
    {
        why = "the diagnostics have other than one link";
        return Sealed.refused;
    }
    // A regular file only, as it was stat-ed: one swapped for a FIFO
    // meanwhile never blocks the open (agy review 27, finding 10).
    auto f = entry.openFile!(OpenMode.regularRead)("diagnostics");
    if (f.hasError)
    {
        why = "cannot open the diagnostics";
        return Sealed.refused;
    }
    if (const bad = notAsStated(f.value, st.value))
    {
        why = "the diagnostics " ~ bad;
        return Sealed.refused;
    }
    // Hashed as read, and never read past the recorded size and one byte
    // over: a file grown since it was staged is refused without being
    // held (codex review 30, finding 6; agy review 30, finding 7).
    {
        Blake3 hasher;
        ulong total;
        ubyte[64 * 1024] buffer;
        while (total <= size)
        {
            const ask = size - total + 1 < buffer.length ? cast(size_t) (size - total + 1) : buffer.length;
            auto n = f.value.read(buffer[0 .. ask]);
            if (n.hasError)
            {
                why = "cannot read the diagnostics";
                return Sealed.refused;
            }
            if (n.value == 0)
                break;
            total += n.value;
            if (total <= size)
                hasher.put(buffer[0 .. n.value]);
        }
        if (total != size || hasher.finish() != digest)
        {
            why = "the diagnostics are not the ones recorded";
            return Sealed.refused;
        }
    }
    if (f.value.exempt!(Exempt.private_).setPermissions(octal!444).hasError)
    {
        why = "cannot make the diagnostics read-only";
        return Sealed.refused;
    }
    if (f.value.sync().hasError)
    {
        why = "cannot flush the diagnostics";
        return Sealed.fileFlush;
    }
    return Sealed.done;
}

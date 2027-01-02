/**
`MemVfs`, the in-memory backend (VFM1–VFM5).

A supported backend, not a test double: it models directories, regular files
with contents and an executable bit, symbolic links with opaque targets, a
settable modification time, a device id per mounted subtree, and the sharing
each entry was created with. It does not model permissions, hard links,
reparse tags or case-insensitive names.

Its nodes and file contents live in arenas the caller supplies (VFM4); it
counts every backend call by `OpKind` (VFM2); and an optional hook runs
before each call and may change the tree, which turns a race into a
repeatable scenario (VFM3). The `tree` methods build and inspect trees for
tests and are not part of the capability API: they take paths from the
backend's own root and check nothing.
*/
module sparkles.base.vfs.mem;

import core.lifetime : move;

import sparkles.base.io.errors : ErrorKind, IoError, IoErrorStage, IoResult, OpKind, ioErr, ioOk;
import sparkles.base.vfs.names : pathComponents;
import sparkles.base.vfs.types : Access, Disposition, EntryKind, FsInfo, FsType, LockKind, OpenMode, Sharing, Stat,
    StatMask, maxNameLength, maxSymlinkHops;

/// One node of a `MemVfs` tree. Callers allocate an array of these and hand it
/// to `MemVfs`; its fields are private to the backend.
struct MemNode
{
private:
    EntryKind kind;                 // `unknown` marks a free node
    ubyte nameLength;
    char[maxNameLength] name;
    uint parent = none;
    uint firstChild = none;
    uint nextSibling = none;        // also links the free list
    uint mountDevice;               // non-zero on a mount point
    uint keptDevice;                // once detached: the device it was on (A5)
    FsType fsType;                  // on a mount point, its file system (VFB11)
    bool noInode64;                 // on a tmpfs mount point: mounted without `inode64`
    string mountTypeName; // the mount's own type, as a mount table lists it (`ext3`, say)
    ulong serial;                   // unique for the backend's life; names it in the crash log
    ulong order;                    // when it joined its directory; see `link`
    bool executable;
    bool detached;                  // removed from the tree, still open
    bool touched;                   // reached by a backend call since `clearTouched`
    uint openCount;
    long mtimeNs;
    long ctimeNs;                   // the clock at its last change
    Sharing sharing;
    size_t dataOffset, dataLength, dataCapacity; // contents, or a link's target
}

private enum uint none = uint.max;

/**
What a crash image does with an unflushed write it keeps (VFM8): a crash can
leave file data whole, cut short, or extended with zeros where the new bytes
never landed.
*/
enum WriteFate : ubyte
{
    whole, /// the write's bytes, all of them
    cut,   /// the first half of the write's bytes; the file grows only as far as they reach
    zeros, /// the new length, but none of the write's bytes (zeros where it grew)
}

/// Why `buildCrashImage` last returned false (VFM8), or `none` after it built.
enum CrashImageRefusal : ubyte
{
    none,         /// it built the image
    inconsistent, /// the kept changes reach no state a file system could: no image
    arena,        /// the target's nodes or bytes ran out: give it larger arenas
}


/**
A failure a test scripts into `MemVfs` (VFM9). Calls of `op` that name an
entry called `name` (any entry when `name` is null; a handle's call names the
entry the handle opened) are counted: the first `skip` pass, the next
`times` fail (every later one when `times` is 0) with `kind` and `code`, and
the rest pass. A failing write writes only its first `shortTo` bytes and
reports that count instead, when `shortTo` is set. A failing `sync` of a file
with `loseWrites` also loses, for good, the unflushed writes it carried: no
later flush makes them durable, and no crash image has them (VFM8).
*/
struct Fault
{
    OpKind op;                         ///
    const(char)[] name;                ///
    uint skip;                         ///
    uint times = 1;                    ///
    ErrorKind kind = ErrorKind.other;  ///
    int code = 5;                      /// EIO
    size_t shortTo = size_t.max;       ///
    bool loseWrites;                   ///
}

// A fault in `MemVfs`'s table, with its own copy of the name.
private struct ArmedFault
{
    Fault fault;
    char[maxNameLength] name;
    ubyte nameLength;
    bool anyName;
    uint seen, failed;
}
// One recorded change of the crash log (VFM8).
private struct CrashOp
{
    enum Kind : ubyte { create, link, unlink, content }
    Kind kind;
    bool flushed;
    bool executable;
    EntryKind entryKind;     // `create`
    ubyte nameLength;        // `link`, `unlink`
    ulong group;             // the change it is part of: a rename is one
    ulong dir;               // `link`, `unlink`: the directory's serial
    ulong node;              // `create`, `link`, `unlink`, `content`: the node's serial
    size_t dataOffset, dataLength; // `content`: the bytes written, in the log's data
    ulong writeOffset;             // `content`: where in the file they were written
    size_t newLength;              // `content`: the length it sets, or, if not `exact`, extends to (0: none)
    bool exact;                    // `content`: sets the length (a truncation, a whole file)
    bool lost;                     // `content`: lost by a failed flush (VFM9)
    bool forced;                   // kept by the image being built: a durable change needs it
    bool made;                     // `create`: made in the image being built
    bool pending;                  // `content`: waits in the image being built for its node
    WriteFate pendingFate;         // `content`: how it lands once its node is made
    bool kept;                     // kept by the image being built (its change's choice)
    bool chosen;                   // its change chosen by `keep`, once per image
    WriteFate chosenFate;          // its change's writes' fate, drawn once per image
    char[maxNameLength] name;
}
// How one replay of the crash log ended.
private enum Replay : ubyte { built, refused, again, exhausted }


/// The in-memory backend.
struct MemVfs
{
    /// A handle: a slot in the open-handle table and its generation.
    struct Handle
    {
        private uint slot = none;
        private uint generation;
    }

    /// A directory listing in progress.
    struct Listing
    {
        private Handle dir;
        private uint cursor = none;
        private ulong order;        // the insertion order of `cursor`
        private bool started;
    }

    /// The hook of VFM3: runs before backend call number `callIndex`.
    alias Hook = void delegate(size_t callIndex, ref MemVfs vfs) @safe nothrow @nogc;

    /**
    The time a change is stamped with, in nanoseconds, as POSIX stamps them.
    Creating an entry, a write of at least one byte, a truncation and
    `writeFile` set its modification and status-change times; a rename
    (`renameAt`, `rename`), an unlink and `setMtime` set its status-change
    time; and adding or removing an entry sets both times of its directory.
    The clock moves only when the caller moves it, so two changes at one
    value fall in one tick, as on a file system whose timestamps are coarse.
    */
    long clockNs;

    /// Reports every change time as settable, as Windows's are
    /// (`Stat.ctimeSettable`), for a test of a caller that must not trust it.
    bool ctimeSettable;

    /// Reports no change time at all (`Stat.hasCtime` false), as a backend
    /// without one does, for a test of a caller that must not rest on it.
    bool omitsCtime;

    /// Reports no identity at all (`Stat.hasIdentity` false), as a backend
    /// without one does, for a test of a caller that must not rest on it.
    bool omitsIdentity;

    /// Runs before every backend call when set.
    Hook hook;

    private MemNode[] nodes;
    private ubyte[] bytes;
    private size_t bytesUsed;
    private uint freeList = none;
    private uint nodesUsed;
    private uint nextDevice = 2;
    private ulong nextOrder;
    private ulong[OpKind.max + 1] counts;
    private size_t calls;
    private bool inHook;

    private enum handleCapacity = 256;
    // A handle: one descriptor of one process, naming an open file.
    private static struct Slot
    {
        uint node = none;
        uint generation;
        bool directory;
        Access access;
        ulong offset;
        uint file;              // its open file, in `files`
        uint process;           // the process whose descriptor it is (VFM7)
        uint forkedFrom = none; // the parent's slot `fork` copied it from
    }
    // An open file (an open file description): what a fork shares.
    private static struct OpenFile
    {
        uint node = none;
        uint refs;      // the descriptors naming it
        Held lock;      // the advisory lock it holds (VFB10)
    }
    private enum Held : ubyte { none, shared_, exclusive }
    private Slot[handleCapacity] slots;
    private OpenFile[handleCapacity] files;
    private uint processes; // the last process id `newProcess` or `fork` gave

    /**
    The process every handle opened from now on belongs to (VFM7). Process
    0, the default, is the test itself; `newProcess` and `fork` make others.
    */
    uint process;

    // The crash log (VFM8): every change since `startCrashLog`, in order.
    private CrashOp* crashOps;
    private size_t crashOpCount, crashOpCapacity;
    private ubyte* crashData;
    private size_t crashDataUsed, crashDataCapacity;
    private bool crashLogging;
    private bool exhausted;     // the crash image being built ran out of target arena

    /// Why the last `buildCrashImage` returned false, or `none` (VFM8).
    CrashImageRefusal crashImageRefusal;
    private ulong crashGroup;   // the change the next record belongs to
    private ulong nextSerial = 1; // the root is node serial 1

    // Injected faults (VFM9).
    private ArmedFault[8] faults;
    private size_t faultCount;
    private Fault lastFault;      // the fault the last `injected` call matched
    private bool refusing;        // `refuseChanges` is on (VFM9)

    ~this() @trusted nothrow @nogc
    {
        import core.memory : pureFree;

        pureFree(crashOps);
        pureFree(crashData);
    }

    @disable this(this);

    /**
    A backend over caller-supplied arenas: `nodes` holds every entry (one is
    the root directory) and `bytes` every file's contents and link's target.
    */
    this(MemNode[] nodes, ubyte[] bytes) @safe pure nothrow @nogc
    in (nodes.length > 0, "MemVfs needs at least the root node")
    {
        this.nodes = nodes;
        this.bytes = bytes;
        foreach (ref n; nodes)
            n = MemNode.init;
        nodes[0].kind = EntryKind.directory;
        nodes[0].mountDevice = 1;
        nodes[0].fsType = FsType.tmpfs;
        nodes[0].serial = 1;
        nodesUsed = 1;
    }

    /// Backend calls made so far, by kind (VFM2).
    ulong count(OpKind op) const @safe pure nothrow @nogc => counts[op];

    /// Backend calls made so far, in total.
    ulong totalCalls() const @safe pure nothrow @nogc => calls;

    /// Resets the call counters.
    void resetCounts() @safe pure nothrow @nogc
    {
        counts[] = 0;
        calls = 0;
    }

    // ---------------------------------------------------------------- primitives

    /// The ambient open: resolves `path` from the backend's root, following
    /// symbolic links (VFH7).
    IoResult!Handle openRootDir(scope const(char)[] path) @safe nothrow @nogc
    {
        enter(OpKind.resolve);
        const n = resolveAmbient(path);
        if (n.hasError)
            return ioErr!Handle(n);
        if (nodes[n.value].kind != EntryKind.directory)
            return ioErr!Handle(ErrorKind.notADirectory, OpKind.resolve);
        return newHandle(n.value, true, Access.read, OpKind.resolve);
    }

    /// Opens the directory `name` in `dir` without following it.
    IoResult!Handle openDirAt(Handle dir, scope const(char)[] name) @safe nothrow @nogc
    {
        enter(OpKind.openAt);
        if (injected(OpKind.openAt, name))
            return ioErr!Handle(lastFault.kind, OpKind.openAt, lastFault.code, IoErrorStage.completion, "injected (VFM9)");
        const c = child(dir, name, OpKind.openAt);
        if (c.hasError)
            return ioErr!Handle(c);
        final switch (nodes[c.value].kind)
        {
            case EntryKind.directory:
                return newHandle(c.value, true, Access.read, OpKind.openAt);
            case EntryKind.symlink:
                return ioErr!Handle(ErrorKind.symlinkRefused, OpKind.openAt);
            case EntryKind.regular, EntryKind.other, EntryKind.unknown:
                return ioErr!Handle(ErrorKind.notADirectory, OpKind.openAt);
        }
    }

    /// A new handle to the directory `dir` names, as opening `.` gives.
    IoResult!Handle reopen(Handle dir) @safe nothrow @nogc
    {
        enter(OpKind.openAt);
        if (injected(OpKind.openAt, nameOf(dir)))
            return ioErr!Handle(lastFault.kind, OpKind.openAt, lastFault.code, IoErrorStage.completion, "injected (VFM9)");
        const d = dirNode(dir, OpKind.openAt);
        return d.hasError ? ioErr!Handle(d) : newHandle(d.value, true, Access.read, OpKind.openAt);
    }

    /// Opens or creates the file `name` in `dir` without following it.
    IoResult!Handle openFileAt(Handle dir, scope const(char)[] name, OpenMode mode,
        Sharing sharing) @safe nothrow @nogc
    {
        enter(OpKind.openAt);
        if (refusing && (mode.access != Access.read || mode.creates))
            return refused!Handle(OpKind.openAt); // as Linux: no writing or creating open
        if (injected(OpKind.openAt, name))
            return ioErr!Handle(lastFault.kind, OpKind.openAt, lastFault.code, IoErrorStage.completion, "injected (VFM9)");
        const d = liveDirNode(dir, OpKind.openAt);
        if (d.hasError)
            return ioErr!Handle(d);
        uint n = find(d.value, name);
        if (n == none)
        {
            if (!mode.creates)
                return ioErr!Handle(ErrorKind.notFound, OpKind.openAt);
            const made = attach(d.value, name, EntryKind.regular, sharing, OpKind.openAt, mode.executable);
            if (made.hasError)
                return ioErr!Handle(made);
            n = made.value;
        }
        else
        {
            touch(n);
            if (nodes[n].kind == EntryKind.symlink)
                return ioErr!Handle(ErrorKind.symlinkRefused, OpKind.openAt);
            if (nodes[n].kind == EntryKind.directory)
                return ioErr!Handle(ErrorKind.isADirectory, OpKind.openAt);
            if (mode.disposition == Disposition.createNew)
                return ioErr!Handle(ErrorKind.exists, OpKind.openAt);
            if (mode.disposition == Disposition.createOrTruncate)
            {
                nodes[n].dataLength = 0;
                modified(n);
                recordContent(n, 0, 0);
            }
        }
        return newHandle(n, false, mode.access, OpKind.openAt);
    }

    /// Creates the directory `name` in `dir`.
    IoResult!void mkdirAt(Handle dir, scope const(char)[] name, Sharing sharing)
        @safe nothrow @nogc
    {
        enter(OpKind.mkdirAt);
        if (refusing)
            return refused!void(OpKind.mkdirAt);
        if (injected(OpKind.mkdirAt, name))
            return ioErr!void(lastFault.kind, OpKind.mkdirAt, lastFault.code, IoErrorStage.completion, "injected (VFM9)");
        const d = liveDirNode(dir, OpKind.mkdirAt);
        if (d.hasError)
            return ioErr!void(d);
        if (find(d.value, name) != none)
            return ioErr!void(ErrorKind.exists, OpKind.mkdirAt);
        const made = attach(d.value, name, EntryKind.directory, sharing, OpKind.mkdirAt);
        return made.hasError ? ioErr!void(made) : ioOk();
    }

    /// Stats the entry `name` in `dir` itself, never a link's target.
    IoResult!Stat statAt(Handle dir, scope const(char)[] name, StatMask mask)
        @safe nothrow @nogc
    {
        enter(OpKind.statAt);
        if (injected(OpKind.statAt, name))
            return ioErr!Stat(lastFault.kind, OpKind.statAt, lastFault.code, IoErrorStage.completion, "injected (VFM9)");
        const c = child(dir, name, OpKind.statAt);
        return c.hasError ? ioErr!Stat(c) : ioOk(statOf(c.value, mask));
    }

    /// Stats an open handle.
    IoResult!Stat fstat(Handle h, StatMask mask) @safe nothrow @nogc
    {
        enter(OpKind.statAt);
        if (injected(OpKind.statAt, nameOf(h)))
            return ioErr!Stat(lastFault.kind, OpKind.statAt, lastFault.code, IoErrorStage.completion, "injected (VFM9)");
        const n = nodeOf(h, OpKind.statAt);
        return n.hasError ? ioErr!Stat(n) : ioOk(statOf(n.value, mask));
    }

    /// Reads the target of the link `name` in `dir` into `buffer`.
    IoResult!size_t readlinkAt(Handle dir, scope const(char)[] name, scope char[] buffer)
        @safe nothrow @nogc
    {
        enter(OpKind.readlinkAt);
        if (injected(OpKind.readlinkAt, name))
            return ioErr!size_t(lastFault.kind, OpKind.readlinkAt, lastFault.code, IoErrorStage.completion, "injected (VFM9)");
        const c = child(dir, name, OpKind.readlinkAt);
        if (c.hasError)
            return ioErr!size_t(c);
        const n = &nodes[c.value];
        if (n.kind != EntryKind.symlink)
            return ioErr!size_t(ErrorKind.other, OpKind.readlinkAt, 22, // EINVAL
                IoErrorStage.completion, "not a symbolic link");
        if (buffer.length < n.dataLength)
            return ioErr!size_t(ErrorKind.bufferTooSmall, OpKind.readlinkAt);
        foreach (i; 0 .. n.dataLength)
            buffer[i] = cast(char) bytes[n.dataOffset + i];
        return ioOk(n.dataLength);
    }

    /// The absolute path of the directory `dir` holds (VFB9): `/` and its
    /// path from the tree's root. Counted as a stat.
    IoResult!size_t pathOf(Handle dir, scope char[] buffer) @safe nothrow @nogc
    {
        enter(OpKind.statAt);
        const d = dirNode(dir, OpKind.statAt);
        if (d.hasError)
            return ioErr!size_t(d);
        // The length first, then the components from the last, backwards.
        size_t length;
        for (uint n = d.value; nodes[n].parent != none; n = nodes[n].parent)
            length += 1 + nodes[n].nameLength;
        if (length == 0)
            length = 1; // the root itself: `/`
        if (buffer.length < length)
            return ioErr!size_t(ErrorKind.nameTooLong, OpKind.statAt);
        buffer[0] = '/';
        size_t end = length;
        for (uint n = d.value; nodes[n].parent != none; n = nodes[n].parent)
        {
            const name = nodes[n].name[0 .. nodes[n].nameLength];
            buffer[end - name.length .. end] = name[];
            end -= name.length + 1;
            buffer[end] = '/';
        }
        return ioOk(length);
    }

    /// Creates the link `name` in `dir`, storing `target` verbatim.
    IoResult!void symlinkAt(Handle dir, scope const(char)[] name, scope const(char)[] target)
        @safe nothrow @nogc
    {
        enter(OpKind.symlinkAt);
        if (refusing)
            return refused!void(OpKind.symlinkAt);
        if (injected(OpKind.symlinkAt, name))
            return ioErr!void(lastFault.kind, OpKind.symlinkAt, lastFault.code, IoErrorStage.completion, "injected (VFM9)");
        const d = liveDirNode(dir, OpKind.symlinkAt);
        if (d.hasError)
            return ioErr!void(d);
        if (find(d.value, name) != none)
            return ioErr!void(ErrorKind.exists, OpKind.symlinkAt);
        const region = allocate(target.length, OpKind.symlinkAt);
        if (region.hasError)
            return ioErr!void(region);
        const made = attach(d.value, name, EntryKind.symlink, Sharing.init, OpKind.symlinkAt);
        if (made.hasError)
            return ioErr!void(made);
        auto n = &nodes[made.value];
        n.dataOffset = region.value;
        n.dataCapacity = n.dataLength = target.length;
        foreach (i, ch; target)
            bytes[region.value + i] = cast(ubyte) ch;
        recordContentOf(made.value, 0, target.length); // one change with its creation
        return ioOk();
    }

    /// Removes the non-directory `name` in `dir`.
    IoResult!void unlinkAt(Handle dir, scope const(char)[] name) @safe nothrow @nogc
    {
        enter(OpKind.unlinkAt);
        if (refusing)
            return refused!void(OpKind.unlinkAt);
        if (injected(OpKind.unlinkAt, name))
            return ioErr!void(lastFault.kind, OpKind.unlinkAt, lastFault.code, IoErrorStage.completion, "injected (VFM9)");
        const c = child(dir, name, OpKind.unlinkAt);
        if (c.hasError)
            return ioErr!void(c);
        if (nodes[c.value].kind == EntryKind.directory)
            return ioErr!void(ErrorKind.isADirectory, OpKind.unlinkAt);
        detach(c.value);
        return ioOk();
    }

    /// Removes the empty directory `name` in `dir`.
    IoResult!void rmdirAt(Handle dir, scope const(char)[] name) @safe nothrow @nogc
    {
        enter(OpKind.rmdirAt);
        if (refusing)
            return refused!void(OpKind.rmdirAt);
        if (injected(OpKind.rmdirAt, name))
            return ioErr!void(lastFault.kind, OpKind.rmdirAt, lastFault.code, IoErrorStage.completion, "injected (VFM9)");
        const c = child(dir, name, OpKind.rmdirAt);
        if (c.hasError)
            return ioErr!void(c);
        if (nodes[c.value].kind != EntryKind.directory)
            return ioErr!void(ErrorKind.notADirectory, OpKind.rmdirAt);
        if (nodes[c.value].firstChild != none)
            return ioErr!void(ErrorKind.notEmpty, OpKind.rmdirAt);
        detach(c.value);
        return ioOk();
    }

    /// Renames `name` in `dir` to `dstName` in `dstDir`, replacing a
    /// non-directory or an empty directory there.
    IoResult!void renameAt(Handle dir, scope const(char)[] name, Handle dstDir,
        scope const(char)[] dstName) @safe nothrow @nogc
    {
        enter(OpKind.renameAt);
        if (refusing)
            return refused!void(OpKind.renameAt);
        if (injected(OpKind.renameAt, name))
            return ioErr!void(lastFault.kind, OpKind.renameAt, lastFault.code, IoErrorStage.completion, "injected (VFM9)");
        const c = child(dir, name, OpKind.renameAt);
        if (c.hasError)
            return ioErr!void(c);
        const d = liveDirNode(dstDir, OpKind.renameAt);
        if (d.hasError)
            return ioErr!void(d);
        const src = c.value;
        for (uint p = d.value; p != none; p = nodes[p].parent)
            if (p == src)
                return ioErr!void(ErrorKind.other, OpKind.renameAt, 22, // EINVAL
                    IoErrorStage.completion, "rename into its own subtree");
        if (deviceOf(d.value) != deviceOf(nodes[src].parent))
            return ioErr!void(ErrorKind.other, OpKind.renameAt, 18, // EXDEV
                IoErrorStage.completion, "rename across devices");
        const existing = find(d.value, dstName);
        if (existing == src)
            return ioOk();
        if (existing != none)
        {
            touch(existing);
            const srcDir = nodes[src].kind == EntryKind.directory;
            const dstDirKind = nodes[existing].kind == EntryKind.directory;
            if (dstDirKind && !srcDir)
                return ioErr!void(ErrorKind.isADirectory, OpKind.renameAt);
            if (!dstDirKind && srcDir)
                return ioErr!void(ErrorKind.notADirectory, OpKind.renameAt);
            if (dstDirKind && nodes[existing].firstChild != none)
                return ioErr!void(ErrorKind.notEmpty, OpKind.renameAt);
            detach(existing);
        }
        unlink(src);
        setName(src, dstName);
        nodes[src].ctimeNs = clockNs;
        link(d.value, src);
        return ioOk();
    }

    /// Renames `name` in `dir` to `dstName` in `dstDir`, failing with
    /// `exists` if `dstName` is taken (VFB8).
    IoResult!void renameNoReplaceAt(Handle dir, scope const(char)[] name, Handle dstDir,
        scope const(char)[] dstName) @safe nothrow @nogc
    {
        enter(OpKind.renameAt);
        if (refusing)
            return refused!void(OpKind.renameAt);
        if (injected(OpKind.renameAt, name))
            return ioErr!void(lastFault.kind, OpKind.renameAt, lastFault.code, IoErrorStage.completion, "injected (VFM9)");
        const c = child(dir, name, OpKind.renameAt);
        if (c.hasError)
            return ioErr!void(c);
        const d = liveDirNode(dstDir, OpKind.renameAt);
        if (d.hasError)
            return ioErr!void(d);
        const existing = find(d.value, dstName);
        if (existing != none)
        {
            touch(existing);
            return ioErr!void(ErrorKind.exists, OpKind.renameAt);
        }
        const src = c.value;
        for (uint p = d.value; p != none; p = nodes[p].parent)
            if (p == src)
                return ioErr!void(ErrorKind.other, OpKind.renameAt, 22, // EINVAL
                    IoErrorStage.completion, "rename into its own subtree");
        if (deviceOf(d.value) != deviceOf(nodes[src].parent))
            return ioErr!void(ErrorKind.other, OpKind.renameAt, 18, // EXDEV
                IoErrorStage.completion, "rename across devices");
        unlink(src);
        setName(src, dstName);
        nodes[src].ctimeNs = clockNs;
        link(d.value, src);
        return ioOk();
    }

    /// Sets an open file's permission bits, recorded as its sharing (VFB8).
    IoResult!void setPermissions(Handle h, uint bits) @safe nothrow @nogc
    {
        enter(OpKind.setPermissions);
        if (refusing)
            return refused!void(OpKind.setPermissions);
        if (injected(OpKind.setPermissions, nameOf(h)))
            return ioErr!void(lastFault.kind, OpKind.setPermissions, lastFault.code, IoErrorStage.completion, "injected (VFM9)");
        const n = nodeOf(h, OpKind.setPermissions);
        if (n.hasError)
            return ioErr!void(n);
        nodes[n.value].sharing = Sharing(Sharing.Kind.posixMode, bits);
        nodes[n.value].ctimeNs = clockNs;
        return ioOk();
    }

    /**
    Takes a `kind` lock on the open file `h` names (VFB10). Each open makes
    an open file, which a fork shares (VFM7): another open file's lock on the
    same file conflicts, whoever opened it. `MemVfs` never blocks, so with `wait` a lock it cannot take
    fails with `wouldBlock` too; a test releases the holder from a hook.
    */
    IoResult!void lockFile(Handle h, LockKind kind, bool wait) @safe nothrow @nogc
    {
        enter(OpKind.lockFile);
        if (injected(OpKind.lockFile, nameOf(h)))
            return ioErr!void(lastFault.kind, OpKind.lockFile, lastFault.code, IoErrorStage.completion, "injected (VFM9)");
        const s = slotOf(h, OpKind.lockFile);
        if (s.hasError)
            return ioErr!void(s);
        const mine = slots[s.value].file;
        const n = files[mine].node;
        foreach (i, ref other; files)
            if (i != mine && other.node == n && other.lock != Held.none
                && (kind == LockKind.exclusive || other.lock == Held.exclusive))
                return ioErr!void(ErrorKind.wouldBlock, OpKind.lockFile);
        files[mine].lock = kind == LockKind.exclusive ? Held.exclusive : Held.shared_;
        return ioOk();
    }

    /// Drops the lock `h` holds, if any (VFB10).
    IoResult!void unlockFile(Handle h) @safe nothrow @nogc
    {
        enter(OpKind.lockFile);
        if (injected(OpKind.lockFile, nameOf(h)))
            return ioErr!void(lastFault.kind, OpKind.lockFile, lastFault.code, IoErrorStage.completion, "injected (VFM9)");
        const s = slotOf(h, OpKind.lockFile);
        if (s.hasError)
            return ioErr!void(s);
        files[slots[s.value].file].lock = Held.none;
        return ioOk();
    }

    /**
    The file system `h` is on (VFB11): the type its mount was given (`tmpfs`
    for the backend's own root), and whether `h` names a mount point, a
    mounted file included. Counted as a stat.
    */
    IoResult!FsInfo fsInfo(Handle h) @safe nothrow @nogc
    {
        enter(OpKind.statAt);
        if (injected(OpKind.statAt, nameOf(h)))
            return ioErr!FsInfo(lastFault.kind, OpKind.statAt, lastFault.code, IoErrorStage.completion, "injected (VFM9)");
        const n = nodeOf(h, OpKind.statAt);
        if (n.hasError)
            return ioErr!FsInfo(n);
        FsInfo info;
        info.mountRoot = nodes[n.value].mountDevice != 0;
        info.mountRootKnown = true;
        for (uint p = n.value; p != none; p = nodes[p].parent)
            if (nodes[p].mountDevice)
            {
                info.type = nodes[p].fsType;
                // A modern tmpfs's default; `mount(…, inode64: false)` models one without.
                info.inode64Known = info.type == FsType.tmpfs;
                info.inode64 = info.inode64Known && !nodes[p].noInode64;
                const name = nodes[p].mountTypeName;
                if (name.length <= info.mountType.length)
                {
                    info.mountType[0 .. name.length] = name;
                    info.mountTypeLength = cast(ubyte) name.length;
                }
                break;
            }
        return ioOk(info);
    }

    /// Starts a listing of `dir`, independent of every other listing.
    IoResult!Listing openListing(Handle dir) @safe nothrow @nogc
    {
        enter(OpKind.readDir);
        if (injected(OpKind.readDir, nameOf(dir)))
            return ioErr!Listing(lastFault.kind, OpKind.readDir, lastFault.code, IoErrorStage.completion, "injected (VFM9)");
        const d = dirNode(dir, OpKind.readDir);
        if (d.hasError)
            return ioErr!Listing(d);
        const h = newHandle(d.value, true, Access.read, OpKind.readDir);
        if (h.hasError)
            return ioErr!Listing(h);
        return ioOk(Listing(h.value));
    }

    /// Advances a listing: writes the next entry's name into `buffer`.
    IoResult!bool nextEntry(ref Listing listing, scope char[] buffer, out size_t nameLength,
        out EntryKind kind) @safe nothrow @nogc
    {
        enter(OpKind.readDir);
        if (injected(OpKind.readDir, nameOf(listing.dir)))
            return ioErr!bool(lastFault.kind, OpKind.readDir, lastFault.code, IoErrorStage.completion, "injected (VFM9)");
        const d = nodeOf(listing.dir, OpKind.readDir);
        if (d.hasError)
            return ioErr!bool(d);
        // A directory's children run newest first, each with an insertion
        // order unique in the backend, so the entries a listing has yet to
        // report are exactly the children older than the last it reported.
        // Resuming by that order, rather than by the reported node's link,
        // reports every entry present throughout the listing even when the
        // node just reported was removed, or freed and reused (VFO7).
        uint next;
        if (!listing.started)
            next = nodes[d.value].firstChild;
        else if (listing.cursor == none)
            next = none;
        else if (!nodes[listing.cursor].detached && nodes[listing.cursor].parent == d.value
                && nodes[listing.cursor].order == listing.order)
            next = nodes[listing.cursor].nextSibling;
        else
        {
            next = nodes[d.value].firstChild;
            while (next != none && nodes[next].order >= listing.order)
                next = nodes[next].nextSibling;
        }
        listing.started = true;
        listing.cursor = next;
        if (next == none)
            return ioOk(false);
        listing.order = nodes[next].order;
        const n = &nodes[next];
        if (buffer.length < n.nameLength)
            return ioErr!bool(ErrorKind.bufferTooSmall, OpKind.readDir);
        buffer[0 .. n.nameLength] = n.name[0 .. n.nameLength];
        nameLength = n.nameLength;
        kind = n.kind;
        return ioOk(true);
    }

    /// Ends a listing.
    void closeListing(ref Listing listing) @safe nothrow @nogc
    {
        release(listing.dir);
        listing = Listing.init;
    }

    /**
    A file's contents, copied out of the arena into the process heap (VFM6),
    so a later write to the file leaves them unchanged. Move-only; freed
    when destroyed.
    */
    struct Mapping
    {
        private ubyte[] data;

        @disable this(this);

        ~this() @trusted nothrow @nogc
        {
            import core.memory : pureFree;

            pureFree(data.ptr);
            data = null;
        }

        /// The mapped bytes, valid while this mapping lives.
        const(ubyte)[] bytes() const return scope @safe pure nothrow @nogc => data;
    }

    /// Maps an open file (VFO11) by copying its contents; counted as a read.
    IoResult!Mapping map(Handle h) @safe nothrow @nogc
    {
        enter(OpKind.read);
        if (injected(OpKind.read, nameOf(h)))
            return ioErr!Mapping(lastFault.kind, OpKind.read, lastFault.code, IoErrorStage.completion, "injected (VFM9)");
        auto s = slotOf(h, OpKind.read);
        if (s.hasError)
            return ioErr!Mapping(s);
        const slot = &slots[s.value];
        if (slot.directory)
            return ioErr!Mapping(ErrorKind.isADirectory, OpKind.read);
        if (slot.access == Access.write || slot.access == Access.append)
            return ioErr!Mapping(ErrorKind.permission, OpKind.read, 9); // EBADF
        const n = &nodes[slot.node];
        Mapping m;
        if (n.dataLength == 0)
            return ioOk(move(m));
        const length = cast(size_t) n.dataLength;
        m.data = () @trusted {
            import core.memory : pureMalloc;

            auto p = cast(ubyte*) pureMalloc(length);
            return p is null ? null : p[0 .. length];
        }();
        if (m.data is null)
            return ioErr!Mapping(ErrorKind.other, OpKind.read, 12, // ENOMEM
                IoErrorStage.completion, "out of memory");
        m.data[] = bytes[n.dataOffset .. n.dataOffset + length];
        return ioOk(move(m));
    }

    /// Reads from an open file at its offset.
    IoResult!size_t read(Handle h, scope ubyte[] buffer) @safe nothrow @nogc
    {
        enter(OpKind.read);
        if (injected(OpKind.read, nameOf(h)))
            return ioErr!size_t(lastFault.kind, OpKind.read, lastFault.code, IoErrorStage.completion, "injected (VFM9)");
        auto s = slotOf(h, OpKind.read);
        if (s.hasError)
            return ioErr!size_t(s);
        auto slot = &slots[s.value];
        if (slot.directory)
            return ioErr!size_t(ErrorKind.isADirectory, OpKind.read);
        if (slot.access == Access.write || slot.access == Access.append)
            return ioErr!size_t(ErrorKind.permission, OpKind.read, 9); // EBADF
        const n = &nodes[slot.node];
        if (slot.offset >= n.dataLength)
            return ioOk(size_t(0));
        const count = cast(size_t)(buffer.length < n.dataLength - slot.offset
            ? buffer.length : n.dataLength - slot.offset);
        const from = n.dataOffset + cast(size_t) slot.offset;
        buffer[0 .. count] = bytes[from .. from + count];
        slot.offset += count;
        return ioOk(count);
    }

    /// Writes to an open file at its offset, or at its end in append mode.
    /// A write of nothing changes nothing, its times included, as on POSIX.
    IoResult!size_t write(Handle h, scope const(ubyte)[] data) @safe nothrow @nogc
    {
        enter(OpKind.write);
        auto s = slotOf(h, OpKind.write);
        if (s.hasError)
            return ioErr!size_t(s);
        auto slot = &slots[s.value];
        if (slot.directory)
            return ioErr!size_t(ErrorKind.isADirectory, OpKind.write);
        if (slot.access == Access.read)
            return ioErr!size_t(ErrorKind.permission, OpKind.write, 9); // EBADF
        if (refusing)
            return refused!size_t(OpKind.write);
        if (data.length == 0)
            return ioOk(size_t(0));
        if (injected(OpKind.write, nameOf(h)))
        {
            if (lastFault.shortTo == size_t.max)
                return ioErr!size_t(lastFault.kind, OpKind.write, lastFault.code,
                    IoErrorStage.completion, "injected (VFM9)");
            if (lastFault.shortTo < data.length)
                data = data[0 .. lastFault.shortTo];
        }
        auto n = &nodes[slot.node];
        if (slot.access == Access.append)
            slot.offset = n.dataLength;
        const end = cast(size_t) slot.offset + data.length;
        if (end > n.dataCapacity)
        {
            const grown = allocate(end * 2, OpKind.write);
            if (grown.hasError)
                return ioErr!size_t(grown);
            bytes[grown.value .. grown.value + n.dataLength]
                = bytes[n.dataOffset .. n.dataOffset + n.dataLength];
            n.dataOffset = grown.value;
            n.dataCapacity = end * 2;
        }
        if (slot.offset > n.dataLength)
            bytes[n.dataOffset + n.dataLength .. n.dataOffset + cast(size_t) slot.offset] = 0;
        bytes[n.dataOffset + cast(size_t) slot.offset .. n.dataOffset + end] = data[];
        const grew = end > n.dataLength;
        if (grew)
            n.dataLength = end;
        modified(slot.node);
        recordContent(slot.node, cast(size_t) slot.offset, data.length, exact: false, grew);
        slot.offset = end;
        return ioOk(data.length);
    }

    /// Flushes an open file; a no-op in memory.
    IoResult!void sync(Handle h) @safe nothrow @nogc
    {
        enter(OpKind.fsync);
        const s = slotOf(h, OpKind.fsync);
        if (s.hasError)
            return ioErr!void(s);
        if (refusing)
            return refused!void(OpKind.fsync);
        if (injected(OpKind.fsync, nameOf(h)))
        {
            if (lastFault.loseWrites)
                lose(slots[s.value].node);
            return ioErr!void(lastFault.kind, OpKind.fsync, lastFault.code,
                IoErrorStage.completion, "injected (VFM9)");
        }
        flushed(slots[s.value].node);
        return ioOk();
    }

    /// Closes a handle.
    IoResult!void close(Handle h) @safe nothrow @nogc
    {
        enter(OpKind.close);
        const s = slotOf(h, OpKind.close);
        if (s.hasError)
            return ioErr!void(s);
        release(h);
        return ioOk();
    }

    // ---------------------------------------------------------------- tree (tests)

    /// Creates the directory `path` and any missing parents. Returns `false` if
    /// a component exists and is not a directory, or an arena is full.
    bool mkdirs(scope const(char)[] path, Sharing sharing = Sharing.init)
        @safe nothrow @nogc
    {
        if (refusing)
            return false; // VFM9: a refused change, as a backend call's
        ++crashGroup; // one change (VFM8)
        uint d = 0;
        foreach (c; pathComponents(path))
        {
            uint n = find(d, c);
            if (n == none)
            {
                const made = attach(d, c, EntryKind.directory, sharing, OpKind.mkdirAt);
                if (made.hasError)
                    return false;
                n = made.value;
            }
            if (nodes[n].kind != EntryKind.directory)
                return false;
            d = n;
        }
        return true;
    }

    /// Creates or replaces the file `path`, creating its parents.
    bool writeFile(scope const(char)[] path, scope const(ubyte)[] content,
        bool executable = false, Sharing sharing = Sharing.init) @safe nothrow @nogc
    {
        if (refusing)
            return false; // VFM9: a refused change, as a backend call's
        ++crashGroup; // one change (VFM8)
        uint parent;
        const leaf = splitParent(path, parent, true);
        if (leaf is null)
            return false;
        uint n = find(parent, leaf);
        if (n != none && nodes[n].kind != EntryKind.regular)
            return false;
        const region = allocate(content.length, OpKind.write);
        if (region.hasError)
            return false;
        if (n == none)
        {
            const made = attach(parent, leaf, EntryKind.regular, sharing, OpKind.openAt, executable);
            if (made.hasError)
                return false;
            n = made.value;
        }
        auto node = &nodes[n];
        node.executable = executable;
        modified(n);
        node.dataOffset = region.value;
        node.dataLength = node.dataCapacity = content.length;
        bytes[region.value .. region.value + content.length] = content[];
        recordContent(n, 0, content.length);
        return true;
    }

    /// Creates the link `path` with any `target`, absolute ones included.
    bool symlink(scope const(char)[] path, scope const(char)[] target) @safe nothrow @nogc
    {
        if (refusing)
            return false; // VFM9: a refused change, as a backend call's
        ++crashGroup; // one change (VFM8)
        uint parent;
        const leaf = splitParent(path, parent, true);
        if (leaf is null || find(parent, leaf) != none)
            return false;
        const region = allocate(target.length, OpKind.symlinkAt);
        if (region.hasError)
            return false;
        const made = attach(parent, leaf, EntryKind.symlink, Sharing.init, OpKind.symlinkAt);
        if (made.hasError)
            return false;
        auto node = &nodes[made.value];
        node.dataOffset = region.value;
        node.dataLength = node.dataCapacity = target.length;
        foreach (i, ch; target)
            bytes[region.value + i] = cast(ubyte) ch;
        recordContentOf(made.value, 0, target.length); // one change with its creation
        return true;
    }

    /// Moves `from` to `to`, replacing whatever is there. Open handles keep
    /// naming the moved node.
    bool rename(scope const(char)[] from, scope const(char)[] to) @safe nothrow @nogc
    {
        if (refusing)
            return false; // VFM9: a refused change, as a backend call's
        ++crashGroup; // one change (VFM8)
        const src = lookup(from);
        uint parent;
        const leaf = src == none || src == 0 ? null : splitParent(to, parent, true);
        if (leaf is null)
            return false;
        for (uint p = parent; p != none; p = nodes[p].parent)
            if (p == src)
                return false;
        const existing = find(parent, leaf);
        if (existing == src)
            return true;
        if (existing != none)
            removeSubtree(existing);
        unlink(src);
        setName(src, leaf);
        nodes[src].ctimeNs = clockNs;
        link(parent, src);
        return true;
    }

    /// Removes `path` and everything beneath it.
    bool remove(scope const(char)[] path) @safe nothrow @nogc
    {
        if (refusing)
            return false; // VFM9: a refused change, as a backend call's
        ++crashGroup; // one change (VFM8)
        const n = lookup(path);
        if (n == none || n == 0)
            return false;
        removeSubtree(n);
        return true;
    }

    /// Makes `path` a mount point of a file system of `type`: it and
    /// everything beneath it move to a new device. A regular file can be one,
    /// as a bind mount of one file makes it.
    bool mount(scope const(char)[] path, FsType type = FsType.tmpfs, bool inode64 = true,
        string typeName = null) @safe nothrow @nogc
    {
        const n = lookup(path);
        if (n == none || nodes[n].kind == EntryKind.symlink)
            return false;
        nodes[n].mountDevice = nextDevice++;
        nodes[n].fsType = type;
        nodes[n].noInode64 = !inode64;
        // The mount table's name: an ext-family mount lists `ext4` unless
        // a test names another (`ext3`, say).
        nodes[n].mountTypeName = typeName.length ? typeName : type == FsType.ext4 ? "ext4" : null;
        return true;
    }

    /// Sets the modification time of `path`.
    bool setMtime(scope const(char)[] path, long ns) @safe nothrow @nogc
    {
        if (refusing)
            return false; // VFM9: a refused change, as a backend call's
        const n = lookup(path);
        if (n == none)
            return false;
        nodes[n].mtimeNs = ns;
        nodes[n].ctimeNs = clockNs;
        return true;
    }

    /// The kind of `path`, without following a final link; `unknown` if absent.
    EntryKind kindOf(scope const(char)[] path) const scope @safe nothrow @nogc
    {
        const n = lookup(path);
        return n == none ? EntryKind.unknown : nodes[n].kind;
    }

    /// Whether `path` exists.
    bool exists(scope const(char)[] path) const scope @safe nothrow @nogc => lookup(path) != none;

    /// The contents of the file `path`, or of the link's target text.
    const(ubyte)[] contents(scope const(char)[] path) const return scope @safe nothrow @nogc
    {
        const n = lookup(path);
        if (n == none)
            return null;
        return bytes[nodes[n].dataOffset .. nodes[n].dataOffset + nodes[n].dataLength];
    }

    /// The sharing `path` was created with (VFM5).
    Sharing sharingOf(scope const(char)[] path) const scope @safe nothrow @nogc
    {
        const n = lookup(path);
        return n == none ? Sharing.init : nodes[n].sharing;
    }

    /// Whether `path` was reached by a backend call since `clearTouched`.
    bool touched(scope const(char)[] path) const scope @safe nothrow @nogc
    {
        const n = lookup(path);
        if (n == none)
            return false;
        // A subtree counts as touched if any node in it was.
        return subtreeTouched(n);
    }

    /// Forgets which nodes backend calls have reached.
    void clearTouched() @safe nothrow @nogc
    {
        foreach (ref n; nodes[0 .. nodesUsed])
            n.touched = false;
    }

    /// The path of the node an open handle names, from the backend's root,
    /// written into `buffer`; null for a closed handle or a removed node.
    const(char)[] pathOf(Handle h, return ref char[4096] buffer) const scope @safe nothrow @nogc
    {
        if (h.slot >= handleCapacity || slots[h.slot].node == none
            || slots[h.slot].generation != h.generation)
            return null;
        uint[64] chain;
        size_t depth;
        for (uint n = slots[h.slot].node; n != 0; n = nodes[n].parent)
        {
            if (n == none || depth == chain.length)
                return null;
            chain[depth++] = n;
        }
        size_t length;
        foreach_reverse (n; chain[0 .. depth])
        {
            if (length)
                buffer[length++] = '/';
            const name = nodes[n].name[0 .. nodes[n].nameLength];
            buffer[length .. length + name.length] = name[];
            length += name.length;
        }
        return buffer[0 .. length];
    }

    /// Entries currently in use, the root included.
    size_t liveNodes() const scope @safe nothrow @nogc
    {
        size_t count;
        foreach (ref n; nodes[0 .. nodesUsed])
            if (n.kind != EntryKind.unknown)
                ++count;
        return count;
    }

    /// Handles currently open.
    size_t openHandles() const scope @safe nothrow @nogc
    {
        size_t count;
        foreach (ref s; slots)
            if (s.node != none)
                ++count;
        return count;
    }

    /// A new process, with no handles (VFM7).
    uint newProcess() @safe nothrow @nogc => ++processes;

    /**
    Forks `parent` without `exec` (VFM7): a new process whose descriptors are
    copies of each of the parent's, naming the same open files, so a lock
    either holds stays held until both have closed it, and an unlock through
    either drops it. `inherited` gives the child's copy of one of the
    parent's handles. The handle table must have room for the copies.
    */
    uint fork(uint parent) @safe nothrow @nogc
    {
        const child = ++processes;
        foreach (i, ref s; slots)
        {
            if (s.node == none || s.process != parent)
                continue;
            foreach (ref c; slots)
            {
                if (c.node != none)
                    continue;
                c = s;
                c.process = child;
                c.forkedFrom = cast(uint) i;
                ++files[s.file].refs;
                ++nodes[s.node].openCount;
                break;
            }
        }
        return child;
    }

    /// The child's copy of the parent's handle `h`, made by `fork` (VFM7).
    Handle inherited(Handle h, uint child) const @safe nothrow @nogc
    {
        foreach (i, ref c; slots)
            if (c.node != none && c.process == child && c.forkedFrom == h.slot)
                return Handle(cast(uint) i, c.generation);
        return Handle.init;
    }

    /// Ends process `p`: closes every handle of it, as the kernel closes a
    /// dead process's descriptors (VFM7).
    void exit(uint p) @safe nothrow @nogc
    {
        foreach (i, ref s; slots)
            if (s.node != none && s.process == p)
                release(Handle(cast(uint) i, s.generation));
    }

    /// Arms `fault` (VFM9); false when the table of eight is full or its name
    /// is too long.
    bool injectFault(Fault fault) @safe nothrow @nogc
    {
        if (faultCount == faults.length || fault.name.length > maxNameLength)
            return false;
        auto a = &faults[faultCount++];
        *a = ArmedFault.init;
        a.anyName = fault.name is null;
        a.nameLength = cast(ubyte) fault.name.length;
        a.name[0 .. a.nameLength] = fault.name[];
        a.fault = fault;
        a.fault.name = null;
        return true;
    }

    /// Disarms every injected fault (VFM9).
    void clearFaults() @safe nothrow @nogc
    {
        faultCount = 0;
    }

    /// How many calls the armed faults have failed so far (VFM9): a test
    /// checks that the fault it injected fired.
    uint faultsFired() const @safe nothrow @nogc
    {
        uint n;
        foreach (ref a; faults[0 .. faultCount])
            n += a.failed;
        return n;
    }

    /// While `on`, every change fails with EROFS and changes nothing, as on a
    /// file system that aborted its journal (VFM9): creating, removing,
    /// renaming, truncating, writing, flushing and setting permissions.
    /// Reading, listing, locking and closing still work.
    void refuseChanges(bool on) @safe nothrow @nogc
    {
        refusing = on;
    }

    /**
    Starts the crash log (VFM8): the tree as it stands is durable, and every
    change from now on is recorded until a flush makes it durable. A change is
    one backend call or tree edit: creating an entry, removing one, a rename
    (one change, kept whole or not at all, A7), or a write's new contents. A
    flush (`sync`) of a file makes its contents durable; of a directory, the
    entries added to and removed from it. A directory's own entry is durable
    only once its parent's flush has covered it.
    */
    void startCrashLog() @safe nothrow @nogc
    {
        crashOpCount = 0;
        crashDataUsed = 0;
        crashLogging = true;
        ++crashGroup;
        logTree(0);
        foreach (i; 0 .. crashOpCount)
            () @trusted { crashOps[i].flushed = true; }();
    }

    /// The changes since `startCrashLog` that no flush has made durable
    /// (VFM8): the indices `buildCrashImage`'s `keep` chooses among.
    size_t unflushedChanges() const @safe nothrow @nogc
    {
        size_t count;
        ulong group;
        bool open;
        foreach (i; 0 .. crashOpCount)
        {
            const op = (() @trusted => &crashOps[i])();
            if (op.group != group)
            {
                group = op.group;
                open = true;
            }
            if (open && !groupDurable(i) && op.kind != CrashOp.Kind.create)
            {
                ++count;
                open = false;
            }
        }
        return count;
    }

    /**
    Builds into `target`, a fresh backend holding only its root, the tree a
    reboot would find (VFM8): every durable change, and each unflushed one
    whose index `keep` accepts, in their order; an unflushed write it keeps
    lands on its own byte range as `fate` says, every such write alike. A
    durable link onto a name another entry holds in the image also keeps the
    whole earlier change that removed that entry from the name, as a journal
    commits it first. A node whose entry was not kept is unreachable, as an
    inode without a name is after a crash, and takes no slot of `target`.
    Returns false, leaving `target` unusable, when the kept changes are not a
    state a file system could reach: an entry linked at a name that another
    entry still holds there in the image, because the change that freed the
    name was not kept and no durable change needs it.
    */
    bool buildCrashImage(ref MemVfs target,
        scope bool delegate(size_t change) @safe nothrow @nogc keep,
        WriteFate fate = WriteFate.whole) @safe nothrow @nogc
    {
        WriteFate same(size_t) @safe nothrow @nogc => fate;
        return buildCrashImage(target, keep, &same);
    }

    /// Likewise, with each kept unflushed write landing as `fate` says for
    /// its change index (the index `keep` saw).
    bool buildCrashImage(ref MemVfs target,
        scope bool delegate(size_t change) @safe nothrow @nogc keep,
        scope WriteFate delegate(size_t change) @safe nothrow @nogc fate) @safe nothrow @nogc
    {
        // Each unflushed change is chosen, and its writes' fate drawn, once:
        // starting again to keep a change a durable one needs asks neither
        // again.
        {
            ulong group;
            bool chose;
            WriteFate fated;
            size_t index;
            foreach (i; 0 .. crashOpCount)
            {
                auto op = (() @trusted => &crashOps[i])();
                if (op.group != group || i == 0)
                {
                    group = op.group;
                    chose = false;
                    fated = WriteFate.whole;
                    if (!groupDurable(i) && hasChange(i))
                    {
                        const c = index++;
                        chose = keep(c);
                        fated = fate(c);
                    }
                }
                op.forced = false;
                op.chosen = chose;
                op.chosenFate = fated;
            }
        }
        for (;;)
        {
            const r = replay(target);
            final switch (r)
            {
                case Replay.built:
                    crashImageRefusal = CrashImageRefusal.none;
                    return true;
                case Replay.refused:
                    crashImageRefusal = CrashImageRefusal.inconsistent;
                    return false;
                case Replay.exhausted:
                    crashImageRefusal = CrashImageRefusal.arena;
                    return false;
                case Replay.again:
                    target = MemVfs(target.nodes, target.bytes); // again, with a change more
                    break;
            }
        }
    }

    // One replay of the log into `target`; `again` when it found a change a
    // kept one needs, now forced, and must start over.
    private Replay replay(ref MemVfs target) @safe nothrow @nogc
    {
        // First which changes the image keeps, so a link can tell whether a
        // later kept change will make its directory reachable.
        foreach (i; 0 .. crashOpCount)
        {
            auto op = (() @trusted => &crashOps[i])();
            const durable = groupDurable(i);
            op.made = op.pending = false;
            op.kept = durable || (hasChange(i) && (op.forced || op.chosen));
        }
        exhausted = false;
        foreach (i; 0 .. crashOpCount)
        {
            const op = (() @trusted => crashOps[i])();
            if (op.kind == CrashOp.Kind.create)
                continue; // made when a kept change first needs it
            if (!op.kept && !(op.kind == CrashOp.Kind.content && op.flushed))
                continue;
            final switch (op.kind)
            {
                case CrashOp.Kind.create:
                    break;
                case CrashOp.Kind.link:
                    // A kept move must leave its entry a name (A7), and a
                    // change forced because another needs it must land
                    // where that one can reach it: both keep what makes
                    // their destination reachable, below. Any other link
                    // into a directory no kept change makes reachable is
                    // moot, and takes no node.
                    const move = movedInGroup(i);
                    const mustReach = move || op.forced;
                    const top = unreachableTop(target, op.dir);
                    if (!mustReach && top != 0 && !keptLinkAfter(i, top))
                        break;
                    const n = materialize(target, i, op.node);
                    if (exhausted)
                        return Replay.exhausted;
                    if (n == none)
                        break;
                    const d = materialize(target, i, op.dir);
                    if (exhausted)
                        return Replay.exhausted;
                    if (d == none)
                        break;
                    const name = op.name[0 .. op.nameLength];
                    const existing = target.find(d, name);
                    if (existing == n)
                        break;
                    if (existing != none)
                    {
                        // A link needs the earlier change that freed its
                        // name: a journal commits that first, whole. Without
                        // one, no file system reaches this state.
                        const j = removalBefore(i, target.nodes[existing].serial);
                        if (j == size_t.max || (() @trusted => crashOps[j].forced)())
                            return Replay.refused;
                        force(j);
                        return Replay.again;
                    }
                    // A directory never lands beneath itself, as a live rename
                    // refuses: the move needs the earlier change that took
                    // its destination out from beneath it.
                    for (uint p = d; p != none; p = target.nodes[p].parent)
                    {
                        if (p != n)
                            continue;
                        for (uint x = d; x != n; x = target.nodes[x].parent)
                        {
                            const j = unlinkBefore(i, target.nodes[target.nodes[x].parent].serial,
                                target.nodes[x].serial);
                            if (j != size_t.max && !(() @trusted => crashOps[j].forced)())
                            {
                                force(j);
                                return Replay.again;
                            }
                        }
                        return Replay.refused;
                    }
                    if (mustReach)
                    {
                        const above = unreachableTop(target, op.dir);
                        if (above != 0 && above != op.node)
                        {
                            const j = linkBefore(i, above);
                            if (j == size_t.max || (() @trusted => crashOps[j].forced)())
                                return Replay.refused;
                            force(j);
                            return Replay.again;
                        }
                    }
                    if (target.nodes[n].parent != none)
                        target.unlink(n);
                    target.setName(n, name);
                    target.link(d, n);
                    break;
                case CrashOp.Kind.unlink:
                    const d = target.bySerial(op.dir);
                    if (d == none)
                    {
                        // Its directory is not in the image, but the entry it
                        // removed may be, under another name: this removal
                        // needs the change that put it at this name, whole,
                        // and that one the change that made its directory
                        // (review 16, finding 3).
                        const m = target.bySerial(op.node);
                        if (m != none && target.nodes[m].parent != none)
                        {
                            const j = linkAtBefore(i, op.dir, op.node, op.name[0 .. op.nameLength]);
                            if (j != size_t.max && !(() @trusted => crashOps[j].forced)())
                            {
                                force(j);
                                return Replay.again;
                            }
                        }
                        break;
                    }
                    // Only the entry it removed: what is at that name in
                    // the image, if not that, stays.
                    const e = target.find(d, op.name[0 .. op.nameLength]);
                    if (e == none || target.nodes[e].serial != op.node)
                    {
                        // The entry is in the image under another name: the
                        // change that gave it this one was dropped, and this
                        // removal needs it, whole.
                        const m = target.bySerial(op.node);
                        if (m != none && target.nodes[m].parent != none)
                        {
                            const j = linkAtBefore(i, op.dir, op.node, op.name[0 .. op.nameLength]);
                            if (j != size_t.max && !(() @trusted => crashOps[j].forced)())
                            {
                                force(j);
                                return Replay.again;
                            }
                        }
                        break;
                    }
                    const moved = relinkedInGroup(i);
                    const c = target.nodes[e].firstChild;
                    if (!moved && c != none)
                    {
                        // `rmdir` removes only an empty directory: the changes
                        // that took its entries out came first, whole.
                        const j = unlinkBefore(i, op.node, target.nodes[c].serial);
                        if (j == size_t.max || (() @trusted => crashOps[j].forced)())
                            return Replay.refused;
                        force(j);
                        return Replay.again;
                    }
                    target.unlink(e);
                    // Gone for good unless its change links it again (a
                    // rename): its slot is free.
                    if (!moved)
                        target.free(e);
                    break;
                case CrashOp.Kind.content:
                    if (op.lost)
                        break;
                    const landing = op.flushed || groupDurable(i) ? WriteFate.whole : op.chosenFate;
                    const n = target.bySerial(op.node);
                    if (n == none)
                    {
                        // Lands when a kept change first names the node, if
                        // one does; until then the node takes no slot.
                        if (!madeEarlier(i, op.node))
                            () @trusted { crashOps[i].pending = true; crashOps[i].pendingFate = landing; }();
                        break;
                    }
                    land(target, n, i, landing);
                    if (exhausted)
                        return Replay.exhausted;
                    break;
            }
        }
        return Replay.built;
    }

    // ---------------------------------------------------------------- internals

    // A change refused while `refuseChanges` is on (VFM9): EROFS.
    IoResult!T refused(T)(OpKind op) const @safe nothrow @nogc
        => ioErr!T(ErrorKind.other, op, 30, IoErrorStage.completion, "read-only file system (VFM9)");

    // Whether an armed fault fails this call of `op` naming `name` (VFM9);
    // the fault it matched is then in `lastFault`.
    bool injected(OpKind op, scope const(char)[] name) @safe nothrow @nogc
    {
        bool hit;
        foreach (ref a; faults[0 .. faultCount])
        {
            if (a.fault.op != op || !(a.anyName || a.name[0 .. a.nameLength] == name))
                continue;
            ++a.seen;
            if (hit || a.seen <= a.fault.skip || (a.fault.times != 0 && a.failed >= a.fault.times))
                continue;
            ++a.failed;
            lastFault = a.fault;
            hit = true;
        }
        return hit;
    }

    // The name of the entry `h` opened, or "" for a stale handle or the root.
    const(char)[] nameOf(Handle h) const return scope @safe nothrow @nogc
    {
        const n = nodeOf(h, OpKind.none);
        return n.hasError ? "" : nodes[n.value].name[0 .. nodes[n.value].nameLength];
    }

    // A failed flush of `n` loses its unflushed writes for good (VFM9).
    void lose(uint n) @trusted nothrow @nogc
    {
        if (!crashLogging || nodes[n].kind == EntryKind.directory)
            return;
        const serial = nodes[n].serial;
        foreach (i; 0 .. crashOpCount)
        {
            auto op = &crashOps[i];
            if (op.kind == CrashOp.Kind.content && op.node == serial && !op.flushed)
                op.lost = op.flushed = true;
        }
    }

    // The crash log's records (VFM8). Each appends while logging is on.

    // The last op before `i` that removed the node `serial` from the name op
    // `i` links in the same directory, or `size_t.max`.
    size_t removalBefore(size_t i, ulong serial) const @trusted nothrow @nogc
    {
        const op = &crashOps[i];
        foreach_reverse (j; 0 .. i)
        {
            const e = &crashOps[j];
            if (e.kind == CrashOp.Kind.unlink && e.dir == op.dir && e.node == serial
                && e.name[0 .. e.nameLength] == op.name[0 .. op.nameLength])
                return j;
        }
        return size_t.max;
    }

    // Marks the change op `j` belongs to as kept whatever `keep` says.
    void force(size_t j) @trusted nothrow @nogc
    {
        const g = crashOps[j].group;
        size_t lo = j;
        while (lo > 0 && crashOps[lo - 1].group == g)
            --lo;
        for (size_t k = lo; k < crashOpCount && crashOps[k].group == g; ++k)
            crashOps[k].forced = true;
    }

    // Whether a later op of the change unlink `i` belongs to links its node
    // again (the second half of a rename).
    bool relinkedInGroup(size_t i) const @trusted nothrow @nogc
    {
        const g = crashOps[i].group;
        for (size_t j = i + 1; j < crashOpCount && crashOps[j].group == g; ++j)
            if (crashOps[j].kind == CrashOp.Kind.link && crashOps[j].node == crashOps[i].node)
                return true;
        return false;
    }

    // In a crash image being built: the node `serial`, made from its
    // creation (logged before op `i`) the first time a kept change needs it,
    // or `none` once that node was made and has since been freed.
    uint materialize(ref MemVfs target, size_t i, ulong serial) @trusted nothrow @nogc
    {
        const n = target.bySerial(serial);
        if (n != none)
            return n;
        foreach_reverse (j; 0 .. i)
        {
            auto c = &crashOps[j];
            if (c.kind != CrashOp.Kind.create || c.node != serial)
                continue;
            if (c.made)
                return none;
            c.made = true;
            if (!target.orphan(c.node, c.entryKind, c.executable))
            {
                exhausted = true;
                return none;
            }
            const made = target.bySerial(serial);
            // A symbolic link's target is part of its creation: written whole
            // whenever the link is made, kept or not (review 16, finding 2).
            const link = c.entryKind == EntryKind.symlink;
            foreach (k; j + 1 .. i) // the contents that waited for it, in order
            {
                auto w = &crashOps[k];
                if (w.node != serial || w.kind != CrashOp.Kind.content)
                    continue;
                if (w.pending)
                {
                    w.pending = false;
                    land(target, made, k, w.pendingFate);
                }
                else if (link && w.group == c.group)
                    land(target, made, k, WriteFate.whole);
            }
            return made;
        }
        return none;
    }

    // Whether the node `serial` was made in the image being built before op
    // `i` (and, if it is not there now, freed since).
    bool madeEarlier(size_t i, ulong serial) const @trusted nothrow @nogc
    {
        foreach_reverse (j; 0 .. i)
            if (crashOps[j].kind == CrashOp.Kind.create && crashOps[j].node == serial)
                return crashOps[j].made;
        return false;
    }

    // In a crash image being built: content op `k` lands on node `n` as `fate`
    // says.
    void land(ref MemVfs target, uint n, size_t k, WriteFate fate) @trusted nothrow @nogc
    {
        const op = &crashOps[k];
        const data = crashData[op.dataOffset .. op.dataOffset + op.dataLength];
        // A link's target is written with its creation, as one change.
        const whole = target.nodes[n].kind == EntryKind.symlink ? WriteFate.whole : fate;
        if (!target.landContent(n, cast(size_t) op.writeOffset, data, op.newLength, op.exact, whole))
            exhausted = true;
    }

    // Whether op `i` links a node an earlier op of its change unlinked: the
    // second half of a rename.
    bool movedInGroup(size_t i) const @trusted nothrow @nogc
    {
        const g = crashOps[i].group;
        for (size_t j = i; j > 0 && crashOps[j - 1].group == g; --j)
            if (crashOps[j - 1].kind == CrashOp.Kind.unlink && crashOps[j - 1].node == crashOps[i].node)
                return true;
        return false;
    }

    // In a crash image being built: 0 when the directory `dir` is reachable
    // from the root, else the serial of the topmost node above it that is in
    // no directory (`dir` itself when it is not in the image).
    ulong unreachableTop(ref MemVfs target, ulong dir) const @safe nothrow @nogc
    {
        uint p = target.bySerial(dir);
        if (p == none)
            return dir;
        while (target.nodes[p].parent != none)
            p = target.nodes[p].parent;
        return p == 0 ? 0 : target.nodes[p].serial;
    }

    // Whether a kept op after `i` links the node `serial`.
    bool keptLinkAfter(size_t i, ulong serial) const @trusted nothrow @nogc
    {
        foreach (k; i + 1 .. crashOpCount)
            if (crashOps[k].kind == CrashOp.Kind.link && crashOps[k].node == serial && crashOps[k].kept)
                return true;
        return false;
    }

    // The last op before `i` that linked the node `serial` at `name` in the
    // directory `dir`, or `size_t.max`.
    size_t linkAtBefore(size_t i, ulong dir, ulong serial, scope const(char)[] name) const @trusted nothrow @nogc
    {
        foreach_reverse (j; 0 .. i)
        {
            const e = &crashOps[j];
            if (e.kind == CrashOp.Kind.link && e.dir == dir && e.node == serial
                && e.name[0 .. e.nameLength] == name)
                return j;
        }
        return size_t.max;
    }

    // The last op before `i` that linked the node `serial` somewhere, or
    // `size_t.max`.
    size_t linkBefore(size_t i, ulong serial) const @trusted nothrow @nogc
    {
        foreach_reverse (j; 0 .. i)
            if (crashOps[j].kind == CrashOp.Kind.link && crashOps[j].node == serial)
                return j;
        return size_t.max;
    }

    // The last op before `i` that removed the node `child` from the directory
    // `dir`, or `size_t.max`.
    size_t unlinkBefore(size_t i, ulong dir, ulong child) const @trusted nothrow @nogc
    {
        foreach_reverse (j; 0 .. i)
            if (crashOps[j].kind == CrashOp.Kind.unlink && crashOps[j].dir == dir && crashOps[j].node == child)
                return j;
        return size_t.max;
    }

    // Whether the change op `i` belongs to was made durable by a flush.
    bool groupDurable(size_t i) const @trusted nothrow @nogc
    {
        const g = crashOps[i].group;
        size_t lo = i;
        while (lo > 0 && crashOps[lo - 1].group == g)
            --lo;
        for (size_t j = lo; j < crashOpCount && crashOps[j].group == g; ++j)
            if (crashOps[j].flushed)
                return true;
        return false;
    }

    // Whether the change op `i` belongs to does more than create nodes.
    bool hasChange(size_t i) const @trusted nothrow @nogc
    {
        const g = crashOps[i].group;
        for (size_t j = i; j < crashOpCount && crashOps[j].group == g; ++j)
            if (crashOps[j].kind != CrashOp.Kind.create)
                return true;
        return false;
    }

    // Records the tree beneath `dir` as it stands, parents first.
    void logTree(uint dir) @safe nothrow @nogc
    {
        for (uint c = nodes[dir].firstChild; c != none; c = nodes[c].nextSibling)
        {
            recordCreate(c);
            recordLink(dir, c);
            if (nodes[c].kind != EntryKind.directory)
                recordContentOf(c, 0, nodes[c].dataLength);
            else
                logTree(c);
        }
    }

    ref CrashOp pushOp(CrashOp.Kind kind) @trusted nothrow @nogc
    {
        import core.memory : pureRealloc;

        if (crashOpCount == crashOpCapacity)
        {
            crashOpCapacity = crashOpCapacity ? crashOpCapacity * 2 : 64;
            crashOps = cast(CrashOp*) pureRealloc(crashOps, crashOpCapacity * CrashOp.sizeof);
            assert(crashOps !is null, "MemVfs crash log: out of memory");
        }
        auto op = &crashOps[crashOpCount++];
        *op = CrashOp.init;
        op.kind = kind;
        op.group = crashGroup;
        return *op;
    }

    void recordCreate(uint n) @safe nothrow @nogc
    {
        if (!crashLogging)
            return;
        auto op = &pushOp(CrashOp.Kind.create);
        op.node = nodes[n].serial;
        op.entryKind = nodes[n].kind;
        op.executable = nodes[n].executable;
    }

    void recordLink(uint dir, uint n) @safe nothrow @nogc
    {
        if (!crashLogging)
            return;
        auto op = &pushOp(CrashOp.Kind.link);
        op.dir = nodes[dir].serial;
        op.node = nodes[n].serial;
        op.nameLength = nodes[n].nameLength;
        op.name[0 .. op.nameLength] = nodes[n].name[0 .. op.nameLength];
    }

    void recordUnlink(uint n) @safe nothrow @nogc
    {
        if (!crashLogging || nodes[n].parent == none)
            return;
        auto op = &pushOp(CrashOp.Kind.unlink);
        op.dir = nodes[nodes[n].parent].serial;
        op.node = nodes[n].serial;
        op.nameLength = nodes[n].nameLength;
        op.name[0 .. op.nameLength] = nodes[n].name[0 .. op.nameLength];
    }

    // Records a write to `n` of `length` bytes at `offset`, now in place, as a
    // change of its own: with the length it set (`exact`), or whether it grew
    // the file.
    void recordContent(uint n, size_t offset, size_t length, bool exact = true,
        bool grew = false) @safe nothrow @nogc
    {
        if (!crashLogging)
            return;
        ++crashGroup;
        recordContentOf(n, offset, length, exact, grew);
        ++crashGroup;
    }

    void recordContentOf(uint n, size_t offset, size_t length, bool exact = true,
        bool grew = false) @trusted nothrow @nogc
    {
        import core.memory : pureRealloc;

        if (!crashLogging)
            return;
        if (crashDataUsed + length > crashDataCapacity)
        {
            crashDataCapacity = (crashDataUsed + length) * 2 + 256;
            crashData = cast(ubyte*) pureRealloc(crashData, crashDataCapacity);
            assert(crashData !is null, "MemVfs crash log: out of memory");
        }
        const from = nodes[n].dataOffset + offset;
        crashData[crashDataUsed .. crashDataUsed + length] = bytes[from .. from + length];
        auto op = &pushOp(CrashOp.Kind.content);
        op.node = nodes[n].serial;
        op.dataOffset = crashDataUsed;
        op.dataLength = length;
        op.writeOffset = offset;
        // A write that grew the file extends it to its end; one that did not
        // sets no length, so an image without the growth keeps the older one.
        op.newLength = exact ? nodes[n].dataLength : grew ? offset + length : 0;
        op.exact = exact;
        crashDataUsed += length;
    }

    // Marks durable what a flush of `n` covers: its contents, and, for a
    // directory, the entries added to and removed from it.
    void flushed(uint n) @trusted nothrow @nogc
    {
        if (!crashLogging)
            return;
        const serial = nodes[n].serial;
        const directory = nodes[n].kind == EntryKind.directory;
        foreach (i; 0 .. crashOpCount)
        {
            auto op = &crashOps[i];
            if (directory ? (op.kind == CrashOp.Kind.link || op.kind == CrashOp.Kind.unlink)
                    && op.dir == serial
                : op.kind == CrashOp.Kind.content && op.node == serial)
                op.flushed = true;
        }
    }

    // In a crash image: a node made by `serial`'s creation, in no directory.
    bool orphan(ulong serial, EntryKind kind, bool executable) @safe nothrow @nogc
    {
        uint n;
        if (freeList != none)
        {
            n = freeList;
            freeList = nodes[n].nextSibling;
        }
        else if (nodesUsed < nodes.length)
            n = nodesUsed++;
        else
            return false; // the node arena is exhausted
        nodes[n] = MemNode.init;
        nodes[n].kind = kind;
        nodes[n].executable = executable;
        nodes[n].serial = serial;
        if (serial > nextSerial)
            nextSerial = serial; // what the image creates later is new
        return true;
    }

    // In a crash image: the node with this serial, or `none`.
    uint bySerial(ulong serial) const @safe nothrow @nogc
    {
        foreach (i; 0 .. nodesUsed)
            if (nodes[i].serial == serial && nodes[i].kind != EntryKind.unknown)
                return cast(uint) i;
        return none;
    }

    // In a crash image: the write of `data` at `offset`, which set the file's
    // length to `newLength` (`exact`) or extended it to at least that, lands
    // as `fate` says. `whole`: the file takes the new
    // length (zeros where it grew) and the bytes; `cut`: only the first half
    // of the bytes, and the file grows only as far as they reach; `zeros`:
    // the new length, but none of the bytes.
    bool landContent(uint n, size_t offset, scope const(ubyte)[] data, size_t newLength,
        bool exact, WriteFate fate) @safe nothrow @nogc
    {
        const old = nodes[n].dataLength;
        if (!exact && newLength < old)
            newLength = old; // a write inside the file sets no size
        auto kept = fate == WriteFate.zeros ? data[0 .. 0]
            : fate == WriteFate.cut ? data[0 .. data.length / 2] : data;
        size_t length = newLength;
        if (fate == WriteFate.cut && newLength > old)
        {
            const reach = offset + kept.length;
            length = reach > old ? (reach < newLength ? reach : newLength) : old;
        }
        const keepOld = old < length ? old : length;
        size_t at = nodes[n].dataOffset;
        if (nodes[n].dataCapacity < length)
        {
            // Grow by doubling, so appends cost bytes in proportion to the
            // file, not to the sum of its lengths over time.
            const twice = nodes[n].dataCapacity * 2;
            const capacity = length > twice ? length : twice;
            const region = allocate(capacity, OpKind.write);
            if (region.hasError)
                return false; // the byte arena is exhausted
            bytes[region.value .. region.value + keepOld] = bytes[at .. at + keepOld];
            at = region.value;
            nodes[n].dataCapacity = capacity;
        }
        auto to = bytes[at .. at + length];
        to[keepOld .. $] = 0;
        if (offset < length)
        {
            const end = offset + kept.length < length ? offset + kept.length : length;
            to[offset .. end] = kept[0 .. end - offset];
        }
        nodes[n].dataOffset = at;
        nodes[n].dataLength = length;
        return true;
    }

private:

    void enter(OpKind op) @safe nothrow @nogc
    {
        if (hook !is null && !inHook)
        {
            inHook = true;
            hook(calls, this);
            inHook = false;
        }
        ++crashGroup; // each backend call is one change (VFM8)
        ++counts[op];
        ++calls;
    }

    void touch(uint n) @safe nothrow @nogc
    {
        nodes[n].touched = true;
    }

    bool subtreeTouched(uint n) const scope @safe nothrow @nogc
    {
        if (nodes[n].touched)
            return true;
        for (uint c = nodes[n].firstChild; c != none; c = nodes[c].nextSibling)
            if (subtreeTouched(c))
                return true;
        return false;
    }

    IoResult!uint slotOf(Handle h, OpKind op) const scope @safe nothrow @nogc
    {
        if (h.slot >= handleCapacity || slots[h.slot].node == none
            || slots[h.slot].generation != h.generation)
            return ioErr!uint(ErrorKind.other, op, 9, // EBADF
                IoErrorStage.completion, "closed or unknown handle");
        return ioOk(h.slot);
    }

    IoResult!uint nodeOf(Handle h, OpKind op) const scope @safe nothrow @nogc
    {
        const s = slotOf(h, op);
        return s.hasError ? ioErr!uint(s) : ioOk(slots[s.value].node);
    }

    IoResult!uint dirNode(Handle h, OpKind op) const scope @safe nothrow @nogc
    {
        const n = nodeOf(h, op);
        if (n.hasError)
            return n;
        if (nodes[n.value].kind != EntryKind.directory)
            return ioErr!uint(ErrorKind.notADirectory, op);
        return n;
    }

    // A directory that can take a new entry: as on Linux, one removed while
    // a handle stayed open on it fails with `notFound` (ENOENT).
    IoResult!uint liveDirNode(Handle h, OpKind op) const scope @safe nothrow @nogc
    {
        const n = dirNode(h, op);
        if (!n.hasError && nodes[n.value].detached)
            return ioErr!uint(ErrorKind.notFound, op);
        return n;
    }

    IoResult!uint child(Handle dir, scope const(char)[] name, OpKind op) @safe nothrow @nogc
    {
        const d = dirNode(dir, op);
        if (d.hasError)
            return d;
        const c = find(d.value, name);
        if (c == none)
            return ioErr!uint(ErrorKind.notFound, op);
        touch(c);
        return ioOk(c);
    }

    uint find(uint dir, scope const(char)[] name) const scope @safe nothrow @nogc
    {
        for (uint c = nodes[dir].firstChild; c != none; c = nodes[c].nextSibling)
            if (nodes[c].name[0 .. nodes[c].nameLength] == name)
                return c;
        return none;
    }

    uint lookup(scope const(char)[] path) const scope @safe nothrow @nogc
    {
        uint n = 0;
        foreach (c; pathComponents(path))
        {
            if (nodes[n].kind != EntryKind.directory)
                return none;
            n = find(n, c);
            if (n == none)
                return none;
        }
        return n;
    }

    // The leaf name of `path`, with its parent in `parent`; null on failure.
    const(char)[] splitParent(return scope const(char)[] path, out uint parent,
        bool createParents) @safe nothrow @nogc
    {
        size_t end = path.length;
        while (end > 0 && path[end - 1] == '/')
            --end;
        size_t start = end;
        while (start > 0 && path[start - 1] != '/')
            --start;
        if (start == end)
            return null;
        if (createParents && !mkdirs(path[0 .. start]))
            return null;
        parent = lookup(path[0 .. start]);
        if (parent == none || nodes[parent].kind != EntryKind.directory)
            return null;
        return path[start .. end];
    }

    IoResult!uint attach(uint dir, scope const(char)[] name, EntryKind kind, Sharing sharing,
        OpKind op, bool executable = false) @safe nothrow @nogc
    {
        if (name.length > maxNameLength)
            return ioErr!uint(ErrorKind.nameTooLong, op);
        uint n;
        if (freeList != none)
        {
            n = freeList;
            freeList = nodes[n].nextSibling;
        }
        else if (nodesUsed < nodes.length)
            n = nodesUsed++;
        else
            return ioErr!uint(ErrorKind.other, op, 0, IoErrorStage.completion, "arena exhausted");
        nodes[n] = MemNode.init;
        nodes[n].kind = kind;
        nodes[n].sharing = sharing;
        nodes[n].executable = executable; // before its creation is logged
        nodes[n].touched = true;
        modified(n);
        setName(n, name);
        nodes[n].serial = ++nextSerial;
        recordCreate(n);
        link(dir, n);
        return ioOk(n);
    }

    void setName(uint n, scope const(char)[] name) @safe nothrow @nogc
    {
        nodes[n].nameLength = cast(ubyte) name.length;
        nodes[n].name[0 .. name.length] = name[];
    }

    // Stamps `n`'s content as changed: its modification and change times.
    void modified(uint n) @safe nothrow @nogc
    {
        nodes[n].mtimeNs = clockNs;
        nodes[n].ctimeNs = clockNs;
    }

    // Adds `n` to `dir`, whose listing, and so whose times, change.
    void link(uint dir, uint n) @safe nothrow @nogc
    {
        recordLink(dir, n);
        nodes[n].parent = dir;
        nodes[n].order = ++nextOrder; // newest first: orders fall along the chain
        nodes[n].nextSibling = nodes[dir].firstChild;
        nodes[dir].firstChild = n;
        modified(dir);
    }

    // Removes `n` from its directory, whose times change.
    void unlink(uint n) @safe nothrow @nogc
    {
        recordUnlink(n);
        const p = nodes[n].parent;
        if (p == none)
            return;
        modified(p);
        if (nodes[p].firstChild == n)
            nodes[p].firstChild = nodes[n].nextSibling;
        else
            for (uint c = nodes[p].firstChild; c != none; c = nodes[c].nextSibling)
                if (nodes[c].nextSibling == n)
                {
                    nodes[c].nextSibling = nodes[n].nextSibling;
                    break;
                }
        nodes[n].parent = none;
        nodes[n].nextSibling = none;
    }

    // Removes `n` from the tree; frees it once no handle names it.
    void detach(uint n) @safe nothrow @nogc
    {
        nodes[n].keptDevice = deviceOf(n); // an open handle keeps its device
        unlink(n);
        nodes[n].ctimeNs = clockNs; // its link count changed
        nodes[n].detached = true;
        if (nodes[n].openCount == 0)
            free(n);
    }

    void removeSubtree(uint n) @safe nothrow @nogc
    {
        while (nodes[n].firstChild != none)
            removeSubtree(nodes[n].firstChild);
        detach(n);
    }

    void free(uint n) @safe nothrow @nogc
    {
        nodes[n] = MemNode.init;
        nodes[n].nextSibling = freeList;
        freeList = n;
    }

    IoResult!size_t allocate(size_t length, OpKind op) @safe nothrow @nogc
    {
        if (bytes.length - bytesUsed < length)
            return ioErr!size_t(ErrorKind.other, op, 0, IoErrorStage.completion, "arena exhausted");
        const at = bytesUsed;
        bytesUsed += length;
        return ioOk(at);
    }

    IoResult!Handle newHandle(uint n, bool directory, Access access, OpKind op)
        @safe nothrow @nogc
    {
        uint file = none;
        foreach (i, ref f; files)
            if (f.node == none)
            {
                file = cast(uint) i;
                break;
            }
        if (file != none)
            foreach (i, ref s; slots)
            {
                if (s.node != none)
                    continue;
                files[file] = OpenFile(n, 1, Held.none);
                s.node = n;
                s.directory = directory;
                s.access = access;
                s.offset = 0;
                s.file = file;
                s.process = process;
                s.forkedFrom = none;
                ++nodes[n].openCount;
                touch(n);
                return ioOk(Handle(cast(uint) i, s.generation));
            }
        return ioErr!Handle(ErrorKind.other, op, 24, // EMFILE
            IoErrorStage.completion, "handle table full");
    }

    void release(Handle h) @safe nothrow @nogc
    {
        if (h.slot >= handleCapacity || slots[h.slot].node == none
            || slots[h.slot].generation != h.generation)
            return;
        const n = slots[h.slot].node;
        slots[h.slot].node = none;
        ++slots[h.slot].generation;
        // The last descriptor of an open file closes it, and drops its lock.
        const f = slots[h.slot].file;
        if (--files[f].refs == 0)
            files[f] = OpenFile.init;
        if (--nodes[n].openCount == 0 && nodes[n].detached)
            free(n);
    }

    uint deviceOf(uint n) const scope @safe nothrow @nogc
    {
        if (nodes[n].detached && nodes[n].keptDevice)
            return nodes[n].keptDevice;
        for (uint p = n; p != none; p = nodes[p].parent)
            if (nodes[p].mountDevice)
                return nodes[p].mountDevice;
        return 1;
    }

    Stat statOf(uint n, StatMask mask) const scope @safe nothrow @nogc
    {
        Stat s;
        const node = &nodes[n];
        s.kind = node.kind;
        s.executable = node.executable;
        s.size = node.kind == EntryKind.directory ? 0 : node.dataLength;
        s.device = deviceOf(n);
        if ((mask & StatMask.identity) && !omitsIdentity)
        {
            s.hasIdentity = true;
            s.inode = n + 1; // a node's index is fixed for its lifetime
        }
        if (mask & StatMask.mtime)
        {
            s.hasMtime = true;
            s.mtimeNs = node.mtimeNs;
        }
        if ((mask & StatMask.change) && !omitsCtime)
        {
            s.hasCtime = true;
            s.ctimeNs = node.ctimeNs;
            s.ctimeSettable = ctimeSettable;
        }
        version (Posix)
            s.permissions = node.kind == EntryKind.symlink ? 511
                : node.sharing.modeBits(node.kind == EntryKind.directory, node.executable);
        // No hard links are modelled: every entry has one name.
        s.hasLinks = true;
        s.links = 1;
        return s;
    }

    // The ambient resolution behind `openRootDir`: follows links, as an
    // ordinary path lookup does. Paths are taken from the backend's root.
    IoResult!uint resolveAmbient(scope const(char)[] path) @safe nothrow @nogc
    {
        char[4096] pending, scratch;
        if (path.length > pending.length)
            return ioErr!uint(ErrorKind.nameTooLong, OpKind.resolve);
        pending[0 .. path.length] = path[];
        size_t length = path.length, pos;
        uint n = 0;
        size_t hops;
        while (true)
        {
            while (pos < length && pending[pos] == '/')
                ++pos;
            if (pos >= length)
                return ioOk(n);
            size_t end = pos;
            while (end < length && pending[end] != '/')
                ++end;
            const c = pending[pos .. end];
            pos = end;
            if (c == ".")
                continue;
            if (c == "..")
            {
                if (nodes[n].parent != none)
                    n = nodes[n].parent;
                continue;
            }
            if (nodes[n].kind != EntryKind.directory)
                return ioErr!uint(ErrorKind.notADirectory, OpKind.resolve);
            const next = find(n, c);
            if (next == none)
                return ioErr!uint(ErrorKind.notFound, OpKind.resolve);
            if (nodes[next].kind != EntryKind.symlink)
            {
                n = next;
                continue;
            }
            if (++hops > maxSymlinkHops)
                return ioErr!uint(ErrorKind.symlinkLoop, OpKind.resolve);
            const target = bytes[nodes[next].dataOffset
                .. nodes[next].dataOffset + nodes[next].dataLength];
            const total = target.length + 1 + (length - pos);
            if (total > pending.length)
                return ioErr!uint(ErrorKind.nameTooLong, OpKind.resolve);
            foreach (i, b; target)
                scratch[i] = cast(char) b;
            scratch[target.length] = '/';
            scratch[target.length + 1 .. total] = pending[pos .. length];
            pending[0 .. total] = scratch[0 .. total];
            length = total;
            pos = 0;
            if (target.length && target[0] == '/')
                n = 0;
        }
    }
}

/// A `MemVfs` over GC arenas, for tests that do not measure allocation.
package MemVfs* testVfs()(size_t nodeCount = 256, size_t byteCount = 1 << 16) @safe
{
    auto v = new MemVfs(new MemNode[nodeCount], new ubyte[byteCount]);
    return v;
}

@("vfs.mem.treeAndPrimitives")
@safe unittest
{
    import sparkles.base.vfs.types : OwnerOnly, sharingOf;

    auto v = testVfs();
    assert(v.writeFile("r/a/f", cast(const(ubyte)[]) "hello"));
    assert(v.symlink("r/s", "a"));
    assert(v.kindOf("r/a") == EntryKind.directory);
    assert(v.kindOf("r/s") == EntryKind.symlink);

    auto root = v.openRootDir("r");
    assert(!root.hasError);
    v.resetCounts();

    // VFM2: a successful single-name open is exactly one call.
    auto a = v.openDirAt(root.value, "a");
    assert(!a.hasError);
    assert(v.count(OpKind.openAt) == 1 && v.totalCalls == 1);

    // VFO2: the named link is never followed.
    assert(v.openDirAt(root.value, "s").error.kind == ErrorKind.symlinkRefused);
    assert(v.openDirAt(a.value, "f").error.kind == ErrorKind.notADirectory);
    assert(v.openDirAt(a.value, "x").error.kind == ErrorKind.notFound);

    auto f = v.openFileAt(a.value, "f", OpenMode.read, Sharing.init);
    ubyte[16] buf;
    assert(v.read(f.value, buf[]).value == 5);
    assert(buf[0 .. 5] == "hello");
    assert(!v.close(f.value).hasError);
    assert(v.close(f.value).hasError); // closes exactly once

    auto g = v.openFileAt(a.value, "g", OpenMode.createNew, sharingOf(OwnerOnly()));
    assert(!v.write(g.value, cast(const(ubyte)[]) "xyz").hasError);
    assert(v.contents("r/a/g") == "xyz");
    assert(v.sharingOf("r/a/g").kind == Sharing.Kind.ownerOnly);
    assert(v.openFileAt(a.value, "g", OpenMode.createNew, Sharing.init).error.kind
        == ErrorKind.exists);

    char[8] target;
    assert(v.readlinkAt(root.value, "s", target[]).value == 1);
    assert(target[0] == 'a');
    assert(v.readlinkAt(root.value, "s", target[0 .. 0]).error.kind == ErrorKind.bufferTooSmall);

    assert(v.rmdirAt(root.value, "a").error.kind == ErrorKind.notEmpty);
    assert(v.unlinkAt(root.value, "a").error.kind == ErrorKind.isADirectory);
    assert(!v.renameAt(a.value, "g", root.value, "moved").hasError);
    assert(v.exists("r/moved") && !v.exists("r/a/g"));

    v.close(g.value);
    v.close(a.value);
    v.close(root.value);
    assert(v.openHandles == 0);
}

@("vfs.mem.listingIsIndependent")
@safe unittest
{
    auto v = testVfs();
    foreach (name; ["d/x", "d/y", "d/z"])
        v.writeFile(name, null);
    auto d = v.openRootDir("d");
    auto l1 = v.openListing(d.value);
    auto l2 = v.openListing(d.value);
    char[16] buf;
    size_t len, seen1, seen2;
    EntryKind kind;
    while (v.nextEntry(l1.value, buf[], len, kind).value)
    {
        ++seen1;
        if (v.nextEntry(l2.value, buf[], len, kind).value)
            ++seen2;
    }
    while (v.nextEntry(l2.value, buf[], len, kind).value)
        ++seen2;
    assert(seen1 == 3 && seen2 == 3);
    v.closeListing(l1.value);
    v.closeListing(l2.value);
    v.close(d.value);
    assert(v.openHandles == 0);
}

@("vfs.mem.VFB10.locksBelongToTheOpenFile")
@safe unittest
{
    import sparkles.base.vfs.concept : hasFileLock;

    static assert(hasFileLock!MemVfs);
    auto v = testVfs();
    v.writeFile("d/f", null);
    auto d = v.openRootDir("d");
    auto a = v.openFileAt(d.value, "f", OpenMode.read, Sharing.init);
    auto b = v.openFileAt(d.value, "f", OpenMode.read, Sharing.init);

    // Shared locks coexist; an exclusive one waits for both to go.
    assert(!v.lockFile(a.value, LockKind.shared_, false).hasError);
    assert(!v.lockFile(b.value, LockKind.shared_, false).hasError);
    assert(v.lockFile(a.value, LockKind.exclusive, false).error.kind == ErrorKind.wouldBlock);
    assert(!v.unlockFile(b.value).hasError);
    // A conversion from shared to exclusive on the one holder succeeds.
    assert(!v.lockFile(a.value, LockKind.exclusive, false).hasError);
    assert(v.lockFile(b.value, LockKind.shared_, false).error.kind == ErrorKind.wouldBlock);
    // MemVfs never blocks: a waiting lock it cannot take fails the same way.
    assert(v.lockFile(b.value, LockKind.exclusive, true).error.kind == ErrorKind.wouldBlock);

    // Closing the holder releases its lock.
    v.close(a.value);
    assert(!v.lockFile(b.value, LockKind.exclusive, false).hasError);
    v.close(b.value);

    // A lock outlives the name: a file unlinked while locked keeps it, and a
    // new file at the name is a different file, free to lock.
    auto c = v.openFileAt(d.value, "f", OpenMode.read, Sharing.init);
    assert(!v.lockFile(c.value, LockKind.exclusive, false).hasError);
    assert(v.remove("d/f"));
    v.writeFile("d/f", null);
    auto e = v.openFileAt(d.value, "f", OpenMode.read, Sharing.init);
    assert(!v.lockFile(e.value, LockKind.exclusive, false).hasError);
    v.close(c.value);
    v.close(e.value);
    v.close(d.value);
    assert(v.openHandles == 0);
}

@("vfs.mem.VFM8.crashImages")
@safe unittest
{
    // A baseline tree, durable when the log starts.
    auto v = testVfs();
    v.mkdirs("s/staging");
    v.mkdirs("s/results");
    v.startCrashLog();
    auto staging = v.openRootDir("s/staging");
    auto results = v.openRootDir("s/results");

    // Stage a file: created (one change) and written (another), unflushed.
    auto f = v.openFileAt(staging.value, "a", OpenMode.createNew, Sharing.init);
    v.write(f.value, cast(const(ubyte)[]) "abcd");
    assert(v.unflushedChanges == 2);

    bool keepNone(size_t) @safe nothrow @nogc => false;
    bool keepAll(size_t) @safe nothrow @nogc => true;
    auto image = testVfs();
    assert(v.buildCrashImage(*image, &keepNone));
    assert(image.exists("s/staging") && !image.exists("s/staging/a"));
    image = testVfs();
    assert(v.buildCrashImage(*image, (size_t i) => i == 0)); // the create alone
    assert(image.contents("s/staging/a").length == 0);
    image = testVfs();
    assert(v.buildCrashImage(*image, &keepAll));
    assert(image.contents("s/staging/a") == cast(const(ubyte)[]) "abcd");
    // An unflushed write can also reach the disk cut short or as zeros.
    image = testVfs();
    assert(v.buildCrashImage(*image, &keepAll, WriteFate.cut));
    assert(image.contents("s/staging/a") == cast(const(ubyte)[]) "ab");
    image = testVfs();
    assert(v.buildCrashImage(*image, &keepAll, WriteFate.zeros));
    assert(image.contents("s/staging/a") == cast(const(ubyte)[]) "\0\0\0\0");

    // Flushing the file and its directory makes both durable.
    v.sync(f.value);
    v.sync(staging.value);
    assert(v.unflushedChanges == 0);
    image = testVfs();
    assert(v.buildCrashImage(*image, &keepNone, WriteFate.zeros));
    assert(image.contents("s/staging/a") == cast(const(ubyte)[]) "abcd");

    // A rename is one change, kept whole or not at all (A7).
    v.renameAt(staging.value, "a", results.value, "a");
    assert(v.unflushedChanges == 1);
    image = testVfs();
    assert(v.buildCrashImage(*image, &keepNone));
    assert(image.exists("s/staging/a") && !image.exists("s/results/a"));
    image = testVfs();
    assert(v.buildCrashImage(*image, &keepAll));
    assert(!image.exists("s/staging/a") && image.contents("s/results/a") == cast(const(ubyte)[]) "abcd");
    // Flushing either directory makes it durable.
    v.sync(results.value);
    image = testVfs();
    assert(v.buildCrashImage(*image, &keepNone));
    assert(!image.exists("s/staging/a") && image.exists("s/results/a"));

    // A new directory's own entry is durable only once its parent is flushed.
    auto s = v.openRootDir("s");
    v.mkdirAt(s.value, "leases", Sharing.init);
    auto leases = v.openDirAt(s.value, "leases");
    auto c = v.openFileAt(leases.value, "c", OpenMode.createNew, Sharing.init);
    v.sync(c.value);
    v.sync(leases.value);
    image = testVfs();
    assert(v.buildCrashImage(*image, &keepNone));
    assert(!image.exists("s/leases") && !image.exists("s/leases/c"));
    v.sync(s.value);
    image = testVfs();
    assert(v.buildCrashImage(*image, &keepNone));
    assert(image.exists("s/leases/c"));

    foreach (h; [c.value, leases.value, s.value, f.value, results.value, staging.value])
        v.close(h);
}

@("vfs.mem.VFM8.laterChangeWithoutEarlier")
@safe unittest
{
    // The image ST20's flush rule exists to prevent: a generation moved into
    // trash/ and a file deleted inside it, where only the deletion reached
    // the disk. The model can build it, so a test can show the flush stops it.
    auto v = testVfs();
    v.writeFile("s/results/k/out", cast(const(ubyte)[]) "x");
    v.mkdirs("s/trash");
    v.startCrashLog();
    auto s = v.openRootDir("s");
    auto results = v.openDirAt(s.value, "results");
    auto trash = v.openDirAt(s.value, "trash");
    v.renameAt(results.value, "k", trash.value, "k");   // change 0
    auto k = v.openDirAt(trash.value, "k");
    v.unlinkAt(k.value, "out");                         // change 1
    assert(v.unflushedChanges == 2);
    auto image = testVfs();
    assert(v.buildCrashImage(*image, (size_t i) => i == 1));
    assert(image.exists("s/results/k") && !image.exists("s/results/k/out"),
        "a deletion can reach the disk before the rename it follows");
    // Flushing results/ and trash/ after the move, before deleting, rules it out.
    v.sync(results.value);
    v.sync(trash.value);
    assert(v.unflushedChanges == 1);
    image = testVfs();
    assert(v.buildCrashImage(*image, (size_t i) => i == 0));
    assert(!image.exists("s/results/k") && image.exists("s/trash/k"));
    foreach (h; [k.value, trash.value, results.value, s.value])
        v.close(h);
}

@("vfs.mem.VFM8.writesLandOnTheirOwnRanges")
@safe unittest
{
    // Two overwrites of different regions of a durable file: an image that
    // keeps only the later one has the earlier region's old bytes.
    auto v = testVfs();
    v.writeFile("s/f", cast(const(ubyte)[]) "aaaa");
    v.startCrashLog();
    auto s = v.openRootDir("s");
    auto f = v.openFileAt(s.value, "f", OpenMode.write, Sharing.init);
    v.write(f.value, cast(const(ubyte)[]) "bb");    // change 0, bytes 0..2
    v.write(f.value, cast(const(ubyte)[]) "cc");    // change 1, bytes 2..4
    assert(v.unflushedChanges == 2);
    auto image = testVfs();
    assert(v.buildCrashImage(*image, (size_t i) => i == 1));
    assert(image.contents("s/f") == cast(const(ubyte)[]) "aacc");
    image = testVfs();
    assert(v.buildCrashImage(*image, (size_t i) => i == 0));
    assert(image.contents("s/f") == cast(const(ubyte)[]) "bbaa");
    v.close(f.value);
    v.close(s.value);
}

@("vfs.mem.VFM8.fatePerWrite")
@safe unittest
{
    // Each unflushed write lands as its own fate says.
    auto v = testVfs();
    v.writeFile("s/f", null);
    v.startCrashLog();
    auto s = v.openRootDir("s");
    auto f = v.openFileAt(s.value, "f", OpenMode.write, Sharing.init);
    v.write(f.value, cast(const(ubyte)[]) "abcd");  // change 0, grows to 4
    v.write(f.value, cast(const(ubyte)[]) "efgh");  // change 1, grows to 8
    bool keepAll(size_t) @safe nothrow @nogc => true;
    WriteFate wholeThenZeros(size_t i) @safe nothrow @nogc
        => i == 0 ? WriteFate.whole : WriteFate.zeros;
    WriteFate cutThenWhole(size_t i) @safe nothrow @nogc
        => i == 0 ? WriteFate.cut : WriteFate.whole;
    auto image = testVfs();
    assert(v.buildCrashImage(*image, &keepAll, &wholeThenZeros));
    assert(image.contents("s/f") == cast(const(ubyte)[]) "abcd\0\0\0\0");
    image = testVfs();
    assert(v.buildCrashImage(*image, &keepAll, &cutThenWhole));
    assert(image.contents("s/f") == cast(const(ubyte)[]) "ab\0\0efgh");
    v.close(f.value);
    v.close(s.value);
}

@("vfs.mem.VFM8.overwriteKeepsTheSize")
@safe unittest
{
    // An overwrite inside the file sets no size: an image that keeps it
    // without an earlier append has the old size.
    auto v = testVfs();
    v.writeFile("s/f", cast(const(ubyte)[]) "aaaa");
    v.startCrashLog();
    auto s = v.openRootDir("s");
    auto a = v.openFileAt(s.value, "f", OpenMode.append, Sharing.init);
    auto w = v.openFileAt(s.value, "f", OpenMode.write, Sharing.init);
    v.write(a.value, cast(const(ubyte)[]) "bbbb"); // change 0, grows to 8
    v.write(w.value, cast(const(ubyte)[]) "X");    // change 1, byte 0
    auto image = testVfs();
    assert(v.buildCrashImage(*image, (size_t i) => i == 1));
    assert(image.contents("s/f") == cast(const(ubyte)[]) "Xaaa");
    image = testVfs();
    assert(v.buildCrashImage(*image, (size_t i) => true));
    assert(image.contents("s/f") == cast(const(ubyte)[]) "Xaaabbbb");
    v.close(w.value);
    v.close(a.value);
    v.close(s.value);
}

@("vfs.mem.VFM8.overwriteInsideALostAppend")
@safe unittest
{
    // An overwrite that changed no size, of bytes an earlier append added:
    // kept without the append, the file keeps its older length.
    auto v = testVfs();
    v.writeFile("s/f", cast(const(ubyte)[]) "aaaa");
    v.startCrashLog();
    auto s = v.openRootDir("s");
    auto a = v.openFileAt(s.value, "f", OpenMode.append, Sharing.init);
    auto w = v.openFileAt(s.value, "f", OpenMode.write, Sharing.init);
    v.write(a.value, cast(const(ubyte)[]) "bbbb");    // change 0, grows to 8
    v.write(w.value, cast(const(ubyte)[]) "XXXXXXY"); // change 1, inside 8
    auto image = testVfs();
    assert(v.buildCrashImage(*image, (size_t i) => i == 1));
    assert(image.contents("s/f") == cast(const(ubyte)[]) "XXXX");
    v.close(w.value);
    v.close(a.value);
    v.close(s.value);
}

@("vfs.mem.VFM8.keptChangeKeepsItsPredecessor")
@safe unittest
{
    // A no-replace rename onto a name an earlier change freed: no file
    // system keeps it without that change, so keeping it keeps that change
    // too, whole, rather than deleting what holds the name.
    auto v = testVfs();
    v.writeFile("r/K", cast(const(ubyte)[]) "A");
    v.writeFile("staging/B", cast(const(ubyte)[]) "B");
    v.mkdirs("trash");
    v.startCrashLog();
    auto r = v.openRootDir("r");
    auto t = v.openRootDir("trash");
    auto st = v.openRootDir("staging");
    assert(!v.renameAt(r.value, "K", t.value, "A").hasError);          // change 0
    assert(!v.renameNoReplaceAt(st.value, "B", r.value, "K").hasError); // change 1
    auto image = testVfs();
    assert(v.buildCrashImage(*image, (size_t i) => i == 1));
    assert(image.contents("r/K") == cast(const(ubyte)[]) "B");
    assert(image.contents("trash/A") == cast(const(ubyte)[]) "A");
    image = testVfs();
    assert(v.buildCrashImage(*image, (size_t i) => i == 0));
    assert(!image.exists("r/K") && image.contents("trash/A") == cast(const(ubyte)[]) "A");
    v.close(st.value);
    v.close(t.value);
    v.close(r.value);
}

@("vfs.mem.VFM8.unlinkNamesItsEntry")
@safe unittest
{
    // Moving B away from K, kept without the changes that put B there,
    // removes nothing else from K.
    auto v = testVfs();
    v.writeFile("r/K", cast(const(ubyte)[]) "A");
    v.startCrashLog();
    assert(v.rename("r/K", "r/asideA"));
    v.writeFile("r/K", cast(const(ubyte)[]) "B");
    assert(v.rename("r/K", "r/asideB"));
    const last = v.unflushedChanges - 1; // the second rename
    auto image = testVfs();
    assert(v.buildCrashImage(*image, (size_t i) => i == last));
    assert(image.contents("r/K") == cast(const(ubyte)[]) "A");
}

@("vfs.mem.VFM8.recoveredImageLogsAgain")
@safe unittest
{
    // A crash image can log its own changes and crash again: the entries it
    // creates do not take the serials of those it recovered.
    auto v = testVfs();
    v.writeFile("s/a", cast(const(ubyte)[]) "AAAA");
    v.startCrashLog();
    auto image = testVfs();
    assert(v.buildCrashImage(*image, (size_t i) => false));
    image.startCrashLog();
    auto s = image.openRootDir("s");
    auto b = image.openFileAt(s.value, "b", OpenMode.createNew, Sharing.init);
    image.write(b.value, cast(const(ubyte)[]) "BBBB");
    assert(!image.sync(b.value).hasError);
    assert(!image.sync(s.value).hasError);
    auto second = testVfs();
    assert(image.buildCrashImage(*second, (size_t i) => false));
    assert(second.contents("s/a") == cast(const(ubyte)[]) "AAAA");
    assert(second.contents("s/b") == cast(const(ubyte)[]) "BBBB");
    image.close(b.value);
    image.close(s.value);
}

@("vfs.mem.VFM8.createdExecutable")
@safe unittest
{
    // A file created executable is executable in every image that has it.
    auto v = testVfs();
    v.mkdirs("s");
    v.startCrashLog();
    auto s = v.openRootDir("s");
    const mode = OpenMode(Access.write, Disposition.createNew, executable: true);
    auto t = v.openFileAt(s.value, "tool", mode, Sharing.init);
    assert(!v.sync(t.value).hasError);
    assert(!v.sync(s.value).hasError);
    v.writeFile("s/script", null, executable: true);
    auto image = testVfs();
    assert(v.buildCrashImage(*image, (size_t i) => true));
    auto is_ = image.openRootDir("s");
    assert(image.statAt(is_.value, "tool", StatMask.basic).value.executable);
    assert(image.statAt(is_.value, "script", StatMask.basic).value.executable);
    image.close(is_.value);
    v.close(t.value);
    v.close(s.value);
}

@("vfs.mem.VFM9.scriptedFailures")
@safe unittest
{
    auto v = testVfs();
    v.writeFile("d/a", null);
    v.writeFile("d/b", null);
    auto d = v.openRootDir("d");
    // The second unlink of an entry named "b" fails with EIO; others pass.
    assert(v.injectFault(Fault(OpKind.unlinkAt, "b", skip: 1, kind: ErrorKind.other, code: 5)));
    assert(!v.unlinkAt(d.value, "a").hasError);
    v.writeFile("d/a", null);
    auto first = v.unlinkAt(d.value, "b");
    assert(!first.hasError);
    v.writeFile("d/b", null);
    auto second = v.unlinkAt(d.value, "b");
    assert(second.hasError && second.error.code == 5 && second.error.op == OpKind.unlinkAt);
    assert(v.exists("d/b"), "a failed call changes nothing");
    assert(!v.unlinkAt(d.value, "b").hasError, "one failure, then calls pass");
    // A fault on a handle call matches the name of the entry the handle names.
    v.writeFile("d/c", null);
    auto c = v.openFileAt(d.value, "c", OpenMode.write, Sharing.init);
    assert(v.injectFault(Fault(OpKind.fsync, "c", kind: ErrorKind.other, code: 5)));
    assert(v.sync(c.value).hasError);
    v.clearFaults();
    assert(!v.sync(c.value).hasError);
    v.close(c.value);
    v.close(d.value);
}

@("vfs.mem.VFM9.shortWrite")
@safe unittest
{
    auto v = testVfs();
    v.writeFile("d/f", null);
    auto d = v.openRootDir("d");
    auto f = v.openFileAt(d.value, "f", OpenMode.write, Sharing.init);
    assert(v.injectFault(Fault(OpKind.write, "f", shortTo: 2)));
    auto n = v.write(f.value, cast(const(ubyte)[]) "abcd");
    assert(!n.hasError && n.value == 2);
    assert(v.contents("d/f") == cast(const(ubyte)[]) "ab");
    v.close(f.value);
    v.close(d.value);
}

@("vfs.mem.VFM9.failedFlushLosesItsWrites")
@safe unittest
{
    // A flush that fails loses the writes it carried for good: a later
    // flush succeeds, as the kernel's can, and still no crash image has them.
    auto v = testVfs();
    v.writeFile("d/f", null);
    v.startCrashLog();
    auto d = v.openRootDir("d");
    auto f = v.openFileAt(d.value, "f", OpenMode.write, Sharing.init);
    v.write(f.value, cast(const(ubyte)[]) "abcd");
    assert(v.injectFault(Fault(OpKind.fsync, "f", kind: ErrorKind.other, code: 5, loseWrites: true)));
    assert(v.sync(f.value).hasError);
    assert(!v.sync(f.value).hasError);
    bool keepAll(size_t) @safe nothrow @nogc => true;
    auto image = testVfs();
    assert(v.buildCrashImage(*image, &keepAll));
    assert(image.contents("d/f").length == 0);
    // A write after the failure is carried by the next flush as usual.
    v.write(f.value, cast(const(ubyte)[]) "ef");
    v.sync(f.value);
    bool keepNone(size_t) @safe nothrow @nogc => false;
    image = testVfs();
    assert(v.buildCrashImage(*image, &keepNone));
    assert(image.contents("d/f") == cast(const(ubyte)[]) "\0\0\0\0ef");
    v.close(f.value);
    v.close(d.value);
}

@("vfs.mem.VFM9.refusedChanges")
@safe unittest
{
    // A file system that has aborted its journal: every change fails with
    // EROFS and changes nothing; reading, listing, locking and closing work.
    auto v = testVfs();
    v.writeFile("d/f", cast(const(ubyte)[]) "ab");
    v.mkdirs("d/e");
    auto d = v.openRootDir("d");
    auto f = v.openFileAt(d.value, "f", OpenMode.readWrite, Sharing.init);
    v.refuseChanges(true);
    static bool refused(E)(E r) => r.hasError && r.error.code == 30;
    assert(refused(v.openFileAt(d.value, "g", OpenMode.createNew, Sharing.init)));
    assert(refused(v.openFileAt(d.value, "f", OpenMode.createOrTruncate, Sharing.init)));
    assert(refused(v.mkdirAt(d.value, "n", Sharing.init)));
    assert(refused(v.symlinkAt(d.value, "l", "f")));
    assert(refused(v.unlinkAt(d.value, "f")));
    assert(refused(v.rmdirAt(d.value, "e")));
    assert(refused(v.renameAt(d.value, "f", d.value, "h")));
    assert(refused(v.renameNoReplaceAt(d.value, "f", d.value, "h")));
    assert(refused(v.setPermissions(f.value, 420 /* 0644 */)));
    assert(refused(v.write(f.value, cast(const(ubyte)[]) "x")));
    assert(refused(v.sync(f.value)));
    assert(refused(v.sync(d.value)));
    assert(v.contents("d/f") == cast(const(ubyte)[]) "ab");
    assert(v.exists("d/e") && !v.exists("d/g") && !v.exists("d/h"));
    auto again = v.openFileAt(d.value, "f", OpenMode.read, Sharing.init);
    assert(!again.hasError);
    assert(!v.lockFile(again.value, LockKind.exclusive, false).hasError);
    assert(!v.unlockFile(again.value).hasError);
    assert(!v.close(again.value).hasError);
    v.refuseChanges(false);
    assert(!v.unlinkAt(d.value, "f").hasError);
    v.close(f.value);
    v.close(d.value);
}

@("vfs.mem.VFM9.refusalComesFirst")
@safe unittest
{
    // Refusal applies to the tree edits a hook uses to act out another
    // participant, and comes before an armed fault, which then neither
    // fails the call nor loses its writes.
    auto v = testVfs();
    v.writeFile("d/f", null);
    v.startCrashLog();
    auto d = v.openRootDir("d");
    auto f = v.openFileAt(d.value, "f", OpenMode.write, Sharing.init);
    v.write(f.value, cast(const(ubyte)[]) "ab");
    assert(v.injectFault(Fault(OpKind.fsync, "f", kind: ErrorKind.other, code: 5, loseWrites: true)));
    v.refuseChanges(true);
    assert(!v.writeFile("d/g", null));
    assert(!v.rename("d/f", "d/h"));
    assert(!v.remove("d/f"));
    assert(!v.mkdirs("d/n"));
    assert(!v.symlink("d/l", "f"));
    assert(v.exists("d/f") && !v.exists("d/g") && !v.exists("d/n") && !v.exists("d/l"));
    const r = v.sync(f.value);
    assert(r.hasError && r.error.code == 30);
    v.refuseChanges(false);
    v.clearFaults();
    assert(!v.sync(f.value).hasError);
    auto image = testVfs();
    assert(v.buildCrashImage(*image, (size_t i) => false));
    assert(image.contents("d/f") == cast(const(ubyte)[]) "ab");
    v.close(f.value);
    v.close(d.value);
}

@("vfs.mem.VFM8.durableLinkKeepsTheRemovalBeforeIt")
@safe unittest
{
    // A no-replace rename made durable by a flush of its source directory
    // needs the earlier removal that freed its destination: a journalling
    // file system commits that removal first. The image without unflushed
    // changes builds, with the removal in it.
    auto v = testVfs();
    v.writeFile("r/K", cast(const(ubyte)[]) "A");
    v.writeFile("staging/B", cast(const(ubyte)[]) "B");
    v.startCrashLog();
    auto r = v.openRootDir("r");
    auto st = v.openRootDir("staging");
    assert(!v.unlinkAt(r.value, "K").hasError);                         // change 0
    assert(!v.renameNoReplaceAt(st.value, "B", r.value, "K").hasError); // change 1
    assert(!v.sync(st.value).hasError);
    auto image = testVfs();
    assert(v.buildCrashImage(*image, (size_t i) => false));
    assert(image.contents("r/K") == cast(const(ubyte)[]) "B");
    v.close(st.value);
    v.close(r.value);
}

@("vfs.mem.VFM8.durableLinkReplaysTheWholeRenameBeforeIt")
@safe unittest
{
    // When the change that freed a durable link's name was a rename, the
    // image keeps that whole rename: the entry it moved is at its new name,
    // not gone.
    auto v = testVfs();
    v.writeFile("r/K", cast(const(ubyte)[]) "A");
    v.writeFile("staging/B", cast(const(ubyte)[]) "B");
    assert(v.mkdirs("trash"));
    v.startCrashLog();
    auto r = v.openRootDir("r");
    auto st = v.openRootDir("staging");
    auto t = v.openRootDir("trash");
    assert(!v.renameAt(r.value, "K", t.value, "A").hasError);           // change 0
    assert(!v.renameNoReplaceAt(st.value, "B", r.value, "K").hasError); // change 1
    assert(!v.sync(st.value).hasError);
    auto image = testVfs();
    assert(v.buildCrashImage(*image, (size_t i) => false));
    assert(image.contents("r/K") == cast(const(ubyte)[]) "B");
    assert(image.contents("trash/A") == cast(const(ubyte)[]) "A");
    foreach (h; [t.value, st.value, r.value])
        v.close(h);
}

@("vfs.mem.VFM8.imageHoldsOnlyWhatItKeeps")
@safe unittest
{
    // An entry created and removed again many times takes no slot of the
    // image for each time: a target as large as the live tree suffices,
    // whether the changes were flushed or dropped.
    auto v = testVfs(8);
    assert(v.mkdirs("d"));
    v.startCrashLog();
    auto d = v.openRootDir("d");
    foreach (_; 0 .. 20)
    {
        auto f = v.openFileAt(d.value, "tmp", OpenMode(Access.write, Disposition.createNew), Sharing.init);
        assert(!f.hasError);
        v.close(f.value);
        assert(!v.unlinkAt(d.value, "tmp").hasError);
    }
    auto image = testVfs(8);
    assert(v.buildCrashImage(*image, (size_t i) => false));
    assert(image.exists("d") && !image.exists("d/tmp"));
    assert(!v.sync(d.value).hasError);
    image = testVfs(8);
    assert(v.buildCrashImage(*image, (size_t i) => false));
    assert(image.exists("d") && !image.exists("d/tmp"));
    v.close(d.value);
}

@("vfs.mem.VFM8.removedDirectoryKeepsWhatLeftIt")
@safe unittest
{
    // A durable removal of a directory needs the earlier changes that
    // emptied it, as `rmdir` refuses a directory with entries: the image keeps
    // the rename that moved its last entry out, so that entry survives.
    auto v = testVfs();
    v.writeFile("stage/D/A", cast(const(ubyte)[]) "A");
    assert(v.mkdirs("safe"));
    v.startCrashLog();
    auto st = v.openRootDir("stage");
    auto d = v.openRootDir("stage/D");
    auto s = v.openRootDir("safe");
    assert(!v.renameAt(d.value, "A", s.value, "A").hasError); // change 0
    v.close(d.value);
    assert(!v.rmdirAt(st.value, "D").hasError);                // change 1
    assert(!v.sync(st.value).hasError);
    auto image = testVfs();
    assert(v.buildCrashImage(*image, (size_t i) => false));
    assert(!image.exists("stage/D"));
    assert(image.contents("safe/A") == cast(const(ubyte)[]) "A");
    v.close(s.value);
    v.close(st.value);
}

@("vfs.mem.VFM8.flushedContentsWithoutANameTakeNoNode")
@safe unittest
{
    // A file whose contents were flushed but whose name never was is not in
    // the image, and takes no node of it.
    auto v = testVfs(8);
    assert(v.mkdirs("d"));
    v.startCrashLog();
    auto d = v.openRootDir("d");
    foreach (_; 0 .. 20)
    {
        auto f = v.openFileAt(d.value, "tmp", OpenMode(Access.write, Disposition.createNew), Sharing.init);
        assert(!f.hasError);
        assert(!v.write(f.value, cast(const(ubyte)[]) "x").hasError);
        assert(!v.sync(f.value).hasError);
        v.close(f.value);
        assert(!v.unlinkAt(d.value, "tmp").hasError);
    }
    auto image = testVfs(8);
    assert(v.buildCrashImage(*image, (size_t i) => false));
    assert(image.exists("d") && !image.exists("d/tmp"));
    v.close(d.value);
}

@("vfs.mem.VFM8.durableMoveKeepsItsDestination")
@safe unittest
{
    // A durable rename into a directory whose own entry was not flushed
    // needs that entry, as a journal commits the directory's creation first:
    // the entry it moved is reachable at its new name.
    auto v = testVfs();
    v.writeFile("stage/A", cast(const(ubyte)[]) "A");
    assert(v.mkdirs("dest"));
    v.startCrashLog();
    auto st = v.openRootDir("stage");
    auto dest = v.openRootDir("dest");
    assert(!v.mkdirAt(dest.value, "D", Sharing.init).hasError);       // change 0
    auto d = v.openRootDir("dest/D");
    assert(!v.renameAt(st.value, "A", d.value, "A").hasError);        // change 1
    assert(!v.sync(st.value).hasError);
    auto image = testVfs();
    assert(v.buildCrashImage(*image, (size_t i) => false));
    assert(image.contents("dest/D/A") == cast(const(ubyte)[]) "A");
    foreach (h; [d.value, dest.value, st.value])
        v.close(h);
}

@("vfs.mem.VFM8.durableMoveKeepsTheMoveThatBrokeACycle")
@safe unittest
{
    // `P/A/B` moves to `Q/B`, then `P/A` moves beneath it; only `P/` is
    // flushed. The second move needs the first, or `A` would land beneath
    // itself: the image keeps both.
    auto v = testVfs();
    assert(v.mkdirs("P/A/B"));
    assert(v.mkdirs("Q"));
    v.startCrashLog();
    auto p = v.openRootDir("P");
    auto pa = v.openRootDir("P/A");
    auto q = v.openRootDir("Q");
    assert(!v.renameAt(pa.value, "B", q.value, "B").hasError);  // change 0
    auto qb = v.openRootDir("Q/B");
    assert(!v.renameAt(p.value, "A", qb.value, "A").hasError);  // change 1
    assert(!v.sync(p.value).hasError);
    auto image = testVfs();
    assert(v.buildCrashImage(*image, (size_t i) => false));
    assert(image.exists("Q/B/A") && !image.exists("P/A"));
    foreach (h; [qb.value, q.value, pa.value, p.value])
        v.close(h);
}

@("vfs.mem.VFM8.unreachableDirectoriesTakeNoNode")
@safe unittest
{
    // A directory made, given a flushed entry, emptied and removed again,
    // over and over, its own entry never flushed: the image has none of them
    // (a new directory's entry is durable only once its parent is flushed),
    // and they take none of its nodes.
    auto v = testVfs(8);
    assert(v.mkdirs("d"));
    v.startCrashLog();
    auto d = v.openRootDir("d");
    foreach (_; 0 .. 20)
    {
        assert(!v.mkdirAt(d.value, "T", Sharing.init).hasError);
        auto t = v.openRootDir("d/T");
        auto x = v.openFileAt(t.value, "x", OpenMode(Access.write, Disposition.createNew), Sharing.init);
        assert(!x.hasError);
        v.close(x.value);
        assert(!v.sync(t.value).hasError);
        assert(!v.unlinkAt(t.value, "x").hasError);
        v.close(t.value);
        assert(!v.rmdirAt(d.value, "T").hasError);
    }
    auto image = testVfs(8);
    assert(v.buildCrashImage(*image, (size_t i) => false));
    assert(image.exists("d") && !image.exists("d/T"));
    v.close(d.value);
}

@("vfs.mem.VFM8.keptMoveKeepsItsDestination")
@safe unittest
{
    // A rename kept by choice, not flushed, into a directory whose creation
    // was not kept: the entry keeps a name (A7), so the image keeps the
    // directory too.
    auto v = testVfs();
    v.writeFile("stage/A", cast(const(ubyte)[]) "A");
    assert(v.mkdirs("dest"));
    v.startCrashLog();
    auto st = v.openRootDir("stage");
    auto dest = v.openRootDir("dest");
    assert(!v.mkdirAt(dest.value, "D", Sharing.init).hasError);  // change 0
    auto d = v.openRootDir("dest/D");
    assert(!v.renameAt(st.value, "A", d.value, "A").hasError);   // change 1
    auto image = testVfs();
    assert(v.buildCrashImage(*image, (size_t i) => i == 1));
    assert(!image.exists("stage/A") && image.contents("dest/D/A") == cast(const(ubyte)[]) "A");
    foreach (h; [d.value, dest.value, st.value])
        v.close(h);
}

@("vfs.mem.VFM8.durableMoveKeepsEveryMissingAncestor")
@safe unittest
{
    // Two directories made in separate changes, neither flushed, then a
    // durable rename beneath both: the image keeps both.
    auto v = testVfs();
    v.writeFile("stage/A", cast(const(ubyte)[]) "A");
    assert(v.mkdirs("dest"));
    v.startCrashLog();
    auto st = v.openRootDir("stage");
    auto dest = v.openRootDir("dest");
    assert(!v.mkdirAt(dest.value, "U", Sharing.init).hasError);
    auto u = v.openRootDir("dest/U");
    assert(!v.mkdirAt(u.value, "V", Sharing.init).hasError);
    auto w = v.openRootDir("dest/U/V");
    assert(!v.renameAt(st.value, "A", w.value, "A").hasError);
    assert(!v.sync(st.value).hasError);
    auto image = testVfs();
    assert(v.buildCrashImage(*image, (size_t i) => false));
    assert(image.contents("dest/U/V/A") == cast(const(ubyte)[]) "A");
    foreach (h; [w.value, u.value, dest.value, st.value])
        v.close(h);
}

@("vfs.mem.VFM8.keptMovesIntoUnreachableDirectoriesTakeNoNode")
@safe unittest
{
    // Repeatedly: make `d/T` and `T/x`, flush `T`, move `T` into `d/U`
    // (itself never flushed), then empty and remove it; keep only the
    // moves. The image stays within a target as small as the live tree.
    auto v = testVfs(10);
    assert(v.mkdirs("d"));
    v.startCrashLog();
    auto d = v.openRootDir("d");
    assert(!v.mkdirAt(d.value, "U", Sharing.init).hasError);
    auto u = v.openRootDir("d/U");
    bool[128] moves;
    foreach (_; 0 .. 12)
    {
        assert(!v.mkdirAt(d.value, "T", Sharing.init).hasError);
        auto t = v.openRootDir("d/T");
        auto x = v.openFileAt(t.value, "x", OpenMode(Access.write, Disposition.createNew), Sharing.init);
        assert(!x.hasError);
        v.close(x.value);
        assert(!v.sync(t.value).hasError);
        v.close(t.value);
        moves[v.unflushedChanges] = true;
        assert(!v.renameAt(d.value, "T", u.value, "T").hasError);
        auto ut = v.openRootDir("d/U/T");
        assert(!v.unlinkAt(ut.value, "x").hasError);
        v.close(ut.value);
        assert(!v.rmdirAt(u.value, "T").hasError);
    }
    auto image = testVfs(10);
    assert(v.buildCrashImage(*image, (size_t i) => i < moves.length && moves[i]));
    v.close(u.value);
    v.close(d.value);
}

@("vfs.mem.VFM8.choicesAreMadeOnce")
@safe unittest
{
    // `keep` and `fate` are asked once per unflushed change, even when
    // replay starts again to keep a change a durable one needs.
    auto v = testVfs();
    v.writeFile("stage/A", cast(const(ubyte)[]) "A");
    assert(v.mkdirs("dest"));
    v.startCrashLog();
    auto st = v.openRootDir("stage");
    auto dest = v.openRootDir("dest");
    assert(!v.mkdirAt(dest.value, "D", Sharing.init).hasError);  // change 0
    auto d = v.openRootDir("dest/D");
    assert(!v.renameAt(st.value, "A", d.value, "A").hasError);   // durable below
    assert(!v.sync(st.value).hasError);
    assert(v.unflushedChanges == 1);
    size_t keeps, fates;
    bool keepCounted(size_t) @safe nothrow @nogc { ++keeps; return false; }
    WriteFate fateCounted(size_t) @safe nothrow @nogc { ++fates; return WriteFate.whole; }
    auto image = testVfs();
    assert(v.buildCrashImage(*image, &keepCounted, &fateCounted));
    assert(keeps == 1 && fates == 1);
    foreach (h; [d.value, dest.value, st.value])
        v.close(h);
}

@("vfs.mem.VFM8.exhaustedTargetIsReported")
@safe unittest
{
    // A target too small for the image is refused, and says so, rather than
    // failing an assertion.
    auto v = testVfs();
    v.startCrashLog();
    v.writeFile("a/b/c", cast(const(ubyte)[]) "c");
    auto image = testVfs(2);
    assert(!v.buildCrashImage(*image, (size_t i) => true));
    assert(v.crashImageRefusal == CrashImageRefusal.arena);
    image = testVfs();
    assert(v.buildCrashImage(*image, (size_t i) => true));
    assert(v.crashImageRefusal == CrashImageRefusal.none);
}

@("vfs.mem.VFM8.appendsTakeLinearBytes")
@safe unittest
{
    // Two hundred appends to one file land within bytes proportional to the
    // file, not to the sum of its lengths over time.
    auto v = testVfs(16, 1 << 16);
    assert(v.mkdirs("d"));
    v.startCrashLog();
    auto d = v.openRootDir("d");
    auto f = v.openFileAt(d.value, "log", OpenMode(Access.write, Disposition.createNew), Sharing.init);
    assert(!f.hasError);
    foreach (_; 0 .. 200)
        assert(!v.write(f.value, cast(const(ubyte)[]) "0123456789012345678901234567890123456789").hasError);
    assert(!v.sync(f.value).hasError);
    assert(!v.sync(d.value).hasError);
    auto image = testVfs(16, 1 << 16);
    assert(v.buildCrashImage(*image, (size_t i) => false));
    assert(image.contents("d/log").length == 8000);
    v.close(f.value);
    v.close(d.value);
}

@("vfs.mem.VFM8.symlinkIsOneChange")
@safe unittest
{
    // A symbolic link and its target are one change: no image holds the link
    // without its target.
    auto v = testVfs();
    assert(v.mkdirs("d"));
    v.startCrashLog();
    auto d = v.openRootDir("d");
    assert(!v.symlinkAt(d.value, "l", "there").hasError);
    assert(v.unflushedChanges == 1);
    auto image = testVfs();
    assert(v.buildCrashImage(*image, (size_t i) => true));
    auto id = image.openRootDir("d");
    char[16] buffer;
    const n = image.readlinkAt(id.value, "l", buffer[]);
    assert(!n.hasError && buffer[0 .. n.value] == "there");
    image.close(id.value);
    v.close(d.value);
}

@("vfs.mem.VFM8.durableRenameKeepsTheLinksTarget")
@safe unittest
{
    // Review 16, finding 2: `stage/l` made as a link to `there`, renamed to
    // `dest/l`, and only `dest/` flushed. The rename is durable; the image
    // that keeps nothing else still has the link's target, which is part of
    // the link's creation.
    auto v = testVfs();
    assert(v.mkdirs("stage") && v.mkdirs("dest"));
    v.startCrashLog();
    auto stage = v.openRootDir("stage");
    auto dest = v.openRootDir("dest");
    assert(!v.symlinkAt(stage.value, "l", "there").hasError);
    assert(!v.renameAt(stage.value, "l", dest.value, "l").hasError);
    assert(!v.sync(dest.value).hasError);
    bool keepNone(size_t) @safe nothrow @nogc => false;
    auto image = testVfs();
    assert(v.buildCrashImage(*image, &keepNone));
    auto id = image.openRootDir("dest");
    char[16] buffer;
    const n = image.readlinkAt(id.value, "l", buffer[]);
    assert(!n.hasError && buffer[0 .. n.value] == "there", "the link came back without its target");
    image.close(id.value);
    v.close(stage.value);
    v.close(dest.value);
}

@("vfs.mem.VFM8.removalUnderAMissingParentKeepsItsLinks")
@safe unittest
{
    // Review 16, finding 3: durable `P/x`; `P/U` made, `P/x` renamed to
    // `P/U/y`, `P/U/y` removed, in separate calls. An image that keeps only
    // the removal keeps what put the entry at `U/y`: the rename and the
    // mkdir. The entry is gone under every name.
    auto v = testVfs();
    v.writeFile("P/x", cast(const(ubyte)[]) "1");
    v.startCrashLog();
    auto p = v.openRootDir("P");
    assert(!v.mkdirAt(p.value, "U", Sharing.init).hasError);
    auto u = v.openDirAt(p.value, "U");
    assert(!v.renameAt(p.value, "x", u.value, "y").hasError);
    assert(!v.unlinkAt(u.value, "y").hasError);
    const removal = v.unflushedChanges - 1;
    auto image = testVfs();
    assert(v.buildCrashImage(*image, (size_t i) => i == removal), "the image with the removal was refused");
    assert(!image.exists("P/x") && !image.exists("P/U/y"), "the removal did not happen");
    v.close(u.value);
    v.close(p.value);
}

@("vfs.mem.VFM8.removalKeepsTheRenameThatNamedIt")
@safe unittest
{
    // `e/x` renamed to `e/y`, `e/y` removed, then `e` removed, with only its
    // parent flushed: the removal of `e` needs `e/y`'s removal, which needs
    // the rename that put the entry at `y`. Every image builds.
    auto v = testVfs();
    v.writeFile("P/e/x", cast(const(ubyte)[]) "1");
    v.startCrashLog();
    auto p = v.openRootDir("P");
    auto e = v.openDirAt(p.value, "e");
    assert(!v.renameAt(e.value, "x", e.value, "y").hasError); // change 0
    assert(!v.unlinkAt(e.value, "y").hasError);              // change 1
    v.close(e.value);
    assert(!v.rmdirAt(p.value, "e").hasError);
    assert(!v.sync(p.value).hasError);
    auto image = testVfs();
    assert(v.buildCrashImage(*image, (size_t i) => false));
    assert(!image.exists("P/e"));
    foreach (k; 0 .. 2)
    {
        image = testVfs();
        assert(v.buildCrashImage(*image, (size_t i) => i == k));
    }
    image = testVfs();
    assert(v.buildCrashImage(*image, (size_t i) => i == 0));
    assert(!image.exists("P/e"));
    v.close(p.value);
}

@("vfs.mem.VFM9.refusedCreateWithReadAccess")
@safe unittest
{
    // A creating or truncating open is a change whatever its access.
    auto v = testVfs();
    v.writeFile("d/f", cast(const(ubyte)[]) "ab");
    auto d = v.openRootDir("d");
    v.refuseChanges(true);
    const made = v.openFileAt(d.value, "g", OpenMode(Access.read, Disposition.createNew), Sharing.init);
    assert(made.hasError && made.error.code == 30);
    const cut = v.openFileAt(d.value, "f", OpenMode(Access.read, Disposition.createOrTruncate), Sharing.init);
    assert(cut.hasError && cut.error.code == 30);
    assert(!v.exists("d/g") && v.contents("d/f") == cast(const(ubyte)[]) "ab");
    v.refuseChanges(false);
    v.close(d.value);
}

@("vfs.mem.VFM7.processesForkAndExit")
@safe unittest
{
    auto v = testVfs();
    v.writeFile("d/owner", null);
    auto d = v.openRootDir("d");
    // A process of its own opens and locks the owner file.
    const parent = v.newProcess();
    v.process = parent;
    auto own = v.openFileAt(d.value, "owner", OpenMode.read, Sharing.init);
    assert(!v.lockFile(own.value, LockKind.exclusive, false).hasError);
    v.process = 0;
    auto probe = v.openFileAt(d.value, "owner", OpenMode.read, Sharing.init);
    assert(v.lockFile(probe.value, LockKind.shared_, false).error.kind == ErrorKind.wouldBlock);

    // A fork shares the open file: the lock lives while either process does.
    const child = v.fork(parent);
    const inherited = v.inherited(own.value, child);
    assert(inherited != own.value);
    v.exit(parent);
    assert(v.lockFile(probe.value, LockKind.shared_, false).error.kind == ErrorKind.wouldBlock,
        "a child forked without exec keeps the lock");
    v.exit(child);
    assert(!v.lockFile(probe.value, LockKind.shared_, false).hasError);
    assert(!v.unlockFile(probe.value).hasError);

    // An unlock through the child's copy drops the parent's lock too.
    const p2 = v.newProcess();
    v.process = p2;
    auto own2 = v.openFileAt(d.value, "owner", OpenMode.read, Sharing.init);
    assert(!v.lockFile(own2.value, LockKind.exclusive, false).hasError);
    const c2 = v.fork(p2);
    assert(!v.unlockFile(v.inherited(own2.value, c2)).hasError);
    v.process = 0;
    assert(!v.lockFile(probe.value, LockKind.shared_, false).hasError);
    v.exit(c2);
    v.exit(p2);

    v.close(probe.value);
    v.close(d.value);
    assert(v.openHandles == 0);
}

@("vfs.mem.VFB11.fileSystemIdentity")
@safe unittest
{
    import sparkles.base.vfs.concept : hasFsInfo;

    static assert(hasFsInfo!MemVfs);
    auto v = testVfs();
    v.mkdirs("a/b");
    v.mkdirs("m/n");
    v.writeFile("m/f", null);
    v.writeFile("a/lock", null);
    assert(v.mount("m", FsType.xfs));
    // A file can be a mount point too, as a bind mount of one file makes it.
    assert(v.mount("a/lock"));

    auto root = v.openRootDir(".");
    auto a = v.openDirAt(root.value, "a");
    auto b = v.openDirAt(a.value, "b");
    auto m = v.openDirAt(root.value, "m");
    auto n = v.openDirAt(m.value, "n");
    auto f = v.openFileAt(m.value, "f", OpenMode.read, Sharing.init);
    auto lock = v.openFileAt(a.value, "lock", OpenMode.read, Sharing.init);

    // The backend's own root is a mount of `tmpfs`, as memory is.
    auto info = v.fsInfo(root.value).value;
    assert(info.type == FsType.tmpfs && info.mountRoot && info.mountRootKnown);
    info = v.fsInfo(b.value).value;
    assert(info.type == FsType.tmpfs && !info.mountRoot && info.mountRootKnown);
    info = v.fsInfo(m.value).value;
    assert(info.type == FsType.xfs && info.mountRoot);
    info = v.fsInfo(n.value).value;
    assert(info.type == FsType.xfs && !info.mountRoot);
    info = v.fsInfo(f.value).value;
    assert(info.type == FsType.xfs && !info.mountRoot);
    info = v.fsInfo(lock.value).value;
    assert(info.type == FsType.tmpfs && info.mountRoot);

    foreach (h; [lock.value, f.value, n.value, m.value, b.value, a.value, root.value])
        v.close(h);
    assert(v.openHandles == 0);
}

@("vfs.mem.listingReportsEveryEntryPresentThroughout")
@safe unittest
{
    // VFO7: an entry present from before a listing opened until after it
    // ended is reported, whatever else is created or removed meanwhile, the
    // entry just reported included.
    foreach (victim; 0 .. 5)
    foreach (addFirst; [true, false])
    {
        auto v = testVfs();
        static immutable names = ["d/a", "d/b", "d/c", "d/e", "d/f"];
        foreach (name; names)
            v.writeFile(name, null);
        auto d = v.openRootDir("d");
        auto l = v.openListing(d.value);
        char[16] buf;
        size_t len;
        EntryKind kind;
        uint[char] seen;
        size_t step;
        while (v.nextEntry(l.value, buf[], len, kind).value)
        {
            ++seen.require(buf[0], 0);
            if (step++ == victim)
            {
                // Remove the entry just reported and add one; added second,
                // the new entry reuses the removed one's node.
                const char[3] path = ['d', '/', buf[0]];
                if (addFirst)
                    v.writeFile("d/z", null);
                assert(v.remove(path[]));
                if (!addFirst)
                    v.writeFile("d/z", null);
            }
        }
        v.closeListing(l.value);
        v.close(d.value);
        // Every name stayed throughout but the one removed after it was
        // reported; each is reported once.
        foreach (name; names)
            assert(seen.get(name[2], 0) == 1, "a listing skipped or repeated an entry");
    }
}

@("vfs.mem.movedDirectoryKeepsItsHandle")
@safe unittest
{
    auto v = testVfs();
    v.mkdirs("r/a");
    auto r = v.openRootDir("r");
    assert(v.rename("r", "elsewhere/r"));
    assert(!v.openDirAt(r.value, "a").hasError); // R7: the handle names the node
}

@("vfs.mem.removedDirectoryTakesNoEntries")
@safe unittest
{
    // As on Linux: nothing can be created in, or renamed into, a directory
    // that has been removed, through a handle still open on it (ENOENT).
    auto v = testVfs();
    v.mkdirs("leases/k");
    v.writeFile("s/x", null);
    auto leases = v.openRootDir("leases");
    auto k = v.openRootDir("leases/k");
    auto s = v.openRootDir("s");
    assert(!v.rmdirAt(leases.value, "k").hasError);
    const made = v.openFileAt(k.value, "lease", OpenMode.createNew, Sharing.init);
    assert(made.hasError && made.error.kind == ErrorKind.notFound);
    assert(v.mkdirAt(k.value, "d", Sharing.init).error.kind == ErrorKind.notFound);
    assert(v.symlinkAt(k.value, "l", "x").error.kind == ErrorKind.notFound);
    assert(v.renameAt(s.value, "x", k.value, "x").error.kind == ErrorKind.notFound);
    assert(v.renameNoReplaceAt(s.value, "x", k.value, "x").error.kind == ErrorKind.notFound);
    assert(v.exists("s/x"));
    v.close(s.value);
    v.close(k.value);
    v.close(leases.value);
}

@("vfs.mem.unlinkedFileKeepsItsDevice")
@safe unittest
{
    // A5: an open file keeps its device after its name is removed.
    auto v = testVfs();
    v.writeFile("m/f", null);
    assert(v.mount("m"));
    auto m = v.openRootDir("m");
    auto f = v.openFileAt(m.value, "f", OpenMode.read, Sharing.init);
    const device = v.fstat(f.value, StatMask.basic).value.device;
    assert(device != 1);
    assert(!v.unlinkAt(m.value, "f").hasError);
    assert(v.fstat(f.value, StatMask.basic).value.device == device);
    v.close(f.value);
    v.close(m.value);
}

@("vfs.mem.arena")
@safe unittest
{
    auto v = testVfs(3);
    auto root = v.openRootDir("");
    assert(!v.mkdirAt(root.value, "a", Sharing.init).hasError);
    assert(!v.mkdirAt(root.value, "b", Sharing.init).hasError);
    const before = v.liveNodes;
    auto full = v.mkdirAt(root.value, "c", Sharing.init);
    assert(full.error.kind == ErrorKind.other && full.error.context == "arena exhausted");
    assert(v.liveNodes == before && !v.exists("c"));
}

@("vfs.mem.hook")
@safe unittest
{
    auto v = testVfs();
    v.mkdirs("a/b");
    auto root = v.openRootDir("");
    v.resetCounts();
    size_t fired = size_t.max;
    v.hook = (size_t index, ref MemVfs fs) @safe nothrow @nogc {
        if (index == 1)
        {
            fired = index;
            fs.remove("a/b");
            fs.symlink("a/b", "/");
        }
    };
    auto a = v.openDirAt(root.value, "a");
    auto b = v.openDirAt(a.value, "b");
    assert(fired == 1);
    assert(b.error.kind == ErrorKind.symlinkRefused);
}

@("vfs.mem.mount")
@safe unittest
{
    auto v = testVfs();
    v.mkdirs("a/m/x");
    assert(v.mount("a/m"));
    auto root = v.openRootDir("a");
    const outer = v.statAt(root.value, "m", StatMask.basic).value.device;
    auto m = v.openDirAt(root.value, "m");
    const inner = v.fstat(m.value, StatMask.basic).value.device;
    const rootDevice = v.fstat(root.value, StatMask.basic).value.device;
    assert(outer == inner && inner != rootDevice);
}

/// DV32: the clock stamps times as POSIX does. A rename moves the renamed
/// entry's change time; adding or removing an entry moves both times of its
/// directory; a write moves both times of its file, and a write of nothing
/// moves neither.
@("vfs.mem.changeTimes")
@safe unittest
{
    auto v = testVfs();
    v.clockNs = 10;
    v.writeFile("r/f", cast(const(ubyte)[]) "hello");
    v.mkdirs("r/d");
    auto r = v.openRootDir("r").value;
    enum m = cast(StatMask)(StatMask.mtime | StatMask.change);
    long ctime(scope const(char)[] name) => v.statAt(r, name, m).value.ctimeNs;
    long mtime(scope const(char)[] name) => v.statAt(r, name, m).value.mtimeNs;
    long dirCtime(MemVfs.Handle h) => v.fstat(h, m).value.ctimeNs;
    long dirMtime(MemVfs.Handle h) => v.fstat(h, m).value.mtimeNs;
    auto d = v.openDirAt(r, "d").value;

    v.clockNs = 20;
    assert(!v.renameAt(r, "f", d, "g").hasError);
    assert(v.statAt(d, "g", m).value.ctimeNs == 20, "a rename moves the entry's change time");
    assert(v.statAt(d, "g", m).value.mtimeNs == 10, "and not its modification time");
    assert(dirCtime(r) == 20 && dirMtime(r) == 20, "the source directory changed");
    assert(dirCtime(d) == 20 && dirMtime(d) == 20, "the destination directory changed");

    v.clockNs = 30;
    auto fh = v.openFileAt(d, "g", OpenMode(Access.write), Sharing.init).value;
    assert(!v.write(fh, cast(const(ubyte)[]) "J").hasError);
    const written = v.statAt(d, "g", m).value;
    assert(written.mtimeNs == 30 && written.ctimeNs == 30, "a write moves both times");

    v.clockNs = 40;
    assert(!v.write(fh, null).hasError);
    const unwritten = v.statAt(d, "g", m).value;
    assert(unwritten.mtimeNs == 30 && unwritten.ctimeNs == 30, "a write of nothing moves neither");
    assert(!v.close(fh).hasError);

    v.clockNs = 50;
    assert(!v.unlinkAt(d, "g").hasError);
    assert(dirCtime(d) == 50 && dirMtime(d) == 50, "an unlink changes the directory");
    assert(!v.mkdirAt(r, "e", Sharing.init).hasError);
    assert(ctime("e") == 50 && mtime("e") == 50 && dirMtime(r) == 50, "a creation stamps both");
}

@("vfs.mem.isVfs")
@safe pure nothrow @nogc unittest
{
    import sparkles.base.vfs.concept : hasWholePathResolver, isVfs;

    static assert(isVfs!MemVfs);
    static assert(!hasWholePathResolver!MemVfs);
    static struct MissingClose
    {
        alias Handle = MemVfs.Handle;
        alias Listing = MemVfs.Listing;
    }
    static assert(!isVfs!MissingClose);
}

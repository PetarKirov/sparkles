/++
Per-task output spooling ([SPEC TDM14, TDO3](../../../../../../docs/specs/build-primitives/task-dag/SPEC.md)):
a task's output lines are kept in memory up to a byte budget; past it the
whole transcript continues in a spill file, and memory keeps only the most
recent lines — the diagnostic tail.

The spill file is line-oriented: each line is a one-byte stream tag (`o`
stdout, `e` stderr; upper case for an unterminated final fragment), a space,
and the text, with `\` written `\\`, a line feed `\n`, and a carriage return
`\r`, so a record is always one line. $(LREF OutputSpool.replay) reads it back, so a spilled
transcript replays exactly like an in-memory one.

That format is also a transcript's encoding ($(LREF encodeLine),
$(LREF decodeTranscript)): what a build keeps of an action's output keeps
each line's stream and whether it ended, so a replay says each line as it
was said (build-graph BGA7). A spool knows whether it holds its task's
output whole ($(LREF OutputSpool.whole)): a line dropped for want of a
spill file, a write to the spill file that failed, or a line its producer
cut short ($(LREF OutputSpool.noteCut)) leaves it partial. The spill file is
read back only while it holds exactly the bytes the spool wrote, by length
and digest, so a file shortened or altered meanwhile replays nothing.
+/
module sparkles.build_primitives.task.output;

import std.stdio : File;

import sparkles.base.hash.blake3 : Blake3;
import sparkles.build_primitives.task.model : OutputStream;

/// One spooled line.
struct SpooledLine
{
    OutputStream stream; ///
    string text;         /// without its terminator
    bool unterminated;   ///
}

/// Writes one line's record to `w`: its stream's tag (upper case when
/// unterminated), a space, the escaped text and a line feed.
void encodeLine(W)(ref W w, OutputStream stream, scope const(char)[] text, bool unterminated)
{
    char tag = stream == OutputStream.stderr ? 'e' : 'o';
    if (unterminated)
        tag -= 'a' - 'A';
    char[2] head = [tag, ' '];
    w.put(head[]);
    // Escaped, so one record stays one line: `\` → `\\`, LF → `\n`, CR →
    // `\r`.
    size_t from;
    foreach (i, c; text)
    {
        const escape = c == '\\' ? `\\` : c == '\n' ? `\n` : c == '\r' ? `\r` : null;
        if (escape is null)
            continue;
        w.put(text[from .. i]);
        w.put(escape);
        from = i + 1;
    }
    w.put(text[from .. $]);
    w.put("\n");
}

/// The encoding of `lines`, as $(LREF encodeLine) writes each.
string encodeTranscript(scope const SpooledLine[] lines) @safe pure
{
    import std.array : appender;

    auto w = appender!string;
    foreach (ref l; lines)
        encodeLine(w, l.stream, l.text, l.unterminated);
    return w[];
}

/**
Calls `sink(line)` for each record of the encoded transcript `encoded`, in
order. False, with nothing more passed, at the first record that is not one
as $(LREF encodeLine) writes it: no tag, no space after it, no line feed at
its end, a carriage return not escaped, or a `\` that is not one of the three
escapes (agy review 28, finding 11; codex review 28). So a transcript has
one encoding, and a caller that must not act on part of one decodes it
whole before it passes a line on.
*/
bool decodeTranscript(Sink)(scope const(char)[] encoded, scope Sink sink)
{
    import std.string : indexOf;

    while (encoded.length)
    {
        const end = encoded.indexOf('\n');
        if (end < 2 || encoded[1] != ' ')
            return false;
        const tag = encoded[0];
        if (tag != 'o' && tag != 'O' && tag != 'e' && tag != 'E')
            return false;
        string text;
        if (!unescape(encoded[2 .. end], text))
            return false;
        auto line = SpooledLine(tag == 'e' || tag == 'E' ? OutputStream.stderr : OutputStream.stdout,
            text, tag == 'O' || tag == 'E');
        sink(line);
        encoded = encoded[end + 1 .. $];
    }
    return true;
}

/// The plain text of the encoded transcript `encoded`: each line's text, a
/// line feed after each that ended. Null when it does not decode.
string plainTranscript(scope const(char)[] encoded) @safe pure
{
    import std.array : appender;

    auto w = appender!string;
    if (!decodeTranscript(encoded, (ref SpooledLine l) {
            w.put(l.text);
            if (!l.unterminated)
                w.put("\n");
        }))
        return null;
    return w[] is null ? "" : w[]; // an empty transcript is no failure
}

/// A task's output: bounded memory, then a spill file.
struct OutputSpool
{
    @disable this(this);

    /**
    Params:
        memoryBudget = bytes of output kept in memory, each line counted as
            its text plus one byte for its terminator, so a stream of empty
            lines is bounded too; the tail stays within it once the spool
            spills.
        spillPath = where the transcript continues past the budget; created
            (with its directory) only when needed. Null drops the oldest
            lines instead, counting them in $(LREF droppedLines).
        spillBase = a directory `spillPath` lies beneath, trusted as named:
            the directories between are made and entered without following
            a link, so a link put in their place never takes the spill file
            elsewhere. Null: the spill file's own directory.
        spillBaseFd = the directory `spillBase` names, pinned by its owner,
            who keeps it open while the spool may spill: the spill file is
            made and read beneath it, never beneath what the name holds by
            then (codex review 30, finding 8). -1: `spillBase` is opened by
            its name.
    */
    this(size_t memoryBudget, string spillPath, string spillBase = null, int spillBaseFd = -1) @safe pure nothrow
    {
        this.memoryBudget = memoryBudget;
        this.spillPath_ = spillPath;
        this.spillBase_ = spillBase;
        this.spillBaseFd_ = spillBaseFd;
    }

    /// Appends one line.
    void append(OutputStream stream, scope const(char)[] text, bool unterminated = false) @safe
    {
        ++lineCount;
        if (spilled_)
            writeSpilled(stream, text, unterminated);
        memory ~= SpooledLine(stream, text.idup, unterminated);
        memoryBytes += charge(text);
        if (memoryBytes <= memoryBudget)
            return;
        if (!spilled_ && spillPath_.length && startSpill())
        {
            foreach (ref line; memory[head .. $])
                writeSpilled(line.stream, line.text, line.unterminated);
        }
        // Keep the newest lines within the budget (always the last one). A
        // line dropped lets go of its text at once, so memory holds no more
        // than the tail charged to the budget, before the tail is copied
        // down too (TDM14; codex review 33, finding 11).
        const before = head;
        while (memory.length - head > 1 && memoryBytes > memoryBudget)
        {
            memoryBytes -= charge(memory[head].text);
            memory[head++].text = null;
        }
        if (!spilled_)
            droppedLines_ += head - before;
        // Copy the tail down only once the dropped lines outnumber it, so a
        // line is copied a bounded number of times, not once per append.
        if (head > memory.length - head)
        {
            memory = memory[head .. $].dup;
            head = 0;
        }
    }

    /// Notes that a line appended was cut short by its producer (a framer's
    /// cap on one line), so the spool holds less than its task said.
    void noteCut() @safe pure nothrow @nogc
    {
        ++cutLines_;
    }

    /// Notes that its producer may not have read all its task said: a
    /// forced end of file found a reader held, with bytes perhaps left in
    /// its pipe (event-horizon §13.6), so the spool may hold less than its
    /// task said.
    void noteUnread() @safe pure nothrow @nogc
    {
        unread_ = true;
    }

    /// Whether $(LREF noteUnread) said its producer may not have read all.
    bool unread() const @safe pure nothrow @nogc => unread_;

    /// Lines appended so far.
    size_t lines() const @safe pure nothrow @nogc => lineCount;

    /// The in-memory lines: everything when not spilled, else the tail.
    const(SpooledLine)[] tail() const return @safe pure nothrow @nogc => memory[head .. $];

    /// Whether the transcript continues in the spill file.
    bool spilled() const @safe pure nothrow @nogc => spilled_;

    /// The bytes written to the spill file: the length of $(LREF encoded)
    /// once $(LREF spilled), which a caller can bound before it reads them.
    ulong spillLength() const @safe pure nothrow @nogc => spillBytes;

    /// The spill file's path; meaningful once $(LREF spilled).
    string spillPath() const @safe pure nothrow @nogc => spillPath_;

    /// Lines lost because there was no spill file (or it could not be
    /// opened).
    size_t droppedLines() const @safe pure nothrow @nogc => droppedLines_;

    /// Lines $(LREF noteCut) said were cut short.
    size_t cutLines() const @safe pure nothrow @nogc => cutLines_;

    /// Whether a write to the spill file failed, or a line came after
    /// $(LREF close), so it lacks lines.
    bool spillFailed() const @safe pure nothrow @nogc => spillFailed_;

    /// Whether the spool holds every line appended, each whole: none
    /// dropped, none cut, every write to the spill file made, and nothing
    /// left unread ($(LREF noteUnread)). Only then
    /// is $(LREF replay) the task's whole output.
    bool whole() const @safe pure nothrow @nogc => !droppedLines_ && !cutLines_ && !spillFailed_ && !unread_;

    /// Flushes the spill file, so its contents are complete on disk.
    void flush() @trusted
    {
        if (file.isOpen)
        {
            try
                file.flush();
            catch (Exception)
                spillFailed_ = true;
        }
    }

    /// Closes the spill file once the task's output is complete, so a run of
    /// many spilling tasks does not hold a descriptor per task until the GC
    /// collects the spools. $(LREF replay) reads the file back by path,
    /// checking it is the file the spool made, by its identity, and holds
    /// what was written, by its length and digest: once it is closed, only
    /// the bytes are established, not the file (TDM14).
    /// The spool writes only through the descriptor it made the file with,
    /// never by path: a line appended after `close` is a line lost, said by
    /// $(LREF whole) (codex review 29, finding 4).
    void close() @trusted
    {
        if (file.isOpen)
        {
            try
                file.close();
            catch (Exception)
                spillFailed_ = true;
        }
    }

    /// Whether the spill file is open: spilled and not $(LREF close)d.
    bool spillOpen() const @trusted => file.isOpen;

    /**
    The encoded transcript ($(LREF encodeLine)) of every line kept, in
    order: the spill file's bytes when spilled, else memory's lines encoded.
    Throws when the spill file cannot be read or holds other bytes than the
    spool wrote to it: another length or another digest.
    */
    string encoded() @trusted
    {
        if (!spilled_)
            return encodeTranscript(memory[head .. $]);
        import std.exception : enforce;

        flush();
        enforce(!spillFailed_, "the spill file " ~ spillPath_ ~ " lacks lines: a write to it failed");
        // A regular file opened without following a link, read to no more
        // than the length written (codex review 28, finding 7).
        auto f = openSpill(spillPath_, spillBase_, spillBaseFd_, SpillOpen.read, spillIdentity, spillBytes);
        const bytes = readExactly(f, spillBytes, spillPath_);
        enforce(bytes.length == spillBytes && Blake3.init.withPut(bytes) == spillDigest.finish(),
            "the spill file " ~ spillPath_ ~ " does not hold what was written to it");
        return bytes;
    }

    /// Calls `sink(line)` for every line kept, in order: the spill file's
    /// when spilled, else memory's. Throws as $(LREF encoded) does, and
    /// when the spill file holds another number of lines than were
    /// appended.
    void replay(Sink)(scope Sink sink)
    {
        import std.exception : enforce;

        if (!spilled_)
        {
            foreach (ref line; memory[head .. $])
                sink(line);
            return;
        }
        size_t n;
        enforce(decodeTranscript(encoded(), (ref SpooledLine l) { ++n; sink(l); }) && n == lineCount,
            "the spill file " ~ spillPath_ ~ " does not hold the lines appended");
    }

private:
    size_t memoryBudget;
    string spillPath_;
    string spillBase_;
    int spillBaseFd_ = -1;
    SpooledLine[] memory; // the tail is `memory[head .. $]`
    size_t head;
    size_t memoryBytes;
    size_t lineCount;
    size_t droppedLines_;
    size_t cutLines_;
    bool unread_;
    bool spilled_;
    bool spillFailed_;
    File file;
    // What was written to the spill file: its length and digest, which
    // `encoded` checks the file against.
    ulong spillBytes;
    Blake3 spillDigest;
    // The spill file's device and inode, which `encoded` reads only.
    ulong[2] spillIdentity;

    // What a line costs the memory budget: its text and its terminator, so
    // an empty line is not free.
    static size_t charge(scope const(char)[] text) @safe pure nothrow @nogc => text.length + 1;

    bool startSpill() @trusted
    {
        try
            file = openSpill(spillPath_, spillBase_, spillBaseFd_, SpillOpen.create, spillIdentity);
        catch (Exception)
            return false;
        spilled_ = true;
        return true;
    }

    void writeSpilled(OutputStream stream, scope const(char)[] text, bool unterminated) @trusted
    {
        // A write that fails leaves the file short: said by `whole`, and
        // never thrown into the producer's callback.
        if (spillFailed_)
            return;
        static struct Writer
        {
            OutputSpool* spool;
            void put(scope const(char)[] s)
            {
                spool.file.rawWrite(s);
                spool.spillBytes += s.length;
                spool.spillDigest.put(s);
            }
        }
        // After `close`: never reopened by path, where another file may
        // stand (codex review 29, finding 4).
        if (!file.isOpen)
        {
            spillFailed_ = true;
            return;
        }
        try
        {
            auto w = Writer(&this);
            encodeLine(w, stream, text, unterminated);
        }
        catch (Exception)
            spillFailed_ = true;
    }
}

// How `openSpill` opens a spill file.
private enum SpillOpen
{
    create, // anew: what is at the name goes, and the file is made exclusively
    read,   // the spool's own file, to read back
}

/*
The spill file at `path`, opened only as a regular file and never through a
link: a FIFO or a device put at its name could block the scheduler's thread
on the open or the read, or read without end, and a link could truncate or
redirect into another file (codex review 28, finding 7). Its directory is
reached from `base`, trusted as named, without following a link below it
(codex review 29, finding 4; agy review 29, finding 8): each directory
between is made when `create`, and entered without following a link, and
the file is made and opened relative to the last. A base its owner pinned
(`baseFd`) is entered as that directory, whatever its name holds by then
(codex review 30, finding 8). `create` unlinks what is
at the name and makes the file exclusively, so a file or link put there
first is never written through, and sets `identity` to the file's device
and inode; `read` opens only that file, by that identity, linked once and
`size` bytes long, so another file put at the name, a link to the same
bytes included, is never read. Once the spool has closed its file, the
identity names it only while it is linked: a file made anew at the name,
given the same device and inode after the spool's was removed, passes
here, and the reader's digest of the bytes written is what then decides
(TDM14; codex review 32, finding 12). Throws when it cannot.
*/
private File openSpill(string path, string base, int baseFd, SpillOpen how, ref ulong[2] identity,
    ulong size = 0) @trusted
{
    import std.exception : enforce, errnoEnforce;

    version (Posix)
    {
        import core.sys.posix.fcntl : O_CREAT, O_EXCL, O_NOFOLLOW, O_NONBLOCK, O_RDONLY, O_WRONLY, open, openat;
        import core.sys.posix.sys.stat : fstat, mkdirat, S_IFMT, S_IFREG, stat_t;
        import core.sys.posix.unistd : close, unlinkat;
        import std.algorithm.iteration : splitter;
        import std.conv : octal;
        import std.file : mkdirRecurse;
        import std.path : baseName, dirName;
        import sparkles.base.text.cstring : toTempStringz;
        import sparkles.event_horizon.sys.posix : O_CLOEXEC, O_DIRECTORY; // druntime has neither on macOS

        const dir = path.dirName, leaf = path.baseName;
        // A base named with a trailing slash is the directory without it
        // (agy review 30, finding 8).
        string root = base.length ? base : dir;
        while (root.length > 1 && root[$ - 1] == '/')
            root = root[0 .. $ - 1];
        enforce(dir == root || (dir.length > root.length && dir[0 .. root.length] == root
            && (root == "/" || dir[root.length] == '/')), "the spill file " ~ path ~ " is not beneath " ~ root);
        if (how == SpillOpen.create && baseFd < 0)
            mkdirRecurse(root);
        int at;
        if (baseFd >= 0)
            at = openat(baseFd, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
        else
        {
            auto z = root.toTempStringz;
            at = open(z.ptr, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
        }
        errnoEnforce(at >= 0, "cannot open the directory of the spill file " ~ path);
        scope (exit)
            close(at);
        foreach (component; dir[root.length .. $].splitter('/'))
        {
            if (!component.length)
                continue;
            enforce(component != "." && component != "..", "the spill file " ~ path ~ " climbs out of " ~ root);
            auto z = component.toTempStringz;
            if (how == SpillOpen.create)
                cast(void) mkdirat(at, z.ptr, octal!"755"); // one there already is entered as found
            const next = openat(at, z.ptr, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
            errnoEnforce(next >= 0, "cannot enter the directory of the spill file " ~ path ~ " without a link");
            close(at);
            at = next;
        }
        auto z = leaf.toTempStringz;
        enum common = O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC;
        if (how == SpillOpen.create)
            cast(void) unlinkat(at, z.ptr, 0); // a directory stays, and the create fails
        const fd = openat(at, z.ptr, how == SpillOpen.create ? O_WRONLY | O_CREAT | O_EXCL | common
            : O_RDONLY | common, octal!"644");
        errnoEnforce(fd >= 0, "cannot open the spill file " ~ path);
        stat_t st;
        const stated = fstat(fd, &st) == 0;
        if (stated && how == SpillOpen.create)
            identity = [cast(ulong) st.st_dev, cast(ulong) st.st_ino];
        if (!stated || (st.st_mode & S_IFMT) != S_IFREG || (how == SpillOpen.read && (st.st_size != size
            || st.st_nlink != 1 || cast(ulong) st.st_dev != identity[0] || cast(ulong) st.st_ino != identity[1])))
        {
            close(fd);
            enforce(false, "the spill file " ~ path ~ " is not the regular file the spool wrote");
        }
        File f;
        try
            f.fdopen(fd, how == SpillOpen.read ? "rb" : "wb");
        catch (Exception e)
        {
            close(fd);
            throw e;
        }
        return f;
    }
    else
        // No spill where neither its directory nor the file can be pinned:
        // the oldest lines are dropped instead, said by `whole`.
        throw new Exception("no spill file is made on this platform");
}

// Exactly `size` bytes of `f`, read through its end: an allocation of no
// more than `size`, and a file holding more or fewer bytes throws.
private string readExactly(ref File f, ulong size, string path) @trusted
{
    import std.exception : enforce;

    enforce(size <= size_t.max, "the spill file " ~ path ~ " is too large to read");
    auto bytes = new char[](cast(size_t) size);
    size_t got;
    while (got < bytes.length)
    {
        const n = f.rawRead(bytes[got .. $]).length;
        enforce(n > 0, "the spill file " ~ path ~ " does not hold what was written to it");
        got += n;
    }
    char[1] more;
    enforce(f.rawRead(more[]).length == 0, "the spill file " ~ path ~ " does not hold what was written to it");
    return cast(string) bytes;
}

// The inverse of `encodeLine`'s escaping, into `result`. False for text
// `encodeLine` never writes: a raw carriage return, a dangling `\`, or a `\`
// before anything but `\`, `n` or `r`.
private bool unescape(scope const(char)[] text, out string result) @safe pure nothrow
{
    auto into = new char[](0);
    into.reserve(text.length);
    for (size_t i; i < text.length; ++i)
    {
        if (text[i] == '\r')
            return false;
        if (text[i] != '\\')
        {
            into ~= text[i];
            continue;
        }
        if (i + 1 == text.length)
            return false;
        const next = text[++i];
        if (next != '\\' && next != 'n' && next != 'r')
            return false;
        into ~= next == 'n' ? '\n' : next == 'r' ? '\r' : '\\';
    }
    result = (() @trusted => cast(string) into)();
    return true;
}

// `h` with `bytes` put, finished.
private ubyte[32] withPut(Blake3 h, scope const(char)[] bytes) @safe
{
    h.put(bytes);
    return h.finish();
}

@("build_primitives.task.output.OutputSpool.keepsEverythingWithinBudget")
@safe
unittest
{
    auto spool = OutputSpool(100, null);
    spool.append(OutputStream.stdout, "one");
    spool.append(OutputStream.stderr, "two", unterminated: true);
    assert(!spool.spilled && spool.lines == 2 && spool.droppedLines == 0);
    string[] seen;
    spool.replay((const ref SpooledLine l) { seen ~= l.text; });
    assert(seen == ["one", "two"]);
    assert(spool.tail[1].stream == OutputStream.stderr && spool.tail[1].unterminated);
}

@("build_primitives.task.output.OutputSpool.withoutSpillDropsTheOldest")
@safe
unittest
{
    auto spool = OutputSpool(10, null); // two 4-byte lines and their terminators
    foreach (line; ["aaaa", "bbbb", "cccc"])
        spool.append(OutputStream.stdout, line);
    assert(spool.droppedLines == 1);
    assert(spool.tail.length == 2 && spool.tail[0].text == "bbbb");
}

/// TDM14 (codex review 33, finding 11): a line dropped from the tail is let
/// go of at once, not held until the tail is next copied down: what memory
/// holds is the budget and the last line.
@("build_primitives.task.output.OutputSpool.aDroppedLineIsLetGo")
@safe
unittest
{
    import std.array : replicate;

    auto spool = OutputSpool(4, null);
    spool.append(OutputStream.stdout, replicate("a", 1000));
    spool.append(OutputStream.stdout, replicate("b", 1000));
    assert(spool.droppedLines == 1 && spool.tail.length == 1 && spool.tail[0].text[0] == 'b');
    size_t held;
    foreach (ref line; spool.memory)
        held += line.text.length;
    assert(held == 1000, "a dropped line's text is still held");
}

version (Posix) // spills
@("build_primitives.task.output.OutputSpool.spillsLosslesslyAndKeepsATail")
@system
unittest
{
    import std.file : exists, readText;
    import std.path : buildPath;
    import sparkles.test_utils.tmpfs : TmpFS;

    auto tmp = TmpFS.create();
    const path = tmp.dir.buildPath("test", "sparkles.base", "output.log");
    auto spool = OutputSpool(10, path);
    spool.append(OutputStream.stdout, "first");
    spool.append(OutputStream.stderr, "second");
    assert(spool.spilled, "13 bytes, terminators included, exceed the budget");
    spool.append(OutputStream.stdout, "third");
    spool.append(OutputStream.stdout, "tail", unterminated: true);
    assert(spool.droppedLines == 0);
    assert(spool.tail.length >= 1 && spool.tail[$ - 1].text == "tail");

    SpooledLine[] all;
    spool.replay((const ref SpooledLine l) { all ~= SpooledLine(l.stream, l.text, l.unterminated); });
    assert(all == [SpooledLine(OutputStream.stdout, "first"), SpooledLine(OutputStream.stderr, "second"),
        SpooledLine(OutputStream.stdout, "third"), SpooledLine(OutputStream.stdout, "tail", true)]);
    spool.flush();
    assert(readText(path) == "o first\ne second\no third\nO tail\n");
}

version (Posix) // spills
@("build_primitives.task.output.OutputSpool.closeReleasesTheSpillFile")
@system
unittest
{
    import std.file : readText;
    import std.path : buildPath;
    import sparkles.test_utils.tmpfs : TmpFS;

    // A closed spool holds no descriptor and still replays. It writes only
    // through the descriptor it made its file with: a line after `close`
    // is lost, said, and the file is not reopened by path (codex review 29,
    // finding 4).
    auto tmp = TmpFS.create();
    const path = tmp.dir.buildPath("output.log");
    auto spool = OutputSpool(4, path);
    spool.append(OutputStream.stdout, "first");
    assert(spool.spilled && spool.spillOpen);
    spool.close();
    assert(!spool.spillOpen);
    string[] back;
    spool.replay((const ref SpooledLine l) { back ~= l.text; });
    assert(back == ["first"]);
    assert(spool.whole);
    spool.append(OutputStream.stderr, "second");
    assert(!spool.spillOpen && spool.spillFailed && !spool.whole);
    assert(readText(path) == "o first\n");
}

version (Posix) // spills
@("build_primitives.task.output.OutputSpool.spillEscapesLineBreaks")
@system
unittest
{
    import std.file : readText;
    import std.path : buildPath;
    import sparkles.test_utils.tmpfs : TmpFS;

    // A line with an embedded CR, LF, or backslash must replay as itself,
    // not as several lines.
    auto tmp = TmpFS.create();
    const path = tmp.dir.buildPath("output.log");
    auto spool = OutputSpool(1, path);
    const tricky = ["progress\r50%", "two\nlines", `C:\path\n`, "", `\`];
    foreach (line; tricky)
        spool.append(OutputStream.stdout, line);
    assert(spool.spilled);

    string[] back;
    spool.replay((const ref SpooledLine l) { back ~= l.text; });
    assert(back == tricky);
    assert(readText(path) == "o progress\\r50%\no two\\nlines\no C:\\\\path\\\\n\no \no \\\\\n");
}

@("build_primitives.task.output.OutputSpool.emptyLinesCountAgainstTheBudget")
@safe
unittest
{
    // TDM14: a stream of empty lines is still output; each line is charged
    // its terminator, so memory stays bounded however many arrive.
    auto spool = OutputSpool(100, null);
    foreach (_; 0 .. 10_000)
        spool.append(OutputStream.stdout, "");
    assert(spool.lines == 10_000);
    assert(spool.tail.length == 100, "100 bytes hold 100 empty lines");
    assert(spool.droppedLines == 10_000 - 100);
}

@("build_primitives.task.output.OutputSpool.appendPastTheBudgetIsAmortizedConstant")
@system
unittest
{
    import core.memory : GC;

    // Once over budget, every append drops the oldest line. That must not
    // copy the whole tail each time: 4096 appends over a 4096-line tail
    // copied 512 MiB when it did.
    enum line = "012345678901234"; // 15 bytes and a terminator
    auto spool = OutputSpool(64 * 1024, null);
    foreach (_; 0 .. 4096)
        spool.append(OutputStream.stdout, line);
    assert(spool.droppedLines == 0);
    const before = GC.allocatedInCurrentThread;
    foreach (_; 0 .. 4096)
        spool.append(OutputStream.stdout, line);
    const allocated = GC.allocatedInCurrentThread - before;
    assert(spool.droppedLines == 4096 && spool.tail.length == 4096);
    assert(allocated < 4 * 1024 * 1024, "past the budget, each append copied the tail");
}

@("build_primitives.task.output.encodeTranscript.roundTrips")
@safe
unittest
{
    // Each line's stream and whether it ended survive (build-graph BGA7).
    const lines = [SpooledLine(OutputStream.stdout, "out"), SpooledLine(OutputStream.stderr, "two\nlines\\"),
        SpooledLine(OutputStream.stderr, "", true), SpooledLine(OutputStream.stdout, "tail", true)];
    const encoded = encodeTranscript(lines);
    assert(encoded == "o out\ne two\\nlines\\\\\nE \nO tail\n", encoded);
    SpooledLine[] back;
    assert(decodeTranscript(encoded, (ref SpooledLine l) { back ~= l; }));
    assert(back == lines);
    assert(plainTranscript(encoded) == "out\ntwo\nlines\\\ntail");
    assert(decodeTranscript("", (ref SpooledLine _) {}) && plainTranscript("") !is null);
    // Not a transcript: no tag, no space, no final line feed.
    foreach (bad; ["plain text\n", "x y\n", "o\n", "oops\n", "o unended"])
        assert(!decodeTranscript(bad, (ref SpooledLine _) {}) && plainTranscript(bad) is null, bad);
    // Nor text `encodeLine` never writes: an unknown escape, a dangling `\`,
    // a raw carriage return (agy review 28, finding 11).
    foreach (bad; ["o a\\q\n", "o a\\\n", "e a\rb\n", "o ok\no a\\x\n"])
        assert(!decodeTranscript(bad, (ref SpooledLine _) {}) && plainTranscript(bad) is null, bad);
}

@("build_primitives.task.output.OutputSpool.lossIsTracked")
@system
unittest
{
    import std.file : mkdirRecurse;
    import std.path : buildPath;
    import sparkles.test_utils.tmpfs : TmpFS;

    // build-graph BGA7 (codex review 27, finding 3): a spool that could not
    // keep a line says so; only a whole one is its task's output.
    auto tmp = TmpFS.create();
    // A directory where the spill file would go: no spill, the oldest lines
    // dropped.
    const blocked = tmp.dir.buildPath("blocked");
    mkdirRecurse(blocked);
    auto spool = OutputSpool(8, blocked);
    foreach (line; ["first", "second", "third"])
        spool.append(OutputStream.stdout, line);
    assert(!spool.spilled && spool.droppedLines && !spool.whole);
    // A line its producer cut short.
    auto cut = OutputSpool(100, null);
    cut.append(OutputStream.stdout, "head of a long line");
    assert(cut.whole);
    cut.noteCut();
    assert(!cut.whole && cut.cutLines == 1);
    // Lines its producer may have left unread at a forced end of file
    // (event-horizon §13.6; codex review 29, finding 6).
    auto unread = OutputSpool(100, null);
    unread.append(OutputStream.stderr, "said before the forced end of file");
    assert(unread.whole);
    unread.noteUnread();
    assert(!unread.whole && unread.unread);
    version (linux)
    {
        import std.exception : assertThrown;

        import core.sys.posix.fcntl : O_RDONLY, open;
        import core.sys.posix.unistd : close, dup2;

        // A spill file whose writes fail (as on a full device): lines lost,
        // said, never thrown at the producer, and never replayed. The spill
        // file is a regular file, so its descriptor is swapped for one that
        // takes no writes.
        auto full = OutputSpool(1, tmp.dir.buildPath("full"));
        full.append(OutputStream.stderr, "error: the first line");
        assert(full.spilled && full.spillOpen);
        const readOnly = open("/dev/null", O_RDONLY);
        assert(readOnly >= 0 && dup2(readOnly, full.file.fileno) >= 0);
        close(readOnly);
        foreach (_; 0 .. 4)
            full.append(OutputStream.stderr, "error: no room for this line");
        full.close();
        assert(full.spilled && full.spillFailed && !full.whole);
        assertThrown(full.encoded());
    }
}

version (Posix) // spills
@("build_primitives.task.output.OutputSpool.alteredSpillReplaysNothing")
@system
unittest
{
    import std.exception : assertThrown;
    import std.file : read, write;
    import std.path : buildPath;
    import sparkles.test_utils.tmpfs : TmpFS;

    // build-graph BGA7 (codex review 27, finding 3): the spill file is read
    // back only while it holds what the spool wrote; one cut to a prefix of
    // whole records, or changed in place, replays nothing.
    auto tmp = TmpFS.create();
    const path = tmp.dir.buildPath("spill");
    auto spool = OutputSpool(4, path);
    foreach (line; ["first", "second", "third"])
        spool.append(OutputStream.stderr, line);
    spool.close();
    assert(spool.whole && spool.encoded() == "e first\ne second\ne third\n");
    assert(spool.spillLength == spool.encoded().length);
    const written = cast(string) read(path);
    write(path, "e first\ne second\n"); // a prefix of whole records
    assertThrown(spool.encoded());
    assertThrown(spool.replay((ref const SpooledLine _) {}));
    write(path, "e first\ne secand\ne third\n"); // the same length
    assertThrown(spool.encoded());
    write(path, written);
    string[] back;
    spool.replay((ref const SpooledLine l) { back ~= l.text; });
    assert(back == ["first", "second", "third"]);
}

version (Posix) // spills
@("build_primitives.task.output.OutputSpool.spillIsTheRegularFileItMade")
@system
unittest
{
    import std.exception : assertThrown;
    import std.file : append, read, readText, remove, rename, symlink, write;
    import std.path : buildPath;
    import sparkles.test_utils.tmpfs : TmpFS;

    // build-graph BGA7 (codex review 28, finding 7): the spill file is made
    // anew, never written through a link at its name, and read back only as
    // the regular file the spool made, never through a link, a FIFO or a
    // file of another length.
    auto tmp = TmpFS.create();
    const victim = tmp.dir.buildPath("victim"), path = tmp.dir.buildPath("spill");
    const aside = tmp.dir.buildPath("aside");
    write(victim, "kept");
    symlink(victim, path);
    auto spool = OutputSpool(4, path);
    foreach (line; ["first", "second"])
        spool.append(OutputStream.stderr, line);
    spool.close();
    assert(readText(victim) == "kept", "the spill wrote through a link at its name");
    assert(spool.spilled && spool.whole && spool.encoded() == "e first\ne second\n");
    // Replaced by a link to the same bytes: not read through.
    const written = cast(string) read(path);
    write(victim, written);
    rename(path, aside);
    symlink(victim, path);
    assertThrown(spool.encoded());
    version (Posix)
    {
        import core.sys.posix.sys.stat : mkfifo;
        import std.conv : octal;
        import sparkles.base.text.cstring : toTempStringz;

        // Replaced by a FIFO, whose open or read would wait for a writer:
        // refused at once.
        remove(path);
        auto z = path.toTempStringz;
        assert(mkfifo(z.ptr, octal!"600") == 0);
        assertThrown(spool.encoded());
        assertThrown(spool.replay((ref const SpooledLine _) {}));
    }
    // Its own file again: read back.
    remove(path);
    rename(aside, path);
    assert(spool.encoded() == written);
    // Grown in place: refused by its length, before it is read.
    append(path, "e third\n");
    assertThrown(spool.encoded());
}

version (Posix) // spills
@("build_primitives.task.output.OutputSpool.spillIsOnlyTheFileItMade")
@system
unittest
{
    import std.exception : assertThrown;
    import std.file : copy, exists, mkdirRecurse, read, readText, remove, rename, symlink, write;
    import std.path : buildPath;
    import sparkles.test_utils.tmpfs : TmpFS;

    // build-graph BGA7 (codex review 29, finding 4; agy review 29, finding
    // 8): the spill file is read back only as the file the spool made, by
    // its device and inode, linked once, and only where the spool made it,
    // reached from its base without following a link; nor is it made
    // through a link put in place of its directory.
    auto tmp = TmpFS.create();
    const base = tmp.dir.buildPath("diagnostics"), dir = base.buildPath("task"), path = dir.buildPath("spill");
    auto spool = OutputSpool(4, path, base);
    foreach (line; ["first", "second"])
        spool.append(OutputStream.stderr, line);
    spool.close();
    const written = spool.encoded();
    assert(spool.whole && written == "e first\ne second\n");
    // Another file of the same bytes: not the spool's.
    const own = tmp.dir.buildPath("own");
    rename(path, own);
    copy(own, path);
    assert(readText(path) == written);
    assertThrown(spool.encoded(), "a copy of its bytes was read as the spill file");
    remove(path);
    rename(own, path);
    assert(spool.encoded() == written);
    // Its own file, linked twice: another name may write it.
    version (Posix)
    {
        import core.sys.posix.unistd : link, unlink;
        import sparkles.base.text.cstring : toTempStringz;

        auto from = path.toTempStringz, to = own.toTempStringz;
        assert(link(from.ptr, to.ptr) == 0);
        assertThrown(spool.encoded(), "a file linked twice was read as the spill file");
        assert(unlink(to.ptr) == 0);
        assert(spool.encoded() == written);
    }
    // Its directory moved aside and a link to it put in its place: the
    // same file, reached through a link, is not read.
    const moved = base.buildPath("moved");
    rename(dir, moved);
    symlink(moved, dir);
    assertThrown(spool.encoded(), "the spill file was read through a linked directory");
    remove(dir);
    rename(moved, dir);
    assert(spool.encoded() == written);
    // A spool whose directory is a link: nothing is unlinked or made
    // there, and its lines are dropped instead, said.
    const elsewhere = tmp.dir.buildPath("elsewhere");
    mkdirRecurse(elsewhere);
    write(elsewhere.buildPath("spill"), "kept");
    symlink(elsewhere, base.buildPath("linked"));
    auto through = OutputSpool(4, base.buildPath("linked", "spill"), base);
    foreach (line; ["first", "second"])
        through.append(OutputStream.stderr, line);
    assert(!through.spilled && !through.whole);
    assert(readText(elsewhere.buildPath("spill")) == "kept", "the spill went through a linked directory");
    // Nor beneath it: a path outside its base is refused.
    auto outside = OutputSpool(4, tmp.dir.buildPath("spill2"), base);
    foreach (line; ["first", "second"])
        outside.append(OutputStream.stderr, line);
    assert(!outside.spilled && !exists(tmp.dir.buildPath("spill2")));
}

/// build-graph BGA7 (agy review 30, finding 8): a base named with a
/// trailing slash is the directory without it.
version (Posix) // spills
@("build_primitives.task.output.OutputSpool.aBaseMayEndInASlash")
@system
unittest
{
    import std.path : buildPath;
    import sparkles.test_utils.tmpfs : TmpFS;

    auto tmp = TmpFS.create();
    const base = tmp.dir.buildPath("diagnostics");
    auto spool = OutputSpool(4, base.buildPath("task", "spill"), base ~ "/");
    foreach (line; ["first", "second"])
        spool.append(OutputStream.stderr, line);
    spool.close();
    assert(spool.spilled && spool.whole, "a base ending in a slash refused its spill file");
    assert(spool.encoded() == "e first\ne second\n");
}

/// build-graph BGA7 (codex review 30, finding 8): a base its owner pinned
/// is the directory the spill file is made and read in, whatever its name
/// holds by then: renamed, and a link put at its name, the spill file is
/// made in the directory renamed, and nothing is made through the link.
@("build_primitives.task.output.OutputSpool.aPinnedBaseIsTheDirectoryPinned")
@system
unittest
{
    version (Posix)
    {
        import core.sys.posix.fcntl : O_RDONLY, open;
        import sparkles.event_horizon.sys.posix : O_CLOEXEC, O_DIRECTORY;
        import core.sys.posix.unistd : close;
        import std.file : exists, mkdirRecurse, rename, symlink;
        import std.path : buildPath;
        import sparkles.base.text.cstring : toTempStringz;
        import sparkles.test_utils.tmpfs : TmpFS;

        auto tmp = TmpFS.create();
        const base = tmp.dir.buildPath("diagnostics"), moved = tmp.dir.buildPath("moved");
        const elsewhere = tmp.dir.buildPath("elsewhere");
        mkdirRecurse(base);
        mkdirRecurse(elsewhere);
        int fd;
        {
            auto z = base.toTempStringz;
            fd = open(z.ptr, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
        }
        assert(fd >= 0);
        scope (exit)
            close(fd);
        rename(base, moved);
        symlink(elsewhere, base);
        auto spool = OutputSpool(4, base.buildPath("task", "spill"), base, fd);
        foreach (line; ["first", "second"])
            spool.append(OutputStream.stderr, line);
        spool.close();
        assert(spool.spilled && spool.whole);
        assert(exists(moved.buildPath("task", "spill")), "the spill file is not in the directory pinned");
        assert(!exists(elsewhere.buildPath("task")), "the spill file was made through the link at the base's name");
        assert(spool.encoded() == "e first\ne second\n");
    }
    else
    {
        import sparkles.test_runner.skip : skipTest;

        return skipTest("no spill file is made on this platform");
    }
}

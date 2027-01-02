/**
Journals, store memory model ST12 and ST13: the format an owner announces
its holds and uses in, and how a collector reads them, with the parse cache
ST13 allows.

A journal is `journals/<owner>-<gen>`. Its first line is
`#sparkles-journal 1 <owner> <gen>`; every further line is `H <key>` (a
hold), `D <key>` (a withdrawn hold) or `U <seconds> <key>` (a use). This
module only parses bytes; reading the files is the caller's.
*/
module sparkles.store.journal;

import std.conv : text;

import sparkles.store.store : isValidKey;

@safe:

/// The first word of a journal's header line (ST12).
enum string journalMagic = "#sparkles-journal";

/// The journal format's version, the header's second word (ST12).
enum uint journalVersion = 1;

/// The name of `owner`'s journal number `gen`: `<owner>-<gen>` (ST12).
string journalName(scope const(char)[] owner, ulong gen) pure => text(owner, "-", gen);

/// The header line of `owner`'s journal number `gen`, with its line break.
string headerLine(scope const(char)[] owner, ulong gen) pure
    => text(journalMagic, " ", journalVersion, " ", owner, " ", gen, "\n");

/// A hold's line (ST11).
string holdLine(scope const(char)[] key) pure => text("H ", key, "\n");

/// A withdrawn hold's line (ST11).
string withdrawLine(scope const(char)[] key) pure => text("D ", key, "\n");

/// A use's line (ST26): `seconds` since the epoch.
string useLine(long seconds, scope const(char)[] key) pure => text("U ", seconds, " ", key, "\n");

/// What one reading of a journal says (ST12).
enum Reading : ubyte
{
    /// No complete first line: it holds nothing.
    holdsNothing,
    /// Read: it holds the keys its counts say.
    parsed,
    /// A malformed header, or a complete line of an unknown form, or a
    /// short read of a cached journal: a hold on every key.
    unreadable,
}

/**
A journal's parse: for each key, how many more `H` lines than `D` lines it
has, the latest use of each key, and how many bytes were parsed, through
the end of the last complete line of a known form.
*/
struct JournalParse
{
    private int[string] counts;
    private long[string] lastUse;
    /// Bytes parsed: the end of the last complete line of a known form.
    size_t parsed;
    private bool headed;

    /// Whether the parse holds `key`: more `H` lines than `D` lines.
    bool holds(scope const(char)[] key) const scope
    {
        if (auto c = key in counts)
            return *c > 0;
        return false;
    }

    /// The keys held, in no order.
    string[] held() const
    {
        string[] keys;
        foreach (k, c; counts)
            if (c > 0)
                keys ~= k;
        return keys;
    }

    /// The latest use of each key, in seconds since the epoch (ST26).
    const(long[string]) uses() const => lastUse;
}

/// A reading of a journal: its verdict and, unless it holds nothing, its parse.
struct JournalView
{
    Reading state; ///
    const(JournalParse)* parse; ///

    /// Whether this reading holds `key` (ST12, ST13): every key when the
    /// journal cannot be read, none when it has no complete first line.
    bool holds(scope const(char)[] key) const scope
        => state == Reading.unreadable || state == Reading.parsed && parse.holds(key);
}

// Parses the complete lines of `bytes` from `p.parsed` on into `p`, for the
// journal `name`. Stops before a complete line of an unknown form, leaving
// `p.parsed` there, and returns false; true when every complete line was
// known. An incomplete last line is left for a later reading.
private bool parseFrom(ref JournalParse p, scope const(char)[] name, scope const(ubyte)[] bytes)
{
    import std.string : indexOf;

    const text_ = (() @trusted => cast(const(char)[]) bytes)();
    while (p.parsed < text_.length)
    {
        const nl = text_[p.parsed .. $].indexOf('\n');
        if (nl < 0)
            return true; // an incomplete last line: ignored
        const line = text_[p.parsed .. p.parsed + nl];
        if (!p.headed)
        {
            if (!isHeaderOf(line, name))
                return false;
            p.headed = true;
        }
        else if (!apply(p, line))
            return false;
        p.parsed += nl + 1;
    }
    return true;
}

// Whether `line` is the header of the journal `name` (`<owner>-<gen>`).
private bool isHeaderOf(scope const(char)[] line, scope const(char)[] name) pure
{
    import std.string : lastIndexOf;

    const dash = name.lastIndexOf('-');
    if (dash <= 0)
        return false;
    return line == text(journalMagic, " ", journalVersion, " ", name[0 .. dash], " ", name[dash + 1 .. $]);
}

// Applies one complete line after the header; false for an unknown form.
private bool apply(ref JournalParse p, scope const(char)[] line)
{
    if (line.length > 2 && line[1] == ' ' && (line[0] == 'H' || line[0] == 'D'))
    {
        const key = line[2 .. $];
        if (!isValidKey(key))
            return false;
        auto c = key in p.counts;
        const delta = line[0] == 'H' ? 1 : -1;
        if (c)
            *c += delta;
        else
            p.counts[key.idup] = delta;
        return true;
    }
    if (line.length > 2 && line[0] == 'U' && line[1] == ' ')
    {
        size_t i = 2;
        long seconds;
        for (; i < line.length && line[i] >= '0' && line[i] <= '9'; ++i)
        {
            if (seconds > (long.max - 9) / 10)
                return false;
            seconds = seconds * 10 + (line[i] - '0');
        }
        if (i == 2 || i >= line.length || line[i] != ' ')
            return false;
        const key = line[i + 1 .. $];
        if (!isValidKey(key))
            return false;
        if (auto u = key in p.lastUse)
        {
            if (seconds > *u)
                *u = seconds;
        }
        else
            p.lastUse[key.idup] = seconds;
        return true;
    }
    return false;
}

/**
ST12: one reading of the journal `name` whose whole content, read through
one descriptor, is `bytes`. The parse is the caller's to keep only when the
reading is `parsed`.
*/
JournalView readJournal(scope const(char)[] name, scope const(ubyte)[] bytes, return ref JournalParse into)
{
    into = JournalParse.init;
    const clean = parseFrom(into, name, bytes);
    if (!into.headed)
        return JournalView(clean ? Reading.holdsNothing : Reading.unreadable, null);
    return JournalView(clean ? Reading.parsed : Reading.unreadable, &into);
}

/**
ST13's parse cache, keyed by a journal's name: a journal's name is never
reused and its content only grows, so a later reading parses only the bytes
after the cached point. The cache never advances past a line of an unknown
form, and never keeps a journal with no complete first line, so a torn read
is read again. A reading shorter than the cached point is a short read: a
hold on every key.
*/
struct ParseCache
{
    private JournalParse[string] byName;

    /// A reading of `name` whose whole content is `bytes`, through the cache.
    JournalView read(string name, scope const(ubyte)[] bytes)
    {
        if (auto c = name in byName)
        {
            if (bytes.length < c.parsed)
                return JournalView(Reading.unreadable, null);
            const clean = parseFrom(*c, name, bytes);
            return JournalView(clean ? Reading.parsed : Reading.unreadable, c);
        }
        JournalParse p;
        const clean = parseFrom(p, name, bytes);
        if (!p.headed)
            return JournalView(clean ? Reading.holdsNothing : Reading.unreadable, null);
        byName[name] = p;
        return JournalView(clean ? Reading.parsed : Reading.unreadable, name in byName);
    }

    /// Forgets `name`, once its journal left `journals/`.
    void forget(string name)
    {
        byName.remove(name);
    }

    /// How many journals the cache keeps.
    size_t length() const => byName.length;
}

version (unittest)
{
    private const(ubyte)[] b(string s) @safe pure nothrow => cast(const(ubyte)[]) s;
    private enum owner = "0123456789abcdef0123456789abcdef";
    private enum name = owner ~ "-3";
    private enum header = "#sparkles-journal 1 " ~ owner ~ " 3\n";
}

///
@("store.journal.ST12.lines")
@safe pure unittest
{
    assert(journalName(owner, 3) == name);
    assert(headerLine(owner, 3) == header);
    assert(holdLine("k") == "H k\n" && withdrawLine("k") == "D k\n" && useLine(17, "k") == "U 17 k\n");
}

/// ST12: a journal holds a key while it has more `H` lines than `D` lines;
/// an incomplete last line is ignored; uses keep the latest time.
@("store.journal.ST12.counts")
@safe unittest
{
    JournalParse p;
    auto r = readJournal(name, b(header ~ "H a\nH a\nH b\nD a\nU 5 a\nU 3 a\nH c"), p);
    assert(r.state == Reading.parsed);
    assert(r.holds("a") && r.holds("b") && !r.holds("c") && !r.holds("z"));
    assert(p.uses["a"] == 5);
    r = readJournal(name, b(header ~ "H a\nD a\n"), p);
    assert(r.state == Reading.parsed && !r.holds("a"));
}

/// ST12: a journal with no complete first line holds nothing; a complete
/// header that is not this journal's, or a later complete line of an
/// unknown form, makes it unreadable: a hold on every key.
@("store.journal.ST12.damage")
@safe unittest
{
    JournalParse p;
    assert(readJournal(name, b(""), p).state == Reading.holdsNothing);
    assert(!readJournal(name, b("#sparkles-jour"), p).holds("a"));
    // Another journal's header, and a header of another version.
    assert(readJournal(name, b("#sparkles-journal 1 " ~ owner ~ " 4\n"), p).state == Reading.unreadable);
    assert(readJournal(name, b("#sparkles-journal 2 " ~ owner ~ " 3\n"), p).holds("anything"));
    // A torn line: its own bytes and zeros never take a known form.
    auto r = readJournal(name, b(header ~ "H a\nH \0\0b\n"), p);
    assert(r.state == Reading.unreadable && r.holds("z"));
    assert(readJournal(name, b(header ~ "X a\n"), p).state == Reading.unreadable);
    assert(readJournal(name, b(header ~ "H Upper\n"), p).state == Reading.unreadable);
    assert(readJournal(name, b(header ~ "U x a\n"), p).state == Reading.unreadable);
}

/// ST13: the cache parses only what follows the cached point, never keeps
/// a journal with no complete first line, and never advances past a line
/// of an unknown form, so a torn read is read again and then counted.
@("store.journal.ST13.parseCache")
@safe unittest
{
    ParseCache cache;
    // No complete first line: not cached.
    assert(cache.read(name, b("#sparkles")).state == Reading.holdsNothing && cache.length == 0);

    auto r = cache.read(name, b(header ~ "H a\n"));
    assert(r.state == Reading.parsed && r.holds("a") && cache.length == 1);
    const at = r.parse.parsed;
    assert(at == header.length + 4);

    // A torn read of the next append: unreadable on this reading, and the
    // cache stays before the torn line.
    r = cache.read(name, b(header ~ "H a\nH \0\0\n"));
    assert(r.state == Reading.unreadable && r.holds("b"));
    assert(cache.read(name, b(header ~ "H a\n")).parse.parsed == at);

    // Read again whole, the line is a hold, which the cache now counts.
    r = cache.read(name, b(header ~ "H a\nH bc\n"));
    assert(r.state == Reading.parsed && r.holds("bc") && r.holds("a") && !r.holds("b"));

    // A reading shorter than the cached point is a short read.
    assert(cache.read(name, b(header)).state == Reading.unreadable);

    cache.forget(name);
    assert(cache.length == 0);
}

/**
The libraries an object names through `pragma(lib)` (build-graph SPEC BGK9).

On ELF, LDC records each `pragma(lib, "<name>")` in the object's
`.deplibs` section (`SHT_LLVM_DEPENDENT_LIBRARIES`), as NUL-terminated
names, and the linker resolves each as it resolves `-l<name>`. A link's
declared key covers where each resolved to, so the names are read from its
inputs, objects and archives alike, once those exist.
*/
module sparkles.build_graph.deplibs;

/// `SHT_LLVM_DEPENDENT_LIBRARIES`.
enum uint shtDependentLibraries = 0x6fff4c04;

/**
The version of what `dependentLibraries` reports. A record keeps the
version that read its outputs' names, and a link trusts only names this
version read: any change to the forms read, or to what is called whole,
**must** raise it (build-graph BGK9; codex review 32, blocker 1).
*/
enum uint libraryReaderVersion = 2; // 2: empty names, `//` placement, long-name ends, Mach-O command area

/**
The names `file`'s `.deplibs` sections hold, in order and without repeats:
an ELF64 little-endian object's own, or those of each object member of an
`ar` archive. A file that is no ELF object and no archive names none.
*/
string[] dependentLibraries(scope const(ubyte)[] file) @safe pure nothrow
{
    bool complete;
    return dependentLibraries(file, complete);
}

/// ditto; `complete` false when names may have gone unread: an ELF object
/// outside the subset read (ELF32, big-endian), one whose `.deplibs` is
/// compressed or not NUL-terminated, a malformed object or archive, a thin
/// archive, LLVM bitcode, which carries its names elsewhere, a COFF object,
/// or a Mach-O object other than a 64-bit little-endian one or with a linker
/// option other than `-l<name>`, or bytes of no format read here. A 64-bit
/// little-endian Mach-O object's names are its `LC_LINKER_OPTION` libraries
/// (codex reviews 28 to 31; agy reviews 29 and 30).
string[] dependentLibraries(scope const(ubyte)[] file, out bool complete) @safe pure nothrow
{
    complete = true;
    string[] names;
    void add(string name)
    {
        foreach (n; names)
            if (n == name)
                return;
        names ~= name;
    }
    // A thin archive's members are files of their own, unread here.
    if (file.length >= 8 && file[0 .. 8] == cast(const(ubyte)[]) "!<thin>\n")
    {
        complete = false;
        return null;
    }
    if (file.length >= 8 && file[0 .. 8] == cast(const(ubyte)[]) "!<arch>\n")
    {
        size_t at = 8;
        size_t longNames; // the GNU `//` table's length, once read
        bool longNamesRead;
        size_t membersSeen;
        size_t longNamesAt; // where the table's bytes begin in `file`
        bool objectSeen; // a member read as an object
        while (at + 60 <= file.length)
        {
            const header = file[at .. at + 60];
            // A header is whole: its terminator, and a size of digits only,
            // space-padded (agy review 29).
            bool sized;
            const size = decimal(header[48 .. 58], sized);
            if (header[58 .. 60] != cast(const(ubyte)[]) "`\n" || !sized)
            {
                complete = false;
                break;
            }
            at += 60;
            if (size > file.length - at)
            {
                complete = false; // a member cut short
                break;
            }
            // An odd-sized member is padded to an even offset, the last
            // one too: the linker refuses an archive without it (codex
            // review 30, finding 3).
            if ((size & 1) && (at + size >= file.length || file[at + size] != '\n'))
            {
                complete = false;
                break;
            }
            auto member = file[at .. at + size];
            const name = header[0 .. 16];
            static bool named(scope const(ubyte)[] field, string reserved) @safe pure nothrow @nogc
            {
                if (field.length < reserved.length || field[0 .. reserved.length] != cast(const(ubyte)[]) reserved)
                    return false;
                foreach (c; field[reserved.length .. $])
                    if (c != ' ')
                        return false;
                return true;
            }
            // A BSD name (`#1/<length>`) is the payload's first bytes,
            // judged before they are skipped (agy review 30, finding 5).
            const(ubyte)[] bsdName;
            if (name[0 .. 3] == cast(const(ubyte)[]) "#1/")
            {
                bool whole;
                const nameLength = decimal(name[3 .. 16], whole);
                if (!whole || nameLength > member.length)
                {
                    complete = false;
                    break;
                }
                bsdName = member[0 .. nameLength];
                member = member[nameLength .. $];
            }
            // A GNU long name (`/<offset>`) is read from the `//` table,
            // which must come before it and hold the offset.
            if (name[0] == '/' && name[1] >= '0' && name[1] <= '9')
            {
                bool whole;
                const offset = decimal(name[1 .. 16], whole);
                if (!whole || !longNamesRead || offset >= longNames)
                {
                    complete = false;
                    break;
                }
                // Its name ends `/\n` within the table (codex review 32,
                // blocker 3).
                bool ended;
                foreach (k; longNamesAt + offset .. longNamesAt + longNames - 1)
                    if (file[k] == '/' && file[k + 1] == '\n')
                    {
                        ended = true;
                        break;
                    }
                    else if (file[k] == '\n')
                        break;
                if (!ended)
                {
                    complete = false;
                    break;
                }
            }
            // A BSD name, its NUL padding dropped, is one of the symbol
            // tables' names exactly.
            static bool symdef(scope const(ubyte)[] n) @safe pure nothrow @nogc
            {
                while (n.length && n[$ - 1] == 0)
                    n = n[0 .. $ - 1];
                foreach (t; ["__.SYMDEF", "__.SYMDEF SORTED", "__.SYMDEF_64", "__.SYMDEF_64 SORTED"])
                    if (n == cast(const(ubyte)[]) t)
                        return true;
                return false;
            }
            // The symbol table (`/`, `/SYM64/`, `__.SYMDEF` and its sorted
            // and 64-bit forms, by name or by BSD name) is the first member,
            // and the long-name table (`//`) comes before any name it holds:
            // they hold no object, and a member named so elsewhere, or one
            // whose name only begins so (`__.SYMDEFx.o`), is an object
            // (codex review 31, blocker 2).
            // The long-name table comes before every object: a member named
            // `//` after one is an object the linker reads (codex review 32,
            // blocker 3).
            const longTable = named(name, "//") && !objectSeen && !longNamesRead;
            if (longTable)
            {
                longNames = member.length;
                longNamesAt = at;
                longNamesRead = true;
            }
            const first = !membersSeen++;
            const table = longTable || first && (named(name, "/") || named(name, "/SYM64/")
                || named(name, "__.SYMDEF") || named(name, "__.SYMDEF SORTED") || named(name, "__.SYMDEF_64")
                || named(name, "__.SYMDEF_64 SORTED") || symdef(bsdName));
            if (!table)
            {
                objectSeen = true;
                foreach (n; objectLibraries(member, complete))
                    add(n);
            }
            at += size + (size & 1);
        }
        if (at < file.length && at + 60 > file.length)
            complete = false; // a header cut short
        return names;
    }
    foreach (n; objectLibraries(file, complete))
        add(n);
    return names;
}

// An object's names; `complete` cleared when it is an ELF object this
// does not read whole.
private string[] objectLibraries(scope const(ubyte)[] o, ref bool complete) @safe pure nothrow
{
    // LLVM bitcode, bare or wrapped, keeps its names in its metadata.
    if (o.length >= 4 && (o[0 .. 4] == cast(const(ubyte)[]) "BC\xc0\xde"
            || o[0 .. 4] == cast(const(ubyte)[]) "\xde\xc0\x17\x0b"))
    {
        complete = false;
        return null;
    }
    // A Mach-O object names its libraries in `LC_LINKER_OPTION` commands.
    if (o.length >= 4 && (o[0 .. 4] == cast(const(ubyte)[]) "\xcf\xfa\xed\xfe"))
        return machOLibraries(o, complete);
    if (o.length >= 4 && (o[0 .. 4] == cast(const(ubyte)[]) "\xce\xfa\xed\xfe"
            || o[0 .. 4] == cast(const(ubyte)[]) "\xfe\xed\xfa\xce" || o[0 .. 4] == cast(const(ubyte)[]) "\xfe\xed\xfa\xcf"
            || o[0 .. 4] == cast(const(ubyte)[]) "\xca\xfe\xba\xbe" || o[0 .. 4] == cast(const(ubyte)[]) "\xca\xfe\xba\xbf"))
    {
        complete = false; // 32-bit, big-endian or universal Mach-O: unread
        return null;
    }
    // A COFF object names its libraries in `.drectve` (`/DEFAULTLIB:`), not
    // read here: its machine (x86-64, x86, ARM64, ARM64EC, ARMv7) or the
    // anonymous header of a big object (codex review 30, finding 3).
    if (o.length >= 4)
    {
        const machine = cast(ushort)(o[0] | o[1] << 8);
        if (machine == 0x8664 || machine == 0x14c || machine == 0xaa64 || machine == 0xa641 || machine == 0x1c4
                || o[0 .. 4] == cast(const(ubyte)[]) "\0\0\xff\xff")
        {
            complete = false;
            return null;
        }
    }
    const elf = o.length >= 4 && o[0 .. 4] == cast(const(ubyte)[]) "\x7fELF";
    // Bytes of no format read here (a linker script such as `GROUP(...)`
    // named `.o`) may name inputs: not read whole (codex review 31, blocker
    // 2).
    if (!elf)
    {
        complete = false;
        return null;
    }
    // ELF64, little-endian, only.
    if (o.length < 64 || o[4] != 2 || o[5] != 1)
    {
        complete = false;
        return null;
    }
    const shoff = le!ulong(o, 0x28);
    const shentsize = le!ushort(o, 0x3a);
    ulong shnum = le!ushort(o, 0x3c);
    // The section headers lie within the file before any is read: section
    // zero too, whose `sh_size` is the count under extended numbering (agy
    // and codex review 29; agy review 30, finding 1; codex review 30,
    // finding 3). No section headers at all name none.
    if (shoff == 0 && shnum == 0)
        return null;
    if (shentsize < 64 || shoff == 0 || shoff > o.length || o.length - shoff < shentsize)
    {
        complete = false;
        return null;
    }
    if (shnum == 0)
    {
        shnum = le!ulong(o, cast(size_t) shoff + 0x20);
        if (shnum == 0)
        {
            complete = false;
            return null;
        }
    }
    if (shnum > (o.length - shoff) / shentsize)
    {
        complete = false;
        return null;
    }
    string[] names;
    foreach (i; 0 .. shnum)
    {
        const h = shoff + i * shentsize;
        if (le!uint(o, h + 4) != shtDependentLibraries)
            continue;
        const offset = le!ulong(o, h + 0x18);
        const size = le!ulong(o, h + 0x20);
        // SHF_COMPRESSED: its bytes are no names (agy review 29).
        if ((le!ulong(o, h + 0x08) & 0x800) != 0 || offset > o.length || size > o.length - offset)
        {
            complete = false;
            continue;
        }
        size_t start = cast(size_t) offset;
        const end = cast(size_t)(offset + size);
        foreach (j; start .. end)
            if (o[j] == 0)
            {
                // An empty name is one the linker searches for as
                // `lib.so`, `lib.a`: not one this reader models (codex review
                // 32, blocker 3).
                if (j > start)
                    names ~= cast(string) o[start .. j].idup;
                else
                    complete = false;
                start = j + 1;
            }
        if (start < end)
            complete = false; // a last name with no terminator
    }
    return names;
}

// A 64-bit little-endian Mach-O object's names: each `LC_LINKER_OPTION`
// whose strings are all `-l<name>`; any other option (`-framework`), or a
// malformed command, is not read (codex review 30, finding 3).
private string[] machOLibraries(scope const(ubyte)[] o, ref bool complete) @safe pure nothrow
{
    enum uint lcLinkerOption = 0x2d;
    if (o.length < 32)
    {
        complete = false;
        return null;
    }
    const ncmds = le!uint(o, 16), sizeofcmds = le!uint(o, 20);
    if (sizeofcmds > o.length - 32)
    {
        complete = false;
        return null;
    }
    string[] names;
    size_t at = 32;
    const end = 32 + cast(size_t) sizeofcmds;
    foreach (i; 0 .. ncmds)
    {
        if (at > end || end - at < 8)
        {
            complete = false;
            return names;
        }
        const cmd = le!uint(o, at), cmdsize = le!uint(o, at + 4);
        if (cmdsize < 8 || cmdsize > end - at)
        {
            complete = false;
            return names;
        }
        if (cmd == lcLinkerOption && cmdsize < 12)
        {
            complete = false; // no room for its count (codex review 31)
            return names;
        }
        if (cmd == lcLinkerOption)
        {
            const body = o[at + 8 .. at + cmdsize];
            const count = le!uint(body, 0);
            size_t s = 4;
            foreach (k; 0 .. count)
            {
                size_t e = s;
                while (e < body.length && body[e] != 0)
                    ++e;
                if (e >= body.length)
                {
                    complete = false;
                    return names;
                }
                const option = body[s .. e];
                if (option.length > 2 && option[0 .. 2] == cast(const(ubyte)[]) "-l")
                    names ~= cast(string) option[2 .. $].idup;
                else
                    complete = false;
                s = e + 1;
            }
        }
        at += cmdsize;
    }
    // The commands fill the area the header declares (codex review 32,
    // blocker 3).
    if (at != end)
        complete = false;
    return names;
}

private T le(T)(scope const(ubyte)[] b, size_t at) @safe pure nothrow @nogc
{
    T v;
    if (at > b.length || T.sizeof > b.length - at)
        return 0;
    foreach (k; 0 .. T.sizeof)
        v |= cast(T)(cast(T) b[at + k] << (8 * k));
    return v;
}

// An `ar` header's decimal field, space-padded.
private size_t decimal(scope const(ubyte)[] field) @safe pure nothrow @nogc
{
    bool whole;
    return decimal(field, whole);
}

// ditto; `whole` when it is at least one digit, then spaces only, and fits.
private size_t decimal(scope const(ubyte)[] field, out bool whole) @safe pure nothrow @nogc
{
    size_t n, digits;
    foreach (i, c; field)
    {
        if (c >= '0' && c <= '9' && digits == i)
        {
            if (n > (size_t.max - (c - '0')) / 10)
                return 0;
            n = n * 10 + (c - '0');
            ++digits;
        }
        else if (c != ' ')
            return 0;
    }
    whole = digits > 0;
    return n;
}

///
@("build_graph.deplibs.dependentLibraries")
@safe pure nothrow unittest
{
    // A minimal ELF64 object: its header, a `.deplibs` section's bytes, and
    // two section headers (the null one and the `.deplibs` one).
    ubyte[] elf = new ubyte[64];
    elf[0 .. 4] = cast(const(ubyte)[]) "\x7fELF";
    elf[4] = 2;
    elf[5] = 1;
    const data = cast(const(ubyte)[]) "z\0ws2_32\0z\0";
    const dataAt = elf.length;
    elf ~= data;
    while (elf.length % 8)
        elf ~= 0;
    const shoff = elf.length;
    elf ~= new ubyte[128];
    void put(T)(size_t at, T v)
    {
        foreach (k; 0 .. T.sizeof)
            elf[at + k] = cast(ubyte)(v >> (8 * k));
    }
    put!ulong(0x28, shoff);
    put!ushort(0x3a, 64);
    put!ushort(0x3c, 2);
    put!uint(shoff + 64 + 4, shtDependentLibraries);
    put!ulong(shoff + 64 + 0x18, dataAt);
    put!ulong(shoff + 64 + 0x20, data.length);
    assert(dependentLibraries(elf) == ["z", "ws2_32"]);

    // The same object as an archive's member, after a symbol table.
    string field(string s, size_t width)
    {
        while (s.length < width)
            s ~= ' ';
        return s;
    }
    string sizeOf(size_t n)
    {
        string s;
        do
            s = cast(char)('0' + n % 10) ~ s;
        while ((n /= 10) != 0);
        return s;
    }
    ubyte[] ar = cast(ubyte[]) "!<arch>\n".dup;
    ar ~= cast(const(ubyte)[]) (field("/", 48) ~ field("4", 10) ~ "`\n");
    ar ~= [0, 0, 0, 0];
    ar ~= cast(const(ubyte)[]) (field("m.o/", 48) ~ field(sizeOf(elf.length), 10) ~ "`\n");
    ar ~= elf;
    assert(dependentLibraries(ar) == ["z", "ws2_32"]);

    assert(dependentLibraries(cast(const(ubyte)[]) "not an object") is null);
    assert(dependentLibraries(elf[0 .. 70]) is null); // its section headers cut off
}

/// BGK9 (codex review 28): names not read whole are no known empty list. An
/// ELF object outside the subset read, or one malformed, is incomplete; a
/// file that is no ELF object names none, completely.
@("build_graph.deplibs.dependentLibraries.completeness")
@safe pure nothrow unittest
{
    bool whole;
    // Not ELF: not read (codex review 31, blocker 2).
    assert(dependentLibraries(cast(const(ubyte)[]) "plain bytes", whole) is null && !whole);
    // ELF32: its names, if any, are not read.
    ubyte[] elf32 = new ubyte[64];
    elf32[0 .. 4] = cast(const(ubyte)[]) "\x7fELF";
    elf32[4] = 1;
    elf32[5] = 1;
    assert(dependentLibraries(elf32, whole) is null && !whole);
    // Big-endian ELF64 likewise.
    ubyte[] elfBig = elf32.dup;
    elfBig[4] = 2;
    elfBig[5] = 2;
    assert(dependentLibraries(elfBig, whole) is null && !whole);
    // A truncated ELF64 header.
    assert(dependentLibraries(elf32[0 .. 16], whole) is null && !whole);
    // An archive whose member is cut short.
    ubyte[] ar = cast(ubyte[]) "!<arch>\n".dup;
    ubyte[] header = new ubyte[60];
    header[] = ' ';
    header[0 .. 2] = cast(const(ubyte)[]) "m/";
    header[48 .. 51] = cast(const(ubyte)[]) "100";
    ar ~= header;
    ar ~= cast(const(ubyte)[]) "short";
    assert(dependentLibraries(ar, whole) is null && !whole);
}

/// BGK9 (codex and agy review 29): every form the linker reads names from
/// is read, or said not to be.
@("build_graph.deplibs.dependentLibraries.everyForm")
@safe pure unittest
{
    import std.format : format;

    // An ELF64 object of one `.deplibs` section holding `data`, its flags
    // `flags`; with `extended`, its section count in section zero instead.
    static ubyte[] elf(const(ubyte)[] data, ulong flags = 0, bool extended = false)
    {
        ubyte[] o = new ubyte[64];
        o[0 .. 4] = cast(const(ubyte)[]) "\x7fELF";
        o[4] = 2;
        o[5] = 1;
        const dataAt = o.length;
        o ~= data;
        while (o.length % 8)
            o ~= 0;
        const shoff = o.length;
        o ~= new ubyte[128];
        void put(T)(size_t at, T v)
        {
            foreach (k; 0 .. T.sizeof)
                o[at + k] = cast(ubyte)(v >> (8 * k));
        }
        put!ulong(0x28, shoff);
        put!ushort(0x3a, 64);
        if (extended)
            put!ulong(shoff + 0x20, 2); // section zero's sh_size
        else
            put!ushort(0x3c, 2);
        put!uint(shoff + 64 + 4, shtDependentLibraries);
        put!ulong(shoff + 64 + 0x08, flags);
        put!ulong(shoff + 64 + 0x18, dataAt);
        put!ulong(shoff + 64 + 0x20, data.length);
        return o;
    }
    static ubyte[] member(string header0, const(ubyte)[] payload, string terminator = "`\n")
    {
        string h = format("%-16s%-12s%-6s%-6s%-8s%-10s", header0, "0", "0", "0", "644", payload.length) ~ terminator;
        return cast(ubyte[]) h.dup ~ payload ~ (payload.length & 1 ? cast(const(ubyte)[]) "\n" : null);
    }
    bool whole;
    const names = cast(const(ubyte)[]) "foo\0";
    // Extended numbering: read.
    assert(dependentLibraries(elf(names, 0, true), whole) == ["foo"] && whole);
    // Compressed, or a name with no terminator: not read whole.
    assert(dependentLibraries(elf(names, 0x800), whole) is null && !whole);
    assert(dependentLibraries(elf(cast(const(ubyte)[]) "foo"), whole) == [] && !whole);
    // An archive: a whole header read; a BSD name skipped to its object.
    auto o = elf(names);
    assert(dependentLibraries(cast(ubyte[]) "!<arch>\n".dup ~ member("x.o/", o), whole) == ["foo"] && whole);
    assert(dependentLibraries(cast(ubyte[]) "!<arch>\n".dup ~ member("#1/4", cast(ubyte[]) "x.o\0".dup ~ o), whole)
        == ["foo"] && whole);
    // A header without its terminator, a thin archive, bitcode: not read.
    assert(dependentLibraries(cast(ubyte[]) "!<arch>\n".dup ~ member("x.o/", o, "  "), whole) is null && !whole);
    assert(dependentLibraries(cast(const(ubyte)[]) "!<thin>\n", whole) is null && !whole);
    assert(dependentLibraries(cast(const(ubyte)[]) "BC\xc0\xde....", whole) is null && !whole);
    // Codex review 32, blocker 3: an empty name; a `//` member after an
    // object, which the linker reads as one; a long name whose `/\n` the
    // table lacks.
    assert(!dependentLibraries(elf(cast(const(ubyte)[]) "\0"), whole).length && !whole, "an empty name read whole");
    const arch = cast(const(ubyte)[]) "!<arch>\n";
    assert(dependentLibraries(arch ~ member("x.o/", elf(null)) ~ member("//", o), whole) == ["foo"] && whole,
        "a `//` member after an object was skipped");
    assert(dependentLibraries(arch ~ member("//", cast(const(ubyte)[]) "x.o\n") ~ member("/0", elf(null)), whole)
        is null && !whole, "a long name without its terminator read whole");
}

/// BGK9 (codex and agy review 30): section zero is bounded before it is
/// read, archive framing and reserved names are exact, and a Mach-O object's
/// linker options are read.
@("build_graph.deplibs.dependentLibraries.review30Forms")
@safe pure unittest
{
    import std.format : format;

    static void put(T)(ubyte[] o, size_t at, T v)
    {
        foreach (k; 0 .. T.sizeof)
            o[at + k] = cast(ubyte)(v >> (8 * k));
    }
    static ubyte[] header()
    {
        ubyte[] o = new ubyte[64];
        o[0 .. 4] = cast(const(ubyte)[]) "\x7fELF";
        o[4] = 2;
        o[5] = 1;
        return o;
    }
    bool whole;
    // Extended numbering with section zero cut short: not known empty.
    {
        auto o = header() ~ new ubyte[16];
        put!ulong(o, 0x28, 64);
        put!ushort(o, 0x3a, 64);
        assert(dependentLibraries(o, whole) is null && !whole, "a cut section zero read as empty");
    }
    // A section header offset near the top of the address space: no crash.
    {
        auto o = header();
        put!ulong(o, 0x28, ulong.max - 0x22);
        put!ushort(o, 0x3a, 64);
        assert(dependentLibraries(o, whole) is null && !whole);
    }
    // Section headers at offset zero: the ELF header itself, not read.
    {
        auto o = header() ~ new ubyte[128];
        put!ushort(o, 0x3a, 64);
        put!ushort(o, 0x3c, 2);
        assert(dependentLibraries(o, whole) is null && !whole);
    }
    static ubyte[] member(string name, const(ubyte)[] payload, bool pad = true)
    {
        string h = format("%-16s%-12s%-6s%-6s%-8s%-10s`\n", name, "0", "0", "0", "644", payload.length);
        return cast(ubyte[]) h.dup ~ payload ~ (pad && payload.length & 1 ? cast(const(ubyte)[]) "\n" : null);
    }
    const arch = cast(const(ubyte)[]) "!<arch>\n";
    // An odd last member whose pad is missing.
    assert(dependentLibraries(arch ~ member("a/", cast(const(ubyte)[]) "abc", false), whole) is null && !whole,
        "a missing pad read whole");
    // A GNU long name with no `//` table before it.
    assert(dependentLibraries(arch ~ member("/0", cast(const(ubyte)[]) "ab"), whole) is null && !whole,
        "a long name with no table read whole");
    // ... and with one that holds it.
    assert(dependentLibraries(arch ~ member("//", cast(const(ubyte)[]) "x.o/\n") ~ member("/0", header()), whole) is null
        && whole);
    // A BSD symbol table, named by its BSD name, holding bytes that read
    // as an object not read whole (ELF32).
    {
        auto o = header();
        o[4] = 1;
        assert(dependentLibraries(arch ~ member("#1/16", cast(ubyte[]) "__.SYMDEF SORTED".dup ~ o), whole) is null
            && whole, "a BSD-named symbol table read as an object");
        assert(dependentLibraries(arch ~ member("__.SYMDEF", o), whole) is null && whole,
            "a plain __.SYMDEF read as an object");
    }
    // A 64-bit Mach-O object's `LC_LINKER_OPTION`: `-lfoo` read, a
    // framework not.
    static ubyte[] machO(string[] options)
    {
        ubyte[] cmd = new ubyte[12];
        put!uint(cmd, 0, 0x2d);
        put!uint(cmd, 8, cast(uint) options.length);
        foreach (s; options)
            cmd ~= cast(const(ubyte)[]) s ~ cast(ubyte) 0;
        while (cmd.length % 8)
            cmd ~= 0;
        put!uint(cmd, 4, cast(uint) cmd.length);
        ubyte[] o = new ubyte[32];
        o[0 .. 4] = cast(const(ubyte)[]) "\xcf\xfa\xed\xfe";
        put!uint(o, 16, 1);
        put!uint(o, 20, cast(uint) cmd.length);
        return o ~ cmd;
    }
    assert(dependentLibraries(machO(["-lfoo"]), whole) == ["foo"] && whole, "a Mach-O linker option unread");
    assert(!dependentLibraries(machO(["-framework", "Foo"]), whole).length && !whole);
    // A COFF object: not read.
    assert(dependentLibraries(cast(const(ubyte)[]) "\x64\x86\x01\x00....", whole) is null && !whole,
        "a COFF object read as naming none");
    // A member whose name only begins as a symbol table's, or a symbol
    // table's name past the first member: an object (codex review 31).
    {
        auto o = header();
        o[4] = 1; // ELF32: not read whole
        assert(dependentLibraries(arch ~ member("/", cast(const(ubyte)[]) "\0\0\0\0") ~ member("__.SYMDEFx.o/", o), whole)
            is null && !whole, "a member named like a symbol table was skipped");
        assert(dependentLibraries(arch ~ member("x.o/", header()) ~ member("/", o), whole) is null && !whole,
            "a symbol table's name past the first member was skipped");
    }
    // Commands that leave part of their declared area unread.
    {
        auto m = machO(["-lfoo"]);
        put!uint(m, 20, cast(uint)(m.length - 32 + 8));
        m ~= new ubyte[8];
        assert(!dependentLibraries(m, whole).length || !whole, "a command area not filled read whole");
        assert(!whole, "a command area not filled read whole");
    }
    // A linker option command too short for its count.
    {
        auto m = machO([]);
        put!uint(m, 32 + 4, 8);
        assert(!dependentLibraries(m, whole).length && !whole, "a linker option with no count read whole");
    }
    // Other Mach-O forms: not read.
    assert(dependentLibraries(cast(const(ubyte)[]) "\xca\xfe\xba\xbe....", whole) is null && !whole);
}

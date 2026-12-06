/**
A D source file with the inside of some function bodies masked: the text a
dependant's compile depends on when it never reads those bodies (build-graph
SPEC BGK10).

A compiler with `-makedeps-bodies` lists, for each module a compile imported
without compiling it, the function bodies the compile parsed but never
analysed. Such a body changes the compile's output only through what lies
outside it and whether it parses. So $(LREF maskBodies) writes the file with
the inside of each listed body replaced by what the compile can see of it:
its kind (`{ … }`, or `=> …;`) and how many lines it spans. A build tool keys
the dependant on that text instead of the file's bytes.

Only whole lines are masked: those strictly between a body's first line and
its last. Both of those lines are kept, whatever else they hold, and so is
every other line, so every token outside the bodies keeps its line and its
column, and every line a diagnostic can show is shown alike. A body is
masked only when its content cannot reach outside it:

$(LIST
    * it starts with `{` and ends with the `}` that closes it, or starts with
        `=>` and ends with the first `;` outside brackets, as DMD's lexer
        reads it, with no lexical error, `#line` directive or `__EOF__`
        inside it;
    * it spans three lines at least, so that a line lies between its first
        and its last;
    * it holds no identifier that starts with `__`, as the compiler's own do,
        and no `invariant`: both can change state the compiler keeps for
        every file;
    * it parses without a diagnostic, as the caller's parser decides.
)

A file that starts with a byte order mark, or in UTF-16 or UTF-32, is never
masked: DMD converts it before it lexes, so its offsets are not the file's.
Nor is a file where DMD's lexer finds a `#line`, however spelled: after the directive a location
need not name its bytes.

The bodies are located by the text between the masks, never by their offsets
in another file: the first body starts where the text before it ends, and so
on. So a file whose bodies changed inside, but nothing else, masks to the
same text, and one that changed anywhere else masks to different text or not
at all.
*/
module sparkles.d_source.bodies;

// Module-level imports, never `imported!"…".X` in a declaration: the frontend
// (LDC 1.43 and DMD 2.115) then marks `object`, where the template lives, as
// needing a ModuleInfo when the module it imports does, and so every module
// analysed after, whether or not anything compiles it. Reduced:
//   ctor.d:   module ctor; struct T { } static this() { }
//   header.d: module header; enum x = 1;
//   main.d:   void f(imported!"ctor".T t) { } void main() { import header; }
// `main.d ctor.d` does not link (ModuleInfo for `header`); with `import ctor`
// instead, it does.
import dmd.errorsink : ErrorSink;
import dmd.tokens : TOK;

/// A function body, as `-makedeps-bodies` lists it: the byte offsets of its
/// first and last tokens in its file.
struct BodySpan
{
    uint first; ///
    uint last;  /// inclusive
}

/// A masked body: the byte offset of its first token, and of the last byte
/// it masks, the newline that ends the line before its last.
struct MaskedSpan
{
    uint first; ///
    uint end;   /// inclusive
}

/// How a body begins: with a block, or as a shortened function's `=> …;`.
enum BodyKind : ubyte
{
    block,     /// `{ … }`
    shortened, /// `=> …;`
}

/// Decides whether a body's text, from its first token to its last, parses
/// without a diagnostic.
alias BodyParses = bool delegate(const(char)[] text, BodyKind kind) @safe;

/**
Writes `source` to `sink` with each of `masks` masked, in the form BGK10
keys on, and returns whether every one could be.

`masks` are in ascending order, and give the bodies' places in the file the
compiler read, which need not be `source`: the text between two masks has
the length it had there, and each body is found where that text ends. A
body that is not there, or cannot be masked (see the module documentation),
fails the whole file, which then keys the compile by its bytes. `located`
receives the masks as they lie in `source`.

The output is unambiguous: each piece of kept text is prefixed by its
length, and each mask is a line of its own.
*/
bool maskBodies(const(char)[] source, const(MaskedSpan)[] masks, scope BodyParses parses,
    scope void delegate(const(char)[] piece) @safe sink) @safe
{
    MaskedSpan[] located;
    return maskBodies(source, masks, parses, sink, located);
}

/// ditto
bool maskBodies(const(char)[] source, const(MaskedSpan)[] masks, scope BodyParses parses,
    scope void delegate(const(char)[] piece) @safe sink, out MaskedSpan[] located) @safe
{
    import std.conv : text;

    if (!maskable(source))
        return false;
    // Each body, found where the text before it ends.
    Found[] found;
    {
        auto scanner = BodyScanner(source);
        size_t at;    // where the next kept text starts in `source`
        size_t oldAt; // and in the file the masks describe
        foreach (mask; masks)
        {
            if (mask.first < oldAt || mask.end <= mask.first)
                return false;
            Found f;
            if (!scanner.find(at + (mask.first - oldAt), f))
                return false;
            found ~= f;
            at = f.end + 1;
            oldAt = mask.end + 1;
        }
    }
    foreach (ref f; found)
        if (!parses(source[f.first .. f.last + 1], f.kind))
            return false;
    foreach (ref f; found)
        located ~= MaskedSpan(cast(uint) f.first, cast(uint) f.end);
    sink("d-masked-bodies 4\n");
    size_t at;
    foreach (ref f; found)
    {
        sink(text("k ", f.start - at, "\n"));
        sink(source[at .. f.start]);
        sink(text("m ", f.kind == BodyKind.block ? "{" : "=>", " ", f.lines, " ", f.depth, "\n"));
        at = f.end + 1;
    }
    sink(text("k ", source.length - at, "\n"));
    sink(source[at .. $]);
    return true;
}

/**
The masks of `listed`, the bodies the compiler listed for `source`, the
file it read: each body that $(LREF maskBodies) can mask, in order.
*/
MaskedSpan[] maskableSpans(const(char)[] source, const(BodySpan)[] listed, scope BodyParses parses) @safe
{
    if (!maskable(source))
        return null;
    Found[] held;
    {
        auto scanner = BodyScanner(source);
        uint after; // the first byte after the last body held
        foreach (span; listed)
        {
            if (span.first < after || span.last < span.first || span.last >= source.length)
                continue;
            Found f;
            if (!scanner.find(span.first, f) || f.last != span.last)
                continue;
            held ~= f;
            after = span.last + 1;
        }
    }
    MaskedSpan[] masks;
    foreach (ref f; held)
        if (parses(source[f.first .. f.last + 1], f.kind))
            masks ~= MaskedSpan(cast(uint) f.first, cast(uint) f.end);
    return masks;
}

///
@("d_source.bodies.maskBodies.bodyEdits")
@safe unittest
{
    import std.conv : text;

    bool parses(const(char)[], BodyKind) => true;
    string masked(string source, const(MaskedSpan)[] masks)
    {
        string s;
        return maskBodies(source, masks, &parses, (const(char)[] p) { s ~= p; }) ? s : null;
    }

    enum before = "int f()\n{\n    return 1;\n}\nint g() =>\n    1 +\n    1;\nenum x = 3;\n";
    const masks = maskableSpans(before, [BodySpan(8, 24), BodySpan(34, 50)], &parses);
    assert(masks == [MaskedSpan(8, 23), MaskedSpan(34, 44)], masks.text);
    // Other lines between the first and the last: the same text.
    assert(masked("int f()\n{\n    return 1 + 41;\n}\nint g() =>\n    2 *\n    1;\nenum x = 3;\n", masks)
        == masked(before, masks));
    // A line more, a first or last line changed, and a change outside.
    assert(masked("int f()\n{\n    return 1;\n\n}\nint g() =>\n    1 +\n    1;\nenum x = 3;\n", masks)
        != masked(before, masks));
    assert(masked("int f()\n{ \n    return 1;\n}\nint g() =>\n    1 +\n    1;\nenum x = 3;\n", masks)
        != masked(before, masks));
    assert(masked("int f()\n{\n    return 1;\n}\nint g() =>\n    1 +\n    2;\nenum x = 3;\n", masks)
        != masked(before, masks));
    assert(masked("int f()\n{\n    return 1;\n}\nint g() =>\n    1 +\n    1;\nenum x = 4;\n", masks)
        != masked(before, masks));
}

/// A span that is no whole body, one on fewer than three lines, one holding
/// `#line`, and a file with a byte order mark are not maskable.
@("d_source.bodies.maskableSpans.rejects")
@safe unittest
{
    bool parses(const(char)[], BodyKind) => true;
    enum three = "void f() {\n    a();\n}\n";
    assert(maskableSpans(three, [BodySpan(9, 20)], &parses) == [MaskedSpan(9, 19)]);
    assert(!maskableSpans("void f() { a(); }\n", [BodySpan(9, 16)], &parses).length, "one line");
    assert(!maskableSpans("void f() {\n}\n", [BodySpan(9, 11)], &parses).length, "two lines");
    // A brace in a string is no brace.
    enum quoted = "void f() {\n    auto s = \"}\";\n}\n";
    assert(maskableSpans(quoted, [BodySpan(9, 29)], &parses).length == 1);
    assert(!maskableSpans(quoted, [BodySpan(9, 24)], &parses).length);
    // `#line` renumbers what follows.
    assert(!maskableSpans("void f() {\n#line 40\n}\n", [BodySpan(9, 20)], &parses).length);
    assert(!maskableSpans("#line 7\n" ~ three, [BodySpan(17, 28)], &parses).length, "#line anywhere");
    assert(maskableSpans("// #line\n" ~ three, [BodySpan(18, 29)], &parses).length == 1, "a comment");
    assert(maskableSpans("#!/usr/bin/dub\n" ~ three, [BodySpan(24, 35)], &parses).length == 1, "a shebang");
    assert(!maskableSpans("enum q = q{\n#line 3\n};\n" ~ three, [BodySpan(32, 43)], &parses).length, "a token string");
    foreach (directive; ["#/**/line 2", "#\t/+ +/ line 2", "# \v line 2", "#line __LINE__"])
        assert(!maskableSpans("void f() {\n" ~ directive ~ "\n}\n",
            [BodySpan(9, cast(uint)(12 + directive.length))], &parses).length, directive);
    // Nor is an edit that brings one in, or a name of the compiler's.
    foreach (edit; ["#/**/line 2", "int __anonBitField_L5_C16;", "alias s = q{ __x };", "struct S { invariant { } }", "struct S { int : 0; }",
            "f(i\"$(__x)\");"])
        assert(!maskBodies("void f() {\n" ~ edit ~ "\n}\n", [MaskedSpan(9, 19)], &parses,
            (const(char)[] p) {}), edit);
    assert(!maskableSpans("void f() {\nint __anonX;\n}\n", [BodySpan(9, 24)], &parses).length);
    assert(!maskableSpans("\xEF\xBB\xBF" ~ three, [BodySpan(12, 23)], &parses).length, "a byte order mark");
    // What the parser rejects.
    assert(!maskableSpans(three, [BodySpan(9, 20)], (const(char)[] t, BodyKind k) => false).length);
}

/// A body that changed and now ends elsewhere still masks, if the text
/// around its inside is the same: it is found by the text before it.
@("d_source.bodies.maskBodies.longerBody")
@safe unittest
{
    bool parses(const(char)[], BodyKind) => true;
    string masked(string source, const(MaskedSpan)[] masks, out MaskedSpan[] located)
    {
        string s;
        return maskBodies(source, masks, &parses, (const(char)[] p) { s ~= p; }, located) ? s : null;
    }

    enum before = "void f() {\n    a();\n}\nvoid g() {\n    b();\n}\n";
    const masks = maskableSpans(before, [BodySpan(9, 20), BodySpan(31, 42)], &parses);
    assert(masks == [MaskedSpan(9, 19), MaskedSpan(31, 41)]);
    MaskedSpan[] was, now;
    const old = masked(before, masks, was);
    assert(was == masks);
    enum after = "void f() {\n    a(); a(); a();\n}\nvoid g() {\n    bb();\n}\n";
    assert(masked(after, masks, now) == old);
    assert(now == [MaskedSpan(9, 29), MaskedSpan(41, 52)]);
    // A body that closes early, with code after it on its new last line.
    assert(masked("void f() {\n    a(); } int y; void z() {\n}\nvoid g() {\n    b();\n}\n", masks, now) is null);
}

/// The last line is kept as it is, but lexes alike only from the same state:
/// a string, comment or bracket the masked lines leave open would make it
/// close the body elsewhere, and turn what follows into code.
@("d_source.bodies.maskBodies.lastLineStartsAsCode")
@safe unittest
{
    import std.string : indexOf, lastIndexOf;

    bool parses(const(char)[], BodyKind) => true;
    bool masks(string source, const(MaskedSpan)[] spans)
        => maskBodies(source, spans, &parses, (const(char)[] p) {});
    enum last = `"; } int y = 7; //"; }` ~ "\n";
    // The whole last line is a string inside the body.
    enum inside = "void f()\n{\n    auto s =\n" ~ last;
    const spans = maskableSpans(inside, [BodySpan(cast(uint) inside.indexOf('{'), cast(uint) inside.lastIndexOf('}'))],
        &parses);
    assert(spans.length == 1);
    // A string opened above closes on it, and `y` is a module's variable.
    assert(!masks("void f()\n{\n    auto s = \"abc\n" ~ last, spans));
    enum opened = "void f()\n{\n    auto s = \"abc\n" ~ last;
    assert(!maskableSpans(opened, [BodySpan(cast(uint) opened.indexOf('{'), cast(uint) opened.indexOf('}'))],
        &parses).length);
    // A comment, likewise; and a bracket left open is a depth the mask keeps.
    assert(!masks("void f()\n{\n    /* abc\n" ~ last, spans));
    enum nested = "void f()\n{\n    if (x) {\n    }\n}\n";
    const flat = maskableSpans(nested, [BodySpan(cast(uint) nested.indexOf('{'), cast(uint) nested.lastIndexOf('}'))],
        &parses);
    assert(flat.length == 1);
    assert(!masks("void f()\n{\n    if (x) {\n    {\n}\n", flat), "a bracket left open");
}

// A file DMD converts before it lexes (a byte order mark, UTF-16 or UTF-32)
// has offsets that are not its bytes'; and after a `#line` directive, a
// location need not name its bytes, nor a generated name its place, in this
// file or another (anywhere in it, a string or a comment included).
private bool maskable(const(char)[] source) @safe
{
    if (source.length >= 3 && source[0 .. 3] == "\xEF\xBB\xBF"
        || source.length && (source[0] == '\0' || source[0] == '\xFE' || source[0] == '\xFF')
        || source.length > 1 && source[1] == '\0')
        return false;
    import sparkles.d_source.dmd_globals : withDmdGlobals;

    bool hash;
    foreach (c; source)
        hash = hash || c == '#';
    if (!hash)
        return true;
    bool plain;
    (() @trusted {
        auto buf = new char[](source.length + 1);
        buf[0 .. $ - 1] = source[];
        buf[$ - 1] = '\0';
        withDmdGlobals(() { plain = lexNoDirective(buf.ptr, source.length); });
    })();
    return plain;
}

/*
Whether DMD's lexer finds no special token sequence (`#line`) in a file. It
reads one, however spelled, between two tokens, so a `#` in no token and no
comment is one. A `#` in a token string or an interpolated string, which hold
tokens, counts too; a `#!` line at the start does not.
*/
private bool lexNoDirective(const(char)* base, size_t length) @system
{
    import dmd.lexer : Lexer;
    import dmd.location : Loc;
    import dmd.tokens : TOK;

    Loc._init();
    scope sink = new BodyLexSink;
    size_t end;
    if (length > 1 && base[0 .. 2] == "#!")
        while (end < length && base[end] != '\n')
            ++end;
    scope lexer = new Lexer(null, base, 0, length,
        /*doDocComment*/ false, /*commentToken*/ true, /*whitespaceToken*/ false, sink);
    while (true)
    {
        const tok = lexer.nextToken();
        if (sink.count || tok == TOK.pound)
            return false;
        const start = cast(size_t)(lexer.token.ptr - base);
        if (start > end)
            foreach (c; base[end .. start])
                if (c == '#')
                    return false;
        if (tok == TOK.endOfFile)
            return true;
        end = cast(size_t)(lexer.p - base);
        if (holdsTokens(base[start .. end], tok))
            foreach (c; base[start .. end])
                if (c == '#')
                    return false;
    }
}

// Whether a token is a string that holds tokens: `q{…}`, or interpolated.
private bool holdsTokens(const(char)[] token, TOK tok) @system
{
    import dmd.tokens : TOK;

    return tok == TOK.interpolated || tok == TOK.string_ && token.length > 1 && token[0 .. 2] == "q{";
}

/*
Whether lexing, parsing or copying a token can change the compiler's state
outside its body. DMD keeps one table of identifiers for every file, and the
first to enter a name says whether it is anonymous; every name it generates
starts with `__`, or is made of one. And copying an `invariant`, as a
template's instance does for every body it holds, takes a number from a
count of the whole process. Keywords and special tokens (`__traits`,
`__LINE__`) are not identifiers.
*/
private bool reachesOutside(const(char)[] token, TOK tok) @system
{
    import std.algorithm.searching : canFind, startsWith;
    import dmd.tokens : TOK;

    if (tok == TOK.invariant_)
        return true;
    if (tok == TOK.identifier)
        return token.startsWith("__");
    return holdsTokens(token, tok) && (token.canFind("__") || token.canFind("invariant"));
}


// A body found in a source: its first and last tokens, its kind, the lines
// masked, from `start` (after its first line's newline) to `end` (the newline
// before its last line), `lines` of them, and the depth of brackets its last
// line starts at.
private struct Found
{
    size_t first, last;
    BodyKind kind;
    size_t start, end;
    uint lines;
    int depth;
}

/*
Finds bodies in one source, through DMD's lexer and one copy of the text
that ends in the 0 byte the lexer stops at.
*/
private struct BodyScanner
{
    private char[] buf; // the source, then a 0 byte
    private size_t length;

    this(const(char)[] source) @safe pure nothrow
    {
        buf = new char[](source.length + 1);
        buf[0 .. source.length] = source[];
        buf[source.length] = '\0';
        length = source.length;
    }

    /*
    Whether a body that can be masked starts at `first`: `{` and its closing
    `}`, or `=>` and the first `;` outside brackets, with no lexical error and
    no `#line` or `__EOF__` between, over three lines at least, and no token
    or comment across the newline that ends its first line or the one that
    ends the line before its last. Its last line then starts as code, at a
    depth of brackets the mask records, and lexes alike whatever the lines
    between hold.
    */
    bool find(size_t first, out Found f) @safe
    {
        import sparkles.d_source.dmd_globals : withDmdGlobals;

        if (first >= length)
            return false;
        bool found;
        size_t last;
        BodyKind kind;
        // DMD's lexer reads the buffer, which ends in its 0 byte, by pointer.
        (() @trusted => withDmdGlobals(() { found = lexBody(buf.ptr, length, first, last, kind); }))();
        if (!found)
            return false;
        f.first = first;
        f.last = last;
        f.kind = kind;
        // The lines between the first and the last.
        size_t a = first, b = last;
        while (a < last && buf[a] != '\n')
            ++a;
        while (b > first && buf[b] != '\n')
            --b;
        if (a >= b)
            return false;
        f.start = a + 1;
        f.end = b;
        foreach (c; buf[f.start .. f.end + 1])
            if (c == '\n')
                ++f.lines;
        bool clean;
        int depth;
        (() @trusted => withDmdGlobals(() { clean = lexBoundaries(buf.ptr, length, first, last, a, b, depth); }))();
        f.depth = depth;
        return clean;
    }
}

/*
Whether no token or comment of the body from `first` to `last` spans the
newline at `a` or the one at `b`, and the depth of brackets at the first
token after `b`.
*/
private bool lexBoundaries(const(char)* base, size_t length, size_t first, size_t last, size_t a, size_t b,
    out int depth) @system
{
    import dmd.lexer : Lexer;
    import dmd.location : Loc;
    import dmd.tokens : TOK;

    Loc._init();
    scope sink = new BodyLexSink;
    scope lexer = new Lexer(null, base, first, length,
        /*doDocComment*/ false, /*commentToken*/ true, /*whitespaceToken*/ false, sink);
    int level;
    bool past;
    while (true)
    {
        const tok = lexer.nextToken();
        if (tok == TOK.endOfFile || sink.count)
            return false;
        const start = cast(size_t) (lexer.token.ptr - base);
        const end = cast(size_t) (lexer.p - base);
        if (start <= a && a < end || start <= b && b < end)
            return false;
        if (!past && start > b)
        {
            past = true;
            depth = level;
        }
        switch (tok)
        {
        case TOK.leftCurly, TOK.leftParenthesis, TOK.leftBracket:
            ++level;
            break;
        case TOK.rightCurly, TOK.rightParenthesis, TOK.rightBracket:
            --level;
            break;
        default:
            break;
        }
        if (start >= last)
            return past;
    }
}

private bool lexBody(const(char)* base, size_t length, size_t first, out size_t last, out BodyKind kind) @system
{
    import dmd.lexer : Lexer;
    import dmd.location : Loc;
    import dmd.tokens : TOK;

    // Every lexer adds its text to DMD's location table, and nothing holds
    // a location past this call (as in sparkles.unittest_layout.lint).
    Loc._init();
    scope sink = new BodyLexSink;
    scope lexer = new Lexer(null, base, first, length,
        /*doDocComment*/ false, /*commentToken*/ false, /*whitespaceToken*/ false, sink);
    TOK tok = lexer.nextToken();
    if (lexer.token.ptr != base + first)
        return false;
    if (tok == TOK.leftCurly)
        kind = BodyKind.block;
    else if (tok == TOK.goesTo)
        kind = BodyKind.shortened;
    else
        return false;
    const startLine = lexer.token.loc.linnum;
    const startName = lexer.token.loc.filename;
    int depth = kind == BodyKind.block ? 1 : 0;
    bool aggregate; // a type's body may hold a bit field from here on
    while (true)
    {
        tok = lexer.nextToken();
        if (tok == TOK.endOfFile || sink.count)
            return false;
        if (reachesOutside(base[lexer.token.ptr - base .. lexer.p - base], tok))
            return false;
        // An anonymous bit field (`int : 0;`) enters a generated `__` name into
        // the table of identifiers, and its tokens tell it from a base class or
        // a label only to a parser: no `:` at all after a type's keyword.
        if (tok == TOK.struct_ || tok == TOK.union_ || tok == TOK.class_)
            aggregate = true;
        else if (tok == TOK.colon && aggregate)
            return false;
        bool closes;
        switch (tok)
        {
        case TOK.leftCurly, TOK.leftParenthesis, TOK.leftBracket:
            ++depth;
            break;
        case TOK.rightCurly:
            --depth;
            closes = kind == BodyKind.block && depth == 0;
            break;
        case TOK.rightParenthesis, TOK.rightBracket:
            --depth;
            break;
        case TOK.semicolon:
            closes = kind == BodyKind.shortened && depth == 0;
            break;
        default:
            break;
        }
        if (depth < 0)
            return false;
        if (!closes)
            continue;
        // A `#line` directive between renumbers or renames what follows.
        size_t newlines;
        foreach (c; base[first .. lexer.token.ptr - base])
            if (c == '\n')
                ++newlines;
        const loc = lexer.token.loc;
        if (loc.linnum - startLine != newlines || loc.filename != startName)
            return false;
        last = lexer.token.ptr - base;
        return true;
    }
}

// Counts what the lexer reports, any kind.
private final class BodyLexSink : ErrorSink
{
    import core.stdc.stdarg : va_list;
    import dmd.location : Loc;

    size_t count;

nothrow:
extern (C++):
override:
    void verror(Loc loc, const(char)* format, va_list ap) { ++count; }
    void verrorSupplemental(Loc loc, const(char)* format, va_list ap) { }
    void vwarning(Loc loc, const(char)* format, va_list ap) { ++count; }
    void vwarningSupplemental(Loc loc, const(char)* format, va_list ap) { }
    void vmessage(Loc loc, const(char)* format, va_list ap) { }
    void vdeprecation(Loc loc, const(char)* format, va_list ap) { ++count; }
    void vdeprecationSupplemental(Loc loc, const(char)* format, va_list ap) { }
}

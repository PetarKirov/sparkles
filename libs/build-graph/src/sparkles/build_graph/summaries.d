/**
Planning's summaries of the files it scans (build-graph SPEC BGP3): what
planning extracts from a D file, without its tokens, and the layout lint's
verdict on it, each kept by the digest of the file's bytes so a later plan,
in any worktree, need not lex or parse it again.

A summary is a function of the file's bytes and the scanner that made it;
the store that keeps them ($(LREF PlanMemo)) names the scanner, and a
summary that does not decode is no summary.
*/
module sparkles.build_graph.summaries;

import std.conv : text, to;

import sparkles.d_source.mentions : ImportBinding, ImportDecl, IsVersionCandidate, IsVersionUse, Mention,
    ScannedSource, StringCondition, StringConditionKind, isVersionCandidates;

/// Values by key, kept across plans: the store's summaries, or none.
interface PlanMemo
{
    /// The value kept under `key`, or null.
    string get(string key) @safe;
    /// Keeps `value` under `key`; a store that cannot is silent.
    void put(string key, string value) @safe;
}

/// What planning reads of a D file: its scan without the tokens, and the
/// places `isVersion` may be instantiated, which stand for them.
struct ScanSummary
{
    ScannedSource scan;                 /// `tokens` and `unittestBlocks` empty
    IsVersionCandidate[] candidates;    ///
}

/// The summary of a full scan.
ScanSummary summarize(ScannedSource s) @safe
{
    ScanSummary r;
    r.candidates = isVersionCandidates(s);
    r.scan = s;
    r.scan.tokens = null;
    r.scan.unittestBlocks = null;
    return r;
}

/// A layout lint verdict (BGV5): whether it parsed, its findings, and the
/// answers to the questions it asked of other modules, which must hold for
/// the verdict to.
struct LayoutVerdict
{
    bool parsed;                 ///
    uint[] lines;                /// each finding's line
    string[] whats;              /// and message
    string[] asked;              /// each module whose presence it asked
    bool[] answers;              /// and the answer
}

// The encoding: each string as `<length>:<bytes>`, each number as `<n>;`.
private struct Writer
{
    string s;
    void str(scope const(char)[] v) @safe { s ~= text(v.length, ":", v); }
    void num(ulong v) @safe { s ~= text(v, ";"); }
}

private struct Reader
{
    string s;
    bool bad;

    ulong num() @safe
    {
        import std.string : indexOf;

        const at = s.indexOf(';');
        if (bad || at <= 0)
        {
            bad = true;
            return 0;
        }
        ulong v;
        try
            v = s[0 .. at].to!ulong;
        catch (Exception)
            bad = true;
        s = s[at + 1 .. $];
        return v;
    }

    string str() @safe
    {
        import std.string : indexOf;

        const at = s.indexOf(':');
        if (bad || at <= 0)
        {
            bad = true;
            return null;
        }
        size_t n;
        try
            n = s[0 .. at].to!size_t;
        catch (Exception)
        {
            bad = true;
            return null;
        }
        if (n > s.length - at - 1)
        {
            bad = true;
            return null;
        }
        const v = s[at + 1 .. at + 1 + n];
        s = s[at + 1 + n .. $];
        return v.length ? v : "";
    }
}

/// The summary as the store keeps it.
string encode(const ref ScanSummary m) @safe
{
    Writer w;
    w.str("scan 1");
    w.num(m.scan.moduleName !is null);
    w.str(m.scan.moduleName);
    w.num(m.scan.mentions.length);
    foreach (ref x; m.scan.mentions)
    {
        w.str(x.identifier);
        w.num(x.line);
        w.num(x.debug_);
    }
    w.num(m.scan.stringConditions.length);
    foreach (ref c; m.scan.stringConditions)
    {
        w.num(c.kind);
        w.num(c.line);
        w.num(c.insideUnittest);
    }
    w.num(m.scan.imports.length);
    foreach (ref i; m.scan.imports)
    {
        w.str(i.module_);
        w.num(i.renamed !is null);
        w.str(i.renamed);
        w.num(i.public_);
        w.num(i.static_);
        w.num(i.line);
        w.num(i.bindings.length);
        foreach (ref b; i.bindings)
        {
            w.str(b.name);
            w.str(b.alias_);
        }
    }
    w.num(m.scan.declaresIsVersion);
    w.num(m.scan.mixinImports.length);
    foreach (l; m.scan.mixinImports)
        w.num(l);
    w.num(m.candidates.length);
    foreach (ref c; m.candidates)
    {
        w.num(c.use.line);
        w.num(c.use.literal !is null);
        w.str(c.use.literal);
        w.num(c.use.literalArgument);
        w.str(c.name);
        w.num(c.qualified);
        w.str(c.qualifier);
    }
    return w.s;
}

/**
The digest of what a kept plan rests on in `m` (BGP5): the summary with every
line number zeroed, as lines are diagnostics, which no kept plan holds. An
edit that moves code without changing what planning extracts keeps it.
*/
ubyte[32] planningDigest(const ref ScanSummary m) @safe
{
    import std.traits : FieldNameTuple;

    // Every field is taken below: one added must be taken there too.
    static assert([FieldNameTuple!ScannedSource] == ["moduleName", "mentions", "stringConditions", "imports",
        "declaresIsVersion", "tokens", "unittestBlocks", "mixinImports"]);
    static assert([FieldNameTuple!ImportDecl] == ["module_", "renamed", "public_", "static_", "bindings", "line"]);
    static assert([FieldNameTuple!IsVersionCandidate] == ["use", "name", "qualified", "qualifier"]);
    static assert([FieldNameTuple!Mention] == ["identifier", "line", "debug_"]);
    static assert([FieldNameTuple!StringCondition] == ["kind", "line", "insideUnittest"]);
    static assert([FieldNameTuple!ImportBinding] == ["name", "alias_"]);
    static assert([FieldNameTuple!IsVersionUse] == ["line", "literal", "literalArgument"]);
    return planningDigestOf(m);
}

private ubyte[32] planningDigestOf(const ref ScanSummary m) @safe
{
    import sparkles.base.hash.blake3 : blake3;

    ScanSummary s;
    s.scan.moduleName = m.scan.moduleName;
    s.scan.declaresIsVersion = m.scan.declaresIsVersion;
    foreach (x; m.scan.mentions)
    {
        Mention y = x;
        y.line = 0;
        s.scan.mentions ~= y;
    }
    foreach (c; m.scan.stringConditions)
    {
        StringCondition d = c;
        d.line = 0;
        s.scan.stringConditions ~= d;
    }
    foreach (ref i; m.scan.imports)
    {
        ImportDecl j = ImportDecl(i.module_, i.renamed, i.public_, i.static_);
        foreach (ref b; i.bindings)
            j.bindings ~= ImportBinding(b.name, b.alias_);
        s.scan.imports ~= j;
    }
    foreach (_; m.scan.mixinImports)
        s.scan.mixinImports ~= 0;
    foreach (ref c; m.candidates)
    {
        IsVersionCandidate d = IsVersionCandidate(c.use, c.name, c.qualified, c.qualifier);
        d.use.line = 0;
        s.candidates ~= d;
    }
    return blake3("planning 1\n" ~ encode(s));
}

/// The digest of what a kept plan rests on in a layout verdict (BGP5):
/// whether it parsed and its findings' messages, without their lines.
ubyte[32] verdictDigest(const ref LayoutVerdict v) @safe
{
    import sparkles.base.hash.blake3 : blake3;

    LayoutVerdict w;
    w.parsed = v.parsed;
    foreach (what; v.whats)
    {
        w.lines ~= 0;
        w.whats ~= what;
    }
    return blake3("verdict 1\n" ~ encode(w));
}

/// The summary `bytes` encode; false when they do not.
bool decode(string bytes, out ScanSummary m) @safe
{
    auto r = Reader(bytes);
    if (r.str() != "scan 1")
        return false;
    string maybe() @safe
    {
        const present = r.num();
        const v = r.str();
        return present ? v : null;
    }
    m.scan.moduleName = maybe();
    foreach (_; 0 .. r.num())
    {
        if (r.bad)
            return false;
        Mention x;
        x.identifier = r.str();
        x.line = cast(uint) r.num();
        x.debug_ = r.num() != 0;
        m.scan.mentions ~= x;
    }
    foreach (_; 0 .. r.num())
    {
        if (r.bad)
            return false;
        StringCondition c;
        c.kind = cast(StringConditionKind) r.num();
        c.line = cast(uint) r.num();
        c.insideUnittest = r.num() != 0;
        m.scan.stringConditions ~= c;
    }
    foreach (_; 0 .. r.num())
    {
        if (r.bad)
            return false;
        ImportDecl i;
        i.module_ = r.str();
        i.renamed = maybe();
        i.public_ = r.num() != 0;
        i.static_ = r.num() != 0;
        i.line = cast(uint) r.num();
        foreach (__; 0 .. r.num())
        {
            if (r.bad)
                return false;
            ImportBinding b;
            b.name = r.str();
            b.alias_ = r.str();
            i.bindings ~= b;
        }
        m.scan.imports ~= i;
    }
    m.scan.declaresIsVersion = r.num() != 0;
    foreach (_; 0 .. r.num())
    {
        if (r.bad)
            return false;
        m.scan.mixinImports ~= cast(uint) r.num();
    }
    foreach (_; 0 .. r.num())
    {
        if (r.bad)
            return false;
        IsVersionCandidate c;
        c.use.line = cast(uint) r.num();
        const literal = maybe();
        c.use.literal = literal;
        c.use.literalArgument = r.num() != 0;
        c.name = r.str();
        c.qualified = r.num() != 0;
        c.qualifier = r.str();
        m.candidates ~= c;
    }
    return !r.bad && r.s.length == 0;
}

/// The verdict as the store keeps it.
string encode(const ref LayoutVerdict v) @safe
{
    Writer w;
    w.str("layout 1");
    w.num(v.parsed);
    w.num(v.lines.length);
    foreach (i, l; v.lines)
    {
        w.num(l);
        w.str(v.whats[i]);
    }
    w.num(v.asked.length);
    foreach (i, a; v.asked)
    {
        w.str(a);
        w.num(v.answers[i]);
    }
    return w.s;
}

/// The verdict `bytes` encode; false when they do not.
bool decode(string bytes, out LayoutVerdict v) @safe
{
    auto r = Reader(bytes);
    if (r.str() != "layout 1")
        return false;
    v.parsed = r.num() != 0;
    foreach (_; 0 .. r.num())
    {
        if (r.bad)
            return false;
        v.lines ~= cast(uint) r.num();
        v.whats ~= r.str();
    }
    foreach (_; 0 .. r.num())
    {
        if (r.bad)
            return false;
        v.asked ~= r.str();
        v.answers ~= r.num() != 0;
    }
    return !r.bad && r.s.length == 0;
}

/// A summary decodes to what was encoded, and stands for the scan.
@("build_graph.summaries.roundTrip")
@safe unittest
{
    import sparkles.d_source.mentions : isVersionUses, scanSource;

    const source = `module a.b;
import sparkles.base.meta : iv = isVersion;
public import x = c.d;
static import e;
version (Foo) {} debug (Bar) {}
enum k = iv!"linux";
enum q = e.isVersion!(T);
mixin("import " ~ "z;");
unittest { enum u = iv!"OSX"; }
`;
    auto full = scanSource(source);
    auto s = summarize(full);
    ScanSummary back;
    assert(decode(encode(s), back));
    assert(back.scan.moduleName == "a.b" && back.scan.mentions == s.scan.mentions);
    assert(back.scan.imports == s.scan.imports && back.scan.mixinImports == s.scan.mixinImports);
    assert(back.scan.stringConditions == s.scan.stringConditions);
    assert(back.candidates == s.candidates);
    bool reexports(const(char)[] m) @safe => m == "sparkles.base.meta" || m == "e";
    assert(isVersionUses(back.scan.imports, back.scan.moduleName, back.scan.declaresIsVersion, back.candidates,
        &reexports) == isVersionUses(full, &reexports));
    assert(!decode(encode(s)[0 .. $ - 1], back), "truncated");
    assert(!decode("junk", back));

    const v = LayoutVerdict(true, [3, 9], ["a", "b:c"], ["m.n"], [false]);
    LayoutVerdict w;
    assert(decode(encode(v), w) && w == v);
}

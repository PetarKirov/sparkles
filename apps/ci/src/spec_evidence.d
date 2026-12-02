/++
Verify that the symbols a specification cites in its evidence column exist.

[Writing Specification Docs](../../docs/guidelines/spec-docs.md) makes the
requirement table the delivery gate and the $(B Traces to) column the falsifiable
link from a requirement to the code that satisfies it. A row marked `full` whose
evidence names nothing is therefore worse than an undocumented feature: it is a
gate reporting success it never checked, and the next reader to ask "is this
done?" is told yes by a table that looked.

This is not hypothetical drift. The audit that motivated this check found eleven
cited symbols resolving to nothing across `docs/specs/hue/gui.md` and
`docs/specs/ui/backends.md` — among them `CrtEffect.renderBloomPass`,
`bloomIntensity` and `flatten_strength`, all naming a design that was written
about and never built, under rows marked `full`.

$(B The check is deliberately conservative.) A false positive here is expensive:
the check is only useful if people leave it on, and a check that cries about
prose gets switched off. So a token is reported only when it $(I looks like a
symbol and resolves nowhere) — a spelling this module declines to classify is
left alone, and $(LREF isSymbolLike) is where that judgement lives.

Complements `ci check sidebar` (are pages linked?) and `ci check vcs-urls`
(are citations pinned?): this one asks whether the citation is $(I true).
+/
module spec_evidence;

import std.algorithm : canFind, startsWith, endsWith;
import std.array : array, split;
import std.ascii : isAlphaNum, isDigit, isHexDigit;
import std.string : indexOf, strip;

/// One cited token, with where it was cited from.
struct Citation
{
    string token;  /// the spelling, exactly as written between backticks
    string id;     /// the requirement id the row states (`CRT3`), empty if unread
    string file;   /// the spec file it was cited in
    size_t line;   /// 1-based line number within `file`
    bool inPath;   /// a piece of a span holding a `/`: perhaps a directory
    string[] nixFiles; /// the Nix files the same evidence cell names

    /// A mutable copy.
    Citation dup() const @safe pure nothrow => Citation(token, id, file, line, inPath, nixFiles.dup);
}

// The check's own sources, whose test data holds citations and the names that
// would resolve them: their string literals resolve nothing.
private immutable string[] checkerSources = ["apps/ci/src/spec_evidence.d", "apps/ci/src/commands/check.d"];

/// Header cells whose column carries evidence.
private enum evidenceHeaders = ["traces to", "evidence"];

/++
Whether a row's status cell says it is not delivered. Such a row names the
code it $(I will) be (`proposed line_range.d parseRange`), so its evidence
column is a design, not a claim that the code exists, and is not resolved.
A row that claims delivery (`full`, `partial`, `shipped`, anything not listed
here) is.
+/
bool isUndelivered(scope const(char)[] status) @safe pure nothrow
{
    import std.ascii : toLower;

    static immutable string[] notYet = [
        "not started", "not-started", "researched", "deferred", "planned",
        "proposed", "open", "retired", "superseded", "regressed",
    ];
    const s = status.strip;
    foreach (w; notYet)
    {
        if (s.length < w.length)
            continue;
        bool same = true;
        foreach (i, c; w)
            if (toLower(s[i]) != c) { same = false; break; }
        if (same)
            return true;
    }
    return false;
}

@("spec_evidence.isUndelivered.readsTheStatusCell")
@safe pure nothrow
unittest
{
    assert(isUndelivered("not started"));
    assert(isUndelivered(" researched/not-started "));
    assert(isUndelivered("Deferred"));
    assert(isUndelivered("planned/branch-only"));
    assert(isUndelivered("retired (`D6`; was full `74d8f6a3`)"));
    assert(isUndelivered("regressed"));
    assert(!isUndelivered("full (`74d8f6a3`)"));
    assert(!isUndelivered("partial"));
    assert(!isUndelivered("shipped"));
    assert(!isUndelivered(""), "no status is no exemption");
}

/// Whether `token` names a dub sub-package, `sparkles:<name>`.
bool isPackageToken(scope const(char)[] token) @safe pure nothrow
{
    enum prefix = "sparkles:";
    if (token.length <= prefix.length || token[0 .. prefix.length] != prefix || !token[prefix.length].isAlphaNum)
        return false;
    foreach (c; token[prefix.length .. $])
        if (!(c.isAlphaNum || c == '_' || c == '-'))
            return false;
    return true;
}

// `O4`, `D10.C2`: capital-and-number ids, joined by dots.
private bool isClaimId(scope const(char)[] token) @safe pure nothrow @nogc
{
    size_t i;
    while (i < token.length)
    {
        if (token[i] < 'A' || token[i] > 'Z')
            return false;
        const digits = ++i;
        while (i < token.length && token[i].isDigit)
            ++i;
        if (i == digits)
            return false;
        if (i == token.length)
            return true;
        if (token[i++] != '.')
            return false;
    }
    return false;
}

/++
Whether a backticked token is worth resolving at all.

Everything this returns `false` for is something a spec legitimately writes in
an evidence column that is not a symbol: a status word, a CLI flag, a commit
sha, a prose fragment, a requirement id, a bare number. The bias is toward
`false` — see the module note on false positives.
+/
bool isSymbolLike(scope const(char)[] token) @safe pure nothrow
{
    if (token.length == 0 || token.length > 200)
        return false;

    // Prose, not a symbol: anything with a space, or bracketed/parenthesised.
    foreach (c; token)
        if (c == ' ' || c == '(' || c == ')' || c == '[' || c == ']' ||
            c == ',' || c == '<' || c == '>' || c == '"' || c == '\'')
            return false;

    // CLI flags and env vars are real, but they are not D symbols and are
    // checked (or not) by other means.
    if (token[0] == '-' || token[0] == '$')
        return false;

    // A bare commit sha, or any run of hex long enough to be one.
    if (token.length >= 7 && token.length <= 40)
    {
        bool allHex = true;
        foreach (c; token)
            if (!c.isHexDigit) { allHex = false; break; }
        if (allHex)
            return false;
    }

    // Numbers, versions, percentages.
    if (token[0].isDigit)
        return false;

    // Status words and table furniture.
    static immutable string[] stop = [
        "full", "partial", "none", "planned", "n/a", "na", "yes", "no",
        "tbd", "wip", "todo", "id", "requirement", "status",
    ];
    foreach (w; stop)
        if (token.length == w.length)
        {
            bool same = true;
            foreach (i, c; token)
            {
                const lc = (c >= 'A' && c <= 'Z') ? cast(char)(c + 32) : c;
                if (lc != w[i]) { same = false; break; }
            }
            if (same)
                return false;
        }

    // A bare upper-case run is a requirement-id prefix (`CAT`, `THM`, `LNG`),
    // which specs use to name a whole family of rows.
    {
        bool allUpper = true;
        foreach (c; token)
            if (!(c >= 'A' && c <= 'Z')) { allUpper = false; break; }
        if (allUpper && token.length <= 6)
            return false;
    }

    // A requirement id (`CRT3`, `TGT12`, `PTR1`): upper-case run then digits.
    // These are cross-references within the table, not code.
    {
        size_t i = 0;
        while (i < token.length && token[i] >= 'A' && token[i] <= 'Z')
            ++i;
        if (i >= 2 && i < token.length)
        {
            size_t j = i;
            while (j < token.length && token[j].isDigit)
                ++j;
            if (j == token.length)
                return false;
        }
    }

    // A decision's or a survey claim's id (`O4`, `D10.C2`).
    if (isClaimId(token))
        return false;

    // A package's name may hold a hyphen (`sparkles:text-wasm`).
    if (isPackageToken(token))
        return true;

    // Must start like an identifier and contain only identifier-ish bytes.
    if (!(token[0].isAlphaNum || token[0] == '_'))
        return false;
    foreach (c; token)
        if (!(c.isAlphaNum || c == '_' || c == '.' || c == '/' || c == ':'))
            return false;

    return true;
}

@("spec_evidence.isSymbolLike.classifiesWhatASpecActuallyWrites")
@safe pure nothrow
unittest
{
    // Symbols — the things the check exists to resolve.
    assert(isSymbolLike("CrtEffect.systemPointer"));
    assert(isSymbolLike("crt.d"));
    assert(isSymbolLike("applyScissor"));
    assert(isSymbolLike("ui_raylib.crt_projection.magnifierLensIsCentredOnTheCursor"));
    assert(isSymbolLike("libs/ui/src/sparkles/ui/state.d"));

    // Not symbols — every one of these appears in a real evidence column.
    assert(!isSymbolLike("full"));
    assert(!isSymbolLike("partial"));
    assert(!isSymbolLike("--gui"));
    assert(!isSymbolLike("$SPARKLES_TS_GRAMMAR_PATH"));
    assert(!isSymbolLike("a0b0f93a"));              // short sha
    assert(!isSymbolLike("e6063309"));
    assert(!isSymbolLike("CRT3"));                  // a sibling requirement id
    assert(!isSymbolLike("TGT12"));
    assert(!isSymbolLike("PTR1"));
    assert(!isSymbolLike("CAT"));                   // an id PREFIX, not a symbol
    assert(!isSymbolLike("THM"));
    assert(!isSymbolLike("6.0.1"));
    assert(!isSymbolLike("one view, three targets"));
    assert(!isSymbolLike("Slot(thumb)"));
    assert(!isSymbolLike(""));

    // `DBG1`-style ids stay excluded, but a symbol that merely ends in a digit
    // is still a symbol.
    assert(isSymbolLike("vec2"));
    assert(isSymbolLike("sdl3"));
}

/++
Splits one evidence cell into the tokens worth resolving.

Backticked spans only: anything outside backticks is prose by construction. A
span may hold several tokens (``` `crt.d` `curve`/`curveStep` ```), so spans are
split further on `/` and whitespace.
+/
string[] citedTokens(const(char)[] cell) @safe pure
{
    string[] found;
    size_t i = 0;
    while (i < cell.length)
    {
        const open = cell[i .. $].indexOf('`');
        if (open < 0)
            break;
        const from = i + open + 1;
        if (from >= cell.length)
            break;
        const close = cell[from .. $].indexOf('`');
        if (close < 0)
            break;
        const span = cell[from .. from + close].idup;
        foreach (piece; span.split('/'))
            foreach (tok; piece.split(' '))
            {
                const t = tok.strip;
                if (isSymbolLike(t))
                    found ~= t.idup;
            }
        i = from + close + 1;
    }
    return found;
}

@("spec_evidence.citedTokens.readsBackticksAndSplitsSpans")
@safe pure
unittest
{
    assert(citedTokens("`crt.d` `curve`") == ["crt.d", "curve"]);
    assert(citedTokens("plain prose, no ticks") == []);
    assert(citedTokens("`applyScissor`/`popScissor`") == ["applyScissor", "popScissor"]);
    // Status words and ids inside ticks are still dropped.
    assert(citedTokens("`full` — see `CRT3`") == []);
    // A path is one token, not three.
    assert(citedTokens("`libs/ui/src/x.d`") == ["libs", "ui", "src", "x.d"]);
}

/++
The identifier a token must resolve to.

A dotted spelling cites a member (`CrtEffect.systemPointer`) or a test name
(`ui_raylib.crt.somethingHolds`); in both cases the $(I last) segment is the one
that must appear in the tree, because the qualifying path may be a module, a
type, or the test-name convention, and the check does not care which.
+/
string resolvableName(string token) @safe pure nothrow
{
    // `dock.d:826` cites a file AND a line. The line number is not a symbol
    // and cannot be checked (it moves with every edit above it), so strip it
    // and resolve the file.
    const colon = token.length ? indexOfLast(token, ':') : -1;
    if (colon > 0 && colon + 1 < token.length)
    {
        bool digits = true;
        foreach (c; token[colon + 1 .. $])
            if (!c.isDigit) { digits = false; break; }
        if (digits)
            token = token[0 .. colon];
    }

    ptrdiff_t dot = -1;
    foreach (i, c; token)
        if (c == '.')
            dot = i;
    if (dot < 0)
        return token;
    // A file name keeps its extension: `crt.d` is a file, not member `d`.
    const ext = token[dot .. $];
    if (ext == ".d" || ext == ".md" || ext == ".sdl" || ext == ".json" || ext == ".nix")
        return token;
    return token[dot + 1 .. $];
}

@("spec_evidence.resolvableName.keepsFilesAndTakesTheLastMember")
@safe pure nothrow
unittest
{
    assert(resolvableName("crt.d") == "crt.d");
    assert(resolvableName("display_list.d") == "display_list.d");
    assert(resolvableName("CrtEffect.systemPointer") == "systemPointer");
    assert(resolvableName("ui_raylib.crt.magnifierIsCentred") == "magnifierIsCentred");
    assert(resolvableName("applyScissor") == "applyScissor");
    // A file-and-line citation resolves as the file; the line is uncheckable.
    assert(resolvableName("dock.d:826") == "dock.d");
    assert(resolvableName("style.d:233") == "style.d");
    // A colon that is not a line number is left alone.
    assert(resolvableName("sparkles:ui") == "sparkles:ui");
}

private ptrdiff_t indexOfLast(scope const(char)[] s, char c) @safe pure nothrow
{
    ptrdiff_t at = -1;
    foreach (i, ch; s)
        if (ch == c)
            at = i;
    return at;
}

private bool isWordByte(char c) @safe pure nothrow
    => c.isAlphaNum || c == '_';

/++
Whether `name` occurs in `haystack` as a whole word.

Whole-word so that citing `curve` is not satisfied by `curvature`, which is
exactly the near-miss a stale evidence column produces.
+/
bool occursAsWord(scope const(char)[] haystack, scope const(char)[] name)
    @safe pure nothrow
{
    if (name.length == 0 || name.length > haystack.length)
        return false;
    foreach (i; 0 .. haystack.length - name.length + 1)
    {
        if (haystack[i .. i + name.length] != name)
            continue;
        const beforeOk = i == 0 || !isWordByte(haystack[i - 1]);
        const after = i + name.length;
        const afterOk = after == haystack.length || !isWordByte(haystack[after]);
        if (beforeOk && afterOk)
            return true;
    }
    return false;
}

@("spec_evidence.occursAsWord.wholeWordsOnly")
@safe pure nothrow
unittest
{
    assert(occursAsWord("void applyScissor() {}", "applyScissor"));
    assert(occursAsWord("float curve(vec2 c)", "curve"));
    // The near-miss a stale column produces: `curve` must NOT be satisfied by
    // `curvature`, nor `popScissor` by `applyScissor`.
    assert(!occursAsWord("float curvature = 0.08;", "curve"));
    assert(!occursAsWord("private void applyScissor()", "popScissor"));
    assert(occursAsWord("a.curve = 1", "curve"));
    assert(!occursAsWord("", "x"));
}

/++
The cells of a Markdown table row, the empty outer ones included: split at
each `|` but an escaped one (`\|`), which is a `|` in its cell.
+/
string[] tableCells(scope const(char)[] line) @safe pure
{
    string[] cells = [""];
    for (size_t i; i < line.length; ++i)
    {
        if (line[i] == '\\' && i + 1 < line.length && line[i + 1] == '|')
            cells[$ - 1] ~= line[++i];
        else if (line[i] == '|')
            cells ~= "";
        else
            cells[$ - 1] ~= line[i];
    }
    return cells;
}

///
@("spec_evidence.tableCells.escapedPipes")
@safe pure unittest
{
    assert(tableCells("| A1 | `a \\| b` | c |") == ["", " A1 ", " `a | b` ", " c ", ""]);
}

// The pieces of `cell`'s spans that hold a `/`: directories among them.
private string[] pathPieces(const(char)[] cell) @safe pure
{
    string[] found;
    foreach (n, span; cell.split('`'))
        if (n % 2)
            foreach (word; span.split(' '))
                if (word.canFind('/'))
                    foreach (piece; word.split('/'))
                        found ~= piece.idup;
    return found;
}

// The Nix files `cell` names between backticks, as written.
private string[] citedNixFiles(const(char)[] cell) @safe pure
{
    string[] found;
    foreach (n, span; cell.split('`'))
        if (n % 2)
            foreach (word; span.split(' '))
                if (word.endsWith(".nix"))
                    found ~= word.idup;
    return found;
}

/++
Reads one markdown file and returns every citation in an evidence column.

Only requirement tables are read: a row counts when its table's header names an
evidence column ($(LREF evidenceHeaders)) and the row has as many cells; one that has not
is reported in `malformed`, when given. That
keeps prose, code fences and non-requirement tables out, so the check speaks
only where the spec is making a traceability claim.
+/
Citation[] citationsIn(string file, const(char)[] text, string[]* malformed = null) @safe pure
{
    import std.string : splitLines;
    import sparkles.base.text.case_text : asciiLower;

    Citation[] found;
    ptrdiff_t evidenceCol = -1;
    ptrdiff_t statusCol = -1;
    size_t columns;
    bool inFence;

    foreach (n, rawLine; text.splitLines)
    {
        const line = rawLine.strip;

        if (line.startsWith("```"))
        {
            inFence = !inFence;
            continue;
        }
        if (inFence)
            continue;

        if (!line.startsWith("|"))
        {
            evidenceCol = -1; // a table ends at the first non-row
            statusCol = -1;
            continue;
        }

        auto cells = tableCells(line);
        // A leading and trailing `|` produce empty outer cells; drop them.
        if (cells.length >= 2)
            cells = cells[1 .. $ - 1];
        if (cells.length == 0)
            continue;

        // A separator row (`| --- | --- |`) confirms the header above it.
        bool separator = true;
        foreach (c; cells)
        {
            const t = c.strip;
            if (t.length == 0) { separator = false; break; }
            foreach (ch; t)
                if (ch != '-' && ch != ':') { separator = false; break; }
            if (!separator) break;
        }
        if (separator)
            continue;

        if (evidenceCol < 0)
        {
            // Header row: look for the evidence column.
            foreach (i, c; cells)
            {
                const h = c.strip.asciiLower;
                foreach (want; evidenceHeaders)
                    if (h == want)
                    {
                        evidenceCol = i;
                        columns = cells.length;
                    }
                if (h == "status")
                    statusCol = i;
            }
            continue;
        }

        if (cells.length != columns)
        {
            import std.conv : to;

            // Which cell is the evidence is a guess: say so, check nothing.
            if (malformed !is null)
                *malformed ~= file ~ ":" ~ (n + 1).to!string ~ ": the row of `" ~ cells[0].strip ~ "` has "
                    ~ cells.length.to!string ~ " cells, its table " ~ columns.to!string;
            continue;
        }
        if (statusCol >= 0 && statusCol < cells.length
            && isUndelivered(cells[statusCol]))
            continue;

        const id = cells[0].strip.idup;
        const cell = cells[evidenceCol];
        const nixFiles = citedNixFiles(cell);
        foreach (tok; citedTokens(cell))
            found ~= Citation(tok, id, file, n + 1, pathPieces(cell).canFind(tok), nixFiles.dup);
    }
    return found;
}

@("spec_evidence.citationsIn.readsOnlyRequirementTables")
@safe pure
unittest
{
    enum doc = "# Title\n"
        ~ "\n"
        ~ "Prose citing `neverResolved` outside a table.\n"
        ~ "\n"
        ~ "| ID   | Requirement | Status | Traces to |\n"
        ~ "| ---- | ----------- | ------ | --------- |\n"
        ~ "| AAA1 | does a thing | full  | `realSymbol` |\n"
        ~ "| AAA2 | does another | none  | — |\n"
        ~ "| AAA3 | is planned | not started | proposed `notYetWritten` |\n"
        ~ "\n"
        ~ "| Other | Table |\n"
        ~ "| ----- | ----- |\n"
        ~ "| x     | `alsoIgnored` |\n";

    const cites = citationsIn("t.md", doc);
    assert(cites.length == 1, "only the evidence column of a requirement table");
    assert(cites[0].token == "realSymbol");
    assert(cites[0].id == "AAA1");
    assert(cites[0].line == 7);
}

@("spec_evidence.citationsIn.ignoresFencedBlocks")
@safe pure
unittest
{
    enum doc = "| ID | Requirement | Traces to |\n"
        ~ "| -- | ----------- | --------- |\n"
        ~ "| A1 | thing | `kept` |\n"
        ~ "\n"
        ~ "```d\n"
        ~ "| not | a | table `ignored` |\n"
        ~ "```\n";
    const cites = citationsIn("t.md", doc);
    assert(cites.length == 1 && cites[0].token == "kept");
}

/// One citation that resolved nowhere.
struct Unresolved
{
    Citation cite;
    string name; /// the identifier actually looked for
}

/++
Resolves every citation against `sources` (path → contents) and returns the ones
that name nothing.

A token ending in a file extension resolves when some tracked path ends with
it; `sparkles:<name>` when a sub-package directory of that name holds a
recipe; a directory of a cited path when some tracked path has that
component. Anything else resolves when its $(LREF resolvableName) is a word of
some D source's code ($(LREF eachCodeWord)), or when a Nix file that the same
evidence cell names binds it ($(LREF nixBindings)).
+/
Unresolved[] unresolvedCitations(in Citation[] cites, in string[string] sources,
    in string[] paths = null) @safe pure
{
    static bool isFile(scope const(char)[] s) @safe pure nothrow
        => s.endsWith(".d") || s.endsWith(".md") || s.endsWith(".sdl") || s.endsWith(".json") || s.endsWith(".nix");
    static string[] wordsIn(string s) @safe pure nothrow
    {
        string[] parts;
        size_t from;
        foreach (i; 0 .. s.length + 1)
            if (i == s.length || !isWordByte(s[i]))
            {
                if (i > from)
                    parts ~= s[from .. i];
                from = i + 1;
            }
        return parts;
    }
    static bool allWordBytes(scope const(char)[] s) @safe pure nothrow
    {
        foreach (c; s)
            if (!isWordByte(c))
                return false;
        return true;
    }
    static bool endsAt(scope const(char)[] path, scope const(char)[] tail) @safe pure nothrow
        => path.endsWith(tail) && (path.length == tail.length || path[$ - tail.length - 1] == '/');

    // The names cited, each marked when some D source's code has it as a
    // word: one read of the tree, however many citations there are.
    bool[string] seen;
    foreach (c; cites)
    {
        const name = resolvableName(c.token);
        seen[name] = false;
        foreach (part; wordsIn(name))
            seen[part] = false;
    }
    foreach (path, source; sources)
        if (!path.endsWith(".nix"))
            eachCodeWord(source, !checkerSources.canFind(path), (scope const(char)[] w) {
                if (auto p = w in seen)
                    *p = true;
            });

    bool[string] components;
    foreach (path; paths)
        foreach (part; path.split('/'))
            components[part] = true;

    bool[string][string] bound; // by Nix file, read when a cell names it
    bool boundBy(string file, string name)
    {
        bool any;
        foreach (path, source; sources)
        {
            if (!path.endsWith(".nix") || !endsAt(path, file))
                continue;
            if (path !in bound)
            {
                bool[string] names;
                foreach (n; nixBindings(source))
                    names[n] = true;
                bound[path] = names;
            }
            any = any || name in bound[path];
        }
        return any;
    }

    Unresolved[] bad;
    foreach (c; cites)
    {
        const name = resolvableName(c.token);
        bool ok;
        if (isFile(name))
        {
            foreach (path; paths)
                if (endsAt(path, name)) { ok = true; break; }
            if (!ok)
                foreach (path, _; sources)
                    if (endsAt(path, name)) { ok = true; break; }
        }
        else if (isPackageToken(name))
        {
            // A dub sub-package (`sparkles:shaders`) is a directory with a
            // recipe, not a word in a D source.
            const recipe = name["sparkles:".length .. $] ~ "/dub.sdl";
            foreach (path; paths)
                if (endsAt(path, recipe)) { ok = true; break; }
        }
        else
        {
            ok = seen[name] || (c.inPath && name in components);
            // Any other file, by its name (`config.mts`).
            if (!ok && c.token.canFind('.'))
                foreach (path; paths)
                    if (endsAt(path, c.token)) { ok = true; break; }
            foreach (file; c.nixFiles)
                ok = ok || boundBy(file, name);
            // A name of several words (`test:leg`): code has each of them.
            if (!ok && !allWordBytes(name))
            {
                ok = true;
                foreach (part; wordsIn(name))
                    ok = ok && seen[part];
            }
        }
        if (!ok)
            bad ~= Unresolved(c.dup, name);
    }
    return bad;
}

@("spec_evidence.unresolvedCitations.findsTheStaleOnesOnly")
@safe pure
unittest
{
    string[string] sources = [
        "libs/x/src/crt.d": "void curve() {}\nstruct CrtEffect { bool systemPointer; }\n",
    ];
    const cites = [
        Citation("crt.d", "A1", "s.md", 1),
        Citation("curve", "A1", "s.md", 1),
        Citation("CrtEffect.systemPointer", "A2", "s.md", 2),
        Citation("CrtEffect.renderBloomPass", "A3", "s.md", 3), // the real bug
        Citation("missing.d", "A4", "s.md", 4),
    ];
    const bad = unresolvedCitations(cites, sources);
    assert(bad.length == 2);
    assert(bad[0].cite.token == "CrtEffect.renderBloomPass");
    assert(bad[0].name == "renderBloomPass");
    assert(bad[1].cite.token == "missing.d");
}

@("spec_evidence.unresolvedCitations.aSubPackageIsADirectoryWithARecipe")
@safe pure
unittest
{
    // `sparkles:shaders` names no D symbol; it is `libs/shaders/dub.sdl`.
    string[string] sources = ["apps/a/src/app.d": "void main() {}\n"];
    const paths = ["libs/shaders/dub.sdl", "apps/a/dub.sdl", "apps/a/src/app.d"];
    const cites = [
        Citation("sparkles:shaders", "A1", "s.md", 1),
        Citation("sparkles:a", "A2", "s.md", 2),
        Citation("sparkles:vcs", "A3", "s.md", 3), // planned, never built
    ];
    const bad = unresolvedCitations(cites, sources, paths);
    assert(bad.length == 1 && bad[0].cite.token == "sparkles:vcs");
}

/++
The words of a D source that name something: every one outside comments and
string literals; the words of the string that opens a user-defined attribute
(`@("module.function.case")`), a test's name; and, with `strings`, those of
every literal, which hold the variables, tools and formats a row may cite.

`visit` is called with each word, a slice of `source`.
+/
void eachCodeWord(scope const(char)[] source, bool strings,
    scope void delegate(scope const(char)[]) @safe pure visit) @safe pure
{
    void wordsOf(scope const(char)[] s)
    {
        size_t k;
        while (k < s.length)
        {
            if (!isWordByte(s[k]))
            {
                ++k;
                continue;
            }
            const from = k;
            while (k < s.length && isWordByte(s[k]))
                ++k;
            visit(s[from .. k]);
        }
    }

    // Past the quote `q` that ends a literal whose contents start at `k`.
    size_t quoted(size_t k, char q, bool escapes)
    {
        while (k < source.length && source[k] != q)
            k += escapes && source[k] == '\\' ? 2 : 1;
        return k < source.length ? k + 1 : source.length;
    }

    bool attribute; // the last token was the `(` of an `@(`
    char last;      // the last code byte that is not white space
    size_t i;
    while (i < source.length)
    {
        const c = source[i];
        const next = i + 1 < source.length ? source[i + 1] : '\0';
        if (c == '/' && next == '/')
        {
            while (i < source.length && source[i] != '\n')
                ++i;
        }
        else if (c == '/' && next == '*')
        {
            i += 2;
            while (i < source.length && !(source[i] == '*' && i + 1 < source.length && source[i + 1] == '/'))
                ++i;
            i += 2;
        }
        else if (c == '/' && next == '+')
        {
            size_t depth = 1;
            i += 2;
            while (i < source.length && depth)
            {
                const d = i + 1 < source.length ? source[i + 1] : '\0';
                if (source[i] == '/' && d == '+')
                {
                    ++depth;
                    i += 2;
                }
                else if (source[i] == '+' && d == '/')
                {
                    --depth;
                    i += 2;
                }
                else
                    ++i;
            }
        }
        else if (c == '"' || c == '`' || (c == 'r' && next == '"'))
        {
            const from = i + (c == 'r' ? 2 : 1);
            i = quoted(from, c == '`' ? '`' : '"', c == '"');
            if (attribute || strings)
                wordsOf(source[from .. i]);
            attribute = false;
            last = '"';
        }
        else if (c == '\'')
        {
            i = quoted(i + 1, '\'', true);
            attribute = false;
            last = '\'';
        }
        else if (c == 'q' && next == '"')
        {
            const from = i + 2;
            i = delimited(source, from);
            if (strings)
                wordsOf(source[from .. i]);
            attribute = false;
            last = '"';
        }
        else if (isWordByte(c))
        {
            const from = i;
            while (i < source.length && isWordByte(source[i]))
                ++i;
            if (source[from .. i] == "__EOF__")
                return;
            visit(source[from .. i]);
            attribute = false;
            last = 'a';
        }
        else
        {
            if (!(c == ' ' || c == '\t' || c == '\n' || c == '\r'))
            {
                attribute = c == '(' && last == '@';
                last = c;
            }
            ++i;
        }
    }
}

// Past the delimited string (`q"EOS`, `q"(`, `q"/`) whose delimiter starts at `i`.
private size_t delimited(scope const(char)[] source, size_t i) @safe pure
{
    if (i >= source.length)
        return source.length;
    if (isWordByte(source[i]))
    {
        size_t end = i;
        while (end < source.length && isWordByte(source[end]))
            ++end;
        const close = "\n" ~ source[i .. end] ~ "\"";
        const at = source[end .. $].indexOf(close);
        return at < 0 ? source.length : end + at + close.length;
    }
    const open = source[i];
    const shut = open == '(' ? ')' : open == '[' ? ']' : open == '{' ? '}' : open == '<' ? '>' : open;
    size_t depth = 1;
    for (++i; i < source.length; ++i)
    {
        if (shut != open && source[i] == open)
            ++depth;
        else if (source[i] == shut && (shut == open ? i + 1 < source.length && source[i + 1] == '"' : --depth == 0))
            break;
    }
    return i + 2 < source.length ? i + 2 : source.length;
}

version (unittest) private string[] codeWords(string source) @safe pure
{
    string[] found;
    eachCodeWord(source, false, (scope const(char)[] w) { found ~= w.idup; });
    return found;
}

///
@("spec_evidence.eachCodeWord.codeNotData")
@safe pure unittest
{
    assert(codeWords("a // b\n/* c */ d /+ e /+ f +/ g +/ h") == ["a", "d", "h"]);
    assert(codeWords("x = \"lost \\\" in\"; y = `gone`; z = r\"out\\\"; w = 'q';") == ["x", "y", "z", "w"]);
    assert(codeWords("a = q\"EOS\nlost \" in\nEOS\"; b = q\"(x (y) \" z)\"; c = q\"/ d /\"; e = q{ f };")
        == ["a", "b", "c", "e", "q", "f"]);
    // A test's name is what its attribute's string says.
    assert(codeWords("@(\"mod.fn.kase\") @safe unittest {}") == ["mod", "fn", "kase", "safe", "unittest"]);
    assert(codeWords("f(\"mod.fn.kase\")") == ["f"]);
    assert(codeWords("open \"never closed") == ["open"]);
    assert(codeWords("a;\n__EOF__\nb") == ["a"]);
    string[] all;
    eachCodeWord("f(\"HOME\") // gone", true, (scope const(char)[] w) { all ~= w.idup; });
    assert(all == ["f", "HOME"]);
}

/++
The names a Nix file binds: the attribute path of each `a.b = …`, and the
names of each `inherit …;`. Comments (`#`, `/* */`) and strings (`"…"`,
`''…''`) hold no bindings, whatever their text looks like; the code in a
string's `${…}` does. A quoted attribute (`"a" = …`) is the name it quotes.
+/
string[] nixBindings(const(char)[] source) @safe pure
{
    string[] names;
    string[] path;    // the attribute path just read
    bool dotted;      // its last token is a `.`
    bool inheriting;  // between `inherit` and its `;`
    size_t from;      // parentheses open in an `inherit (…)`

    static bool isNameByte(char c) @safe pure nothrow @nogc
        => c.isAlphaNum || c == '_' || c == '-' || c == '\'';

    void name(const(char)[] n)
    {
        if (!dotted)
            path = null;
        dotted = false;
        path ~= n.idup;
    }

    // A `${` in code or a string opens code that its `}` closes: the kind of
    // string to return to, per open brace (`\0` for a brace of code's own).
    char[] braces;
    size_t i;

    // Reads a string's text from `i` to its end (true) or to a `${` (false).
    bool text(char kind)
    {
        while (i < source.length)
        {
            const two = i + 1 < source.length ? source[i .. i + 2] : source[i .. i + 1];
            if (kind == '"' && source[i] == '\\')
                i += 2;
            else if (kind == '\'' && two == "''" && i + 2 < source.length
                && (source[i + 2] == '$' || source[i + 2] == '\''))
                i += 3;
            else if (kind == '\'' && two == "''" && i + 2 < source.length && source[i + 2] == '\\')
                i += 4;
            else if (two == "$$")
                i += 2;
            else if (two == "${")
            {
                i += 2;
                braces ~= kind;
                return false;
            }
            else if (kind == '"' && source[i] == '"')
            {
                ++i;
                return true;
            }
            else if (kind == '\'' && two == "''")
            {
                i += 2;
                return true;
            }
            else
                ++i;
        }
        return true;
    }

    while (i < source.length)
    {
        const c = source[i];
        const next = i + 1 < source.length ? source[i + 1] : '\0';
        if (c == ' ' || c == '\t' || c == '\r' || c == '\n')
            ++i;
        else if (c == '#')
        {
            while (i < source.length && source[i] != '\n')
                ++i;
        }
        else if (c == '/' && next == '*')
        {
            i += 2;
            while (i < source.length && !(source[i] == '*' && i + 1 < source.length && source[i + 1] == '/'))
                ++i;
            i += 2;
        }
        else if (c == '"')
        {
            const start = ++i;
            if (text('"'))
            {
                name(source[start .. i > start ? i - 1 : start]);
                if (inheriting && from == 0)
                    names ~= path;
            }
            else
                path = null;
        }
        else if (c == '\'' && next == '\'')
        {
            i += 2;
            text('\'');
            path = null;
            dotted = false;
        }
        else if (c == '$' && next == '{')
        {
            i += 2;
            braces ~= '\0';
            path = null;
        }
        else if (c == '{')
        {
            ++i;
            braces ~= '\0';
            path = null;
            dotted = false;
        }
        else if (c == '}')
        {
            ++i;
            const kind = braces.length ? braces[$ - 1] : '\0';
            if (braces.length)
                braces = braces[0 .. $ - 1];
            path = null;
            dotted = false;
            if (kind != '\0')
                text(kind);
        }
        else if (c.isAlphaNum || c == '_')
        {
            const start = i;
            while (i < source.length && isNameByte(source[i]))
                ++i;
            const word = source[start .. i];
            if (word == "inherit" && !dotted)
            {
                inheriting = true;
                path = null;
                continue;
            }
            name(word);
            if (inheriting && from == 0)
                names ~= word.idup;
        }
        else if (c == '.')
        {
            ++i;
            dotted = path.length != 0;
        }
        else if (c == '=' && next != '=')
        {
            ++i;
            if (!dotted)
                names ~= path;
            path = null;
            dotted = false;
        }
        else
        {
            if (inheriting)
            {
                from += c == '(';
                from -= c == ')' && from;
                inheriting = !(c == ';' && from == 0);
            }
            // `==`, `!=`, `<=`, `>=` compare.
            i += next == '=' && (c == '=' || c == '!' || c == '<' || c == '>') ? 2 : 1;
            path = null;
            dotted = false;
        }
    }
    return names;
}

///
@("spec_evidence.nixBindings.parsedNotScanned")
@safe pure unittest
{
    assert(nixBindings("{ a.b-c = 1; \"d\" = x == y; e\n  # note\n  =\n 2; }") == ["a", "b-c", "d", "e"]);
    assert(nixBindings("{ inherit (lib.x y) f g; inherit h; i = h; }") == ["f", "g", "h", "i"]);
    // Text that looks like a binding, and code in an interpolation.
    assert(nixBindings("# m = 1\n/* n = 2 */ { s = \"o = 3; \\\" p = 4\"; t = ''\n q = 5; ''${r = 6}\n''; }") == ["s", "t"]);
    assert(nixBindings("{ s = \"x ${let u = 1; in u} v = 2\"; w = ''${let y = 1; in y} z = 3''; }")
        == ["s", "u", "w", "y"]);
    assert(nixBindings("{ u = \"github:a/b#c\"; v = 1; }") == ["u", "v"]);
    // A function's argument and its default are no binding.
    assert(nixBindings("{ stdenv, n ? 1 }: n") == []);
}

/++
The list of citations the check once excused: those that resolved nowhere
when it became a gate. It may only shrink, and it is empty, so a line in it
excuses nothing and fails the check.
+/
enum backlogPath = "docs/specs/evidence-backlog.txt";

/// The whole of the file at $(LREF backlogPath).
enum backlogHeader =
    "# Spec evidence that resolved nowhere when `ci check spec-evidence` became a\n"
    ~ "# gate. The list may only shrink, and it is empty: a line here excuses nothing\n"
    ~ "# and fails the check. Fix a row instead (cite what satisfies it, or give an\n"
    ~ "# undelivered one its true status). `ci fix spec-evidence-backlog` empties it.\n";

/// The lines of the backlog's `text` that are no comment.
string[] backlogLines(const(char)[] text) @safe pure
{
    import std.string : lineSplitter;

    string[] lines;
    foreach (line; text.lineSplitter)
    {
        const l = line.strip;
        if (l.length && l[0] != '#')
            lines ~= l.idup;
    }
    return lines;
}

///
@("spec_evidence.backlogLines.onlyLines")
@safe pure unittest
{
    assert(backlogLines(backlogHeader) == []);
    assert(backlogLines(backlogHeader ~ "\ns.md A1 gone\n") == ["s.md A1 gone"]);
}

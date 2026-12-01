/**
 * The fuzzing loop (the research's §5.7): generate seeded fixtures, lay them
 * out in the three browsers (and, if given, in an engine under test), pick
 * the interesting ones, shrink each by delta debugging over the fixture tree
 * with a re-vote at every step, and write the shrunk cases into a corpus.
 *
 * Interesting means, by `--target`:
 * - `disagree`: the browsers do not all agree (a shrunk case keeps the
 *   status and the dissenters it started with);
 * - `engine`: an engine under test, run as `--engine-cmd CORPUS RUN` (it
 *   reads a corpus file and writes a raw run, `SCHEMA.md`), misses a golden
 *   the browsers agree on or a majority holds.
 *
 * It runs on demand, never inside `ci test`.
 */
module oracle.fuzz;

import std.algorithm : canFind, filter, map, max, min, sort, startsWith;
import std.array : array, join, split;
import std.conv : to;
import std.file : exists, mkdirRecurse, write;
import std.format : format;
import std.json : JSONType, JSONValue;
import std.math : abs;
import std.path : buildPath;
import std.stdio : writefln, writeln;
import std.string : strip;

import oracle.fixture : Child, Decl, Element, flatten, renderHtml, sameTree;
import oracle.gen : Generator;
import oracle.golden : CorpusEntry, readCorpus, readRun, writeCorpus;
import oracle.jsonout : canonical;
import oracle.runner : runAll;
import oracle.vote : engines, Measured, roundedEdges, Run, voteFixture;

/// What the loop needs from its caller.
struct FuzzConfig
{
    string target = "disagree"; /// `disagree` or `engine`
    string engineCmd; /// the engine under test, for `engine`
    string css; /// Taffy's base stylesheet
    int k = 16, timeout = 600;
    int maxShrink = 5; /// cases to shrink
    int maxRounds = 60; /// shrink rounds per case
    string workDir;
}

/// The verdict on one fixture: its vote, and whether it is interesting.
private struct Verdict
{
    JSONValue rec;
    bool interesting;
    string signature; /// status and dissenters, or the engine's miss
}

private Element* clone(const(Element)* e)
{
    auto c = new Element(e.tag, e.attrs.dup, e.style.dup, null);
    foreach (ref ch; e.children)
        c.children ~= ch.element is null ? Child(null, ch.text) : Child(clone(ch.element), null);
    return c;
}

/// Lays `fixtures` out in the browsers (and the engine under test) and judges each.
private Verdict[] judge(Element*[] fixtures, string[] names, ref FuzzConfig cfg, string tag)
{
    CorpusEntry[] corpus;
    foreach (i, f; fixtures)
        corpus ~= CorpusEntry(names[i], null, f);
    const dir = buildPath(cfg.workDir, tag);
    mkdirRecurse(dir);
    auto runs = runAll(corpus, "fuzz", engines.dup, cfg.css, cfg.k, cfg.timeout, dir);
    Run eut;
    if (cfg.target == "engine")
    {
        import std.process : executeShell, escapeShellFileName;

        const cf = buildPath(dir, "corpus.jsonl"), rf = buildPath(dir, "engine.json");
        writeCorpus(cf, "fuzz", corpus);
        const r = executeShell(cfg.engineCmd ~ " " ~ escapeShellFileName(cf) ~ " " ~ escapeShellFileName(rf));
        if (r.status != 0)
            throw new Exception("the engine under test failed: " ~ r.output);
        eut = readRun(rf);
    }
    Verdict[] vs;
    foreach (i, f; fixtures)
    {
        Verdict v;
        v.rec = voteFixture(names[i], "fuzz", null, *f, null, runs, null);
        const status = v.rec["status"].str;
        if (cfg.target == "disagree")
        {
            v.interesting = status != "agreed";
            v.signature = status ~ ("dissent" in v.rec.object ? " " ~ canonical(v.rec["dissent"]) : "");
        }
        else if ("expected" in v.rec.object)
        {
            auto m = names[i] in eut.fixtures;
            const parents = flatten(*f).parents;
            if (m is null || m.error !is null || m.nodes.length != parents.length)
            {
                v.interesting = true;
                v.signature = "engine fails";
            }
            else
            {
                const got = roundedEdges(*m, parents);
                const exact = v.rec["exact"].boolean;
                long worst = 0;
                foreach (n, q; v.rec["expected"]["edges"].array)
                    foreach (c; 0 .. 4)
                        worst = max(worst, abs(got[n][c] - q[c].integer));
                v.interesting = exact ? worst > 0 : worst > 1;
                v.signature = "engine misses the golden";
            }
        }
        vs ~= v;
    }
    return vs;
}

// ---------------------------------------------------------------- shrinking

/// Every one-step simplification of `f`, the biggest reductions first.
Element*[] candidates(const(Element)* f)
{
    Element*[] out_;
    const flat = flatten(*f);
    // 1. Drop one element (not the root).
    foreach (i; 1 .. flat.elements.length)
    {
        auto c = clone(f);
        auto fc = flatten(*c);
        auto parent = cast(Element*) fc.elements[fc.parents[i]];
        foreach (j, ref ch; parent.children)
            if (ch.element is fc.elements[i])
            {
                parent.children = parent.children[0 .. j] ~ parent.children[j + 1 .. $];
                break;
            }
        out_ ~= c;
    }
    // 2. Drop one declaration, or one text run, of one element.
    foreach (i; 0 .. flat.elements.length)
    {
        foreach (d; 0 .. flat.elements[i].style.length)
        {
            if (i == 0 && flat.elements[i].style[d].name == "display")
                continue; // the root stays a grid: a shrunk case must still test grid layout
            auto c = clone(f);
            auto e = cast(Element*) flatten(*c).elements[i];
            e.style = e.style[0 .. d] ~ e.style[d + 1 .. $];
            out_ ~= c;
        }
        foreach (j, ch; flat.elements[i].children)
            if (ch.element is null)
            {
                auto c = clone(f);
                auto e = cast(Element*) flatten(*c).elements[i];
                e.children = e.children[0 .. j] ~ e.children[j + 1 .. $];
                out_ ~= c;
            }
    }
    // 3. Simplify one value: drop a track, unwrap a function, halve a length, shorten a text.
    foreach (i; 0 .. flat.elements.length)
    {
        foreach (d, decl; flat.elements[i].style)
            foreach (v; i == 0 && decl.name == "display" ? null : simpler(decl.value))
            {
                auto c = clone(f);
                (cast(Element*) flatten(*c).elements[i]).style[d].value = v;
                out_ ~= c;
            }
        foreach (j, ch; flat.elements[i].children)
            if (ch.element is null)
                foreach (t; shorter(ch.text))
                {
                    auto c = clone(f);
                    (cast(Element*) flatten(*c).elements[i]).children[j].text = t;
                    out_ ~= c;
                }
    }
    return out_;
}

/// The top-level space-separated tokens of a CSS value (parentheses and brackets kept whole).
private string[] tokens(string v)
{
    string[] t;
    int depth = 0;
    size_t start = 0;
    foreach (i, ch; v)
    {
        if (ch == '(' || ch == '[')
            depth++;
        else if (ch == ')' || ch == ']')
            depth--;
        else if (ch == ' ' && depth == 0)
        {
            if (i > start)
                t ~= v[start .. i];
            start = i + 1;
        }
    }
    if (start < v.length)
        t ~= v[start .. $];
    return t;
}

/// Simpler forms of one value.
string[] simpler(string v)
{
    import std.regex : matchFirst, regex, replaceFirst;

    string[] r;
    auto t = tokens(v);
    if (t.length > 1)
        foreach (i; 0 .. t.length)
            r ~= (t[0 .. i] ~ t[i + 1 .. $]).join(" ");
    foreach (i, tok; t)
    {
        string[] forms;
        if (auto m = tok.matchFirst(regex(`^(minmax|fit-content|repeat)\((.*)\)$`)))
        {
            const args = m[2].split(",").map!(a => a.strip).array;
            if (m[1] == "minmax" && args.length == 2)
                forms ~= [args[0] == "0" ? "0px" : args[0], args[1]];
            else if (m[1] == "fit-content")
                forms ~= args[0];
            else if (m[1] == "repeat" && args.length >= 2)
                forms ~= args[1 .. $].join(", ");
        }
        if (auto m = tok.matchFirst(regex(`^(\d+)px$`)))
        {
            const n = m[1].to!int;
            if (n >= 20)
                forms ~= format!"%dpx"(n / 20 * 10);
            if (n > 0)
                forms ~= "0px";
        }
        if (tok == "min-content" || tok == "max-content" || tok.startsWith("0.") || tok.canFind("fr"))
            forms ~= "auto";
        if (tok.startsWith("[") && t.length == 1)
            forms ~= null;
        foreach (fm; forms)
        {
            auto u = t.dup;
            u[i] = fm;
            r ~= u.filter!(x => x.length).array.join(" ");
        }
    }
    return r.filter!(x => x.length && x != v).array;
}

/// Shorter forms of an Ahem text: one word fewer, one glyph fewer.
private string[] shorter(string s)
{
    string[] r;
    auto words = s.split("​");
    if (words.length > 1)
        foreach (i; 0 .. words.length)
            r ~= (words[0 .. i] ~ words[i + 1 .. $]).join("​");
    foreach (i, w; words)
        if (w.length > 1)
        {
            auto u = words.dup;
            u[i] = w[0 .. $ - 1];
            r ~= u.join("​");
        }
    return r;
}

/// Shrinks `f` while it stays interesting with the same signature; the result and its vote.
private Verdict shrink(Element* f, Verdict start, string name, ref FuzzConfig cfg, out Element* result)
{
    result = f;
    Verdict best = start;
    foreach (round; 0 .. cfg.maxRounds)
    {
        auto cs = candidates(result);
        // Dedupe by markup, and drop the current form.
        string[] seen = [renderHtml(*result)];
        Element*[] uniq;
        foreach (c; cs)
        {
            const h = renderHtml(*c);
            if (!seen.canFind(h))
            {
                seen ~= h;
                uniq ~= c;
            }
        }
        if (uniq.length == 0)
            break;
        if (uniq.length > 300)
            uniq = uniq[0 .. 300];
        string[] names;
        foreach (i; 0 .. uniq.length)
            names ~= format!"%s-r%d-c%d"(name, round, i);
        auto vs = judge(uniq, names, cfg, format!"%s-r%d"(name, round));
        size_t found = size_t.max;
        foreach (i, v; vs)
            if (v.interesting && v.signature == start.signature)
            {
                found = i;
                break;
            }
        if (found == size_t.max)
            break;
        result = uniq[found];
        best = vs[found];
        writefln("  %s round %d: %d nodes, %d declarations (%d candidates)", name, round,
            flatten(*result).elements.length, declCount(result), uniq.length);
    }
    return best;
}

private size_t declCount(const(Element)* f)
{
    size_t n;
    foreach (e; flatten(*f).elements)
        n += e.style.length;
    return n;
}

/// The loop: `count` fixtures from `seed`; returns the shrunk interesting ones as a corpus.
CorpusEntry[] fuzz(uint seed, int count, ref FuzzConfig cfg)
{
    Element*[] fixtures;
    string[] names;
    foreach (i; 0 .. count)
    {
        fixtures ~= Generator(seed + i).fixture();
        names ~= format!"fuzz-%d"(seed + i);
    }
    auto vs = judge(fixtures, names, cfg, format!"gen-%d"(seed));
    size_t[string] stats;
    foreach (v; vs)
        stats[v.rec["status"].str]++;
    size_t interesting;
    foreach (v; vs)
        interesting += v.interesting;
    writefln("fuzz: %d fixtures from seed %d: %s; %d interesting (%s)", count, seed, stats, interesting, cfg.target);
    CorpusEntry[] out_;
    foreach (i, v; vs)
    {
        if (!v.interesting || out_.length >= cfg.maxShrink)
            continue;
        Element* small;
        const before = flatten(*fixtures[i]).elements.length;
        auto end = shrink(fixtures[i], v, names[i], cfg, small);
        writefln("%s: %s; shrunk from %d nodes to %d", names[i], v.signature, before, flatten(*small).elements.length);
        JSONValue extra = JSONValue.emptyObject;
        JSONValue fz = JSONValue.emptyObject;
        fz["seed"] = seed + i;
        fz["target"] = cfg.target;
        fz["signature"] = v.signature;
        fz["original"] = renderHtml(*fixtures[i]);
        extra["fuzz"] = fz;
        out_ ~= CorpusEntry(names[i], format!"fuzz:%d"(seed + i), small, null, null, extra);
    }
    return out_;
}

@("fuzz.simpler")
unittest
{
    assert(simpler("minmax(10px, 1fr) auto").canFind("1fr auto"));
    assert(simpler("minmax(10px, 1fr) auto").canFind("minmax(10px, 1fr)"));
    assert(simpler("40px").canFind("20px"));
    assert(simpler("fit-content(30px)") == ["30px"]);
}

@("fuzz.candidates")
unittest
{
    import oracle.fixture : parseHtml;

    auto f = parseHtml(`<div id="test-root" style="display: grid; grid-template-columns: 1fr auto">`
        ~ `<div style="grid-column: span 2">HH` ~ "​" ~ `H</div><div></div></div>`)[0];
    auto cs = candidates(f);
    assert(cs.length > 6);
    assert(flatten(*cs[0]).elements.length == 2); // an element dropped first
}

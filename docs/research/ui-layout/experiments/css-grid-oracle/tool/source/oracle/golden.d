/**
 * Golden files: sharded JSON Lines, a header record then one record per
 * fixture, sorted by name (`SCHEMA.md`). Also the raw run files the harness
 * writes, the corpus files it reads, and the drift report.
 */
module oracle.golden;

import std.algorithm : canFind, filter, map, sort, startsWith;
import std.array : array, appender;
import std.conv : to;
import std.file : dirEntries, exists, isDir, mkdirRecurse, readText, remove, SpanMode, write;
import std.format : format;
import std.json : JSONType, JSONValue, parseJSON;
import std.path : baseName, buildPath, stripExtension;
import std.stdio : stderr, writefln, writeln;
import std.string : lineSplitter, strip;

import oracle.fixture : Element, fromJson;
import oracle.jsonout : canonical;
import oracle.vote : Box, engines, Measured, Override, Run;
import oracle.features : outOfScopeOfReason;
import oracle.tier : Probe;

/// Corpus-specific record fields a corpus file carries into its goldens.
immutable string[] extraFields = ["wpt", "ladybird", "fuzz"];

/// The golden schema this tool writes.
enum goldenSchema = "sparkles.css-grid-oracle/1";

/// The largest shard, in bytes (the repository's file limit is 500 KB).
enum shardBytes = 440_000;

/// One fixture of a corpus: its name, where it came from, its tree.
struct CorpusEntry
{
    string name, source;
    Element* fixture;
    Element* viewport; /// the `.viewport` wrapper (no children), or null
    string base; /// the base stylesheet: null for Taffy's, "ua" for none (WPT and Ladybird fixtures)
    JSONValue extra; /// corpus-specific fields copied into the golden record (`wpt`, `ladybird`)
}

/// Writes `records` (sorted by name) as shards `shard-NN.jsonl` under `dir`, each starting with `header`.
void writeShards(string dir, JSONValue header, JSONValue[] records)
{
    mkdirRecurse(dir);
    foreach (string old; dirEntries(dir, "shard-*.jsonl", SpanMode.shallow))
        remove(old);
    sort!((a, b) => a["name"].str < b["name"].str)(records);
    const head = canonical(header);
    auto shard = appender!string;
    size_t n = 0, size = 0;
    void flush()
    {
        write(buildPath(dir, format!"shard-%02d.jsonl"(n)), head ~ "\n" ~ shard[]);
        shard = appender!string;
        size = 0;
        n++;
    }

    foreach (r; records)
    {
        const line = canonical(r);
        if (size && size + line.length + 1 + head.length > shardBytes)
            flush();
        shard.put(line);
        shard.put('\n');
        size += line.length + 1;
    }
    flush();
}

/// Reads every record of the shards under `dir` (or of one `.jsonl` file), keyed by name, and the first header.
JSONValue[string] readGoldens(string path, out JSONValue header)
{
    JSONValue[string] r;
    string[] files = path.isDir
        ? dirEntries(path, "shard-*.jsonl", SpanMode.shallow).map!(e => e.name).array : [path];
    sort(files);
    foreach (f; files)
    {
        bool first = true;
        foreach (line; readText(f).lineSplitter)
        {
            if (line.strip.length == 0)
                continue;
            auto j = parseJSON(line);
            if (first && "schema" in j.object)
            {
                if (header.type != JSONType.object)
                    header = j;
                first = false;
                continue;
            }
            first = false;
            r[j["name"].str] = j;
        }
    }
    return r;
}

/// The fixtures of a corpus file (`{name, source?, fixture}` per line) or of goldens.
CorpusEntry[] readCorpus(string path)
{
    JSONValue header;
    auto recs = readGoldens(path, header);
    CorpusEntry[] c;
    foreach (name; recs.keys.sort)
    {
        const j = recs[name];
        auto s = "source" in j.object;
        auto v = "viewport" in j.object;
        auto b = "base" in j.object;
        JSONValue extra = JSONValue.emptyObject;
        foreach (k; extraFields)
            if (auto x = k in j.object)
                extra[k] = *x;
        c ~= CorpusEntry(name, s ? s.str : null, fromJson(j["fixture"]), v ? fromJson(*v) : null,
            b ? b.str : null, extra);
    }
    return c;
}

/// Writes a corpus file.
void writeCorpus(string path, string corpus, CorpusEntry[] entries, string[string] excluded = null)
{
    import oracle.fixture : toJson;

    auto b = appender!string;
    JSONValue h = JSONValue.emptyObject;
    h["schema"] = "sparkles.css-grid-corpus/1";
    h["corpus"] = corpus;
    if (excluded.length)
    {
        JSONValue x = JSONValue.emptyObject;
        foreach (k, v; excluded)
            x[k] = v;
        h["excluded"] = x;
    }
    b.put(canonical(h));
    b.put('\n');
    foreach (e; entries)
    {
        JSONValue j = JSONValue.emptyObject;
        j["name"] = e.name;
        if (e.source.length)
            j["source"] = e.source;
        j["fixture"] = toJson(*e.fixture);
        if (e.viewport !is null)
            j["viewport"] = toJson(*e.viewport);
        if (e.base.length)
            j["base"] = e.base;
        if (e.extra.type == JSONType.object)
            foreach (string k, x; e.extra.object)
                j[k] = x;
        b.put(canonical(j));
        b.put('\n');
    }
    write(path, b[]);
}

// ---------------------------------------------------------------- runs

private double num(in JSONValue v)
{
    switch (v.type)
    {
    case JSONType.integer: return v.integer;
    case JSONType.uinteger: return v.uinteger;
    case JSONType.float_: return v.floating;
    default: return double.nan;
    }
}

/// Reads a raw run (`SCHEMA.md`, "runs"), the harness's output for one engine.
Run readRun(string path)
{
    auto j = parseJSON(readText(path));
    Run r;
    r.engine = j["engine"].str;
    r.version_ = j["version"].str;
    if (auto u = "ua" in j.object)
        r.ua = u.str;
    foreach (string name, f; j["fixtures"].object)
    {
        Measured m;
        if (auto e = "error" in f.object)
            m.error = e.str;
        else
        {
            foreach (n; f["nodes"].array)
                m.nodes ~= Box(num(n[0]), num(n[1]), num(n[2]), num(n[3]));
            if (auto o = "origin" in f.object)
            {
                m.ox = num(o.array[0]);
                m.oy = num(o.array[1]);
            }
            if (auto c = "columns" in f.object)
                m.columns = c.type == JSONType.string ? c.str : null;
            if (auto c = "rows" in f.object)
                m.rows = c.type == JSONType.string ? c.str : null;
            if (auto fs = "first" in f.object)
                foreach (n; fs.array)
                    m.first ~= Box(num(n[0]), num(n[1]), num(n[2]), num(n[3]));
            m.lines = linesOf(f);
        }
        r.fixtures[name] = m;
    }
    if (auto c = "calibration" in j.object)
        r.probe = probesOf(*c);
    return r;
}

/// The approved and proposed overrides of `spec-overrides.jsonl` for `corpus`.
Override[string] readOverrides(string path, string corpus)
{
    Override[string] r;
    if (!exists(path))
        return r;
    foreach (line; readText(path).lineSplitter)
    {
        if (line.strip.length == 0)
            continue;
        auto j = parseJSON(line);
        if (auto c = "corpus" in j.object)
            if (c.str != corpus)
                continue;
        Override o;
        o.name = j["name"].str;
        o.why = j["why"].str;
        if (auto s = "spec" in j.object)
            o.spec = s.str;
        o.review = j["review"].str;
        if (auto e = "edges" in j.object)
            o.edges = *e;
        if (auto d = "decided" in j.object)
            o.decided = d.str;
        if (auto d = "decision" in j.object)
            o.decision = d.str;
        if (auto f = "follows" in j.object)
            o.follows = f.str;
        r[o.name] = o;
    }
    return r;
}

// ---------------------------------------------------------------- drift

/// Prints what changed between the goldens in `old` and `fresh`: status, golden edges, engine versions.
void driftReport(JSONValue oldHeader, JSONValue[string] old, JSONValue newHeader, JSONValue[string] fresh)
{
    if (oldHeader.type == JSONType.object && "engines" in oldHeader.object)
        foreach (e; engines)
        {
            const a = engineVersion(oldHeader, e), b = engineVersion(newHeader, e);
            if (a != b)
                writefln("drift: %s %s -> %s", e, a, b);
        }
    size_t same, changedStatus, changedGolden, added, removed;
    string[] lines;
    foreach (name; fresh.keys.sort)
    {
        auto o = name in old;
        if (o is null)
        {
            added++;
            continue;
        }
        const s0 = (*o)["status"].str, s1 = fresh[name]["status"].str;
        const g0 = goldenOf(*o), g1 = goldenOf(fresh[name]);
        if (s0 != s1)
        {
            changedStatus++;
            const bad = s0 == "agreed";
            lines ~= format!"  %s%s: %s -> %s%s"(bad ? "RED FLAG " : "", name, s0, s1,
                dissentOf(fresh[name]).length ? " (dissent " ~ dissentOf(fresh[name]) ~ ")" : "");
        }
        else if (g0 != g1)
        {
            changedGolden++;
            lines ~= format!"  %s: %s, golden edges changed"(name, s1);
        }
        else
            same++;
    }
    foreach (name; old.keys)
        if (name !in fresh)
            removed++;
    writefln("drift: %d unchanged, %d status changed, %d golden changed, %d added, %d removed",
        same, changedStatus, changedGolden, added, removed);
    foreach (l; lines)
        writeln(l);
}

private string engineVersion(JSONValue h, string e)
{
    if (h.type != JSONType.object)
        return null;
    auto es = "engines" in h.object;
    if (es is null || e !in es.object)
        return null;
    return (*es)[e]["version"].str;
}

private string goldenOf(JSONValue r)
{
    auto e = "expected" in r.object;
    return e is null || "edges" !in e.object ? null : canonical((*e)["edges"]);
}

private string dissentOf(JSONValue r)
{
    auto d = "dissent" in r.object;
    return d is null ? null : d.array.map!(x => x.str).array.to!string;
}

/// Writes a raw run (`SCHEMA.md`, "runs").
void writeRun(string path, in Run r, string corpus, JSONValue extra = JSONValue.init)
{
    JSONValue j = extra.type == JSONType.object ? extra : JSONValue.emptyObject;
    j["engine"] = r.engine;
    j["version"] = r.version_;
    if (r.ua.length)
        j["ua"] = r.ua;
    j["corpus"] = corpus;
    JSONValue fs = JSONValue.emptyObject;
    foreach (name, m; r.fixtures)
    {
        JSONValue f = JSONValue.emptyObject;
        if (m.error !is null)
            f["error"] = m.error;
        else
        {
            f["nodes"] = JSONValue(m.nodes.map!(b => JSONValue([b.x, b.y, b.w, b.h])).array);
            if (m.ox != 0 || m.oy != 0)
                f["origin"] = JSONValue([m.ox, m.oy]);
            f["columns"] = m.columns;
            f["rows"] = m.rows;
            if (m.first.length)
                f["first"] = JSONValue(m.first.map!(b => JSONValue([b.x, b.y, b.w, b.h])).array);
            if (m.lines.length)
                f["lines"] = JSONValue(m.lines.map!(l => JSONValue(l[])).array);
        }
        fs[name] = f;
    }
    j["fixtures"] = fs;
    write(path, canonical(j) ~ "\n");
}

/// The `excluded` map (`{name: reason}`) of a corpus file's or golden's header, or an empty object.
JSONValue corpusExcluded(string path)
{
    if (path.isDir)
    {
        JSONValue x = JSONValue.emptyObject;
        const f = buildPath(path, "excluded.jsonl");
        if (exists(f))
            foreach (line; readText(f).lineSplitter)
                if (line.strip.length)
                {
                    auto j = parseJSON(line);
                    x[j["name"].str] = j["reason"];
                }
        return x;
    }
    JSONValue header;
    readGoldens(path, header);
    if (header.type == JSONType.object)
        if (auto x = "excluded" in header.object)
            return *x;
    return JSONValue.emptyObject;
}

/// Writes `<dir>/excluded.jsonl`: `{name, reason}` per excluded fixture, sorted (removed when empty).
void writeExcluded(string dir, in JSONValue excluded)
{
    const f = buildPath(dir, "excluded.jsonl");
    if (excluded.object.length == 0)
    {
        if (exists(f))
            remove(f);
        return;
    }
    auto b = appender!string;
    foreach (k; excluded.object.keys.sort)
    {
        JSONValue j = JSONValue.emptyObject;
        j["name"] = k;
        j["reason"] = excluded[k];
        const modes = outOfScopeOfReason(excluded[k].str);
        if (modes.length)
            j["outOfScope"] = JSONValue(modes);
        b.put(canonical(j));
        b.put('\n');
    }
    write(f, b[]);
}

/// A measurement's `lines` (`[[node, count], ...]`), if any.
int[2][] linesOf(in JSONValue f)
{
    int[2][] r;
    if (auto l = "lines" in f.object)
        foreach (q; l.array)
            r ~= [cast(int) num(q[0]), cast(int) num(q[1])];
    return r;
}

/// The per-size probe of a calibration (`{"sizes": [[key, glyph1, glyph4, atom1, atom4], ...]}`), by size key.
Probe[string] probesOf(in JSONValue cal)
{
    Probe[string] r;
    if (cal.type != JSONType.object)
        return r;
    if (auto s = "sizes" in cal.object)
        foreach (q; s.array)
            r[q[0].str] = Probe(num(q[1]), num(q[2]), num(q[3]), num(q[4]));
    return r;
}

/// One measurement (a raw run's fixture entry, or a golden's vote).
Measured measuredFromJson(in JSONValue f)
{
    Measured m;
    if (auto e = "error" in f.object)
    {
        m.error = e.str;
        return m;
    }
    foreach (n; f["nodes"].array)
        m.nodes ~= Box(num(n[0]), num(n[1]), num(n[2]), num(n[3]));
    if (auto o = "origin" in f.object)
    {
        m.ox = num(o.array[0]);
        m.oy = num(o.array[1]);
    }
    if (auto c = "columns" in f.object)
        m.columns = c.type == JSONType.string ? c.str : null;
    if (auto c = "rows" in f.object)
        m.rows = c.type == JSONType.string ? c.str : null;
    if (auto fs = "first" in f.object)
        foreach (n; fs.array)
            m.first ~= Box(num(n[0]), num(n[1]), num(n[2]), num(n[3]));
    m.lines = linesOf(f);
    return m;
}

/// A probe as goldens record it: `[glyph1, glyph4, atom1, atom4]`, null where not measured.
Probe probeFromJson(in JSONValue q) => Probe(num(q[0]), num(q[1]), num(q[2]), num(q[3]));

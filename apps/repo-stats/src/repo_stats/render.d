/**
Query specification parsing, zero-copy index sorting, and Markdown/JSON
rendering for single and multiple `sparkles:dql` queries.
*/
module repo_stats.render;

import core.lifetime : move;
import std.algorithm.sorting : sort;
import std.conv : text;
import std.range.primitives : put;
import std.string : indexOf, strip;
import std.sumtype : match;
import std.typecons : Nullable;

import sparkles.base.buffer : UniqueBuffer;
import sparkles.base.expected : Expected, err, ok;
import sparkles.base.text.writers : writeInteger;
import sparkles.dql : ComparePayload, DqlEngine, DqlFilter, DqlSyntaxMode, evalDql,
    FuzzyPayload, GlobPayload, NullCheckPayload, parseDql, RegexPayload;
import sparkles.wired : toJSON;

import repo_stats.model : Dataset, LeanDataset, LeanRepoSchema, LeanRepoStats, RepoSchema, RepoStats;

@safe:

enum SortKey : ubyte
{
    stars,
    forks,
    commits,
    commits1y,
    contributors,
    prs,
    issues,
    code,
    disk,
}

string sortKeyName(SortKey k) @safe pure nothrow @nogc
{
    final switch (k)
    {
        case SortKey.stars: return "stars";
        case SortKey.forks: return "forks";
        case SortKey.commits: return "commits";
        case SortKey.commits1y: return "commits-1y";
        case SortKey.contributors: return "contributors";
        case SortKey.prs: return "prs";
        case SortKey.issues: return "issues";
        case SortKey.code: return "code";
        case SortKey.disk: return "disk";
    }
}

Expected!(SortKey, string) parseSortKey(scope const(char)[] s) @safe pure
{
    switch (s)
    {
        case "stars": return ok!string(SortKey.stars);
        case "forks": return ok!string(SortKey.forks);
        case "commits": return ok!string(SortKey.commits);
        case "commits-1y":
        case "commits1y": return ok!string(SortKey.commits1y);
        case "contributors": return ok!string(SortKey.contributors);
        case "prs": return ok!string(SortKey.prs);
        case "issues": return ok!string(SortKey.issues);
        case "code": return ok!string(SortKey.code);
        case "disk": return ok!string(SortKey.disk);
        default:
            return err!SortKey("invalid --sort \"" ~ s.idup
                ~ "\" (expected: stars, forks, commits, commits-1y, contributors, prs, issues, code, disk)");
    }
}

long sortValue(R)(in R r, SortKey k) @safe pure nothrow @nogc
{
    final switch (k)
    {
        case SortKey.stars: return r.stars;
        case SortKey.forks: return r.forks;
        case SortKey.commits: return r.commits.isNull ? -1L : cast(long) r.commits.get;
        case SortKey.commits1y: return r.commitsLastYear.isNull ? -1L : cast(long) r.commitsLastYear.get;
        case SortKey.contributors: return r.contributors.isNull ? -1L : cast(long) r.contributors.get;
        case SortKey.prs: return r.pullRequests;
        case SortKey.issues: return r.issues;
        case SortKey.code: return cast(long) r.codeBytes.value;
        case SortKey.disk: return cast(long) r.diskUsageKB.value;
    }
}

/// Sorts `indices` in-place by `key` descending (stars tie-breaker), avoiding
/// any `RepoStats` struct copies or `languages[]` duplications.
size_t[] sortIndices(R)(const(R)[] repos, size_t[] indices, SortKey key) @safe pure
{
    indices.sort!((a, b) {
        const va = sortValue(repos[a], key);
        const vb = sortValue(repos[b], key);
        return va != vb ? va > vb : repos[a].stars > repos[b].stars;
    });
    return indices;
}

RepoStats[] sortRepos(const(RepoStats)[] repos, SortKey key) @safe pure
{
    auto idx = new size_t[repos.length];
    foreach (i; 0 .. repos.length)
        idx[i] = i;
    sortIndices(repos, idx, key);
    auto result = new RepoStats[repos.length];
    foreach (i, k; idx)
    {
        ref const r = repos[k];
        result[i] = RepoStats(
            r.nameWithOwner, r.url, r.description, r.primaryLanguage, r.license,
            r.isArchived, r.createdAt, r.pushedAt, r.stars, r.forks,
            r.commits, r.commitsLastYear, r.contributors, r.pullRequests,
            r.issues, r.openIssues, r.codeBytes, r.diskUsageKB,
            r.languages.dup, r.attribution,
        );
    }
    return result;
}

struct QuerySpec
{
    string name;
    string raw;
    DqlFilter filter;
    Nullable!SortKey sort;
    Nullable!size_t limit;
}

/// True if any query AST references `fieldName` (used to decide whether
/// `LeanDataset` can skip `description`).
bool queriesReferenceField(ref const DqlEngine engine, const(QuerySpec)[] queries, scope const(char)[] fieldName) @safe pure nothrow @nogc
{
    import repo_stats.model : normalizeRepoPath;

    bool matchesField(scope const(char)[] rawPath) @safe pure nothrow @nogc
    {
        char[128] buf;
        return buf[0 .. normalizeRepoPath(rawPath, buf)] == fieldName;
    }

    foreach (ref const q; queries)
    {
        foreach (ref const node; q.filter.nodes)
        {
            const hit = node.payload.match!(
                (in ComparePayload p) => matchesField(engine.textOf(p.path)),
                (in RegexPayload p) => matchesField(engine.textOf(p.path)),
                (in GlobPayload p) => matchesField(engine.textOf(p.path)),
                (in FuzzyPayload p) => matchesField(engine.textOf(p.path)),
                (in NullCheckPayload p) => matchesField(engine.textOf(p.path)),
                (_) => false,
            );
            if (hit)
                return true;
        }
    }
    return false;
}

/// Parses a CLI query string (optionally prefixed with `Name: <expr>`).
Expected!(QuerySpec, string) parseQuerySpec(
    ref DqlEngine engine,
    scope const(char)[] input,
    string explicitName = null,
    Nullable!SortKey explicitSort = Nullable!SortKey.init,
    Nullable!size_t explicitLimit = Nullable!size_t.init,
    DqlSyntaxMode mode = DqlSyntaxMode.shorthand,
)
{
    string name = explicitName;
    const(char)[] raw = input.strip;
    if (name.length == 0)
    {
        const colon = raw.indexOf(": ");
        if (colon > 0)
        {
            const prefix = raw[0 .. colon];
            bool hasOp;
            foreach (c; prefix)
                if (c == '>' || c == '<' || c == '=' || c == '!' || c == '&' || c == '|' || c == '(' || c == ')')
                    hasOp = true;
            if (!hasOp)
            {
                name = prefix.strip.idup;
                raw = raw[colon + 2 .. $].strip;
            }
        }
    }

    auto parsed = parseDql!RepoSchema(engine, raw, mode);
    if (parsed.hasError)
        return err!QuerySpec(text("query parse error at offset ", parsed.error.offset, ": ", parsed.error.message));

    QuerySpec spec;
    spec.name = name;
    spec.raw = raw.idup;
    spec.filter = move(parsed.value);
    spec.sort = explicitSort;
    spec.limit = explicitLimit;
    return ok!string(move(spec));
}

private void putCommaNum(W)(ref W w, ulong n) @safe pure nothrow @nogc
{
    UniqueBuffer!(char, 32) digits;
    writeInteger(digits, n);
    const s = digits[];
    const rem = s.length % 3;
    foreach (i, c; s)
    {
        if (i > 0 && (i % 3) == rem)
            put(w, ',');
        char[1] one = c;
        put(w, one[]);
    }
}

private void putOptNum(W)(ref W w, Nullable!uint v) @safe pure nothrow @nogc
{
    if (v.isNull)
        put(w, "?");
    else
        putCommaNum(w, v.get);
}

/// Formats `bytes / 1e6` to 1 decimal place without `std.format`.
private void putMb(W)(ref W w, ulong bytes) @safe pure nothrow @nogc
{
    const tenths = (bytes + 50_000) / 100_000;
    writeInteger(w, tenths / 10);
    put(w, ".");
    writeInteger(w, tenths % 10);
}

private void putEscCell(W)(ref W w, scope const(char)[] s) @safe pure nothrow @nogc
{
    foreach (c; s.strip)
    {
        if (c == '|')
            put(w, `\|`);
        else if (c == '\n' || c == '\r' || c == '\t')
            put(w, " ");
        else
        {
            char[1] one = c;
            put(w, one[]);
        }
    }
}

private void appendTable(W, R)(ref W w, const(R)[] repos, const(size_t)[] rowIndices) @safe pure nothrow @nogc
{
    put(w, "| # | Repository | Credited to | Stars | Forks | Commits | Commits 1y | Contributors | PRs | Issues (open) | Code MB | Disk MB | Language |\n");
    put(w, "|--:|---|---|--:|--:|--:|--:|--:|--:|--:|--:|--:|---|\n");
    foreach (i, idx; rowIndices)
    {
        ref const r = repos[idx];
        put(w, "| ");
        writeInteger(w, i + 1);
        put(w, " | [");
        put(w, r.nameWithOwner);
        put(w, "](");
        put(w, r.url);
        put(w, ")");
        if (r.isArchived)
            put(w, " (archived)");
        put(w, " | [@");
        put(w, r.attribution.login);
        put(w, "](https://github.com/");
        put(w, r.attribution.login);
        put(w, ")");
        if (r.attribution.via != "owner")
            put(w, " (top contributor)");
        put(w, " | ");
        putCommaNum(w, r.stars);
        put(w, " | ");
        putCommaNum(w, r.forks);
        put(w, " | ");
        putOptNum(w, r.commits);
        put(w, " | ");
        putOptNum(w, r.commitsLastYear);
        put(w, " | ");
        putOptNum(w, r.contributors);
        put(w, " | ");
        putCommaNum(w, r.pullRequests);
        put(w, " | ");
        putCommaNum(w, r.issues);
        put(w, " (");
        putCommaNum(w, r.openIssues);
        put(w, ") | ");
        putMb(w, r.codeBytes.toBytes());
        put(w, " | ");
        putMb(w, r.diskUsageKB.toBytes());
        put(w, " | ");
        if (!r.primaryLanguage.isNull)
            putEscCell(w, r.primaryLanguage.get);
        put(w, " |\n");
    }
}

/// Renders a `Dataset` or `LeanDataset` (0, 1, or N queries) as Markdown.
string renderMarkdown(Ds)(
    ref DqlEngine engine,
    in Ds ds,
    const(QuerySpec)[] queries,
    SortKey defaultSort,
    size_t defaultLimit,
    uint minStars,
) @safe
{
    static if (is(Ds == LeanDataset))
        alias EvalSchema = LeanRepoSchema;
    else
        alias EvalSchema = RepoSchema;

    UniqueBuffer!(char, 4096) outBuf;
    const since = ds.lastYearSince.length >= 10 ? ds.lastYearSince[0 .. 10] : "?";

    void putMethodLine()
    {
        put(outBuf, "A repo is credited if a user whose GitHub location matches ");
        put(outBuf, ds.country.name);
        put(outBuf, " owns it, or is its #1 human contributor by commits (checked for repos with >= ");
        writeInteger(outBuf, ds.params.contribMinStars);
        put(outBuf, " stars). Forks excluded. \"Commits 1y\" counts default-branch commits since ");
        put(outBuf, since);
        put(outBuf, ". Contributors are counted for repos with >= ");
        writeInteger(outBuf, ds.params.contributorsMinStars);
        put(outBuf, " stars (\"?\" otherwise).\n\n");
    }

    size_t[] baseEligible;
    baseEligible.reserve(ds.repos.length);
    foreach (i, ref const r; ds.repos)
        if (r.stars >= minStars)
            baseEligible ~= i;

    if (queries.length == 0)
    {
        sortIndices(ds.repos, baseEligible, defaultSort);
        auto rows = baseEligible.length > defaultLimit ? baseEligible[0 .. defaultLimit] : baseEligible;
        put(outBuf, "# Biggest open-source projects by developers from ");
        put(outBuf, ds.country.name);
        put(outBuf, "\n\nGenerated ");
        put(outBuf, ds.generatedAt);
        put(outBuf, ". Sorted by **");
        put(outBuf, sortKeyName(defaultSort));
        put(outBuf, "**, top ");
        writeInteger(outBuf, rows.length);
        put(outBuf, " of ");
        writeInteger(outBuf, baseEligible.length);
        put(outBuf, " repos");
        if (minStars > 1)
        {
            put(outBuf, " with >= ");
            writeInteger(outBuf, minStars);
            put(outBuf, " stars");
        }
        put(outBuf, " (");
        writeInteger(outBuf, ds.repos.length);
        put(outBuf, " total) credited to ");
        writeInteger(outBuf, ds.counts.users);
        put(outBuf, " located users (followers >= ");
        writeInteger(outBuf, ds.params.minFollowers);
        put(outBuf, ").\n\n");
        putMethodLine();
        appendTable(outBuf, ds.repos, rows);
        return outBuf[].idup;
    }

    if (queries.length == 1)
    {
        ref const q = queries[0];
        const sKey = q.sort.isNull ? defaultSort : q.sort.get;
        const lim = q.limit.isNull ? defaultLimit : q.limit.get;
        size_t[] matched;
        foreach (idx; baseEligible)
            if (evalDql!EvalSchema(engine, q.filter, ds.repos[idx]))
                matched ~= idx;
        sortIndices(ds.repos, matched, sKey);
        auto rows = matched.length > lim ? matched[0 .. lim] : matched;
        if (q.name.length)
        {
            put(outBuf, "# ");
            put(outBuf, q.name);
            put(outBuf, " — ");
            put(outBuf, ds.country.name);
        }
        else
        {
            put(outBuf, "# Biggest open-source projects by developers from ");
            put(outBuf, ds.country.name);
        }
        put(outBuf, "\n\nGenerated ");
        put(outBuf, ds.generatedAt);
        put(outBuf, ". Query: `");
        put(outBuf, q.raw);
        put(outBuf, "`. Sorted by **");
        put(outBuf, sortKeyName(sKey));
        put(outBuf, "**, top ");
        writeInteger(outBuf, rows.length);
        put(outBuf, " of ");
        writeInteger(outBuf, matched.length);
        put(outBuf, " matching repos (");
        writeInteger(outBuf, ds.repos.length);
        put(outBuf, " total) credited to ");
        writeInteger(outBuf, ds.counts.users);
        put(outBuf, " located users (followers >= ");
        writeInteger(outBuf, ds.params.minFollowers);
        put(outBuf, ").\n\n");
        putMethodLine();
        appendTable(outBuf, ds.repos, rows);
        return outBuf[].idup;
    }

    // Multiple queries: summary table + one section per query.
    struct EvalSection
    {
        string label;
        string raw;
        SortKey sKey;
        size_t matchedCount;
        size_t[] rows;
    }

    EvalSection[] sections;
    sections.reserve(queries.length);
    foreach (qi, ref const q; queries)
    {
        const sKey = q.sort.isNull ? defaultSort : q.sort.get;
        const lim = q.limit.isNull ? defaultLimit : q.limit.get;
        size_t[] matched;
        foreach (idx; baseEligible)
            if (evalDql!EvalSchema(engine, q.filter, ds.repos[idx]))
                matched ~= idx;
        sortIndices(ds.repos, matched, sKey);
        auto rows = matched.length > lim ? matched[0 .. lim] : matched;
        sections ~= EvalSection(q.name.length ? q.name : text("Query ", qi + 1), q.raw, sKey, matched.length, rows);
    }

    put(outBuf, "# Open-source project queries for ");
    put(outBuf, ds.country.name);
    put(outBuf, "\n\nGenerated ");
    put(outBuf, ds.generatedAt);
    put(outBuf, ". ");
    writeInteger(outBuf, queries.length);
    put(outBuf, " queries evaluated against ");
    writeInteger(outBuf, ds.repos.length);
    put(outBuf, " repos credited to ");
    writeInteger(outBuf, ds.counts.users);
    put(outBuf, " located users (followers >= ");
    writeInteger(outBuf, ds.params.minFollowers);
    put(outBuf, ").\n\n");
    putMethodLine();
    put(outBuf, "| # | Query | Filter | Matches | Sort |\n|--:|---|---|--:|---|\n");
    foreach (i, ref const s; sections)
    {
        put(outBuf, "| ");
        writeInteger(outBuf, i + 1);
        put(outBuf, " | ");
        putEscCell(outBuf, s.label);
        put(outBuf, " | `");
        putEscCell(outBuf, s.raw);
        put(outBuf, "` | ");
        putCommaNum(outBuf, s.matchedCount);
        put(outBuf, " | ");
        put(outBuf, sortKeyName(s.sKey));
        put(outBuf, " |\n");
    }

    foreach (ref const s; sections)
    {
        put(outBuf, "\n## ");
        put(outBuf, s.label);
        put(outBuf, "\n\nFilter: `");
        put(outBuf, s.raw);
        put(outBuf, "` — showing ");
        writeInteger(outBuf, s.rows.length);
        put(outBuf, " of ");
        writeInteger(outBuf, s.matchedCount);
        put(outBuf, " matching repos (sorted by **");
        put(outBuf, sortKeyName(s.sKey));
        put(outBuf, "**).\n\n");
        appendTable(outBuf, ds.repos, s.rows);
    }
    return outBuf[].idup;
}

struct JsonQueryResult
{
    string name;
    string query;
    string sort;
    size_t totalMatches;
    RepoStats[] repos;
}

/// Renders query results as JSON via `sparkles:wired`.
string renderQueryJson(
    ref DqlEngine engine,
    in Dataset ds,
    const(QuerySpec)[] queries,
    SortKey defaultSort,
    size_t defaultLimit,
    uint minStars,
) @safe
{
    size_t[] baseEligible;
    baseEligible.reserve(ds.repos.length);
    foreach (i, ref const r; ds.repos)
        if (r.stars >= minStars)
            baseEligible ~= i;

    RepoStats[] materialize(const(size_t)[] idxs)
    {
        auto outRows = new RepoStats[idxs.length];
        foreach (i, k; idxs)
        {
            ref const r = ds.repos[k];
            outRows[i] = RepoStats(
                r.nameWithOwner, r.url, r.description, r.primaryLanguage, r.license,
                r.isArchived, r.createdAt, r.pushedAt, r.stars, r.forks,
                r.commits, r.commitsLastYear, r.contributors, r.pullRequests,
                r.issues, r.openIssues, r.codeBytes, r.diskUsageKB,
                r.languages.dup, r.attribution,
            );
        }
        return outRows;
    }

    if (queries.length == 0)
    {
        sortIndices(ds.repos, baseEligible, defaultSort);
        auto rows = baseEligible.length > defaultLimit ? baseEligible[0 .. defaultLimit] : baseEligible;
        auto enc = toJSON(materialize(rows));
        return enc.value[].idup ~ "\n";
    }

    JsonQueryResult[] results;
    foreach (i, ref const q; queries)
    {
        const sKey = q.sort.isNull ? defaultSort : q.sort.get;
        const lim = q.limit.isNull ? defaultLimit : q.limit.get;
        size_t[] matched;
        foreach (idx; baseEligible)
            if (evalDql!RepoSchema(engine, q.filter, ds.repos[idx]))
                matched ~= idx;
        sortIndices(ds.repos, matched, sKey);
        auto rows = matched.length > lim ? matched[0 .. lim] : matched;
        results ~= JsonQueryResult(q.name.length ? q.name : text("Query ", i + 1), q.raw,
            sortKeyName(sKey), matched.length, materialize(rows));
    }
    auto enc = toJSON(results);
    return enc.value[].idup ~ "\n";
}

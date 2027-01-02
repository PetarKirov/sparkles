/**
Command-line interface for `repo-stats` built on `sparkles:core-cli` (`runCli`).
*/
module repo_stats.cli;

import core.lifetime : move;
import core.time : days;
import std.algorithm.sorting : sort;
import std.array : join;
import std.conv : text;
import std.datetime.date : Date;
import std.datetime.systime : Clock;
import std.file : exists, mkdirRecurse, read, readText, write;
import std.json : JSONType, JSONValue, parseJSON;
import std.path : buildPath, dirName;
import std.process : environment, thisProcessID;
import std.stdio : stderr, stdout, writefln, writeln;
import std.sumtype : SumType;
import std.typecons : Nullable;

import sparkles.base.vfs.handles : ambientAuthority, openRoot;
import sparkles.base.vfs.types : Rights;
import sparkles.core_cli.args : Argument, Command, failRun, Flatten, Option, ranOk,
    runCli, RunExpected, Subcommands;
import sparkles.dql : buildMultiQueryPlan, DqlEngine, DqlFilter;
import sparkles.event_horizon.sys : BlockingVfs;
import sparkles.wired : fromJSON, toJSON;

import repo_stats.discover : discoverUsers;
import repo_stats.model : Country, Dataset, DatasetCounts, FetchParams, FetchStage,
    LeanDataset, repoFieldStage, RepoSchema;
import repo_stats.render : parseQuerySpec, parseSortKey, queriesReferenceField, QuerySpec,
    renderMarkdown, renderQueryJson, SortKey, sortRepos;
import repo_stats.repos : attributeRepos, fetchRepoStats;
import repo_stats.store_cache : StoreCache;
import repo_stats.transport : CurlGitHubTransport, resolveToken;

/// Shared query/output options across `fetch`, `render`, and `query`.
struct QueryFlags
{
    @(Option("q|query", description: "DQL filter expression (repeatable; optional `Name: expr` prefix; `?` prints schema).",
        placeholder: "EXPR"))
    string[] query;

    @(Option("queries", description: "JSON file containing an array of query strings or `{ name?, query, sort?, limit? }` objects.",
        placeholder: "FILE"))
    string queriesFile;

    @(Option("sort", description: "Sort key: stars, forks, commits, commits-1y, contributors, prs, issues, code, disk.",
        placeholder: "KEY"))
    string sort = "stars";

    @(Option("limit", description: "Maximum rows per Markdown table.", placeholder: "N"))
    size_t limit = 200;

    @(Option("min-stars", description: "Minimum stars threshold.", placeholder: "N"))
    uint minStars = 1;

    @(Option("data", description: "Override dataset JSON path (defaults to `data/<country>.json`).",
        placeholder: "FILE"))
    string dataPath;

    @(Option("out", description: "Output path (`-` for stdout).", placeholder: "FILE"))
    string outPath;
}

/// Top-level `repo-stats` CLI.
@(Command("repo-stats", shortDescription:
    "Find and query the biggest open-source GitHub projects by country, with content-addressed caching and DQL filtering."))
struct RepoStatsCli
{
    @Subcommands
    SumType!(FetchCmd, RenderCmd, QueryCmd, CacheCmd) command;
}

/// `repo-stats fetch`: discover users, attribute repos, and fetch metrics with staged DQL pruning.
@(Command("fetch", shortDescription:
    "Fetch GitHub repos for a country using per-entity Store caching and staged DQL pruning."))
struct FetchCmd
{
    @(Argument("COUNTRY", description: "Country id (reads `countries/<country>.json` unless `--country-file` is set)."))
    string country;

    @Flatten
    QueryFlags common;

    @(Option("country-file", description: "Override country definition JSON file.", placeholder: "FILE"))
    string countryFile;

    @(Option("min-followers", description: "Only scan located users with at least N followers.", placeholder: "N"))
    uint minFollowers = 10;

    @(Option("contrib-min-stars", description: "Minimum stars for third-party top-contributor attribution checks.",
        placeholder: "N"))
    uint contribMinStars = 50;

    @(Option("contributors-min-stars", description: "Minimum stars for counting contributors (1 REST call each).",
        placeholder: "N"))
    uint contributorsMinStars = 10;

    @(Option("since", description: "Pin the `commits-1y` window start date (`YYYY-MM-DD`).", placeholder: "DATE"))
    string since;

    @(Option("json-out", description: "Write filtered dataset JSON to this path.", placeholder: "FILE"))
    string jsonOut;

    @(Option("cache-dir", description: "Override content-addressed cache directory.", placeholder: "DIR"))
    string cacheDir;

    @(Option("cache-ttl", description: "Cache TTL in hours (0 disables expiry).", placeholder: "HOURS"))
    long cacheTtlHours = 168;

    @(Option("refresh", description: "Bypass cached entries and refetch fresh responses."))
    bool refresh;

    @(Option("allow-incomplete", description: "Write output even if some users or repos were dropped due to API errors."))
    bool allowIncomplete;

    @(Option("verbose", description: "Enable verbose API logging."))
    bool verbose;

    RunExpected!void run()
    {
        if (hasHelpQuery(common.query))
        {
            printSchemaHelp();
            return ranOk();
        }
        auto sortRes = parseSortKey(common.sort);
        if (sortRes.hasError)
            return failRun(sortRes.error);

        string sinceIso;
        try
            sinceIso = resolveSince(since);
        catch (Exception e)
            return failRun("invalid --since date: " ~ e.msg);

        DqlEngine engine;
        QuerySpec[] queries;
        try
            queries = loadQuerySpecs(engine, common.queriesFile, common.query);
        catch (Exception e)
            return failRun(e.msg);

        const cFile = countryFile.length ? countryFile : buildPath("countries", country ~ ".json");
        if (!exists(cFile))
            return failRun("unknown country file " ~ cFile);

        auto cRes = fromJSON!Country(readFileFast(cFile));
        if (cRes.hasError)
            return failRun(text("invalid country JSON: ", cRes.error));
        auto countryDef = cRes.value;
        if (countryDef.id.length == 0)
            countryDef.id = country;

        auto tokRes = resolveToken();
        if (tokRes.hasError)
            return failRun(tokRes.error);

        const rootPath = resolveCacheRoot(cacheDir);
        if (const mkErr = ensureCacheDir(rootPath))
            return failRun(mkErr);
        BlockingVfs vfs;
        auto dirRes = openRoot!(Rights.all)(&vfs, rootPath, ambientAuthority());
        if (dirRes.hasError)
            return failRun("cannot open cache dir " ~ rootPath);
        const ttlSecs = cacheTtlHours > 0 ? cacheTtlHours * 3600L : 0L;
        auto cacheRes = StoreCache!(typeof(dirRes.value)).open(
            move(dirRes.value), text("fetch-", thisProcessID), refresh, ttlSecs);
        if (cacheRes.hasError)
            return failRun(cacheRes.error);
        auto cache = move(cacheRes.value);
        scope (exit) cache.close();

        auto transport = CurlGitHubTransport(tokRes.value, verbose);

        auto filters = new DqlFilter[queries.length];
        foreach (i; 0 .. queries.length)
            filters[i] = move(queries[i].filter);
        auto plan = buildMultiQueryPlan!FetchStage(engine, filters, &repoFieldStage);

        auto usersRes = discoverUsers(transport, cache, countryDef, minFollowers);
        if (usersRes.hasError)
            return failRun(usersRes.error);

        auto attrRes = attributeRepos(transport, cache, usersRes.value, common.minStars, contribMinStars, engine, plan);
        bool runAborted = attrRes.rateLimitAborted;
        size_t droppedRepos;
        auto repos = sortRepos(
            fetchRepoStats(transport, cache, attrRes.attributed, sinceIso, contributorsMinStars, engine, plan,
                &droppedRepos, &runAborted),
            SortKey.stars,
        );
        if (attrRes.droppedUsers > 0 || attrRes.droppedContributors > 0 || droppedRepos > 0 || runAborted)
        {
            const msg = text("incomplete fetch: dropped ", attrRes.droppedUsers,
                " user(s), ", attrRes.droppedContributors, " contributor check(s), and ",
                droppedRepos, " repo(s) due to API errors");
            if (!allowIncomplete)
                return failRun(msg ~ " (pass --allow-incomplete to write partial output)");
            stderr.writefln("[fetch] warning: %s", msg);
        }

        foreach (i; 0 .. queries.length)
            queries[i].filter = move(filters[i]);

        Dataset ds;
        ds.country = countryDef;
        ds.generatedAt = Clock.currTime().toISOExtString();
        ds.params = FetchParams(minFollowers, common.minStars, contribMinStars, contributorsMinStars);
        ds.lastYearSince = sinceIso;
        ds.counts = DatasetCounts(usersRes.value.length, attrRes.checked, repos.length);
        ds.contributorsUnavailable = attrRes.unavailable.sort().release();
        ds.repos = repos;

        const defaultJson = common.dataPath.length ? common.dataPath : buildPath("data", country ~ ".json");
        const targetJson = jsonOut.length ? jsonOut : (queries.length == 0 ? defaultJson : null);
        if (targetJson.length)
        {
            auto enc = toJSON(ds);
            if (enc.hasError)
                return failRun(text("failed to encode dataset JSON: ", enc.error));
            writeOutput(targetJson, enc.value[].idup ~ "\n");
        }

        const targetMd = common.outPath.length ? common.outPath
            : (queries.length == 0 ? buildPath("data", country ~ ".md") : "-");
        writeOutput(targetMd, renderMarkdown(engine, ds, queries, sortRes.value, common.limit, common.minStars));

        stderr.writefln("[fetch] done (graphql %s, cost %s; rest %s; store hits %s, misses %s, ttl %sh)",
            transport.stats.graphqlCalls, transport.stats.graphqlCost,
            transport.stats.restCalls, cache.hits, cache.misses, cacheTtlHours);
        return ranOk();
    }
}

/// `repo-stats render`: render Markdown from an existing JSON dataset (zero API calls).
@(Command("render", shortDescription:
    "Render Markdown tables from an existing dataset JSON without making API calls."))
struct RenderCmd
{
    @(Argument("COUNTRY", description: "Country id (reads `data/<country>.json` unless `--data` is set)."))
    string country;

    @Flatten
    QueryFlags common;

    RunExpected!void run()
    {
        if (hasHelpQuery(common.query))
        {
            printSchemaHelp();
            return ranOk();
        }
        const targetOut = common.outPath.length ? common.outPath : buildPath("data", country ~ ".md");
        auto res = runLocalQuery(country, common, jsonOutput: false, targetOut: targetOut);
        if (res.hasError)
            return res;
        if (targetOut != "-")
            stderr.writefln("[render] wrote %s", targetOut);
        return ranOk();
    }
}

/// `repo-stats query`: run one or more DQL queries against an existing JSON dataset.
@(Command("query", shortDescription:
    "Evaluate one or more DQL queries against an existing dataset JSON (prints to stdout by default)."))
struct QueryCmd
{
    @(Argument("COUNTRY", description: "Country id (reads `data/<country>.json` unless `--data` is set).",
        optional: true))
    string country;

    @Flatten
    QueryFlags common;

    @(Option("json", description: "Emit JSON instead of Markdown."))
    bool json;

    RunExpected!void run()
    {
        if (hasHelpQuery(common.query))
        {
            printSchemaHelp();
            return ranOk();
        }
        if (country.length == 0 && common.dataPath.length == 0)
            return failRun("missing COUNTRY argument (or pass `--data FILE`, or `-q ?` for schema help)");

        const targetOut = common.outPath.length ? common.outPath : "-";
        auto res = runLocalQuery(country, common, jsonOutput: json, targetOut: targetOut);
        if (res.hasError)
            return res;
        if (targetOut != "-")
            stderr.writefln("[query] wrote %s", targetOut);
        return ranOk();
    }
}

/// `repo-stats cache`: inspect, verify, or evict the content-addressed Store.
@(Command("cache", shortDescription: "Inspect, verify, or evict the content-addressed entity store."))
struct CacheCmd
{
    @Subcommands
    SumType!(CacheStatsCmd, CacheVerifyCmd, CacheEvictCmd) command;
}

@(Command("stats", shortDescription: "Show entry count and byte size of the entity store."))
struct CacheStatsCmd
{
    @(Option("cache-dir", description: "Override cache directory.", placeholder: "DIR"))
    string cacheDir;

    RunExpected!void run()
    {
        const rootPath = resolveCacheRoot(cacheDir);
        if (const mkErr = ensureCacheDir(rootPath))
            return failRun(mkErr);
        BlockingVfs vfs;
        auto dirRes = openRoot!(Rights.all)(&vfs, rootPath, ambientAuthority());
        if (dirRes.hasError)
            return failRun("cannot open cache dir " ~ rootPath);
        auto cacheRes = StoreCache!(typeof(dirRes.value)).open(move(dirRes.value), text("cli-", thisProcessID));
        if (cacheRes.hasError)
            return failRun(cacheRes.error);
        auto cache = move(cacheRes.value);
        scope (exit) cache.close();

        auto entries = cache.listEntries();
        ulong totalBytes;
        foreach (ref const e; entries)
            totalBytes += e.bytes;
        writefln("cache: %s\nentries: %s\nbytes: %s", rootPath, entries.length, totalBytes);
        return ranOk();
    }
}

@(Command("verify", shortDescription: "Verify BLAKE3 records and payloads in the entity store."))
struct CacheVerifyCmd
{
    @(Option("cache-dir", description: "Override cache directory.", placeholder: "DIR"))
    string cacheDir;

    RunExpected!void run()
    {
        const rootPath = resolveCacheRoot(cacheDir);
        if (const mkErr = ensureCacheDir(rootPath))
            return failRun(mkErr);
        BlockingVfs vfs;
        auto dirRes = openRoot!(Rights.all)(&vfs, rootPath, ambientAuthority());
        if (dirRes.hasError)
            return failRun("cannot open cache dir " ~ rootPath);
        auto cacheRes = StoreCache!(typeof(dirRes.value)).open(move(dirRes.value), text("cli-", thisProcessID));
        if (cacheRes.hasError)
            return failRun(cacheRes.error);
        auto cache = move(cacheRes.value);
        scope (exit) cache.close();

        auto entries = cache.listEntries();
        auto corrupt = cache.store.verify();
        const unverified = cache.store.unverified;
        // What verification could not judge is neither counted verified nor
        // hidden behind a corrupt count (codex review 32, finding 10; codex
        // review 33, finding 15; agy review 33, finding 18).
        const judged = corrupt.length + unverified.length;
        const okCount = entries.length >= judged ? entries.length - judged : 0;
        writefln("verified %s/%s entries in %s", okCount, entries.length, rootPath);
        foreach (what; unverified)
            writefln("not verified: %s", what);
        if (corrupt.length || unverified.length)
            return failRun(text(corrupt.length, " cache entries failed verification, ", unverified.length,
                " could not be verified"));
        return ranOk();
    }
}

@(Command("evict", shortDescription: "Evict least-recently-used entries beyond size bounds."))
struct CacheEvictCmd
{
    @(Option("cache-dir", description: "Override cache directory.", placeholder: "DIR"))
    string cacheDir;

    @(Option("max-mb", description: "Maximum result bytes to retain in MiB.", placeholder: "N"))
    ulong maxMb = 512;

    RunExpected!void run()
    {
        const rootPath = resolveCacheRoot(cacheDir);
        if (const mkErr = ensureCacheDir(rootPath))
            return failRun(mkErr);
        BlockingVfs vfs;
        auto dirRes = openRoot!(Rights.all)(&vfs, rootPath, ambientAuthority());
        if (dirRes.hasError)
            return failRun("cannot open cache dir " ~ rootPath);
        auto cacheRes = StoreCache!(typeof(dirRes.value)).open(move(dirRes.value), text("cli-", thisProcessID));
        if (cacheRes.hasError)
            return failRun(cacheRes.error);
        auto cache = move(cacheRes.value);
        scope (exit) cache.close();

        const rep = cache.evict(maxMb * 1024UL * 1024UL, 64UL * 1024UL * 1024UL);
        writefln("evicted %s entries (%s bytes remaining)", rep.evicted.length, rep.resultBytes);
        return ranOk();
    }
}

/// Entry point dispatched through `sparkles.core_cli.args.runCli`.
int runRepoStats(string[] args) => runCli!RepoStatsCli(args);

// ── Helpers ──────────────────────────────────────────────────────────────────

private bool hasHelpQuery(const(string)[] rawQueries) @safe pure nothrow @nogc
{
    foreach (q; rawQueries)
        if (q == "?" || q == "help")
            return true;
    return false;
}

private void printSchemaHelp()
{
    writeln("Queryable fields for RepoStats (sparkles:dql):\n");
    foreach (ref const doc; RepoSchema.paths)
    {
        string aliasStr = doc.aliases.length ? " (aliases: " ~ doc.aliases.join(", ") ~ ")" : "";
        string unitStr = doc.acceptedUnits.length ? " [units: " ~ doc.acceptedUnits.join(", ") ~ "]" : "";
        writefln("  %-22s %-18s%s%s", doc.path, doc.typeName, aliasStr, unitStr);
    }
    writeln("\nExample:");
    writeln(`  commits1y > 500 & PRs > 100 & code > 1MiB & stars > 5`);
}

/// Raw file read skipping `readText`'s extra UTF-8 validation pass (`wired` validates UTF-8 during scan).
private const(char)[] readFileFast(string path) @trusted
{
    return cast(const(char)[]) read(path);
}

private RunExpected!void runLocalQuery(string country, in QueryFlags common, bool jsonOutput, string targetOut)
{
    auto sortRes = parseSortKey(common.sort);
    if (sortRes.hasError)
        return failRun(sortRes.error);

    DqlEngine engine;
    QuerySpec[] queries;
    try
        queries = loadQuerySpecs(engine, common.queriesFile, common.query);
    catch (Exception e)
        return failRun(e.msg);

    const jsonPath = common.dataPath.length ? common.dataPath : buildPath("data", country ~ ".json");
    if (!exists(jsonPath))
        return failRun("dataset not found: " ~ jsonPath);

    const rawJson = readFileFast(jsonPath);

    // Fast path: Markdown output when no query inspects `description` uses `LeanDataset`,
    // letting `sparkles:wired` skip `languages[]` and `description` without GC allocations.
    if (!jsonOutput && !queriesReferenceField(engine, queries, "description"))
    {
        auto dsRes = fromJSON!LeanDataset(rawJson);
        if (dsRes.hasError)
            return failRun(text("failed to decode ", jsonPath, ": ", dsRes.error));
        writeOutput(targetOut, renderMarkdown(engine, dsRes.value, queries, sortRes.value, common.limit, common.minStars));
        return ranOk();
    }

    auto dsRes = fromJSON!Dataset(rawJson);
    if (dsRes.hasError)
        return failRun(text("failed to decode ", jsonPath, ": ", dsRes.error));
    if (jsonOutput)
        writeOutput(targetOut, renderQueryJson(engine, dsRes.value, queries, sortRes.value, common.limit, common.minStars));
    else
        writeOutput(targetOut, renderMarkdown(engine, dsRes.value, queries, sortRes.value, common.limit, common.minStars));
    return ranOk();
}

private string ensureCacheDir(string path)
{
    try
    {
        if (!exists(path))
            mkdirRecurse(path);
        return null;
    }
    catch (Exception e)
    {
        return "cannot create cache dir " ~ path ~ ": " ~ e.msg;
    }
}

private string resolveCacheRoot(string configured)
{
    if (configured.length)
        return configured;
    const xdg = environment.get("XDG_CACHE_HOME", "");
    const base = xdg.length ? xdg : buildPath(environment.get("HOME", "/tmp"), ".cache");
    return buildPath(base, "sparkles", "repo-stats");
}

private string resolveSince(string flag)
{
    if (flag.length)
    {
        const d = Date.fromISOExtString(flag.length >= 10 ? flag[0 .. 10] : flag);
        return d.toISOExtString() ~ "T00:00:00.000Z";
    }
    const today = cast(Date) Clock.currTime();
    const past = today - 365.days;
    return past.toISOExtString() ~ "T00:00:00.000Z";
}

private void writeOutput(string path, string content)
{
    if (path == "-")
    {
        stdout.write(content);
    }
    else
    {
        const parent = dirName(path);
        if (parent.length && !exists(parent))
            mkdirRecurse(parent);
        write(path, content);
    }
}

private QuerySpec[] loadQuerySpecs(ref DqlEngine engine, string queriesFile, const(string)[] rawQueries)
{
    JSONValue[] fileItems;
    if (queriesFile.length)
    {
        auto arr = parseJSON(readFileFast(queriesFile));
        if (arr.type != JSONType.array)
            throw new Exception(queriesFile ~ ": expected JSON array");
        fileItems = arr.array;
    }

    // Pre-size so GC array append never relocates move-only `DqlFilter` buffers.
    auto specs = new QuerySpec[fileItems.length + rawQueries.length];
    size_t idx;

    foreach (item; fileItems)
    {
        if (item.type == JSONType.string)
        {
            auto r = parseQuerySpec(engine, item.str);
            if (r.hasError) throw new Exception(r.error);
            specs[idx++] = move(r.value);
        }
        else if (item.type == JSONType.object && "query" in item && item["query"].type == JSONType.string)
        {
            string name = ("name" in item && item["name"].type == JSONType.string) ? item["name"].str : null;
            Nullable!SortKey s;
            if ("sort" in item && item["sort"].type == JSONType.string)
            {
                auto sk = parseSortKey(item["sort"].str);
                if (sk.hasError) throw new Exception(sk.error);
                s = Nullable!SortKey(sk.value);
            }
            Nullable!size_t lim;
            if ("limit" in item && item["limit"].type != JSONType.null_)
            {
                if (item["limit"].type != JSONType.integer && item["limit"].type != JSONType.uinteger)
                    throw new Exception(queriesFile ~ ": limit must be a non-negative integer");
                if (item["limit"].type == JSONType.integer && item["limit"].integer < 0)
                    throw new Exception(queriesFile ~ ": limit must be non-negative");
                const rawLim = item["limit"].type == JSONType.uinteger
                    ? item["limit"].uinteger : cast(ulong) item["limit"].integer;
                lim = Nullable!size_t(cast(size_t) rawLim);
            }
            auto r = parseQuerySpec(engine, item["query"].str, name, s, lim);
            if (r.hasError) throw new Exception(r.error);
            specs[idx++] = move(r.value);
        }
        else
            throw new Exception(queriesFile ~ ": invalid query entry");
    }
    foreach (q; rawQueries)
    {
        auto r = parseQuerySpec(engine, q);
        if (r.hasError) throw new Exception(r.error);
        specs[idx++] = move(r.value);
    }
    return specs;
}

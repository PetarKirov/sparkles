/**
Domain models for `repo-stats`, shared between `sparkles:wired` JSON
(de)serialization and `sparkles:dql`'s reflected `DqlSchema!RepoStats`.
*/
module repo_stats.model;

import std.typecons : Nullable;

import sparkles.dql : DqlFieldState, DqlSchema;
import sparkles.metadata : Aliases, Description, WireName;
import sparkles.wired : WireAs, WireOptional;

import repo_stats.units : ByteSize, DataSizeAdapter, KibibyteSize;

@safe:

struct Country
{
    @WireOptional() string id;
    string name;
    string[] aliases;
    @WireOptional() string[] exclude;
}

struct LocatedUser
{
    string login;
    @WireOptional() Nullable!string name;
    string location;
    uint followers;
}

struct Attribution
{
    /// `"owner"` or `"top-contributor"`.
    string via;
    string login;
    string location;
    @WireOptional() Nullable!uint contributions;
}

struct LanguageBytes
{
    string name;
    ulong bytes;
}

struct RepoStats
{
    string nameWithOwner;
    string url;
    @WireOptional() Nullable!string description;
    @Aliases("lang", "language")
    @WireOptional() Nullable!string primaryLanguage;
    @WireOptional() Nullable!string license;
    @Aliases("archived")
    bool isArchived;
    @Aliases("created")
    string createdAt;
    @Aliases("pushed")
    @WireOptional() Nullable!string pushedAt;
    @Aliases("stargazers")
    uint stars;
    uint forks;
    @WireOptional() Nullable!uint commits;
    @Aliases("commits1y", "commits-1y")
    @WireOptional() Nullable!uint commitsLastYear;
    @Aliases("contribs")
    @WireOptional() Nullable!uint contributors;
    @Aliases("prs", "PRs", "pr")
    uint pullRequests;
    uint issues;
    @Aliases("open-issues")
    uint openIssues;
    @Aliases("code")
    @WireAs!DataSizeAdapter
    ByteSize codeBytes;
    @Aliases("disk")
    @WireAs!DataSizeAdapter
    KibibyteSize diskUsageKB;
    LanguageBytes[] languages;
    Attribution attribution;
}

/// Reflected DQL schema over `RepoStats` (drives path validation, unit
/// conversion, and `--query=?` help).
alias RepoSchema = DqlSchema!RepoStats;

/// Fetch pipeline stages used by `sparkles.dql.plan.MultiQueryPlan`.
enum FetchStage : ubyte
{
    candidate = 0,
    base = 1,
    history = 2,
    contributors = 3,
}

/// Normalizes bracketed/quoted DQL path spellings (e.g. `["stars"]`,
/// `["st\u0061rs"]`, `attribution["login"]`) into dotted form in a stack buffer (`@nogc`).
package size_t normalizeRepoPath(scope const(char)[] path, ref char[128] buf) @safe pure nothrow @nogc
{
    static int hexDigit(char c) @safe pure nothrow @nogc
    {
        if (c >= '0' && c <= '9') return c - '0';
        if (c >= 'a' && c <= 'f') return 10 + (c - 'a');
        if (c >= 'A' && c <= 'F') return 10 + (c - 'A');
        return -1;
    }

    size_t len = 0;
    size_t i = 0;
    while (i < path.length)
    {
        const c = path[i];
        if (c == '[')
        {
            ++i;
            if (i < path.length && (path[i] == '"' || path[i] == '\'' || path[i] == '`'))
            {
                const q = path[i++];
                if (len > 0 && len < buf.length && buf[len - 1] != '.')
                    buf[len++] = '.';
                while (i < path.length && path[i] != q)
                {
                    if (path[i] == '\\' && i + 1 < path.length)
                    {
                        const esc = path[i + 1];
                        if (esc == 'u' && i + 5 < path.length)
                        {
                            const d0 = hexDigit(path[i + 2]);
                            const d1 = hexDigit(path[i + 3]);
                            const d2 = hexDigit(path[i + 4]);
                            const d3 = hexDigit(path[i + 5]);
                            if (d0 >= 0 && d1 >= 0 && d2 >= 0 && d3 >= 0)
                            {
                                const cp = cast(uint)((d0 << 12) | (d1 << 8) | (d2 << 4) | d3);
                                if (cp < 0x80 && len < buf.length)
                                    buf[len++] = cast(char) cp;
                                i += 6;
                                continue;
                            }
                        }
                        ++i;
                    }
                    if (len < buf.length)
                        buf[len++] = path[i];
                    ++i;
                }
                if (i < path.length && path[i] == q)
                    ++i;
                if (i < path.length && path[i] == ']')
                    ++i;
                continue;
            }
        }
        if (len < buf.length)
            buf[len++] = c;
        ++i;
    }
    return len;
}

/// Maps any `RepoSchema` path (canonical or alias) to the stage that populates it.
/// `stars` is evaluated at `FetchStage.base` (not `candidate`) so stale cached
/// candidate star counts never disagree with authoritative base counts.
FetchStage repoFieldStage(scope const(char)[] rawPath) @safe pure nothrow @nogc
{
    char[128] buf;
    const path = buf[0 .. normalizeRepoPath(rawPath, buf)];
    switch (path)
    {
        case "attribution.via":
        case "attribution.login":
        case "attribution.location":
        case "attribution.contributions":
            return FetchStage.candidate;
        case "commits":
        case "commits1y":
        case "commits-1y":
        case "commitsLastYear":
            return FetchStage.history;
        case "contributors":
        case "contribs":
            return FetchStage.contributors;
        default:
            return FetchStage.base;
    }
}

/// Partial resolver for 3-valued `evalDqlPartial` during staged fetching.
struct PartialRepoResolver
{
    FetchStage availableStage;
    const(RepoStats)* repo;
    bool attributionFetched = true;

    DqlFieldState fieldState(scope const(char)[] rawPath) const scope @safe pure nothrow @nogc
    {
        char[128] buf;
        const path = buf[0 .. normalizeRepoPath(rawPath, buf)];
        if (repoFieldStage(path) > availableStage)
            return DqlFieldState.unfetched;
        if (!attributionFetched && (path == "attribution.login"
            || path == "attribution.location" || path == "attribution.contributions"))
            return DqlFieldState.unfetched;
        switch (path)
        {
            case "commits":
                return repo.commits.isNull ? DqlFieldState.absent : DqlFieldState.present;
            case "commits1y":
            case "commits-1y":
            case "commitsLastYear":
                return repo.commitsLastYear.isNull ? DqlFieldState.absent : DqlFieldState.present;
            case "contributors":
            case "contribs":
                return repo.contributors.isNull ? DqlFieldState.absent : DqlFieldState.present;
            case "attribution.contributions":
                return repo.attribution.contributions.isNull ? DqlFieldState.absent : DqlFieldState.present;
            case "primaryLanguage":
            case "lang":
            case "language":
                return repo.primaryLanguage.isNull ? DqlFieldState.absent : DqlFieldState.present;
            case "license":
                return repo.license.isNull ? DqlFieldState.absent : DqlFieldState.present;
            case "description":
                return repo.description.isNull ? DqlFieldState.absent : DqlFieldState.present;
            case "pushedAt":
            case "pushed":
                return repo.pushedAt.isNull ? DqlFieldState.absent : DqlFieldState.present;
            default:
                return DqlFieldState.present;
        }
    }

    bool resolveUInt(scope const(char)[] rawPath, out ulong v) const scope @safe pure nothrow @nogc
    {
        char[128] buf;
        const path = buf[0 .. normalizeRepoPath(rawPath, buf)];
        switch (path)
        {
            case "stars":
            case "stargazers":
                v = repo.stars;
                return true;
            case "forks":
                v = repo.forks;
                return true;
            case "commits":
                if (repo.commits.isNull) return false;
                v = repo.commits.get;
                return true;
            case "commits1y":
            case "commits-1y":
            case "commitsLastYear":
                if (repo.commitsLastYear.isNull) return false;
                v = repo.commitsLastYear.get;
                return true;
            case "contributors":
            case "contribs":
                if (repo.contributors.isNull) return false;
                v = repo.contributors.get;
                return true;
            case "attribution.contributions":
                if (repo.attribution.contributions.isNull) return false;
                v = repo.attribution.contributions.get;
                return true;
            case "pullRequests":
            case "prs":
            case "PRs":
            case "pr":
                v = repo.pullRequests;
                return true;
            case "issues":
                v = repo.issues;
                return true;
            case "openIssues":
            case "open-issues":
                v = repo.openIssues;
                return true;
            case "codeBytes":
            case "code":
                v = repo.codeBytes.value;
                return true;
            case "diskUsageKB":
            case "disk":
                v = repo.diskUsageKB.value;
                return true;
            default:
                return false;
        }
    }

    bool resolveBool(scope const(char)[] rawPath, out bool v) const scope @safe pure nothrow @nogc
    {
        char[128] buf;
        const path = buf[0 .. normalizeRepoPath(rawPath, buf)];
        if (path == "isArchived" || path == "archived")
        {
            v = repo.isArchived;
            return true;
        }
        return false;
    }

    bool resolveString(scope const(char)[] rawPath, out const(char)[] v) const scope @safe pure nothrow @nogc
    {
        char[128] buf;
        const path = buf[0 .. normalizeRepoPath(rawPath, buf)];
        switch (path)
        {
            case "nameWithOwner": v = repo.nameWithOwner; return true;
            case "url": v = repo.url; return true;
            case "createdAt":
            case "created": v = repo.createdAt; return true;
            case "pushedAt":
            case "pushed":
                if (repo.pushedAt.isNull) return false;
                v = repo.pushedAt.get;
                return true;
            case "primaryLanguage":
            case "lang":
            case "language":
                if (repo.primaryLanguage.isNull) return false;
                v = repo.primaryLanguage.get;
                return true;
            case "license":
                if (repo.license.isNull) return false;
                v = repo.license.get;
                return true;
            case "description":
                if (repo.description.isNull) return false;
                v = repo.description.get;
                return true;
            case "attribution.via": v = repo.attribution.via; return true;
            case "attribution.login": v = repo.attribution.login; return true;
            case "attribution.location": v = repo.attribution.location; return true;
            default: return false;
        }
    }

    bool resolveCategory(scope const(char)[]) const scope @safe pure nothrow @nogc => false;
}

struct FetchParams
{
    uint minFollowers = 10;
    uint minStars = 1;
    uint contribMinStars = 50;
    uint contributorsMinStars = 10;
}

struct DatasetCounts
{
    size_t users;
    size_t thirdPartyChecked;
    size_t repos;
}

struct SavedQuery
{
    @WireOptional() Nullable!string name;
    string query;
    @WireOptional() Nullable!string sort;
    @WireOptional() Nullable!size_t limit;
}

struct Dataset
{
    Country country;
    string generatedAt;
    FetchParams params;
    string lastYearSince;
    @WireOptional() Nullable!(SavedQuery[]) queries;
    DatasetCounts counts;
    string[] contributorsUnavailable;
    RepoStats[] repos;
}

/**
Lean projection of `RepoStats` for `query` and `render` Markdown paths:
omits `description` and `languages[]` so `sparkles:wired` skips them during
JSON scanning without allocating ~12,000+ GC strings/arrays per dataset.
*/
struct LeanRepoStats
{
    string nameWithOwner;
    string url;
    @Aliases("lang", "language")
    @WireOptional() Nullable!string primaryLanguage;
    @WireOptional() Nullable!string license;
    @Aliases("archived")
    bool isArchived;
    @Aliases("created")
    string createdAt;
    @Aliases("pushed")
    @WireOptional() Nullable!string pushedAt;
    @Aliases("stargazers")
    uint stars;
    uint forks;
    @WireOptional() Nullable!uint commits;
    @Aliases("commits1y", "commits-1y")
    @WireOptional() Nullable!uint commitsLastYear;
    @Aliases("contribs")
    @WireOptional() Nullable!uint contributors;
    @Aliases("prs", "PRs", "pr")
    uint pullRequests;
    uint issues;
    @Aliases("open-issues")
    uint openIssues;
    @Aliases("code")
    @WireAs!DataSizeAdapter
    ByteSize codeBytes;
    @Aliases("disk")
    @WireAs!DataSizeAdapter
    KibibyteSize diskUsageKB;
    Attribution attribution;
}

alias LeanRepoSchema = DqlSchema!LeanRepoStats;

struct LeanDataset
{
    Country country;
    string generatedAt;
    FetchParams params;
    string lastYearSince;
    DatasetCounts counts;
    LeanRepoStats[] repos;
}

@("repo_stats.model: Country decodes without optional id or exclude fields")
@safe unittest
{
    import sparkles.wired : fromJSON;

    const r = fromJSON!Country(`{"name":"Bulgaria","aliases":["Bulgaria","Sofia"]}`);
    assert(!r.hasError);
    assert(r.value.name == "Bulgaria");
    assert(r.value.id.length == 0);
    assert(r.value.aliases == ["Bulgaria", "Sofia"]);
    assert(r.value.exclude.length == 0);
}

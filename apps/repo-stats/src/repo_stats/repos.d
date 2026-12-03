/**
Stage 2: collect candidate repos for located users and attribute them.
Stage 3: fetch metrics with per-entity `StoreCache!D` reuse, 2-stage GraphQL
pruning (base → prune → history), and lazy REST contributor counts.
*/
module repo_stats.repos;

import std.algorithm.comparison : max;
import std.algorithm.searching : canFind, endsWith, startsWith;
import std.algorithm.sorting : sort;
import std.array : appender;
import std.conv : text, to;
import std.json : JSONType, JSONValue, parseJSON;
import std.regex : matchFirst, ctRegex;
import std.stdio : stderr;
import std.string : indexOf;
import std.typecons : Nullable;
import std.uni : toLower;

import sparkles.dql : DqlEngine, MultiQueryPlan;
import sparkles.wired : WireOptional;

import repo_stats.model : Attribution, FetchStage, LanguageBytes, LocatedUser,
    PartialRepoResolver, repoFieldStage, RepoStats;
import repo_stats.store_cache : StoreCache;
import repo_stats.transport : GraphQLErrorItem, isGitHubTransport, TransportError;
import repo_stats.units : ByteSize, KibibyteSize;

@safe:

struct RepoRef
{
    string nameWithOwner;
    uint stargazerCount;
    bool isFork;
}

struct CachedUserRepos
{
    string login;
    RepoRef[] owned;
    RepoRef[] other;
    bool ownedComplete;
    string ownedEndCursor;
}

struct CachedTopContributor
{
    bool available;
    bool found;
    string login;
    uint contributions;
}

struct CachedRepoBase
{
    bool exists;
    bool isFork;
    bool isPrivate;
    string nameWithOwner;
    string url;
    @WireOptional() Nullable!string description;
    @WireOptional() Nullable!string primaryLanguage;
    @WireOptional() Nullable!string license;
    bool isArchived;
    string createdAt;
    @WireOptional() Nullable!string pushedAt;
    uint stars;
    uint forks;
    uint pullRequests;
    uint issues;
    uint openIssues;
    ulong codeBytes;
    ulong diskUsageKB;
    LanguageBytes[] languages;
}

struct CachedRepoHistory
{
    @WireOptional() Nullable!uint commits;
    @WireOptional() Nullable!uint commitsLastYear;
}

struct CachedContributorCount
{
    @WireOptional() Nullable!uint count;
}

private enum ownedConn = `repositories(first: 100, after: $after, ownerAffiliations: OWNER, isFork: false, privacy: PUBLIC,
    orderBy: { field: STARGAZERS, direction: DESC }) {
    pageInfo { hasNextPage endCursor } nodes { nameWithOwner stargazerCount } }`;

private enum userFields = `
    login
    owned: repositories(first: 100, ownerAffiliations: OWNER, isFork: false, privacy: PUBLIC,
        orderBy: { field: STARGAZERS, direction: DESC }) {
        pageInfo { hasNextPage endCursor } nodes { nameWithOwner stargazerCount } }
    contributed: repositoriesContributedTo(first: 100, includeUserRepositories: false, privacy: PUBLIC,
        contributionTypes: [COMMIT, PULL_REQUEST, PULL_REQUEST_REVIEW]) {
        nodes { nameWithOwner stargazerCount isFork } }
    top: topRepositories(first: 100, orderBy: { field: STARGAZERS, direction: DESC }) {
        nodes { nameWithOwner stargazerCount isFork isPrivate } }`;

private enum repoBaseFields = `
    nameWithOwner url description isArchived isFork isPrivate createdAt pushedAt
    stargazerCount forkCount diskUsage
    primaryLanguage { name } licenseInfo { spdxId }
    pullRequests { totalCount }
    issues { totalCount }
    openIssues: issues(states: OPEN) { totalCount }
    languages(first: 10, orderBy: { field: SIZE, direction: DESC }) { totalSize edges { size node { name } } }`;

private string repoHistoryFields(string sinceIso) @safe
    => `defaultBranchRef { target { ... on Commit { history { totalCount } lastYear: history(since: `
        ~ jsonString(sinceIso) ~ `) { totalCount } } } }`;

private string jsonString(scope const(char)[] s) @safe
{
    return JSONValue(s).toString();
}

private bool hasHardErrors(const(GraphQLErrorItem)[] errors) @safe pure nothrow @nogc
{
    foreach (ref const e; errors)
        if (e.type != "NOT_FOUND")
            return true;
    return false;
}

private bool hasFatalGraphQLError(const(GraphQLErrorItem)[] errors) @safe pure
{
    foreach (ref const e; errors)
        if (e.type == "RATE_LIMITED" || e.type == "INSUFFICIENT_SCOPES"
            || e.message.toLower().canFind("rate limit"))
            return true;
    return false;
}

private bool isFatalTransportError(in TransportError e) @safe pure
{
    if (e.rateLimited || e.httpStatus == 401)
        return true;
    if (e.httpStatus == 0)
    {
        // Curl timeouts have httpStatus == 0; allow batch splitting on response
        // timeouts, and abort on connection timeouts or other network failures.
        const low = e.message.toLower();
        if (low.canFind("connection timed out") || low.canFind("connect timeout"))
            return true;
        if (low.canFind("timed out") || low.canFind("timeout"))
            return false;
        return true;
    }
    return false;
}

private bool isPermanentItemGraphQLError(const(GraphQLErrorItem)[] errors) @safe pure nothrow @nogc
{
    if (errors.length == 0)
        return false;
    foreach (ref const e; errors)
        if (e.type != "NOT_FOUND" && e.type != "FORBIDDEN")
            return false;
    return true;
}

private bool isTooLargeContributor403(int status, scope const(char)[] bodyText) @safe pure
{
    return status == 403 && bodyText.toLower().canFind("too large");
}

private enum BatchOutcome { ok, split, abort }

/// Adaptive batching: runs `fn` over chunks of `size`; if a chunk fails with
/// `BatchOutcome.split`, splits in half; on `BatchOutcome.abort` (e.g. rate
/// limit exhaustion or network failure), sets `runAborted = true`, stops
/// without splitting, and counts remaining items as dropped.
/// `onSingleFail` returns `true` when the single item was recovered (e.g. via
/// a non-fatal fallback) and `false` when it was truly dropped.
private size_t adaptiveBatches(Item)(
    Item[] items,
    size_t batchSize,
    ref bool runAborted,
    scope BatchOutcome delegate(Item[] batch) @safe fn,
    scope bool delegate(Item item) @safe onSingleFail,
)
{
    size_t dropped;

    void run(Item[] batch)
    {
        if (batch.length == 0)
            return;
        if (runAborted)
        {
            dropped += batch.length;
            return;
        }
        final switch (fn(batch))
        {
            case BatchOutcome.ok:
                return;
            case BatchOutcome.abort:
                runAborted = true;
                dropped += batch.length;
                return;
            case BatchOutcome.split:
                if (batch.length == 1)
                {
                    if (!onSingleFail(batch[0]))
                        dropped++;
                    return;
                }
                const mid = (batch.length + 1) / 2;
                run(batch[0 .. mid]);
                run(batch[mid .. $]);
                return;
        }
    }

    for (size_t i = 0; i < items.length; i += batchSize)
    {
        const end = i + batchSize < items.length ? i + batchSize : items.length;
        run(items[i .. end]);
    }
    return dropped;
}

private bool paginateOwned(T)(ref T transport, ref CachedUserRepos entry, uint minStars, ref bool runAborted)
{
    bool[string] seenCursors;
    while (!entry.ownedComplete && entry.ownedEndCursor.length > 0
        && (entry.owned.length == 0 || entry.owned[$ - 1].stargazerCount >= minStars))
    {
        if (runAborted)
            return false;
        if (entry.ownedEndCursor in seenCursors)
            break;
        seenCursors[entry.ownedEndCursor] = true;
        JSONValue vars = JSONValue.emptyObject;
        vars["login"] = entry.login;
        vars["after"] = entry.ownedEndCursor;
        auto res = transport.graphql(`query($login: String!, $after: String) { user(login: $login) { ` ~ ownedConn ~ ` } }`, vars);
        if (res.hasError)
        {
            if (isFatalTransportError(res.error))
                runAborted = true;
            return false;
        }
        if (hasFatalGraphQLError(res.value.errors))
        {
            runAborted = true;
            return false;
        }
        if (hasHardErrors(res.value.errors))
            return false;
        auto userObj = ("user" in res.value.data) ? res.value.data["user"] : JSONValue(null);
        if (userObj.type != JSONType.object || !("repositories" in userObj))
        {
            entry.ownedComplete = true;
            entry.ownedEndCursor = "";
            break;
        }
        auto conn = userObj["repositories"];
        if ("nodes" in conn && conn["nodes"].type == JSONType.array)
        {
            auto nodes = () @trusted { return conn["nodes"].array; }();
            foreach (n; nodes)
            {
                if (n.type != JSONType.object) continue;
                entry.owned ~= RepoRef(n["nameWithOwner"].str, jsonUint(n["stargazerCount"]), false);
            }
        }
        auto pi = conn["pageInfo"];
        const hasNext = pi["hasNextPage"].boolean;
        entry.ownedComplete = !hasNext;
        entry.ownedEndCursor = (hasNext && "endCursor" in pi && pi["endCursor"].type == JSONType.string)
            ? pi["endCursor"].str : "";
    }
    return true;
}

private CachedUserRepos[] fetchUserRepos(T, D)(
    ref T transport,
    ref StoreCache!D cache,
    in LocatedUser[] users,
    uint minStars,
    ref LocatedUser[string] located,
    ref bool runAborted,
    out size_t droppedUsers,
)
{
    CachedUserRepos[] ready;
    LocatedUser[] missing;
    size_t cacheHits;

    foreach (u; users)
    {
        CachedUserRepos hit;
        if (cache.get("user-repos", u.login.toLower(), hit))
        {
            cacheHits++;
            if (hit.login.length && hit.login.toLower() !in located)
                located[hit.login.toLower()] = u;
            if (!hit.ownedComplete && (hit.owned.length == 0 || hit.owned[$ - 1].stargazerCount >= minStars))
            {
                if (!paginateOwned(transport, hit, minStars, runAborted))
                    droppedUsers++;
                else
                {
                    cache.put("user-repos", u.login.toLower(), hit, replacing: true);
                    if (hit.login.length && hit.login.toLower() != u.login.toLower())
                        cache.put("user-repos", hit.login.toLower(), hit, replacing: true);
                }
            }
            ready ~= hit;
        }
        else
        {
            missing ~= u;
        }
    }

    missing.sort!((a, b) => a.login.toLower() < b.login.toLower());
    () @trusted {
        stderr.writefln("[repos] user-repos cache: %s hit(s), %s to fetch", cacheHits, missing.length);
    }();

    string[] forbiddenUsers;
    droppedUsers += adaptiveBatches(
        missing,
        10,
        runAborted,
        (LocatedUser[] batch) {
            auto q = appender!string();
            q.put("query {\n");
            foreach (i, ref const u; batch)
                q.put(text("u", i, ": user(login: ", jsonString(u.login), ") { ", userFields, " }\n"));
            q.put("}");

            auto res = transport.graphql(q[], JSONValue.init);
            if (res.hasError)
                return isFatalTransportError(res.error) ? BatchOutcome.abort : BatchOutcome.split;
            if (hasFatalGraphQLError(res.value.errors))
                return BatchOutcome.abort;
            if (hasHardErrors(res.value.errors))
            {
                if (batch.length == 1 && isPermanentItemGraphQLError(res.value.errors))
                {
                    forbiddenUsers ~= batch[0].login;
                    () @trusted {
                        stderr.writefln("[repos] warning: skipping user %s (%s)", batch[0].login, res.value.errors[0].type);
                    }();
                    return BatchOutcome.ok;
                }
                return BatchOutcome.split;
            }

            foreach (i, ref const u; batch)
            {
                const aliasKey = text("u", i);
                auto uVal = (aliasKey in res.value.data) ? res.value.data[aliasKey] : JSONValue(null);
                CachedUserRepos entry;
                entry.login = u.login;
                if (uVal.type != JSONType.object)
                {
                    entry.ownedComplete = true;
                    cache.put("user-repos", u.login.toLower(), entry, negative: true);
                    ready ~= entry;
                    continue;
                }
                entry.login = uVal["login"].str;
                // Preserve attribution for users whose login was renamed on GitHub.
                if (entry.login.toLower() !in located)
                    located[entry.login.toLower()] = u;
                auto ownedConnObj = uVal["owned"];
                auto ownedNodes = () @trusted { return ownedConnObj["nodes"].array; }();
                foreach (n; ownedNodes)
                    if (n.type == JSONType.object)
                        entry.owned ~= RepoRef(n["nameWithOwner"].str, jsonUint(n["stargazerCount"]), false);
                auto pi = ownedConnObj["pageInfo"];
                const hasNext = pi["hasNextPage"].boolean;
                entry.ownedComplete = !hasNext;
                entry.ownedEndCursor = (hasNext && "endCursor" in pi && pi["endCursor"].type == JSONType.string)
                    ? pi["endCursor"].str : "";

                const prefix = entry.login.toLower() ~ "/";
                void collectOther(JSONValue arr, bool filterPrivate)
                {
                    if (arr.type != JSONType.array) return;
                    auto items = () @trusted { return arr.array; }();
                    foreach (n; items)
                    {
                        if (n.type != JSONType.object) continue;
                        if (filterPrivate && "isPrivate" in n && n["isPrivate"].boolean) continue;
                        const nwo = n["nameWithOwner"].str;
                        if (nwo.toLower().startsWith(prefix)) continue;
                        const fork = "isFork" in n && n["isFork"].boolean;
                        entry.other ~= RepoRef(nwo, jsonUint(n["stargazerCount"]), fork);
                    }
                }
                if ("contributed" in uVal && "nodes" in uVal["contributed"])
                    collectOther(uVal["contributed"]["nodes"], false);
                if ("top" in uVal && "nodes" in uVal["top"])
                    collectOther(uVal["top"]["nodes"], true);

                if (!paginateOwned(transport, entry, minStars, runAborted))
                {
                    droppedUsers++;
                }
                else
                {
                    cache.put("user-repos", u.login.toLower(), entry);
                    if (entry.login.toLower() != u.login.toLower())
                        cache.put("user-repos", entry.login.toLower(), entry);
                }
                ready ~= entry;
            }
            return BatchOutcome.ok;
        },
        (LocatedUser u) {
            () @trusted { stderr.writefln("[repos] giving up on user %s", u.login); }();
            return false;
        },
    );
    if (forbiddenUsers.length > 0)
    {
        if (!ready.canFind!(r => r.owned.length > 0 || r.other.length > 0))
        {
            // Every active user in this step was forbidden and we have no usable repos:
            // abort without poisoning the cache so a fixed token works immediately.
            runAborted = true;
            droppedUsers += forbiddenUsers.length;
        }
        else if (!runAborted)
        {
            foreach (login; forbiddenUsers)
            {
                CachedUserRepos skipped;
                skipped.login = login;
                skipped.ownedComplete = true;
                cache.put("user-repos", login.toLower(), skipped, negative: true);
            }
        }
    }

    return ready;
}

private CachedTopContributor fetchTopContributor(T, D)(
    ref T transport,
    ref StoreCache!D cache,
    string nameWithOwner,
    ref bool runAborted,
    ref size_t droppedRest,
)
{
    CachedTopContributor hit;
    if (cache.get("rest-top-contributor", nameWithOwner.toLower(), hit))
        return hit;

    if (runAborted)
    {
        droppedRest++;
        return CachedTopContributor(available: false);
    }

    auto res = transport.rest("/repos/" ~ nameWithOwner ~ "/contributors?per_page=10");
    if (res.hasError)
    {
        if (isFatalTransportError(res.error))
            runAborted = true;
        droppedRest++;
        return CachedTopContributor(available: false);
    }

    CachedTopContributor outVal;
    if (res.value.status == 204)
    {
        outVal.available = true;
        outVal.found = false;
    }
    else if (res.value.status == 200)
    {
        outVal.available = true;
        try
        {
            auto arr = parseJSON(res.value.body);
            if (arr.type == JSONType.array)
            {
                auto items = () @trusted { return arr.array; }();
                foreach (c; items)
                {
                    if (c.type != JSONType.object) continue;
                    const typeStr = ("type" in c && c["type"].type == JSONType.string) ? c["type"].str : "";
                    const login = ("login" in c && c["login"].type == JSONType.string) ? c["login"].str : "";
                    if (typeStr == "User" && !login.endsWith("[bot]"))
                    {
                        outVal.found = true;
                        outVal.login = login;
                        outVal.contributions = jsonUint(c["contributions"]);
                        break;
                    }
                }
            }
        }
        catch (Exception)
        {
            outVal.available = false;
        }
    }
    else
    {
        outVal.available = false;
    }

    const status = res.value.status;
    if (status == 401)
    {
        runAborted = true;
        droppedRest++;
        return outVal;
    }
    const isPermanent = (status == 200 && outVal.available)
        || status == 204 || status == 404 || status == 410 || status == 451
        || isTooLargeContributor403(status, res.value.body);
    if (isPermanent)
        cache.put("rest-top-contributor", nameWithOwner.toLower(), outVal, negative: !outVal.found);
    else if (status >= 500 || status == 403 || status == 429)
        droppedRest++;
    return outVal;
}

struct AttributionResult
{
    Attribution[string] attributed;
    size_t checked;
    string[] unavailable;
    size_t droppedUsers;
    size_t droppedContributors;
    bool rateLimitAborted;
}

/// Stage 2: collect candidate repos, prune by query lower bounds, and attribute them.
AttributionResult attributeRepos(T, D)(
    ref T transport,
    ref StoreCache!D cache,
    in LocatedUser[] users,
    uint minStars,
    uint contribMinStars,
    ref DqlEngine engine,
    const ref MultiQueryPlan!FetchStage plan,
) if (isGitHubTransport!T)
{
    // Use CLI thresholds for candidate discovery; defer query `stars` predicates
    // to the authoritative base snapshot so stale candidate counts never hide grown repos.
    const effMinStars = minStars;
    const effContribMinStars = max(contribMinStars, effMinStars);

    LocatedUser[string] located;
    foreach (u; users)
        located[u.login.toLower()] = u;

    bool runAborted;
    size_t droppedUsers;
    auto userRepos = fetchUserRepos(transport, cache, users, effMinStars, located, runAborted, droppedUsers);

    AttributionResult result;
    result.droppedUsers = droppedUsers;
    RepoStats probe;

    foreach (ur; userRepos)
    {
        auto uPtr = ur.login.toLower() in located;
        if (uPtr is null) continue;
        foreach (r; ur.owned)
        {
            if (r.stargazerCount < effMinStars) continue;
            if (plan.hasQueries)
            {
                probe.stars = r.stargazerCount;
                probe.attribution = Attribution("owner", uPtr.login, uPtr.location);
                auto resolver = PartialRepoResolver(FetchStage.candidate, &probe);
                if (!plan.couldMatchAny(engine, resolver))
                    continue;
            }
            result.attributed[r.nameWithOwner.toLower()] = Attribution("owner", uPtr.login, uPtr.location);
        }
    }

    RepoRef[string] third;
    foreach (ur; userRepos)
    {
        foreach (r; ur.other)
        {
            const key = r.nameWithOwner.toLower();
            if (r.isFork || r.stargazerCount < effContribMinStars) continue;
            if (key in result.attributed) continue;
            const slash = key.indexOf('/');
            if (slash > 0 && key[0 .. slash] in located) continue;
            if (plan.hasQueries)
            {
                probe.stars = r.stargazerCount;
                probe.attribution = Attribution("top-contributor", "", "");
                auto resolver = PartialRepoResolver(FetchStage.candidate, &probe, attributionFetched: false);
                if (!plan.couldMatchAny(engine, resolver))
                    continue;
            }
            third[key] = r;
        }
    }

    result.checked = third.length;
    () @trusted {
        stderr.writefln("[repos] %s owned repos; checking top contributor of %s other repos",
            result.attributed.length, third.length);
    }();

    foreach (r; third.byValue)
    {
        const top = fetchTopContributor(transport, cache, r.nameWithOwner, runAborted, result.droppedContributors);
        if (!top.available)
        {
            result.unavailable ~= r.nameWithOwner;
            continue;
        }
        if (!top.found) continue;
        auto uPtr = top.login.toLower() in located;
        if (uPtr is null) continue;
        if (plan.hasQueries)
        {
            probe.stars = r.stargazerCount;
            probe.attribution = Attribution("top-contributor", uPtr.login, uPtr.location, Nullable!uint(top.contributions));
            auto resolver = PartialRepoResolver(FetchStage.candidate, &probe);
            if (!plan.couldMatchAny(engine, resolver))
                continue;
        }
        result.attributed[r.nameWithOwner.toLower()] = Attribution(
            "top-contributor", uPtr.login, uPtr.location, Nullable!uint(top.contributions));
    }

    result.rateLimitAborted = runAborted;
    return result;
}

private ulong jsonUlong(const JSONValue v) @safe pure
    => v.type == JSONType.uinteger ? v.uinteger : cast(ulong) v.integer;

private uint jsonUint(const JSONValue v) @safe pure
    => cast(uint) jsonUlong(v);

private CachedRepoBase parseBaseNode(JSONValue r) @trusted
{
    CachedRepoBase b;
    if (r.type != JSONType.object)
        return b;
    if ("isPrivate" in r && r["isPrivate"].boolean)
    {
        // Never retain or cache metadata from a repository that became private.
        b.isPrivate = true;
        return b;
    }
    b.exists = true;
    b.nameWithOwner = r["nameWithOwner"].str;
    b.url = r["url"].str;
    if ("description" in r && r["description"].type == JSONType.string)
        b.description = Nullable!string(r["description"].str);
    if ("primaryLanguage" in r && r["primaryLanguage"].type == JSONType.object
        && "name" in r["primaryLanguage"] && r["primaryLanguage"]["name"].type == JSONType.string)
        b.primaryLanguage = Nullable!string(r["primaryLanguage"]["name"].str);
    if ("licenseInfo" in r && r["licenseInfo"].type == JSONType.object
        && "spdxId" in r["licenseInfo"] && r["licenseInfo"]["spdxId"].type == JSONType.string)
        b.license = Nullable!string(r["licenseInfo"]["spdxId"].str);
    b.isArchived = "isArchived" in r && r["isArchived"].boolean;
    b.isFork = "isFork" in r && r["isFork"].boolean;
    b.createdAt = r["createdAt"].str;
    if ("pushedAt" in r && r["pushedAt"].type == JSONType.string)
        b.pushedAt = Nullable!string(r["pushedAt"].str);
    b.stars = jsonUint(r["stargazerCount"]);
    b.forks = jsonUint(r["forkCount"]);
    b.pullRequests = jsonUint(r["pullRequests"]["totalCount"]);
    b.issues = jsonUint(r["issues"]["totalCount"]);
    b.openIssues = jsonUint(r["openIssues"]["totalCount"]);
    b.codeBytes = jsonUlong(r["languages"]["totalSize"]);
    if ("diskUsage" in r && (r["diskUsage"].type == JSONType.integer || r["diskUsage"].type == JSONType.uinteger))
        b.diskUsageKB = jsonUlong(r["diskUsage"]);
    if ("edges" in r["languages"] && r["languages"]["edges"].type == JSONType.array)
    {
        foreach (e; r["languages"]["edges"].array)
            if (e.type == JSONType.object)
                b.languages ~= LanguageBytes(e["node"]["name"].str, jsonUlong(e["size"]));
    }
    return b;
}

private CachedRepoHistory parseHistoryNode(JSONValue r) @safe
{
    CachedRepoHistory h;
    if (r.type != JSONType.object || !("defaultBranchRef" in r))
        return h;
    auto dbr = r["defaultBranchRef"];
    if (dbr.type != JSONType.object)
    {
        h.commits = Nullable!uint(0);
        h.commitsLastYear = Nullable!uint(0);
        return h;
    }
    if ("target" in dbr && dbr["target"].type == JSONType.object)
    {
        auto tgt = dbr["target"];
        if ("history" in tgt && tgt["history"].type == JSONType.object)
            h.commits = Nullable!uint(jsonUint(tgt["history"]["totalCount"]));
        if ("lastYear" in tgt && tgt["lastYear"].type == JSONType.object)
            h.commitsLastYear = Nullable!uint(jsonUint(tgt["lastYear"]["totalCount"]));
    }
    return h;
}

private RepoStats assembleRepo(ref const CachedRepoBase b, const(CachedRepoHistory)* h, ref const Attribution attr) @safe pure nothrow
{
    RepoStats s;
    s.nameWithOwner = b.nameWithOwner;
    s.url = b.url;
    s.description = b.description;
    s.primaryLanguage = b.primaryLanguage;
    s.license = b.license;
    s.isArchived = b.isArchived;
    s.createdAt = b.createdAt;
    s.pushedAt = b.pushedAt;
    s.stars = b.stars;
    s.forks = b.forks;
    if (h !is null)
    {
        s.commits = h.commits;
        s.commitsLastYear = h.commitsLastYear;
    }
    s.pullRequests = b.pullRequests;
    s.issues = b.issues;
    s.openIssues = b.openIssues;
    s.codeBytes = ByteSize(b.codeBytes);
    s.diskUsageKB = KibibyteSize(b.diskUsageKB);
    s.languages = b.languages.dup;
    s.attribution = attr;
    return s;
}

private string buildRepoBatchQuery(string[] names, string fields) @safe
{
    auto q = appender!string();
    q.put("query {\n");
    foreach (i, n; names)
    {
        const slash = n.indexOf('/');
        const owner = slash >= 0 ? n[0 .. slash] : "";
        const repo = slash >= 0 ? n[slash + 1 .. $] : n;
        q.put(text("r", i, ": repository(owner: ", jsonString(owner), ", name: ", jsonString(repo), ") { ", fields, " }\n"));
    }
    q.put("}");
    return q[];
}

/// Stage 3: fetch repo metrics with per-entity caching, 2-stage GraphQL pruning,
/// and lazy REST contributor counting.
RepoStats[] fetchRepoStats(T, D)(
    ref T transport,
    ref StoreCache!D cache,
    const ref Attribution[string] attributed,
    string sinceIso,
    uint contributorsMinStars,
    ref DqlEngine engine,
    const ref MultiQueryPlan!FetchStage plan,
    scope size_t* droppedOut = null,
    scope bool* runAbortedPtr = null,
) if (isGitHubTransport!T)
{
    bool runAborted = runAbortedPtr !is null ? *runAbortedPtr : false;
    scope (exit)
    {
        if (runAbortedPtr !is null)
            *runAbortedPtr = runAborted;
    }
    const historyNs = "repo-history/" ~ (sinceIso.length >= 10 ? sinceIso[0 .. 10] : sinceIso);

    string[] keys;
    keys.reserve(attributed.length);
    foreach (k; attributed.byKey)
        keys ~= k;
    keys.sort();

    CachedRepoBase[string] baseMap;
    CachedRepoHistory[string] histMap;
    string[] missingBase;

    foreach (k; keys)
    {
        CachedRepoBase b;
        if (cache.get("repo-base-v2", k, b))
            baseMap[k] = b;
        else
            missingBase ~= k;

        CachedRepoHistory h;
        if (cache.get(historyNs, k, h))
            histMap[k] = h;
    }

    () @trusted {
        stderr.writefln("[stats] repo cache: %s/%s base hits, %s/%s history hits",
            baseMap.length, keys.length, histMap.length, keys.length);
    }();

    void storeBase(string reqKey, CachedRepoBase b, bool replacing = false)
    {
        const isNeg = !b.exists || b.isPrivate;
        baseMap[reqKey] = b;
        cache.put("repo-base-v2", reqKey, b, replacing: replacing, negative: isNeg);
        if (b.exists && !b.isPrivate && b.nameWithOwner.toLower() != reqKey)
        {
            const canon = b.nameWithOwner.toLower();
            baseMap[canon] = b;
            cache.put("repo-base-v2", canon, b, replacing: replacing);
        }
    }

    void storeHist(string reqKey, string canonKey, CachedRepoHistory h, bool replacing = false)
    {
        histMap[reqKey] = h;
        cache.put(historyNs, reqKey, h, replacing: replacing);
        if (canonKey.length && canonKey != reqKey)
        {
            histMap[canonKey] = h;
            cache.put(historyNs, canonKey, h, replacing: replacing);
        }
    }

    size_t droppedTotal;

    bool hasUsableBase()
    {
        foreach (ref const b; baseMap.byValue)
            if (b.exists && !b.isPrivate)
                return true;
        return false;
    }

    void fetchBaseOnly(string[] targets)
    {
        string[] forbiddenRepos;
        droppedTotal += adaptiveBatches(
            targets,
            30,
            runAborted,
            (string[] batch) {
                auto res = transport.graphql(buildRepoBatchQuery(batch, repoBaseFields), JSONValue.init);
                if (res.hasError)
                    return isFatalTransportError(res.error) ? BatchOutcome.abort : BatchOutcome.split;
                if (hasFatalGraphQLError(res.value.errors))
                    return BatchOutcome.abort;
                if (hasHardErrors(res.value.errors))
                {
                    if (batch.length == 1 && isPermanentItemGraphQLError(res.value.errors))
                    {
                        forbiddenRepos ~= batch[0];
                        () @trusted {
                            stderr.writefln("[stats] warning: skipping repo %s (%s)", batch[0], res.value.errors[0].type);
                        }();
                        return BatchOutcome.ok;
                    }
                    return BatchOutcome.split;
                }
                foreach (i, reqKey; batch)
                {
                    const aliasKey = text("r", i);
                    auto node = (aliasKey in res.value.data) ? res.value.data[aliasKey] : JSONValue(null);
                    storeBase(reqKey, parseBaseNode(node));
                }
                return BatchOutcome.ok;
            },
            (string name) {
                () @trusted { stderr.writefln("[stats] giving up on base %s", name); }();
                return false;
            },
        );
        if (forbiddenRepos.length > 0)
        {
            if (!hasUsableBase())
            {
                runAborted = true;
                droppedTotal += forbiddenRepos.length;
            }
            else if (!runAborted)
            {
                foreach (name; forbiddenRepos)
                    storeBase(name, CachedRepoBase.init);
            }
        }
    }

    void fetchHistoryOnly(string[] targets)
    {
        // Request `isPrivate` alongside history so a repo that became private
        // or disappeared (`null` / `NOT_FOUND` when token lacks access) after
        // base caching is immediately detected and excluded.
        const fields = "isPrivate\n" ~ repoHistoryFields(sinceIso);
        droppedTotal += adaptiveBatches(
            targets,
            20,
            runAborted,
            (string[] batch) {
                auto res = transport.graphql(buildRepoBatchQuery(batch, fields), JSONValue.init);
                if (res.hasError)
                    return isFatalTransportError(res.error) ? BatchOutcome.abort : BatchOutcome.split;
                if (hasFatalGraphQLError(res.value.errors))
                    return BatchOutcome.abort;
                if (hasHardErrors(res.value.errors))
                    return BatchOutcome.split;
                foreach (i, reqKey; batch)
                {
                    const aliasKey = text("r", i);
                    auto node = (aliasKey in res.value.data) ? res.value.data[aliasKey] : JSONValue(null);
                    const keyLower = reqKey.toLower();
                    const canon = (keyLower in baseMap) ? baseMap[keyLower].nameWithOwner.toLower() : keyLower;
                    if (node.type != JSONType.object || ("isPrivate" in node && node["isPrivate"].boolean))
                    {
                        CachedRepoBase tombstone;
                        tombstone.isPrivate = (node.type == JSONType.object);
                        storeBase(canon, tombstone, replacing: true);
                        if (keyLower != canon)
                            storeBase(keyLower, tombstone, replacing: true);
                        // Also clear any cached history for the now-private/deleted repo.
                        storeHist(keyLower, canon, CachedRepoHistory.init, replacing: true);
                        histMap.remove(keyLower);
                        histMap.remove(canon);
                        continue;
                    }
                    storeHist(keyLower, canon, parseHistoryNode(node));
                }
                return BatchOutcome.ok;
            },
            (string name) {
                // Single-repo history timeout is non-fatal: warn and leave history null
                // (uncached so a later run can retry) without aborting the dataset.
                () @trusted { stderr.writefln("[stats] warning: giving up on history for %s", name); }();
                return true;
            },
        );
    }

    void fetchCombined(string[] targets)
    {
        string[] forbiddenRepos;
        droppedTotal += adaptiveBatches(
            targets,
            20,
            runAborted,
            (string[] batch) {
                const fields = repoBaseFields ~ "\n" ~ repoHistoryFields(sinceIso);
                auto res = transport.graphql(buildRepoBatchQuery(batch, fields), JSONValue.init);
                if (res.hasError)
                    return isFatalTransportError(res.error) ? BatchOutcome.abort : BatchOutcome.split;
                if (hasFatalGraphQLError(res.value.errors))
                    return BatchOutcome.abort;
                if (hasHardErrors(res.value.errors))
                    return BatchOutcome.split;
                foreach (i, reqKey; batch)
                {
                    const aliasKey = text("r", i);
                    auto node = (aliasKey in res.value.data) ? res.value.data[aliasKey] : JSONValue(null);
                    auto b = parseBaseNode(node);
                    storeBase(reqKey, b);
                    if (b.exists)
                        storeHist(reqKey, b.nameWithOwner.toLower(), parseHistoryNode(node));
                }
                return BatchOutcome.ok;
            },
            (string name) {
                // Single-repo timeout fallback: fetch base without history,
                // leaving history uncached so a later pass or run can retry it.
                // Succeeding here recovers the repo (not counted as dropped).
                auto res = transport.graphql(buildRepoBatchQuery([name], repoBaseFields), JSONValue.init);
                if (res.hasError)
                {
                    if (isFatalTransportError(res.error))
                        runAborted = true;
                    return false;
                }
                if (hasFatalGraphQLError(res.value.errors))
                {
                    runAborted = true;
                    return false;
                }
                if (hasHardErrors(res.value.errors))
                {
                    if (isPermanentItemGraphQLError(res.value.errors))
                    {
                        forbiddenRepos ~= name;
                        () @trusted {
                            stderr.writefln("[stats] warning: skipping repo %s (%s)", name, res.value.errors[0].type);
                        }();
                        return true;
                    }
                    return false;
                }
                auto node = ("r0" in res.value.data) ? res.value.data["r0"] : JSONValue(null);
                auto b = parseBaseNode(node);
                storeBase(name, b);
                () @trusted { stderr.writefln("[stats] warning: fetched %s without history (timeout fallback)", name); }();
                return true;
            },
        );
        if (forbiddenRepos.length > 0)
        {
            if (!hasUsableBase())
            {
                runAborted = true;
                droppedTotal += forbiddenRepos.length;
            }
            else if (!runAborted)
            {
                foreach (name; forbiddenRepos)
                    storeBase(name, CachedRepoBase.init);
            }
        }
    }

    // Decide 2-stage vs combined GraphQL fetch based on MultiQueryPlan.
    const pruneBeforeHistory = plan.canPruneBeforeStage(engine, &repoFieldStage, FetchStage.base);
    if (pruneBeforeHistory)
    {
        fetchBaseOnly(missingBase);
    }
    else
    {
        string[] missingBoth;
        string[] missingBaseOnly;
        foreach (k; missingBase)
        {
            if (k in histMap)
                missingBaseOnly ~= k;
            else
                missingBoth ~= k;
        }
        fetchCombined(missingBoth);
        fetchBaseOnly(missingBaseOnly);
    }

    // Deduplicate by canonical nameWithOwner (preferring owner over top-contributor).
    struct Candidate
    {
        string reqKey;
        CachedRepoBase base;
        Attribution attr;
    }
    Candidate[string] unique;
    foreach (k; keys)
    {
        auto bPtr = k in baseMap;
        if (bPtr is null || !bPtr.exists || bPtr.isFork || bPtr.isPrivate)
            continue;
        const canon = bPtr.nameWithOwner.toLower();
        const attr = attributed[k];
        if (auto prev = canon in unique)
        {
            if (prev.attr.via == "top-contributor" && attr.via == "owner")
                unique[canon] = Candidate(k, *bPtr, attr);
        }
        else
        {
            unique[canon] = Candidate(k, *bPtr, attr);
        }
    }

    // Prune after base GraphQL fields (before fetching missing history).
    Candidate[] survivors;
    foreach (c; unique.byValue)
    {
        if (plan.hasQueries)
        {
            auto hPtr = c.reqKey in histMap;
            if (hPtr is null) hPtr = c.base.nameWithOwner.toLower() in histMap;
            auto partial = assembleRepo(c.base, hPtr, c.attr);
            const stage = hPtr !is null ? FetchStage.history : FetchStage.base;
            auto resolver = PartialRepoResolver(stage, &partial);
            if (!plan.couldMatchAny(engine, resolver))
                continue;
        }
        survivors ~= c;
    }

    if (plan.hasQueries && survivors.length < unique.length)
    {
        () @trusted {
            stderr.writefln("[stats] pruned %s -> %s repos after base GraphQL filter",
                unique.length, survivors.length);
        }();
    }

    // Stage 3b: fetch history ONLY for surviving uncached repos.
    string[] needHistory;
    foreach (c; survivors)
    {
        const canon = c.base.nameWithOwner.toLower();
        if (c.reqKey !in histMap && canon !in histMap)
            needHistory ~= c.base.nameWithOwner;
    }
    needHistory.sort();
    fetchHistoryOnly(needHistory);

    // Assemble repos and prune after history.
    RepoStats[] repos;
    foreach (c; survivors)
    {
        const canon = c.base.nameWithOwner.toLower();
        // Exclude repos newly discovered to be private during history-only fetch.
        if (auto latestBase = canon in baseMap)
            if (latestBase.isPrivate || !latestBase.exists)
                continue;
        auto hPtr = c.reqKey in histMap;
        if (hPtr is null) hPtr = canon in histMap;
        auto s = assembleRepo(c.base, hPtr, c.attr);
        if (plan.hasQueries)
        {
            auto resolver = PartialRepoResolver(FetchStage.history, &s);
            if (!plan.couldMatchAny(engine, resolver))
                continue;
        }
        repos ~= s;
    }

    // Stage 3c: lazy REST contributor counts.
    auto lastPageRe = ctRegex!`[?&]page=(\d+)>; rel="last"`;
    size_t contribFetched;
    foreach (ref r; repos)
    {
        bool needContrib;
        if (!plan.hasQueries)
        {
            needContrib = r.stars >= contributorsMinStars;
        }
        else
        {
            auto resolver = PartialRepoResolver(FetchStage.history, &r);
            needContrib = plan.needsStageFor(engine, resolver, FetchStage.contributors)
                || (plan.matchesAny(engine, resolver) && r.stars >= contributorsMinStars);
        }
        if (!needContrib)
            continue;

        contribFetched++;
        CachedContributorCount hit;
        if (cache.get("rest-contributors-count", r.nameWithOwner.toLower(), hit))
        {
            r.contributors = hit.count;
            continue;
        }

        if (runAborted)
        {
            droppedTotal++;
            continue;
        }

        auto res = transport.rest("/repos/" ~ r.nameWithOwner ~ "/contributors?per_page=1&anon=1");
        if (res.hasError)
        {
            if (isFatalTransportError(res.error))
                runAborted = true;
            droppedTotal++;
            continue;
        }
        CachedContributorCount val;
        if (res.value.status == 204)
        {
            val.count = Nullable!uint(0);
        }
        else if (res.value.status == 200)
        {
            auto m = () @trusted { return matchFirst(res.value.linkHeader, lastPageRe); }();
            if (!m.empty)
                val.count = Nullable!uint(m[1].to!uint);
            else
            {
                try
                {
                    auto arr = parseJSON(res.value.body);
                    if (arr.type == JSONType.array)
                        val.count = Nullable!uint(cast(uint) () @trusted { return arr.array.length; }());
                }
                catch (Exception) {}
            }
        }
        const cStatus = res.value.status;
        if (cStatus == 401)
        {
            runAborted = true;
            droppedTotal++;
            continue;
        }
        const cPermanent = (cStatus == 200 && !val.count.isNull)
            || cStatus == 204 || cStatus == 404 || cStatus == 410 || cStatus == 451
            || isTooLargeContributor403(cStatus, res.value.body);
        if (cPermanent)
            cache.put("rest-contributors-count", r.nameWithOwner.toLower(), val, negative: val.count.isNull);
        else if (cStatus >= 500 || cStatus == 403 || cStatus == 429)
            droppedTotal++;
        r.contributors = val.count;
    }

    if (contribFetched > 0)
        () @trusted { stderr.writefln("[stats] counted contributors of %s repos", contribFetched); }();

    if (droppedOut !is null)
        *droppedOut = droppedTotal;

    // Final exact filter across all queries.
    if (!plan.hasQueries)
        return repos;

    RepoStats[] matched;
    foreach (ref r; repos)
    {
        auto resolver = PartialRepoResolver(FetchStage.contributors, &r);
        if (plan.matchesAny(engine, resolver))
            matched ~= r;
    }
    return matched;
}

// ── Offline integration tests over MemVfs + FakeTransport ────────────────────

@("repo_stats.repos: MemVfs per-entity cache reuse and staged GraphQL/REST pruning")
@safe
unittest
{
    import core.lifetime : move;
    import std.algorithm.searching : canFind;
    import std.regex : matchAll, regex;
    import sparkles.base.expected : Expected, ok;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : MemNode, MemVfs;
    import sparkles.base.vfs.types : Rights;
    import sparkles.dql : buildMultiQueryPlan, DqlFilter, DqlSyntaxMode, parseDql;
    import repo_stats.model : RepoSchema;
    import repo_stats.transport : GraphQLResponse, RestResponse, TransportError;

    struct FakeRepo
    {
        uint stars, forks, prs, commits, commits1y, contributors;
        ulong codeBytes;
    }

    struct FakeTransport
    {
        FakeRepo[string] repos;
        string[] gqlLog;
        string[] restLog;

        Expected!(GraphQLResponse, TransportError) graphql(scope const(char)[] query, JSONValue) @trusted
        {
            gqlLog ~= query.idup;
            JSONValue data = JSONValue.emptyObject;
            const hasBase = query.canFind("stargazerCount");
            const hasHist = query.canFind("defaultBranchRef");

            auto re = regex(`(r\d+):\s*repository\(owner:\s*"([^"]+)",\s*name:\s*"([^"]+)"\)`);
            foreach (m; matchAll(query, re))
            {
                const aliasName = m[1].idup;
                const nwo = m[2].idup ~ "/" ~ m[3].idup;
                auto p = nwo.toLower() in repos;
                if (p is null)
                {
                    data[aliasName] = JSONValue(null);
                    continue;
                }
                JSONValue node = JSONValue.emptyObject;
                if (hasBase)
                {
                    node["nameWithOwner"] = nwo;
                    node["url"] = "https://github.com/" ~ nwo;
                    node["description"] = JSONValue(null);
                    node["isArchived"] = false;
                    node["isFork"] = false;
                    node["createdAt"] = "2022-01-01T00:00:00Z";
                    node["pushedAt"] = "2026-11-27T00:00:00Z";
                    node["stargazerCount"] = p.stars;
                    node["forkCount"] = p.forks;
                    node["diskUsage"] = 1024;
                    JSONValue pl = JSONValue.emptyObject;
                    pl["name"] = "D";
                    node["primaryLanguage"] = pl;
                    node["licenseInfo"] = JSONValue(null);
                    JSONValue prObj = JSONValue.emptyObject;
                    prObj["totalCount"] = p.prs;
                    node["pullRequests"] = prObj;
                    JSONValue issObj = JSONValue.emptyObject;
                    issObj["totalCount"] = 10;
                    node["issues"] = issObj;
                    node["openIssues"] = issObj;
                    JSONValue langs = JSONValue.emptyObject;
                    langs["totalSize"] = p.codeBytes;
                    langs["edges"] = JSONValue.emptyArray;
                    node["languages"] = langs;
                }
                if (hasHist)
                {
                    JSONValue hist = JSONValue.emptyObject;
                    hist["totalCount"] = p.commits;
                    JSONValue ly = JSONValue.emptyObject;
                    ly["totalCount"] = p.commits1y;
                    JSONValue tgt = JSONValue.emptyObject;
                    tgt["history"] = hist;
                    tgt["lastYear"] = ly;
                    JSONValue dbr = JSONValue.emptyObject;
                    dbr["target"] = tgt;
                    node["defaultBranchRef"] = dbr;
                }
                data[aliasName] = node;
            }
            return ok!TransportError(GraphQLResponse(data, null, 1, 5000));
        }

        Expected!(RestResponse, TransportError) rest(scope const(char)[] path) @safe
        {
            restLog ~= path.idup;
            return ok!TransportError(RestResponse(200, `[{}]`, `<https://api.github.com/x?page=15>; rel="last"`));
        }
    }

    static assert(isGitHubTransport!FakeTransport);

    auto vfs = new MemVfs(new MemNode[512], new ubyte[1 << 20]);
    auto rootRes = openRoot!(Rights.all)(vfs, "", ambientAuthority());
    assert(!rootRes.hasError);
    auto cacheRes = StoreCache!(typeof(rootRes.value)).open(move(rootRes.value), "test-repos");
    assert(!cacheRes.hasError);
    auto cache = move(cacheRes.value);
    scope (exit) cache.close();

    FakeTransport tr;
    tr.repos["org/match"] = FakeRepo(50, 10, 200, 2000, 800, 15, 2_000_000);
    tr.repos["org/low-prs"] = FakeRepo(50, 10, 50, 2000, 800, 15, 2_000_000);
    tr.repos["org/small-code"] = FakeRepo(50, 10, 200, 2000, 800, 15, 100_000);
    tr.repos["org/low-commits"] = FakeRepo(50, 10, 200, 900, 100, 15, 2_000_000);

    Attribution[string] attr;
    foreach (k; tr.repos.byKey)
        attr[k] = Attribution("owner", "alice", "Sofia");

    DqlEngine engine;
    auto q1 = parseDql!RepoSchema(engine, "commits1y > 500 & PRs > 100 & code > 1MiB & stars > 5", DqlSyntaxMode.shorthand);
    assert(q1.hasValue, q1.error.message);

    DqlFilter[1] filters1;
    filters1[0] = move(q1.value);
    auto plan1 = buildMultiQueryPlan!FetchStage(engine, filters1[], &repoFieldStage);

    auto out1 = fetchRepoStats(tr, cache, attr, "2025-12-01T00:00:00Z", 6, engine, plan1);
    assert(out1.length == 1 && out1[0].nameWithOwner == "org/match");
    assert(!out1[0].contributors.isNull && out1[0].contributors.get == 15);

    // 2 GraphQL calls: call 0 = base (no history), call 1 = history ONLY for org/match & org/low-commits
    assert(tr.gqlLog.length == 2);
    assert(tr.gqlLog[0].canFind("stargazerCount") && !tr.gqlLog[0].canFind("defaultBranchRef"));
    assert(tr.gqlLog[1].canFind("defaultBranchRef") && !tr.gqlLog[1].canFind("stargazerCount"));
    assert(tr.gqlLog[1].canFind(`name: "match"`));
    assert(tr.gqlLog[1].canFind(`name: "low-commits"`));
    assert(!tr.gqlLog[1].canFind(`name: "low-prs"`));
    assert(!tr.gqlLog[1].canFind(`name: "small-code"`));

    // REST contributors called ONLY for org/match!
    assert(tr.restLog.length == 1 && tr.restLog[0].canFind("org/match"));

    // Second run with a second query reuses 100% of cached repo-base entries (0 base calls!)
    tr.gqlLog = null;
    tr.restLog = null;
    auto q2 = parseDql!RepoSchema(engine, "stars >= 50 && prs >= 200 && commits1y >= 100");
    assert(q2.hasValue, q2.error.message);
    DqlFilter[2] filters2;
    filters2[0] = move(filters1[0]);
    filters2[1] = move(q2.value);
    auto plan2 = buildMultiQueryPlan!FetchStage(engine, filters2[], &repoFieldStage);

    auto out2 = fetchRepoStats(tr, cache, attr, "2025-12-01T00:00:00Z", 6, engine, plan2);
    assert(out2.length == 3);
    // Only org/small-code needed a history fetch; base & previously-fetched history were 100% cached!
    assert(tr.gqlLog.length == 1);
    assert(tr.gqlLog[0].canFind(`name: "small-code"`));
    assert(!tr.gqlLog[0].canFind(`name: "match"`));
    assert(!tr.gqlLog[0].canFind(`name: "low-commits"`));
}

@("repo_stats.repos: private transition overwrites cached base on disk and rate-limit aborts without splitting")
@safe
unittest
{
    import core.lifetime : move;
    import std.algorithm.searching : canFind;
    import sparkles.base.expected : err, Expected, ok;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : MemNode, MemVfs;
    import sparkles.base.vfs.types : Rights;
    import sparkles.dql : buildMultiQueryPlan, DqlEngine, DqlFilter, parseDql;
    import repo_stats.model : RepoSchema;
    import repo_stats.transport : GraphQLResponse, RestResponse, TransportError;

    // 1) Private transition during history-only fetch persists tombstone on disk.
    {
        struct PrivTransport
        {
            Expected!(GraphQLResponse, TransportError) graphql(scope const(char)[] query, JSONValue) @trusted
            {
                JSONValue data = JSONValue.emptyObject;
                JSONValue node = JSONValue.emptyObject;
                node["isPrivate"] = true;
                data["r0"] = node;
                return ok!TransportError(GraphQLResponse(data, null, 1, 5000));
            }
            Expected!(RestResponse, TransportError) rest(scope const(char)[]) @safe
                => ok!TransportError(RestResponse(204, "", ""));
        }

        auto vfs = new MemVfs(new MemNode[512], new ubyte[1 << 20]);
        auto root1 = openRoot!(Rights.all)(vfs, "", ambientAuthority());
        assert(!root1.hasError);
        auto cRes1 = StoreCache!(typeof(root1.value)).open(move(root1.value), "priv-1");
        assert(!cRes1.hasError);
        auto cache1 = move(cRes1.value);

        CachedRepoBase pub;
        pub.exists = true;
        pub.nameWithOwner = "org/went-private";
        pub.url = "https://github.com/org/went-private";
        pub.stars = 100;
        assert(cache1.put("repo-base-v2", "org/went-private", pub));

        Attribution[string] attr;
        attr["org/went-private"] = Attribution("owner", "alice", "Sofia");

        DqlEngine engine;
        DqlFilter[] noFilters;
        auto plan = buildMultiQueryPlan!FetchStage(engine, noFilters, &repoFieldStage);

        PrivTransport tr;
        size_t dropped;
        auto outRepos = fetchRepoStats(tr, cache1, attr, "2025-12-01T00:00:00Z", 10, engine, plan, &dropped);
        assert(outRepos.length == 0);
        assert(dropped == 0);
        cache1.close();

        // Fresh handle must read back the private tombstone from disk.
        auto root2 = openRoot!(Rights.all)(vfs, "", ambientAuthority());
        assert(!root2.hasError);
        auto cRes2 = StoreCache!(typeof(root2.value)).open(move(root2.value), "priv-2");
        assert(!cRes2.hasError);
        auto cache2 = move(cRes2.value);
        scope (exit) cache2.close();
        CachedRepoBase persisted;
        assert(cache2.get("repo-base-v2", "org/went-private", persisted));
        assert(persisted.isPrivate && !persisted.exists);
    }

    // 2) Rate-limited response aborts without splitting batch and reports dropped count.
    {
        struct RateLimitTransport
        {
            size_t calls;
            Expected!(GraphQLResponse, TransportError) graphql(scope const(char)[], JSONValue) @safe
            {
                calls++;
                return err!GraphQLResponse(TransportError("rate limited", 429, rateLimited: true));
            }
            Expected!(RestResponse, TransportError) rest(scope const(char)[]) @safe
                => err!RestResponse(TransportError("rate limited", 429, rateLimited: true));
        }

        auto vfs = new MemVfs(new MemNode[512], new ubyte[1 << 20]);
        auto root = openRoot!(Rights.all)(vfs, "", ambientAuthority());
        assert(!root.hasError);
        auto cRes = StoreCache!(typeof(root.value)).open(move(root.value), "rl-1");
        assert(!cRes.hasError);
        auto cache = move(cRes.value);
        scope (exit) cache.close();

        Attribution[string] attr;
        attr["org/a"] = Attribution("owner", "alice", "Sofia");
        attr["org/b"] = Attribution("owner", "alice", "Sofia");
        attr["org/c"] = Attribution("owner", "alice", "Sofia");
        attr["org/d"] = Attribution("owner", "alice", "Sofia");

        DqlEngine engine;
        DqlFilter[] noFilters;
        auto plan = buildMultiQueryPlan!FetchStage(engine, noFilters, &repoFieldStage);

        RateLimitTransport tr;
        size_t dropped;
        auto outRepos = fetchRepoStats(tr, cache, attr, "2025-12-01T00:00:00Z", 10, engine, plan, &dropped);
        assert(outRepos.length == 0);
        assert(tr.calls == 1); // Did NOT split into smaller sub-batches!
        assert(dropped == 4);
    }

    // 3) NOT_FOUND (`null` node) during history-only fetch invalidates cached public base.
    {
        struct NotFoundTransport
        {
            Expected!(GraphQLResponse, TransportError) graphql(scope const(char)[], JSONValue) @trusted
            {
                JSONValue data = JSONValue.emptyObject;
                data["r0"] = JSONValue(null);
                return ok!TransportError(GraphQLResponse(data, [GraphQLErrorItem("NOT_FOUND", "not found")], 1, 5000));
            }
            Expected!(RestResponse, TransportError) rest(scope const(char)[]) @safe
                => ok!TransportError(RestResponse(204, "", ""));
        }

        auto vfs = new MemVfs(new MemNode[512], new ubyte[1 << 20]);
        auto root1 = openRoot!(Rights.all)(vfs, "", ambientAuthority());
        assert(!root1.hasError);
        auto cRes1 = StoreCache!(typeof(root1.value)).open(move(root1.value), "nf-1");
        assert(!cRes1.hasError);
        auto cache1 = move(cRes1.value);

        CachedRepoBase pub;
        pub.exists = true;
        pub.nameWithOwner = "org/deleted-or-private";
        pub.url = "https://github.com/org/deleted-or-private";
        pub.stars = 50;
        assert(cache1.put("repo-base-v2", "org/deleted-or-private", pub));

        Attribution[string] attr;
        attr["org/deleted-or-private"] = Attribution("owner", "alice", "Sofia");

        DqlEngine engine;
        DqlFilter[] noFilters;
        auto plan = buildMultiQueryPlan!FetchStage(engine, noFilters, &repoFieldStage);

        NotFoundTransport tr;
        size_t dropped;
        auto outRepos = fetchRepoStats(tr, cache1, attr, "2025-12-01T00:00:00Z", 10, engine, plan, &dropped);
        assert(outRepos.length == 0);
        assert(dropped == 0);
        cache1.close();

        auto root2 = openRoot!(Rights.all)(vfs, "", ambientAuthority());
        assert(!root2.hasError);
        auto cRes2 = StoreCache!(typeof(root2.value)).open(move(root2.value), "nf-2");
        assert(!cRes2.hasError);
        auto cache2 = move(cRes2.value);
        scope (exit) cache2.close();
        CachedRepoBase persisted;
        assert(cache2.get("repo-base-v2", "org/deleted-or-private", persisted));
        assert(!persisted.exists);
    }

    // 4) REST 403 "contributor list is too large" is cached as unavailable with 0 drops;
    //    REST 401 aborts the run and counts as dropped.
    {
        struct ContribStatusTransport
        {
            int restStatus;
            string restBody;
            size_t restCalls;

            Expected!(GraphQLResponse, TransportError) graphql(scope const(char)[], JSONValue) @trusted
                => ok!TransportError(GraphQLResponse(JSONValue.emptyObject, null, 1, 5000));
            Expected!(RestResponse, TransportError) rest(scope const(char)[]) @safe
            {
                restCalls++;
                return ok!TransportError(RestResponse(restStatus, restBody, ""));
            }
        }

        auto vfs = new MemVfs(new MemNode[512], new ubyte[1 << 20]);
        auto root = openRoot!(Rights.all)(vfs, "", ambientAuthority());
        assert(!root.hasError);
        auto cRes = StoreCache!(typeof(root.value)).open(move(root.value), "contrib-403");
        assert(!cRes.hasError);
        auto cache = move(cRes.value);
        scope (exit) cache.close();

        CachedRepoBase huge;
        huge.exists = true;
        huge.nameWithOwner = "torvalds/linux";
        huge.url = "https://github.com/torvalds/linux";
        huge.stars = 200_000;
        assert(cache.put("repo-base-v2", "torvalds/linux", huge));
        assert(cache.put("repo-history/2025-12-01", "torvalds/linux", CachedRepoHistory(Nullable!uint(1_000_000), Nullable!uint(80_000))));

        Attribution[string] attr;
        attr["torvalds/linux"] = Attribution("owner", "torvalds", "Portland");

        DqlEngine engine;
        DqlFilter[] noFilters;
        auto plan = buildMultiQueryPlan!FetchStage(engine, noFilters, &repoFieldStage);

        ContribStatusTransport trTooLarge;
        trTooLarge.restStatus = 403;
        trTooLarge.restBody = `{"message":"The history or contributor list is too large to list contributors for this repository via the API."}`;
        size_t dropped;
        bool aborted;
        auto res1 = fetchRepoStats(trTooLarge, cache, attr, "2025-12-01T00:00:00Z", 10, engine, plan, &dropped, &aborted);
        assert(res1.length == 1 && res1[0].contributors.isNull);
        assert(dropped == 0 && !aborted);
        assert(trTooLarge.restCalls == 1);

        // Second run hits the negative cache (0 REST calls).
        auto res2 = fetchRepoStats(trTooLarge, cache, attr, "2025-12-01T00:00:00Z", 10, engine, plan, &dropped, &aborted);
        assert(res2.length == 1 && dropped == 0 && !aborted);
        assert(trTooLarge.restCalls == 1);

        // 401 unauthorized on another repo aborts and counts as dropped.
        CachedRepoBase other;
        other.exists = true;
        other.nameWithOwner = "org/auth-fail";
        other.url = "https://github.com/org/auth-fail";
        other.stars = 50;
        assert(cache.put("repo-base-v2", "org/auth-fail", other));
        assert(cache.put("repo-history/2025-12-01", "org/auth-fail", CachedRepoHistory(Nullable!uint(10), Nullable!uint(5))));
        Attribution[string] attr401;
        attr401["org/auth-fail"] = Attribution("owner", "alice", "Sofia");

        ContribStatusTransport tr401;
        tr401.restStatus = 401;
        tr401.restBody = `{"message":"Bad credentials"}`;
        fetchRepoStats(tr401, cache, attr401, "2025-12-01T00:00:00Z", 10, engine, plan, &dropped, &aborted);
        assert(dropped == 1 && aborted);
    }

    // 5) Response timeout splits batch; connection timeout and DNS failures abort.
    assert(!isFatalTransportError(TransportError("Operation timed out after 30000 milliseconds", 0)));
    assert(isFatalTransportError(TransportError("Connection timed out after 10000 milliseconds", 0)));
    assert(isFatalTransportError(TransportError("Could not resolve host", 0)));

    // 6) INSUFFICIENT_SCOPES aborts immediately; all-FORBIDDEN step aborts so empty data isn't written.
    assert(hasFatalGraphQLError([GraphQLErrorItem("INSUFFICIENT_SCOPES", "missing scope")]));
    assert(!isPermanentItemGraphQLError([GraphQLErrorItem("INSUFFICIENT_SCOPES", "missing scope")]));
    {
        struct AllForbiddenTransport
        {
            Expected!(GraphQLResponse, TransportError) graphql(scope const(char)[], JSONValue) @trusted
                => ok!TransportError(GraphQLResponse(JSONValue.emptyObject,
                    [GraphQLErrorItem("FORBIDDEN", "blocked")], 1, 5000));
            Expected!(RestResponse, TransportError) rest(scope const(char)[]) @safe
                => ok!TransportError(RestResponse(204, "", ""));
        }

        auto vfs = new MemVfs(new MemNode[512], new ubyte[1 << 20]);
        auto root = openRoot!(Rights.all)(vfs, "", ambientAuthority());
        assert(!root.hasError);
        auto cRes = StoreCache!(typeof(root.value)).open(move(root.value), "forb-all");
        assert(!cRes.hasError);
        auto cache = move(cRes.value);
        scope (exit) cache.close();

        Attribution[string] attr;
        attr["org/a"] = Attribution("owner", "alice", "Sofia");
        attr["org/b"] = Attribution("owner", "alice", "Sofia");

        DqlEngine engine;
        DqlFilter[] noFilters;
        auto plan = buildMultiQueryPlan!FetchStage(engine, noFilters, &repoFieldStage);

        AllForbiddenTransport tr;
        size_t dropped;
        bool aborted;
        auto res = fetchRepoStats(tr, cache, attr, "2025-12-01T00:00:00Z", 10, engine, plan, &dropped, &aborted);
        assert(res.length == 0);
        assert(aborted && dropped == 2);

        // Running a second time with the same broken token MUST still abort (cache was not poisoned).
        dropped = 0;
        aborted = false;
        auto resAgain = fetchRepoStats(tr, cache, attr, "2025-12-01T00:00:00Z", 10, engine, plan, &dropped, &aborted);
        assert(resAgain.length == 0);
        assert(aborted && dropped == 2);
    }

    // 7) Partial FORBIDDEN (1 good repo + 1 blocked repo): both run 1 and run 2 succeed,
    //    and the blocked repo is cached negatively so run 2 makes 0 GraphQL calls.
    {
        struct PartialForbiddenTransport
        {
            size_t gqlCalls;
            Expected!(GraphQLResponse, TransportError) graphql(scope const(char)[] query, JSONValue) @trusted
            {
                gqlCalls++;
                if (query.canFind(`name: "blocked"`))
                    return ok!TransportError(GraphQLResponse(JSONValue.emptyObject,
                        [GraphQLErrorItem("FORBIDDEN", "blocked")], 1, 5000));
                JSONValue data = JSONValue.emptyObject;
                JSONValue node = JSONValue.emptyObject;
                node["nameWithOwner"] = "org/good";
                node["url"] = "https://github.com/org/good";
                node["description"] = JSONValue(null);
                node["isArchived"] = false;
                node["isFork"] = false;
                node["isPrivate"] = false;
                node["createdAt"] = "2022-01-01T00:00:00Z";
                node["pushedAt"] = "2026-11-27T00:00:00Z";
                node["stargazerCount"] = 50;
                node["forkCount"] = 5;
                node["diskUsage"] = 100;
                node["primaryLanguage"] = JSONValue(null);
                node["licenseInfo"] = JSONValue(null);
                JSONValue zero = JSONValue.emptyObject;
                zero["totalCount"] = 0;
                node["pullRequests"] = zero;
                node["issues"] = zero;
                node["openIssues"] = zero;
                JSONValue langs = JSONValue.emptyObject;
                langs["totalSize"] = 1000;
                langs["edges"] = JSONValue.emptyArray;
                node["languages"] = langs;
                node["defaultBranchRef"] = JSONValue(null);
                data["r0"] = node;
                return ok!TransportError(GraphQLResponse(data, null, 1, 5000));
            }
            Expected!(RestResponse, TransportError) rest(scope const(char)[]) @safe
                => ok!TransportError(RestResponse(204, "", ""));
        }

        auto vfs = new MemVfs(new MemNode[512], new ubyte[1 << 20]);
        auto root = openRoot!(Rights.all)(vfs, "", ambientAuthority());
        assert(!root.hasError);
        auto cRes = StoreCache!(typeof(root.value)).open(move(root.value), "forb-partial");
        assert(!cRes.hasError);
        auto cache = move(cRes.value);
        scope (exit) cache.close();

        Attribution[string] attr;
        attr["org/good"] = Attribution("owner", "alice", "Sofia");
        attr["org/blocked"] = Attribution("owner", "alice", "Sofia");

        DqlEngine engine;
        DqlFilter[] noFilters;
        auto plan = buildMultiQueryPlan!FetchStage(engine, noFilters, &repoFieldStage);

        PartialForbiddenTransport tr;
        size_t dropped;
        bool aborted;
        auto run1 = fetchRepoStats(tr, cache, attr, "2025-12-01T00:00:00Z", 10, engine, plan, &dropped, &aborted);
        assert(run1.length == 1 && run1[0].nameWithOwner == "org/good");
        assert(!aborted && dropped == 0);

        const callsAfterRun1 = tr.gqlCalls;
        auto run2 = fetchRepoStats(tr, cache, attr, "2025-12-01T00:00:00Z", 10, engine, plan, &dropped, &aborted);
        assert(run2.length == 1 && run2[0].nameWithOwner == "org/good");
        assert(!aborted && dropped == 0);
        assert(tr.gqlCalls == callsAfterRun1); // Both good and blocked served from cache!
    }

    // 8) Two FORBIDDEN users + one deleted user: runs 1 & 2 with bad token both abort
    //    without poisoning cache; run 3 with good token recovers both users' repos.
    {
        struct UserTokenTransport
        {
            bool badToken;
            Expected!(GraphQLResponse, TransportError) graphql(scope const(char)[] query, JSONValue) @trusted
            {
                JSONValue data = JSONValue.emptyObject;
                if (badToken && (query.canFind(`"alice"`) || query.canFind(`"bob"`)))
                    return ok!TransportError(GraphQLResponse(data,
                        [GraphQLErrorItem("FORBIDDEN", "bad token")], 1, 5000));

                import std.regex : matchAll, regex;
                auto re = regex(`(u\d+):\s*user\(login:\s*"([^"]+)"\)`);
                foreach (m; matchAll(query, re))
                {
                    const aliasName = m[1].idup;
                    const login = m[2].idup;
                    if (login == "ghost")
                    {
                        data[aliasName] = JSONValue(null);
                        continue;
                    }
                    JSONValue u = JSONValue.emptyObject;
                    u["login"] = login;
                    JSONValue pi = JSONValue.emptyObject;
                    pi["hasNextPage"] = false;
                    pi["endCursor"] = JSONValue(null);
                    JSONValue repo = JSONValue.emptyObject;
                    repo["nameWithOwner"] = login ~ "/proj";
                    repo["stargazerCount"] = 100;
                    JSONValue owned = JSONValue.emptyObject;
                    owned["pageInfo"] = pi;
                    owned["nodes"] = JSONValue([repo]);
                    u["owned"] = owned;
                    JSONValue emptyConn = JSONValue.emptyObject;
                    emptyConn["nodes"] = JSONValue.emptyArray;
                    u["contributed"] = emptyConn;
                    u["top"] = emptyConn;
                    data[aliasName] = u;
                }
                return ok!TransportError(GraphQLResponse(data, null, 1, 5000));
            }
            Expected!(RestResponse, TransportError) rest(scope const(char)[]) @safe
                => ok!TransportError(RestResponse(204, "", ""));
        }

        auto vfs = new MemVfs(new MemNode[512], new ubyte[1 << 20]);
        auto root = openRoot!(Rights.all)(vfs, "", ambientAuthority());
        assert(!root.hasError);
        auto cRes = StoreCache!(typeof(root.value)).open(move(root.value), "user-forb");
        assert(!cRes.hasError);
        auto cache = move(cRes.value);
        scope (exit) cache.close();

        const users = [
            LocatedUser("alice", Nullable!string.init, "Sofia", 50),
            LocatedUser("bob", Nullable!string.init, "Sofia", 50),
            LocatedUser("ghost", Nullable!string.init, "Sofia", 50),
        ];
        DqlEngine engine;
        DqlFilter[] noFilters;
        auto plan = buildMultiQueryPlan!FetchStage(engine, noFilters, &repoFieldStage);

        UserTokenTransport badTr = UserTokenTransport(badToken: true);
        auto r1 = attributeRepos(badTr, cache, users, 10, 50, engine, plan);
        assert(r1.rateLimitAborted && r1.droppedUsers == 2);

        auto r2 = attributeRepos(badTr, cache, users, 10, 50, engine, plan);
        assert(r2.rateLimitAborted && r2.droppedUsers == 2);

        UserTokenTransport goodTr = UserTokenTransport(badToken: false);
        auto r3 = attributeRepos(goodTr, cache, users, 10, 50, engine, plan);
        assert(!r3.rateLimitAborted && r3.droppedUsers == 0);
        assert("alice/proj" in r3.attributed && "bob/proj" in r3.attributed);
    }
}

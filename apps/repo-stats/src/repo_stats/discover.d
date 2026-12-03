/**
Stage 1: discover GitHub users whose profile location matches a country's
aliases, splitting follower and account-creation ranges to stay under GitHub's
1000-result search cap, with per-slice caching in `StoreCache!D`.
*/
module repo_stats.discover;

import std.algorithm.searching : canFind;
import std.conv : text;
import std.datetime.date : Date;
import std.datetime.systime : Clock;
import std.json : JSONType, JSONValue;
import std.math : floor, sqrt;
import std.regex : matchFirst, regex, Regex;
import std.stdio : stderr;
import std.typecons : Nullable;
import std.uni : toLower;

import sparkles.base.expected : Expected, err, ok;

import repo_stats.model : Country, LocatedUser;
import repo_stats.store_cache : StoreCache;
import repo_stats.transport : isGitHubTransport;

@safe:

private enum uint searchCap = 1000;
private enum uint maxFollowers = 10_000_000;

private struct Slice
{
    uint followersLo;
    uint followersHi;
    string createdFrom;
    string createdTo;
}

private struct CachedCount
{
    uint userCount;
}

private struct CachedPage
{
    LocatedUser[] users;
    bool hasNextPage;
    string endCursor;
}

private string sliceQuery(string aliasName, in Slice s) @safe pure
{
    const hasSpace = aliasName.canFind(' ');
    const loc = hasSpace ? `"` ~ aliasName ~ `"` : aliasName;
    string q = text("location:", loc, " type:user followers:", s.followersLo, "..", s.followersHi);
    if (s.createdFrom.length && s.createdTo.length)
        q ~= text(" created:", s.createdFrom, "..", s.createdTo);
    return q;
}

private enum countQuery = `query($q: String!) { search(type: USER, query: $q, first: 0) { userCount } }`;
private enum pageQuery = `query($q: String!, $after: String) {
    search(type: USER, query: $q, first: 100, after: $after) {
        pageInfo { hasNextPage endCursor }
        nodes { ... on User { login name location followers { totalCount } } }
    }
}`;

private Expected!(uint, string) fetchCount(T, D)(ref T transport, ref StoreCache!D cache, string q)
{
    CachedCount cached;
    if (cache.get("discover-count", q, cached))
        return ok!string(cached.userCount);

    JSONValue vars = JSONValue.emptyObject;
    vars["q"] = q;
    auto res = transport.graphql(countQuery, vars);
    if (res.hasError)
        return err!uint(res.error.message);

    if (!("search" in res.value.data) || res.value.data["search"].type != JSONType.object
        || !("userCount" in res.value.data["search"])
        || (res.value.data["search"]["userCount"].type != JSONType.integer
            && res.value.data["search"]["userCount"].type != JSONType.uinteger))
        return err!uint("GraphQL search response missing userCount");

    const rawCount = res.value.data["search"]["userCount"];
    uint n = rawCount.type == JSONType.uinteger
        ? cast(uint) rawCount.uinteger : cast(uint) rawCount.integer;
    cache.put("discover-count", q, CachedCount(n));
    return ok!string(n);
}

private bool splitDates(string fromIso, string toIso, out string[2] left, out string[2] right) @safe
{
    const a = Date.fromISOExtString(fromIso);
    const b = Date.fromISOExtString(toIso);
    const days = (b - a).total!"days"();
    if (days < 1)
        return false;
    const mid = a + (days / 2).days;
    const next = mid + 1.days;
    left = [fromIso, mid.toISOExtString()];
    right = [next.toISOExtString(), toIso];
    return true;
}

private import core.time : days;

private Expected!(Slice[], string) buildSlices(T, D)(ref T transport, ref StoreCache!D cache, string aliasName, Slice s)
{
    auto nRes = fetchCount(transport, cache, sliceQuery(aliasName, s));
    if (nRes.hasError)
        return err!(Slice[])(nRes.error);
    const n = nRes.value;
    if (n == 0)
        return ok!string(Slice[].init);
    if (n <= searchCap)
        return ok!string([s]);

    if (s.followersLo < s.followersHi)
    {
        const prod = cast(double) s.followersLo * cast(double) (s.followersHi > 0 ? s.followersHi : 1);
        uint mid = cast(uint) floor(sqrt(prod));
        if (mid < s.followersLo) mid = s.followersLo;
        if (mid >= s.followersHi) mid = s.followersHi - 1;

        auto a = buildSlices(transport, cache, aliasName, Slice(s.followersLo, mid, s.createdFrom, s.createdTo));
        if (a.hasError) return a;
        auto b = buildSlices(transport, cache, aliasName, Slice(mid + 1, s.followersHi, s.createdFrom, s.createdTo));
        if (b.hasError) return b;
        return ok!string(a.value ~ b.value);
    }

    const fromDate = s.createdFrom.length ? s.createdFrom : "2007-10-01";
    const toDate = s.createdTo.length ? s.createdTo : () @trusted {
        return Clock.currTime().toISOExtString()[0 .. 10];
    }();
    string[2] lh, rh;
    if (!splitDates(fromDate, toDate, lh, rh))
    {
        () @trusted {
            stderr.writefln("[discover] warning: slice `%s` has %s users (> %s GitHub search cap) and cannot be split further",
                sliceQuery(aliasName, s), n, searchCap);
        }();
        return ok!string([s]);
    }

    auto a = buildSlices(transport, cache, aliasName, Slice(s.followersLo, s.followersHi, lh[0], lh[1]));
    if (a.hasError) return a;
    auto b = buildSlices(transport, cache, aliasName, Slice(s.followersLo, s.followersHi, rh[0], rh[1]));
    if (b.hasError) return b;
    return ok!string(a.value ~ b.value);
}

private Expected!(LocatedUser[], string) fetchSlice(T, D)(ref T transport, ref StoreCache!D cache, string q)
{
    LocatedUser[] users;
    string cursor;
    bool[string] seenCursors;
    for (;;)
    {
        const cacheKey = q ~ "\t" ~ cursor;
        CachedPage page;
        if (!cache.get("discover-page", cacheKey, page))
        {
            JSONValue vars = JSONValue.emptyObject;
            vars["q"] = q;
            if (cursor.length)
                vars["after"] = cursor;
            else
                vars["after"] = JSONValue(null);

            auto res = transport.graphql(pageQuery, vars);
            if (res.hasError)
                return err!(LocatedUser[])(res.error.message);
            if (res.value.errors.length > 0)
                return err!(LocatedUser[])("GraphQL search error: " ~ res.value.errors[0].message);

            auto search = res.value.data["search"];
            auto pageInfo = search["pageInfo"];
            page.hasNextPage = pageInfo["hasNextPage"].boolean;
            page.endCursor = ("endCursor" in pageInfo && pageInfo["endCursor"].type == JSONType.string)
                ? pageInfo["endCursor"].str : "";
            if (page.hasNextPage && (page.endCursor.length == 0 || page.endCursor in seenCursors))
                return err!(LocatedUser[])("GraphQL search pagination stalled with invalid or repeated cursor");

            if ("nodes" in search && search["nodes"].type == JSONType.array)
            {
                auto nodes = () @trusted { return search["nodes"].array; }();
                foreach (node; nodes)
                {
                    if (node.type != JSONType.object || !("login" in node) || node["login"].type != JSONType.string)
                        continue;
                    LocatedUser u;
                    u.login = node["login"].str;
                    if ("name" in node && node["name"].type == JSONType.string)
                        u.name = Nullable!string(node["name"].str);
                    if ("location" in node && node["location"].type == JSONType.string)
                        u.location = node["location"].str;
                    if ("followers" in node && node["followers"].type == JSONType.object && "totalCount" in node["followers"])
                        u.followers = cast(uint) node["followers"]["totalCount"].integer;
                    page.users ~= u;
                }
            }
            cache.put("discover-page", cacheKey, page);
        }

        users ~= page.users;
        if (!page.hasNextPage || page.endCursor.length == 0 || page.endCursor in seenCursors)
            return ok!string(users);
        seenCursors[page.endCursor] = true;
        cursor = page.endCursor;
    }
}

/// Discovers all users matching `country.aliases` with `followers >= minFollowers`.
Expected!(LocatedUser[], string) discoverUsers(T, D)(
    ref T transport,
    ref StoreCache!D cache,
    in Country country,
    uint minFollowers,
) if (isGitHubTransport!T)
{
    Regex!char[] excludes;
    foreach (pat; country.exclude)
        excludes ~= () @trusted { return regex(pat, "i"); }();

    LocatedUser[string] byLogin;
    foreach (aliasName; country.aliases)
    {
        auto partsRes = buildSlices(transport, cache, aliasName, Slice(minFollowers, maxFollowers));
        if (partsRes.hasError)
            return err!(LocatedUser[])(partsRes.error);

        size_t added;
        foreach (s; partsRes.value)
        {
            auto usersRes = fetchSlice(transport, cache, sliceQuery(aliasName, s));
            if (usersRes.hasError)
                return err!(LocatedUser[])(usersRes.error);
            foreach (u; usersRes.value)
            {
                bool excluded;
                foreach (re; excludes)
                {
                    if (() @trusted { return !matchFirst(u.location, re).empty; }())
                    {
                        excluded = true;
                        break;
                    }
                }
                if (excluded)
                    continue;
                const key = u.login.toLower();
                if (key !in byLogin)
                {
                    byLogin[key] = u;
                    added++;
                }
            }
        }
        () @trusted {
            stderr.writefln("[discover] %s: %s slice(s), +%s users (total %s)",
                aliasName, partsRes.value.length, added, byLogin.length);
        }();
    }

    LocatedUser[] result;
    result.reserve(byLogin.length);
    foreach (u; byLogin.byValue)
        result ~= u;
    return ok!string(result);
}

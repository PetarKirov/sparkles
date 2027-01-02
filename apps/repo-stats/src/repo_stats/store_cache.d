/**
Per-entity content-addressed cache backed by `sparkles.store.Store!D`.

Each entity (`discover:count`, `discover:page`, `user-repos`, `repo-base`,
`repo-history/<date>`, `rest:top-contributor`, `rest:contributors-count`) is
keyed independently by BLAKE3 digest of its canonical logical key, serialized
via `sparkles:wired` JSON, and published atomically with lease journals and
bounded LRU eviction.
*/
module repo_stats.store_cache;

import core.lifetime : move;
import std.conv : text, to;
import std.datetime.systime : Clock;
import std.string : lastIndexOf;

import sparkles.base.expected : Expected, err, ok;
import sparkles.base.hash.blake3 : blake3;
import sparkles.base.sync : Mutex;
import sparkles.store : EvictionReport, formatVersion, hexOf, lastOpenRefusal, Store, StoreEntry;
import sparkles.wired : fromJSON, toJSON;

@safe:

/// Computes the BLAKE3 hex store key for a versioned entity `(namespace, id)`.
/// Preserves exact case of `id` so case-sensitive opaque GraphQL cursors never collide;
/// callers normalize case-insensitive GitHub identifiers (`login`, `nameWithOwner`) explicitly.
string entityStoreKey(scope const(char)[] namespace, scope const(char)[] id) @safe pure
{
    const canonical = text("v1-f", formatVersion, ":", namespace, ":", id);
    return hexOf(blake3(cast(const(ubyte)[]) canonical));
}

/// Checks whether a `repo-stats` lease holder (`<prefix>-<pid>`) is still alive.
bool repoStatsHolderAlive(string holder) @trusted nothrow
{
    version (Posix)
    {
        import core.stdc.errno : EPERM, errno;
        import core.sys.posix.signal : kill;

        ptrdiff_t dash = -1;
        foreach_reverse (i, c; holder)
            if (c == '-')
            {
                dash = cast(ptrdiff_t) i;
                break;
            }
        if (dash < 0 || dash + 1 >= holder.length)
            return true;
        int pid;
        try
            pid = holder[dash + 1 .. $].to!int;
        catch (Exception)
            return true;
        if (pid <= 0)
            return false;
        if (kill(pid, 0) == 0)
            return true;
        return errno == EPERM;
    }
    else
    {
        return true;
    }
}

/// Default cache TTL (7 days) so stale snapshots expire without requiring `--refresh`.
enum long defaultCacheTtlSeconds = 7L * 24L * 3600L;

/// Shorter default TTL (24 hours) for negative / not-found cache entries.
enum long defaultNegativeTtlSeconds = 24L * 3600L;

private struct TimedEntry(T)
{
    long cachedAt;
    T value;
    bool negative;
}

/**
Thread-safe per-entity cache over `Store!D` with a process-local in-memory layer.
Works with both `BlockingVfs` (production) and `MemVfs` (deterministic tests).
*/
struct StoreCache(D)
{
    Store!D store;
    bool refresh;
    long ttlSeconds = defaultCacheTtlSeconds;
    size_t hits;
    size_t misses;
    private ubyte[][string] mem_;
    private bool[string] brokenKeys_;
    private Mutex mu_;

    /// Opens or initializes a cache store beneath `root` (a VFS directory handle).
    static Expected!(StoreCache, string) open(D root, string holder, bool refresh = false,
        long ttlSeconds = defaultCacheTtlSeconds) @trusted
    {
        StoreCache c;
        const okOpen = Store!D.open(root, holder, c.store);
        if (!okOpen)
            return err!StoreCache("failed to open repo-stats Store: " ~ lastOpenRefusal());
        c.store.holderAlive = &repoStatsHolderAlive;
        c.refresh = refresh;
        c.ttlSeconds = ttlSeconds;
        return ok!string(move(c));
    }

    void close() @trusted
    {
        store.close();
    }

    /// Reads and decodes a cached entity `T`; returns `false` on miss, TTL expiry,
    /// decode failure, or when `refresh` is set.
    /// `maxAgeSeconds < 0` uses `this.ttlSeconds`; `0` disables expiry.
    bool get(T)(scope const(char)[] namespace, scope const(char)[] id, out T value,
        long maxAgeSeconds = -1, long nowEpoch = 0) @trusted
    {
        if (refresh)
        {
            mu_.lock();
            scope (exit) mu_.unlock();
            misses++;
            return false;
        }

        const key = entityStoreKey(namespace, id);
        ubyte[] raw;
        {
            mu_.lock();
            scope (exit) mu_.unlock();
            bool corrupt;
            if (auto p = key in mem_)
            {
                raw = *p;
            }
            else if (store.readBlob(key, raw, corrupt))
            {
                mem_[key] = raw;
            }
            else
            {
                if (corrupt)
                    brokenKeys_[key] = true;
                misses++;
                return false;
            }
        }

        auto decoded = fromJSON!(TimedEntry!T)(cast(const(char)[]) raw);
        if (decoded.hasError)
        {
            mu_.lock();
            scope (exit) mu_.unlock();
            mem_.remove(key);
            brokenKeys_[key] = true;
            misses++;
            return false;
        }

        long effTtl = maxAgeSeconds >= 0 ? maxAgeSeconds : ttlSeconds;
        if (decoded.value.negative && effTtl > defaultNegativeTtlSeconds)
            effTtl = defaultNegativeTtlSeconds;
        if (effTtl > 0)
        {
            const now = nowEpoch > 0 ? nowEpoch : Clock.currTime().toUnixTime();
            if (now - decoded.value.cachedAt > effTtl)
            {
                mu_.lock();
                scope (exit) mu_.unlock();
                mem_.remove(key);
                brokenKeys_[key] = true;
                misses++;
                return false;
            }
        }

        {
            mu_.lock();
            scope (exit) mu_.unlock();
            hits++;
        }
        value = decoded.value.value;
        return true;
    }

    /// Encodes `value` with a timestamp envelope as JSON and publishes it atomically into `Store!D`.
    bool put(T)(scope const(char)[] namespace, scope const(char)[] id, in T value,
        bool replacing = false, long nowEpoch = 0, bool negative = false) @trusted
    {
        const key = entityStoreKey(namespace, id);
        const ts = nowEpoch > 0 ? nowEpoch : Clock.currTime().toUnixTime();
        auto env = TimedEntry!(const(T))(ts, value, negative);
        auto encoded = toJSON(env);
        if (encoded.hasError)
            return false;
        auto bytes = (cast(const(ubyte)[]) encoded.value[]).dup;
        mu_.lock();
        scope (exit) mu_.unlock();
        const wasBroken = (key in brokenKeys_) !is null;
        // store ST18: this cache reads blobs only as bytes and hands out no
        // path, so no consumer of an earlier read is left: its word, now.
        const replace = replacing || refresh || wasBroken;
        const stored = store.putBlob(key, namespace.idup ~ ":" ~ id.idup, bytes, "repo-stats",
            replacing: replace,
            alive: delegate(string h) @safe => repoStatsHolderAlive(h),
            word: replace ? store.handOffCount(key) : typeof(store).noWord);
        if (stored)
        {
            mem_[key] = bytes;
            brokenKeys_.remove(key);
        }
        return stored;
    }

    StoreEntry[] listEntries() @trusted
    {
        mu_.lock();
        scope (exit) mu_.unlock();
        return store.entries();
    }

    EvictionReport evict(ulong resultsBound, ulong recordsBound,
        scope bool delegate(string holder) @safe alive = null) @trusted
    {
        mu_.lock();
        scope (exit) mu_.unlock();
        auto checkAlive = alive !is null ? alive : delegate(string h) @safe => repoStatsHolderAlive(h);
        auto rep = store.evict(resultsBound, recordsBound, checkAlive, reclaim: true);
        cast(void) store.collectGarbage(checkAlive);
        return rep;
    }
}

@("repo_stats.store_cache: MemVfs round-trip, refresh bypass, and BLAKE3 key stability")
@safe
unittest
{
    import core.lifetime : move;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : MemNode, MemVfs;
    import sparkles.base.vfs.types : Rights;

    struct Payload
    {
        string name;
        uint stars;
    }

    auto vfs = new MemVfs(new MemNode[512], new ubyte[1 << 20]);
    auto root1 = openRoot!(Rights.all)(vfs, "", ambientAuthority());
    assert(!root1.hasError);
    auto cacheRes1 = StoreCache!(typeof(root1.value)).open(move(root1.value), "test-holder");
    assert(!cacheRes1.hasError);
    auto cache = move(cacheRes1.value);
    scope (exit) cache.close();

    Payload got;
    assert(!cache.get("repo-base", "Org/Repo", got));
    assert(cache.misses == 1);

    assert(cache.put("repo-base", "org/repo", Payload("Org/Repo", 42), nowEpoch: 1000));
    // Exact key lookup hits memory cache; distinct case does not collide (opaque cursors)
    assert(cache.get("repo-base", "org/repo", got, nowEpoch: 1000));
    assert(got.stars == 42);
    assert(cache.hits == 1);
    assert(!cache.get("repo-base", "Org/Repo", got, nowEpoch: 1000));
    cache.close();

    // Fresh handle over the same MemVfs hits on-disk Store!D
    auto root2 = openRoot!(Rights.all)(vfs, "", ambientAuthority());
    assert(!root2.hasError);
    auto cacheRes2 = StoreCache!(typeof(root2.value)).open(move(root2.value), "test-holder-2");
    assert(!cacheRes2.hasError);
    auto cache2 = move(cacheRes2.value);
    scope (exit) cache2.close();
    Payload got2;
    assert(cache2.get("repo-base", "org/repo", got2, nowEpoch: 1000));
    assert(got2.name == "Org/Repo" && got2.stars == 42);
    assert(cache2.hits == 1);

    // TTL expiry treats stale entry as a miss and heals on subsequent put
    assert(!cache2.get("repo-base", "org/repo", got2, maxAgeSeconds: 60, nowEpoch: 1200));
    assert(cache2.put("repo-base", "org/repo", Payload("Org/Repo", 99), nowEpoch: 1200));
    assert(cache2.get("repo-base", "org/repo", got2, maxAgeSeconds: 60, nowEpoch: 1205));
    assert(got2.stars == 99);

    // Unparseable/schema-mismatched blob in Store self-heals on subsequent put
    const brokenKey = entityStoreKey("repo-base", "org/broken");
    assert(() @trusted {
        return cache2.store.putBlob(brokenKey, "repo-base:org/broken",
            cast(const(ubyte)[]) `{"not":"valid"}`, "repo-stats");
    }());
    assert(!cache2.get("repo-base", "org/broken", got2, nowEpoch: 1205));
    assert(cache2.put("repo-base", "org/broken", Payload("Org/Broken", 7), nowEpoch: 1205));
    assert(cache2.get("repo-base", "org/broken", got2, nowEpoch: 1205));
    assert(got2.stars == 7);

    // Same-size bit-flipped blob on disk (BLAKE3 mismatch) marks key broken and self-heals on put
    assert(cache2.put("repo-base", "org/corrupt", Payload("Org/Corrupt", 11), nowEpoch: 1205));
    cache2.close();
    const corruptKey = entityStoreKey("repo-base", "org/corrupt");
    () @trusted {
        import sparkles.store : layoutDir;
        import std.conv : text;
        auto rRoot = openRoot!(Rights.all)(vfs, "", ambientAuthority());
        assert(!rRoot.hasError);
        auto blobDir = rRoot.value.walk(text(layoutDir, "/results/", corruptKey, "/out"));
        assert(!blobDir.hasError);
        import std.array : appender;
        auto buf = appender!(ubyte[])();
        assert(!blobDir.value.readFile("blob", buf).hasError);
        auto flipped = buf[].dup;
        flipped[0] ^= 0x01; // same size, invalid BLAKE3
        assert(!blobDir.value.writeFileAtomic("blob", flipped).hasError);
    }();
    auto root2b = openRoot!(Rights.all)(vfs, "", ambientAuthority());
    assert(!root2b.hasError);
    auto cacheRes2b = StoreCache!(typeof(root2b.value)).open(move(root2b.value), "test-holder-2b");
    assert(!cacheRes2b.hasError);
    auto cache2b = move(cacheRes2b.value);
    scope (exit) cache2b.close();
    assert(!cache2b.get("repo-base", "org/corrupt", got2, nowEpoch: 1205));
    assert(cache2b.put("repo-base", "org/corrupt", Payload("Org/Corrupt", 22), nowEpoch: 1205));
    assert(cache2b.get("repo-base", "org/corrupt", got2, nowEpoch: 1205));
    assert(got2.stars == 22);

    // Refresh mode bypasses reads
    auto root3 = openRoot!(Rights.all)(vfs, "", ambientAuthority());
    assert(!root3.hasError);
    auto cacheRes3 = StoreCache!(typeof(root3.value)).open(move(root3.value), "test-holder-3", refresh: true);
    assert(!cacheRes3.hasError);
    auto cache3 = move(cacheRes3.value);
    scope (exit) cache3.close();
    assert(!cache3.get("repo-base", "org/repo", got2, nowEpoch: 1205));
}

/**
Pure, I/O-free graph model and query algorithms for `ci graph [deps|plan]`.

Represents both package dependency graphs (`deps`: resolved `dub.sdl` targets
and configurations) and lowered build action DAGs (`plan`: `ActionGraph` nodes
with optional read-only store verdicts and historical timings) through one
uniform representation so every query (`--why`, `--reverse`, `--only-misses`,
`--duplicates`) and visualization (`tree`, `layers`, `critical`, `dot`,
`mermaid`, `json`, `tui`) works identically on both.
*/
module graph_model;

import std.algorithm.comparison : max;
import std.algorithm.searching : canFind, startsWith;
import std.algorithm.sorting : sort;
import std.string : toLower;

@safe:

/// Kind of node in a `GraphModel`.
enum GraphNodeKind : ubyte
{
    pkg,
    compile,
    archive,
    link,
    generate,
    test,
}

/// Read-only store verdict for an action node (always `unknown` for `deps`).
enum CacheStatus : ubyte
{
    unknown,
    cached,
    miss,
}

/// One node in a package or build-action DAG.
struct GraphNode
{
    string id;            /// unique identifier (e.g. `sparkles:wired [core]` or task id)
    string label;         /// compact human-readable label
    string pkgName;       /// canonical short package name (for `--why` / `--duplicates`)
    string config;        /// selected configuration or variant role
    GraphNodeKind kind;   ///
    bool external;        /// true for registry packages outside the repository
    CacheStatus cacheStatus;
    string cacheReason;   /// e.g. `"hit"`, `"digest record"`, `"first build"`, `"input changed"`
    long durationMs = -1; /// historical duration in ms (`-1` when unavailable)
    size_t[] deps;        /// direct dependencies (prerequisites)
    size_t[] revDeps;     /// direct dependents (reverse edges)

    /// Returns a mutable copy of this node with empty edge arrays.
    GraphNode dupWithoutEdges() const pure nothrow @nogc
    {
        return GraphNode(id, label, pkgName, config, kind, external, cacheStatus, cacheReason, durationMs);
    }
}

/// Result of critical-path analysis over a `GraphModel`.
struct CriticalPathResult
{
    /// Indices along the bottleneck chain, ordered from leaf (first to run) to root (final target).
    size_t[] chain;
    /// True when weighted by historical `durationMs`; false when falling back to unweighted hop count.
    bool weighted;
    /// Sum of weights along `chain` (ms when `weighted`, node count otherwise).
    long totalCritical;
    /// Sum of weights across all nodes in the graph (ms when `weighted`, node count otherwise).
    long totalWork;
}

/// Directed acyclic graph of packages or build actions.
struct GraphModel
{
    string title;
    GraphNode[] nodes;
    size_t[] roots;
    size_t[string] idToIndex;

    /// Adds a node (or returns the existing index if `node.id` is already present).
    size_t addNode(GraphNode node) pure
    {
        if (auto p = node.id in idToIndex)
            return *p;
        const idx = nodes.length;
        nodes ~= node;
        idToIndex[node.id] = idx;
        return idx;
    }

    /// Adds a directed edge `from -> to` (`from` depends on `to`), deduplicated.
    void addEdge(size_t from, size_t to) pure
    {
        if (from == to || from >= nodes.length || to >= nodes.length)
            return;
        if (!nodes[from].deps.canFind(to))
            nodes[from].deps ~= to;
        if (!nodes[to].revDeps.canFind(from))
            nodes[to].revDeps ~= from;
    }

    /// Marks `idx` as a root if not already listed.
    void addRoot(size_t idx) pure
    {
        if (idx < nodes.length && !roots.canFind(idx))
            roots ~= idx;
    }

    /// Populates `roots` from all nodes with zero incoming dependents (`revDeps.length == 0`).
    void inferRoots() pure
    {
        roots = null;
        foreach (i, ref n; nodes)
            if (n.revDeps.length == 0)
                roots ~= i;
        if (roots.length == 0 && nodes.length > 0)
            roots ~= 0;
    }

    /// Returns true if `nodes[idx]` matches a user query (`--why` / search).
    bool matchesQuery(size_t idx, string query) const pure
    {
        if (idx >= nodes.length || query.length == 0)
            return false;
        const q = normalizeQuery(query);
        const ref n = nodes[idx];
        return n.pkgName.toLower() == q
            || n.id.toLower() == q
            || n.label.toLower() == q
            || n.pkgName.toLower().canFind(q)
            || n.id.toLower().canFind(q)
            || n.label.toLower().canFind(q);
    }

    /// Package names that appear with more than one distinct configuration/variant.
    bool[string] duplicatePackages() const pure
    {
        string[string] firstConfig;
        bool[string] dups;
        foreach (ref n; nodes)
        {
            if (n.pkgName.length == 0)
                continue;
            if (auto prev = n.pkgName in firstConfig)
            {
                if (*prev != n.config)
                    dups[n.pkgName] = true;
            }
            else
            {
                firstConfig[n.pkgName] = n.config;
            }
        }
        return dups;
    }

    /// Subgraph containing only nodes on at least one directed path from any root
    /// to any node matching `targetQuery` (`--why <pkg>`).
    GraphModel filterWhy(string targetQuery) const pure
    {
        auto matched = new bool[nodes.length];
        bool anyMatch;
        foreach (i; 0 .. nodes.length)
        {
            if (matchesQuery(i, targetQuery))
            {
                matched[i] = true;
                anyMatch = true;
            }
        }
        if (!anyMatch)
            return GraphModel(title ~ " (why " ~ targetQuery ~ ": no match)");

        // Forward reachability from roots.
        auto fromRoot = reachableFrom(roots, false);
        // Backward reachability from matched targets.
        size_t[] targetSeeds;
        foreach (i, m; matched)
            if (m && fromRoot[i])
                targetSeeds ~= i;
        auto toTarget = reachableFrom(targetSeeds, true);

        auto keep = new bool[nodes.length];
        foreach (i; 0 .. nodes.length)
            keep[i] = fromRoot[i] && toTarget[i];

        return inducedSubgraph(title ~ " (why " ~ targetQuery ~ ")", keep);
    }

    /// Subgraph keeping only nodes with `CacheStatus.miss` and their ancestors up to roots.
    GraphModel filterOnlyMisses() const pure
    {
        size_t[] missSeeds;
        foreach (i, ref n; nodes)
            if (n.cacheStatus == CacheStatus.miss)
                missSeeds ~= i;
        if (missSeeds.length == 0)
            return GraphModel(title ~ " (all cached)");
        auto fromRoot = reachableFrom(roots, false);
        auto toMiss = reachableFrom(missSeeds, true);
        auto keep = new bool[nodes.length];
        foreach (i; 0 .. nodes.length)
            keep[i] = fromRoot[i] && toMiss[i];
        return inducedSubgraph(title ~ " (misses only)", keep);
    }

    /// Subgraph keeping only paths from roots to packages appearing in >1 configuration/variant.
    GraphModel filterDuplicates() const pure
    {
        const dups = duplicatePackages();
        size_t[] dupSeeds;
        foreach (i, ref n; nodes)
            if (n.pkgName in dups)
                dupSeeds ~= i;
        if (dupSeeds.length == 0)
            return GraphModel(title ~ " (no duplicates)");
        auto fromRoot = reachableFrom(roots, false);
        auto toDup = reachableFrom(dupSeeds, true);
        auto keep = new bool[nodes.length];
        foreach (i; 0 .. nodes.length)
            keep[i] = fromRoot[i] && toDup[i];
        return inducedSubgraph(title ~ " (duplicates)", keep);
    }

    /// Returns a deep mutable copy of this model.
    GraphModel dupModel() const pure
    {
        GraphModel copy;
        copy.title = title;
        copy.nodes = new GraphNode[nodes.length];
        foreach (i, ref n; nodes)
        {
            auto c = n.dupWithoutEdges();
            c.deps = n.deps.dup;
            c.revDeps = n.revDeps.dup;
            copy.nodes[i] = c;
            copy.idToIndex[n.id] = i;
        }
        copy.roots = roots.dup;
        return copy;
    }

    /// Returns a graph with every edge reversed (`deps` <-> `revDeps`) so trees
    /// show downstream dependents ("who depends on X").
    GraphModel inverted() const pure
    {
        GraphModel inv;
        inv.title = title ~ " (reverse)";
        inv.nodes = new GraphNode[nodes.length];
        foreach (i, ref n; nodes)
        {
            auto copy = n.dupWithoutEdges();
            copy.deps = n.revDeps.dup;
            copy.revDeps = n.deps.dup;
            inv.nodes[i] = copy;
            inv.idToIndex[n.id] = i;
        }
        inv.inferRoots();
        return inv;
    }

    /// Groups nodes into topological waves: Wave 0 = leaves (no dependencies),
    /// Wave k = 1 + max(wave of dependencies).
    size_t[][] computeLayers() const pure
    {
        if (nodes.length == 0)
            return null;

        auto state = new ubyte[nodes.length]; // 0=unvisited, 1=visiting, 2=done
        auto depth = new size_t[nodes.length];

        size_t visit(size_t u)
        {
            if (state[u] == 2)
                return depth[u];
            if (state[u] == 1)
                return 0; // cycle guard
            state[u] = 1;
            size_t d = 0;
            foreach (v; nodes[u].deps)
                d = max(d, visit(v) + 1);
            depth[u] = d;
            state[u] = 2;
            return d;
        }

        size_t maxWave = 0;
        foreach (i; 0 .. nodes.length)
            maxWave = max(maxWave, visit(i));

        auto layers = new size_t[][maxWave + 1];
        foreach (i; 0 .. nodes.length)
            layers[depth[i]] ~= i;
        return layers;
    }

    /// Computes the critical path (longest chain from a leaf to a root).
    /// Uses historical `durationMs` when at least one node has a recorded timing,
    /// otherwise falls back to unweighted hop count.
    CriticalPathResult computeCriticalPath(const bool[] mask = null) const pure
    {
        CriticalPathResult res;
        if (nodes.length == 0)
            return res;

        foreach (i, ref n; nodes)
            if ((mask.length == 0 || mask[i]) && n.durationMs >= 0)
            {
                res.weighted = true;
                break;
            }

        long weightOf(size_t i) const
        {
            if (!res.weighted)
                return 1;
            return nodes[i].durationMs > 0 ? nodes[i].durationMs : 1;
        }

        const layers = computeLayers();
        auto best = new long[nodes.length];
        auto pred = new ptrdiff_t[nodes.length];
        pred[] = -1;

        foreach (wave; layers)
        {
            foreach (u; wave)
            {
                if (mask.length && !mask[u])
                    continue;
                long bestDep = 0;
                ptrdiff_t bestPred = -1;
                foreach (v; nodes[u].deps)
                {
                    if (mask.length && !mask[v])
                        continue;
                    if (best[v] > bestDep)
                    {
                        bestDep = best[v];
                        bestPred = cast(ptrdiff_t) v;
                    }
                }
                const w = weightOf(u);
                best[u] = bestDep + w;
                pred[u] = bestPred;
                res.totalWork += w;
            }
        }

        size_t endNode = 0;
        long maxTotal = -1;
        foreach (i, val; best)
        {
            if (mask.length && !mask[i])
                continue;
            if (val > maxTotal)
            {
                maxTotal = val;
                endNode = i;
            }
        }
        if (maxTotal < 0)
            return res;
        res.totalCritical = maxTotal;

        // Reconstruct leaf -> root chain.
        size_t[] revChain;
        for (ptrdiff_t cur = cast(ptrdiff_t) endNode; cur >= 0; cur = pred[cur])
            revChain ~= cast(size_t) cur;
        res.chain = new size_t[revChain.length];
        foreach (i; 0 .. revChain.length)
            res.chain[i] = revChain[$ - 1 - i];
        return res;
    }

    /// Number of nodes reachable from `idx` (including `idx` itself).
    size_t closureSize(size_t idx) const pure
    {
        if (idx >= nodes.length)
            return 0;
        const reached = reachableFrom([idx], false);
        size_t count;
        foreach (r; reached)
            if (r)
                ++count;
        return count;
    }

    /// Dominator metric (`nix-tree` style): how many nodes in the root closure
    /// become unreachable from `roots` if `idx` is removed from the graph.
    size_t uniqueContribution(size_t idx) const pure
    {
        if (idx >= nodes.length)
            return 0;
        const full = reachableFrom(roots, false);
        const withoutIdx = reachableWithout(roots, idx);
        size_t lost;
        foreach (i; 0 .. nodes.length)
            if (full[i] && !withoutIdx[i])
                ++lost;
        return lost;
    }

private:
    bool[] reachableFrom(const size_t[] seeds, bool reverse) const pure
    {
        auto visited = new bool[nodes.length];
        size_t[] stack;
        foreach (s; seeds)
        {
            if (s < nodes.length && !visited[s])
            {
                visited[s] = true;
                stack ~= s;
            }
        }
        while (stack.length)
        {
            const u = stack[$ - 1];
            stack.length -= 1;
            const edges = reverse ? nodes[u].revDeps : nodes[u].deps;
            foreach (v; edges)
            {
                if (!visited[v])
                {
                    visited[v] = true;
                    stack ~= v;
                }
            }
        }
        return visited;
    }

    bool[] reachableWithout(const size_t[] seeds, size_t blocked) const pure
    {
        auto visited = new bool[nodes.length];
        size_t[] stack;
        foreach (s; seeds)
        {
            if (s < nodes.length && s != blocked && !visited[s])
            {
                visited[s] = true;
                stack ~= s;
            }
        }
        while (stack.length)
        {
            const u = stack[$ - 1];
            stack.length -= 1;
            foreach (v; nodes[u].deps)
            {
                if (v != blocked && !visited[v])
                {
                    visited[v] = true;
                    stack ~= v;
                }
            }
        }
        return visited;
    }

    GraphModel inducedSubgraph(string newTitle, const bool[] keep) const pure
    {
        GraphModel sub;
        sub.title = newTitle;
        auto remap = new ptrdiff_t[nodes.length];
        remap[] = -1;
        foreach (i, k; keep)
        {
            if (!k)
                continue;
            remap[i] = cast(ptrdiff_t) sub.addNode(nodes[i].dupWithoutEdges());
        }
        foreach (i, k; keep)
        {
            if (!k)
                continue;
            foreach (v; nodes[i].deps)
                if (keep[v])
                    sub.addEdge(cast(size_t) remap[i], cast(size_t) remap[v]);
        }
        foreach (r; roots)
            if (r < keep.length && keep[r])
                sub.addRoot(cast(size_t) remap[r]);
        if (sub.roots.length == 0)
            sub.inferRoots();
        return sub;
    }
}

private string normalizeQuery(string q) pure
{
    auto s = q.toLower();
    if (s.startsWith("sparkles:"))
        s = s["sparkles:".length .. $];
    else if (s.startsWith(":"))
        s = s[1 .. $];
    return s;
}

@("graph_model: layers, why, reverse, misses, critical path, and uniqueContribution")
@safe pure unittest
{
    // Diamond + side branch:
    //   app -> wired -> base -> reflection
    //   app -> dql   -> base
    //   wired -> optional -> bolts
    GraphModel g;
    g.title = "deps :app";
    const app = g.addNode(GraphNode(id: "app", label: "app", pkgName: "app", config: "application", durationMs: 1000, cacheStatus: CacheStatus.miss));
    const wired = g.addNode(GraphNode(id: "wired", label: "wired [library]", pkgName: "wired", config: "library", durationMs: 4000, cacheStatus: CacheStatus.miss));
    const dql = g.addNode(GraphNode(id: "dql", label: "dql [core]", pkgName: "dql", config: "core", durationMs: 2000, cacheStatus: CacheStatus.cached));
    const base = g.addNode(GraphNode(id: "base", label: "base", pkgName: "base", config: "library", durationMs: 5000, cacheStatus: CacheStatus.cached));
    const refl = g.addNode(GraphNode(id: "reflection", label: "reflection", pkgName: "reflection", config: "library", durationMs: 300, cacheStatus: CacheStatus.cached));
    const opt = g.addNode(GraphNode(id: "optional", label: "optional", pkgName: "optional", config: "library", external: true, durationMs: 200, cacheStatus: CacheStatus.cached));
    const bolts = g.addNode(GraphNode(id: "bolts", label: "bolts", pkgName: "bolts", config: "library", external: true, durationMs: 100, cacheStatus: CacheStatus.cached));

    g.addRoot(app);
    g.addEdge(app, wired);
    g.addEdge(app, dql);
    g.addEdge(wired, base);
    g.addEdge(dql, base);
    g.addEdge(base, refl);
    g.addEdge(wired, opt);
    g.addEdge(opt, bolts);

    // Layers: Wave 0 = {reflection, bolts}, Wave 1 = {base, optional}, Wave 2 = {wired, dql}, Wave 3 = {app}.
    const layers = g.computeLayers();
    assert(layers.length == 4);
    assert(layers[0] == [refl, bolts]);
    assert(layers[3] == [app]);

    // Weighted critical path: reflection (300) -> base (5000) -> wired (4000) -> app (1000) = 10300 ms.
    const cp = g.computeCriticalPath();
    assert(cp.weighted);
    assert(cp.chain == [refl, base, wired, app]);
    assert(cp.totalCritical == 10_300);
    assert(cp.totalWork == 12_600);

    // --why bolts keeps only app -> wired -> optional -> bolts.
    const why = g.filterWhy("bolts");
    assert(why.nodes.length == 4);
    assert("bolts" in why.idToIndex && "optional" in why.idToIndex && "wired" in why.idToIndex && "app" in why.idToIndex);
    assert("dql" !in why.idToIndex);

    // --only-misses keeps app -> wired.
    const misses = g.filterOnlyMisses();
    assert(misses.nodes.length == 2);

    // Unique contribution (dominator): removing `wired` drops wired + optional + bolts = 3 (base stays via dql!).
    assert(g.uniqueContribution(wired) == 3);
    assert(g.closureSize(wired) == 5);

    // Reverse graph roots are leaves (reflection, bolts).
    const rev = g.inverted();
    assert(rev.roots.length == 2);
}

/**
Static visualization renderers for `ci graph [deps|plan]`:
- Deduplicated Tree (`tree`)
- Topological Layers / Waves (`layers`)
- Timing-weighted Critical Path with proportional bars (`critical`)
- Diagram & machine exports (`dot`, `mermaid`, `json`)
*/
module graph_render;

import std.algorithm.comparison : max, min;
import std.array : appender;
import std.conv : text;
import std.format : formattedWrite;

import graph_model : CacheStatus, CriticalPathResult, GraphModel, GraphNode, GraphNodeKind;

@safe:

/// Output format for `ci graph [deps|plan] --format=...`.
enum GraphFormat : ubyte
{
    auto_,    /// `tree` for `deps` or `--why`; `layers` for `plan`
    tree,     /// deduplicated Unicode box-drawing tree (`(*)` on shared nodes)
    layers,   /// topological waves showing parallelism and per-wave summaries
    critical, /// timing-weighted critical path (fallback: hop count) with proportional bars
    dot,      /// Graphviz DOT
    mermaid,  /// Mermaid flowchart LR
    json,     /// structured JSON for jq / DQL / apps/diagram
    tui,      /// interactive two-pane nix-tree-style TUI
}

/// Formats a duration in ms compactly (`12ms`, `4.6s`, `1m 12s`).
string formatDurationMs(long ms) @safe pure
{
    if (ms < 0)
        return "";
    if (ms < 1000)
        return text(ms, "ms");
    if (ms < 60_000)
    {
        auto buf = appender!string;
        buf.formattedWrite("%.1fs", cast(double) ms / 1000.0);
        return buf[];
    }
    const secs = ms / 1000;
    return text(secs / 60, "m ", secs % 60, "s");
}

/// Compact metadata badges for one node (`[cached]`, `[run: ...]`, `[ext]`, `[dup]`, duration).
string nodeBadges(in GraphNode n, bool isDuplicate, bool colour, bool showDuration = true) @safe pure
{
    auto buf = appender!string;
    if (n.external)
        buf.put(colour ? " \x1b[35m[ext]\x1b[0m" : " [ext]");
    if (isDuplicate)
        buf.put(colour ? " \x1b[33m[dup]\x1b[0m" : " [dup]");
    final switch (n.cacheStatus)
    {
        case CacheStatus.unknown:
            break;
        case CacheStatus.cached:
            buf.put(colour ? " \x1b[32m[cached]\x1b[0m" : " [cached]");
            break;
        case CacheStatus.miss:
            const reason = n.cacheReason.length ? ": " ~ n.cacheReason : "";
            if (colour)
                buf.put(" \x1b[33m[run" ~ reason ~ "]\x1b[0m");
            else
                buf.put(" [run" ~ reason ~ "]");
            break;
    }
    if (showDuration && n.durationMs >= 0)
    {
        const dur = formatDurationMs(n.durationMs);
        buf.put(colour ? " \x1b[2m(" ~ dur ~ ")\x1b[0m" : " (" ~ dur ~ ")");
    }
    return buf[];
}

/// Renders a deduplicated Unicode tree (`(*)` on previously expanded shared subtrees).
string renderDeduplicatedTree(const ref GraphModel g, size_t maxDepth = size_t.max, bool colour = false) @safe pure
{
    auto buf = appender!string;
    if (g.title.length)
        buf.put(colour ? "\x1b[1m" ~ g.title ~ "\x1b[0m\n" : g.title ~ "\n");
    if (g.nodes.length == 0)
    {
        buf.put("  (empty graph)\n");
        return buf[];
    }

    const dups = g.duplicatePackages();
    auto expanded = new bool[g.nodes.length];
    auto onStack = new bool[g.nodes.length];

    void walk(size_t idx, string prefix, bool isLast, size_t depth, bool isRoot)
    {
        const ref n = g.nodes[idx];
        const already = expanded[idx] && n.deps.length > 0;
        const cyclic = onStack[idx];
        const isDup = (n.pkgName in dups) !is null;

        if (!isRoot)
            buf.put(prefix ~ (isLast ? "└─ " : "├─ "));
        buf.put(n.label);
        if (already || cyclic)
            buf.put(colour ? " \x1b[2m(*)\x1b[0m" : " (*)");
        buf.put(nodeBadges(n, isDup, colour));
        buf.put("\n");

        if (already || cyclic || depth >= maxDepth)
            return;

        expanded[idx] = true;
        onStack[idx] = true;
        const childPrefix = isRoot ? "" : prefix ~ (isLast ? "   " : "│  ");
        foreach (i, dep; n.deps)
            walk(dep, childPrefix, i + 1 == n.deps.length, depth + 1, false);
        onStack[idx] = false;
    }

    foreach (i, r; g.roots)
        walk(r, "", i + 1 == g.roots.length, 0, true);

    buf.put(summaryFooter(g, colour));
    return buf[];
}

/// Renders topological waves (Wave 0 = leaves, Wave K = final roots).
string renderTopologicalLayers(const ref GraphModel g, bool colour = false) @safe pure
{
    auto buf = appender!string;
    if (g.title.length)
        buf.put(colour ? "\x1b[1m" ~ g.title ~ "\x1b[0m\n" : g.title ~ "\n");
    if (g.nodes.length == 0)
    {
        buf.put("  (empty graph)\n");
        return buf[];
    }

    const layers = g.computeLayers();
    const dups = g.duplicatePackages();

    foreach (waveIdx, wave; layers)
    {
        size_t waveCached, waveMiss;
        long waveMaxMs = -1;
        foreach (u; wave)
        {
            if (g.nodes[u].cacheStatus == CacheStatus.cached)
                ++waveCached;
            else if (g.nodes[u].cacheStatus == CacheStatus.miss)
                ++waveMiss;
            if (g.nodes[u].durationMs >= 0)
                waveMaxMs = max(waveMaxMs, g.nodes[u].durationMs);
        }

        if (colour)
            buf.put("\x1b[1;36m");
        buf.formattedWrite("Wave %s (%s %s", waveIdx, wave.length, wave.length == 1 ? "node" : "nodes");
        if (waveCached || waveMiss)
            buf.formattedWrite(", %s cached, %s run", waveCached, waveMiss);
        if (waveMaxMs >= 0)
            buf.formattedWrite(", max %s", formatDurationMs(waveMaxMs));
        buf.put(")");
        if (colour)
            buf.put("\x1b[0m");
        buf.put("\n");

        foreach (i, u; wave)
        {
            const ref n = g.nodes[u];
            const branch = (i + 1 == wave.length) ? "  └─ " : "  ├─ ";
            buf.put(branch);
            buf.put(n.label);
            buf.put(nodeBadges(n, (n.pkgName in dups) !is null, colour));
            buf.put("\n");
        }
    }

    buf.put(summaryFooter(g, colour));
    return buf[];
}

/// Renders the timing-weighted (or hop-count fallback) critical path with proportional horizontal bars.
string renderCriticalPath(const ref GraphModel g, bool colour = false) @safe pure
{
    auto buf = appender!string;
    if (g.title.length)
        buf.put(colour ? "\x1b[1m" ~ g.title ~ "\x1b[0m — critical path\n" : g.title ~ " — critical path\n");
    if (g.nodes.length == 0)
    {
        buf.put("  (empty graph)\n");
        return buf[];
    }

    const cp = g.computeCriticalPath();
    const dups = g.duplicatePackages();

    long maxStep = 1;
    size_t maxLabel = 12;
    foreach (idx; cp.chain)
    {
        const w = cp.weighted ? (g.nodes[idx].durationMs > 0 ? g.nodes[idx].durationMs : 1) : 1;
        maxStep = max(maxStep, w);
        maxLabel = max(maxLabel, min(g.nodes[idx].label.length, cast(size_t) 36));
    }

    enum size_t barWidth = 24;
    foreach (step, idx; cp.chain)
    {
        const ref n = g.nodes[idx];
        const w = cp.weighted ? (n.durationMs > 0 ? n.durationMs : 1) : 1;
        const filled = max(cast(size_t) 1, cast(size_t)((w * barWidth + maxStep - 1) / maxStep));

        const connector = (step + 1 == cp.chain.length) ? "└─ " : "├─ ";
        buf.put(connector);

        // Pad label for clean bar alignment (truncate on UTF-8 codepoint boundary).
        string shown = n.label;
        if (shown.length > 36)
        {
            size_t cut = 35;
            while (cut > 0 && (shown[cut] & 0xC0) == 0x80)
                --cut;
            shown = shown[0 .. cut] ~ "…";
        }
        buf.put(shown);
        if (shown.length < maxLabel)
            foreach (_; shown.length .. maxLabel)
                buf.put(' ');
        buf.put("  ");

        if (colour)
            buf.put(n.cacheStatus == CacheStatus.cached ? "\x1b[32m" : "\x1b[33m");
        foreach (_; 0 .. filled)
            buf.put("█");
        if (colour)
            buf.put("\x1b[2m");
        foreach (_; filled .. barWidth)
            buf.put("░");
        if (colour)
            buf.put("\x1b[0m");

        if (cp.weighted)
        {
            const pct = cp.totalCritical > 0 ? (cast(double) w * 100.0 / cast(double) cp.totalCritical) : 0.0;
            buf.formattedWrite(" %6s (%4.1f%%)", formatDurationMs(n.durationMs >= 0 ? n.durationMs : 0), pct);
        }
        else
        {
            buf.formattedWrite(" step %s/%s", step + 1, cp.chain.length);
        }
        buf.put(nodeBadges(n, (n.pkgName in dups) !is null, colour, showDuration: !cp.weighted));
        buf.put("\n");
    }

    if (cp.weighted)
    {
        const par = cp.totalCritical > 0 ? cast(double) cp.totalWork / cast(double) cp.totalCritical : 1.0;
        buf.formattedWrite("Critical path: %s across %s steps · total work: %s (%.1f× max parallelism)\n",
            formatDurationMs(cp.totalCritical), cp.chain.length, formatDurationMs(cp.totalWork), par);
    }
    else
    {
        buf.formattedWrite("Critical path: %s hops across %s total nodes (no cached timings yet; unweighted)\n",
            cp.chain.length, g.nodes.length);
    }
    return buf[];
}

/// Exports the graph in Graphviz DOT format.
string renderDot(const ref GraphModel g) @safe pure
{
    auto buf = appender!string;
    buf.put("digraph sparkles_graph {\n");
    buf.put("  rankdir=LR;\n");
    buf.put("  node [shape=box, style=\"rounded,filled\", fontname=\"monospace\", fontsize=10];\n");

    foreach (i, ref n; g.nodes)
    {
        string fill = "#f8fafc";
        if (n.cacheStatus == CacheStatus.cached)
            fill = "#dcfce7";
        else if (n.cacheStatus == CacheStatus.miss)
            fill = "#fef3c7";
        else if (n.external)
            fill = "#f3e8ff";

        string lbl = escapeDot(n.label);
        if (n.durationMs >= 0)
            lbl ~= `\n` ~ escapeDot(formatDurationMs(n.durationMs));
        buf.formattedWrite("  n%s [label=\"%s\", fillcolor=\"%s\"];\n", i, lbl, fill);
    }

    const layers = g.computeLayers();
    foreach (wave; layers)
    {
        if (wave.length > 1)
        {
            buf.put("  { rank=same;");
            foreach (u; wave)
                buf.formattedWrite(" n%s;", u);
            buf.put(" }\n");
        }
    }

    foreach (i, ref n; g.nodes)
        foreach (dep; n.deps)
            buf.formattedWrite("  n%s -> n%s;\n", i, dep);

    buf.put("}\n");
    return buf[];
}

/// Exports the graph as a Mermaid `flowchart LR` diagram.
string renderMermaid(const ref GraphModel g) @safe pure
{
    auto buf = appender!string;
    buf.put("flowchart LR\n");
    buf.put("  classDef cached fill:#dcfce7,stroke:#16a34a,color:#14532d;\n");
    buf.put("  classDef miss fill:#fef3c7,stroke:#d97706,color:#78350f;\n");
    buf.put("  classDef external fill:#f3e8ff,stroke:#9333ea,color:#581c87;\n");

    foreach (i, ref n; g.nodes)
    {
        string lbl = n.label;
        if (n.durationMs >= 0)
            lbl ~= " (" ~ formatDurationMs(n.durationMs) ~ ")";
        buf.formattedWrite("  n%s[\"%s\"]\n", i, escapeMermaid(lbl));
        if (n.cacheStatus == CacheStatus.cached)
            buf.formattedWrite("  class n%s cached\n", i);
        else if (n.cacheStatus == CacheStatus.miss)
            buf.formattedWrite("  class n%s miss\n", i);
        else if (n.external)
            buf.formattedWrite("  class n%s external\n", i);
    }

    foreach (i, ref n; g.nodes)
        foreach (dep; n.deps)
            buf.formattedWrite("  n%s --> n%s\n", i, dep);

    return buf[];
}

/// Exports the graph as structured JSON.
string renderJson(const ref GraphModel g) @safe pure
{
    auto buf = appender!string;
    const layers = g.computeLayers();
    const cp = g.computeCriticalPath();

    buf.put("{\n");
    buf.formattedWrite("  \"title\": \"%s\",\n", escapeJson(g.title));

    buf.put("  \"roots\": [");
    foreach (i, r; g.roots)
    {
        if (i)
            buf.put(", ");
        buf.formattedWrite("\"%s\"", escapeJson(g.nodes[r].id));
    }
    buf.put("],\n");

    buf.put("  \"nodes\": [\n");
    foreach (i, ref n; g.nodes)
    {
        buf.put("    {");
        buf.formattedWrite("\"id\": \"%s\", \"label\": \"%s\", \"package\": \"%s\", \"config\": \"%s\", ",
            escapeJson(n.id), escapeJson(n.label), escapeJson(n.pkgName), escapeJson(n.config));
        buf.formattedWrite("\"kind\": \"%s\", \"external\": %s, \"cacheStatus\": \"%s\", ",
            kindName(n.kind), n.external ? "true" : "false", cacheStatusName(n.cacheStatus));
        buf.formattedWrite("\"cacheReason\": \"%s\", \"durationMs\": %s, \"deps\": [",
            escapeJson(n.cacheReason), n.durationMs);
        foreach (j, dep; n.deps)
        {
            if (j)
                buf.put(", ");
            buf.formattedWrite("\"%s\"", escapeJson(g.nodes[dep].id));
        }
        buf.put("]}");
        buf.put(i + 1 == g.nodes.length ? "\n" : ",\n");
    }
    buf.put("  ],\n");

    buf.put("  \"layers\": [");
    foreach (i, wave; layers)
    {
        if (i)
            buf.put(", ");
        buf.put("[");
        foreach (j, u; wave)
        {
            if (j)
                buf.put(", ");
            buf.formattedWrite("\"%s\"", escapeJson(g.nodes[u].id));
        }
        buf.put("]");
    }
    buf.put("],\n");

    buf.formattedWrite("  \"criticalPath\": {\"weighted\": %s, \"totalCritical\": %s, \"totalWork\": %s, \"chain\": [",
        cp.weighted ? "true" : "false", cp.totalCritical, cp.totalWork);
    foreach (i, u; cp.chain)
    {
        if (i)
            buf.put(", ");
        buf.formattedWrite("\"%s\"", escapeJson(g.nodes[u].id));
    }
    buf.put("]}\n}\n");
    return buf[];
}

private string summaryFooter(const ref GraphModel g, bool colour) @safe pure
{
    size_t cached, misses, externalCount;
    foreach (ref n; g.nodes)
    {
        if (n.cacheStatus == CacheStatus.cached)
            ++cached;
        else if (n.cacheStatus == CacheStatus.miss)
            ++misses;
        if (n.external)
            ++externalCount;
    }
    const layers = g.computeLayers();
    auto buf = appender!string;
    if (colour)
        buf.put("\x1b[2m");
    buf.formattedWrite("%s nodes · %s waves", g.nodes.length, layers.length);
    if (externalCount)
        buf.formattedWrite(" · %s external", externalCount);
    if (cached || misses)
        buf.formattedWrite(" · %s cached, %s to run", cached, misses);
    if (colour)
        buf.put("\x1b[0m");
    buf.put("\n");
    return buf[];
}

private string kindName(GraphNodeKind k) @safe pure nothrow @nogc
{
    final switch (k)
    {
        case GraphNodeKind.pkg: return "package";
        case GraphNodeKind.compile: return "compile";
        case GraphNodeKind.archive: return "archive";
        case GraphNodeKind.link: return "link";
        case GraphNodeKind.generate: return "generate";
        case GraphNodeKind.test: return "test";
    }
}

private string cacheStatusName(CacheStatus s) @safe pure nothrow @nogc
{
    final switch (s)
    {
        case CacheStatus.unknown: return "unknown";
        case CacheStatus.cached: return "cached";
        case CacheStatus.miss: return "miss";
    }
}

private string escapeDot(string s) @safe pure
{
    auto buf = appender!string;
    foreach (c; s)
    {
        if (c == '\\')
            buf.put(`\\`);
        else if (c == '"')
            buf.put(`\"`);
        else if (c == '\n')
            buf.put(`\n`);
        else
            buf.put(c);
    }
    return buf[];
}

private string escapeMermaid(string s) @safe pure
{
    auto buf = appender!string;
    foreach (c; s)
    {
        if (c == '"')
            buf.put("#quot;");
        else
            buf.put(c);
    }
    return buf[];
}

private string escapeJson(string s) @safe pure
{
    auto buf = appender!string;
    foreach (c; s)
    {
        switch (c)
        {
            case '"': buf.put(`\"`); break;
            case '\\': buf.put(`\\`); break;
            case '\b': buf.put(`\b`); break;
            case '\f': buf.put(`\f`); break;
            case '\n': buf.put(`\n`); break;
            case '\r': buf.put(`\r`); break;
            case '\t': buf.put(`\t`); break;
            default:
                if (cast(ubyte) c < 0x20)
                    buf.formattedWrite(`\u%04x`, cast(ubyte) c);
                else
                    buf.put(c);
                break;
        }
    }
    return buf[];
}

@("graph_render: tree, layers, critical, dot, mermaid, and json render cleanly")
@safe pure unittest
{
    import std.algorithm.searching : canFind;

    GraphModel g;
    g.title = "plan :app";
    const app = g.addNode(GraphNode(id: "link:app", label: "link app", pkgName: "app", config: "application",
        kind: GraphNodeKind.link, cacheStatus: CacheStatus.miss, cacheReason: "upstream missed", durationMs: 400));
    const a = g.addNode(GraphNode(id: "compile:a", label: "compile a", pkgName: "a", config: "library",
        kind: GraphNodeKind.compile, cacheStatus: CacheStatus.miss, cacheReason: "input changed", durationMs: 2500));
    const b = g.addNode(GraphNode(id: "compile:b", label: "compile b", pkgName: "b", config: "library",
        kind: GraphNodeKind.compile, cacheStatus: CacheStatus.cached, cacheReason: "hit", durationMs: 1200));
    const leaf = g.addNode(GraphNode(id: "compile:leaf", label: "compile leaf", pkgName: "leaf", config: "library",
        kind: GraphNodeKind.compile, cacheStatus: CacheStatus.cached, cacheReason: "hit", durationMs: 300));
    g.addRoot(app);
    g.addEdge(app, a);
    g.addEdge(app, b);
    g.addEdge(a, leaf);
    g.addEdge(b, leaf);

    const tree = renderDeduplicatedTree(g);
    assert(tree.canFind("link app"));
    assert(tree.canFind("compile leaf"));
    assert(tree.canFind("[cached]"));
    assert(tree.canFind("[run: input changed]"));

    const layers = renderTopologicalLayers(g);
    assert(layers.canFind("Wave 0"));
    assert(layers.canFind("Wave 2"));

    const crit = renderCriticalPath(g);
    assert(crit.canFind("█"));
    assert(crit.canFind("Critical path: 3.2s"));

    const dot = renderDot(g);
    assert(dot.canFind("digraph sparkles_graph"));
    assert(dot.canFind("->"));

    const mmd = renderMermaid(g);
    assert(mmd.canFind("flowchart LR"));
    assert(mmd.canFind("-->"));

    const js = renderJson(g);
    assert(js.canFind(`"criticalPath"`));
    assert(js.canFind(`"compile:leaf"`));

    // Multibyte UTF-8 labels exceeding 36 bytes truncate cleanly on a codepoint boundary.
    import std.utf : validate;
    GraphModel utfG;
    const u0 = utfG.addNode(GraphNode(id: "u0",
        label: "пакет-с-много-дълго-име-за-тест-на-utf8-граница",
        pkgName: "u0", kind: GraphNodeKind.compile, durationMs: 100));
    utfG.addRoot(u0);
    const critUtf = renderCriticalPath(utfG);
    validate(critUtf);
    assert(critUtf.canFind("…"));
}

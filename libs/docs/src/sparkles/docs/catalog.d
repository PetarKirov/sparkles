/++
The project catalog: its data file, D schema, and consistency rules
(`docs/specs/docs/catalog.md` `CAT*`).

`docs/.vitepress/catalog.json` is the single source of truth for every
application, library, specification suite, and research catalog in Sparkles:

$(LIST
    $(ITEM VitePress landing components render cards, filters, status badges,
        and cross-links directly from it)
    $(ITEM `ci check catalog` validates completeness against `dub.sdl`,
        `docs/specs/`, and `docs/research/`, referential integrity across
        forward edges, and front-matter synchronization)
)
+/
module sparkles.docs.catalog;

import std.algorithm.searching : canFind, startsWith;
import std.array : appender;
import std.conv : text;
import std.path : buildPath;
import std.string : indexOf, lineSplitter, strip;

import sparkles.base.expected : Expected;
import sparkles.wired.json : JsonError, readJSONFile;
import sparkles.wired.policy : WireOptional;

/// Path of the catalog data file, relative to the repository root.
enum catalogDataPath = "docs/.vitepress/catalog.json";

/// Links associated with a catalog entry.
struct CatalogLinks
{
    @WireOptional() string docs;
    @WireOptional() string spec;
    @WireOptional() string research;
    @WireOptional() string source;
    @WireOptional() string external;
}

/// One entry in `docs/.vitepress/catalog.json`.
struct CatalogEntry
{
    string id;
    string kind;
    string title;
    string category;
    @WireOptional() string[] tags;
    string summary;
    @WireOptional() string cmd;
    CatalogLinks links;
    @WireOptional() string status;
    @WireOptional() string owner;
    @WireOptional() string[] informedBy;
    @WireOptional() string[] specs;
    @WireOptional() string[] dependsOn;
    @WireOptional() string supersededBy;
    @WireOptional() bool internal;
}

/// Front matter extracted from a specification's primary page.
struct SpecFrontMatterInfo
{
    string status;
    string owner;
    string supersededBy;
}

/// Outcome of `checkCatalog`.
struct CatalogReport
{
    string[] errors;

    bool ok() const @safe pure nothrow @nogc => errors.length == 0;
}

/// Loads catalog entries from an explicit `catalog.json` path.
Expected!(CatalogEntry[], JsonError) loadCatalogFile(string path) =>
    readJSONFile!(CatalogEntry[])(path);

/// Loads the catalog from `<repoRoot>/docs/.vitepress/catalog.json`.
Expected!(CatalogEntry[], JsonError) loadCatalog(string repoRoot) =>
    loadCatalogFile(repoRoot.buildPath(catalogDataPath));

/// Returns `true` when `kind` is one of the six canonical catalog kinds.
bool isValidCatalogKind(string kind) @safe pure nothrow @nogc
{
    switch (kind)
    {
        case "flagship-app":
        case "example-app":
        case "cli-tool":
        case "library":
        case "spec":
        case "research":
            return true;
        default:
            return false;
    }
}

/// Expected `id` prefix (`apps/`, `libs/`, `specs/`, `research/`) for `kind`.
string expectedIdPrefix(string kind) @safe pure nothrow @nogc
{
    switch (kind)
    {
        case "flagship-app":
        case "example-app":
        case "cli-tool":
            return "apps/";
        case "library":
            return "libs/";
        case "spec":
            return "specs/";
        case "research":
            return "research/";
        default:
            return "";
    }
}

/// Converts a `sparkles:<name>` package name (or `apps/<name>`) to its catalog id.
string ownerToCatalogId(string owner) @safe pure nothrow
{
    if (owner.startsWith("sparkles:"))
        return "libs/" ~ owner["sparkles:".length .. $];
    return owner;
}

/// Extracts `status`, `owner`, and `supersededBy` from leading YAML front matter.
SpecFrontMatterInfo extractSpecFrontMatter(string markdown) @safe pure nothrow
{
    SpecFrontMatterInfo info;
    bool inFrontMatter = false;
    foreach (rawLine; markdown.lineSplitter)
    {
        const line = rawLine.strip;
        if (!inFrontMatter)
        {
            if (line == "---")
            {
                inFrontMatter = true;
                continue;
            }
            if (line.length == 0)
                continue;
            break;
        }
        if (line == "---")
            break;

        const colon = line.indexOf(':');
        if (colon <= 0)
            continue;
        const key = line[0 .. colon].strip;
        auto val = line[colon + 1 .. $].strip;
        const hash = val.indexOf('#');
        if (hash >= 0)
            val = val[0 .. hash].strip;

        if (key == "status")
            info.status = val.idup;
        else if (key == "owner")
            info.owner = val.idup;
        else if (key == "supersededBy")
            info.supersededBy = val.idup;
    }
    return info;
}

private bool isValidCatalogLink(string link) @safe pure nothrow @nogc =>
    link.startsWith("/") || link.startsWith("https://") || link.startsWith("http://");

/// Validates catalog entries, completeness, relationships, and spec front matter (`CAT1`–`CAT12`).
CatalogReport checkCatalog(
    in CatalogEntry[] entries,
    in string[] packageIds,
    in string[] specDirs,
    in string[] researchDirs,
    in string[] publishedRoutes,
    in SpecFrontMatterInfo[string] specFrontMatters,
) @safe pure
{
    auto errors = appender!(string[])();

    size_t[string] byId;
    foreach (i, ref e; entries)
    {
        if (e.id.length == 0)
        {
            errors.put("catalog entry has empty `id`");
            continue;
        }
        if (e.id in byId)
        {
            errors.put(text("duplicate catalog id `", e.id, "`"));
            continue;
        }
        byId[e.id] = i;

        if (!isValidCatalogKind(e.kind))
        {
            errors.put(text(e.id, ": invalid kind `", e.kind, "`"));
        }
        else
        {
            const prefix = expectedIdPrefix(e.kind);
            if (!e.id.startsWith(prefix))
                errors.put(text(e.id, ": id for kind `", e.kind, "` must start with `", prefix, "`"));
        }

        if (e.title.strip.length == 0)
            errors.put(text(e.id, ": `title` must be non-empty"));
        if (e.category.strip.length == 0)
            errors.put(text(e.id, ": `category` must be non-empty"));
        if (e.summary.strip.length == 0)
            errors.put(text(e.id, ": `summary` must be non-empty"));

        void checkLinkField(string fieldName, string url)
        {
            if (url.length == 0)
                return;
            if (!isValidCatalogLink(url))
            {
                errors.put(text(e.id, ": links.", fieldName, " `", url, "` must be site-absolute `/` or `https://`"));
                return;
            }
            if (url.startsWith("/") && !publishedRoutes.canFind(url))
                errors.put(text(e.id, ": links.", fieldName, " `", url, "` does not resolve to a published page"));
        }

        checkLinkField("docs", e.links.docs);
        checkLinkField("spec", e.links.spec);
        checkLinkField("research", e.links.research);
        checkLinkField("source", e.links.source);
        checkLinkField("external", e.links.external);
    }

    foreach (ref e; entries)
    {
        foreach (r; e.informedBy)
        {
            if (auto idx = r in byId)
            {
                if (entries[*idx].kind != "research")
                    errors.put(text(e.id, ": informedBy `", r, "` has kind `", entries[*idx].kind, "`, expected `research`"));
            }
            else
            {
                errors.put(text(e.id, ": informedBy references unknown id `", r, "`"));
            }
        }

        foreach (s; e.specs)
        {
            if (auto idx = s in byId)
            {
                if (entries[*idx].kind != "spec")
                    errors.put(text(e.id, ": specs `", s, "` has kind `", entries[*idx].kind, "`, expected `spec`"));
            }
            else
            {
                errors.put(text(e.id, ": specs references unknown id `", s, "`"));
            }
        }

        foreach (d; e.dependsOn)
        {
            if (d !in byId)
                errors.put(text(e.id, ": dependsOn references unknown id `", d, "`"));
        }

        if (e.supersededBy.length > 0)
        {
            if (auto idx = e.supersededBy in byId)
            {
                if (entries[*idx].kind != "spec")
                    errors.put(text(e.id, ": supersededBy `", e.supersededBy, "` must point to a `spec`"));
            }
            else
            {
                errors.put(text(e.id, ": supersededBy references unknown id `", e.supersededBy, "`"));
            }
        }

        if (e.kind == "spec")
        {
            if (e.status != "draft" && e.status != "accepted" && e.status != "superseded")
            {
                errors.put(text(e.id, ": spec status must be `draft`, `accepted`, or `superseded`, got `", e.status, "`"));
            }
            else if (e.status == "accepted")
            {
                if (e.owner.length == 0)
                {
                    errors.put(text(e.id, ": accepted spec must declare `owner`"));
                }
                else
                {
                    bool ownerExists = false;
                    if (e.owner.startsWith("sparkles:"))
                    {
                        const pkg = e.owner["sparkles:".length .. $];
                        const libId = "libs/" ~ pkg;
                        const appId = "apps/" ~ pkg;
                        ownerExists = (libId in byId) !is null || (appId in byId) !is null
                            || packageIds.canFind(libId) || packageIds.canFind(appId);
                    }
                    else
                    {
                        ownerExists = (e.owner in byId) !is null || packageIds.canFind(e.owner);
                    }
                    if (!ownerExists)
                        errors.put(text(e.id, ": accepted spec owner `", e.owner, "` does not exist"));
                }
            }
            else if (e.status == "superseded" && e.supersededBy.length == 0)
            {
                errors.put(text(e.id, ": superseded spec must declare `supersededBy`"));
            }

            if (auto fm = e.id in specFrontMatters)
            {
                if (fm.status.length > 0 && fm.status != e.status)
                    errors.put(text(e.id, ": catalog status `", e.status, "` differs from spec front matter `", fm.status, "`"));
                if (fm.owner.length > 0 && e.owner.length > 0 && fm.owner != e.owner)
                    errors.put(text(e.id, ": catalog owner `", e.owner, "` differs from spec front matter `", fm.owner, "`"));
            }
        }
    }

    foreach (pkg; packageIds)
    {
        if (pkg !in byId)
            errors.put(text("dub.sdl subPackage `", pkg, "` is missing from ", catalogDataPath));
    }
    foreach (dir; specDirs)
    {
        const id = "specs/" ~ dir;
        if (id !in byId)
            errors.put(text("docs/specs/", dir, " is missing entry `", id, "` in ", catalogDataPath));
    }
    foreach (dir; researchDirs)
    {
        const id = "research/" ~ dir;
        if (id !in byId)
            errors.put(text("docs/research/", dir, " is missing entry `", id, "` in ", catalogDataPath));
    }

    return CatalogReport(errors.data);
}

@("catalog.extractSpecFrontMatter")
@safe pure
unittest
{
    const md = "---\nstatus: accepted # live\nowner: sparkles:docs\n---\n# Title\n";
    const fm = extractSpecFrontMatter(md);
    assert(fm.status == "accepted");
    assert(fm.owner == "sparkles:docs");
}

@("catalog.checkCatalog.cleanAndDraftSpecWithoutImpl")
@safe
unittest
{
    const entries = [
        CatalogEntry(
            id: "libs/base",
            kind: "library",
            title: "sparkles:base",
            category: "foundation",
            summary: "Core utilities.",
            links: CatalogLinks(docs: "/libs/base/"),
            specs: ["specs/base"],
        ),
        CatalogEntry(
            id: "research/async-io",
            kind: "research",
            title: "Async I/O",
            category: "systems",
            summary: "Event loop survey.",
            links: CatalogLinks(research: "/research/async-io/"),
        ),
        CatalogEntry(
            id: "specs/base",
            kind: "spec",
            title: "Base",
            category: "core",
            summary: "Base contract.",
            links: CatalogLinks(spec: "/specs/base/buffer"),
            status: "accepted",
            owner: "sparkles:base",
        ),
        CatalogEntry(
            id: "specs/future-lib",
            kind: "spec",
            title: "Future Lib",
            category: "core",
            summary: "Proposed unimplemented spec.",
            links: CatalogLinks(spec: "/specs/future-lib/SPEC"),
            status: "draft",
            owner: "sparkles:future-lib",
            informedBy: ["research/async-io"],
        ),
    ];

    const routes = ["/libs/base/", "/research/async-io/", "/specs/base/buffer", "/specs/future-lib/SPEC"];
    SpecFrontMatterInfo[string] fms;
    fms["specs/base"] = SpecFrontMatterInfo(status: "accepted", owner: "sparkles:base");

    const report = checkCatalog(
        entries,
        ["libs/base"],
        ["base", "future-lib"],
        ["async-io"],
        routes,
        fms,
    );
    assert(report.ok, report.errors.length ? report.errors[0] : "");
}

@("catalog.checkCatalog.catchesMissingAndBrokenRefs")
@safe
unittest
{
    const entries = [
        CatalogEntry(
            id: "specs/bad",
            kind: "spec",
            title: "Bad",
            category: "core",
            summary: "Broken.",
            links: CatalogLinks(spec: "/specs/missing"),
            status: "accepted",
            owner: "sparkles:nonexistent",
            informedBy: ["research/missing"],
        ),
    ];

    SpecFrontMatterInfo[string] fms;
    const report = checkCatalog(entries, ["libs/base"], ["bad"], ["async-io"], [], fms);
    assert(!report.ok);
    assert(report.errors.canFind("specs/bad: links.spec `/specs/missing` does not resolve to a published page"));
    assert(report.errors.canFind("specs/bad: informedBy references unknown id `research/missing`"));
    assert(report.errors.canFind("specs/bad: accepted spec owner `sparkles:nonexistent` does not exist"));
    assert(report.errors.canFind("dub.sdl subPackage `libs/base` is missing from docs/.vitepress/catalog.json"));
    assert(report.errors.canFind("docs/research/async-io is missing entry `research/async-io` in docs/.vitepress/catalog.json"));
}

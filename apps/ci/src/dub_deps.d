/++
Helpers for reading the repo's `dub.sdl` layout (through the
`sparkles.build_primitives.dub_manifest` schema) and rewriting in-tree
`dependency "<pkg>" version="*"` declarations in markdown examples' recipes.

Split out from `app.d` so the parsers/rewriters are exercised by `dub test`
— the main source file is excluded from the auto-generated test runner.
+/
module dub_deps;

import std.algorithm : canFind, filter, map;
import std.array : array;
import std.path : buildPath, relativePath;
import std.range.primitives : put;

import std.experimental.allocator.mallocator : Mallocator;

import sparkles.base.buffer : UniqueBuffer;
import sparkles.build_primitives.workspace.discovery : readRootRecipeAt, readWorkspaceAt, Workspace;
import sparkles.wired.sdl : parseEmbeddedSdlDocument, sdlDubRecipe, sdlEditor,
    SdlQualifiedName, SdlScalar, SdlScalarKind;
import sparkles.wired.sdl.select : SdlSelector;

/**
The repository's workspace
($(REF readWorkspaceAt, sparkles,build_primitives,workspace,discovery)): its
recipes, read once per process and per root, through the capability VFS. Null
when it cannot be read; a repository with no root recipe is no workspace and
says nothing, and any other failure is logged as an error.
*/
const(Workspace)* repositoryWorkspace(string repoRoot) @safe
{
    import sparkles.base.logger : error;
    import sparkles.build_primitives.workspace.package_graph : DiscoveryErrorKind;

    static Workspace*[string] read;
    if (auto known = repoRoot in read)
        return *known;
    auto w = readWorkspaceAt(repoRoot);
    Workspace* result;
    if (w.hasValue)
        result = new Workspace(w.value.tupleof);
    else if (w.error.kind != DiscoveryErrorKind.noRootRecipe)
        error(i"the workspace cannot be read: $(w.error)");
    read[repoRoot] = result;
    return result;
}

/// What the root recipe alone names: the root package's name and its
/// sub-packages' directories, normalized, in the order it lists them.
struct RepositoryRoot
{
    string name;                 ///
    string[] packageDirectories; ///
}

/**
The repository's root recipe, read alone, once per process and per root
($(REF readRootRecipeAt, sparkles,build_primitives,workspace,discovery)): no
sub-package's recipe is read, so naming a package by its directory costs one
recipe, not every one. Null when it cannot be read; a repository with no root
recipe says nothing, and any other failure is logged as an error.
*/
const(RepositoryRoot)* repositoryRoot(string repoRoot) @safe
{
    import sparkles.base.logger : error;
    import sparkles.build_primitives.workspace.package_graph : DiscoveryErrorKind, normalizeRepoPath;

    static RepositoryRoot*[string] read;
    if (auto known = repoRoot in read)
        return *known;
    auto m = readRootRecipeAt(repoRoot);
    RepositoryRoot* result;
    if (m.hasValue)
    {
        result = new RepositoryRoot(m.value.name);
        foreach (ref sub; m.value.subPackages)
            result.packageDirectories ~= normalizeRepoPath(sub.path);
    }
    else if (m.error.kind != DiscoveryErrorKind.noRootRecipe)
        error(i"the root recipe cannot be read: $(m.error)");
    read[repoRoot] = result;
    return result;
}

/// The sub-packages' directories, as the root `dub.sdl` lists them, once every
/// recipe reads ($(LREF repositoryWorkspace)); none when one cannot be read.
@safe
string[] subPackageDirectories(string repoRoot)
{
    const w = repositoryWorkspace(repoRoot);
    return w is null ? [] : w.packageDirectories;
}

/// The sub-packages' directories as the root `dub.sdl` alone lists them
/// ($(LREF repositoryRoot)): what names a package by its directory for a
/// command's operand, before planning reads every recipe. None when it
/// cannot be read.
@safe
string[] declaredSubPackageDirectories(string repoRoot)
{
    const r = repositoryRoot(repoRoot);
    return r is null ? [] : r.packageDirectories.dup;
}

/// Names of all packages — root + subpackages — that live in this repo.
/// Used to decide which `dependency "<name>" version="*"` lines in
/// markdown examples should be redirected to the local working copy
/// during `docs run`/`verify`/`update`, and which owners a glossary entry
/// may name (`ci check glossary`).
@safe
string[] inTreePackageNames(string repoRoot)
{
    const w = repositoryWorkspace(repoRoot);
    return w is null ? [] : w.packageNames;
}

/// Writes `code` to `writer`, with the embedded recipe's
/// `dependency "<pkg>" version="*"` declarations for any in-tree package
/// rewritten to `dependency "<pkg>" path="<rel>"`, where `<rel>` is the
/// relative path from `fromDir` (the example's directory) up to the repo
/// root. This lets `docs run`/`verify`/`update` exercise the local working
/// copy of the new code, instead of dub silently resolving against an older
/// registry-published version that may lack the API the example demonstrates.
///
/// Only the `version="*"` attribute is replaced, in place: declarations that
/// pin a specific version or carry other attributes do so deliberately, and
/// everything else in `code` (layout, comments, line endings) is kept.
void writeInTreeDeps(Writer)(ref Writer writer, string code, string repoRoot, string fromDir)
{
    auto names = repoRoot.inTreePackageNames;
    if (names.length == 0)
        return put(writer, code);
    auto embedded = parseEmbeddedSdlDocument!sdlDubRecipe(code);
    if (!embedded.recipe.found || embedded.recipe.isJson || embedded.parsed.hasError)
        return put(writer, code);

    const rel = repoRoot.relativePath(fromDir);
    auto editor = sdlEditor!sdlDubRecipe(embedded.parsed.document, code);
    // A dependency at any depth whose one value names an in-tree package and
    // whose one attribute is `version="*"`.
    auto registry = SdlSelector.parse("..dependency",
        `values[0] != null && values[1] == null && attributes[1] == null && version == "*"`).value;
    editor.replaceAttribute(registry.nodes(embedded.parsed.document.root)
        .filter!(dependency => dependency.byValue.front.kind == SdlScalarKind.string_
            && names.canFind(dependency.byValue.front.stringValue))
        .map!(dependency => dependency.byAttribute.front),
        SdlQualifiedName(null, "path"), SdlScalar(rel));
    UniqueBuffer!char output;
    Mallocator allocator;
    if (editor.write(output, allocator).hasError)
        return put(writer, code);
    put(writer, output[]);
}

version (unittest)
{
    import std.file : mkdirRecurse;
    import sparkles.test_utils.tmpfs : TmpFS;

    private string rewritten(string code, string repoRoot, string fromDir) @safe
    {
        import std.array : appender;

        auto writer = appender!string;
        writeInTreeDeps(writer, code, repoRoot, fromDir);
        return writer[];
    }
}

@("dub_deps.writeInTreeDeps.no-in-tree-packages")
@safe
unittest
{
    // When inTreePackageNames returns nothing (no dub.sdl), code passes through unchanged.
    auto tmp = TmpFS.create();
    const root = tmp.dir();

    const code = "/+ dub.sdl:\n    dependency \"sparkles\" version=\"*\"\n+/\n";
    assert(rewritten(code, root, root) == code);
}

@("dub_deps.writeInTreeDeps.rewrites-only-in-tree")
@safe
unittest
{
    // Build a minimal repo layout:
    //   <root>/dub.sdl                          (name "sparkles", two subPackages)
    //   <root>/libs/core-cli/dub.sdl            (name "core-cli")
    //   <root>/libs/test-utils/dub.sdl          (name "test-utils")
    //   <root>/examples/                        (fromDir — example lives here)
    auto tmp = TmpFS.create();
    const root = tmp.dir();

    tmp.writeFileAt("dub.sdl",
        "name \"sparkles\"\n"
        ~ "subPackage \"libs/core-cli\"\n"
        ~ "subPackage \"libs/test-utils\"\n");
    // `writeFileAt` creates the parents, so the sub-package directories come
    // into being with the recipes that make them sub-packages.
    tmp.writeFileAt("libs/core-cli/dub.sdl", "name \"core-cli\"\n");
    tmp.writeFileAt("libs/test-utils/dub.sdl", "name \"test-utils\"\n");

    // `examples/` holds no file — it exists only to be `fromDir`, the
    // directory the rewritten `path=` is made relative to.
    const fromDir = buildPath(root, "examples");
    mkdirRecurse(fromDir);
    // relativePath("<root>", "<root>/examples") == ".."
    const code =
        "#!/usr/bin/env dub\n/+ dub.sdl:\n"
        ~ "    name \"demo\"\n"
        ~ "    dependency \"sparkles\" version=\"*\"\n"
        ~ "    dependency \"sparkles:core-cli\"   version=\"*\" // spaced\n"
        ~ "    // dependency \"sparkles:test-utils\" version=\"*\"\n"
        ~ "    dependency \"other\" version=\"*\"\n"
        ~ "    dependency \"sparkles\" version=\"~>1.0\"\n"
        ~ "    dependency \"sparkles:core-cli\" version=\"*\" optional=true\n"
        ~ "    configuration \"tests\" {\n"
        ~ "        dependency \"sparkles:test-utils\" version=\"*\"\n"
        ~ "    }\n"
        ~ "+/\n"
        ~ "enum s = `dependency \"sparkles\" version=\"*\"`;\n";

    // Only in-tree `version="*"` declarations change, in place; the comment,
    // the pinned and optional ones, and the D code after the recipe do not.
    const expected =
        "#!/usr/bin/env dub\n/+ dub.sdl:\n"
        ~ "    name \"demo\"\n"
        ~ "    dependency \"sparkles\" path=\"..\"\n"
        ~ "    dependency \"sparkles:core-cli\"   path=\"..\" // spaced\n"
        ~ "    // dependency \"sparkles:test-utils\" version=\"*\"\n"
        ~ "    dependency \"other\" version=\"*\"\n"
        ~ "    dependency \"sparkles\" version=\"~>1.0\"\n"
        ~ "    dependency \"sparkles:core-cli\" version=\"*\" optional=true\n"
        ~ "    configuration \"tests\" {\n"
        ~ "        dependency \"sparkles:test-utils\" path=\"..\"\n"
        ~ "    }\n"
        ~ "+/\n"
        ~ "enum s = `dependency \"sparkles\" version=\"*\"`;\n";

    assert(rewritten(code, root, fromDir) == expected);
}

@("dub_deps.writeInTreeDeps.preserves-crlf")
@safe
unittest
{
    auto tmp = TmpFS.create();
    const root = tmp.dir();
    tmp.writeFileAt("dub.sdl", "name \"sparkles\"\n");

    const code = "/+ dub.sdl:\r\n    dependency \"sparkles\" version=\"*\"\r\n+/\r\nimport sparkles;\r\n";
    const expected = "/+ dub.sdl:\r\n    dependency \"sparkles\" path=\".\"\r\n+/\r\nimport sparkles;\r\n";
    assert(rewritten(code, root, root) == expected);
    // Code without a recipe, or with a malformed one, passes through.
    assert(rewritten("dependency \"sparkles\" version=\"*\"\n", root, root)
        == "dependency \"sparkles\" version=\"*\"\n");
    assert(rewritten("/+ dub.sdl:\n    dependency \"sparkles\" version=\"*\" {\n+/\n", root, root)
        == "/+ dub.sdl:\n    dependency \"sparkles\" version=\"*\" {\n+/\n");
}

@("dub_deps.inTreePackageNames")
@safe
unittest
{
    import std.conv : to;

    // Two fixtures in one test, so neither may take the default `__FUNCTION__`
    // prefix — they would name the same directory.
    auto tmp = TmpFS.create("ci-in-tree-names");
    const root = tmp.dir();

    tmp.writeFileAt("dub.sdl",
        "name \"sparkles\"\n"
        ~ "subPackage \"libs/core-cli\"\n"
        ~ "subPackage \"libs/test-utils\"\n");
    tmp.writeFileAt("libs/core-cli/dub.sdl", "name \"core-cli\"\n");
    tmp.writeFileAt("libs/test-utils/dub.sdl", "name \"test-utils\"\n");
    auto names = inTreePackageNames(root);
    assert(names == ["sparkles", "sparkles:core-cli", "sparkles:test-utils"],
        "unexpected names: " ~ names.to!string);
    assert(subPackageDirectories(root) == ["libs/core-cli", "libs/test-utils"]);

    // A listed package with no recipe: the workspace cannot be read, and is
    // reported rather than read in part.
    auto brokenTmp = TmpFS.create("ci-in-tree-broken");
    brokenTmp.writeFileAt("dub.sdl", "name \"sparkles\"\nsubPackage \"libs/broken\"\n");
    brokenTmp.ensureSubdir("libs/broken");
    assert(inTreePackageNames(brokenTmp.dir()).length == 0);

    // No root dub.sdl → empty
    auto emptyTmp = TmpFS.create("ci-in-tree-empty");
    assert(inTreePackageNames(emptyTmp.dir()).length == 0);
}

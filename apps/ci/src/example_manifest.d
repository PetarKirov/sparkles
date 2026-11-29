/**
 * Reading a standalone example's embedded dub single-file manifest.
 *
 * `ci examples standalone` builds and runs each tracked example on the build graph. Some
 * examples are platform-specific (e.g. the `io_uring` examples depend on the
 * Linux-only io_uring binding, `sparkles.event_horizon.sys.uring`). dub's
 * `platforms` directive is only advisory — dub does not refuse to build a
 * single-file package on an unlisted platform — so the runner honors the
 * declaration itself: an example whose
 * manifest declares `platforms` the host does not satisfy is skipped rather than
 * built. This keeps the runner generic (it understands the standard dub
 * `platforms` field) instead of hard-coding any particular example's needs.
 */
module example_manifest;

import sparkles.build_primitives.dub_manifest : hostPlatformTokens, parseDubRecipeText, platformsAllowHost;

/**
 * Platform specifiers declared by an example's embedded `/+ dub.sdl: … +/` or
 * `/+ dub.json: … +/` manifest (the top-level `platforms "…"` directive). Returns an empty slice
 * when the example declares no platform restriction, or has no readable
 * manifest: planning it then reports the problem.
 */
string[] exampleDeclaredPlatforms(scope const(char)[] source) @safe
{
    auto manifest = parseDubRecipeText(source, "example.d");
    return manifest.hasValue ? manifest.value.platforms : null;
}

/// Whether a single-file example's manifest permits building on this host.
bool exampleRunsOnHost(scope const(char)[] source) @safe
    => platformsAllowHost(exampleDeclaredPlatforms(source), hostPlatformTokens());

@("example_manifest.declaredPlatforms.single")
@safe unittest
{
    const source = "#!/usr/bin/env dub\n"
        ~ "/+ dub.sdl:\n"
        ~ "    name \"x\"\n"
        ~ "    dependency \"during\" version=\"~>0.5.0\"\n"
        ~ "    platforms \"linux\"\n"
        ~ "    targetPath \"build\"\n"
        ~ "+/\n"
        ~ "void main() {}\n";
    assert(exampleDeclaredPlatforms(source) == ["linux"]);
}

@("example_manifest.declaredPlatforms.none")
@safe unittest
{
    assert(exampleDeclaredPlatforms("/+ dub.sdl:\n    name \"x\"\n+/\nvoid main() {}\n").length == 0);
    // A configuration's restriction is not the package's.
    assert(exampleDeclaredPlatforms("/+ dub.sdl:\n    configuration \"w\" {\n"
        ~ "        platforms \"windows\"\n    }\n+/\n").length == 0);
    assert(exampleDeclaredPlatforms("module m;\n").length == 0);
}

@("example_manifest.declaredPlatforms.multiple")
@safe unittest
{
    assert(exampleDeclaredPlatforms("/+ dub.sdl:\n    platforms \"linux\" \"osx\"\n+/\n")
        == ["linux", "osx"]);
}

@("example_manifest.declaredPlatforms.json")
@safe unittest
{
    assert(exampleDeclaredPlatforms("#!/usr/bin/env dub\n/+ dub.json:\n{\n    \"name\": \"x\",\n"
        ~ "    \"platforms\": [\"linux\"]\n}\n+/\nvoid main() {}\n") == ["linux"]);
}

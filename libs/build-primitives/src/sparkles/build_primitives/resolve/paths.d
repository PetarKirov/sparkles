/**
The paths of recipe resolution: absolute, normalized and `/`-separated on
every host (see $(REF ResolveDriver, sparkles,build_primitives,resolve,driver)).

`std.path` builds a path with the host's separator, `\` on Windows, and
there calls a path absolute only with a drive. These wrap it so that what
resolution builds keeps the one separator, and a rooted path such as `/r`
counts as absolute: on Windows it names the root of the current drive.
*/
module sparkles.build_primitives.resolve.paths;

/// `path` with every separator `/`. A no-op where `/` is the only one.
string modelPath(string path) @safe pure nothrow
{
    version (Windows)
    {
        foreach (c; path)
            if (c == '\\')
                return slashed(path);
        return path;
    }
    else
        return path;
}

/// A copy of `path` with every `\` made `/`, byte by byte: `std.array.replace`
/// decodes, and so may throw, while `\` never occurs inside a multi-byte UTF-8
/// sequence. Pure over an immutable argument, so the copy converts to `string`.
private char[] slashed(string path) @safe pure nothrow
{
    auto copy = path.dup;
    foreach (ref c; copy)
        if (c == '\\')
            c = '/';
    return copy;
}

/// `std.path.buildNormalizedPath` of `parts`, `/`-separated.
string normalizedPath(const(char)[][] parts...) @safe pure nothrow
{
    import std.path : buildNormalizedPath;

    // Planning normalizes every source file's path (BGP4): joined parts that
    // are normal already are taken as they are, without Phobos's ranges.
    version (Posix)
        if (auto plain = plainJoin(parts))
            return plain;
    return modelPath(buildNormalizedPath(parts));
}

// `parts` joined as `std.path.buildPath` joins them, when that is normal
// already: no empty, `.` or `..` component and no trailing `/`; else null.
version (Posix)
private string plainJoin(scope const(char)[][] parts) @safe pure nothrow
{
    size_t first, length;
    foreach (i, p; parts)
        if (p.length && p[0] == '/')
            first = i;
    foreach (p; parts[first .. $])
        length += p.length + 1;
    auto s = new char[](length);
    size_t n;
    foreach (p; parts[first .. $])
    {
        if (!p.length)
            continue;
        if (n && s[n - 1] != '/')
            s[n++] = '/';
        s[n .. n + p.length] = p[];
        n += p.length;
    }
    if (!n || (n > 1 && s[n - 1] == '/'))
        return null;
    // Each component: none empty (but the root's), `.` or `..`.
    size_t start = s[0] == '/' ? 1 : 0;
    foreach (i; start .. n + 1)
        if (i == n || s[i] == '/')
        {
            const c = s[start .. i];
            if ((n > 1 || start == 0) && (!c.length || c == "." || c == ".."))
                return null;
            start = i + 1;
        }
    return (() @trusted => cast(string) s[0 .. n])();
}

/// The fast join agrees with Phobos on every form it takes.
version (Posix)
@("build_primitives.resolve.paths.plainJoin")
@safe pure nothrow unittest
{
    import std.path : buildNormalizedPath;

    static immutable string[] pieces = ["", "/", "a", "/r", "b/c", "./x", "../y", "z/", "a//b", ".", "..",
        "/r/s", "x/./y", "x/../y", "dir.d", ".hidden"];
    foreach (a; pieces)
        foreach (b; pieces)
            foreach (c; ["", "f.d", "/abs", ".."])
            {
                const want = buildNormalizedPath(a, b, c);
                if (const got = plainJoin([a, b, c]))
                    assert(got == want);
            }
    assert(plainJoin(["/r", "src", "a.d"]) == "/r/src/a.d");
    assert(plainJoin(["/r/", "/s"]) == "/s");
    assert(plainJoin(["/"]) == "/");
    assert(plainJoin(["a", ".."]) is null);
}

/// `std.path.buildPath` of `parts`, `/`-separated.
string joinedPath(const(char)[][] parts...) @safe pure nothrow
{
    import std.path : buildPath;

    return modelPath(buildPath(parts));
}

/// Whether `path` starts at a root: `/…` everywhere, and on Windows also a
/// drive's root (`C:/…`, `C:\…`) or a UNC path.
bool isAbsolutePath(scope const(char)[] path) @safe pure nothrow @nogc
{
    version (Windows)
    {
        import std.path : isRooted;

        return isRooted(path);
    }
    else
    {
        import std.path : isAbsolute;

        return isAbsolute(path);
    }
}

/**
`path` relative to the directory `base`, `/`-separated: `.` when they are
the same, with `..` for each step `base` has beyond what they share. Both
are absolute and normalized; a relative `path` is returned as it is.
*/
string relativePathTo(string path, string base) @safe pure nothrow
{
    import std.array : join;
    import std.path : filenameCmp, pathSplitter;

    if (!isAbsolutePath(path))
        return path;
    // Split on `/`, the only separator: planning makes one per source file
    // (BGP4). Phobos keeps the root as a component, which two absolute paths
    // share; a relative base is its to answer.
    version (Posix)
        if (isAbsolutePath(base))
    {
        static string[] components(string s) @safe pure nothrow
        {
            string[] r;
            size_t start;
            foreach (i; 0 .. s.length + 1)
                if (i == s.length || s[i] == '/')
                {
                    if (i > start)
                        r ~= s[start .. i];
                    start = i + 1;
                }
            return r;
        }
        const ps = components(path), bs = components(base);
        size_t common;
        while (common < ps.length && common < bs.length && filenameCmp(ps[common], bs[common]) == 0)
            ++common;
        string out_;
        foreach (_; common .. bs.length)
            out_ ~= out_.length ? "/.." : "..";
        foreach (c; ps[common .. $])
            out_ ~= out_.length ? "/" ~ c : c;
        return out_.length ? out_ : ".";
    }
    {
        auto p = pathSplitter(path), b = pathSplitter(base);
        while (!p.empty && !b.empty && filenameCmp(p.front, b.front) == 0)
        {
            p.popFront;
            b.popFront;
        }
        string[] steps;
        for (; !b.empty; b.popFront)
            steps ~= "..";
        for (; !p.empty; p.popFront)
            steps ~= p.front;
        return steps.length ? steps.join("/") : ".";
    }
}

///
@("build_primitives.resolve.paths.forms")
@safe pure nothrow unittest
{
    assert(normalizedPath("/r", "a/../b", "c.d") == "/r/b/c.d");
    assert(normalizedPath("/r/", "/s") == "/s");
    assert(joinedPath("/s", ".dub", "packages") == "/s/.dub/packages");
    assert(isAbsolutePath("/r") && !isAbsolutePath("r") && !isAbsolutePath("./r"));
    assert(relativePathTo("/p/src/a.d", "/p") == "src/a.d");
    assert(relativePathTo("/p", "/p") == ".");
    assert(relativePathTo("/p/x/a.d", "/p/src") == "../x/a.d");
    assert(relativePathTo("/a.d", "/p/src") == "../../a.d");
    assert(relativePathTo("a.d", "/p") == "a.d");
    // As Phobos compares names: without their case on macOS.
    version (OSX)
        assert(relativePathTo("/u/Proj/x.d", "/u/proj") == "x.d");
    else version (Posix)
        assert(relativePathTo("/u/Proj/x.d", "/u/proj") == "../Proj/x.d");
    version (Windows)
    {
        assert(normalizedPath(`C:\r`, `a\b.d`) == "C:/r/a/b.d");
        assert(isAbsolutePath(`C:\r`) && isAbsolutePath("C:/r") && !isAbsolutePath("C:r"));
        assert(relativePathTo("C:/p/src/a.d", "C:/p") == "src/a.d");
    }
}

/// The relative path agrees with `std.path.relativePath` where that one
/// applies, on a POSIX host.
version (Posix)
@("build_primitives.resolve.paths.relativeAgreesWithPhobos")
@safe pure unittest
{
    import std.path : relativePath;

    foreach (pair; [["/p/src/a.d", "/p"], ["/p", "/p"], ["/p/x/a.d", "/p/src"],
        ["/a.d", "/p/src"], ["/", "/p"], ["/p/q", "/"]])
        assert(relativePathTo(pair[0], pair[1]) == relativePath(pair[0], pair[1]), pair[0]);
}

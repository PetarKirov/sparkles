/**
Which font files a request names, without loading any: the cell face a
family or path resolves to, and the faces text falls back to where it has no
glyph. Raylib-free, so a canvas that draws with another renderer — the
Vulkan arm, on the desktop or on Android — resolves the same faces the
raylib arm's $(REF FontSet, sparkles,raylib_text,font_set) loads.
*/
module sparkles.raylib_text.font_resolve;

import std.algorithm.searching : canFind, endsWith;
import std.string : strip;

import sparkles.raylib_text.font_discovery : FontSources, fallbackFacePaths, resolveFontInDirs;
// The two system font databases, behind one seam. Which one `useSystemFontDb`
// means is a platform fact, decided once here rather than at each call site.
import sparkles.raylib_text.font_fontconfig : fcRun;
version (OSX)
    import sparkles.raylib_text.font_coretext : fallbackFaces, resolveFamilyList;

/**
The font file `nameOrPath` names: itself when it is an existing path; else
the system font database's best match for the family or preference list
(fontconfig, or Core Text on macOS), or the best match among `sources.dirs`
when the request names its own directories. Empty when nothing resolves.

Raylib-free, so a canvas that draws with another renderer resolves the same
face the raylib arm loads — the Vulkan arm sizes its cells from it.
*/
string resolveFontPath(string nameOrPath, FontSources sources = FontSources.init) @system
{
    import std.file : exists;

    string fontPath = nameOrPath;
    if (!fontPath.exists)
    {
        if (sources.useSystemFontDb)
        {
            version (OSX)
                fontPath = resolveFamilyList(nameOrPath);
            else
            {
                auto res = fcRun(["fc-match", "-f", "%{file}", nameOrPath]);
                fontPath = res.status == 0 ? res.output.strip.idup : null;
            }
        }
        else
            fontPath = resolveFontInDirs(nameOrPath, sources.dirs);
    }
    return fontPath.length && fontPath.exists ? fontPath : null;
}

/**
The faces text falls back to where the cell font at `primaryPath` has no
glyph, found as `FontSet` finds them: from the system font database —
fontconfig's `monospace` order, its first Nerd Font and its first common
monospace face, or Core Text's on macOS — or, when the request names its
own directories, the best of `sources.dirs` (`fallbackFacePaths`). With
them a colour emoji face: fontconfig's, or the directories'. Empty where
there is none; `primaryPath` is never its own fallback.

Raylib-free, like `resolveFontPath`, so every arm falls back to the same faces.
*/
void systemFallbackFacePaths(string primaryPath, FontSources sources, out string nerd,
    out string regular, out string emoji) @system
{
    if (!sources.useSystemFontDb)
        return fallbackFacePaths(primaryPath, sources.dirs, nerd, regular, emoji);
    version (OSX)
    {
        // The `fc-match monospace -s` analog, over Core Text's family
        // enumeration. Apple Color Emoji is a collection, which is skipped.
        fallbackFaces(primaryPath, nerd, regular);
    }
    else
    {
        import std.string : splitLines;

        auto fbRes = fcRun(["fc-match", "-f", "%{file}\\n", "monospace", "-s"]);
        if (fbRes.status == 0)
        {
            foreach (line; fbRes.output.splitLines)
            {
                string path = line.strip.idup;
                if (path.length == 0 || path == primaryPath)
                    continue;
                const isNerd = path.canFind("NerdFont") || path.canFind("Nerd Font");
                if (isNerd && nerd is null)
                    nerd = path;
                else if (!isNerd && regular is null
                    && (path.canFind("DejaVu") || path.canFind("FreeMono")
                        || path.canFind("LiberationMono")))
                    regular = path;
                if (nerd !is null && regular !is null)
                    break;
            }
        }
        auto emojiRes = fcRun(["fc-match", "-f", "%{file}", "emoji:color=true"]);
        const found = emojiRes.status == 0 ? emojiRes.output.strip.idup : null;
        if (found.canFind("Emoji") && !found.endsWith(".ttc"))
            emoji = found;
    }
}

/**
Resolves the interface family `family` to its regular and bold files, the way
`FontSet` resolves the cell font: through the system font database when
`sources` uses one (fontconfig, or CoreText on macOS, so `"sans-serif"` names
the desktop's own interface face), otherwise from `sources.dirs` (the bundled
fonts on Android). A path to a font file names that file, its bold the
sibling beside it. `bold` is `""` when the family has no bold file. Returns
whether a regular face was found.
*/
bool resolveUiFace(string family, in FontSources sources, out string regular,
    out string bold) @safe
{
    string italic, boldItalic;
    return resolveUiFace(family, sources, regular, bold, italic, boldItalic);
}

/// ditto, with its italic and bold italic files, each `""` where it has none.
bool resolveUiFace(string family, in FontSources sources, out string regular,
    out string bold, out string italic, out string boldItalic) @trusted
{
    import std.file : exists, isFile;
    import sparkles.raylib_text.font_discovery : fontVariantPaths;

    if (family.exists && family.isFile)
    {
        regular = family;
        fontVariantPaths(regular, bold, italic, boldItalic);
    }
    else if (sources.useSystemFontDb)
    {
        static string styled(string family, string osx, string pattern)
        {
            version (OSX)
                return resolveFamilyList(family ~ osx);
            else
            {
                auto r = fcRun(["fc-match", "-f", "%{file}", family ~ pattern]);
                return r.status == 0 ? r.output.strip.idup : "";
            }
        }
        regular = styled(family, "", "");
        bold = styled(family, " Bold", ":bold");
        italic = styled(family, " Italic", ":italic");
        boldItalic = styled(family, " Bold Italic", ":bold:italic");
        // The nearest a family has is what it answers for a style it lacks.
        if (boldItalic == regular || boldItalic == bold || boldItalic == italic)
            boldItalic = "";
        if (bold == regular)
            bold = "";
        if (italic == regular)
            italic = "";
    }
    else
    {
        regular = resolveFontInDirs(family, sources.dirs);
        if (regular.length)
            fontVariantPaths(regular, bold, italic, boldItalic);
    }
    if (regular.length == 0 || !regular.exists)
    {
        regular = bold = italic = boldItalic = "";
        return false;
    }
    return true;
}

version (RaylibTextTests)
@("raylib_text.font_resolve.resolveUiFace.bundledFamily")
@system unittest
{
    import std.path : baseName;
    import sparkles.test_utils.tmpfs : TmpFS;

    auto tmp = TmpFS.create("sparkles-ui-face-test");
    foreach (f; ["Roboto-Regular.ttf", "Roboto-Bold.ttf", "Roboto-Italic.ttf", "FiraCodeNerdFontMono-Regular.ttf"])
        tmp.writeFileAt(f, "x");
    const sources = FontSources([tmp.dir], useSystemFontDb: false);

    string regular, bold;
    assert(resolveUiFace("Roboto", sources, regular, bold));
    assert(regular.baseName == "Roboto-Regular.ttf" && bold.baseName == "Roboto-Bold.ttf");

    string italic, boldItalic;
    assert(resolveUiFace("Roboto", sources, regular, bold, italic, boldItalic));
    assert(italic.baseName == "Roboto-Italic.ttf" && boldItalic == "");

    assert(!resolveUiFace("Inter", sources, regular, bold), "a family the dirs lack");
    assert(regular == "" && bold == "");

    // A file names itself, whatever the sources; its bold is its sibling.
    const file = tmp.dir ~ "/Roboto-Regular.ttf";
    assert(resolveUiFace(file, FontSources.init, regular, bold));
    assert(regular == file && bold.baseName == "Roboto-Bold.ttf");
}

/**
The faces after the nerd, regular and emoji fallbacks that cover the scripts
those lack (`EAP18`): every regular face in `sources.dirs` — collections
included, member zero — or fontconfig's `monospace` fallback order when the
system database is used. `exclude` (the primary and the faces already
chosen) and bold, italic or oblique styles are left out; order is kept, so
the first face with a glyph draws it.

A caller should map rather than read these: there may be hundreds, and a
face no text reaches should cost no I/O.
*/
string[] scriptFallbackFacePaths(FontSources sources, const(string)[] exclude) @system
{
    import std.algorithm.sorting : sort;
    import std.file : dirEntries, exists, isDir, SpanMode;
    import std.path : baseName, extension;
    import std.string : splitLines, toLower;

    static bool styled(string path)
    {
        const name = path.baseName;
        return name.canFind("Bold") || name.canFind("Italic") || name.canFind("Oblique");
    }
    static bool face(string path)
    {
        const ext = path.extension.toLower;
        return ext == ".ttf" || ext == ".otf" || ext == ".ttc";
    }
    string[] candidates;
    if (!sources.useSystemFontDb)
    {
        foreach (dir; sources.dirs)
        {
            try
            {
                if (!dir.exists || !dir.isDir) continue;
                string[] files;
                foreach (entry; dirEntries(dir, SpanMode.shallow))
                    if (face(entry.name)) files ~= entry.name;
                sort(files);
                candidates ~= files;
            }
            catch (Exception) { /* an unreadable directory adds nothing */ }
        }
    }
    else version (OSX) {}
    else
    {
        auto listed = fcRun(["fc-match", "-f", "%{file}\\n", "monospace", "-s"]);
        if (listed.status == 0)
            foreach (line; listed.output.splitLines)
                candidates ~= line.strip.idup;
    }
    string[] result;
    foreach (path; candidates)
        if (path.length && face(path) && !styled(path) && !exclude.canFind(path) && !result.canFind(path))
            result ~= path;
    return result;
}

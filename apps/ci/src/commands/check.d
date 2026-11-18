/// `ci check` and `ci fix`: the repository's pass/fail checks, and the two
/// that can rewrite what they check (reference links, the spec-evidence
/// backlog).
module commands.check;

import blob_paths : BlobPathReport, BlobRef, BlobResult, BlobStatus, parseBlobRefs, resolveClone;
import cli : FileSelection;
import commands.files : InputFiles, collectInputFiles, detectRepoRoot;
import commands.output : uiWidth;
import core.time : seconds;
import docs_sidebar : checkDocsSidebar;
import one_node : FileCheck;
import dub_deps : inTreePackageNames, subPackageDirectories;
import sparkles.base.expected : andThen, ok;
import sparkles.base.logger : error, info, warning;
import sparkles.base.text.case_text : asciiLower, unicodeLower;
import sparkles.core_cli.args : failRun, ranOk, RunError, RunExpected;
import sparkles.docs.catalog :
    catalogDataPath, checkCatalog, extractSpecFrontMatter, loadCatalog, SpecFrontMatterInfo;
import sparkles.test_runner.attributes : serial;
import sparkles.docs.glossary :
    checkGlossary, frontMatterOwner, glossaryDataPath, glossaryReferences, GlossaryReference,
    loadGlossary;
import sparkles.docs.sidebar : loadDocsConfig, loadSidebar, sidebarDataPath;
import sparkles.ui.components.header : drawHeader, HeaderProps, HeaderStyle;
import spec_evidence :
    backlogHeader, backlogLines, backlogPath, Citation, citationsIn, unresolvedCitations;
import std.algorithm : any, canFind, filter, map, sort, startsWith;
import std.array : array, join;
import std.conv : text, to;
import std.file : exists, readText, remove, write;
import std.path : baseName, buildPath;
import std.process : environment, execute;
import std.regex : regex, matchFirst;
import std.stdio : stderr, stdout, writeln;
import std.string : endsWith, lineSplitter, replace, strip;

struct ReferenceDef
{
    size_t lineIndex;
    string label;
    string url;
}

struct DuplicateGroup
{
    string filePath;
    string canonicalLabel;
    string url;
    ReferenceDef[] defs;
}

private auto refDefRegex() => regex(r"^\[([^\]]+)\]:\s+(https?://\S+)");

/// `dub` has several verbosity flags that affect its diagnostic output
/// (progress messages like "Building...", "Linking...", "Up-to-date...", etc.):
///
///   (default)   — prints all progress messages to stderr
///   --quiet     — suppresses progress, still shows warnings and errors
///   --vquiet    — suppresses everything including warnings (errors still shown)
///
/// Using `dub run --quiet --single <file>` eliminates the need for a heuristic
/// noise filter: on success, only the program's stdout appears in the combined
/// output; on failure, compiler errors are still reported.

/// Runs the detailed commit scope check for a commit message file.
/// This is invoked by the pre-commit commit-msg hook.
/// Returns 0 on success (allow commit), 1 on failure (block).
/// Check the given commit message (file path or "-" / empty for stdin) for
/// detailed scope compliance. Returns 0 on success (allow), 1 on violation (block).
RunExpected!void runCheckCommitScope(string msgSource)
{
    import std.file : readText;
    import std.process : execute;
    import std.regex : regex, matchFirst;
    import std.stdio : stderr;
    import std.string : lineSplitter, strip;

    static immutable badScopes = [
        "wip", "todo", "tmp", "temp", "misc", "various", "update", "updates",
        "changes", "general", "stuff", "fixme", "foo", "bar", "baz", "xxx",
        "test", "tests",
    ];

    static immutable largeBareScopes = [
        "base", "core-cli", "core_cli", "versions", "build-primitives",
        "test-runner", "test-utils", "wired",
    ];

    string content;
    if (msgSource == "-" || msgSource.length == 0)
    {
        // Read from stdin (supports piping the commit message)
        import std.stdio : stdin;
        ubyte[] buf;
        foreach (chunk; stdin.byChunk(4096))
            buf ~= chunk;
        content = cast(string) buf;
    }
    else
    {
        try
        {
            content = readText(msgSource);
        }
        catch (Exception e)
        {
            stderr.writeln("✗ Failed to read commit message file: ", msgSource);
            return failRun("could not read the commit message file " ~ msgSource);
        }
    }

    string subject;
    foreach (rawLine; content.lineSplitter)
    {
        auto line = rawLine.strip;
        if (line.length == 0 || line.startsWith("#"))
            continue;
        subject = line;
        break;
    }

    if (subject.length == 0)
        return ranOk(); // nothing to check

    // Match conventional type(scope)?: or type:
    const subjectRe = regex(`^([a-zA-Z0-9_-]+)(?:\(([^)]*)\))?:\s*`);
    auto m = subject.matchFirst(subjectRe);
    if (m.empty)
        return ranOk(); // not a conventional subject we care about

    string scopeText = m.captures.length > 2 ? m.captures[2].strip : "";
    if (scopeText.length == 0)
        return ranOk(); // no scope present — allowed

    // Check useless scopes
    auto lowered = scopeText.asciiLower;
    if (badScopes.canFind(lowered))
    {
        stderr.writeln("✗ Useless commit scope detected.\n");
        stderr.writeln("  Subject: ", subject);
        stderr.writeln;
        stderr.writeln("Use a descriptive scope that helps `git log` readers locate the change.\n");
        stderr.writeln("Preferred patterns (examples):");
        stderr.writeln("  docs(research/window-system-integration)");
        stderr.writeln("  fix(base.buffer)");
        stderr.writeln("  feat(core-cli.ui.table)");
        stderr.writeln("  feat(core-cli/examples)");
        stderr.writeln("  feat(terminal)            # short is ok for small/cohesive packages");
        stderr.writeln("  config(lychee)");
        stderr.writeln;
        stderr.writeln("See docs/guidelines/AGENTS.md § \"Commit messages\".\n");
        stderr.writeln("Bypass (use sparingly): SKIP=detailed-scope git commit ...");
        stderr.writeln("or:                    git commit --no-verify");
        return failRun("useless commit scope `" ~ scopeText ~ "`");
    }

    // Heuristic for large bare package scopes
    if (largeBareScopes.canFind(scopeText))
    {
        auto diffRes = execute(["git", "diff", "--cached", "--name-only", "--diff-filter=ACMR"]);
        if (diffRes.status != 0)
            return ranOk(); // can't compute suggestion, allow

        auto changed = diffRes.output
            .lineSplitter
            .filter!(l => l.length > 0)
            .array;

        string suggestion = computeDetailedScopeSuggestion(changed);
        if (suggestion.length > 0 && suggestion != scopeText)
        {
            stderr.writeln("✗ Scope could be more specific.\n");
            stderr.writeln("  You wrote: ", subject);
            stderr.writeln("  Staged changes suggest: ", suggestion);
            stderr.writeln;
            stderr.writeln("When a change is localized (one module, one research topic, one subdirectory),");
            stderr.writeln("prefer the detailed form. Bare package scopes are still acceptable for broad");
            stderr.writeln("or cross-cutting commits.\n");
            stderr.writeln("See docs/guidelines/AGENTS.md.\n");
            stderr.writeln("Bypass: SKIP=detailed-scope git commit ...   or   git commit --no-verify");
            return failRun("commit scope `" ~ scopeText ~ "` could be " ~ suggestion);
        }
    }

    return ranOk();
}

/// Given a list of staged paths (from git diff --cached --name-only), returns
/// a suggested more-detailed scope string (e.g. "base.buffer" or
/// "docs(research/foo)") or empty if no good suggestion.
private string computeDetailedScopeSuggestion(string[] changed)
{
    import std.regex : regex, matchFirst;
    import std.string : replace;

    const reResearch   = regex(`^docs/research/([^/]+)`);
    const reGuidelines = regex(`^docs/guidelines/([^/]+)`);
    const rePkgDeep    = regex(`^(libs|apps)/([^/]+)/.*/([^/.]+)\.(d|md)$`);
    const rePkgSrc     = regex(`^(libs|apps)/([^/]+)/src/.*/([^/.]+)\.d$`);
    const rePkgRoot    = regex(`^(libs|apps)/([^/]+)/([^/.]+)\.(d|md)$`);

    foreach (path; changed)
    {
        auto m = path.matchFirst(reResearch);
        if (!m.empty)
            return "docs(research/" ~ m.captures[1] ~ ")";

        m = path.matchFirst(reGuidelines);
        if (!m.empty)
            return "docs(guidelines/" ~ m.captures[1] ~ ")";

        m = path.matchFirst(rePkgDeep);
        if (!m.empty)
        {
            string pkg = m.captures[2].replace("-", "_");
            string child = m.captures[3];
            return pkg ~ "." ~ child;
        }

        m = path.matchFirst(rePkgSrc);
        if (!m.empty)
        {
            string pkg = m.captures[2].replace("-", "_");
            string child = m.captures[3];
            return pkg ~ "." ~ child;
        }

        m = path.matchFirst(rePkgRoot);
        if (!m.empty)
        {
            string pkg = m.captures[2].replace("-", "_");
            string child = m.captures[3];
            return pkg ~ "." ~ child;
        }
    }

    return "";
}

/// `ci check reference-links` and `ci fix reference-links`.
RunExpected!void runReferenceLinksCommand(in FileSelection files, bool fix, bool dryRun = false)
{
    return collectInputFiles(files, InputFiles.markdown, fix ? "ci fix reference-links" : "ci check reference-links")
        .andThen!(mdFiles => runReferenceLinkMode(mdFiles, fix, dryRun));
}

/**
`ci check reference-links` and `ci fix reference-links` as graphs (§5.6,
M10): parts that read the files and find their duplicate groups, and for the
fix each changed file's rewrite, then the report; the fix then writes each
changed file, by rename, as the parts of a second graph. What they print
before the transcripts, and their exits, are `runReferenceLinksCommand`'s.
*/
RunExpected!void runReferenceLinksNodes(in FileSelection files, bool fix, bool dryRun = false)
{
    auto writer = stdout.lockingTextWriter;
    return collectInputFiles(files, InputFiles.markdown, fix ? "ci fix reference-links" : "ci check reference-links")
        .andThen!(mdFiles => referenceLinksOnNodes(mdFiles, fix, dryRun, writer));
}

private RunExpected!void referenceLinksOnNodes(W)(string[] mdFiles, bool fix, bool dryRun, ref W writer)
{
    import one_node : runFileCheckInto, runFileNodesInto;
    import sparkles.build_primitives.task.model : TaskKind;

    auto links = new ReferenceLinks(mdFiles, fix, dryRun);
    const found = runFileCheckInto(links.check, writer);
    if (found.hasError || !fix || dryRun || !links.changed.length)
        return found;
    // Every read is done; each changed file is written whole, by rename.
    return runFileNodesInto("write-reference-links", TaskKind.rewrite, links.changed, (size_t n) {
        writeAtomically(links.changed[n], links.changedTexts[n]);
        return ranOk();
    }, () {
        writeln();
        info(i"{green ✓} Updated $(links.changed.length) file(s).");
        foreach (filePath; links.changed)
            writeln("  ", filePath);
        return links.missing();
    }, writer);
}

/**
`ci check reference-links`, and the reading half of `ci fix
reference-links`, as a check of parts and a report (CIC2), apart from the
graph that runs it: `runReferenceLinksNodes` runs it as a graph of its own,
`ci pipeline` as nodes of its one graph (M12). Its banner and the files not
found are said when it is made; its parts read the files and find their
duplicate groups, and for the fix each changed file's rewrite, which the
report collects in `changed` and `changedTexts`.
*/
final class ReferenceLinks
{

    FileCheck check;       ///
    string[] changed;      /// the fix's files to rewrite, once the report ran
    string[] changedTexts; /// ditto, their new texts
    private int missingFiles;

    ///
    this(string[] mdFiles, bool fix, bool dryRun)
    {
        import sparkles.build_primitives.task.model : TaskKind;

        const title = fix
            ? "Rewriting duplicate markdown reference links"
            : "Checking duplicate markdown reference links";
        title
            .drawHeader(HeaderProps(style: HeaderStyle.banner, width: uiWidth()))
            .writeln("\n");

        string[] existingFiles;
        foreach (filePath; mdFiles)
        {
            if (!filePath.exists)
            {
                error(i"File not found: $(filePath)");
                missingFiles++;
                continue;
            }
            existingFiles ~= filePath;
        }

        const name = fix ? "fix-reference-links" : "check-reference-links";
        const kind = fix ? TaskKind.rewrite : TaskKind.scan;
        auto groupsOf = new DuplicateGroup[][](existingFiles.length);
        auto rewrites = new string[](existingFiles.length);
        check = new FileCheck(name, kind, existingFiles, (size_t n) {
            groupsOf[n] = sortedGroups(duplicateGroupsIn(existingFiles[n]));
            if (fix && groupsOf[n].length)
                rewrites[n] = rewrittenText(existingFiles[n], groupsOf[n]);
            return ranOk();
        }, () {
            DuplicateGroup[] groups;
            foreach (g; groupsOf)
                groups ~= g;
            groups = sortedGroups(groups);
            if (groups.length == 0)
            {
                info(i"{green ✓} No duplicate markdown reference URLs found.");
                return missing();
            }
            printDuplicateGroups(groups);
            if (!fix)
                return failRun(text(groups.length, " duplicate reference group(s)"));
            foreach (n, rewritten; rewrites)
                if (rewritten !is null)
                {
                    changed ~= existingFiles[n];
                    changedTexts ~= rewritten;
                }
            if (dryRun)
            {
                writeln();
                info(i"{green ✓} Would update $(changed.length) file(s) (--dry-run: nothing written).");
                foreach (filePath; changed)
                    writeln("  ", filePath);
            }
            else if (!changed.length)
            {
                writeln();
                info(i"{green ✓} Updated 0 file(s).");
            }
            // The writes, when there are any, report what is missing after them.
            return !dryRun && changed.length ? ranOk() : missing();
        });
    }

    /// A failure counting the files not found, or success.
    RunExpected!void missing() const
        => missingFiles > 0 ? failRun(text(missingFiles, " file(s) not found")) : ranOk();
}

/// `ci check reference-links` over `files` as a check of parts and a
/// report ($(LREF ReferenceLinks)): what `ci pipeline` runs (M12).
RunExpected!(ReferenceLinks) referenceLinksCheck(in FileSelection files)
{
    return collectInputFiles(files, InputFiles.markdown, "ci check reference-links")
        .andThen!(mdFiles => ok!RunError(new ReferenceLinks(mdFiles, false, false)));
}

/// `ci check vcs-urls`.
RunExpected!void runCheckVcsUrlsCommand(in FileSelection files)
{
    return collectInputFiles(files, InputFiles.markdown, "ci check vcs-urls")
        .andThen!(mdFiles => runCheckVcsUrls(mdFiles));
}

/// `ci check vcs-urls` as a graph of scan parts and a report after them
/// (§5.6, M10): what it prints and its exit are `runCheckVcsUrlsCommand`'s.
RunExpected!void runCheckVcsUrlsNodes(in FileSelection files)
{
    import std.stdio : stdout;

    auto writer = stdout.lockingTextWriter;
    return vcsUrlsOnNodes(files, writer);
}

// `runCheckVcsUrlsNodes`, its transcript to `writer`.
private RunExpected!void vcsUrlsOnNodes(W)(in FileSelection files, ref W writer)
{
    import one_node : runFileCheckInto;

    return vcsUrlsCheck(files).andThen!(check => runFileCheckInto(check, writer));
}

/**
`ci check vcs-urls` over `files` as a check of parts and a report (CIC2),
apart from the graph that runs it: `runCheckVcsUrlsNodes` runs it as a
graph of its own, `ci pipeline` as nodes of its one graph (M12). The parts
scan their files at once, each file's findings kept apart, and the report
writes them in the files' order.
*/
RunExpected!FileCheck vcsUrlsCheck(in FileSelection files)
{
    import sparkles.build_primitives.task.model : TaskKind;

    return collectInputFiles(files, InputFiles.markdown, "ci check vcs-urls").andThen!((string[] mdFiles) {
        auto findings = new string[](mdFiles.length);
        auto counts = new int[](mdFiles.length);
        return ok!RunError(new FileCheck("check-vcs-urls", TaskKind.scan, mdFiles, (size_t n) {
            counts[n] = vcsViolationsIn(mdFiles[n], findings[n]);
            return ranOk();
        }, () {
            int totalErrors;
            foreach (n, found; findings)
            {
                stderr.write(found);
                totalErrors += counts[n];
            }
            return vcsReport(totalErrors);
        }));
    });
}

/// `ci check blob-paths`.
RunExpected!void runCheckBlobPathsCommand(in FileSelection files, string cloneRoot)
{
    return collectInputFiles(files, InputFiles.markdown, "ci check blob-paths")
        .andThen!(mdFiles => runCheckBlobPaths(mdFiles, cloneRoot));
}

private RunExpected!void runReferenceLinkMode(string[] mdFiles, bool fix, bool dryRun = false)
{
    const title = fix
        ? "Rewriting duplicate markdown reference links"
        : "Checking duplicate markdown reference links";
    title
        .drawHeader(HeaderProps(style: HeaderStyle.banner, width: uiWidth()))
        .writeln("\n");

    string[] existingFiles;
    int missingFiles = 0;
    foreach (filePath; mdFiles)
    {
        if (!filePath.exists)
        {
            error(i"File not found: $(filePath)");
            missingFiles++;
            continue;
        }
        existingFiles ~= filePath;
    }

    auto duplicateGroups = collectDuplicateGroups(existingFiles);
    if (duplicateGroups.length == 0)
    {
        info(i"{green ✓} No duplicate markdown reference URLs found.");
        return missingFiles > 0 ? failRun(text(missingFiles, " file(s) not found")) : ranOk();
    }

    printDuplicateGroups(duplicateGroups);

    if (!fix)
        return failRun(text(duplicateGroups.length, " duplicate reference group(s)"));

    auto changedFiles = fixDuplicateGroups(existingFiles, duplicateGroups, dryRun);

    writeln();
    if (dryRun)
        info(i"{green ✓} Would update $(changedFiles.length) file(s) (--dry-run: nothing written).");
    else
        info(i"{green ✓} Updated $(changedFiles.length) file(s).");
    foreach (filePath; changedFiles)
        writeln("  ", filePath);

    return missingFiles > 0 ? failRun(text(missingFiles, " file(s) not found")) : ranOk();
}

private RunExpected!void runCheckVcsUrls(string[] files)
{
    int totalErrors = 0;
    foreach (filePath; files)
    {
        string found;
        totalErrors += vcsViolationsIn(filePath, found);
        stderr.write(found);
    }
    return vcsReport(totalErrors);
}

// The unpinned GitHub URLs of one file, each reported in `found` as standard
// error shows it; safe to call from several threads at once.
private int vcsViolationsIn(string filePath, out string found)
{
    import std.array : appender;
    import std.format : formattedWrite;

    auto o = appender!string;
    scope (exit)
        found = o[];
    import std.file : readText;
    import std.regex : regex, matchAll, matchFirst;
    import std.string : lineSplitter;
    import std.algorithm : canFind;

    // The github blob/tree path is optional: a directory link like
    // `github.com/o/r/tree/main` (a moving branch ref, no trailing file path)
    // must still be caught, so the ref group stands alone and `(?:/…)?` wraps
    // the path. Capture indices are unchanged (the wrapper is non-capturing).
    // Compiled once per thread: a run scans every Markdown file.
    import std.regex : Regex;

    static Regex!char urlRe, shaRe;
    if (urlRe.empty)
    {
        urlRe = regex(`https?://(?:raw\.githubusercontent\.com/([^/]+)/([^/]+)/([^/]+)/([^#\s"'()\]]*)|(?:www\.)?github\.com/([^/]+)/([^/]+)/(blob|tree)/([^/#\s"'()\]]+)(?:/([^#\s"'()\]]*))?)`);
        shaRe = regex(`^[0-9a-fA-F]{40}$`);
    }
    int totalErrors = 0;
    {
        string content;
        try
        {
            content = readText(filePath);
        }
        catch (Exception e)
        {
            // A file we cannot read (e.g. invalid UTF-8) cannot be scanned for
            // unpinned URLs. Surface it and fail rather than silently passing —
            // a silent skip would defeat the guarantee this check exists for.
            o.formattedWrite!"✗ %s: could not read file to check URLs (%s)\n"(filePath, e.msg);
            return 1;
        }

        size_t lineNum = 1;
        foreach (line; content.lineSplitter)
        {
            foreach (m; line.matchAll(urlRe))
            {
                string rText;
                if (m.captures[3].length > 0)
                    rText = m.captures[3].idup;
                else if (m.captures[8].length > 0)
                    rText = m.captures[8].idup;
                else
                    continue;

                // Allow placeholders or variables
                if (rText.canFind('$') || rText.canFind('%'))
                    continue;

                if (matchFirst(rText, shaRe).empty)
                {
                    o.formattedWrite!"✗ %s:%d: URL refers to branch/tag '%s' instead of a specific commit SHA:\n"(
                        filePath, lineNum, rText);
                    o.formattedWrite!"  %s\n\n"(m.hit);
                    totalErrors++;
                }
            }
            lineNum++;
        }
    }
    return totalErrors;
}

// The check's verdict over `totalErrors` unpinned URLs.
private RunExpected!void vcsReport(int totalErrors)
{
    if (totalErrors > 0)
    {
        stderr.writefln("Found %d non-conforming GitHub URL(s).", totalErrors);
        stderr.writeln("Please pin all code/file reference URLs to a specific 40-character commit SHA.");
        return failRun(text(totalErrors, " unpinned GitHub URL(s)"));
    }

    info(i"{green ✓} All checked GitHub URLs refer to specific commit SHAs.");
    return ranOk();
}

/++
Index the clones under `root`: every directory containing a `.git` becomes a
lookup entry, keyed both by its own name and by `<parent>/<name>`.

Two keys because the `$REPOS` convention buckets by language or organisation
rather than by owner — `typescript/floating-ui` holds `floating-ui/floating-ui`,
while `typescript/radix-ui/primitives` holds `radix-ui/primitives`. The bare
name resolves the first shape and the qualified one disambiguates the second,
which is exactly the precedence `resolveClone` applies.

The walk stops at `maxDepth` and does not descend into a repository, so a
vendored submodule cannot shadow its parent.
+/
private string[string] indexClones(string root, int maxDepth = 3)
{
    import std.file : dirEntries, exists, isDir, SpanMode;
    import std.path : baseName, buildPath, dirName;

    string[string] index;

    void walk(string dir, int depth)
    {
        if (depth > maxDepth)
            return;
        foreach (entry; dirEntries(dir, SpanMode.shallow))
        {
            if (!entry.isDir)
                continue;
            if (buildPath(entry.name, ".git").exists)
            {
                const name = entry.name.baseName;
                const parent = entry.name.dirName.baseName;
                index[name] = entry.name;
                index[parent ~ "/" ~ name] = entry.name;
                continue; // a clone's contents are not more clones
            }
            walk(entry.name, depth + 1);
        }
    }

    try
        walk(root, 0);
    catch (Exception e)
        warning(i"Could not fully scan clone root $(root): $(e.msg)");

    return index;
}

/++
Ask one clone about many objects in a single `git` invocation.

`git cat-file --batch-check` reads revspecs on stdin and writes one line per
input, in order: `<oid> <type> <size>` when the object resolves, `<spec> missing`
when it does not. One spawn therefore answers a whole document's worth of
citations — the difference between a check that runs in seconds and one that
takes half an hour, since a per-citation `git` costs ~200 ms and a real docs
tree carries thousands.

Input is chunked because both pipes are drained sequentially: writing every
revspec before reading any output would deadlock once the replies outgrow the
pipe buffer. `chunk` keeps a batch's output far below it.

Returns one `bool` per input spec, in order.
+/
private bool[] batchObjectsExist(string cloneDir, in string[] specs, size_t chunk = 256)
{
    import std.algorithm : endsWith;
    import std.process : Config, pipeProcess, Redirect, wait;
    import std.string : lineSplitter, strip;
    import sparkles.build_primitives.git_env : gitChildEnvironment;

    // The clone is named, so no `GIT_DIR` a hook exported may redirect it.
    const env = gitChildEnvironment();
    bool[] found;
    found.reserve(specs.length);

    for (size_t start = 0; start < specs.length; start += chunk)
    {
        const end = start + chunk < specs.length ? start + chunk : specs.length;
        auto slice = specs[start .. end];

        auto pipes = pipeProcess(
            ["git", "-C", cloneDir, "cat-file", "--batch-check"],
            Redirect.stdin | Redirect.stdout | Redirect.stderrToStdout, env, Config.newEnv);

        foreach (spec; slice)
            pipes.stdin.writeln(spec);
        pipes.stdin.flush();
        pipes.stdin.close();

        size_t seen;
        foreach (line; pipes.stdout.byLine)
        {
            // "<oid> <type> <size>" resolved; "<spec> missing" (or
            // "... ambiguous") did not.
            const text = line.idup.strip;
            if (text.length == 0)
                continue;
            found ~= !(text.endsWith(" missing") || text.endsWith(" ambiguous"));
            seen++;
        }
        wait(pipes.pid);

        // A short reply would silently shift every later verdict onto the wrong
        // citation, so pad rather than misattribute.
        while (seen++ < slice.length)
            found ~= false;
    }
    return found;
}

/++
Check that every SHA-pinned blob citation names a path present at that commit.

Complements `ci check vcs-urls`, which proves only that a citation carries a
commit SHA rather than a moving ref. See `blob_paths` for why this is a local
check and why an unclonable repository is reported rather than failed.
+/
private RunExpected!void runCheckBlobPaths(string[] files, string cloneRoot)
{
    return blobPathsWith(files, cloneRoot, (string[] dirs, BlobRef[][] groups, ref BlobPathReport report,
        RunExpected!void delegate() finish) {
        foreach (n, dir; dirs)
        {
            auto r = checkClone(dir, groups[n]);
            report.add(r);
        }
        return finish();
    });
}

/**
`ci check blob-paths` as a graph (§5.6, M10): parts that query their clones
at once, a batched `git` query per clone and revision group, and the report,
which merges them in the clones' order; its transcript goes to `writer`.
What it prints and its exit are `runCheckBlobPathsCommand`'s.
*/
RunExpected!void runCheckBlobPathsNodes(in FileSelection files, string cloneRoot)
{
    auto writer = stdout.lockingTextWriter;
    return collectInputFiles(files, InputFiles.markdown, "ci check blob-paths")
        .andThen!(mdFiles => blobPathsOnNodes(mdFiles, cloneRoot, writer));
}

private RunExpected!void blobPathsOnNodes(W)(string[] files, string cloneRoot, ref W writer)
{
    import one_node : runFileNodesInto;
    import sparkles.build_primitives.task.model : TaskKind;

    return blobPathsWith(files, cloneRoot, (string[] dirs, BlobRef[][] groups, ref BlobPathReport report,
        RunExpected!void delegate() finish) {
        auto results = new CloneResult[](dirs.length);
        auto merged = &report;
        return runFileNodesInto("check-blob-paths", TaskKind.scan, dirs, (size_t n) {
            results[n] = checkClone(dirs[n], groups[n]);
            return ranOk();
        }, () {
            foreach (ref r; results)
                add(*merged, r);
            return finish();
        }, writer);
    });
}

// What one clone says of its citations.
private struct CloneResult
{
    BlobResult[] unchecked, failures;
    size_t okCount;
}

private void add(ref BlobPathReport report, ref CloneResult r)
{
    report.unchecked ~= r.unchecked;
    report.failures ~= r.failures;
    report.okCount += r.okCount;
}

// The check up to its clones' queries, which `query` runs over each clone's
// group in the clones' order, and then `finish`, which reports.
private RunExpected!void blobPathsWith(string[] files, string cloneRoot,
    scope RunExpected!void delegate(string[], BlobRef[][], ref BlobPathReport, RunExpected!void delegate()) query)
{
    import std.array : array;
    import std.algorithm : map, sort, uniq;
    import std.file : exists, isDir, readText;
    import std.process : environment;
    import std.stdio : stderr;

    const root = cloneRoot.length ? cloneRoot : environment.get("REPOS", "");
    if (root.length == 0)
    {
        stderr.writeln("✗ No clone root: pass --clone-root DIR or set REPOS.");
        stderr.writeln("  This check reads the upstream clones the citations were written from;");
        stderr.writeln("  without them there is nothing to verify against.");
        return failRun("no clone root: pass --clone-root DIR or set REPOS");
    }
    if (!root.exists || !root.isDir)
    {
        stderr.writefln("✗ Clone root is not a directory: %s", root);
        return failRun("clone root is not a directory: " ~ root);
    }

    "Checking pinned blob citations"
        .drawHeader(HeaderProps(style: HeaderStyle.banner, width: uiWidth()))
        .writeln("\n");

    const index = indexClones(root);
    info(i"Indexed $(index.length / 2) clone(s) under $(root)");

    BlobRef[] refs;
    foreach (filePath; files)
    {
        try
            refs ~= parseBlobRefs(filePath.readText, filePath);
        catch (Exception e)
        {
            // Unreadable input is a failure, not a skip: staying silent here
            // would report a clean run over a file nobody looked at.
            stderr.writefln("✗ %s: could not read file (%s)", filePath, e.msg);
            return failRun(filePath ~ ": could not read file");
        }
    }

    // Deduplicate to distinct (clone, sha, path) work, then group by
    // (clone, sha) so one `git` invocation answers a whole group.
    BlobPathReport report;
    BlobRef[][string] byClone; // clone dir -> its citations, deduplicated
    bool[string] seen;
    foreach (r; refs)
    {
        const dir = resolveClone(index, r);
        const key = (dir is null ? r.slug : dir) ~ "\0" ~ r.revSpec;
        if (key in seen)
            continue;
        seen[key] = true;

        if (dir is null)
            report.unchecked ~= BlobResult(r, BlobStatus.noClone);
        else
            byClone[dir] ~= r;
    }
    report.uniqueCount = seen.length;

    // The clones in order, so the parts and the failures' order are the same
    // in every run.
    string[] dirs = byClone.keys.sort.release;
    BlobRef[][] groups;
    foreach (dir; dirs)
        groups ~= byClone[dir];
    return query(dirs, groups, report, () => blobReport(refs.length, report));
}

// The batched `git` queries of one clone's citations; safe to call from
// several threads at once.
private CloneResult checkClone(string dir, BlobRef[] group)
{
    CloneResult report;
    {
        // Ask about each distinct commit alongside the paths, so a shallow or
        // stale clone is reported as unchecked rather than accused of carrying
        // a broken citation.
        bool[string] commitKnown;
        string[] commitSpecs;
        foreach (r; group)
            if (r.sha !in commitKnown)
            {
                commitKnown[r.sha] = false;
                commitSpecs ~= r.sha ~ "^{commit}";
            }
        auto commitFound = batchObjectsExist(dir, commitSpecs);
        foreach (i, spec; commitSpecs)
            commitKnown[spec[0 .. 40]] = i < commitFound.length && commitFound[i];

        auto resolvable = group.filter!(r => commitKnown[r.sha]).array;
        foreach (r; group)
            if (!commitKnown[r.sha])
                report.unchecked ~= BlobResult(r, BlobStatus.noRevision, dir);

        auto pathFound = batchObjectsExist(dir, resolvable.map!(r => r.revSpec).array);
        foreach (i, r; resolvable)
        {
            if (i < pathFound.length && pathFound[i])
                report.okCount++;
            else
                report.failures ~= BlobResult(r, BlobStatus.missingPath, dir);
        }
    }
    return report;
}

// The check's verdict over `citations` citations and their `report`.
private RunExpected!void blobReport(size_t citations, ref BlobPathReport report)
{
    import std.algorithm : map, sort, uniq;

    info(i"$(citations) citation(s), $(report.uniqueCount) distinct (repo, sha, path) triple(s)");

    if (report.unchecked.length != 0)
    {
        auto missingRepos = report.unchecked
            .map!(u => u.status == BlobStatus.noRevision
                ? u.ref_.slug ~ " (revision not in clone)"
                : u.ref_.slug)
            .array
            .sort
            .uniq
            .array;
        // Header and list share one stream: `warning` goes to stderr, so a
        // stdout list would detach from its heading whenever the two are
        // redirected separately.
        warning(i"$(report.unchecked.length) citation(s) unverified — no local clone at that revision:");
        foreach (name; missingRepos)
            stderr.writefln("  %s", name);
        stderr.writeln;
    }

    if (!report.ok)
    {
        stderr.writefln("✗ %d citation(s) name a path that does not exist at the pinned commit:",
            report.failures.length);
        stderr.writeln;
        foreach (f; report.failures)
        {
            stderr.writefln("  %s:%d", f.ref_.file, f.ref_.line);
            stderr.writefln("    %s", f.ref_.url);
            stderr.writefln("    %s is not at %s in %s",
                f.ref_.path, f.ref_.sha[0 .. 12], f.cloneDir);
            stderr.writeln;
        }
        stderr.writeln("These 404 upstream. ci check vcs-urls cannot catch them: it "
            ~ "verifies the ref, not the path.");
        return failRun("SHA-pinned citation(s) name paths that do not exist");
    }

    info(i"{green ✓} All $(report.okCount) verifiable blob citation(s) resolve at their pinned commit.");
    // §5.6: a citation with no clone or revision to check it is missing
    // evidence, which degrades the node; a path that is not there fails it.
    if (report.unchecked.length)
    {
        import one_node : degradedRun;
        import sparkles.build_primitives.task.model : DegradedReason;

        return degradedRun(DegradedReason.evidenceMissing);
    }
    return ranOk();
}

/// Verify the VitePress sidebar is consistent with published docs pages
/// (pages → sidebar and sidebar → pages). Invoked by the pre-commit
/// `check-docs-sidebar` hook. Returns 0 when both directions are clean, 1
/// when pages are missing from the sidebar or sidebar links are dangling.

/++
`ci check adhoc-sdl`: no D source matches SDL text by hand (`sdl_audit`).

Whole-tree, like `ci check spec-evidence`: every tracked D source is read. A hit
the allowlist does not name fails, and so does an allowlist entry that names
no hit any more, so the list only shrinks.
+/
RunExpected!void runCheckAdHocSdl()
{
    import std.file : exists, readText;
    import std.path : buildPath, extension;
    import std.string : splitLines;
    import sdl_audit : AdHocSdlHit, auditSource, parseAllowlist;

    const repoRoot = detectRepoRoot();
    const listed = execute(["git", "-C", repoRoot, "ls-files", "--", "*.d"]);
    if (listed.status != 0)
    return failRun("Failed to enumerate D sources with git ls-files");

    const allowlistPath = buildPath(repoRoot, "apps", "ci", "sdl-audit-allowlist.txt");
    size_t badLine;
    const allowed = allowlistPath.exists ? parseAllowlist(allowlistPath.readText, badLine) : null;
    if (badLine)
    return failRun(text(i"$(allowlistPath):$(badLine): expected `path | literal | reason`"));
    auto used = new bool[allowed.length];

    AdHocSdlHit[] unlisted;
    size_t files;
    foreach (rel; splitLines(listed.output))
    {
        const path = rel.strip;
        if (path.extension != ".d" || !buildPath(repoRoot, path).exists)
            continue;
        files++;
        foreach (hit; auditSource(path, readText(buildPath(repoRoot, path))))
        {
            bool found;
            foreach (i, entry; allowed)
                if (entry.path == hit.path && entry.literal == hit.literal.strip)
                    found = used[i] = true;
            if (!found)
                unlisted ~= hit;
        }
    }

    foreach (hit; unlisted)
        error(i"$(hit.path):$(hit.line): `$(hit.call)` matches SDL text `$(hit.literal)`; use sparkles.wired.sdl or the dub.sdl schema, or allowlist it with a reason");
    size_t stale;
    foreach (i, entry; allowed)
        if (!used[i])
        {
            error(i"$(allowlistPath): `$(entry.path) | $(entry.literal)` matches nothing; delete it");
            stale++;
        }
    if (unlisted.length || stale)
        return failRun(text(unlisted.length + stale, " ad-hoc SDL match(es) or stale allowlist entries"));
    info(i"✓ No ad-hoc SDL: $(files) D sources checked, $(allowed.length) allowlisted matches reviewed.");
    return ranOk();
}

/++
`ci check opaque-recipes`: the recipe entries no input set can hold
(`opaque_recipes`), on every host the repository builds on.

Each is reported with what to write instead. One the allowlist does not name
fails, and so does an allowlist entry that names none any more, so a new
opaque entry is a reviewed decision and the list only shrinks.
+/
RunExpected!void runCheckOpaqueRecipes()
{
    import std.file : exists, readText;
    import std.path : buildPath;
    import opaque_recipes : opaqueEntries, repositoryHosts;
    import sdl_audit : parseAllowlist;
    import sparkles.build_primitives.workspace.discovery : readWorkspaceAt;

    const repoRoot = detectRepoRoot();
    auto workspace = readWorkspaceAt(repoRoot);
    if (workspace.hasError)
    {
        const detail = workspace.error.detail;
        return failRun(text(i"cannot read the workspace: $(detail)"));
    }

    const allowlistPath = buildPath(repoRoot, "apps", "ci", "opaque-recipe-allowlist.txt");
    size_t badLine;
    const allowed = allowlistPath.exists ? parseAllowlist(allowlistPath.readText, badLine) : null;
    if (badLine)
    return failRun(text(i"$(allowlistPath):$(badLine): expected `recipe | entry | reason`"));
    auto used = new bool[allowed.length];

    const entries = opaqueEntries(workspace.value.rootName, workspace.value.recipes, repositoryHosts);
    size_t unlisted;
    foreach (ref e; entries)
    {
        bool found;
        foreach (i, a; allowed)
            if (a.path == e.recipe && a.literal == e.entry)
                found = used[i] = true;
        const line = e.diagnostic;
        if (found)
            info(i"$(line) (allowlisted)");
        else
        {
            error(i"$(line) Allowlist it with a reason only if it cannot go.");
            unlisted++;
        }
    }
    size_t stale;
    foreach (i, a; allowed)
        if (!used[i])
        {
            const recipe = a.path, entry = a.literal;
            error(i"$(allowlistPath): `$(recipe) | $(entry)` matches nothing; delete it");
            stale++;
        }
    if (unlisted || stale)
        return failRun(text(unlisted + stale, " opaque recipe entr(ies) or stale allowlist entries"));
    info(i"✓ Opaque recipe entries: $(entries.length) found, each allowlisted with a reason.");
    return ranOk();
}

/// `git ls-files <args>` in `repoRoot`. A `root` a caller named (a
/// fixture's) is that repository whatever git exported (`runGit`); without
/// one, the check means the repository it runs in, the one a hook's git
/// names, and inherits git's variables.
private auto lsFiles(string root, string repoRoot, string[] args)
{
    import sparkles.build_primitives.git_env : runGit;

    return root.length ? runGit(["ls-files"] ~ args, repoRoot) : execute(["git", "-C", repoRoot, "ls-files"] ~ args);
}

/++
`ci check spec-evidence`: every symbol a spec's evidence column cites must exist.

Whole-tree, like `ci check sidebar`: a requirement's traceability claim is
not a property of the diff that touched it, and the rows that rot are precisely
the ones nobody is editing. A citation that resolves nowhere fails the check,
and so do a line in the backlog and a tracked file that cannot be read.
The tree is the repository at `root`, else the current directory's.
+/
RunExpected!void runCheckSpecEvidence(bool updateBacklog, bool dryRun = false, string root = null)
{
    import std.array : split;
    import std.file : exists, read, readText;
    import std.path : buildPath, extension;

    const repoRoot = root.length ? root : detectRepoRoot();

    const specs = lsFiles(root, repoRoot, ["-z", "--", "docs/specs"]);
    if (specs.status != 0)
        return failRun("Failed to enumerate spec files with git ls-files");

    const srcList = lsFiles(root, repoRoot, ["-z"]);
    if (srcList.status != 0)
        return failRun("Failed to enumerate the tracked files with git ls-files");

    // Reads the tracked `path`: what stopped it, or null. A file deleted in
    // the working tree is not there to be read; any other that cannot be read
    // fails the check, which cannot vouch for what it did not see.
    string tracked(string path, scope void delegate(string full) reader)
    {
        import core.stdc.errno : ENOENT;
        import std.file : FileException, isSymlink;

        const full = buildPath(repoRoot, path);
        try
            reader(full);
        catch (Exception e)
        {
            try
                cast(void) isSymlink(full);
            catch (FileException gone)
            {
                if (gone.errno == ENOENT)
                    return null;
            }
            return text(path, ": ", e.msg);
        }
        return null;
    }
    string[] unreadable;

    // Paths resolve against every tracked file; identifiers only against the
    // code of D sources, and what a Nix file a row names binds.
    string[] paths;
    string[string] sources;
    foreach (path; srcList.output.split('\0'))
    {
        if (path.length == 0)
            continue;
        paths ~= path;
        if (path.extension != ".d" && path.extension != ".nix")
            continue;
        if (auto problem = tracked(path, (full) { sources[path] = (() @trusted => cast(string) read(full))(); }))
            unreadable ~= problem;
    }

    Citation[] cites;
    string[] malformed; // rows whose evidence cannot be told
    size_t files;
    foreach (path; specs.output.split('\0'))
    {
        if (path.length == 0 || path.extension != ".md")
            continue;
        ++files;
        if (auto problem = tracked(path, (full) { cites ~= citationsIn(path, readText(full), &malformed); }))
            unreadable ~= problem;
    }

    if (unreadable.length)
    {
        foreach (problem; unreadable)
            error(i"Cannot read $(problem)");
        return failRun(text(unreadable.length, " tracked file(s) could not be read"));
    }

    const bad = unresolvedCitations(cites, sources, paths);
    const backlogFile = buildPath(repoRoot, backlogPath);
    const listed = backlogLines(backlogFile.exists ? readText(backlogFile) : "");

    if (updateBacklog)
    {
        // Emptied, never extended: the list may only shrink, and it is empty.
        if (dryRun)
        {
            info(i"✓ Would empty $(backlogPath) (--dry-run: nothing written): $(listed.length) line(s) to drop; $(bad.length) unresolved citation(s) of $(cites.length) in $(files) spec files.");
            return ranOk();
        }
        writeAtomically(backlogFile, backlogHeader);
        info(i"✓ Emptied $(backlogPath): $(listed.length) line(s) dropped; $(bad.length) unresolved citation(s) of $(cites.length) in $(files) spec files.");
        return ranOk();
    }

    foreach (ref u; bad)
        error(i"$(u.cite.file):$(u.cite.line): $(u.cite.id) cites `$(u.cite.token)` — no `$(u.name)` anywhere in the tree");
    foreach (line; listed)
        error(i"$(backlogPath): `$(line)` — the backlog is empty and may only shrink: resolve the citation and delete the line");

    // Either fails the check, alone or with the other.
    if (bad.length)
        error(i"✗ $(bad.length) unresolved citation(s) of $(cites.length) in $(files) spec files — an evidence column that names nothing turns the delivery gate into decoration.");
    foreach (row; malformed)
        error(i"$(row): a `|` inside a cell is written `\\|`");
    if (bad.length || listed.length || malformed.length)
        return failRun(text(bad.length, " unresolved citation(s), ", listed.length, " backlog line(s), ",
            malformed.length, " malformed row(s)"));

    info(i"✓ Spec evidence resolves: all $(cites.length) cited symbols across $(files) spec files name something in the tree.");
    return ranOk();
}

/++
`ci check glossary`: the glossary data is well formed, and every docs link into
it names an entry (`sparkles.docs.glossary.checkGlossary`).

Whole-tree, like `ci check sidebar`: deleting an entry breaks pages the
change never touched. The tree is the repository at `root`, else the current
directory's.
+/
RunExpected!void runCheckGlossary(string root = null)
{
    const repoRoot = root.length ? root : detectRepoRoot();

    auto entries = loadGlossary(repoRoot);
    if (entries.hasError)
    return failRun(text(i"Could not read the glossary $(glossaryDataPath): $(entries.error)"));

    const listed = lsFiles(root, repoRoot, ["--", "docs"]);
    if (listed.status != 0)
    return failRun("Failed to enumerate docs files with git ls-files");

    GlossaryReference[] refs;
    // A draft specification may own terms before its package exists, so an
    // owner declared in a spec page's front matter counts as known.
    string[] owners = inTreePackageNames(repoRoot);
    size_t files;
    foreach (path; listed.output.lineSplitter.filter!(l => l.endsWith(".md")))
    {
        const full = repoRoot.buildPath(path);
        if (!full.exists) // deleted in the working tree, not yet staged
            continue;
        const markdown = full.readText;
        refs ~= glossaryReferences(path.idup, markdown);
        if (path.startsWith("docs/specs/"))
            if (const owner = frontMatterOwner(markdown))
                if (!owners.canFind(owner))
                    owners ~= owner.idup;
        ++files;
    }

    const report = checkGlossary(entries.value, owners, refs);
    foreach (id; report.unused)
        info(i"Glossary entry $(id) is not linked from any docs page.");

    if (!report.ok)
    {
        foreach (e; report.errors)
            error(i"✗ $(e)");
        return failRun(text(i"$(report.errors.length) glossary problem(s); see docs/guidelines/spec-prose.md#link-terms-to-the-glossary."));
    }

    info(i"✓ Glossary is consistent: $(entries.value.length) entries, $(refs.length) links from $(files) docs pages.");
    return ranOk();
}

/++
`ci check catalog`: `docs/.vitepress/catalog.json` is complete against `dub.sdl`,
`docs/specs/`, and `docs/research/`, its relationship graph resolves, and spec
front matter agrees with the catalog (`sparkles.docs.catalog.checkCatalog`).
+/
RunExpected!void runCheckCatalog()
{
    import std.path : baseName;
    import std.string : indexOf, lastIndexOf;

    const repoRoot = detectRepoRoot();

    auto entries = loadCatalog(repoRoot);
    if (entries.hasError)
        return failRun(text(i"Could not read $(catalogDataPath): $(entries.error.reason)"));

    string[] packageIds;
    foreach (dir; subPackageDirectories(repoRoot))
    {
        const prefix = dir.startsWith("apps/") ? "apps/" : "libs/";
        const id = prefix ~ dir.baseName;
        if (!packageIds.canFind(id))
            packageIds ~= id;
    }

    const listed = execute(["git", "-C", repoRoot, "ls-files", "--", "docs"]);
    if (listed.status != 0)
        return failRun("Failed to enumerate docs files with git ls-files");

    string[] specDirs;
    string[] researchDirs;
    string[] publishedRoutes = ["/"];
    SpecFrontMatterInfo[string] specFrontMatters;
    bool[string] hasSpecFile;

    foreach (rawPath; listed.output.lineSplitter)
    {
        const path = rawPath.idup;
        if (!repoRoot.buildPath(path).exists)
            continue;

        if (path.startsWith("docs/public/"))
        {
            const pubRel = path["docs/public".length .. $];
            const slash = pubRel.lastIndexOf('/');
            if (slash > 0)
            {
                const dirRoute = pubRel[0 .. slash + 1];
                if (!publishedRoutes.canFind(dirRoute))
                    publishedRoutes ~= dirRoute;
            }
            continue;
        }

        if (!path.endsWith(".md"))
            continue;

        auto rel = path["docs".length .. $]; // starts with '/'
        if (rel.endsWith("/index.md"))
            rel = rel[0 .. $ - "index.md".length];
        else
            rel = rel[0 .. $ - ".md".length];
        if (!publishedRoutes.canFind(rel))
            publishedRoutes ~= rel;

        if (path.startsWith("docs/specs/"))
        {
            const rest = path["docs/specs/".length .. $];
            const slash = rest.indexOf('/');
            if (slash > 0)
            {
                const dirName = rest[0 .. slash];
                if (!specDirs.canFind(dirName))
                    specDirs ~= dirName;
                const sub = rest[slash + 1 .. $];
                const id = "specs/" ~ dirName;
                if (sub == "SPEC.md" || (sub == "index.md" && id !in hasSpecFile))
                {
                    if (sub == "SPEC.md")
                        hasSpecFile[id] = true;
                    const fm = extractSpecFrontMatter(repoRoot.buildPath(path).readText);
                    if (fm.status.length > 0 || fm.owner.length > 0 || fm.supersededBy.length > 0)
                        specFrontMatters[id] = fm;
                }
            }
        }
        else if (path.startsWith("docs/research/"))
        {
            const rest = path["docs/research/".length .. $];
            const slash = rest.indexOf('/');
            if (slash > 0)
            {
                const dirName = rest[0 .. slash];
                if (!researchDirs.canFind(dirName))
                    researchDirs ~= dirName;
            }
        }
    }

    const report = checkCatalog(
        entries.value,
        packageIds,
        specDirs,
        researchDirs,
        publishedRoutes,
        specFrontMatters,
    );
    if (!report.ok)
    {
        foreach (e; report.errors)
            error(i"✗ $(e)");
        return failRun(text(i"$(report.errors.length) catalog problem(s); see docs/specs/docs/catalog.md."));
    }

    info(i"✓ Catalog is consistent: $(entries.value.length) entries ($(packageIds.length) packages, $(specDirs.length) specs, $(researchDirs.length) research).");
    return ranOk();
}

/// TC23's gate; see `derivation_pin.checkToolchainCached`.
RunExpected!void runCheckPinCache()
{
    version (Posix)
    {
        import derivation_pin : checkToolchainCached;

        auto checked = checkToolchainCached(environment.get("CACHIX_CACHE", "sparkles"));
        if (!checked.hasError)
            return ranOk();
        return failRun(checked.error);
    }
    else
    return failRun("ci check pin-cache needs a POSIX host");
}

/// `ci check credits`: the credits document against the build inputs (`credits`),
/// in the repository at `root`, else the current directory's.
RunExpected!void runCheckCredits(string root = null)
{
    import credits : checkCredits, creditsDir, partsDir;
    import std.file : dirEntries, isFile, SpanMode;
    import std.path : stripExtension;
    import std.stdio : stderr;

    const repoRoot = root.length ? root : detectRepoRoot();
    string readOrNull(string rel) @safe
    {
        const path = buildPath(repoRoot, rel);
        if (!path.exists)
            return null;
        // An empty file is read, not missing: `readText` gives it as null.
        const text_ = readText(path);
        return text_ is null ? "" : text_;
    }

    string[string] parts;
    const partsPath = buildPath(repoRoot, partsDir);
    if (partsPath.exists)
        foreach (e; dirEntries(partsPath, "*.md", SpanMode.shallow))
            parts[e.name.baseName.stripExtension] = readText(e.name);

    string[string] pages;
    foreach (e; dirEntries(buildPath(repoRoot, creditsDir), "*.md", SpanMode.shallow))
        pages[e.name.baseName.stripExtension] = readText(e.name);

    const report = checkCredits(&readOrNull, parts, pages);
    if (report.ok)
    {
        info(i"{green ✓} Credits are complete: $(report.partCount) parts cover the $(report.tokenCount) components the build inputs name, and every page includes exactly its own parts.");
        return ranOk();
    }

    void section(string title, in string[] lines)
    {
        if (!lines.length)
            return;
        stderr.writefln("✗ %s (%d):", title, lines.length);
        foreach (line; lines)
            stderr.writefln("  %s", line);
        stderr.writeln;
    }

    section("Malformed inputs or parts", report.problems);
    section("Shipped, and credited by no part — add docs/credits/parts/<id>.md naming it in `Ships as`",
        report.uncredited
            .map!(s => s.token ~ "  (" ~ (s.app.length ? s.app ~ ", " : "") ~ "from " ~ s.origin ~ ")")
            .array);
    section("Parts that name nothing the build ships — remove the part or fix its `Ships as`",
        report.unshipped.map!(s => partsDir ~ "/" ~ s ~ ".md").array);
    section("Pages that include the wrong parts", report.pageErrors);
    return failRun("the credits do not match the build inputs");
}

/// `ci check sidebar`: every published docs page is linked from the sidebar,
/// and every sidebar link names one, in the repository at `root`, else the
/// current directory's.
RunExpected!void runCheckDocsSidebar(string root = null)
{
    import std.stdio : stderr;

    const repoRoot = root.length ? root : detectRepoRoot();

    // The sidebar tree and srcExclude list are data files `config.mts` imports;
    // see sparkles.docs.sidebar. A malformed or missing file is a hard error — never an
    // empty link set that would flag every page as unlinked.
    auto sidebar = loadSidebar(repoRoot);
    if (sidebar.hasError)
    return failRun(text(i"Could not read the docs sidebar: $(sidebar.error)"));

    auto docsConfig = loadDocsConfig(repoRoot);
    if (docsConfig.hasError)
    return failRun(text(i"Could not read the docs config: $(docsConfig.error)"));

    // Tracked docs markdown only (excludes untracked WIP and docs/public assets).
    const result = lsFiles(root, repoRoot, ["--", "docs"]);
    if (result.status != 0)
    return failRun("Failed to enumerate docs files with git ls-files");

    auto mdFiles = result.output
        .lineSplitter
        .filter!(line => line.length != 0)
        .filter!(line => line.endsWith(".md"))
        .map!(line => line.idup)
        .array;

    const report = checkDocsSidebar(sidebar.value, docsConfig.value.srcExclude, mdFiles);
    if (report.ok)
    {
        info(i"{green ✓} Docs sidebar is consistent: every published page is linked, and every sidebar link resolves ($(mdFiles.length) markdown files checked).");
        return ranOk();
    }

    if (report.unlinkedPages.length != 0)
    {
        stderr.writefln(
            "✗ %d docs page(s) are not linked from the VitePress sidebar in %s:",
            report.unlinkedPages.length,
            sidebarDataPath,
        );
        stderr.writeln;
        foreach (path; report.unlinkedPages)
            stderr.writefln("  %s", path);
        stderr.writeln;
        stderr.writeln(
            "Add each page to the sidebar tree (or exclude it via srcExclude in "
            ~ "docs/.vitepress/docs-config.json if it must not be published). The "
            ~ "home page docs/index.md is always considered linked.",
        );
        if (report.danglingLinks.length != 0)
            stderr.writeln;
    }

    if (report.danglingLinks.length != 0)
    {
        stderr.writefln(
            "✗ %d sidebar link(s) in %s do not resolve to a published docs page:",
            report.danglingLinks.length,
            sidebarDataPath,
        );
        stderr.writeln;
        foreach (link; report.danglingLinks)
            stderr.writefln("  %s", link);
        stderr.writeln;
        stderr.writeln(
            "Point each link at an existing docs/**/*.md page (or remove the "
            ~ "entry). Links that only match an srcExclude-d path are treated "
            ~ "as dangling.",
        );
    }

    return failRun("the docs sidebar does not match the published pages");
}

private DuplicateGroup[] collectDuplicateGroups(string[] mdFiles)
{
    DuplicateGroup[] groups;
    foreach (filePath; mdFiles)
        groups ~= duplicateGroupsIn(filePath);
    return sortedGroups(groups);
}

// The duplicate groups `parseReferenceDefs` finds in one file, in no order;
// safe to call from several threads at once.
private DuplicateGroup[] duplicateGroupsIn(string filePath)
{
    DuplicateGroup[] groups;
    {
        auto refsByUrl = parseReferenceDefs(filePath);

        foreach (url, defs; refsByUrl)
        {
            if (defs.length < 2)
                continue;

            const canonicalLabel = chooseCanonicalLabel(defs);

            groups ~= DuplicateGroup(
                filePath: filePath,
                canonicalLabel: canonicalLabel,
                url: url,
                defs: defs.sort!((a, b) => a.lineIndex < b.lineIndex).array,
            );
        }
    }
    return groups;
}

// The groups in the order the report lists them: by file, then URL.
private DuplicateGroup[] sortedGroups(DuplicateGroup[] groups)
{
    groups.sort!((a, b)
        => a.filePath < b.filePath
        || (a.filePath == b.filePath && a.url < b.url)
    );

    return groups;
}

private ReferenceDef[][string] parseReferenceDefs(string filePath)
{
    ReferenceDef[][string] refsByUrl;
    const lines = filePath.readText.lineSplitter.array;

    // Compiled once per thread: a run reads every Markdown file.
    static typeof(refDefRegex()) re;
    if (re.empty)
        re = refDefRegex();
    foreach (lineIndex, line; lines)
    {
        auto match = matchFirst(line, re);
        if (match.empty)
            continue;

        refsByUrl[match.captures[2]] ~= ReferenceDef(
            lineIndex: lineIndex,
            label: match.captures[1].idup,
            url: match.captures[2].idup,
        );
    }

    return refsByUrl;
}

private string chooseCanonicalLabel(ReferenceDef[] defs)
{
    auto best = defs[0].label;
    auto bestScore = labelScore(best);

    foreach (def; defs[1 .. $])
    {
        const score = labelScore(def.label);
        if (score > bestScore)
        {
            best = def.label;
            bestScore = score;
        }
    }

    return best;
}

private int labelScore(string label)
{
    int score = 0;

    if (label.canFind(" "))
        score += 40;

    if (label.any!(c => c >= 'A' && c <= 'Z'))
        score += 10;

    if (containsKeyword(label))
        score += 15;

    if (isUrlishLabel(label))
        score -= 60;

    if (label.canFind("-hackage") || label.canFind("-website") || label.canFind("-docs"))
        score -= 10;

    return score;
}

private bool containsKeyword(string label)
{
    static immutable keywords = [
        "repository",
        "documentation",
        "announcement",
        "website",
        "release",
        "hackage",
        "book",
        "api",
        "guide",
        "proposal",
    ];

    const lower = label.unicodeLower;
    return keywords.any!(kw => lower.canFind(kw));
}

private bool isUrlishLabel(string label)
{
    if (label.canFind("/") || label.canFind("://"))
        return true;

    if (!label.canFind(" ") && label.canFind("."))
        return true;

    return false;
}

private void printDuplicateGroups(DuplicateGroup[] groups)
{
    warning(i"{yellow Duplicate markdown reference URLs found:}");

    foreach (group; groups)
    {
        writeln();
        info(i"{cyan $(group.filePath)}:");
        writeln("  canonical: [", group.canonicalLabel, "]");
        writeln("  url: ", group.url);

        foreach (def; group.defs)
            writeln("    - [", def.label, "] @ line ", def.lineIndex + 1);
    }
}

private string[] fixDuplicateGroups(string[] mdFiles, DuplicateGroup[] groups, bool dryRun = false)
{
    DuplicateGroup[][string] groupsByFile;
    foreach (group; groups)
        groupsByFile[group.filePath] ~= group;

    string[] changedFiles;
    // Every file's rewrite is computed before any is written; each write
    // replaces its file whole (§5.6).
    string[string] rewrites;
    foreach (filePath; mdFiles)
        if (auto groupsOf = filePath in groupsByFile)
            if (auto rewritten = rewrittenText(filePath, *groupsOf))
                rewrites[filePath] = rewritten;
    foreach (filePath; mdFiles)
        if (auto rewritten = filePath in rewrites)
        {
            if (!dryRun)
                writeAtomically(filePath, *rewritten);
            changedFiles ~= filePath;
        }
    return changedFiles;
}

// The text of `filePath` with its duplicate `groups` collapsed onto their
// canonical labels, or null when that changes nothing; safe to call from
// several threads at once.
private string rewrittenText(string filePath, DuplicateGroup[] groups)
{
    {
        const originalText = filePath.readText;
        auto lines = originalText.lineSplitter.array;
        const hadTrailingNewline = originalText.length > 0 && originalText[$ - 1] == '\n';

        bool[] removeLine = new bool[](lines.length);
        string[string] replacementByLabel;

        foreach (group; groups)
        {
            size_t keepLine = size_t.max;
            foreach (def; group.defs)
            {
                if (def.label == group.canonicalLabel)
                {
                    keepLine = def.lineIndex;
                    break;
                }
            }

            if (keepLine == size_t.max)
                keepLine = group.defs[0].lineIndex;

            foreach (def; group.defs)
            {
                if (def.lineIndex == keepLine)
                    continue;

                removeLine[def.lineIndex] = true;
                if (def.label != group.canonicalLabel)
                    replacementByLabel[def.label] = group.canonicalLabel;
            }
        }

        auto oldLabels = replacementByLabel.keys.array;
        oldLabels.sort!((a, b) => a.length > b.length);

        string[] outputLines;
        foreach (lineIndex, originalLine; lines)
        {
            if (removeLine[lineIndex])
                continue;

            auto line = originalLine.idup;
            foreach (oldLabel; oldLabels)
                line = line.replace("[" ~ oldLabel ~ "]", "[" ~ replacementByLabel[oldLabel] ~ "]");

            // Avoid introducing repeated bullets after relabeling:
            //   - [A]
            //   - [B]
            // can become a duplicate pair when B rewrites to A.
            if (line.length >= 4 && line[0 .. 4] == "- ["
                && outputLines.length > 0
                && outputLines[$ - 1] == line)
            {
                continue;
            }

            outputLines ~= line;
        }

        auto rewritten = outputLines.join("\n");
        if (hadTrailingNewline)
            rewritten ~= "\n";

        return rewritten != originalText ? rewritten : null;
    }
}

/// Replaces `pathGiven` with `content` whole: written beside it, then renamed
/// over it, so a reader sees the old file or the new one (ci task-DAG §5.6).
/// A symlink stays one, its target replaced, and the file keeps its mode.
void writeAtomically(string pathGiven, scope const(char)[] content)
{
    import core.atomic : atomicOp;
    import std.conv : text;
    import std.file : exists, getAttributes, isSymlink, readLink, remove, rename, setAttributes, write;
    import std.path : absolutePath, buildNormalizedPath, dirName, isAbsolute;
    import std.process : thisProcessID;

    // A symlink keeps being one: its target is what is replaced.
    string path = pathGiven;
    for (size_t hops; hops < 40 && exists(path) && isSymlink(path); ++hops)
    {
        const to = readLink(path);
        path = to.isAbsolute ? to : buildNormalizedPath(path.absolutePath.dirName, to);
    }

    // A name of this call's own, removed should the write or rename fail.
    static shared size_t made;
    const staging = text(path, ".ci-", thisProcessID, "-", atomicOp!"+="(made, 1), ".tmp");
    scope (failure)
        if (exists(staging))
            remove(staging);
    write(staging, content);
    // The replacement keeps the file's permissions.
    if (exists(path))
        setAttributes(staging, getAttributes(path));
    rename(staging, path);
}

/// M10's fixture for `ci check reference-links` and `ci fix reference-links`
/// (§5.6): the check fails on a duplicate URL; the fix under `--dry-run`
/// writes nothing; the fix rewrites only the file holding the duplicate, by
/// rename, after which the check passes and the untouched file keeps its
/// bytes.
@("ci.check.referenceLinks.fixture")
@system unittest
{
    import std.conv : text;
    import std.file : dirEntries, mkdirRecurse, readText, rmdirRecurse, SpanMode, tempDir, write;
    import std.path : buildPath;
    import std.process : thisProcessID;

    const dir = buildPath(tempDir, text("ci-reference-links-", thisProcessID));
    mkdirRecurse(dir);
    scope (exit)
        rmdirRecurse(dir);
    const dup = buildPath(dir, "dup.md"), clean = buildPath(dir, "clean.md");
    const dupText = "See [one][a] and [two][b].\n\n[a]: https://example.com/x\n[b]: https://example.com/x\n";
    const cleanText = "See [three][c].\n\n[c]: https://example.com/y\n";
    write(dup, dupText);
    write(clean, cleanText);
    const files = [dup, clean];

    // The single node the pipeline runs, and the commands' graphs, alike.
    import std.array : appender;

    auto transcript = appender!string;
    assert(runReferenceLinkMode(files.dup, false).hasError, "a duplicate URL fails the check");
    assert(referenceLinksOnNodes(files.dup, false, false, transcript).hasError, "and on the graph");
    assert(!referenceLinksOnNodes(files.dup, true, true, transcript).hasError);
    assert(!runReferenceLinkMode(files.dup, true, true).hasError);
    assert(readText(dup) == dupText && readText(clean) == cleanText, "a dry run writes nothing");
    // The graph's rewrite is the single node's, byte for byte.
    assert(!runReferenceLinkMode(files.dup, true).hasError);
    const fixedByNode = readText(dup);
    write(dup, dupText);
    assert(!referenceLinksOnNodes(files.dup, true, false, transcript).hasError);
    assert(readText(dup) == fixedByNode && fixedByNode != dupText && readText(clean) == cleanText, readText(dup));
    assert(!runReferenceLinkMode(files.dup, false).hasError, "after the fix the check passes");
    assert(!referenceLinksOnNodes(files.dup, false, false, transcript).hasError);
    size_t entries;
    foreach (_; dirEntries(dir, SpanMode.shallow))
        ++entries;
    assert(entries == 2, "the rewrite is a rename: no staging file is left");
}

@("ci.check.writeAtomically.symlinkAndMode")
@system unittest
{
    import std.conv : octal, text;
    import std.file : getAttributes, isSymlink, mkdirRecurse, readText, rmdirRecurse, setAttributes, symlink,
        tempDir, write;
    import std.path : buildPath;
    import std.process : thisProcessID;

    const dir = buildPath(tempDir, text("ci-write-atomically-", thisProcessID));
    mkdirRecurse(dir);
    scope (exit)
        rmdirRecurse(dir);
    const target = buildPath(dir, "target.md"), link = buildPath(dir, "link.md");
    write(target, "old\n");
    setAttributes(target, octal!640);
    symlink("target.md", link);
    writeAtomically(link, "new\n");
    assert(isSymlink(link), "the link stays a link");
    assert(readText(target) == "new\n" && (getAttributes(target) & octal!777) == octal!640);
}

/// M10: `ci fix spec-evidence-backlog --dry-run` over this repository
/// writes nothing: the backlog keeps its bytes and its modification time.
@("ci.check.specEvidenceBacklog.dryRunWritesNothing")
@system unittest
{
    import std.file : exists, readText, timeLastModified;
    import std.path : buildPath;

    const backlog = buildPath(detectRepoRoot(), backlogPath);
    assert(exists(backlog), backlog);
    const before = readText(backlog), at = timeLastModified(backlog);
    assert(!runCheckSpecEvidence(true, true).hasError);
    assert(readText(backlog) == before && timeLastModified(backlog) == at, "a dry run writes nothing");
}

/// M10's fixture for `ci check vcs-urls` (§5.6): a GitHub URL pinned to a
/// 40-digit commit passes, one naming a branch fails, and one holding a
/// placeholder is skipped, as the pre-commit hook relies on.
@("ci.check.vcsUrls.fixture")
@system unittest
{
    import std.conv : text;
    import std.file : mkdirRecurse, rmdirRecurse, tempDir, write;
    import std.path : buildPath;
    import std.process : thisProcessID;

    const dir = buildPath(tempDir, text("ci-vcs-urls-", thisProcessID));
    mkdirRecurse(dir);
    scope (exit)
        rmdirRecurse(dir);
    const pinned = buildPath(dir, "pinned.md"), branch = buildPath(dir, "branch.md");
    write(pinned, "See https://github.com/o/r/blob/0123456789abcdef0123456789abcdef01234567/a.d and\n"
        ~ "https://github.com/o/r/blob/$REV/a.d.\n");
    write(branch, "See https://github.com/o/r/blob/main/a.d.\n");
    // Through the command's own graph (`runCheckVcsUrlsNodes`), its
    // transcript kept.
    import std.algorithm.searching : canFind;
    import std.array : appender;

    auto transcript = appender!string;
    assert(!vcsUrlsOnNodes(FileSelection([pinned]), transcript).hasError, "a pinned URL and a placeholder pass");
    const failed = vcsUrlsOnNodes(FileSelection([pinned, branch]), transcript);
    assert(failed.hasError && failed.error.message == "1 unpinned GitHub URL(s)", failed.error.message);
    assert(transcript[].canFind("check-vcs-urls: failed"), transcript[]);
    // What a file's scan reports, as standard error shows it.
    string found;
    assert(vcsViolationsIn(branch, found) == 1);
    assert(found == text("✗ ", branch, ":1: URL refers to branch/tag 'main' instead of a specific commit SHA:\n",
        "  https://github.com/o/r/blob/main/a.d.\n\n"), found);
    assert(vcsViolationsIn(pinned, found) == 0 && found == "");
}

/// M10's fixture for `ci check blob-paths` (§5.6): over a clone holding one
/// commit, a citation of a path at it resolves, one of a path not there
/// fails, and one of a clone that is not there is unverified; the per-clone
/// graph says what the single node says.
@("ci.check.blobPaths.fixture")
@system unittest
{
    import std.algorithm.searching : canFind;
    import std.array : appender;
    import std.conv : text;
    import std.file : mkdirRecurse, rmdirRecurse, tempDir, write;
    import std.path : buildPath;
    import std.process : thisProcessID;
    import sparkles.build_primitives.git_env : runGit;

    const dir = buildPath(tempDir, text("ci-blob-paths-", thisProcessID));
    const clone = buildPath(dir, "clones", "o", "r");
    mkdirRecurse(clone);
    scope (exit)
        rmdirRecurse(dir);
    write(buildPath(clone, "a.d"), "module a;\n");
    foreach (args; [["init", "-q"], ["add", "a.d"],
        ["-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "-m", "a"]])
        assert(runGit(args, clone).status == 0, text(args));
    import std.string : strip;

    const sha = runGit(["rev-parse", "HEAD"], clone).output.strip;
    const good = buildPath(dir, "good.md"), bad = buildPath(dir, "bad.md");
    write(good, text("[a](https://github.com/o/r/blob/", sha, "/a.d) [x](https://github.com/x/y/blob/", sha,
        "/z.d)\n"));
    write(bad, text("[b](https://github.com/o/r/blob/", sha, "/b.d)\n"));
    const root = buildPath(dir, "clones");
    auto transcript = appender!string;
    assert(!runCheckBlobPaths([good], root).hasError, "a path at its commit resolves; a missing clone is unverified");
    assert(!blobPathsOnNodes([good], root, transcript).hasError);
    const single = runCheckBlobPaths([good, bad], root);
    const graph = blobPathsOnNodes([good, bad], root, transcript);
    assert(single.hasError && graph.hasError && single.error.message == graph.error.message, graph.error.message);
    assert(transcript[].canFind("check-blob-paths: failed"), transcript[]);
}

/// `ci check spec-evidence` over a fixture repository: a tree whose every
/// delivered citation resolves, a Nix builder's included, passes, and one
/// stray citation that resolves nowhere and is not in the backlog fails it,
/// printing the citation and exiting 1 (M10's parity fixture).
@("ci.check.specEvidence.fixture")
@serial @system unittest
{
    import command_fixture : captureCommand, fixtureRepository, oneNodeTranscript, updateFixture;
    import std.file : rmdirRecurse;
    import sparkles.build_primitives.task.model : TaskKind;

    enum spec = "docs/specs/a/SPEC.md";
    enum table = "| ID | Requirement | Status | Traces to |\n| -- | ----------- | ------ | --------- |\n"
        ~ "| A1 | a thing | full | `realSymbol`, `a.nix` |\n"
        ~ "| A2 | a Nix builder | full | `aNixBuilder` in `nix/a.nix` |\n"
        ~ "| A3 | later | planned | `notYetWritten` |\n";
    const root = fixtureRepository("spec-evidence", [
        spec: table,
        "src/a.d": "void realSymbol() {}\n",
        "nix/a.nix": "{ aNixBuilder = x: x; }\n",
    ]);
    scope (exit)
        rmdirRecurse(root);
    auto check() => captureCommand("check-spec-evidence", TaskKind.scan,
        () => runCheckSpecEvidence(updateBacklog: false, root: root));

    const clean = check();
    assert(clean.exitCode == 0, clean.result.error.message);
    assert(clean.output == "        Info ✓ Spec evidence resolves: all 5 cited symbols across 1 spec files name "
        ~ "something in the tree.\n", clean.output);
    assert(clean.transcript == oneNodeTranscript("scan", "check-spec-evidence", 0), clean.transcript);

    updateFixture(root, spec, table ~ "| A4 | stray | full | `strayCitation` |\n");
    const stray = check();
    assert(stray.exitCode == 1, "a stray citation fails the check");
    assert(stray.result.error.message == "1 unresolved citation(s), 0 backlog line(s), 0 malformed row(s)",
        stray.result.error.message);
    assert(stray.output
        == "       Error docs/specs/a/SPEC.md:6: A4 cites `strayCitation` — no `strayCitation` anywhere in the tree\n"
        ~ "       Error ✗ 1 unresolved citation(s) of 6 in 1 spec files — an evidence column that names nothing "
        ~ "turns the delivery gate into decoration.\n", stray.output);
    assert(stray.transcript == oneNodeTranscript("scan", "check-spec-evidence", 1), stray.transcript);
}

/// `ci check spec-evidence` fails on each citation whose target is missing,
/// however much the fixture repository mentions it elsewhere: a name left in D
/// comments, the check's own test strings and Nix text after its binding is
/// gone; one in a row holding an escaped pipe; a hyphenated package; and every
/// tracked file it cannot read.
@("ci.check.specEvidence.missingTargets")
@serial @system unittest
{
    import command_fixture : captureCommand, fixtureRepository, updateFixture;
    import std.algorithm.searching : canFind;
    import std.file : remove, rmdirRecurse, symlink;
    import sparkles.build_primitives.task.model : TaskKind;

    enum spec = "docs/specs/a/SPEC.md";
    enum head = "| ID | Requirement | Status | Traces to |\n| -- | ----------- | ------ | --------- |\n";
    const root = fixtureRepository("spec-evidence-missing", [
        spec: head ~ "| A1 | a builder | full | `aBuilder` in `nix/a.nix` |\n",
        "nix/a.nix": "{\n  aBuilder\n    = 1;\n}\n",
        "apps/ci/src/spec_evidence.d": "unittest { f(\"aBuilder = 1\"); }\n",
        "src/b.d": "// aBuilder\n/+ aBuilder +/ int b;\n",
        "nix/b.nix": "{ aBuilder = 1; }\n",
        "libs/base/text-wasm/dub.sdl": "name \"text-wasm\"\n",
    ]);
    scope (exit)
        rmdirRecurse(root);
    auto check() => captureCommand("check-spec-evidence", TaskKind.scan,
        () => runCheckSpecEvidence(updateBacklog: false, root: root));

    assert(check().exitCode == 0, check().output);
    updateFixture(root, "nix/a.nix", "# aBuilder = 1\n{ s = \"aBuilder = 2\"; /* aBuilder = 3; */ }\n");
    const gone = check();
    assert(gone.exitCode == 1 && gone.output.canFind("A1 cites `aBuilder`"), gone.output);

    updateFixture(root, spec, head ~ "| A2 | `x \\| y` | full | `noSuchThing` |\n"
        ~ "| A3 | packages | full | `sparkles:text-wasm`, `sparkles:no-such` |\n");
    const missed = check();
    assert(missed.exitCode == 1 && missed.output.canFind("A2 cites `noSuchThing`")
        && missed.output.canFind("A3 cites `sparkles:no-such`") && !missed.output.canFind("text-wasm"), missed.output);

    // A row whose cells do not match its table's, and a name only a comment has.
    updateFixture(root, spec, head ~ "| A5 | full | `noSuchThing` |\n");
    const row = check();
    assert(row.exitCode == 1 && row.output.canFind("SPEC.md:3: the row of `A5` has 3 cells, its table 4"), row.output);
    updateFixture(root, spec, head ~ "| A6 | a pair | full | `gone:pair` |\n");
    updateFixture(root, "src/c.d", "// gone:pair\n");
    assert(check().output.canFind("A6 cites `gone:pair`"));

    // A directory that cannot be entered hides nothing: its spec fails the check.
    version (Posix)
    {
        import core.sys.posix.unistd : geteuid;
        import std.conv : octal;
        import std.file : setAttributes;

        if (geteuid() != 0)
        {
            updateFixture(root, "src/c.d", "int gone, pair;\n");
            setAttributes(buildPath(root, "docs/specs/a"), octal!0);
            const hidden = check();
            setAttributes(buildPath(root, "docs/specs/a"), octal!755);
            assert(hidden.exitCode == 1 && hidden.output.canFind("Cannot read docs/specs/a/SPEC.md"), hidden.output);
        }
    }

    // Unreadable: not UTF-8, and a link to nothing. The fix, too, writes nothing.
    updateFixture(root, spec, head ~ "| A4 | `\xff` | full | `noSuchThing` |\n");
    const invalid = check();
    assert(invalid.exitCode == 1 && invalid.output.canFind("Cannot read docs/specs/a/SPEC.md"), invalid.output);
    updateFixture(root, spec, null);
    symlink("nowhere.md", buildPath(root, "docs/specs/a/L.md"));
    updateFixture(root, "src/b.d", "int b;\n");
    const link = check();
    assert(link.exitCode == 1 && link.output.canFind("Cannot read docs/specs/a/L.md"), link.output);
    assert(captureCommand("fix", TaskKind.rewrite, () => runCheckSpecEvidence(updateBacklog: true, root: root))
        .exitCode == 1);
    assert(!buildPath(root, backlogPath).exists);
}

/// `ci` itself, a process of its own (`ci_child`), ends with the check's exit
/// status, its lines on standard error and its transcript on standard output.
@("ci.check.specEvidence.process")
@serial @system unittest
{
    import ci_child : runCi;
    import command_fixture : elideDurations, fixtureRepository, oneNodeTranscript, updateFixture;
    import std.file : rmdirRecurse;

    enum spec = "docs/specs/a/SPEC.md";
    enum table = "| ID | Requirement | Status | Traces to |\n| -- | ----------- | ------ | --------- |\n"
        ~ "| A1 | a thing | full | `realSymbol` |\n";
    const root = fixtureRepository("spec-evidence-process", [spec: table, "src/a.d": "void realSymbol() {}\n"]);
    scope (exit)
        rmdirRecurse(root);

    const clean = runCi(["check", "spec-evidence"], root);
    assert(clean.status == 0 && clean.err
        == "        Info ✓ Spec evidence resolves: all 1 cited symbols across 1 spec files name something in the tree.\n",
        clean.err);
    assert(elideDurations(clean.output) == oneNodeTranscript("scan", "check-spec-evidence", 0), clean.output);

    updateFixture(root, spec, table ~ "| A2 | stray | full | `strayCitation` |\n");
    const stray = runCi(["check", "spec-evidence"], root);
    assert(stray.status == 1, text(stray.status));
    assert(stray.err
        == "       Error docs/specs/a/SPEC.md:4: A2 cites `strayCitation` — no `strayCitation` anywhere in the tree\n"
        ~ "       Error ✗ 1 unresolved citation(s) of 2 in 1 spec files — an evidence column that names nothing turns "
        ~ "the delivery gate into decoration.\nError: 1 unresolved citation(s), 0 backlog line(s), 0 malformed row(s)\n", stray.err);
    assert(elideDurations(stray.output) == oneNodeTranscript("scan", "check-spec-evidence", 1), stray.output);
}

/// `ci fix spec-evidence-backlog` over a fixture repository (M10's parity
/// fixture): a line in the list excuses no citation and fails the check,
/// `--dry-run` writes nothing, and the fix empties the list.
@("ci.fix.specEvidenceBacklog.fixture")
@serial @system unittest
{
    import command_fixture : captureCommand, expectRun, fixtureRepository, updateFixture;
    import std.file : exists, readText, rmdirRecurse;
    import std.path : buildPath;
    import sparkles.build_primitives.task.model : TaskKind;

    enum spec = "docs/specs/a/SPEC.md";
    enum table = "| ID | Requirement | Status | Traces to |\n| -- | ----------- | ------ | --------- |\n"
        ~ "| A1 | a thing | full | `realSymbol` |\n";
    const root = fixtureRepository("spec-evidence-backlog", [
        spec: table ~ "| A2 | stray | full | `strayCitation` |\n",
        "src/a.d": "void realSymbol() {}\n",
    ]);
    scope (exit)
        rmdirRecurse(root);
    const backlog = buildPath(root, backlogPath);
    auto check() => captureCommand("check-spec-evidence", TaskKind.scan,
        () => runCheckSpecEvidence(updateBacklog: false, root: root));
    auto fix(bool dryRun) => captureCommand("fix-spec-evidence-backlog", TaskKind.rewrite,
        () => runCheckSpecEvidence(updateBacklog: true, dryRun: dryRun, root: root));

    // A citation that resolves nowhere cannot be added to the list: a line
    // naming it excuses nothing, and the fix drops the line.
    updateFixture(root, backlogPath, backlogHeader ~ "docs/specs/a/SPEC.md A2 strayCitation\n");
    const listed = readText(backlog);
    expectRun(check(), "scan", "check-spec-evidence", 1,
        "       Error docs/specs/a/SPEC.md:4: A2 cites `strayCitation` — no `strayCitation` anywhere in the tree\n"
        ~ "       Error docs/specs/evidence-backlog.txt: `docs/specs/a/SPEC.md A2 strayCitation` — the backlog is empty "
        ~ "and may only shrink: resolve the citation and delete the line\n"
        ~ "       Error ✗ 1 unresolved citation(s) of 2 in 1 spec files — an evidence column that names nothing turns "
        ~ "the delivery gate into decoration.\n");
    expectRun(fix(true), "rewrite", "fix-spec-evidence-backlog", 0, "        Info ✓ Would empty "
        ~ "docs/specs/evidence-backlog.txt (--dry-run: nothing written): 1 line(s) to drop; 1 unresolved citation(s) "
        ~ "of 2 in 1 spec files.\n");
    assert(readText(backlog) == listed, "a dry run writes nothing");

    // A line whose citation resolves fails the check too.
    updateFixture(root, "src/b.d", "void strayCitation() {}\n");
    expectRun(check(), "scan", "check-spec-evidence", 1, "       Error docs/specs/evidence-backlog.txt: "
        ~ "`docs/specs/a/SPEC.md A2 strayCitation` — the backlog is empty and may only shrink: resolve the citation "
        ~ "and delete the line\n");
    expectRun(fix(false), "rewrite", "fix-spec-evidence-backlog", 0, "        Info ✓ Emptied "
        ~ "docs/specs/evidence-backlog.txt: 1 line(s) dropped; 0 unresolved citation(s) of 2 in 1 spec files.\n");
    assert(readText(backlog) == backlogHeader, readText(backlog));
    expectRun(check(), "scan", "check-spec-evidence", 0, "        Info ✓ Spec evidence resolves: all 2 cited "
        ~ "symbols across 1 spec files name something in the tree.\n");
}

/// `ci check sidebar` over a fixture repository (M10's parity fixture): a
/// sidebar linking every page passes; a page it does not link and a link to
/// no page each fail it, listed with the advice it prints.
@("ci.check.sidebar.fixture")
@serial @system unittest
{
    import command_fixture : captureCommand, expectRun, fixtureRepository, updateFixture;
    import std.file : rmdirRecurse;
    import sparkles.build_primitives.task.model : TaskKind;

    const root = fixtureRepository("sidebar", [
        "docs/.vitepress/sidebar.json": `[{ "text": "Guide", "items": [{ "text": "A", "link": "/a" }] }]`,
        "docs/.vitepress/docs-config.json": `{ "srcExclude": ["drafts/**"] }`,
        "docs/index.md": "# Home\n",
        "docs/a.md": "# A\n",
        "docs/drafts/x.md": "# Excluded\n",
    ]);
    scope (exit)
        rmdirRecurse(root);
    auto check() => captureCommand("check-sidebar", TaskKind.scan, () => runCheckDocsSidebar(root));

    expectRun(check(), "scan", "check-sidebar", 0, "        Info \x1B[32m✓\x1B[39m Docs sidebar is consistent: "
        ~ "every published page is linked, and every sidebar link resolves (3 markdown files checked).\n");
    updateFixture(root, "docs/b.md", "# B\n");
    updateFixture(root, "docs/.vitepress/sidebar.json",
        `[{ "text": "Guide", "items": [{ "text": "A", "link": "/a" }, { "text": "Gone", "link": "/gone" }] }]`);
    expectRun(check(), "scan", "check-sidebar", 1, "✗ 1 docs page(s) are not linked from the VitePress sidebar in "
        ~ "docs/.vitepress/sidebar.json:\n\n  docs/b.md\n\nAdd each page to the sidebar tree (or exclude it via "
        ~ "srcExclude in docs/.vitepress/docs-config.json if it must not be published). The home page docs/index.md "
        ~ "is always considered linked.\n\n✗ 1 sidebar link(s) in docs/.vitepress/sidebar.json do not resolve to a "
        ~ "published docs page:\n\n  /gone\n\nPoint each link at an existing docs/**/*.md page (or remove the "
        ~ "entry). Links that only match an srcExclude-d path are treated as dangling.\n");
}

/// `ci check glossary` over a fixture repository (M10's parity fixture): a
/// link to an entry passes, an entry nothing links is reported but passes,
/// and a link to no entry fails.
@("ci.check.glossary.fixture")
@serial @system unittest
{
    import command_fixture : captureCommand, expectRun, fixtureRepository, updateFixture;
    import std.file : rmdirRecurse;
    import std.format : format;
    import sparkles.build_primitives.task.model : TaskKind;

    enum entry = `{ "id": "%s", "term": "%s", "summary": "A term.", "definition": "A term.", "owner": "global" }`;

    const root = fixtureRepository("glossary", [
        "docs/.vitepress/glossary.json": "[" ~ format!entry("linked-term", "linked term") ~ ", "
            ~ format!entry("lonely-term", "lonely term") ~ "]",
        "docs/a.md": "See the [linked term](/glossary#linked-term).\n",
    ]);
    scope (exit)
        rmdirRecurse(root);
    auto check() => captureCommand("check-glossary", TaskKind.scan, () => runCheckGlossary(root));

    enum unused = "        Info Glossary entry lonely-term is not linked from any docs page.\n";
    expectRun(check(), "scan", "check-glossary", 0, unused
        ~ "        Info ✓ Glossary is consistent: 2 entries, 1 links from 1 docs pages.\n");
    updateFixture(root, "docs/b.md", "See the [missing term](/glossary#missing-term).\n");
    expectRun(check(), "scan", "check-glossary", 1, unused
        ~ "       Error ✗ docs/b.md:1: link to unknown glossary entry `missing-term`\n");
}

/// `ci check credits` over a fixture repository (M10's parity fixture): a
/// document crediting exactly what the build ships passes; with a part gone,
/// what it shipped is uncredited and the pages include a part that does not
/// exist, each listed.
@("ci.check.credits.fixture")
@serial @system unittest
{
    import command_fixture : captureCommand, expectRun, fixtureRepository, updateFixture;
    import credits : allParts, creditsDir, fixtureParts, fixtureTree, partsDir;
    import std.file : rmdirRecurse;
    import sparkles.build_primitives.task.model : TaskKind;

    string[string] files = fixtureTree();
    foreach (id, text_; fixtureParts())
        files[partsDir ~ "/" ~ id ~ ".md"] = text_;
    foreach (page; ["index", "terminal", "hue", "fileset-explorer"])
        files[creditsDir ~ "/" ~ page ~ ".md"] = allParts;
    const root = fixtureRepository("credits", files);
    scope (exit)
        rmdirRecurse(root);
    auto check() => captureCommand("check-credits", TaskKind.scan, () => runCheckCredits(root));

    expectRun(check(), "scan", "check-credits", 0, "        Info \x1B[32m✓\x1B[39m Credits are complete: 3 parts "
        ~ "cover the 4 components the build inputs name, and every page includes exactly its own parts.\n");
    updateFixture(root, partsDir ~ "/raylib.md", null);
    expectRun(check(), "scan", "check-credits", 1, "✗ Shipped, and credited by no part — add "
        ~ "docs/credits/parts/<id>.md naming it in `Ships as` (2):\n  -lraylib  (terminal, from libs/base/dub.sdl)\n"
        ~ "  libraylib.a  (terminal, from nix/packages/android/build-d-android-lib.nix)\n\n"
        ~ "✗ Pages that include the wrong parts (4):\n"
        ~ "  docs/credits/index.md includes parts/raylib.md, which does not exist\n"
        ~ "  docs/credits/terminal.md includes parts/raylib.md, which does not exist\n"
        ~ "  docs/credits/hue.md includes parts/raylib.md, which does not exist\n"
        ~ "  docs/credits/fileset-explorer.md includes parts/raylib.md, which does not exist\n\n");
}

/// `ci docs fences-audit` over a fixture repository (M10's parity fixture):
/// the report leaves out a page `srcExclude` names, as the site does, and
/// counts a nested fence apart; its graph of parts prints what the single
/// node prints and exits as it does; without the grammar bundle both refuse.
@("ci.docs.fencesAudit.fixture")
@serial @system unittest
{
    import command_fixture : captureCommand, captureRun, expectRun, fixtureRepository;
    import fence_audit : AuditScope, FenceAuditOptions, runFenceAudit, runFenceAuditNodes;
    import std.array : replace;
    import std.file : rmdirRecurse;
    import std.process : environment;
    import std.regex : regex, replaceAll;
    import sparkles.build_primitives.task.model : TaskKind;
    import sparkles.test_runner.skip : skipTest;

    const root = fixtureRepository("fences-audit", [
        "docs/.vitepress/docs-config.json": `{ "srcExclude": ["**/drafts/**"] }`,
        "docs/index.md": "# Home\n\n```d\nvoid main() {}\n```\n\n```nosuchlanguage\nx\n```\n",
        "docs/a.md": "```d\nint x;\n```\n\n````md\n```d\nnested\n```\n````\n",
        "docs/drafts/x.md": "```sh\nls\n```\n",
        "README.md": "```sh\nls\n```\n",
    ]);
    scope (exit)
        rmdirRecurse(root);
    const options = FenceAuditOptions(root: root, auditScope: AuditScope.site);
    auto single() => captureCommand("docs-fences-audit", TaskKind.scan, () => runFenceAudit(options));
    auto graph() => captureRun((ref transcript) => runFenceAuditNodes(options, transcript));

    // Without the bundle, both refuse before reading anything, printing
    // nothing but the failure `ci` reports as it exits; the graph plans none.
    const bundle = environment.get("SPARKLES_TS_GRAMMAR_PATH");
    environment.remove("SPARKLES_TS_GRAMMAR_PATH");
    {
        scope (exit)
            if (bundle !is null)
                environment["SPARKLES_TS_GRAMMAR_PATH"] = bundle;
        expectRun(single(), "scan", "docs-fences-audit", 1, "");
        const g = graph();
        assert(g.exitCode == 1 && g.output == "" && g.transcript == "", g.output);
        assert(g.result.error.message == single().result.error.message, g.result.error.message);
    }
    if (bundle is null)
        return skipTest("SPARKLES_TS_GRAMMAR_PATH is not set");

    // The bundle's path and size are the host's.
    string shown(string output) => output.replace(bundle, "<bundle>")
        .replaceAll(regex(`\d+ grammars in the bundle`), "<n> grammars in the bundle");
    enum report = "        Info Fence audit: \x1B[1m5\x1B[22m top-level fences across \x1B[1m3\x1B[22m files\n"
        ~ "        Info 4 distinct labels; <n> grammars in the bundle; scope: site\n"
        ~ "        Info 1 further fences are nested inside wrapper blocks (quoted markdown; the site never highlights them on their own).\n"
        ~ "        Info 1 file(s) skipped as srcExclude'd; see the note below and rerun with --audit-scope excluded to census them.\n"
        ~ "\n"
        ~ "╭──╼ Classification ╾──┬────────┬────────┬────────╮\n"
        ~ "│ Classification       │ Labels │ Fences │ Share  │\n"
        ~ "┝━━━━━━━━━━━━━━━━━━━━━━┿━━━━━━━━┿━━━━━━━━┿━━━━━━━━┥\n"
        ~ "│ grammar-backed       │ 3      │ 4      │ 80.0%  │\n"
        ~ "│ plain-text-by-design │ 0      │ 0      │ 0.0%   │\n"
        ~ "│ uncovered            │ 1      │ 1      │ 20.0%  │\n"
        ~ "│ total                │ 4      │ 5      │ 100.0% │\n"
        ~ "╰──────────────────────┴────────┴────────┴────────╯\n"
        ~ "\n"
        ~ "\n"
        ~ "╭──╼ Fence Labels ╾───────────────┬────────────────┬────────┬───────┬───────╮\n"
        ~ "│ Label          │ Canonical      │ Classification │ Fences │ Share │ Files │\n"
        ~ "┝━━━━━━━━━━━━━━━━┿━━━━━━━━━━━━━━━━┿━━━━━━━━━━━━━━━━┿━━━━━━━━┿━━━━━━━┿━━━━━━━┥\n"
        ~ "│ d              │ d              │ grammar-backed │ 2      │ 40.0% │ 2     │\n"
        ~ "│ md             │ markdown       │ grammar-backed │ 1      │ 20.0% │ 1     │\n"
        ~ "│ nosuchlanguage │ nosuchlanguage │ uncovered      │ 1      │ 20.0% │ 1     │\n"
        ~ "│ sh             │ bash           │ grammar-backed │ 1      │ 20.0% │ 1     │\n"
        ~ "╰────────────────┴────────────────┴────────────────┴────────┴───────┴───────╯\n"
        ~ "\n"
        ~ "\n"
        ~ "╭──╼ Uncovered Labels (would render plain under hue) ╾────────────────╮\n"
        ~ "│ Label          │ Canonical      │ Fences │ Files │ First occurrence │\n"
        ~ "┝━━━━━━━━━━━━━━━━┿━━━━━━━━━━━━━━━━┿━━━━━━━━┿━━━━━━━┿━━━━━━━━━━━━━━━━━━┥\n"
        ~ "│ nosuchlanguage │ nosuchlanguage │ 1      │ 1     │ docs/index.md:7  │\n"
        ~ "╰────────────────┴────────────────┴────────┴───────┴──────────────────╯\n"
        ~ "\n"
        ~ "\n"
        ~ "        Info Grammar search path: <bundle>\n"
        ~ "        Info srcExclude read from docs/.vitepress/docs-config.json (1 patterns) — the same list the site uses.\n"
        ;
    const s = single(), g = graph();
    expectRun(s, "scan", "docs-fences-audit", 0, s.output);
    assert(shown(s.output) == report, s.output);
    assert(g.exitCode == 0 && g.output == s.output, g.output);
    assert(g.transcript == "summary: 5 tasks: 5 succeeded, 0 failed, 0 degraded, 0 skipped, 0 blocked, 0 unneeded, "
        ~ "0 cancelled\ntime: <t>\nexit: 0\n", g.transcript);

    // With `--json`, each writes the same report.
    import std.file : readText;
    import std.json : parseJSON;
    import std.path : buildPath;

    const singleJson = buildPath(root, "single.json"), graphJson = buildPath(root, "graph.json");
    const js = captureCommand("docs-fences-audit", TaskKind.scan, () => runFenceAudit(FenceAuditOptions(root: root,
        jsonPath: singleJson, auditScope: AuditScope.site)));
    const jg = captureRun((ref transcript) => runFenceAuditNodes(FenceAuditOptions(root: root, jsonPath: graphJson,
        auditScope: AuditScope.site), transcript));
    assert(js.exitCode == 0 && jg.exitCode == 0, jg.output);
    assert(js.output == s.output ~ "        Info Wrote " ~ singleJson ~ "\n", js.output);
    assert(readText(singleJson) == readText(graphJson) && parseJSON(readText(singleJson))["totals"]["fences"].integer == 5,
        readText(graphJson));
}

/// `ci check wasm-modules` refuses a run whose modules are missing, naming
/// the options, and exits 1 (M10's parity fixture). Its comparison, which
/// needs the modules built for WASI and `node`, is CI's job (TCM9).
@("ci.check.wasmModules.fixture")
@serial @system unittest
{
    import command_fixture : captureCommand, expectRun;
    import sparkles.build_primitives.task.model : TaskKind;
    import wasm_modules_check : runCheckWasmModules;

    expectRun(captureCommand("check-wasm-modules", TaskKind.scan,
        () => runCheckWasmModules("", "", "", "", "")), "scan", "check-wasm-modules", 1,
        "ci check wasm-modules: '' does not exist (pass --text-module, --table-module, --wired-module, "
        ~ "--wasi-loader and --wasi-shim)\n");
}

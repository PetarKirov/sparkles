/**
`hue` — an interactive syntax-highlighting file viewer and live theme previewer.

Highlights a source file in the terminal (ANSI) or as HTML. On a GUI-enabled
build hue opens the raylib window automatically when a display is available
(force with `--gui`, suppress with `--no-gui`/`--tui`); otherwise, in a Posix
tty it opens the full-screen terminal viewer (scrolling, ←/→ theme cycling,
search, mouse selection).

    hue [view] [--html] [--gui|--no-gui] [--theme <name>] [path]
    hue diff <old> <new>
    hue pr <pr-number-or-url>
    hue gallery <directory>
    hue theme [--list] [<name>]
    hue overlay [--list] [<kind>]
    hue config [--show]

With no path, `hue` highlights its own source.

$(B Implementation:) the full `sparkles:syntax` precise pipeline (tree-sitter
parse → highlights query → event stream → ANSI/HTML renderer). Grammars come
from the nix bundle ($SPARKLES_TS_GRAMMAR_PATH); without it the program degrades
to plain text.
*/
module app;

import std.file : readText;
import std.path : baseName, extension;
import std.stdio : stderr, write;
import std.string : chompPrefix;
import std.sumtype : match, SumType;

import sparkles.syntax;
import sparkles.syntax.md.model : MdDoc;
import sparkles.source_view.markdown : OverflowPolicy, ScrollOverflow,
    WrapAtOverflow, WrapOverflow;
import sparkles.twoslash;
import sparkles.core_cli.args;
import sparkles.ui.theme : Theme;
import sparkles.ui.themes : builtinDark, builtinThemes;

import sparkles.base.logger : trace, traceSpan, warning;
import sparkles.base.buffer : SharedBuffer;
import sparkles.base.term_caps : isTerminal, StdStream;

import sparkles.doc_view.ansi_model : BackgroundMode, backgroundOptions;
import review_store : ReviewSession;
import sparkles.doc_view.document : ContentKind, DiffSource, Document, DocumentPipeline,
    hueFenceRenderer;
import sparkles.doc_view.viewer_model : GutterSelection;
import sparkles.doc_view.diff_commutative : CommutativeKind;
import sparkles.doc_view.diff_session : AnchoredThread, SessionHeader, ThreadComment;
import forge : CommentThread, PullRequest, ThreadSide;
import sparkles.doc_view.diff_structural : StructuralPolicy;
import sparkles.doc_view.diff_view : DiffLayout, DiffViewOptions;
import sparkles.diff : WhitespaceMode;
import sparkles.docs.assets : markdownPreviewCss;
import sparkles.docs.source_set : SourceEntry, SourceSet;
import sparkles.doc_view.table_select : TableCopyFormat;

import sparkles.ui_app.gui_options : defaultGuiFont, defaultGuiFontFamily,
    defaultTheme, GuiOptions;
import sparkles.ui_app.backend : Backend, BackendPolicy,
    hostPickBackend = pickBackend, interactionTier, isInteractive, platformForcedBackend;
import sparkles.input.tier : InteractionTier;
import sparkles.ui_app.display : displayAvailable;

import cli;
import source_loc : SourceLoc;
import project_state : dubBuildFor;
import settings : AnsiCopyMode, HueConfig, resolveTableCopy;
import settings_load : LoadedConfig;
import settings_store : ConfigStore;

// ── Subcommand Handlers ─────────────────────────────────────────────────────

private void printOverlayKinds()
{
    import std.stdio : writefln;
    import std.traits : EnumMembers, getUDAs, hasUDA;

    static foreach (member; EnumMembers!OverlayKind)
    {{
        enum memberName = __traits(identifier, member);
        static if (hasUDA!(member, Description))
            enum desc = getUDAs!(member, Description)[0].text;
        else
            enum desc = "";
        writefln("%-12s%s", memberName, desc);
    }}
}

/// Resolves `--twoslash` / `--cov` / `--overlay <kind>[=<artifact>]` into the
/// document target and the per-kind artifacts.
///
/// The two kinds attach differently, which is why `coverage` cannot simply
/// join the `twoslash` arm: a twoslash payload *is* the document (the overlay
/// carries its own `code`), whereas a coverage report decorates a document
/// named separately. So `twoslash` retargets and `coverage` only records its
/// artifact.
private bool resolveOverlayTarget(in HueCli root, ref bool forceTwoslash,
    ref string target, ref string coverageArtifact)
{
    if (root.overlay.twoslash.length != 0)
    {
        forceTwoslash = true;
        target = root.overlay.twoslash;
    }
    if (root.overlay.cov.length != 0)
        coverageArtifact = root.overlay.cov;
    foreach (ovl; root.overlay.overlays)
    {
        if (ovl.length == 0)
            continue;
        import std.conv : to, ConvException;
        import std.string : indexOf;
        const eq = ovl.indexOf('=');
        const kind = eq >= 0 ? ovl[0 .. eq] : ovl;
        const artifact = eq >= 0 ? ovl[eq + 1 .. $] : "";
        try
        {
            const ok = kind.to!OverlayKind;
            final switch (ok)
            {
                case OverlayKind.twoslash:
                    forceTwoslash = true;
                    if (artifact.length)
                        target = artifact;
                    break;
                case OverlayKind.coverage:
                    coverageArtifact = artifact;
                    break;
            }
        }
        catch (ConvException)
        {
            stderr.writeln("hue: unknown overlay kind '", kind,
                "' (see --list-overlays)");
            return false;
        }
    }
    return true;
}

int executeView(in HueCli root, in View view)
{
    import sparkles.docs.source_set : collectSources, SourceEntry, SourceSet;

    if (root.overlay.listOverlays)
    {
        printOverlayKinds();
        return 0;
    }

    const backend = view.sink.resolveBackend(root.gui);

    bool forceTwoslash;
    string rawTarget = view.paths.length ? view.paths[0] : "";
    // Android has no directory to browse by default: the process runs in `/`,
    // and `runGuiSink` roots the explorer at the extracted sample docs only
    // when no target names one (`AND8`).
    version (Android)
    {
        import std.file : exists;
        import android_glue : androidDataDir;
        import android_paths : docsDir;

        if (rawTarget.length == 0 && backend == Backend.gui)
            if (const dd = docsDir(androidDataDir()))
                if (dd.exists)
                    rawTarget = dd;
    }
    else if (rawTarget.length == 0 && backend.interactionTier >= InteractionTier.interactive)
        rawTarget = ".";

    string coverageArtifact;
    if (!resolveOverlayTarget(root, forceTwoslash, rawTarget, coverageArtifact))
        return 1;

    import source_loc : parseSourceLoc;
    const loc = parseSourceLoc(rawTarget);
    string target = loc.path.length ? loc.path : rawTarget;
    const size_t initialLine = loc.line;
    const size_t initialCol = loc.col;

    ref const(HueConfig) eff = effectiveConfig();
    const labels = LabelSet.standard();
    const theme = resolveNamedTheme(eff.appearance.theme, labels);
    auto registry = defaultRegistry();
    auto cache = TsConfigCache.create(&registry, labels);
    auto pipeline = DocumentPipeline(&registry, &cache, view.markdown, view.raw,
        view.patch, eff.diff.ignoreWhitespace, eff.diff.structural,
        parseCommutative(view.diffOptions.diffCommutative));
    pipeline.fetchUrl = (string url) => fetchUrlText(url);
    pipeline.diffContext = eff.diff.context;
    pipeline.minPairSimilarity = eff.diff.minPairSimilarity;
    pipeline.maxEditDistance = eff.diff.maxEditDistance;
    pipeline.forceDsv = view.dsv;
    pipeline.dsvDelimiter = view.dsvDelimiter;
    pipeline.dsvQuote = view.dsvQuote;
    pipeline.dsvHeader = view.dsvHeader;
    pipeline.coverageArtifact = coverageArtifact;
    pipeline.autoCoverage = !root.overlay.noAutoCov;

    // `DSN4`: an interactive grid materializes a screenful, not the file —
    // the terminal's height is a safe upper bound for any pane inside it,
    // and the workspace re-windows exactly once it knows its own geometry.
    // The one-shot sinks (`--html`, the pager) keep 0: they render every row
    // because that IS their output.
    if (backend == Backend.gui || backend == Backend.tui)
    {
        import sparkles.base.term_caps : terminalSize;

        const h = terminalSize(StdStream.stdout).height;
        pipeline.dsvWindowRows = h > 0 ? h : 60;
    }


    // The CLI is already merged into the effective config as its highest
    // layer, so this projection carries every flag AND the file layers.
    auto opt = viewRenderOptionsOf(eff);
    opt.native = root.native; // not a config layer: a run's diagnostics

    if (isDirectoryPath(target))
    {
        version (Posix)
            // hue plan `H4`: a directory opens the workspace, in the window
            // as in the terminal.
            if (backend == Backend.tui || backend == Backend.gui)
            {
                import workspace : runWorkspace, WorkspaceDoc, WorkspaceExit, WorkspaceStart;

                const window = backend == Backend.gui;
                auto themeSet = sortedThemes(opt.theme, opt.groupThemes);
                auto pl = &pipeline;
                const exit = runWorkspace(target, isDir: true,
                    delegate WorkspaceDoc(string path) @system
                        => pl.load(path),
                    themeSet.names, themeSet.themes, themeSet.idx, labels,
                    &cache, opt.include.dup, opt.exclude.dup, opt.treeWidth,
                    opt.tabWidth, opt.listWhitespace, liveTypes: !opt.noLiveTypes,
                    codeOverflow: parseOverflow(opt.codeOverflow, "--code-overflow"),
                    codeMaxLines: opt.codeMaxLines,
                    tableOverflow: parseOverflow(opt.tableOverflow, "--table-overflow"),
                    tableMaxLines: opt.tableMaxLines,
                    tableCopyMode: opt.tableCopy,
                    configStore: &gStore,
                    codeLineNumbers: opt.codeLineNumbers,
                    window: window, gui: windowGuiOptions(),
                    native: opt.native, capture: windowCapture(window),
                    prepare: (Backend, ref WorkspaceStart) { forkFormatZygote(); return true; });
                // A terminal that would not enter raw mode drew nothing: fall
                // through and print the directory as a stream gets it (`MOD5`).
                // A window that would not open has nothing to fall back to.
                if (exit != WorkspaceExit.terminalRefused || window)
                    return exit == WorkspaceExit.ok ? 0 : 1;
            }
        return runDirectoryTarget(target, forceTwoslash, opt.theme, view.sink.html, "");
    }

    // Loaded where the sink says: at once for a one-shot sink, in the
    // run's prepare phase for the workspace (hue plan `H4`).
    Document loadView() @system
    {
        Document doc;
        {
            if (target == "-" || (target.length == 0 && !isTerminal(StdStream.stdin)))
            {
                const stdinText = readStdinText();
                import sparkles.doc_view.document : looksLikePatch;

                if (stdinText.length && (view.patch || looksLikePatch(stdinText)))
                    doc = pipeline.fromPatchSource("", "stdin", stdinText);
                else if (stdinText.length)
                {
                    const string lang = view.language.length
                        ? canonicalLanguage(view.language)
                        : (view.markdown ? "markdown" : "");
                    doc = pipeline.fromSource("", "stdin", stdinText, lang);
                }
                else
                    doc = pipeline.fromSource("", "app.d", import("app.d"), "d");
            }
            else
                doc = (target.length && target != "-")
                    ? pipeline.load(target, forceTwoslash, view.language)
                    : pipeline.fromSource("", "app.d", import("app.d"),
                        view.language.length ? canonicalLanguage(view.language) : "d");
        }

        // `FMV8`: the one-shot sinks render the FORMATTED buffer — synchronous,
        // through the standard pipeline, no ruler drawn.
        if (view.formatPreview && (backend == Backend.ansi || backend == Backend.html))
        {
            import format_preview : formatDocumentForSink;

            if (const err = formatDocumentForSink(pipeline, doc,
                    view.formatWidth, view.formatter))
                throw new Exception(err);
        }

        trace(i"document");
        return doc;
    }

    return renderDocument(backend, opt, &loadView, labels, theme, registry, cache,
        &pipeline, loc);
}

int executeDiff(in HueCli root, in Diff diff)
{
    ref const(HueConfig) eff = effectiveConfig();
    const labels = LabelSet.standard();
    const theme = resolveNamedTheme(eff.appearance.theme, labels);

    auto registry = defaultRegistry();
    auto cache = TsConfigCache.create(&registry, labels);
    auto pipeline = DocumentPipeline(&registry, &cache, false, false,
        false, eff.diff.ignoreWhitespace, eff.diff.structural,
        parseCommutative(diff.diff.diffCommutative));
    pipeline.fetchUrl = (string url) => fetchUrlText(url);
    pipeline.diffContext = eff.diff.context;
    pipeline.minPairSimilarity = eff.diff.minPairSimilarity;
    pipeline.maxEditDistance = eff.diff.maxEditDistance;

    const backend = diff.sink.resolveBackend(root.gui);

    auto opt = viewRenderOptionsOf(eff);
    opt.native = root.native; // not a config layer: a run's diagnostics

    Document loadDiff() @system
    {
        Document doc;
        import std.file : exists, isFile;

        static bool isFilePath(string p) @system
        {
            try
                return p.exists && p.isFile;
            catch (Exception)
                return false;
        }

        if (!diff.staged && diff.targets.length > 1 && isFilePath(diff.targets[0])
            && isFilePath(diff.targets[1]))
            doc = diff.diff.diffPreview && isMarkdownPath(diff.targets[0])
                && isMarkdownPath(diff.targets[1])
                ? pipeline.loadDiffPreview(diff.targets[0], diff.targets[1])
                : pipeline.loadDiffPair(diff.targets[0], diff.targets[1]);
        else
        {
            string revspec;
            string[] filters;
            foreach (a; diff.targets)
                if (revspec.length == 0 && !isFilePath(a))
                    revspec = a;
                else
                    filters ~= a;
            doc = diff.diff.diffPreview
                ? pipeline.loadGitDiffPreview(revspec, diff.staged, filters)
                : pipeline.loadGitDiff(revspec, diff.staged, filters);
        }
        return doc;
    }

    return renderDocument(backend, opt, &loadDiff, labels, theme, registry, cache,
        &pipeline);
}

int executePr(in HueCli root, in Pr pr)
{
    ref const(HueConfig) eff = effectiveConfig();
    const labels = LabelSet.standard();
    const theme = resolveTheme(namedTheme(eff.appearance.theme), labels);

    auto registry = defaultRegistry();
    auto cache = TsConfigCache.create(&registry, labels);
    auto pipeline = DocumentPipeline(&registry, &cache, false, false,
        false, eff.diff.ignoreWhitespace, eff.diff.structural,
        parseCommutative(pr.diff.diffCommutative));
    pipeline.fetchUrl = (string url) => fetchUrlText(url);
    pipeline.diffContext = eff.diff.context;
    pipeline.minPairSimilarity = eff.diff.minPairSimilarity;
    pipeline.maxEditDistance = eff.diff.maxEditDistance;

    const backend = pr.sink.resolveBackend(root.gui);

    auto opt = viewRenderOptionsOf(eff);
    opt.native = root.native; // not a config layer: a run's diagnostics

    // The fetch is a network round trip: the workspace makes it once, in the
    // run's prepare phase (hue plan `H4`).
    Document loadPr() @system
    {
        Document doc;
        import forge_client : fetchPullRequest;
        import std.conv : text;

        auto fetched = fetchPullRequest(pr.pr);
        if (fetched.hasError)
            throw new Exception(fetched.error.toString());
        const got = fetched.value;
        doc = pipeline.fromPatchSource(null,
            text(got.repo.owner, "/", got.repo.name, " #",
                got.pr.number), got.patch);
        doc.diffSession.header = prHeader(registry, got.pr);
        // `DCM6`: comments drafted here are this pull request's, submitted to it.
        doc.reviewTarget = text(got.repo.host, "/", got.repo.owner, "/", got.repo.name,
            "#", got.pr.number);
        doc.reviewHead = got.pr.headSha;
        doc.diffSession.threads = prThreads(registry, got.threads);
        if (got.threadsNote.length)
            warning(i"review threads unavailable: $(got.threadsNote)");
        return doc;
    }

    return renderDocument(backend, opt, &loadPr, labels, theme, registry, cache,
        &pipeline);
}

/// Resolves a theme by name or file against `labels`, warning and falling back to
/// the default dark theme when it is neither — the `--theme` policy, shared with
/// `--dark-theme`.
private ResolvedTheme resolveNamedTheme(string name, LabelSet labels)
    => resolveTheme(namedTheme(name), labels);

/**
The theme `spec` names: a built-in by name, else a DTCG theme file at that
path (`sparkles.ui.theme_file.themeNamed`, the lookup every `--theme` shares).
When it is neither, or the file is malformed, the warning says why and the
default dark theme stands in.
*/
private immutable(Theme) namedTheme(string spec)
{
    import sparkles.ui.theme_file : themeNamed;

    auto t = themeNamed(spec);
    if (t.hasValue)
        return *t.value;
    warning(i"theme '$(spec)': $(t.reason); falling back to the default dark theme");
    return builtinDark;
}

/// `true` when the run's HTML leaves its rules to a **shared stylesheet**
/// rather than a per-page `<style>` block: either a second theme has to be
/// scoped (`--dark-theme`) or the caller named an href to link.
private bool usesSharedStylesheet(in Gallery g) @safe pure nothrow @nogc
    => g.darkTheme.length != 0 || g.stylesheet.length != 0;

/**
Batch-extracts an eager twoslash payload for every `.d` entry in `set` —
`twoslash-extract --dub --stdout`, not `--serve`. Committed `*.twoslash.json`
payloads are left for `loadTwoslashFile` at render time. A missing extractor
or a failed analysis drops that entry (`GAL9`).

`jobs` extractions run at once (0 = `hwParallelism`). Results are folded back
in set order, so the page set and index order do not depend on completion
order — the page *contents* are not reproducible either way, see the note in
the body.
*/
private TwoslashReturn[string] extractTwoslashSources(ref SourceSet set,
    uint jobs) @system
{
    import sparkles.docs.source_set : SourceEntry, isDSource, isTwoslashPayload, twoslashTally;

    TwoslashReturn[string] payloads;
    version (Posix)
    {
        import core.atomic : atomicOp;
        import live_types : extractTwoslash, liveTypesBinary;
        import sparkles.base.hw_caps : hwParallelism;
        import std.parallelism : parallel, TaskPool;
        import std.range : iota;

        if (!liveTypesBinary().length)
        {
            size_t dropped;
            SourceEntry[] kept;
            foreach (ref e; set.entries)
            {
                if (isTwoslashPayload(e.path))
                    kept ~= e;
                else
                    ++dropped;
            }
            if (dropped)
                stderr.writeln("hue: twoslash-extract not found on PATH ",
                    "(build it, or set $SPARKLES_TWOSLASH_EXTRACT); ",
                    "skipping ", dropped, " .d source(s)");
            set.entries = kept;
            set.index = 0;
            return payloads;
        }

        // Which entries need an analysis, in set order.
        size_t[] dAt;
        foreach (i, ref e; set.entries)
            if (isDSource(e.path))
                dAt ~= i;

        // One `twoslash-extract` per file, several at a time. Each is a whole
        // DMD analysis in its own process (`PRJ13`), so this is process-level
        // parallelism with nothing shared — no tree-sitter cache is touched
        // here, and rendering stays single-threaded below.
        // A plain result record rather than `Expected`, which disables default
        // construction and so cannot back a preallocated array.
        static struct Extracted
        {
            TwoslashReturn value;
            string error;
        }

        auto results = new Extracted[dAt.length];
        const workers = jobs ? jobs : hwParallelism();
        shared size_t done;
        if (dAt.length)
        {
            auto pool = new TaskPool(workers > 1 ? workers - 1 : 0);
            scope (exit)
                pool.finish(true);
            foreach (k; pool.parallel(iota(dAt.length), 1))
            {
                auto r = extractTwoslash(set.entries[dAt[k]].path,
                    build: dubBuildFor(set.entries[dAt[k]].path, effectiveConfig().dub).build);
                results[k] = r.hasError
                    ? Extracted(TwoslashReturn.init, r.error)
                    : Extracted(r.value, null);
                // Completion order, not start order: with N in flight there is
                // no meaningful "now starting" line to print.
                const n = atomicOp!"+="(done, 1);
                synchronized
                    stderr.writeln("hue: extracted ", set.entries[dAt[k]].path,
                        " (", n, "/", dAt.length, ")");
            }
        }

        // Fold back in set order, so which pages exist and how the index is
        // ordered never depend on completion order.
        //
        // That is as far as this can go: the pages themselves are not
        // reproducible run-to-run even at `--jobs 1`, because the extractor
        // is not. Three sequential `twoslash-extract --stdout` runs over one
        // unchanged file produce three different payloads — the hover for a
        // template instance names whichever `__unittest_LNNN_C1` DMD's
        // instance cache walks to first. Nothing here can fix that; it is
        // upstream of the seam (`PRJ13`).
        SourceEntry[] kept;
        size_t k;
        foreach (i, ref e; set.entries)
        {
            if (!isDSource(e.path))
            {
                kept ~= e;
                continue;
            }
            auto res = results[k++];
            if (res.error.length)
            {
                stderr.writeln("hue: skipping '", e.path, "': ", res.error);
                continue;
            }
            e.summary = twoslashTally(res.value.nodes);
            payloads[e.path] = res.value;
            kept ~= e;
        }
        set.entries = kept;
        set.index = 0;
    }
    else
    {
        SourceEntry[] kept;
        foreach (ref e; set.entries)
            if (isTwoslashPayload(e.path))
                kept ~= e;
        if (kept.length != set.entries.length)
            stderr.writeln("hue: batch twoslash extract is not available on this ",
                "platform; skipping .d sources");
        set.entries = kept;
        set.index = 0;
    }
    return payloads;
}

/// The payload `renderOne` paints: a batch-extracted `.d` source, or a
/// committed `*.twoslash.json` loaded from disk.
private TwoslashReturn twoslashPayloadFor(in SourceEntry e,
    TwoslashReturn[string] payloads) @system
{
    if (auto p = e.path in payloads)
        return *p;
    auto twRes = loadTwoslashFile(e.path);
    if (twRes.hasError)
        throw new Exception(twRes.error.toString);
    return twRes.value;
}

int executeGallery(in HueCli root, in Gallery gallery)
{
    import sparkles.docs.fragment : FragmentOptions, plainFragment, twoslashFragment;
    import sparkles.docs.options : ChromePalette, GalleryOptions, themeChrome;
    import sparkles.docs.page_shell : writeGallery;
    import sparkles.docs.source_set : collectSources, SourceEntry;
    import std.path : buildPath;
    import sparkles.docs.assets : stylesheetAssetPath, StylesheetContent, themeStylesheet,
        writeStylesheetAsset, writeStylesheetFile;

    string dir = gallery.dir.length ? gallery.dir : ".";
    bool twoslash = gallery.twoslash || root.overlay.twoslash.length != 0;
    auto set = collectSources(dir, twoslash, gallery.recursive, gallery.root);
    TwoslashReturn[string] payloads;
    if (twoslash)
        payloads = extractTwoslashSources(set, gallery.jobs);
    if (set.empty)
        warning(i"no renderable files in '$(dir)' — writing an empty gallery index");

    const themeName = effectiveConfig().appearance.theme;
    const labels = LabelSet.standard();
    const theme = resolveTheme(namedTheme(themeName), labels);

    const dark = gallery.darkTheme.length
        ? resolveNamedTheme(gallery.darkTheme, labels) : ResolvedTheme.init;

    // A shared stylesheet replaces the per-page `<style>` block: at gallery
    // scale that copy is paid once per page, and a second theme cannot live in
    // a per-page block at all (its rules need an `html.dark` scope).
    const sharedCss = usesSharedStylesheet(gallery);
    const fragOpt = FragmentOptions(embedStyles: !sharedCss);

    auto registry = defaultRegistry();
    auto cache = TsConfigCache.create(&registry, labels);

    string renderOne(in SourceEntry e)
    {
        SharedBuffer!HighlightEvent ev;
        if (twoslash)
        {
            const tw = twoslashPayloadFor(e, payloads);
            if (highlightInjected(cache, tw.effectiveLanguage, tw.code, ev).hasError)
                ev ~= HighlightEvent.sourceSpan(0, tw.code.length);
            return twoslashFragment(tw, ev[], theme, cache, fragOpt);
        }
        const src = readText(e.path);
        const lang = canonicalLanguageOfPath(e.path);
        if (highlightInjected(cache, lang, src, ev).hasError)
            ev ~= HighlightEvent.sourceSpan(0, src.length);
        return plainFragment(src, ev[], theme, fragOpt);
    }

    const outDir = gallery.outDir.length ? gallery.outDir : buildPath(dir, "html");

    // The page surround comes from the theme (`GAL6`) — the same source the
    // `.syn-root` rule comes from, so the pane and the surround cannot drift.
    const chrome = themeChrome(theme);
    const darkChrome = gallery.darkTheme.length
        ? themeChrome(dark) : ChromePalette.init;

    // The stylesheet the pages need. `--stylesheet` names an href the caller
    // will serve; otherwise a shared run self-hosts one beside the pages, so a
    // gallery is portable on its own.
    const css = sharedCss || gallery.emitStylesheet.length
        ? themeStylesheet(theme, dark, StylesheetContent(twoslash: twoslash))
        : null;
    string href = gallery.stylesheet;
    if (sharedCss && href.length == 0)
    {
        // Self-host beside the pages and link it *relatively*: the gallery has
        // to keep working wherever it is copied or served from, so the href is
        // the in-tree asset path, not the absolute file the writer returns.
        writeStylesheetAsset(outDir, css);
        href = stylesheetAssetPath;
    }
    if (gallery.emitStylesheet.length)
        writeStylesheetFile(gallery.emitStylesheet, css);

    // The docs-site sidebar on every page (`DOC8`): load the tree once, render
    // it once, and every page splices the same markup. A missing or malformed
    // file is a hard error — a silently absent sidebar would ship as a visual
    // regression no exit code reports.
    string sidebarHtml;
    if (gallery.sidebar.length)
    {
        import sparkles.docs.sidebar : loadSidebarFile, sidebarNav;

        auto loaded = loadSidebarFile(gallery.sidebar);
        if (loaded.hasError)
        {
            stderr.writeln("hue: cannot load sidebar ", gallery.sidebar, ": ",
                loaded.error);
            return 1;
        }
        sidebarHtml = sidebarNav(loaded.value, gallery.siteBase);
    }

    const gopt = twoslash
        ? GalleryOptions(
            titlePrefix: "twoslash",
            heading: "twoslash overlay examples",
            indexTitle: "twoslash examples",
            blurb: "Rendered by <code>hue gallery --twoslash</code>. Open one and " ~
                "hover the underlined tokens to see the popups.",
            chrome: chrome, darkChrome: darkChrome, stylesheetHref: href,
            repoUrl: gallery.repoUrl, repoPrefix: gallery.repoPrefix,
            sidebarHtml: sidebarHtml)
        : GalleryOptions(
            titlePrefix: "hue",
            heading: "hue gallery",
            blurb: "Rendered by <code>hue gallery</code>.",
            chrome: chrome, darkChrome: darkChrome, stylesheetHref: href,
            repoUrl: gallery.repoUrl, repoPrefix: gallery.repoPrefix,
            sidebarHtml: sidebarHtml);

    const n = writeGallery(set, outDir, gopt, &renderOne);
    stderr.writeln("hue: wrote ", n, " page(s) + index.html to ", outDir);
    return 0;
}

/**
`hue site` (`DSC1`–`DSC3`, `DSC6`): discovery over the docs' published
markdown, the mirrored listing pages under `--out`, and `manifest.json` — the
contract the VitePress build reads (`DSC4`). The rendering is the gallery
pipeline with two site-specific turns: the stylesheet is always shared and
self-hosted (hundreds of pages), and a failed twoslash extraction degrades
that `.d` file to a plain listing rather than dropping the page — a hole in
the site is worse than a plain page.
*/
int executeSite(in HueCli root, in Site cmd)
{
    import site : discoverSite;
    import sparkles.docs.assets : stylesheetAssetPath, StylesheetContent,
        themeStylesheet, writeStylesheetAsset;
    import sparkles.docs.fragment : FragmentOptions, plainFragment, twoslashFragment;
    import sparkles.docs.options : ChromePalette, GalleryOptions, themeChrome;
    import sparkles.docs.page_shell : writeGallery;
    import sparkles.docs.sidebar : docsConfigPath, loadDocsConfig, loadSidebarFile,
        SidebarItem;
    import sparkles.docs.site : loadSiteConfig, manifestJson, SiteConfig,
        siteConfigPath;
    import sparkles.docs.site_tree : buildSiteTree;
    import sparkles.docs.source_set : isDSource, isTwoslashPayload, SourceEntry,
        SourceSet;
    import std.file : exists, mkdirRecurse, write;
    import std.path : absolutePath, buildNormalizedPath, buildPath;

    const repoRoot = (cmd.repoRoot.length ? cmd.repoRoot : ".")
        .absolutePath.buildNormalizedPath;

    SiteConfig cfg;
    const cfgPath = cmd.config.length ? cmd.config : buildPath(repoRoot, siteConfigPath);
    if (cfgPath.exists)
    {
        auto loaded = loadSiteConfig(cfgPath);
        if (loaded.hasError)
        {
            stderr.writeln("hue: cannot load site config ", cfgPath, ": ", loaded.error);
            return 1;
        }
        cfg = loaded.value;
    }
    else if (cmd.config.length)
    {
        stderr.writeln("hue: site config not found: ", cfgPath);
        return 1;
    }
    cfg = cfg.withDefaults;

    string[] srcExclude;
    if (buildPath(repoRoot, docsConfigPath).exists)
    {
        auto dc = loadDocsConfig(repoRoot);
        if (dc.hasError)
        {
            stderr.writeln("hue: cannot load ", docsConfigPath, ": ", dc.error);
            return 1;
        }
        srcExclude = dc.value.srcExclude;
    }

    auto disc = discoverSite(repoRoot, cfg, srcExclude);
    auto set = disc.set;
    if (set.empty)
        warning(i"no source files discovered from the docs under '$(repoRoot)'");

    // `DSC6`: twoslash is on for `.d` listings. Extraction runs over the `.d`
    // subset; success folds the node tally back, failure leaves the entry a
    // plain listing (the gallery drops it instead — `GAL9` — but a site page
    // linked from prose must exist).
    const twoslash = !cmd.noTwoslash;
    TwoslashReturn[string] payloads;
    if (twoslash)
    {
        SourceSet dSet;
        foreach (ref e; set.entries)
            if (isDSource(e.path))
                dSet.entries ~= e;
        payloads = extractTwoslashSources(dSet, cmd.jobs);
        string[string] tallies;
        foreach (ref e; dSet.entries)
            tallies[e.path] = e.summary;
        foreach (ref e; set.entries)
            if (auto t = e.path in tallies)
                e.summary = *t;
    }

    const labels = LabelSet.standard();
    const theme = resolveTheme(namedTheme(root.theme), labels);
    const dark = cmd.darkTheme.length
        ? resolveNamedTheme(cmd.darkTheme, labels) : ResolvedTheme.init;

    // A site always leaves the rules to one shared, self-hosted stylesheet.
    const fragOpt = FragmentOptions(embedStyles: false);

    auto registry = defaultRegistry();
    auto cache = TsConfigCache.create(&registry, labels);

    bool[string] written;
    string renderOne(in SourceEntry e)
    {
        SharedBuffer!HighlightEvent ev;
        string html;
        if (twoslash && (isTwoslashPayload(e.path) || (e.path in payloads) !is null))
        {
            const tw = twoslashPayloadFor(e, payloads);
            if (highlightInjected(cache, tw.effectiveLanguage, tw.code, ev).hasError)
                ev ~= HighlightEvent.sourceSpan(0, tw.code.length);
            html = twoslashFragment(tw, ev[], theme, cache, fragOpt);
        }
        else
        {
            const src = readText(e.path);
            const lang = canonicalLanguageOfPath(e.path);
            if (highlightInjected(cache, lang, src, ev).hasError)
                ev ~= HighlightEvent.sourceSpan(0, src.length);
            html = plainFragment(src, ev[], theme, fragOpt);
        }
        // Success mark for the manifest: only pages that actually rendered are
        // routes (`DSC2`); a failure is already on stderr via writeGallery.
        written[e.relPath] = true;
        return html;
    }

    const outDir = cmd.outDir.length
        ? cmd.outDir : buildPath(repoRoot, "docs", "public", "src");
    const chrome = themeChrome(theme);
    const darkChrome = cmd.darkTheme.length ? themeChrome(dark) : ChromePalette.init;
    mkdirRecurse(outDir);
    cast(void) writeStylesheetAsset(outDir,
        themeStylesheet(theme, dark, StylesheetContent(twoslash: twoslash)));

    // The sidebar is the site's own file **explorer** (`DOC11`), with the
    // docs-site nav — the repository's sidebar.json, by default — nested
    // under its `docs/` node (`DOC8`).
    string sidebarPath = cmd.sidebar;
    if (sidebarPath == "auto")
    {
        const def = buildPath(repoRoot, "docs", ".vitepress", "sidebar.json");
        sidebarPath = def.exists ? def : null;
    }
    SidebarItem[] docsNav;
    if (sidebarPath.length)
    {
        import sparkles.docs.site : augmentWithListingDirs, sidebarJson;
        import std.file : write;

        auto loaded = loadSidebarFile(sidebarPath);
        if (loaded.hasError)
        {
            stderr.writeln("hue: cannot load sidebar ", sidebarPath, ": ", loaded.error);
            return 1;
        }
        // One augmentation, in D (`DSC7`): the explorer's docs/ node renders
        // this tree inline (listing routes become relative file subtrees,
        // `DOC11`), and the same tree is written beside the manifest so the
        // VitePress config READS it for the site's own sidebar instead of
        // re-implementing the merge.
        string[] navDirs;
        foreach (ref const node; buildSiteTree(set.entries).nodes)
            navDirs ~= node.relPath;
        docsNav = augmentWithListingDirs(loaded.value, navDirs);
        write(buildPath(outDir, "sidebar.json"), sidebarJson(docsNav));
    }

    const gopt = GalleryOptions(
        titlePrefix: cmd.titlePrefix,
        heading: "source listings",
        blurb: "Source listings rendered by <code>hue site</code>.",
        chrome: chrome, darkChrome: darkChrome, stylesheetHref: stylesheetAssetPath,
        repoUrl: cmd.repoUrl, explorerSidebar: true, siteBase: cmd.siteBase);

    const n = writeGallery(set, outDir, gopt, &renderOne, docsNav);

    // `manifest.json` (`DSC2`): only pages that rendered are routes; the dirs
    // are the written tree's — the same one the index pages were written for.
    SourceEntry[] wrote;
    foreach (ref e; set.entries)
        if (e.relPath in written)
            wrote ~= e;
    string[] files;
    foreach (ref e; wrote)
        files ~= e.relPath;
    string[] dirs;
    foreach (ref node; buildSiteTree(wrote).nodes)
        dirs ~= node.relPath;
    write(buildPath(outDir, "manifest.json"), manifestJson(files, dirs, disc.skipped));

    stderr.writeln("hue: wrote ", n, " page(s), ", dirs.length,
        " index(es) + manifest.json to ", outDir);
    return 0;
}

int executeTheme(in HueCli root, in ThemeCmd cmd)
{
    import std.stdio : writeln;

    if (cmd.list || cmd.name.length == 0)
    {
        writeln("Available themes:");
        foreach (name; builtinThemes.byKey)
            writeln("  ", name);
        return 0;
    }

    import sparkles.ui.dtcg : writeDtcg;
    import sparkles.ui.theme_file : exportTheme, themeNamed;
    import std.stdio : stdout;

    auto t = themeNamed(cmd.name);
    if (t.hasError)
    {
        stderr.writeln("hue: theme '", cmd.name, "': ", t.reason);
        return 1;
    }
    if (cmd.exportTokens)
    {
        auto w = stdout.lockingTextWriter;
        writeDtcg(w, exportTheme(*t.value));
        return 0;
    }
    writeln("Theme '", t.value.name, "':");
    writeln("  Foreground: ", t.value.defaultFg);
    writeln("  Background: ", t.value.defaultBg);
    return 0;
}

int executeOverlay(in HueCli root, in OverlayCmd cmd)
{
    printOverlayKinds();
    return 0;
}

int executeConfig(in HueCli root, in ConfigCmd cmd)
{
    import std.array : appender;
    import std.stdio : writeln;

    const action = cmd.show ? "show" : cmd.action;
    switch (action)
    {
        case "show":
        {
            // CFG10: every effective setting with the origin that supplied
            // it — the five layers made observable.
            import settings_io : renderConfigShow;

            auto w = appender!string;
            renderConfigShow(w, loadedConfig(), changedOnly: cmd.changed);
            write(w[]);
            return 0;
        }
        case "write":
        {
            // CFG13: the commented starting file, from the same reflection
            // `show` renders — the two cannot disagree.
            import std.file : exists, mkdirRecurse, fileWrite = write;
            import std.path : dirName;
            import settings_io : renderStarterConfig;

            const path = loadedConfig().userFilePath;
            if (!path.length)
            {
                stderr.writeln("hue: no writable config location (no config dir; pass --config)");
                return 1;
            }
            if (path.exists && !cmd.force)
            {
                stderr.writeln("hue: ", path,
                    " already exists — pass --force to overwrite");
                return 1;
            }
            auto w = appender!string;
            renderStarterConfig(w);
            try
            {
                const dir = path.dirName;
                if (dir.length && dir != ".")
                    mkdirRecurse(dir);
                fileWrite(path, w[]);
            }
            catch (Exception e)
            {
                stderr.writeln("hue: ", e.msg);
                return 1;
            }
            writeln("wrote ", path);
            return 0;
        }
        case "save":
            // CFG11's machinery lands with the settings pane: a bare CLI
            // process has no session toggles to persist.
            stderr.writeln("hue: `config save` persists a session's runtime " ~
                "toggles — run it from inside hue, not the bare CLI");
            return 1;
        default:
            stderr.writeln("hue: unknown config action '", action,
                "' (show | write | save)");
            return 1;
    }
}

/**
Renders the document `load` produces on `backend`. The one-shot sinks load it
at once; the workspace loads it in the run's prepare phase (hue plan `H4`,
`HST21`), once the window is past the glibc decision, so a re-exec never
reads standard input or fetches a pull request twice. A loader that throws
has its message printed and the run fails.
*/
private int renderDocument(Backend backend, in ViewRenderOptions opt,
    scope Document delegate() @system load,
    in LabelSet labels, in ResolvedTheme theme, ref GrammarRegistry registry,
    ref TsConfigCache cache, scope DocumentPipeline* pipeline,
    const SourceLoc loc = SourceLoc.init)
{
    if (backend == Backend.gui || backend == Backend.tui)
        // The window runs the workspace, as the terminal does.
        return runTuiSink(opt, load, labels, theme, cache, pipeline, loc,
            window: backend == Backend.gui);

    Document doc;
    if (!loadOrSay(load, doc))
        return 1;
    final switch (backend)
    {
        case Backend.gui:
        case Backend.tui:
            assert(0, "the workspace's, above");
        case Backend.html:
            return runHtmlSink(doc, theme, registry, cache,
                opt.diffLayout, opt.gutter, opt.lineNumbers, loc,
                opt.diffShowFormatting, opt.diffChrome);
        case Backend.ansi:
            return runAnsiSink(opt, doc, theme, cache, loc);
    }
}

// A loader's document, or its failure said on standard error.
private bool loadOrSay(scope Document delegate() @system load, out Document doc) @system
{
    try
        doc = load();
    catch (Exception e)
    {
        stderr.writeln("hue: ", e.msg);
        return false;
    }
    return true;
}

// `FPR10`: fork the format zygote for the interactive views while the
// process is still single-threaded (the fork-safety window) — in the run's
// prepare phase, so a re-exec does not leave one behind. A refusal is
// quiet: the preview falls back to its worker-thread backend.
private void forkFormatZygote() @system
{
    version (HueDmdFmt)
    {
        import format_dmd : startFormatForkServer;

        auto forkSpan = traceSpan!"formatFork"();
        cast(void) startFormatForkServer();
    }
}

// ── Helper Utilities ────────────────────────────────────────────────────────





private int runDirectoryTarget(string dir, bool twoslash, string themeName,
    bool isHtml, string outDirParam) @system
{
    import std.path : buildPath;
    import std.stdio : writeln;

    import sparkles.docs.fragment : plainFragment, twoslashFragment;
    import sparkles.docs.options : GalleryOptions, themeChrome;
    import sparkles.docs.page_shell : writeGallery;
    import sparkles.docs.source_set : collectSources, SourceEntry;

    auto set = collectSources(dir, twoslash);
    TwoslashReturn[string] payloads;

    if (!isHtml)
    {
        if (set.empty)
        {
            stderr.writeln("hue: no renderable files in '", dir, "'");
            return 1;
        }
        foreach (ref const e; set.entries)
            writeln(e.name, "  ", e.summary);
        stderr.writeln("hue: ", set.length, " document(s); add --html [--out <dir>] " ~
            "or use 'hue gallery " ~ dir ~ "' to render them as a gallery");
        return 0;
    }

    if (twoslash)
        // `view <dir> --html --overlay twoslash`: no --jobs of its own, so auto.
        payloads = extractTwoslashSources(set, 0);
    if (set.empty)
        warning(i"no renderable files in '$(dir)' — writing an empty gallery index");

    const labels = LabelSet.standard();
    const theme = resolveTheme(namedTheme(themeName), labels);

    auto registry = defaultRegistry();
    auto cache = TsConfigCache.create(&registry, labels);

    string renderOne(in SourceEntry e)
    {
        SharedBuffer!HighlightEvent ev;
        if (twoslash)
        {
            const tw = twoslashPayloadFor(e, payloads);
            if (highlightInjected(cache, tw.effectiveLanguage, tw.code, ev).hasError)
                ev ~= HighlightEvent.sourceSpan(0, tw.code.length);
            return twoslashFragment(tw, ev[], theme, cache);
        }
        const src = readText(e.path);
        const lang = canonicalLanguage(e.path.extension.chompPrefix("."));
        if (highlightInjected(cache, lang, src, ev).hasError)
            ev ~= HighlightEvent.sourceSpan(0, src.length);
        return plainFragment(src, ev[], theme);
    }

    const outDir = outDirParam.length ? outDirParam : buildPath(dir, "html");

    // The page surround comes from the theme (`GAL6`) — the same source the
    // `.syn-root` rule comes from, so the pane and the surround cannot drift.
    const chrome = themeChrome(theme);
    const opt = twoslash
        ? GalleryOptions(
            titlePrefix: "twoslash",
            heading: "twoslash overlay examples",
            indexTitle: "twoslash examples",
            blurb: "Rendered by <code>hue --twoslash --html</code>. Open one and " ~
                "hover the underlined tokens to see the popups.",
            chrome: chrome)
        : GalleryOptions(
            titlePrefix: "hue",
            heading: "hue gallery",
            blurb: "Rendered by <code>hue --html</code>.",
            chrome: chrome);

    const n = writeGallery(set, outDir, opt, &renderOne);
    stderr.writeln("hue: wrote ", n, " page(s) + index.html to ", outDir);
    return 0;
}

private DiffViewOptions htmlDiffOptions(DiffLayout layout,
    bool showFormatting = false, bool chrome = true) @safe pure nothrow @nogc
{
    DiffViewOptions opt;
    opt.layout = layout;
    opt.foldFormattingOnly = !showFormatting;
    opt.chrome = chrome;
    return opt;
}




private SessionHeader prHeader(ref GrammarRegistry reg, in PullRequest pr) @system
{
    import sparkles.syntax.md.model : extractMarkdown;

    SessionHeader h = {
        present: true,
        title: pr.title,
        state: pr.draft ? "draft" : pr.state,
        author: pr.author,
        baseRef: pr.baseRef,
        headRef: pr.headRef,
    };
    if (pr.description.length)
        h.description = extractMarkdown(reg, pr.description);
    return h;
}

private AnchoredThread[] prThreads(ref GrammarRegistry reg,
    in CommentThread[] threads) @system
{
    import sparkles.syntax.md.model : extractMarkdown;

    AnchoredThread[] out_;
    foreach (ref t; threads)
    {
        AnchoredThread a = {
            path: t.path,
            line: t.line,
            oldSide: t.side == ThreadSide.oldSide,
            resolved: t.resolved,
            outdated: t.outdated,
        };
        foreach (ref c; t.comments)
            a.comments ~= ThreadComment(c.author, shortDate(c.createdAt),
                c.body_.length ? extractMarkdown(reg, c.body_) : MdDoc.init);
        out_ ~= a;
    }
    return out_;
}

private string shortDate(string iso) @safe pure nothrow
    => iso.length >= 10 ? iso[0 .. 10] : iso;



private bool isMarkdownPath(string path) @safe
    => canonicalLanguage(path.extension.chompPrefix(".")) == "markdown";

/**
hue's credits document (`TPG17`): `share/hue/credits/hue.md` beside an
installed executable (staged with its licence texts), else the repository's
`docs/credits/` for a build run from the tree. Empty when none is found.
*/
string creditsDocument() @system
{
    import std.file : exists;
    import std.path : buildNormalizedPath, dirName;
    import sparkles.base.driver_libc : thisProgramPath;

    const bin = thisProgramPath.dirName;
    foreach (dir; ["../share/hue/credits", "../../../docs/credits"])
    {
        const doc = buildNormalizedPath(bin, dir, "hue.md");
        if (doc.exists)
            return doc;
    }
    return null;
}

/// A URL's text over the forge client, for the document pipeline: the viewer
/// library makes no requests of its own (`UIA14`).
private string fetchUrlText(string url) @system
{
    import forge_client : fetchUrl;

    auto res = fetchUrl(url);
    if (res.hasError)
        throw new Exception(res.error.toString);
    return res.value;
}

private GrammarRegistry defaultRegistry() @safe
{
    version (Android)
    {
        import android_glue : androidDataDir;
        import android_paths : grammarQueriesRoot;

        return GrammarRegistry.fromSonames(grammarQueriesRoot(androidDataDir()));
    }
    else
        return GrammarRegistry.fromEnvironment();
}

// The configuration resolved once in `main` for this invocation. A module
// global rather than a field threaded through every `executeX(in HueCli, …)`
// signature: every reader lives in this module, and the interactive shells
// will get their own explicitly-threaded handle (the settings pane's store).
private LoadedConfig gConfig;

/// The runtime store the interactive shells share: the settings pane
/// mutates `gStore.resolved`, saves rewrite the user overlay (`SET*`).
private ConfigStore gStore;

/// The effective five-layer configuration for this invocation (`CFG2`).
ref const(LoadedConfig) loadedConfig() @safe nothrow @nogc => gConfig;

/// ditto
ref const(HueConfig) effectiveConfig() @safe nothrow @nogc => gConfig.effective;


/**
`DST2`/`DST5`: produces the diff on screen again once a stage or a save has
changed the working tree under it, from the source it was produced from.
`null` when it cannot be: a piped patch, a forge's, or no pipeline.
*/
private Document delegate() @system diffReloader(DocumentPipeline* pipeline,
    in Document doc) @system
{
    if (pipeline is null || !(doc.diffSession.stageable || doc.diffSession.editable)
        || doc.diffSource.kind == DiffSource.Kind.none)
        return null;
    auto pl = pipeline;
    const source = doc.diffSource;
    return delegate Document() @system => pl.reloadDiff(source);
}

/**
`DCM5`: opens the review state of `doc`'s repository and applies it to
`doc`: its comments, folds and viewed marks. `reload` is wrapped so every
document it produces again gets them too. `null` when `doc` is no git diff.
*/
private ReviewSession openReview(ref Document doc, DocumentPipeline* pipeline,
    ref Document delegate() @system reload) @system
{
    import sparkles.base.logger : warning;
    import sparkles.syntax.md.model : extractMarkdown, MdDoc;

    if (pipeline is null)
        return null;
    auto pl = pipeline;
    auto review = ReviewSession.open(doc,
        (string md) => md.length ? extractMarkdown(*pl.registry, md) : MdDoc.init);
    if (review is null)
        return null;
    if (review.error.length)
        warning(i"review state: $(review.error)");
    review.apply(doc);
    if (reload !is null)
    {
        auto inner = reload;
        reload = delegate Document() @system {
            auto fresh = inner();
            review.apply(fresh);
            return fresh;
        };
    }
    return review;
}
int main(string[] args)
{
    version (Android)
    {
        import android_glue : loadDebugEnv;

        loadDebugEnv();
    }

    // `--list-keys` prints from `beforeRun`, once the overlay is in, and must
    // then skip the subcommand — which only a non-zero return does.
    bool listedKeys;
    const rc = runCli!HueCli(args, (ref parsed) {
        version (Android)
        {
            import android_glue : extractAssetsIfNeeded, installLogcatSink;

            installLogcatSink(parsed.logLevel);
            if (!extractAssetsIfNeeded())
                warning(i"hue: asset bundle missing — plain text, built-in document only");
        }

        trace(i"parseCli");

        // Resolve defaults → user file → project file → env → CLI before any
        // subcommand runs; load failures degrade to located warnings (CFG8).
        gConfig = loadConfigFor(parsed);
        gStore = ConfigStore.from(gConfig);
        foreach (w; gConfig.warnings)
            warning(i"$(w)");

        // CFG6: publish the merged binding table before any backend starts, so
        // resolution, the guide and `bindingsAt` all read the user's keys.
        if (gConfig.effective.keys.length)
        {
            import keymap : hueBindings, installBindings;
            import keymap_config : applyKeysOverlay;

            installBindings(applyKeysOverlay(hueBindings, gConfig.effective.keys,
                (string w) @safe { warning(i"$(w)"); }));
        }
        trace(i"config");

        if (parsed.listKeys) // `KBD6`: the effective table, overlay included
        {
            import std.stdio : stdout;
            import keymap : writeKeys;

            auto w = stdout.lockingTextWriter;
            writeKeys(w);
            listedKeys = true;
            return 1;
        }
        return 0;
    });
    return listedKeys ? 0 : rc;
}

// ── The four sinks — each a `final switch` over the document's kind ─────────

/// Static ANSI to stdout (piped / redirected / non-tty).
private int runAnsiSink(in ViewRenderOptions opt, ref Document doc,
    in ResolvedTheme theme, ref TsConfigCache cache,
    const SourceLoc loc = SourceLoc.init) @system
{
    GutterSelection gutterSel;
    if (!gutterSel.parse(opt.gutter))
        warning(i"unknown gutter channel in `$(opt.gutter)`; showing what was recognized");
    if (!opt.lineNumbers)
        gutterSel.numbers = false;

    if (doc.kind == ContentKind.twoslash && tryTwoslashCapture(doc, theme, cache))
        return 0;

    SharedBuffer!char output;
    const depth = detectColorDepth();
    const bgMode = opt.background;
    final switch (doc.kind) with (ContentKind)
    {
        case twoslash:
            renderTwoslashAnsi(doc.twoslash, doc.events, theme, cache, output,
                TwoslashAnsiOptions(depth: depth, italics: true, emitBackground: true));
            break;
        case markdown:
        case dsv:
            import sparkles.source_view.markdown : MdLinkTable, MdViewOptions,
                MdViewTheme, viewMarkdown;
            import sparkles.ui.display_list : buildDisplayList;
            import sparkles.ui.geometry : Constraints;
            import sparkles.ui.interp.cells : BgEmit, CellGrid;
            import sparkles.ui.interp.immediate : paint;
            import sparkles.ui.layout : layout;
            import sparkles.ui.style : defaultTwoslashPalette;

            const pageFg = toRgb(theme.defaults.fg, hardFallbackFg);
            const pageBg = toRgb(theme.defaults.bg, hardFallbackBg);
            MdViewOptions mopt = {
                theme: MdViewTheme.derive(theme, pageFg, pageBg),
                maxWidth: previewWidth(opt.width),
                fenceRenderer: hueFenceRenderer(&cache, &theme, pageFg),
                diffBlocks: doc.preview.decorations,
                codeOverflow: parseOverflow(opt.codeOverflow, "--code-overflow"),
                codeMaxLines: opt.codeMaxLines < 0 ? 0 : opt.codeMaxLines,
                tableOverflow: parseOverflow(opt.tableOverflow, "--table-overflow"),
                // The pager case (`DSG6`): a DSV document IS its grid, and a
                // non-interactive emit can never scroll — the whole grid
                // emits, ignoring any vertical clamp (which stays honored
                // for tables embedded in markdown documents).
                tableMaxLines: doc.kind == ContentKind.dsv ? 0
                    : opt.tableMaxLines < 0 ? 0 : opt.tableMaxLines,
                tableExtras: doc.preview.tableExtras,
            };
            // Links become real OSC 8 hyperlinks here too (`MDP26`): a
            // one-shot emit lands in a terminal just as the interactive view
            // does, so `hue view --ansi doc.md` should be as clickable.
            MdLinkTable linkTable;
            mopt.linkTable = &linkTable;
            auto tree = viewMarkdown(doc.preview.doc, mopt);
            auto frames = layout(tree, Constraints(maxW: previewWidth(opt.width)));
            const r = frames[tree.root].rect;
            auto grid = CellGrid(gridWidth(r.width, opt.width),
                gridHeight(r.height, opt.height), pageFg, pageBg);
            paint(grid, buildDisplayList(tree, frames, defaultTwoslashPalette(),
                pageFg, pageBg));
            grid.writeAnsi(output, depth,
                bgMode == BackgroundMode.full ? BgEmit.full
                : bgMode == BackgroundMode.spans ? BgEmit.spans : BgEmit.none,
                linkTable.uris);
            output ~= '\n';
            break;
        case code:
            // One sink for the `code` kind, overlay or not: the widget tree,
            // through the same display list → `CellGrid` → `writeAnsi` path
            // that markdown and diff already take.
            //
            // It used to fall back to the event-stream `renderAnsi` when no
            // overlay was attached, which meant a single flag changed how the
            // file itself rendered — `--cov` reflowed long lines, expanded
            // tabs and padded rows, and dropping the flag undid all three.
            // A viewer's output should not depend on which decorations happen
            // to be on it.
            //
            // The cost is that a plain `hue file.d` now expands tabs and pads
            // rows to the grid width, as markdown and diff always have.
            {
                import sparkles.doc_view.document : coverageTintedRanges;
                import sparkles.source_view.code : CodeViewOptions,
                    viewCodeDocumentInto;
                import sparkles.ui.widget : Builder;
                import sparkles.ui.display_list : buildDisplayList;
                import sparkles.ui.geometry : Constraints;
                import sparkles.ui.interp.cells : BgEmit, CellGrid;
                import sparkles.ui.interp.immediate : paint;
                import sparkles.ui.layout : layout;
                import sparkles.ui.style : defaultTwoslashPalette;
                import sparkles.ui.wrap : TextWrap;

                const pageFg = toRgb(theme.defaults.fg, hardFallbackFg);
                const pageBg = toRgb(theme.defaults.bg, hardFallbackBg);

                CodeViewOptions copt;
                if (doc.hasCoverage)
                    copt.tintedRanges = coverageTintedRanges(doc.coverage);
                if (loc.line > 0)
                {
                    import sparkles.source_view.search : buildLineStarts;
                    import sparkles.source_view.code : TintedRange;
                    import sparkles.ui.style : Slot;

                    auto starts = buildLineStarts(doc.source);
                    size_t sByte, eByte;
                    if (loc.byteRange(doc.source, starts, sByte, eByte))
                        copt.tintedRanges ~= TintedRange(sByte, eByte, Slot.highlight);
                }
                // A writer emitting to a stream has no pane to reflow to.
                copt.wrap = TextWrap.none;

                // The gutter is composed after the document is laid out (its
                // cells are indexed by *visual* row), so the same builder is
                // re-rooted rather than a second tree being built.
                auto b = Builder();
                const docRoot = viewCodeDocumentInto(b, doc.source, doc.events,
                    (() @trusted => &theme)(), pageFg, copt);
                auto tree = staticGutter(b, docRoot, doc, gutterSel);
                // Unconstrained, so the grid is as wide as the longest line.
                // Constraining it to `previewWidth()` with wrapping off does
                // not fit a long line — it CLIPS it, losing the tail silently.
                auto frames = layout(tree, Constraints());
                const r = frames[tree.root].rect;
                auto grid = CellGrid(gridWidth(r.width, opt.width),
                gridHeight(r.height, opt.height), pageFg, pageBg);
                paint(grid, buildDisplayList(tree, frames,
                    defaultTwoslashPalette(), pageFg, pageBg));
                grid.writeAnsi(output, depth,
                    bgMode == BackgroundMode.full ? BgEmit.full
                    : bgMode == BackgroundMode.spans ? BgEmit.spans : BgEmit.none);
                output ~= '\n';
            }
            break;
        case diff:
            import sparkles.doc_view.diff_view : viewDiffDoc;
            import sparkles.ui.display_list : buildDisplayList;
            import sparkles.ui.geometry : Constraints;
            import sparkles.ui.interp.cells : BgEmit, CellGrid;
            import sparkles.ui.interp.immediate : paint;
            import sparkles.ui.layout : layout;
            import sparkles.ui.style : defaultTwoslashPalette;

            import sparkles.doc_view.diff_view : DiffViewOptions;
            import sparkles.source_view.markdown : highlightedFenceRenderer;

            const pageFg = toRgb(theme.defaults.fg, hardFallbackFg);
            const pageBg = toRgb(theme.defaults.bg, hardFallbackBg);
            DiffViewOptions dopt;
            dopt.layout = opt.diffLayout;
            // One-shot renders have no keystroke to expand a folded hunk with,
            // so a diff that is entirely whitespace — a formatter's output,
            // say — would otherwise print nothing but the badge.
            dopt.foldFormattingOnly = !opt.diffShowFormatting;
            dopt.chrome = opt.diffChrome;
            dopt.lineNumbers = opt.lineNumbers;
            auto tree = viewDiffDoc(doc.diffDoc, dopt,
                doc.diffSides, highlightedFenceRenderer(&cache, &theme, pageFg),
                doc.diffSession, null, previewWidth(opt.width));
            auto frames = layout(tree, Constraints(maxW: previewWidth(opt.width)));
            const r = frames[tree.root].rect;
            auto grid = CellGrid(gridWidth(r.width, opt.width),
                gridHeight(r.height, opt.height), pageFg, pageBg);
            paint(grid, buildDisplayList(tree, frames, defaultTwoslashPalette(),
                pageFg, pageBg));
            grid.writeAnsi(output, depth,
                bgMode == BackgroundMode.full ? BgEmit.full
                : bgMode == BackgroundMode.spans ? BgEmit.spans : BgEmit.none);
            output ~= '\n';
            break;
    }
    write(output[]);
    return 0;
}

/**
The gutter for a static sink: coverage only, composed after layout.

A writer emitting to a stream shows no line numbers — that is the interactive
views' chrome, and adding it here would change the output of every plain
`hue view`. Coverage is here because the reader asked for it.

Laid out unconstrained in both passes: a stream has no pane to wrap to, so the
row count cannot change between them.
*/
private auto staticGutter(B)(ref B b, uint docRoot, in Document doc,
    in GutterSelection sel) @system
{
    import sparkles.ui.widget : Builder, WidgetTree;
    import sparkles.doc_view.document : coverageChannel;
    import sparkles.source_view.search : buildLineStarts, lineCount;
    import sparkles.code_instrumentation : maxCountWidth;
    import sparkles.ui.components.gutter : GutterChannel, gutterWidth,
        withGutterColumns, withinBudget;
    import sparkles.ui.geometry : Constraints;
    import sparkles.ui.layout : layout;
    import sparkles.ui.state : documentRows;
    import sparkles.ui.components.gutter : lineNumberWidth;
    import sparkles.doc_view.viewer_model : lineNumberCells, lineNumberChannelId,
        srcLineOf;

    // Line numbers are opt-in here and on by default in a pane, which is the
    // one place the two disagree. A stream's output IS the text: a reader pipes
    // it into a file, a pager or a clipboard, and numbers welded to the left of
    // every line make it unusable as source. So they render when named
    // (`--gutter numbers`) and not when the default `all` is in force. The
    // interactive backends have a selection model — the numbers are chrome
    // there, outside what a copy takes.
    const wantNumbers = sel.explicit && sel.numbers;
    const wantCoverage = sel.coverage && doc.hasCoverage;

    auto pass1 = b.finish(docRoot);
    if (!wantNumbers && !wantCoverage)
        return pass1;

    const rows = documentRows(pass1, layout(pass1, Constraints()));
    auto starts = buildLineStarts(doc.source);
    size_t lineOf(size_t off) @safe => srcLineOf(starts, off);

    // No icon channel: the static sinks have no fold state, so it would have no
    // provider — reserving a strip for it would be an empty column.
    GutterChannel[] chans;
    if (wantNumbers)
    {
        const width = lineNumberWidth(lineCount(doc.source));
        auto ch = GutterChannel(id: lineNumberChannelId, width: width);
        ch.cells = lineNumberCells(rows, width, &lineOf);
        chans ~= ch;
    }
    if (wantCoverage)
        chans ~= coverageChannel(doc.coverage, rows, &lineOf);
    if (chans.length == 0)
        return pass1;
    return b.finish(withGutterColumns(b, chans, rows.length, docRoot));
}

/// Static HTML to stdout.
private int runHtmlSink(ref Document doc, in ResolvedTheme theme,
    ref GrammarRegistry registry, ref TsConfigCache cache,
    DiffLayout diffLayout = DiffLayout.unified, string gutter = "all",
    bool lineNumbers = true, const SourceLoc loc = SourceLoc.init,
    bool diffShowFormatting = false, bool diffChrome = true) @system
{
    GutterSelection gutterSel;
    if (!gutterSel.parse(gutter))
        warning(i"unknown gutter channel in `$(gutter)`; showing what was recognized");
    if (!lineNumbers)
        gutterSel.numbers = false;

    final switch (doc.kind) with (ContentKind)
    {
        case twoslash:
            import sparkles.docs.fragment : twoslashFragment;
            write(twoslashFragment(doc.twoslash, doc.events, theme, cache));
            return 0;
        case markdown:
            return emitMarkdownHtml(doc.source, theme, registry, cache);
        case code:
            // One sink, overlay or not — the same widget tree the diff view
            // writes through. It used to emit a `plainFragment` when no
            // coverage was attached and a full page when there was, so the
            // *kind of document* produced depended on an unrelated flag.
            //
            // The consequence is that `--html` on code now emits a standalone
            // page rather than a `<pre>` fragment, which is what `--diff`
            // already did. The gallery keeps its own fragment writer.
            {
                import sparkles.doc_view.document : coverageTintedRanges;
                import sparkles.source_view.code : CodeViewOptions,
                    viewCodeDocumentInto;
                import sparkles.ui.widget : Builder;
                import sparkles.ui.interp.html : writeWidgetHtmlPage;
                import sparkles.ui.style : defaultTwoslashPalette;
                import sparkles.ui.wrap : TextWrap;

                const pageFg = toRgb(theme.defaults.fg, hardFallbackFg);
                const pageBg = toRgb(theme.defaults.bg, hardFallbackBg);

                CodeViewOptions copt;
                if (doc.hasCoverage)
                    copt.tintedRanges = coverageTintedRanges(doc.coverage);
                if (loc.line > 0)
                {
                    import sparkles.source_view.search : buildLineStarts;
                    import sparkles.source_view.code : TintedRange;
                    import sparkles.ui.style : Slot;

                    auto starts = buildLineStarts(doc.source);
                    size_t sByte, eByte;
                    if (loc.byteRange(doc.source, starts, sByte, eByte))
                        copt.tintedRanges ~= TintedRange(sByte, eByte, Slot.highlight);
                }
                copt.wrap = TextWrap.none;   // a document, not a pane

                SharedBuffer!char htmlOut;
                auto b = Builder();
                const docRoot = viewCodeDocumentInto(b, doc.source, doc.events,
                    (() @trusted => &theme)(), pageFg, copt);
                writeWidgetHtmlPage(htmlOut, staticGutter(b, docRoot, doc, gutterSel),
                    defaultTwoslashPalette(), pageFg, pageBg, doc.title);
                write(htmlOut[]);
                return 0;
            }
        case dsv:
        {
            // The markdown arm re-extracts markdown from `doc.source` (the
            // adapter's decoded buffer — useless here), and the widget-HTML
            // interpreter cannot lay out the table view's absolutely
            // positioned stack. The semantic route is also what `DSG6`
            // wants: the adapter's already-built `MdDoc` through the shared
            // `MdDoc → HTML` emitter (the `HTM5` machinery), yielding a
            // real `<table>` with the theme stylesheet.
            import std.conv : text;
            import sparkles.syntax.md.render_html : renderMarkdownHtml;

            const pageBg = toRgb(theme.defaults.bg, hardFallbackBg);
            SharedBuffer!char output;
            output ~= "<style>\n";
            writeThemeStylesheet(theme, output);
            output ~= markdownPreviewCss;
            // `DSG2`'s HTML half: the header row pins while the page
            // scrolls, over the theme's own background.
            output ~= text("thead th{position:sticky;top:0;background-color:#",
                hex2(pageBg.r), hex2(pageBg.g), hex2(pageBg.b), "}\n");
            output ~= "</style>\n<article class=\"syn-root md\">\n";
            renderMarkdownHtml(doc.preview.doc, output);
            output ~= "\n</article>\n";
            write(output[]);
            return 0;
        }
        case diff:
            import sparkles.doc_view.diff_view : viewDiffDoc;
            import sparkles.ui.interp.html : writeWidgetHtmlPage;
            import sparkles.ui.style : defaultTwoslashPalette;

            import sparkles.doc_view.diff_view : DiffViewOptions;
            import sparkles.source_view.markdown : highlightedFenceRenderer;

            const pageFg = toRgb(theme.defaults.fg, hardFallbackFg);
            const pageBg = toRgb(theme.defaults.bg, hardFallbackBg);
            SharedBuffer!char htmlOut;
            writeWidgetHtmlPage(htmlOut,
                viewDiffDoc(doc.diffDoc,
                    htmlDiffOptions(diffLayout, diffShowFormatting, diffChrome),
                    doc.diffSides,
                    highlightedFenceRenderer(&cache, &theme, pageFg),
                    doc.diffSession),
                defaultTwoslashPalette(), pageFg, pageBg, doc.title);
            write(htmlOut[]);
            return 0;
    }
}

/// A `<link rel="stylesheet">` for `href` (attribute-escaped).
private string stylesheetLink(string href) @safe pure
{
    import std.array : replace;

    return "<link rel=\"stylesheet\" href=\"" ~ href.replace("\"", "&quot;") ~ "\">\n";
}

/// The interactive terminal (alt screen). Posix gets the full-screen viewers;
/// elsewhere the theme-selection previewer (no raw-termios TUI) fills in.
version (Posix)
{
    import gui_state : GuiCapture;

    // The window's capture hooks (`CLI6`), parsed here so the frame code
    // never reads the environment; a terminal reads none. On Android a
    // relative screenshot path lands in the app's data directory.
    private GuiCapture windowCapture(bool window) @system
    {
        import std.process : environment;

        if (!window)
            return GuiCapture.init;
        auto c = GuiCapture.fromEnv((string name, string fallback) => environment.get(name, fallback));
        version (Android)
        {
            import android_glue : androidDataDir;

            if (c.screenshotPath.length && c.screenshotPath[0] != '/')
                c.screenshotPath = androidDataDir() ~ "/" ~ c.screenshotPath;
        }
        return c;
    }

    // The window's settings from the effective config; Android reads its
    // faces from the bundle's defaults.
    private GuiOptions windowGuiOptions() @system
    {
        GuiOptions gui = guiOptionsOf(effectiveConfig());
        version (Android)
        {
            gui.font = defaultGuiFont;
            gui.fontBold = defaultGuiFontFamily;
            gui.fontItalic = defaultGuiFontFamily;
            gui.fontBoldItalic = defaultGuiFontFamily;
        }
        return gui;
    }
}

private int runTuiSink(in ViewRenderOptions opt, scope Document delegate() @system load,
    in LabelSet labels, in ResolvedTheme theme, ref TsConfigCache cache,
    scope DocumentPipeline* pipeline = null,
    const SourceLoc loc = SourceLoc.init, bool window = false) @system
{
    Document doc;
    auto themeSet = sortedThemes(opt.theme, opt.groupThemes);

    // No terminal to run in: the document printed whole.
    int printed()
    {
        if (!loadOrSay(load, doc))
            return 1;
        if (doc.kind == ContentKind.twoslash && tryTwoslashCapture(doc, theme, cache))
            return 0;
        return runAnsiSink(opt, doc, theme, cache, loc);
    }

    version (Android)
        if (!window)
            return printed();
    version (Posix)
    {
        import workspace : runWorkspace, WorkspaceDoc, WorkspaceExit, WorkspaceStart,
            WsLoader;

        WsLoader loader;
        if (pipeline !is null)
        {
            auto pl = pipeline;
            loader = delegate WorkspaceDoc(string path) @system
                => pl.load(path);
        }
        // The run's prepare phase (`HST21`): the formatter's zygote, then
        // the document and what reloads and reviews it.
        bool captured; // the twoslash QA hook printed instead
        bool prepare(Backend, ref WorkspaceStart start) @system
        {
            forkFormatZygote();
            if (!loadOrSay(load, doc))
                return false;
            if (doc.kind == ContentKind.twoslash && tryTwoslashCapture(doc, theme, cache))
            {
                captured = true;
                return false;
            }
            start.doc = doc;
            start.path = doc.path;
            start.reloadDiff = diffReloader(pipeline, doc);
            start.review = openReview(doc, pipeline, start.reloadDiff);
            return true;
        }

        const capture = windowCapture(window);
        const exit = runWorkspace(null, isDir: false,
            loader, themeSet.names, themeSet.themes, themeSet.idx, labels,
            &cache, opt.include.dup, opt.exclude.dup, opt.treeWidth,
            opt.tabWidth, opt.listWhitespace, liveTypes: !opt.noLiveTypes,
            diffLayout: opt.diffLayout,
            codeOverflow: parseOverflow(opt.codeOverflow, "--code-overflow"),
            codeMaxLines: opt.codeMaxLines,
            tableOverflow: parseOverflow(opt.tableOverflow, "--table-overflow"),
            tableMaxLines: opt.tableMaxLines,
            formatPreview: opt.formatPreview,
            formatWidth: opt.formatWidth,
            formatterName: opt.formatter,
            tableCopyMode: opt.tableCopy,
            scrollAnchor: opt.scrollAnchor,
            gutter: opt.gutter, lineNumbers: opt.lineNumbers,
            configStore: &gStore,
            initialLine: loc.line, initialCol: loc.col,
            endLine: loc.endLine, endCol: loc.endCol,
            codeLineNumbers: opt.codeLineNumbers,
            window: window, gui: windowGuiOptions(),
            native: opt.native, ansiCopyStrip: opt.ansiCopy == AnsiCopyMode.strip,
            capture: capture, prepare: &prepare);
        if (captured)
            return 0;
        // `MOD5`: a terminal that would not enter raw mode (a hung-up tty
        // still answers `isatty`) drew nothing, so the file is printed whole,
        // as on a platform with no terminal arm.
        if (exit == WorkspaceExit.terminalRefused && !window)
            return runAnsiSink(opt, doc, theme, cache, loc);
        return exit == WorkspaceExit.ok ? 0 : 1;
    }
    else
        return printed();
}

/// The raylib window (a build without it reports rather than falls through —
/// `--gui` is explicit intent).
private int runGuiSink(in ViewRenderOptions opt, ref Document doc, in LabelSet labels,
    in ResolvedTheme theme, ref TsConfigCache cache,
    scope SourceSet* docSet, scope DocumentPipeline* pipeline,
    string treeRoot = null, const SourceLoc loc = SourceLoc.init) @system
{
    import sparkles.docs.source_set : SourceSet;

    version (HueGui)
    {
        import gui : GuiArgs, LoadedDoc, runGui;

        const startInTree = treeRoot.length != 0;

        version (Android)
        {
            import std.file : exists;

            import android_glue : androidDataDir;
            import android_paths : docsDir;

            if (treeRoot.length == 0)
            {
                const dd = docsDir(androidDataDir());
                if (dd.exists)
                    treeRoot = dd;
            }
        }

        LoadedDoc loadDoc(string path) @system
            => pipeline.load(path);

        auto themeSet = sortedThemes(opt.theme, opt.groupThemes);
        // Rebuilt from the effective config rather than dup-copied from the
        // `in` view: identical value (that is where `opt.gui` came from),
        // and the Android arm below needs it mutable.
        GuiOptions gui = guiOptionsOf(effectiveConfig());
        version (Android)
        {
            gui.font = defaultGuiFont;
            gui.fontBold = defaultGuiFontFamily;
            gui.fontItalic = defaultGuiFontFamily;
            gui.fontBoldItalic = defaultGuiFontFamily;
        }

        import std.process : environment;
        import gui_state : GuiCapture;

        auto capture = GuiCapture.fromEnv(
            (string name, string fallback) => environment.get(name, fallback));
        version (Android)
        {
            import android_glue : androidDataDir;

            if (capture.screenshotPath.length && capture.screenshotPath[0] != '/')
                capture.screenshotPath = androidDataDir() ~ "/" ~ capture.screenshotPath;
        }

        auto guiReload = diffReloader(pipeline, doc);
        auto guiReview = openReview(doc, pipeline, guiReload);
        return runGui(GuiArgs(
            title: doc.title,
            source: doc.source,
            events: doc.events,
            labels: labels,
            names: themeSet.names,
            themes: themeSet.themes,
            startIdx: themeSet.idx,
            preview: doc.preview,
            gui: gui,
            native: opt.native,
            lineNumbers: opt.lineNumbers,
            gutter: opt.gutter,
            codeLineNumbers: opt.codeLineNumbers,
            ansiCopyStrip: opt.ansiCopy == AnsiCopyMode.strip,
            tableCopy: resolveTableCopy(opt.tableCopy,
                doc.kind == ContentKind.dsv),
            tableCopyMode: opt.tableCopy,
            dsvText: doc.dsvText,
            dsvInfo: doc.dsvInfo,
            dsvNote: doc.dsvNote,
            codeOverflow: parseOverflow(opt.codeOverflow, "--code-overflow"),
            codeMaxLines: opt.codeMaxLines,
            tableOverflow: parseOverflow(opt.tableOverflow, "--table-overflow"),
            tableMaxLines: opt.tableMaxLines,
            set: docSet,
            loadDoc: &loadDoc,
            reloadDiff: guiReload,
            review: guiReview,
            tsCache: &cache,
            twoslash: doc.twoslash,
            docPath: doc.path,
            startInTree: startInTree,
            treeRoot: treeRoot,
            docLang: doc.lang,
            includeGlobs: opt.include.dup,
            excludeGlobs: opt.exclude.dup,
            formatPreview: opt.formatPreview,
            formatWidth: opt.formatWidth,
            formatterName: opt.formatter,
            scrollAnchor: opt.scrollAnchor,
            treeWidth: opt.treeWidth,
            tabWidth: opt.tabWidth,
            listWhitespace: opt.listWhitespace,
            liveTypes: !opt.noLiveTypes,
            initialDiff: doc.diffDoc,
            initialDiffSides: doc.diffSides,
            initialDiffSession: doc.diffSession,
            initialCoverage: doc.coverage,
            initialHasCoverage: doc.hasCoverage,
            capture: capture,
            configStore: &gStore,
            initialLine: loc.line,
            initialCol: loc.col,
            initialEndLine: loc.endLine,
            initialEndCol: loc.endCol,
        ));
    }
    else
    {
        stderr.writeln("hue: this build has no GUI support (built with " ~
            "-c no-gui); use the default build: dub build :hue");
        return 1;
    }
}

/// Sorted theme names + the parallel theme values the previewer/GUI index per
/// Whether a theme reads as LIGHT (its document background's relative
/// luminance above the midpoint) — the `--group-themes` partition key.
private bool isLightTheme(in Theme t) @safe pure nothrow @nogc
{
    import sparkles.base.term_color : toRgb;

    const bg = toRgb(t.defaultBg, RgbColor(0x1e, 0x1e, 0x1e));
    return 2126 * cast(int) bg.r + 7152 * cast(int) bg.g
        + 722 * cast(int) bg.b > 10_000 * 128;
}

/// frame (avoids per-frame GC AA lookups), plus the start index for `name`.
/// With `grouped` (`--group-themes`, the default), the alphabetical order is
/// stably partitioned dark-first: ←/→ walks each brightness group as one
/// contiguous run, so rapidly cycling dark themes never flashes a light
/// background (and vice versa) until the boundary is crossed deliberately.
private auto sortedThemes(string name, bool grouped = true)
{
    import std.algorithm.iteration : map;
    import std.algorithm.mutation : SwapStrategy;
    import std.algorithm.sorting : sort;
    import std.array : array;
    import std.range : iota;

    static struct ThemeSet
    {
        string[] names;
        immutable(Theme)[] themes;
        size_t idx;
    }

    ThemeSet s;
    s.names = builtinThemes.keys;
    sort(s.names);
    s.themes = s.names.map!(n => *(n in builtinThemes)).array;
    if (grouped)
    {
        auto order = iota(s.names.length).array;
        sort!((a, b) => cast(int) isLightTheme(s.themes[a])
            < cast(int) isLightTheme(s.themes[b]),
            SwapStrategy.stable)(order);
        s.names = order.map!(i => s.names[i]).array;
        s.themes = order.map!(i => s.themes[i]).array;
    }
    foreach (i, n; s.names)
        if (n == name)
        {
            s.idx = i;
            return s;
        }
    // Not a built-in's name: a theme file joins the cycle, selected, so the
    // arrows still step away from it to the built-ins and back.
    import sparkles.ui.theme_file : themeNamed;

    auto file = themeNamed(name);
    if (file.hasValue)
    {
        s.idx = s.names.length;
        s.names ~= file.value.name.length ? file.value.name : name;
        s.themes ~= *file.value;
    }
    return s;
}

@("app.sortedThemes.groupsByBrightness")
@system unittest
{
    // Grouped (the default): each brightness forms ONE contiguous run —
    // cycling inside a group can never flash the other's background.
    const g = sortedThemes("catppuccin-mocha");
    int transitions;
    foreach (i; 1 .. g.themes.length)
        if (isLightTheme(g.themes[i]) != isLightTheme(g.themes[i - 1]))
            ++transitions;
    assert(transitions <= 1, "brightness groups must be contiguous");
    assert(g.names[g.idx] == "catppuccin-mocha", "selection survives");

    // Ungrouped keeps the plain alphabetical order.
    import std.algorithm.sorting : isSorted;

    const u = sortedThemes("catppuccin-mocha", false);
    assert(u.names.isSorted);
    assert(u.names[u.idx] == "catppuccin-mocha");
}

/**
QA-capture hook: `HUE_TWOSLASH_TUI_CAPTURE=<cols>x<rows>[,<selIdx>]` renders one
TUI frame to a styled `<pre>` on stdout (a headless browser screenshots it), so
the TUI mode is captured headlessly alongside GUI/HTML. Works from a pipe as
well as a tty. See apps/hue/tools. Returns `true` when it emitted.
*/
private bool tryTwoslashCapture(ref Document doc, in ResolvedTheme theme,
    ref TsConfigCache cache) @system
{
    // Android: no terminal to capture for — and the gate keeps twoslash_tui.d
    // (raw-termios TUI) out of the Android module graph.
    version (Android)
        return false;
    else version (Posix)
    {
        import std.process : environment;

        const cap = environment.get("HUE_TWOSLASH_TUI_CAPTURE", "");
        if (!cap.length)
            return false;

        import twoslash_tui : captureTuiFrameHtml;
        import std.string : split;
        import std.conv : to;

        int cols = 100, rows = 30, sel = -1;
        try
        {
            auto parts = cap.split(",");
            auto wh = parts[0].split("x");
            if (wh.length == 2)
            {
                cols = wh[0].to!int;
                rows = wh[1].to!int;
            }
            if (parts.length > 1)
                sel = parts[1].to!int;
        }
        catch (Exception)
        {
        }
        write(captureTuiFrameHtml(doc.title, doc.twoslash, doc.events, theme,
            cache, cols, rows, sel));
        return true;
    }
    else
        return false;
}

/// Prose + callout + table styling for the markdown HTML preview, layered over
/// the theme's syntax stylesheet (`.syn-root` carries the page fg/bg). Callout
/// accents mirror the GUI preview (blue / green / purple / yellow / red).
/// Two lowercase hex digits of one channel (CSS color assembly).
private string hex2(ubyte v) @safe pure nothrow
{
    static immutable char[16] d = "0123456789abcdef";
    return [d[v >> 4], d[v & 0xF]].idup;
}

/**
Render `source` as a rich HTML markdown preview (`HTM5`): the `MdDoc → HTML`
emitter (`renderMarkdownHtml`) wrapped in the theme's stylesheet, with fenced
code blocks syntax-highlighted (a `fence` hook reusing the injection-aware
pipeline) and callouts / aligned tables styled. This is the default for a `.md`
file under `--html`; `--raw` emits highlighted source instead. The markdown
grammars come from the nix bundle ($SPARKLES_TS_GRAMMAR_PATH); without them
`extractMarkdown` yields an empty document (a warning is logged). Writes to
stdout and returns the exit code.
*/
int emitMarkdownHtml(scope const(char)[] source, in ResolvedTheme theme,
    ref GrammarRegistry registry, ref TsConfigCache cache) @system
{
    auto doc = extractMarkdown(registry, source);
    if (doc.root.children.length == 0 && source.length)
        warning(i"no markdown grammar (set SPARKLES_TS_GRAMMAR_PATH) — empty output");

    // Highlight a fence body with its language, wrapped in the same `.syn-root`
    // classes the theme stylesheet defines — so fences match the GUI preview
    // instead of rendering as plain escaped text.
    const(char)[] highlightFence(const(char)[] infoLang, const(char)[] code)
    {
        SharedBuffer!HighlightEvent ev;
        const canon = canonicalLanguage(infoLang);
        auto r = highlightInjected(cache, canon, code, ev);
        if (r.hasError)
            ev ~= HighlightEvent.sourceSpan(0, code.length);
        SharedBuffer!char b;
        b ~= `<pre class="syn-root code-fence"><code>`;
        renderHtml(code, ev[], theme, b, HtmlOptions(mode: HtmlMode.cssClasses));
        b ~= "</code></pre>";
        return b[].idup;
    }

    SharedBuffer!char output;
    {
        output ~= "<style>\n";
        writeThemeStylesheet(theme, output);
        output ~= markdownPreviewCss;
        output ~= "</style>\n";
    }
    output ~= "<article class=\"syn-root md\">\n";
    renderMarkdownHtml(doc, output, MarkdownHtmlOptions(), &highlightFence);
    output ~= "\n</article>\n";
    write(output[]);
    return 0;
}

/// Build the markdown preview model, supplying the off-screen-VT ansi-fence
/// decoder only on a GUI-enabled build (`gui_ansi.decodeAnsi` pulls
/// sparkles:ghostty). Without it — the terminal / HTML paths and the `no-gui`

/// The column width the terminal markdown preview wraps to: the terminal width
/// (capped for prose readability), or 80 when it can't be detected (piped).
/// Slurps piped stdin to EOF (the `git diff | hue` pager path); empty when
/// nothing was piped.
private string readStdinText() @system
{
    import std.stdio : stdin;

    ubyte[] raw;
    foreach (chunk; stdin.byChunk(64 * 1024))
        raw ~= chunk;
    return cast(string) raw;
}

/// Columns a one-shot render lays out in. `override_` is `--width`: a pipe has
/// no size to ask for, so a caller that composes hue's output into its own
/// frame — a test report placing panes side by side, say — must be able to say
/// how wide each pane is rather than get the 80-column fallback.
/**
The grid a one-shot sink paints into.

Never narrower than the content — that would clip, silently losing the tail
of a long line. Never narrower than an explicit `--width` either: that is the
pane width the caller declared, and `--background=full` has to fill it, or an
embedder framing the output sees the fill stop short of its own border. With
no `--width` the grid shrink-wraps as before, so a plain `hue view | cat`
gains no trailing spaces.
*/
private int gridWidth(int contentWidth, int requested) @safe pure nothrow @nogc
    => requested > contentWidth ? requested : contentWidth;

/// ditto, down the page. `--height` exists for the same reason `--width`
/// does: an embedder placing two renders side by side needs them the same
/// size, and padding them itself would leave the added rows unpainted.
private int gridHeight(int contentHeight, int requested) @safe pure nothrow @nogc
    => requested > contentHeight ? requested : contentHeight;

private int previewWidth(int override_ = 0) @system
{
    import sparkles.base.term_caps : terminalSize, StdStream;

    if (override_ > 0)
        return override_;
    const w = terminalSize(StdStream.stdout).width;
    if (w <= 0)
        return 80;
    return w > 120 ? 120 : cast(int) w;
}

/// Fallback page colors when a theme leaves the default fg/bg unset (mirrors the
/// GUI's `hardFallback*`), so the preview always has a sane backdrop.
private enum RgbColor hardFallbackFg = RgbColor(0xcc, 0xcc, 0xcc);
private enum RgbColor hardFallbackBg = RgbColor(0x1e, 0x1e, 0x1e);

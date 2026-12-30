/**
 * text-layout-browser-oracle: `sparkles:text-layout`'s line breaks and line
 * widths against Chromium, Firefox and WebKitGTK.
 *
 * ---
 * text-layout-browser-oracle fonts     # the served fonts, from $SPARKLES_FONTS_PATH
 * text-layout-browser-oracle browsers  # each engine's lines (from `nix develop .#ui-research`)
 * text-layout-browser-oracle layout    # text-layout's lines
 * text-layout-browser-oracle tailored  # the same, with $SPARKLES_LANGUAGE_DATA's word lists and CSS `line-break`
 * text-layout-browser-oracle vote      # goldens, the comparison, the summary
 * text-layout-browser-oracle all       # the four, in order
 * ---
 *
 * Run from this directory. Fixtures are `../fixtures.jsonl`, the hand triage
 * `../triage.jsonl`, and results go to `../results/`.
 */
module app;

import core.time : seconds;
import std.algorithm : canFind, filter, map, sort, sum;
import std.array : array, join;
import std.conv : octal, to;
import std.exception : enforce;
import std.file : exists, getcwd, mkdirRecurse, readText, write;
import std.format : format;
import std.json : JSONValue, parseJSON;
import std.string : lineSplitter;
import std.math : abs, floor;
import std.path : buildPath;
import std.process : environment;
import std.stdio : stderr, writefln, writeln;

import oracle.harness : runEngine;
import tlo.fixture : Fixture, loadFixtures, num;
import tlo.fonts : faceFiles, fileSha, prepareFonts;
import tlo.page : batchPage;
import tlo.tl : layoutAll;
import tlo.vote;

enum fixturesPath = "../fixtures.jsonl";
enum triagePath = "../triage.jsonl";
enum resultsDir = "../results";
enum fontDir = "build/fonts";

int main(string[] args)
{
    const cmd = args.length > 1 ? args[1] : "all";
    auto fixtures = loadFixtures(fixturesPath);
    mkdirRecurse(buildPath(resultsDir, "raw"));
    if (cmd == "fonts" || cmd == "all")
        fonts();
    if (cmd == "browsers" || cmd == "all")
        browsers(fixtures, args.length > 2 ? args[2 .. $] : engines.dup);
    if (cmd == "layout" || cmd == "all")
        layout(fixtures);
    if (cmd == "tailored")
        layout(fixtures, environment["SPARKLES_LANGUAGE_DATA"]);
    if (cmd == "vote" || cmd == "all")
        vote(fixtures);
    if (cmd == "page")
        writeln(batchPage(fixtures));
    return 0;
}

void fonts()
{
    const bundle = environment.get("SPARKLES_FONTS_PATH", null);
    enforce(bundle.length, "$SPARKLES_FONTS_PATH is not set: run inside the dev shell");
    auto manifest = prepareFonts(bundle, fontDir);
    write(buildPath(fontDir, "manifest.json"), manifest.toString ~ "\n");
    stderr.writefln("fonts: %s files in %s", faceFiles.length, fontDir);
}

/// The served fonts must be the manifest's: both sides read the same bytes.
void checkFonts()
{
    auto m = parseJSON(readText(buildPath(fontDir, "manifest.json")));
    foreach (f; faceFiles)
        enforce(fileSha(fontDir, f.file) == m[f.file]["sha256"].str, f.file ~ " differs from the manifest: run `fonts` again");
}

/**
 * Firefox's font sanitizer drops a web font's colour bitmaps (`CBDT`), and
 * with them Noto Color Emoji, unless the profile says otherwise. The harness
 * makes the profile, so `$FIREFOX` becomes a wrapper that writes the pref
 * into it before starting Firefox.
 */
void firefoxWrapper()
{
    import std.file : setAttributes;
    import std.process : execute;
    import std.string : strip;

    const bin = environment.get("FIREFOX", execute(["sh", "-c", "command -v firefox"]).output.strip);
    enforce(bin.length, "firefox is not on PATH: run from `nix develop .#ui-research`");
    const path = buildPath("build", "firefox-color-bitmaps");
    write(path, format!`#!/bin/sh
prev=
for a in "$@"; do
    if [ "$prev" = --profile ]; then
        echo 'user_pref("gfx.downloadable_fonts.keep_color_bitmaps", true);' > "$a/user.js"
    fi
    prev=$a
done
exec '%s' "$@"
`(bin));
    setAttributes(path, octal!755);
    environment["FIREFOX"] = buildPath(getcwd(), path);
}

void browsers(in Fixture[] fixtures, string[] which)
{
    checkFonts();
    if (which.canFind("firefox"))
        firefoxWrapper();
    const page = batchPage(fixtures);
    foreach (e; which)
    {
        stderr.writefln("%s: running", e);
        auto r = runEngine(e, page, 600.seconds, "/", fontDir);
        enforce(r.error is null, r.error);
        auto res = r.result;
        enforce("error" !in res.object, e ~ ": " ~ ("error" in res.object ? res["error"].str : ""));
        foreach (role, status; res["fonts"].object)
            enforce(status.str == "loaded", format!"%s: face %s %s"(e, role, status.str));
        enforce(num(res["probe"]["dpr"]) == 1 && num(res["probe"]["box"]) == 10,
            e ~ ": calibration failed: " ~ res["probe"].toString);
        // The lines found must fill the paragraph: one 48 px line box each.
        foreach (c; res["cases"].array)
            if ("lines" in c.object && c["lines"].array.length * 48 != num(c["height"]))
                stderr.writefln("%s: %s@%s: %s lines found in a paragraph %s px tall", e, c["name"].str,
                    num(c["width"]), c["lines"].array.length, num(c["height"]));
        res["engine"] = e;
        res["version"] = r.version_;
        res["wallSeconds"] = r.wallSeconds;
        res["fontFiles"] = parseJSON(readText(buildPath(fontDir, "manifest.json")));
        writeRun(e, res);
        stderr.writefln("%s: %s, %s cases, %.1f s", e, r.version_, res["cases"].array.length, r.wallSeconds);
    }
}

void layout(in Fixture[] fixtures, string languageData = null)
{
    checkFonts();
    auto r = layoutAll(fixtures, fontDir, languageData);
    r["engine"] = "text-layout";
    r["fontFiles"] = parseJSON(readText(buildPath(fontDir, "manifest.json")));
    writeRun("text-layout", r);
    stderr.writefln("text-layout: %s cases", r["cases"].array.length);
}

JSONValue rounded(in double[] xs) => JSONValue(xs.map!r4.array);

void vote(in Fixture[] fixtures)
{
    Lines[string][string] runs;
    JSONValue[string] raw;
    foreach (e; engines ~ "text-layout")
    {
        raw[e] = readRun(e);
        runs[e] = linesOf(raw[e]);
    }
    // The hand triage: `{key, class, note}` per line after its header.
    JSONValue[string] triageMap;
    if (exists(triagePath))
        foreach (i, line; readText(triagePath).lineSplitter.array)
            if (i > 0 && line.length)
            {
                auto t = parseJSON(line);
                triageMap[t["key"].str] = t;
            }
    const triage = JSONValue(triageMap);
    // The probe (the tier's calibration): each engine's lone glyph, alone and
    // as four, against the font's advance (text-layout's lone glyph, which is
    // the face's hmtx advance at 16 px).
    bool[string][string] passes;
    foreach (e; engines)
        foreach (role, v; raw["text-layout"]["probe"]["glyphs"].object)
        {
            const reference = num(v[0]);
            const one = num(raw[e]["probe"]["glyphs"][role][0]), four = num(raw[e]["probe"]["glyphs"][role][1]);
            enum tol = 1.0 / 64 + 1e-6;
            // A colour bitmap face has no one advance: hmtx says one thing, the
            // strike's metrics scaled to 16 px another, and engines take the
            // strike's. There the probe asks only that advances do not round.
            const bitmap = role == "emoji";
            passes[e][role] = (bitmap || abs(four / 4 - reference) <= tol) && abs(one - four / 4) <= tol;
        }
    bool voter(string e, string fixture)
    {
        foreach (role; raw["text-layout"]["faces"][fixture].array)
            if (!passes[e][role.str])
                return false;
        return true;
    }

    string[] goldens, comparisons;
    // Each output opens with a header: the schema, the engines, the fonts.
    JSONValue[string] engineInfo;
    foreach (e; engines)
        engineInfo[e] = JSONValue(["version": raw[e]["version"], "ua": raw[e]["ua"]]);
    const header = JSONValue(["schema": JSONValue("sparkles.text-layout-browser-oracle/1"),
        "engines": JSONValue(engineInfo), "fontFiles": raw["text-layout"]["fontFiles"],
        "note": JSONValue("One record per fixture and width. Breaks are counts of visible code points (not "
            ~ "spaces, tabs, newlines, U+200B, U+00AD) before each line; widths are each line's extent in px.")]);
    goldens ~= header.toString;
    comparisons ~= header.toString;
    // Per group: cases, statuses, text-layout's verdicts by class.
    static struct Tally
    {
        size_t cases, agreed, majority, disputed, match, noGolden;
        size_t[string] byClass;
        size_t bAgreed, bMajority, bDisputed, bMatch, bNoGolden;
        size_t[string] bByClass;
        size_t[string] dissent, silent, silentMatch;
    }

    Tally[string] tally;
    string[] groupOrder;
    // The bias check: signed errors against the median, ours and each voter's.
    double[] ours, oursAll;
    double[][string] theirs;
    string[] findings;
    foreach (fx; fixtures)
    {
        if (!groupOrder.canFind(fx.group))
            groupOrder ~= fx.group;
        auto t = &tally.require(fx.group, Tally.init);
        foreach (w; fx.widths)
        {
            const k = key(fx.name, w);
            Lines[string] votes, every;
            foreach (e; engines)
                if (auto l = k in runs[e])
                {
                    every[e] = *l;
                    if (voter(e, fx.name))
                        votes[e] = *l;
                }
            const g = voteCase(votes);
            const tl = runs["text-layout"][k];
            auto v = judge(fx, w, g, tl, every);
            // An engine that does not vote, held against the vote all the same.
            foreach (e; engines)
                if (e !in votes && e in every && g.breaks.length)
                {
                    ++t.silent.require(e, 0);
                    if (every[e].breaks == g.breaks)
                        ++t.silentMatch.require(e, 0);
                }
            const bg = voteBreaks(every);
            auto bv = judge(fx, w, bg, tl, every, true);
            // A hand-triaged class replaces the heuristic's: `<case>` or
            // `<fixture>` for a break, with `#width` for a width.
            string triaged(ref Verdict x)
            {
                if (x.cls is null)
                    return null;
                const suffix = x.cls == "width" ? "#width" : "";
                foreach (tk; [k ~ suffix, fx.name ~ suffix])
                    if (auto tr = tk in triage.object)
                    {
                        x.cls = (*tr)["class"].str;
                        return (*tr)["note"].str;
                    }
                return null;
            }

            const note = triaged(v), bnote = triaged(bv);
            ++t.cases;
            final switch (bg.status)
            {
            case "agreed": ++t.bAgreed; break;
            case "majority": ++t.bMajority; break;
            case "disputed": ++t.bDisputed; break;
            }
            if (!bg.breaks.length)
                ++t.bNoGolden;
            else if (bv.cls is null)
                ++t.bMatch;
            else
                ++t.bByClass.require(bv.cls, 0);
            if (bv.cls !is null && bv.cls != "dictionary" && bv.cls != "cjk-tailoring")
                findings ~= format!"%s [breaks vote, %s] %s line %s: vote %s, ours %s `%s`%s"(k, bg.agree.join("+"),
                    bv.cls, bv.line, bv.golden, bv.ours, bv.context, bnote.length ? " — " ~ bnote : "");
            final switch (g.status)
            {
            case "agreed": ++t.agreed; break;
            case "majority": ++t.majority; ++t.dissent.require(g.dissent, 0); break;
            case "disputed": ++t.disputed; break;
            }
            if (!g.breaks.length)
                ++t.noGolden;
            else if (v.cls is null)
                ++t.match;
            else
                ++t.byClass.require(v.cls, 0);
            if (v.cls !is null && v.cls != "dictionary" && v.cls != "cjk-tailoring")
                findings ~= format!"%s [strict] %s line %s: vote %s, ours %s `%s`%s"(k, v.cls, v.line, v.golden, v.ours,
                    v.context, note.length ? " — " ~ note : "");

            JSONValue[string] vj;
            foreach (e, l; every)
                vj[e] = JSONValue(["breaks": JSONValue(l.breaks), "widths": rounded(l.widths)]);
            JSONValue gj = [
                "name": JSONValue(fx.name), "width": JSONValue(w), "group": JSONValue(fx.group),
                "status": JSONValue(g.status), "votes": JSONValue(vj),
            ];
            if (g.agree.length)
                gj["agree"] = JSONValue(g.agree);
            if (g.dissent.length)
                gj["dissent"] = JSONValue(["engine": g.dissent, "why": g.dissentWhy]);
            if (g.breaks.length)
                gj["expected"] = JSONValue(["breaks": JSONValue(g.breaks), "median": rounded(g.median),
                    "lo": rounded(g.lo), "hi": rounded(g.hi)]);
            goldens ~= gj.toString;

            JSONValue cj = [
                "name": JSONValue(fx.name), "width": JSONValue(w), "group": JSONValue(fx.group),
                "status": JSONValue(g.status),
                "textLayout": JSONValue(["breaks": JSONValue(tl.breaks), "widths": rounded(tl.widths)]),
                "breaksMatch": JSONValue(v.breaksMatch), "widthsOk": JSONValue(v.widthsOk),
                "matchesEngines": JSONValue(v.matchesEngines),
            ];
            if (v.cls !is null)
            {
                cj["class"] = v.cls;
                if (v.line >= 0 || v.golden >= 0)
                    cj["firstDiff"] = JSONValue(["line": JSONValue(v.line), "vote": JSONValue(v.golden),
                        "ours": JSONValue(v.ours), "context": JSONValue(v.context)]);
                if (note.length)
                    cj["note"] = note;
            }
            JSONValue bj = ["status": JSONValue(bg.status), "match": JSONValue(bv.breaksMatch)];
            if (bg.agree.length)
                bj["agree"] = JSONValue(bg.agree);
            if (bv.cls !is null)
            {
                bj["class"] = bv.cls;
                bj["firstDiff"] = JSONValue(["line": JSONValue(bv.line), "vote": JSONValue(bv.golden),
                    "ours": JSONValue(bv.ours), "context": JSONValue(bv.context)]);
                if (bnote.length)
                    bj["note"] = bnote;
            }
            cj["breaksVote"] = bj;
            comparisons ~= cj.toString;

            // The bias check, over the cases text-layout matches (and, apart,
            // over every case whose breaks it matches, the width findings in).
            if (v.breaksMatch)
                foreach (i; 0 .. g.breaks.length)
                {
                    const fractional = g.agree.map!(e => votes[e].widths[i]).filter!(x => x != floor(x)).array.length > 0;
                    if (!fractional || g.median[i] == 0)
                        continue;
                    oursAll ~= tl.widths[i] - g.median[i];
                    if (v.cls !is null)
                        continue;
                    ours ~= tl.widths[i] - g.median[i];
                    foreach (e; g.agree)
                        theirs[e] ~= votes[e].widths[i] - g.median[i];
                }
        }
    }
    write(buildPath(resultsDir, "goldens.jsonl"), goldens.join("\n") ~ "\n");
    write(buildPath(resultsDir, "comparison.jsonl"), comparisons.join("\n") ~ "\n");

    // The summary, as Markdown: the strict vote (the tier's: breaks and
    // widths, voters that pass the probe), then the breaks vote (all three).
    writeln("| Group | Cases | Strict A/M/D | text-layout = strict | Strict disagreements | Breaks A/M/D | text-layout = breaks | Breaks disagreements |");
    writeln("| --- | ---: | :---: | ---: | --- | :---: | ---: | --- |");
    Tally all;
    void row(string name, in Tally t)
    {
        writefln("| %s | %s | %s/%s/%s | %s / %s | %s | %s/%s/%s | %s / %s | %s |", name, t.cases, t.agreed, t.majority,
            t.disputed, t.match, t.cases - t.noGolden, classes(t.byClass), t.bAgreed, t.bMajority, t.bDisputed,
            t.bMatch, t.cases - t.bNoGolden, classes(t.bByClass));
    }

    foreach (gname; groupOrder)
    {
        const t = tally[gname];
        row(gname, t);
        all.cases += t.cases;
        all.agreed += t.agreed;
        all.majority += t.majority;
        all.disputed += t.disputed;
        all.match += t.match;
        all.noGolden += t.noGolden;
        all.bAgreed += t.bAgreed;
        all.bMajority += t.bMajority;
        all.bDisputed += t.bDisputed;
        all.bMatch += t.bMatch;
        all.bNoGolden += t.bNoGolden;
        foreach (c, n; t.byClass)
            all.byClass.require(c, 0) += n;
        foreach (c, n; t.bByClass)
            all.bByClass.require(c, 0) += n;
        foreach (c, n; t.dissent)
            all.dissent.require(c, 0) += n;
        foreach (c, n; t.silent)
            all.silent.require(c, 0) += n;
        foreach (c, n; t.silentMatch)
            all.silentMatch.require(c, 0) += n;
    }
    row("**All**", all);
    writeln();
    writefln("Dissent: %s", classes(all.dissent));
    foreach (e, n; all.silent)
        writefln("%s did not vote on %s cases; its breaks are the vote's in %s", e, n, all.silentMatch.get(e, 0));
    const W = engines.filter!(e => e in theirs).map!(e => abs(mean(theirs[e]))).fold0;
    writefln("Bias (widths, %s lines): text-layout m = %+.4f px; %s; W = %.4f; bound %.4f", ours.length,
        mean(ours), engines.filter!(e => e in theirs).map!(e => format!"%s %+.4f"(e, mean(theirs[e]))).join(", "),
        W, min2(max2(0.1, W), W + 0.05));
    writefln("Bias over every case whose breaks match (%s lines, width findings included): m = %+.4f px",
        oursAll.length, mean(oursAll));
    writeln();
    writeln("Probe (each face alone, its sample's advance in px):");
    writeln();
    writeln("| Face | text-layout | Chromium | Firefox | WebKit |");
    writeln("| --- | ---: | ---: | ---: | ---: |");
    const tlSamples = raw["text-layout"]["probe"]["samples"];
    foreach (role; tlSamples.object.keys.sort.release)
        writefln("| %s | %.4f | %s |", role, num(tlSamples[role]), engines.map!(e => format!"%.4f%s"(
            num(raw[e]["probe"]["samples"][role]), passes[e][role] ? "" : " (no vote)")).join(" | "));
    writeln();
    writeln("Whole-run shaping (text-layout's `TextEngine.width`, one call per face run) of the same samples: ",
        raw["text-layout"]["probe"]["runs"].object.byKeyValue.map!(kv => format!"%s %.4f"(kv.key, num(kv.value)))
        .array.sort.release.join(", "));
    writeln();
    writeln("Pre-wrap hang probe (the gap trailing spaces leave on a right-aligned wrapped line, 3 and 40 spaces): ",
        (engines ~ "text-layout").map!(e => format!"%s %.3f/%.3f"(e, num(raw[e]["probe"]["hang"]["3"]),
            num(raw[e]["probe"]["hang"]["40"]))).join(", "));
    writeln();
    // 0: the padding counts and the separator hangs; 20: both hang; minus
    // the separator's advance: neither hangs.
    writeln("Padded-hang probe (where a space separator opening a span padded 20 px starts against a right-aligned wrapped line's end, U+3000 and U+2009): ",
        (engines ~ "text-layout").filter!(e => "paddedHang" in raw[e]["probe"].object)
            .map!(e => format!"%s %.3f/%.3f"(e, num(raw[e]["probe"]["paddedHang"]["U+3000"]["sepLeft"]),
            num(raw[e]["probe"]["paddedHang"]["U+2009"]["sepLeft"]))).join(", "));
    writeln();
    writeln("Findings (not an expected tailoring gap):");
    foreach (f; findings)
        writeln("- ", f);
}

private string classes(in size_t[string] m)
{
    auto ks = m.keys.dup;
    ks.sort;
    return ks.map!(k => format!"%s %s"(k, m[k])).join(", ");
}

private double mean(in double[] xs) => xs.length ? xs.sum / xs.length : 0;
private double max2(double a, double b) => a > b ? a : b;
private double min2(double a, double b) => a < b ? a : b;

private double fold0(R)(R r)
{
    double m = 0;
    foreach (x; r)
        m = x > m ? x : m;
    return m;
}

/**
 * A run as JSON Lines in `../results/raw/<engine>.jsonl`: a header (everything
 * but the cases: engine, version, user agent, the fonts' digests, the probe),
 * then one case a line, so a rerun diffs case by case.
 */
void writeRun(string engine, in JSONValue run)
{
    auto cases = run["cases"].array;
    auto head = run.object.dup;
    head.remove("cases");
    write(buildPath(resultsDir, "raw", engine ~ ".jsonl"), ([JSONValue(head).toString] ~ cases.map!(c => c.toString).array)
        .join("\n") ~ "\n");
}

/// The run `writeRun` wrote, as one object with its `cases`.
JSONValue readRun(string engine)
{
    JSONValue run;
    JSONValue[] cases;
    foreach (i, line; readText(buildPath(resultsDir, "raw", engine ~ ".jsonl")).lineSplitter.array)
        if (i == 0)
            run = parseJSON(line);
        else if (line.length)
            cases ~= parseJSON(line);
    run["cases"] = cases;
    return run;
}

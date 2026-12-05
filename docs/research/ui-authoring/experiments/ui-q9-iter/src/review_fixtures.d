/**
Round 1: the CSS Grid fixture corpora (`css_fixtures.d`).

- `fixtures/review-expected.jsonl`: the reviewers' CSS cases and one fixture
    per former "deliberate deviation", recorded in Firefox 150. Every fixture
    must pass, except those listed in `knownGaps` (each one an open
    compliance gap, with what closing it needs; the test fails if a listed gap
    starts passing, so the list only shrinks).
- `fixtures/taffy-grid/shard-*.jsonl`: Taffy's gentest grid fixtures (592 recorded of 595)
    (`~/code/repos/rust/taffy/test_fixtures/grid` at 497de49c), recorded in the
    same Firefox. Reported, and ratcheted: the pass count may not drop below
    `taffyFloor`.

Where Firefox and the spec disagree the expectation follows the spec, from
`fixtures/spec-overrides.jsonl` (reasons in NOTES.md).
*/
module review_fixtures;

import std.algorithm : map, sort;
import std.array : array;
import std.format : format;
import std.json;
import std.stdio : File;

import css_fixtures;
import uicore : Ui;

/// Open compliance gaps: fixture → what closing it needs.
immutable string[string] knownGaps;

shared static this()
{
    knownGaps = null; // Round 2: the last two (named lines, last baselines) are closed
}

/// Round 1's Firefox-only Taffy goldens: superseded by the three-engine oracle (round 2), so only reported.
enum taffyFloor = 0;

private JSONValue overrides() @trusted
{
    import std.file : exists, readText;
    import std.string : lineSplitter, strip;
    const f = fixtureDir ~ "spec-overrides.jsonl";
    JSONValue o = parseJSON("{}");
    if (exists(f))
        foreach (line; readText(f).lineSplitter)
            if (line.strip.length)
            {
                const e = parseJSON(line);
                o[e["name"].str] = e;
            }
    return o;
}

@("fixtures.review.firefox") @system
unittest
{
    auto r = runCorpus("review-expected.jsonl", overrides());
    {
        auto log = File(fixtureDir ~ "../out/review-fixtures.txt", "w");
        size_t pass;
        foreach (name; r.keys.sort)
        {
            log.writefln("%s %s%s", r[name].status, name, r[name].why.length ? ": " ~ r[name].why : "");
            pass += r[name].status == FxResult.Status.pass;
        }
        log.writefln("pass %s of %s", pass, r.length);
    }
    string[] failed, skipped, gapsPassing;
    foreach (name; r.keys.sort)
    {
        const res = r[name];
        const gap = (name in knownGaps) !is null;
        if (res.status == FxResult.Status.pass && gap)
            gapsPassing ~= name;
        else if (res.status == FxResult.Status.fail && !gap)
            failed ~= name ~ ":" ~ res.why;
        else if (res.status == FxResult.Status.skip && !gap)
            skipped ~= name ~ " (" ~ res.why ~ ")";
    }
    assert(failed.length == 0 && skipped.length == 0 && gapsPassing.length == 0,
        format("failed %s:\n  %-(%s\n  %)\nskipped %s:\n  %-(%s\n  %)\nlisted gaps now passing: %s",
            failed.length, failed, skipped.length, skipped, gapsPassing));
}

@("fixtures.taffy.firefox") @system
unittest
{
    import std.file : exists;
    import std.file : dirEntries, SpanMode;
    import std.path : baseName;
    if (!exists(fixtureDir ~ "taffy-grid"))
        return;
    FxResult[string] r;
    foreach (string f; dirEntries(fixtureDir ~ "taffy-grid", "shard-*.jsonl", SpanMode.shallow))
        foreach (k, v; runCorpus("taffy-grid/" ~ baseName(f)))
            r[k] = v;
    size_t pass, fail, skip;
    size_t[string] skipWhy;
    auto log = File(fixtureDir ~ "../out/taffy-fixtures.txt", "w");
    foreach (name; r.keys.sort)
    {
        const res = r[name];
        final switch (res.status)
        {
            case FxResult.Status.pass: pass++; break;
            case FxResult.Status.fail: fail++; log.writefln("FAIL %s:%s", name, res.why); break;
            case FxResult.Status.skip:
                skip++;
                skipWhy[res.why]++;
                log.writefln("SKIP %s: %s", name, res.why);
                break;
            case FxResult.Status.disputed: break;
        }
    }
    log.writefln("pass %s fail %s skip %s of %s", pass, fail, skip, r.length);
    import std.stdio : writefln;
    writefln("taffy grid fixtures in Firefox: pass %s, fail %s, skip %s (of %s)", pass, fail, skip, r.length);
    assert(pass >= taffyFloor, format("%s passing, floor %s", pass, taffyFloor));
}

/// Round 2: the three-engine Taffy corpus: passes may not drop below this (it only rises).
enum taffyOracleFloor = 590;

/**
Round 2: Taffy's grid suite against part A's voted goldens
(`fixtures/oracle/taffy-grid`, three engines). The gate: every `agreed` and
`majority` fixture passes, every `disputed` one with an approved override
passes it, the disputed ones without one are listed, nothing is skipped.
Until it holds, the pass count is ratcheted (`taffyOracleFloor`) and the log
(`out/taffy-oracle.txt`) lists every fail, skip and dispute.
*/
@("fixtures.taffy.oracle") @system
unittest
{
    import std.file : exists;
    import std.stdio : writefln;
    if (!exists(fixtureDir ~ "oracle/taffy-grid"))
        return;
    auto r = runOracleCorpus("taffy-grid");
    size_t pass, fail, skip, disputed;
    auto log = File(fixtureDir ~ "../out/taffy-oracle.txt", "w");
    foreach (name; r.keys.sort)
    {
        const res = r[name];
        final switch (res.status)
        {
            case FxResult.Status.pass: pass++; break;
            case FxResult.Status.fail: fail++; log.writefln("FAIL %s:%s", name, res.why); break;
            case FxResult.Status.skip: skip++; log.writefln("SKIP %s: %s", name, res.why); break;
            case FxResult.Status.disputed: disputed++; log.writefln("DISPUTED %s: %s", name, res.why); break;
        }
    }
    log.writefln("pass %s fail %s skip %s disputed %s of %s", pass, fail, skip, disputed, r.length);
    writefln("taffy grid fixtures, three-engine oracle: pass %s, fail %s, skip %s, disputed %s (of %s)",
        pass, fail, skip, disputed, r.length);
    assert(pass >= taffyOracleFloor, format("%s passing, floor %s", pass, taffyOracleFloor));
}

/**
Round 2: the round-1 invariants over every oracle fixture the engine runs
(margins, min/max sizes, aspect ratios, abspos, named lines, percentages,
flex and block contents, rtl): the query cache on and off give the same
edges, every flow box's measure agrees with its arrange, and a second
layout is identical.
*/
@("fixtures.taffy.invariants") @system
unittest
{
    import std.file : dirEntries, exists, readText, SpanMode;
    import std.string : lineSplitter, strip;
    if (!exists(fixtureDir ~ "oracle/taffy-grid"))
        return;
    auto ui = new Ui;
    string[] bad;
    size_t checked;
    foreach (string f; dirEntries(fixtureDir ~ "oracle/taffy-grid", "shard-*.jsonl", SpanMode.shallow))
    {
        bool header = true;
        foreach (line; readText(f).lineSplitter)
        {
            if (line.strip.length == 0)
                continue;
            if (header)
            {
                header = false;
                continue;
            }
            const fx = parseJSON(line);
            int[4][] on, off, again;
            string[] v1, v2, v3;
            const r = runOracleFixture(fx, ui, true, on, v1);
            if (r.status == FxResult.Status.skip || r.status == FxResult.Status.disputed)
                continue;
            cast(void) runOracleFixture(fx, ui, false, off, v2);
            cast(void) runOracleFixture(fx, ui, true, again, v3);
            checked++;
            const name = fx["name"].str;
            if (on != off)
                bad ~= name ~ ": cache on/off differ";
            if (on != again)
                bad ~= name ~ ": not deterministic";
            if (v1.length)
                bad ~= format("%s: measure/arrange: %-(%s; %)", name, v1);
        }
    }
    assert(checked > 500, format("only %s fixtures checked", checked));
    assert(bad.length == 0, format("%s of %s fixtures break an invariant:\n  %-(%s\n  %)", bad.length, checked, bad));
}

/**
Round 2: part B's own three-engine corpus (`fixtures/engine/test_fixtures/engine-grid/`,
voted by part A's harness into `fixtures/engine-oracle/engine-grid/`): vertical writing
modes (vertical grids, orthogonal items both ways, `vertical-rl`), subgrid line
names inherited from the host (lines, areas, rows, with the subgrid's own), and
a subgrid's percentage padding during the host's sizing. The gate in full:
every agreed and majority fixture passes, nothing is skipped.
*/
@("fixtures.engine.oracle") @system
unittest
{
    import std.file : exists;
    if (!exists(fixtureDir ~ "engine-oracle/engine-grid"))
        return;
    auto r = runOracleCorpus("engine-grid", "engine-oracle/");
    string[] bad;
    auto log = File(fixtureDir ~ "../out/engine-oracle.txt", "w");
    foreach (name; r.keys.sort)
    {
        log.writefln("%s %s%s", r[name].status, name, r[name].why.length ? ": " ~ r[name].why : "");
        if (r[name].status == FxResult.Status.fail || r[name].status == FxResult.Status.skip)
            bad ~= name ~ ": " ~ r[name].why;
    }
    assert(bad.length == 0, format("%s of %s:\n  %-(%s\n  %)", bad.length, r.length, bad));
}

/**
Round 2: the utopia.fyi demo (https://utopia.fyi/: its `.demo` CSS values, its text as em-sized
`inline-block` atoms) at 19 widths from 210 to 767 px, voted by part A into the fractional-font tier
(`fixtures/oracle/engine-utopia/`, SCHEMA.md "The fractional-font tier"). Its fluid steps make every
edge fractional, so each fixture is held to the tier gate: every unrounded edge within the voters'
range (`expected.tier.lo` … `hi`) and every line box's line count exact. Then the bias check over all
of them: the mean signed error from the median, per axis over the edges where the voters are not all
integral, at most `min(max(0.1, W), W + 0.05)` px from 0, `W` being the largest of the voters' own mean
deviations (SCHEMA.md: no more biased than the most biased browser, or than 0.1 px when every browser is
within that, and never more than 0.05 px past the most biased one).
*/
@("fixtures.engine.utopia") @system
unittest
{
    import std.algorithm : max, min, sum;
    import std.math : abs;
    import std.file : exists;
    if (!exists(fixtureDir ~ "oracle/engine-utopia"))
        return;
    TierBias bias;
    tierSink = &bias;
    scope (exit) tierSink = null;
    auto r = runOracleCorpus("engine-utopia");
    string[] bad;
    auto log = File(fixtureDir ~ "../out/engine-utopia.txt", "w");
    foreach (name; r.keys.sort)
    {
        log.writefln("%s %s%s", r[name].status, name, r[name].why.length ? ": " ~ r[name].why : "");
        if (r[name].status != FxResult.Status.pass)
            bad ~= name ~ ": " ~ r[name].why;
    }
    assert(r.length == 19, format("%s fixtures", r.length));
    assert(bad.length == 0, format("%s of %s:\n  %-(%s\n  %)", bad.length, r.length, bad));
    double mean(const double[] xs) => xs.length ? xs.sum / xs.length : 0;
    foreach (axis; 0 .. 2)
    {
        const ours = axis ? bias.v : bias.h;
        const voters = axis ? bias.voterV : bias.voterH;
        double worst = 0;
        string each;
        foreach (k; voters.keys.sort)
        {
            worst = abs(mean(voters[k])) > worst ? abs(mean(voters[k])) : worst;
            each ~= format(" %s %+.4f", k, mean(voters[k]));
        }
        const m = mean(ours);
        log.writefln("bias %s: ours %+.4f px over %s edges; voters%s", axis ? "vertical" : "horizontal", m, ours.length, each);
        assert(ours.length >= 200, format("bias %s: %s edges (fewer than 200)", axis ? "vertical" : "horizontal", ours.length));
        const bound = min(max(0.1, worst), worst + 0.05);
        log.writefln("bias %s: bound %.4f px (voters' worst %.4f)", axis ? "vertical" : "horizontal", bound, worst);
        assert(abs(m) <= bound, format("bias %s: %+.4f px, bound %.4f (voters' worst %.4f)", axis ? "v" : "h", m, bound, worst));
    }
}

/// Round 2: every voted corpus's pass floor (they only rise).
immutable size_t[string] oracleFloors;
/// Round 2: every voted corpus's ceiling on in-scope skips (fixtures the harness cannot express that need
/// no out-of-scope formatting context; they only fall, to 0 for the gate).
immutable size_t[string] inScopeSkipCeilings;
/// Round 2: every voted corpus's ceiling on in-scope failures (they only fall, to 0 for the gate): part A's
/// labels leave inline-block atoms alone on their lines in scope (the atom form of Ahem text).
immutable size_t[string] inScopeFailCeilings;

shared static this()
{
    oracleFloors = ["taffy-grid": 590, "review": 46, "wpt-check-layout": 3406, "wpt-subgrid": 335, "ladybird-subgrid": 33, "fuzz": 3,
        "engine-utopia": 19];
    inScopeSkipCeilings = ["taffy-grid": 0, "review": 0, "wpt-check-layout": 2, "wpt-subgrid": 0, "ladybird-subgrid": 0, "fuzz": 0,
        "engine-utopia": 0];
    inScopeFailCeilings = ["taffy-grid": 0, "review": 0, "wpt-check-layout": 0, "wpt-subgrid": 0, "ladybird-subgrid": 0, "fuzz": 0,
        "engine-utopia": 0];
}

/**
Round 2: the gate over every corpus part A voted (`fixtures/oracle/<corpus>/`). A fail or skip
that needs a formatting context outside Grid compliance (inline formatting, floats, multi-column,
tables, line-clamp: the owner's scope, 2026-11-30; `scopeOf`) counts as out of scope, by mode.
Everything else gates: in-scope fails and skips stay under their ceilings
(`inScopeSkipCeilings`, falling to 0), passes stay over their floor (`oracleFloors`, rising). The
log (`out/oracle-<corpus>.txt`) lists every fail, skip, out-of-scope fixture and dispute; the
summary table is `out/oracle-summary.txt`.
*/
@("fixtures.oracle.all") @system
unittest
{
    import std.file : exists;
    import std.stdio : writefln;
    string[] bad;
    auto sum = File(fixtureDir ~ "../out/oracle-summary.txt", "w");
    sum.writeln("| corpus | pass | fail | skip (in scope) | out of scope, by mode | disputed |");
    sum.writeln("| --- | --- | --- | --- | --- | --- |");
    foreach (corpus; oracleFloors.keys.sort)
    {
        if (!exists(fixtureDir ~ "oracle/" ~ corpus))
            continue;
        auto r = runOracleCorpus(corpus);
        size_t pass, fail, skip, disputed, oos;
        size_t[string] byMode;
        auto log = File(fixtureDir ~ "../out/oracle-" ~ corpus ~ ".txt", "w");
        foreach (name; r.keys.sort)
        {
            const res = r[name];
            if (res.outOfScope.length)
            {
                oos++;
                byMode[res.outOfScope]++;
                log.writefln("OUT OF SCOPE (%s) %s %s: %s", res.outOfScope,
                    res.status == FxResult.Status.fail ? "fail" : "skip", name, res.why);
                continue;
            }
            final switch (res.status)
            {
                case FxResult.Status.pass: pass++; break;
                case FxResult.Status.fail: fail++; log.writefln("FAIL %s:%s", name, res.why); break;
                case FxResult.Status.skip: skip++; log.writefln("SKIP %s: %s", name, res.why); break;
                case FxResult.Status.disputed: disputed++; log.writefln("DISPUTED %s: %s", name, res.why); break;
            }
        }
        string modes;
        foreach (m; byMode.keys.sort)
            modes ~= format("%s%s %s", modes.length ? ", " : "", m, byMode[m]);
        log.writefln("pass %s fail %s skip %s out-of-scope %s (%s) disputed %s of %s", pass, fail, skip, oos, modes,
            disputed, r.length);
        writefln("oracle %s: pass %s, fail %s, skip %s, out of scope %s (%s), disputed %s (of %s)", corpus, pass,
            fail, skip, oos, modes, disputed, r.length);
        sum.writefln("| `%s` | %s | %s | %s | %s | %s |", corpus, pass, fail, skip, oos ? format("%s: %s", oos, modes) : "0",
            disputed);
        if (pass < oracleFloors[corpus])
            bad ~= format("%s: %s passing, floor %s", corpus, pass, oracleFloors[corpus]);
        if (fail > inScopeFailCeilings[corpus])
            bad ~= format("%s: %s in-scope fixtures fail, ceiling %s", corpus, fail, inScopeFailCeilings[corpus]);
        if (skip > inScopeSkipCeilings[corpus])
            bad ~= format("%s: %s in-scope skips, ceiling %s", corpus, skip, inScopeSkipCeilings[corpus]);
    }
    assert(bad.length == 0, format("%-(%s\n%)", bad));
}

/**
Round 2: the spec overrides (`fixtures/oracle/spec-overrides.jsonl`), the owner's review gating them:
every `approved` override must pass (the record's golden, which the override supplies, by the
record's `exact` rule; it gates whether the vote is disputed or a majority it overrules); a `rejected` one is ignored (the vote stands); a `proposed` one is run and
listed, not gated. The log is `out/oracle-overrides.txt`.
*/
@("fixtures.oracle.overrides") @system
unittest
{
    import std.file : dirEntries, exists, readText, SpanMode;
    import std.string : lineSplitter, strip;
    const of = fixtureDir ~ "oracle/spec-overrides.jsonl";
    if (!exists(of))
        return;
    JSONValue[string] byName;
    foreach (line; readText(of).lineSplitter)
        if (line.strip.length)
        {
            const o = parseJSON(line);
            byName[o["corpus"].str ~ "/" ~ o["name"].str] = o;
        }
    auto ui = new Ui;
    auto log = File(fixtureDir ~ "../out/oracle-overrides.txt", "w");
    string[] bad;
    size_t approved, found;
    foreach (corpus; oracleFloors.keys.sort)
        // (Round 3: in name order: the directory's order differs between hosts, and so did the log)
        foreach (f; dirEntries(fixtureDir ~ "oracle/" ~ corpus, "shard-*.jsonl", SpanMode.shallow).map!(e => e.name).array.sort)
        {
            bool header = true;
            foreach (line; readText(f).lineSplitter)
            {
                if (line.strip.length == 0)
                    continue;
                if (header)
                {
                    header = false;
                    continue;
                }
                auto fx = parseJSON(line);
                const key = corpus ~ "/" ~ fx["name"].str;
                if (key !in byName)
                    continue;
                found++;
                const review = byName[key]["review"].str;
                if (review == "rejected")
                {
                    log.writefln("rejected %s (vote %s: the vote stands)", key, fx["status"].str);
                    continue;
                }
                // an approved override is the record's golden already (`exact` as `SCHEMA.md` says: off the pixel
                // grid, both `grid_span_13_*` and the abspos one compare within 1 px); a proposed one is put in
                if (review != "approved" || "expected" !in fx.object)
                    fx["expected"] = JSONValue(["edges": byName[key]["edges"]]);
                const r = runOracleFixture(fx, ui);
                log.writefln("%s %s (vote %s, override %s)%s", r.status, key, fx["status"].str,
                    review, r.why.length ? ": " ~ r.why : "");
                if (review == "approved")
                {
                    approved++;
                    if (r.status != FxResult.Status.pass)
                        bad ~= format("%s: %s %s", key, r.status, r.why);
                }
            }
        }
    log.writefln("overrides %s (in the corpora %s), approved %s, approved failing %s", byName.length, found, approved, bad.length);
    assert(found == byName.length, format("%s of %s overrides name no fixture", byName.length - found, byName.length));
    assert(bad.length == 0, format("approved overrides failing:\n  %-(%s\n  %)", bad));
}

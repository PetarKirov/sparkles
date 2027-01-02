#!/usr/bin/env dub
/+ dub.sdl:
    name "resumable-pipeline"
    dependency "sparkles:core-cli" path="../../.."
    targetPath "build"
    buildType "checked" {
        buildOptions "optimize" "inline" "debugInfo"
    }
+/

// ci: build-only
// dub run --single libs/core-cli/examples/resumable-pipeline.d -- --trace
//
// Leave this tab while the tests run. Open Activity (Ctrl+Shift+Space,
// then i) and follow the blocked row back. With programResume.mode = "ask",
// quit the whole terminal at a decision, reopen it and review the command.
// Each stage can be repeated safely. No files, network or real deployments.

module resumable_pipeline_example;

import std.algorithm.searching : canFind;
import std.conv : text;
import std.stdio : stderr, stdout, writeln;

import sparkles.base.term_caps : detectTermCaps, terminalSize;
import sparkles.core_cli.args : HelpInfo, Option, parseCli, reportCliError;
import sparkles.core_cli.program_protocol : ProgramStatus, S = StatusState, WaitKind;
import sparkles.core_cli.program_terminal : ProgramTerminal;
import sparkles.ui.components.live : LiveRegion;
import sparkles.ui.components.meter : meter, meterGlyphs;
import sparkles.ui.components.tasklist : TaskReporter;
import sparkles.ui.components.theme : makeTheme, Semantic;

struct Options
{
    @(Option("auto", description: "Retry and approve the simulation without prompting"))
    bool automatic;
    @(Option("trace", description: "Print protocol traffic above the live tasks"))
    bool trace;
    @(Option("interval", description: "Milliseconds per animation step (0–2000)"))
    int interval = 130;
    @(Option("seed", description: "Reproduce the test timings and failure details"))
    uint seed = 42;
    @(Option("resume", description: "Start at fetch, build, tests, decision, retry, pack, approval or deploy"))
    string resume;
    @(Option("skipped", description: "Carry a skipped compatibility check across restart"))
    bool skipped;
}

private immutable stages = ["fetch", "build", "tests", "decision", "retry", "pack", "approval", "deploy"];
private enum title = "Release v1.4.0";
private enum app = "pipeline";
private enum compat = "tests/compat";

private struct Job
{
    string id;
    string name;
    string result;
    int steps = 10;
}

int main(string[] args) @system
{
    auto parsed = parseCli!Options(args, HelpInfo("resumable-pipeline",
        "Simulate a release with terminal status and restartable decisions"));
    if (!parsed)
        return reportCliError(parsed.error);
    auto cli = parsed.value;
    string stage = cli.resume.length ? cli.resume : "fetch";
    if (!stages.canFind(stage) || cli.interval < 0 || cli.interval > 2000)
    {
        stderr.writeln("Invalid stage or interval. See --help.");
        return 2;
    }

    ProgramTerminal term;
    if (cli.trace)
        term.trace = line => writeln(line);
    const live = term.begin();
    scope (exit) term.finish();
    const theme = makeTheme(detectTermCaps(noColors: !live));
    auto region = LiveRegion((scope const(char)[] b) { stdout.rawWrite(b); stdout.flush(); },
        () => terminalSize().width, live);
    scope (exit) region.finish(keepFrame: false);
    if (cli.trace)
        term.trace = line => region.printAbove(line);
    if (live)
    {
        stdout.write("\x1b[22;0t\x1b]2;", title, " · simulation\x1b\\");
        stdout.flush();
    }
    scope (exit) if (live) stdout.write("\x1b[23;0t");

    writeln(theme.paint(Semantic.accent, title), "  /  simulation  /  seed ", cli.seed);
    writeln("Status: ", term.statusSupported ? "Activity enabled" : "local display",
        "   Resume: ", term.resumeAvailable ? "available" : "off");
    if (cli.resume.length)
        writeln("Resuming at ", stage, cli.skipped ? " (compatibility skipped)" : "");
    if (live)
    {
        writeln("Press q to cancel. To open Activity in Sparkles, press the leader then i.");
        writeln("Leader: Ctrl+Shift+Space on desktop, Ctrl+Alt+Space on Android.");
    }

    void checkpoint()
    {
        auto restart = ["--resume", stage, "--seed", text(cli.seed), "--interval", text(cli.interval)];
        if (cli.trace) restart ~= "--trace";
        if (cli.automatic) restart ~= "--auto";
        if (cli.skipped) restart ~= "--skipped";
        if (term.resumeAvailable && !term.checkpoint(restart))
            region.printAbove("Checkpoint unavailable: could not encode the restart command.");
    }

    void root(S state, string msg, int percent = -1, WaitKind kind = WaitKind.unspecified)
    {
        term.report(ProgramStatus(state, app: app, title: title, message: msg,
            progress: percent, kind: kind));
    }

    int stop(bool cancelled)
    {
        term.withdraw();
        term.report(ProgramStatus(S.clear, "tests"));
        root(cancelled ? S.idle : S.done, cancelled ? "Cancelled" : "Simulated release complete");
        region.printAbove(cancelled ? "Cancelled. Nothing deployed." :
            "Simulation complete." ~ (cli.skipped ? " Compatibility check skipped." : " All checks passed."));
        return cancelled ? 130 : 0;
    }

    // The local checklist and the emulator get the same transitions. Multiple
    // jobs share a clock, but finish independently. Children inherit app.
    bool run(string label, int start, int end, Job[] jobs...)
    {
        auto tasks = TaskReporter(&region, theme);
        tasks.tailLines = 1;
        int ticks;
        foreach (job; jobs)
        {
            tasks.start(tasks.add(job.name, jobs.length > 1 ? 1 : 0));
            if (job.steps > ticks)
                ticks = job.steps;
        }
        foreach (tick; 0 .. ticks + 1)
        {
            root(S.working, label, start + (end - start) * tick / ticks);
            foreach (i, job; jobs)
            {
                if (tick > job.steps)
                    continue;
                const pct = tick * 100 / job.steps;
                const failed = stage == "tests" && job.id == compat;
                const finished = tick == job.steps;
                if (job.id.length)
                    term.report(ProgramStatus(!finished ? S.working : failed ? S.error : S.done,
                        job.id, title: job.name, message: finished ? job.result : null,
                        progress: finished ? -1 : pct));
                if (!finished)
                    tasks.output(i, text(meter(pct, 100, 18, meterGlyphs(theme.unicode)), " ", pct, "%"));
                else if (failed)
                    tasks.fail(i, job.result);
                else
                    tasks.succeed(i, job.result);
            }
            if (live && tick < ticks && "q\x03\x04".canFind(term.key(cli.interval)))
                return false;
        }
        return true;
    }

    char decide(string question, string keys, char automatic)
    {
        region.printAbove(theme.paint(Semantic.accent, question));
        if (!live || cli.automatic)
        {
            region.printAbove(text("Automatic choice: ", automatic));
            return automatic;
        }
        while (true)
        {
            const c = term.key();
            if ("q\x03\x04".canFind(c))
                return 'a';
            if (keys.canFind(c))
                return c;
        }
    }

    while (true)
    {
        checkpoint();
        switch (stage)
        {
            case "fetch":
                if (!run("Fetching dependencies", 0, 10, Job(null, "Fetch", "18 cached packages", 6)))
                    return stop(true);
                stage = "build";
                break;
            case "build":
                if (!run("Compiling", 10, 35, Job(null, "Compile", "4 targets")))
                    return stop(true);
                stage = "tests";
                break;
            case "tests":
                term.report(ProgramStatus(S.working, "tests", title: "Test matrix"));
                if (!run("Testing", 35, 65,
                    Job("tests/unit", "Unit", "284 passed", 6 + cast(int)(cli.seed % 4)),
                    Job("tests/integration", "Integration", "31 passed", 11 + cast(int)(cli.seed % 5)),
                    Job(compat, "Compatibility", "2 failed", 16)))
                    return stop(true);
                stage = "decision";
                break;
            case "decision":
                term.report(ProgramStatus(S.error, compat, title: "Compatibility", message: "2 failed"));
                root(S.blocked, "Retry failed tests?", 65, WaitKind.question);
                char choice;
                do
                {
                    choice = decide("Compatibility failed: [r]etry  [s]kip  [a]bort  [?] details", "rsa?", 'r');
                    if (choice == '?')
                        region.printAbove(text("Runner ", cli.seed % 8 + 1,
                            ": two fixture downloads timed out. Retry uses a warm cache."));
                } while (choice == '?');
                if (choice == 'a') return stop(true);
                cli.skipped = choice == 's';
                stage = cli.skipped ? "pack" : "retry";
                break;
            case "retry":
                if (!run("Retrying", 65, 70, Job(compat, "Compatibility retry", "2 passed", 6)))
                    return stop(true);
                stage = "pack";
                break;
            case "pack":
                term.report(ProgramStatus(S.clear, "tests"));
                if (!run("Packaging", 70, 85, Job(null, "Package", "release.tar.gz", 7)))
                    return stop(true);
                stage = "approval";
                break;
            case "approval":
                root(S.blocked, "Approve simulated deployment?", 85, WaitKind.permission);
                if (cli.skipped)
                    region.printAbove("Warning: compatibility check skipped.");
                if (term.resumeAvailable)
                    region.printAbove("Try restarting the terminal now. Review the offer to return here.");
                if (decide("Deploy to staging (simulation)?  [y]es  [n]o", "yn", 'y') != 'y')
                    return stop(true);
                stage = "deploy";
                break;
            case "deploy":
                if (!run("Deploying to staging", 85, 100, Job(null, "Deploy", "3 replicas healthy")))
                    return stop(true);
                return stop(false);
            default: assert(0);
        }
    }
}

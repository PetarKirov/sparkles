#!/usr/bin/env dub
/+ dub.sdl:
    name "terminal-protocols"
    dependency "sparkles:core-cli" path="../../.."
    targetPath "build"
    buildType "checked" {
        buildOptions "optimize" "inline" "debugInfo"
    }
+/

// ci: build-only
// dub run --single libs/core-cli/examples/terminal-protocols.d -- --trace
// Try g for the tour or choose individual experiments in a disposable tab.
// Piping the output gives a plain-text walkthrough without any terminal I/O.

module terminal_protocols_example;

import std.algorithm.searching : canFind;
import std.file : getcwd;
import std.stdio : stderr, stdout, writeln;

import sparkles.base.buffer : UniqueBuffer;
import sparkles.base.text.base_codecs : encodeBase64;
import sparkles.base.text.percent : encodePercent, PercentSet;
import sparkles.core_cli.args : HelpInfo, Option, parseCli, reportCliError;
import sparkles.core_cli.program_protocol : ProgramStatus, S = StatusState, WaitKind, writeStatus;
import sparkles.core_cli.program_terminal : ProgramTerminal;
import sparkles.core_cli.prompts : confirm, PromptIo, PromptPolicy;
import sparkles.ui.components.osc_link : oscLink;
import sparkles.ui.components.table : drawTableLines, TableProps;

struct Options
{
    @(Option("trace", description: "Start with the printable protocol trace enabled"))
    bool trace;
    @(Option("auto", description: "Run the guided tour without prompts or clipboard writes"))
    bool automatic;
    @(Option("interval", description: "Milliseconds per automatic step (0–5000)"))
    int interval = 600;
    @(Option("resume", description: "Reopen the resume experiment at checkpoint"))
    string resume;
}

private enum docs = "https://www.superlogical.com/rex/docs/build/program-status.md";

int main(string[] args) @system
{
    auto parsed = parseCli!Options(args, HelpInfo("terminal-protocols",
        "Explore terminal reports, queries and their lifetimes"));
    if (!parsed)
        return reportCliError(parsed.error);
    auto cli = parsed.value;
    if (cli.interval < 0 || cli.interval > 5000 || (cli.resume.length && cli.resume != "checkpoint"))
    {
        stderr.writeln("Invalid interval or checkpoint. See --help.");
        return 2;
    }

    ProgramTerminal term;
    string[] startup;
    term.trace = (line) { startup ~= line; };
    const live = term.begin(colours: true);
    scope (exit) term.finish();
    const automatic = !live || cli.automatic;
    void trace(string line)
    {
        if (cli.trace)
            writeln("  ", line);
    }
    term.trace = &trace;
    foreach (line; startup)
        trace(line);

    auto rows = [
        ["Program status", "OSC 7501", term.statusSupported ? "supported" : live ? "no reply" : "offline"],
        ["Program resume", "OSC 7577", term.resumeAvailable ? "token present" : "unavailable"],
        ["Colour scheme", "CSI 996", term.scheme],
    ];
    foreach (line; drawTableLines(rows, TableProps(title: "Terminal protocols")))
        writeln(line);
    if (!live)
        writeln("Offline tour. Sequences are described only; no terminal effects.");
    else
    {
        writeln("Activity: Ctrl+Shift+Space (Android: Ctrl+Alt+Space), then i.");
        writeln("Press q to quit and withdraw any checkpoint.");
    }

    bool quit;
    char readKey(int ms = -1)
    {
        stdout.flush();
        const c = term.key(ms);
        if ("q\x03\x04".canFind(c))
            quit = true;
        return c;
    }

    bool step(string hint)
    {
        writeln("  ", hint);
        if (live)
        {
            if (automatic)
                readKey(cli.interval);
            else
            {
                writeln("  [Enter] continue    [q] quit");
                while (!quit && !"\r\n".canFind(readKey())) {}
            }
        }
        return !quit;
    }

    // PromptIo shares our single byte reader: a late terminal reply cannot
    // answer the question. None of these actions runs unattended.
    bool permission(string prompt)
    {
        if (automatic)
            return false;
        PromptIo io;
        io.write = (scope const(char)[] b) { stdout.rawWrite(b); stdout.flush(); };
        io.readLine = () {
            const c = readKey();
            if (quit)
                return null;
            if (c == 'y' || c == 'Y')
            {
                writeln("yes");
                return "yes";
            }
            writeln("no");
            return "no";
        };
        const answer = confirm(prompt, false, PromptPolicy.interactive, io);
        return answer.hasValue && answer.value;
    }

    // Only the playground emits these companion protocols. The two
    // application protocols always go through the shared, validating API.
    void osc(string body_)
    {
        trace("→ OSC " ~ body_ ~ " ST");
        if (live)
        {
            stdout.write("\x1b]", body_, "\x1b\\");
            stdout.flush();
        }
    }
    void csi(string body_)
    {
        trace("→ CSI " ~ body_);
        if (live)
        {
            stdout.write("\x1b[", body_);
            stdout.flush();
        }
    }
    bool hasRecords;
    void status(ProgramStatus s)
    {
        hasRecords = s.state != S.clear;
        if (!term.report(s))
        {
            UniqueBuffer!(char, 256) b;
            if (writeStatus(b, s))
                writeln("  Preview: OSC ", b[2 .. $-2], " ST");
        }
    }
    void clear()
    {
        if (hasRecords)
            status(ProgramStatus(S.clear, "tour"));
    }

    void hierarchy()
    {
        writeln("\n1  /  One application, two workers");
        status(ProgramStatus(S.working, "tour", "studio", "Photo import", "Reading card"));
        status(ProgramStatus(S.working, "tour/raw", title: "Originals", progress: 35));
        status(ProgramStatus(S.working, "tour/web", title: "Previews", progress: 80));
        if (!step("Both workers inherit app=studio. Inspect the three records in Activity.")) return;
        status(ProgramStatus(S.done, "tour/web", title: "Previews", message: "120 ready"));
        status(ProgramStatus(S.error, "tour/raw", title: "Originals", message: "Volume full"));
        if (!step("The error takes priority. Acknowledging a mark does not delete the record.")) return;
        status(ProgramStatus(S.working, "tour/raw", title: "Originals", progress: 95));
        if (!step("Retry replaces the entire error record. Its old message disappears.")) return;
        clear();
        writeln("  Clearing tour removes both workers, leaving unrelated records alone.");
    }

    void progress()
    {
        writeln("\n2  /  Percentage, question, permission and authentication");
        osc("9;4;1;65");
        scope (exit) osc("9;4;0");
        if (!step("OSC 9;4 shows a single 65% progress indicator where supported.")) return;
        foreach (i, msg; ["Which destination?", "Replace existing files?", "Sign in to the archive"])
        {
            static immutable kinds = [WaitKind.question, WaitKind.permission, WaitKind.auth];
            status(ProgramStatus(S.blocked, "tour", "studio", "Import", msg, 65, kinds[i]));
            if (!step(msg ~ "  (Simulation only. Never enter credentials.)")) return;
        }
        status(ProgramStatus(S.idle, "tour", "studio", "Import", "Cancelled"));
        if (step("User cancellation returns to idle."))
            clear();
    }

    void resumeExperiment(bool restored)
    {
        writeln("\n3  /  Offer a restart command");
        if (restored)
            writeln("  Resumed at checkpoint. This new process reports again.");
        string[] command = ["--resume", "checkpoint"];
        if (cli.trace) command ~= "--trace";
        if (!term.checkpoint(command))
        {
            writeln("  No offer sent. A restart needs a valid token, executable and directory.");
            writeln("  In Sparkles, enable workspace restore and programResume.mode = ask.");
            writeln("  OSC 7577 uses a per-PTY token. It has no query or reply.");
            return;
        }
        if (!step("Offer sent. Restart the whole terminal now, or continue to withdraw it.")) return;
        if (term.withdraw())
            writeln("  Sent authenticated clear. This command should no longer be offered.");
    }

    void identity()
    {
        writeln("\n4  /  Titles, directory and hyperlink");
        csi("22;0t");
        scope (exit) csi("23;0t");
        osc("0;Photo studio");
        osc("1;Studio");
        osc("2;Photo studio - import");
        if (live)
        {
            UniqueBuffer!(char, 256) path;
            encodePercent!(PercentSet(extraUnreserved: "-._~/"))(path, getcwd());
            osc("7;file://" ~ path[].idup);
            trace("→ OSC 8 ; ; " ~ docs ~ " BEL … OSC 8 ; ; BEL");
            writeln("  ", oscLink("Program Status specification", docs));
        }
        else writeln("  OSC 7 reports the current directory. OSC 8 links to ", docs);
        step("Inspect the title and link. The title is restored on terminals with a title stack.");
    }

    void notifications()
    {
        writeln("\n5  /  One-shot notifications");
        writeln("  Delivery depends on terminal policy and focus. No Activity record is needed.");
        if (automatic) return;
        writeln("  Send one notification: [1] OSC 9  [2] OSC 99  [3] OSC 777  [Enter] back");
        switch (readKey())
        {
            case '1': osc("9;Photo previews ready"); break;
            case '2':
                osc("99;i=tour:d=0;Photo studio");
                osc("99;i=tour:p=body;Previews ready");
                break;
            case '3': osc("777;notify;Photo studio;Previews ready"); break;
            default: break;
        }
    }

    void colours()
    {
        writeln("\n6  /  Foreground, background and scheme");
        foreach (line; startup)
            writeln("  ", line);
        writeln("  OSC 10/11 request colours. CSI ?996n requests the scheme: ", term.scheme);
        csi("?2031h");
        scope (exit) csi("?2031l");
        const previous = cli.trace;
        cli.trace = true;
        scope (exit) cli.trace = previous;
        step("Change light/dark mode now. Watch for an unsolicited CSI ?997 report.");
        writeln("  Latest scheme: ", term.scheme);
    }

    void lifetime()
    {
        writeln("\n7  /  Prompt boundaries and resets");
        writeln("  OSC 133 A drops working and blocked records. Done and error survive.");
        writeln("  A soft reset keeps records; a full reset clears all status, never resume.");
        if (!permission("Simulate a prompt? This clears transient records across this pane.")) return;
        status(ProgramStatus(S.working, "tour", "studio", "Import"));
        status(ProgramStatus(S.done, "tour/web", title: "Previews"));
        if (!step("Inspect the two rows before the prompt.")) return;
        osc("133;A");
        stdout.write("  studio> ");
        osc("133;B");
        writeln("import");
        osc("133;C");
        osc("133;D;0");
        if (!step("Inspect Activity again. Only the completed preview should remain.")) return;
        if (permission("Send full reset (RIS)? This erases the screen and all status records."))
        {
            stdout.write("\x1bc");
            stdout.flush();
            trace("→ ESC c");
        }
        clear();
    }

    void clipboard()
    {
        writeln("\n8  /  Clipboard write only");
        enum sample = "Hello from Sparkles";
        writeln("  OSC 52 can replace your clipboard. This example never reads it.");
        if (!permission("Replace your clipboard with “" ~ sample ~ "” using OSC 52?")) return;
        UniqueBuffer!(char, 64) encoded;
        encodeBase64(encoded, cast(const(ubyte)[]) sample);
        osc("52;c;" ~ encoded[].idup);
        writeln("  Write requested. The terminal may ask separately or ignore it.");
    }

    void action(char choice)
    {
        switch (choice)
        {
            case '1': hierarchy(); break;
            case '2': progress(); break;
            case '3': resumeExperiment(false); break;
            case '4': identity(); break;
            case '5': notifications(); break;
            case '6': colours(); break;
            case '7': lifetime(); break;
            case '8': clipboard(); break;
            case 't': cli.trace = !cli.trace; break;
            case 'g':
                foreach (char item; "12345678")
                {
                    if (quit) break;
                    action(item);
                }
                break;
            default: break;
        }
    }

    if (cli.resume.length)
        resumeExperiment(true);
    else if (automatic)
        action('g');
    while (!automatic && !quit)
    {
        writeln("\n  [1] Task hierarchy      [2] Progress and blocking");
        writeln("  [3] Resume checkpoint   [4] Titles, cwd and links");
        writeln("  [5] Notifications       [6] Colours and scheme");
        writeln("  [7] Prompt and reset    [8] Clipboard write");
        writeln("  [g] Guided tour         [t] Trace: ", cli.trace ? "on" : "off", "     [q] Quit");
        action(readKey());
    }
    term.withdraw();
    clear();
    writeln("Tour finished.");
    return 0;
}

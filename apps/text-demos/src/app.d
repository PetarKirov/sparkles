/// The text demos' entry point and command line.
module app;

import sparkles.base.driver_libc : reexecOntoDriverGlibc;
import sparkles.base.logger : LogLevel;
import sparkles.core_cli.args : Command, failRun, Flatten, Option, ranOk, runCli, RunExpected;
import sparkles.ui_app.gui_options : GuiOptions, NativeOptions;
import sparkles.ui_app.host : FramePacing, PointerUnit, RunConfig;
import sparkles.ui_app.run : asRunResult;
import sparkles.ui_app.run_app : runApp;

import shell : Demos;

int main(string[] args)
{
    reexecOntoDriverGlibc();
    return runCli!TextDemos(args);
}

/// The demos of pretext (chenglou/pretext), on sparkles:text-layout.
@(Command("text-demos",
    shortDescription: "Pretext's text-layout demos, natively: measured, laid out and drawn on the Vulkan canvas.",
))
struct TextDemos
{
    @(Option("page", description: "Open this page (a name prefix: accordion, bubbles, …).", placeholder: "NAME"))
    string page;

    @(Option("list", description: "Print the pages and exit."))
    bool list;

    @(Option("font-dir", description: "Where the faces are (default: $SPARKLES_FONTS_PATH).", placeholder: "DIR"))
    string fontDir;

    @(Option("shot", description: "Capture a screenshot here after --shot-frames refreshes, then quit.", placeholder: "PATH"))
    string shot;

    @(Option("shot-frames", description: "Frames to run before --shot captures."))
    int shotFrames = 30;

    @(Option("no-hud", description: "Hide the timing readout."))
    bool noHud;

    @Flatten("GUI Options")
    GuiOptions gui;

    @Flatten("Native Window Options")
    NativeOptions native;

    RunExpected!void run()
    {
        import std.process : environment;
        import std.stdio : writefln;

        auto demos = new Demos(fontDir.length ? fontDir : environment.get("SPARKLES_FONTS_PATH", ""));
        if (list)
        {
            foreach (p; demos.pages)
                writefln("%-26s %s", p.name, p.blurb);
            return ranOk();
        }
        if (!demos.kit.ready)
            return failRun("no NotoSans.ttf/NotoSerif.ttf in the font directory: pass --font-dir");
        if (page.length && !demos.select(page))
            return failRun("no page named " ~ page);
        demos.shotPath = shot;
        demos.shotFrames = shotFrames;
        demos.hud = !noHud;

        RunConfig cfg = {
            title: "text-demos",
            gui: gui,
            native: native,
            motion: true, // hover, drag
            pointerUnit: PointerUnit.pixels,
            // A game loop: every page animates or may, and a frame count
            // (`--shot-frames`) is then a count of refreshes.
            pacing: FramePacing.display,
        };
        if (!cfg.gui.noGui && !cfg.gui.tui)
            cfg.gui.gui = true;
        return asRunResult(runApp(demos, cfg), "text-demos");
    }
}

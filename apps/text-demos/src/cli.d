/**
The text demos' command line, shared by both entries: the desktop `main`
(app.d) and the Android activity (android_entry.d). Its own module because
dub leaves a library's app.d out as a program's main.
*/
module cli;

import sparkles.core_cli.args : Command, failRun, Flatten, Option, ranOk, RunExpected;
import sparkles.ui_app.gui_options : GuiOptions, NativeOptions;
import sparkles.ui_app.host : FramePacing, PointerUnit, RunConfig;
import sparkles.ui_app.run : asRunResult;
import sparkles.ui_app.run_app : runApp;

import shell : Demos;

/// The demos from `args`, as `main` receives them; the process's exit status.
int run(string[] args)
{
    import core.time : MonoTime;
    import pages.markdown_chat : chatAppStart;
    import sparkles.core_cli.args : runCli;

    chatAppStart = MonoTime.currTime;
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

    @(Option("shot", description: "Capture the --shot-frames-th presented frame here, then quit.", placeholder: "PATH"))
    string shot;

    @(Option("shot-frames", description: "Which presented frame --shot captures: one the window submitted and the swapchain accepted for display, counted by the host (not a paint, and not a refresh seen)."))
    uint shotFrames = 30;

    @(Option("no-hud", description: "Hide the timing readout."))
    bool noHud;

    @(Option("chat-messages", description: "Messages in the Markdown Chat's thread (default 10000).", placeholder: "N"))
    size_t chatMessages = 10_000;

    @(Option("chat-threads", description: "Markdown Chat: threads preparing the messages while one parses (0: one per 2,500 messages, up to 8).", placeholder: "N"))
    uint chatThreads = 0;

    @(Option("chat-at", description: "Markdown Chat: open on this message instead of the last.", placeholder: "N"))
    size_t chatAt = size_t.max;

    @(Option("chat-on-paint", description: "Markdown Chat: build the thread in the first paint, after the window's start, rather than beside it."))
    bool chatOnPaint;

    @(Option("chat-stress", description: "Markdown Chat: sweep the chat's width from the start and print the worst frames."))
    bool chatStress;

    @Flatten("GUI Options")
    GuiOptions gui;

    @Flatten("Native Window Options")
    NativeOptions native;

    RunExpected!void run()
    {
        import std.process : environment;
        import std.stdio : writefln;

        const faces = fontDir.length ? fontDir : environment.get("SPARKLES_FONTS_PATH", "");
        auto demos = new Demos(faces);
        // No preload or chat worker outlives the run.
        scope (exit)
            demos.close();
        if (list)
        {
            foreach (p; demos.pages)
                writefln("%-26s %s\n%-26s %s", p.name, p.blurb, "", p.credit);
            return ranOk();
        }
        if (!demos.kit.ready)
            return failRun("no NotoSans.ttf/NotoSerif.ttf in the font directory: pass --font-dir");
        if (page.length && !demos.select(page))
            return failRun("no page named " ~ page);
        demos.hud = !noHud;
        {
            import pages.markdown_chat : chatMessageCount, chatStress_ = chatStress;
            chatMessageCount = chatMessages;
            chatStress_ = chatStress;
            import pages.markdown_chat : chatThreads_ = chatThreads;
            chatThreads_ = chatThreads;
            import pages.markdown_chat : chatAt_ = chatAt;
            chatAt_ = chatAt;
        }

        // The chat is the one page with hundreds of milliseconds of work
        // before its first frame: opened on it, that work runs beside the
        // window's start (`--chat-on-paint` keeps it in the first paint).
        if (!chatOnPaint)
            demos.preloadChat();

        RunConfig cfg = {
            title: "text-demos",
            gui: gui,
            native: native,
            motion: true, // hover, drag
            pointerUnit: PointerUnit.pixels,
            // A game loop: every page animates or may, drawn every refresh.
            pacing: FramePacing.display,
        };
        // `--shot` is the host's own capture (`--debug shot=PATH frames=N`):
        // it counts the frames whose present the swapchain accepted and reads
        // back the last of them, recorded into that frame's submitted
        // commands — never a paint abandoned before submission.
        if (shot.length)
        {
            cfg.native.debugging.shot = shot;
            cfg.native.debugging.frames = shotFrames > 0 ? shotFrames : 1;
        }
        if (!cfg.gui.noGui && !cfg.gui.tui)
            cfg.gui.gui = true;
        // The window's own faces (the title bar's, the interface's) come
        // from the bundle the pages draw with, which `--font-dir` names to
        // the demos (the shared option of that name is shadowed by theirs).
        // On Android there is no fontconfig; on the desktop, asking it
        // (`fc-match`, run several times) took 110 ms of the window's start.
        if (!cfg.gui.fontDir.length && faces.length)
            cfg.gui.fontDir = [faces];
        return asRunResult(runApp(demos, cfg), "text-demos");
    }
}

/**
The editor's acceptance workloads (`EAP27`–`EAP30`, plan item 9): a 1 MiB and
a 10 MiB source file and a 1 MiB single line, each opened, drawn, edited and
searched through the real app and the recording host. Each phase reports
its wall time separately (open, the first frame, the median steady frame,
an edit with its frame, a find-next with its frame), so a regression names
the phase it lives in. `editor.workload.actions` puts a dozen kinds of
document through every common action. Run with
`dub test :editor -b bench -- --bench -i editor.workload`.
*/
module workloads_test;

import core.time : Duration, MonoTime;
import sparkles.test_runner.attributes : workload;

version (unittest):

private string sourceOf(size_t bytes, bool oneLine) @safe pure nothrow
{
    enum line = "    int value = compute(alpha, beta) + 42; // a typical line of code\n";
    auto result = new char[bytes];
    foreach (i, ref c; result)
        c = oneLine && line[i % line.length] == '\n' ? ' ' : line[i % line.length];
    return (() @trusted => cast(string) result)();
}

private double ms(Duration d) @safe pure nothrow @nogc => d.total!"hnsecs" / 10_000.0;

@("editor.workload.documents")
@workload
@system unittest
{
    import std.algorithm : sort;
    import std.stdio : writefln, writeln;
    import editor_app : EditorApp;
    import commands : Command, CommandId;
    import sparkles.input : Key, keyEvent;
    import sparkles.ui_app.record : RecordingHost;
    import sparkles.ui_app.run_app : AppTheme, FrameSnapshot, presentApp;
    import sparkles.ui.editor.command : EditCommand;
    import sparkles.ui.style : defaultTwoslashPalette;

    writeln("\neditor workloads: wall ms per phase (recording host, 120×40 cells)");
    writefln("%-18s %9s %9s %9s %9s %9s", "document", "open", "first", "steady", "edit", "find");
    static struct Case { string name; size_t bytes; bool oneLine; }
    foreach (c; [Case("1 MiB source", 1 << 20, false), Case("10 MiB source", 10 << 20, false),
        Case("1 MiB one line", 1 << 20, true)])
    {
        auto app = new EditorApp;
        scope (exit) destroy(*app);
        RecordingHost host;
        host.size.width = 120;
        host.size.height = 40;
        FrameSnapshot frame;
        const bytes = sourceOf(c.bytes, c.oneLine);
        auto start = MonoTime.currTime;
        assert(app.openBytes(c.name ~ ".c", bytes));
        const open = MonoTime.currTime - start;
        start = MonoTime.currTime;
        presentApp(*app, host, AppTheme(defaultTwoslashPalette()), frame);
        const first = MonoTime.currTime - start;
        Duration[15] frames;
        foreach (ref f; frames)
        {
            start = MonoTime.currTime;
            presentApp(*app, host, AppTheme(defaultTwoslashPalette()), frame);
            f = MonoTime.currTime - start;
        }
        sort(frames[]);
        app.document.field.run(EditCommand.setRange(bytes.length / 2, bytes.length / 2));
        start = MonoTime.currTime;
        app.document.field.insert("x");
        presentApp(*app, host, AppTheme(defaultTwoslashPalette()), frame);
        const edit = MonoTime.currTime - start;
        app.execute(CommandId(Command.find));
        app.finder.query.setText("compute");
        start = MonoTime.currTime;
        app.execute(CommandId(Command.findNext));
        presentApp(*app, host, AppTheme(defaultTwoslashPalette()), frame);
        const find = MonoTime.currTime - start;
        writefln("%-18s %9.2f %9.2f %9.2f %9.2f %9.2f", c.name, ms(open), ms(first),
            ms(frames[$ / 2]), ms(edit), ms(find));
        assert(app.document.field.state.selection.primary.end - app.document.field.state.selection.primary.start == 7);
    }
}

/// A document of the interaction matrix: what its bytes are made of, and how many.
private struct Sample
{
    string name;
    /// Repeated to fill the document; its `\n` are kept unless `oneLine`.
    string unit;
    size_t bytes = 1 << 20;
    bool oneLine;
    /// A word the document holds, for the find actions.
    string word = "compute";
    /// Names its language: highlighted in the background while it is used.
    string file = "sample.c";

    string text() const @safe pure nothrow
    {
        auto result = new char[bytes / unit.length * unit.length];
        foreach (i, ref c; result)
            c = oneLine && unit[i % unit.length] == '\n' ? ' ' : unit[i % unit.length];
        return (() @trusted => cast(string) result)(); // unique and never written again
    }
}

private enum codeLine = "    int value = compute(alpha, beta) + 42; // a typical line of code\n";
private enum prose = "The reader opens a document of paragraphs, each far wider than the window, "
    ~ "so that every line of it wraps; we compute how many rows that takes, and then draw the few "
    ~ "of them on screen. Nothing here is unusual: commas, full stops, (parentheses) and \"quotes\", "
    ~ "as in any letter, article or book that was written one paragraph to the line.\n";

private immutable Sample[] samples = [
    Sample("source", codeLine),
    Sample("source10", codeLine, 10 << 20),
    Sample("shortLines", "x\n\n}\n", word: "x", file: "sample.txt"),
    Sample("prose", prose, file: "sample.txt"),
    Sample("prose10", prose, 10 << 20, file: "sample.txt"),
    Sample("mixed", "    имя = compute(\"漢字かな交じり文\"); // café e\u0301 👩‍👩‍👧 🇧🇬 שלום عالم\n"),
    Sample("oneLine", codeLine, oneLine: true),
    Sample("minified", `{"id":12345,"name":"compute","tags":["a","b"],"ok":true,"v":-1.5e3},`, oneLine: true, file: "sample.json"),
    Sample("digits", "3141592653589793238462643383279502884197", oneLine: true, word: "5926", file: "sample.txt"),
    Sample("cyrillic", "Съешь же ещё этих мягких французских булок, да выпей чаю. ", oneLine: true, word: "булок", file: "sample.txt"),
    Sample("cjk", "漢字仮名交じり文の長い一行、句読点も含む。", oneLine: true, word: "長い", file: "sample.txt"),
    Sample("rtl", "שלום עולם, זהו טקסט ארוך בשורה אחת. ", oneLine: true, word: "ארוך", file: "sample.txt"),
];

/**
Every sample through the same interactions, each timed with the frame it
causes: the median and the worst of its repetitions. `EAP29` asks that each of
them stay available on a large document, so a slow one is found here, by
name, rather than in use. Run one document with `-i editor.workload.actions.prose`.
*/
static foreach (i; 0 .. samples.length)
{
    @("editor.workload.actions." ~ samples[i].name)
    @workload
    @system unittest { runActions(samples[i]); }
}

private void runActions(in Sample sample) @system
{
    import core.thread : Thread;
    import core.time : msecs, seconds;
    import std.algorithm : sort;
    import std.array : replicate;
    import std.stdio : stdout, writefln;
    import std.utf : byDchar;
    import commands : Command, CommandId;
    import editor_app : EditorApp;
    import sparkles.input : charEvent, Event, WheelEvent;
    import sparkles.ui.editor.command : EditCommand;
    import sparkles.ui.editor.keys : EditorAction;
    import sparkles.ui.editor.search : FindOption;
    import sparkles.ui.style : defaultTwoslashPalette;
    import sparkles.ui_app.record : RecordingHost;
    import sparkles.ui_app.run_app : AppTheme, FrameSnapshot, presentApp;

    auto app = new EditorApp;
    scope (exit) destroy(*app);
    RecordingHost host;
    host.size.width = 120;
    host.size.height = 40;
    FrameSnapshot frame;
    const bytes = sample.text;
    const theme = AppTheme(defaultTwoslashPalette());

    void present() { presentApp(*app, host, theme, frame); }

    // `repeats` times, or as many as a second holds: a slow action is not
    // made slower to report by repeating it.
    void time(string name, size_t repeats, scope void delegate() action)
    {
        Duration[64] taken;
        size_t n;
        const until = MonoTime.currTime + 1.seconds;
        do
        {
            const start = MonoTime.currTime;
            action();
            present();
            taken[n++] = MonoTime.currTime - start;
        }
        while (n < repeats && n < taken.length && MonoTime.currTime < until);
        sort(taken[0 .. n]);
        writefln("%-12s %-22s %3s %10.2f %10.2f", sample.name, name, n, ms(taken[n / 2]), ms(taken[n - 1]));
        stdout.flush();
    }

    void edit(EditorAction action)
    {
        app.document.followCaret = true;
        app.execute(CommandId(Command.edit, action));
    }

    void caret(size_t at)
    {
        app.document.followCaret = true;
        app.document.field.run(EditCommand.setRange(at, at));
        present();
    }

    void type(dchar c) { app.handle(host, charEvent(c)); }

    // Quick like edits join one revision: as after a pause, so that each has
    // one of its own to undo.
    void pause() { app.document.field.state.record.coalescible = false; }

    // An undo or a redo that reaches another revision.
    void travel(EditorAction action)
    {
        const from = app.document.field.state.history.currentIndex;
        edit(action);
        assert(app.document.field.state.history.currentIndex != from, "nothing was undone or redone");
    }

    void settle()
    {
        // The highlighter's work is timed by itself, not under another action.
        const until = MonoTime.currTime + 10.seconds;
        do { present(); Thread.sleep(1.msecs); } while (app.highlightingBusy && MonoTime.currTime < until);
    }

    writefln("\n%-12s %-22s %3s %10s %10s", "document", "action + frame, ms", "n", "median", "worst");
    time("open", 1, { assert(app.openBytes(sample.file, bytes)); });
    const middle = app.document.field.state.text.length / 2;
    time("highlight", 1, &settle);
    if (app.highlightingError.length)
        writefln("%-12s %-22s %s", sample.name, "(highlighting)", app.highlightingError);
    time("idle", 15, {});
    caret(middle);
    time("type", 32, { pause(); type('x'); });
    time("delete back", 16, { pause(); edit(EditorAction.deleteBack); });
    time("newline", 8, { pause(); edit(EditorAction.newline); });
    size_t undone;
    time("undo", 16, { travel(EditorAction.undo); ++undone; });
    time("redo", undone, { travel(EditorAction.redo); --undone; });
    foreach (_; 0 .. undone) // a slow redo is timed fewer times: the same text either way
        travel(EditorAction.redo);
    time("type at start", 8, { caret(0); type('x'); });
    settle();
    caret(middle);
    time("right", 32, { edit(EditorAction.graphemeForward); });
    time("word right", 32, { edit(EditorAction.wordForward); });
    time("line end", 1, { edit(EditorAction.lineEnd); });
    time("down", 32, { edit(EditorAction.lineDown); });
    time("page down", 32, { edit(EditorAction.pageDown); });
    time("select down", 16, { edit(EditorAction.selectLineDown); });
    time("document end", 1, { edit(EditorAction.documentEnd); });
    time("document start", 1, { edit(EditorAction.documentStart); });
    time("wheel", 64, { app.handle(host, Event(WheelEvent(dy: 3))); });
    time("resize", 4, { host.size.width = host.size.width == 120 ? 100 : 120; });
    host.size.width = 120;
    time("second tab and back", 4, {
        if (app.tabCount == 1) app.execute(CommandId(Command.newTab));
        else app.execute(CommandId(Command.nextTab));
    });
    if (app.document.field.empty) app.execute(CommandId(Command.nextTab));
    present();

    caret(middle);
    time("select all", 1, { edit(EditorAction.selectAll); });
    time("idle, all selected", 8, {});
    time("copy all", 1, { edit(EditorAction.copy); });
    caret(middle);
    const pasted = codeLine.replicate((64 << 10) / codeLine.length);
    time("paste 64 KiB", 4, { app.document.field.insert(pasted, paste: true); });
    time("undo paste", 4, { travel(EditorAction.undo); });
    caret(middle);
    time("cursor below", 16, { edit(EditorAction.cursorBelow); });
    time("type, 17 cursors", 8, { type('x'); });
    settle();

    caret(middle);
    app.execute(CommandId(Command.find));
    foreach (dchar c; sample.word.byDchar)
        time("find: type a letter", 1, { type(c); });
    time("find next", 16, { app.execute(CommandId(Command.findNext)); });
    time("find previous", 16, { app.execute(CommandId(Command.findPrevious)); });
    time("idle, find open", 8, {});
    time("edit, find open", 8, { app.document.field.insert("x"); });
    app.execute(CommandId(Command.findOption, FindOption.regex));
    time("regex find next", 8, { app.execute(CommandId(Command.findNext)); });
    app.execute(CommandId(Command.findOption, FindOption.regex));
    time("find nothing", 1, { app.finder.query.setText("absent needle"); });
    time("find next, nothing", 2, { app.execute(CommandId(Command.findNext)); });
    app.finder.query.setText(sample.word);
    time("select all matches", 1, { app.execute(CommandId(Command.selectMatches)); });
    const cursors = app.document.field.state.selection.ranges.length;
    writefln("%-12s %-22s %s", sample.name, "(cursors)", cursors);
    time("idle, all cursors", 4, {});
    const untyped = app.document.field.state.text;
    size_t typed;
    time("type, all cursors", 4, { pause(); type('y'); ++typed; });
    time("right, all cursors", 4, { edit(EditorAction.graphemeForward); });
    time("undo, all cursors", typed, { travel(EditorAction.undo); --typed; });
    foreach (_; 0 .. typed) // a slow undo is timed fewer times
        edit(EditorAction.undo);
    assert(app.document.field.state.text == untyped, "the letters typed were not undone one by one");
    caret(middle);
    app.execute(CommandId(Command.replace));
    app.finder.query.setText(sample.word);
    app.finder.replacement.setText("zz");
    time("replace all", 1, { app.execute(CommandId(Command.replaceAll)); });
    app.execute(CommandId(Command.closeFind));
    time("undo replace all", 1, { travel(EditorAction.undo); });
    if (app.document.field.state.options.lineComment.length)
        time("comment all", 1, { edit(EditorAction.selectAll); edit(EditorAction.toggleLineComment); });
    time("indent all", 1, { edit(EditorAction.selectAll); edit(EditorAction.tab); });
    time("outdent all", 1, { edit(EditorAction.selectAll); edit(EditorAction.outdent); });
    time("delete all", 1, { edit(EditorAction.selectAll); edit(EditorAction.deleteBack); });
    time("undo delete all", 1, { travel(EditorAction.undo); });
}

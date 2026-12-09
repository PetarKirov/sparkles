/**
The window's run state that outlives `runGui` (hue plan `H4`): the capture
hooks the golden harness pins (`CLI6`), the live-resize debounce and the
go-to line's parse, which the workspace reads on every arm.
*/
module gui_state;

import sparkles.input.gesture : PointF;

/// The live-resize relayout debounce (M15 GROUP-W of the GuiState hoist):
/// during a drag the column count changes almost every frame, so re-wrap
/// only once the width has held steady for `settleFrames` frames — the drag
/// pays one relayout when it settles instead of one per frame. Discrete
/// width changes (theme / font size / gutter toggles) relayout immediately,
/// so this only ever debounces a live window resize.
struct ResizeDebounce
{
    int prevWidthCols = -1;
    int settle;
    enum settleFrames = 4; // ~66 ms at 60 FPS

    /**
    Steps the debounce with this frame's width and answers whether to relayout
    $(B now): only when the width differs from the laid-out one $(B and) has
    held steady for `settleFrames` consecutive frames — so a drag that sweeps
    many widths re-wraps once at the end, while discrete changes (theme, font
    size, gutter toggles) relayout through their own immediate paths.
    */
    bool step(int widthCols, int laidOutCols) @safe pure nothrow @nogc
    {
        bool fire = false;
        if (widthCols != laidOutCols)
        {
            settle = (widthCols == prevWidthCols) ? settle + 1 : 0;
            if (settle >= settleFrames)
                fire = true;
        }
        prevWidthCols = widthCols;
        return fire;
    }
}

@("gui_state.ResizeDebounce.firesOnceSteady")
@safe pure nothrow @nogc
unittest
{
    // A drag sweeping widths: every new width resets the count; only a width
    // that holds for settleFrames consecutive frames fires.
    ResizeDebounce rd;
    assert(!rd.step(80, 100)); // differs from laid-out, first sighting
    assert(!rd.step(78, 100)); // still sweeping: reset
    assert(!rd.step(78, 100)); // settle = 1
    assert(!rd.step(78, 100)); // settle = 2
    assert(!rd.step(78, 100)); // settle = 3
    assert(rd.step(78, 100));  // settle = 4: fire

    // At the laid-out width nothing fires and nothing accumulates.
    ResizeDebounce quiet;
    foreach (i; 0 .. 10)
        assert(!quiet.step(100, 100));
}

/**
The deterministic-capture hooks (`CLI6`, `P2.B3`): everything the golden-frame
harness pins through `HUE_GUI_*`, parsed $(B by the caller) from the
environment and passed in — the frame code never reads the environment.

`fromEnv` takes the getter as a delegate so the parse rules are testable with
a fake: the same shape as `std.process.environment.get(name, fallback)`, where
a `null` fallback distinguishes unset from set-but-empty (the lantern hook
shows the root listing on an $(I empty) value).
*/
struct GuiCapture
{
    string screenshotPath;    /// `HUE_GUI_SCREENSHOT`; path anchoring (Android) is the caller's
    int screenshotFrame = 20; /// `HUE_GUI_SCREENSHOT_FRAME`; a bad value keeps the default
    bool flash;               /// `HUE_GUI_FLASH`: the ghosting discriminator
    long initialTop;          /// `HUE_GUI_TOP`: initial scroll line (clamped downstream)
    int fontSizePx;           /// `HUE_GUI_FONTSIZE` in pixels; 0 = no override
    string preview;           /// `HUE_GUI_PREVIEW` raw (`"0"` pins raw view)
    string search;            /// `HUE_GUI_SEARCH`: preselected query
    string lantern;           /// `HUE_GUI_LANTERN`: seeded guide keys
    bool lanternSet;          /// ...present at all (empty shows the root listing)
    string picker;            /// `HUE_GUI_PICKER`: open the file picker, typed prompt
    bool pickerSet;           /// ...present at all (empty ranks the whole corpus)
    int forceHover = -1;      /// `HUE_GUI_HOVER`: force the Nth popup
    PointF pointer;           /// `HUE_GUI_POINTER=<x>,<y>` in device pixels
    bool pointerSet;          /// ditto; distinguishes an unset hook from `(0, 0)`
    /// `HUE_GUI_INSPECT`: open the tree-sitter panel before the first frame.
    /// There is otherwise no way to photograph a pane a keystroke opens — and
    /// the pane's arrangement (its bar beside the document's) is exactly the
    /// kind of thing only a screenshot catches.
    bool inspect;
    /// `HUE_GUI_SETTINGS`: open the settings pane before the first frame,
    /// with the value's keys typed into it (same reason: the modal only
    /// exists between keystrokes, and its scrollbar geometry is exactly what
    /// a screenshot catches). An empty (but set) value just opens it.
    string settings;
    /// ditto
    bool settingsSet;
    /// `HUE_GUI_TREE_FILTER`: open the explorer's live filter before the
    /// first frame with the value typed into it (an empty but set value just
    /// opens it) — the filter line only exists between keystrokes, and where
    /// it sits against the tree's bars is exactly what a screenshot catches.
    string treeFilter;
    /// ditto
    bool treeFilterSet;
    /// `HUE_GUI_SEARCH_OPEN`: leave the search prompt open over the preselected
    /// query (`HUE_GUI_SEARCH`), so the input line is in the photograph.
    bool searchOpen;
    /// `HUE_GUI_TOAST`: raise a notification toast with this message before
    /// the first frame — like the prompt, it is otherwise gone before a
    /// scripted capture can see it.
    string toast;
    /// `HUE_GUI_CRT`: force CRT shader effect on.
    bool crt;
    /// `HUE_GUI_CRT_TILT`: force CRT mouse tilt curvature on.
    bool crtTilt;
    /// `HUE_GUI_CRT_MAGNIFY`: force CRT mouse magnification on.
    bool crtMagnify;
    /// `HUE_GUI_POINTER_MODE`: force `appearance.pointer.mode` (`software` or
    /// `system`) — the golden harness cannot reach the config layer, and the
    /// two modes render a different cursor, or none (`PTR1`).
    string pointerMode;

    /// ditto
    static GuiCapture fromEnv(scope string delegate(string, string) @safe get) @safe
    {

        import std.conv : to;
        import std.string : indexOf;

        GuiCapture c;
        c.screenshotPath = get("HUE_GUI_SCREENSHOT", "");
        c.flash = get("HUE_GUI_FLASH", "").length != 0;
        try
            if (get("HUE_GUI_SCREENSHOT_FRAME", null).length)
                c.screenshotFrame = get("HUE_GUI_SCREENSHOT_FRAME", null).to!int;
        catch (Exception)
        {
        }
        // One try over BOTH, faithfully: a garbage HUE_GUI_TOP also skipped
        // the HUE_GUI_FONTSIZE override in the inline version. Debug hooks
        // keep their exact behavior; the test below pins the coupling.
        try
        {
            c.initialTop = get("HUE_GUI_TOP", "0").to!long;
            if (get("HUE_GUI_FONTSIZE", null).length)
                c.fontSizePx = get("HUE_GUI_FONTSIZE", null).to!int;
        }
        catch (Exception)
        {
        }
        c.preview = get("HUE_GUI_PREVIEW", "");
        c.search = get("HUE_GUI_SEARCH", "");
        c.inspect = get("HUE_GUI_INSPECT", "").length != 0;
        c.crt = get("HUE_GUI_CRT", "").length != 0;
        c.crtTilt = get("HUE_GUI_CRT_TILT", "").length != 0;
        c.crtMagnify = get("HUE_GUI_CRT_MAGNIFY", "").length != 0;
        c.pointerMode = get("HUE_GUI_POINTER_MODE", "");

        const l = get("HUE_GUI_LANTERN", null);
        c.lanternSet = l !is null;
        c.lantern = l;
        const p = get("HUE_GUI_PICKER", null);
        c.pickerSet = p !is null;
        c.picker = p;
        const st = get("HUE_GUI_SETTINGS", null);
        c.settingsSet = st !is null;
        c.settings = st;
        const tf = get("HUE_GUI_TREE_FILTER", null);
        c.treeFilterSet = tf !is null;
        c.treeFilter = tf;
        c.searchOpen = get("HUE_GUI_SEARCH_OPEN", "").length != 0;
        c.toast = get("HUE_GUI_TOAST", "");
        try
            c.forceHover = get("HUE_GUI_HOVER", null).length
                ? get("HUE_GUI_HOVER", null).to!int : -1;
        catch (Exception)
        {
        }
        try
        {
            const raw = get("HUE_GUI_POINTER", null);
            const comma = raw.indexOf(',');
            if (comma > 0 && comma + 1 < raw.length)
            {
                c.pointer = PointF(
                    raw[0 .. comma].to!float,
                    raw[comma + 1 .. $].to!float,
                );
                c.pointerSet = true;
            }
        }
        catch (Exception)
        {
        }
        return c;
    }
}

@("gui_state.GuiCapture.fromEnv")
@safe
unittest
{
    // A fake environment: the getter's contract, without setenv (which a
    // parallel test runner must never touch).
    string[string] env;
    string get(string name, string fallback) @safe
        => name in env ? env[name] : fallback;

    // Unset: the defaults.
    auto c = GuiCapture.fromEnv(&get);
    assert(c.screenshotFrame == 20 && !c.flash && c.fontSizePx == 0);
    assert(c.forceHover == -1 && !c.lanternSet);

    env = [
        "HUE_GUI_SCREENSHOT": "shot.png",
        "HUE_GUI_SCREENSHOT_FRAME": "40",
        "HUE_GUI_FLASH": "1",
        "HUE_GUI_TOP": "120",
        "HUE_GUI_FONTSIZE": "22",
        "HUE_GUI_PREVIEW": "0",
        "HUE_GUI_SEARCH": "needle",
        "HUE_GUI_LANTERN": "",
        "HUE_GUI_HOVER": "3",
        "HUE_GUI_INSPECT": "1",
        "HUE_GUI_CRT": "1",
        "HUE_GUI_CRT_TILT": "1",
        "HUE_GUI_CRT_MAGNIFY": "1",
        "HUE_GUI_POINTER_MODE": "system",
        "HUE_GUI_POINTER": "123.5,456",
        "HUE_GUI_TREE_FILTER": "dub",
        "HUE_GUI_SEARCH_OPEN": "1",
        "HUE_GUI_TOAST": "Copied",
    ];
    c = GuiCapture.fromEnv(&get);
    assert(c.screenshotPath == "shot.png" && c.screenshotFrame == 40);
    assert(c.flash && c.initialTop == 120 && c.fontSizePx == 22);
    assert(c.preview == "0" && c.search == "needle" && c.inspect);
    assert(c.crt && c.crtTilt && c.crtMagnify);
    assert(c.pointerMode == "system");
    assert(c.lanternSet && c.lantern.length == 0,
        "an empty lantern is SET (it shows the root listing)");
    assert(c.forceHover == 3);
    assert(c.pointerSet && c.pointer == PointF(123.5, 456));
    assert(c.treeFilterSet && c.treeFilter == "dub");
    assert(c.searchOpen && c.toast == "Copied");

    // The faithful quirk: garbage HUE_GUI_TOP also skips the font override,
    // exactly as the inline try/catch did.
    env["HUE_GUI_TOP"] = "not-a-number";
    c = GuiCapture.fromEnv(&get);
    assert(c.initialTop == 0 && c.fontSizePx == 0);

    // A bad frame keeps the default rather than dying.
    env = ["HUE_GUI_SCREENSHOT_FRAME": "soon"];
    assert(GuiCapture.fromEnv(&get).screenshotFrame == 20);

    env = ["HUE_GUI_POINTER": "somewhere"];
    assert(!GuiCapture.fromEnv(&get).pointerSet);
}

/**
Parses the goto-line query (`:` mode) into the 0-based source line: 1-based
input, non-positive clamps to the first line, non-numeric (or empty) is `-1` —
no jump. Deliberately $(B not) range-checked against the document: the
original handler set the viewport top even past the last line (the view model
clamps), and this is only the parse half of that decision.
*/
long parseGotoLine(scope const(char)[] query) @safe pure nothrow
{
    import std.conv : to;

    if (query.length == 0)
        return -1;
    long n;
    try
        n = query.to!long;
    catch (Exception)
        return -1;
    return n > 0 ? n - 1 : 0;
}

@("gui_state.parseGotoLine")
@safe pure nothrow
unittest
{
    // 1-based in, 0-based out; zero and negatives clamp to the first line.
    assert(parseGotoLine("1") == 0);
    assert(parseGotoLine("42") == 41);
    assert(parseGotoLine("0") == 0);
    assert(parseGotoLine("-5") == 0);
    // Garbage or nothing typed: no jump.
    assert(parseGotoLine("abc") == -1);
    assert(parseGotoLine("") == -1);
    assert(parseGotoLine("12x") == -1);
}

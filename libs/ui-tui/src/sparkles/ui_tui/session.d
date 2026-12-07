/**
The terminal session and frame lifecycle behind a named seam (`UIA8`).

The cell target's mirror of `sparkles.ui_raylib.window`: an application should
not have to name `sparkles:tui` to open a terminal, ask how big it is, read
input, or present a frame. This module is that boundary — raw-mode entry and
restore, the surface size, the input source, and the draw.

$(B Deliberately thin,) for the same reason the raylib window seam is: it moves
calls behind names and invents no policy. The
$(LINK2 ../../../../docs/research/window-system-integration/index.md, window-system research)
is designing a replacement for the event loop, and a seam that guessed at a
richer abstraction now would be re-cut then.

$(B What it does not yet own:) the $(REF Grid, sparkles,tui,cell) itself. An
application that still paints cells by hand needs one, and hue does — though
less than a raw grep suggests: $(B eight) production paint sites — two
`fillRect` and two `clearTo` (pane and page backgrounds), one `fill` and two
`putText` (a status bar and the pane divider), and one cell-style write (the
selection tint) — beside 16 `paintGrid` calls.

Most other `g[x, y]` uses are $(I reads), and they are not violations: a dozen
in unittests, which is exactly what a test verifying painting must do, plus one
loop in `twoslash_tui` that serializes the surface to HTML and belongs beside
`sparkles.ui.interp.html` rather than here.

Moving the grid in here is therefore the same change as widget-ising those eight
sites (`UIA2`), so it waits for it; until then `session.grid` hands the surface
out deliberately rather than by omission.
*/
module sparkles.ui_tui.session;

// The terminal it opens is `sparkles.tui.terminal`'s, which an Android
// application has none of.
version (Android) {} else version = RawTerminal;
version (RawTerminal):

import sparkles.tui : Grid, ImagePlacement, PosixEvents, Terminal, TerminalOptions;
import sparkles.base.term_caps : detectTermCaps, ImageProtocol, TermCaps, TermSize;
import sparkles.base.term_replies : applyReplies, available, ModeReply, TerminalReplies;
import sparkles.ui.geometry : Size;
import sparkles.base.term_color : ColorDepth;
import sparkles.base.term_control : TextCursor;
import sparkles.ui.tokens : TargetCapabilities, terminalCapabilities;

import sparkles.input : Event;

/**
What the caller wants of a terminal.

Mirrors `TerminalOptions` rather than re-inventing it — the fields are the
terminal's real capabilities, and renaming them would buy nothing.
*/
struct TerminalRequest
{
    bool altScreen = true;  /// use the alternate screen buffer
    bool hideCursor = true; /// hide the cursor for the session
    bool mouse = true;      /// SGR mouse reporting (press + drag + wheel)
    /// Any-event tracking (1003) rather than drag-only (1002), so bare motion
    /// reports too — what a hover affordance needs, at one event per move.
    bool motion;
    /// Ask the terminal what it can do (`CAP3`) before the first frame: the
    /// query battery, fenced by DA1. On by default; off for a peer known not
    /// to answer, which costs the timeout — see
    /// $(REF Terminal.probe, sparkles,tui,terminal).
    bool probe = true;
    /// Ask for key releases (and repeats): kitty keyboard flag 2, set where
    /// the probe found the kitty keyboard protocol. Off by default, as it is
    /// for a window (`RunConfig.keyRelease`): an application that does not
    /// read `KeyAction` would take every release for a second press.
    bool keyRelease;
    /// The application's configuration says the terminal's font carries the
    /// Nerd Font glyphs (`GLY4`, design-system D29): no terminal can be asked,
    /// so the target declares `nerdFont` only on this say-so, and Private Use
    /// Area icons are then painted rather than folded to their marks.
    bool nerdFont;
}

/**
An open terminal session. Construct with $(LREF open); it restores on scope
exit.

Non-copyable: two handles to one terminal would let a stale copy restore it
out from under the live one.
*/
struct TerminalSession
{
    private Terminal term;
    private PosixEvents events;
    private bool opened;

    /// The cell surface this session presents. Public because an application
    /// painting chrome by hand still needs it — see the module note.
    Grid grid;

    /// What this terminal declares (`CAP1`), fixed at $(LREF open) — pass it
    /// to `paintGrid` so the frame is painted for this terminal rather than
    /// for the grid's full reach. See $(LREF sessionCapabilities).
    TargetCapabilities target;

    /// The frame's OSC 8 URI table, indexed from 1 by a cell's `linkId` — set
    /// it while painting and the terminal itself makes those cells clickable.
    /// Public for the same reason `grid` is, and empty by default, so a
    /// surface with no hyperlinks emits no hyperlink sequences.
    const(char)[][] links;

    /// The frame's kitty image placements (`IMG5`), drawn over the cells by
    /// $(LREF present) — set while painting, by a canvas that knows the
    /// terminal draws kitty images. Empty by default.
    ImagePlacement[] placements;

    /// What the terminal answered, when the session asked (`TerminalRequest.probe`)
    /// — every row of the battery, the input modes it does not apply included.
    TerminalReplies replies;

    // Input that arrived during the probe, for whichever reader goes first.
    private ubyte[] typedAhead;

    @disable this(this);

    /// Enters raw mode and starts the input reader.
    static TerminalSession open(in TerminalRequest r) @system
    {
        TerminalSession s;
        s.term = Terminal.open(TerminalOptions(
            altScreen: r.altScreen, hideCursor: r.hideCursor,
            mouse: r.mouse, motion: r.motion));
        if (!s.term.active)
            return s; // `active` stays false; the caller bails out
        s.events = PosixEvents.start();
        s.opened = true;
        auto caps = detectTermCaps();
        // The mouse modes `Terminal.open` set: SGR button reports, and
        // any-motion tracking (1003) where asked. Every measured terminal
        // recognizes 1003, and tmux and zellij, which answer no `DECRQM` for
        // it, implement it all the same (D44) — so the request is the answer.
        caps.mouseSgr = r.mouse;
        caps.anyMotion = r.mouse && r.motion;
        if (r.probe)
        {
            // The answers' output rows — depth, sync, graphemes, scheme
            // reports, images, the cell size — onto the environment's
            // snapshot, by the one mapping presets use too. The image
            // protocol is the one the terminal will actually draw: a sixel
            // answer it cannot size is `none`.
            s.replies = s.term.probe();
            applyReplies(caps, s.replies);
            caps.images = s.term.imageProtocol;
            const px = s.term.cellPixels();
            caps.cellPixelSize = px.width != 0 && px.height != 0;
            // An input mode the terminal answered for is negotiated here, and
            // only then declared (D35): focus reports and bracketed paste.
            if (s.replies.focus.available)
            {
                s.term.enableFocusReporting();
                caps.focusReporting = s.term.focusReporting;
            }
            if (s.replies.paste.available)
            {
                s.term.enableBracketedPaste();
                caps.bracketedPaste = s.term.bracketedPaste;
            }
            // Scheme reports are pushed only once asked for: the declared
            // row (`colorSchemeNotify`, from the answer) holds because this
            // turns them on, and the current scheme arrives as an event.
            if (caps.colorSchemeNotify)
                s.term.enableColorSchemeReports();
            // Clustering the terminal can be asked for is asked for, so the
            // declared row holds; one already on, or measured on without the
            // mode (kitty), needs nothing.
            if (s.replies.graphemes == ModeReply.reset && s.replies.clusterWidth != 2)
                s.term.enableGraphemeClusters();
            // Key releases, where asked for and the terminal speaks the kitty
            // keyboard protocol; `TermCaps.kittyKeyboard` means negotiated.
            if (r.keyRelease && s.replies.kittyKeyboard)
            {
                s.term.enableKeyReleases();
                caps.kittyKeyboard = s.term.keyReleases;
            }
            s.typedAhead = s.term.takeTypedAhead();
        }
        caps.nerdFont = r.nerdFont;
        s.target = sessionCapabilities(caps);
        return s;
    }

    ~this() @system
    {
        if (opened)
            term.close();
    }

    /// `false` when the terminal could not be put into raw mode — the caller's
    /// cue to fall back rather than paint into nothing.
    bool active() const @safe pure @nogc => term.active;

    /// The surface size in cells.
    TermSize size() @system => term.size();

    /// Resizes the surface to the terminal's current size and reports it, so a
    /// caller never holds a grid that disagrees with the screen.
    TermSize resizeToTerminal() @system
    {
        const sz = size();
        grid.resize(sz.width, sz.height);
        return sz;
    }

    /// Presents the surface — the retained diff, so only changed cells go out,
    /// and the frame's image placements over them.
    /// `cursor` is where the frame shows the text cursor (`HST20`), if anywhere.
    void present(in TextCursor cursor = TextCursor.init) @system
        => term.draw(grid, links, placements, cursor);

    /// The cell size in pixels, where the terminal reports it; `0`s where it
    /// does not.
    Size cellPixels() @system
    {
        const c = term.cellPixels();
        return Size(c.width, c.height);
    }

    /// The input that arrived during the probe, for a caller reading the
    /// terminal itself; $(LREF next) replays whatever this did not take.
    ubyte[] takeTypedAhead() @safe pure
    {
        auto t = typedAhead;
        typedAhead = null;
        return t;
    }

    /// The color depth the diff folds to — normally `target.colorDepth`, and
    /// narrower when a host previews a smaller profile. A change repaints the
    /// next frame in full, so every cell is folded the same way.
    void colorDepth(ColorDepth d) @system => term.colorDepth(d);

    /**
    Writes a control sequence straight to the terminal, outside the cell diff.

    For the things that are not cells: OSC 52 clipboard, OSC 22 pointer shape.
    The retained diff must not see them — they address the terminal itself, not
    the surface.
    */
    void writeOutOfBand(scope const(char)[] seq) @system => term.writeRaw(seq);

    /// `true` if input is available within `ms` — for a caller that wants to
    /// wait on something else (a background refresh) without dropping input.
    bool ready(int ms) @system
    {
        import core.time : msecs;

        replayTypedAhead();
        return events.ready(ms.msecs);
    }

    /// The next input event, or `EndOfInput` when the stream closes.
    /// `timeoutMs < 0` blocks.
    Event next(int timeoutMs = -1) @system
    {
        import core.time : msecs;

        replayTypedAhead();
        return timeoutMs < 0 ? events.next() : events.next(timeoutMs.msecs);
    }

    private void replayTypedAhead() @safe nothrow
    {
        if (typedAhead.length)
        {
            events.unread(typedAhead);
            typedAhead = null;
        }
    }

    /// What the decoders can read (`TGT5`/`IXB10`): hover and one whole-cell
    /// pointer. The reach, not the declaration — a session declares only what
    /// it asked the terminal for ($(LREF sessionCapabilities)).
    static auto capabilities() @safe pure nothrow @nogc => PosixEvents.capabilities;
}

/**
A live session's declaration (`CAP1`): what `t` holds — the environment's
answers and, when the session probed, the terminal's (`CAP3`) — with the
input it negotiated: one whole-cell pointer where mouse reports were asked
for, hover where bare motion (1003) was too, and focus and paste events only
once asked for them — key releases too, where the application asked and the
terminal speaks the kitty keyboard protocol.

Nothing rides along any more. Links, like styled underlines, are what the
probe found — for links, the terminal naming itself in `XTVERSION` (D42) — so
one that did not, or a session that did not ask, gets link runs as plain
styled text (`link-as-text`) and no OSC 8. A non-UTF-8 locale gets ASCII
chrome (`CAP8`).
*/
TargetCapabilities sessionCapabilities(in TermCaps t) @safe pure nothrow @nogc
{
    auto c = terminalCapabilities(t);
    c.input = TerminalSession.capabilities;
    // What was negotiated, and nothing more: the decoder can read focus
    // reports, but only a terminal asked for them sends any.
    c.input.focusEvents = t.focusReporting;
    c.input.pasteEvents = t.bracketedPaste;
    c.input.keyRelease = t.kittyKeyboard;
    // A pointer where mouse reports were asked for, and hover only where
    // bare motion was too: without 1003 a hover affordance would be drawn
    // and never light up.
    c.input.maxPointers = t.mouseSgr ? 1 : 0;
    c.input.hover = t.anyMotion;
    // Motion stops at the grid: nothing reports the pointer leaving it (`DSM7`).
    c.input.pointerLeave = false;
    return c;
}

/// GLY4, D29: the Nerd Font is the application's say-so. Declared, an open
/// folder is painted as itself; undeclared, it folds to its Unicode shape.
@("ui_tui.session.nerdFontIsConfigured")
@safe pure nothrow @nogc unittest
{
    import sparkles.ui.glyphs : projectGlyph;

    TermCaps t;
    t.unicode = true;
    assert(!sessionCapabilities(t).nerdFont, "no terminal can be asked");
    assert(projectGlyph('\uF115', sessionCapabilities(t)) == '\u25BE');
    t.nerdFont = true;
    assert(sessionCapabilities(t).nerdFont);
    assert(projectGlyph('\uF115', sessionCapabilities(t)) == '\uF115');
}

@("ui_tui.session.sessionCapabilities")
@safe pure nothrow @nogc
unittest
{
    import sparkles.base.term_color : ColorDepth;

    TermCaps color;
    color.tty = true;
    color.colorDepth = ColorDepth.ansi256;
    color.unicode = true;
    const c = sessionCapabilities(color);
    assert(c.colorDepth == ColorDepth.ansi256 && c.unicode);
    assert(!c.hyperlinks, "links only where the probe found them");
    assert(!c.extendedUnderline, "styled underlines only where the probe found them");
    // No mouse mode set: no pointer, no hover.
    assert(c.input.maxPointers == 0 && !c.input.hover);
    color.mouseSgr = true;
    assert(sessionCapabilities(color).input.maxPointers == 1);
    assert(!sessionCapabilities(color).input.hover, "button reports are not motion");
    color.anyMotion = true;
    assert(sessionCapabilities(color).input.hover);
    color.extendedUnderline = true; // `XTGETTCAP` answered `Smulx` and `Setulc`
    assert(sessionCapabilities(color).extendedUnderline);
    color.hyperlinks = true; // `XTVERSION` named a terminal known to draw links
    assert(sessionCapabilities(color).hyperlinks);

    // No color, no locale: nothing is assumed, and the chrome goes ASCII.
    TermCaps dumb;
    dumb.tty = true;
    const d = sessionCapabilities(dumb);
    assert(!d.unicode && !d.hyperlinks && !d.extendedUnderline);
    assert(d.colorDepth == ColorDepth.none);
}

@("ui_tui.session.declaresOnlyWhatWasNegotiated")
@safe pure nothrow @nogc
unittest
{
    import sparkles.base.term_color : ColorDepth;

    // The decoder can read focus reports and a paste, but a terminal sends
    // neither unless asked: nothing negotiated, nothing declared.
    TermCaps t;
    t.tty = true;
    t.colorDepth = ColorDepth.ansi256;
    t.unicode = true;
    auto c = sessionCapabilities(t);
    assert(!c.input.focusEvents && !c.input.pasteEvents);
    // Focus reports negotiated: declared.
    t.focusReporting = true;
    c = sessionCapabilities(t);
    assert(c.input.focusEvents && !c.input.pasteEvents);
    // Bracketed paste negotiated: pastes declared too.
    t.bracketedPaste = true;
    c = sessionCapabilities(t);
    assert(c.input.focusEvents && c.input.pasteEvents && !c.input.keyRelease);
    // Kitty flag 2 set: releases declared.
    t.kittyKeyboard = true;
    assert(sessionCapabilities(t).input.keyRelease);
}

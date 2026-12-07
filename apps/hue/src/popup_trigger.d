/**
What opens and closes hue's twoslash popup, on every target (`popup.md`
`TRG1`, `TRG3`, `TRG5`, `DSM1`; closes `IXR26`).

The popup declares one trigger, hover. Where the target serves it (a mouse,
or a terminal that negotiated bare motion) the pointer resting on a token
opens it. Where it does not (a touchscreen, a terminal without motion), the
resolution substitutes a tap that pins the popup, and hue publishes that
substitution as a toast, so the reader learns how to open it (`TRG4`).

Both arms hold one $(LREF TwoslashTrigger) and feed it what happened; it
answers which token the popup shows and why the last one closed. Nodes are
numbered `+1` throughout, so `0` is "none".
*/
module popup_trigger;

import sparkles.input.capability : InputCapabilities, mousePointer;
import sparkles.ui.state : DwellState, DwellTiming, Timeline, WarmupArbiter;
import sparkles.ui.overlay.policy : describe, DismissInput, dismissal,
    DismissPolicy, DismissReason, hoverDismissal, menuDismissal, OpenCause,
    OutsidePress, resolve, Trigger, TriggerLatch, TriggerResolution, TriggerSet;

/// The triggers the twoslash popup declares.
enum TriggerSet twoslashTriggers = TriggerSet(Trigger.hover);

/// How long the pointer rests on a token before its popup opens, and how
/// long the popup lingers after it leaves (`TRG6`), on a target with a frame
/// clock: an editor's hover delay.
enum DwellState.Config twoslashDwell = DwellState.Config(warmupMs: 300, cooldownMs: 300);

/// The twoslash popup's open state and the latches beside it.
struct TwoslashTrigger
{
    /// What `twoslashTriggers` became on this target.
    TriggerResolution triggers = resolve(twoslashTriggers, mousePointer);
    /// Suppresses a hover reopen on the token the reader just shut it on.
    TriggerLatch latch;
    /// The token the popup shows (+1; 0 = none).
    size_t shown;
    /// Why it is open (`TRG5`).
    OpenCause cause;
    /// Why the last one closed (`DSM2`): what a test reads back.
    DismissReason lastReason;
    /// The delays this target honours: none without a frame clock, which
    /// `timing.collapsed` declares (`TRG6`).
    DwellTiming timing = DwellTiming.on(false, twoslashDwell, Timeline.Config.init);
    /// Hover intent for a hover-opened popup (`STM14`).
    DwellState dwell;
    /// When the last hover popup closed, so the next skips its warm-up (`TRG7`).
    WarmupArbiter arbiter;
    /// The press in flight, for the two-phase outside press (`DSM4`).
    OutsidePress outside;
    /// Opened since the popup was last painted: its rect is stale, so no
    /// press can yet count as outside it (`DSM9`).
    bool fresh;

@safe pure nothrow:

    /// The state for a target with `caps`; `frameClock` says whether
    /// anything steps time between events there (`TRG6`).
    static TwoslashTrigger on(in InputCapabilities caps, bool frameClock = false)
    {
        TwoslashTrigger t;
        t.triggers = resolve(twoslashTriggers, caps);
        t.timing = DwellTiming.on(frameClock, twoslashDwell, Timeline.Config.init);
        return t;
    }

    /**
    The token whose popup is on screen at `nowMs` (+1; 0 = none). A pinned
    or key-opened popup shows at once. A hover-opened one shows once its
    warm-up has passed and lingers through its cool-down, while the pointer
    on the lingering popup (`onPopup`) keeps it (`TRG6`–`TRG9`). Time is a
    parameter (`TRG10`); without a frame clock both delays are zero, so this
    is `shown`.
    */
    size_t visible(long nowMs, bool onPopup) @nogc
    {
        if (shown != 0 && cause != OpenCause.hover)
        {
            dwell = DwellState.init;
            return shown;
        }
        size_t hit = shown;
        if (hit == 0 && onPopup && dwell.visible)
            hit = dwell.hit;
        const was = dwell.visible;
        dwell = dwell.hovered(hit, nowMs, timing.dwell, arbiter.skips(nowMs))
            .ticked(nowMs, timing.dwell);
        if (was && !dwell.visible)
            arbiter = arbiter.closed(nowMs);
        return dwell.visible ? dwell.hit : 0;
    }

    /// How long until hover intent next changes on its own, for the host's
    /// wake; `long.max` when nothing is armed.
    long wakeAfter(long nowMs) const @nogc => dwell.wakeAfter(nowMs, timing.dwell);

    /// Hover opens it here; otherwise a tap pins it.
    bool hoverServed() const @nogc => triggers.served.has(Trigger.hover);

    /// The resolution in words, for a toast, or `null` when nothing was
    /// substituted or dropped (`TRG4`).
    string notice() const
    {
        import std.array : appender;

        if (!triggers.degraded)
            return null;
        auto w = appender!string;
        w.put("type popups: ");
        describe(w, triggers);
        return w[];
    }

    /// Opened by the application, for a reason of its own: `p` cycling.
    void open(size_t node, OpenCause why) @nogc
    {
        fresh = node != 0 && (node != shown || fresh);
        if (node != shown)
            outside = OutsidePress.init; // a press armed against another popup
        shown = node;
        cause = node ? why : OpenCause.none;
    }

    /**
    The pointer rests on token `over` (0 = none); `overPopup` says it is on
    the open popup, which keeps that token's popup open (hysteresis). Does
    nothing on a target that does not serve hover: there the pointer's
    position between taps is just where the last finger left.
    */
    void hovered(size_t over, bool overPopup) @nogc
    {
        if (!hoverServed)
            return;
        // The popup lies over the text: on it, the token beneath is hidden.
        if (overPopup && shown != 0)
            over = shown;
        latch = latch.hovered(over);
        if (over != 0 && !latch.mayOpen(Trigger.hover, over, 0))
            over = 0;
        if (over == 0)
        {
            if (shown != 0 && cause == OpenCause.hover)
                close(DismissReason.hoverExit);
            return;
        }
        if (over != shown || cause != OpenCause.hover)
            open(over, OpenCause.hover);
    }

    /**
    A press or tap landed on token `on` (0 = none), or on the open popup.
    Answers whether it is spent here, so the caller does not also select or
    place the caret with it (`DSM5`).

    Where hover was substituted, a tap on a token pins its popup, and a
    second tap on the same token unpins it. A press anywhere else only arms
    an outside press (`DSM4`): $(LREF released) completes it. A pinned popup
    owns that press from its down edge, so nothing under it acts on the
    press that is about to dismiss it.
    */
    bool pressed(size_t on, bool onPopup) @nogc
    {
        if (!onPopup && on != 0 && triggers.opensOn(Trigger.activate))
        {
            outside = OutsidePress.init;
            if (on == shown && cause == OpenCause.activate)
                close(DismissReason.triggerToggled);
            else
                open(on, OpenCause.activate);
            return true;
        }
        if (shown == 0)
            return false;
        const spent = spends(on, onPopup);
        outside = outside.pressed(onPopup || on == shown);
        return spent;
    }

    /// Whether a press on token `on`, or on the popup, would be spent here:
    /// asked by chrome that reads its press before the popup does.
    bool spends(size_t on, bool onPopup) const @nogc
    {
        if (!onPopup && on != 0 && triggers.opensOn(Trigger.activate))
            return true;
        return shown != 0 && !onPopup && on != shown && !fresh
            && policy.allows(DismissReason.outsidePress) && !policy.passOutsidePress;
    }

    /**
    The press ended on token `on`, or on the popup. A press that began
    outside and ends outside closes the popup (`DSM4`); one dragged back
    inside does not. Answers whether it closed.
    */
    bool released(size_t on, bool onPopup) @nogc
    {
        const inside = shown != 0 && (onPopup || on == shown);
        outside = outside.released(inside);
        if (shown == 0 || !outside.fired)
            return false;
        const plan = dismissal(policy, DismissInput(DismissReason.outsidePress,
            openedThisFrame: fresh));
        if (plan.close)
            apply(plan.reason);
        return plan.close;
    }

    /// The popup was painted where its rect is now known: from here on a
    /// press can be told inside from outside (`DSM9`).
    void painted() @nogc
    {
        fresh = false;
    }

    /// Escape or back (`DSM3`): answers whether there was a popup to close.
    bool closeRequested() @nogc
    {
        if (shown == 0)
        {
            // A hover popup lingering through its cool-down is on screen:
            // Escape takes it away too.
            if (!dwell.visible)
                return false;
            dwell = DwellState.init;
            lastReason = DismissReason.closeRequest;
            return true;
        }
        close(DismissReason.closeRequest);
        return true;
    }

    /// The document changed under the popup: what it hangs from is gone
    /// (`DSM8`), a close no policy can refuse.
    void anchorGone() @nogc
    {
        // A lingering popup's token is gone with the rest: nothing of the
        // old document may survive into the new one.
        dwell = DwellState.init;
        outside = OutsidePress.init;
        if (shown != 0)
            close(DismissReason.anchorGone);
        // A dismissal's suppression names a node of the old document; the
        // same index in the new one is another token.
        latch = TriggerLatch.init;
    }

    /// The pinned popup closes like a menu, consuming the dismissing tap;
    /// a hover popup lets the press through to the text under it.
    DismissPolicy policy() const @nogc
        => cause == OpenCause.activate ? menuDismissal : hoverDismissal;

    private void close(DismissReason why) @nogc
    {
        const plan = dismissal(policy, DismissInput(why));
        if (plan.close)
            apply(plan.reason);
    }

    private void apply(DismissReason reason) @nogc
    {
        // Only the pointer leaving lets a popup linger (`TRG6`); a dismissal
        // the reader asked for takes it away now.
        if (reason != DismissReason.hoverExit)
            dwell = DwellState.init;
        latch = latch.closed(reason, shown, true, 0, 0);
        lastReason = reason;
        shown = 0;
        cause = OpenCause.none;
    }
}

/// A mouse: the pointer opens it, leaving closes it, and Escape shuts it on
/// the token until the pointer has left that token.
@("popupTrigger.hover")
@safe pure nothrow unittest
{
    auto t = TwoslashTrigger.on(mousePointer);
    assert(t.hoverServed && t.notice is null, "nothing to publish on a mouse");
    t.hovered(3, false);
    assert(t.shown == 3 && t.cause == OpenCause.hover);
    t.hovered(0, true);
    assert(t.shown == 3, "on the popup: still open");
    t.hovered(0, false);
    assert(t.shown == 0 && t.lastReason == DismissReason.hoverExit);

    t.hovered(3, false);
    assert(t.closeRequested() && t.lastReason == DismissReason.closeRequest);
    t.hovered(3, false);
    assert(t.shown == 0, "Escape is not undone by the pointer still resting there");
    t.hovered(0, false);
    t.hovered(3, false);
    assert(t.shown == 3, "after leaving the token, hover opens it again");

    t.painted();
    assert(!t.pressed(3, false), "a press on the token is the text's: hover was served");
    assert(!t.released(3, false) && t.shown == 3);
    assert(!t.pressed(5, false), "a press elsewhere still reaches the text");
    assert(t.shown == 3, "the down edge only arms it (`DSM4`)");
    assert(t.released(5, false) && t.lastReason == DismissReason.outsidePress,
        "and the release outside closes it");
}

/// A touchscreen: hover becomes tap-to-pin, which the toast says (`TRG3`,
/// `TRG4`).
@("popupTrigger.tapToPin")
@safe pure nothrow unittest
{
    import sparkles.input.capability : touchPointer;

    auto t = TwoslashTrigger.on(touchPointer);
    assert(!t.hoverServed);
    assert(t.notice == "type popups: hover → tap to pin");
    t.hovered(3, false);
    assert(t.shown == 0, "a finger's last position is not hover");

    assert(t.pressed(3, false) && t.shown == 3 && t.cause == OpenCause.activate);
    assert(!t.released(3, false), "the opening tap ends on its own token");
    assert(!t.pressed(0, false), "before it is painted no press is outside (`DSM9`)");
    assert(!t.released(0, false) && t.shown == 3);
    t.painted();
    assert(!t.pressed(0, true) && !t.released(0, true) && t.shown == 3,
        "a tap inside the popup is the popup's");
    assert(t.pressed(4, false) && t.shown == 4, "another token moves the pin");
    assert(t.pressed(4, false) && t.shown == 0 && t.lastReason == DismissReason.triggerToggled);

    t.pressed(4, false);
    t.painted();
    assert(t.pressed(0, false), "a tap elsewhere is spent from its down edge");
    assert(!t.released(0, true) && t.shown == 4, "dragged back onto the popup: kept");
    assert(t.pressed(0, false) && t.released(0, false), "a tap elsewhere closes it");
    assert(t.shown == 0 && t.lastReason == DismissReason.outsidePress);

    t.pressed(4, false);
    t.painted();
    assert(t.spends(0, false) && !t.spends(0, true), "chrome can ask first");
    // A press armed outside one popup does not close the one replacing it.
    assert(t.pressed(0, false));
    t.open(2, OpenCause.focusVisible);
    t.painted();
    assert(!t.released(0, false) && t.shown == 2);
    t.anchorGone();
    assert(t.shown == 0 && t.lastReason == DismissReason.anchorGone);
}

/// A terminal: with bare motion negotiated it hovers like a mouse; without,
/// it pins like touch.
@("popupTrigger.terminal")
@safe pure nothrow unittest
{
    import sparkles.input.capability : cellPointer;

    assert(TwoslashTrigger.on(cellPointer).hoverServed);
    auto noMotion = cellPointer;
    noMotion.hover = false;
    auto t = TwoslashTrigger.on(noMotion);
    assert(!t.hoverServed && t.notice.length);
    assert(t.pressed(2, false) && t.shown == 2);
}

/// With a frame clock a hover popup waits out its warm-up and lingers
/// through its cool-down; a neighbour right after skips the wait, and Escape
/// takes it away at once (`TRG6`–`TRG9`).
@("popupTrigger.hoverIntent")
@safe pure nothrow unittest
{
    import sparkles.input.capability : cellPointer;

    auto t = TwoslashTrigger.on(mousePointer, frameClock: true);
    assert(!t.timing.collapsed);
    t.hovered(3, false);
    assert(t.visible(1000, false) == 0, "warming: absent, not faded in");
    assert(t.wakeAfter(1000) == twoslashDwell.warmupMs, "the host wakes at the deadline");
    assert(t.visible(1299, false) == 0 && t.visible(1300, false) == 3);

    t.hovered(0, false);
    assert(t.shown == 0 && t.visible(1400, false) == 3, "left: it lingers");
    assert(t.visible(2000, true) == 3, "the pointer on the lingering popup keeps it");
    assert(t.visible(2001, false) == 3 && t.visible(2301, false) == 0, "then it goes");

    t.hovered(4, false);
    assert(t.visible(2400, false) == 4, "a neighbour right after skips its warm-up");
    assert(t.closeRequested() && t.visible(2401, false) == 0, "Escape does not linger");

    // Escape reaches a popup that is only lingering, and a document change
    // leaves nothing of the old one behind.
    t.hovered(0, false);
    t.hovered(5, false);
    assert(t.visible(3000, false) == 0 && t.visible(3300, false) == 5);
    t.hovered(0, false);
    assert(t.shown == 0 && t.visible(3400, true) == 5, "lingering, pointer on it");
    assert(t.closeRequested() && t.visible(3401, true) == 0);
    t.hovered(0, false);
    t.hovered(6, false);
    assert(t.visible(4000, false) == 0 && t.visible(4300, false) == 6);
    t.hovered(0, false);
    assert(t.visible(4400, false) == 6, "cooling");
    t.anchorGone();
    assert(t.visible(4401, false) == 0, "its document is gone: so is it");

    // A terminal has no frame clock: no delays, and that is declared.
    auto c = TwoslashTrigger.on(cellPointer);
    assert(c.timing.collapsed);
    c.hovered(2, false);
    assert(c.visible(0, false) == 2);
    c.hovered(0, false);
    assert(c.visible(0, false) == 0);
}

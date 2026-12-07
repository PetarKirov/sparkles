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
import sparkles.ui.overlay.policy : describe, DismissInput, dismissal,
    DismissPolicy, DismissReason, hoverDismissal, menuDismissal, OpenCause,
    resolve, Trigger, TriggerLatch, TriggerResolution, TriggerSet;

/// The triggers the twoslash popup declares.
enum TriggerSet twoslashTriggers = TriggerSet(Trigger.hover);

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

@safe pure nothrow:

    /// The state for a target with `caps`.
    static TwoslashTrigger on(in InputCapabilities caps)
    {
        TwoslashTrigger t;
        t.triggers = resolve(twoslashTriggers, caps);
        return t;
    }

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
        if (over == 0 && overPopup && shown != 0)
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
    Answers whether it was spent here, so the caller does not also select
    or place the caret with it (`DSM5`).

    Where hover was substituted, a tap on a token pins its popup, and a
    second tap on the same token unpins it. A press anywhere else closes a
    popup that is open, as an outside press (`DSM4`).
    */
    bool pressed(size_t on, bool onPopup) @nogc
    {
        if (onPopup)
            return false;
        if (on != 0 && triggers.opensOn(Trigger.activate))
        {
            if (on == shown && cause == OpenCause.activate)
                close(DismissReason.triggerToggled);
            else
                open(on, OpenCause.activate);
            return true;
        }
        if (shown == 0 || on == shown)
            return false;
        const plan = dismissal(policy, DismissInput(DismissReason.outsidePress));
        if (plan.close)
            apply(plan.reason);
        return plan.close && !plan.passThrough;
    }

    /// Escape or back (`DSM3`): answers whether there was a popup to close.
    bool closeRequested() @nogc
    {
        if (shown == 0)
            return false;
        close(DismissReason.closeRequest);
        return true;
    }

    /// The document changed under the popup: what it hangs from is gone
    /// (`DSM8`), a close no policy can refuse.
    void anchorGone() @nogc
    {
        if (shown != 0)
            close(DismissReason.anchorGone);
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

    assert(!t.pressed(3, false), "a press on the token is the text's: hover was served");
    assert(!t.pressed(5, false) && t.lastReason == DismissReason.outsidePress,
        "a press elsewhere closes it and still reaches the text");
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
    assert(!t.pressed(0, true) && t.shown == 3, "a tap inside the popup is the popup's");
    assert(t.pressed(4, false) && t.shown == 4, "another token moves the pin");
    assert(t.pressed(4, false) && t.shown == 0 && t.lastReason == DismissReason.triggerToggled);

    t.pressed(4, false);
    assert(t.pressed(0, false), "a tap elsewhere closes it and is spent doing so");
    assert(t.shown == 0 && t.lastReason == DismissReason.outsidePress);

    t.pressed(4, false);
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

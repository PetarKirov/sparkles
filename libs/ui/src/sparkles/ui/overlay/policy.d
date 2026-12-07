/**
What opens an overlay and what closes it (`docs/specs/ui/popup.md` `TRG`,
`DSM`).

Both halves are values and pure functions over them, so a decision can be
asserted without applying it (`POP4`):

$(UL
$(LI $(B Triggers.) An overlay $(I declares) the triggers it opens on
    ($(LREF TriggerSet)). $(LREF resolve) answers, against the target's
    `InputCapabilities`, which are served, which are dropped and which are
    substituted (`TRG1`). The answer is kept and published (`TRG4`): a
    reader on a touchscreen learns that hover became tap-to-pin rather than
    finding the popup never opens.)
$(LI $(B Dismissal.) The router offers a $(LREF DismissReason); the overlay's
    $(LREF DismissPolicy) says which reasons it honours; $(LREF dismissal)
    ANDs them, with the latched press phase and the one-frame grace as
    further inputs, and returns a $(LREF DismissPlan) (`DSM1`). Two reasons
    are mandatory and bypass the policy: the anchor is gone, or the overlay
    cannot be placed. The plan names the reason, which the closing overlay
    then carries on its record (`DSM2`).)
)

An application veto is not a hook here (`DSM11`): the plan is a value, and an
application that disagrees with it does not apply it.
*/
module sparkles.ui.overlay.policy;

import sparkles.input.capability : InputCapabilities;
import sparkles.input.events : isDismiss, KeyEvent;
import sparkles.input.tier : InteractionTier;
import sparkles.ui.overlay.anchor : AnchorVerdict;
import sparkles.ui.overlay.arena : maxOverlays, OverlayArena, OverlayId;
import sparkles.ui.state : PressState, Timeline;

/**
Writes what a degraded resolution means for a reader (`TRG4`): "hover → tap
to pin", "long press: unavailable". Writes nothing for a resolution that
served everything declared, so a caller can show the line only when it says
something.
*/
// A writer template, so it sits before the module's attribute label and
// infers its attributes from `Writer`.
void describe(Writer)(ref Writer w, in TriggerResolution r)
{
    import std.range.primitives : put;

    bool first = true;
    void sep()
    {
        if (!first)
            put(w, "; ");
        first = false;
    }

    foreach (i; 0 .. Trigger.max + 1)
    {
        const t = cast(Trigger) i;
        if (r.substituted.has(t))
        {
            sep();
            put(w, triggerName(t));
            put(w, " → ");
            put(w, triggerName(r.substituteFor(t)));
            if (t == Trigger.hover)
                put(w, " to pin");
        }
        else if (r.dropped.has(t))
        {
            sep();
            put(w, triggerName(t));
            put(w, ": unavailable");
        }
    }
}

@safe pure nothrow @nogc:

// ── Triggers (TRG) ───────────────────────────────────────────────────────────

/// What can open an overlay (`TRG1`).
enum Trigger : ubyte
{
    hover,        /// the pointer rests on the anchor
    focusVisible, /// keyboard focus reaches the anchor
    activate,     /// the anchor is pressed: a click, a tap, Enter
    longPress,    /// a held touch, resolved by a gesture recognizer
    contextMenu,  /// a secondary click or the menu key
}

/// A set of $(LREF Trigger)s: a declaration, and each part of a resolution.
struct TriggerSet
{
    ubyte bits; ///

@safe pure nothrow @nogc:

    /// The set holding `ts`.
    this(Trigger[] ts...)
    {
        foreach (t; ts)
            bits |= cast(ubyte)(1 << t);
    }

    /// Whether `t` is in the set.
    bool has(Trigger t) const => (bits & (1 << t)) != 0;

    /// The set with `t` added.
    TriggerSet with_(Trigger t) const => TriggerSet(cast(ubyte)(bits | (1 << t)));

    /// Whether the set holds nothing.
    bool empty() const => bits == 0;

    private this(ubyte b) { bits = b; }
}

/**
What became of a declared trigger set on one target (`TRG1`, `TRG4`).

Every declared trigger lands in exactly one of `served`, `dropped` or
`substituted`. A substituted trigger's reveal moves to $(LREF substituteFor)'s
answer: hover becomes a tap that pins the overlay open (`TRG3`). The value is
kept rather than recomputed, so a component can publish it and a test can
read it.
*/
struct TriggerResolution
{
    TriggerSet declared;    ///
    TriggerSet served;      /// open on these, as declared
    TriggerSet dropped;     /// nothing on this target opens it this way
    TriggerSet substituted; /// opens another way: see $(LREF substituteFor)
    private ubyte[Trigger.max + 1] replacement;

@safe pure nothrow @nogc:

    /// What a substituted trigger became: `activate` for hover means a tap
    /// pins the overlay open. `t` itself when `t` was not substituted.
    Trigger substituteFor(Trigger t) const
        => substituted.has(t) ? cast(Trigger) replacement[t] : t;

    /// Whether the overlay opens on `t` on this target, as declared or as
    /// another trigger's substitute.
    bool opensOn(Trigger t) const
    {
        if (served.has(t))
            return true;
        foreach (s; 0 .. Trigger.max + 1)
            if (substituted.has(cast(Trigger) s) && replacement[s] == t)
                return true;
        return false;
    }

    /// Whether any declared trigger did not survive as declared: the
    /// resolution a component must publish (`TRG4`).
    bool degraded() const => !dropped.empty || !substituted.empty;
}

/**
Resolves the triggers an overlay declares against what a target serves
(`TRG1`).

$(UL
$(LI $(B hover) needs the pointer to rest without pressing, which on a
    terminal means bare-motion reporting was negotiated (`TRG11`: without it
    the machinery is absent, not degraded). Where it is not served and a
    pointer can still press, it is $(I substituted) by a tap that pins the
    overlay (`TRG3`), the one substitution every live target can express. A
    target with no pointer at all drops it.)
$(LI $(B focusVisible) and $(B activate) are served by any live target: a
    key stream is enough. A static page serves neither; it serves hover
    (`:hover`) and a toggle through `details`/`summary`, which is
    `activate` (`DSM10`).)
$(LI $(B longPress) needs a wired gesture recognizer (`TRG2`) and is
    $(I dropped) without one. It is never anyone's default substitute:
    Android spends it on starting a text selection (`TRG3`).)
$(LI $(B contextMenu) is served where the pointer hovers (a mouse has a
    secondary button, a terminal reports one) and on touch becomes a long
    press where a recognizer is wired.)
)
*/
TriggerResolution resolve(TriggerSet declared, in InputCapabilities caps)
{
    TriggerResolution r;
    r.declared = declared;
    const live = caps.serves(InteractionTier.interactive);

    void serve(Trigger t) { r.served.bits |= cast(ubyte)(1 << t); }
    void drop(Trigger t) { r.dropped.bits |= cast(ubyte)(1 << t); }
    void substitute(Trigger t, Trigger by)
    {
        r.substituted.bits |= cast(ubyte)(1 << t);
        r.replacement[t] = by;
    }

    foreach (i; 0 .. Trigger.max + 1)
    {
        const t = cast(Trigger) i;
        if (!declared.has(t))
            continue;
        final switch (t)
        {
            case Trigger.hover:
                if (caps.hover)
                    serve(t);
                else if (live && caps.maxPointers > 0)
                    substitute(t, Trigger.activate);
                else
                    drop(t);
                break;
            case Trigger.focusVisible:
                if (live) serve(t); else drop(t);
                break;
            case Trigger.activate:
                serve(t);
                break;
            case Trigger.longPress:
                if (live && caps.gestures) serve(t); else drop(t);
                break;
            case Trigger.contextMenu:
                if (live && caps.hover && caps.maxPointers > 0)
                    serve(t);
                else if (live && caps.gestures)
                    substitute(t, Trigger.longPress);
                else
                    drop(t);
                break;
        }
    }
    return r;
}

/// The words a published resolution uses for each trigger.
string triggerName(Trigger t)
{
    final switch (t)
    {
        case Trigger.hover: return "hover";
        case Trigger.focusVisible: return "focus";
        case Trigger.activate: return "tap";
        case Trigger.longPress: return "long press";
        case Trigger.contextMenu: return "context menu";
    }
}

/**
Why an overlay is open (`TRG5`). Carried on the overlay's spec and record so
placement can read it too, not only timing: a context menu opens at the
pointer, a hover card beside its anchor.
*/
enum OpenCause : ubyte
{
    none,         /// not opened by a trigger (an application opened it)
    hover,        ///
    focusVisible, ///
    activate,     ///
    longPress,    ///
    contextMenu,  ///
}

/// The open cause a trigger produces.
OpenCause causeOf(Trigger t) => cast(OpenCause)(t + 1);

/**
The per-trigger latches an open cause does not replace (`TRG5`).

Knowing why an overlay opened is not enough to decide whether it may open
again. These three cases each need state of their own:

$(UL
$(LI $(B Time-scoped suppression.) After a close, hover may not reopen until
    `quietUntilMs`.)
$(LI $(B Close-cause suppression while shut.) An overlay the reader closed
    (Escape, an outside press) while the pointer still rests on its anchor
    must not reopen on that same hover; it may once the pointer has left the
    anchor. `shutOnAnchor` is that anchor's hit id until then.)
$(LI $(B Pointer-derived focus.) Focus that arrived from a pointer press is
    not keyboard focus, so it must not open a focus-visible overlay.)
)
*/
struct TriggerLatch
{
    long quietUntilMs;      /// hover may not reopen before this instant
    size_t shutOnAnchor;    /// closed while hovering this anchor; 0 = none
    bool focusFromPointer;  /// the current focus came from a pointer press

@safe pure nothrow @nogc:

    /// The overlay closed for `reason` at `nowMs`, its anchor `anchorHit`
    /// being under the pointer or not; hover stays quiet for `quietMs`.
    TriggerLatch closed(DismissReason reason, size_t anchorHit, bool pointerOnAnchor,
        long nowMs, int quietMs) const
    {
        TriggerLatch l = this;
        l.quietUntilMs = quietMs > 0 ? nowMs + quietMs : 0; // `TRG8`: zero disables
        const byReader = reason == DismissReason.closeRequest
            || reason == DismissReason.outsidePress
            || reason == DismissReason.triggerToggled;
        l.shutOnAnchor = byReader && pointerOnAnchor ? anchorHit : 0;
        return l;
    }

    /// The pointer now rests on `hotId`: leaving the anchor the reader shut
    /// the overlay on lifts that suppression.
    TriggerLatch hovered(size_t hotId) const
    {
        TriggerLatch l = this;
        if (l.shutOnAnchor != 0 && hotId != l.shutOnAnchor)
            l.shutOnAnchor = 0;
        return l;
    }

    /// Focus moved; `byPointer` says a pointer press put it there.
    TriggerLatch focused(bool byPointer) const
    {
        TriggerLatch l = this;
        l.focusFromPointer = byPointer;
        return l;
    }

    /// Whether `t` may open the overlay now, its anchor being `anchorHit`.
    bool mayOpen(Trigger t, size_t anchorHit, long nowMs) const
    {
        final switch (t)
        {
            case Trigger.hover:
                return nowMs >= quietUntilMs && !(shutOnAnchor != 0 && shutOnAnchor == anchorHit);
            case Trigger.focusVisible:
                return !focusFromPointer;
            case Trigger.activate, Trigger.longPress, Trigger.contextMenu:
                return true;
        }
    }
}

/**
The reveal timeline for an overlay that opens on `declared` (`TRG13`).

A hover- or focus-opened overlay must stay until something dismisses it: a
reader who moves the pointer onto it, or tabs into it, must not watch it
time out under them (WCAG 1.4.13, "persistent"). So `holdUntilDismissed` is
pinned and the finite hold in `cfg` becomes unreachable.
*/
Timeline.Config revealTimeline(Timeline.Config cfg, TriggerSet declared)
{
    if (declared.has(Trigger.hover) || declared.has(Trigger.focusVisible))
        cfg.holdUntilDismissed = true;
    return cfg;
}

// ── Dismissal (DSM) ──────────────────────────────────────────────────────────

/**
Why an overlay closes (`DSM2`): the cause the router offers, and, once a
$(LREF dismissal) accepts it, the reason the closing overlay carries.
*/
enum DismissReason : ubyte
{
    none,              /// open; or, as a cause, nothing happened
    closeRequest,      /// Escape or the system back key (`DSM3`)
    outsidePress,      /// a press began and ended outside it (`DSM4`)
    triggerToggled,    /// its trigger was activated again
    hoverExit,         /// the pointer left both it and its anchor
    focusLeft,         /// focus moved out of it and its anchor
    windowDeactivated, /// the window lost focus
    pointerLeftWindow, /// the pointer left the window
    anchorGone,        /// mandatory: what it hangs from no longer exists (`DSM8`)
    unplaceable,       /// mandatory: no allowed adjustment places it (`DSM1`)
    application,       /// the application closed it
}

/// Whether `r` closes an overlay whatever its policy says (`DSM1`).
bool mandatory(DismissReason r)
    => r == DismissReason.anchorGone || r == DismissReason.unplaceable;

/**
Which causes an overlay honours (`DSM1`), and whether the press that
dismisses it also reaches what it landed on (`DSM5`).

There is no shared default across surface kinds; the presets below are each
a surface's own. A mandatory cause is not in the mask: it cannot be opted out
of.
*/
struct DismissPolicy
{
    ushort honours;           /// one bit per $(LREF DismissReason)
    /// The dismissing outside press is $(I also) delivered to what it hit
    /// (`DSM5`). The corpus splits on the default, so each preset says.
    bool passOutsidePress;

@safe pure nothrow @nogc:

    /// The policy honouring `rs`.
    static DismissPolicy of(DismissReason[] rs...)
    {
        DismissPolicy p;
        foreach (r; rs)
            p.honours |= cast(ushort)(1 << r);
        return p;
    }

    /// Whether `r` closes the overlay under this policy.
    bool allows(DismissReason r) const
        => mandatory(r) || (r != DismissReason.none && (honours & (1 << r)) != 0);
}

/// A menu: closes on a request, an outside press, its trigger again, and the
/// window going away; the dismissing press is consumed.
enum DismissPolicy menuDismissal = DismissPolicy.of(DismissReason.closeRequest,
    DismissReason.outsidePress, DismissReason.triggerToggled,
    DismissReason.windowDeactivated, DismissReason.application);

/// A hover card: closes when the pointer leaves it and its anchor, on a
/// request, and when the window goes away; a press elsewhere passes through.
enum DismissPolicy hoverDismissal = () {
    auto p = DismissPolicy.of(DismissReason.closeRequest, DismissReason.hoverExit,
        DismissReason.focusLeft, DismissReason.outsidePress,
        DismissReason.pointerLeftWindow, DismissReason.windowDeactivated,
        DismissReason.application);
    p.passOutsidePress = true;
    return p;
}();

/// A dialog: closes on a request or by the application, never because the
/// reader pressed elsewhere.
enum DismissPolicy dialogDismissal = DismissPolicy.of(DismissReason.closeRequest,
    DismissReason.application);

/**
The outside-press test as its own two-phase machine (`DSM4`).

A press that begins outside the overlay arms it; a release outside fires it;
a press or release inside disarms it. It is a `PressState` of its own, keyed
by the overlay's group, never the button-activation instance: a button press
inside the overlay arms $(I that) machine, and sharing it would disarm the
outside test.
*/
struct OutsidePress
{
    size_t group;      /// the overlay (or cascade) this instance belongs to
    PressState press;  ///

    private enum size_t outside = size_t.max;

@safe pure nothrow @nogc:

    /// A press landed `inside` the overlay or not.
    OutsidePress pressed(bool inside) const
        => OutsidePress(group, press.pressed(inside ? 0 : outside));

    /// A release landed `inside` the overlay or not.
    OutsidePress released(bool inside) const
        => OutsidePress(group, press.released(inside ? 0 : outside));

    /// Whether the press now in flight began outside: the latched phase
    /// $(LREF dismissal) reads.
    bool armed() const => press.isArmed(outside);

    /// Whether the last release completed an outside press.
    bool fired() const => press.activated == outside;
}

/// The cause a key offers: Escape and back are the one close request, and a
/// release never offers it twice (`DSM3`).
DismissReason closeRequestOf(in KeyEvent k)
    => isDismiss(k) ? DismissReason.closeRequest : DismissReason.none;

/// What the router knows when it offers a cause.
struct DismissInput
{
    DismissReason cause;  /// what happened
    /// The overlay was opened this frame (`DSM9`): its rect is one frame stale,
    /// so an outside press cannot yet be told from one on it.
    bool openedThisFrame;
    /// For an outside press: the press began outside too (`DSM4`'s latched
    /// phase). A press that began inside and was released outside is a drag.
    bool pressBeganOutside = true;
}

/// What $(LREF dismissal) decided: a value, applied by the caller (`POP4`).
struct DismissPlan
{
    bool close;            /// close the overlay
    DismissReason reason;  /// why, for the closing overlay's record (`DSM2`)
    bool passThrough;      /// deliver the dismissing press to what it hit (`DSM5`)
}

/**
Whether `cause` closes an overlay under `policy` (`DSM1`).

A mandatory cause closes it whatever the policy says. An outside press closes
it only when the press began outside and the overlay did not open this frame.
Nothing here applies the decision: the plan is returned, and an application
that vetoes it simply does not act on it (`DSM11`).
*/
DismissPlan dismissal(in DismissPolicy policy, in DismissInput input)
{
    const c = input.cause;
    if (c == DismissReason.none)
        return DismissPlan.init;
    if (mandatory(c))
        return DismissPlan(true, c, false);
    if (!policy.allows(c))
        return DismissPlan.init;
    if (c == DismissReason.outsidePress)
    {
        if (input.openedThisFrame || !input.pressBeganOutside)
            return DismissPlan.init;
        return DismissPlan(true, c, policy.passOutsidePress);
    }
    return DismissPlan(true, c, false);
}

/**
What the anchor does to its overlay this frame (`DSM8`), known before
placement: an anchor that is $(I gone) closes the overlay, mandatorily; one
scrolled out of view $(I hides) it, which keeps it open and undrawn
(`Frame.overlayHidden`), so scrolling back shows it again. A clipped anchor
does neither: placement fits the overlay to what is left of it.
*/
DismissReason anchorCause(AnchorVerdict v)
    => v == AnchorVerdict.gone ? DismissReason.anchorGone : DismissReason.none;

/// ditto
bool anchorHides(AnchorVerdict v) => v == AnchorVerdict.hidden;

/**
What placement did to an overlay this frame (`DSM1`): one no allowed
adjustment could bring inside its boundary (`OverlayRecord.refused`, from
`PlaceVerdict.refused`) is `unplaceable`, a close no policy refuses.
*/
DismissReason placementCause(bool refused) => refused ? DismissReason.unplaceable : DismissReason.none;

/**
Whether a target can offer `cause` at all (`DSM7`, `DSM10`).

A terminal cannot see the window deactivate unless focus reporting was
negotiated, and never sees the pointer leave its window; hover-exit between
targets $(I inside) the grid it sees whenever motion is reported. A static
page offers exactly a toggle of its trigger and, for a hover card, the
pointer leaving: no outside press, no Escape, no cascade.
*/
bool detectable(DismissReason cause, in InputCapabilities caps)
{
    if (!caps.serves(InteractionTier.interactive))
        return cause == DismissReason.triggerToggled || cause == DismissReason.hoverExit;
    final switch (cause)
    {
        case DismissReason.none: return false;
        case DismissReason.hoverExit: return caps.hover;
        case DismissReason.pointerLeftWindow: return caps.pointerLeave;
        case DismissReason.windowDeactivated: return caps.focusEvents;
        case DismissReason.outsidePress: return caps.maxPointers > 0;
        case DismissReason.closeRequest, DismissReason.triggerToggled,
            DismissReason.focusLeft, DismissReason.anchorGone,
            DismissReason.unplaceable, DismissReason.application:
            return true;
    }
}

/**
The overlays that close when `closing` does (`DSM6`): it and every open
overlay inside it, in arena order, written to `into`; returns how many.

A truncation by an ancestry predicate. The arena is rebuilt every frame, so
an overlay that reopens while this cascade is applied simply appears in the
next frame's arena; nothing has to re-check the stack mid-cascade.
*/
size_t cascade(in OverlayArena arena, OverlayId closing, ref OverlayId[maxOverlays] into)
{
    if (!arena.isOpen(closing))
        return 0;
    size_t n;
    foreach (slot; closing.slot .. arena.length)
    {
        const id = OverlayId(cast(uint) slot, arena.gen);
        if (arena.isWithin(closing, id))
            into[n++] = id;
    }
    return n;
}

// ── Tests ────────────────────────────────────────────────────────────────────

/// One declaration, five targets: the resolution says what each serves, and
/// nothing declared goes missing (`TRG1`, `TRG3`, `TRG11`, `TRG2`).
@("overlay.policy.resolveAcrossTargets")
@safe pure nothrow @nogc
unittest
{
    import sparkles.input.capability : cellPointer, mousePointer, staticPointer, touchPointer;

    const all = TriggerSet(Trigger.hover, Trigger.focusVisible, Trigger.activate,
        Trigger.longPress, Trigger.contextMenu);

    void partition(in TriggerResolution r)
    {
        assert((r.served.bits & r.dropped.bits) == 0 && (r.served.bits & r.substituted.bits) == 0
            && (r.dropped.bits & r.substituted.bits) == 0, "one fate per trigger");
        assert((r.served.bits | r.dropped.bits | r.substituted.bits) == r.declared.bits,
            "nothing declared goes missing");
    }

    // A mouse serves everything but a long press, which needs a recognizer.
    const mouse = resolve(all, mousePointer);
    partition(mouse);
    assert(mouse.served.has(Trigger.hover) && mouse.served.has(Trigger.contextMenu));
    assert(mouse.dropped.has(Trigger.longPress) && !mouse.substituted.has(Trigger.longPress));

    // A terminal without bare motion has no hover machinery (`TRG11`), and
    // its pointer can still tap to pin (`TRG3`).
    auto noMotion = cellPointer;
    noMotion.hover = false;
    const term = resolve(all, noMotion);
    partition(term);
    assert(term.substituted.has(Trigger.hover) && term.substituteFor(Trigger.hover) == Trigger.activate);
    assert(term.opensOn(Trigger.activate) && !term.served.has(Trigger.hover));

    // With motion negotiated, hover is served on the terminal too.
    assert(resolve(all, cellPointer).served.has(Trigger.hover));

    // A terminal with no mouse at all: hover is dropped, not substituted.
    auto keysOnly = noMotion;
    keysOnly.maxPointers = 0;
    assert(resolve(TriggerSet(Trigger.hover), keysOnly).dropped.has(Trigger.hover));

    // Touch: hover becomes tap-to-pin, never a long press (`TRG3`).
    auto touch = touchPointer;
    const bare = resolve(all, touch);
    partition(bare);
    assert(bare.substituteFor(Trigger.hover) == Trigger.activate);
    assert(bare.dropped.has(Trigger.longPress), "no recognizer wired (`TRG2`)");
    assert(bare.dropped.has(Trigger.contextMenu));
    touch.gestures = true;
    const wired = resolve(all, touch);
    assert(wired.served.has(Trigger.longPress));
    assert(wired.substituteFor(Trigger.contextMenu) == Trigger.longPress);
    assert(wired.substituteFor(Trigger.hover) == Trigger.activate, "still not a long press");

    // A static page: `:hover` and a `details` toggle, nothing else (`DSM10`).
    const page = resolve(all, staticPointer);
    partition(page);
    assert(page.served.bits == TriggerSet(Trigger.hover, Trigger.activate).bits);
}

/// A degraded resolution is published as words; a whole one says nothing
/// (`TRG4`).
@("overlay.policy.describeTheSubstitution")
@safe pure nothrow @nogc
unittest
{
    import sparkles.base.buffer : checkWriter;
    import sparkles.input.capability : mousePointer, touchPointer;

    const hoverCard = TriggerSet(Trigger.hover, Trigger.activate, Trigger.longPress);
    checkWriter!((ref w) => describe(w, resolve(hoverCard, touchPointer)))(
        "hover → tap to pin; long press: unavailable");
    const tip = TriggerSet(Trigger.hover);
    assert(!resolve(tip, mousePointer).degraded);
    checkWriter!((ref w) => describe(w, resolve(tip, mousePointer)))("");
}

/// The open cause does not replace the latches (`TRG5`): time, the anchor
/// the reader shut it on, and pointer-made focus each suppress on their own.
@("overlay.policy.latchesSuppress")
@safe pure nothrow @nogc
unittest
{
    enum anchor = 7;
    const open = TriggerLatch.init;
    assert(open.mayOpen(Trigger.hover, anchor, 0));
    assert(causeOf(Trigger.hover) == OpenCause.hover && causeOf(Trigger.contextMenu) == OpenCause.contextMenu);

    // Escape while resting on the anchor: hover may not reopen it there…
    auto shut = open.closed(DismissReason.closeRequest, anchor, true, 1000, 300);
    assert(!shut.mayOpen(Trigger.hover, anchor, 2000), "shut while on its anchor");
    assert(shut.mayOpen(Trigger.activate, anchor, 2000), "a deliberate press still opens it");
    // …until the pointer has left it.
    assert(shut.hovered(0).mayOpen(Trigger.hover, anchor, 2000));
    assert(!shut.hovered(anchor).mayOpen(Trigger.hover, anchor, 2000), "still on it");

    // A hover-exit close only quiets hover for a while.
    const left = open.closed(DismissReason.hoverExit, anchor, false, 1000, 300);
    assert(!left.mayOpen(Trigger.hover, anchor, 1200) && left.mayOpen(Trigger.hover, anchor, 1300));
    // A zero quiet time is no suppression at all, not a zero-length one (`TRG8`).
    assert(open.closed(DismissReason.hoverExit, anchor, false, 1000, 0).quietUntilMs == 0);

    // Focus a click put there is not keyboard focus.
    assert(!open.focused(true).mayOpen(Trigger.focusVisible, anchor, 0));
    assert(open.focused(false).mayOpen(Trigger.focusVisible, anchor, 0));
}

/// A hover- or focus-opened overlay holds until dismissed (`TRG13`).
@("overlay.policy.revealHoldsUntilDismissed")
@safe pure nothrow @nogc
unittest
{
    Timeline.Config cfg;
    assert(!cfg.holdUntilDismissed && cfg.holdMs > 0, "the trap: a finite default hold");
    assert(revealTimeline(cfg, TriggerSet(Trigger.hover)).holdUntilDismissed);
    assert(revealTimeline(cfg, TriggerSet(Trigger.focusVisible)).holdUntilDismissed);
    assert(!revealTimeline(cfg, TriggerSet(Trigger.activate)).holdUntilDismissed,
        "a toast-like reveal may still time out");
    // The pinned hold is never left by time alone.
    auto t = Timeline.triggered(revealTimeline(Timeline.Config(fadeInMs: 0), TriggerSet(Trigger.hover)));
    foreach (_; 0 .. 100)
        t = t.stepped(10_000, revealTimeline(Timeline.Config(fadeInMs: 0), TriggerSet(Trigger.hover)));
    assert(t.visible());
}

/// Every cause through the evaluator: what each policy closes on, the reason
/// the plan carries, and the two mandatory causes no policy can refuse
/// (`DSM1`, `DSM2`, `DSM5`, `DSM9`).
@("overlay.policy.dismissalReasons")
@safe pure nothrow @nogc
unittest
{
    DismissPlan plan(in DismissPolicy p, DismissReason c, bool fresh = false, bool began = true)
        => dismissal(p, DismissInput(c, fresh, began));

    // Each cause a menu honours closes it, carrying that cause as its reason.
    foreach (c; [DismissReason.closeRequest, DismissReason.outsidePress,
        DismissReason.triggerToggled, DismissReason.windowDeactivated, DismissReason.application])
    {
        const p = plan(menuDismissal, c);
        assert(p.close && p.reason == c);
    }
    assert(!plan(menuDismissal, DismissReason.hoverExit).close, "a menu stays when the pointer leaves");
    assert(!plan(menuDismissal, DismissReason.outsidePress).passThrough, "a menu consumes the press");
    assert(plan(hoverDismissal, DismissReason.outsidePress).passThrough, "a hover card passes it on");
    assert(plan(hoverDismissal, DismissReason.hoverExit).reason == DismissReason.hoverExit);

    // A dialog never closes because the reader pressed elsewhere.
    assert(!plan(dialogDismissal, DismissReason.outsidePress).close);
    assert(plan(dialogDismissal, DismissReason.closeRequest).close);

    // Mandatory causes bypass every policy, the empty one included.
    foreach (c; [DismissReason.anchorGone, DismissReason.unplaceable])
        foreach (p; [menuDismissal, hoverDismissal, dialogDismissal, DismissPolicy.init])
        {
            const d = plan(p, c);
            assert(d.close && d.reason == c && !d.passThrough);
        }

    // An outside press against a rect one frame stale is not trusted (`DSM9`)…
    assert(!plan(menuDismissal, DismissReason.outsidePress, fresh: true).close);
    // …and a drag that began inside is not an outside press (`DSM4`).
    assert(!plan(menuDismissal, DismissReason.outsidePress, began: false).close);
    assert(!plan(menuDismissal, DismissReason.none).close);
}

/// Escape and back are one close request, and only on the press (`DSM3`).
@("overlay.policy.closeRequestIsDismiss")
@safe pure nothrow @nogc
unittest
{
    import sparkles.input.events : Key, KeyAction;

    assert(closeRequestOf(KeyEvent(Key.escape)) == DismissReason.closeRequest);
    assert(closeRequestOf(KeyEvent(Key.back)) == DismissReason.closeRequest);
    assert(closeRequestOf(KeyEvent(Key.enter)) == DismissReason.none);
    auto up = KeyEvent(Key.escape);
    up.action = KeyAction.release;
    assert(closeRequestOf(up) == DismissReason.none, "a release cannot dismiss twice");
}

/// The outside test is its own press machine (`DSM4`): a press inside — a
/// button in the overlay — does not disarm it, because it is not that
/// button's machine; and press-out, release-out is the only thing that fires.
@("overlay.policy.outsidePressIsTwoPhase")
@safe pure nothrow @nogc
unittest
{
    OutsidePress o = OutsidePress(group: 3);
    PressState button;
    button = button.pressed(42);           // a button inside the overlay
    auto inside = o.pressed(true);
    assert(!inside.armed && button.isArmed(42), "two machines, two armed slots");
    assert(!inside.released(true).fired && !inside.released(false).fired);

    const out_ = o.pressed(false);
    assert(out_.armed && out_.group == 3);
    assert(out_.released(false).fired, "pressed and released outside");
    assert(!out_.released(true).fired, "dragged back in: not an outside press");
}

/// Which causes each target can offer at all (`DSM7`, `DSM10`).
@("overlay.policy.detectablePerTarget")
@safe pure nothrow @nogc
unittest
{
    import sparkles.input.capability : cellPointer, mousePointer, staticPointer, touchPointer;

    // A terminal: no leaving the window, but hover-exit inside the grid.
    auto term = cellPointer;
    term.focusEvents = false;
    assert(!detectable(DismissReason.pointerLeftWindow, term));
    assert(detectable(DismissReason.hoverExit, term));
    assert(!detectable(DismissReason.windowDeactivated, term), "not without focus reports");
    term.hover = false;
    assert(!detectable(DismissReason.hoverExit, term), "and not without motion");

    assert(detectable(DismissReason.pointerLeftWindow, mousePointer));
    assert(!detectable(DismissReason.hoverExit, touchPointer));

    // A static page: its trigger again, and hover-exit. Nothing else.
    foreach (c; [DismissReason.closeRequest, DismissReason.outsidePress,
        DismissReason.focusLeft, DismissReason.pointerLeftWindow])
        assert(!detectable(c, staticPointer));
    assert(detectable(DismissReason.triggerToggled, staticPointer)
        && detectable(DismissReason.hoverExit, staticPointer));
}

/// Anchor gone closes, mandatorily; anchor scrolled away hides; clipped is
/// placement's business (`DSM8`).
@("overlay.policy.anchorGoneClosesHiddenHides")
@safe pure nothrow @nogc
unittest
{
    assert(anchorCause(AnchorVerdict.gone) == DismissReason.anchorGone);
    assert(mandatory(anchorCause(AnchorVerdict.gone)));
    const closes = dismissal(DismissPolicy.init, DismissInput(anchorCause(AnchorVerdict.gone)));
    assert(closes.close && closes.reason == DismissReason.anchorGone, "even under an empty policy");

    assert(anchorHides(AnchorVerdict.hidden) && anchorCause(AnchorVerdict.hidden) == DismissReason.none);
    assert(!anchorHides(AnchorVerdict.clipped) && anchorCause(AnchorVerdict.clipped) == DismissReason.none);
    assert(!anchorHides(AnchorVerdict.visible));
}

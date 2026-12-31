/**
What the pointer looks like over each kind of element, hovered and held
(`INP29`, `docs/specs/ui/input.md`): the toolkit's one table, so no
application picks a shape by hand and no target computes one.

An application says what kind of element is under the pointer — an
$(LREF Affordance) — and what a press landed on; $(LREF PointerShapes) keeps
the held shape through the drag, even when the pointer leaves the element,
and gives the frame's one wanted shape for the host to write (`HST8`).
*/
module sparkles.ui.pointer_affordance;

import sparkles.input : PointerShape;

@safe pure nothrow @nogc:

/// The kind of element under the pointer.
enum Affordance : ubyte
{
    inert,      /// nothing a press acts on, or disabled
    text,       /// selectable text, or blank space a drag selects from (`SEL12`)
    activate,   /// a link, or a control a click activates
    scrollY,    /// a vertical scrollbar's track or thumb
    scrollX,    /// a horizontal scrollbar's track or thumb
    divideX,    /// a divider between columns: it moves left and right
    divideY,    /// a divider between rows: it moves up and down
    cornerNWSE, /// a window corner resized along the top-left diagonal
    cornerNESW, /// a window corner resized along the top-right diagonal
    drag,       /// content dragged as a whole: a tab, a canvas that pans
}

/**
The shape `a` wants, under the pointer or while held. A scrollbar keeps its
resize arrows through a drag, because the stock cursors have one image per
axis; custom images will give it a held shape of its own (`F12`).
*/
PointerShape shapeOf(Affordance a, bool held)
{
    final switch (a)
    {
        case Affordance.inert: return PointerShape.default_;
        case Affordance.text: return PointerShape.text;
        case Affordance.activate: return PointerShape.pointer;
        case Affordance.scrollY: return PointerShape.nsResize;
        case Affordance.scrollX: return PointerShape.ewResize;
        case Affordance.divideX: return PointerShape.ewResize;
        case Affordance.divideY: return PointerShape.nsResize;
        case Affordance.cornerNWSE: return PointerShape.nwseResize;
        case Affordance.cornerNESW: return PointerShape.neswResize;
        case Affordance.drag: return held ? PointerShape.grabbing : PointerShape.grab;
    }
}

///
@("ui.pointerAffordance.shapeOf.theTable")
@safe pure nothrow @nogc
unittest
{
    assert(shapeOf(Affordance.text, false) == PointerShape.text);
    assert(shapeOf(Affordance.activate, false) == PointerShape.pointer);
    assert(shapeOf(Affordance.scrollY, true) == PointerShape.nsResize,
        "a held bar keeps its resize arrows");
    assert(shapeOf(Affordance.drag, false) == PointerShape.grab);
    assert(shapeOf(Affordance.drag, true) == PointerShape.grabbing);
    assert(shapeOf(Affordance.inert, true) == PointerShape.default_);
}

/**
The frame's one wanted shape (`INP29`): a held press decides first and keeps
the shape it started with until release, wherever the pointer goes; otherwise
the topmost element under the pointer decides. A frame that names nothing
wants `default`, so no shape outlives its element.
*/
struct PointerShapes
{
    private PointerShape held_ = PointerShape.default_;
    private bool holding;

@safe pure nothrow @nogc:

    /// A press landed on an element of kind `a`.
    void pressed(Affordance a)
    {
        held_ = shapeOf(a, true);
        holding = true;
    }

    /// The press let go.
    void released()
    {
        holding = false;
    }

    /// A press is held.
    bool held() const => holding;

    /// The shape to write, with `hovered` the topmost element under the
    /// pointer this frame.
    PointerShape wanted(Affordance hovered) const
        => holding ? held_ : shapeOf(hovered, false);
}

///
@("ui.pointerAffordance.pointerShapes.aHeldShapeOutlastsItsElement")
@safe pure nothrow @nogc
unittest
{
    PointerShapes s;
    assert(s.wanted(Affordance.text) == PointerShape.text);
    s.pressed(Affordance.drag);
    assert(s.wanted(Affordance.text) == PointerShape.grabbing,
        "held, the press decides, over whatever the pointer crosses");
    s.released();
    assert(s.wanted(Affordance.inert) == PointerShape.default_,
        "released and left, nothing stays");
}

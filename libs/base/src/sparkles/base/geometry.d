/**
The layout vocabulary every package shares: where along an axis something sits
($(LREF Align)), which edge of a box ($(LREF Side)), and which axis ($(LREF Axis))
(`docs/specs/ui/authoring.md` `AUT49`).

These live in `sparkles:base` rather than `sparkles:ui` because text code
needs them too, and `sparkles:base` cannot import the toolkit;
`sparkles.ui.geometry` re-exports them. A type whose meaning genuinely differs
keeps its own name and converts: text-field alignment
(`sparkles.base.text.width.TextAlign`) has `decimal`, a rule's edge
(`sparkles.ui.canvas.RuleEdge`) has the two centre lines, and a dock's drop
zone (`sparkles.ui.components.dock.DockZone`) has `none` and `center`. Each of
those spells its edges with $(LREF Side)'s member names.
*/
module sparkles.base.geometry;

@safe pure nothrow @nogc:

/// Where something sits along one axis of the space it is given: a
/// container's children (`LAY8`), or an overlay along its anchor's edge
/// (`PLC1`).
enum Align : ubyte
{
    start,  /// left on the x axis, top on the y axis (the default)
    center, /// centred in the leftover space
    end,    /// right on the x axis, bottom on the y axis
}

/**
An edge of a box, or the side of an anchor an overlay sits on (`PLC1`).

`bottom` comes first so it is `.init`: below its anchor is where a tooltip or
a completion list goes unless asked otherwise.
*/
enum Side : ubyte
{
    bottom, /// the bottom edge; below
    top,    /// the top edge; above
    right,  /// the right edge; after
    left,   /// the left edge; before
}

/**
An axis. Named `x` and `y` rather than horizontal and vertical, because
"horizontal" has two readings that the toolkit's own enums once disagreed on:
the direction things run, or the orientation of the line between them. Each
use documents what runs along it: a split's children, a scrollbar's travel.
*/
enum Axis : ubyte
{
    x, /// across, left to right
    y, /// down, top to bottom
}

/// The edge across the box from `s`.
Side opposite(Side s) => cast(Side)(s ^ 1);

/// The axis an edge runs along: `top` and `bottom` run along `x`.
Axis along(Side s) => s <= Side.top ? Axis.x : Axis.y;

/// The axis an edge faces across: the one a flip from `s` to its
/// $(LREF opposite) moves along.
Axis across(Side s) => s <= Side.top ? Axis.y : Axis.x;

/// The other axis.
Axis other(Axis a) => cast(Axis)(a ^ 1);

///
@("geometry.side.oppositeAndAxes")
@safe pure nothrow @nogc
unittest
{
    assert(Side.init == Side.bottom && Align.init == Align.start && Axis.init == Axis.x);
    assert(opposite(Side.bottom) == Side.top && opposite(Side.top) == Side.bottom);
    assert(opposite(Side.left) == Side.right && opposite(Side.right) == Side.left);
    assert(along(Side.top) == Axis.x && along(Side.left) == Axis.y);
    assert(across(Side.bottom) == Axis.y && across(Side.right) == Axis.x);
    assert(other(Axis.x) == Axis.y && other(Axis.y) == Axis.x);
}

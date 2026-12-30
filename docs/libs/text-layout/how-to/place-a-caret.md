# Place a caret and draw a selection

`sparkles.text_layout.interaction` answers where the text of a line is, from the
paragraph and the line you draw. It measures nothing, so a caret never disagrees
with the letters beside it. Offsets are bytes of `Prepared.text`; `sourceOf` says
which bytes of an item they came from.

## From a click to an offset

```d
const stop = nearestStop(p, line, x);       // x from the line's left edge
const where = p.sourceOf(stop.at);
```

Keep `stop.affinity` beside the offset. An offset where a line wraps, or where the
direction of the text turns, has two places on screen: `before` is the edge of the
cluster that ends there, `after` the edge of the one that starts there.

## From an offset to a place

```d
bool found;
const stop = caretStop(p, line, at, affinity, found);
if (found)
    drawBar(left + stop.x, top, lineHeight);
```

`found` is false where the offset is on another line. `stop.estimated` says the
place is a share of a glyph, such as the middle of an "ffi" ligature, and not one
the font gave.

## The boxes of a selection

```d
selectedSpans!((float from, float to) {
    fill(left + from, top, to - from, lineHeight);
})(p, line, start, end);
```

A stretch that crosses a change of direction gives more than one box. Fill them
behind the line and draw its runs whole: cutting a run at the selection's edge
would lose its kerning and joins.

In a toolkit window you need none of this: `sparkles:ui`'s
[editor over prose](../../ui/reference/editor-context.md#the-prose-context) and its
hit tests read the same clusters.

# Fill pages with a paragraph

A page has room for so many lines, and a paragraph seldom has that many. These
are the pieces text-layout gives a page builder. What to do with them (how many
lines may stand alone, what must stay together) is the builder's own policy.

## Commit the lines, then cut them

`Composition` keeps a paragraph's lines. `fragment` hands out the ones that fit and
the token the next page goes on from:

```d
Composition made;
const float[1] widths = [420];
made.fill(p, widths[], 24);                 // or made.take(p, breaker's lines, 24)
const here = made.fragment(made.begin, 5).value;
const rest = made.fragment(here.next).value;
```

A fragment's lines are the paragraph's own: nothing is shaped again, a word broken
at a soft hyphen stays broken there, and right-to-left text keeps its direction. A
token of another composition, or of the paragraph prepared again, is an error
(`staleToken`), never the wrong lines.

If the next page is wider, `recompose` keeps the lines before the token and fills
the rest at the new widths.

## Ask for another number of lines

The optimal breaker can rank other ways to set the paragraph:

```d
AlternativeRequest request = {
    geometries: [GeometryAlternative(widths[], 1)],
    count: 3, minimumLines: 6, maximumLines: 6, lineHeight: 24,
};
foreach (way; breaker.alternatives(p, request).value.items)
    writeln(way.demerits, " ", way.loosest);
```

The search keeps every distinct sequence of breaks, so a long paragraph can reach
`maximumStates`, an error (`searchBudget`) and not a partial answer. Ask with a line
count, and for paragraphs, not chapters.

## Settle lines whose room depends on them

When a figure's place depends on the paragraph around it, `settle` composes, asks
your callback, and composes again in the slots it answers with, at most as many
times as you allow. If the two never agree you get the last composition and
`FeedbackStatus.roundLimit`.

## Write the lines out

`lineClusters` reports each cluster of a line with its glyphs, face, place and the
text it stands for. Sort by `sourceStart` for reading order, and leave out the
`synthetic` ones: a hyphen a break shows is in no source.

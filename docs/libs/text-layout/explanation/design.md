# What is prepared, and why layout is cheap

A paragraph is laid out far more often than it changes: at every width a
resize passes through, for every frame of an animation, for every row a
virtualized list scrolls past. So the package puts all work that does not
depend on the width into `prepare`, and leaves `layout` with arithmetic over
arrays.

## Segments

Preparation cuts the normalized text into segments, the units a line is
filled with: a run between two break opportunities, a run of collapsible
spaces, a tab, a newline, a soft hyphen, an object. Each segment has a width,
a kind and flags (may a line break after it, must it, can it be split between
grapheme clusters). Opportunities come from base's UAX #14. With
`WordBreak.keepAll`, those between letters are dropped. A paragraph can name
[language data](../how-to/use-language-data.md): a word list or a CSS
`line-break` mode changes the opportunities before segments are cut, and a
place a word may be hyphenated is a soft-hyphen segment of no bytes, which
nothing after preparation tells from a typed one. A segment of
several clusters keeps each cluster's cumulative advance, so a word wider than
its line breaks between clusters without being measured again.

## Widths in design units

Faces measure in design units, and a shaped run is cached per face by its
text. Since advances scale linearly with size, a word shaped once serves every
size: preparing the same text at 16 px and 20 px shapes it once. Fallback is
chosen per grapheme cluster (an emoji face first for clusters that ask for
emoji presentation) and cached per cluster, so a re-preparation rarely touches
a character map.

## Chunks: the fast path

When a paragraph is plain (collapsible spaces, text and objects, no padding,
hyphens, tabs or forced breaks), preparation also records one chunk per break
opportunity: the content width up to the last visible segment, and the width
of the spaces after it, which hang at a line's end. Filling a line is then one
add and one compare per word, and `countLines` runs over an array of float
pairs. Every other paragraph, and a word too wide for any line, goes through
the general segment walker. A test checks that both give the same lines.

## Pieces and visual order

Each segment is drawn as pieces: maximal runs in one face and at one UAX #9
level. `lineRuns` clips a line's pieces to its cursors, resets trailing
white space to the paragraph level (rule L1), reverses runs from the highest
level down (rule L2), and gives each run its x offset, adding padding where an
item starts and ends and stretching spaces when justifying. A painter draws a
right-to-left run shaped right to left. Nothing is copied: run text is a slice
of the prepared text.

## Relation to the specification

[`docs/specs/text-layout`](../../../specs/text-layout/SPEC.md) describes the
full contract: atomic results in caller storage, declared limits, snapshot
identities, contextual measurement across segment boundaries, publication
alternatives. This package is its first shaped-flow slice. It follows the
contract's ownership rules (base owns Unicode, font owns shaping) but not yet
its limit and identity machinery. The [plan](../../../specs/text-layout/PLAN.md)
tracks the gap.

# `sparkles:text-layout`

`sparkles:text-layout` lays paragraphs out in pixels. It prepares a paragraph
once: white space normalized, UAX #14 break opportunities found, each grapheme
given a face from a fallback stack, UAX #9 levels resolved, and every segment
shaped through `sparkles:font`. From then on it lays the paragraph out at any
width by arithmetic alone, with no measuring: count its lines, walk them, fill
one line at a time at varying widths to flow around obstacles, and hand a
painter each line's runs in visual order, justified if asked. Counting,
walking and filling lines allocate nothing. Handing a painter a line's runs
(`lineRuns`) works in fixed inline scratch, with room for 32 spans (a word,
or the space between two words, is one each), and allocates from the heap
only for a line that outgrows it, such as one of more than 16 words or one
crossing more than eight inline items.

Everything is `nothrow @nogc` and reports failures as `LayoutResult`s. A
prepared paragraph is a caller-owned value that keeps its storage across
re-preparations. The package depends on `sparkles:base` and `sparkles:font`
(its `engine` configuration, which links HarfBuzz).

## Documentation

- [Tutorial: prepare a paragraph and lay it out](./tutorial/getting-started.md)
- [How to hyphenate, and break lines by language](./how-to/use-language-data.md)
- [How-to: fill pages with a paragraph](./how-to/fill-pages.md)
- [How-to: place a caret and draw a selection](./how-to/place-a-caret.md)
- [Explanation: what is prepared, and why layout is cheap](./explanation/design.md)
- [Research: pretext compared](../../research/text-layout/comparison.md), with
  measurements and the ports of pretext's demos in
  [`apps/text-demos`](../../../apps/text-demos/src/shell.d)

The [specification](../../specs/text-layout/SPEC.md) is the contract this
package grows into, and the [delivery plan](../../specs/text-layout/PLAN.md)
records what is delivered.

# Pretext (TypeScript)

Multiline text measurement and layout for the browser, computed in
JavaScript from canvas-measured segment widths so that a page never asks the
DOM how tall a paragraph is.

| Field        | Value                                                                                                                        |
| ------------ | ---------------------------------------------------------------------------------------------------------------------------- |
| Language     | TypeScript (ES2022, browser)                                                                                                 |
| License      | MIT                                                                                                                          |
| Repository   | [chenglou/pretext][repo] (read at [`6ed1edd2`][readme])                                                                      |
| Package      | `@chenglou/pretext` 1.0.0, ≈40 KB gzipped (≈44 KB with rich inline) ([CHANGELOG][changelog])                                 |
| Category     | Paragraph measurement and line breaking over a host's measurer                                                               |
| Measurement  | Canvas `measureText` per segment, cached per (segment, font)                                                                 |
| Unicode      | Ports of Blink's, WebKit's and Gecko's own line breakers and grapheme tables; `Intl.Segmenter` for Thai, Lao, Khmer, Myanmar |
| Not in scope | Shaping, bidi reordering, justification, hyphenation, mixed sizes in one paragraph ([README § Caveats][caveats])             |
| Demo pages   | 10 under [`pages/demos/`][demos], live at [chenglou.me/pretext][site]                                                        |

## Overview

### What it solves

Reading a paragraph's height from the DOM forces a synchronous layout. The
README states the problem directly:

> Pretext side-steps the need for DOM measurements (e.g.
> `getBoundingClientRect`, `offsetHeight`), which trigger layout reflow, one of
> the most expensive operations in the browser. —
> [README.md:5][readme-l5]

With heights known up front, a page can virtualize long lists without guessed
row heights, shrink-wrap chat bubbles, flow text around shapes, and animate
heights without a measuring pass. Every demo page is one of these.

### Design philosophy

The API splits work into a one-time `prepare()` and an arithmetic-only
`layout()`:

> `prepare()` does the one-time work: normalize whitespace, segment the text at
> its break opportunities, measure the segments with canvas, and return an
> opaque handle. `layout()` is the cheap hot path after that: pure arithmetic
> over cached widths. — [README.md:32][readme-l32]

The browser is the ground truth. Pretext does not define its own line-breaking
behaviour. It predicts what the browser the page runs in will do, keeping
one profile per engine (`blink`, `webkit`, `gecko`, chosen from
`navigator.userAgent`) and porting that engine's break tables. A recorded
harness checks each pinned browser build case by case.

## How it works

1. **Analysis** (`src/analysis.ts`): white space is collapsed (`normal`) or kept
   (`pre-wrap`); break opportunities come from the active engine's port
   (`src/line-breaks.ts` for Blink and WebKit over their ICU 78.2 pair tables,
   `src/gecko-line-breaks.ts` for Firefox); runs of Thai, Lao, Khmer and
   Myanmar go to `Intl.Segmenter`'s word granularity. Segments get a kind
   (`text`, `space`, `preserved-space`, `tab`, `soft-hyphen`,
   `zero-width-break`, `hard-break`, …) packed into a flags byte.
2. **Measurement** (`src/measurement.ts`): one `OffscreenCanvas` context;
   `measureText` per distinct segment per font, kept in a per-font `Map`
   (dropped whole past 2¹⁸ entries). Engine quirks are corrected: Chrome's
   emoji inflation at small sizes is subtracted, cross-word kerning that
   Chrome's canvas omits is read back, Gecko's 1/60 px app units are emulated.
   Blink's CJK punctuation kerning is ported in `src/han-kerning.ts`.
3. **Preparation** (`src/prepare.ts`): parallel arrays of widths and flags,
   plus per-segment grapheme fit advances for words that may need breaking
   inside (`overflow-wrap: break-word` is always on).
4. **Layout** (`src/line-break.ts`, `src/layout.ts`): a greedy walk.
   `countPreparedLines` is a single numeric loop. Line-returning APIs come in
   string-free "range" forms (`walkLineRanges`, `layoutNextLineRange`)
   because "GC and string allocation dominated line-getting cost"
   (`RESEARCH.md`).
5. **Rich inline** (`src/rich-inline.ts`): items `{text, font, break, extraWidth}`
   and boxes `{width}` concatenated into one paragraph (atomic items and boxes
   become U+FFFC) and analysed once; fragments carry `gapBefore`/`gapItemIndex`
   so a collapsed space is painted in the font that measured it.

```ts
const prepared = prepare('AGI 春天到了. بدأت الرحلة 🚀‎', '16px Inter');
const { height, lineCount } = layout(prepared, 320, 20); // pure arithmetic
```

## Analysis

### Unicode analysis

Line breaking is the browser's, per engine, including CJK rules chosen by
language and Blink's punctuation kerning. Grapheme clusters come from each
engine's ICU tables. There is no normalization, and the only languages that
get dictionary segmentation are those `Intl.Segmenter` covers.

### Measurement and shaping

Pretext does no shaping of its own. Canvas shapes each segment in isolation,
so contextual effects across segment boundaries are approximated (kerning
across a space is read back separately on Chrome). Fonts must be named
families. `system-ui` is unsafe, and letter spacing is a pixel value given
again to `prepare()`.

### Line breaking

Greedy only. `text-wrap: balance`/`pretty`, `hyphens: auto` and justification
are not modelled:

> Pretext predicts the browser's default wrapping. Text painted with
> `text-wrap: balance` or `pretty`, `hyphens: auto`, `hanging-punctuation` or
> `text-rendering: optimizeLegibility` can wrap differently. —
> [README.md:273][readme-l273]

The justification demo therefore implements its own O(n²) dynamic program
over soft-hyphenated text, in demo code rather than the library.

### Bidi and scripts

There are no bidi levels and no visual order:

> Pretext doesn't give bidi levels or a visual order. If you're drawing mixed
> bidi text, like English and Arabic, render each paragraph as one DOM element
> with its direction set, and the browser orders every line. —
> [README.md:246][readme-l246]

Line counts are right for mixed-direction text, but a painter that draws lines
itself (canvas, SVG, WebGL) has to run UAX #9 on its own.

### Rich inline

Rich inline covers one paragraph of styled items with clone-semantics padding
(`extraWidth` is charged on every line an item reaches). Line height stays the
paragraph's unless the caller grows lines for tall boxes. The README is clear
that this "is not a general CSS inline formatting engine" ([README.md:133][readme-l133]).

### Performance model

`prepare()` is linear and dominated by canvas `measureText` (Safari spent 305
of 350 ms in measurement on the corpora, `RESEARCH.md`). `layout()` is
O(segments) with no allocation. 1.0.0 made `layout()` at a new width three to
six times faster than 0.0.9 ([CHANGELOG.md:39][changelog-l39]). The Markdown chat
demo's own table ([`markdown-chat.md`][chat-md]) gives 10,000 messages in
0.65–0.74 s to the first message, a 48 MB heap and a 7.9–13.1 ms worst resize
frame. For 100,000 messages it gives 4.9–5.4 s, 402 MB and about 55 ms.

### Accuracy and testing

A recorded harness lays out about 44,000 cases per pinned browser. A case
passes on the same line count and each line's first and last character. The
failure rate inside its claims is 0.02–0.04% (`ENGINE_FOLLOWUPS.md`). This is
pretext's real asset: three browsers' line breaking reproduced closely enough
that a page can trust a height it never measured.

## Strengths

- Matches each browser's own wrapping, verified against recorded browser
  layouts per engine build.
- A small, allocation-free hot path, string-free range APIs, and rich inline
  that is good enough for chat and notes.
- Demos that make the value obvious: virtualization, shrink-wrap, obstacle flow.

## Weaknesses

- No shaping, bidi, justification or hyphenation, and no line heights that
  vary within a paragraph.
- Measurement is the platform's canvas, with per-browser bugs worked around in
  the library (`PLATFORM_BUGS.md`). Outside a browser the caller must supply a
  canvas stand-in (README.md:268).
- Caches are global and bounded only by entry count, with segment caches that
  can reach hundreds of MB (`TODO.md`).

## Key design decisions and trade-offs

| Decision                                   | Rationale                                         | Trade-off                                                                  |
| ------------------------------------------ | ------------------------------------------------- | -------------------------------------------------------------------------- |
| Measure segments with canvas               | The browser's own font stack is ground truth      | No shaping context across segments; per-browser canvas bugs; browser-only  |
| Port each engine's break tables            | Predict the exact browser in use                  | Three implementations to keep current; bundle grows to about 40 KB gzipped |
| `prepare()` once, `layout()` by arithmetic | Resizes and virtualization stay cheap             | A font load or locale change means preparing again (`clearCache`)          |
| Range APIs without strings                 | GC dominated line materialization                 | Callers slice text themselves                                              |
| No bidi or visual order                    | The DOM orders lines when the browser paints them | Canvas, SVG and WebGL painters must implement UAX #9                       |

## Sources

- [README.md][readme], [CHANGELOG.md][changelog], `RESEARCH.md`,
  `ENGINE_FOLLOWUPS.md`, `PLATFORM_BUGS.md`, `TODO.md` at `6ed1edd2`.
- Engine: `src/analysis.ts`, `src/measurement.ts`, `src/prepare.ts`,
  `src/line-break.ts`, `src/line-breaks.ts`, `src/gecko-line-breaks.ts`,
  `src/han-kerning.ts`, `src/rich-inline.ts`.
- Demos: [`pages/demos/`][demos]; the chat's cost table:
  [`markdown-chat.md`][chat-md].
- Measurements on this repository's hardware: [the comparison](../comparison.md#performance),
  with harnesses in [`experiments/`](./experiments/node-bench/bench.ts).

[repo]: https://github.com/chenglou/pretext
[site]: https://chenglou.me/pretext/
[readme]: https://github.com/chenglou/pretext/blob/6ed1edd294698374ab2fb0d3eb36276527084879/README.md
[readme-l5]: https://github.com/chenglou/pretext/blob/6ed1edd294698374ab2fb0d3eb36276527084879/README.md#L5
[readme-l32]: https://github.com/chenglou/pretext/blob/6ed1edd294698374ab2fb0d3eb36276527084879/README.md#L32
[readme-l133]: https://github.com/chenglou/pretext/blob/6ed1edd294698374ab2fb0d3eb36276527084879/README.md#L133
[readme-l246]: https://github.com/chenglou/pretext/blob/6ed1edd294698374ab2fb0d3eb36276527084879/README.md#L246
[readme-l273]: https://github.com/chenglou/pretext/blob/6ed1edd294698374ab2fb0d3eb36276527084879/README.md#L273
[caveats]: https://github.com/chenglou/pretext/blob/6ed1edd294698374ab2fb0d3eb36276527084879/README.md#caveats
[changelog]: https://github.com/chenglou/pretext/blob/6ed1edd294698374ab2fb0d3eb36276527084879/CHANGELOG.md
[changelog-l39]: https://github.com/chenglou/pretext/blob/6ed1edd294698374ab2fb0d3eb36276527084879/CHANGELOG.md#L39
[demos]: https://github.com/chenglou/pretext/tree/6ed1edd294698374ab2fb0d3eb36276527084879/pages/demos
[chat-md]: https://github.com/chenglou/pretext/blob/6ed1edd294698374ab2fb0d3eb36276527084879/pages/demos/markdown-chat.md

# text-layout against three browsers

Where `sparkles:text-layout` breaks lines and measures them as Chromium,
Firefox and WebKit do, where it does not, and why, voted the way the UI-Q9
layout oracle votes.

**Last reviewed:** December 11, 2026

|                       |                                                                                                                                                                                                                                                                  |
| --------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **Question**          | For each script and feature, does `nextLine` put line breaks where the browsers' vote puts them, and are its line widths within the vote's tolerance?                                                                                                            |
| **Engine under test** | [`sparkles:text-layout`][tl-layout] as of PR #829 with its [oracle fixes](#findings) (pre-wrap hanging, U+3000 hanging, the minimum tab advance, a hanging separator's padding): `prepare` (or `prepareInline`) once, then `nextLine` from the paragraph's start |
| **Engines probed**    | Chromium 156.0.8078.47, Firefox 158.0.1, WebKitGTK 2.54.1 (`MiniBrowser`), the `ui-research` dev shell's                                                                                                                                                         |
| **Fonts**             | Ten files from the bundled Noto set (`$SPARKLES_FONTS_PATH`), served to the browsers as web fonts and opened by text-layout from the same bytes                                                                                                                  |
| **Corpus**            | 54 paragraphs in 18 groups, each at six widths (90, 140, 210, 320, 480 and 4000 px) or, for padded items, five of their own: 321 cases ([`fixtures.jsonl`][fixtures])                                                                                            |
| **Method**            | The [CSS Grid oracle][oracle]'s harness and vote ([§5.4][oracle-vote]), with its [fractional-font tier][tier] for widths                                                                                                                                         |
| **Harness**           | [`experiments/browser-oracle/`][tool]: a D tool (`text-layout-browser-oracle`); results in [`results/`][results]                                                                                                                                                 |

**The answer in one line:** wherever the browsers agree with one another,
text-layout breaks where they do, except in the places it does not tailor
UAX #14 (dictionary scripts, Japanese small kana and the prolonged sound
mark, and Blink's and WebKit's rules for `/` and `-`). Its widths are
unbiased against the browsers (mean error −0.023 px). Of the four
behaviours the first run found differing from all three engines, three are
fixed (`pre-wrap` trailing spaces, U+3000 at a line's end, the minimum tab
advance), raising the strict vote from 161 to 171 of 182 and the breaks
vote from 244 to 246 of 281. Colour-emoji advances remain: the engines
round the bitmap strike's advance two different ways. An inline item's
padding after a hanging space separator counts toward its line in all
three engines, and text-layout now counts it too: with the padded fixtures
the corpus scores 187 of 198 strict and 261 of 296 on breaks.

## Questions

| #   | Question                                                                         | Answer                                                          |
| --- | -------------------------------------------------------------------------------- | --------------------------------------------------------------- |
| Q1  | How often does text-layout agree with the vote, per script and feature?          | [Summary](#summary)                                             |
| Q2  | Where it disagrees, is it an expected tailoring gap or something else?           | [Expected gaps](#expected-gaps), [Findings](#findings)          |
| Q3  | Are its widths biased against the browsers'?                                     | [Widths and bias](#widths-and-bias)                             |
| Q4  | Where do the browsers disagree among themselves?                                 | [The browsers among themselves](#the-browsers-among-themselves) |
| Q5  | What would text-layout need to match the vote, and which tailorings matter most? | [What would match the vote](#what-would-match-the-vote)         |

## Method

### Fixtures

Each fixture is a paragraph, a `lang`, a primary face, `white-space`
(`normal` or `pre-wrap`) and `word-break` (`normal` or `keep-all`). The
groups cover English prose, punctuation, numbers, kerning and ligatures,
hyphens and slashes; long words; URLs (Latin and in Chinese); soft hyphens
(English, German compounds); zero-width spaces (English identifiers, Thai
words); Chinese (prose, mixed Latin, numbers, `keep-all`); CJK punctuation
(dense brackets, quotes and ellipses, U+3000 between clauses, Japanese
marks); Japanese (prose, small kana, iteration marks, mixed Latin,
`keep-all`); Arabic (prose, numbers, tashkeel, mixed Latin); Hebrew (prose,
mixed Latin, niqqud and maqaf); Hindi (prose, conjuncts, numbers); Thai
(prose, mixed Latin); Lao and Khmer; mixed direction (Latin with Arabic and
Hebrew, Arabic with an English quotation, numbers, brackets); emoji (ZWJ
sequences, flags, skin tones, keycaps, emoji in Chinese, a run of twenty);
`pre-wrap` (runs of spaces, blank lines, trailing spaces, CJK with U+3000);
tabs (columns, and runs of growing words); and padding (an inline item
padded 40 px, or 24 px, that opens with U+3000 or U+2009, after a Latin
word and a space or after Chinese, at widths where its padding alone does
not fit after what comes before it, where the line wraps right after the
separator, and wider).

A fixture of padded items lists them (`items`, each a `text` and a
`padding`); its text is their concatenation. The browsers set a padded
item as a `span` with `padding-inline-start` and
`box-decoration-break: clone`, which charges the padding on every line the
item reaches, as `InlineItem.extraWidth` does; text-layout prepares the
items with `prepareInline`.

The CSS Grid oracle's own text fixtures are Ahem `H` runs and em-sized
atoms ([`engine-utopia`][oracle-schema]): they measure no script, so none is
reused here. The harness is reused whole (below).

### Fonts: the same bytes on both sides

The stack is the fixture's primary face, then Noto Sans, Noto Sans Hebrew,
Arabic, Devanagari and Thai, one Noto Sans CJK member (JP when the primary is
Japanese, else SC) and Noto Color Emoji, eight faces at most
([`fonts.d`][fonts-d]). Every file comes from `$SPARKLES_FONTS_PATH`. The
CJK collection (`NotoSansCJK-VF.otf.ttc`) cannot be addressed by member from
`@font-face`, so the tool extracts members 2 (SC) and 0 (JP) into fonts of
their own, every table copied byte for byte. The tool writes a manifest of
the ten files' SHA-256 digests; the browsers are served those files, text-
layout opens the same files, and every run checks the digests first. Each
engine loads the faces through the `FontFace` API and the run aborts unless
all ten report `loaded`, so no system font is used. Variable faces are set
at `wght` 400 and `wdth` 100 on both sides (`font-weight: 400`,
`font-stretch: 100%`, `font-optical-sizing: none` in CSS).

Firefox's font sanitizer drops a web font's colour bitmap tables, and with
them Noto Color Emoji (the load fails with `NetworkError`). The tool starts
Firefox through a wrapper that writes
`gfx.downloadable_fonts.keep_color_bitmaps = true` into the harness's fresh
profile ([`app.d`][app-d] `firefoxWrapper`).

### The browsers' side

One batch page per engine ([`page.d`][page-d]), served by the CSS Grid
oracle's harness ([`harness.d`][harness-d], linked into the tool unchanged):
the same launchers, `xvfb-run -dpi 96` for WebKitGTK, one process group per
engine, one `POST` of every result. Each case is a `div` of the case's width
at 16 px with a 48 px `line-height`, `overflow-wrap: break-word`,
`hyphens: manual`, `tab-size: 8`, `dir="auto"` and the fixture's `lang`.

A line is read from the boxes of its graphemes (`Intl.Segmenter`, then
`Range.getClientRects`). With one inline box and a fixed `line-height`,
every line box is exactly 48 px tall, so a grapheme's line is the 48 px band
its box's centre falls in; the tool checks that the lines found fill the
paragraph's height. Where a range reports a box on the previous line too
(Chromium gives the grapheme after a taken soft hyphen the hyphen's box),
the later line wins and only boxes in a line's own band count toward its
width. White space stays on the line it follows, and a preserved newline
ends its line.

- **A break** is located by the number of **visible code points** before
  the line's first grapheme: spaces, tabs, newlines, U+200B and U+00AD do
  not count. Where engines put a space at a break (hanging, collapsed, at
  the next line's start) then does not move the break.
- **A line's width** is the extent of its graphemes' boxes, trailing white
  space left out (and leading white space too, in `normal`). A taken soft
  hyphen's box counts. The start edge is the line's origin, so the width is
  the end edge: comparing it compares an edge, not a sum of widths. A space
  separator that hangs (U+1680, U+2000 to U+200A but U+2007, U+205F,
  U+3000) at the line's end is left out as white space is, the line ending
  where it starts: what comes before it, an item's padding included,
  counts. A padded fixture's lines are measured to their end edge from the
  paragraph's origin, so padding at a line's start counts too.

### text-layout's side

[`tl.d`][tl-d] prepares each fixture once with `prepare` in the same stack
(`PrepareOptions.whiteSpace`, `.wordBreak`; direction automatic, bidi
resolved) and calls `nextLine` from `Cursor.init` until it returns false,
recording each line's start (as visible code points before it) and
`LineRange.width`.

### The vote

Two votes per case, both in the oracle's terms:

- **The strict vote** is the [fractional-font tier][tier]'s rule. The
  breaks must be identical; each line's width is the median of three
  voters, each within 1 px of it, or the midpoint of two voters within 1 px
  of each other, the third dissenting. text-layout must break at the same
  positions and put every line's end within `[lo, hi]`. An engine votes
  only if it passes the tier's probe in every face the fixture is set in: a
  lone glyph, alone and as a run of four, must measure the face's own
  advance within 1/64 px. **WebKitGTK fails it** in every face but the emoji
  face: it snaps glyph advances to whole pixels (Latin `H` 12 px against
  11.856; Hebrew `ש` 11 against 11.684), as the oracle found for Ahem. It
  therefore votes only on `emoji-dense`, and Chromium and Firefox vote as a
  pair everywhere else. For the bitmap emoji face the probe asks only that
  advances do not round (below).
- **The breaks vote** ignores widths, and all three engines vote on where
  lines break: agreed, majority (two of three) or disputed. It keeps
  WebKit's voice on breaks, which its whole-pixel advances move only near a
  fit.

A disagreement gets a class from the characters around the two breaks
(dictionary script; CJK line-break tailoring; after `/`; after `-` before a
digit; after a maqaf; a line within 1 px of the width), and a few were
classified by hand in [`triage.jsonl`][triage] after reading the case.

## Summary

Per group: the cases, each vote's agreed/majority/disputed counts, and how
many of the cases with a golden text-layout matches. "Strict" is breaks and
widths; "breaks" is breaks alone.

| Group             | Cases | Strict A/M/D | text-layout = strict | Strict disagreements   | Breaks A/M/D | text-layout = breaks | Breaks disagreements                      |
| ----------------- | ----: | :----------: | -------------------: | ---------------------- | :----------: | -------------------: | ----------------------------------------- |
| English           |    30 |    0/26/4    |              26 / 26 |                        |   19/10/1    |              26 / 29 | solidus 2, hyphen-digit 1                 |
| Long words        |     6 |    0/6/0     |                6 / 6 |                        |    2/4/0     |                6 / 6 |                                           |
| URLs              |    12 |    0/1/11    |                1 / 1 |                        |    3/3/6     |                3 / 6 | solidus 3                                 |
| Soft hyphens      |    12 |    0/12/0    |              11 / 12 | fit-boundary 1         |    7/5/0     |              11 / 12 | fit-boundary 1                            |
| Zero-width spaces |    12 |    0/12/0    |              12 / 12 |                        |    10/2/0    |              12 / 12 |                                           |
| Chinese           |    24 |    0/0/24    |                    — |                        |    6/18/0    |              24 / 24 |                                           |
| CJK punctuation   |    24 |    0/0/24    |                    — |                        |    8/6/10    |              13 / 14 | cjk-tailoring 1                           |
| Japanese          |    30 |    0/0/30    |                    — |                        |    7/23/0    |              18 / 30 | cjk-tailoring 12                          |
| Arabic            |    24 |    0/24/0    |              24 / 24 |                        |    20/4/0    |              24 / 24 |                                           |
| Hebrew            |    18 |    0/14/4    |              14 / 14 |                        |    11/5/2    |              16 / 16 |                                           |
| Hindi             |    18 |    0/17/1    |              17 / 17 |                        |    15/2/1    |              17 / 17 |                                           |
| Thai              |    12 |    0/8/4     |                2 / 8 | dictionary 6           |    7/2/3     |                2 / 9 | dictionary 7                              |
| Lao and Khmer     |    12 |    0/8/4     |                5 / 8 | dictionary 3           |    8/4/0     |               5 / 12 | dictionary 7                              |
| Mixed direction   |    24 |    0/23/1    |              23 / 23 |                        |    20/4/0    |              23 / 24 | hyphen-digit 1                            |
| Emoji             |    18 |    6/6/6     |              11 / 12 | emoji-advance 1        |    13/5/0    |              18 / 18 |                                           |
| `pre-wrap`        |    18 |    0/18/0    |              18 / 18 |                        |    15/3/0    |              18 / 18 |                                           |
| Tabs              |    12 |    0/2/10    |                2 / 2 |                        |    6/4/2     |              10 / 10 |                                           |
| Padding           |    15 |    0/15/0    |              15 / 15 |                        |    11/4/0    |              15 / 15 |                                           |
| **All**           |   321 |  6/192/123   |        **187 / 198** | dictionary 9, 2 others |  188/108/25  |        **261 / 296** | dictionary 14, cjk-tailoring 13, 8 others |

`pre-wrap` has one strict golden more than before (`prewrap-cjk@140`, 18 of
18): a hanging U+3000 at a line's end no longer counts toward the browsers'
widths, and Chromium and Firefox then agree.

Before the fixes below, the same run scored 161 / 182 strict and 244 / 281
on breaks: `pre-wrap` 8 / 17 strict (9 lines counting their hanging spaces)
and 17 / 18 on breaks, Tabs 1 / 2 strict, CJK punctuation 12 / 14 on
breaks. The browsers' lines were identical in both runs.

By class, over both votes (a case can count in each):

| Class           | Expected?  | Cases (strict / breaks) | Fixtures                                                                      |
| --------------- | ---------- | ----------------------: | ----------------------------------------------------------------------------- |
| `dictionary`    | yes        |                  9 / 14 | `th-prose`, `th-latin`, `lo-prose`, `km-prose`                                |
| `cjk-tailoring` | yes        |                  0 / 13 | `ja-small-kana`, `ja-prose`, `ja-iteration-marks`, `ja-latin`, `cjk-punct-ja` |
| `solidus`       | no         |                   0 / 5 | `en-hyphens-slashes`, `url-en`, `url-zh`                                      |
| `hyphen-digit`  | no         |                   0 / 2 | `en-numbers`, `bidi-numbers`                                                  |
| `emoji-advance` | no         |                   1 / 0 | `emoji-prose`                                                                 |
| `fit-boundary`  | no (noise) |                   1 / 1 | `shy-en@480`                                                                  |

Fixed since the first run, each now matching every vote it has:

| Class                  | Cases (strict / breaks) | Fixtures                                             |
| ---------------------- | ----------------------: | ---------------------------------------------------- |
| `prewrap-hang`         |                   9 / 0 | `prewrap-spaces` (4 widths), `prewrap-trailing` (5)  |
| `space-separator-hang` |                   0 / 2 | `cjk-ideographic-space`, `prewrap-cjk`               |
| `tab-min-advance`      |                   1 / 0 | `tabs-inline`                                        |
| `padding-hang`         |                  11 / 6 | `padding-u3000`, `padding-u2009`, `padding-u3000-zh` |

The strict vote leaves every Chinese, Japanese and CJK punctuation case
disputed: Chromium and Firefox space CJK punctuation differently (below), so
their widths, and often their breaks, never agree within 1 px.

## Expected gaps

- **No dictionary breaking (Thai, Lao, Khmer).** UAX #14's LB1 resolves SA
  to AL, so text-layout breaks a run of Thai only at spaces, while every
  engine segments words with a dictionary. It loses 14 of the 21 cases with
  a breaks golden, every one where a Thai, Lao or Khmer run must wrap. The
  engines also disagree among themselves on Thai at narrow widths
  (`th-prose` at 90 to 210 px is disputed even for breaks): their
  dictionaries split words differently.
  With U+200B between words (`zwsp-th`) text-layout matches every case.
- **CJK `line-break: normal`.** UAX #14 untailored resolves CJ (small kana,
  `ー`) to NS, so no line may start with `ッ`, `ャ`, `ー`, `ぉ`. CSS's
  `line-break: normal` for CJK lets a line start with them
  ([CSS Text 3 §5.3][css-line-break]), and Chromium and WebKit do so in
  all 13 cases (`キャッ|シュ`, `ニャ|ー`, `フォ|ーマンス`, `コーヒ|ー`).
  Firefox is the dissent in each: its narrower punctuation (below) moves
  its breaks elsewhere. These are 12 of Japanese's 30 cases. Chinese has no
  CJ characters in the corpus and text-layout matches all 24 Chinese cases.

## Findings

Disagreements that are not the expected tailoring gaps:

1. **Fixed: `pre-wrap` trailing spaces counted toward the width**
   (`prewrap-spaces@90,140,210,320`, `prewrap-trailing@90…480`). Breaks
   matched in every case, but a line that wrapped after spaces reported
   their advance as well, up to the available width. All three engines hang
   them unconditionally at a wrap ([CSS Text 3 §4.1.3][css-hang]): the hang
   probe, `"abc"` and 3 (or 40) spaces right-aligned in 100 px before a wrap,
   leaves a gap of 0 px after the `c` in each, where text-layout left
   12.48 px (73.50 px). [`nextLine`][tl-layout] now reports a wrapped line's
   visible width, `pre-wrap` tabs too (Chromium hangs a tab there as well;
   Firefox counts it), and a wrapped line of spaces alone reports none.
   Before a forced break and at the paragraph's end the spaces still count
   while they fit (`hangWidth`): CSS hangs them only conditionally there,
   and a probe of Chromium and Firefox measures exactly that (3 spaces
   before a newline in 300 px leave 28.9 px after the `c`; 40 spaces in
   100 px fill the line), and both count them in max-content, so
   `naturalWidth` keeps them. `break-spaces`, which never hangs them, is
   not a mode text-layout has.
2. **Fixed: U+3000 at a line's end did not hang** (`cjk-ideographic-space@140`,
   `prewrap-cjk@140`). CSS hangs other space separators at a line's end
   ([CSS Text 3 §4.1.3][css-hang]); text-layout gave U+3000 the `text`
   segment kind, so it had to fit, and because UAX #14 forbids a break
   before it (BA), the ideograph before it moved to the next line too:
   `第五句|话　` against the browsers' `第五句话　|`. A space separator a
   line may break after (U+1680, U+2000 to U+200A but U+2007, U+205F,
   U+3000) is now a text segment of its own flagged `SegmentFlag.hangs`:
   it hangs at a wrap and, in `normal`, at the paragraph's end (Chromium;
   Firefox counts it there), and in `pre-wrap` counts while it fits before
   a forced break or at the end, as a `pre-wrap` space does (both engines).
   A paragraph's leading U+3000 still indents it. The 12 U+200A hair spaces
   in pretext's `en-gatsby-opening` corpus hang the same way.
3. **Fixed: no minimum tab advance** (`tabs-inline@4000`, 33 px short).
   [`Prepared.tabEnd`][tl-prepare] took "the first tab stop past `x`";
   after `ffffff`, 0.24 px short of the stop at 266.24 px, Chromium and
   Firefox both jump to the next. They part on how near is too near: CSS
   says 0.5ch ([CSS Text 3 §4.2][css-tab]), which Firefox takes, while
   Chromium and WebKit take half a space. A probe with an inline box before
   the tab puts Chromium's threshold between 2.0 and 2.5 px (its space
   4.45 px) and Firefox's between 5.0 and 5.5 px (its `0` 10.18 px); in the
   corpus, `Age` in `tabs-columns` ends 4.19 px short of a stop, between
   half a space (2.08 px) and 0.5ch (4.58 px), and Chromium and WebKit
   stop there where Firefox skips (the breaks vote at 90 and 140 px).
   `tabEnd` now skips a stop nearer than half a space of the first item's
   font (`Prepared.tabMinAdvance`), the majority: with 0.5ch it lost those
   two breaks cases.
4. **Fixed: a hanging separator's padding hung with it**
   (`padding-u3000`, `padding-u2009`, `padding-u3000-zh`, the fixtures added
   for it). Where an inline item opens with a space separator that hangs,
   text-layout let the item's padding hang with the separator when nothing
   followed it on the line, and charged it with what followed otherwise.
   All three engines count the padding toward the line it sits on and hang
   only the glyph, as CSS Text 3 §4.1.3 hangs glyphs and never box
   decorations: `Lorem ` then an item padded 40 px opening with U+3000 or
   U+2009 breaks before the item at 60 px in Chromium, Firefox and WebKit
   (the padding does not fit after `Lorem `), where the old rule kept
   `Lorem`, the padding and the separator on the first line; at 100 and
   140 px the first line is 92.5 px wide, the padding counted, where the
   old rule reported 48.3. After Chinese, where UAX #14 forbids a break
   before U+3000, the engines break before the ideograph instead:
   `第一句|话　` at 66 px. The page's padded-hang probe (`abc ` and an item
   padded 20 px opening with the separator, right-aligned in 100 px) puts
   the separator 0 px (Firefox, U+3000) or its own advance (Chromium,
   WebKit) inside the line's end, never 20 px past it: no engine hangs the
   padding. [`nextLine`][tl-layout] now asks the padding to fit like any
   content, breaking at the line's last opportunity when it does not, and
   `naturalWidth`, `lineRuns` and the optimal breaker count it alike. The
   15 cases match both votes. The old rule matched 4 of 15 strict and 9
   of 15 on breaks: its breaks differed at 36 and 60 px in both Latin
   fixtures and at 44 and 66 px in the Chinese one, and its widths at 100
   and 140 px (Latin) and 90 px (Chinese), where the padding ended a line.
5. **Colour-emoji advances** (`emoji-prose@4000`: 903.88 px against
   Chromium's 904.39 and Firefox's 904.97, over 12 emoji). Not fixed.
   text-layout advances Noto Color Emoji by its `hmtx` (2550/2048 em,
   19.922 px at 16 px), as HarfBuzz's own font functions do. The face's
   only `CBDT` strike is 109 ppem, and every glyph in it is 136 px wide
   with an advance of 136 (`bigGlyphMetrics`): scaled to 16 px, 19.963 px.
   Chromium takes that advance in 1/64 px (19.96875; a run of four
   79.859 px), Firefox rounds it to a whole pixel (20; 80 px), and WebKit
   rounds each cluster to a whole pixel (20 or 21). Each emoji is
   0.047 px narrower than in Chromium and 0.078 px narrower than in
   Firefox; the pair rule asks for 1 px of each, so a line of about 13
   emoji falls outside the window. Following one engine would trade one
   disagreement for the other, and taking the strike's advance needs
   `CBLC`/`CBDT` metrics `sparkles:font` does not parse; the probe does not
   require the `hmtx` advance for this face (no engine uses it), only that
   a run of four is four times one.
6. **Breaking after `/` and after `-` before a digit** (`solidus`:
   `en-hyphens-slashes@210,320`, `url-en@210,480`, `url-zh@320`;
   `hyphen-digit`: `en-numbers@140`, `bidi-numbers@480`). Here the breaks
   vote is Chromium and WebKit against Firefox, and text-layout sides with
   Firefox. Chromium and WebKit never break after a solidus before a letter
   (`and/or|input/output`, and a URL moves to its own line whole, `See|https…`),
   and they break after a hyphen before a digit (`2026-|12-11`). Untailored
   UAX #14 allows the first (nothing forbids SY ÷ AL) and forbids the
   second (LB21 `× HY`, LB25 `HY × NU`), which is what Firefox and text-layout
   do. Blink forked from WebKit, and the two still share this behaviour; it
   is a browser tailoring, not a text-layout fault, but it is the majority.
7. **One fit at the edge** (`shy-en@480`). The browsers fit
   `…remains un-` into 480 px (479.86 and 479.88 px wide); text-layout does
   not, and breaks before `un`. A line 0.14 px from the edge is the rounding
   the 1 px tolerance exists for, met at a break.

No other disagreement: Arabic (tashkeel, digits, mixed Latin), Hebrew
(niqqud; the maqaf, where Chromium and WebKit break after it and Firefox
does not, text-layout with the majority), Hindi conjuncts, mixed direction,
soft hyphens, zero-width spaces, long words and `keep-all` all match.

## Widths and bias

The [tier's bias check][tier] over the 839 lines of the cases text-layout
matches (strict vote, voters' edges not all integral): text-layout's mean
signed error against the golden is **−0.0233 px**; Chromium's is −0.0028 px
and Firefox's +0.0066 px against the pair's midpoint, so W = 0.0066 and the
bound is 0.0566 px. text-layout passes. Over every case whose breaks match,
the emoji finding included (840 lines), the mean is −0.0243 px; before the
first fixes it was +0.248 px, all of it from the `pre-wrap` and tab
findings.

In the groups the strict vote cannot settle, text-layout's widths still
line up with one engine each:

| Group           | Lines within 1 px of Chromium (breaks equal) | Of Firefox | Of WebKit |
| --------------- | -------------------------------------------: | ---------: | --------: |
| Chinese         |                        106 / 106 (≤ 0.09 px) |     0 / 11 |  92 / 106 |
| CJK punctuation |                                      22 / 32 |     2 / 18 |   89 / 89 |
| Japanese        |                                      59 / 63 |     0 / 12 |   55 / 63 |
| Emoji           |                                      66 / 66 |    45 / 54 |   46 / 61 |

text-layout sets CJK punctuation full-width, as WebKitGTK does. Chromium
trims the space between adjacent punctuation (`。「`: 8 px of 16), the
default `text-spacing-trim` of CSS Text 4; Firefox sets `，` and `。` at
half an em even mid-sentence, and its kana narrower still
(`で` 14.62 px, `る` 14.33 px in its probe). In Japanese, text-layout's
remaining gap to Chromium is kerning: it shapes each segment alone, and
between ideographs and kana every grapheme is a segment, so a pair Noto
Sans CJK JP kerns (`で` before `あ`, −0.16 px in Chromium) is not kerned.
`TextEngine.width`, which shapes the whole sample in one call, gives
191.84 px for the JP probe where `prepare` gives 192.

## The browsers among themselves

- **WebKitGTK rounds glyph advances to whole pixels** at 16 px in every
  outline face (the probe), so it does not vote on widths; its breaks equal
  the strict golden's in 142 of the 176 cases it could not vote on.
- **Chromium and WebKit tailor `/` and `-`** the same way (finding 5); Firefox
  follows UAX #14.
- **CJK punctuation spacing** differs three ways (above), which is why no
  CJK case has a strict golden.
- **Tabs:** Firefox places stops at multiples of 33.33 px (its 1/60 px space
  of 4.1667 px times eight) where Chromium and text-layout use 33.28 px, and
  it wraps a lone tab onto a line of its own in `tabs-inline@90`; ten of the
  twelve tab cases have no strict golden. A tab skips a stop nearer than
  0.5ch in Firefox and nearer than half a space in Chromium and WebKit
  (finding 3); at a wrap Chromium hangs a `pre-wrap` tab and Firefox counts
  it.
- **Hanging at the paragraph's end:** in `normal`, Chromium hangs a final
  U+3000 and Firefox counts it; in `pre-wrap` both count trailing spaces
  and U+3000 there while they fit.
- **The maqaf:** Chromium and WebKit break after it, Firefox does not.
- **U+3000 at a wrap:** Chromium and Firefox hang it; WebKit counts it, so
  a line that fits only with it hanging breaks earlier in WebKit
  (`padding-u3000@100`, `padding-u3000-zh@44,66,90`, the four breaks cases
  where the padding fixtures' vote is a majority). In the padded-hang probe,
  where the separator fits, Firefox draws U+3000 0 px wide at the line's end
  and Chromium and WebKit draw it whole. All three count the padding before
  it. A wider sweep of the padded fixtures (every 4 px from 40 to 240 px)
  found Chromium alone keeping `Lorem `, the padding and U+3000 on one
  overflowing line at 52 px, where `Lorem ` with its space is 52.5 px, and
  breaking after U+3000 at a few exact fits (`padding-u3000-zh@72, 120`);
  Firefox and WebKit break before the item there, as text-layout does.

## What would match the vote

In order of how many cases each would recover:

1. **Dictionary segmentation for SA scripts** (14 cases): word boundaries
   for Thai, Lao, Khmer (and Myanmar) runs, from ICU's dictionaries or a
   compact word list, fed to the line breaker as break opportunities. Even
   then the engines disagree at narrow widths.
2. **CSS `line-break: normal` for CJK** (13 cases): resolve CJ to ID rather
   than NS (a `strict`/`normal`/`loose` option, `normal` by default) so a
   line may start with small kana and `ー`.
3. **Blink/WebKit's `/` and `-` tailoring** (7 cases): only if the goal is
   the majority; Firefox and UAX #14 side with text-layout as it is.
4. **Emoji advances from the bitmap strike** (1 case; long emoji runs):
   scale `CBDT` strike metrics as the engines do. Chromium and Firefox still
   differ (19.97 against 20 px).

The first run's list also held hanging `pre-wrap` trailing spaces, hanging
U+3000 and the minimum tab advance; all three are done
([Findings](#findings) 1 to 3), as is counting a hanging separator's
padding (finding 4).

CJK punctuation trimming (`text-spacing-trim`) is not on the list: no
majority asks for it.

## With language data

Text-layout has since gained items 1 and 2 as
[inputs a caller hands in](../../libs/text-layout/how-to/use-language-data.md).
The tables above are of paragraphs that name none, which still break the same.
Laid out again as browsers tailor them, with ICU 78.3's four word lists and
`LineBreak.normal`, against the same recorded browser lines, the matches are:

| Group             | Strict, without | Strict, with | Breaks, without | Breaks, with |
| ----------------- | --------------: | -----------: | --------------: | -----------: |
| Thai              |           2 / 8 |        8 / 8 |           2 / 9 |        9 / 9 |
| Lao and Khmer     |           5 / 8 |        8 / 8 |          5 / 12 |      12 / 12 |
| Japanese          |               — |            — |         18 / 30 |      30 / 30 |
| CJK punctuation   |               — |            — |         13 / 14 |      13 / 14 |
| Every other group |       180 / 182 |    180 / 182 |       223 / 231 |    223 / 231 |
| **All**           |       187 / 198 |    196 / 198 |       261 / 296 |    287 / 296 |

The other groups' cases are as they were. The nine left in the breaks vote are
the browsers' `/` and `-` rules (7), a rounding at a fit (1) and one CJK
punctuation case.

To repeat it, run the tool's `fonts`, `tailored` and `vote` in the development
shell, which needs no browser. They overwrite `results/`, whose committed files
are the run without language data.

## Reproducing

From the repository root on Linux, in the `ui-research` dev shell, which
carries the three engines and `$SPARKLES_FONTS_PATH`:

```bash
nix develop .#ui-research -c bash -c '
  cd docs/research/text-layout/experiments/browser-oracle/tool &&
  dub build -b checked && ./build/text-layout-browser-oracle all'
```

`all` runs `fonts` (copies and extracts the ten faces into `build/fonts/`
with their digests), `browsers` (one run per engine, about 1, 3 and 9 s),
`layout` (text-layout's lines) and `vote` (writes
[`goldens.jsonl`][results] and `comparison.jsonl`, prints the tables above
and the findings). Each takes its own command too; `browsers firefox` runs
one engine. `TLO_DEBUG=<fixture,…>` adds every grapheme's box and line to
those fixtures' records. Two runs of all three engines and of text-layout
gave identical lines.

The records: `results/raw/<engine>.jsonl` is a header (engine, version,
user agent, the fonts' digests, the probe) and one case a line;
`goldens.jsonl` holds both votes per case with every engine's breaks and
widths; `comparison.jsonl` holds text-layout's lines and both verdicts, with
the first differing break and the text around it (`|` at the vote's break,
`^` at text-layout's).

## Status

Complete for the corpus above, run on December 11, 2026, run again the
same day after findings 1 to 3 were fixed (the browsers' lines identical,
text-layout's as above), and again with the padded fixtures after finding 4
was fixed. Not covered: `word-break: break-all`,
`line-break: strict`/`loose`/`anywhere`, inline items (`prepareInline`)
beyond the padded fixtures, letter spacing, justification and the optimal
breaker, sizes other than 16 px, vertical text, and Korean and Myanmar.

## Sources

- [`layout.d`][tl-layout], [`prepare.d`][tl-prepare]: `nextLine`,
  `hangWidth`, `Prepared.tabEnd`, `Prepared.tabMinAdvance`, `SegmentKind`,
  `SegmentFlag.hangs`.
- [A CSS Grid oracle][oracle] and its goldens' [schema][oracle-schema],
  which defines the vote and the fractional-font tier.
- [CSS Text Module Level 3][css-text]: white space processing, tab size,
  `line-break`.
- [UAX #14: Unicode Line Breaking Algorithm][uax14].
- The [pretext comparison](./comparison.md), whose feature matrix lists the
  dictionary and tailoring gaps.

<!-- References -->

[tl-layout]: ../../../libs/text-layout/src/sparkles/text_layout/layout.d
[tl-prepare]: ../../../libs/text-layout/src/sparkles/text_layout/prepare.d
[oracle]: ../ui-layout/css-grid-oracle.md
[oracle-vote]: ../ui-layout/css-grid-oracle.md#_5-4-multi-engine-agreement-policy
[oracle-schema]: ../ui-authoring/experiments/ui-q9-iter/fixtures/oracle/SCHEMA.md
[tier]: ../ui-authoring/experiments/ui-q9-iter/fixtures/oracle/SCHEMA.md#the-fractional-font-tier
[fixtures]: ./experiments/browser-oracle/fixtures.jsonl
[triage]: ./experiments/browser-oracle/triage.jsonl
[tool]: ./experiments/browser-oracle/tool/source/app.d
[results]: ./experiments/browser-oracle/results/goldens.jsonl
[app-d]: ./experiments/browser-oracle/tool/source/app.d
[page-d]: ./experiments/browser-oracle/tool/source/tlo/page.d
[tl-d]: ./experiments/browser-oracle/tool/source/tlo/tl.d
[fonts-d]: ./experiments/browser-oracle/tool/source/tlo/fonts.d
[harness-d]: ../ui-layout/experiments/css-grid-oracle/tool/source/oracle/harness.d
[css-text]: https://www.w3.org/TR/css-text-3/
[css-hang]: https://www.w3.org/TR/css-text-3/#white-space-phase-2
[css-tab]: https://www.w3.org/TR/css-text-3/#tab-size-property
[css-line-break]: https://www.w3.org/TR/css-text-3/#line-break-property
[uax14]: https://www.unicode.org/reports/tr14/

---
status: draft
owner: sparkles:paged
reviewed: 2026-12-30
---

# `sparkles:paged` — Specification

## Abstract

`sparkles:paged` turns a parsed Markdown document into pages and writes them as PDF.
It sets headings, paragraphs, lists, quotes, code and tables with
`sparkles:text-layout`, decides where one page ends and the next begins, and hands
the result to `sparkles:pdf`. The page policy is here and nowhere else: how few lines
of a paragraph may stand alone, what may not be separated, and what is shown again on
the next page. `hue export` is its command.

## Introduction

Markdown has blocks but no pages. Between the two lie the questions a typesetter
answers: a heading must not end a page, a paragraph should not leave one line behind,
a long table needs its head on every page. [`sparkles:text-layout`](../text-layout/SPEC.md)
deliberately leaves those to its host, offering paragraphs as lines that can be cut
anywhere. This library is such a host.

It works in three steps. Blocks become _items_: a row of set text with the space,
tint and rules around it, and a statement of where it may be parted. Items are then
placed on pages by arithmetic alone. Only then is anything drawn, so the first page
can say how many there are.

[`sparkles:syntax`](../syntax/) owns the Markdown model, and
[`sparkles:pdf`](../pdf/SPEC.md) the file.

## 1. Setting

- **PG-1: Blocks.** Headings, paragraphs, ordered, unordered and task lists, block
  quotes and callouts, fenced and indented code, tables, code groups and thematic
  breaks are set. Emphasis, strong text, strikethrough, code spans, links and hard
  breaks keep their meaning inside them, and a character reference (`&nbsp;`) shows as
  its character. A code span's tint takes room of its own and reaches no neighbor.
- **PG-2: Filling.** Paragraphs are broken by the optimal breaker and justified unless
  the caller declines. Where it finds no way, or a word is wider than the line, the
  paragraph is filled line by line instead and the word broken. A line under 80% full
  stays ragged. A paragraph read from the right starts at the right edge.
- **PG-3: Code.** White space is kept, tabs stop at every fourth column, long lines
  wrap. Terminal escapes and control characters are removed. Colors come from the
  caller.
- **PG-4: Tables.** Columns take their natural width if all fit; otherwise none is
  narrower than its longest word while the page allows, and the rest is shared by
  need. Column alignment is kept.
- **PG-5: Fonts.** The caller supplies font files; the library looks for none. A style
  with no file is taken from the text file's own axes, or shown upright and regular.
  A named font that cannot be read or embedded is an error naming it. A fallback that
  cannot is passed over and counted. Given an icon font, callouts and tasks show its
  icons, which copy as nothing and as `[x]` or `[ ]`; without one, tasks show that text.

## 2. Paging

- **PG-6: Every line once.** Each line is on exactly one page, in order, inside the
  text area, whatever the document or page size. Only a line taller than the page may
  leave it.
- **PG-7: Widows and orphans.** A page break inside a paragraph leaves at least
  `orphans` lines before it and `widows` after it, two each by default. A paragraph
  that cannot be parted so moves whole.
- **PG-8: Kept together.** A heading, a callout's title, a code block's label and a
  table's head are on the page of what follows. A code block leaves two lines at least
  on either side of a break. A table's row is parted only when no page holds it.
- **PG-9: Repeated heads.** A table's head stands again on each page the table
  continues on.
- **PG-10: Page numbers.** Each page shows its number and the total, unless declined.

## 3. Handoff

- **PG-11: Reading order.** Text goes into the file in the document's order, a list's
  marker before its entry, and words of a right-to-left line in the order they are
  read.
- **PG-12: Links.** Links with an `http`, `https` or `mailto` scheme are links in the
  file. Others are plain text: a relative path means nothing where the file goes.
- **PG-13: Report.** What was not shown is counted for the caller: images, blocks of
  raw HTML, characters drawn as boxes, and fallback fonts passed over.
- **PG-14: Determinism.** The same document, fonts and options give the same bytes.

## 4. Not supported

- Images show as their description, and raw HTML is left out; both are counted.
- Nothing is hyphenated but at a document's own soft hyphens.
- There are no footnotes, floats, columns, running headers, or table of contents
  pages. The outline is written.
- Widows are avoided by moving lines, never by asking `alternatives` for a paragraph
  one line longer or shorter, though text-layout offers it. Pages may so end a line or
  two short.
- Pages of one document share one size.

## 5. Evidence

| Requirement | Status   | Evidence                                                                                                        |
| ----------- | -------- | --------------------------------------------------------------------------------------------------------------- |
| PG-1        | verified | `paged.documents.everyBlock` reads each back through poppler; `paged.documents.codeSpanRoom`                    |
| PG-2        | partial  | `paged.documents.narrowAndEmpty`, `paged.documents.rightToLeft`; evenness of justified lines was judged by eye  |
| PG-3        | partial  | `paged.blocks.visible`, `paged.documents.everyBlock`; tab stops were judged by eye                              |
| PG-4        | verified | `paged.blocks.columnWidths`, `paged.documents.narrowAndEmpty`                                                   |
| PG-5        | partial  | `paged.documents.narrowAndEmpty`, `paged.documents.icons`; `skippedFonts` has no test                           |
| PG-6        | verified | `paged.exporter.paginate.everyLineOnce` over 300 random documents                                               |
| PG-7        | verified | `paged.policy.exhaustive`, `paged.exporter.paginate.widowsAndOrphans`                                           |
| PG-8        | partial  | `paged.exporter.paginate.keepWithNext`, `paged.documents.pagesBreakWell`; a parted code block was judged by eye |
| PG-9        | verified | `paged.exporter.paginate.tables`, `paged.documents.pagesBreakWell`                                              |
| PG-10       | verified | `paged.documents.pagesBreakWell`                                                                                |
| PG-11       | partial  | `paged.documents.everyBlock` in poppler's raw order; other readers order text their own way                     |
| PG-12       | partial  | `pdf.document.shapesAndLinks` for the file's part                                                               |
| PG-13       | partial  | `paged.documents.everyBlock`, but for `skippedFonts`                                                            |
| PG-14       | partial  | `paged.documents.everyBlock`, within one process                                                                |

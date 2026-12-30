---
status: draft
owner: sparkles:pdf
reviewed: 2026-12-30
---

# `sparkles:pdf` — Specification

## Abstract

`sparkles:pdf` writes PDF files whose pages hold positioned text, rectangles and
links. Text arrives already shaped, as clusters of glyphs with the characters each
stands for, and leaves as drawings embedded in the file, so a page looks the same
wherever it is opened and its text can be searched and copied in any script. The
same input always gives the same bytes. The library shapes no text, breaks no lines
and knows nothing of pages' contents.

## Introduction

A document exporter has two hard parts: deciding where everything goes, and writing
a file that keeps what was decided. This library is the second.
[`sparkles:text-layout`](../text-layout/SPEC.md) gives it clusters,
[`sparkles:font`](../font/SPEC.md) gives it outlines, and
[`sparkles:paged`](../paged/SPEC.md) is its first user.

The usual way to embed a font is to subset its file, which for TrueType, CFF and
variable faces is three subsetters. Instead each face is written as Type 3 fonts:
fonts whose characters are small drawings. A drawing comes from the same outline
reader that every other consumer of `sparkles:font` uses, at the instance the caller
chose, whatever the file's format. The price is that viewers apply no hinting and
that some name such fonts poorly in their font lists.

A character of such a font is a whole cluster, not a glyph. A ligature, a base with
its marks, or a reordered Indic syllable is then one character with one Unicode
text, which is exactly the unit a reader selects.

## 1. The file

- **PDF-1: Structure.** The writer must produce PDF 1.7 with a cross-reference
  table, one page tree, and streams compressed with Flate unless the caller declines.
- **PDF-2: Determinism.** Equal calls must give equal bytes. The file must hold no
  date, host or path. Its `/ID` is derived from its contents.
- **PDF-3: Coordinates.** Positions are points (1/72 inch) from the page's top left
  corner, downwards. A number that is not finite is refused, never written.

## 2. Text

- **PDF-4: Clusters.** One call shows one cluster: its glyphs, their places relative
  to its origin, its advance, its size and its color. The same cluster drawn again
  must reuse the character already written.
- **PDF-5: Text recovered.** Every cluster must map to its characters through
  `ToUnicode`, so extraction gives back the caller's text and not glyph names.
  Clusters are written in the order given: order is the caller's.
- **PDF-6: Glyphs in color.** A glyph with color layers (`COLR` version 0) or a
  bitmap (`CBDT`, `sbix`) must show in its own colors, whatever the text's, and stay
  text like any other. One whose only form is another (`COLR` version 1, `SVG `) must
  show as a hollow box as wide as its advance, keep its text, and be counted in
  `boxedClusters`.
- **PDF-7: Permission.** A face whose `OS/2` table restricts embedding, forbids
  subsetting or allows only bitmaps must be refused with `embeddingRestricted`. A face
  with no such table is taken as unrestricted.

## 3. Around the text

- **PDF-8: Outline.** Headings become the document's outline, nested by level even
  where levels are skipped.
- **PDF-9: Links.** A link is an area of a page and a URI. Bytes a URI cannot hold are
  percent-encoded.
- **PDF-10: Information.** Title, author and language are written when given.

## 4. Not supported

These are absent, not partial: tagged structure (so no PDF/UA, and a screen reader
gets text in page order without roles), PDF/A conformance, images other than glyphs, transparent shapes,
links within the document, encryption, forms, reading or changing existing files, and
color spaces other than device RGB. A document is held in memory until it is
finished.

## 5. Evidence

Poppler reads the files back: an implementation that shares nothing with this one.
Its tests skip where its tools are not on the path; the CI shell has them.

| Requirement | Status   | Evidence                                                                               |
| ----------- | -------- | -------------------------------------------------------------------------------------- |
| PDF-1       | partial  | `pdf.objects.ObjectWriter`, `pdf.poppler.extractsText`; no conformance checker has run |
| PDF-2       | partial  | `paged.documents.everyBlock` compares two exports in one process; not two machines     |
| PDF-3       | verified | `pdf.objects.putNumber`, `pdf.document.refusals`, `pdf.poppler.draws`                  |
| PDF-4       | verified | `pdf.poppler.manyCharacters`, `pdf.poppler.draws`                                      |
| PDF-5       | verified | `pdf.poppler.extractsText`, `pdf.poppler.manyCharacters`                               |
| PDF-6       | partial  | `pdf.poppler.colourGlyphs`, `pdf.poppler.picturesAreBoxes`; no font with layers tried  |
| PDF-7       | verified | `pdf.fonts.mayEmbed`                                                                   |
| PDF-8       | partial  | `pdf.document.shapesAndLinks` checks the objects; no viewer's outline was read         |
| PDF-9       | partial  | `pdf.document.shapesAndLinks` checks the objects; no viewer followed a link            |
| PDF-10      | partial  | `pdf.objects.putTextString` checks the encoding of strings                             |

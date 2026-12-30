# sparkles:pdf

Writes PDF files: pages of positioned text, rectangles and links, with an outline.
Any OpenType face works, at any point of its axes, and the text can be searched and
copied in any script. The same calls give the same bytes.

It shapes nothing and breaks no lines. To turn Markdown into a PDF, use
[`sparkles:paged`](../paged/index.md) or `hue export`.

```d
import sparkles.pdf;

ubyte[] hello(const(ubyte)[] fontFile) @system
{
    auto document = Document(DocumentOptions(title: "Hello"));
    const font = document.addFont(fontFile).value;
    cast(void) document.addPage(595.28, 841.89); // A4, in points

    // One cluster: its glyphs, and the characters they stand for.
    TextCluster h = {font: font, size: 24, x: 72, y: 96, advance: 17, text: "H"};
    h.glyphs = [ClusterGlyph(43)]; // the glyph's index in this font
    cast(void) document.text(h, Color(0, 0, 0));
    return document.finish;
}
```

## Things to know

- **Positions** are in points from the page's top left corner, downwards; a cluster's
  is its origin on the baseline. Glyph offsets within it are in ems.
- **Clusters come from a shaper.** `lineClusters` in
  [`sparkles:text-layout`](../text-layout/index.md) gives a line's, with text and
  places.
- **Licences.** `addFont` refuses a face whose own table forbids embedding
  (`embeddingRestricted`). `mayEmbed` asks beforehand.
- **Color emoji** show in their colors, from a font's bitmaps or color layers. Those a
  font has only as `COLR` version 1 or SVG show as a box; their text is kept.
  `boxedClusters` says how many.

What the format could do and this does not, tagging and images among them, is listed
in the [specification](../../specs/pdf/SPEC.md#_4-not-supported).

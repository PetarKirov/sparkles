/**
Writes PDF files: pages of positioned text, rectangles and links, an outline,
and text that can be searched and copied in any script.

$(REF Document, sparkles,pdf,document) is the interface. The library shapes
nothing and breaks no lines; `sparkles:paged` sets Markdown on pages with it.
Design and limits: `docs/specs/pdf/`.
*/
module sparkles.pdf;

public import sparkles.pdf.document;
public import sparkles.pdf.errors;
public import sparkles.pdf.fonts : ClusterGlyph, FontId, mayEmbed;

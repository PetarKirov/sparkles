/**
Sets a Markdown document on pages and writes it as PDF.

$(REF exportPdf, sparkles,paged,exporter) takes the parsed document
($(REF MdDoc, sparkles,syntax,md,model)), the font files to set it in and the
page's shape. Paragraphs are set by `sparkles:text-layout`, pages written by
`sparkles:pdf`; this package decides what goes where. Design and limits:
`docs/specs/paged/`.
*/
module sparkles.paged;

public import sparkles.paged.exporter;
public import sparkles.paged.options;

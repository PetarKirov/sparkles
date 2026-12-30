/**
Pixel paragraph layout: prepare a paragraph once — Unicode analysis, line
break opportunities, font fallback, bidi levels and shaped widths — then lay
it out at any width by arithmetic alone.

The pipeline:
$(OL
    $(LI A $(REF TextEngine, sparkles,text_layout,font) owns faces (opened
    from font bytes at any variable-font instance) and their measured-width
    caches.)
    $(LI $(REF prepare, sparkles,text_layout,prepare) /
    $(REF prepareInline, sparkles,text_layout,prepare) fill a caller-owned
    $(REF Prepared, sparkles,text_layout,prepare).)
    $(LI $(REF nextLine, sparkles,text_layout,layout) and its wrappers
    (`layout`, `lineStats`, `walkLines`, `naturalWidth`, `lineText`) break
    lines at fixed or varying widths.)
    $(LI $(REF OptimalBreaker, sparkles,text_layout,justify) breaks a
    paragraph by Knuth and Plass's total-fit algorithm instead.)
    $(LI $(REF lineRuns, sparkles,text_layout,paint) yields a line's runs in
    visual order, justified if asked, for a painter.)
    $(LI $(REF ParagraphGlyphs, sparkles,text_layout,glyphs) keeps the glyphs
    preparation measured with, and $(REF placedGlyphs, sparkles,text_layout,glyphs)
    places a run's, so a painter shapes nothing.)
    $(LI $(REF caretClusters, sparkles,text_layout,interaction) says where each
    cluster of a line is, for hit tests, carets and selections.)
    $(LI For pages: $(REF OptimalBreaker.alternatives, sparkles,text_layout,justify)
    ranks a paragraph's other settings, $(REF Composition, sparkles,text_layout,fragments)
    commits lines and cuts them into fragments,
    $(REF settle, sparkles,text_layout,feedback) settles lines whose room depends
    on them, and $(REF lineClusters, sparkles,text_layout,clusters) reports a
    line with the text each glyph shows.)
)

Language data are the caller's: `TextEngine.openHyphenation` and
`openWordList` open what `sparkles.text_layout.language_compiler` (imported on
its own) compiles ahead of time, and `PrepareOptions` names it. Without any,
lines break by the untailored UAX #14.

Everything is `nothrow @nogc`; failures are `LayoutResult`s.
Design: `docs/specs/text-layout/`.
*/
module sparkles.text_layout;

public import sparkles.text_layout.alternatives;
public import sparkles.text_layout.clusters;
public import sparkles.text_layout.errors;
public import sparkles.text_layout.feedback;
public import sparkles.text_layout.font;
public import sparkles.text_layout.fragments;
public import sparkles.text_layout.glyphs;
public import sparkles.text_layout.interaction;
public import sparkles.text_layout.hyphenate;
public import sparkles.text_layout.justify;
public import sparkles.text_layout.layout;
public import sparkles.text_layout.paint;
public import sparkles.text_layout.prepare;
public import sparkles.text_layout.tailoring;
public import sparkles.text_layout.word_list;

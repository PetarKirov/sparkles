/**
Text set in lines and drawn: styled runs in, a paragraph text-layout breaks,
clusters on a page out.
*/
module sparkles.paged.setting;

import std.algorithm.mutation : SwapStrategy;
import std.algorithm.sorting : sort;

import sparkles.paged.fonts : Faces, Style;
import sparkles.paged.options;
import sparkles.pdf : ClusterGlyph, Color, Document, FontId, TextCluster;
import sparkles.text_layout;

/// A piece of text in one style.
struct Run
{
    const(char)[] text;
    uint style; /// `Style` bits
    float size = 0; /// points per em
    Color color;
    bool strike;
    bool shaded;  /// a code span: a tint behind it
    string link;  /// where it leads, if a document can say
    /// For an icon, what a reader copies in its place.
    string said;
}

/// Where a line's text goes in its width.
enum Align : ubyte
{
    start,
    center,
    end,
    justify, /// fill it, but for a paragraph's last line
}

/// What sets text: the engine, its faces, and the breaker's storage.
struct Setter
{
    TextEngine* engine;
    Faces faces;
    OptimalBreaker breaker;

    @disable this(this);
}

/// A paragraph with its lines.
final class SetText
{
    private Prepared prepared_;
    private ParagraphGlyphs glyphs_;
    private Composition lines_;
    private Run[] runs_;
    private float width_ = 0;
    private float rise_ = 0; // a line's top to its baseline
    private Align align_;
    private bool verbatim_;
    float lineHeight = 0;

    /// Prepares `runs`; `verbatim` keeps white space as written, for code.
    static PagedResult!SetText prepare(ref Setter setter, Run[] runs, float lineHeight, bool verbatim = false)
    {
        auto t = new SetText;
        t.lineHeight = lineHeight;
        t.runs_ = runs;
        t.verbatim_ = verbatim;
        InlineItem[] items;
        foreach (ref r; runs)
            items ~= InlineItem.of(r.text, Font(setter.faces.of(r.style), r.size), false, r.shaded ? 2 * padding(r) : 0);
        PrepareOptions options = {whiteSpace: verbatim ? WhiteSpace.preWrap : WhiteSpace.normal, tabSize: 4};
        if (t.glyphs_.prepareInline(*setter.engine, t.prepared_, items, options).hasError)
            return pagedErr!SetText(PagedErrorKind.notSet);
        if (runs.length)
        {
            const font = Font(setter.faces.of(runs[0].style), runs[0].size);
            t.rise_ = baseline(setter.engine.ascent(font), setter.engine.descent(font), lineHeight);
        }
        return pagedOk(t);
    }

    /// Breaks it into lines `width` wide.
    void fill(ref Setter setter, float width, Align alignment)
    {
        width_ = width;
        align_ = alignment;
        if (alignment == Align.justify)
        {
            const lines = setter.breaker.breakLines(prepared_, width);
            // A word too wide for a line is broken by filling, never by the
            // breaker, which would run it into the margin.
            bool fits = lines.hasValue;
            if (fits)
                foreach (ref const l; lines.value)
                    fits &= !l.overfull;
            if (fits && lines_.take(prepared_, lines.value, lineHeight).hasValue)
                return;
        }
        const float[1] widths = [width > 0 ? width : 0];
        const filled = lines_.fill(prepared_, widths[], lineHeight);
        assert(filled.hasValue, "a finite width fills");
    }

    /// Lines, at least one: an empty paragraph is as tall as a line.
    uint lineCount() const => lines_.lines.length ? cast(uint) lines_.lines.length : 1;

    /// Its width unbroken, and the widest part no line can break.
    float natural() const => naturalWidth(prepared_);
    /// ditto
    float narrowest() const => prepared_.minContent;

    /// The width of its longest line.
    float widest() const
    {
        float w = 0;
        foreach (ref const l; lines_.lines)
            w = l.width > w ? l.width : w;
        return w;
    }

    /// Draws `count` lines from line `from`, the first one's top left corner
    /// at `(x, y)`.
    void draw(ref Document document, ref Setter setter, uint from, uint count, float x, float y)
    {
        const all = lines_.lines;
        foreach (i; from .. from + count)
        {
            if (i >= all.length)
                break;
            drawLine(document, setter, all[i], x, y + (i - from) * lineHeight);
        }
    }

    private void drawLine(ref Document document, ref Setter setter, in LineRange line, float left, float top)
    {
        PaintOptions paint;
        // A line far from full would be all gaps: it stays ragged.
        if (align_ == Align.justify && line.width > width_ * 0.8f)
            paint.justify = width_;
        if (align_ == Align.end)
            left += width_ - line.width;
        else if (align_ == Align.center)
            left += (width_ - line.width) / 2;
        const base = top + rise_;

        // Behind the text: tints. How far each run reaches on this line,
        // in pieces, for bidi may part one.
        static struct Reach { size_t run; float from, to; }
        Reach[] reaches;
        lineClusters!((in LineCluster c) {
            if (reaches.length && reaches[$ - 1].run == c.item)
                reaches[$ - 1].to = c.x + c.width;
            else
                reaches ~= Reach(c.item, c.x, c.x + c.width);
        })(prepared_, glyphs_, line, paint);
        // Text read from the right starts there; code keeps to the left.
        if (!verbatim_ && prepared_.baseLevel % 2 && (align_ == Align.start || align_ == Align.justify))
        {
            float drawn = 0;
            foreach (r; reaches)
                drawn = r.to > drawn ? r.to : drawn;
            left += width_ > drawn ? width_ - drawn : 0;
        }
        foreach (r; reaches)
            if (runs_[r.run].shaded)
            {
                const pad = padding(runs_[r.run]);
                cast(void) document.rectangle(left + r.from - pad, base - runs_[r.run].size * 0.92f,
                    r.to - r.from + 2 * pad, runs_[r.run].size * 1.2f, codeTint);
            }

        // Words, each its clusters from left to right.
        static struct Word { uint source; ubyte level; size_t from, to; }
        Word[] words;
        TextCluster[] clusters;
        Color[] colors;
        bool rtl;
        lineClusters!((in LineCluster c) {
            const run = &runs_[c.item];
            ClusterGlyph[] placed;
            foreach (g; c.glyphs)
                placed ~= ClusterGlyph(g.glyph, (g.x - c.x) / c.size, g.y / c.size);
            // A space is in no face: it goes in its run's own. A hyphen the
            // break put in is a soft one, which a reader's copy leaves out.
            const face = c.face.valid ? c.face : setter.faces.of(run.style).primary;
            TextCluster t = {font: setter.faces.written[face], size: run.size, x: left + c.x, y: base,
                advance: c.width, glyphs: placed};
            t.text = run.style & Style.icon ? run.said : c.synthetic ? "\u00AD" : c.face.valid ? c.text : " ";
            const space = !c.face.valid;
            if (!space && words.length && words[$ - 1].to == clusters.length && words[$ - 1].level == c.level
                && clusters.length && clusters[$ - 1].glyphs.length)
            {
                ++words[$ - 1].to;
                if (c.sourceStart < words[$ - 1].source)
                    words[$ - 1].source = c.sourceStart;
            }
            else
                words ~= Word(c.sourceStart, c.level, clusters.length, clusters.length + 1);
            clusters ~= t;
            colors ~= run.color;
            rtl |= (c.level & 1) != 0;
        })(prepared_, glyphs_, line, paint);
        // Words go into the file in reading order, which readers that copy in
        // the file's order follow; letters stay left to right, as those expect.
        if (rtl)
            words.sort!((a, b) => a.source < b.source, SwapStrategy.stable);
        foreach (w; words)
            foreach (i; w.from .. w.to)
            {
                const shown = document.text(clusters[i], colors[i]);
                assert(shown.hasValue, "text-layout places finite glyphs");
            }

        foreach (r; reaches)
        {
            const run = &runs_[r.run];
            if (run.strike)
                cast(void) document.rectangle(left + r.from, base - run.size * 0.3f, r.to - r.from, run.size * 0.055f, run.color);
            if (run.link.length)
                cast(void) document.link(left + r.from, top, r.to - r.from, lineHeight, run.link);
        }
    }
}

// How far a code span's tint reaches past its text: room the line keeps.
private float padding(in Run run) @safe pure nothrow @nogc => run.size * 0.25f;

/// The tint behind code.
enum codeTint = Color(241, 243, 245);

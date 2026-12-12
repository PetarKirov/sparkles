# Prepare a paragraph and lay it out

Add `sparkles:text-layout` as a DUB dependency. A `TextEngine` owns faces;
open them from font bytes you keep alive, one face per instance of a variable
font:

```d
import std.file : read;
import sparkles.font.errors : Tag;
import sparkles.font.instance : UserCoordinate;
import sparkles.text_layout;

auto engine = new TextEngine;
auto sans = cast(const(ubyte)[]) read("NotoSans.ttf");
auto arabic = cast(const(ubyte)[]) read("NotoSansArabic.ttf");
UserCoordinate[1] semibold = [UserCoordinate(Tag("wght"), 600 << 16)];

const body = engine.openFace(sans).value;
const heading = engine.openFace(sans, 0, semibold[]).value;
const fallback = engine.openFace(arabic).value;
const font = Font(FontStack(body, fallback), 16); // 16 px, Arabic falls back
```

Prepare once. The `Prepared` value is yours; prepare into it again when the
text changes and its storage is reused:

```d
Prepared p;
const segments = prepare(*engine, p, "Ship it — بدأت الرحلة 🚀 today.", font);
assert(segments.hasValue);
```

Lay it out as often as you like, at any width:

```d
const m = layout(p, 320, 22);       // m.lineCount, m.height
const s = lineStats(p, 320);        // s.maxLineWidth: shrink-wrap a bubble to it
const natural = naturalWidth(p);    // the width with no wrapping at all
const narrowest = p.minContent;     // the widest word: no line narrower holds it whole
const clamped = countLines(p, 320, 4); // 4 when it has 4 or more: a 3-line clamp is cut
const top = baseline(engine.ascent(font), engine.descent(font), 22); // line k's: + k * 22
```

To draw, walk the lines and their runs. `lineText` is a slice of the prepared
text; `lineRuns` gives each run in visual order with its offset from the
line's left edge, so mixed-direction lines need no further work:

```d
walkLines!((in LineRange line) {
    lineRuns!((LineRun run) {
        // draw run.text in face p.itemInfo[run.item].font.stack.faces[run.face]
        // at x + run.x, right to left when run.rtl
    })(p, line);
})(p, 320);
```

Shaping a run again on its own can shape it differently from how it was
measured: a mark can lose its base, a pair its kerning. To draw what layout
measured, set `engine.glyphCapture` while preparing. It receives every glyph
the measurement shaped, with its byte offset in the prepared text, its face
and the face's scale; a run's glyphs are those whose offsets fall in its
slice of the text. Capture shapes each measured run a second time, so leave it
unset when nothing draws.

Flowing text around an obstacle means giving each line its own width, from
the cursor where the last one ended:

```d
LineRange line;
for (Cursor at; nextLine(p, y < imageBottom ? 200 : 320, at, line); at = line.end)
    y += 22;
```

Styled runs, chips and inline objects make one paragraph with
`prepareInline`: each `InlineItem` has its own font, may be atomic (never
broken inside, but for a forced break such as U+2029, which still ends its
line), may carry padding charged on every line it reaches, or may be a box of
a given width.

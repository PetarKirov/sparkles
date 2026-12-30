/// What a caller chooses about a document's pages, and the errors it can get.
module sparkles.paged.options;

import sparkles.base.expected : Expected, err, ok;
import sparkles.base.text.errors : NoGcHook;
import sparkles.font.instance : UserCoordinate;
import sparkles.pdf.document : Color;

/// A face of a font file, borrowed for the export.
struct FontFile
{
    /// The file; empty for none.
    const(ubyte)[] bytes;
    /// The face within a collection.
    uint index;
    /// Where a variable face is taken from its axes.
    const(UserCoordinate)[] coordinates;
    /// A fallback that holds emoji: it is asked first for what has emoji
    /// presentation.
    bool emoji;
}

/// The faces a document is set in.
struct PageFonts
{
    /// The text face, which must be given.
    FontFile regular;
    /// Its other styles. One left empty is taken from the regular file's own
    /// weight, italic or slant axis, or is the regular face where it has none.
    FontFile bold, italic, boldItalic;
    /// Code's face; the text face where empty.
    FontFile mono;
    /// Faces for what those lack, in the order they are asked (six at most).
    const(FontFile)[] fallbacks;
    /// A Nerd Font, for the icons of callouts and task lists. Without one a
    /// callout has its title alone, and a task shows as `[x]` or `[ ]`.
    FontFile icons;
}

/// One coloured part of a code block.
struct CodeSpan
{
    size_t start, end; /// bytes of the code
    Color color;
}

/// Colours a code block: spans in order that do not overlap. What they leave
/// out is set in the text colour.
alias CodeHighlighter = const(CodeSpan)[] delegate(scope const(char)[] language, scope const(char)[] code);

/// The page and what surrounds the text.
struct PageOptions
{
    /// The page, in points (1/72 inch). A4.
    float width = 595.28f, height = 841.89f;
    /// The empty edge around the text.
    float margin = 68;
    /// The body text's size, which every other size follows.
    float textSize = 10.5f;
    /// Fill paragraphs' lines to the right edge.
    bool justify = true;
    /// Number the pages.
    bool pageNumbers = true;
    /// The fewest lines of a paragraph left at a page's end, and carried to
    /// the next page's start.
    uint orphans = 2, widows = 2;
    /// The document's title; its first heading where empty.
    string title;
    /// Its language (BCP 47), if known.
    string language;
    /// Colours code, if given.
    CodeHighlighter highlight;
}

/// US letter paper.
PageOptions letterPage(PageOptions options = PageOptions.init) @safe pure nothrow @nogc
{
    options.width = 612;
    options.height = 792;
    return options;
}

/// Why a document could not be exported.
enum PagedErrorKind : ubyte
{
    fontUnreadable,      /// the font at `font` did not parse
    embeddingRestricted, /// the licence bits of the font at `font` forbid embedding it
    invalidPage,         /// the page, margin or text size leaves no room for text
    notSet,              /// a paragraph could not be set (more than 4 GiB of text, …)
}

/// ditto
struct PagedError
{
    PagedErrorKind kind;
    /// Which font: `"regular"`, `"bold"`, `"italic"`, `"bold italic"`, `"mono"`.
    string font;
}

/// A result of this library.
alias PagedResult(T) = Expected!(T, PagedError, NoGcHook);

package PagedResult!T pagedOk(T)(T value) => ok!(PagedError, NoGcHook)(value);
package PagedResult!T pagedErr(T)(PagedErrorKind kind, string font = null)
    => err!(T, NoGcHook)(PagedError(kind, font));

/// What an export left out or changed, for its caller to say.
struct ExportReport
{
    /// Pages written.
    size_t pages;
    /// Distinct characters no font shows in a form that can be drawn, shown as a box.
    size_t boxed;
    /// Images shown as their description, and blocks of raw HTML left out.
    size_t images, htmlBlocks;
    /// Fallback fonts passed over: unreadable, not embeddable, or past the sixth.
    size_t skippedFonts;
}

/**
The failures `sparkles:text-layout` reports, as `Expected` results that are
never default-constructed (`NoGcHook`), in the shape `sparkles:font` uses.
*/
module sparkles.text_layout.errors;

import sparkles.base.expected : Expected, err, ok;
import sparkles.base.text.errors : NoGcHook;
import sparkles.base.text.unicode_algorithm : UnicodeStatus;
import sparkles.font.errors : FontError;

@safe pure nothrow @nogc:

/// What went wrong.
enum LayoutErrorKind : ubyte
{
    /// A face file did not parse, or an instance could not be made (`font` says why).
    fontError,
    /// The shaping engine is not linked or is not the accepted profile.
    shapingUnavailable,
    /// Every face slot is taken (`TextEngine.maxFaces`).
    tooManyFaces,
    /// A `FaceId` names no face of this engine.
    unknownFace,
    /// A font names no faces.
    emptyStack,
    /// More inline items than a paragraph indexes (65,535).
    tooManyItems,
    /// A paragraph of 4 GiB or more.
    textTooLong,
    /// A base Unicode algorithm refused the text (`unicode` says why).
    unicodeFailure,
    /// An argument outside its domain (a negative or non-finite size, …).
    invalidArgument,
    /// The optimal line breaker found no way to set the paragraph (`at` is
    /// base's `WrapStatus`).
    noFeasibleBreaks,
    /// A width, or a sum of widths, stretch or shrink, past what the optimal
    /// line breaker's fixed-point arithmetic represents.
    outOfRange,
    /// Hyphenation patterns or a word list that do not read as their format
    /// says (`at`: base's `HyphenationStatus`, or the byte in a word list).
    invalidLanguageData,
    /// Every slot for hyphenation patterns or for word lists is taken.
    tooManyLanguages,
    /// A `HyphenationId` or `WordListId` names nothing in this engine.
    unknownLanguage,
    /// An exhaustive request for alternatives with more of them than it has
    /// room for (`at` is a lower bound on how many there are).
    tooManyAlternatives,
    /// A search stopped at the budget its caller set (`at`).
    searchBudget,
    /// A token, request or cursor of another paragraph, preparation or
    /// composition than the one it was given to.
    staleToken,
    /// A position inside a line, where only a line's edge can divide a layout.
    notLineBoundary,
}

/// A failure, with the item or byte offset it concerns where one does.
struct LayoutError
{
    LayoutErrorKind kind;
    /// The item index, face slot or byte offset concerned; 0 when none.
    size_t at;
    /// The cause, for `fontError`.
    FontError font;
    /// The cause, for `unicodeFailure`.
    UnicodeStatus unicode;
}

/// A text-layout result.
alias LayoutResult(T) = Expected!(T, LayoutError, NoGcHook);

/// A successful result.
LayoutResult!T layoutOk(T)(T value) => ok!(LayoutError, NoGcHook)(value);

/// A failed result.
LayoutResult!T layoutErr(T)(LayoutErrorKind kind, size_t at = 0) => err!(T, NoGcHook)(LayoutError(kind, at));

/// A failed result carrying a font error.
LayoutResult!T layoutErr(T)(FontError cause, size_t at = 0)
    => err!(T, NoGcHook)(LayoutError(LayoutErrorKind.fontError, at, cause));

/// A failed result carrying a Unicode status.
LayoutResult!T layoutErr(T)(UnicodeStatus cause, size_t at = 0)
    => err!(T, NoGcHook)(LayoutError(LayoutErrorKind.unicodeFailure, at, FontError.init, cause));

///
@("text_layout.errors.results")
@safe pure nothrow @nogc
unittest
{
    assert(layoutOk(3).value == 3);
    const e = layoutErr!int(LayoutErrorKind.tooManyItems, 70_000);
    assert(e.hasError && e.error.kind == LayoutErrorKind.tooManyItems && e.error.at == 70_000);
}

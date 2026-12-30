/// The failures `sparkles:pdf` reports, as `Expected` results.
module sparkles.pdf.errors;

import sparkles.base.expected : Expected, err, ok;
import sparkles.base.text.errors : NoGcHook;
import sparkles.font.errors : FontError;

/// What went wrong.
enum PdfErrorKind : ubyte
{
    fontUnreadable,      /// the font's bytes did not parse (`font` says why)
    embeddingRestricted, /// the font's `OS/2.fsType` forbids putting its outlines in a document
    invalidArgument,     /// a page size, position or size that is no finite number in its range
}

/// A failure, and its cause when the font library gave one.
struct PdfError
{
    PdfErrorKind kind;
    FontError font; /// ditto
}

/// A result of this library.
alias PdfResult(T) = Expected!(T, PdfError, NoGcHook);

package PdfResult!T pdfOk(T)(T value) => ok!(PdfError, NoGcHook)(value);
package PdfResult!T pdfErr(T)(PdfErrorKind kind, FontError font = FontError.init)
    => err!(T, NoGcHook)(PdfError(kind, font));

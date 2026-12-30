/**
Line-break tailorings over the untailored UAX #14 algorithm: CSS Text 3's
`line-break`. A paragraph that asks for none is not touched.
*/
module sparkles.text_layout.tailoring;

import sparkles.base.text.grapheme : GraphemeBreakState;
import sparkles.base.text.unicode_algorithm : UnicodeBoundary, UnicodeBoundaryKind;
import sparkles.base.text.unicode_tables : EastAsianWidthClass, eastAsianWidthClass, JoiningType, joiningType,
    LineBreakClass, lineBreakClass;
import sparkles.base.text.utf : UtfToken, UtfTokenKind;

import sparkles.text_layout.font : ignorable;

/// CSS `line-break`: how strictly lines keep to the rules of East Asian text.
enum LineBreak : ubyte
{
    /// UAX #14 as it is, with no tailoring. It holds small kana and `ー`
    /// to the character before them, as `strict` does.
    automatic,
    /// Every rule: no line starts with small kana, `ー`, an iteration mark
    /// or a centred mark.
    strict,
    /// A line may start with small kana and `ー`; in Chinese and Japanese
    /// text with `〜` and `゠` too. What browsers do for `line-break: auto`.
    normal,
    /// For short lines, as in a newspaper: also with an iteration mark or
    /// between `…` and `…`, and in Chinese and Japanese text with `・`, `：`,
    /// `！`, `？`, `％` and their like, and after `￥` and its like.
    loose,
    /**
    Between any two grapheme clusters, whatever stands there, with no hyphen
    added; `WordBreak.keepAll` and hyphenation are off. White space still
    ends the line it follows, and letters a script joins (Arabic) are not
    parted, as their glyphs apart would not be the ones measured.
    */
    anywhere,
}

@safe pure nothrow @nogc:

/**
Whether `mode` takes `c` as an ideograph (class ID), before and after which a
line may break. `cj`: the text is Chinese or Japanese.
*/
package bool asIdeograph(dchar c, LineBreak mode, bool cj)
{
    if (c < 0xA2)
        return false;
    alias L = LineBreakClass;
    const cls = lineBreakClass(c);
    if (cls == L.CJ)
        return true;
    if (cj && (c == 0x301C || c == 0x30A0))
        return true;
    if (mode != LineBreak.loose)
        return false;
    switch (c)
    {
    case 0x3005, 0x303B, 0x309D, 0x309E, 0x30FD, 0x30FE: // 々 〻 ゝ ゞ ヽ ヾ
        return true;
    case 0x30FB, 0xFF1A, 0xFF1B, 0xFF65, 0x203C, 0x2047, 0x2048, 0x2049, 0xFF01, 0xFF1F: // ・ ： ； ･ ‼ ⁇ ⁈ ⁉ ！ ？
        return cj;
    default:
    }
    if (!cj || cls != L.PO && cls != L.PR)
        return false;
    const w = eastAsianWidthClass(c);
    return w == EastAsianWidthClass.A || w == EastAsianWidthClass.F || w == EastAsianWidthClass.W;
}

/// Writes `tokens` to `tailored` with every scalar `mode` takes as an
/// ideograph replaced by one. False, when there is none.
package bool substituteIdeographs(scope const(UtfToken)[] tokens, scope UtfToken[] tailored, LineBreak mode, bool cj)
in (tailored.length == tokens.length)
{
    bool any;
    foreach (i, ref t; tokens)
    {
        tailored[i] = t;
        if (t.kind == UtfTokenKind.scalar && asIdeograph(t.scalar, mode, cj))
        {
            tailored[i].scalar = 0x4E00;
            any = true;
        }
    }
    return any;
}

/// The breaks `loose` allows by what stands on both sides: between two
/// inseparable characters (`……`), and in Chinese and Japanese text between
/// an ideograph and `‐` or `–`.
package void loosenPairs(scope const(UtfToken)[] tailored, scope UnicodeBoundary[] bounds, bool cj)
{
    foreach (k; 1 .. tailored.length)
    {
        const r = tailored[k].scalar;
        if (r < 0x2010 || bounds[k].kind != UnicodeBoundaryKind.prohibited)
            continue;
        const l = lineBreakClass(tailored[k - 1].scalar);
        if (l == LineBreakClass.IN && lineBreakClass(r) == LineBreakClass.IN
            || cj && l == LineBreakClass.ID && (r == 0x2010 || r == 0x2013))
            bounds[k].kind = UnicodeBoundaryKind.allowed;
    }
}

/// `LineBreak.anywhere`: allows a break at every grapheme cluster boundary,
/// but before white space or a scalar shaping hides, and between letters
/// that join.
package void breakAnywhere(scope const(UtfToken)[] tokens, scope UnicodeBoundary[] bounds)
{
    GraphemeBreakState graphemes;
    // Whether the last scalar that is not a mark joins what follows it.
    bool joins;
    foreach (k, ref t; tokens)
    {
        const c = t.scalar;
        if (t.kind != UtfTokenKind.scalar)
        {
            graphemes.reset();
            joins = false;
        }
        const boundary = t.kind != UtfTokenKind.scalar || graphemes.push(c);
        const type = c < 0x600 || t.kind != UtfTokenKind.scalar ? JoiningType.U : joiningType(c);
        const joined = joins && (type == JoiningType.D || type == JoiningType.R || type == JoiningType.C);
        if (type != JoiningType.T)
            joins = type == JoiningType.D || type == JoiningType.L || type == JoiningType.C;
        const held = c <= ' ' || c == 0x3000 || c == 0x1680 || c >= 0x2000 && c <= 0x200B || c == 0x205F
            || ignorable(c);
        if (k && boundary && !joined && !held && bounds[k].kind == UnicodeBoundaryKind.prohibited)
            bounds[k].kind = UnicodeBoundaryKind.allowed;
        // A soft hyphen is a zero-width space here: a line breaks after it,
        // not between it and a space before it (LB7).
        else if (c == 0xAD && bounds[k].kind == UnicodeBoundaryKind.allowed)
            bounds[k].kind = UnicodeBoundaryKind.prohibited;
    }
}

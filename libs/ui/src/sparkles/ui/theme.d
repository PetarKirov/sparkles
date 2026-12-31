/**
The theme level of $(MREF sparkles,ui): an application's whole design language as
$(B one runtime-swappable value).

A theme has four channels, and the point of unifying them is that they are all
the same kind of decision — whether a keyword is mauve, whether a popup border is
rounded, and whether a table draws with heavy or light box-drawing are choices a
user should be able to make together:

$(LIST
    $(ITEM $(B syntax) — ordered $(LREF ThemeRule)s mapping dotted label
        selectors to $(LREF StyleSpec)s.)
    $(ITEM $(B slots) — the semantic $(REF Palette, sparkles,ui,style): a
        $(REF Slot, sparkles,ui,style) resolves to a concrete appearance.)
    $(ITEM $(B metrics) — scalar chrome (radii, paddings, border widths, font
        scales), carried by the same `Palette`.)
    $(ITEM $(B glyphs) — $(LREF GlyphSet): box-drawing charsets, status marks
        and the like.)
)

$(B The syntax channel is opaque here.) This module carries the rules but cannot
resolve them: resolution needs a label vocabulary, which is a syntax-highlighting
concept, so `LabelSet`, `ResolvedTheme` and `resolveTheme` stay in
$(MREF sparkles,syntax,theme). Moving them here would invert the dependency —
`sparkles:syntax` consumes this toolkit, never the reverse. That also keeps this
module free of every syntax type: a rule is a `string` and a
$(REF TermStyle, sparkles,base,term_style), both of which `sparkles:base` owns.
*/
module sparkles.ui.theme;

import sparkles.base.term_color : Color, mix, RgbColor;
import sparkles.ui.effect : ThemeEffects;
import sparkles.wired.policy : CaseStyle, WireCase;
import sparkles.ui.style : ColorScheme, defaultTwoslashPalette, Palette, Slot,
    schemeForBackground;

// The resolved-style vocabulary lives in `base` so `styled_template`, `syntax`
// and this toolkit share one type; re-exported so `sparkles.ui.theme.StyleSpec`
// (and `TextAttr`/`UnderlineStyle`) resolve for every backend.
public import sparkles.base.term_style : TermStyle, TextAttr, UnderlineStyle;
public import sparkles.ui.style : FrameFamily, GlyphSet, GuideFamily, MarkCharset,
    ThumbFamily;

@safe:

/// The style a theme assigns to one label — $(REF TermStyle, sparkles,base,term_style):
/// optional fore-/background/underline colors, font flags, and underline shape.
/// `Color.Kind.unset` means "not specified".
alias StyleSpec = TermStyle;

/**
A font face of a theme, named by how it looks (`WEB6`, D63): the lower of the
two font layers, each a fallback stack.
*/
enum FontFace : ubyte
{
    sans,    /// the proportional text face
    mono,    /// the monospace face
    display, /// the face for headings and other large text
}

/**
What a run of text is for (`STX20`, SD10): the upper of the two font layers. A
widget names a run's role and a theme names each role's face, so neither names
a face to the other.
*/
@WireCase(CaseStyle.kebabCase)
enum FontRole : ubyte
{
    inherit, /// the role of the text around it: code on a page that names none
    code,    /// code, terminal content, anything on the cell grid
    body,    /// running text: documentation, prose
    /// The interface: an application's own chrome (headers, rows, chips,
    /// buttons) in a proportional sans at its $(REF TypeStep, sparkles,ui,style)'s
    /// size, where the target has one (design-system `GLY10`); monospace elsewhere.
    ui,
    /// Interface data: a value, a path or a key chord in an application's
    /// chrome — the cell font's family at its type step's size, its x-height
    /// matched to the interface face's, so it reads at the size of the label
    /// beside it (`GLY10`, D64). The cell font on a cell target.
    uiMono,
    heading, /// headings
}

/// A line height for each $(LREF FontRole), as a multiple of the text's size;
/// 0 leaves a role to its face's own line spacing (`STX12`, D66).
struct LineHeights
{
    double[FontRole.max + 1] of = 0; ///

    /// The height of a line of `role`: `size` times the theme's, or `own`.
    float opCall(FontRole role, float size, float own) const @safe pure nothrow @nogc
        => of[role] > 0 ? cast(float)(of[role] * size) : own;
}

/**
The font channel of a theme (`WEB6`, `GLY11`, D63). A face holds its fallback
stack, most preferred first and ending, by convention, in a generic family
(`monospace`); a role names the face it draws with, so a theme retargets
headings without touching body text. A face left empty is the target's
default face, and nothing is emitted for it.
*/
struct FontSet
{
    string[][FontFace.max + 1] faces; /// each face's stack, by $(LREF FontFace)
    /// The face each role draws with, by $(LREF FontRole).
    /// `inherit` names none of its own.
    FontFace[FontRole.max + 1] roles = [FontRole.inherit: FontFace.mono, FontRole.code: FontFace.mono,
        FontRole.body: FontFace.sans, FontRole.ui: FontFace.sans, FontRole.uiMono: FontFace.mono,
        FontRole.heading: FontFace.display];
    LineHeights lineHeights; /// each role's typography

    /// Whether the theme names any face.
    bool any() const pure nothrow @nogc
    {
        foreach (f; faces)
            if (f.length)
                return true;
        return false;
    }

    /// The stack `role` draws with; empty when its face is the target's default.
    const(string)[] stackOf(FontRole role) const pure nothrow @nogc
        => faces[roles[role]];
}

///
@("ui.theme.FontSet.rolesNameFaces")
@safe pure nothrow unittest
{
    FontSet f;
    assert(!f.any && f.stackOf(FontRole.body).length == 0);
    f.faces[FontFace.sans] = ["Inter", "sans-serif"];
    assert(f.any && f.stackOf(FontRole.body) == ["Inter", "sans-serif"]);
    // A heading drawn in the body face: retarget the role, not the stack.
    assert(f.stackOf(FontRole.heading).length == 0);
    f.roles[FontRole.heading] = FontFace.sans;
    assert(f.stackOf(FontRole.heading) == ["Inter", "sans-serif"]);
}

/// One syntax rule: a dotted label selector and the style it assigns.
///
/// Matching is longest-dot-prefix, whole-spec-wins (no attribute cascade), and
/// last-rule-wins among equal selectors — but that resolution is performed by
/// $(REF resolveTheme, sparkles,syntax,theme), which owns the label vocabulary.
struct ThemeRule
{
    string selector; /// dotted label name, matched by longest-dot-prefix
    StyleSpec style; /// the whole spec assigned on match (no cascade)
}


/**
A theme as plain data: all four channels in one value.

Every field defaults, so a theme that only sets syntax rules is valid and
$(LREF effectivePalette) derives the rest from the page background.
*/
struct Theme
{
    string name;                          /// display name
    Color defaultFg = Color.defaultColor; /// unlabeled-text foreground
    Color defaultBg = Color.defaultColor; /// document background
    ThemeRule[] rules;                    /// syntax channel; later wins among equal selectors

    /// Slot + metric channels. Left at `.init` a theme derives them from
    /// `defaultBg` — see $(LREF effectivePalette).
    Palette palette;
    bool hasPalette; /// ditto — `true` once `palette` was set explicitly

    GlyphSet glyphs; /// glyph channel
    FontSet fonts;   /// font channel (`WEB6`): faces and the roles that use them

    /// Effect channel (`EFX16`): the theme's say over the built-in effect
    /// set. All-default leaves them exactly as registered; a binding turns
    /// one off or swaps it, without any view changing — a widget still names
    /// the same id and the registry answers differently.
    ThemeEffects effects;

    /**
    The palette to resolve slots against: the explicitly configured one, or —
    when a theme carries only syntax rules — one derived from `defaultBg`, so
    light themes get light surfaces without every theme restating the whole slot
    table.
    */
    Palette effectivePalette() const pure nothrow @nogc
    {
        if (hasPalette)
        {
            Palette own = palette;
            own.glyphs = glyphs; // the glyph channel is the theme's
            return own;
        }
        const bg = defaultBg.toRgbOr(RgbColor(0, 0, 0));
        const scheme = schemeForBackground(bg);
        auto p = defaultTwoslashPalette(scheme);
        p.glyphs = glyphs;
        if (defaultBg.kind != Color.Kind.rgb)
            return p; // nothing personal to derive from — the scheme default

        // A theme that pins its page colors gets a palette DERIVED from
        // them, in the same design language the markdown view mixes
        // (`MdViewTheme.derive` — one set of formulas, two consumers), so
        // chrome bands, tab strips, panels, and rules all track the theme
        // instead of collapsing onto one shared grey per scheme. An
        // explicit palette still wins above.
        const fg = defaultFg.toRgbOr(scheme == ColorScheme.dark
            ? RgbColor(0xcc, 0xcc, 0xcc) : RgbColor(0x30, 0x30, 0x30));
        void set(Slot s, Color slotFg, Color slotBg) @safe pure nothrow @nogc
        {
            if (slotFg.kind == Color.Kind.rgb)
                p.fg[s] = slotFg;
            if (slotBg.kind == Color.Kind.rgb)
                p.bg[s] = slotBg;
        }

        Color rgb(RgbColor c) => Color.fromRgb(c);
        set(Slot.surface, Color.init, rgb(mix(bg, fg, 0.08)));      // panel
        // Inline code: a tint, so it stands out as much on a popup's surface
        // as on the page.
        set(Slot.chip, Color.init, rgb(fg));
        p.bgAlpha[Slot.chip] = 0x1F; // 0.12
        set(Slot.chrome, rgb(mix(fg, bg, 0.25)), rgb(mix(bg, fg, 0.16)));
        set(Slot.chromeFocused, rgb(fg), rgb(mix(bg, fg, 0.24)));   // > chrome
        set(Slot.gutter, rgb(mix(fg, bg, 0.5)), Color.init);
        // The number-gutter strip sits BETWEEN the page (0.0) and a code
        // panel's surface (0.08), so it is distinct from both: over the page
        // it reads as a faint band, inside a fence as the darker inset strip
        // editors give their gutters.
        set(Slot.gutterBand, rgb(mix(fg, bg, 0.5)), rgb(mix(bg, fg, 0.04)));
        p.bgAlpha[Slot.gutterBand] = 0xFF; // the mix IS the final tone
        set(Slot.border, rgb(mix(bg, fg, 0.4)), Color.init);        // rules
        set(Slot.muted, rgb(mix(fg, bg, 0.35)), Color.init);

        // The TOK3 roles, as steps along the same fg⇄bg axis so they order
        // consistently: secondary is nearer the fg than muted, disabled nearer
        // the bg; raised is a lighter step than the overlay surface, sunken a
        // darker well in either scheme; the strong border sits above the rule.
        set(Slot.textSecondary, rgb(mix(fg, bg, 0.2)), Color.init);
        set(Slot.docs, rgb(mix(fg, bg, 0.2)), Color.init); // a popup's prose
        set(Slot.textDisabled, rgb(mix(fg, bg, 0.55)), Color.init);
        set(Slot.textInverse, rgb(bg), Color.init);
        set(Slot.surfaceRaised, Color.init, rgb(mix(bg, fg, 0.05)));
        set(Slot.surfaceSunken, Color.init,
            rgb(mix(bg, RgbColor(0, 0, 0), scheme == ColorScheme.dark ? 0.25 : 0.06)));
        set(Slot.borderStrong, rgb(mix(bg, fg, 0.6)), Color.init);
        // Emphasized chrome (the active tab, key hints): the theme's own
        // accent where its rules pin one — its bg an accent TINT, so an
        // accented selection is unmistakably not the panel surface.
        const accent = ruleFgFor("function", ruleFgFor("markup.link"));
        if (accent.kind == Color.Kind.rgb)
        {
            set(Slot.chromeAccent, accent, rgb(mix(bg, accent.rgb, 0.20)));
            set(Slot.controlOn, rgb(bg), accent);
        }
        else
        {
            set(Slot.chromeAccent, Color.init, rgb(mix(bg, fg, 0.30)));
            set(Slot.controlOn, rgb(bg), rgb(mix(bg, fg, 0.70)));
        }
        // The accent roles track the same probe (`TOK3`): where the theme
        // pins none, the scheme default's blue stays. The second accent is
        // the keyword/type hue, so a badge reads apart from a link.
        set(Slot.accentPrimary, accent, Color.init);
        set(Slot.link, accent, Color.init);
        set(Slot.borderFocus, accent, Color.init);
        set(Slot.focusRing, accent, Color.init);
        set(Slot.accentSecondary, ruleFgFor("keyword", ruleFgFor("type")), Color.init);
        return p;
    }

    /// The fg of the first rule whose selector is exactly `label` (the
    /// palette derivation's accent probe — no LabelSet resolution here),
    /// else `fallback`.
    private Color ruleFgFor(string label, Color fallback = Color.init)
        const pure nothrow @nogc
    {
        foreach (ref const r; rules)
            if (r.selector == label && r.style.fg.kind == Color.Kind.rgb)
                return r.style.fg;
        return fallback;
    }
}

/// A `Color` that may be unset, as a concrete `RgbColor` — `fallback` when the
/// color carries no RGB value (unset, or a terminal-default/indexed color the
/// theme did not pin). Used to pick a light/dark scheme from a page background.
private RgbColor toRgbOr(in Color c, RgbColor fallback) pure nothrow @nogc
    => c.kind == Color.Kind.rgb ? c.rgb : fallback;

@("ui.theme.effectivePalette.derivesFromBackground")
@safe unittest
{
    // A theme that PINS its page background derives a PERSONALIZED palette
    // (the md design language's mixes over its own bg/fg) — chrome bands,
    // panels and rules track the theme instead of collapsing onto one
    // shared grey per scheme.
    const bgA = RgbColor(0x1e, 0x1e, 0x2e);
    const fgFall = RgbColor(0xcc, 0xcc, 0xcc); // dark scheme's fg fallback
    const dark = Theme(name: "d", defaultBg: Color.fromRgb(bgA));
    const p = dark.effectivePalette();
    assert(p.bg[Slot.chrome] == Color.fromRgb(mix(bgA, fgFall, 0.16)));
    assert(p.bg[Slot.chromeFocused] == Color.fromRgb(mix(bgA, fgFall, 0.24)));
    assert(p.bg[Slot.surface] == Color.fromRgb(mix(bgA, fgFall, 0.08)));

    // Inline code is a tint of the text, seen on the page and on a panel.
    assert(p.bg[Slot.chip] == Color.fromRgb(fgFall) && p.bgAlpha[Slot.chip] == 0x1F);

    // The gutter strip's band is its own tone — never the page, never the
    // code panel's surface.
    assert(p.bg[Slot.gutterBand] == Color.fromRgb(mix(bgA, fgFall, 0.04)));
    assert(p.bg[Slot.gutterBand] != p.bg[Slot.surface]);
    assert(p.bg[Slot.gutterBand] != Color.fromRgb(bgA));

    // Two different dark backgrounds now disagree.
    const dark2 = Theme(name: "d2",
        defaultBg: Color.fromRgb(RgbColor(0x10, 0x14, 0x18)));
    assert(dark2.effectivePalette().bg[Slot.chrome] != p.bg[Slot.chrome]);

    // The TOK3 roles track the page colors too: steps along the fg⇄bg axis,
    // ordered as the spec's fallback column says, and inverse text IS the bg.
    assert(p.fg[Slot.textSecondary] == Color.fromRgb(mix(fgFall, bgA, 0.2)));
    assert(p.fg[Slot.docs] == p.fg[Slot.textSecondary]);
    assert(p.fg[Slot.textDisabled] == Color.fromRgb(mix(fgFall, bgA, 0.55)));
    assert(p.fg[Slot.textInverse] == Color.fromRgb(bgA));
    assert(p.bg[Slot.surfaceRaised] == Color.fromRgb(mix(bgA, fgFall, 0.05)));
    assert(p.bg[Slot.surfaceSunken] != p.bg[Slot.surfaceRaised]);
    assert(p.fg[Slot.borderStrong] == Color.fromRgb(mix(bgA, fgFall, 0.6)));
    // No accent rule pinned ⇒ the accent roles keep the scheme default.
    assert(p.fg[Slot.accentPrimary] == defaultTwoslashPalette(ColorScheme.dark).fg[Slot.accentPrimary]);

    // A theme that pins a `function` color hands it to every accent role.
    const accented = Theme(name: "a", defaultBg: Color.fromRgb(bgA),
        rules: [ThemeRule("function", StyleSpec(fg: Color.fromRgb(RgbColor(0xff, 0x80, 0x00)))),
                ThemeRule("keyword", StyleSpec(fg: Color.fromRgb(RgbColor(0x80, 0x00, 0xff))))]);
    const ap = accented.effectivePalette();
    assert(ap.fg[Slot.accentPrimary] == Color.fromRgb(RgbColor(0xff, 0x80, 0x00)));
    assert(ap.fg[Slot.link] == ap.fg[Slot.accentPrimary]
        && ap.fg[Slot.borderFocus] == ap.fg[Slot.accentPrimary]
        && ap.fg[Slot.focusRing] == ap.fg[Slot.accentPrimary]);
    assert(ap.fg[Slot.accentSecondary] == Color.fromRgb(RgbColor(0x80, 0x00, 0xff)));

    // A pinned fg is honored over the scheme fallback.
    const fgB = RgbColor(0xee, 0xdd, 0xcc);
    const pinned = Theme(name: "p", defaultBg: Color.fromRgb(bgA),
        defaultFg: Color.fromRgb(fgB));
    assert(pinned.effectivePalette().bg[Slot.chrome]
        == Color.fromRgb(mix(bgA, fgB, 0.16)));

    // The accent probe: a `function` rule's fg becomes the chrome accent.
    const accent = RgbColor(0x89, 0xb4, 0xfa);
    const ruled = Theme(name: "r", defaultBg: Color.fromRgb(bgA),
        rules: [ThemeRule("function", StyleSpec(fg: Color.fromRgb(accent)))]);
    assert(ruled.effectivePalette().fg[Slot.chromeAccent]
        == Color.fromRgb(accent));
    // …and its bg is the accent TINT — an accented selection (the active
    // tab) is never the panel surface.
    assert(ruled.effectivePalette().bg[Slot.chromeAccent]
        == Color.fromRgb(mix(bgA, accent, 0.20)));
    assert(ruled.effectivePalette().bg[Slot.chromeAccent]
        != ruled.effectivePalette().bg[Slot.surface]);

    // No pinned background: the scheme default, untouched.
    assert(Theme(name: "n").effectivePalette()
        == defaultTwoslashPalette(ColorScheme.dark));
    const light = Theme(name: "l",
        defaultBg: Color.fromRgb(RgbColor(0xff, 0xff, 0xff)));
    assert(light.effectivePalette().bg[Slot.chrome]
        == Color.fromRgb(mix(RgbColor(0xff, 0xff, 0xff),
            RgbColor(0x30, 0x30, 0x30), 0.16)));
}

@("ui.theme.effectivePalette.explicitWins")
@safe pure nothrow @nogc
unittest
{
    // An explicit palette is used verbatim, whatever the background suggests.
    auto t = Theme(name: "x", defaultBg: Color.fromRgb(RgbColor(0, 0, 0)));
    t.palette = defaultTwoslashPalette(ColorScheme.light);
    t.hasPalette = true;
    assert(t.effectivePalette() == defaultTwoslashPalette(ColorScheme.light));
}

/**
Format-aware `@Wire*` policy attributes and their value vocabulary.

This module is the format-agnostic policy layer of `sparkles:wired`: it defines
the marker sentinel `AnyFormat`, the policy enums (`Repr`, `WireTarget`,
`WireSkip`, `WireInvalid`), and the `@Wire*` user-defined attributes a type
author annotates enum members, fields, and types with. A concrete format backend
(e.g. `sparkles.wired.json`) resolves these against its own format tag.

Each value-carrying attribute is a **factory function** (`WireName`, `WireCase`,
`WireRepr`, `WireOptional`) returning a format-parameterized `*Attr` struct — so
both `@WireName("x")` and `@WireName!Json("x")` work as ordinary compile-time
calls. Resolvers detect and read the attributes through the `*Attr` structs.

See `docs/specs/wired/SPEC.md` §5 for the normative surface.
*/
module sparkles.wired.policy;

import std.traits : getUDAs, TemplateArgsOf, TemplateOf;

// The format vocabulary — `AnyFormat`, the format tags, `CaseStyle`, `Repr`,
// `WireTarget` and the `@WireName`/`@WireCase`/`@WireRepr` attributes — lives
// in `sparkles:metadata`, so `sparkles:base` can resolve names through it; the
// type-level resolution rule is `sparkles.base.text.wire_names`. Both are part
// of this module's public surface, re-exported unchanged.
public import sparkles.metadata.wire : AnyFormat, CaseStyle, CommandLine, DSource,
    NameSource, nameSourceOf, Pretty, Repr, WireCase, WireCaseAttr, WireName,
    WireNameAttr, WireRepr, WireReprAttr, WireTarget;
public import sparkles.base.text.wire_names : hasExplicitWireName, resolveCaseStyle,
    resolveRepr;
import sparkles.base.text.case_style : convertCase;
import sparkles.base.text.wire_names : enumNames, firstDuplicate;

/// Encode omission policy for `@WireOptional` (§5.4).
enum WireSkip
{
    never,       /// always emit the field
    whenEmpty,   /// omit an empty null-aware value (the default)
    whenDefault, /// omit a field equal to its declared default
}

/// Present-but-invalid decode policy for `@WireOptional` (§5.4).
enum WireInvalid
{
    reject,     /// a malformed present value is a decode error (the default)
    useDefault, /// fall back to the field's default value
    nullIsAbsent, /// a null counts as a missing key; any other malformed value is an error
}

/// `SumType` decode disambiguation strategy, selected via $(LREF WireMatch).
enum MatchStrategy
{
    exactlyOne, /// exactly one variant must decode (the default)
    first,      /// the first variant that decodes, in declaration order
}

/// The attribute produced by $(LREF WireOptional).
struct WireOptionalAttr(Format_ = AnyFormat)
{
    WireSkip skip = WireSkip.whenEmpty;         /// encode omission policy
    WireInvalid onInvalid = WireInvalid.reject; /// present-but-invalid decode policy
    alias Format = Format_;                     /// the format this policy applies under
}

/// `@WireOptional!F(skip, onInvalid)` — tune a field's absence, encode omission,
/// and invalid-value handling under `F` (§5.4). The arg-less default is spelled
/// `@WireOptional()` (or `@WireOptional!Json()`).
WireOptionalAttr!Format WireOptional(Format = AnyFormat)(
    WireSkip skip = WireSkip.whenEmpty,
    WireInvalid onInvalid = WireInvalid.reject) @safe pure nothrow @nogc
    => WireOptionalAttr!Format(skip, onInvalid);

/// `@WireStrict!F` — unknown members of an annotated aggregate are decode
/// errors under format `F` (§5.3). An all-template struct (like $(LREF
/// WireConvert)), so the bare `@WireStrict!F` and `@WireStrict` spellings
/// attach directly. Combining it with a preserve-extras field is
/// contradictory; backends reject that at compile time.
struct WireStrict(Format_ = AnyFormat)
{
    alias Format = Format_; /// the format this policy applies under
}

/// A repeatable, decode-only spelling; encoding retains the canonical name.
struct WireAliasAttr(Format_ = AnyFormat)
{
    string key;
    alias Format = Format_;
}

/// Creates a decode-only field alias under one format or every format.
WireAliasAttr!Format WireAlias(Format = AnyFormat)(string key)
    @safe pure nothrow @nogc => WireAliasAttr!Format(key);

/// A decoding default, either a value or a pure nullary callable.
struct WireDefaultAttr(Format_, Value)
{
    Value value;
    alias Format = Format_;
}

/// Missing input restores this value without requiring `@WireOptional`.
auto WireDefault(Format = AnyFormat, Value)(Value value)
    => WireDefaultAttr!(Format, Value)(value);

private template defaultAt(F, Parent, size_t i)
{
    enum ptrdiff_t defaultAt = () {
        ptrdiff_t fallback = -1;
        static foreach (j, uda; __traits(getAttributes, Parent.tupleof[i]))
        {
            static if (__traits(compiles, uda.Format, uda.value)
                && __traits(isSame, TemplateOf!(typeof(uda)), WireDefaultAttr))
            {
                static if (is(uda.Format == F))
                    return cast(ptrdiff_t) j;
                else static if (is(uda.Format == AnyFormat))
                    if (fallback < 0)
                        fallback = j;
            }
        }
        return fallback;
    }();
}

/// Whether this exact field declares a decoding default under `F`.
template hasWireDefault(F, Parent, size_t i)
{
    enum bool hasWireDefault = defaultAt!(F, Parent, i) >= 0;
}

/// The value restored by absence and compared by `WireSkip.whenDefault`.
auto wireDefault(F, Parent, size_t i)()
{
    static if (hasWireDefault!(F, Parent, i))
    {
        alias udas = __traits(getAttributes, Parent.tupleof[i]);
        enum selected = udas[defaultAt!(F, Parent, i)];
        static if (__traits(compiles, selected.value()))
        {
            static assert(__traits(compiles, () pure { return selected.value(); }),
                "wired: a decoding default callable must be pure");
            static assert(resolvedFieldPolicies!(F, Parent)[i].skip != WireSkip.whenDefault,
                "wired: a callable decoding default cannot use whenDefault omission");
            return selected.value();
        }
        else
            return selected.value;
    }
    else
        return Parent.init.tupleof[i];
}

/// One validation failure; `path` is an optional suffix relative to its site.
struct WireCheckFailure
{
    string reason;
    string path;
}

/// A field/type refinement, applied after decode conversion and before encode conversion.
struct WireCheck(alias predicate_, string message_ = "", Format_ = AnyFormat)
{
    alias predicate = predicate_;
    enum string message = message_;
    alias Format = Format_;
}

/// Declarative inclusive-bound check usable as a `WireCheck` predicate.
template isBetween(alias lower, alias upper)
{
    bool isBetween(T)(in T value) => value >= lower && value <= upper;
}

/// Declarative membership check usable as a `WireCheck` predicate.
template isOneOf(values...)
{
    bool isOneOf(T)(in T value)
    {
        static foreach (candidate; values)
            if (value == candidate)
                return true;
        return false;
    }
}

/// Whether a type or field site declares a `WireCheck` that applies under `F`.
template hasWireChecks(F, alias symbol)
{
    enum bool hasWireChecks = () {
        static foreach (uda; __traits(getAttributes, symbol))
            static if (is(uda) && __traits(isSame, TemplateOf!uda, WireCheck))
                static if (is(uda.Format == F) || is(uda.Format == AnyFormat))
                    return true;
        return false;
    }();
}

/// Runs the shared four-protocol check vocabulary at a type or field site.
/// `static` because `symbol` may alias a field: without it the instantiation
/// would need an instance of the field's aggregate as its context.
static WireCheckFailure[] wireCheckFailures(F, alias symbol, T)(in T value)
{
    WireCheckFailure[] failures;
    static foreach (uda; __traits(getAttributes, symbol))
    {
        static if (is(uda) && __traits(isSame, TemplateOf!uda, WireCheck))
        {
            static if (is(uda.Format == F) || is(uda.Format == AnyFormat))
            {
                const checked = uda.predicate(value);
                alias R = typeof(checked);
                static if (is(R : bool))
                {
                    if (!checked)
                        failures ~= WireCheckFailure(uda.message.length
                            ? uda.message : "wire check failed");
                }
                else static if (is(R : string))
                {
                    if (checked.length)
                        failures ~= WireCheckFailure(checked);
                }
                else static if (is(R : const(WireCheckFailure)[]))
                {
                    foreach (failure; checked)
                        failures ~= failure;
                }
                else static if (__traits(hasMember, R, "hasError"))
                {
                    if (checked.hasError)
                    {
                        import std.conv : text;

                        failures ~= WireCheckFailure(text(checked.error));
                    }
                }
                else
                    static assert(false, "wired: WireCheck must return bool, string, "
                        ~ "Expected!(void, E), or WireCheckFailure[]");
            }
        }
    }
    return failures;
}

/// Whether aggregate `T` carries a `@WireStrict` whose format is exactly `Fmt`
/// or $(LREF AnyFormat) (§5.3). The bare `@WireStrict` spelling attaches the
/// uninstantiated template and counts as the AnyFormat form.
template hasWireStrict(F, T)
if (is(T == struct))
{
    enum bool hasWireStrict = () {
        foreach (uda; __traits(getAttributes, T))
        {
            // Bare `@WireStrict` — the template itself.
            static if (__traits(isSame, uda, WireStrict))
                return true;
            else static if (__traits(compiles,
                    __traits(isSame, TemplateOf!uda, WireStrict)))
                static if (__traits(isSame, TemplateOf!uda, WireStrict))
                    static if (is(TemplateArgsOf!uda[0] == F)
                        || is(TemplateArgsOf!uda[0] == AnyFormat))
                        return true;
        }
        return false;
    }();
}

/// `@WireConvert!(toWire, fromWire[, F])` — an arbitrary value transform at the
/// wire boundary (§8). `fromWire` may be `void` for a serialize-only converter.
/// This one is a type UDA (all-template, no value arguments): `@WireConvert!(a, b)`.
struct WireConvert(alias toWire, alias fromWire = void, Format = AnyFormat)
{
    alias to = toWire;     /// the encode transform (source → wire)
    alias from = fromWire; /// the decode transform (wire → source), or `void`
    alias format = Format; /// the format this converter applies under
}

/// A type-shaped adapter; codecs see the same `converted` schema boundary.
struct WireAs(Adapter_, Format_ = AnyFormat)
{
    alias Adapter = Adapter_;
    alias Format = Format_;
}

/// Lowers `WireAs!Adapter` to a converter; `Format` is the active codec's
/// format, so name-bearing adapters spell enum members as that format does.
package struct WireAsConverter(Adapter, Domain, Format)
{
    static auto to(Value)(Value value) => Adapter.toWire!Format(value);
    static auto from(Wire)(Wire value) => Adapter.fromWire!(Format, Domain)(value);
    static if (__traits(hasMember, Adapter, "KeyAdapter"))
        alias KeyAdapter = Adapter.KeyAdapter;
    static if (__traits(hasMember, Adapter, "ElementAdapter"))
    {
        import std.traits : isAssociativeArray, ForeachType, ValueType;

        static if (isAssociativeArray!Domain)
            alias Element = ValueType!Domain;
        else
            alias Element = ForeachType!Domain;
        alias ElementConverter = WireAsConverter!(Adapter.ElementAdapter, Element, Format);
    }
}

private template firstAdapter(alias symbol, F)
{
    enum ptrdiff_t firstAdapter = () {
        static foreach (i, uda; getUDAs!(symbol, WireAs))
            static if (is(uda.Format == F))
                return cast(ptrdiff_t) i;
        return cast(ptrdiff_t) -1;
    }();
}

private template adapterConverter(alias symbol, alias attribute, F)
{
    static if (is(symbol))
        alias Domain = symbol;
    else
        alias Domain = typeof(symbol);
    alias adapterConverter = WireAsConverter!(attribute.Adapter, Domain, F);
}

/// Message extraction shared by throwing and Expected-returning converters.
string wireFailureMessage(E)(in E error)
{
    static if (is(E : string))
        return error;
    else static if (__traits(hasMember, E, "msg"))
        return error.msg;
    else static if (__traits(compiles, error.reason[]))
        return error.reason[].idup;
    else
    {
        import std.conv : text;

        return text(error);
    }
}

/// The resolved `SumType` match policy carried by a `@(WireMatch.strategy!F)`
/// attribute.
struct WireMatchPolicy(Format_ = AnyFormat)
{
    MatchStrategy strategy; /// the selected strategy
    alias Format = Format_; /// the format this strategy applies under
}

/// Namespace for the `SumType` decode-strategy attributes: written as
/// `@(WireMatch.first!F)` or `@(WireMatch.exactlyOne!F)` — the format tag is a
/// template argument on the strategy (§4.7). Omitting it targets `AnyFormat`.
struct WireMatch
{
    /// `@(WireMatch.first!F)` — first variant that decodes wins.
    template first(Format = AnyFormat)
    {
        enum first = WireMatchPolicy!Format(MatchStrategy.first);
    }

    /// `@(WireMatch.exactlyOne!F)` — exactly one variant must decode.
    template exactlyOne(Format = AnyFormat)
    {
        enum exactlyOne = WireMatchPolicy!Format(MatchStrategy.exactlyOne);
    }
}

// Validate that every accepted §5.1 UDA form attaches and reads back, across an
// enum member/type and aggregate fields, in both the AnyFormat and
// format-specific spellings.
@("wired.policy.udaForms")
@safe pure unittest
{
    import std.traits : getUDAs, hasUDA;

    struct Json
    {
    }

    @WireCase!Json(CaseStyle.snakeCase)
    enum Mode
    {
        @WireName!Json("turbo") fastPath,
        slowPath,
    }

    static struct S
    {
        @WireName("plain") int a;
        @WireName!Json("tagged") int b;
        @WireCase(CaseStyle.snakeCase) int c;
        @WireCase!Json(CaseStyle.snakeCase, WireTarget.key) int[Mode] d;
        @WireRepr!Json(Repr.value) Mode e;
        @WireOptional() int f;
        @WireOptional!Json() int g;
        @WireOptional(WireSkip.whenDefault, WireInvalid.useDefault) int h;
        @WireOptional(onInvalid: WireInvalid.useDefault) int hn;
        @(WireMatch.first!()) int i;
        @(WireMatch.first!Json) int j;
    }

    // Enum-member and type UDAs.
    static assert(hasUDA!(Mode.fastPath, WireNameAttr));
    static assert(getUDAs!(Mode.fastPath, WireNameAttr)[0].name == "turbo");
    static assert(is(getUDAs!(Mode.fastPath, WireNameAttr)[0].Format == Json));
    static assert(hasUDA!(Mode, WireCaseAttr));

    // Field UDAs — instances carry their values and formats.
    static assert(getUDAs!(S.a, WireNameAttr)[0].name == "plain");
    static assert(is(getUDAs!(S.a, WireNameAttr)[0].Format == AnyFormat));
    static assert(is(getUDAs!(S.b, WireNameAttr)[0].Format == Json));
    static assert(getUDAs!(S.c, WireCaseAttr)[0].style == CaseStyle.snakeCase);
    static assert(getUDAs!(S.d, WireCaseAttr)[0].target == WireTarget.key);
    static assert(getUDAs!(S.e, WireReprAttr)[0].repr == Repr.value);

    // WireOptional: bare (defaults), positional, and named-argument forms.
    static assert(getUDAs!(S.f, WireOptionalAttr)[0].skip == WireSkip.whenEmpty);
    static assert(getUDAs!(S.f, WireOptionalAttr)[0].onInvalid == WireInvalid.reject);
    static assert(is(getUDAs!(S.g, WireOptionalAttr)[0].Format == Json));
    static assert(getUDAs!(S.h, WireOptionalAttr)[0].skip == WireSkip.whenDefault);
    static assert(getUDAs!(S.h, WireOptionalAttr)[0].onInvalid == WireInvalid.useDefault);
    static assert(getUDAs!(S.hn, WireOptionalAttr)[0].skip == WireSkip.whenEmpty);
    static assert(getUDAs!(S.hn, WireOptionalAttr)[0].onInvalid == WireInvalid.useDefault);

    // WireMatch strategy attributes carry their resolved policy value.
    static assert(getUDAs!(S.i, WireMatchPolicy)[0].strategy == MatchStrategy.first);
    static assert(getUDAs!(S.j, WireMatchPolicy)[0].strategy == MatchStrategy.first);
    static assert(is(getUDAs!(S.j, WireMatchPolicy)[0].Format == Json));
}

// `@WireStrict!F` is a type-level UDA in both spellings, and its format tag
// discriminates exact-format from AnyFormat use.
@("wired.policy.strictUda")
@safe pure unittest
{
    struct Json
    {
    }

    struct Toml
    {
    }

    @WireStrict!Json
    static struct Tagged
    {
        int a;
    }

    @WireStrict
    static struct Untagged
    {
        int a;
    }

    static struct Plain
    {
        int a;
    }

    // Exact-format applies under Json only; the untagged spelling applies
    // under every format; nothing applies to an unannotated aggregate.
    static assert(hasWireStrict!(Json, Tagged));
    static assert(!hasWireStrict!(Toml, Tagged));
    static assert(!hasWireStrict!(AnyFormat, Tagged));
    static assert(hasWireStrict!(Json, Untagged));
    static assert(hasWireStrict!(Toml, Untagged));
    static assert(hasWireStrict!(AnyFormat, Untagged));
    static assert(!hasWireStrict!(Json, Plain));
}

// ─────────────────────────────────────────────────────────────────────────────
// Policy resolution
// ─────────────────────────────────────────────────────────────────────────────

@("wired.policy.resolve.caseReprAndName")
@safe pure unittest
{
    struct Json
    {
    }

    struct Toml
    {
    }

    @WireCase!Json(CaseStyle.snakeCase)
    @WireCase(CaseStyle.kebabCase) // AnyFormat fallback
    enum Mode
    {
        fastPath,
        @WireName!Json("turbo") slowPath,
    }

    @WireRepr!Json(Repr.value)
    enum Priority { low, high }

    // Case: exact format beats AnyFormat beats the default.
    static assert(resolveCaseStyle!(Json, Mode) == CaseStyle.snakeCase);
    static assert(resolveCaseStyle!(Toml, Mode) == CaseStyle.kebabCase);
    static assert(resolveCaseStyle!(Json, Priority) == CaseStyle.original);

    // Repr: exact format, else the Repr.name default.
    static assert(resolveRepr!(Json, Priority) == Repr.value);
    static assert(resolveRepr!(Toml, Priority) == Repr.name);

    // Member names: @WireName!F wins; otherwise recase by the resolved style.
    static assert(wireNames!(Json, Mode, resolveCaseStyle!(Json, Mode))
        == ["fast_path", "turbo"]);
    static assert(wireNames!(Toml, Mode, resolveCaseStyle!(Toml, Mode))
        == ["fast-path", "slow-path"]); // the !Json rename is inert under Toml
}

@("wired.policy.resolve.fieldOverridesType")
@safe pure unittest
{
    struct Json
    {
    }

    @WireCase!Json(CaseStyle.snakeCase)
    enum Mode { fastPath, slowPath }

    static struct S
    {
        @WireCase!Json(CaseStyle.kebabCase) Mode a; // field override
        Mode b;                                     // uses the type policy
    }

    // Field override beats the type policy for that field's enum.
    alias P = fieldPolicies!(Json, S);
    static assert(P[0].caseFor(WireTarget.all, resolveCaseStyle!(Json, Mode))
        == CaseStyle.kebabCase);
    static assert(P[1].caseFor(WireTarget.all, resolveCaseStyle!(Json, Mode))
        == CaseStyle.snakeCase);
}

@("wired.policy.resolve.optionalAndMatch")
@safe pure unittest
{
    struct Json
    {
    }

    struct Toml
    {
    }

    static struct S
    {
        int required;
        @WireOptional() int opt;
        @WireOptional!Json(WireSkip.whenDefault, WireInvalid.useDefault) int jopt;
        int plainSum;
        @(WireMatch.first!Json) int jmatch;
        @(WireMatch.first!()) int amatch;
    }

    // Optionality and its resolved policy.
    alias P = fieldPolicies!(Json, S);
    static assert(!P[0].optional && P[0].skip == WireSkip.never);
    static assert(P[1].optional);
    static assert(P[1].skip == WireSkip.whenEmpty);
    static assert(P[2].skip == WireSkip.whenDefault);
    static assert(P[2].onInvalid == WireInvalid.useDefault);

    // Match strategy: exact format, AnyFormat, and the exactlyOne default.
    alias PT = fieldPolicies!(Toml, S);
    static assert(P[3].match == MatchStrategy.exactlyOne);
    static assert(P[4].match == MatchStrategy.first);
    static assert(PT[4].match == MatchStrategy.exactlyOne); // !Json inert under Toml
    static assert(PT[5].match == MatchStrategy.first);      // AnyFormat applies
}

/// Index of the first `WireConvert` type UDA on `sym` whose format is `Fmt`, or
/// -1. `WireConvert` is a type UDA, so its format is read from the template
/// arguments rather than an instance field.
private template firstConvert(alias sym, Fmt)
{
    import std.traits : TemplateArgsOf;

    enum ptrdiff_t firstConvert = () {
        static foreach (i, uda; getUDAs!(sym, WireConvert))
            static if (is(TemplateArgsOf!(uda)[2] == Fmt))
                return cast(ptrdiff_t) i;
        return cast(ptrdiff_t)(-1);
    }();
}

/// Whether a `WireConvert` applies for format `F` across `syms` (field then type),
/// for `F` or `AnyFormat` (§8). An unannotated symbol skips the `getUDAs` scans.
template hasConvert(F, syms...)
{
    static if (syms.length == 0)
        enum hasConvert = false;
    else static if (__traits(getAttributes, syms[0]).length == 0)
        enum hasConvert = hasConvert!(F, syms[1 .. $]);
    else
        enum hasConvert = firstConvert!(syms[0], F) >= 0
            || firstConvert!(syms[0], AnyFormat) >= 0
            || firstAdapter!(syms[0], F) >= 0
            || firstAdapter!(syms[0], AnyFormat) >= 0
            || hasConvert!(F, syms[1 .. $]);
}

/// The resolved `WireConvert` type for format `F` across `syms` (field override(s)
/// first, then the type; exact `F` over `AnyFormat`). Access its transforms via
/// `.to` / `.from`. Instantiable only when $(LREF hasConvert) is true.
template convertOf(F, syms...)
if (hasConvert!(F, syms))
{
    alias sym = syms[0];
    static if (firstConvert!(sym, F) >= 0)
        alias convertOf = getUDAs!(sym, WireConvert)[firstConvert!(sym, F)];
    else static if (firstAdapter!(sym, F) >= 0)
        alias convertOf = adapterConverter!(sym, getUDAs!(sym, WireAs)[firstAdapter!(sym, F)], F);
    else static if (firstConvert!(sym, AnyFormat) >= 0)
        alias convertOf = getUDAs!(sym, WireConvert)[firstConvert!(sym, AnyFormat)];
    else static if (firstAdapter!(sym, AnyFormat) >= 0)
        alias convertOf = adapterConverter!(sym, getUDAs!(sym, WireAs)[firstAdapter!(sym, AnyFormat)], F);
    else
        alias convertOf = convertOf!(F, syms[1 .. $]);
}

@("wired.policy.resolve.convert")
@safe pure unittest
{
    struct Json
    {
    }

    struct Toml
    {
    }

    static struct S
    {
        int plain;
        @WireConvert!(x => x + 1, x => x - 1) int any;
        @WireConvert!(x => x * 10, x => x / 10, Json) int json;
        @WireConvert!(x => x + 1, x => x - 1)
        @WireConvert!(x => x * 10, x => x / 10, Json) int both;
    }

    static assert(!hasConvert!(Json, S.plain));
    static assert(hasConvert!(Json, S.any));

    // AnyFormat converter applies under any format.
    static assert(convertOf!(Json, S.any).to(4) == 5);
    static assert(convertOf!(Toml, S.any).from(5) == 4);

    // Exact-format converter wins over the AnyFormat one under its format...
    static assert(convertOf!(Json, S.both).to(3) == 30);
    // ...but the AnyFormat one still applies under a different format.
    static assert(convertOf!(Toml, S.both).to(3) == 4);
}

/**
Whether `T`, a converter's result, is wire text: a struct that writes itself
into an output range through `toString(Writer)`, such as
`formatted!writeApiVersion(v)`. A backend encodes wire text as a string,
streaming it where the format allows, and decodes the site from a string
(§8).
*/
enum bool isWireText(T) = is(T == struct) && __traits(compiles, (const T t) {
    static struct Sink
    {
        void put(scope const(char)[]) {}
        void put(char) {}
    }

    Sink s;
    t.toString(s);
});

/// The wire type converter `Conv` produces for `V`, as a decoder reads it:
/// an `Expected` result's payload, and `string` for $(LREF isWireText) text.
template ConvertedWire(alias Conv, V)
{
    alias Raw = typeof(Conv.to(V.init));
    static if (__traits(hasMember, Raw, "hasError") && __traits(hasMember, Raw, "value"))
        alias Payload = typeof(Raw.init.value);
    else
        alias Payload = Raw;
    static if (isWireText!Payload)
        alias ConvertedWire = string;
    else
        alias ConvertedWire = Payload;
}

// A wire-text fixture for the backends' tests: a packed `major << 16 |
// minor` written as `major.minor`, and read back.
package void writeTestVersion(W)(ref W w, uint packed)
{
    import std.range.primitives : put;
    import sparkles.base.text.writers : writeInteger;

    writeInteger(w, packed >> 16);
    put(w, '.');
    writeInteger(w, packed & 0xFFFF);
}

package uint readTestVersion()(string s) @safe pure nothrow @nogc
{
    uint major, minor;
    bool dot;
    foreach (c; s)
    {
        if (c == '.')
            dot = true;
        else if (dot)
            minor = minor * 10 + (c - '0');
        else
            major = major * 10 + (c - '0');
    }
    return major << 16 | minor;
}

@("wired.policy.convert.wireText")
@safe pure unittest
{
    import sparkles.base.text.writers : formatted, writeInteger;

    alias asText = WireConvert!(v => formatted!writeInteger(v), (string s) => s.length);
    static assert(isWireText!(typeof(formatted!writeInteger(1))));
    static assert(!isWireText!string && !isWireText!int);
    static assert(is(ConvertedWire!(asText, int) == string));
    static assert(is(ConvertedWire!(WireConvert!(x => x + 1), int) == int));
}


/// Compile-time check that enum `E`'s resolved member names are unique under
/// format `F` (after `WireName` and `WireCase` resolution) — the requirement for
/// serializing `E` by `Repr.name` (§5.5). Evaluates to `true`, or fails a
/// `static assert` naming the colliding name.
template checkUniqueMemberNames(F, E)
if (is(E == enum))
{
    private alias names = wireNames!(F, E, resolveCaseStyle!(F, E)); // asserts §5.5
    enum checkUniqueMemberNames = true;
}

/// Compile-time check that aggregate `S`'s resolved field keys are unique under
/// format `F` (after field `WireName` and aggregate `WireCase` resolution, §5.5).
/// Evaluates to `true`, or fails a `static assert` naming the colliding key.
template checkUniqueFieldKeys(F, S)
if (is(S == struct))
{
    private alias policies = fieldPolicies!(F, S); // asserts §5.5
    enum checkUniqueFieldKeys = true;
}

@("wired.policy.uniqueness")
@safe pure unittest
{
    struct Json
    {
    }

    // The CTFE duplicate finder.
    static assert(firstDuplicate(["a", "b", "c"]) is null);
    static assert(firstDuplicate(["a", "b", "a"]) == "a");

    // Distinct resolved names/keys pass.
    @WireCase!Json(CaseStyle.snakeCase)
    enum Mode { fastPath, @WireName!Json("turbo") slowPath }
    static assert(checkUniqueMemberNames!(Json, Mode));

    static struct S
    {
        @WireName!Json("id") int identifier;
        int count;
    }
    static assert(checkUniqueFieldKeys!(Json, S));

    // A rename collision makes the name table itself — and with it every
    // Repr.name use of the enum — fail to instantiate.
    @WireCase!Json(CaseStyle.snakeCase)
    enum Clash { fastPath, @WireName!Json("fast_path") slowPath }
    static assert(!__traits(compiles,
        wireNames!(Json, Clash, resolveCaseStyle!(Json, Clash))));

    // A field-key collision likewise rejects the aggregate's policy table.
    static struct ClashS
    {
        @WireName!Json("count") int identifier;
        int count;
    }
    static assert(!__traits(compiles, fieldPolicies!(Json, ClashS)));
}

@("wired.policy.resolve.targetedSlots")
@safe pure unittest
{
    struct Json
    {
    }

    enum Mode { off, on }
    enum Status { good, bad }

    static struct S
    {
        // §5.2 example: Mode keys by value; Status values by name.
        @WireRepr!Json(Repr.name)
        @WireRepr!Json(Repr.value, WireTarget.key)
        Status[Mode] states;

        // value-slot recasing reaches the array element enum.
        @WireCase!Json(CaseStyle.snakeCase, WireTarget.value)
        Mode[] modes;
    }

    alias P = fieldPolicies!(Json, S);

    // Targeted key wins for the key slot; broad applies to the value slot.
    static assert(P[0].reprFor(WireTarget.key, resolveRepr!(Json, Mode)) == Repr.value);
    static assert(P[0].reprFor(WireTarget.value, resolveRepr!(Json, Status)) == Repr.name);

    // Value-targeted case reaches the element; the (absent) key slot falls back.
    static assert(P[1].caseFor(WireTarget.value, resolveCaseStyle!(Json, Mode))
        == CaseStyle.snakeCase);
    static assert(P[0].caseFor(WireTarget.all, resolveCaseStyle!(Json, Status))
        == CaseStyle.original);
}

// ─────────────────────────────────────────────────────────────────────────────
// Aggregated policy gathering
// ─────────────────────────────────────────────────────────────────────────────
//
// The aggregated views below are how a format backend consumes the §5 field
// and member policies: one compile-time pass per (format, type), reading
// `__traits(getAttributes, …)` inline in a single CTFE initializer and reducing
// every value-carrying attribute to a plain data table the walk indexes into —
// instead of ~10 per-field resolver instantiations, each with its own getUDAs
// scan. Only the per-type `resolveCaseStyle`/`resolveRepr` (the slot-type
// fallback of the §5.2 lattice) and `@WireConvert` (alias transforms cannot
// live in a value) stay on the per-symbol path.

/// Recases `ident` under a run-time `style` — the dispatch `convertCase` needs
/// when the style is a CTFE value rather than a template argument.
package string convertCaseOf(CaseStyle style, string ident) @safe pure
{
    final switch (style)
    {
        static foreach (m; __traits(allMembers, CaseStyle))
        {
            case __traits(getMember, CaseStyle, m):
                return convertCase!(__traits(getMember, CaseStyle, m))(ident);
        }
    }
}

/// The value-level policy of one aggregate field under a format: everything the
/// struct walk needs about the field except its (alias-carrying) `@WireConvert`.
/// Seeded by `resolvedFieldPolicies`; the slot lattice is finished by
/// $(LREF caseFor) / $(LREF reprFor) once the slot type's own policy is known.
struct FieldPolicy
{
    string key;                 /// the resolved wire key (§5.1, §6)
    const(string)[] aliases;    /// additional decode-only keys
    bool hasDefault;            /// a shared decoding default was declared
    bool hasConvert;            /// carries a `@WireConvert` for the format (§8)
    bool optional;              /// carries `@WireOptional` (§5.4)
    WireSkip skip = WireSkip.never;                 /// encode omission policy
    WireInvalid onInvalid = WireInvalid.reject;     /// present-but-invalid policy
    MatchStrategy match = MatchStrategy.exactlyOne; /// `SumType` strategy (§4.7)
    bool[3] hasCase;            /// field-level `WireCase` present, per target
    CaseStyle[3] caseStyle;     /// … and its style, per target
    bool[3] hasRepr;            /// field-level `WireRepr` present, per target
    Repr[3] repr;               /// … and its repr, per target

    /// The §5.2-resolved `CaseStyle` for `slot`, given `typeStyle` — the slot
    /// type's own broad resolution (which already folds in the default).
    CaseStyle caseFor(WireTarget slot, CaseStyle typeStyle) const @safe pure nothrow @nogc
    {
        if (slot != WireTarget.all && hasCase[slot])
            return caseStyle[slot];
        if (hasCase[WireTarget.all])
            return caseStyle[WireTarget.all];
        return typeStyle;
    }

    /// The §5.2-resolved `Repr` for `slot`, given `typeRepr` — the slot type's
    /// own broad resolution (which already folds in the default).
    Repr reprFor(WireTarget slot, Repr typeRepr) const @safe pure nothrow @nogc
    {
        if (slot != WireTarget.all && hasRepr[slot])
            return repr[slot];
        if (hasRepr[WireTarget.all])
            return repr[WireTarget.all];
        return typeRepr;
    }
}

/// Compile-time guard invoked for non-value/function/`WireMatch`/type UDAs
/// attached to an aggregate, field, or enum. Rejects bare factory templates
/// (`@WireOptional`, `@WireName`, …), uncalled format-instantiated factories
/// (`@WireOptional!Json`, …), bare or type-only `*Attr`/`WireMatchPolicy`
/// structs (`@WireOptionalAttr`, `@(WireOptionalAttr!AnyFormat)`), bare
/// template-only structs (`@WireConvert`, `@WireAs`, `@WireCheck`), bare or
/// value `@WireMatch` / `@WireMatch()` / `@(WireMatch.first)` /
/// `@(WireMatch.exactlyOne)`, and `@WireStrict` on non-struct sites.
private template rejectBareWireUda(alias uda, string site, bool allowStrict)
{
    static if (is(typeof(uda) == void))
    {
        static if (!allowStrict)
            static assert(!__traits(isSame, uda, WireStrict),
                "wired: " ~ site ~ ": @WireStrict only applies to struct types");
        static assert(!__traits(isSame, uda, WireOptional),
            "wired: " ~ site ~ ": use @WireOptional() instead of bare @WireOptional");
        static assert(!__traits(isSame, uda, WireName),
            "wired: " ~ site ~ ": use @WireName(\"...\") instead of bare @WireName");
        static assert(!__traits(isSame, uda, WireCase),
            "wired: " ~ site ~ ": use @WireCase(...) instead of bare @WireCase");
        static assert(!__traits(isSame, uda, WireRepr),
            "wired: " ~ site ~ ": use @WireRepr(...) instead of bare @WireRepr");
        static assert(!__traits(isSame, uda, WireAlias),
            "wired: " ~ site ~ ": use @WireAlias(\"...\") instead of bare @WireAlias");
        static assert(!__traits(isSame, uda, WireDefault),
            "wired: " ~ site ~ ": use @WireDefault(...) instead of bare @WireDefault");
        static assert(!__traits(isSame, uda, WireConvert),
            "wired: " ~ site ~ ": use @WireConvert!(toWire, fromWire) instead of bare @WireConvert");
        static assert(!__traits(isSame, uda, WireAs),
            "wired: " ~ site ~ ": use @WireAs!Adapter instead of bare @WireAs");
        static assert(!__traits(isSame, uda, WireCheck),
            "wired: " ~ site ~ ": use @WireCheck!predicate instead of bare @WireCheck");
        static assert(!__traits(isSame, uda, WireMatch.first),
            "wired: " ~ site ~ ": use @(WireMatch.first!()) instead of bare @(WireMatch.first)");
        static assert(!__traits(isSame, uda, WireMatch.exactlyOne),
            "wired: " ~ site ~ ": use @(WireMatch.exactlyOne!()) instead of bare @(WireMatch.exactlyOne)");
        static assert(!__traits(isSame, uda, WireOptionalAttr),
            "wired: " ~ site ~ ": use @WireOptional() instead of bare @WireOptionalAttr");
        static assert(!__traits(isSame, uda, WireNameAttr),
            "wired: " ~ site ~ ": use @WireName(\"...\") instead of bare @WireNameAttr");
        static assert(!__traits(isSame, uda, WireCaseAttr),
            "wired: " ~ site ~ ": use @WireCase(...) instead of bare @WireCaseAttr");
        static assert(!__traits(isSame, uda, WireReprAttr),
            "wired: " ~ site ~ ": use @WireRepr(...) instead of bare @WireReprAttr");
        static assert(!__traits(isSame, uda, WireAliasAttr),
            "wired: " ~ site ~ ": use @WireAlias(\"...\") instead of bare @WireAliasAttr");
        static assert(!__traits(isSame, uda, WireDefaultAttr),
            "wired: " ~ site ~ ": use @WireDefault(...) instead of bare @WireDefaultAttr");
        static assert(!__traits(isSame, uda, WireMatchPolicy),
            "wired: " ~ site ~ ": use @(WireMatch.first!()) or @(WireMatch.exactlyOne!()) instead of bare @WireMatchPolicy");
    }
    else static if (is(typeof(uda) == function))
    {
        static if (__traits(compiles, TemplateOf!uda))
        {
            static assert(!__traits(isSame, TemplateOf!uda, WireOptional),
                "wired: " ~ site ~ ": use @WireOptional!Format() instead of uncalled @WireOptional!Format");
            static assert(!__traits(isSame, TemplateOf!uda, WireName),
                "wired: " ~ site ~ ": use @WireName!Format(\"...\") instead of uncalled @WireName!Format");
            static assert(!__traits(isSame, TemplateOf!uda, WireCase),
                "wired: " ~ site ~ ": use @WireCase!Format(...) instead of uncalled @WireCase!Format");
            static assert(!__traits(isSame, TemplateOf!uda, WireRepr),
                "wired: " ~ site ~ ": use @WireRepr!Format(...) instead of uncalled @WireRepr!Format");
            static assert(!__traits(isSame, TemplateOf!uda, WireAlias),
                "wired: " ~ site ~ ": use @WireAlias!Format(\"...\") instead of uncalled @WireAlias!Format");
        }
    }
    else static if (is(uda == WireMatch) || is(typeof(uda) == WireMatch))
    {
        static assert(false,
            "wired: " ~ site ~ ": use @(WireMatch.first!()) or @(WireMatch.exactlyOne!()) instead of @WireMatch");
    }
    else static if (is(uda))
    {
        static if (__traits(compiles, TemplateOf!uda))
        {
            static if (!allowStrict)
                static assert(!__traits(isSame, TemplateOf!uda, WireStrict),
                    "wired: " ~ site ~ ": @WireStrict only applies to struct types");
            static assert(!__traits(isSame, TemplateOf!uda, WireOptionalAttr),
                "wired: " ~ site ~ ": use @WireOptional!Format() instead of type @(WireOptionalAttr!Format)");
            static assert(!__traits(isSame, TemplateOf!uda, WireNameAttr),
                "wired: " ~ site ~ ": use @WireName!Format(\"...\") instead of type @(WireNameAttr!Format)");
            static assert(!__traits(isSame, TemplateOf!uda, WireCaseAttr),
                "wired: " ~ site ~ ": use @WireCase!Format(...) instead of type @(WireCaseAttr!Format)");
            static assert(!__traits(isSame, TemplateOf!uda, WireReprAttr),
                "wired: " ~ site ~ ": use @WireRepr!Format(...) instead of type @(WireReprAttr!Format)");
            static assert(!__traits(isSame, TemplateOf!uda, WireAliasAttr),
                "wired: " ~ site ~ ": use @WireAlias!Format(\"...\") instead of type @(WireAliasAttr!Format)");
            static assert(!__traits(isSame, TemplateOf!uda, WireDefaultAttr),
                "wired: " ~ site ~ ": use @WireDefault(...) instead of type @(WireDefaultAttr!...)");
            static assert(!__traits(isSame, TemplateOf!uda, WireMatchPolicy),
                "wired: " ~ site ~ ": use @(WireMatch.first!Format) instead of type @(WireMatchPolicy!Format)");
        }
    }

    enum bool rejectBareWireUda = true;
}

/// Declaration-only policy seeds for aggregate `T` under format `F`, resolved in one
/// compile-time pass: one entry per field of `T.tupleof`, excluding the hidden
/// context pointer of a nested struct. Exact-`F` attributes win over `AnyFormat`
/// ones, first-written wins within a tier, and field keys apply an explicit
/// `@WireName` else the identifier recased by `T`'s aggregate `@WireCase` (§5.1).
package template resolvedFieldPolicies(F, T)
if (is(T == struct))
{
    // `static immutable`, not `enum`: a manifest-constant array is re-copied at
    // every use site (each `fieldPolicies!(F, T)[i]` would re-materialize all N
    // entries in CTFE — O(N²) over a struct walk); this is built once and its
    // reads constant-fold.
    static immutable FieldPolicy[] resolvedFieldPolicies = () {
        // Tier per slot: 0 = unset, 1 = AnyFormat, 2 = exact-F; higher wins,
        // first-written wins within a tier (matching pickAttr's scan order).
        int aggTier = 0;
        CaseStyle aggStyle = CaseStyle.original;
        static foreach (uda; __traits(getAttributes, T))
        {
            static if ((is(typeof(uda) == void) && !__traits(isSame, uda, WireStrict))
                || is(typeof(uda) == function)
                || is(uda == WireMatch)
                || is(typeof(uda) == WireMatch)
                || is(uda))
                static assert(rejectBareWireUda!(uda, T.stringof, true));

            static if (is(typeof(uda) == WireCaseAttr!F))
            {
                if (uda.target == WireTarget.all && aggTier < 2)
                {
                    aggStyle = uda.style;
                    aggTier = 2;
                }
            }
            else static if (is(typeof(uda) == WireCaseAttr!AnyFormat))
            {
                if (uda.target == WireTarget.all && aggTier < 1)
                {
                    aggStyle = uda.style;
                    aggTier = 1;
                }
            }
        }

        FieldPolicy[] r;
        static foreach (i; 0 .. T.tupleof.length - __traits(isNested, T))
        {{
            FieldPolicy p;
            p.hasDefault = hasWireDefault!(F, T, i);
            p.optional = p.hasDefault;
            p.hasConvert = hasConvert!(F, T.tupleof[i], typeof(T.tupleof[i]));
            string explicitName;
            int nameTier, optTier, matchTier;
            int[3] caseTier, reprTier;

            static foreach (uda; __traits(getAttributes, T.tupleof[i]))
            {{
                static if (is(typeof(uda) == void)
                    || is(typeof(uda) == function)
                    || is(uda == WireMatch)
                    || is(typeof(uda) == WireMatch)
                    || is(uda))
                    static assert(rejectBareWireUda!(uda,
                        T.stringof ~ "." ~ __traits(identifier, T.tupleof[i]), false));

                static if (is(typeof(uda) == WireAliasAttr!F)
                    || is(typeof(uda) == WireAliasAttr!AnyFormat))
                    p.aliases ~= uda.key;
                static if (is(typeof(uda) == WireNameAttr!F))
                    enum tier = 2;
                else static if (is(typeof(uda) == WireNameAttr!AnyFormat))
                    enum tier = 1;
                static if (is(typeof(tier)))
                {
                    if (nameTier < tier)
                    {
                        explicitName = uda.name;
                        nameTier = tier;
                    }
                }

                static if (is(typeof(uda) == WireCaseAttr!F))
                    enum caseT = 2;
                else static if (is(typeof(uda) == WireCaseAttr!AnyFormat))
                    enum caseT = 1;
                static if (is(typeof(caseT)))
                {
                    if (caseTier[uda.target] < caseT)
                    {
                        p.hasCase[uda.target] = true;
                        p.caseStyle[uda.target] = uda.style;
                        caseTier[uda.target] = caseT;
                    }
                }

                static if (is(typeof(uda) == WireReprAttr!F))
                    enum reprT = 2;
                else static if (is(typeof(uda) == WireReprAttr!AnyFormat))
                    enum reprT = 1;
                static if (is(typeof(reprT)))
                {
                    if (reprTier[uda.target] < reprT)
                    {
                        p.hasRepr[uda.target] = true;
                        p.repr[uda.target] = uda.repr;
                        reprTier[uda.target] = reprT;
                    }
                }

                static if (is(typeof(uda) == WireOptionalAttr!F))
                    enum optT = 2;
                else static if (is(typeof(uda) == WireOptionalAttr!AnyFormat))
                    enum optT = 1;
                static if (is(typeof(optT)))
                {
                    if (optTier < optT)
                    {
                        p.optional = true;
                        p.skip = uda.skip;
                        p.onInvalid = uda.onInvalid;
                        optTier = optT;
                    }
                }

                static if (is(typeof(uda) == WireMatchPolicy!F))
                    enum matchT = 2;
                else static if (is(typeof(uda) == WireMatchPolicy!AnyFormat))
                    enum matchT = 1;
                static if (is(typeof(matchT)))
                {
                    if (matchTier < matchT)
                    {
                        p.match = uda.strategy;
                        matchTier = matchT;
                    }
                }

                // @WireConvert is a type UDA; its format is a template argument.
                static if (is(uda) && __traits(isSame, TemplateOf!uda, WireConvert))
                {
                    static if (is(TemplateArgsOf!uda[2] == F)
                        || is(TemplateArgsOf!uda[2] == AnyFormat))
                        p.hasConvert = true;
                }
            }}

            p.key = nameTier
                ? explicitName
                : convertCaseOf(aggStyle, __traits(identifier, T.tupleof[i]));
            r ~= p;
        }}
        return r;
    }();

    // §5.5: resolved field keys must be unique under this format.
    private enum dupKey = () {
        string[] keys;
        foreach (p; resolvedFieldPolicies)
        {
            keys ~= p.key;
            foreach (key; p.aliases)
                keys ~= key;
        }
        return firstDuplicate(keys);
    }();
    static assert(dupKey is null,
        "wired: duplicate field key \"" ~ dupKey ~ "\" for " ~ T.stringof
        ~ " under format " ~ F.stringof);
}

/** The per-field policy API, projected from the reified schema.

The schema builder consumes $(LREF resolvedFieldPolicies), the declaration-only
seed, which keeps this projection from recursively instantiating itself.
*/
template fieldPolicies(F, T)
if (is(T == struct))
{
    import sparkles.wired.schema : schemaFieldPolicies;

    alias fieldPolicies = schemaFieldPolicies!(F, T);
}

/// The resolved wire names of `E`'s members under format `F` at case `style`,
/// in declaration order: an explicit `@WireName!F` wins, then `@WireName!Any`,
/// else the identifier recased (§5.1, §6). The shared rule of
/// $(REF enumNames, sparkles,base,text,wire_names), which also enforces §5.5's
/// uniqueness at compile time, plus the bare-`@Wire*` guard on `E` and its
/// members.
template wireNames(F, E, CaseStyle style)
if (is(E == enum))
{
    static foreach (uda; __traits(getAttributes, E))
        static if (is(typeof(uda) == void)
            || is(typeof(uda) == function)
            || is(uda == WireMatch)
            || is(typeof(uda) == WireMatch)
            || is(uda))
            static assert(rejectBareWireUda!(uda, E.stringof, false));

    static foreach (m; __traits(allMembers, E))
        static foreach (uda; __traits(getAttributes, __traits(getMember, E, m)))
            static if (is(typeof(uda) == void)
                || is(typeof(uda) == function)
                || is(uda == WireMatch)
                || is(typeof(uda) == WireMatch)
                || is(uda))
                static assert(rejectBareWireUda!(uda, E.stringof ~ "." ~ m, false));

    alias wireNames = enumNames!(F, E, style);
}

// One aggregate exercising every FieldPolicy component at once: renamed,
// slot-targeted, optional, match-tuned, and plain fields side by side.
@("wired.policy.aggregate.fieldPolicies")
@safe pure unittest
{
    struct Json
    {
    }

    @WireCase!Json(CaseStyle.snakeCase)
    enum Mode { fastPath, @WireName!Json("turbo") slowPath }

    @WireCase!Json(CaseStyle.snakeCase)
    static struct S
    {
        @WireName!Json("id") int identifier;
        @WireCase!Json(CaseStyle.kebabCase, WireTarget.value) Mode[] modeList;
        @WireRepr(Repr.value, WireTarget.key) int[Mode] modeTable;
        @WireOptional(WireSkip.whenDefault, WireInvalid.useDefault) int optCount;
        @(WireMatch.first!Json) int matchField;
        int plainField;
        @WireConvert!(x => x + 1, x => x - 1) int anyConverted;
        @WireConvert!(x => x * 10, x => x / 10, Json) int jsonConverted;
    }

    alias P = fieldPolicies!(Json, S);
    static assert(P.length == S.tupleof.length);

    // Keys: explicit @WireName else the identifier under the aggregate style.
    static assert(P[0].key == "id");
    static assert(P[1].key == "mode_list");
    static assert(P[5].key == "plain_field");

    // Slot lattice: the value-targeted recase wins over Mode's own snake_case;
    // the key-targeted repr applies only to the key slot.
    static assert(P[1].caseFor(WireTarget.value, resolveCaseStyle!(Json, Mode))
        == CaseStyle.kebabCase);
    static assert(P[2].reprFor(WireTarget.key, resolveRepr!(Json, Mode)) == Repr.value);
    static assert(P[2].reprFor(WireTarget.value, resolveRepr!(Json, Mode)) == Repr.name);

    static assert(P[3].optional);
    static assert(P[3].skip == WireSkip.whenDefault);
    static assert(P[3].onInvalid == WireInvalid.useDefault);
    static assert(P[4].match == MatchStrategy.first);

    static assert(!P[5].optional && P[5].skip == WireSkip.never);
    static assert(P[5].match == MatchStrategy.exactlyOne);

    // The convert flag agrees with the alias-level hasConvert scan, format by
    // format: AnyFormat applies everywhere, an exact tag only under its format.
    static assert(!P[5].hasConvert);
    static assert(P[6].hasConvert && P[7].hasConvert);
    static foreach (i; 0 .. P.length)
        static assert(P[i].hasConvert == hasConvert!(Json, S.tupleof[i]));
    static assert(fieldPolicies!(AnyFormat, S)[6].hasConvert);
    static assert(!fieldPolicies!(AnyFormat, S)[7].hasConvert); // !Json is inert elsewhere

    // Member names: the explicit rename wins; the rest recase by Mode's style.
    static assert(wireNames!(Json, Mode, resolveCaseStyle!(Json, Mode))
        == ["fast_path", "turbo"]);
}

// A nested struct's hidden context pointer is not a field: the policy table
// covers only declared fields.
@("wired.policy.aggregate.nestedContextPointer")
@safe pure unittest
{
    struct Json
    {
    }

    int captured = 3;
    struct Nested
    {
        int visibleField;
        int peek() => captured; // forces a context pointer
    }

    static assert(__traits(isNested, Nested));
    static assert(fieldPolicies!(Json, Nested).length == 1);
    static assert(fieldPolicies!(Json, Nested)[0].key == "visibleField");
}

// Bare `@Wire*` factory templates and uncalled `@Wire*!Format` instantiations
// fail at compile time instead of being silently ignored; unrelated user
// template/function UDAs and bare `@WireStrict` remain accepted.
@("wired.policy.rejectBareWireUda")
@safe pure unittest
{
    struct Json
    {
    }

    static struct BareOpt { @WireOptional int a; }
    static struct BareOptFmt { @WireOptional!Json int a; }
    static struct BareOptAttr { @WireOptionalAttr int a; }
    static struct TypeOptAttr { @(WireOptionalAttr!AnyFormat) int a; }
    static struct BareName { @WireName int a; }
    static struct BareCase { @WireCase int a; }
    static struct BareRepr { @WireRepr int a; }
    static struct BareAlias { @WireAlias int a; }
    static struct BareDefault { @WireDefault int a; }
    static struct BareConvert { @WireConvert int a; }
    static struct BareAs { @WireAs int a; }
    static struct BareCheck { @WireCheck int a; }
    static struct BareMatch { @WireMatch int a; }
    static struct ValueMatch { @WireMatch() int a; }
    static struct BareMatchFirst { @(WireMatch.first) int a; }
    static struct BareMatchExact { @(WireMatch.exactlyOne) int a; }
    static struct FieldStrict { @WireStrict int a; }
    static struct FieldStrictFmt { @WireStrict!Json int a; }
    @WireCase static struct BareAggCase { int a; }
    // These 5 `@Wire*!Json` forms were already rejected before this guard when
    // `wired` inspected them; kept here as regression coverage alongside `@WireOptional!Json`.
    static struct BareNameFmt { @WireName!Json int a; }
    static struct BareCaseFmt { @WireCase!Json int a; }
    static struct BareReprFmt { @WireRepr!Json int a; }
    static struct BareAliasFmt { @WireAlias!Json int a; }
    @WireCase!Json static struct BareAggCaseFmt { int a; }

    static assert(!__traits(compiles, fieldPolicies!(Json, BareOpt)));
    static assert(!__traits(compiles, fieldPolicies!(Json, BareOptFmt)));
    static assert(!__traits(compiles, fieldPolicies!(Json, BareOptAttr)));
    static assert(!__traits(compiles, fieldPolicies!(Json, TypeOptAttr)));
    static assert(!__traits(compiles, fieldPolicies!(Json, BareName)));
    static assert(!__traits(compiles, fieldPolicies!(Json, BareNameFmt)));
    static assert(!__traits(compiles, fieldPolicies!(Json, BareCase)));
    static assert(!__traits(compiles, fieldPolicies!(Json, BareCaseFmt)));
    static assert(!__traits(compiles, fieldPolicies!(Json, BareRepr)));
    static assert(!__traits(compiles, fieldPolicies!(Json, BareReprFmt)));
    static assert(!__traits(compiles, fieldPolicies!(Json, BareAlias)));
    static assert(!__traits(compiles, fieldPolicies!(Json, BareAliasFmt)));
    static assert(!__traits(compiles, fieldPolicies!(Json, BareDefault)));
    static assert(!__traits(compiles, fieldPolicies!(Json, BareConvert)));
    static assert(!__traits(compiles, fieldPolicies!(Json, BareAs)));
    static assert(!__traits(compiles, fieldPolicies!(Json, BareCheck)));
    static assert(!__traits(compiles, fieldPolicies!(Json, BareMatch)));
    static assert(!__traits(compiles, fieldPolicies!(Json, ValueMatch)));
    static assert(!__traits(compiles, fieldPolicies!(Json, BareMatchFirst)));
    static assert(!__traits(compiles, fieldPolicies!(Json, BareMatchExact)));
    static assert(!__traits(compiles, fieldPolicies!(Json, FieldStrict)));
    static assert(!__traits(compiles, fieldPolicies!(Json, FieldStrictFmt)));
    static assert(!__traits(compiles, fieldPolicies!(Json, BareAggCase)));
    static assert(!__traits(compiles, fieldPolicies!(Json, BareAggCaseFmt)));

    // Enums and enum members: bare `@Wire*` attributes fail at compile time too.
    enum BareEnumMemberName { @WireName fooBar }
    enum BareEnumMemberAlias { @WireAlias fooBar }
    @WireCase enum BareEnumCase { fooBar }
    @WireRepr enum BareEnumRepr { fooBar }
    @WireStrict enum BareEnumStrict { fooBar }

    static assert(!__traits(compiles, wireNames!(Json, BareEnumMemberName, CaseStyle.original)));
    static assert(!__traits(compiles, wireNames!(Json, BareEnumMemberAlias, CaseStyle.original)));
    static assert(!__traits(compiles, wireNames!(Json, BareEnumCase, CaseStyle.original)));
    static assert(!__traits(compiles, wireNames!(Json, BareEnumRepr, CaseStyle.original)));
    static assert(!__traits(compiles, wireNames!(Json, BareEnumStrict, CaseStyle.original)));

    // Positive controls: valid calls, bare @WireStrict on structs, and user template/function UDAs.
    template UserTag(T = int) {}
    static void userFn() {}

    @WireStrict
    @UserTag
    @userFn
    static struct Valid
    {
        @WireOptional() @UserTag @userFn int a;
        @WireOptional!Json() int b;
    }

    static assert(fieldPolicies!(Json, Valid).length == 2);
    static assert(fieldPolicies!(Json, Valid)[0].optional);
    static assert(fieldPolicies!(Json, Valid)[1].optional);

    @WireCase(CaseStyle.snakeCase)
    @UserTag
    enum ValidEnum
    {
        @WireName("x") @UserTag @userFn fooBar,
        bazQux,
    }

    static assert(wireNames!(Json, ValidEnum, resolveCaseStyle!(Json, ValidEnum))
        == ["x", "baz_qux"]);

    // Multiple type UDAs on the same struct, enum, or enum members must compile
    // without symbol collisions in the `static foreach` guard.
    struct FmtA {}
    struct FmtB {}
    static bool alwaysOk(T)(in T) => true;
    static struct DummyAdapter
    {
        static int toWire(F, T)(T) => 0;
        static T fromWire(F, T)(int) => T.init;
    }

    @(WireStrict!FmtA)
    @(WireStrict!FmtB)
    static struct MultiStrictStruct { int a; }
    static assert(fieldPolicies!(Json, MultiStrictStruct).length == 1);

    @(WireCheck!alwaysOk)
    @(WireCheck!(alwaysOk, "msg"))
    enum MultiCheckEnum { a }
    static assert(wireNames!(Json, MultiCheckEnum, CaseStyle.original) == ["a"]);

    enum MultiMemberCheckEnum
    {
        @(WireCheck!alwaysOk) a,
        @(WireCheck!alwaysOk) b,
    }
    static assert(wireNames!(Json, MultiMemberCheckEnum, CaseStyle.original) == ["a", "b"]);

    @(WireAs!(DummyAdapter, FmtA))
    @(WireAs!(DummyAdapter, FmtB))
    enum MultiAsEnum { a }
    static assert(wireNames!(Json, MultiAsEnum, CaseStyle.original) == ["a"]);
}

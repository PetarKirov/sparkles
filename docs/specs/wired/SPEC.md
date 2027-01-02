---
status: accepted
owner: sparkles:wired
---

# `sparkles:wired` — Specification

## Abstract

`sparkles:wired` converts D values to and from serialized text by reading their
types at compile time. A struct, enum, or array declaration is the whole
description of its wire shape, so there is nothing to register, generate, or
keep in sync. Small attributes adjust how names, enums, optional fields, and
custom conversions appear on the wire, and each attribute may apply to one
format or to all of them. JSON ships with the library, over its own strict
parser and a writer whose output is deterministic. Every encode, decode, and
file operation returns its failure as a value that names the path to the
offending element, so callers branch on a result instead of catching
exceptions.

## Introduction

Programs exchange structured data with files, tools, and services:
configuration, caches, API payloads, golden test fixtures. In D the shape of
that data is already declared as structs, enums, arrays, and associative
arrays. A serializer's job is to map those declarations onto a wire format and
back without a second description of the same shape. The wire side has its own
conventions, though: keys in `snake_case`, enums spelled as names or as
numbers, fields that may be absent. The same type is often written to more than
one format, each with different conventions.

A mapping derived from declarations alone must therefore still be steerable,
and every steering choice raises a question the serializer has to settle.
Which rule wins when a type and one of its fields disagree, or when one format
needs different names from another? Are an absent field, a `null`, and a
default value the same thing? Can an optional value that wraps another
optional value round-trip, when both empty states would be written as `null`?
How is a failure deep inside a nested document reported? Phobos's `std.json`
leaves all of this to the caller: it parses into an untyped tree and reports
failures by throwing. Files kept under version control add one more demand.
The bytes written must not depend on hash order, or on defaults a later
release might change.

This library derives the mapping by compile-time introspection of each value's
type, and treats every departure from that default as _policy_: a
[user-defined attribute](https://dlang.org/spec/attribute.html#uda) on the
declaration. A _format_ is a type that serves only as a tag, so any package can
define a new one. Each policy attribute either names the format it applies to
or applies to all of them. A fixed precedence decides every conflict: between a
field and its type, and between a format-specific attribute, a format-neutral
one, and the built-in default. Because policy is resolved at compile time for
each format and type, there is no runtime registry to consult, and a type whose
empty states would be indistinguishable on the wire is rejected at compile
time. Failures are plain values returned in an
[`Expected`](../../guidelines/idioms/expected/index.md) result, built without
the garbage collector. Each records the stage that failed (parse, decode,
encode, file read, or file write), the path from the root to the failing
element, the type involved, and the reason. JSON runs on the library's own
engine: a reader that enforces RFC 8259 strictly by default and parses into
one arena-backed document, and a writer that emits struct fields in
declaration order, sorts associative-array keys, and takes its layout as an
explicit parameter a caller can pin.

This document specifies the format concept, the policy attributes and how they
resolve, the JSON type mapping and file helpers, error reporting, and the
native JSON engine.
Users never write a schema, register a type, or run a code generator, and the
library offers no throwing wrappers. A compile-time schema value derived from
the same declarations, together with tagged unions, validation, and metadata,
belongs to the [expressiveness upgrade](./expressiveness/SPEC.md), which extends
this document without renumbering it. The library's backend for SDL, the
Simple Declarative Language, is specified separately in the
[SDL backend specification](./sdl/SPEC.md). The
format-neutral text primitives this library builds on belong to
`sparkles:base` and are specified there; these include case conversion,
enum-name lookup, parse-error values, and number formatting. Exact
error-message wording is not part of the contract; only the path and reason
fragments of §9 are.

Sections 2 and 3 give the package layout and the format concept. Section 4
maps D types to JSON, and §5–8 define the policy attributes, case styles, enum
representation, and value transforms. Section 9 states the error contract,
§10 the public surface, and §11 the native JSON engine. Delivery order lives in
[PLAN.md](./PLAN.md), unresolved behavioral questions in
[open-issues.md](./open-issues.md), and the performance evidence for §11 in
[bench-baseline.md](./bench-baseline.md). The [library guide](../../libs/wired/index.md)
teaches the same surface by example, and the
[case-style specification](../base/text/case-style.md) defines the name
conversions of §6.

## 1. Overview

`sparkles:wired` maps D values to and from a serialized representation across
pluggable **formats**. A format is selected at the call site; **JSON** ships as
the first concrete format, built on wired's own arena engine (§11).

The mapping is derived by structural introspection — no schema, no registration,
no code generation — and is configurable per format with a small family of
`@Wire*` user-defined attributes (§5). Encoding, decoding, and JSON file helpers
are [`Expected`](#9-errors)-based; there are no throwing wrapper functions.

```d
#!/usr/bin/env dub
/+ dub.sdl:
    name "wired_overview"
    dependency "sparkles:wired" version="*"
+/
import std.stdio : writeln;
import sparkles.wired : toJSON, fromJSON;

struct Server { string host; ushort port; string[] tags; }

void main()
{
    auto s = Server("localhost", 8080, ["web", "edge"]);
    auto json = s.toJSON;                  // value → Expected!(JsonString, JsonError)
    writeln(json.value[]);                 // struct fields in declaration order
    auto roundTrip = fromJSON!Server(json.value[]);
    writeln(roundTrip.value == s);         // text → value (round-trips)
}
```

```ansi
{"host":"localhost","port":8080,"tags":["web","edge"]}
true
```

## 2. Package and module layout

| Identifier      | Value                            |
| --------------- | -------------------------------- |
| Dub sub-package | `sparkles:wired`                 |
| Source root     | `libs/wired/src/sparkles/wired/` |
| Package module  | `sparkles.wired`                 |

| Module                  | Contents                                                                                                                                                                                       |
| ----------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `sparkles.wired`        | Public re-exports (`package.d`)                                                                                                                                                                |
| `sparkles.wired.policy` | The serde-only UDAs (`WireOptional`, `WireConvert`, `WireMatch`, `WireStrict`) and their enums (`WireSkip`, `WireInvalid`), the field-policy resolvers; re-exports the format vocabulary below |
| `sparkles.wired.json`   | `struct Json {}` (the JSON format marker) + the JSON backend (`toJSON`, `fromJSON`, `readJSONFile`, `writeJSONFile`)                                                                           |

Each format module owns its own marker type (§3); there is no central format
registry.

**The format vocabulary in `sparkles:metadata`** — data only, so that `base`
can resolve names through it without depending on `wired`:

| Module                         | Provides                                                                                                                                                                   |
| ------------------------------ | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `sparkles.metadata.wire`       | `AnyFormat`, `NameSource` and `nameSourceOf`, the identifier formats `Pretty` and `DSource` (§3), the `WireName`, `WireCase` and `WireRepr` UDAs, and `Repr`, `WireTarget` |
| `sparkles.metadata.case_style` | `CaseStyle`                                                                                                                                                                |

**Foundation in `sparkles:base`** — the format-agnostic text primitives and
the name-resolution rule live in `base`, not in `wired`:

| Module                          | Provides                                                                                                                                                        |
| ------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `sparkles.base.text.wire_names` | `enumNames!(F, E)`, `resolveCaseStyle!(F, T)`, `resolveRepr!(F, T)`, `hasExplicitWireName!(F, sym)` — the member- and type-level resolution of §5.1, per format |
| `sparkles.base.text.case_style` | `convertCase!style(ident)`, `writeConvertedCase!style(w, ident)` — CTFE-compatible case conversion (§6); re-exports `CaseStyle`                                 |
| `sparkles.base.text.enums`      | `enumMemberName!style(value)`, `enumFromValue!E(v)` — enum name ⇄ value primitives                                                                              |
| `sparkles.base.text.errors`     | `ParseError {code, offset, context}`, `ParseErrorCode`, `ParseExpected!T`                                                                                       |

## 3. The Format concept

A **format** is a marker type. The library ships `struct Json {}` (in
`sparkles.wired.json`). A new format is just a new type — anyone, including a
third-party package, may define one:

```d
struct Json {}        // shipped, in sparkles.wired.json
struct Toml {}        // a user- or library-defined marker

struct AnyFormat {}   // the sentinel: an untagged @Wire* UDA applies to all formats
```

Every `@Wire*` UDA (§5) is format-aware and defaults to `AnyFormat`. A value is
(de)serialized **under** one format — `toJSON` operates under `Json` — and policy
is resolved relative to that format: the most format-specific UDA wins, falling
back to the `AnyFormat` form, then to the built-in default.

**The format is the context.** An enum has several reasonable spellings — a
pretty-printed dump, D source, a JSON string, a JSON number, a theme file's
leaf — and the format being written selects one. A format tag may declare
where its names come from:

```d
enum NameSource { wire, identifier }

struct Json {}                                               // wire (the default)
struct Pretty  { enum nameSource = NameSource.identifier; }  // a debugging view
struct DSource { enum nameSource = NameSource.identifier; }  // string mixins
```

A `wire` format honours `AnyFormat` UDAs. An `identifier` format honours only
UDAs tagged with itself, so a type annotated for serde is pretty-printed and
turned into compilable D by its identifiers with no further annotation;
`@WireName!DSource("…")` customises the rare case. `Pretty` and `DSource` ship
in `sparkles:metadata` with the vocabulary; the text writers use them
(`prettyPrint` writes under `Pretty`), and `writeEnumMemberName!F` /
`readEnumString!(E, F)` write and read any format's names.

## 4. The JSON backend

`sparkles.wired.json` (re-exported from `sparkles.wired`) serializes under the
`Json` format. Its surface:

| Symbol                                                                    | Description                                                                   |
| ------------------------------------------------------------------------- | ----------------------------------------------------------------------------- |
| `writeJSON(value, ref writer) → Expected!(void, JsonError)`               | Stream JSON into any output range — the primary encode form (§11.6).          |
| `toJSON(value) → Expected!(JsonString, JsonError)`                        | Encode to minified text (`JsonString` = `SharedBuffer!(char, 256)`).          |
| `fromJSON!T(text) → Expected!(T, JsonError)`                              | Parse + decode JSON text; also accepts a parsed `JsonValue` subtree.          |
| `fromJSON!T(JSONValue) → Expected!(T, JsonError)`                         | One-release compatibility shim: renders the value, decodes via the text path. |
| `readJSONFile!T(string path) → Expected!(T, JsonError)`                   | Read, parse, and decode a file without throwing.                              |
| `writeJSONFile!(opts, keyLess)(value, path) → Expected!(void, JsonError)` | Encode and write a file without throwing; `opts` pins the layout (§11.4).     |

### 4.1 File helpers

`readJSONFile!T(path)` reads UTF-8 text from `path`, parses it with the
native engine, then decodes with `fromJSON!T`. It performs no path
expansion and uses no search paths.

Failures are returned as `Expected!(T, JsonError)` errors. I/O failures are
`fileRead`-stage errors; parse and decode failures keep their stage and
value path, with the file path recorded so the rendered message carries the
file context (§9).

`writeJSONFile!(opts, keyLess)(value, path)` encodes `value`, recursively
creates any missing parent directories of `path`, and writes UTF-8 text to
`path`. The write is **atomic**: the encoded text is written to a temporary
file in the same directory and then renamed onto `path`, so a partial or failed
write never truncates or corrupts an existing file — after the call, `path`
holds either its previous contents or the fully written new contents.

- `opts` defaults to `JsonWriteOptions(pretty: true)` — the §11.4 layout:
  2-space indent, `": "` separator, LF newlines, declaration order.
- `JsonWriteOptions.init` renders minified.
- Both are compile-time parameters; see §11.4 for the layout and key-order
  vocabulary, and pin them explicitly for files kept under version control.
- `/` is never escaped in either mode; both append exactly one final Unix
  newline (`\n`) after the rendered JSON text.

Failures are returned as `Expected!(void, JsonError)` errors identifying the
failing stage (encode, or `fileWrite` for directory creation / write /
rename). A failure during writing leaves any existing file at `path`
unchanged.

### 4.2 Supported types

Encoding and decoding cover, in both directions:

- **Scalars** — `bool`, `string`, `char`, integral and floating-point types.
- **Enums** — by member name or underlying value, per the policy of §5/§7.
- **Arrays / slices** — dynamic (`T[]`) and static (`T[N]`) arrays of any
  supported element type (§4.3).
- **Associative arrays** — keyed by `string` or by an enum; enum keys follow
  the enum representation rules of §7.
- **Aggregates** (`struct`) — field by field, under their resolved field keys
  (§5.3).
- **`SumType`** — encoded as its active variant; decoding succeeds only when
  exactly one variant matches (§4.7).
- **`Nullable!T`** — JSON `null` ⇄ the empty value.
- **`Optional!T`** — JSON `null` ⇄ the empty (`none`) value; from the `optional`
  package (a dependency of `sparkles:wired`). Treated identically to `Nullable!T`:
  a maybe-value, never as the range/array it structurally resembles.
- **`Ternary`** — JSON `null` / `true` / `false`.
- **`SysTime`** — a UTC ISO-8601 extended string with an explicit UTC marker or
  offset (§4.4).
- **`JSONValue`** — passed through unchanged.

A `Nullable!T` or `Optional!T` must not **directly** wrap another null-aware type.
`Nullable`, `Optional`, or `Ternary` as the immediate contained type — for
example `Optional!(Nullable!int)`, `Nullable!Ternary`, or `Optional!(Optional!T)`
— is compile-time unsupported, because both the outer empty and an inner empty
would encode to JSON `null` and could not round-trip. A non-null-aware type in
between is fine (`Optional!(SomeStruct)` where `SomeStruct` has a `Nullable!int`
field), and `@WireConvert` (§8) can map an intentionally multi-state value to an
unambiguous wire shape.

```d
#!/usr/bin/env dub
/+ dub.sdl:
    name "wired_showcase_spec"
    dependency "sparkles:wired" version="*"
    dependency "optional" version="~>1.3.0"
+/
import std.stdio : writefln;
import std.sumtype : SumType;
import std.typecons : Nullable, Ternary;
import optional : Optional, some;
import sparkles.wired : fromJSON, toJSON;

enum Suit { spades, hearts }
struct Card { Suit suit; int rank; }
alias Cell = SumType!(int, string);

void show(T)(string label, T value)
{
    auto text = value.toJSON.value;          // encode to minified text
    auto back = fromJSON!T(text[]).value;    // decode again
    writefln("%-12s %-28s round-trips=%s", label, text[], back == value);
}

void main()
{
    show("int",         42);
    show("double",      3.5);
    show("bool",        true);
    show("string",      "hi");
    show("enum",        Suit.hearts);
    show("enum[]",      [Suit.spades, Suit.hearts]);
    show("int[string]", ["a": 1, "b": 2]);
    show("int[Suit]",   [Suit.spades: 1, Suit.hearts: 2]);
    show("struct",      Card(Suit.hearts, 10));
    show("SumType",     Cell("text"));
    show("Nullable",    Nullable!int(7));
    show("Optional",    some(7));
    show("Ternary",     Ternary.unknown);
}
```

```ansi
int          42                           round-trips=true
double       3.5                          round-trips=true
bool         true                         round-trips=true
string       "hi"                         round-trips=true
enum         "hearts"                     round-trips=true
enum[]       ["spades","hearts"]          round-trips=true
int[string]  {"a":1,"b":2}                round-trips=true
int[Suit]    {"hearts":2,"spades":1}      round-trips=true
struct       {"suit":"hearts","rank":10}  round-trips=true
SumType      "text"                       round-trips=true
Nullable     7                            round-trips=true
Optional     7                            round-trips=true
Ternary      null                         round-trips=true
```

Struct fields are emitted in declaration order; associative-array keys are
emitted sorted lexicographically (§11.6), so output is deterministic.

### 4.3 Scalar and array mapping

JSON decoding is strict about the JSON value kind. There is no implicit
string-to-number, number-to-string, bool-to-number, or number-to-bool coercion.

Scalar mapping:

- `bool` ⇄ a JSON boolean.
- `string` ⇄ a JSON string.
- `char`, `wchar`, and `dchar` ⇄ a JSON string holding exactly one character
  that fits the target's single code unit: `char` holds one UTF-8 code unit
  (`U+0000`–`U+007F`), `wchar` one UTF-16 code unit (a BMP scalar, no lone
  surrogate), and `dchar` any one Unicode scalar value. Decoding requires the
  string to contain exactly one such scalar; an empty string, more than one
  character, or a character too wide for the target (a non-ASCII character into
  `char`, an astral character into `wchar`) is a decode error. Encoding a value
  that is not a valid standalone scalar (a non-ASCII `char` byte, a lone-surrogate
  `wchar`, or an out-of-range `dchar`) is an encode error — never a substituted
  placeholder. A field wanting a fallback instead of a hard failure on decode uses
  `@WireOptional(onInvalid: WireInvalid.useDefault)` (§5.4).
- Integral types ⇄ JSON integer numbers; decoding checks that the JSON number is
  integral and within the destination type's range.
- Floating-point types ⇄ JSON numbers; decoding accepts both integer and
  floating JSON numbers. `NaN` and infinity are rejected unless a future policy
  explicitly opts into them.

Array and slice mapping:

- Character arrays and slices (`char[]`, `wchar[]`, `dchar[]`, plus immutable
  string aliases) encode as JSON strings and decode from JSON strings.
- Non-character arrays and slices encode as JSON arrays and decode only from
  JSON arrays.
- Static arrays (`T[N]`) map like their dynamic counterparts — character static
  arrays (`char[N]`, `wchar[N]`, `dchar[N]`) as JSON strings, other static arrays
  as JSON arrays — but decoding requires an **exact length** match: a JSON array
  of a length other than `N`, or a JSON string that does not decode to exactly `N`
  code units, is a decode error. There is no padding or truncation.

### 4.4 `SysTime` mapping

`SysTime` encodes as a JSON string containing an ISO-8601 extended timestamp.
Encoding normalizes the value to UTC before formatting, and the emitted string
must include an explicit UTC marker or numeric UTC offset.

Decoding accepts only JSON strings accepted by `SysTime.fromISOExtString` that
also include an explicit UTC marker or numeric UTC offset. Offsetless timestamp
strings are rejected rather than interpreted in a local timezone or assumed to be
UTC. Decoded values are normalized to UTC.

### 4.5 Aggregate fields, missing keys, and `null`

Aggregate encoding includes every serializable field by default, even when the
field value is `T.init`, an empty `Nullable!T`/`Optional!T`, or `Ternary.unknown`;
null-aware empties are encoded as explicit JSON `null`, not omitted. The
exception is a `@WireOptional` field, whose `WireSkip` policy (§5.4) can omit the
key entirely: the default `whenEmpty` omits an empty null-aware value instead of
writing `null`, and `whenDefault` omits any field value equal to its declared
default (§5.4).

Aggregate decoding distinguishes a missing field from an explicit JSON `null`:

- A missing aggregate field is a decode error by default.
- A missing `Nullable!T` field decodes to the empty nullable value.
- A missing `Optional!T` field decodes to the empty (`none`) value.
- A missing `Ternary` field decodes to `Ternary.unknown`.
- A field annotated with `@WireOptional` is allowed to be missing; the field is
  left at the aggregate's D default value, including any field initializer.
- An unknown JSON object key is ignored.
- JSON `null` decodes successfully only for null-aware targets:
  - `Nullable!T` becomes the empty nullable value;
  - `Optional!T` becomes the empty (`none`) value;
  - `Ternary` becomes `Ternary.unknown`;
  - `JSONValue` is preserved unchanged as JSON `null`.
- JSON `null` for any other target type is a decode error, including scalar
  roots and non-nullable aggregate fields.
- A present field value that fails to decode as its type is a decode error by
  default; a field annotated `@WireOptional(onInvalid: WireInvalid.useDefault)`
  instead falls back to its default value (§5.4).

These rules apply recursively. For example, decoding `{"port": null}` into a
field `ushort port` fails instead of silently producing `0`; omitting `port`
also fails unless the field is annotated with `@WireOptional`. (Under
`@WireOptional(onInvalid: WireInvalid.useDefault)`, that `null` would instead
leave `port` at its default.)

### 4.6 Aggregate field set and construction

Structural aggregate support covers `struct` instance storage fields:

- Static fields are ignored.
- Methods, properties, aliases, nested types, and `alias this` are ignored.
- Field declaration order is used for policy resolution, collision checks,
  diagnostics, and the JSON output order (§11.6).

Visibility is respected. A field is serializable only when the backend's
generated code can legally access it through D's normal visibility rules from
the instantiation context. If any required structural field cannot be legally
accessed, the aggregate is compile-time unsupported unless a `@WireConvert`
maps it to a supported wire type.

Structural decoding creates `T result = T.init;` and assigns fields directly.
Types that cannot be default-initialized, or fields that cannot be assigned
during decoding, are compile-time unsupported unless a `@WireConvert` maps the
aggregate to a decodable wire type. Structural encoding uses the same supported
field set as decoding so default structural support remains round-trip oriented.

### 4.7 `SumType` decoding

`SumType` uses an untagged representation: encoding writes the active variant
exactly as that variant would be encoded on its own.

Decoding attempts every variant in declaration order; how a tie is resolved is
selected per field by a `@(WireMatch.…)` attribute (§5), defaulting to
`WireMatch.exactlyOne`:

- `WireMatch.exactlyOne` (default) — if exactly one variant decodes successfully,
  the result is that variant; if none decode, decoding fails with an error listing
  the candidate variant types and their nested failure summaries; if more than one
  decodes, decoding fails with an ambiguity error listing the matching variant
  types.
- `WireMatch.first` — the result is the first variant that decodes successfully in
  declaration order; a later match is not consulted, so declaration order is the
  tie-breaker. If none decode, decoding fails with the same no-variant-matched
  error.

Under the default `exactlyOne`, variant order is not a disambiguation mechanism,
and **overlapping variants are ambiguous by construction — often not merely in
rare corners**. JSON `1` is ambiguous for `SumType!(int, long)`; any integer JSON
is ambiguous for `SumType!(int, double)`; JSON `"on"` is ambiguous for
`SumType!(string, Mode)` when `Mode.on` is a valid enum member; and two aggregates
where one's JSON object also satisfies the other are mutually ambiguous. For such
a type, either annotate the field with `@(WireMatch.first!F)` to take the first
variant in order, or use `@WireConvert` to map the `SumType` to an explicit tagged
wire shape when a stable discriminator is required.

```d
#!/usr/bin/env dub
/+ dub.sdl:
    name "wired_variant_match"
    dependency "sparkles:wired" version="*"
+/
import std.stdio : writeln;
import std.sumtype : SumType, match;
import sparkles.wired : fromJSON, WireMatch;

struct Row
{
    @(WireMatch.first!())              // integer JSON picks int, the first arm
    SumType!(int, double) cell;        // (exactlyOne would report an ambiguity)
}

void main()
{
    auto r = fromJSON!Row(`{"cell": 42}`).value;
    r.cell.match!(
        (int i)    => writeln("int ", i),
        (double d) => writeln("double ", d),
    );
}
```

```ansi
int 42
```

## 5. Policy UDAs

The `@Wire*` user-defined attributes configure (de)serialization. Each is
**format-aware** and defaults to `AnyFormat`; most `@Wire*` UDAs accept an
optional leading format template parameter, while `WireConvert` takes it as an
optional trailing template argument (§8) and `WireMatch` as a template argument on
the chosen strategy (§4.7). They may be stacked: format-specific overrides sit
alongside an `AnyFormat` default on the same symbol.

| UDA                                      | Attaches to                       | Effect                                                                 |
| ---------------------------------------- | --------------------------------- | ---------------------------------------------------------------------- |
| `@WireName!F("text")`                    | an enum member or aggregate field | the serialized member/field name under `F`                             |
| `@WireCase!F(CaseStyle[, WireTarget])`   | an enum/aggregate type or a field | recase every member/field name under `F` (§6)                          |
| `@WireRepr!F(Repr[, WireTarget])`        | an enum **type** or a **field**   | serialize by member name vs underlying value (§7)                      |
| `@WireOptional!F(WireSkip, WireInvalid)` | an aggregate field                | tune field absence, encode omission, and invalid-value handling (§5.4) |
| `@WireConvert!(toWire, fromWire[, F])`   | a **field** or **type**           | apply an arbitrary value transform at the boundary (§8)                |
| `@(WireMatch.strategy!F)`                | a `SumType` field                 | choose the `SumType` decode strategy (§4.7)                            |

```d
enum Repr { name, value }
enum WireTarget { all, key, value }
enum WireSkip { never, whenEmpty, whenDefault }
enum WireInvalid { reject, useDefault, nullIsAbsent }
```

### 5.1 Accepted UDA forms

The untagged forms are aliases for `AnyFormat`; the format-specific forms apply
only under the named format:

```d
@WireName("wire-name")                  // AnyFormat
@WireName!Json("wire-name")             // Json only

@WireCase(CaseStyle.snakeCase)          // AnyFormat
@WireCase!Json(CaseStyle.snakeCase)     // Json only
@WireCase!Json(CaseStyle.snakeCase, WireTarget.all) // Json only, explicit default
@WireCase(CaseStyle.snakeCase, WireTarget.value) // AnyFormat, value slot only
@WireCase!Json(CaseStyle.snakeCase, WireTarget.key) // Json only, AA key slot only

@WireRepr(Repr.value)                   // AnyFormat
@WireRepr!Json(Repr.value)              // Json only
@WireRepr!Json(Repr.value, WireTarget.all) // Json only, explicit default
@WireRepr(Repr.value, WireTarget.value) // AnyFormat, value slot only
@WireRepr!Json(Repr.value, WireTarget.key) // Json only, AA key slot only

@WireOptional()                         // AnyFormat; whenEmpty, reject (the defaults)
@WireOptional!Json()                    // Json only
@WireOptional(WireSkip.whenDefault)     // omit any field at its declared default
@WireOptional(WireSkip.never)           // always emit; still missing-tolerant on decode
@WireOptional(onInvalid: WireInvalid.useDefault) // present-but-invalid → field default
@WireOptional(WireSkip.whenDefault, WireInvalid.useDefault)
@WireOptional!Json(WireSkip.never)      // Json only

@WireConvert!(toWire)                   // serialize-only, AnyFormat
@WireConvert!(toWire, fromWire)         // AnyFormat
@WireConvert!(toWire, fromWire, Json)   // Json only
@WireConvert!(toWire, void, Json)       // serialize-only, Json only

@(WireMatch.exactlyOne!())              // AnyFormat, explicit default
@(WireMatch.exactlyOne!Json)            // Json only
@(WireMatch.first!())                   // AnyFormat
@(WireMatch.first!Json)                 // Json only
```

Most `@Wire*` UDAs take the format as their first template argument when a
format-specific policy is needed. The two exceptions are `WireConvert`, whose
format tag is a trailing template argument, and `WireMatch`, whose format tag is a
template argument on the chosen strategy (`WireMatch.first!Json`).

`WireName`, `WireCase`, `WireRepr`, and `WireOptional` are attribute factories, so
they are always written as a call — including the arg-less default, spelled
`@WireOptional()` (or `@WireOptional!Json()`). Likewise the `AnyFormat` `WireMatch`
forms take an explicit empty instantiation, `@(WireMatch.first!())`.

### 5.2 Resolution sites and precedence

A policy may be declared at the **type** (the type definition — the default for
every use of that type) or at a **field** (the use site — overriding the type
default for that field).

Enum policies (`WireCase`, `WireRepr`, and enum-member `WireName`) reach the
field's target enum through **any composition of the wrapper forms** `E[]`,
`V[K]`, `Nullable!E`, and `Optional!E`, descending to the first enum or aggregate
on each branch. The descent forks at each associative-array wrapper into a **key
branch** (its `K`) and a **value branch** (its `V`); array, `Nullable`, and
`Optional` wrappers continue down the single value branch. An associative-array
key is always terminal — a `string` or an enum (§4.2) — so composition nests only
on the value side. The descent stops at the first enum or aggregate it reaches and
never descends further (in particular, not into the fields of a reached
sub-`struct`). For example, a field-level `WireRepr` reaches the `Suit` in `Suit`,
`Suit[]`, `Nullable!(Suit[])`, and `Suit[][]` alike, and the `Mode` key plus the
`Suit` value in `Suit[Mode][]`.

Aggregate naming policies (`WireCase` on an aggregate type or aggregate-valued
field, plus field `WireName`) follow the same composition for aggregate field keys
(§5.3). `WireConvert` applies to the exact annotated type or to the whole
annotated field value (§8), never through wrappers.

`WireTarget` selects which branch of the wrapper composition a field-level
`WireCase` or `WireRepr` applies to. `WireTarget.all` is also valid anywhere
`WireCase` or `WireRepr` is otherwise valid, including type declarations, because
it is the explicit spelling of the default.

- `WireTarget.all` is the default and keeps the broad field-level behavior: every
  eligible enum or aggregate reached on any branch — key or value — is affected.
  For `V[K]`, that is both `K` and `V`; for `Suit[Mode][]`, both the `Mode` keys
  and the `Suit` values.
- `WireTarget.key` targets only enums reached in an associative-array **key**
  position anywhere in the composition (e.g. `Mode` in `V[Mode]` or `V[Mode][]`).
  Keys are always enums or strings, so `WireTarget.key` never selects an
  aggregate.
- `WireTarget.value` targets only the **value** branch: the first enum or
  aggregate reached by descending array elements, associative-array values, and
  nullable/optional contained values, never a key.

Slot-targeted `WireCase` / `WireRepr` forms (`WireTarget.key` or
`WireTarget.value`) are compile-time unsupported on type declarations, on fields
whose composition has no matching branch, or when the selected branch reaches no
supported policy target (`WireRepr` targets enums; `WireCase` targets enums and
aggregates). For example, `WireTarget.key` on a field with no associative array in
its composition, or on one whose keys are `string`, is unsupported.

When a broad field-level policy and a targeted field-level policy both apply,
the targeted policy wins for its slot:

```d
@WireRepr!Json(Repr.name)
@WireRepr!Json(Repr.value, WireTarget.key)
Status[Mode] states;  // Mode keys by value; Status values by name
```

To target both associative-array slots explicitly, use one targeted UDA per
slot:

```d
@WireRepr!Json(Repr.value, WireTarget.key)
@WireRepr!Json(Repr.name, WireTarget.value)
Status[Mode] states;  // Mode keys by value; Status values by name
```

Each axis resolves independently. Writing `F` for the active format and `Any` for
`AnyFormat`, the first match wins:

| Axis                  | Precedence                                                                                                                           |
| --------------------- | ------------------------------------------------------------------------------------------------------------------------------------ |
| `repr`                | targeted field `!F` → targeted field `!Any` → broad field `!F` → broad field `!Any` → type `!F` → type `!Any` → `Repr.name`          |
| `case`                | targeted field `!F` → targeted field `!Any` → broad field `!F` → broad field `!Any` → type `!F` → type `!Any` → `CaseStyle.original` |
| `convert`             | field `!F` → field `!Any` → type `!F` → type `!Any` → no transform                                                                   |
| `optional`            | field `!F` → field `!Any` → absent                                                                                                   |
| `match` (`SumType`)   | field `@(WireMatch.x!F)` → field `@(WireMatch.x!Any)` → `WireMatch.exactlyOne`                                                       |
| enum member `name`    | member `@WireName!F` → member `@WireName!Any` → `convertCase!case(identifier)`                                                       |
| aggregate field `key` | field `@WireName!F` → field `@WireName!Any` → `convertCase!case(identifier)`                                                         |

Each axis resolves independently, but a resolved `WireConvert` is outermost: it
receives the source value before other policies inspect the transformed wire
value (§8). An explicit `@WireName` is used verbatim — it is never recased by
`@WireCase`.

### 5.3 Aggregate field names

Aggregate field keys are resolved like enum member names:

- `@WireCase!F(style)` on an aggregate type recases every field key of that
  aggregate under format `F`. `WireTarget.all` is allowed as an explicit
  spelling of the default. `WireTarget.key` and `WireTarget.value` are
  field-only selectors, so they are unsupported on aggregate type declarations.
- `@WireCase!F(style)` or `@WireCase!F(style, WireTarget.all)` on an
  aggregate-valued field is a use-site override for that field's aggregate value
  reached through any composition of the wrapper forms (`S[]`, `S[K]`,
  `Nullable!S`, `Optional!S`, and their nestings such as `Nullable!(S[])`, per
  §5.2); it does not rename the containing field itself.
- `@WireCase!F(style, WireTarget.value)` targets aggregate values in the
  associative-array value slot, array/slice element slot, or nullable/optional
  contained value slot. For example, on `Config[string] configs`, it recases the
  fields inside each `Config` value; on `Nullable!Config config` or
  `Optional!Config config`, it recases the fields inside the present `Config`
  value.
- `@WireCase!F(style, WireTarget.key)` does not target aggregate field-key
  casing. Aggregate values are not supported JSON object keys (§4.2), so there
  is no aggregate key slot to recase; the form is unsupported unless it applies
  to an enum key target under the enum policy rules.
- `@WireName!F("text")` on an aggregate field gives that field an explicit key
  under format `F`, overriding the aggregate's case policy.

Field `@WireName` renames only the field in its containing aggregate. It is not a
use-site policy for the field's value. An explicit field name is used verbatim
and is never recased by `@WireCase`. When resolving an aggregate field key, the
`case` in the `aggregate field key` row of §5.2 is the case policy resolved for
the aggregate currently being encoded or decoded.

### 5.4 Optional aggregate fields

`@WireOptional!F` marks an aggregate field as optional under format `F` and tunes
both edges of that field's (de)serialization through two independent parameters:

```d
enum WireSkip { never, whenEmpty, whenDefault }   // encode omission
enum WireInvalid { reject, useDefault, nullIsAbsent } // present-but-invalid decode

@WireOptional()                                // whenEmpty, reject (the defaults)
@WireOptional(WireSkip.whenDefault)
@WireOptional(WireSkip.never)
@WireOptional(onInvalid: WireInvalid.useDefault)
@WireOptional(WireSkip.whenDefault, WireInvalid.useDefault)
@WireOptional(WireSkip.whenDefault, WireInvalid.nullIsAbsent)
```

The defaults (`WireSkip.whenEmpty`, `WireInvalid.reject`) reproduce plain
`@WireOptional`: omit an empty null-aware value on encode, reject a malformed
present value on decode.

**Decode — absence.** Regardless of parameters, if the field key is absent,
decoding leaves the field at the aggregate's D default value, including any field
initializer.

**Decode — present but invalid.** `onInvalid` governs a present JSON value that
fails to decode as the field type:

- `WireInvalid.reject` (default) — the failure is a decode error, propagated with
  its nested path and reason.
- `WireInvalid.useDefault` — the field is left at the same default a missing key
  would produce (empty for a null-aware field, otherwise `T.init` or the field
  initializer). This also absorbs an explicit JSON `null` given for a
  non-null-aware field.
- `WireInvalid.nullIsAbsent` — an explicit `null` leaves the field at the default
  that a missing key would produce. Any other malformed value is a decode error,
  as under `reject`. It fits a peer that writes `null` where it has no value.

The configuration loader accepts only `reject`.

**Encode — omission.** `skip` governs when the field key is omitted from the
object entirely instead of being written:

- `WireSkip.whenEmpty` (default) — omit only when the field holds an empty
  null-aware value (empty `Nullable!T`/`Optional!T` or `Ternary.unknown`); every
  other field, including `@WireOptional() int count;`, is emitted as specified.
- `WireSkip.whenDefault` — omit whenever the field value equals the field's
  **declared default** (by `==`): the value it holds in the enclosing aggregate's
  `.init` — its member initializer when the field has one, otherwise `T.init`.
  This is exactly the value a missing key restores on decode (§4.5), so an omitted
  field round-trips. For a field with a `T.init` default this omits plain defaults
  such as `int` `0`, an empty `string` or array, and a `struct` at `.init`; for a
  field with an explicit initializer such as `int retries = 3`, it omits `3` (and
  emits `0`), never the reverse.
- `WireSkip.never` — always emit the field, even an empty null-aware value (which
  is then written as JSON `null`).

An omitted field round-trips because the same `@WireOptional` tolerates the
resulting missing key on decode.

`@WireOptional` is not implied by a D field initializer. A field initializer only
defines the value used when an optional field is absent — or, under
`WireInvalid.useDefault`, when its present value fails to decode.

Even without `@WireOptional`, a null-aware field (`Nullable!T`, `Optional!T`,
`Ternary`) is tolerated as missing on decode (§4.5) and is emitted as explicit
JSON `null` on encode. `@WireOptional` is distinct from the field's type: it adds
encode omission and `onInvalid` handling, and extends missing-tolerance to fields
of any type.

### 5.5 Name and value uniqueness

For a type used with `wired`, enum declared underlying values must be unique. D
does not preserve which declared member produced a duplicate runtime value, so a
duplicate-valued enum is ambiguous even when serialized by `Repr.name`.

Resolved textual names must also be unique for the active format:

- Enum member names under `Repr.name` must be unique after `WireName` and
  `WireCase` resolution.
- Aggregate field keys must be unique after field `WireName` and aggregate
  `WireCase` resolution.

These checks are per active format. Names that collide under `Json` do not imply
a collision under another format unless that format resolves the same duplicate
names.

Collisions are unsupported at compile time when the relevant encoder or decoder
is instantiated. Implementations may rely on generated `switch` / `final switch`
statements to let the D compiler reject duplicate `case` labels, or may use an
equivalent CTFE uniqueness check.

```d
#!/usr/bin/env dub
/+ dub.sdl:
    name "wired_policy"
    dependency "sparkles:wired" version="*"
+/
import std.stdio : writeln;
import sparkles.wired : toJSON, WireName, WireCase, CaseStyle, Json;

struct Toml {}   // a marker for another format; tags below are inert under Json

@WireCase!Json(CaseStyle.snakeCase)            // JSON: recase every member
enum Mode
{
    fastPath,                                  // → "fast_path"
    @WireName!Json("turbo")                    // JSON: explicit name (beats the recase)
    @WireName!Toml("warp")                     // ignored when serializing under Json
    boostMode,
}

void main()
{
    writeln([Mode.fastPath, Mode.boostMode].toJSON.value[]);
}
```

```ansi
["fast_path","turbo"]
```

## 6. Case styles

`@WireCase` and the default member/field naming (§5) select a case with the
`CaseStyle` enum, re-exported from `sparkles.wired`:

```d
enum CaseStyle { original, camelCase, pascalCase, snakeCase, kebabCase, screamingSnakeCase }
```

Names are recased by `convertCase!style(identifier)` from
`sparkles.base.text.case_style`, which splits an identifier into words (on
lower/digit→upper transitions, acronym-run boundaries, and explicit `_`/`-`/space
separators) and rejoins them in the chosen style — `fastPath` becomes
`fast_path`, `FAST_PATH`, or `FastPath`. `original` leaves the identifier
unchanged. The word-splitting and per-style rejoining rules, the CTFE contract,
and a full conversion table are the normative
[`sparkles.base.text.case_style` specification](../base/text/case-style.md).

## 7. Enum representation

`@WireRepr` selects between two representations:

- `Repr.name` (default) — the member's serialized name (§5/§6), honoring any
  `@WireName` override.
- `Repr.value` — the underlying value. The underlying value is taken via
  `OriginalType!E`, so non-integer-backed enums work too: encoding delegates to
  `toJSON(cast(OriginalType!E) value)` and propagates any error.

Decoding by name matches the resolved candidate names; an unknown token fails with
an `"expected one of: …"` context listing the accepted member names. Decoding by
value first decodes an `OriginalType!E`, then rejects any underlying value that is
not equal to a declared enum member, with an `"expected one of: …"` context
listing the accepted underlying values. Encoding an enum value that is not a
declared member is an encode error.

For JSON object keys where the key type is an enum:

- `Repr.name` uses the resolved member name as the key text.
- `Repr.value` uses the scalar JSON representation as key text: string
  underlying values use the unescaped string itself; character underlying values
  use the one-character string itself; bool and numeric underlying values use
  the JSON literal text produced by successfully encoding
  `cast(OriginalType!E) value`. Decoding parses that key text back to
  `OriginalType!E`, then applies the same declared-member validation as value
  decoding.

For example, `enum Priority { low = 1, high = 5 }` as an associative-array key
under `Repr.value` uses JSON keys `"1"` and `"5"`, while
`enum Mode : string { fast = "fast-path" }` uses the JSON key `"fast-path"`.

```d
#!/usr/bin/env dub
/+ dub.sdl:
    name "wired_enum_repr"
    dependency "sparkles:wired" version="*"
+/
import std.stdio : writeln;
import sparkles.wired : toJSON, fromJSON, WireRepr, Repr, Json;

@WireRepr!Json(Repr.value)
enum Priority { low = 1, high = 5 }

void main()
{
    auto json = Priority.high.toJSON.value;     // serialized under Json → by value
    writeln(json[]);
    writeln(fromJSON!Priority(json[]).value == Priority.high);
}
```

```ansi
5
true
```

## 8. Value transforms

`@WireConvert!(toWire, fromWire)` applies an arbitrary transform at the wire
boundary. It applies to any type, not only enums — `@WireRepr(Repr.value)` is the
enum-specific special case of the same idea (`toWire = cast to OriginalType`).

Accepted forms:

```d
@WireConvert!(toWire, fromWire)        // AnyFormat
@WireConvert!(toWire, fromWire, Json)  // Json only
@WireConvert!(toWire)                  // serialize-only, AnyFormat
@WireConvert!(toWire, void, Json)      // serialize-only, Json only
```

Resolution follows the `convert` axis in §5.2; exactly one converter applies.
Field-level converters apply to the whole field value, not to elements inside
wrappers. Type-level converters apply whenever that exact annotated type is
encoded or decoded: as a field, and as an array or static-array element, a map
value, a null-aware wrapper's content or a `SumType` variant. A map _key_ goes
through the string-only key rule of §4.2 instead.

On encode, the backend calls `toWire(value)` and then encodes the returned wire
value normally under the active format. If `toWire` returns an
`Expected!(Value, E)`, the wire type is `Value`; otherwise, the wire type is
the plain return type of `toWire`.

A `toWire` result (after `Expected` unwrapping) that is **wire text**, a struct
that writes itself through `toString(Writer)` such as
`formatted!writeApiVersion(v)` (`isWireText` in `sparkles.wired.policy`), is
encoded as a string. JSON streams it through the string escaper with no
intermediate `string` (`writeJsonText`); a backend whose document owns its
scalars (SDL) renders it once. Its wire type is `string` for decoding and for
the schema (`ConvertedWire`), so `fromWire` receives the text:

```d
@WireConvert!(v => formatted!writeApiVersion(v.packed), s => ApiVersion.parse(s))
struct ApiVersion { uint packed; }
```

On decode, the backend infers the wire type from `toWire` for the annotated
source type, decodes into that type, then returns `fromWire(raw)`. `fromWire` is
checked for callability with the inferred wire type; its parameter type is not
used for inference, so a generic lambda such as `ms => msecs(ms)` is valid. A
serialize-only converter (`fromWire` omitted or `void`) makes decoding that site
or type unsupported at compile time.

Converter functions must expose ordinary failures without throwing. A `toWire`
or `fromWire` callable is supported only if either:

- the selected call is `nothrow` and returns a plain value; or
- it returns an `Expected` (any error payload with a message).

An `Expected`-returning converter is unwrapped by the backend. Success
continues with `Value`; failure is propagated as the enclosing encode or
decode `JsonError` at the converter's current path, with the converter
error's message as the reason. A converter call that is neither `nothrow`
nor `Expected`-returning is compile-time unsupported. Throwing converters
are not a supported failure mechanism.

`WireConvert` owns the boundary it is attached to. Field `WireCase` and
`WireRepr` policies are not forwarded through a converter to the transformed
wire value; the transformed value is encoded or decoded according to its own
type policies and the active format.

When a field carries both `@WireConvert` and `@WireOptional`, the converter is
innermost to optionality — `@WireOptional` governs the field, the converter only
shapes a field that is actually present:

- On encode, `WireSkip` inspects the **source** field value (null-aware emptiness
  for `whenEmpty`; `value == T.init` for `whenDefault`), not the transformed wire
  value. If the field is omitted, `toWire` is not called; otherwise `toWire` runs
  and its result is emitted.
- On decode, `WireInvalid` wraps the **entire** field decode, including both the
  wire-type decode and `fromWire`. `WireInvalid.reject` propagates the first
  failure; `WireInvalid.useDefault` falls back to the field's default without
  invoking `fromWire`. An absent key likewise yields the field default and does
  not invoke the converter.

```d
#!/usr/bin/env dub
/+ dub.sdl:
    name "wired_convert"
    dependency "sparkles:wired" version="*"
+/
import core.time : Duration, msecs;
import std.stdio : writeln;
import sparkles.wired : toJSON, fromJSON, WireConvert;

struct Timer
{
    @WireConvert!(d => d.total!"msecs", ms => msecs(ms))
    Duration timeout;
}

void main()
{
    auto t = Timer(1500.msecs);
    auto json = t.toJSON.value;
    writeln(json[]);                        // Duration encoded as its millisecond count
    writeln(fromJSON!Timer(json[]).value == t); // round-trips back to a Duration
}
```

```ansi
{"timeout":1500}
true
```

## 9. Errors

Encoding, decoding, and file I/O are `Expected`-based. Failures are carried
as `JsonError` — a plain value type recording the failing stage (parse,
decode, encode, file read/write), the value path, the target type, the
JSON kind actually found (with a compact value summary where cheap), and
the reason; parse-stage errors add the input line/column. Construction
never allocates from the GC, and `toString(Writer)` renders the message
contract below. The JSON backend does not provide throwing wrapper
functions.

Decode error messages must include enough context to identify the failing value:

- the target type being decoded;
- a compact JSON kind/value summary;
- the path from the root JSON value to the failing location;
- the reason for the failure.

Encode error messages must include enough context to identify the failing value:

- the source type being encoded;
- the path from the root D value to the failing location;
- the reason for the failure.

Error paths use this syntax:

- `$` for the root value;
- `[0]` for array and slice elements;
- `.name` for object-key segments whose key text is identifier-safe
  (`[A-Za-z_][A-Za-z0-9_]*`);
- `["key"]` for all other object-key segments, using JSON string escaping.

Missing required fields report the path to the missing field, such as
`$.server.port`. Aggregate fields use the resolved wire key as the object-key
segment; associative-array entries use the JSON object key text. A resolved key
such as `server.port` is therefore reported as `$["server.port"]`, not
`$.server.port`, and a key requiring string escaping is reported with JSON
string escapes, such as `$["quote\"key"]`. `SumType` variant diagnostics list
candidate or matching variant type names, but the path remains at the same JSON
location. Unknown enum tokens include the accepted candidates for the active
representation (`expected one of: ...`): the resolved member names under
`Repr.name`, or the accepted underlying values under `Repr.value`.

Exact full message strings are not part of the contract, but those path and
reason fragments are. For example:

```text
Cannot decode ushort at $.server.port from JSON null: null is not allowed for non-nullable fields
```

`readJSONFile` decode-stage failures and `writeJSONFile` encode-stage failures
prepend file context while preserving the nested error path.

```d
#!/usr/bin/env dub
/+ dub.sdl:
    name "wired_errors_spec"
    dependency "sparkles:wired" version="*"
+/
import std.stdio : writeln;
import sparkles.wired : fromJSON;

enum Mode { off, on, automatic }

void main()
{
    // fromJSON never throws — it returns Expected!(T, JsonError).
    auto good = fromJSON!Mode(`"on"`);
    writeln("value: ", good.hasValue, " ", good.value);

    auto bad = fromJSON!Mode(`"sideways"`);
    writeln("error: ", bad.hasError);
    writeln("       ", bad.error);
}
```

```ansi
value: true on
error: true
       Cannot decode Mode at $ from JSON string "sideways": expected one of: off, on, automatic
```

## 10. Public API surface

A consumer of one format imports the package module:

```d
import sparkles.wired;   // toJSON, fromJSON, writeJSON, readJSONFile,
                         // writeJSONFile, JsonString, JsonError, Json,
                         // AnyFormat, WireName, WireCase, WireRepr,
                         // WireTarget, WireOptional, WireConvert, WireMatch,
                         // Repr, CaseStyle, WireSkip, WireInvalid
```

A type author annotates enum members and fields with the `@Wire*` UDAs; no base
class or registration is involved — the annotations are read at compile time when
the value is (de)serialized.

A **format author** — defining a new wire format — declares a marker type and
implements that format's backend; the `@Wire*` UDAs already accept it as a tag:

```d
struct Toml {}

@WireCase!Toml(CaseStyle.kebabCase)   // members render kebab-case under Toml,
@WireCase!Json(CaseStyle.snakeCase)   // snake_case under Json,
enum Mode { fastPath, slowPath }      // and as-written under any other format
```

## 11. The native JSON engine

> [!NOTE]
> This section specifies the engine behind the JSON backend (delivered by
> PLAN.md M7–M14; performance evidence in
> [bench-baseline.md](./bench-baseline.md)). The switch-over of §11.6 has
> **landed**: §1/§4/§9 above already describe the JsonError-based surface,
> and §11.6 remains as the change record.

### 11.1 Modules

`sparkles.wired.json` becomes a package (the public import path is unchanged):

| Module                         | Contents                                                                             |
| ------------------------------ | ------------------------------------------------------------------------------------ |
| `sparkles.wired.json`          | Public re-exports (`package.d`)                                                      |
| `sparkles.wired.json.codec`    | `Json` marker, the policy-driven encode/decode walks, file helpers                   |
| `sparkles.wired.json.document` | `JsonKind`, `JsonDocument`, `JsonValue`, `JsonMember`, array/object iteration ranges |
| `sparkles.wired.json.reader`   | `JsonReadOptions`, `JsonParseResult`, `parseJsonDocument`                            |
| `sparkles.wired.json.writer`   | `JsonWriteOptions`, JSON token emission, `writeJson` (document → text)               |

The number and UTF-8 machinery lives in `sparkles.base.text`
(`float_conv`, `utf8`) — format-agnostic and reusable outside JSON.

### 11.2 Document model

`parseJsonDocument` produces an immutable **`JsonDocument`**: one contiguous
arena of 16-byte value cells plus one string pool holding every string
unescaped and NUL-terminated. Values are exposed through **`JsonValue`** — a
copyable, `@safe`, pointer-sized borrowed view whose lifetime is tied to the
document under `dip1000` (`return scope`); a view or string slice must not
outlive its document.

```d
enum JsonKind : ubyte { none, null_, bool_, integer, uinteger, floating,
                        string_, rawNumber, array, object }

struct JsonDocument(Allocator = Mallocator) // owning, non-copyable, movable
{
    bool valid() const;
    JsonValue root() return scope const;
}

struct JsonValue // borrowed view
{
    JsonKind kind() const;
    bool boolean() const;            long integer() const;
    ulong uinteger() const;          double floating() const;
    double asDouble() const;         // any number kind, converting
    const(char)[] str() return scope const;   // NUL byte follows the slice
    const(char)[] raw() return scope const;   // rawNumber token text
    size_t length() const;           // array/object member count
    JsonArrayRange byElement() return scope const;
    JsonObjectRange byKeyValue() return scope const;   // front: JsonMember
    JsonValue objectGet(scope const(char)[] key) return scope const;
}
```

- Iteration is forward-only through the ranges; there is no `opIndex`
  (container element access is sequential by design — the cell layout stores
  extents, not child pointers).
- Memory comes from a `std.experimental.allocator` allocator type parameter
  (default `Mallocator`); over the default the whole parse path is
  `@safe pure nothrow @nogc` and a destroyed document frees everything —
  no GC involvement at any point.
- Number materialization: integer-shaped tokens become `integer` when the
  value fits `long`, else `uinteger` when it fits `ulong`, else `floating`;
  fraction/exponent tokens become `floating` via a correctly-rounded
  decimal-to-binary conversion; magnitude overflow saturates to ±infinity.
  Under `JsonReadOptions.rawNumbers` every number is kept as its verbatim
  token text (`rawNumber`) instead.

### 11.3 Reader

```d
struct JsonReadOptions
{
    bool rawNumbers   = false;  // keep numbers as raw token text
    bool validateUtf8 = true;   // strict RFC 8259: reject invalid UTF-8
    uint maxDepth     = 1024;   // nesting limit (depthExceeded beyond)
}

JsonParseResult!Allocator parseJsonDocument
    (JsonReadOptions opts = JsonReadOptions.init, Allocator = Mallocator)
    (scope const(char)[] text);
```

- Options are a compile-time parameter: each combination specializes the
  reader (dead branches vanish); the default is **strict RFC 8259** —
  invalid UTF-8, trailing commas, comments, `inf`/`nan` literals, BOMs,
  malformed numbers (`01`, `1.`, `.5`), and trailing content are all
  rejected.
- The input needs no padding or NUL termination and is never modified; the
  reader takes its own padded copy (which then becomes the string pool).
- The cell arena is sized before the grammar walk and never moves. Open
  containers temporarily thread stable parent-cell pointers through their
  payloads; closing a container replaces that pointer with its subtree extent.
  A dedicated scalar lane may consume a complete nested number-only array
  subtree, but it is speculative only in unused arena slots: any other shape
  falls back to the same general grammar with the public cursor unchanged.
- `JsonParseResult` carries either the document or a
  `ParseError {code, offset, context}` from `sparkles.base.text.errors`
  (byte offset into the input; `hasValue`/`hasError`/`value`/`error`
  accessors, mirroring `Expected`).
- Parse failures never throw and never allocate on the error path.

### 11.4 Writer

```d
enum KeyOrder { declared, sorted }

struct JsonWriteOptions
{
    bool pretty = false;
    string indent = "  ";
    string newline = "\n";
    KeyOrder keyOrder = KeyOrder.declared;
}

bool lexicalLess(scope const(char)[] a, scope const(char)[] b)
    @safe pure nothrow @nogc;

ref Writer writeJson(JsonWriteOptions opts = JsonWriteOptions.init,
    alias keyLess = lexicalLess, Writer)(JsonValue root, return ref Writer w);
```

Token emission uses shortest-round-trip double formatting
(`parse(write(x)) == x` bit-exactly) and table-driven integer formatting
from `sparkles.base.text`. Escape policy: the two-character escapes plus
`\uXXXX` for other control characters; `/` is never escaped. Pretty mode
emits `opts.indent` per nesting level and `opts.newline` between members,
with a `": "` separator; `indent` and `newline` are inert when `pretty` is
off. The defaults — 2-space indent, LF — are the layout described
throughout this document.

**Key order.** Positions with no inherent order — D associative arrays and
passthrough `JSONValue` objects — are **always** sorted, so output never
depends on hash order. Positions that do have one — aggregate fields
(declaration order) and parsed-document members (source order) — follow
`opts.keyOrder`. The comparator at every sorted position is the `keyLess`
template argument, which must be callable during CTFE: aggregate field
order is resolved at compile time, so `KeyOrder.sorted` costs nothing at
run time and leaves the encode walk `@nogc`. Sorting a _parsed document_
does allocate one temporary array per object.

Applications that keep generated JSON under version control should pin
`opts` (and `keyLess`) explicitly at the call site rather than inherit the
defaults, so the on-disk diff is stable across wired releases.

### 11.5 Conformance

Under default options the reader accepts every `y_*` file and rejects every
`n_*` file of the JSONTestSuite corpus, and never crashes on `i_*` files;
the corpus is pinned in the repository (devshell `$JSON_TEST_SUITE`) and
exercised by `dub test :wired`. The independently pinned
nativejson-benchmark corpus (devshell `$NATIVEJSON_TEST_SUITE`) adds the
JSON_checker pass/fail set and 27 roundtrip boundary inputs. Its two upstream
`_EXCLUDE` cases remain excluded: `fail01` rejects RFC-valid top-level scalars,
while `fail18` asserts a nesting-depth policy JSON does not specify.

### 11.6 Pending surface changes (land with the switch-over milestone)

The following **breaking** revisions replace parts of §1, §4, and §9 when
the native engine becomes the public surface; they are collected here so
the end state is reviewable up front:

1. **`JsonError` replaces `Exception` library-wide.** Every result becomes
   `Expected!(T, JsonError)`. `JsonError` is a value type carrying: the
   stage (parse/decode/encode/file-read/file-write), a code, the parse byte
   offset, the value path, the target type, and the reason; its
   `toString(Writer)` renders the exact message contract of §9 (parse-stage
   messages add `at line L column C (byte N)`). No throwing wrappers exist;
   error construction does not allocate from the GC.
2. **`toJSON` returns text, not `JSONValue`**:
   `Expected!(JsonString, JsonError) toJSON(T)(const T value)` with
   `alias JsonString = SharedBuffer!(char, N)` (minified). The writer-based
   form is primary: `Expected!(void, JsonError) writeJSON(T, Writer)(const T, ref Writer)`.
   Decoding is text-based: `Expected!(T, JsonError) fromJSON(T)(scope const(char)[] text)`
   plus a `fromJSON!T(JsonValue)` subtree form. A transitional
   `fromJSON!T(JSONValue)` compatibility shim (via `JSONValue.toString`)
   remains for one release.
3. **Key order**: aggregate fields are emitted in declaration order;
   associative-array keys are emitted sorted lexicographically. (§4.2's
   "keys emitted in sorted order (a `std.json` property)" no longer
   applies; every §-example output changes accordingly.)
4. **File helpers** use the native writer with the pretty format of §11.4;
   `JSONOptions.doNotEscapeSlashes` disappears (its behavior — `/` never
   escaped — is simply the writer's default).
5. **`JSONValue` passthrough (§4.2)** remains supported as the _owned_
   generic-JSON escape hatch: decoding converts the subtree into a
   `JSONValue`; encoding streams it. `NaN`/infinity inside a passed-through
   `JSONValue` is an encode error (resolves open-issue O3 strictly).

---

→ [PLAN.md](./PLAN.md) — delivery milestones
→ [open-issues.md](./open-issues.md) — unresolved specification questions
→ [bench-baseline.md](./bench-baseline.md) — the performance evidence for §11
→ [`sparkles:base`](../../libs/base/index.md) — the text/case primitives this builds on

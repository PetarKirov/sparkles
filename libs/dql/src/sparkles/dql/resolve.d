/**
Lifetime-safe resolution of reflected DQL paths.

`resolveDqlPath` walks the subject's type with the same conventions the
schema generator used — transparent `SumType` alternatives, value-like
wrappers, public `@property` getters, static-array indices — and calls
`sink` synchronously with each addressed value. Nothing is retained: the
sink receives the concrete leaf (a slice into the subject's own storage,
when the leaf is text) and must consume it before returning, which keeps
every `@safe` caller honest about lifetimes without a `@trusted` seam.

The `unknown`/`absent`/`value` distinction is the resolution contract:
$(UL
    $(LI `unknown` — the path does not exist in the schema at all; a typo)
    $(LI `absent` — the path exists, but this value cannot answer it: an
        inactive `SumType` alternative, a null pointer, an out-of-range
        index)
    $(LI `value` — the sink was called exactly once)
)
*/
module sparkles.dql.resolve;

import core.time : Duration;
import std.meta : staticIndexOf;
import std.sumtype : match;
import std.traits : ReturnType, TemplateArgsOf, Unqual, getUDAs, hasUDA,
    isStaticArray;
import std.typecons : Nullable;

import sparkles.dql.convention : consume, consumeIndex, fieldAliasesOf,
    fieldSegmentName, getterAliasesOf, getterName, includeField, queryGetters,
    queryValueLikeGetter, variantAliasesOf, variantNameOf;
import sparkles.dql.schema : DqlResolution, DqlSchema;
import sparkles.reflection.kind : TypeKind, isScalarKind, typeKindOf;
import sparkles.reflection.member : fieldCount, fieldType, isTextSliceLike;

/// The maximum pointer hops before a chain is treated as absent — cyclic
/// pointer structures terminate, never hang.
private enum size_t maxHops = 64;

private auto propertyValue(T, alias getter)(ref const T value)
{
    return __traits(getMember, value, __traits(identifier, getter))();
}

private DqlResolution resolveValue(T, string suffix, Sink)(ref const T value,
    scope const(char)[] path, scope Sink sink, size_t hops)
{
    alias K = typeKindOf!T;

    static if (is(Unqual!T == Nullable!U, U))
    {
        if (value.isNull)
            return DqlResolution.absent;
        return resolveValue!(U, suffix, Sink)(value.get, path, sink, hops);
    }
    else static if (is(Unqual!T == Duration))
    {
        if (path.length)
            return DqlResolution.unknown;
        sink(value.total!"hnsecs"());
        return DqlResolution.value;
    }
    else static if (isScalarKind(K))
    {
        if (path.length)
            return DqlResolution.unknown;
        sink(value);
        return DqlResolution.value;
    }
    else static if (K == TypeKind.pointer)
    {
        if (hops >= maxHops || value is null)
            return DqlResolution.absent;
        return resolveValue!(typeof(*value), suffix, Sink)(*value, path, sink, hops + 1);
    }
    else static if (K == TypeKind.sumType)
    {
        if (!path.length)
            return DqlResolution.value;
        alias Alternatives = TemplateArgsOf!T;
        DqlResolution result = DqlResolution.unknown;
        bool matched;
        static foreach (V; Alternatives)
        {{
            if (!matched)
            {
                size_t consumed = consume(path, variantNameOf!(V, suffix));
                static foreach (aliasName; variantAliasesOf!V)
                    if (!consumed)
                        consumed = consume(path, aliasName);
                if (consumed)
                {
                    matched = true;
                    bool isActive;
                    // One generic handler, so a single-alternative SumType
                    // matches exhaustively (a separate catch-all lambda
                    // would never match and fail the instantiation).
                    value.match!((ref const active) {
                        static if (is(Unqual!(typeof(active)) == V))
                        {
                            isActive = true;
                            result = resolveValue!(V, suffix, Sink)(active,
                                path[consumed .. $], sink, hops);
                        }
                    });
                    if (!isActive)
                        result = DqlResolution.absent;
                }
            }
        }}
        return result;
    }
    else static if (K == TypeKind.aggregate)
    {
        static if (!is(queryValueLikeGetter!T == void))
        {
            if (!path.length)
            {
                sink(propertyValue!(T, queryValueLikeGetter!T)(value));
                return DqlResolution.value;
            }
        }
        else static if (isTextSliceLike!T)
        {
            if (!path.length)
            {
                sink(value[]);
                return DqlResolution.value;
            }
        }
        else if (!path.length)
        {
            // A composite is always present, but nothing is handed over.
            return DqlResolution.value;
        }

        DqlResolution result = DqlResolution.unknown;
        bool matched;
        static foreach (i; 0 .. fieldCount!T)
        {
        // The schema's inclusion gate, mirrored: hidden storage does not
        // resolve even when the path spells its identifier correctly.
        static if (includeField!(T, i))
        {{
            alias F = fieldType!(T, i);
            static if (typeKindOf!F == TypeKind.sumType)
            {
                // Transparent sum field: the alternatives' segments attach
                // to this aggregate's address space, exactly as the schema
                // generated them.
                if (!matched)
                {
                    const sub = resolveValue!(F, suffix, Sink)(
                        value.tupleof[i], path, sink, hops);
                    if (sub != DqlResolution.unknown)
                    {
                        matched = true;
                        result = sub;
                    }
                }
            }
            else
            {
                if (!matched)
                {
                    size_t consumed = consume(path, fieldSegmentName!(T, i));
                    // Leaf fields answer their `@Aliases` spellings too —
                    // the same, and only the, spellings the schema lists.
                    static if (typeKindOf!F != TypeKind.sumType
                        && (isScalarKind(typeKindOf!F)
                            || is(Unqual!F == Nullable!U, U)
                            || is(Unqual!F == Duration)
                            || !is(queryValueLikeGetter!F == void)
                            || isTextSliceLike!F))
                        static foreach (aliasName; fieldAliasesOf!(T, i))
                            if (!consumed)
                                consumed = consume(path, aliasName);
                    if (consumed)
                    {
                        matched = true;
                        result = resolveValue!(F, suffix, Sink)(
                            value.tupleof[i], path[consumed .. $], sink,
                            hops);
                    }
                }
            }
        }}
        }
        static if (is(queryValueLikeGetter!T == void))
        {
            static foreach (getter; queryGetters!T)
            {{
                if (!matched)
                {
                    // The canonical spelling — `@WireName` overrides the
                    // identifier — or one of the getter's `@Aliases`.
                    size_t consumed = consume(path, getterName!getter);
                    static foreach (aliasName; getterAliasesOf!getter)
                        if (!consumed)
                            consumed = consume(path, aliasName);
                    if (consumed)
                    {
                        import sparkles.dql.schema : isSchemaLeaf;

                        matched = true;
                        alias R = ReturnType!getter;
                        static if (isSchemaLeaf!R)
                        {
                            auto val = propertyValue!(T, getter)(value);
                            result = resolveValue!(R, suffix, Sink)(val, path[consumed .. $], sink, hops + 1);
                        }
                        else
                            result = DqlResolution.unknown;
                    }
                }
            }}
        }
        return matched ? result : DqlResolution.unknown;
    }
    else static if (K == TypeKind.sequence)
    {
        if (!path.length)
        {
            static if (isStaticArray!T)
                return DqlResolution.value;
            else
                return value is null
                    ? DqlResolution.absent : DqlResolution.value;
        }
        size_t index;
        const consumed = consumeIndex(path, index);
        if (!consumed)
            return DqlResolution.unknown;
        if (index >= value.length)
            return DqlResolution.absent;
        return resolveValue!(typeof(value[index]), suffix, Sink)(
            value[index], path[consumed .. $], sink, hops);
    }
    else static if (K == TypeKind.associative)
    {
        if (!path.length)
            return value is null ? DqlResolution.absent : DqlResolution.value;
        return DqlResolution.unknown;
    }
    else
    {
        if (!path.length)
            return DqlResolution.value;
        return DqlResolution.unknown;
    }
}

/**
Resolves `path` against `subject` and invokes `sink` synchronously with the
addressed value. `sink` is a struct or closure callable with every leaf
type; the shell instantiates it per addressed type — no `void*`, no
registry.
*/
DqlResolution resolveDqlPath(Schema, Sink)(ref const Schema.Subject subject,
    scope const(char)[] path, scope Sink sink)
{
    return resolveValue!(Schema.Subject, Schema.strippedSuffix, Sink)(
        subject, path, sink, 0);
}

private bool categoryIn(T, string suffix, Seen...)(ref const T value,
    scope const(char)[] category) @safe pure nothrow @nogc
{
    alias K = typeKindOf!T;
    static if (K == TypeKind.sumType)
    {
        bool result;
        value.match!((auto ref active) {
            alias V = Unqual!(typeof(active));
            result = category == variantNameOf!(V, suffix);
            static foreach (aliasName; variantAliasesOf!V)
                result |= category == aliasName;
            // The schema collects categories from every alternative the
            // walk reaches, nested sums included — matching recurses into
            // the active alternative so those categories can come true.
            if (!result)
                result = categoryIn!(V, suffix, Seen, T)(active, category);
        });
        return result;
    }
    else static if (K == TypeKind.aggregate)
    {
        // Every field the schema walk descends can carry a nested sum —
        // aggregates included, not just direct sum fields. `Seen` keeps the
        // template recursion total on self-referential types, exactly like
        // the schema collector's list.
        static foreach (i; 0 .. fieldCount!T)
        {{
            alias F = fieldType!(T, i);
            static if (includeField!(T, i)
                && (typeKindOf!F == TypeKind.sumType
                    || typeKindOf!F == TypeKind.aggregate)
                && staticIndexOf!(F, Seen) < 0)
                if (categoryIn!(F, suffix, Seen, T)(
                        value.tupleof[i], category))
                    return true;
        }}
        return false;
    }
    else
        return false;
}

/// Whether `category` names the active `SumType` alternative of `subject`
/// (root or any transparent nested sum).
bool resolveDqlCategory(Schema)(ref const Schema.Subject subject,
    scope const(char)[] category) @safe pure nothrow @nogc
{
    return categoryIn!(Schema.Subject, Schema.strippedSuffix)(
        subject, category);
}

@("dql.resolve: transparent sums distinguish value, absent, and unknown")
@safe unittest
{
    import std.sumtype : SumType;

    struct AEvent
    {
        int value_;
    }

    struct BEvent
    {
        bool enabled;
    }

    alias Event = SumType!(AEvent, BEvent);
    alias Schema = DqlSchema!Event;
    Event event = AEvent(7);

    struct Take
    {
        int* output;
        void opCall(V)(in V) {}
        void opCall(in int v) { *output = v; }
    }

    int found;
    Take take;
    take.output = &found;

    assert(resolveDqlPath!Schema(event, "a.value_", take)
        == DqlResolution.value);
    assert(found == 7);
    assert(resolveDqlPath!Schema(event, "b.enabled", take)
        == DqlResolution.absent);
    assert(resolveDqlPath!Schema(event, "a.wrong", take)
        == DqlResolution.unknown);
    assert(resolveDqlPath!Schema(event, "missing", take)
        == DqlResolution.unknown);
}

@("dql.resolve: leaf fields and getters answer their aliases")
@safe unittest
{
    import std.sumtype : SumType;
    import sparkles.metadata : Aliases, WireName;
    import sparkles.dql.engine : DqlEngine;
    import sparkles.dql.eval : evalDql;
    import sparkles.dql.parser : parseDql;
    import sparkles.dql.schema : isDqlPath;

    struct WheelEvent
    {
        @Aliases("dy") int deltaY;
        private int raw_;

        @WireName("speed") @Aliases("velocity")
        @property int rawSpeed() const pure nothrow @nogc => raw_;
    }

    struct PadEvent { int p; }

    alias Subject = SumType!(WheelEvent, PadEvent);
    alias Schema = DqlSchema!Subject;

    // The schema lists the alias spellings on their leaf's entry…
    assert(isDqlPath!Schema("wheel.deltaY"));
    assert(isDqlPath!Schema("wheel.dy"));
    assert(isDqlPath!Schema("wheel.speed"));
    assert(isDqlPath!Schema("wheel.velocity"));
    assert(!isDqlPath!Schema("wheel.rawSpeed")); // @WireName replaced it

    // …and both walks accept them end to end.
    WheelEvent inner;
    inner.deltaY = 3;
    inner.raw_ = 7;
    Subject event = inner;

    DqlEngine engine;
    foreach (query; ["wheel.deltaY == 3", "wheel.dy == 3",
        "wheel.speed == 7", "wheel.velocity == 7"])
    {
        auto parsed = parseDql!Schema(engine, query);
        assert(parsed.hasValue, parsed.error.message);
        assert(evalDql!Schema(engine, parsed.value, event), query);
    }
}

@("dql.resolve: a name that is not an identifier prints quoted and resolves")
@safe unittest
{
    import std.sumtype : SumType;
    import sparkles.metadata : WireName;
    import sparkles.dql.engine : DqlEngine;
    import sparkles.dql.eval : evalDql;
    import sparkles.dql.parser : parseDql;
    import sparkles.dql.path : validateDqlPath;
    import sparkles.dql.schema : isDqlPath;

    struct Limits { int[2] range; }
    struct ToolEvent
    {
        @WireName("my.tool") int tool;
        @WireName("lim its") Limits limits;
    }

    struct PadEvent { int p; }

    alias Subject = SumType!(ToolEvent, PadEvent);
    alias Schema = DqlSchema!Subject;

    // Every printed schema path parses back, and names the quoted segment.
    foreach (ref const item; Schema.paths)
        assert(validateDqlPath(item.path).hasValue, item.path);
    assert(isDqlPath!Schema(`tool["my.tool"]`));
    assert(isDqlPath!Schema(`tool.["my.tool"]`));
    assert(isDqlPath!Schema(`["tool"]["my.tool"]`));
    assert(isDqlPath!Schema(`tool["lim its"].range[1]`));
    assert(!isDqlPath!Schema("tool.my.tool"));

    ToolEvent inner;
    inner.tool = 4;
    inner.limits.range = [1, 9];
    Subject event = inner;

    DqlEngine engine;
    foreach (query; [`tool["my.tool"] == 4`, `tool["lim its"].range[1] > 8`,
        `["tool"]["my\u002etool"] != 5`])
    {
        auto parsed = parseDql!Schema(engine, query);
        assert(parsed.hasValue, parsed.error.message);
        assert(evalDql!Schema(engine, parsed.value, event), query);
    }
}

@("dql.resolve: categories match in nested active alternatives")
@safe unittest
{
    import std.sumtype : SumType;
    import sparkles.dql.schema : isDqlCategory;

    struct RedEvent { int r; }
    struct BlueEvent { int b; }
    struct PadEvent { int p; }

    struct HostEvent
    {
        SumType!(RedEvent, BlueEvent) colour;
    }

    alias Subject = SumType!(HostEvent, PadEvent);
    alias Schema = DqlSchema!Subject;

    // The schema collects the nested alternatives as categories…
    assert(isDqlCategory!Schema("red"));
    assert(isDqlCategory!Schema("blue"));

    // …and matching them answers for the ACTIVE nested alternative.
    Subject red = HostEvent(SumType!(RedEvent, BlueEvent)(RedEvent(1)));
    assert(resolveDqlCategory!Schema(red, "host"));
    assert(resolveDqlCategory!Schema(red, "red"));
    assert(!resolveDqlCategory!Schema(red, "blue"));
    assert(!resolveDqlCategory!Schema(red, "pad"));

    Subject pad = PadEvent(9);
    assert(resolveDqlCategory!Schema(pad, "pad"));
    assert(!resolveDqlCategory!Schema(pad, "red"));

    // A sum buried one aggregate deeper is reached the same way the schema
    // walk reaches it.
    struct Nest { SumType!(RedEvent, BlueEvent) colour; }
    struct OuterEvent { Nest nest; }
    alias Deep = SumType!(OuterEvent, PadEvent);
    alias DeepSchema = DqlSchema!Deep;
    assert(isDqlCategory!DeepSchema("red"));

    Deep deep = OuterEvent(Nest(SumType!(RedEvent, BlueEvent)(RedEvent(1))));
    assert(resolveDqlCategory!DeepSchema(deep, "outer"));
    assert(resolveDqlCategory!DeepSchema(deep, "red"));
    assert(!resolveDqlCategory!DeepSchema(deep, "blue"));
}

@("dql.resolve: getters answer to their query name and const capability")
@safe unittest
{
    import std.sumtype : SumType;
    import sparkles.metadata : WireName;
    import sparkles.dql.schema : isDqlPath;

    struct KeyedEvent
    {
        int code;
        private char[8] text_;
        private ubyte length_;

        @WireName("text")
        @property const(char)[] rawText() const return pure nothrow @nogc
            => text_[0 .. length_];

        // Not const-readable: absent from schema AND resolver.
        @property int hot() pure nothrow @nogc => code++;
    }

    struct PadEvent { int p; }

    alias Schema = DqlSchema!(SumType!(KeyedEvent, PadEvent));

    // The schema publishes the @WireName spelling; the mutating getter and the
    // raw identifier of a renamed getter do not exist as paths.
    assert(isDqlPath!Schema("keyed.text"));
    assert(!isDqlPath!Schema("keyed.rawText"));
    assert(!isDqlPath!Schema("keyed.hot"));

    KeyedEvent inner;
    inner.text_[0 .. 5] = "hello";
    inner.length_ = 5;
    inner.code = 3;
    SumType!(KeyedEvent, PadEvent) event = inner;

    struct Match
    {
        bool* hit;
        void opCall(V)(in V) {}
        void opCall(scope const(char)[] v) { *hit = v == "hello"; }
    }

    bool hit;
    Match sink;
    sink.hit = &hit;

    // The resolver answers the same canonical spelling — and only it.
    assert(resolveDqlPath!Schema(event, "keyed.text", sink)
        == DqlResolution.value);
    assert(hit);
    assert(resolveDqlPath!Schema(event, "keyed.rawText", sink)
        == DqlResolution.unknown);
    assert(resolveDqlPath!Schema(event, "keyed.hot", sink)
        == DqlResolution.unknown);
}

@("dql.resolve: a single-alternative sum resolves")
@safe unittest
{
    import std.sumtype : SumType;
    import sparkles.dql.schema : isDqlPath;

    struct OnlyEvent { int n; }

    alias Schema = DqlSchema!(SumType!OnlyEvent);
    SumType!OnlyEvent event = OnlyEvent(5);

    struct Take
    {
        int* output;
        void opCall(V)(in V) {}
        void opCall(in int v) { *output = v; }
    }

    int found;
    Take take;
    take.output = &found;

    assert(isDqlPath!Schema("only.n"));
    assert(resolveDqlPath!Schema(event, "only.n", take)
        == DqlResolution.value);
    assert(found == 5);
}

@("dql.resolve: hidden storage neither appears in the schema nor resolves")
@safe unittest
{
    import std.sumtype : SumType;
    import sparkles.dql.schema : isDqlPath;

    struct GuardedEvent
    {
        int open;
        private int secret_ = 42;
    }

    struct PadEvent { int p; }

    alias Schema = DqlSchema!(SumType!(GuardedEvent, PadEvent));
    SumType!(GuardedEvent, PadEvent) event = GuardedEvent(7);

    struct Take
    {
        void opCall(V)(in V) @safe pure nothrow @nogc {}
    }

    Take take;
    assert(isDqlPath!Schema("guarded.open"));
    assert(!isDqlPath!Schema("guarded.secret_"));
    assert(resolveDqlPath!Schema(event, "guarded.open", take)
        == DqlResolution.value);
    // The resolver applies the same inclusion gate as the schema: spelling
    // the hidden field's identifier does not reach its storage.
    assert(resolveDqlPath!Schema(event, "guarded.secret_", take)
        == DqlResolution.unknown);
}

@("dql.resolve: value-like wrappers sink their property value")
@safe unittest
{
    struct InlineText
    {
        private char[16] bytes_;
        private ushort length_;

        @property const(char)[] value() const return pure nothrow @nogc
            => bytes_[0 .. length_];
    }

    struct Holder
    {
        InlineText text;
    }

    alias Schema = DqlSchema!Holder;
    InlineText inner;
    inner.bytes_[0 .. 5] = "hello";
    inner.length_ = 5;
    Holder holder;
    holder.text = inner;

    struct Match
    {
        bool* hit;
        void opCall(V)(in V) {}
        void opCall(scope const(char)[] v) { *hit = v == "hello"; }
    }

    bool hit;
    Match sink;
    sink.hit = &hit;

    assert(resolveDqlPath!Schema(holder, "text", sink)
        == DqlResolution.value);
    assert(hit);
}

@("dql.resolve: @property getters returning Duration and unit-tagged structs")
@safe unittest
{
    import core.time : Duration, msecs;
    import sparkles.dql.schema : DqlSchema;
    import sparkles.dql.ast : DqlUnitDef;

    struct MetricSize
    {
        private ulong raw_;
        static immutable DqlUnitDef[] dqlUnitTable = [
            DqlUnitDef("B", 1),
            DqlUnitDef("KiB", 1024),
        ];
        @property ulong value() const pure nothrow @nogc => raw_;
    }

    struct Subject
    {
        @property Duration elapsed() const pure nothrow @nogc => 250.msecs;
        @property MetricSize size() const pure nothrow @nogc => MetricSize(2048);
    }

    alias Schema = DqlSchema!Subject;
    Subject s;

    bool sawDuration;
    bool sawUnit;
    struct Sink
    {
        bool* dHit;
        bool* uHit;
        void opCall(V)(in V) {}
        void opCall(long hnsecs) { *dHit = hnsecs == 250.msecs.total!"hnsecs"(); }
        void opCall(ulong bytes) { *uHit = bytes == 2048; }
    }

    Sink sink;
    sink.dHit = &sawDuration;
    sink.uHit = &sawUnit;

    assert(resolveDqlPath!Schema(s, "elapsed", sink) == DqlResolution.value);
    assert(sawDuration);
    assert(resolveDqlPath!Schema(s, "size", sink) == DqlResolution.value);
    assert(sawUnit);
}

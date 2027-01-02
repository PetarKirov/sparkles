/**
JSON codec for `sparkles:wired`.

Defines the `Json` format marker and the `Expected`-based encode/decode
surface (`toJSON` / `fromJSON` / `writeJSON`), driving enum, aggregate, and
container handling through the `sparkles.wired.policy` resolvers under the
`Json` tag. Encoding and decoding never throw — a failure is captured as
the `JsonError` payload of the returned `Expected`
(`docs/specs/wired/SPEC.md` §9, §11.6).

The codec runs on the native arena engine (document model, reader, writer —
SPEC §11); `std.json.JSONValue` remains only as the owned generic-JSON
passthrough type (§4.2) and a one-release `fromJSON` compatibility shim.
*/
module sparkles.wired.json.codec;

import std.datetime.systime : SysTime;
import std.json : JSONType, JSONValue;
import std.sumtype : isSumType, match, SumType;
import std.traits : isFloatingPoint, isIntegral, isSomeChar, OriginalType,
    TemplateArgsOf, Unqual;
import std.typecons : Nullable, Ternary;

import sparkles.base.expected : Expected, ok, err;
version (Have_optional)
{
    import optional : Optional, some;
}
else
{
    private struct _WiredDisabledOptional(T) {}
    private alias Optional = _WiredDisabledOptional;
    private _WiredDisabledOptional!T some(T)(auto ref T) { assert(0); }
}

import sparkles.wired.policy;
import sparkles.wired.schema : NodeKind;
import sparkles.wired.walk : WireWalk;
public import sparkles.wired.presence : Decoded, WireFieldSet;
import sparkles.base.text.case_style : CaseStyle;
import sparkles.base.text.enums : enumFromValue;

/// The JSON format marker. `@Wire*` UDAs tagged `!Json` apply under this format;
/// untagged (`AnyFormat`) UDAs apply too (§3).
struct Json
{
}

/// Alias for the encode/decode result: a value or a `JsonError` describing
/// the failure — the backend never throws (§9, §11.6).
alias JsonResult(T) = Expected!(T, JsonError);

/// The text type `toJSON` returns: small documents stay in the inline
/// buffer, larger ones spill to `pureMalloc` — no GC either way.
alias JsonString = SharedBuffer!(char, 256);

// ─────────────────────────────────────────────────────────────────────────────
// Encoding
// ─────────────────────────────────────────────────────────────────────────────

/// Encodes `value` as minified JSON text under the `Json` format, without
/// throwing (§11.6). The writer-based $(LREF writeJSON) is the primary
/// form; this convenience wrapper renders into a $(LREF JsonString).
Expected!(JsonString, JsonError) toJSON(T)(const T value)
{
    JsonString buf;
    auto r = encodeNative!(JsonWriteOptions.init, lexicalLess)(value, buf, 0);
    if (r.failed)
        return err!JsonString(r.error);
    return ok!JsonError(buf);
}

// ─────────────────────────────────────────────────────────────────────────────
// File helpers
// ─────────────────────────────────────────────────────────────────────────────

/// Reads UTF-8 from `path`, parses it with the native engine, and decodes
/// it into a `T` — without throwing (§4.1). The error identifies the
/// failing stage: I/O failures are `fileRead`-stage errors; parse and
/// decode failures keep their stage and path, with the file recorded for
/// the rendered message.
Expected!(T, JsonError) readJSONFile(T)(string path)
{
    import std.file : readText;

    string text;
    try
        text = sharingRetried!(() => readText(path));
    catch (Exception e)
    {
        JsonError fe;
        fe.stage = JsonStage.fileRead;
        fe.filePath ~= path;
        fe.reason = e.msg;
        return err!T(fe);
    }

    auto r = fromJSON!T(text);
    if (r.hasError)
    {
        auto fe = r.error;
        fe.filePath ~= path;
        return err!T(fe);
    }
    return r;
}

// How many staging names `writeJSONFile` has taken, whatever it is instantiated with.
private shared uint stagingNames;

// Runs `op`, a file operation. On Windows a file that another handle holds
// open without the sharing `op` needs (a reader, while a writer renames over
// it, or a rename, while another reads it) refuses `op` with access denied or
// a sharing violation until that handle closes, so `op` is repeated for a
// short while (about two seconds); POSIX has no such refusal. Any other
// failure throws at once.
private auto sharingRetried(alias op)()
{
    version (Windows)
    {
        import core.sys.windows.winerror : ERROR_ACCESS_DENIED, ERROR_SHARING_VIOLATION;
        import core.thread : Thread;
        import core.time : msecs;
        import std.file : FileException;

        foreach (attempt; 0 .. 200)
        {
            try
                return op();
            catch (FileException e)
            {
                if (e.errno != ERROR_ACCESS_DENIED && e.errno != ERROR_SHARING_VIOLATION)
                    throw e;
            }
            () @trusted { Thread.sleep(attempt < 20 ? 1.msecs : 10.msecs); }();
        }
    }
    return op();
}

/// Encodes `value` and writes it to `path` atomically (temp file in the
/// same directory + rename) with a trailing newline, creating missing
/// parent directories — without throwing (§4.1). `opts` and `keyLess`
/// select the on-disk layout at compile time and default to the SPEC
/// §11.4 pretty form (2-space indent, `": "`, LF, declaration order);
/// pass `JsonWriteOptions.init` for minified output. Pinning them
/// explicitly is what keeps a file's diff stable across wired releases.
Expected!(void, JsonError) writeJSONFile(
    JsonWriteOptions opts = JsonWriteOptions(pretty: true),
    alias keyLess = lexicalLess, T)(const T value, string path)
{
    import core.atomic : atomicOp;
    import std.conv : text;
    import std.file : exists, mkdirRecurse, remove, rename, write;
    import std.path : dirName;
    import std.process : thisProcessID;

    // Staged whole, then written in one go — the buffer dies with the call,
    // so it spills to its own heap block rather than the GC.
    SharedBuffer!(char, 4096) buf;
    auto enc = writeJSON!(opts, keyLess)(value, buf);
    if (enc.hasError)
    {
        auto fe = enc.error;
        fe.filePath ~= path;
        return err!void(fe);
    }
    buf ~= '\n';

    JsonError ioError(string reason)
    {
        JsonError fe;
        fe.stage = JsonStage.fileWrite;
        fe.filePath ~= path;
        fe.reason = reason;
        return fe;
    }

    const dir = path.dirName;
    try
    {
        if (dir.length && dir != ".")
            mkdirRecurse(dir);
    }
    catch (Exception e)
        return err!void(ioError(e.msg));

    // A name of this call's own, beside the file: two writers of one path
    // must not share it, or one could rename what the other is writing.
    const tmp = text(path, ".wired-", thisProcessID, "-", atomicOp!"+="(stagingNames, 1), ".tmp");
    try
    {
        scope (failure)
            if (exists(tmp))
                remove(tmp);
        write(tmp, buf[]);
        sharingRetried!(() => rename(tmp, path));
    }
    catch (Exception e)
        return err!void(ioError(e.msg));

    return ok!JsonError();
}

// ─────────────────────────────────────────────────────────────────────────────
// Decoding
// ─────────────────────────────────────────────────────────────────────────────

/// Decodes a `JSONValue` into a `T` — the one-release compatibility shim
/// (§11.6): the value is rendered to text and decoded by the native
/// engine, so behavior matches `fromJSON!T(text)` exactly.
Expected!(T, JsonError) fromJSON(T)(JSONValue json)
{
    import std.json : JSONOptions;

    string text;
    try
        text = json.toString(JSONOptions.doNotEscapeSlashes);
    catch (Exception e)
    {
        JsonError fe;
        fe.stage = JsonStage.encode;
        fe.targetType = "JSONValue";
        fe.reason = "value is not representable as JSON text";
        return err!T(fe);
    }
    return fromJSON!T(text);
}

/// True when an ISO-8601 extended timestamp carries an explicit zone — a `Z` or a
/// numeric `±HH:MM` offset in the time portion (after the `T`). §4.4 rejects
/// offsetless timestamps.
private bool hasZoneOffset(string s)
{
    import std.string : indexOf;
    import std.algorithm : canFind;

    const t = s.indexOf('T');
    if (t < 0)
        return false;
    const time = s[t + 1 .. $];
    return time.canFind('Z') || time.canFind('+') || time.canFind('-');
}

/// True for the null-aware wrapper types whose empty value maps to JSON `null`
/// and whose missing key decodes to that empty value (§4.5).
private enum bool isNullAware(V) =
    is(V == Nullable!N, N) || is(V == Optional!O, O) || is(V == Ternary);

/// Whether a null-aware value is empty — the `WireSkip.whenEmpty` test (§5.4).
/// Keyed by the value type alone so same-typed fields share one instantiation;
/// the `never` and `whenDefault` policies are handled inline in `encodeStruct`.
private bool isEmptyValue(V)(const V value)
{
    static if (is(V == Nullable!N, N))
        return value.isNull;
    else static if (is(V == Optional!O, O))
        return value.empty;
    else static if (is(V == Ternary))
        return value == Ternary.unknown;
    else
        return false;
}

/// Duck-types the `expected` result so a converter may return either a plain
/// value or an `Expected!(Value, Exception)` (§8).
private enum bool isExpectedLike(X) =
    __traits(hasMember, X, "hasValue") && __traits(hasMember, X, "hasError")
    && __traits(hasMember, X, "value") && __traits(hasMember, X, "error");

/// The JSON object-key text for an associative-array key: a `string` verbatim,
/// a type carrying a type-level `@WireConvert` by its converter's `to`, or an
/// enum by its resolved name / underlying-value text (§7).
private string aaKeyText(K, Root, size_t nodeIndex)(K k)
{
    alias walk = WireWalk!(Json, Root);
    enum node = walk.node!nodeIndex;

    static if (is(K == string))
        return k;
    else static if (hasConvert!(Json, K))
    {
        alias Conv = convertOf!(Json, K);
        static assert(!is(Conv.to == void),
            "wired: a deserialize-only @WireConvert cannot render the AA key "
            ~ K.stringof);
        // Unlike a value position, a key has no error channel on encode: the
        // converter's `to` must render a valid in-memory key totally, so an
        // Expected-shaped `to` is rejected here rather than asserted at run
        // time.
        static assert(is(typeof(Conv.to(K.init)) : string),
            "wired: an AA-key @WireConvert must render to string, not "
            ~ typeof(Conv.to(K.init)).stringof);
        return Conv.to(k);
    }
    else static if (is(K == enum))
    {
        enum repr = node.policy.repr;
        static if (repr == Repr.name)
        {
            alias names = wireNames!(Json, K, node.policy.caseStyle);
            static foreach (i, m; __traits(allMembers, K))
                if (k == __traits(getMember, K, m))
                    return names[i];
            assert(0, "aaKeyText: value is not a declared enum member");
        }
        else
        {
            auto orig = cast(OriginalType!K) k;
            static if (is(OriginalType!K == string))
                return orig;
            else
            {
                import std.conv : to;
                return orig.to!string;
            }
        }
    }
    else
        static assert(false, "wired: associative-array keys must be string, enum, or a type carrying @WireConvert, not " ~ K.stringof);
}

/// The comma-joined resolved member names of `E` under `Json` at case `style`,
/// for the `"expected one of: …"` decode-error context.
private template nameList(E, CaseStyle style)
if (is(E == enum))
{
    enum string nameList = () {
        string s;
        foreach (i, n; wireNames!(Json, E, style))
        {
            if (i)
                s ~= ", ";
            s ~= n;
        }
        return s;
    }();
}

// ─────────────────────────────────────────────────────────────────────────────
// Native engine surface (SPEC §11.6 stage 1 — additive)
// ─────────────────────────────────────────────────────────────────────────────
//
// The `JsonError`-native walks over the arena engine's borrowed views.
// The Exception/JSONValue surface above remains until the switch-over
// milestone; consumers instantiate only what they call. The walk keeps
// a flat result channel (no per-node `Expected`) while node dispatch, child
// traversal, and policy lookup come from the reified schema cursor.

import sparkles.base.buffer : SharedBuffer, checkWriter;
import sparkles.wired.json.document : JsonKind, JsonValue;
import sparkles.wired.json.error : JsonError, JsonStage, kindText,
    parseStageError;
import sparkles.wired.json.reader : parseJsonDocument;
import sparkles.wired.json.writer : JsonWriteOptions, KeyOrder, lexicalLess,
    newlineIndent, writeJsonString, writeJsonText;

/// Decodes JSON text straight into a `T` — parse (arena engine) + native
/// view walk, no intermediate `JSONValue`. The `JsonError` renders the
/// SPEC §9 contract (parse-stage failures carry line/column).
Expected!(T, JsonError) fromJSON(T)(scope const(char)[] text)
{
    auto parsed = parseJsonDocument(text);
    if (parsed.hasError)
        return err!T(parseStageError(parsed.error, text));
    JsonError decodeFailure;
    auto r = decodeNative!T(parsed.document.root, decodeFailure);
    if (r.failed)
        return err!T(decodeFailure);
    return ok!JsonError(r.value);
}

/// Decodes one parsed subtree (a borrowed view) into a `T`.
Expected!(T, JsonError) fromJSON(T)(scope JsonValue view)
{
    JsonError decodeFailure;
    auto r = decodeNative!T(view, decodeFailure);
    if (r.failed)
        return err!T(decodeFailure);
    return ok!JsonError(r.value);
}

/// Writers of one path at once: every read of it finds a whole document, no
/// write fails, and no staging file is left.
@("wired.json.writeJSONFile.concurrentWriters")
@system unittest
{
    import core.atomic : atomicLoad, atomicOp;
    import core.thread : Thread;
    import std.conv : text;
    import std.file : dirEntries, mkdirRecurse, rmdirRecurse, SpanMode, tempDir;
    import std.path : buildPath;
    import std.process : thisProcessID;
    import std.range : walkLength;

    // Each writer's own type: the staging names are shared by every instance.
    static struct Doc { int[] numbers; }
    static struct Other { int[] numbers; }
    auto other = Other(new int[](2000));
    const dir = buildPath(tempDir, text("wired-concurrent-", thisProcessID));
    mkdirRecurse(dir);
    scope (exit)
        rmdirRecurse(dir);
    const path = buildPath(dir, "doc.json");
    auto doc = Doc(new int[](2000));
    // Every instance takes its names from the one counter.
    const taken = stagingNames.atomicLoad;
    assert(!writeJSONFile(doc, path).hasError && !writeJSONFile(other, path).hasError);
    assert(stagingNames.atomicLoad >= taken + 2);
    shared uint failed;
    Thread[] threads;
    foreach (_; 0 .. 4)
        threads ~= new Thread({
            foreach (_; 0 .. 100)
                if (writeJSONFile(doc, path).hasError || writeJSONFile(other, path).hasError
                    || readJSONFile!Doc(path).hasError)
                    failed.atomicOp!"+="(1);
        }).start();
    foreach (t; threads)
        t.join();
    assert(failed.atomicLoad == 0, text(failed.atomicLoad));
    assert(dirEntries(dir, SpanMode.shallow).walkLength == 1);
}

/// Shared aliases/defaults/checks and opt-in presence use one policy vocabulary.
@("wired.json.sharedMetadataAndPresence")
@system unittest
{
    static struct Settings
    {
        @WireAlias!Json("old") @WireDefault!Json(7)
        @WireOptional(WireSkip.whenDefault) @WireCheck!(isBetween!(1, 9)) int count;
    }
    const absent = fromJSON!(Decoded!Settings)("{}");
    assert(absent.hasValue && absent.value.value.count == 7);
    assert(!absent.value.present.has!"count");
    const explicitDefault = fromJSON!(Decoded!Settings)(`{"old":7}`);
    assert(explicitDefault.hasValue && explicitDefault.value.present.has!"count");
    const text = toJSON(explicitDefault.value);
    assert(text.hasValue && text.value[] == "{}");
    assert(fromJSON!Settings(`{"count":0}`).hasError);
}

/// Streams `value` as JSON into any output range — the primary encode
/// API (SPEC §11.6): no intermediate document, no GC on the success path
/// beyond what `T`'s own iteration requires. `opts` selects minified
/// (default) or pretty rendering and the key order at compile time;
/// `keyLess` is the comparator applied wherever keys sort (§11.4).
Expected!(void, JsonError) writeJSON(JsonWriteOptions opts = JsonWriteOptions.init,
    alias keyLess = lexicalLess, T, Writer)(const T value, ref Writer w)
{
    auto r = encodeNative!(opts, keyLess)(value, w, 0);
    if (r.failed)
        return err!void(r.error);
    return ok!JsonError();
}

/// Internal walk result on the native channel: flat struct, no
/// per-node `Expected` instantiations (the `Res` lesson above).
private struct NRes(T)
{
    bool failed;
    static if (!is(T == void))
        T value;
}

private NRes!T nOk(T)(T value) => NRes!T(false, value);

private NRes!T nFail(T)(ref JsonError failure, JsonError e)
{
    failure = e;
    return NRes!T(true);
}

private NRes!T nFailed(T)() => NRes!T(true);

/// Builds a leaf decode error: target/kind/reason (+ a compact value
/// summary when the view is a scalar).
private JsonError decodeError(T)(scope JsonValue v, string reason)
{
    JsonError e;
    e.stage = JsonStage.decode;
    e.targetType = T.stringof;
    e.reason = reason;
    e.actualKind = v.kind;
    summarizeInto(v, e);
    return e;
}

/// Fills `e.valueSummary` with a short rendering of a scalar view.
private void summarizeInto(scope JsonValue v, ref JsonError e) @safe pure nothrow @nogc
{
    import sparkles.base.text.float_conv : formatShortestDouble;
    import sparkles.base.text.writers : writeInteger;

    final switch (v.kind) with (JsonKind)
    {
    case string_:
        {
            const s = v.str;
            e.valueSummary ~= '"';
            const cut = s.length > 20 ? 20 : s.length;
            foreach (c; s[0 .. cut])
                e.valueSummary ~= (c < 0x20 ? ' ' : c);
            if (cut < s.length)
                e.valueSummary ~= "…";
            e.valueSummary ~= '"';
            break;
        }
    case integer:
        writeInteger(e.valueSummary, v.integer);
        break;
    case uinteger:
        writeInteger(e.valueSummary, v.uinteger);
        break;
    case floating:
        {
            char[40] buf = void;
            const len = formatShortestDouble(buf[], v.floating);
            e.valueSummary ~= buf[0 .. len];
            break;
        }
    case rawNumber:
        {
            const s = v.raw;
            const cut = s.length > 24 ? 24 : s.length;
            e.valueSummary ~= s[0 .. cut];
            break;
        }
    case none, null_, bool_, array, object:
        break; // kind name alone is enough
    }
}

/// The recursive native decode walk (mirrors `decodeImpl` over views).
private NRes!T decodeNative(T, Root = T, size_t nodeIndex = 0)(
    scope JsonValue v, ref JsonError failure)
{
    alias U = Unqual!T;
    alias walk = WireWalk!(Json, Root);
    enum node = walk.node!nodeIndex;

    static if (is(U == Decoded!Value, Value))
    {
        auto decoded = decodeNative!Value(v, failure);
        if (decoded.failed)
            return nFailed!T();
        T result;
        result.value = decoded.value;
        alias policies = WireWalk!(Json, Value).childPolicies!0;
        foreach (member; v.byKeyValue)
            static foreach (i; 0 .. policies.length)
            {
                if (fieldKeyEquals!(policies[i].key)(member.key))
                    result.present.include(i);
                static foreach (alias_; policies[i].aliases)
                    if (fieldKeyEquals!alias_(member.key))
                        result.present.include(i);
            }
        return nOk(result);
    }
    else static if (node.kind == NodeKind.passthrough)
        return nOk(toStdJson(v)); // §4.2 passthrough: materialize the subtree

    else static if (node.kind == NodeKind.converted)
        return decodeViaNative!(convertOf!(Json, U), U, Root, nodeIndex)(v, failure);

    else static if (node.kind == NodeKind.scalar && is(U == bool))
    {
        if (v.kind != JsonKind.bool_)
            return nFail!T(failure, decodeError!T(v, "expected a JSON boolean"));
        return nOk(v.boolean);
    }

    else static if (node.kind == NodeKind.scalar && is(U == string))
    {
        if (v.kind != JsonKind.string_)
            return nFail!T(failure, decodeError!T(v, "expected a JSON string"));
        return nOk(v.str.idup); // borrowed view → owned string
    }

    else static if (node.kind == NodeKind.enumeration)
        return decodeEnumNative!(U, node.policy.repr, node.policy.caseStyle)(
            v, failure);

    else static if (node.kind == NodeKind.scalar && isIntegral!U)
        return decodeIntegralNative!T(v, failure);

    else static if (node.kind == NodeKind.scalar && isFloatingPoint!U)
    {
        switch (v.kind) with (JsonKind)
        {
        case floating:
            return nOk(cast(T) v.floating);
        case integer:
            return nOk(cast(T) v.integer);
        case uinteger:
            return nOk(cast(T) v.uinteger);
        default:
            return nFail!T(failure, decodeError!T(v, "expected a JSON number"));
        }
    }

    else static if (node.kind == NodeKind.staticArray)
    {
        alias E = typeof(U.init[0]);
        static if (isSomeChar!E)
        {
            if (v.kind != JsonKind.string_)
                return nFail!T(failure, decodeError!T(v, "expected a JSON string"));
            import std.conv : to;

            try
            {
                auto decoded = v.str.to!(E[]);
                if (decoded.length != U.length)
                    return nFail!T(failure,
                        decodeError!T(v, "expected exactly " ~ U.length.stringof
                            ~ " character code units"));
                U result;
                result[] = decoded[];
                return nOk(result);
            }
            catch (Exception)
                return nFail!T(failure,
                    decodeError!T(v, "string does not fit the character type"));
        }
        else
        {
            if (v.kind != JsonKind.array)
                return nFail!T(failure, decodeError!T(v, "expected a JSON array"));
            if (v.length != U.length)
                return nFail!T(failure,
                    decodeError!T(v, "expected exactly " ~ U.length.stringof
                        ~ " elements"));
            U result;
            size_t idx;
            foreach (elem; v.byElement)
            {
                auto r = decodeNative!(E, Root, walk.child!(nodeIndex, 0))(
                    elem, failure);
                if (r.failed)
                {
                    failure.prependIndex(idx);
                    return nFailed!T();
                }
                result[idx++] = r.value;
            }
            return nOk(result);
        }
    }

    else static if (node.kind == NodeKind.sequence && is(U == E[], E))
    {
        static if (isSomeChar!E)
        {
            if (v.kind != JsonKind.string_)
                return nFail!T(failure, decodeError!T(v, "expected a JSON string"));
            import std.conv : to;

            try
                return nOk(v.str.to!U);
            catch (Exception)
                return nFail!T(failure,
                    decodeError!T(v, "string does not fit the character type"));
        }
        else
        {
            if (v.kind != JsonKind.array)
                return nFail!T(failure, decodeError!T(v, "expected a JSON array"));
            U result;
            result.reserve(v.length);
            size_t idx;
            foreach (elem; v.byElement)
            {
                auto r = decodeNative!(E, Root, walk.child!(nodeIndex, 0))(
                    elem, failure);
                if (r.failed)
                {
                    failure.prependIndex(idx);
                    return nFailed!T();
                }
                result ~= r.value;
                idx++;
            }
            return nOk(result);
        }
    }

    else static if (node.kind == NodeKind.map)
        return decodeAANative!(U, Root, nodeIndex)(v, failure);

    else static if (node.kind == NodeKind.nullAware && is(U == Nullable!N, N))
    {
        if (v.kind == JsonKind.null_)
            return nOk(U.init);
        auto r = decodeNative!(N, Root, walk.child!(nodeIndex, 0))(v, failure);
        if (r.failed)
            return nFailed!T();
        return nOk(U(r.value));
    }

    else static if (node.kind == NodeKind.nullAware && is(U == Optional!N, N))
    {
        if (v.kind == JsonKind.null_)
            return nOk(U.init);
        auto r = decodeNative!(N, Root, walk.child!(nodeIndex, 0))(v, failure);
        if (r.failed)
            return nFailed!T();
        return nOk(some(r.value));
    }

    else static if (node.kind == NodeKind.nullAware && is(U == Ternary))
    {
        switch (v.kind) with (JsonKind)
        {
        case null_:
            return nOk(Ternary.unknown);
        case bool_:
            return nOk(v.boolean ? Ternary.yes : Ternary.no);
        default:
            return nFail!T(failure,
                decodeError!T(v, "expected null, true, or false"));
        }
    }

    else static if (node.kind == NodeKind.scalar && is(U == SysTime))
    {
        if (v.kind != JsonKind.string_)
            return nFail!T(failure, decodeError!T(v, "expected a JSON string"));
        const s = v.str;
        if (!hasZoneOffset(cast(string) s))
            return nFail!T(failure, decodeError!T(v,
                "timestamp must include an explicit UTC marker or offset"));
        try
            return nOk(SysTime.fromISOExtString(s).toUTC);
        catch (Exception e)
            return nFail!T(failure,
                decodeError!T(v, "not an ISO-8601 extended timestamp"));
    }

    else static if (node.kind == NodeKind.unionType)
        return decodeSumTypeNative!(U, node.policy.field.match, Root, nodeIndex)(
            v, failure);

    else static if (node.kind == NodeKind.aggregate)
        return decodeStructNative!(T, Root, nodeIndex)(v, failure);

    else
        static assert(false, "wired: unsupported type for fromJSON: " ~ T.stringof);
}

/**
Internal scalar input assembly at an original root/schema site.
The caller owns `owner`; its capture function copies string bytes directly
into that owner's storage. Ordinary `fromJSON` keeps its existing owned
string decoder and does not use this seam.
*/
package(sparkles.wired) bool decodeOwnedScalarAt(
    T, Root, size_t nodeIndex, Owner, CaptureError, alias captureString)(
    scope JsonValue view, ref T value, ref JsonError failure,
    ref Owner owner, ref CaptureError captureFailure)
{
    alias walk = WireWalk!(Json, Root);
    enum node = walk.node!nodeIndex;
    static assert(node.kind != NodeKind.converted,
        "wired.config: WireConvert is unsupported at " ~ Root.stringof
            ~ " schema site " ~ nodeIndex.stringof);

    static if (is(T == string))
    {
        if (view.kind != JsonKind.string_)
        {
            failure = decodeError!T(view, "expected a JSON string");
            return false;
        }
        captureFailure = captureString(owner, view.str, value);
        return captureFailure.kind == typeof(captureFailure.kind).none;
    }
    else static if (is(T == Nullable!V, V))
    {
        if (view.kind == JsonKind.null_)
        {
            value = T.init;
            return true;
        }
        V contained;
        if (!decodeOwnedScalarAt!(V, Root, walk.child!(nodeIndex, 0),
                Owner, CaptureError, captureString)(
                view, contained, failure, owner, captureFailure))
            return false;
        value = T(contained);
        return true;
    }
    else
    {
        auto decoded = decodeNative!(T, Root, nodeIndex)(view, failure);
        if (decoded.failed)
            return false;
        value = decoded.value;
        return true;
    }
}

private NRes!T decodeIntegralNative(T)(scope JsonValue v, ref JsonError failure)
{
    // The reader classifies exactly: integer fits long, uinteger only ulong.
    if (v.kind == JsonKind.integer)
    {
        const x = v.integer;
        static if (__traits(isUnsigned, T))
        {
            if (x < 0 || x > T.max)
                return nFail!T(failure, decodeError!T(v, "value out of range"));
        }
        else
        {
            if (x < T.min || x > T.max)
                return nFail!T(failure, decodeError!T(v, "value out of range"));
        }
        return nOk(cast(T) x);
    }
    if (v.kind == JsonKind.uinteger)
    {
        const x = v.uinteger;
        if (x > T.max)
            return nFail!T(failure, decodeError!T(v, "value out of range"));
        return nOk(cast(T) x);
    }
    return nFail!T(failure, decodeError!T(v, "expected an integer"));
}

private NRes!E decodeEnumNative(E, Repr repr, CaseStyle style)(
    scope JsonValue v, ref JsonError failure)
if (is(E == enum))
{
    static if (repr == Repr.value)
    {
        auto orig = decodeNative!(OriginalType!E)(v, failure);
        if (orig.failed)
        {
            failure.targetType = E.stringof;
            return nFailed!E();
        }
        auto member = enumFromValue!E(orig.value);
        if (member.hasError)
            return nFail!E(failure, decodeError!E(v, member.error.context));
        return nOk(member.value);
    }
    else
    {
        if (v.kind != JsonKind.string_)
            return nFail!E(failure, decodeError!E(v, "expected a JSON string"));

        alias names = wireNames!(Json, E, style);
        static foreach (i, m; __traits(allMembers, E))
            if (v.str == names[i])
                return nOk(__traits(getMember, E, m));

        return nFail!E(failure,
            decodeError!E(v, "expected one of: " ~ nameList!(E, style)));
    }
}

/// Whether field `i` is the first policy with its key length. Used to emit
/// one integral switch case per distinct length at compile time.
private enum bool firstFieldKeyLength(alias policies, size_t i) = () {
    static foreach (j; 0 .. i)
        if (policies[j].key.length == policies[i].key.length)
            return false;
    return true;
}();

/**
Compares a runtime key with a compile-time literal in fixed scalar words.

The language runtime's string switch reaches libc `memcmp` even for the short
JSON field names that dominate typed decode. Once a length bucket matches,
constant-sized `memcpy` calls lower to one or two integer loads with no call.
*/
private bool fieldKeyEquals(string expected)(scope const(char)[] actual)
    @trusted pure nothrow @nogc
{
    pragma(inline, true);
    if (actual.length != expected.length)
        return false;

    import core.stdc.string : memcpy;

    static foreach (wordIndex; 0 .. expected.length / 8)
    {{
        enum offset = wordIndex * 8;
        enum ulong wanted = () {
            ulong word;
            static foreach (j; 0 .. 8)
                word |= cast(ulong) cast(ubyte) expected[offset + j] << (j * 8);
            return word;
        }();
        ulong got;
        memcpy(&got, actual.ptr + offset, 8);
        if (got != wanted)
            return false;
    }}

    enum tail = expected.length % 8;
    static if (tail != 0)
    {{
        enum offset = expected.length - tail;
        enum ulong wanted = () {
            ulong word;
            static foreach (j; 0 .. tail)
                word |= cast(ulong) cast(ubyte) expected[offset + j] << (j * 8);
            return word;
        }();
        ulong got = 0;
        memcpy(&got, actual.ptr + offset, tail);
        if (got != wanted)
            return false;
    }}
    return true;
}

/// Single-pass struct decode: one `byKeyValue` walk with a compile-time
/// length switch over the resolved field keys and a seen-mask for the
/// required-field check — unknown keys hop over their extent for free
/// (the old walk did one object lookup per field instead).
private NRes!T decodeStructNative(T, Root, size_t nodeIndex)(
    scope JsonValue v, ref JsonError failure)
if (is(T == struct))
{
    if (v.kind != JsonKind.object)
        return nFail!T(failure, decodeError!T(v, "expected a JSON object"));

    alias walk = WireWalk!(Json, Root);
    alias policies = walk.childPolicies!nodeIndex;
    enum aggregate = walk.node!nodeIndex;
    static assert(aggregate.edgeCount == policies.length);
    T result;
    bool[policies.length > 0 ? policies.length : 1] seen;

    foreach (m; v.byKeyValue)
    {
        scope const(char)[] dispatchKey = m.key;
        static foreach (i; 0 .. policies.length)
            static foreach (alias_; policies[i].aliases)
                if (fieldKeyEquals!alias_(m.key))
                    dispatchKey = policies[i].key;
        fieldDispatch: switch (dispatchKey.length)
        {
            static foreach (i; 0 .. policies.length)
            {
                static if (firstFieldKeyLength!(policies, i))
                case policies[i].key.length:
                static foreach (j; 0 .. policies.length)
                {
                    static if (policies[j].key.length == policies[i].key.length)
                    {
                        if (fieldKeyEquals!(policies[j].key)(dispatchKey))
                        {
                            alias V = typeof(T.tupleof[j]);

                            static if (policies[j].optional
                                && policies[j].onInvalid == WireInvalid.nullIsAbsent)
                                if (m.value.kind == JsonKind.null_)
                                {
                                    result.tupleof[j] = wireDefault!(Json, T, j)();
                                    seen[j] = true;
                                    break fieldDispatch;
                                }

                            enum child = walk.child!(nodeIndex, j);
                            enum childNode = walk.schema.nodes[child];
                            static if (childNode.kind == NodeKind.converted)
                                auto r = decodeViaNative!(
                                    convertOf!(Json, T.tupleof[j], V), V,
                                    Root, child)(
                                    m.value, failure);
                            else
                                auto r = decodeNative!(V, Root, child)(m.value, failure);

                            if (r.failed)
                            {
                                // Present but invalid under `useDefault`
                                // keeps the default (§5.4); otherwise
                                // propagate with the field path.
                                static if (!(policies[j].optional
                                        && policies[j].onInvalid
                                            == WireInvalid.useDefault))
                                {
                                    failure.prependKey(policies[j].key);
                                    return nFailed!T();
                                }
                                else
                                    result.tupleof[j] = wireDefault!(Json, T, j)();
                            }
                            else
                                result.tupleof[j] = r.value;
                            seen[j] = true;
                            break fieldDispatch;
                        }
                    }
                }
                break fieldDispatch;
            }
        default:
            break; // unknown key: skipped (extent hop)
        }
    }

    static foreach (i; 0 .. policies.length)
    {{
        alias V = typeof(T.tupleof[i]);
        static if (policies[i].hasDefault)
            if (!seen[i])
                result.tupleof[i] = wireDefault!(Json, T, i)();
        static if (!(isNullAware!V || policies[i].optional))
        {
            if (!seen[i])
            {
                JsonError e;
                e.stage = JsonStage.decode;
                e.targetType = T.stringof;
                e.reason = "missing required field";
                e.prependKey(policies[i].key);
                return nFail!T(failure, e);
            }
        }
        static if (hasWireChecks!(Json, T.tupleof[i]))
            foreach (check; wireCheckFailures!(Json, T.tupleof[i])(result.tupleof[i]))
            {
                auto error = decodeError!V(v, check.reason);
                error.path ~= check.path;
                error.prependKey(policies[i].key);
                return nFail!T(failure, error);
            }
    }}
    static if (hasWireChecks!(Json, T))
        foreach (check; wireCheckFailures!(Json, T)(result))
        {
            auto error = decodeError!T(v, check.reason);
            error.path ~= check.path;
            return nFail!T(failure, error);
        }
    return nOk(result);
}

private NRes!ST decodeSumTypeNative(ST, MatchStrategy strat, Root,
    size_t nodeIndex)(
    scope JsonValue v, ref JsonError failure)
if (isSumType!ST)
{
    alias Types = TemplateArgsOf!ST;

    static if (strat == MatchStrategy.first)
    {
        static foreach (i, V; Types)
        {{
            auto r = decodeNative!(V, Root,
                WireWalk!(Json, Root).child!(nodeIndex, i))(v, failure);
            if (!r.failed)
                return nOk(ST(r.value));
        }}
        return nFail!ST(failure, decodeError!ST(v, "no variant matched"));
    }
    else
    {
        ST result;
        size_t matches = 0;
        static foreach (i, V; Types)
        {{
            auto r = decodeNative!(V, Root,
                WireWalk!(Json, Root).child!(nodeIndex, i))(v, failure);
            if (!r.failed)
            {
                matches++;
                // Fresh local, no self-reference: SumType.opAssign's
                // @system-ness guards against aliasing the overwritten
                // alternative, which cannot happen here.
                () @trusted { result = ST(r.value); }();
            }
        }}
        if (matches == 1)
            return nOk(result);
        return nFail!ST(failure, decodeError!ST(v, matches == 0
                ? "no variant matched" : "ambiguous — multiple variants matched"));
    }
}

private NRes!V decodeViaNative(alias Conv, V, Root, size_t nodeIndex)(
    scope JsonValue v, ref JsonError failure)
{
    static assert(!is(Conv.from == void),
        "wired: a serialize-only @WireConvert cannot decode " ~ V.stringof);

    alias WireT = ConvertedWire!(Conv, V);

    auto raw = decodeNative!(WireT, Root,
        WireWalk!(Json, Root).child!(nodeIndex, 0))(v, failure);
    if (raw.failed)
    {
        failure.targetType = V.stringof;
        return nFailed!V();
    }

    auto back = Conv.from(raw.value);
    static if (isExpectedLike!(typeof(back)))
    {
        if (back.hasError)
            return nFail!V(failure, decodeError!V(v, wireFailureMessage(back.error)));
        return nOk(back.value);
    }
    else
        return nOk(back);
}

private NRes!T decodeAANative(T, Root, size_t nodeIndex)(
    scope JsonValue v, ref JsonError failure)
if (is(T == V[K], V, K))
{
    alias V = typeof(T.init.values[0]);
    alias K = typeof(T.init.keys[0]);

    if (v.kind != JsonKind.object)
        return nFail!T(failure, decodeError!T(v, "expected a JSON object"));

    T result;
    foreach (m; v.byKeyValue)
    {
        auto k = aaKeyParseNative!(K, Root,
            WireWalk!(Json, Root).child!(nodeIndex, 0))(m.key, failure);
        if (k.failed)
            return nFailed!T();
        auto rv = decodeNative!(V, Root,
            WireWalk!(Json, Root).child!(nodeIndex, 1))(m.value, failure);
        if (rv.failed)
        {
            failure.prependKey(m.key);
            return nFailed!T();
        }
        result[k.value] = rv.value;
    }
    return nOk(result);
}

/**
Internal key decoding at an original root/schema site.
Occurrence-aware input adapters call this before associative-array assignment;
the caller retains responsibility for duplicate admission and key ownership.
*/
package(sparkles.wired) NRes!K aaKeyParseNative(K, Root, size_t nodeIndex)(
    scope const(char)[] keyStr, ref JsonError failure)
{
    static if (is(K == string))
        return nOk(keyStr.idup);
    else static if (hasConvert!(Json, K))
    {
        alias Conv = convertOf!(Json, K);
        static assert(!is(Conv.from == void),
            "wired: a serialize-only @WireConvert cannot decode the AA key "
            ~ K.stringof);
        auto back = Conv.from(keyStr.idup);
        static if (isExpectedLike!(typeof(back)))
        {
            if (back.hasError)
            {
                JsonError e;
                e.stage = JsonStage.decode;
                e.targetType = K.stringof;
                e.reason = wireFailureMessage(back.error);
                e.prependKey(keyStr);
                return nFail!K(failure, e);
            }
            return nOk(back.value);
        }
        else
            return nOk(back);
    }
    else static if (is(K == enum))
    {
        enum node = WireWalk!(Json, Root).node!nodeIndex;
        enum repr = node.policy.repr;
        static if (repr == Repr.name)
        {
            enum style = node.policy.caseStyle;
            alias names = wireNames!(Json, K, style);
            static foreach (i, m; __traits(allMembers, K))
                if (keyStr == names[i])
                    return nOk(__traits(getMember, K, m));
            JsonError e;
            e.stage = JsonStage.decode;
            e.targetType = K.stringof;
            e.reason = "expected one of: " ~ nameList!(K, style);
            e.prependKey(keyStr);
            return nFail!K(failure, e);
        }
        else
        {
            import std.conv : to, ConvException;

            OriginalType!K orig;
            static if (is(OriginalType!K == string))
                orig = keyStr.idup;
            else
            {
                try
                    orig = keyStr.to!(OriginalType!K);
                catch (ConvException)
                {
                    JsonError e;
                    e.stage = JsonStage.decode;
                    e.targetType = K.stringof;
                    e.reason = "key is not a value of the enum's underlying type";
                    e.prependKey(keyStr);
                    return nFail!K(failure, e);
                }
            }
            auto member = enumFromValue!K(orig);
            if (member.hasError)
            {
                JsonError e;
                e.stage = JsonStage.decode;
                e.targetType = K.stringof;
                e.reason = member.error.context;
                e.prependKey(keyStr);
                return nFail!K(failure, e);
            }
            return nOk(member.value);
        }
    }
    else
        static assert(false,
            "wired: associative-array keys must be string, enum, or a type carrying @WireConvert, not " ~ K.stringof);
}

/// Materializes a parsed subtree as a `std.json.JSONValue` — the §4.2
/// passthrough escape hatch under the native engine. `@trusted`: the
/// tree building is plainly memory-safe; `std.json`'s construction and
/// assignment operators simply lack `@safe` annotations.
private JSONValue toStdJson(scope JsonValue v) @trusted
{
    final switch (v.kind) with (JsonKind)
    {
    case null_:
        return JSONValue(null);
    case bool_:
        return JSONValue(v.boolean);
    case integer:
        return JSONValue(v.integer);
    case uinteger:
        return JSONValue(v.uinteger);
    case floating:
        return JSONValue(v.floating);
    case string_:
        return JSONValue(v.str.idup);
    case rawNumber:
        return JSONValue(v.raw.idup); // raw token as text (lossless)
    case array:
        {
            JSONValue[] arr;
            arr.reserve(v.length);
            foreach (e; v.byElement)
                arr ~= toStdJson(e);
            return JSONValue(arr);
        }
    case object:
        {
            JSONValue[string] obj;
            foreach (m; v.byKeyValue)
                obj[m.key.idup] = toStdJson(m.value);
            return JSONValue(obj);
        }
    case none:
        assert(false, "cannot materialize an invalid view");
    }
}

// ── native encode (streaming, writer-based) ──────────────────────────────────

private struct EncRes
{
    bool failed;
    JsonError error;
}

private EncRes encOk() @safe pure nothrow @nogc => EncRes(false, JsonError.init);

private JsonError encodeError(T)(string reason)
{
    JsonError e;
    e.stage = JsonStage.encode;
    e.targetType = T.stringof;
    e.reason = reason;
    return e;
}

/// The recursive native encode walk (mirrors `encodeImpl`, but streams
/// tokens instead of building a tree).
private EncRes encodeNative(JsonWriteOptions opts, alias keyLess, T, Writer,
    Root = T, size_t nodeIndex = 0)(
    const T value, ref Writer w, uint depth)
{
    import std.range.primitives : put;

    alias U = Unqual!T;
    alias walk = WireWalk!(Json, Root);
    enum node = walk.node!nodeIndex;

    static if (is(U == Decoded!Value, Value))
        return encodeNative!(opts, keyLess)(value.value, w, depth);
    else static if (node.kind == NodeKind.passthrough)
        return writeStdJson!(opts, keyLess)(value, w, depth);

    else static if (node.kind == NodeKind.converted)
        return encodeViaNative!(convertOf!(Json, U), U, opts, keyLess,
            Root, nodeIndex)(value, w, depth);

    else static if (node.kind == NodeKind.scalar && is(U == bool))
    {
        put(w, value ? "true" : "false");
        return encOk();
    }

    else static if (node.kind == NodeKind.scalar && is(U == string))
    {
        writeJsonString(w, value);
        return encOk();
    }

    else static if (node.kind == NodeKind.enumeration)
        return encodeEnumNative!(U, node.policy.repr,
            node.policy.caseStyle)(value, w);


    else static if (node.kind == NodeKind.scalar && isIntegral!U)
    {
        import sparkles.base.text.writers : writeInteger;

        writeInteger(w, value);
        return encOk();
    }

    else static if (node.kind == NodeKind.scalar && isFloatingPoint!U)
    {
        import std.math : isFinite;
        import sparkles.base.text.float_conv : formatShortestDouble;

        if (!isFinite(value))
            return EncRes(true,
                encodeError!T("NaN and infinity are not representable in JSON"));
        char[40] buf = void;
        const len = formatShortestDouble(buf[], value);
        put(w, buf[0 .. len]);
        return encOk();
    }

    else static if (node.kind == NodeKind.staticArray)
    {
        alias E = typeof(U.init[0]);
        static if (isSomeChar!E)
        {
            import std.conv : to;

            static if (is(E == char))
                writeJsonString(w, value[]);
            else
                writeJsonString(w, value[].to!string);
            return encOk();
        }
        else
        {
            static if (U.length == 0)
            {
                put(w, "[]");
                return encOk();
            }
            put(w, '[');
            foreach (i, ref e; value)
            {
                if (i)
                    put(w, ',');
                static if (opts.pretty)
                    newlineIndent!opts(w, depth + 1);
                auto r = encodeNative!(opts, keyLess, E, Writer, Root,
                    walk.child!(nodeIndex, 0))(e, w, depth + 1);
                if (r.failed)
                {
                    r.error.prependIndex(i);
                    return r;
                }
            }
            static if (opts.pretty)
                newlineIndent!opts(w, depth);
            put(w, ']');
            return encOk();
        }
    }

    else static if (node.kind == NodeKind.sequence && is(U == E[], E))
    {
        static if (isSomeChar!E)
        {
            import std.conv : to;

            static if (is(E == char))
                writeJsonString(w, value);
            else
                writeJsonString(w, value.to!string);
            return encOk();
        }
        else
        {
            if (value.length == 0)
            {
                put(w, "[]");
                return encOk();
            }
            put(w, '[');
            foreach (i, ref e; value)
            {
                if (i)
                    put(w, ',');
                static if (opts.pretty)
                    newlineIndent!opts(w, depth + 1);
                auto r = encodeNative!(opts, keyLess, E, Writer, Root,
                    walk.child!(nodeIndex, 0))(e, w, depth + 1);
                if (r.failed)
                {
                    r.error.prependIndex(i);
                    return r;
                }
            }
            static if (opts.pretty)
                newlineIndent!opts(w, depth);
            put(w, ']');
            return encOk();
        }
    }

    else static if (node.kind == NodeKind.map)
        return encodeAANative!(opts, keyLess, U, Writer, Root, nodeIndex)(
            value, w, depth);

    else static if (node.kind == NodeKind.nullAware && is(U == Nullable!N, N))
    {
        if (value.isNull)
        {
            put(w, "null");
            return encOk();
        }
        return encodeNative!(opts, keyLess, N, Writer, Root,
            walk.child!(nodeIndex, 0))(value.get, w, depth);
    }

    else static if (node.kind == NodeKind.nullAware && is(U == Optional!N, N))
    {
        if (value.empty)
        {
            put(w, "null");
            return encOk();
        }
        return encodeNative!(opts, keyLess, N, Writer, Root,
            walk.child!(nodeIndex, 0))(value.front, w, depth);
    }

    else static if (node.kind == NodeKind.nullAware && is(U == Ternary))
    {
        put(w, value == Ternary.unknown ? "null"
                : value == Ternary.yes ? "true" : "false");
        return encOk();
    }

    else static if (node.kind == NodeKind.scalar && is(U == SysTime))
    {
        writeJsonString(w, value.toUTC.toISOExtString);
        return encOk();
    }

    else static if (node.kind == NodeKind.unionType)
        return encodeSumTypeNative!(opts, keyLess, U, Writer, Root, nodeIndex)(
            value, w, depth);

    else static if (node.kind == NodeKind.aggregate)
        return encodeStructNative!(opts, keyLess, U, Writer, Root, nodeIndex)(
            value, w, depth);

    else
        static assert(false, "wired: unsupported type for writeJSON: " ~ T.stringof);
}

private EncRes encodeEnumNative(E, Repr repr, CaseStyle style, Writer)(
    const E value, ref Writer w)
if (is(E == enum))
{
    static if (repr == Repr.value)
        // Scalar payload: depth and pretty layout cannot apply.
        return encodeNative!(JsonWriteOptions.init, lexicalLess)(
            cast(OriginalType!E) value, w, 0);
    else
    {
        alias names = wireNames!(Json, E, style);
        static foreach (i, m; __traits(allMembers, E))
            if (value == __traits(getMember, E, m))
            {
                writeJsonString(w, names[i]);
                return encOk();
            }
        return EncRes(true, encodeError!E("value is not a declared member"));
    }
}

/// The field emission order of `T` under `opts`: declaration order, or a
/// permutation sorted by wire key under `keyLess`. Resolved entirely at
/// compile time, so `KeyOrder.sorted` costs nothing at run time and the
/// walk stays `@nogc`.
private template fieldOrder(JsonWriteOptions opts, alias keyLess, Root,
    size_t nodeIndex)
{
    static immutable size_t[] fieldOrder = () {
        import std.algorithm.sorting : sort;

        alias policies = WireWalk!(Json, Root).childPolicies!nodeIndex;
        auto idx = new size_t[](policies.length);
        foreach (i, ref e; idx)
            e = i;
        static if (opts.keyOrder == KeyOrder.sorted)
            idx.sort!((x, y) => keyLess(policies[x].key, policies[y].key));
        return idx;
    }();
}

/// Struct fields stream in declaration order, or sorted by wire key under
/// `opts.keyOrder` (SPEC §11.6); skip policies are applied inline exactly
/// as in the tree-building walk.
private EncRes encodeStructNative(JsonWriteOptions opts, alias keyLess, T, Writer,
    Root, size_t nodeIndex)(
    const T value, ref Writer w, uint depth)
if (is(T == struct))
{
    import std.range.primitives : put;

    alias walk = WireWalk!(Json, Root);
    alias policies = walk.childPolicies!nodeIndex;
    alias order = fieldOrder!(opts, keyLess, Root, nodeIndex);

    static if (hasWireChecks!(Json, T))
        foreach (check; wireCheckFailures!(Json, T)(value))
        {
            auto error = encodeError!T(check.reason);
            error.path ~= check.path;
            return EncRes(true, error);
        }

    put(w, '{');
    bool first = true;
    static foreach (j; 0 .. policies.length)
    {{
        enum i = order[j];
        alias V = typeof(T.tupleof[i]);

        static if (hasWireChecks!(Json, T.tupleof[i]))
            foreach (check; wireCheckFailures!(Json, T.tupleof[i])(value.tupleof[i]))
            {
                auto error = encodeError!V(check.reason);
                error.path ~= check.path;
                error.prependKey(policies[i].key);
                return EncRes(true, error);
            }

        static if (policies[i].skip == WireSkip.never)
            enum bool omitted = false;
        else static if (policies[i].skip == WireSkip.whenDefault)
            const bool omitted = value.tupleof[i] == wireDefault!(Json, T, i)();
        else
            const bool omitted = isEmptyValue(value.tupleof[i]);

        if (!omitted)
        {
            if (!first)
                put(w, ',');
            first = false;
            static if (opts.pretty)
                newlineIndent!opts(w, depth + 1);
            writeJsonString(w, policies[i].key);
            static if (opts.pretty)
                put(w, ": ");
            else
                put(w, ':');

            enum child = walk.child!(nodeIndex, i);
            enum childNode = walk.schema.nodes[child];
            static if (childNode.kind == NodeKind.converted)
                auto r = encodeViaNative!(convertOf!(Json, T.tupleof[i], V), V,
                    opts, keyLess, Root, child)(
                    value.tupleof[i], w, depth + 1);
            else
                auto r = encodeNative!(opts, keyLess, V, Writer, Root, child)(
                    value.tupleof[i], w, depth + 1);

            if (r.failed)
            {
                r.error.prependKey(policies[i].key);
                return r;
            }
        }
    }}
    static if (opts.pretty)
    {
        if (!first) // any member emitted
            newlineIndent!opts(w, depth);
    }
    put(w, '}');
    return encOk();
}

private EncRes encodeViaNative(alias Conv, V, JsonWriteOptions opts,
    alias keyLess, Root, size_t nodeIndex, Writer)(
    const V value, ref Writer w, uint depth)
{
    auto wire = Conv.to(value);
    static if (isExpectedLike!(typeof(wire)))
    {
        if (wire.hasError)
            return EncRes(true, encodeError!V(wireFailureMessage(wire.error)));
        return encodeWire!(opts, keyLess, Root, nodeIndex)(wire.value, w, depth);
    }
    else
        return encodeWire!(opts, keyLess, Root, nodeIndex)(wire, w, depth);
}

// A converter's result: wire text streams as a string (§8), anything else
// encodes normally.
private EncRes encodeWire(JsonWriteOptions opts, alias keyLess, Root,
    size_t nodeIndex, W, Writer)(auto ref W wire, ref Writer w, uint depth)
{
    static if (isWireText!W)
    {
        writeJsonText(w, wire);
        return encOk();
    }
    else
        return encodeNative!(opts, keyLess, W, Writer, Root,
            WireWalk!(Json, Root).child!(nodeIndex, 0))(wire, w, depth);
}

private EncRes encodeSumTypeNative(JsonWriteOptions opts, alias keyLess, ST,
    Writer, Root, size_t nodeIndex)(const ST value, ref Writer w, uint depth)
if (isSumType!ST)
{
    alias Types = TemplateArgsOf!ST;
    return value.match!((variant) {
        alias V = typeof(variant);
        static foreach (i, Candidate; Types)
            static if (is(Unqual!V == Unqual!Candidate))
                return encodeNative!(opts, keyLess, Candidate, Writer, Root,
                    WireWalk!(Json, Root).child!(nodeIndex, i))(
                    variant, w, depth);
        assert(false, "wired: active SumType variant is absent from its schema");
    });
}

/// Associative arrays stream with lexicographically sorted keys
/// (SPEC §11.6 — deterministic output independent of hash order).
private EncRes encodeAANative(JsonWriteOptions opts, alias keyLess, T, Writer,
    Root, size_t nodeIndex)(
    const T value, ref Writer w, uint depth)
if (is(T == V[K], V, K))
{
    import std.algorithm.sorting : sort;
    import std.range.primitives : put;

    alias K = typeof(T.init.keys[0]);

    static struct Pair
    {
        string text;
        K key;
    }

    Pair[] pairs;
    pairs.reserve(value.length);
    foreach (k, ref const _; value)
        pairs ~= Pair(aaKeyText!(K, Root,
            WireWalk!(Json, Root).child!(nodeIndex, 0))(k), k);
    pairs.sort!((a, b) => keyLess(a.text, b.text));

    if (pairs.length == 0)
    {
        put(w, "{}");
        return encOk();
    }
    put(w, '{');
    foreach (i, ref p; pairs)
    {
        if (i)
            put(w, ',');
        static if (opts.pretty)
            newlineIndent!opts(w, depth + 1);
        writeJsonString(w, p.text);
        static if (opts.pretty)
            put(w, ": ");
        else
            put(w, ':');
        auto r = encodeNative!(opts, keyLess, typeof(T.init.values[0]), Writer,
            Root, WireWalk!(Json, Root).child!(nodeIndex, 1))(
            value[p.key], w, depth + 1);
        if (r.failed)
        {
            r.error.prependKey(p.text);
            return r;
        }
    }
    static if (opts.pretty)
        newlineIndent!opts(w, depth);
    put(w, '}');
    return encOk();
}

/// Streams a passed-through `JSONValue` (§4.2). Object keys sort; a NaN
/// or infinity inside is an encode error (resolves O3 strictly).
private EncRes writeStdJson(JsonWriteOptions opts, alias keyLess, Writer)(
    const JSONValue v, ref Writer w, uint depth)
{
    import std.algorithm.sorting : sort;
    import std.math : isFinite;
    import std.range.primitives : put;
    import sparkles.base.text.float_conv : formatShortestDouble;
    import sparkles.base.text.writers : writeInteger;

    final switch (v.type)
    {
    case JSONType.null_:
        put(w, "null");
        return encOk();
    case JSONType.true_:
        put(w, "true");
        return encOk();
    case JSONType.false_:
        put(w, "false");
        return encOk();
    case JSONType.integer:
        writeInteger(w, v.integer);
        return encOk();
    case JSONType.uinteger:
        writeInteger(w, v.uinteger);
        return encOk();
    case JSONType.float_:
        {
            if (!isFinite(v.floating))
                return EncRes(true, encodeError!JSONValue(
                        "NaN and infinity are not representable in JSON"));
            char[40] buf = void;
            const len = formatShortestDouble(buf[], v.floating);
            put(w, buf[0 .. len]);
            return encOk();
        }
    case JSONType.string:
        writeJsonString(w, v.str);
        return encOk();
    case JSONType.array:
        {
            if (v.arrayNoRef.length == 0)
            {
                put(w, "[]");
                return encOk();
            }
            put(w, '[');
            foreach (i, ref const e; v.arrayNoRef)
            {
                if (i)
                    put(w, ',');
                static if (opts.pretty)
                    newlineIndent!opts(w, depth + 1);
                auto r = writeStdJson!(opts, keyLess)(e, w, depth + 1);
                if (r.failed)
                {
                    r.error.prependIndex(i);
                    return r;
                }
            }
            static if (opts.pretty)
                newlineIndent!opts(w, depth);
            put(w, ']');
            return encOk();
        }
    case JSONType.object:
        {
            auto obj = v.objectNoRef;
            string[] keys;
            keys.reserve(obj.length);
            foreach (k, ref const _; obj)
                keys ~= k;
            keys.sort!((x, y) => keyLess(x, y));
            if (keys.length == 0)
            {
                put(w, "{}");
                return encOk();
            }
            put(w, '{');
            foreach (i, k; keys)
            {
                if (i)
                    put(w, ',');
                static if (opts.pretty)
                    newlineIndent!opts(w, depth + 1);
                writeJsonString(w, k);
                static if (opts.pretty)
                    put(w, ": ");
                else
                    put(w, ':');
                auto r = writeStdJson!(opts, keyLess)(obj[k], w, depth + 1);
                if (r.failed)
                {
                    r.error.prependKey(k);
                    return r;
                }
            }
            static if (opts.pretty)
                newlineIndent!opts(w, depth);
            put(w, '}');
            return encOk();
        }
    }
}

/// `toJSON` text for assertions (asserts the encode succeeded).
private string jsonText(T)(const T value)
{
    auto r = toJSON(value);
    assert(!r.hasError);
    return r.value[].idup;
}

@("wired.json.scalars")
@safe unittest
{
    assert(jsonText(true) == "true");
    assert(jsonText("hi") == `"hi"`);
    assert(jsonText(42) == "42");
    assert(jsonText(3.5) == "3.5");

    assert(fromJSON!bool("true").value == true);
    assert(fromJSON!string(`"hi"`).value == "hi");
    assert(fromJSON!int("42").value == 42);
    assert(fromJSON!double("3.5").value == 3.5);

    assert(fromJSON!int(`"42"`).hasError);
    assert(fromJSON!ubyte("300").hasError);
    assert(fromJSON!bool("1").hasError);

    // JSONValue passes through in both directions (§4.2), object keys
    // rendered sorted.
    auto raw = JSONValue(["k": JSONValue(1)]);
    assert(jsonText(raw) == `{"k":1}`);
    assert(fromJSON!JSONValue(`{"k":1}`).value == raw);
    assert(fromJSON!JSONValue(raw).value == raw); // compat shim
}

@("wired.json.floatRejectsNaN")
@safe unittest
{
    assert(toJSON(double.nan).hasError);
    assert(toJSON(double.infinity).hasError);
}

@("wired.json.enumByNameAndValue")
@safe unittest
{
    @WireCase!Json(CaseStyle.snakeCase)
    enum Mode
    {
        fastPath,
        @WireName!Json("turbo") slowPath,
    }

    assert(jsonText(Mode.fastPath) == `"fast_path"`);
    assert(jsonText(Mode.slowPath) == `"turbo"`);
    assert(fromJSON!Mode(`"fast_path"`).value == Mode.fastPath);
    assert(fromJSON!Mode(`"turbo"`).value == Mode.slowPath);
    assert(fromJSON!Mode(`"nope"`).hasError);

    @WireRepr!Json(Repr.value)
    enum Priority { low = 1, high = 5 }

    assert(jsonText(Priority.high) == "5");
    assert(fromJSON!Priority("5").value == Priority.high);
    assert(fromJSON!Priority("2").hasError);
}

@("wired.json.arrays")
@safe unittest
{
    assert(jsonText([1, 2, 3]) == "[1,2,3]");
    assert(fromJSON!(int[])("[1,2,3]").value == [1, 2, 3]);
    assert(fromJSON!(int[])("4").hasError);

    enum Suit { spades, hearts }
    assert(jsonText([Suit.spades, Suit.hearts]) == `["spades","hearts"]`);
    assert(fromJSON!(Suit[])(`["hearts","spades"]`).value
        == [Suit.hearts, Suit.spades]);
}

@("wired.json.schemaWalk.staticArraysExactLength")
@safe unittest
{
    int[3] numbers = [1, 2, 3];
    assert(jsonText(numbers) == "[1,2,3]");
    assert(fromJSON!(int[3])(jsonText(numbers)).value == numbers);
    assert(fromJSON!(int[3])("[1,2]").hasError);
    assert(fromJSON!(int[3])("[1,2,3,4]").hasError);

    char[3] text = "abc";
    assert(jsonText(text) == `"abc"`);
    assert(fromJSON!(char[3])(`"abc"`).value == text);
    assert(fromJSON!(char[3])(`"ab"`).hasError);
    assert(fromJSON!(char[3])(`"abcd"`).hasError);
}

@("wired.json.schemaWalk.nullableEnumArrayPolicy")
@safe unittest
{
    enum Mode { fastPath, slowPath }
    static struct Shape
    {
        @WireCase!Json(CaseStyle.snakeCase, WireTarget.value)
        Nullable!(Mode[]) modes;
    }

    auto value = Shape(Nullable!(Mode[])([Mode.fastPath, Mode.slowPath]));
    assert(jsonText(value) == `{"modes":["fast_path","slow_path"]}`);
    assert(fromJSON!Shape(jsonText(value)).value == value);
}

@("wired.json.schemaWalk.nestedArrayPolicy")
@safe unittest
{
    enum Mode { fastPath, slowPath }
    static struct Shape
    {
        @WireCase!Json(CaseStyle.kebabCase, WireTarget.value)
        Mode[][] modes;
    }

    auto value = Shape([[Mode.fastPath], [Mode.slowPath]]);
    assert(jsonText(value) == `{"modes":[["fast-path"],["slow-path"]]}`);
    assert(fromJSON!Shape(jsonText(value)).value == value);
}

@("wired.json.schemaWalk.mapKeyValuePolicies")
@safe unittest
{
    enum Key { fastPath, slowPath }
    enum Value { lowLevel, highLevel }
    static struct Shape
    {
        @WireCase!Json(CaseStyle.snakeCase, WireTarget.key)
        @WireCase!Json(CaseStyle.kebabCase, WireTarget.value)
        Value[Key][] entries;
    }

    Value[Key] first = [Key.fastPath: Value.lowLevel];
    Value[Key] second = [Key.slowPath: Value.highLevel];
    auto value = Shape([first, second]);
    assert(jsonText(value)
        == `{"entries":[{"fast_path":"low-level"},{"slow_path":"high-level"}]}`);
    assert(fromJSON!Shape(jsonText(value)).value == value);
}

@("wired.json.schemaWalk.aggregatePolicyThroughWrappers")
@safe unittest
{
    static struct Item { int fieldName; }
    static struct Shape
    {
        @WireCase!Json(CaseStyle.snakeCase, WireTarget.value)
        Nullable!(Item[]) items;
    }

    auto value = Shape(Nullable!(Item[])([Item(7)]));
    assert(jsonText(value) == `{"items":[{"field_name":7}]}`);
    assert(fromJSON!Shape(jsonText(value)).value == value);
}

@("wired.json.schemaWalk.byteGoldenStability")
@safe unittest
{
    enum Mode { fastPath, slowPath }
    static struct Stable
    {
        @WireName!Json("id") int identifier;
        string label;
        Mode mode;
        int[] values;
        int[string] counts;
        Nullable!int limit;
        @WireOptional(WireSkip.whenDefault) int omitted;
    }

    auto value = Stable(3, "sample", Mode.fastPath, [1, 2],
        ["z": 9, "a": 1], Nullable!int(5), 0);
    enum golden = `{"id":3,"label":"sample","mode":"fastPath",`
        ~ `"values":[1,2],"counts":{"a":1,"z":9},"limit":5}`;
    assert(jsonText(value) == golden);
    assert(fromJSON!Stable(golden).value == value);
}

@("wired.json.schemaWalk.recursiveReference")
@system unittest
{
    static struct Tree
    {
        string label;
        Tree[] children;
    }

    auto value = Tree("root", [Tree("leaf", [])]);
    enum golden = `{"label":"root","children":[{"label":"leaf","children":[]}]}`;
    assert(jsonText(value) == golden);
    assert(fromJSON!Tree(golden).value == value);
}

@("wired.json.aggregate")
@safe unittest
{
    static struct Server
    {
        string host;
        ushort port;
    }

    auto s = Server("localhost", 8080);
    const text = jsonText(s); // fields in declaration order (§11.6)
    assert(text == `{"host":"localhost","port":8080}`);
    assert(fromJSON!Server(text).value == s);

    // Missing required field is a decode error naming the path.
    auto bad = fromJSON!Server(`{"host":"x"}`);
    assert(bad.hasError);
    assert(bad.error.path[] == ".port");
}

@("wired.json.aggregateFieldPolicy")
@safe unittest
{
    struct Toml {}

    @WireCase!Json(CaseStyle.snakeCase)
    static struct Config
    {
        @WireName!Json("db_host") string dbHost;
        int retryCount;
    }

    auto c = Config("h", 3);
    const text = jsonText(c);
    assert(text == `{"db_host":"h","retry_count":3}`); // WireName + recasing
    assert(fromJSON!Config(text).value == c);
}

@("wired.json.fieldEnumOverride")
@safe unittest
{
    enum Mode { fastPath, slowPath }

    static struct S
    {
        @WireCase!Json(CaseStyle.kebabCase) Mode m;
    }

    // The field-level WireCase overrides the (absent) type policy.
    assert(jsonText(S(Mode.fastPath)) == `{"m":"fast-path"}`);
    assert(fromJSON!S(jsonText(S(Mode.slowPath))).value == S(Mode.slowPath));
}

@("wired.json.nullableAndTernary")
@safe unittest
{
    assert(jsonText(Nullable!int.init) == "null");
    assert(jsonText(Nullable!int(7)) == "7");
    assert(fromJSON!(Nullable!int)("null").value.isNull);
    assert(fromJSON!(Nullable!int)("7").value.get == 7);

    assert(jsonText(Ternary.unknown) == "null");
    assert(jsonText(Ternary.yes) == "true");
    assert(fromJSON!Ternary("null").value == Ternary.unknown);
    assert(fromJSON!Ternary("false").value == Ternary.no);

    // A missing null-aware field decodes to its empty value.
    static struct S { int a; Nullable!int b; Ternary c; }
    auto r = fromJSON!S(`{"a":1}`);
    assert(r.value.a == 1 && r.value.b.isNull && r.value.c == Ternary.unknown);
}

@("wired.json.sysTime")
@system unittest
{
    auto t = SysTime.fromISOExtString("2026-07-01T12:30:00Z");
    const text = jsonText(t);
    assert(text == `"2026-07-01T12:30:00Z"`);
    assert(fromJSON!SysTime(text).value == t.toUTC);

    // Offsetless timestamps are rejected.
    assert(fromJSON!SysTime(`"2026-07-01T12:30:00"`).hasError);
}

@("wired.json.sumType")
@system unittest // -checkaction=context assert rendering of SumType is @system
{
    alias Cell = SumType!(int, string);

    assert(jsonText(Cell(42)) == "42");
    assert(jsonText(Cell("hi")) == `"hi"`);
    assert(fromJSON!Cell("42").value == Cell(42));
    assert(fromJSON!Cell(`"hi"`).value == Cell("hi"));

    // exactlyOne (default) rejects when no variant matches.
    assert(fromJSON!Cell("true").hasError);

    // Field-level @(WireMatch.first) picks the first matching arm.
    static struct Row
    {
        @(WireMatch.first!Json) SumType!(int, double) cell;
    }
    auto r = fromJSON!Row(`{"cell":42}`);
    assert(r.value.cell == SumType!(int, double)(42));
}

@("wired.json.associativeArrays")
@safe unittest
{
    // String-keyed AA — keys render sorted (§11.6).
    auto m = ["b": 2, "a": 1];
    assert(jsonText(m) == `{"a":1,"b":2}`);
    assert(fromJSON!(int[string])(jsonText(m)).value == m);

    // Enum-keyed AA by member name (default).
    enum Suit { spades, hearts }
    auto byName = [Suit.spades: 1, Suit.hearts: 2];
    assert(jsonText(byName) == `{"hearts":2,"spades":1}`);
    assert(fromJSON!(int[Suit])(jsonText(byName)).value == byName);

    // Enum-keyed AA by underlying value.
    @WireRepr!Json(Repr.value)
    enum Priority { low = 1, high = 5 }
    auto byVal = [Priority.low: "lo", Priority.high: "hi"];
    assert(jsonText(byVal) == `{"1":"lo","5":"hi"}`);
    assert(fromJSON!(string[Priority])(jsonText(byVal)).value == byVal);
}

version (unittest)
{

    /// By length, then lexically — distinguishable from both lexical order
    /// and its reverse.
    private bool byLengthThenLexical(scope const(char)[] a, scope const(char)[] b)
        @safe pure nothrow @nogc
        => a.length == b.length ? a < b : a.length < b.length;
}

/// `writeJSON` text under an explicit layout (asserts the encode succeeded).
private string layoutText(JsonWriteOptions opts, alias less = lexicalLess, T)(
    const T value)
{
    import std.array : appender;

    auto buf = appender!string;
    auto r = writeJSON!(opts, less)(value, buf);
    assert(!r.hasError);
    return buf[];
}

@("wired.json.keyOrder.structFields")
@safe unittest
{
    static struct Rec
    {
        int zebra;
        int alpha;
        @WireName!Json("mid") int middle;
    }

    enum rec = Rec(1, 2, 3);
    enum sorted = JsonWriteOptions(keyOrder: KeyOrder.sorted);

    // Default: declaration order (SPEC §11.6).
    assert(layoutText!(JsonWriteOptions.init)(rec)
        == `{"zebra":1,"alpha":2,"mid":3}`);

    // Sorted by the *wire* key, so the @WireName rename sorts as "mid".
    assert(layoutText!sorted(rec) == `{"alpha":2,"mid":3,"zebra":1}`);

    // The comparator drives it, and the permutation is compile-time only.
    assert(layoutText!(sorted, byLengthThenLexical)(rec)
        == `{"mid":3,"alpha":2,"zebra":1}`);

    // Both orders decode back to the same value.
    assert(fromJSON!Rec(layoutText!sorted(rec)).value == rec);

    // Sorting reaches nested aggregates and composes with pretty layout.
    static struct Outer { Rec inner; int a; }
    enum pretty = JsonWriteOptions(pretty: true, indent: "    ",
        keyOrder: KeyOrder.sorted);
    assert(layoutText!pretty(Outer(rec, 9))
        == "{\n    \"a\": 9,\n    \"inner\": {\n        \"alpha\": 2,\n"
        ~ "        \"mid\": 3,\n        \"zebra\": 1\n    }\n}");
}

@("wired.json.keyOrder.comparatorReachesEveryPosition")
@system unittest
{
    import std.json : parseJSON;

    // Associative arrays and JSONValue objects have no inherent order, so
    // they sort under *every* keyOrder — but always through `keyLess`.
    auto aa = ["ccc": 1, "a": 2, "bb": 3];
    assert(layoutText!(JsonWriteOptions.init)(aa) == `{"a":2,"bb":3,"ccc":1}`);
    assert(layoutText!(JsonWriteOptions.init, byLengthThenLexical)(aa)
        == `{"a":2,"bb":3,"ccc":1}`);

    auto aa2 = ["zz": 1, "y": 2];
    assert(layoutText!(JsonWriteOptions.init)(aa2) == `{"y":2,"zz":1}`);
    assert(layoutText!(JsonWriteOptions.init, byLengthThenLexical)(aa2)
        == `{"y":2,"zz":1}`);

    // The JSONValue passthrough honors the comparator too.
    auto v = parseJSON(`{"zz":1,"y":2,"xxx":3}`);
    assert(layoutText!(JsonWriteOptions.init)(v) == `{"xxx":3,"y":2,"zz":1}`);
    assert(layoutText!(JsonWriteOptions.init, byLengthThenLexical)(v)
        == `{"y":2,"zz":1,"xxx":3}`);
}

version (unittest)
{
    // Fixture for the AA-key `@WireConvert` test: a dotted version key
    // ("1.2" ↔ `AaVer(1, 2)`) whose parse reports failures Expected-style,
    // so the located-error path is exercised too.
    private struct AaVerError
    {
        string msg;
    }

    private struct AaVerParsed
    {
        AaVer value;
        AaVerError error;
        bool bad;
        bool hasValue() const @safe pure nothrow @nogc => !bad;
        bool hasError() const @safe pure nothrow @nogc => bad;
    }

    private string aaVerText(AaVer k) @safe
    {
        import std.conv : text;

        return text(k.major, '.', k.minor);
    }

    private AaVerParsed aaVerParse(string s) @safe
    {
        import std.conv : to, ConvException;
        import std.string : indexOf;

        const dot = s.indexOf('.');
        if (dot < 0)
            return AaVerParsed(AaVer.init, AaVerError("expected MAJOR.MINOR"), true);
        try
            return AaVerParsed(AaVer(s[0 .. dot].to!int, s[dot + 1 .. $].to!int));
        catch (ConvException)
            return AaVerParsed(AaVer.init, AaVerError("expected MAJOR.MINOR"), true);
    }

    @WireConvert!(aaVerText, aaVerParse)
    private struct AaVer
    {
        int major;
        int minor;
    }
}

@("wired.json.aaKeyWireConvert")
@safe unittest
{
    // A type-level `@WireConvert` on an AA key type renders and parses the
    // key through its converter — the seam a chord-keyed table needs (AA
    // keys were previously string or enum only).
    int[AaVer] m = [AaVer(1, 2): 10, AaVer(1, 10): 20];
    const text = jsonText(m);
    assert(text == `{"1.10":20,"1.2":10}`); // sorted by rendered key text
    assert(fromJSON!(int[AaVer])(text).value == m);

    // A key the converter rejects is a located decode error carrying the
    // offending key and the converter's own reason.
    auto bad = fromJSON!(int[AaVer])(`{"1.2":1,"oops":2}`);
    assert(bad.hasError);
    assert(bad.error.path[] == ".oops");
    assert(bad.error.reason == "expected MAJOR.MINOR");
    assert(bad.error.targetType == "AaVer");
}

@("wired.json.wireConvert")
@safe unittest
{
    import core.time : Duration, msecs;

    static struct Timer
    {
        @WireConvert!(d => d.total!"msecs", ms => msecs(ms))
        Duration timeout;
    }

    auto t = Timer(1500.msecs);
    const text = jsonText(t);
    assert(text == `{"timeout":1500}`); // Duration as its ms count
    assert(fromJSON!Timer(text).value == t);
}

/// A converter may return wire text, a value that writes itself through
/// `toString(Writer)`: it is encoded as a JSON string, streamed and escaped
/// on the way, and decoded from a string (§8).
@("wired.json.wireConvert.text")
@safe unittest
{
    import sparkles.base.text.writers : formatted;
    import sparkles.wired.policy : readTestVersion, writeTestVersion;

    static struct Device
    {
        @WireConvert!(v => formatted!writeTestVersion(v), s => readTestVersion(s))
        uint api;
    }

    const d = Device(1 << 16 | 3);
    const text = jsonText(d);
    assert(text == `{"api":"1.3"}`);
    assert(fromJSON!Device(text).value == d);

    // The streamed text is escaped like any string.
    static struct Quoted
    {
        @WireConvert!(s => formatted!writeJsonString(s)) string note;
    }

    assert(jsonText(Quoted("hi")) == `{"note":"\"hi\""}`);
}

/// A type-level converter applies wherever its type is encoded or decoded,
/// elements and wrapped values included (§8).
@("wired.json.wireConvert.typeLevelInsideContainers")
@safe unittest
{
    import std.typecons : Nullable;
    import sparkles.base.text.writers : formatted;
    import sparkles.wired.policy : readTestVersion, writeTestVersion;

    @WireConvert!(v => formatted!writeTestVersion(v.packed),
        s => Version(readTestVersion(s)))
    static struct Version
    {
        uint packed;
    }

    static struct Shape
    {
        Version[] list;
        Version[2] pair;
        Version[string] byName;
        Nullable!Version maybe;
    }

    const s = Shape([Version(1 << 16)], [Version(2 << 16), Version(3 << 16 | 1)],
        ["x": Version(4 << 16)], Nullable!Version(Version(5 << 16)));
    const text = jsonText(s);
    assert(text == `{"list":["1.0"],"pair":["2.0","3.1"],"byName":{"x":"4.0"},`
        ~ `"maybe":"5.0"}`, text);
    const back = fromJSON!Shape(text).value;
    assert(back.list == s.list && back.pair == s.pair && back.maybe == s.maybe);
    assert(back.byName.length == 1 && back.byName["x"] == s.byName["x"]);
}

@("wired.json.wireOptional")
@safe unittest
{
    static struct S
    {
        @WireOptional() Nullable!int a;             // whenEmpty: omit when empty
        @WireOptional(WireSkip.whenDefault) int b;  // omit at declared default
        @WireOptional(WireSkip.never) Nullable!int c;
    }

    // Encode omission.
    assert(jsonText(S(Nullable!int.init, 0, Nullable!int.init))
        == `{"c":null}`); // a and b omitted, c emitted as null
    assert(jsonText(S(Nullable!int(5), 7, Nullable!int.init))
        == `{"a":5,"b":7,"c":null}`);

    // Decode: missing optional fields fall back to defaults.
    auto r = fromJSON!S(`{}`);
    assert(r.value.a.isNull && r.value.b == 0 && r.value.c.isNull);

    // onInvalid: a present but invalid value falls back to the default.
    static struct T
    {
        @WireOptional(onInvalid: WireInvalid.useDefault) int x;
    }
    auto ri = fromJSON!T(`{"x":"not-a-number"}`);
    assert(ri.hasValue && ri.value.x == 0);

    // nullIsAbsent: null is a missing key, and nothing else is forgiven.
    static struct N
    {
        @WireOptional(onInvalid: WireInvalid.nullIsAbsent) int x = 3;
        @WireOptional(onInvalid: WireInvalid.nullIsAbsent) int[] list;
    }
    auto rn = fromJSON!N(`{"x":null,"list":null}`);
    assert(rn.hasValue && rn.value.x == 3 && rn.value.list is null);
    assert(fromJSON!N(`{"x":"not-a-number"}`).hasError);
    assert(fromJSON!N(`{"list":[null]}`).hasError);

    // Without useDefault (default reject), the same input is an error.
    static struct T2 { @WireOptional() int x; }
    assert(fromJSON!T2(`{"x":"nope"}`).hasError);

    // whenDefault on an Optional field compares by emptiness and contents.
    version (Have_optional)
    {
        static struct O
        {
            @WireOptional(WireSkip.whenDefault) Optional!string tag;
        }
        assert(jsonText(O.init) == "{}"); // empty == default → omitted
        assert(jsonText(O(some("x"))) == `{"tag":"x"}`);
    }
}

version (Have_optional)
@("wired.json.optional")
@safe unittest
{
    import optional : no, some, Optional;

    assert(jsonText(no!int) == "null");
    assert(jsonText(some(7)) == "7");
    assert(fromJSON!(Optional!int)("null").value.empty);
    assert(fromJSON!(Optional!int)("7").value.front == 7);

    // A missing Optional field decodes to empty (none).
    static struct S { int a; Optional!int b; }
    auto r = fromJSON!S(`{"a":1}`);
    assert(r.value.a == 1 && r.value.b.empty);
}

@("wired.json.fileHelpers")
@system unittest
{
    import std.file : exists, remove, readText, tempDir;
    import std.path : buildPath;

    static struct Cfg { string host; int port; }

    const path = buildPath(tempDir, "wired-test-cfg.json");
    scope(exit) if (path.exists) remove(path);

    assert(!writeJSONFile(Cfg("localhost", 8080), path).hasError);
    const written = readText(path);
    assert(written == "{\n  \"host\": \"localhost\",\n  \"port\": 8080\n}\n");

    auto r = readJSONFile!Cfg(path);
    assert(r.hasValue && r.value == Cfg("localhost", 8080));

    // Compact form is single-line.
    assert(!writeJSONFile!(JsonWriteOptions.init)(Cfg("h", 1), path).hasError);
    assert(readText(path) == "{\"host\":\"h\",\"port\":1}\n");

    // Missing file → read-stage error naming the file.
    auto missing = readJSONFile!Cfg(buildPath(tempDir, "wired-does-not-exist.json"));
    assert(missing.hasError);
    assert(missing.error.stage == JsonStage.fileRead);
}

// ─────────────────────────────────────────────────────────────────────────────
// Native-surface tests (SPEC §11.6 stage 1)
// ─────────────────────────────────────────────────────────────────────────────

version (unittest)
{
    private enum NMode
    {
        off,
        fastPath,
        automatic,
    }

    private struct NServer
    {
        string host;
        ushort port;
        string[] tags;
        NMode mode;
        Nullable!int timeout;
        @WireOptional() int retries;
    }
}

@("wired.native.fromJSON.textRoundTrip")
@safe unittest
{
    const source = NServer("localhost", 8080, ["web", "edge"], NMode.fastPath,
        Nullable!int(30), 3);

    SharedBuffer!(char, 512) w;
    assert(!writeJSON(source, w).hasError);
    assert(w[] == `{"host":"localhost","port":8080,"tags":["web","edge"],`
            ~ `"mode":"fastPath","timeout":30,"retries":3}`);

    auto back = fromJSON!NServer(w[]);
    assert(back.hasValue);
    assert(back.value == source);
}

@("wired.native.fromJSON.missingAndUnknownKeys")
@safe unittest
{
    import sparkles.base.buffer : SharedBuffer, checkWriter;

    // Unknown keys skip; missing null-aware/optional fields default.
    auto ok_ = fromJSON!NServer(
        `{"host":"h","port":1,"tags":[],"mode":"off","unknown":{"deep":[1,2]}}`);
    assert(ok_.hasValue);
    assert(ok_.value.timeout.isNull);
    assert(ok_.value.retries == 0);

    // Missing required field renders the SPEC §9 path.
    auto bad = fromJSON!NServer(`{"host":"h"}`);
    assert(bad.hasError);
    checkWriter!((ref b) => bad.error.toString(b))(
        "Cannot decode NServer at $.port: missing required field");
}

@("wired.native.fromJSON.nestedPathDiagnostics")
@safe unittest
{
    import sparkles.base.buffer : SharedBuffer, checkWriter;

    static struct Inner
    {
        ushort port;
    }

    static struct Outer
    {
        Inner server;
    }

    auto bad = fromJSON!Outer(`{"server": {"port": null}}`);
    assert(bad.hasError);
    checkWriter!((ref b) => bad.error.toString(b))(
        "Cannot decode ushort at $.server.port from JSON null: expected an integer");

    static struct List
    {
        int[] xs;
    }

    auto badIdx = fromJSON!List(`{"xs": [1, 2, "three"]}`);
    assert(badIdx.hasError);
    checkWriter!((ref b) => badIdx.error.toString(b))(
        `Cannot decode int at $.xs[2] from JSON string "three": expected an integer`);
}

@("wired.native.fromJSON.enumTokenDiagnostics")
@safe unittest
{
    import sparkles.base.buffer : SharedBuffer, checkWriter;

    auto bad = fromJSON!NMode(`"sideways"`);
    assert(bad.hasError);
    checkWriter!((ref b) => bad.error.toString(b))(
        `Cannot decode NMode at $ from JSON string "sideways": `
        ~ "expected one of: off, fastPath, automatic");
}

@("wired.native.fromJSON.parseStageLineColumn")
@safe unittest
{
    import sparkles.base.buffer : SharedBuffer, checkWriter;

    auto bad = fromJSON!int("{\n  \"a\": 01\n}");
    assert(bad.hasError);
    assert(bad.error.stage == JsonStage.parse);
    assert(bad.error.line == 2 && bad.error.column == 8);
}

@("wired.native.fromJSON.numbersAndWrappers")
@safe unittest
{
    assert(fromJSON!ulong(`18446744073709551615`).value == ulong.max);
    assert(fromJSON!byte(`-128`).value == byte.min);
    assert(fromJSON!byte(`128`).hasError); // out of range
    assert(fromJSON!double(`0.1`).value == 0.1);
    assert(fromJSON!(Nullable!int)(`null`).value.isNull);
    version (Have_optional)
        assert(fromJSON!(Optional!int)(`7`).value.front == 7);
    else
        static assert(false, "libs/wired/dub.selections.json must pin `optional` so optional integration tests run");
    assert(fromJSON!Ternary(`null`).value == Ternary.unknown);
    assert(fromJSON!(int[string])(`{"b":2,"a":1}`).value == ["a": 1, "b": 2]);
    assert(fromJSON!(SumType!(int, string))(`"x"`).hasValue);
}

@("wired.native.fromJSON.viewSubtree")
@safe unittest
{
    import sparkles.wired.json.reader : parseJsonDocument;

    auto doc = parseJsonDocument(`{"config": {"port": 8080}}`);
    assert(doc.hasValue);

    static struct Config
    {
        ushort port;
    }

    auto sub = doc.document.root.objectGet("config");
    auto r = fromJSON!Config(sub);
    assert(r.hasValue);
    assert(r.value.port == 8080);
}

@("wired.native.writeJSON.policiesAndOrder")
@safe unittest
{
    import std.array : appender;
    import std.typecons : Ternary;

    // Declaration order (not sorted) + AA keys sorted + null-aware nulls.
    static struct Mixed
    {
        int[string] counts;
        Ternary flag;
        Nullable!string note;
    }

    Mixed m;
    m.counts = ["zulu": 26, "alpha": 1];
    m.flag = Ternary.unknown;

    SharedBuffer!(char, 512) w;
    assert(!writeJSON(m, w).hasError);
    assert(w[] == `{"counts":{"alpha":1,"zulu":26},"flag":null,"note":null}`);
}

@("wired.native.writeJSON.nanErrorWithPath")
@safe unittest
{
    import sparkles.base.buffer : SharedBuffer, checkWriter;

    static struct Stats
    {
        double ratio;
    }

    SharedBuffer!(char, 256) w;
    auto r = writeJSON(Stats(double.nan), w);
    assert(r.hasError);
    checkWriter!((ref b) => r.error.toString(b))(
        "Cannot encode double at $.ratio: "
        ~ "NaN and infinity are not representable in JSON");
}

@("wired.native.passthrough.jsonValueBothWays")
@safe unittest
{
    // §4.2: JSONValue decodes as the owned generic escape hatch and
    // streams back with sorted keys; NaN inside is an encode error (O3).
    auto sub = fromJSON!JSONValue(`{"z": 1, "a": [true, "x"]}`);
    assert(sub.hasValue);

    SharedBuffer!(char, 256) w;
    assert(!writeJSON(sub.value, w).hasError);
    assert(w[] == `{"a":[true,"x"],"z":1}`);

    SharedBuffer!(char, 256) bad;
    auto nanned = JSONValue(["k": JSONValue(double.nan)]);
    assert(writeJSON(nanned, bad).hasError);
}

@("wired.native.shimAgreesWithTextPath")
@system unittest // JSONValue construction via parseJSON is @system-adjacent
{
    // The same document through the JSONValue compat shim and the text
    // path must produce identical values.
    const text = `{"host":"h","port":80,"tags":["a"],"mode":"automatic",` ~
        `"timeout":null,"retries":9}`;
    import std.json : parseJSON;

    auto viaOld = parseJSON(text).fromJSON!NServer;
    auto viaNew = fromJSON!NServer(text);
    assert(viaOld.hasValue && viaNew.hasValue);
    assert(viaOld.value == viaNew.value);
}

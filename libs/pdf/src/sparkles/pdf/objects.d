/**
The file around a document's objects: numbered objects, streams (deflated
unless told otherwise), the cross-reference table and the trailer.

The bytes depend on the objects alone. No date and no random identifier is
written; the trailer's `/ID` is a digest of the file.
*/
module sparkles.pdf.objects;

import std.array : Appender;

@safe:

/// A numbered object, which others refer to by number.
struct ObjectId
{
    uint number;
}

/// Writes objects one after another. Reserve an object's number first when
/// something written before it refers to it.
struct ObjectWriter
{
    private Appender!(ubyte[]) out_;
    private size_t[] offsets_; // by object number less one; 0 until written
    /// Whether streams are deflated.
    bool compress = true;

    /// A number for an object written later.
    ObjectId reserve()
    {
        offsets_ ~= 0;
        return ObjectId(cast(uint) offsets_.length);
    }

    /// Writes `id`, a dictionary or other plain object.
    void put(ObjectId id, scope const(char)[] content)
    {
        begin(id);
        raw(content);
        raw("\nendobj\n");
    }

    /// Writes `id`, a stream; `entries` go into its dictionary.
    void putStream(ObjectId id, scope const(ubyte)[] data, scope const(char)[] entries = "")
    {
        import std.conv : text;

        const packed = compress ? deflated(data) : null;
        const body_ = compress ? packed : data;
        begin(id);
        raw(text("<<", entries, compress ? "/Filter/FlateDecode" : "", "/Length ", body_.length, ">>\nstream\n"));
        out_ ~= body_;
        raw("\nendstream\nendobj\n");
    }

    /// Ends the file and returns it. `root` is the catalog, `info` the
    /// document information.
    ubyte[] finish(ObjectId root, ObjectId info)
    {
        import std.digest : toHexString;
        import std.digest.md : md5Of;
        import std.format : format;

        header();
        const digest = md5Of(out_[]);
        const at = out_[].length;
        raw(format!"xref\n0 %d\n0000000000 65535 f \n"(offsets_.length + 1));
        foreach (o; offsets_)
        {
            assert(o, "an object was reserved and never written");
            raw(format!"%010d 00000 n \n"(o));
        }
        const hex = digest.toHexString;
        raw(format!"trailer\n<</Size %d/Root %d 0 R/Info %d 0 R/ID[<%s><%s>]>>\nstartxref\n%d\n%%%%EOF\n"(
                offsets_.length + 1, root.number, info.number, hex[], hex[], at));
        return out_[];
    }

    private void header()
    {
        // The comment's high bytes tell transfer programs the file is binary.
        if (!out_[].length)
            raw("%PDF-1.7\n%\xE2\xE3\xCF\xD3\n");
    }

    private void begin(ObjectId id)
    {
        import std.conv : text;

        header();
        assert(!offsets_[id.number - 1], "an object is written once");
        offsets_[id.number - 1] = out_[].length;
        raw(text(id.number, " 0 obj\n"));
    }

    private void raw(scope const(char)[] s)
    {
        import std.string : representation;

        out_ ~= s.representation;
    }
}

private ubyte[] deflated(scope const(ubyte)[] data) @trusted
{
    import std.zlib : compress;

    return cast(ubyte[]) compress(data, 9);
}

/// The nearest whole number, halves away from zero, on every platform alike.
package long rounded(double v) @safe pure nothrow @nogc => cast(long) (v < 0 ? v - 0.5 : v + 0.5);

/// Appends `v` with at most `decimals` decimals, no exponent, no trailing zeros.
void putNumber(W)(ref W w, double v, uint decimals = 2)
in (v == v && v > -1e12 && v < 1e12 && decimals <= 6)
{
    import std.conv : toChars;
    import std.range.primitives : put;

    long scale = 1;
    foreach (_; 0 .. decimals)
        scale *= 10;
    long n = rounded(v * scale);
    if (n < 0)
    {
        put(w, '-');
        n = -n;
    }
    put(w, toChars(n / scale));
    long rest = n % scale;
    if (!rest)
        return;
    put(w, '.');
    while (rest)
    {
        scale /= 10;
        put(w, cast(char) ('0' + rest / scale));
        rest %= scale;
    }
}

///
@("pdf.objects.putNumber")
@safe unittest
{
    static string s(double v, uint decimals = 2)
    {
        Appender!string a;
        putNumber(a, v, decimals);
        return a[];
    }
    assert(s(0) == "0" && s(-0.001) == "0" && s(12) == "12" && s(-1.5) == "-1.5");
    assert(s(3.14159) == "3.14" && s(2.05) == "2.05" && s(0.25, 6) == "0.25");
}

/// Appends `s` as a hexadecimal string in UTF-16, which any text string of a
/// document may be. A malformed byte is a replacement character.
void putTextString(W)(ref W w, scope const(char)[] s, bool mark = true)
{
    import std.format : formattedWrite;
    import std.range.primitives : put;
    import std.utf : byWchar;

    put(w, mark ? "<FEFF" : "<");
    foreach (wchar u; s.byWchar)
        w.formattedWrite!"%04X"(cast(uint) u);
    put(w, ">");
}

///
@("pdf.objects.putTextString")
@safe unittest
{
    Appender!string a;
    putTextString(a, "é𝄞");
    assert(a[] == "<FEFF00E9D834DD1E>");
}

/// A whole file: its table points at its objects.
@("pdf.objects.ObjectWriter")
@safe unittest
{
    import std.algorithm : canFind, startsWith;
    import std.conv : to;
    import std.string : indexOf, lastIndexOf;

    ObjectWriter w;
    w.compress = false;
    const root = w.reserve, info = w.reserve;
    w.put(info, "<<>>");
    w.put(root, "<</Type/Catalog>>");
    const file = () @trusted { return cast(string) w.finish(root, info); }();
    assert(file.startsWith("%PDF-1.7\n") && file.canFind("/Root 1 0 R/Info 2 0 R"));
    const xref = file[file.lastIndexOf("startxref\n") + 10 .. $ - "\n%%EOF\n".length].to!size_t;
    assert(file[xref .. $].startsWith("xref\n0 3\n"));
    const first = file[xref + "xref\n0 3\n0000000000 65535 f \n".length .. $][0 .. 10].to!size_t;
    assert(file[first .. $].startsWith("1 0 obj\n<</Type/Catalog>>"));
}

/**
The one byte layout of what shaders read through pointers
($(LINK2 ../../../../docs/specs/rhi/pipelines.md, pipelines), RHP3).

Root data, and every struct behind a pointer, is a D struct that
$(LREF assertWire) accepts. $(LREF slangOf) writes its declaration for Slang, so
the shader's is generated and never kept in step by hand; a D shader uses the
struct itself. Compile Slang with `-fvk-use-c-layout`.

---
struct Root
{
    GpuPointer!uint output;
    uint count;
    uint padding; // never implied
    Float4 color;
}

mixin assertWire!Root;
enum source = slangOf!Root;
---
*/
module sparkles.rhi.wire;

import std.meta : AliasSeq, staticIndexOf;
import std.traits : FieldNameTuple, Fields;

@safe pure nothrow:

/// The address of a `T`, or of the first of several, as 64 bits.
struct GpuPointer(T)
{
    alias Target = T; ///
    ulong address; ///
}

/// Two or four `T`s, aligned to their size. A triple is an array of three, and a
/// matrix an array of its columns.
struct Vector(T, size_t n)
if (n == 2 || n == 4)
{
    align(T.sizeof * n) T[n] values; ///
    alias values this;
}

alias Float2 = Vector!(float, 2); ///
alias Float4 = Vector!(float, 4); ///
alias Uint2 = Vector!(uint, 2); ///
alias Uint4 = Vector!(uint, 4); ///

/// Why `T`, or a struct it points to, has no layout every path shares, or null
/// where all have one.
enum string wireError(T) = {
    string error = ownError!T;
    static foreach (S; Reached!T)
        if (error is null)
            error = ownError!S;
    return error;
}();

/// Why `T` itself has none, without the structs it points to.
private template ownError(T)
{
    static if (is(T == U[n], U, size_t n))
        enum string ownError = n == 0 ? "an empty array" : ownError!U;
    else static if (is(T == GpuPointer!U, U))
    {
        static if (is(U == void))
            enum string ownError = "a pointer to nothing";
        else static if (is(U == V[m], V, size_t m))
            // Slang would step by the element.
            enum string ownError = "a pointer to an array; point to a struct that holds it";
        else static if (is(U == struct) && StructIn!U.length != 0)
            enum string ownError = null; // one of those it points to, maybe itself
        else
            enum string ownError = ownError!U;
    }
    else static if (is(T == Vector!(U, n), U, size_t n))
        enum string ownError = isScalar!U ? null : U.stringof ~ " is no component of a vector";
    else static if (isScalar!T)
        enum string ownError = null;
    else static if (is(T == struct) && __traits(isPOD, T))
        enum string ownError = structError!T;
    else
        enum string ownError = T.stringof ~ " has no layout that shaders share";
}

/// Every struct `Ts` are made of or point to, at any distance, each once.
private alias Reached(Ts...) = Walk!(Group!(), Ts);

private struct Group(Ts...)
{
    alias Types = Ts;
}

private template Walk(Done, Todo...)
{
    static if (Todo.length == 0)
        alias Walk = Done.Types;
    else static if (StructIn!(Todo[0]).length == 0 || staticIndexOf!(StructIn!(Todo[0]), Done.Types) >= 0)
        alias Walk = Walk!(Done, Todo[1 .. $]);
    else
        alias Walk = Walk!(Group!(Done.Types, StructIn!(Todo[0])), Todo[1 .. $], Fields!(StructIn!(Todo[0])));
}

/// A scalar, and its name in Slang.
private alias Scalars = AliasSeq!(byte, "int8_t", ubyte, "uint8_t", short, "int16_t", ushort, "uint16_t", int, "int",
    uint, "uint", long, "int64_t", ulong, "uint64_t", float, "float", double, "double");

private enum bool isScalar(T) = staticIndexOf!(T, Scalars) >= 0;

/// What the layout asks the address of a `T` to be a multiple of. It is no more
/// than `T.sizeof` asks for, and a root may need more (`DeviceCaps.rootAlignment`).
template wireAlignment(T)
{
    static if (is(T == U[n], U, size_t n))
        enum size_t wireAlignment = wireAlignment!U;
    else static if (is(T == GpuPointer!U, U) || is(T == Vector!(V, n), V, size_t n) || !is(T == struct))
        enum size_t wireAlignment = T.sizeof;
    else
        enum size_t wireAlignment = {
            size_t most = 1;
            static foreach (F; Fields!T)
                most = wireAlignment!F > most ? wireAlignment!F : most;
            return most;
        }();
}

private string structError(T)()
{
    size_t end;
    static foreach (i, F; Fields!T)
    {{
        enum name = T.stringof ~ "." ~ FieldNameTuple!T[i];
        if (const error = ownError!F)
            return name ~ ": " ~ error;
        if (T.tupleof[i].offsetof != end)
            return name ~ " comes after padding that is not declared";
        if (end % wireAlignment!F != 0)
            return name ~ " is not aligned";
        end += F.sizeof;
    }}
    if (T.sizeof % wireAlignment!T != 0)
        return T.stringof ~ " has a size that misaligns an array of it";
    return end == 0 ? T.stringof ~ " is empty" : null;
}

/// Checks `T` while compiling, and every struct it points to: every field's
/// offset, the stride of every array and the size of every struct.
mixin template assertWire(T)
{
    import sparkles.rhi.wire : wireError;

    static assert(wireError!T is null, wireError!T);
}

// ---------------------------------------------------------------------------
// The declaration for Slang

/// The declarations of `Ts` and of each struct they hold or point to, once. Two
/// that differ need two names, of which Slang sees the last part alone.
string slangOf(Ts...)()
{
    static assert(sharedName!Ts is null, "two structs are named " ~ sharedName!Ts);
    string text;
    string[] done;
    static foreach (T; Ts)
    {
        static assert(wireError!T is null, wireError!T);
        declare!T(text, done);
    }
    return text;
}

/// A name that two of the structs have, or null.
private enum string sharedName(Ts...) = {
    string[] names;
    static foreach (S; Reached!Ts)
    {
        foreach (name; names)
            if (name == __traits(identifier, S))
                return name;
        names ~= __traits(identifier, S);
    }
    return null;
}();

/// Declares the struct `T` is made of, and before it each one it needs, once.
private void declare(T)(ref string text, ref string[] done)
{
    static if (StructIn!T.length != 0)
    {
        alias S = StructIn!T[0];
        foreach (name; done)
            if (name == __traits(identifier, S))
                return;
        done ~= __traits(identifier, S);
        static foreach (F; Fields!S)
            declare!F(text, done);
        text ~= (text.length ? "\n" : "") ~ declaration!S;
    }
}

/// The struct a type is made of, if it is made of one.
private template StructIn(T)
{
    static if (is(T == U[n], U, size_t n))
        alias StructIn = StructIn!U;
    else static if (is(T == GpuPointer!U, U))
        alias StructIn = StructIn!U;
    else static if (is(T == Vector!(U, n), U, size_t n) || !is(T == struct))
        alias StructIn = AliasSeq!();
    else
        alias StructIn = AliasSeq!T;
}


private string declaration(T)()
{
    string text = "struct " ~ __traits(identifier, T) ~ "\n{\n";
    size_t end;
    static foreach (i, F; Fields!T)
    {
        text ~= "    " ~ slangName!F ~ " " ~ FieldNameTuple!T[i] ~ slangDimensions!F ~ ";\n";
        end += F.sizeof;
    }
    // What D adds so that an array of it stays aligned.
    const tail = T.sizeof - end;
    if (tail != 0)
        text ~= (tail % 4 == 0 ? "    uint tailPadding[" ~ decimal(tail / 4)
            : tail % 2 == 0 ? "    uint16_t tailPadding[" ~ decimal(tail / 2) : "    uint8_t tailPadding[" ~ decimal(tail))
            ~ "];\n";
    return text ~ "};\n";
}

private template slangName(T)
{
    static if (is(T == U[n], U, size_t n))
        enum string slangName = slangName!U;
    else static if (is(T == GpuPointer!U, U))
        enum string slangName = slangName!U ~ "*";
    else static if (is(T == Vector!(U, n), U, size_t n))
        enum string slangName = is(U == float) || is(U == int) || is(U == uint) ? U.stringof ~ decimal(n)
            : "vector<" ~ slangName!U ~ ", " ~ decimal(n) ~ ">";
    else static if (is(T == struct))
        enum string slangName = __traits(identifier, T);
    else
        enum string slangName = Scalars[staticIndexOf!(T, Scalars) + 1];
}

/// C's order: the outermost first.
private template slangDimensions(T)
{
    static if (is(T == U[n], U, size_t n))
        enum string slangDimensions = "[" ~ decimal(n) ~ "]" ~ slangDimensions!U;
    else
        enum string slangDimensions = "";
}

private string decimal(size_t n) => (n >= 10 ? decimal(n / 10) : "") ~ cast(char)('0' + n % 10);

version (unittest)
{
    private struct Leaf
    {
        float[3] triple;
        ushort half;
    }

    private struct Tree
    {
        uint count;
        float[3] vector;
        Float4[3] columns;
        GpuPointer!Leaf leaves;
        GpuPointer!Float2 points;
        Leaf[2][3] nested;
        ulong wide;
    }
}

/// Offsets, strides and sizes are D's, and the declaration says all padding.
@("rhi.wire.slangOf")
@safe pure nothrow unittest
{
    mixin assertWire!Tree;
    static assert(Leaf.sizeof == 16 && wireAlignment!Leaf == 4);
    static assert(Tree.columns.offsetof == 16 && Tree.nested.offsetof == 80 && Tree.wide.offsetof == 176);
    static assert(Tree.sizeof == 192 && wireAlignment!Tree == 16);
    assert(slangOf!Tree == `struct Leaf
{
    float triple[3];
    uint16_t half;
    uint16_t tailPadding[1];
};

struct Tree
{
    uint count;
    float vector[3];
    float4 columns[3];
    Leaf* leaves;
    float2* points;
    Leaf nested[3][2];
    uint64_t wide;
    uint tailPadding[2];
};
`);
}

/// What paths would lay out apart is refused, by name.
@("rhi.wire.wireError")
@safe pure nothrow unittest
{
    static struct Implied { uint a; ulong b; }
    static struct Packed { align(1): ushort a; uint b; }
    static struct Flag { bool on; }
    static struct Deep { GpuPointer!uint fine; Implied[2] broken; }
    static struct Triple { Vector!(ubyte, 2) a; real b; }
    static struct Nothing {}
    static assert(wireError!Implied == "Implied.b comes after padding that is not declared");
    static assert(wireError!Packed == "Packed.b is not aligned");
    static assert(wireError!Flag == "Flag.on: bool has no layout that shaders share");
    static assert(wireError!Deep == "Deep.broken: Implied.b comes after padding that is not declared");
    static assert(wireError!Triple !is null && wireError!Nothing !is null && wireError!(uint*) !is null);
    static assert(wireError!(Vector!(float, 4)[7]) is null);
    // Laid out without a gap, and yet no array of it, nor its pointer, is aligned.
    static struct Short { align(1): ulong a; ubyte b; }
    static struct Shifted { align(1): uint a; GpuPointer!uint at; uint b; }
    static assert(wireError!Short == "Short has a size that misaligns an array of it");
    static assert(wireError!Shifted == "Shifted.at is not aligned");
    static struct Hollow { uint a; uint[0] none; uint[2][0] either; }
    static assert(wireError!Hollow == "Hollow.none: an empty array" && wireError!(uint[2][0]) == "an empty array");
    // What D copies or ends by a function of its own.
    static struct Owner { uint a; ~this() @safe pure nothrow {} }
    static struct Copied { uint a; this(ref Copied) @safe pure nothrow {} }
    static assert(wireError!Owner == "Owner has no layout that shaders share");
    static assert(wireError!(GpuPointer!(Copied[1])) !is null && wireError!Copied == "Copied has no layout that shaders share");
}

version (unittest)
{
    private struct Scalar { byte a; ubyte b; short c; ushort d; ubyte[2] e; int f; uint g; long h; ulong i; float j;
        float k; double l; }

    private struct Pairs { Vector!(byte, 2) a; Vector!(ubyte, 2) b; Vector!(short, 2) c; Vector!(ushort, 4) d;
        Vector!(int, 4) e; Vector!(uint, 2) f; Vector!(float, 2) g; Vector!(long, 2) h; Vector!(ulong, 4) i;
        Vector!(double, 2) j; Vector!(double, 2) k; }

    private struct Tail1 { double a; ubyte b; }
    private struct Tail2 { ulong a; ushort[3] b; }
    private struct Tail3 { uint a; ubyte b; }
    private struct Tail4 { double a; float b; }
    private struct Single { ubyte a; }
    private align(32) struct Wide { uint a; }

    private struct Every { GpuPointer!Scalar scalars; GpuPointer!Pairs pairs; Tail1 a; Tail2 b; Tail3[2] c; Tail4 d;
        GpuPointer!Single e; GpuPointer!Wide f; GpuPointer!(Vector!(ubyte, 4))[2] g; }
}

/// Every scalar and vector by its name in Slang, and every kind of tail.
@("rhi.wire.slangOf.names")
@safe pure nothrow unittest
{
    mixin assertWire!Every;
    static assert(Tail1.sizeof == 16 && Tail2.sizeof == 16 && Tail3.sizeof == 8 && Wide.sizeof == 32);
    assert(slangOf!Every == `struct Scalar
{
    int8_t a;
    uint8_t b;
    int16_t c;
    uint16_t d;
    uint8_t e[2];
    int f;
    uint g;
    int64_t h;
    uint64_t i;
    float j;
    float k;
    double l;
};

struct Pairs
{
    vector<int8_t, 2> a;
    vector<uint8_t, 2> b;
    vector<int16_t, 2> c;
    vector<uint16_t, 4> d;
    int4 e;
    uint2 f;
    float2 g;
    vector<int64_t, 2> h;
    vector<uint64_t, 4> i;
    vector<double, 2> j;
    vector<double, 2> k;
};

struct Tail1
{
    double a;
    uint8_t b;
    uint8_t tailPadding[7];
};

struct Tail2
{
    uint64_t a;
    uint16_t b[3];
    uint16_t tailPadding[1];
};

struct Tail3
{
    uint a;
    uint8_t b;
    uint8_t tailPadding[3];
};

struct Tail4
{
    double a;
    float b;
    uint tailPadding[1];
};

struct Single
{
    uint8_t a;
};

struct Wide
{
    uint a;
    uint tailPadding[7];
};

struct Every
{
    Scalar* scalars;
    Pairs* pairs;
    Tail1 a;
    Tail2 b;
    Tail3 c[2];
    Tail4 d;
    Single* e;
    Wide* f;
    vector<uint8_t, 4>* g[2];
};
`);
}

/// What a pointer leads to is held to the same, at any distance, whether the
/// struct is declared for Slang or only asserted.
@("rhi.wire.pointees")
@safe pure nothrow unittest
{
    static struct Implied { uint a; ulong b; }
    static struct Far { GpuPointer!Implied at; }
    static struct Near { GpuPointer!(GpuPointer!Far)[2] at; }
    static assert(wireError!Far == "Implied.b comes after padding that is not declared");
    static assert(wireError!Near == wireError!Far && wireError!(GpuPointer!Implied) == wireError!Far);
    static assert(!__traits(compiles, slangOf!Near) && !__traits(compiles, { mixin assertWire!Near; }));

    // Slang's pointer to an array's element would step by the element.
    static struct Triples { GpuPointer!(float[3]) at; }
    static assert(wireError!Triples == "Triples.at: a pointer to an array; point to a struct that holds it");
    static assert(wireError!(GpuPointer!(GpuPointer!(float[3]))) !is null);
    static assert(wireError!(GpuPointer!void) !is null && wireError!(GpuPointer!bool) !is null);
    static assert(!__traits(compiles, slangOf!Triples));

    // A declaration names its struct without what it is nested in.
    static struct One { static struct Node { uint a, b; } GpuPointer!Node nodes; }
    static struct Two { static struct Node { ulong x; } GpuPointer!Node nodes; }
    static assert(wireError!One is null && wireError!Two is null);
    static assert(__traits(compiles, slangOf!One) && __traits(compiles, slangOf!(One, One)));
    static assert(!__traits(compiles, slangOf!(One, Two)));
    // ditto: met through a second pointer
    static struct Beyond { GpuPointer!(GpuPointer!Two) two; GpuPointer!One one; }
    static assert(!__traits(compiles, slangOf!Beyond));
}

version (unittest) private struct Link
{
    GpuPointer!Link next;
    GpuPointer!Other other;
}

version (unittest) private struct Other
{
    GpuPointer!Link back;
}

/// Structs may point to themselves and to each other.
@("rhi.wire.cycles")
@safe pure nothrow unittest
{
    mixin assertWire!Link;
    assert(slangOf!Link == `struct Other
{
    Link* back;
};

struct Link
{
    Link* next;
    Other* other;
};
`);
}

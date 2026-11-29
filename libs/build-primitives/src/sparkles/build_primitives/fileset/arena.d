/**
The resolution machine's arenas: storage of a fixed length whose elements
are written before they are read, its top kept beside it and its memory
reused below a top put back. Sized to a resolution's limits, an arena is
mapped afresh, so its pages are the kernel's zero pages until written: a
resolution pays for the entries and names it holds, not for the room its
limits give it. Its own module, since the machine's import nothing that
reaches the system (FSM1); mapping memory is no I/O.
*/
module sparkles.build_primitives.fileset.arena;

/// An arena of `T`: see the module. The resolver's alone: what it lends is
/// valid only while the arena lives, which the resolution it belongs to sees to.
package(sparkles.build_primitives.fileset) struct Arena(T)
{
    import std.traits : hasElaborateDestructor, hasIndirections;

    static assert(!hasIndirections!T && !hasElaborateDestructor!T, "an arena holds plain values: "
        ~ T.stringof);

    private T[] block;

    @disable this(this);

    ~this() @trusted nothrow @nogc
    {
        release();
    }

    /// Sizes the arena to `n` elements, once.
    @property void length(size_t n) @trusted nothrow @nogc
    in (block is null, "an arena is sized once")
    {
        import core.exception : onOutOfMemoryError;

        if (n == 0)
            return;
        import core.checkedint : mulu;

        bool overflow;
        const bytes = mulu(n, T.sizeof, overflow);
        if (overflow)
            onOutOfMemoryError();
        version (Posix)
        {
            import core.sys.posix.sys.mman : MAP_ANON, MAP_FAILED, MAP_PRIVATE, mmap, PROT_READ, PROT_WRITE;

            auto p = mmap(null, bytes, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
            if (p == MAP_FAILED)
                onOutOfMemoryError();
        }
        else
        {
            import core.memory : pureCalloc;

            auto p = pureCalloc(n, T.sizeof);
            if (p is null)
                onOutOfMemoryError();
        }
        block = (cast(T*) p)[0 .. n];
    }

    /// The number of elements it holds room for.
    @property size_t length() const @safe pure nothrow @nogc => block.length;
    size_t opDollar() const @safe pure nothrow @nogc => block.length; ///

    // Bound to the arena, as a buffer's views are: `-preview=dip1000` keeps
    // them from outliving a `scope` one.
    ref inout(T) opIndex(size_t i) inout return scope @safe pure nothrow @nogc => block[i]; ///
    inout(T)[] opSlice() inout return scope @safe pure nothrow @nogc => block; ///

    private void release() @trusted nothrow @nogc
    {
        if (block is null)
            return;
        version (Posix)
        {
            import core.sys.posix.sys.mman : munmap;

            munmap(block.ptr, block.length * T.sizeof);
        }
        else
        {
            import core.memory : pureFree;

            pureFree(block.ptr);
        }
        block = null;
    }
}

/// An arena's elements start as zero bytes, take what is written, and its
/// storage goes with it.
@("fileset.arena.Arena")
@safe nothrow @nogc unittest
{
    Arena!ulong a;
    a.length = 1 << 20;
    assert(a.length == 1 << 20 && a[0] == 0 && a[$ - 1] == 0);
    a[7] = 42;
    assert(a[][7] == 42);
    Arena!char none;
    assert(none.length == 0);
}

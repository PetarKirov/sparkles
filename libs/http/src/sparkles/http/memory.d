/**
Where the library's memory comes from, and a growable block whose growth can
fail (HX11, HX14 and HX15 of `docs/specs/http/SPEC.md`).
*/
module sparkles.http.memory;

import core.memory : pureFree, pureRealloc;

/**
The source of memory. `resize` acts like C's `realloc`: it allocates for a null
block, frees for a size of 0, and returns null when it refuses, in which case
the block stays as it was. The default is the C heap.
*/
struct HttpMemory
{
    ///
    alias Resize = void* function(void* context, void* block, size_t size) @system pure nothrow @nogc;

    Resize resize; ///
    void* context; /// the first argument of `resize`

    package void* opCall(void* block, size_t size) const @system pure nothrow @nogc
    {
        if (resize !is null)
            return resize(cast(void*) context, block, size);
        if (size != 0)
            return pureRealloc(block, size);
        pureFree(block);
        return null;
    }
}

/**
An array that grows at its end and keeps its memory when it is cleared. Growing
moves it, so a slice of it is valid until the next operation that adds.
*/
package struct Room(T)
if (__traits(isPOD, T))
{
    private T* _items;
    private uint _length, _capacity;
    private HttpMemory _memory;

@safe pure nothrow @nogc:
    @disable this(this);

    ///
    this(return scope HttpMemory memory)
    {
        _memory = memory;
    }

    ~this() scope @trusted
    {
        if (_items !is null)
            _memory(_items, 0);
        _items = null;
        _length = _capacity = 0;
    }

    ///
    size_t length() const scope => _length;

    /// The items. The memory stays where it is until something is added.
    inout(T)[] opSlice() inout return scope @trusted => _items[0 .. _length];

    /// Keeps the first `n` items.
    void truncate(size_t n) scope
    in (n <= _length)
    {
        _length = cast(uint) n;
    }

    /// Makes room for `more` items; false when memory is refused.
    bool reserve(size_t more) scope @trusted
    {
        const size_t wanted = _length + more;
        if (wanted <= _capacity)
            return true;
        enum size_t largest = uint.max / T.sizeof;
        if (more > largest || wanted > largest)
            return false;
        size_t capacity = _capacity < 64 / T.sizeof + 1 ? 64 / T.sizeof + 1 : _capacity;
        while (capacity < wanted)
            capacity *= 2;
        if (capacity > largest)
            capacity = largest;
        auto moved = _memory(_items, capacity * T.sizeof);
        if (moved is null)
            return false;
        _items = cast(T*) moved;
        _capacity = cast(uint) capacity;
        return true;
    }

    /// Adds; false when memory is refused, and nothing is added then.
    bool put(scope const(T)[] items) scope @trusted
    {
        import core.stdc.string : memcpy;

        if (!reserve(items.length))
            return false;
        if (items.length)
            memcpy(_items + _length, items.ptr, items.length * T.sizeof);
        _length += cast(uint) items.length;
        return true;
    }

    /// ditto
    bool put(T item) scope @trusted => put((&item)[0 .. 1]);
}

/// Growth keeps the items, and a refusal changes nothing.
@("memory.Room.growsAndRefuses")
@safe pure nothrow @nogc unittest
{
    import sparkles.http.counted_memory : CountedMemory;

    CountedMemory counted;
    {
        auto room = Room!char(counted.source);
        foreach (_; 0 .. 100)
            assert(room.put("0123456789"));
        assert(room.length == 1000 && room[][990 .. 1000] == "0123456789");
        counted.refuseFrom = counted.requests;
        static immutable char[3000] large = 'x';
        assert(!room.put(large[]) && room.length == 1000);
        room.truncate(0);
        assert(room.put(large[0 .. 1000]), "cleared memory is used again");
        assert(counted.blocks == 1);
    }
    assert(counted.blocks == 0);
}

/**
Memory from a source that the program names, and that may refuse.

$(REF Buffer, sparkles,base,buffer) ends the program when there is no memory. A
library that serves a network has to fail one connection instead, and a program
may want to give it memory of its own or to bound it. Such a library takes a
$(LREF MemorySource) and keeps its data in $(LREF SourcedArray)s, whose growth
reports a refusal.
*/
module sparkles.base.memory_source;

import core.memory : pureFree, pureRealloc;

/**
The source of memory. `resize` acts like C's `realloc`: it allocates for a null
block, frees for a size of 0, and returns null when it refuses, in which case
the block stays as it was. The default is the C heap.
*/
struct MemorySource
{
    ///
    alias Resize = void* function(void* context, void* block, size_t size) @system pure nothrow @nogc;

    Resize resize; ///
    void* context; /// the first argument of `resize`

    /// A constructor, because LDC 1.42 takes a struct literal for a call of `opCall`.
    this(Resize resize, return scope void* context) @safe pure nothrow @nogc
    {
        this.resize = resize;
        this.context = context;
    }

    void* opCall(void* block, size_t size) const @system pure nothrow @nogc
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
struct SourcedArray(T)
if (__traits(isPOD, T))
{
    private T* _items;
    private uint _length, _capacity;
    private MemorySource _memory;

@safe pure nothrow @nogc:
    @disable this(this);

    ///
    this(return scope MemorySource memory)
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

    /// Where the memory comes from.
    MemorySource memory() const scope @trusted => cast(MemorySource) _memory;

    /// Keeps the first `n` items.
    void truncate(size_t n) scope
    in (n <= _length)
    {
        _length = cast(uint) n;
    }

    /// Makes room for `more` items; false when memory is refused. The memory at least
    /// doubles, and is as large as needed if that is more.
    bool reserve(size_t more) scope @trusted
    {
        const size_t wanted = _length + more;
        if (wanted <= _capacity)
            return true;
        enum size_t largest = uint.max / T.sizeof;
        if (more > largest || wanted > largest)
            return false;
        enum size_t least = T.sizeof > 64 ? 1 : 64 / T.sizeof;
        size_t capacity = _capacity * size_t(2);
        if (capacity < least)
            capacity = least;
        if (capacity < wanted)
            capacity = wanted;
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

    /// The room behind the items, for whoever writes there before $(LREF extend).
    /// What it holds is whatever was there.
    T[] spare() return scope @trusted => _items[_length .. _capacity];

    /// Takes the first `n` items of the room that $(LREF spare) gave.
    void extend(size_t n) scope
    in (n <= _capacity - _length)
    {
        _length += cast(uint) n;
    }

    /// Drops the first `n` items and moves the others to the front.
    void dropFront(size_t n) scope @trusted
    in (n <= _length)
    {
        import core.stdc.string : memmove;

        if (n != 0)
            memmove(_items, _items + n, (_length - n) * T.sizeof);
        _length -= cast(uint) n;
    }
}

/// Counts what is held, and refuses from a chosen request on: for tests of what a
/// library does without memory.
struct CountingSource
{
    size_t requests; /// how often memory was asked for
    size_t blocks;   /// what is held now
    size_t refuseFrom = size_t.max; /// the first request that is refused

    /// The source. This value has to stay where it is.
    MemorySource source() return @trusted pure nothrow @nogc
        => MemorySource(&resize, &this);

    private static void* resize(void* context, void* block, size_t size) @system pure nothrow @nogc
    {
        auto self = cast(CountingSource*) context;
        if (size == 0)
        {
            self.blocks -= block !is null;
            pureFree(block);
            return null;
        }
        if (self.requests++ >= self.refuseFrom)
            return null;
        auto made = pureRealloc(block, size);
        self.blocks += block is null && made !is null;
        return made;
    }
}

/// Growth keeps the items, and a refusal changes nothing.
@("memory_source.SourcedArray.growsAndRefuses")
@safe pure nothrow @nogc unittest
{
    CountingSource counted;
    {
        auto room = SourcedArray!char(counted.source);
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

@("memory_source.SourcedArray.spare")
@safe pure nothrow @nogc unittest
{
    SourcedArray!ubyte a;
    assert(a.spare.length == 0);
    assert(a.reserve(10) && a.length == 0 && a.spare.length >= 10);
    static immutable ubyte[4] content = [1, 2, 3, 4];
    a.spare[0 .. 4] = content[];
    a.extend(4);
    a.dropFront(1);
    assert(a[] == content[1 .. $]);
    a.dropFront(0);
    a.dropFront(3);
    assert(a.length == 0);
}

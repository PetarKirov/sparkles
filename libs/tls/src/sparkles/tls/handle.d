/// Shared ownership of the objects behind trust, credentials and
/// configurations. Loops on several threads may share them.
module sparkles.tls.handle;

import core.atomic : atomicOp;
import core.lifetime : emplace;
import core.memory : pureFree, pureMalloc;

/**
A counted reference to a `T` on the C heap. `T.release()` runs when the last
one goes. The counted object does not change after its creation.
*/
package struct Handle(T)
{
nothrow @nogc:
    private static struct Block
    {
        shared uint references = 1;
        T value;
    }

    private Block* _block;

    /// A new object with one owner; empty when there is no memory.
    static Handle create() @trusted
    {
        Handle made;
        made._block = cast(Block*) pureMalloc(Block.sizeof);
        if (made._block !is null)
            emplace(made._block);
        return made;
    }

    this(this) @safe
    {
        if (_block !is null)
            _block.references.atomicOp!"+="(1);
    }

    ~this() @trusted
    {
        if (_block is null || _block.references.atomicOp!"-="(1) != 0)
            return;
        _block.value.release();
        pureFree(_block);
        _block = null;
    }

    bool isSet() const @safe pure => _block !is null;

    /// The object. Valid while this handle, or a copy of it, lives.
    inout(T)* get() inout return scope @safe pure => &_block.value;
}

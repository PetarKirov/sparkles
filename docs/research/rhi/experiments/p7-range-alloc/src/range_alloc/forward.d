/**
Forwarding a parent's optional primitives: the elastic-composition half of
every shell here (DbI guidelines §4.4). A composite defines a primitive exactly
when its parent has it, and never otherwise.
*/
module range_alloc.forward;

/**
Defines each optional primitive the field named `field` has, forwarding to
it, except those named in `skip` (the shell defines them itself). The
attributes infer from the parent's.
*/
mixin template ForwardPrimitives(string field, string[] skip = [])
{
    import range_alloc.extent : ExtentOf, Ternary, hasAlignedAllocate, hasAllocateAll, hasAvailable,
        hasDeallocate, hasDeallocateAll, hasEmpty, hasExpand, hasGoodAllocSize, hasOwns;

    private alias ForwardParent = typeof(mixin(field));

    private static bool forwardSkips(string name)
    {
        foreach (s; skip)
            if (s == name)
                return true;
        return false;
    }

    static if (!forwardSkips("alignedAllocate") && hasAlignedAllocate!ForwardParent)
        ExtentOf!ForwardParent alignedAllocate(ulong n, ulong a) => mixin(field).alignedAllocate(n, a);

    static if (!forwardSkips("goodAllocSize") && hasGoodAllocSize!ForwardParent)
        ulong goodAllocSize(ulong n) => mixin(field).goodAllocSize(n);

    static if (!forwardSkips("deallocate") && hasDeallocate!ForwardParent)
        bool deallocate(ExtentOf!ForwardParent e) => mixin(field).deallocate(e);

    static if (!forwardSkips("deallocateAll") && hasDeallocateAll!ForwardParent)
        bool deallocateAll() => mixin(field).deallocateAll();

    static if (!forwardSkips("owns") && hasOwns!ForwardParent)
        Ternary owns(ExtentOf!ForwardParent e) => mixin(field).owns(e);

    static if (!forwardSkips("expand") && hasExpand!ForwardParent)
        bool expand(ref ExtentOf!ForwardParent e, ulong delta) => mixin(field).expand(e, delta);

    static if (!forwardSkips("empty") && hasEmpty!ForwardParent)
        Ternary empty() => mixin(field).empty();

    static if (!forwardSkips("allocateAll") && hasAllocateAll!ForwardParent)
        ExtentOf!ForwardParent allocateAll() => mixin(field).allocateAll();

    static if (!forwardSkips("available") && hasAvailable!ForwardParent)
        ulong available() => mixin(field).available();
}

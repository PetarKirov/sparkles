/**
What P9 needs from QuartzCore, CoreGraphics and the Objective-C runtime, declared
by hand from the macOS 27.2 SDK in the manner of $(MREF nga, metal, bindings).
*/
module layer;

import core.attribute : selector;
import core.stdc.stdlib : calloc, free;

import nga.metal.bindings;

struct CGSize
{
    double width, height;
}

extern (C) nothrow @nogc
{
    extern __gshared void*[32] _NSConcreteStackBlock;
    void* _Block_copy(const(void)* block);
    void _Block_release(const(void)* block);
    void objc_setAssociatedObject(void* object, const(void)* key, void* value, size_t policy);
    double CACurrentMediaTime();

    uint CGMainDisplayID();
    uint CGDisplayIsAsleep(uint display);
    int CGGetActiveDisplayList(uint max, uint* displays, uint* count);
    void* CGDisplayCopyDisplayMode(uint display);
    double CGDisplayModeGetRefreshRate(void* mode);
    void* CGSessionCopyCurrentDictionary();
    void* CFDictionaryGetValue(void* dictionary, const(void)* key);
    void* CFStringCreateWithCString(void* allocator, const(char)* text, uint encoding);
    ubyte CFBooleanGetValue(void* value);
    void CFRelease(void* value);
}

extern (Objective-C):

/// `CAMetalLayer`, as the `void*` `sparkles:wsi` hands out.
extern interface CAMetalLayer : NSObjectProtocol
{
    nothrow @nogc:
    MTLDevice device() @selector("device");
    void setDevice(MTLDevice value) @selector("setDevice:");
    void setPixelFormat(MTLPixelFormat value) @selector("setPixelFormat:");
    void setFramebufferOnly(bool value) @selector("setFramebufferOnly:");
    CGSize drawableSize() @selector("drawableSize");
    void setDrawableSize(CGSize value) @selector("setDrawableSize:");
    NSUInteger maximumDrawableCount() @selector("maximumDrawableCount");
    void setMaximumDrawableCount(NSUInteger value) @selector("setMaximumDrawableCount:");
    void setDisplaySyncEnabled(bool value) @selector("setDisplaySyncEnabled:");
    bool displaySyncEnabled() @selector("displaySyncEnabled");
    void setAllowsNextDrawableTimeout(bool value) @selector("setAllowsNextDrawableTimeout:");
    MTLResidencySet residencySet() @selector("residencySet");
    CAMetalDrawable nextDrawable() @selector("nextDrawable");
}

/// `id<CAMetalDrawable>`.
extern interface CAMetalDrawable : MTLDrawable
{
    nothrow @nogc:
    MTLTexture texture() @selector("texture");
    void present() @selector("present");
    void addPresentedHandler(void* block) @selector("addPresentedHandler:");
    double presentedTime() @selector("presentedTime");
    NSUInteger drawableID() @selector("drawableID");
}

/// The part of `NSWindow` the scenarios call beside `sparkles:wsi`.
extern interface NSWindow : NSObjectProtocol
{
    nothrow @nogc:
    void orderOut(NSObjectProtocol sender) @selector("orderOut:");
    void orderFrontRegardless() @selector("orderFrontRegardless");
    void close() @selector("close");
    ulong occlusionState() @selector("occlusionState");
    bool isVisible() @selector("isVisible");
    bool isMiniaturized() @selector("isMiniaturized");
    void miniaturize(NSObjectProtocol sender) @selector("miniaturize:");
    void deminiaturize(NSObjectProtocol sender) @selector("deminiaturize:");
    void setContentSize(CGSize size) @selector("setContentSize:");
    double backingScaleFactor() @selector("backingScaleFactor");
}

extern (D):

// ---------------------------------------------------------------------------
// Blocks: one captured pointer, an optional call and an optional disposal.

private extern (C) struct Block
{
    void* isa;
    int flags;
    int reserved;
    extern (C) void function(Block*, void*) nothrow invoke;
    const(Descriptor)* descriptor;
    void* context;
}

private extern (C) struct Descriptor
{
    ulong reserved, size;
    extern (C) void function(void*, void*) nothrow copy;
    extern (C) void function(void*) nothrow dispose;
}

private extern (C) void copyNothing(void*, void*) nothrow
{
}

private extern (C) void doNothing(Block*, void*) nothrow
{
}

// ---------------------------------------------------------------------------
// When an object is deallocated

/// Records when a native object's `dealloc` ran, without keeping it alive.
struct Death
{
    shared double at = 0; /// `CACurrentMediaTime`, 0 while the object lives.

    bool happened() const nothrow @nogc
    {
        import core.atomic : atomicLoad;
        return atomicLoad(at) != 0;
    }
}

private extern (C) void onDispose(void* block) nothrow
{
    import core.atomic : atomicStore;
    atomicStore((cast(Death*) (cast(Block*) block).context).at, CACurrentMediaTime());
}

/**
Watches `object`: an associated block goes away with it, and its disposal
stamps the time. The `Death` leaks on purpose, since the object may outlive the run.
*/
Death* watch(void* object) nothrow
{
    static immutable descriptor = Descriptor(0, Block.sizeof, &copyNothing, &onDispose);
    auto death = cast(Death*) calloc(1, Death.sizeof);
    death.at = 0;
    auto local = Block(_NSConcreteStackBlock.ptr, 1 << 25, 0, &doNothing, &descriptor, death);
    void* heap = _Block_copy(&local);
    // One association per watch: the key is the record itself.
    objc_setAssociatedObject(object, death, heap, 1 /* RETAIN_NONATOMIC */ );
    _Block_release(heap);
    return death;
}

// ---------------------------------------------------------------------------
// When a drawable is presented

/// What `addPresentedHandler:` reported.
struct Shown
{
    shared double calledAt = 0; /// when the handler ran, 0 until then
    shared double presentedTime = 0; /// 0: never shown, or skipped
}

private extern (C) void onPresented(Block* block, void* drawable) nothrow
{
    import core.atomic : atomicStore;
    auto shown = cast(Shown*) block.context;
    atomicStore(shown.presentedTime, as!CAMetalDrawable(drawable).presentedTime);
    atomicStore(shown.calledAt, CACurrentMediaTime());
}

/// Registers a presented handler on `drawable`; the record leaks, as above.
Shown* watchPresented(CAMetalDrawable drawable) nothrow
{
    static immutable descriptor = Descriptor(0, Block.sizeof, null, null);
    auto shown = cast(Shown*) calloc(1, Shown.sizeof);
    shown.calledAt = 0;
    shown.presentedTime = 0;
    auto local = Block(_NSConcreteStackBlock.ptr, 0, 0, &onPresented, &descriptor, shown);
    drawable.addPresentedHandler(&local); // copies the block
    return shown;
}

// ---------------------------------------------------------------------------
// The session

/// A boolean of the window server's session dictionary.
bool sessionFlag(const(char)* name) nothrow @nogc
{
    void* dictionary = CGSessionCopyCurrentDictionary();
    if (!dictionary) return false;
    scope (exit) CFRelease(dictionary);
    void* key = CFStringCreateWithCString(null, name, 0x08000100);
    scope (exit) CFRelease(key);
    void* value = CFDictionaryGetValue(dictionary, key);
    return value && CFBooleanGetValue(value);
}

/**
A reference to an Objective-C object, for structs on the GC heap and arrays: LDC
emits no `ClassInfo` for an Objective-C interface, yet their `TypeInfo` names it.
*/
struct Ref(T)
{
    private void* object;

nothrow @nogc:
    this(T value) { object = cast(void*) value; }
    T get() => cast(T) object;
    alias get this;
}

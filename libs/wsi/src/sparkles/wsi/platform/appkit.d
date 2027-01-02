/**
Native AppKit lifecycle and Event Horizon host adapter.

AppKit owns the main thread's CFRunLoop. Event Horizon's kqueue descriptor is
wrapped in a `CFFileDescriptor` source, so Cocoa sources, kqueue I/O, timers,
and the cross-thread waker share one run-loop wait. Native callbacks append
owned WSI events; application code runs only when the caller drains them.

The clipboard is the general `NSPasteboard`. A streamed offer is an
`NSPasteboardItem` whose data provider pulls the application's provider into
the `NSData` the pasteboard keeps; a paste reads that `NSData` once and hands
it to the sink in 64 KiB chunks from the dispatch. MIME types become pasteboard
types through `UTType`. AppKit reports no change of the pasteboard, so the
dispatch rereads its `changeCount` on focus gain and at most every 100 ms.
*/
module sparkles.wsi.platform.appkit;

version (OSX):

import core.attribute : selector;

import sparkles.base.buffer : InlineBuffer;
import sparkles.base.pool.pool : Pool, PoolError;
import sparkles.base.text.cstring : hasInteriorNul, toTempStringz;
import sparkles.base.text.utf8 : validateUtf8;
import sparkles.base.text.utf : decodeToken, UtfMode, UtfStatus, scalarUnits;
import sparkles.base.text.utf16 : measureConversion;
import sparkles.base.text.source_map : SourceByteOffset, Utf16Offset,
    MapAffinity, MapResult, MapStatus;
import sparkles.input.events : KeyAction, Mods, PointerButton;
import sparkles.input.pointer : PointerShape;
import core.time : Duration, MonoTime, msecs;

import sparkles.event_horizon.loop : DefaultLoop;
import sparkles.event_horizon.errors : IoErrorStage, IoResult, OpKind, ioErr,
    ioOk;
import sparkles.test_runner.attributes : serial, ThreadAffinity;
import sparkles.wsi.clipboard;
import sparkles.wsi.connection : ConnectionLender, NativeConnection;
import sparkles.wsi.events;
import sparkles.wsi.handles;
import sparkles.wsi.history : PointerSample;
import sparkles.wsi.loop : EventQueue;
import sparkles.wsi.types;

// CoreFoundation's public C surface. These opaque values are owned according
// to the Create Rule and released explicitly by `AppKitWsi.close`.
private alias CFRunLoopRef = void*;
private alias CFRunLoopSourceRef = void*;
private alias CFFileDescriptorRef = void*;
private alias CFStringRef = void*;
private alias CFAllocatorRef = void*;
private alias CFIndex = long;
private alias CFOptionFlags = ulong;

private extern (C) struct CFRunLoopSourceContext
{
    CFIndex version_;
    void* info;
    void* retain;
    void* release;
    void* copyDescription;
    void* equal;
    void* hash;
    void* schedule;
    void* cancel;
    void* perform;
}

private extern (C) struct CFFileDescriptorContext
{
    CFIndex version_;
    void* info;
    void* retain;
    void* release;
    void* copyDescription;
}

private extern (C) nothrow @nogc
{
    int pthread_main_np();
    void* objc_autoreleasePoolPush();
    void objc_autoreleasePoolPop(void* pool);

    CFRunLoopRef CFRunLoopGetCurrent();
    int CFRunLoopRunInMode(CFStringRef mode, double seconds,
        bool returnAfterSourceHandled);
    void CFRunLoopAddSource(CFRunLoopRef runLoop,
        CFRunLoopSourceRef source, CFStringRef mode);
    void CFRunLoopRemoveSource(CFRunLoopRef runLoop,
        CFRunLoopSourceRef source, CFStringRef mode);
    CFFileDescriptorRef CFFileDescriptorCreate(CFAllocatorRef allocator,
        int fd, bool closeOnInvalidate, void* callout,
        CFFileDescriptorContext* context);
    void CFFileDescriptorEnableCallBacks(CFFileDescriptorRef descriptor,
        CFOptionFlags callbackTypes);
    void CFFileDescriptorInvalidate(CFFileDescriptorRef descriptor);
    CFRunLoopSourceRef CFFileDescriptorCreateRunLoopSource(
        CFAllocatorRef allocator, CFFileDescriptorRef descriptor,
        CFIndex order);
    void CFRelease(void* value);
    void CFRunLoopStop(CFRunLoopRef runLoop);

    extern __gshared CFStringRef kCFRunLoopDefaultMode;
    extern __gshared CFStringRef kCFRunLoopCommonModes;
}

private enum CFOptionFlags kCFFileDescriptorReadCallBack = 1;
private enum int kCFRunLoopRunHandledSource = 4;

// CGFloat is double on every macOS architecture supported by this package.
private extern (C) struct NSPoint
{
    double x;
    double y;
}

private extern (C) struct NSSize
{
    double width;
    double height;
}

private extern (C) struct NSRect
{
    NSPoint origin;
    NSSize size;
}

private extern (C) struct NSRange
{
    ulong location;
    ulong length;
}

/// AppKit's NSNotFound (NSIntegerMax) for "no range".
private enum ulong nsNotFound = long.max;

// The Objective-C runtime calls that register NSTextInputClient conformance
// on the D-defined view class: NSView's `inputContext` is non-nil only for
// views whose class adopts the protocol, and D's extern(Objective-C) has no
// protocol-adoption syntax.
private extern (C) nothrow @nogc
{
    void* objc_getProtocol(const(char)* name);
    void* object_getClass(void* object);
    byte class_addProtocol(void* cls, void* protocol);
    void* sel_registerName(const(char)* name);
}

extern (Objective-C):

private extern class NSObject
{
    void release() @selector("release");
    NSObject retain() @selector("retain");
}

private extern class NSString : NSObject
{
    static NSString alloc() @selector("alloc");
    static NSString stringWithUTF8String(const(char)* text)
        @selector("stringWithUTF8String:");
    NSString initWithUTF8String(const(char)* text)
        @selector("initWithUTF8String:");
    const(char)* UTF8String() @selector("UTF8String");
    // The insertText:/setMarkedText: payload is typed NSString here but is
    // NSAttributedString when an IME composes; only the attributed one
    // answers `string`, and dispatch is by instance, not static type.
    bool respondsToSelector(void* selector)
        @selector("respondsToSelector:");
    NSString stringValue() @selector("string");
}

private extern class NSArray : NSObject
{
    static NSArray array() @selector("array");
    static NSArray arrayWithObject(NSObject object)
        @selector("arrayWithObject:");
    ulong count() @selector("count");
    NSObject objectAtIndex(ulong index) @selector("objectAtIndex:");
}

private extern class NSMutableArray : NSArray
{
    static NSMutableArray arrayWithCapacity(ulong capacity)
        @selector("arrayWithCapacity:");
    void addObject(NSObject object) @selector("addObject:");
}

private extern class NSData : NSObject
{
    static NSData dataWithBytes(const(void)* bytes, ulong length)
        @selector("dataWithBytes:length:");
    ulong length() @selector("length");
    const(void)* bytes() @selector("bytes");
}

private extern class NSMutableData : NSData
{
    static NSMutableData dataWithCapacity(ulong capacity)
        @selector("dataWithCapacity:");
    void increaseLengthBy(ulong extra) @selector("increaseLengthBy:");
    void setLength(ulong length) @selector("setLength:");
    void* mutableBytes() @selector("mutableBytes");
}

private extern class NSPasteboard : NSObject
{
    static NSPasteboard generalPasteboard() @selector("generalPasteboard");
    long changeCount() @selector("changeCount");
    long clearContents() @selector("clearContents");
    bool writeObjects(NSArray objects) @selector("writeObjects:");
    NSArray types() @selector("types");
    NSData dataForType(NSString type) @selector("dataForType:");
}

private extern class NSPasteboardItem : NSObject
{
    static NSPasteboardItem alloc() @selector("alloc");
    NSPasteboardItem initialize() @selector("init");
    bool setDataProvider(NSObject provider, NSArray types)
        @selector("setDataProvider:forTypes:");
    bool setData(NSData data, NSString type) @selector("setData:forType:");
}

// UniformTypeIdentifiers (macOS 11): the MIME ↔ pasteboard-type mapping.
private extern class UTType : NSObject
{
    static UTType typeWithMIMEType(NSString mimeType)
        @selector("typeWithMIMEType:");
    static UTType typeWithIdentifier(NSString identifier)
        @selector("typeWithIdentifier:");
    NSString identifier() @selector("identifier");
    NSString preferredMIMEType() @selector("preferredMIMEType");
}

private extern class NSDate : NSObject
{
    static NSDate distantPast() @selector("distantPast");
}

private extern class NSEvent : NSObject
{
    ulong type() @selector("type");
    ushort keyCode() @selector("keyCode");
    ulong modifierFlags() @selector("modifierFlags");
    bool isARepeat() @selector("isARepeat");
    NSString charactersIgnoringModifiers()
        @selector("charactersIgnoringModifiers");
    NSPoint locationInWindow() @selector("locationInWindow");
    long buttonNumber() @selector("buttonNumber");
    double deltaX() @selector("deltaX");
    double deltaY() @selector("deltaY");
    double scrollingDeltaX() @selector("scrollingDeltaX");
    double scrollingDeltaY() @selector("scrollingDeltaY");
    bool hasPreciseScrollingDeltas()
        @selector("hasPreciseScrollingDeltas");
    ulong phase() @selector("phase");
    ulong momentumPhase() @selector("momentumPhase");
    bool isDirectionInvertedFromDevice()
        @selector("isDirectionInvertedFromDevice");
}

private extern class NSResponder : NSObject
{
}

private extern class NSCursor : NSObject
{
    static NSCursor arrowCursor() @selector("arrowCursor");
    static NSCursor IBeamCursor() @selector("IBeamCursor");
    static NSCursor pointingHandCursor() @selector("pointingHandCursor");
    static NSCursor resizeLeftRightCursor()
        @selector("resizeLeftRightCursor");
    static NSCursor resizeUpDownCursor() @selector("resizeUpDownCursor");
    static NSCursor openHandCursor() @selector("openHandCursor");
    static NSCursor closedHandCursor() @selector("closedHandCursor");
    static NSCursor crosshairCursor() @selector("crosshairCursor");
    static NSCursor currentCursor() @selector("currentCursor");
    static void hide() @selector("hide");
    static void unhide() @selector("unhide");
    void set() @selector("set");
}

private extern class NSApplication : NSResponder
{
    static NSApplication sharedApplication() @selector("sharedApplication");
    void setActivationPolicy(long policy) @selector("setActivationPolicy:");
    void finishLaunching() @selector("finishLaunching");
    void activateIgnoringOtherApps(bool flag) @selector("activateIgnoringOtherApps:");
    NSEvent nextEventMatchingMask(ulong mask, NSDate untilDate,
        NSString mode, bool dequeue)
        @selector("nextEventMatchingMask:untilDate:inMode:dequeue:");
    void sendEvent(NSEvent event) @selector("sendEvent:");
    void updateWindows() @selector("updateWindows");
}

private extern class NSView : NSResponder
{
    NSRect bounds() @selector("bounds");
    NSPoint convertPoint(NSPoint point, NSView view)
        @selector("convertPoint:fromView:");
    void setFrameSize(NSSize size) @selector("setFrameSize:");
    void setNeedsDisplay(bool value) @selector("setNeedsDisplay:");
    NSTextInputContext inputContext() @selector("inputContext");
    void setLayer(NSObject layer) @selector("setLayer:");
    void setWantsLayer(bool value) @selector("setWantsLayer:");
    bool respondsToSelector(void* selector) @selector("respondsToSelector:");
    /// macOS 14+: a link that fires with the display the view is on.
    CADisplayLink displayLinkWithTarget(NSObject target, void* selector)
        @selector("displayLinkWithTarget:selector:");
}

private extern class NSRunLoop : NSObject
{
    static NSRunLoop currentRunLoop() @selector("currentRunLoop");
}

/// The view's display link: one callback per refresh of its display while
/// unpaused; `targetTimestamp` is when the frame it starts is shown.
private extern class CADisplayLink : NSObject
{
    void addToRunLoop(NSRunLoop runLoop, NSString mode) @selector("addToRunLoop:forMode:");
    void setPaused(bool paused) @selector("setPaused:");
    double targetTimestamp() @selector("targetTimestamp");
    void invalidate() @selector("invalidate");
}

/**
The layer a window's view hosts, for a GPU to draw into: Metal's, and through
`VK_EXT_metal_surface` MoltenVK's. MoltenVK sizes its drawables from the
swapchain's extent; the layer's `contentsScale` follows the window's backing
scale so the pixels map onto points one to one.
*/
private extern class CAMetalLayer : NSObject
{
    static CAMetalLayer layer() @selector("layer");
    void setContentsScale(double scale) @selector("setContentsScale:");
}

private extern class NSTextInputContext : NSObject
{
    bool handleEvent(NSEvent event) @selector("handleEvent:");
    void discardMarkedText() @selector("discardMarkedText");
}


private extern class NSWindow : NSResponder
{
    NSWindow initWithContentRect(NSRect contentRect, ulong styleMask,
        ulong backing, bool defer_)
        @selector("initWithContentRect:styleMask:backing:defer:");
    void setTitle(NSString title) @selector("setTitle:");
    void setContentView(NSView view) @selector("setContentView:");
    void setDelegate(NSObject delegate_) @selector("setDelegate:");
    void setReleasedWhenClosed(bool value)
        @selector("setReleasedWhenClosed:");
    void center()
        @selector("center");
    void makeKeyAndOrderFront(NSObject sender)
        @selector("makeKeyAndOrderFront:");
    bool makeFirstResponder(NSResponder responder)
        @selector("makeFirstResponder:");
    void setAcceptsMouseMovedEvents(bool value)
        @selector("setAcceptsMouseMovedEvents:");
    void orderOut(NSObject sender) @selector("orderOut:");
    void close() @selector("close");
    double backingScaleFactor() @selector("backingScaleFactor");
    ulong occlusionState() @selector("occlusionState");
    void setContentSize(NSSize size) @selector("setContentSize:");
    void setContentMinSize(NSSize size) @selector("setContentMinSize:");
    bool isZoomed() @selector("isZoomed");
    void zoom(NSObject sender) @selector("zoom:");
    bool isMiniaturized() @selector("isMiniaturized");
    void miniaturize(NSObject sender) @selector("miniaturize:");
    void deminiaturize(NSObject sender) @selector("deminiaturize:");
    bool isKeyWindow() @selector("isKeyWindow");
    ulong styleMask() @selector("styleMask");
    void setCollectionBehavior(ulong behavior) @selector("setCollectionBehavior:");
    void toggleFullScreen(NSObject sender) @selector("toggleFullScreen:");
}

/** Private NSView subclass forwarding only lossless native observations. */
/// UTF-8 view of an insertText/setMarkedText payload (NSString, or
/// NSAttributedString unwrapped through `string`); empty when absent.
/// (`extern (D)`: the module-wide Objective-C linkage label reaches here.)
private extern (D) const(char)[] payloadUtf8(NSString text)
{
    import core.stdc.string : strlen;

    if (text is null)
        return null;
    auto resolved = text.respondsToSelector(sel_registerName("string"))
        ? text.stringValue() : text;
    if (resolved is null)
        return null;
    auto utf8 = resolved.UTF8String();
    return utf8 is null ? null : utf8[0 .. strlen(utf8)];
}

/// UTF-8 view of an `NSString`, valid while its autorelease pool lives;
/// empty for nil.
private extern (D) const(char)[] nsUtf8(NSString text)
{
    import core.stdc.string : strlen;

    if (text is null)
        return null;
    auto utf8 = text.UTF8String();
    return utf8 is null ? null : utf8[0 .. strlen(utf8)];
}

/// Element `index` of an array known to hold strings: D has no checked
/// downcast between Objective-C classes, so the reference is reinterpreted.
private extern (D) NSString stringAt(NSArray array, ulong index)
    => cast(NSString) cast(void*) array.objectAtIndex(index);

private class SparklesWsiView : NSView
{
    static SparklesWsiView alloc() @selector("alloc");
    SparklesWsiView initWithFrame(NSRect frame) @selector("initWithFrame:");

    override void setFrameSize(NSSize size) @selector("setFrameSize:")
    {
        super.setFrameSize(size);
        if (activeOwner !is null)
            activeOwner.onViewMetrics(this);
    }

    void drawRect(NSRect dirty) @selector("drawRect:")
    {
        if (activeOwner !is null)
            activeOwner.onViewDraw(this);
    }

    bool acceptsFirstResponder() @selector("acceptsFirstResponder")
        => true;

    // Deliver the activating click too; without this an inactive window
    // swallows the first mouseDown as click-through activation.
    bool acceptsFirstMouse(NSEvent event) @selector("acceptsFirstMouse:")
        => true;

    // --- NSTextInputClient (adopted at view creation via class_addProtocol)

    void insertText(NSString text, NSRange replacementRange)
        @selector("insertText:replacementRange:")
    {
        if (activeOwner !is null)
            activeOwner.onInsertText(this, payloadUtf8(text));
    }

    void setMarkedText(NSString text, NSRange selectedRange,
        NSRange replacementRange)
        @selector("setMarkedText:selectedRange:replacementRange:")
    {
        if (activeOwner !is null)
            activeOwner.onSetMarkedText(this, payloadUtf8(text),
                selectedRange);
    }

    void unmarkText() @selector("unmarkText")
    {
        if (activeOwner !is null)
            activeOwner.onUnmarkText(this);
    }

    bool hasMarkedText() @selector("hasMarkedText")
        => activeOwner !is null && activeOwner.markedUtf16Length(this) != 0;

    NSRange markedRange() @selector("markedRange")
    {
        const units = activeOwner is null
            ? 0 : activeOwner.markedUtf16Length(this);
        return units == 0 ? NSRange(nsNotFound, 0) : NSRange(0, units);
    }

    NSRange selectedRange() @selector("selectedRange")
        => NSRange(nsNotFound, 0);

    NSString attributedSubstringForProposedRange(NSRange range,
        NSRange* actual)
        @selector("attributedSubstringForProposedRange:actualRange:")
        => null;

    // Candidate-window placement is a later refinement (F07 remaining);
    // a zero rect keeps the protocol total.
    NSRect firstRectForCharacterRange(NSRange range, NSRange* actual)
        @selector("firstRectForCharacterRange:actualRange:")
        => NSRect(NSPoint(0, 0), NSSize(0, 0));

    ulong characterIndexForPoint(NSPoint point)
        @selector("characterIndexForPoint:")
        => nsNotFound;

    // Required by the protocol; no attributed pre-edit styling is consumed.
    NSArray validAttributesForMarkedText()
        @selector("validAttributesForMarkedText")
        => NSArray.array();

    // Non-text keys (arrows, return, escape) surface here during
    // interpretation; they are already delivered as physical keys.
    void doCommandBySelector(void* selector)
        @selector("doCommandBySelector:")
    {
    }

    void keyDown(NSEvent event) @selector("keyDown:")
    {
        if (activeOwner !is null)
            activeOwner.onKey(this, event, true);
        // Text arrives through the NSTextInputClient protocol, never from
        // raw keys: route the event to the input context (non-nil once the
        // class adopted the protocol), which calls insertText/setMarkedText
        // back on this view — for an IME and for plain typing alike.
        auto context = this.inputContext();
        if (context !is null)
            context.handleEvent(event);
    }

    void keyUp(NSEvent event) @selector("keyUp:")
    {
        if (activeOwner !is null)
            activeOwner.onKey(this, event, false);
    }

    void flagsChanged(NSEvent event) @selector("flagsChanged:")
    {
        if (activeOwner !is null)
            activeOwner.onFlagsChanged(this, event);
    }

    void mouseDown(NSEvent event) @selector("mouseDown:")
    {
        if (activeOwner !is null)
            activeOwner.onMouse(this, event, PointerPhase.pressed);
    }

    void mouseUp(NSEvent event) @selector("mouseUp:")
    {
        if (activeOwner !is null)
            activeOwner.onMouse(this, event, PointerPhase.released);
    }

    void rightMouseDown(NSEvent event) @selector("rightMouseDown:")
    {
        if (activeOwner !is null)
            activeOwner.onMouse(this, event, PointerPhase.pressed);
    }

    void rightMouseUp(NSEvent event) @selector("rightMouseUp:")
    {
        if (activeOwner !is null)
            activeOwner.onMouse(this, event, PointerPhase.released);
    }

    void otherMouseDown(NSEvent event) @selector("otherMouseDown:")
    {
        if (activeOwner !is null)
            activeOwner.onMouse(this, event, PointerPhase.pressed);
    }

    void otherMouseUp(NSEvent event) @selector("otherMouseUp:")
    {
        if (activeOwner !is null)
            activeOwner.onMouse(this, event, PointerPhase.released);
    }

    void mouseMoved(NSEvent event) @selector("mouseMoved:")
    {
        if (activeOwner !is null)
            activeOwner.onMouse(this, event, PointerPhase.moved);
    }

    void mouseDragged(NSEvent event) @selector("mouseDragged:")
    {
        if (activeOwner !is null)
            activeOwner.onMouse(this, event, PointerPhase.moved);
    }

    void mouseEntered(NSEvent event) @selector("mouseEntered:")
    {
        if (activeOwner !is null)
            activeOwner.onMouse(this, event, PointerPhase.entered);
    }

    void mouseExited(NSEvent event) @selector("mouseExited:")
    {
        if (activeOwner !is null)
            activeOwner.onMouse(this, event, PointerPhase.left);
    }

    void scrollWheel(NSEvent event) @selector("scrollWheel:")
    {
        if (activeOwner !is null)
            activeOwner.onScrollWheel(this, event);
    }
}

/** Private NSWindow subclass serving as its own delegate. */
private class SparklesWsiWindow : NSWindow
{
    static SparklesWsiWindow alloc() @selector("alloc");
    override SparklesWsiWindow initWithContentRect(NSRect contentRect, ulong styleMask,
        ulong backing, bool defer_)
        @selector("initWithContentRect:styleMask:backing:defer:");

    bool windowShouldClose(NSObject sender) @selector("windowShouldClose:")
    {
        if (activeOwner !is null)
            activeOwner.onCloseRequest(this);
        return false;
    }

    void windowDidResize(NSObject notification) @selector("windowDidResize:")
    {
        if (activeOwner !is null)
            activeOwner.onWindowMetrics(this);
    }

    void windowDidChangeBackingProperties(NSObject notification)
        @selector("windowDidChangeBackingProperties:")
    {
        if (activeOwner !is null)
            activeOwner.onWindowMetrics(this);
    }

    void windowDidChangeOcclusionState(NSObject notification)
        @selector("windowDidChangeOcclusionState:")
    {
        if (activeOwner !is null)
            activeOwner.onOcclusion(this);
    }

    void windowWillStartLiveResize(NSObject notification)
        @selector("windowWillStartLiveResize:")
    {
        if (activeOwner !is null)
            activeOwner.onLiveResize(this, true);
    }

    void windowDidEndLiveResize(NSObject notification)
        @selector("windowDidEndLiveResize:")
    {
        if (activeOwner !is null)
            activeOwner.onLiveResize(this, false);
    }

    void windowDidEnterFullScreen(NSObject notification)
        @selector("windowDidEnterFullScreen:")
    {
        if (activeOwner !is null)
            activeOwner.onToplevelState(this);
    }

    void windowDidExitFullScreen(NSObject notification)
        @selector("windowDidExitFullScreen:")
    {
        if (activeOwner !is null)
            activeOwner.onToplevelState(this);
    }

    void windowDidMiniaturize(NSObject notification)
        @selector("windowDidMiniaturize:")
    {
        if (activeOwner !is null)
            activeOwner.onToplevelState(this);
    }

    void windowDidDeminiaturize(NSObject notification)
        @selector("windowDidDeminiaturize:")
    {
        if (activeOwner !is null)
            activeOwner.onToplevelState(this);
    }

    void windowDidBecomeKey(NSObject notification)
        @selector("windowDidBecomeKey:")
    {
        if (activeOwner !is null)
            activeOwner.onFocus(this, true);
    }

    void windowDidResignKey(NSObject notification)
        @selector("windowDidResignKey:")
    {
        if (activeOwner !is null)
            activeOwner.onFocus(this, false);
    }
}

/// The display link's target: one per window, forwarding each refresh.
private class SparklesWsiFrameTarget : NSObject
{
    static SparklesWsiFrameTarget alloc() @selector("alloc");
    SparklesWsiFrameTarget initialize() @selector("init");

    void onDisplayLink(NSObject link) @selector("onDisplayLink:")
    {
        if (activeOwner !is null)
            activeOwner.onDisplayLink(this);
    }
}

/**
Private `NSPasteboardItemDataProvider`: one per streamed offer, retained by
the pasteboard item it serves. It forwards the pasteboard's request for a
type, and the end of its use, to the owner.
*/
private class SparklesWsiPasteboardProvider : NSObject
{
    static SparklesWsiPasteboardProvider alloc() @selector("alloc");
    SparklesWsiPasteboardProvider initialize() @selector("init");

    void provideDataForType(NSPasteboard pasteboard, NSPasteboardItem item,
        NSString type)
        @selector("pasteboard:item:provideDataForType:")
    {
        if (activeOwner !is null)
            activeOwner.onProvideData(this, item, type);
    }

    void pasteboardFinished(NSPasteboard pasteboard)
        @selector("pasteboardFinishedWithDataProvider:")
    {
        if (activeOwner !is null)
            activeOwner.onProviderFinished();
    }
}

extern (D):

private enum long NSApplicationActivationPolicyRegular = 0;
private enum long NSApplicationActivationPolicyAccessory = 1;
private enum ulong NSWindowStyleMaskTitled = 1;
private enum ulong NSWindowStyleMaskClosable = 2;
private enum ulong NSWindowStyleMaskMiniaturizable = 4;
private enum ulong NSWindowStyleMaskResizable = 8;
private enum ulong NSBackingStoreBuffered = 2;
private enum ulong NSWindowOcclusionStateVisible = 1 << 1;
private enum ulong NSWindowStyleMaskFullScreen = 1 << 14;
private enum ulong NSWindowCollectionBehaviorFullScreenPrimary = 1 << 7;

// AppKit is main-thread-only: every native callback and owner call runs on
// the main thread, so plain TLS is the correct storage for the pin.
private AppKitWsi* activeOwner;

/**
One process-main-thread AppKit WSI owner.

Only one owner may be open because AppKit itself exposes one shared application
and the D-defined delegate classes route through one process-global owner. The
owner is address-pinned for that same reason.
*/
struct AppKitWsi
{
    enum maxWindows = 16;
    enum maxEvents = 128;

    @disable this(this);

    private struct Slot
    {
        SparklesWsiWindow window;
        SparklesWsiView view;
        CAMetalLayer layer; // retained; hosted by `view`
        bool occluded;
        bool liveResizing;
        WindowState state; // last reported
        // `requestFrame`: the view's display link (made on the first
        // request), its target, and whether a request is waiting for it.
        CADisplayLink displayLink;
        SparklesWsiFrameTarget frameTarget;
        bool framePending;
        bool ready;
        SurfaceMetrics metrics;
        bool hasMarked; // a composition is in progress
        ulong markedUnits16;
        bool relativePointer;
    }

    private NSApplication application_;
    private Pool!(WindowId, Slot, maxWindows) windows_;
    private EventQueue!maxEvents events_;
    private ulong nextSequence_ = 1;
    private ulong nextFrameToken_ = 1;
    private bool open_;
    private bool regular_;   // `ActivationPolicy.regular`
    private bool activated_; // brought frontmost with its first window
    private bool closed_;
    private bool hasStickyError_;
    private WsiError stickyError_;

    // Event Horizon kqueue → CFRunLoop bridge.
    private int bridgedKqueue_ = -1;
    private DefaultLoop* hostLoop_;
    private bool inOwnWait_;
    private CFRunLoopRef runLoop_;
    private CFFileDescriptorRef kqueueDescriptor_;
    private CFRunLoopSourceRef kqueueSource_;
    private bool completionReady_;
    private ConnectionLender lender_; // what `beginNativeIo` lends

    /** Opens the AppKit adapter on the process main thread. */
    static WsiResult!void open(out AppKitWsi wsi,
        in WsiConfig config = WsiConfig.init)
    {
        if (auto fault = config.app.fault)
            return appKitFailure!void(WsiOperation.open, 0, fault,
                WsiErrorKind.invalidArgument);
        if (pthread_main_np() == 0)
            return appKitFailure!void(WsiOperation.open, 0,
                "AppKit WSI must open on the process main thread",
                WsiErrorKind.wrongThread);
        if (activeOwner !is null)
            return appKitFailure!void(WsiOperation.open, 0,
                "an AppKit WSI owner is already open",
                WsiErrorKind.unavailable);

        auto pool = objc_autoreleasePoolPush();
        scope (exit) objc_autoreleasePoolPop(pool);
        wsi.application_ = NSApplication.sharedApplication();
        if (wsi.application_ is null)
            return appKitFailure!void(WsiOperation.open, 0,
                "NSApplication.sharedApplication returned nil");
        // Regular by default: a process that opens a window is an application,
        // and an accessory one cannot be brought frontmost by the user. A host
        // that really is an accessory — a panel beside a terminal session —
        // says so in its `WsiConfig`.
        wsi.application_.setActivationPolicy(
            config.activation == ActivationPolicy.accessory
                ? NSApplicationActivationPolicyAccessory
                : NSApplicationActivationPolicyRegular);
        // What `-[NSApplication run]` would do first: without it a process
        // launched from a shell never becomes active, so its windows are
        // never key.
        wsi.application_.finishLaunching();
        wsi.regular_ = config.activation == ActivationPolicy.regular;
        wsi.runLoop_ = CFRunLoopGetCurrent();
        if (wsi.runLoop_ is null)
            return appKitFailure!void(WsiOperation.open, 0,
                "CFRunLoopGetCurrent returned null");
        // A shared instance AppKit keeps for the process' lifetime.
        wsi.pasteboard_ = NSPasteboard.generalPasteboard();
        if (wsi.pasteboard_ is null)
            return appKitFailure!void(WsiOperation.open, 0,
                "NSPasteboard.generalPasteboard returned nil");

        wsi.open_ = true;
        wsi.lender_.open(BackendKind.appkit);
        activeOwner = &wsi;
        return wsiOk();
    }

    /** Creates a native NSWindow and emits ready before its first draw. */
    WsiResult!WindowId createWindow(in WindowConfig config)
    {
        auto owner = requireOwner!WindowId(WsiOperation.createWindow);
        if (owner.hasError)
            return owner;
        if (closed_)
            return appKitFailure!WindowId(WsiOperation.createWindow, 0,
                "WSI is closed", WsiErrorKind.closed);
        if (auto fault = config.fault)
            return appKitFailure!WindowId(WsiOperation.createWindow, 0,
                fault, WsiErrorKind.invalidArgument);
        if (config.transparent
            || config.state != WindowStartupState.normal)
            return appKitFailure!WindowId(WsiOperation.createWindow, 0,
                "requested AppKit startup configuration is not implemented",
                WsiErrorKind.unsupported);
        if (config.parent.valid)
            return appKitFailure!WindowId(WsiOperation.createWindow, 0,
                "AppKit parent windows are not implemented",
                WsiErrorKind.unsupported);

        if (windows_.full)
            return appKitFailure!WindowId(WsiOperation.createWindow, 0,
                "AppKit window capacity reached", WsiErrorKind.capacity);

        auto pool = objc_autoreleasePoolPush();
        scope (exit) objc_autoreleasePoolPop(pool);

        ulong style = config.decorations == DecorationPreference.none
            ? 0 : NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
                | NSWindowStyleMaskMiniaturizable;
        if (config.resizable && config.decorations != DecorationPreference.none)
            style |= NSWindowStyleMaskResizable;
        // The origin is a placeholder: `center` below is what places the
        // window, so a second one does not land exactly on top of the first and
        // a screen smaller than 120 points of inset still shows the title bar.
        const rect = NSRect(NSPoint(0, 0),
            NSSize(config.logicalSize.width, config.logicalSize.height));

        auto window = SparklesWsiWindow.alloc();
        if (window is null)
            return appKitFailure!WindowId(WsiOperation.createWindow, 0,
                "SparklesWsiWindow.alloc returned nil");
        window = window.initWithContentRect(rect,
            style, NSBackingStoreBuffered, false);
        if (window is null)
            return appKitFailure!WindowId(WsiOperation.createWindow, 0,
                "NSWindow initialization failed");

        auto view = SparklesWsiView.alloc().initWithFrame(rect);
        adoptTextInputProtocol(view);
        if (view is null)
        {
            window.release();
            return appKitFailure!WindowId(WsiOperation.createWindow, 0,
                "NSView initialization failed");
        }

        // A layer-hosting view (the layer set before `wantsLayer`): AppKit
        // leaves its contents to whoever draws into the layer, and stops
        // calling `drawRect:`, so readiness and exposure come from the
        // window's notifications instead.
        auto layer = CAMetalLayer.layer();
        if (layer is null)
        {
            view.release();
            window.release();
            return appKitFailure!WindowId(WsiOperation.createWindow, 0,
                "CAMetalLayer.layer returned nil");
        }
        layer.retain();
        layer.setContentsScale(window.backingScaleFactor() > 0 ? window.backingScaleFactor() : 1);
        view.setLayer(layer);
        view.setWantsLayer(true);

        auto reserved = windows_.reserve();
        assert(reserved.hasValue, "capacity was checked above");
        WindowId id = reserved.value;
        const index = id.index;
        ref slot = windows_[id];
        slot.window = window;
        slot.view = view;
        slot.layer = layer;
        slot.ready = false;

        // Terminated at the seam. The array this used to copy into was one byte
        // wider than `WindowConfig.title`'s inline capacity — a coincidence, not
        // a guarantee, and widening the title by one would have had
        // `initWithUTF8String` read past the end.
        auto nativeTitle = NSString.alloc()
            .initWithUTF8String(config.title[].toTempStringz.ptr);
        if (nativeTitle is null)
        {
            destroySlot(index, false);
            return appKitFailure!WindowId(WsiOperation.createWindow, 0,
                "NSString title conversion failed");
        }
        window.setTitle(nativeTitle);
        nativeTitle.release();
        window.center();
        window.setReleasedWhenClosed(false);
        // A resizable window may take a Space of its own (`setFullscreen`, and
        // the title bar's green button).
        if (style & NSWindowStyleMaskResizable)
            window.setCollectionBehavior(NSWindowCollectionBehaviorFullScreenPrimary);
        window.setContentView(view);
        window.setDelegate(window);

        slot.metrics = metricsOf(slot);
        slot.ready = true;
        const hadSticky = hasStickyError_;
        emit(id, ReadyEvent(slot.metrics));
        if (!hadSticky && hasStickyError_)
        {
            destroySlot(index, false);
            return wsiErr!WindowId(stickyError_);
        }

        if (config.visible)
        {
            window.makeKeyAndOrderFront(null);
            // A regular application launched from a shell is brought to the
            // front with its first window, as one launched from the Finder
            // is. Cooperative since macOS 14: the user's active application
            // may keep the focus.
            if (regular_ && !activated_)
            {
                application_.activateIgnoringOtherApps(true);
                activated_ = true;
            }
            // The layer-hosting view gets no `drawRect:`: its first frame
            // opportunity is the window going on screen.
            offerFrame(index);
        }
        // NSView refuses first-responder status by default; without it the
        // responder chain never delivers keyDown/keyUp to the view.
        window.makeFirstResponder(view);
        window.setAcceptsMouseMovedEvents(true);
        view.setNeedsDisplay(true);
        return wsiOk(id);
    }

    /// Retitles the window (`F13`).
    WsiResult!void setTitle(WindowId id, in char[] title)
    {
        auto checked = checkedSlot(id, WsiOperation.command);
        if (checked.hasError)
            return wsiErr!void(checked.error);
        if (validateUtf8(title).hasError || hasInteriorNul(title))
            return appKitFailure!void(WsiOperation.command, 0,
                "a window title is NUL-free UTF-8", WsiErrorKind.invalidArgument);
        auto nativeTitle = NSString.alloc().initWithUTF8String(title.toTempStringz.ptr);
        if (nativeTitle is null)
            return appKitFailure!void(WsiOperation.command, 0,
                "NSString title conversion failed");
        windows_.at(checked.value).window.setTitle(nativeTitle);
        nativeTitle.release();
        return wsiOk();
    }

    /// Resizes the window's content to `size` points.
    WsiResult!void setLogicalSize(WindowId id, LogicalSize size)
    {
        auto checked = checkedSlot(id, WsiOperation.command);
        if (checked.hasError)
            return wsiErr!void(checked.error);
        if (!(size.width >= 1 && size.height >= 1))
            return appKitFailure!void(WsiOperation.command, 0,
                "a window is at least 1 point on each side", WsiErrorKind.invalidArgument);
        windows_.at(checked.value).window.setContentSize(NSSize(size.width, size.height));
        return wsiOk();
    }

    /// The smallest the user may resize the window's content to.
    WsiResult!void setMinimumSize(WindowId id, LogicalSize size)
    {
        auto checked = checkedSlot(id, WsiOperation.command);
        if (checked.hasError)
            return wsiErr!void(checked.error);
        windows_.at(checked.value).window.setContentMinSize(NSSize(
            size.width > 0 ? size.width : 0, size.height > 0 ? size.height : 0));
        return wsiOk();
    }

    /// Zooms the window to fill the screen, or back (`zoom:` toggles).
    WsiResult!void setMaximized(WindowId id, bool maximized)
    {
        auto checked = checkedSlot(id, WsiOperation.command);
        if (checked.hasError)
            return wsiErr!void(checked.error);
        auto window = windows_.at(checked.value).window;
        if (window.isZoomed() != maximized)
            window.zoom(null);
        onToplevelState(window);
        return wsiOk();
    }

    /**
    Asks for one frame opportunity: a `FrameReadyEvent` at the next refresh
    of the display the window is on (the view's `CADisplayLink`, macOS 14
    and later), with the time that frame will be shown. As on Wayland and
    Android, a renderer that animates asks again after each frame, and one
    that does not stops asking, so an idle window wakes nothing; requests
    made before the refresh are one. Where AppKit has no view display link,
    the opportunity is offered at once.
    */
    WsiResult!void requestFrame(WindowId id)
    {
        auto checked = checkedSlot(id, WsiOperation.command);
        if (checked.hasError)
            return wsiErr!void(checked.error);
        const index = checked.value;
        ref slot = windows_.at(index);
        if (slot.framePending)
            return wsiOk();
        if (slot.displayLink is null && !makeDisplayLink(slot))
        {
            emit(idAt(index), FrameReadyEvent(nextFrameToken_++, 0));
            return wsiOk();
        }
        slot.framePending = true;
        slot.displayLink.setPaused(false);
        return wsiOk();
    }

    private bool makeDisplayLink(ref Slot slot)
    {
        auto selector = sel_registerName("onDisplayLink:");
        if (!slot.view.respondsToSelector(sel_registerName("displayLinkWithTarget:selector:")))
            return false;
        auto target = SparklesWsiFrameTarget.alloc().initialize();
        if (target is null)
            return false;
        auto link = slot.view.displayLinkWithTarget(target, selector);
        if (link is null)
        {
            target.release();
            return false;
        }
        link.retain();
        link.setPaused(true);
        // The common modes: a live resize's or a menu's nested loop still
        // gets its refreshes.
        link.addToRunLoop(NSRunLoop.currentRunLoop(), cast(NSString) kCFRunLoopCommonModes);
        slot.frameTarget = target;
        slot.displayLink = link;
        return true;
    }

    private void onDisplayLink(SparklesWsiFrameTarget target)
    {
        size_t index = size_t.max;
        foreach (h; windows_.byLive)
            if (windows_[h].frameTarget is target)
                index = h.index;
        if (index == size_t.max)
            return;
        ref slot = windows_.at(index);
        // One refresh per request: paused until the next one.
        slot.displayLink.setPaused(true);
        if (!slot.framePending || !slot.ready)
            return;
        slot.framePending = false;
        // `targetTimestamp` is on `CACurrentMediaTime`'s clock, the host's
        // monotonic one (`mach_absolute_time`), in seconds.
        const shown = slot.displayLink.targetTimestamp();
        emit(idAt(index), FrameReadyEvent(nextFrameToken_++,
            shown > 0 ? cast(long)(shown * 1e9) : 0));
        // A refresh is a timer to the run loop, which a source-handled wait
        // does not return for: end this host's wait so the frame is drawn.
        if (inOwnWait_)
            CFRunLoopStop(runLoop_);
    }

    /**
    Takes the window to its own full-screen Space, or back
    (`toggleFullScreen:`, only when the state differs). The transition is
    animated: the metrics and the `fullscreen` state follow when it ends.
    */
    WsiResult!void setFullscreen(WindowId id, bool fullscreen)
    {
        auto checked = checkedSlot(id, WsiOperation.command);
        if (checked.hasError)
            return wsiErr!void(checked.error);
        auto window = windows_.at(checked.value).window;
        const now = (window.styleMask() & NSWindowStyleMaskFullScreen) != 0;
        if (now != fullscreen)
            window.toggleFullScreen(null);
        return wsiOk();
    }

    /// Miniaturizes the window into the Dock.
    WsiResult!void setMinimized(WindowId id)
    {
        auto checked = checkedSlot(id, WsiOperation.command);
        if (checked.hasError)
            return wsiErr!void(checked.error);
        windows_.at(checked.value).window.miniaturize(null);
        return wsiOk();
    }

    WsiResult!void destroyWindow(WindowId id)
    {
        auto checked = checkedSlot(id, WsiOperation.close);
        if (checked.hasError)
            return wsiErr!void(checked.error);
        destroySlot(checked.value, true);
        return hasStickyError_ ? wsiErr!void(stickyError_) : wsiOk();
    }

    /// The connection's display handle, without a window: what a
    /// process-scoped renderer (a Vulkan instance and device) is chosen
    /// from before any window has a surface (§10.1).
    WsiResult!DisplayHandle displayHandle()
    {
        auto owner = requireOwner!DisplayHandle(WsiOperation.queryHandle);
        if (owner.hasError)
            return owner;
        return wsiOk(DisplayHandle(AppKitDisplayHandle(cast(void*) application_)));
    }

    WsiResult!NativeHandles nativeHandles(WindowId id)
    {
        auto checked = checkedSlot(id, WsiOperation.queryHandle);
        if (checked.hasError)
            return wsiErr!NativeHandles(checked.error);
        ref slot = windows_.at(checked.value);

        NativeHandles handles;
        handles.connection = lender_.id;
        handles.display = DisplayHandle(AppKitDisplayHandle(
            cast(void*) application_));
        handles.window = WindowHandle(AppKitWindowHandle(
            cast(void*) slot.window, cast(void*) slot.view, cast(void*) slot.layer));
        return wsiOk(handles);
    }

    /**
    Lends the main thread's windows and their layers to a renderer, and hands
    out the borrow: a value its calls can be given and can ask whether it is
    `ready`, which it is until $(LREF endNativeIo). Nothing has to be
    prepared, so it waits for nothing and runs no callback; what it shows is
    that the main thread, AppKit's only connection, lends the layer now.
    `reentrant` while a borrow is out.
    */
    WsiResult!NativeConnection beginNativeIo()
    {
        auto owner = requireOwner!NativeConnection(WsiOperation.queryHandle);
        if (owner.hasError)
            return owner;
        if (!lender_.isOpen)
            return appKitFailure!NativeConnection(WsiOperation.queryHandle, 0,
                "WSI is closed", WsiErrorKind.closed);
        if (lender_.lent)
            return appKitFailure!NativeConnection(WsiOperation.queryHandle, 0,
                "AppKit native I/O is already borrowed",
                WsiErrorKind.reentrant);
        auto borrow = lender_.lend();
        if (!borrow.ready)
            return appKitFailure!NativeConnection(WsiOperation.queryHandle, 0,
                "no memory for the borrow", WsiErrorKind.capacity);
        return wsiOk(borrow);
    }

    /// Ends `borrow` ($(LREF beginNativeIo)), in every copy of it. Given
    /// anything but the borrow that is out it does nothing and fails with
    /// `invalidArgument`.
    WsiResult!void endNativeIo(in NativeConnection borrow)
    {
        auto owner = requireOwner!void(WsiOperation.queryHandle);
        if (owner.hasError)
            return owner;
        if (!lender_.lentAs(borrow))
            return appKitFailure!void(WsiOperation.queryHandle, 0,
                "not AppKit's native I/O borrow, or it has ended",
                WsiErrorKind.invalidArgument);
        lender_.end();
        return wsiOk();
    }

    /** Drains AppKit's queued NSEvents without blocking. */
    WsiResult!size_t pumpEvents()
    {
        auto owner = requireOwner!size_t(WsiOperation.dispatch);
        if (owner.hasError)
            return owner;

        auto pool = objc_autoreleasePoolPush();
        scope (exit) objc_autoreleasePoolPop(pool);
        size_t count;
        for (;;)
        {
            auto event = application_.nextEventMatchingMask(ulong.max,
                NSDate.distantPast(),
                cast(NSString) kCFRunLoopDefaultMode, true);
            if (event is null)
                break;
            application_.sendEvent(event);
            ++count;
        }
        if (count != 0)
            application_.updateWindows();
        if (hasStickyError_)
            return wsiErr!size_t(stickyError_);
        return wsiOk(count);
    }

    /**
    Event Horizon native-host concept: non-blocking native dispatch, then the
    clipboard's share of it: a pasteboard change noticed, and one chunk of
    each transfer in flight. A transfer in flight counts as work, so the host
    does not wait while bytes remain.
    */
    bool dispatchPending()
    {
        auto pumped = pumpEvents();
        const clipboardWork = serviceClipboard();
        return (pumped.hasValue && pumped.value != 0) || clipboardWork;
    }

    /**
    Event Horizon native-host concept: one CFRunLoop wait.

    `completionHandle` is the kqueue descriptor encoded as an opaque token by
    Event Horizon. CFFileDescriptor folds it into AppKit's main run loop.
    */
    /*
    F03 modal-loop survival: the kqueue source lives in the common run-loop
    modes, so AppKit's nested loops (live resize, menu tracking, modal
    sessions) still fire its callback — and outside this host's own wait
    the callback drives one non-blocking Event Horizon drain itself, since
    nobody else will until the nested loop unwinds.
    */

    /// Presence-detected by `runHostedOnce`: the loop that drives this host.
    void noteHostLoop(ref DefaultLoop loop) nothrow @nogc
    {
        hostLoop_ = &loop;
    }

    IoResult!bool wait(void* completionHandle, uint timeoutMilliseconds)
    {
        if (pthread_main_np() == 0)
            return ioErr!bool(0, OpKind.none, IoErrorStage.completion,
                "AppKit wait called off the process main thread");
        const descriptor = cast(int) cast(size_t) completionHandle;
        if (!installKqueueBridge(descriptor))
            return ioErr!bool(0, OpKind.none, IoErrorStage.completion,
                "CFFileDescriptor kqueue bridge creation failed");

        completionReady_ = false;
        CFFileDescriptorEnableCallBacks(kqueueDescriptor_,
            kCFFileDescriptorReadCallBack);
        const seconds = timeoutMilliseconds == uint.max
            ? 1.0e20 : cast(double) timeoutMilliseconds / 1000.0;
        inOwnWait_ = true;
        scope (exit) inOwnWait_ = false;
        const result = CFRunLoopRunInMode(kCFRunLoopDefaultMode, seconds,
            true);
        return ioOk(completionReady_
            || result == kCFRunLoopRunHandledSource);
    }

    WsiResult!size_t drain(Sink)(scope Sink sink) => events_.drain(sink);

    size_t pendingEvents() const pure nothrow @nogc => events_.length;

    /** Closes every native window and removes the kqueue run-loop source. */
    WsiResult!void close()
    {
        auto owner = requireOwner!void(WsiOperation.close);
        if (owner.hasError)
            return owner;
        closeNow();
        return hasStickyError_ ? wsiErr!void(stickyError_) : wsiOk();
    }

    /// RAII teardown: idempotent and best-effort; errors join the sticky slot.
    private void closeNow()
    {
        if (closed_ || !open_)
            return;
        lender_.close();
        closeClipboard();
        foreach (h; windows_.byLive)
            destroySlot(h.index, true);
        removeKqueueBridge();
        if (cursorHidden_)
        {
            NSCursor.unhide();
            cursorHidden_ = false;
        }
        closed_ = true;
        open_ = false;
        if (activeOwner is &this)
            activeOwner = null;
    }

    ~this()
    {
        closeNow();
    }

    private WsiResult!size_t checkedSlot(WindowId id,
        WsiOperation operation)
    {
        auto owner = requireOwner!size_t(operation);
        if (owner.hasError)
            return owner;
        auto index = windows_.resolve(id);
        if (index.hasError)
            return appKitFailure!size_t(operation, 0,
                index.error == PoolError.invalid
                    ? "invalid AppKit window id" : "stale AppKit window id",
                WsiErrorKind.staleId);
        size_t slot = index.value;
        return wsiOk(slot);
    }

    private WsiResult!T requireOwner(T)(WsiOperation operation)
    {
        if (!open_ && !closed_)
            return appKitFailure!T(operation, 0,
                "AppKit WSI is not open", WsiErrorKind.closed);
        if (pthread_main_np() == 0)
            return appKitFailure!T(operation, 0,
                "AppKit WSI called from a non-main thread",
                WsiErrorKind.wrongThread);
        static if (is(T == void))
            return wsiOk();
        else
            return wsiOk(T.init);
    }

    // Fire-and-forget by design: a full queue lands in the sticky error,
    // which the next fallible operation reports.
    private void emit(Payload)(WindowId id, Payload payload) nothrow
    {
        auto result = events_.pushCoalesced(WindowEvent(nextSequence_, id,
            WindowEventPayload(payload), MonoTime.currTime));
        if (result.hasError)
        {
            remember(result.error);
            return;
        }
        ++nextSequence_;
    }

    /// Queues an event carrying `text`; see `EventQueue.pushText` (`ED8`).
    private void emitText(Make)(WindowId id, scope const(char)[] text,
        scope Make make) nothrow
    {
        auto result = events_.pushText(nextSequence_, id, text, make,
            MonoTime.currTime);
        if (result.hasError)
        {
            remember(result.error);
            return;
        }
        ++nextSequence_;
    }

    /// Calls `fn` with the text a delivered event names, during the drain
    /// that delivers it (`ED8`). See `EventQueue.withText`.
    WsiResult!void withText(Fn)(TextId id, scope Fn fn)
        => events_.withText(id, fn);

    /// Sets `id`'s motion policy (`ED9`): whether its pointer motion merges,
    /// and whether relative motion merges by summing.
    WsiResult!void setMotionPolicy(WindowId id, bool coalesce, bool sumRelative)
    {
        auto checked = checkedSlot(id, WsiOperation.command);
        if (checked.hasError)
            return wsiErr!void(checked.error);
        return events_.setMotionPolicy(id, coalesce, sumRelative);
    }

    /// Copies the newest samples of `id`'s `pointer` into `into`, in
    /// arrival order, and returns how many (`ED3`).
    size_t copySamples(WindowId id, PointerId pointer, scope PointerSample[] into)
        const @safe pure nothrow @nogc => events_.copySamples(id, pointer, into);

    /// Copies an event's text into a `TextPool` the caller owns (`ED8`).
    /// See `EventQueue.retain`.
    WsiResult!WindowEvent retain(P)(WindowEvent event, ref P pool)
        => events_.retain(event, pool);

    private void remember(WsiError error) nothrow
    {
        if (!hasStickyError_)
        {
            error.backend = BackendKind.appkit;
            stickyError_ = error;
            hasStickyError_ = true;
        }
    }

    private WindowId idAt(size_t index) const pure nothrow @nogc
        => windows_.handleAt(index);

    private size_t indexOfWindow(SparklesWsiWindow window) const
        pure nothrow @nogc
    {
        foreach (h; windows_.byLive)
            if (windows_[h].window is window)
                return h.index;
        return size_t.max;
    }

    private size_t indexOfView(SparklesWsiView view) const
        pure nothrow @nogc
    {
        foreach (h; windows_.byLive)
            if (windows_[h].view is view)
                return h.index;
        return size_t.max;
    }

    private static SurfaceMetrics metricsOf(ref Slot slot)
    {
        const bounds = slot.view.bounds();
        double scale = slot.window.backingScaleFactor();
        if (scale <= 0)
            scale = 1;
        const width = bounds.size.width > 0 ? bounds.size.width : 0;
        const height = bounds.size.height > 0 ? bounds.size.height : 0;
        return SurfaceMetrics(LogicalSize(width, height),
            PhysicalSize(cast(uint)(width * scale + 0.5),
                cast(uint)(height * scale + 0.5)),
            ScaleFactor(scale));
    }

    private void onViewMetrics(SparklesWsiView view)
    {
        const index = indexOfView(view);
        if (index == size_t.max)
            return;
        updateMetrics(index);
    }

    private void onWindowMetrics(SparklesWsiWindow window)
    {
        const index = indexOfWindow(window);
        if (index == size_t.max)
            return;
        updateMetrics(index);
    }

    private void updateMetrics(size_t index)
    {
        ref slot = windows_.at(index);
        const metrics = metricsOf(slot);
        if (slot.layer !is null && metrics.scale != slot.metrics.scale)
            slot.layer.setContentsScale(metrics.scale.value);
        const changed = slot.ready && metrics != slot.metrics;
        slot.metrics = metrics;
        reportState(index);
        if (changed)
        {
            emit(idAt(index), SurfaceMetricsChangedEvent(metrics));
            // What `drawRect:` after a resize offered a drawn view.
            offerFrame(index);
        }
    }

    private void onInsertText(SparklesWsiView view, scope const(char)[] bytes)
    {
        const index = indexOfView(view);
        if (index == size_t.max || !windows_.at(index).ready)
            return;
        ref slot = windows_.at(index);
        const id = idAt(index);
        if (bytes.length != 0 && !validateUtf8(bytes).hasError)
            emitText(id, bytes, (TextId text, size_t kept) => TextCommittedEvent(text));
        // insertText replaces any marked text: the composition is over.
        if (slot.hasMarked)
        {
            slot.hasMarked = false;
            slot.markedUnits16 = 0;
            emit(id, CompositionEvent());
        }
    }

    private void onSetMarkedText(SparklesWsiView view,
        scope const(char)[] bytes, NSRange selectedRange)
    {
        const index = indexOfView(view);
        if (index == size_t.max || !windows_.at(index).ready)
            return;
        ref slot = windows_.at(index);
        const id = idAt(index);
        if (bytes.length == 0 || validateUtf8(bytes).hasError)
        {
            onUnmarkText(view);
            return;
        }
        slot.hasMarked = true;
        slot.markedUnits16 = measureConversion!wchar(bytes).value.payload;
        const composition = appKitComposition(bytes, selectedRange.location,
            selectedRange.length);
        emitText(id, bytes, (TextId text, size_t kept) {
            CompositionEvent event = composition;
            event.preedit = text;
            event.clampTo(kept);
            return event;
        });
    }

    private void onUnmarkText(SparklesWsiView view)
    {
        const index = indexOfView(view);
        if (index == size_t.max || !windows_.at(index).ready)
            return;
        ref slot = windows_.at(index);
        if (!slot.hasMarked)
            return;
        slot.hasMarked = false;
        slot.markedUnits16 = 0;
        emit(idAt(index), CompositionEvent());
    }

    private ulong markedUtf16Length(SparklesWsiView view)
    {
        const index = indexOfView(view);
        return index == size_t.max ? 0 : windows_.at(index).markedUnits16;
    }

    private void onKey(SparklesWsiView view, NSEvent event, bool pressed)
    {
        const index = indexOfView(view);
        if (index == size_t.max || !windows_.at(index).ready)
            return;
        KeyboardEvent keyboard;
        keyboard.physical = PhysicalKey(event.keyCode, 0);
        keyboard.logical = appKitLogical(event.charactersIgnoringModifiers());
        keyboard.location = appKitKeyLocation(event.keyCode);
        keyboard.action = pressed
            ? (event.isARepeat ? KeyAction.repeat : KeyAction.press)
            : KeyAction.release;
        keyboard.modifiers = appKitMods(event.modifierFlags);
        emit(idAt(index), keyboard);
    }

    /*
    Unshifted layout identity: charactersIgnoringModifiers is the layout's
    base spelling, and AppKit spells function keys as scalars in the Unicode
    private range 0xF700–0xF8FF (NSUpArrowFunctionKey and friends) — those
    are macOS's named identity.
    */
    private static LogicalKey appKitLogical(NSString text)
    {
        if (text is null)
            return LogicalKey.init;
        auto utf8 = text.UTF8String();
        if (utf8 is null)
            return LogicalKey.init;
        import core.stdc.string : strlen;

        const scalar = firstScalar(utf8[0 .. strlen(utf8)]);
        if (scalar >= 0xF700 && scalar <= 0xF8FF)
            return LogicalKey(LogicalKeyKind.named, dchar.init, scalar);
        if (scalar >= 0x20 && scalar != 0x7F)
            return LogicalKey(LogicalKeyKind.character, scalar, scalar);
        return LogicalKey.init;
    }

    /// First Unicode scalar of a UTF-8 string; `dchar.init` when empty or
    /// malformed.
    package static dchar firstScalar(scope const(char)[] text)
        @safe pure nothrow @nogc
    {
        const decoded = decodeToken(text, UtfMode.strict);
        return decoded.result.status == UtfStatus.ok
            ? decoded.token.scalar : dchar.init;
    }

    private bool cursorHidden_;

    /**
    Applies a standard cursor shape immediately. All seven shared shapes
    map to stock NSCursor instances; per-view cursor rectangles and custom
    images are a later slice.
    */
    WsiResult!void setCursor(WindowId id, PointerShape shape)
    {
        auto checked = checkedSlot(id, WsiOperation.command);
        if (checked.hasError)
            return wsiErr!void(checked.error);
        appKitCursor(shape).set();
        return wsiOk();
    }

    /// NSCursor.hide/unhide is a balanced global counter, so the hidden
    /// state is tracked and only toggled on transitions.
    /*
    F10 on AppKit: there is no explicit capture (a drag already routes to
    the mouseDown view) and no pointer confinement, so both modes are typed
    `unsupported` rather than pretended. Relative motion is the delta pair
    every mouse event already carries; it is device motion after the
    system's acceleration, so it is reported with `raw = false`.
    */
    WsiResult!void setPointerCapture(WindowId id, PointerCaptureMode mode)
    {
        auto checked = checkedSlot(id, WsiOperation.command);
        if (checked.hasError)
            return wsiErr!void(checked.error);
        final switch (mode)
        {
            case PointerCaptureMode.none:
                return wsiOk();
            case PointerCaptureMode.capture:
                return appKitFailure!void(WsiOperation.command, 0,
                    "AppKit has no explicit pointer capture beyond the drag",
                    WsiErrorKind.unsupported);
            case PointerCaptureMode.confine:
                return appKitFailure!void(WsiOperation.command, 0,
                    "macOS has no pointer confinement",
                    WsiErrorKind.unsupported);
        }
    }

    WsiResult!void setRelativePointer(WindowId id, bool enabled)
    {
        auto checked = checkedSlot(id, WsiOperation.command);
        if (checked.hasError)
            return wsiErr!void(checked.error);
        windows_.at(checked.value).relativePointer = enabled;
        return wsiOk();
    }

    WsiResult!void setCursorVisible(WindowId id, bool visible)
    {
        auto checked = checkedSlot(id, WsiOperation.command);
        if (checked.hasError)
            return wsiErr!void(checked.error);
        if (visible == !cursorHidden_)
            return wsiOk();
        if (visible)
            NSCursor.unhide();
        else
            NSCursor.hide();
        cursorHidden_ = !visible;
        return wsiOk();
    }

    /// Every shared shape has a stock NSCursor.
    package static NSCursor appKitCursor(PointerShape shape)
    {
        final switch (shape)
        {
            case PointerShape.default_: return NSCursor.arrowCursor();
            case PointerShape.text: return NSCursor.IBeamCursor();
            case PointerShape.pointer:
                return NSCursor.pointingHandCursor();
            case PointerShape.ewResize:
                return NSCursor.resizeLeftRightCursor();
            case PointerShape.nsResize:
                return NSCursor.resizeUpDownCursor();
            case PointerShape.grab: return NSCursor.openHandCursor();
            case PointerShape.grabbing: return NSCursor.closedHandCursor();
            // AppKit has no public diagonal resize cursor; the window's own
            // frame draws the real one, so this is only ever a client's ask.
            case PointerShape.nwseResize:
            case PointerShape.neswResize: return NSCursor.crosshairCursor();
        }
    }

    /// One pointer per NSApplication event stream.
    private enum viewPointer = PointerId(0, 1);

    /// Window coordinates are bottom-left; the toolkit contract is
    /// top-left, so the view's own coordinate space flips y.
    private LogicalPosition pointerPositionOf(ref Slot slot, NSEvent event)
    {
        const inView = slot.view.convertPoint(event.locationInWindow(), null);
        const bounds = slot.view.bounds();
        return LogicalPosition(inView.x, bounds.size.height - inView.y);
    }

    private void onMouse(SparklesWsiView view, NSEvent event,
        PointerPhase phase)
    {
        const index = indexOfView(view);
        if (index == size_t.max || !windows_.at(index).ready)
            return;
        ref slot = windows_.at(index);
        const at = pointerPositionOf(slot, event);
        double scale = slot.window.backingScaleFactor();
        if (scale <= 0)
            scale = 1;
        PointerEvent pointer;
        pointer.pointer = viewPointer;
        pointer.phase = phase;
        if (phase == PointerPhase.pressed || phase == PointerPhase.released)
            pointer.button = appKitPointerButton(event.buttonNumber());
        pointer.logicalPosition = at;
        pointer.physicalPosition = PhysicalPosition(
            cast(int)(at.x * scale + 0.5), cast(int)(at.y * scale + 0.5));
        pointer.modifiers = appKitMods(event.modifierFlags());
        emit(idAt(index), pointer);
        if (phase == PointerPhase.moved && slot.relativePointer)
        {
            const dx = event.deltaX();
            const dy = event.deltaY();
            if (dx != 0 || dy != 0)
                emit(idAt(index),
                    RelativePointerEvent(viewPointer, dx, dy, false));
        }
    }

    // AppKit's scrollingDelta is positive when content moves down toward
    // natural scrolling; the shared convention is positive-down of the
    // viewport, so both axes flip sign.
    private void onScrollWheel(SparklesWsiView view, NSEvent event)
    {
        const index = indexOfView(view);
        if (index == size_t.max || !windows_.at(index).ready)
            return;
        ref slot = windows_.at(index);
        const at = pointerPositionOf(slot, event);
        double scale = slot.window.backingScaleFactor();
        if (scale <= 0)
            scale = 1;
        ScrollEvent scroll;
        scroll.logicalPosition = at;
        scroll.physicalPosition = PhysicalPosition(
            cast(int)(at.x * scale + 0.5), cast(int)(at.y * scale + 0.5));
        scroll.dx = -event.scrollingDeltaX();
        scroll.dy = -event.scrollingDeltaY();
        const precise = event.hasPreciseScrollingDeltas();
        if (!precise)
        {
            scroll.discreteX = cast(int) scroll.dx;
            scroll.discreteY = cast(int) scroll.dy;
        }
        scroll.phase = appKitScrollPhase(event.phase(), event.momentumPhase());
        // A precise source that reports a gesture is fingers on a trackpad
        // (or a Magic Mouse's surface); without one it is a continuous wheel.
        scroll.source = !precise ? ScrollSource.wheel
            : scroll.phase != ScrollPhase.none ? ScrollSource.finger : ScrollSource.continuous;
        // Precise deltas are points, as every other AppKit coordinate is.
        scroll.unit = ScrollUnit.logical;
        scroll.inverted = event.isDirectionInvertedFromDevice();
        scroll.modifiers = appKitMods(event.modifierFlags());
        emit(idAt(index), scroll);
    }

    /**
    The scroll's gesture phase from `NSEvent.phase` and `momentumPhase`
    (`NSEventPhase` bits: began 1, stationary 2, changed 4, ended 8,
    cancelled 16, mayBegin 32). Any momentum bit wins: the fingers are off.
    */
    package static ScrollPhase appKitScrollPhase(ulong phase, ulong momentum)
        @safe pure nothrow @nogc
    {
        if (momentum != 0)
            return ScrollPhase.momentum;
        if (phase & (8 | 16))
            return ScrollPhase.ended;
        if (phase & (1 | 32))
            return ScrollPhase.began;
        if (phase & (2 | 4))
            return ScrollPhase.changed;
        return ScrollPhase.none;
    }

    /// AppKit button numbers: 0/1/2 are left/right/middle, 3/4 the thumbs.
    package static PointerButton appKitPointerButton(long number)
        @safe pure nothrow @nogc
    {
        switch (number)
        {
            case 0: return PointerButton.left;
            case 1: return PointerButton.right;
            case 2: return PointerButton.middle;
            case 3: return PointerButton.back;
            case 4: return PointerButton.forward;
            default: return PointerButton.none;
        }
    }

    // Modifier keys never reach keyDown/keyUp; AppKit reports them through
    // flagsChanged, and press versus release is whether that key's flag is
    // set in the event's own modifier state.
    private void onFlagsChanged(SparklesWsiView view, NSEvent event)
    {
        const index = indexOfView(view);
        if (index == size_t.max || !windows_.at(index).ready)
            return;
        const flag = appKitModifierFlagFor(event.keyCode);
        if (flag == 0)
            return;
        KeyboardEvent keyboard;
        keyboard.physical = PhysicalKey(event.keyCode, 0);
        keyboard.location = appKitKeyLocation(event.keyCode);
        keyboard.action = (event.modifierFlags & flag) != 0
            ? KeyAction.press : KeyAction.release;
        keyboard.modifiers = appKitMods(event.modifierFlags);
        emit(idAt(index), keyboard);
    }

    /*
    Carbon virtual keycodes are layout-independent hardware identity, the
    same level the Win32 scan-code and Linux evdev slices report. Location
    falls back to `standard` on unknown codes, never to a wrong pairing.
    */
    package static KeyLocation appKitKeyLocation(uint keyCode)
        @safe pure nothrow @nogc
    {
        switch (keyCode)
        {
            case 0x38: // kVK_Shift
            case 0x3B: // kVK_Control
            case 0x3A: // kVK_Option
            case 0x37: // kVK_Command
                return KeyLocation.left;
            case 0x3C: // kVK_RightShift
            case 0x3E: // kVK_RightControl
            case 0x3D: // kVK_RightOption
            case 0x36: // kVK_RightCommand
                return KeyLocation.right;
            case 0x41: // kVK_ANSI_KeypadDecimal
            case 0x43: // kVK_ANSI_KeypadMultiply
            case 0x45: // kVK_ANSI_KeypadPlus
            case 0x47: // kVK_ANSI_KeypadClear
            case 0x4B: // kVK_ANSI_KeypadDivide
            case 0x4C: // kVK_ANSI_KeypadEnter
            case 0x4E: // kVK_ANSI_KeypadMinus
            case 0x51: // kVK_ANSI_KeypadEquals
            case 0x52: .. case 0x59: // kVK_ANSI_Keypad0 .. Keypad7
            case 0x5B: // kVK_ANSI_Keypad8
            case 0x5C: // kVK_ANSI_Keypad9
                return KeyLocation.numpad;
            default:
                return KeyLocation.standard;
        }
    }

    /// Chord modifiers only; caps lock (1 << 16) is a latched state.
    package static Mods appKitMods(ulong flags) @safe pure nothrow @nogc
        => Mods(
            ctrl: (flags & (1UL << 18)) != 0,
            alt: (flags & (1UL << 19)) != 0,
            shift: (flags & (1UL << 17)) != 0,
            super_: (flags & (1UL << 20)) != 0);

    package static ulong appKitModifierFlagFor(uint keyCode)
        @safe pure nothrow @nogc
    {
        switch (keyCode)
        {
            case 0x38: case 0x3C: return 1UL << 17;
            case 0x3B: case 0x3E: return 1UL << 18;
            case 0x3A: case 0x3D: return 1UL << 19;
            case 0x37: case 0x36: return 1UL << 20;
            default: return 0;
        }
    }

    private void onViewDraw(SparklesWsiView view)
    {
        const index = indexOfView(view);
        if (index == size_t.max || !windows_.at(index).ready)
            return;
        emit(idAt(index), ExposedEvent());
        emit(idAt(index), FrameReadyEvent());
    }

    // A layer-hosting view draws nothing of its own, so an uncovered window
    // is exposed here: its renderer draws it again.
    private void onOcclusion(SparklesWsiWindow window)
    {
        const index = indexOfWindow(window);
        if (index == size_t.max || !windows_.at(index).ready)
            return;
        ref slot = windows_.at(index);
        const occluded = (window.occlusionState() & NSWindowOcclusionStateVisible) == 0;
        if (occluded == slot.occluded)
            return;
        slot.occluded = occluded;
        emit(idAt(index), OccludedEvent(occluded));
        if (!occluded)
            offerFrame(index);
    }

    // The toplevel's state as AppKit has it: decorated by the window server,
    // zoomed, key, live-resizing, miniaturized. Reported when it changes.
    private void reportState(size_t index)
    {
        ref slot = windows_.at(index);
        if (!slot.ready)
            return;
        WindowState state;
        state.decorations = DecorationMode.server;
        ushort flags;
        if (slot.window.isZoomed())
            flags |= ToplevelState.maximized;
        if (slot.window.styleMask() & NSWindowStyleMaskFullScreen)
            flags |= ToplevelState.fullscreen;
        if (slot.window.isKeyWindow())
            flags |= ToplevelState.activated;
        if (slot.liveResizing)
            flags |= ToplevelState.resizing;
        if (slot.window.isMiniaturized())
            flags |= ToplevelState.suspended;
        state.flags = flags;
        if (state == slot.state)
            return;
        slot.state = state;
        emit(idAt(index), WindowStateChangedEvent(state));
    }

    private void onToplevelState(SparklesWsiWindow window)
    {
        const index = indexOfWindow(window);
        if (index != size_t.max)
            reportState(index);
    }

    private void onLiveResize(SparklesWsiWindow window, bool active)
    {
        const index = indexOfWindow(window);
        if (index == size_t.max)
            return;
        windows_.at(index).liveResizing = active;
        reportState(index);
    }

    // A frame opportunity for a layer-hosting view: its contents are stale
    // (exposed) and the window takes a frame now (no compositor pacing yet).
    private void offerFrame(size_t index)
    {
        emit(idAt(index), ExposedEvent());
        emit(idAt(index), FrameReadyEvent());
    }

    private void onCloseRequest(SparklesWsiWindow window)
    {
        const index = indexOfWindow(window);
        if (index != size_t.max)
            emit(idAt(index), CloseRequestedEvent());
    }

    private void onFocus(SparklesWsiWindow window, bool focused)
    {
        const index = indexOfWindow(window);
        if (index != size_t.max && windows_.at(index).ready)
        {
            emit(idAt(index), FocusChangedEvent(focused));
            reportState(index);
        }
        // Another application may have copied while this one was in the
        // background: the next dispatch rereads the pasteboard (`DT1`).
        if (focused)
            pasteboardDue_ = true;
    }

    private void destroySlot(size_t index, bool notify)
    {
        ref slot = windows_.at(index);
        const id = idAt(index);
        slot.ready = false;
        if (slot.window !is null)
        {
            slot.window.setDelegate(null);
            slot.window.orderOut(null);
            slot.window.close();
        }
        if (notify)
            emit(id, DestroyedEvent());
        if (slot.view !is null)
            slot.view.release();
        if (slot.displayLink !is null)
        {
            slot.displayLink.invalidate();
            slot.displayLink.release();
        }
        if (slot.frameTarget !is null)
            slot.frameTarget.release();
        if (slot.layer !is null)
            slot.layer.release();
        if (slot.window !is null)
            slot.window.release();
        // Resets the record: the window and view are released above.
        windows_.remove(id);
        events_.forgetWindow(id);
    }

    // ── clipboard (`DT1`–`DT5`) ──────────────────────────────────────────────

    /// The largest chunk a sink receives (`DT4`), and the step in which a
    /// provider fills the pasteboard's `NSData`.
    enum size_t clipChunkBytes = 64 * 1024;

    /// How long the dispatch trusts the last `changeCount` it read. AppKit
    /// posts nothing when another application copies.
    enum pasteboardPollInterval = 100.msecs;

    /**
    Offers `mimeTypes` on the general pasteboard as a promise: when a reader
    asks for a type, `provider` is pulled, in `clipChunkBytes` steps, into
    the `NSData` the pasteboard keeps (`DT3`). It must outlive the offer.
    */
    WsiResult!OfferId offerClipboard(P)(WindowId window,
        scope const(char[])[] mimeTypes, ref P provider)
    if (isDataProvider!P)
    {
        auto checked = checkedSlot(window, WsiOperation.command);
        if (checked.hasError)
            return wsiErr!OfferId(checked.error);
        auto added = clipboard_.add(window, mimeTypes, true);
        if (added.hasError)
            return added;
        clipboard_.offers[added.value].provider =
            (() @trusted => ProviderRef.to(provider))();
        return writeOffer(added.value, false, null);
    }

    /// ditto, for a small whole value, written to the pasteboard at once:
    /// the pasteboard keeps the one copy, and it outlives this owner.
    WsiResult!OfferId offerClipboard(WindowId window, scope const(char)[] mimeType,
        scope const(ubyte)[] value)
    {
        auto checked = checkedSlot(window, WsiOperation.command);
        if (checked.hasError)
            return wsiErr!OfferId(checked.error);
        auto added = clipboard_.add(window, mimeType, true);
        if (added.hasError)
            return added;
        return writeOffer(added.value, true, value);
    }

    /// Ends an offer this application made: clears the pasteboard if it
    /// still holds the offer, and reports `withdrawn` (`DT1`).
    WsiResult!void withdrawClipboard(OfferId offer)
    {
        auto owner = requireOwner!void(WsiOperation.command);
        if (owner.hasError)
            return owner;
        auto record = clipboard_.offers.get(offer);
        if (record is null || !record.own)
            return appKitFailure!void(WsiOperation.command, 0,
                "no live offer of this application's", WsiErrorKind.staleId);
        if (clipboard_.current == offer)
        {
            auto pool = objc_autoreleasePoolPush();
            scope (exit) objc_autoreleasePoolPop(pool);
            seenChangeCount_ = pasteboard_.clearContents();
        }
        announce(offer, DataOfferAction.withdrawn);
        dropOffer(offer);
        return wsiOk();
    }

    /**
    Starts reading `offer`'s `mimeType` into `sink` (`DT2`). The dispatch
    reads the pasteboard's `NSData` once — for an offer of this application's
    too, so the round trip is the pasteboard's — and delivers it in
    `clipChunkBytes` chunks, one per dispatch. Only the pasteboard's current
    offer is readable; a pasteboard change since the last read is noticed
    first, so a replaced offer is stale here.
    */
    WsiResult!TransferId receive(S)(OfferId offer, scope const(char)[] mimeType,
        ref S sink)
    if (isDataSink!S)
    {
        auto owner = requireOwner!TransferId(WsiOperation.command);
        if (owner.hasError)
            return owner;
        {
            auto pool = objc_autoreleasePoolPush();
            scope (exit) objc_autoreleasePoolPop(pool);
            noticePasteboard();
        }
        if (offer != clipboard_.current || !clipboard_.offers.isLive(offer))
            return appKitFailure!TransferId(WsiOperation.command, 0,
                "the offer has ended", WsiErrorKind.staleId);
        return clipboard_.begin(offer, mimeType,
            (() @trusted => SinkRef.to(sink))());
    }

    /// Ends a transfer with `cancelled`; its sink then hears nothing more,
    /// and the `NSData` it was reading is released.
    WsiResult!void cancelTransfer(TransferId transfer)
    {
        if (clipboard_.transfers.isLive(transfer))
            releaseReading(transfer.index);
        return clipboard_.cancel(transfer);
    }

    private enum clipOffers = 4;
    private enum clipTransfers = 8;
    // A `dyn.` identifier spells its MIME type in about 1.6 bytes per byte.
    private enum size_t maxPasteboardType = 512;

    private NSPasteboard pasteboard_;
    private ClipboardState!(clipOffers, clipTransfers) clipboard_;
    // Per offer slot, the pasteboard type each of its MIME types travels as.
    private InlineBuffer!(char, maxPasteboardType)[maxOfferTypes][clipOffers]
        offerTypes_;
    // Per offer slot, the provider object serving it: identity only, never
    // messaged. The pasteboard item holds the reference.
    private SparklesWsiPasteboardProvider[clipOffers] offerProviders_;
    // Per transfer slot, the pasteboard's `NSData` being delivered (retained).
    private NSData[clipTransfers] reading_;
    // The `changeCount` the current offer was read or written at; `long.min`
    // until a window exists, so the first one hears the pasteboard's offer.
    private long seenChangeCount_ = long.min;
    private bool pasteboardDue_;
    private MonoTime lastPasteboardRead_;

    // Writes `offer` as the pasteboard's one item: the whole value, or a
    // promise of each type that `onProvideData` keeps.
    private WsiResult!OfferId writeOffer(OfferId offer, bool whole,
        scope const(ubyte)[] value)
    {
        auto pool = objc_autoreleasePoolPush();
        scope (exit) objc_autoreleasePoolPop(pool);
        auto record = clipboard_.offers.get(offer);
        auto types = NSMutableArray.arrayWithCapacity(record.typeCount);
        foreach (i, ref mime; record.types[0 .. record.typeCount])
        {
            auto type = pasteboardTypeFor(mime[]);
            if (type is null || !offerTypes_[offer.index][i].assign(nsUtf8(type)))
            {
                dropOffer(offer);
                return appKitFailure!OfferId(WsiOperation.command, 0,
                    "UTType has no pasteboard type for a MIME type",
                    WsiErrorKind.invalidArgument);
            }
            types.addObject(type);
        }

        auto item = NSPasteboardItem.alloc().initialize();
        if (item is null)
        {
            dropOffer(offer);
            return appKitFailure!OfferId(WsiOperation.command, 0,
                "NSPasteboardItem initialization failed");
        }
        scope (exit) item.release(); // the pasteboard retains what it keeps
        bool staged;
        if (whole)
        {
            auto data = NSData.dataWithBytes(value.ptr, value.length);
            staged = data !is null
                && item.setData(data, stringAt(types, 0));
        }
        else
        {
            auto provider = SparklesWsiPasteboardProvider.alloc().initialize();
            if (provider !is null)
            {
                adoptDataProviderProtocol(provider);
                staged = item.setDataProvider(provider, types);
                offerProviders_[offer.index] = provider;
                provider.release(); // the item retains its provider
            }
        }
        if (!staged)
        {
            dropOffer(offer);
            return appKitFailure!OfferId(WsiOperation.command, 0,
                "the pasteboard item rejected the offer");
        }

        // Only `clearContents` moves `changeCount`; the value it returns
        // marks the pasteboard's next contents as this application's.
        seenChangeCount_ = pasteboard_.clearContents();
        if (!pasteboard_.writeObjects(NSArray.arrayWithObject(item)))
        {
            dropOffer(offer);
            endCurrent(); // the clear above ended the previous offer
            return appKitFailure!OfferId(WsiOperation.command, 0,
                "NSPasteboard.writeObjects failed");
        }
        lastPasteboardRead_ = MonoTime.currTime;
        publish(offer);
        return wsiOk(offer);
    }

    // The pasteboard asks for one type of a promise: pull the provider into
    // an `NSData` of the pasteboard's, a chunk at a time, straight into its
    // bytes. AppKit wants the whole value before this returns.
    private void onProvideData(SparklesWsiPasteboardProvider provider,
        NSPasteboardItem item, NSString type)
    {
        foreach (h; clipboard_.offers.byLive)
        {
            if (offerProviders_[h.index] !is provider)
                continue;
            const spelled = nsUtf8(type);
            ref record = clipboard_.offers[h];
            foreach (i; 0 .. record.typeCount)
                if (offerTypes_[h.index][i][] == spelled)
                {
                    auto data = NSMutableData.dataWithCapacity(clipChunkBytes);
                    if (data is null)
                        return;
                    ulong offset;
                    for (;;)
                    {
                        const before = data.length();
                        data.increaseLengthBy(clipChunkBytes);
                        auto room = (cast(ubyte*) data.mutableBytes())
                            [before .. before + clipChunkBytes];
                        const n = record.fill(record.types[i][], offset, room);
                        if (n > clipChunkBytes)
                            return; // a provider that overran its buffer
                        data.setLength(before + n);
                        if (n == 0)
                            break;
                        offset += n;
                    }
                    item.setData(data, type);
                    return;
                }
            return;
        }
    }

    // The pasteboard let go of a promise: it was cleared, by this application
    // or another. The dispatch rereads it rather than act inside AppKit.
    private void onProviderFinished()
    {
        pasteboardDue_ = true;
    }

    // The dispatch's clipboard step; `true` while there is work.
    private bool serviceClipboard()
    {
        if (!open_ || closed_)
            return false;
        auto pool = objc_autoreleasePoolPush();
        scope (exit) objc_autoreleasePoolPop(pool);
        bool work;
        if (pasteboardDue_
            || MonoTime.currTime - lastPasteboardRead_ >= pasteboardPollInterval)
            work = noticePasteboard();
        foreach (h; clipboard_.transfers.byLive)
        {
            work = true;
            const i = h.index;
            if (reading_[i] is null)
            {
                // The whole value, once: AppKit has no partial read. The
                // `NSData` is the pasteboard's; WSI keeps none of it.
                ref transfer = clipboard_.transfers[h];
                auto type = pasteboardTypeOf(transfer.offer, transfer.mime[]);
                auto data = type is null ? null : pasteboard_.dataForType(type);
                if (data is null)
                {
                    clipboard_.end(h, TransferStatus.failed);
                    continue;
                }
                data.retain();
                reading_[i] = data;
            }
            ref transfer = clipboard_.transfers[h];
            const length = reading_[i].length();
            const offset = transfer.offset;
            const n = cast(size_t)(length - offset < clipChunkBytes
                ? length - offset : clipChunkBytes);
            if (n != 0)
            {
                auto bytes = (cast(const(ubyte)*) reading_[i].bytes())
                    [cast(size_t) offset .. cast(size_t) offset + n];
                transfer.offset = offset + n;
                transfer.sink.chunk(h, bytes);
            }
            // The sink may have cancelled from its `chunk`.
            if (auto still = clipboard_.transfers.get(h))
                if (still.offset == length)
                {
                    releaseReading(i);
                    clipboard_.end(h, TransferStatus.completed);
                }
        }
        return work;
    }

    /*
    Rereads `changeCount`; a change this application did not make ends its
    offer (`withdrawn`) and announces the pasteboard's types as a foreign
    offer, each that `UTType` names a MIME type for. Returns whether an
    offer changed.
    */
    private bool noticePasteboard()
    {
        pasteboardDue_ = false;
        lastPasteboardRead_ = MonoTime.currTime;
        const count = pasteboard_.changeCount();
        if (count == seenChangeCount_)
            return false;
        const hadOffer = clipboard_.offers.isLive(clipboard_.current);
        endCurrent();
        const window = firstWindow();
        if (!window.valid)
            return hadOffer; // announced once a window exists
        seenChangeCount_ = count;

        InlineBuffer!(char, maxMimeType)[maxOfferTypes] mimes;
        InlineBuffer!(char, maxPasteboardType)[maxOfferTypes] spellings;
        size_t n;
        auto types = pasteboard_.types();
        const total = types is null ? 0 : types.count();
        foreach (t; 0 .. total)
        {
            if (n == maxOfferTypes)
                break;
            auto type = stringAt(types, t);
            auto uti = type is null ? null : UTType.typeWithIdentifier(type);
            if (uti is null)
                continue; // a legacy name such as `NSStringPboardType`
            const mime = nsUtf8(uti.preferredMIMEType());
            if (mime.length == 0 || mime.length > maxMimeType)
                continue;
            bool seen;
            foreach (ref m; mimes[0 .. n])
                seen |= m[] == mime;
            if (seen || !spellings[n].assign(nsUtf8(type)))
                continue;
            const assigned = mimes[n].assign(mime);
            assert(assigned, "the length was checked above");
            ++n;
        }
        if (n == 0)
            return hadOffer;

        const(char)[][maxOfferTypes] views;
        foreach (i; 0 .. n)
            views[i] = mimes[i][];
        auto added = clipboard_.add(window, views[0 .. n], false);
        if (added.hasError)
            return hadOffer;
        foreach (i; 0 .. n)
        {
            const assigned = offerTypes_[added.value.index][i].assign(spellings[i][]);
            assert(assigned, "both buffers have one capacity");
        }
        publish(added.value);
        return true;
    }

    private void publish(OfferId offer)
    {
        const previous = clipboard_.current;
        if (previous != offer)
            if (auto old = clipboard_.offers.get(previous))
            {
                if (old.own)
                    announce(previous, DataOfferAction.withdrawn);
                dropOffer(previous);
            }
        clipboard_.current = offer;
        announce(offer, DataOfferAction.offered);
    }

    // The pasteboard no longer holds the current offer.
    private void endCurrent()
    {
        if (auto record = clipboard_.offers.get(clipboard_.current))
        {
            if (record.own)
                announce(clipboard_.current, DataOfferAction.withdrawn);
            dropOffer(clipboard_.current);
        }
    }

    private void announce(OfferId offer, DataOfferAction action)
    {
        auto record = clipboard_.offers.get(offer);
        assert(record !is null, "announcing a live offer");
        const window = record.window;
        const count = action == DataOfferAction.offered ? record.typeCount : 1;
        foreach (i; 0 .. count)
            emitText(window, record.types[i][],
                (TextId mime, size_t kept) => DataOfferEvent(offer, action, mime));
    }

    // Ends an offer: its transfers fail and release what they were reading.
    private void dropOffer(OfferId offer)
    {
        if (!clipboard_.offers.isLive(offer))
            return;
        foreach (h; clipboard_.transfers.byLive)
            if (clipboard_.transfers[h].offer == offer)
                releaseReading(h.index);
        offerProviders_[offer.index] = null;
        foreach (ref t; offerTypes_[offer.index])
            t.clear();
        clipboard_.drop(offer);
    }

    private void releaseReading(size_t index)
    {
        if (reading_[index] !is null)
        {
            reading_[index].release();
            reading_[index] = null;
        }
    }

    // RAII teardown's share: transfers fail, and a promise this owner can no
    // longer keep leaves the pasteboard. A whole value stays: it is the
    // pasteboard's own copy.
    private void closeClipboard()
    {
        auto pool = objc_autoreleasePoolPush();
        scope (exit) objc_autoreleasePoolPop(pool);
        foreach (h; clipboard_.transfers.byLive)
        {
            releaseReading(h.index);
            clipboard_.end(h, TransferStatus.failed);
        }
        if (auto record = clipboard_.offers.get(clipboard_.current))
            if (record.own && offerProviders_[clipboard_.current.index] !is null)
                pasteboard_.clearContents();
        foreach (h; clipboard_.offers.byLive)
            dropOffer(h);
    }

    // The pasteboard type `offer`'s `mime` travels as, autoreleased.
    private NSString pasteboardTypeOf(OfferId offer, scope const(char)[] mime)
    {
        auto record = clipboard_.offers.get(offer);
        if (record is null)
            return null;
        foreach (i, ref t; record.types[0 .. record.typeCount])
            if (t[] == mime)
            {
                auto spelled = offerTypes_[offer.index][i][].toTempStringz;
                return NSString.stringWithUTF8String(spelled.ptr);
            }
        return null;
    }

    // `UTType`'s identifier for a MIME type: a declared type such as
    // `public.utf8-plain-text` for `text/plain;charset=utf-8`, else a
    // dynamic `dyn.` one that maps back to the MIME type. Autoreleased.
    private static NSString pasteboardTypeFor(scope const(char)[] mime)
    {
        auto spelled = mime.toTempStringz;
        auto name = NSString.stringWithUTF8String(spelled.ptr);
        auto uti = name is null ? null : UTType.typeWithMIMEType(name);
        return uti is null ? null : uti.identifier();
    }

    private WindowId firstWindow()
    {
        foreach (h; windows_.byLive)
            return h;
        return WindowId.init;
    }

    private bool installKqueueBridge(int descriptor)
    {
        if (kqueueDescriptor_ !is null)
            return descriptor == bridgedKqueue_;
        if (descriptor < 0)
            return false;

        CFFileDescriptorContext context;
        context.info = &this;
        kqueueDescriptor_ = CFFileDescriptorCreate(null, descriptor, false,
            cast(void*) &onKqueueReady, &context);
        if (kqueueDescriptor_ is null)
            return false;
        kqueueSource_ = CFFileDescriptorCreateRunLoopSource(null,
            kqueueDescriptor_, 0);
        if (kqueueSource_ is null)
        {
            CFFileDescriptorInvalidate(kqueueDescriptor_);
            CFRelease(kqueueDescriptor_);
            kqueueDescriptor_ = null;
            return false;
        }
        CFRunLoopAddSource(runLoop_, kqueueSource_, kCFRunLoopCommonModes);
        bridgedKqueue_ = descriptor;
        return true;
    }

    private void removeKqueueBridge()
    {
        if (kqueueSource_ !is null)
        {
            CFRunLoopRemoveSource(runLoop_, kqueueSource_,
                kCFRunLoopCommonModes);
            CFRelease(kqueueSource_);
            kqueueSource_ = null;
        }
        if (kqueueDescriptor_ !is null)
        {
            CFFileDescriptorInvalidate(kqueueDescriptor_);
            CFRelease(kqueueDescriptor_);
            kqueueDescriptor_ = null;
        }
        bridgedKqueue_ = -1;
    }
}

private extern (C) void onKqueueReady(CFFileDescriptorRef descriptor,
    CFOptionFlags types, void* info) nothrow @nogc
{
    auto owner = cast(AppKitWsi*) info;
    if (owner is null)
        return;
    owner.completionReady_ = true;
    if (owner.inOwnWait_ || owner.hostLoop_ is null)
        return;
    // A nested loop this host does not own is running (live resize, menu
    // tracking, a modal session): drain Event Horizon here, and re-enable
    // the one-shot callback so later completions keep waking the phase.
    owner.hostLoop_.runOnce(Duration.zero);
    if (owner.kqueueDescriptor_ !is null)
        CFFileDescriptorEnableCallBacks(owner.kqueueDescriptor_,
            kCFFileDescriptorReadCallBack);
}

/*
D's extern(Objective-C) cannot declare protocol adoption, and NSView's
`inputContext` is non-nil only when the class conforms, so the first view
registers NSTextInputClient on its class through the runtime.
*/
private extern (D) void adoptTextInputProtocol(SparklesWsiView view)
{
    static bool adopted;
    if (adopted || view is null)
        return;
    adopted = true;
    auto protocol = objc_getProtocol("NSTextInputClient");
    auto cls = object_getClass(cast(void*) view);
    if (protocol !is null && cls !is null)
        class_addProtocol(cls, protocol);
}

/// Likewise `NSPasteboardItemDataProvider` on the provider class, which
/// `setDataProvider:forTypes:` is declared to take.
private extern (D) void adoptDataProviderProtocol(
    SparklesWsiPasteboardProvider provider)
{
    static bool adopted;
    if (adopted || provider is null)
        return;
    adopted = true;
    auto protocol = objc_getProtocol("NSPasteboardItemDataProvider");
    auto cls = object_getClass(cast(void*) provider);
    if (protocol !is null && cls !is null)
        class_addProtocol(cls, protocol);
}

/**
Maps native UTF-16 coordinates onto the event's UTF-8 source bytes without
allocating a dense map. The caller MUST validate the complete UTF-8 source first.
Out-of-range native positions clamp to the end; an interior surrogate-pair
position requires an explicit affinity.
*/
private extern (D) MapResult!SourceByteOffset mapValidatedUtf16Offset(
    scope const(char)[] text, Utf16Offset units, MapAffinity affinity)
    @safe pure nothrow @nogc
{
    size_t at, seen;
    while (at < text.length)
    {
        if (units.value == seen)
        {
            const boundary = SourceByteOffset(at);
            return MapResult!SourceByteOffset(value: boundary,
                lower: boundary, upper: boundary, exact: true);
        }
        const decoded = decodeToken(text[at .. $], UtfMode.strict, true, at);
        assert(decoded.result.status == UtfStatus.ok);
        const next = seen + scalarUnits!wchar(decoded.token.scalar);
        if (units.value < next)
        {
            const lower = SourceByteOffset(at);
            const upper = SourceByteOffset(decoded.token.end);
            if (affinity == MapAffinity.exact)
                return MapResult!SourceByteOffset(status: MapStatus.notBoundary,
                    lower: lower, upper: upper);
            return MapResult!SourceByteOffset(
                value: affinity == MapAffinity.before ? lower : upper,
                lower: lower, upper: upper, snapped: true);
        }
        seen = next;
        at = decoded.token.end;
    }
    const boundary = SourceByteOffset(text.length);
    return MapResult!SourceByteOffset(value: boundary, lower: boundary, upper: boundary,
        exact: units.value == seen, snapped: units.value != seen);
}

/**
Maps one setMarkedText batch to the shared composition vocabulary. AppKit's
`selectedRange` is in UTF-16 code units within the marked text; the cursor
sits at the selection start, the selection (when non-empty) becomes both
the selection fields and a `selected` segment over the conventional
whole-pre-edit underline.
*/
extern (D) CompositionEvent appKitComposition(scope const(char)[] preedit,
    ulong selLocation16, ulong selLength16) @safe pure nothrow @nogc
{
    // Offsets are held where a composition field can represent them; the
    // queue then clamps them to the text it kept (`ED8`).
    static ushort bounded(size_t offset)
        => cast(ushort)(offset < maxEventText ? offset : maxEventText);

    CompositionEvent event;
    // A strict map must never certify a prefix while ignoring a malformed suffix.
    if (measureConversion!wchar(preedit).hasError)
        return event;
    if (preedit.length == 0)
        return event;
    const selStart = selLocation16 == nsNotFound
        ? preedit.length
        : mapValidatedUtf16Offset(preedit, Utf16Offset(cast(size_t) selLocation16),
            MapAffinity.before).value.value;
    // Saturating native addition prevents a hostile range from wrapping backwards.
    const endUnits = selLength16 > ulong.max - selLocation16
        ? ulong.max : selLocation16 + selLength16;
    const selEnd = selLocation16 == nsNotFound
        ? preedit.length
        : mapValidatedUtf16Offset(preedit, Utf16Offset(cast(size_t) endUnits),
            selLength16 ? MapAffinity.after : MapAffinity.before).value.value;
    event.cursor = bounded(selStart);
    event.segments[0] = CompositionSegment(0, bounded(preedit.length),
        CompositionSegmentStyle.underline);
    event.segmentCount = 1;
    if (selEnd > selStart)
    {
        event.selectionStart = bounded(selStart);
        event.selectionLength = cast(ushort)(bounded(selEnd) - bounded(selStart));
        event.segments[1] = CompositionSegment(event.selectionStart,
            event.selectionLength, CompositionSegmentStyle.selected);
        event.segmentCount = 2;
    }
    return event;
}

@("wsi.appkit.appKitComposition.utf16UnitsBecomeByteOffsets")
@safe pure nothrow @nogc
unittest
{
    // Selection over the second of three kana (3 bytes each, 1 unit each).
    const kana = appKitComposition("にほん", 1, 1);
    assert(kana.cursor == 3);
    assert(kana.selectionStart == 3 && kana.selectionLength == 3);
    assert(kana.segmentCount == 2);
    assert(kana.segments[1] == CompositionSegment(3, 3,
        CompositionSegmentStyle.selected));

    // An astral scalar is one 4-byte sequence but two UTF-16 units.
    const astral = appKitComposition("a😀b", 1, 2);
    assert(astral.selectionStart == 1 && astral.selectionLength == 4);

    // A caret with no selection: cursor only, single underline segment.
    const caret = appKitComposition("ab", 2, 0);
    assert(caret.cursor == 2 && caret.segmentCount == 1);

    // NSNotFound parks the caret at the end.
    const parked = appKitComposition("ab", nsNotFound, 0);
    assert(parked.cursor == 2 && parked.selectionLength == 0);

    assert(measureConversion!wchar("a😀b").value.payload == 4);

    // Pair interiors expand selected text, but a caret must stay a caret.
    const interiorSelection = appKitComposition("a😀b", 2, 1);
    assert(interiorSelection.cursor == 1 && interiorSelection.selectionLength == 4);
    const interiorCaret = appKitComposition("a😀b", 2, 0);
    assert(interiorCaret.cursor == 1 && interiorCaret.selectionLength == 0);
    assert(mapValidatedUtf16Offset("a😀b", Utf16Offset(2),
        MapAffinity.exact).status == MapStatus.notBoundary);
    // The caller cannot accept a valid-prefix coordinate with an invalid suffix.
    const invalidSuffix = appKitComposition("a\xFF", 0, 0);
    assert(invalidSuffix.segmentCount == 0);
    const overflow = appKitComposition("a😀b", ulong.max - 1, 8);
    assert(overflow.cursor == 6 && overflow.selectionLength == 0);
}

private WsiResult!T appKitFailure(T)(WsiOperation operation, long nativeCode,
    scope const(char)[] diagnostic,
    WsiErrorKind kind = WsiErrorKind.nativeFailure)
{
    return wsiErr!T(wsiError(kind, operation, BackendKind.appkit,
        nativeCode, diagnostic));
}

@("wsi.appkit.keyLocationFollowsCarbonVirtualCodes")
@safe pure nothrow @nogc
unittest
{
    assert(AppKitWsi.appKitKeyLocation(0x38) == KeyLocation.left);
    assert(AppKitWsi.appKitKeyLocation(0x3C) == KeyLocation.right);
    assert(AppKitWsi.appKitKeyLocation(0x37) == KeyLocation.left);
    assert(AppKitWsi.appKitKeyLocation(0x36) == KeyLocation.right);
    assert(AppKitWsi.appKitKeyLocation(0x4C) == KeyLocation.numpad);
    assert(AppKitWsi.appKitKeyLocation(0x52) == KeyLocation.numpad);
    assert(AppKitWsi.appKitKeyLocation(0x5C) == KeyLocation.numpad);
    assert(AppKitWsi.appKitKeyLocation(0x00) == KeyLocation.standard);
}


@("wsi.appkit.scrollPhasesFollowTheGesture")
@safe pure nothrow @nogc unittest
{
    assert(AppKitWsi.appKitScrollPhase(0, 0) == ScrollPhase.none);
    assert(AppKitWsi.appKitScrollPhase(1, 0) == ScrollPhase.began);
    assert(AppKitWsi.appKitScrollPhase(32, 0) == ScrollPhase.began);
    assert(AppKitWsi.appKitScrollPhase(4, 0) == ScrollPhase.changed);
    assert(AppKitWsi.appKitScrollPhase(2, 0) == ScrollPhase.changed);
    assert(AppKitWsi.appKitScrollPhase(8, 0) == ScrollPhase.ended);
    assert(AppKitWsi.appKitScrollPhase(16, 0) == ScrollPhase.ended);
    assert(AppKitWsi.appKitScrollPhase(0, 1) == ScrollPhase.momentum);
    assert(AppKitWsi.appKitScrollPhase(0, 8) == ScrollPhase.momentum);
}

@("wsi.appkit.modifiersComeFromNSEventFlags")
@safe pure nothrow @nogc
unittest
{
    assert(AppKitWsi.appKitMods(0) == Mods());
    assert(AppKitWsi.appKitMods(1UL << 17) == Mods(shift: true));
    assert(AppKitWsi.appKitMods(1UL << 18) == Mods(ctrl: true));
    assert(AppKitWsi.appKitMods(1UL << 19) == Mods(alt: true));
    assert(AppKitWsi.appKitMods(1UL << 20) == Mods(super_: true));
    // Caps lock is a latched state, not a chord modifier.
    assert(AppKitWsi.appKitMods(1UL << 16) == Mods());
    assert(AppKitWsi.appKitModifierFlagFor(0x3C) == 1UL << 17);
    assert(AppKitWsi.appKitModifierFlagFor(0x00) == 0);
}

@("wsi.appkit.firstScalarDecodesTheLeadingCodePoint")
@safe pure nothrow @nogc
unittest
{
    assert(AppKitWsi.firstScalar("a") == 'a');
    assert(AppKitWsi.firstScalar("λx") == 'λ');
    assert(AppKitWsi.firstScalar("\uF700") == 0xF700);
    assert(AppKitWsi.firstScalar("") == dchar.init);
    assert(AppKitWsi.firstScalar("\xC3") == dchar.init);
    assert(AppKitWsi.firstScalar("\xFF") == dchar.init);
    assert(AppKitWsi.firstScalar("\xC0\xAF") == dchar.init);
    assert(AppKitWsi.firstScalar("\xED\xA0\x80") == dchar.init);
    assert(AppKitWsi.firstScalar("\xF4\x90\x80\x80") == dchar.init);
}

@("wsi.appkit.beginNativeIo.handsOutABorrowThatEndsOnce")
@serial(threadAffinity: ThreadAffinity.mainThread)
@system unittest
{
    // No window server: the borrow is about the backend's own state.
    AppKitWsi wsi; // not `new`: its TypeInfo names classes only Objective-C has
    assert(wsi.beginNativeIo().error.kind == WsiErrorKind.closed, "not open yet");
    wsi.open_ = true;
    wsi.lender_.open(BackendKind.appkit);

    auto first = wsi.beginNativeIo();
    assert(!first.hasError && first.value.ready);
    assert(first.value.id.backend == BackendKind.appkit);
    assert(wsi.beginNativeIo().error.kind == WsiErrorKind.reentrant);
    assert(!wsi.endNativeIo(first.value).hasError && !first.value.ready);
    assert(wsi.endNativeIo(first.value).error.kind == WsiErrorKind.invalidArgument);

    // An ended borrow cannot end the next one; closing does.
    auto second = wsi.beginNativeIo();
    assert(wsi.endNativeIo(first.value).error.kind == WsiErrorKind.invalidArgument);
    assert(second.value.ready && second.value.id == first.value.id);
    wsi.lender_.close();
    assert(!second.value.ready);
    wsi.open_ = false; // nothing of AppKit's to close
}

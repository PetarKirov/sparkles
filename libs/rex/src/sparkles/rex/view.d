/**
The Rex session/view model as the client reads it from JSON.

Rex owns the layout: windows are tabs, layers hold blocks, and the layout tree
places a layer's blocks. The parser keeps unknown fields out of the model and
fills defaults for missing ones, so a newer server's extra fields are ignored.
*/
module sparkles.rex.view;

import std.json : JSONType, JSONValue;
import std.typecons : Nullable;

import sparkles.wired : WireName, WireOptional, WireSkip;

import sparkles.rex.errors : RexErrorKind, RexResult, rexFail;
import sparkles.rex.json : decodeWire;

/// A fractional rectangle `[x, y, w, h]` of a window or layer.
struct RexRect
{
    double x, y, w, h;

    /// Whether the rectangle was present in the view.
    bool valid;
}

/// A split's direction and ratio.
class RexSplit
{
    string splitId;
    string direction; // "horizontal" or "vertical"
    double ratio = 0.5;
    RexLayoutNode before;
    RexLayoutNode after;
}

/// A layout node: a placed block or a split between two nodes.
class RexLayoutNode
{
    RexRect rect;
    string blockId; // set when this node is a block
    RexSplit split; // set when this node is a split

    /// Whether the node names a block.
    bool isBlock() const
        => blockId.length != 0;
}

/// One block in a layer.
struct RexLayerBlock
{
    string blockId;
    string label;
    string creatorName;
    string flavor;
    string hostId;
    string host;
    string owner;
    string[] ui;
    bool available = true;
    string availabilityReason;

    /// Whether this block presents a terminal UI. API 64 and later list `ui`;
    /// older servers are classified by the terminal creator's name.
    bool isTerminal() const
    {
        foreach (u; ui)
            if (u == "terminal")
                return true;
        return ui.length == 0 && creatorName == "com.superlogical.terminal";
    }
}

/// One layer of a window: the tiled layer first, floating layers after it.
struct RexLayer
{
    string layerId;
    string kind; // "tiled" or "floating"
    string state; // "" or "minimized"
    RexRect bounds;
    RexLayoutNode layout;
    RexLayerBlock[] blocks;

    /// Whether this is the window's tiled layer.
    bool isTiled() const
        => kind == "tiled" || kind.length == 0;
}

/// One Rex window (a tab in sparkles:terminal).
struct RexWindow
{
    string windowId;
    string label;
    string focusedBlockId;
    string zoomedBlockId;
    string tiledZoomedBlockId;
    RexLayer[] layers;

    /// The first tiled layer, or null.
    const(RexLayer)* tiledLayer() const
    {
        foreach (ref l; layers)
            if (l.isTiled)
                return &l;
        return null;
    }
}

/// One session's view.
struct RexSessionView
{
    ulong revision;
    string sessionId;
    string label;
    string activeWindowId;
    RexWindow[] windows;

    /// The window `activeWindowId` names, or null.
    const(RexWindow)* activeWindow() const
    {
        foreach (ref w; windows)
            if (w.windowId == activeWindowId)
                return &w;
        return windows.length ? &windows[0] : null;
    }

    /// Every placed block in the view.
    const(RexLayerBlock)[] blocks() const
    {
        const(RexLayerBlock)[] out_;
        foreach (ref w; windows)
            foreach (ref l; w.layers)
                out_ ~= l.blocks;
        return out_;
    }
}

/// A session's entry in a session list.
struct RexSessionInfo
{
    @WireName("session_id") @WireOptional(WireSkip.whenDefault)
    string sessionId;
    @WireOptional(WireSkip.whenDefault)
    string label;
}

/// A one-time data ticket returned by `session.bootstrap`.
struct RexDataTicket
{
    @WireName("session_id") @WireOptional(WireSkip.whenDefault)
    string sessionId;
    @WireName("block_id") @WireOptional(WireSkip.whenDefault)
    string blockId;
    @WireName("data_ref_id") @WireOptional(WireSkip.whenDefault)
    string dataRefId;
    @WireOptional(WireSkip.whenDefault)
    string subprotocol;
    @WireOptional(WireSkip.whenDefault)
    string ticket;
    @WireName("expires_in_ms") @WireOptional(WireSkip.whenDefault)
    ulong expiresInMs;
}

/// The selected session in a bootstrap response.
struct RexAttachedSession
{
    RexSessionInfo session;
    RexSessionView view;
}

/// What `session.bootstrap` returned.
struct RexBootstrapResult
{
    string clientId;
    RexSessionInfo[] sessions;
    RexAttachedSession[] attached;
    RexAttachedSession selected;
    bool hasSelected;
    RexDataTicket[] dataTickets;
    JSONValue serverStatus;
}

/// What `session.attach` returned.
struct RexAttachResult
{
    string clientId;
    RexSessionView view;
}

/// The typed request for `session.list`.
struct RexSessionListRequest
{
}

/// The typed request for `session.view`.
struct RexSessionViewRequest
{
    @WireName("session_id")
    string sessionId;
}

/// The typed request for `session.attach`.
struct RexSessionAttachRequest
{
    @WireName("session_id")
    string sessionId;
}

/// The typed request for `session.bootstrap`.
struct RexBootstrapRequest
{
    @WireName("event_scope") @WireOptional(WireSkip.whenDefault)
    string eventScope;
    @WireName("preferred_session_id") @WireOptional(WireSkip.whenDefault)
    string preferredSessionId;
    @WireName("attach_session_ids") @WireOptional(WireSkip.whenDefault)
    Nullable!(string[]) attachSessionIds;
}

/// The typed request for `data.connect`.
struct RexDataConnectRequest
{
    @WireName("session_id")
    string sessionId;
    @WireName("block_id")
    string blockId;
    @WireName("data_ref_id")
    string dataRefId = "terminal";
    string subprotocol;
}

/// The typed reply of `data.connect`.
struct RexDataConnectReply
{
    @WireOptional(WireSkip.whenDefault)
    string ticket;
}

/// The typed reply of `session.list`.
struct RexSessionListReply
{
    @WireOptional(WireSkip.whenDefault)
    RexSessionInfo[] sessions;
}

private struct RexAvailabilityWire
{
    @WireOptional(WireSkip.whenDefault)
    string state;
    @WireOptional(WireSkip.whenDefault)
    string message;
    @WireOptional(WireSkip.whenDefault)
    string reason;
}

private struct RexLayerBlockWire
{
    @WireName("block_id") @WireOptional(WireSkip.whenDefault)
    string blockId;
    @WireOptional(WireSkip.whenDefault)
    string label;
    @WireName("creator_name") @WireOptional(WireSkip.whenDefault)
    string creatorName;
    @WireOptional(WireSkip.whenDefault)
    string flavor;
    @WireName("host_id") @WireOptional(WireSkip.whenDefault)
    string hostId;
    @WireOptional(WireSkip.whenDefault)
    string host;
    @WireOptional(WireSkip.whenDefault)
    string owner;
    @WireOptional(WireSkip.whenDefault)
    string[] ui;
    @WireOptional(WireSkip.whenDefault)
    RexAvailabilityWire availability;
}

private struct RexLayerWire
{
    @WireName("layer_id") @WireOptional(WireSkip.whenDefault)
    string layerId;
    @WireOptional(WireSkip.whenDefault)
    string kind;
    @WireOptional(WireSkip.whenDefault)
    string state;
    @WireOptional(WireSkip.whenDefault)
    double[] bounds;
    @WireOptional(WireSkip.whenDefault)
    JSONValue layout;
    @WireOptional(WireSkip.whenDefault)
    RexLayerBlockWire[] blocks;
}

private struct RexWindowWire
{
    @WireName("window_id") @WireOptional(WireSkip.whenDefault)
    string windowId;
    @WireOptional(WireSkip.whenDefault)
    string label;
    @WireName("focused_block_id") @WireOptional(WireSkip.whenDefault)
    string focusedBlockId;
    @WireName("zoomed_block_id") @WireOptional(WireSkip.whenDefault)
    string zoomedBlockId;
    @WireName("tiled_zoomed_block_id") @WireOptional(WireSkip.whenDefault)
    string tiledZoomedBlockId;
    @WireOptional(WireSkip.whenDefault)
    RexLayerWire[] layers;
}

private struct RexSessionViewWire
{
    @WireOptional(WireSkip.whenDefault)
    ulong revision;
    @WireName("session_id") @WireOptional(WireSkip.whenDefault)
    string sessionId;
    @WireOptional(WireSkip.whenDefault)
    string label;
    @WireName("active_window_id") @WireOptional(WireSkip.whenDefault)
    string activeWindowId;
    @WireOptional(WireSkip.whenDefault)
    RexWindowWire[] windows;
}

private struct RexAttachAllWire
{
    @WireOptional(WireSkip.whenDefault)
    RexSessionInfo[] sessions;
}

private struct RexAttachedSessionWire
{
    @WireOptional(WireSkip.whenDefault)
    RexSessionInfo session;
    @WireOptional(WireSkip.whenDefault)
    RexSessionViewWire view;
}

private struct RexAttachWire
{
    @WireName("client_id") @WireOptional(WireSkip.whenDefault)
    string clientId;
    @WireOptional(WireSkip.whenDefault)
    RexSessionViewWire view;
}

private struct RexBootstrapWire
{
    @WireName("client_id") @WireOptional(WireSkip.whenDefault)
    string clientId;
    @WireName("server_status") @WireOptional(WireSkip.whenDefault)
    JSONValue serverStatus;
    @WireName("attach_all") @WireOptional(WireSkip.whenDefault)
    RexAttachAllWire attachAll;
    @WireName("selected_session") @WireOptional(WireSkip.whenDefault)
    RexAttachedSessionWire selectedSession;
    @WireName("attached_sessions") @WireOptional(WireSkip.whenDefault)
    RexAttachedSessionWire[] attachedSessions;
    @WireName("data_tickets") @WireOptional(WireSkip.whenDefault)
    RexDataTicket[] dataTickets;
}

private struct RexLayoutNodeWire
{
    @WireOptional(WireSkip.whenDefault)
    double[] rect;
    @WireName("block_id") @WireOptional(WireSkip.whenDefault)
    string blockId;
    @WireOptional(WireSkip.whenDefault)
    JSONValue split;
}

private struct RexSplitWire
{
    @WireName("split_id") @WireOptional(WireSkip.whenDefault)
    string splitId;
    @WireOptional(WireSkip.whenDefault)
    string direction = "horizontal";
    @WireOptional(WireSkip.whenDefault)
    double ratio = 0.5;
    @WireOptional(WireSkip.whenDefault)
    JSONValue before;
    @WireOptional(WireSkip.whenDefault)
    JSONValue after;
}

private RexRect rectFromValues(const(double)[] values) @safe pure nothrow @nogc
{
    RexRect r;
    if (values.length >= 4)
    {
        r.x = values[0];
        r.y = values[1];
        r.w = values[2];
        r.h = values[3];
        r.valid = true;
    }
    return r;
}

/// Parses a `[x, y, w, h]` array.
RexRect parseRect(JSONValue v) @system
{
    auto r = decodeWire!(double[])(v);
    return r.hasValue ? rectFromValues(r.value) : RexRect.init;
}

private RexLayoutNode parseLayoutNode(JSONValue v, int depth = 0) @system
{
    if (depth > 64)
        return null;
    auto decoded = decodeWire!RexLayoutNodeWire(v);
    if (decoded.hasError)
        return null;
    auto w = decoded.value;
    auto node = new RexLayoutNode;
    node.rect = rectFromValues(w.rect);
    if (w.blockId.length)
        node.blockId = w.blockId;
    if (w.split.type == JSONType.object)
    {
        auto sd = decodeWire!RexSplitWire(w.split);
        if (sd.hasValue)
        {
            auto s = new RexSplit;
            s.splitId = sd.value.splitId;
            s.direction = sd.value.direction;
            s.ratio = sd.value.ratio;
            s.before = parseLayoutNode(sd.value.before, depth + 1);
            s.after = parseLayoutNode(sd.value.after, depth + 1);
            node.split = s;
        }
    }
    return node;
}

private RexLayerBlock convertLayerBlock(const ref RexLayerBlockWire w) @system
{
    RexLayerBlock b;
    b.blockId = w.blockId;
    b.label = w.label;
    b.creatorName = w.creatorName;
    b.flavor = w.flavor;
    b.hostId = w.hostId;
    b.host = w.host;
    b.owner = w.owner;
    b.ui = w.ui.dup;
    if (w.availability.state == "unavailable" || w.availability.state == "starting")
    {
        b.available = false;
        b.availabilityReason = w.availability.message.length
            ? w.availability.message : w.availability.reason;
    }
    return b;
}

private RexLayer convertLayer(const ref RexLayerWire w) @system
{
    RexLayer l;
    l.layerId = w.layerId;
    l.kind = w.kind;
    l.state = w.state;
    l.bounds = rectFromValues(w.bounds);
    l.layout = parseLayoutNode(w.layout);
    foreach (ref b; w.blocks)
        l.blocks ~= convertLayerBlock(b);
    return l;
}

private RexWindow convertWindow(const ref RexWindowWire w) @system
{
    RexWindow win;
    win.windowId = w.windowId;
    win.label = w.label;
    win.focusedBlockId = w.focusedBlockId;
    win.zoomedBlockId = w.zoomedBlockId;
    win.tiledZoomedBlockId = w.tiledZoomedBlockId;
    foreach (ref l; w.layers)
        win.layers ~= convertLayer(l);
    return win;
}

private RexSessionView convertView(const ref RexSessionViewWire w) @system
{
    RexSessionView view;
    view.revision = w.revision;
    view.sessionId = w.sessionId;
    view.label = w.label;
    view.activeWindowId = w.activeWindowId;
    foreach (ref win; w.windows)
        view.windows ~= convertWindow(win);
    return view;
}

/// Parses a `session.view` response.
RexResult!RexSessionView parseView(JSONValue v) @system
{
    auto decoded = decodeWire!RexSessionViewWire(v);
    if (decoded.hasError)
        return rexFail!RexSessionView(decoded.error.kind, decoded.error.message);
    return RexResult!RexSessionView(convertView(decoded.value));
}

/// Parses a session entry `{session_id, label}`.
RexSessionInfo parseSessionInfo(JSONValue v) @system
{
    auto r = decodeWire!RexSessionInfo(v);
    return r.hasValue ? r.value : RexSessionInfo.init;
}

/// Parses `session.list`.
RexResult!(RexSessionInfo[]) parseSessionList(JSONValue v) @system
{
    auto decoded = decodeWire!RexSessionListReply(v);
    if (decoded.hasError)
        return rexFail!(RexSessionInfo[])(decoded.error.kind, decoded.error.message);
    return RexResult!(RexSessionInfo[])(decoded.value.sessions);
}

/// Parses `session.attach`.
RexResult!RexAttachResult parseAttach(JSONValue v) @system
{
    auto decoded = decodeWire!RexAttachWire(v);
    if (decoded.hasError)
        return rexFail!RexAttachResult(decoded.error.kind, decoded.error.message);
    RexAttachResult r;
    r.clientId = decoded.value.clientId;
    r.view = convertView(decoded.value.view);
    return RexResult!RexAttachResult(r);
}

private RexAttachedSession convertAttached(const ref RexAttachedSessionWire w) @system
{
    RexAttachedSession a;
    a.session = w.session;
    a.view = convertView(w.view);
    return a;
}

/// Parses `session.bootstrap`.
RexResult!RexBootstrapResult parseBootstrap(JSONValue v) @system
{
    auto decoded = decodeWire!RexBootstrapWire(v);
    if (decoded.hasError)
        return rexFail!RexBootstrapResult(decoded.error.kind, decoded.error.message);
    auto w = decoded.value;
    RexBootstrapResult r;
    r.clientId = w.clientId;
    r.serverStatus = w.serverStatus;
    r.sessions = w.attachAll.sessions;
    r.selected = convertAttached(w.selectedSession);
    r.hasSelected = r.selected.session.sessionId.length != 0 || r.selected.view.sessionId.length != 0;
    if (r.hasSelected)
        r.attached ~= r.selected;
    foreach (ref a; w.attachedSessions)
        r.attached ~= convertAttached(a);
    r.dataTickets = w.dataTickets;
    return RexResult!RexBootstrapResult(r);
}

// Tests.

@("rex.view.parsesTiledWindowsAndBlocks")
@system unittest
{
    import sparkles.wired : fromJSON;

    auto doc = fromJSON!JSONValue(`{
    "revision": 12, "session_id": "session:1", "label": "work",
    "active_window_id": "window:1",
    "windows": [{
        "window_id": "window:1", "label": "shell", "focused_block_id": "block:1",
        "zoomed_block_id": "block:1", "tiled_zoomed_block_id": "block:1",
        "layers": [{
            "layer_id": "layer:1", "kind": "tiled", "bounds": [0,0,1,1],
            "layout": {"rect": [0,0,1,1], "split": {"split_id": "s1", "direction": "horizontal", "ratio": 0.5,
                "before": {"rect": [0,0,0.5,1], "block_id": "block:1"},
                "after": {"rect": [0.5,0,0.5,1], "block_id": "block:2"}}},
            "blocks": [
                {"block_id": "block:1", "label": "a", "creator_name": "com.superlogical.terminal", "ui": ["terminal"]},
                {"block_id": "block:2", "label": "b", "creator_name": "com.superlogical.terminal", "availability": {"state": "unavailable", "reason": "plugin_crashed"}}
            ]
        }]
    }]
    }`);
    assert(doc.hasValue, doc.error.toString);
    auto viewResult = parseView(doc.value);
    assert(viewResult.hasValue, viewResult.error.toString);
    auto view = viewResult.value;
    assert(view.revision == 12 && view.sessionId == "session:1" && view.label == "work");
    assert(view.windows.length == 1);
    auto w = &view.windows[0];
    assert(w.windowId == "window:1" && w.focusedBlockId == "block:1" && w.zoomedBlockId == "block:1");
    assert(w.layers.length == 1);
    auto l = &w.layers[0];
    assert(l.isTiled && l.blocks.length == 2);
    assert(l.blocks[0].isTerminal());
    assert(l.blocks[1].isTerminal(), "old servers classify by creator");
    assert(!l.blocks[1].available && l.blocks[1].availabilityReason == "plugin_crashed");
    assert(l.layout !is null && l.layout.split !is null);
    assert(l.layout.split.before.blockId == "block:1" && l.layout.split.after.blockId == "block:2");
    assert(l.layout.split.ratio == 0.5 && l.layout.split.direction == "horizontal");
    assert(view.activeWindow() is w);
}

@("rex.view.parsesBootstrapAndSessionList")
@system unittest
{
    import sparkles.wired : fromJSON;

    auto doc = fromJSON!JSONValue(`{
    "client_id": "client:1",
    "server_status": {"pid": 4},
    "attach_all": {"sessions": [{"session_id": "session:1", "label": "one"}]},
    "selected_session": {"session": {"session_id": "session:1", "label": "one"},
        "view": {"revision": 3, "session_id": "session:1", "windows": []}},
    "data_tickets": [{"session_id": "session:1", "block_id": "block:1", "data_ref_id": "terminal", "ticket": "t", "expires_in_ms": 60000}]
    }`);
    assert(doc.hasValue, doc.error.toString);
    auto b = parseBootstrap(doc.value);
    assert(b.hasValue, b.error.toString);
    assert(b.value.clientId == "client:1");
    assert(b.value.sessions.length == 1 && b.value.sessions[0].label == "one");
    assert(b.value.hasSelected && b.value.selected.view.revision == 3);
    assert(b.value.attached.length == 1);
    assert(b.value.dataTickets.length == 1 && b.value.dataTickets[0].ticket == "t");

    auto list = fromJSON!JSONValue(`{"sessions":[{"session_id":"session:2","label":"two"}]}`);
    assert(list.hasValue);
    auto sessions = parseSessionList(list.value);
    assert(sessions.hasValue && sessions.value.length == 1 && sessions.value[0].sessionId == "session:2");
}

@("rex.view.wireFixturesDefaultsAndMalformedFields")
@system unittest
{
    import sparkles.wired : fromJSON;
    import sparkles.rex.json : encodeWire;

    auto doc = fromJSON!JSONValue(`{"revision":5,"unknown":{"deep":[1,2]}}`);
    assert(doc.hasValue);
    auto view = parseView(doc.value);
    assert(view.hasValue, view.error.toString);
    assert(view.value.revision == 5 && view.value.windows.length == 0);

    auto bad = fromJSON!JSONValue(`{"revision":"nope"}`);
    assert(bad.hasValue);
    auto badView = parseView(bad.value);
    assert(badView.hasError && badView.error.kind == RexErrorKind.protocol);

    auto bounds = fromJSON!JSONValue(`{"revision":-1}`);
    assert(bounds.hasValue);
    auto huge = parseView(bounds.value);
    assert(huge.hasError && huge.error.kind == RexErrorKind.protocol);

    auto req = RexSessionViewRequest("session:1");
    auto text = encodeWire(req);
    assert(text.hasValue && text.value == `{"session_id":"session:1"}`);
    auto missing = decodeWire!RexSessionViewRequest(`{}`);
    assert(missing.hasError && missing.error.kind == RexErrorKind.protocol);
    auto wrongType = decodeWire!RexSessionViewRequest(`{"session_id":7}`);
    assert(wrongType.hasError && wrongType.error.kind == RexErrorKind.protocol);
}

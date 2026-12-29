/**
The Rex session/view model as the client reads it from JSON.

Rex owns the layout: windows are tabs, layers hold blocks, and the layout tree
places a layer's blocks. The parser keeps unknown fields out of the model and
fills defaults for missing ones, so a newer server's extra fields are ignored.
*/
module sparkles.rex.view;

import std.json : JSONType, JSONValue;

import sparkles.rex.errors : RexErrorKind, RexResult, rexFail;
import sparkles.rex.json;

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
    string sessionId;
    string label;
}

/// A one-time data ticket returned by `session.bootstrap`.
struct RexDataTicket
{
    string sessionId;
    string blockId;
    string dataRefId;
    string subprotocol;
    string ticket;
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

/// Parses a `[x, y, w, h]` array.
RexRect parseRect(JSONValue v) @safe
{
    RexRect r;
    if (v.type == JSONType.array)
    {
        auto arr = (() @trusted => v.array)();
        if (arr.length >= 4)
        {
            r.x = arr[0].type == JSONType.float_ ? arr[0].floating
                : arr[0].type == JSONType.integer ? cast(double) arr[0].integer : 0;
            r.y = arr[1].type == JSONType.float_ ? arr[1].floating
                : arr[1].type == JSONType.integer ? cast(double) arr[1].integer : 0;
            r.w = arr[2].type == JSONType.float_ ? arr[2].floating
                : arr[2].type == JSONType.integer ? cast(double) arr[2].integer : 0;
            r.h = arr[3].type == JSONType.float_ ? arr[3].floating
                : arr[3].type == JSONType.integer ? cast(double) arr[3].integer : 0;
            r.valid = true;
        }
    }
    return r;
}

private RexLayoutNode parseLayoutNode(JSONValue v, int depth = 0)
{
    if (v.type != JSONType.object || depth > 64)
        return null;
    auto node = new RexLayoutNode;
    node.rect = parseRect(jsonField(v, "rect"));
    const block = jsonString(v, "block_id");
    if (block.length)
        node.blockId = block;
    const split = jsonField(v, "split");
    if (split.type == JSONType.object)
    {
        auto s = new RexSplit;
        s.splitId = jsonString(split, "split_id");
        s.direction = jsonString(split, "direction", "horizontal");
        s.ratio = jsonDouble(split, "ratio", 0.5);
        s.before = parseLayoutNode(jsonField(split, "before"), depth + 1);
        s.after = parseLayoutNode(jsonField(split, "after"), depth + 1);
        node.split = s;
    }
    return node;
}

private RexLayerBlock parseLayerBlock(JSONValue v) @safe
{
    RexLayerBlock b;
    b.blockId = jsonString(v, "block_id");
    b.label = jsonString(v, "label");
    b.creatorName = jsonString(v, "creator_name");
    b.flavor = jsonString(v, "flavor");
    b.hostId = jsonString(v, "host_id");
    b.host = jsonString(v, "host");
    b.owner = jsonString(v, "owner");
    b.ui = jsonStrings(v, "ui");
    auto av = jsonField(v, "availability");
    if (av.type == JSONType.object)
    {
        const state = jsonString(av, "state");
        if (state == "unavailable" || state == "starting")
        {
            b.available = false;
            b.availabilityReason = jsonString(av, "message", jsonString(av, "reason"));
        }
    }
    return b;
}

private RexLayer parseLayer(JSONValue v)
{
    RexLayer l;
    l.layerId = jsonString(v, "layer_id");
    l.kind = jsonString(v, "kind");
    l.state = jsonString(v, "state");
    l.bounds = parseRect(jsonField(v, "bounds"));
    l.layout = parseLayoutNode(jsonField(v, "layout"));
    foreach (e; jsonArray(v, "blocks"))
        if (e.type == JSONType.object)
            l.blocks ~= parseLayerBlock(e);
    return l;
}

private RexWindow parseWindow(JSONValue v)
{
    RexWindow w;
    w.windowId = jsonString(v, "window_id");
    w.label = jsonString(v, "label");
    w.focusedBlockId = jsonString(v, "focused_block_id");
    w.zoomedBlockId = jsonString(v, "zoomed_block_id");
    w.tiledZoomedBlockId = jsonString(v, "tiled_zoomed_block_id");
    foreach (e; jsonArray(v, "layers"))
        if (e.type == JSONType.object)
            w.layers ~= parseLayer(e);
    return w;
}

/// Parses a `session.view` response.
RexSessionView parseView(JSONValue v)
{
    RexSessionView view;
    view.revision = jsonULong(v, "revision");
    view.sessionId = jsonString(v, "session_id");
    view.label = jsonString(v, "label");
    view.activeWindowId = jsonString(v, "active_window_id");
    foreach (e; jsonArray(v, "windows"))
        if (e.type == JSONType.object)
            view.windows ~= parseWindow(e);
    return view;
}

/// Parses a session entry `{session_id, label}`.
RexSessionInfo parseSessionInfo(JSONValue v) @safe
{
    RexSessionInfo s;
    s.sessionId = jsonString(v, "session_id");
    s.label = jsonString(v, "label");
    return s;
}

/// Parses `session.list`.
RexResult!(RexSessionInfo[]) parseSessionList(JSONValue v)
{
    RexSessionInfo[] out_;
    foreach (e; jsonArray(v, "sessions"))
        if (e.type == JSONType.object)
            out_ ~= parseSessionInfo(e);
    return RexResult!(RexSessionInfo[])(out_);
}

/// Parses `session.attach`.
RexResult!RexAttachResult parseAttach(JSONValue v)
{
    RexAttachResult r;
    r.clientId = jsonString(v, "client_id");
    auto view = jsonField(v, "view");
    if (view.type == JSONType.object)
        r.view = parseView(view);
    return RexResult!RexAttachResult(r);
}

private RexAttachedSession parseAttached(JSONValue v)
{
    RexAttachedSession a;
    auto s = jsonField(v, "session");
    if (s.type == JSONType.object)
        a.session = parseSessionInfo(s);
    auto view = jsonField(v, "view");
    if (view.type == JSONType.object)
        a.view = parseView(view);
    return a;
}

/// Parses `session.bootstrap`.
RexResult!RexBootstrapResult parseBootstrap(JSONValue v)
{
    if (v.type != JSONType.object)
        return rexFail!RexBootstrapResult(RexErrorKind.protocol, "session.bootstrap did not return an object");
    RexBootstrapResult r;
    r.clientId = jsonString(v, "client_id");
    r.serverStatus = jsonField(v, "server_status");
    auto attachAll = jsonField(v, "attach_all");
    foreach (e; jsonArray(attachAll, "sessions"))
        if (e.type == JSONType.object)
            r.sessions ~= parseSessionInfo(e);
    auto selected = jsonField(v, "selected_session");
    if (selected.type == JSONType.object)
    {
        r.selected = parseAttached(selected);
        r.hasSelected = r.selected.session.sessionId.length != 0 || r.selected.view.sessionId.length != 0;
        if (r.hasSelected)
            r.attached ~= r.selected;
    }
    foreach (e; jsonArray(v, "attached_sessions"))
        if (e.type == JSONType.object)
            r.attached ~= parseAttached(e);
    foreach (e; jsonArray(v, "data_tickets"))
    {
        if (e.type != JSONType.object)
            continue;
        RexDataTicket t;
        t.sessionId = jsonString(e, "session_id");
        t.blockId = jsonString(e, "block_id");
        t.dataRefId = jsonString(e, "data_ref_id");
        t.subprotocol = jsonString(e, "subprotocol");
        t.ticket = jsonString(e, "ticket");
        t.expiresInMs = jsonULong(e, "expires_in_ms");
        r.dataTickets ~= t;
    }
    return RexResult!RexBootstrapResult(r);
}

// Tests.

@("rex.view.parsesTiledWindowsAndBlocks")
@system unittest
{
    auto doc = parseJson(`{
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
    auto view = parseView(doc.value);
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
    auto doc = parseJson(`{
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

    auto list = parseJson(`{"sessions":[{"session_id":"session:2","label":"two"}]}`);
    assert(list.hasValue);
    auto sessions = parseSessionList(list.value);
    assert(sessions.hasValue && sessions.value.length == 1 && sessions.value[0].sessionId == "session:2");
}

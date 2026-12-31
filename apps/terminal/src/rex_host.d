/**
The Rex host controller (`TRX`): one background worker speaks the control
protocol for a saved host, runs one data worker per visible terminal block,
and passes typed updates to the frame loop. The UI never blocks on a socket.
*/
module rex_host;

import core.atomic : atomicLoad, atomicStore;
import core.thread : Thread;
import core.time : MonoTime, msecs, Duration;
import std.conv : to;
import std.json : JSONType, JSONValue;

import sparkles.base.logger : trace, warning;
import sparkles.base.sync.mutex : Mutex;
import sparkles.rex : RexApcParser, RexApcPart, RexApcPartKind, RexBootstrapResult,
    RexControl, RexDataStream, RexEndpoint, RexErrorKind, RexEvent, RexSessionInfo,
    RexSessionView, SnapshotBuffer, parseBootstrap, parseChildExitApc, parseResizeApc,
    parseSessionList, parseThemeApc, parseView, rexApcType, rexTerminalSubprotocol,
    rexThreadCleanup;
import sparkles.rex.json : jsonField;

/// What a data worker sends the frame loop.
enum RexChunkKind : ubyte
{
    snapshot,
    vt,
    resize,
    theme,
    exit,
}

/// What the control worker sends the frame loop.
enum RexUpdateKind : ubyte
{
    connected,
    disconnected,
    failed,
    bootstrap,
    sessions,
    view,
    event,
    snapshot,
    vt,
    resize,
    theme,
    exit,
    blockClosed,
}
/// One update from a Rex worker to the frame loop.
struct RexUpdate
{
    RexUpdateKind kind;
    string blockId;
    string message;
    string clientId;
    RexSessionInfo[] sessions;
    RexSessionView view;
    RexEvent event;
    RexBootstrapResult bootstrap;
    RexChunkKind chunkKind;
    ubyte[] bytes;
    ushort cols, rows;
    int cellW, cellH;
    string foreground, background, cursor;
    string[] palette;
    long exitCode;
}

/// What the frame loop asks the control worker to do.
enum RexCmdKind : ubyte
{
    input,
    paste,
    resize,
    own,
    disown,
    focus,
    zoom,
    newTab,
    splitRight,
    splitDown,
    closeBlock,
    closeWindow,
    focusWindow,
    newSession,
    listSessions,
    attachSession,
}

struct RexCommand
{
    RexCmdKind kind;
    string blockId;
    string windowId;
    string sessionId;
    string text;
    ubyte[] bytes;
    ushort cols, rows;
    int cellW, cellH;
    bool zoom;
}

private struct RexDataRetry
{
    MonoTime next;
    int delayMs;
}

/// A pane's input bytes, collected on the loop thread and drained by the
/// control worker. The send hook is `nothrow @nogc`, so the storage is inline.
class RexPaneBridge
{
    RexController ctrl;
    string blockId;
    Mutex lock;
    ubyte[4096] bytes;
    size_t len;
    bool overflow;
    ushort resizeCols, resizeRows;
    int resizeCellW, resizeCellH;
    bool resizePending;

    /// Called from `TerminalView.remoteSend` on the loop thread.
    void send(scope const(ubyte)[] data) nothrow @nogc
    {
        auto g = lock.guard();
        if (ctrl is null || atomicLoad(ctrl.online) == 0)
            return;
        if (len + data.length <= bytes.length)
        {
            bytes[len .. len + data.length] = data[];
            len += data.length;
        }
        else
            overflow = true;
    }

    /// Drains the collected bytes (on the control worker).
    ubyte[] take()
    {
        auto g = lock.guard();
        if (len == 0)
            return null;
        auto out_ = bytes[0 .. len].dup;
        len = 0;
        overflow = false;
        return out_;
    }

    /// Drops input queued before a disconnect (`TRX4`).
    void discard() @system
    {
        auto g = lock.guard();
        len = 0;
        overflow = false;
    }

    /// Called from `TerminalView.remoteResize` on the loop thread.
    void requestResize(ushort cols, ushort rows, int cellW, int cellH) nothrow @nogc
    {
        auto g = lock.guard();
        resizeCols = cols;
        resizeRows = rows;
        resizeCellW = cellW;
        resizeCellH = cellH;
        resizePending = true;
    }

    /// Drains the pending resize (on the control worker).
    bool takeResize(out ushort cols, out ushort rows, out int cellW, out int cellH)
    {
        auto g = lock.guard();
        if (!resizePending)
            return false;
        resizePending = false;
        cols = resizeCols;
        rows = resizeRows;
        cellW = resizeCellW;
        cellH = resizeCellH;
        return true;
    }
}

/// A per-block data connection worker.
class RexDataWorker
{
    private RexController ctrl;
    private string blockId;
    private RexEndpoint endpoint;
    private string ticket;
    private shared int stopFlag;
    private shared int finishedFlag;
    private Thread thread;

    this(RexController ctrl, string blockId, RexEndpoint endpoint, string ticket)
    {
        this.ctrl = ctrl;
        this.blockId = blockId;
        this.endpoint = endpoint;
        this.ticket = ticket;
    }

    void start()
    {
        thread = new Thread(&run);
        thread.isDaemon = true;
        thread.start();
    }

    void requestStop()
    {
        atomicStore(stopFlag, 1);
    }

    bool finished() @system
    {
        return atomicLoad(finishedFlag) != 0;
    }
    private void run()
    {
        RexDataStream ds;
        scope (exit)
        {
            rexThreadCleanup();
            if (ds !is null)
                ds.close();
            atomicStore(finishedFlag, 1);
            if (atomicLoad(stopFlag) == 0)
                ctrl.requestDataRefresh();
        }
        auto opened = RexDataStream.connect(endpoint, ticket, rexTerminalSubprotocol, 8000);
        if (opened.hasError)
        {
            ctrl.push(RexUpdate(RexUpdateKind.failed, blockId, opened.error.toString));
            return;
        }
        ds = opened.value;
        auto snap = new SnapshotBuffer;
        auto apc = new RexApcParser(ds.nonce);
        bool gotSnapshot;

        while (atomicLoad(stopFlag) == 0)
        {
            auto chunk = ds.readChunk();
            if (chunk.hasError)
            {
                if (chunk.error.kind == RexErrorKind.timeout)
                    continue;
                if (atomicLoad(stopFlag) != 0)
                    return;
                const lastError = chunk.error.toString;
                auto resume = ds.disconnect();
                ds = null;
                auto resumed = RexDataStream.resume(endpoint, resume.token, resume.offset,
                    resume.nonce, rexTerminalSubprotocol, 8000);
                if (resumed.hasValue)
                {
                    ds = resumed.value;
                    continue;
                }
                ctrl.push(RexUpdate(RexUpdateKind.failed, blockId,
                    lastError ~ " (resume: " ~ resumed.error.toString ~ ")"));
                return;
            }
            if (!gotSnapshot)
            {
                auto pushed = snap.push(chunk.value);
                if (pushed.hasError)
                {
                    ctrl.push(RexUpdate(RexUpdateKind.failed, blockId, pushed.error.toString));
                    return;
                }
                if (!pushed.value.finished)
                    continue;
                gotSnapshot = true;
                ctrl.push(RexUpdate(RexUpdateKind.snapshot, blockId, bytes: pushed.value.snapshot));
                if (pushed.value.tail.length)
                    feedApcs(apc, pushed.value.tail);
            }
            else
                feedApcs(apc, chunk.value);
        }
    }

    private void feedApcs(RexApcParser apc, const(ubyte)[] bytes)
    {
        auto r = apc.feed(bytes, (RexApcPart part) {
            if (part.kind == RexApcPartKind.output)
            {
                if (part.output.length)
                    ctrl.push(RexUpdate(RexUpdateKind.vt, blockId,
                        bytes: part.output.dup));
                return;
            }
            const type = rexApcType(part.metadata);
            if (type == "resize")
            {
                auto rz = parseResizeApc(part.metadata);
                RexUpdate u;
                u.kind = RexUpdateKind.resize;
                u.blockId = blockId;
                u.cols = rz.cols;
                u.rows = rz.rows;
                u.cellW = rz.cellWidthPx;
                u.cellH = rz.cellHeightPx;
                ctrl.push(u);
            }
            else if (type == "theme")
            {
                auto th = parseThemeApc(part.metadata);
                RexUpdate u;
                u.kind = RexUpdateKind.theme;
                u.blockId = blockId;
                u.foreground = th.foreground;
                u.background = th.background;
                u.cursor = th.cursor;
                u.palette = th.palette;
                ctrl.push(u);
            }
            else if (type == "child_exited")
            {
                RexUpdate u;
                u.kind = RexUpdateKind.exit;
                u.blockId = blockId;
                u.exitCode = parseChildExitApc(part.metadata);
                ctrl.push(u);
            }
        });
        if (r.hasError)
            ctrl.push(RexUpdate(RexUpdateKind.failed, blockId, r.error.toString));
    }
}

/// One host's control and data workers.
class RexController
{
    RexEndpoint endpoint;
    string hostId;
    string label;
    string versionText;
    string preferredSession;
    int timeoutMs = 8000;
    int requestTimeoutMs = 8000;
    bool reconnect = true;
    int retryDelayMs = 3000;
    bool takeControl = true;

    private Thread thread;
    private shared int stopFlag;
    private shared int online;
    private Mutex cmdLock;
    private RexCommand[] commands;
    private Mutex updateLock;
    private RexUpdate[] updates;
    private Mutex bridgeLock;
    private RexPaneBridge[string] bridges;
    private Mutex dataLock;
    private bool dataRefresh;
    private RexDataRetry[string] dataRetries;
    private RexControl control;
    private RexDataWorker[string] dataWorkers;
    private string sessionId;
    private string reconnectToken;
    private RexSessionView view;
    private ulong viewRevision;
    private string clientId;

    this(RexEndpoint endpoint, string hostId, string label = null,
        string versionText = "dev", string preferredSession = null,
        int timeoutMs = 8000, int requestTimeoutMs = 8000, bool reconnect = true,
        int retryDelayMs = 3000, bool takeControl = true)
    {
        this.endpoint = endpoint;
        this.hostId = hostId;
        this.label = label;
        this.versionText = versionText;
        this.preferredSession = preferredSession;
        this.timeoutMs = timeoutMs;
        this.requestTimeoutMs = requestTimeoutMs;
        this.reconnect = reconnect;
        this.retryDelayMs = retryDelayMs;
        this.takeControl = takeControl;
    }

    /// Starts the control worker.
    void start()
    {
        thread = new Thread(&run);
        thread.isDaemon = true;
        thread.start();
    }

    /// Stops the workers and closes the connection.
    void stop()
    {
        atomicStore(stopFlag, 1);
        atomicStore(online, 0);
        clearPendingInput();
        if (thread !is null)
        {
            thread.join(false);
            thread = null;
        }
        stopDataWorkers();
        if (control !is null)
        {
            control.close();
            control = null;
        }
    }

    /// The bridge for `blockId`, created on first use.
    RexPaneBridge bridge(string blockId)
    {
        auto g = bridgeLock.guard();
        if (auto p = blockId in bridges)
            return *p;
        auto b = new RexPaneBridge;
        b.ctrl = this;
        b.blockId = blockId;
        bridges[blockId] = b;
        return b;
    }

    /// Queues raw encoded input from a remote pane while connected.
    void sendInput(string blockId, scope const(ubyte)[] bytes) @system
    {
        auto g = bridgeLock.guard();
        if (atomicLoad(online) == 0)
            return;
        RexPaneBridge b;
        if (auto p = blockId in bridges)
            b = *p;
        else
        {
            b = new RexPaneBridge;
            b.ctrl = this;
            b.blockId = blockId;
            bridges[blockId] = b;
        }
        b.send(bytes);
    }

    /// Queues a paste event for a remote pane while connected.
    void paste(string blockId, scope const(char)[] text) @system
    {
        auto g = cmdLock.guard();
        if (atomicLoad(online) == 0)
            return;
        commands ~= RexCommand(RexCmdKind.paste, blockId, text: text.idup);
    }

    /// Queues a resize request for a remote pane.
    void resize(string blockId, ushort cols, ushort rows, int cellW, int cellH)
    {
        queue(RexCommand(RexCmdKind.resize, blockId, cols: cols, rows: rows,
            cellW: cellW, cellH: cellH));
    }

    /// Queues an ownership take or release.
    void own(string blockId, bool take)
        => queue(RexCommand(take ? RexCmdKind.own : RexCmdKind.disown, blockId));

    /// Queues a focus request.
    void focus(string blockId)
        => queue(RexCommand(RexCmdKind.focus, blockId));

    /// Queues a zoom toggle.
    void zoom(string blockId, bool on)
        => queue(RexCommand(RexCmdKind.zoom, blockId, zoom: on));

    /// Queues a new tab (window) on the server.
    void newTab()
        => queue(RexCommand(RexCmdKind.newTab));

    /// Queues a new split beside `blockId`.
    void split(string blockId, bool horizontal)
        => queue(RexCommand(horizontal ? RexCmdKind.splitRight : RexCmdKind.splitDown, blockId));

    /// Queues closing a block or window.
    void closeBlock(string blockId)
        => queue(RexCommand(RexCmdKind.closeBlock, blockId));
    void closeWindow(string windowId)
        => queue(RexCommand(RexCmdKind.closeWindow, windowId: windowId));
    /// Queues focusing a window (tab).
    void focusWindow(string windowId)
        => queue(RexCommand(RexCmdKind.focusWindow, windowId: windowId));

    /// Queues creating a new session.
    void newSession()
        => queue(RexCommand(RexCmdKind.newSession));
    /// Queues refreshing the server's session list.
    void listSessions()
        => queue(RexCommand(RexCmdKind.listSessions));
    /// Queues attaching to another session.
    void attachSession(string id)
        => queue(RexCommand(RexCmdKind.attachSession, sessionId: id));
    /// Drains the updates collected since the last call.
    RexUpdate[] pollUpdates()
    {
        auto g = updateLock.guard();
        auto out_ = updates;
        updates = null;
        return out_;
    }

    /// The current view, if a session is attached.
    const(RexSessionView)* currentView() const
        => sessionId.length ? &view : null;

    /// The attached session id.
    string attachedSession() const
        => sessionId;

    private void queue(RexCommand cmd)
    {
        auto g = cmdLock.guard();
        commands ~= cmd;
    }

    private void push(RexUpdate u)
    {
        auto g = updateLock.guard();
        updates ~= u;
    }

    /// Marks a finished data worker for a fresh ticket on the control worker.
    private void requestDataRefresh() @system
    {
        auto g = dataLock.guard();
        dataRefresh = true;
    }

    private bool takeDataRefresh() @system
    {
        auto g = dataLock.guard();
        if (!dataRefresh)
            return false;
        dataRefresh = false;
        return true;
    }

    /// Drops queued input and pastes so nothing crosses a disconnect (`TRX4`).
    private void clearPendingInput() @system
    {
        {
            auto g = cmdLock.guard();
            RexCommand[] kept;
            foreach (cmd; commands)
                if (cmd.kind != RexCmdKind.input && cmd.kind != RexCmdKind.paste)
                    kept ~= cmd;
            commands = kept;
        }
        {
            auto g = bridgeLock.guard();
            foreach (ref p; bridges)
                p.discard();
        }
    }

    private void run()
    {
        scope (exit) rexThreadCleanup();
        while (atomicLoad(stopFlag) == 0)
        {
            auto ctl = connectAndBootstrap();
            if (ctl is null)
            {
                if (!reconnect || !sleepUntilRetry())
                    break;
                continue;
            }
            control = ctl;
            control.timeoutMs = requestTimeoutMs;
            atomicStore(online, 1);
            push(RexUpdate(RexUpdateKind.connected));

            while (atomicLoad(stopFlag) == 0)
            {
                if (takeDataRefresh() || dueDataRetry())
                    syncDataWorkers(control);
                processCommands();
                processBridges();
                auto ev = control.pollEvents();
                if (ev.hasError)
                {
                    warning(i"rex: control poll: $(ev.error.toString)");
                    if (ev.error.kind != RexErrorKind.closed && ev.error.kind != RexErrorKind.transport)
                        push(RexUpdate(RexUpdateKind.failed, null, ev.error.toString));
                    break;
                }
                foreach (e; ev.value)
                    handleEvent(e);
                foreach (e; control.takeEvents())
                    handleEvent(e);
            }
            atomicStore(online, 0);
            clearPendingInput();
            stopDataWorkers();
            if (control !is null)
            {
                control.close();
                control = null;
            }
            if (atomicLoad(stopFlag) != 0)
                break;
            push(RexUpdate(RexUpdateKind.disconnected));
            if (!reconnect || !sleepUntilRetry())
                break;
        }
        atomicStore(online, 0);
        clearPendingInput();
        stopDataWorkers();
    }

    private bool sleepUntilRetry()
    {
        int waited;
        while (waited < retryDelayMs && atomicLoad(stopFlag) == 0)
        {
            Thread.sleep(50.msecs);
            waited += 50;
        }
        return atomicLoad(stopFlag) == 0;
    }

    private RexControl connectAndBootstrap()
    {
        auto ctl = RexControl.connect(endpoint, label, versionText, reconnectToken, timeoutMs);
        if (ctl.hasError)
        {
            push(RexUpdate(RexUpdateKind.failed, null, ctl.error.toString));
            return null;
        }
        reconnectToken = ctl.value.reconnectToken;
        JSONValue payload = JSONValue.emptyObject;
        payload["event_scope"] = JSONValue("all");
        if (preferredSession.length)
            payload["preferred_session_id"] = JSONValue(preferredSession);
        auto reply = ctl.value.request("session.bootstrap", payload);
        if (reply.hasError)
        {
            push(RexUpdate(RexUpdateKind.failed, null, reply.error.toString));
            ctl.value.close();
            return null;
        }
        auto boot = parseBootstrap(reply.value.payload);
        if (boot.hasError)
        {
            push(RexUpdate(RexUpdateKind.failed, null, boot.error.toString));
            ctl.value.close();
            return null;
        }
        clientId = boot.value.clientId;
        auto u = RexUpdate(RexUpdateKind.bootstrap);
        u.bootstrap = boot.value;
        u.clientId = boot.value.clientId;
        u.sessions = boot.value.sessions;
        if (boot.value.hasSelected)
        {
            sessionId = boot.value.selected.session.sessionId;
            view = boot.value.selected.view;
            viewRevision = view.revision;
            u.view = view;
        }
        else if (boot.value.attached.length)
        {
            sessionId = boot.value.attached[0].session.sessionId;
            view = boot.value.attached[0].view;
            viewRevision = view.revision;
            u.view = view;
        }
        else if (boot.value.sessions.length)
        {
            sessionId = boot.value.sessions[0].sessionId;
            auto attach = ctl.value.request("session.attach",
                JSONValue(["session_id": sessionId]));
            if (attach.hasValue)
            {
                auto attached = parseAttachView(attach.value.payload);
                if (attached.sessionId.length)
                {
                    view = attached;
                    viewRevision = view.revision;
                    u.view = view;
                }
            }
        }
        if (sessionId.length)
            preferredSession = sessionId;
        push(u);
        syncDataWorkers(ctl.value);
        return ctl.value;
    }

    private RexSessionView parseAttachView(JSONValue payload)
    {
        auto v = jsonField(payload, "view");
        return v.type == JSONType.object ? parseView(v) : RexSessionView.init;
    }

    private void processBridges()
    {
        RexPaneBridge[] list;
        {
            auto g = bridgeLock.guard();
            foreach (ref p; bridges)
                list ~= p;
        }
        foreach (b; list)
        {
            ushort cols, rows;
            int cellW, cellH;
            if (b.takeResize(cols, rows, cellW, cellH))
                queue(RexCommand(RexCmdKind.resize, b.blockId, cols: cols, rows: rows,
                    cellW: cellW, cellH: cellH));
            auto bytes = b.take();
            if (bytes.length == 0)
                continue;
            JSONValue args = JSONValue.emptyObject;
            args["data"] = JSONValue(cast(string) bytes);
            JSONValue payload = JSONValue.emptyObject;
            payload["session_id"] = JSONValue(sessionId);
            payload["block_id"] = JSONValue(b.blockId);
            payload["args"] = args;
            auto r = control.request("com.superlogical.terminal.write", payload);
            if (r.hasError)
                warning(i"rex: write to $(b.blockId) failed: $(r.error.toString)");
        }
    }

    private void processCommands()
    {
        RexCommand[] cmds;
        {
            auto g = cmdLock.guard();
            cmds = commands;
            commands = null;
        }
        foreach (cmd; cmds)
        {
            if (control is null)
                return;
            final switch (cmd.kind)
            {
                case RexCmdKind.input:
                    break;
                case RexCmdKind.paste:
                {
                    JSONValue event = JSONValue.emptyObject;
                    event["type"] = JSONValue("paste");
                    JSONValue ep = JSONValue.emptyObject;
                    ep["text"] = JSONValue(cmd.text);
                    event["payload"] = ep;
                    JSONValue payload = JSONValue.emptyObject;
                    payload["session_id"] = JSONValue(sessionId);
                    payload["block_id"] = JSONValue(cmd.blockId);
                    payload["event"] = event;
                    request("block.event", payload);
                    break;
                }
                case RexCmdKind.resize:
                {
                    JSONValue args = JSONValue.emptyObject;
                    args["columns"] = JSONValue(cast(ulong) cmd.cols);
                    args["rows"] = JSONValue(cast(ulong) cmd.rows);
                    if (cmd.cellW > 0 && cmd.cellH > 0)
                    {
                        args["cell_width_px"] = JSONValue(cast(ulong) cmd.cellW);
                        args["cell_height_px"] = JSONValue(cast(ulong) cmd.cellH);
                    }
                    JSONValue payload = JSONValue.emptyObject;
                    payload["session_id"] = JSONValue(sessionId);
                    payload["block_id"] = JSONValue(cmd.blockId);
                    payload["args"] = args;
                    request("com.superlogical.terminal.resize", payload);
                    break;
                }
                case RexCmdKind.own:
                {
                    JSONValue payload = JSONValue.emptyObject;
                    payload["session_id"] = JSONValue(sessionId);
                    payload["block_ids"] = JSONValue([JSONValue(cmd.blockId)]);
                    payload["mode"] = JSONValue("take");
                    request("session.own_block", payload);
                    refreshView();
                    break;
                }
                case RexCmdKind.disown:
                {
                    JSONValue payload = JSONValue.emptyObject;
                    payload["session_id"] = JSONValue(sessionId);
                    payload["block_ids"] = JSONValue([JSONValue(cmd.blockId)]);
                    request("session.disown_block", payload);
                    refreshView();
                    break;
                }
                case RexCmdKind.focus:
                {
                    JSONValue payload = JSONValue.emptyObject;
                    payload["session_id"] = JSONValue(sessionId);
                    payload["block_id"] = JSONValue(cmd.blockId);
                    request("session.focus_block", payload);
                    break;
                }
                case RexCmdKind.zoom:
                {
                    JSONValue payload = JSONValue.emptyObject;
                    payload["session_id"] = JSONValue(sessionId);
                    payload["block_id"] = JSONValue(cmd.blockId);
                    payload["zoom"] = JSONValue(cmd.zoom);
                    request("session.zoom_block", payload);
                    break;
                }
                case RexCmdKind.newTab:
                {
                    JSONValue block = JSONValue.emptyObject;
                    block["flavor"] = JSONValue("com.superlogical.terminal.shell");
                    JSONValue layout = JSONValue.emptyObject;
                    layout["block"] = block;
                    JSONValue payload = JSONValue.emptyObject;
                    payload["session_id"] = JSONValue(sessionId);
                    payload["layout"] = layout;
                    payload["focus"] = JSONValue(true);
                    request("session.new_window", payload);
                    break;
                }
                case RexCmdKind.splitRight:
                case RexCmdKind.splitDown:
                {
                    JSONValue block = JSONValue.emptyObject;
                    block["flavor"] = JSONValue("com.superlogical.terminal.shell");
                    JSONValue layout = JSONValue.emptyObject;
                    layout["block"] = block;
                    JSONValue payload = JSONValue.emptyObject;
                    payload["session_id"] = JSONValue(sessionId);
                    if (cmd.blockId.length)
                        payload["anchor_id"] = JSONValue(cmd.blockId);
                    payload["direction"] = JSONValue(cmd.kind == RexCmdKind.splitRight
                        ? "horizontal" : "vertical");
                    payload["side"] = JSONValue("after");
                    payload["layout"] = layout;
                    payload["focus"] = JSONValue(true);
                    request("session.new_split", payload);
                    break;
                }
                case RexCmdKind.closeBlock:
                {
                    JSONValue payload = JSONValue.emptyObject;
                    payload["session_id"] = JSONValue(sessionId);
                    payload["block_id"] = JSONValue(cmd.blockId);
                    request("block.close", payload);
                    break;
                }
                case RexCmdKind.closeWindow:
                {
                    JSONValue payload = JSONValue.emptyObject;
                    payload["session_id"] = JSONValue(sessionId);
                    payload["window_id"] = JSONValue(cmd.windowId);
                    request("session.close_window", payload);
                    break;
                }
                case RexCmdKind.focusWindow:
                {
                    JSONValue payload = JSONValue.emptyObject;
                    payload["session_id"] = JSONValue(sessionId);
                    payload["window_id"] = JSONValue(cmd.windowId);
                    request("session.focus_window", payload);
                    break;
                }
                case RexCmdKind.newSession:
                {
                    JSONValue block = JSONValue.emptyObject;
                    block["flavor"] = JSONValue("com.superlogical.terminal.shell");
                    JSONValue layout = JSONValue.emptyObject;
                    layout["block"] = block;
                    JSONValue win = JSONValue.emptyObject;
                    win["layout"] = layout;
                    JSONValue payload = JSONValue.emptyObject;
                    payload["initial_windows"] = JSONValue([win]);
                    auto r = control.request("session.create", payload);
                    if (r.hasValue)
                    {
                        auto newId = jsonField(r.value.payload, "session_id");
                        if (newId.type == JSONType.string)
                        {
                            sessionId = newId.str;
                            preferredSession = sessionId;
                            request("session.attach", JSONValue(["session_id": sessionId]));
                            viewRevision = 0;
                            refreshView();
                            requestSessionList();
                        }
                    }
                    break;
                }
                case RexCmdKind.listSessions:
                {
                    requestSessionList();
                    break;
                }
                case RexCmdKind.attachSession:
                {
                    JSONValue payload = JSONValue.emptyObject;
                    payload["session_id"] = JSONValue(cmd.sessionId);
                    auto r = control.request("session.attach", payload);
                    if (r.hasValue)
                    {
                        auto attached = parseAttachView(r.value.payload);
                        if (attached.sessionId.length)
                        {
                            sessionId = cmd.sessionId;
                            preferredSession = sessionId;
                            view = attached;
                            viewRevision = view.revision;
                            auto u = RexUpdate(RexUpdateKind.view);
                            u.view = view;
                            push(u);
                            syncDataWorkers(control);
                        }
                    }
                    break;
                }
            }
        }
    }

    private void request(string method, JSONValue payload)
    {
        auto r = control.request(method, payload);
        if (r.hasError)
            trace(i"rex: $(method) failed: $(r.error.toString)");
    }

    private void requestSessionList()
    {
        if (control is null)
            return;
        auto r = control.request("session.list", JSONValue.emptyObject);
        if (r.hasError)
            return;
        auto list = parseSessionList(r.value.payload);
        if (list.hasError)
            return;
        auto u = RexUpdate(RexUpdateKind.sessions);
        u.sessions = list.value;
        push(u);
    }

    private void handleEvent(RexEvent e)
    {
        auto u = RexUpdate(RexUpdateKind.event);
        u.event = e;
        push(u);
        if (e.name == "session_view_changed" && e.sessionId == sessionId)
        {
            const rev = jsonULongLocal(e.payload, "revision");
            if (rev > viewRevision)
                refreshView();
        }
        else if (e.name == "block_closed")
        {
            const id = jsonStringLocal(e.payload, "block_id");
            if (id.length)
            {
                stopDataWorker(id);
                push(RexUpdate(RexUpdateKind.blockClosed, id));
            }
        }
        else if (e.name == "session_destroyed")
        {
            const id = jsonStringLocal(e.payload, "session_id");
            if (id == sessionId)
            {
                sessionId = null;
                preferredSession = null;
            }
        }
    }

    private void refreshView()
    {
        if (control is null || sessionId.length == 0)
            return;
        JSONValue payload = JSONValue.emptyObject;
        payload["session_id"] = JSONValue(sessionId);
        auto r = control.request("session.view", payload);
        if (r.hasError)
            return;
        auto v = parseView(r.value.payload);
        if (v.revision <= viewRevision)
            return;
        viewRevision = v.revision;
        view = v;
        auto u = RexUpdate(RexUpdateKind.view);
        u.view = v;
        push(u);
        syncDataWorkers(control);
    }

    private bool dueDataRetry() @system
    {
        if (dataRetries.length == 0)
            return false;
        const now = MonoTime.currTime;
        foreach (ref r; dataRetries)
            if (r.next <= now)
                return true;
        return false;
    }

    private void scheduleDataRetry(string blockId) @system
    {
        const now = MonoTime.currTime;
        int delay = retryDelayMs > 0 ? retryDelayMs : 100;
        if (auto r = blockId in dataRetries)
            delay = r.delayMs;
        int next = delay < 30_000 ? delay * 2 : 30_000;
        if (next > 30_000)
            next = 30_000;
        dataRetries[blockId] = RexDataRetry(now + delay.msecs, next);
    }

    private void syncDataWorkers(RexControl ctl)
    {
        if (view.sessionId.length == 0)
            return;
        bool[string] needed;
        foreach (block; view.blocks())
        {
            if (!block.isTerminal || !block.available || block.blockId.length == 0)
                continue;
            needed[block.blockId] = true;
            if (auto w = block.blockId in dataWorkers)
            {
                if (!(*w).finished())
                    continue;
                dataWorkers.remove(block.blockId);
            }
            if (auto retry = block.blockId in dataRetries)
                if (retry.next > MonoTime.currTime)
                    continue;
            JSONValue payload = JSONValue.emptyObject;
            payload["session_id"] = JSONValue(sessionId);
            payload["block_id"] = JSONValue(block.blockId);
            payload["data_ref_id"] = JSONValue("terminal");
            payload["subprotocol"] = JSONValue(rexTerminalSubprotocol);
            auto r = ctl.request("data.connect", payload);
            if (r.hasError)
            {
                trace(i"rex: data.connect $(block.blockId) failed: $(r.error.toString)");
                scheduleDataRetry(block.blockId);
                continue;
            }
            const ticket = jsonStringLocal(r.value.payload, "ticket");
            if (ticket.length == 0)
            {
                scheduleDataRetry(block.blockId);
                continue;
            }
            auto w = new RexDataWorker(this, block.blockId, endpoint, ticket);
            dataWorkers[block.blockId] = w;
            dataRetries.remove(block.blockId);
            w.start();
        }
        string[] remove;
        foreach (id, w; dataWorkers)
            if (id !in needed)
                remove ~= id;
        foreach (id; remove)
            stopDataWorker(id);
        string[] dropRetries;
        foreach (id, r; dataRetries)
            if (id !in needed)
                dropRetries ~= id;
        foreach (id; dropRetries)
            dataRetries.remove(id);
    }

    private void stopDataWorker(string id)
    {
        if (auto w = id in dataWorkers)
        {
            (*w).requestStop();
            dataWorkers.remove(id);
        }
    }

    private void stopDataWorkers()
    {
        foreach (id, w; dataWorkers)
            w.requestStop();
        dataWorkers = null;
        dataRetries = null;
    }
}

private string jsonStringLocal(JSONValue v, string key)
{
    if (v.type != JSONType.object)
        return null;
    auto p = key in v;
    if (p is null || p.type != JSONType.string)
        return null;
    return p.str;
}

private ulong jsonULongLocal(JSONValue v, string key)
{
    if (v.type != JSONType.object)
        return 0;
    auto p = key in v;
    if (p is null)
        return 0;
    if (p.type == JSONType.uinteger)
        return p.uinteger;
    if (p.type == JSONType.integer && p.integer >= 0)
        return cast(ulong) p.integer;
    return 0;
}

@("rex_host.input.discardedAcrossReconnect")
@system unittest
{
    import core.thread : Thread;
    import core.time : MonoTime, msecs, seconds;
    import std.algorithm.searching : canFind;
    import sparkles.rex.endpoint : RexEndpoint;
    import sparkles.rex.mock_server : MockRexServer;
    import sparkles.input.events : Key, KeyEvent;
    import sparkles.terminal_view.component : TerminalView;

    auto server = new MockRexServer(false);
    scope (exit) server.stop();
    auto ep = RexEndpoint.parse(server.endpoint);
    assert(ep.hasValue);
    auto ctrl = new RexController(ep.value, "host", null, "dev", null,
        1000, 1000, true, 50, false);
    scope (exit) ctrl.stop();
    ctrl.start();

    bool connected, bootstrap;
    for (const deadline = MonoTime.currTime + 3.seconds; MonoTime.currTime < deadline;)
    {
        foreach (u; ctrl.pollUpdates())
        {
            if (u.kind == RexUpdateKind.connected)
                connected = true;
            if (u.kind == RexUpdateKind.bootstrap)
                bootstrap = true;
        }
        if (connected && bootstrap)
            break;
        Thread.sleep(10.msecs);
    }
    assert(connected && bootstrap && server.controlConnectionCount() == 1);

    auto bridge = ctrl.bridge("block:1");
    TerminalView tv;
    tv.opts.remote = true;
    tv.opts.remoteSend = (scope const(ubyte)[] bytes) nothrow @nogc {
        bridge.send(bytes);
    };
    assert(tv.openRemote(10, 3, 8, 16));
    scope (exit) tv.close();

    server.dropControl();
    bool disconnected;
    for (const deadline = MonoTime.currTime + 3.seconds; MonoTime.currTime < deadline;)
    {
        foreach (u; ctrl.pollUpdates())
            if (u.kind == RexUpdateKind.disconnected)
                disconnected = true;
        if (disconnected)
            break;
        Thread.sleep(10.msecs);
    }
    assert(disconnected);

    // Entered while offline: neither must reach the reconnected shell.
    KeyEvent stale;
    stale.key = Key.char_;
    stale.ch = 'q';
    stale.text = "q";
    assert(tv.sendKey(stale));
    ctrl.paste("block:1", "stale-paste");

    bool reconnected;
    for (const deadline = MonoTime.currTime + 3.seconds; MonoTime.currTime < deadline;)
    {
        foreach (u; ctrl.pollUpdates())
            if (u.kind == RexUpdateKind.connected)
                reconnected = true;
        if (reconnected && server.controlConnectionCount() >= 2)
            break;
        Thread.sleep(10.msecs);
    }
    assert(reconnected && server.controlConnectionCount() >= 2);

    KeyEvent fresh;
    fresh.key = Key.char_;
    fresh.ch = 'z';
    fresh.text = "z";
    assert(tv.sendKey(fresh));
    ctrl.paste("block:1", "fresh-paste");
    bool freshBytes, freshPaste;
    for (const deadline = MonoTime.currTime + 3.seconds; MonoTime.currTime < deadline;)
    {
        foreach (r; server.requestRecords())
        {
            if (r.canFind("\"data\":\"z\""))
                freshBytes = true;
            if (r.canFind("fresh-paste"))
                freshPaste = true;
        }
        if (freshBytes && freshPaste)
            break;
        Thread.sleep(10.msecs);
    }
    assert(freshBytes && freshPaste);
    foreach (r; server.requestRecords())
        assert(!r.canFind("\"data\":\"q\"") && !r.canFind("stale-paste"), r);
}

@("rex_host.data.resumesAfterDataDisconnect")
@system unittest
{
    import core.thread : Thread;
    import core.time : MonoTime, msecs, seconds;
    import sparkles.rex.endpoint : RexEndpoint;
    import sparkles.rex.mock_server : MockRexServer;

    auto server = new MockRexServer(true);
    scope (exit) server.stop();
    auto ep = RexEndpoint.parse(server.endpoint);
    assert(ep.hasValue);
    auto ctrl = new RexController(ep.value, "host", null, "dev", null,
        1000, 1000, true, 50, false);
    scope (exit) ctrl.stop();
    ctrl.start();

    bool snapshot;
    for (const deadline = MonoTime.currTime + 3.seconds; MonoTime.currTime < deadline;)
    {
        foreach (u; ctrl.pollUpdates())
            if (u.kind == RexUpdateKind.snapshot && u.blockId == "block:1")
                snapshot = true;
        if (snapshot && server.dataConnectionCount() >= 1)
            break;
        Thread.sleep(10.msecs);
    }
    assert(snapshot && server.dataConnectionCount() >= 1);
    assert(server.controlConnectionCount() == 1);

    server.dropDataConnections();
    bool vt;
    for (const deadline = MonoTime.currTime + 3.seconds; MonoTime.currTime < deadline;)
    {
        foreach (u; ctrl.pollUpdates())
            if (u.kind == RexUpdateKind.vt && u.blockId == "block:1"
                && cast(const(char)[]) u.bytes == "after-resume")
                vt = true;
        if (vt && server.resumeCount() >= 1)
            break;
        Thread.sleep(10.msecs);
    }
    assert(vt && server.resumeCount() >= 1, "the worker resumes the data stream");
    assert(server.dataConnectionCount() >= 2);
    assert(server.controlConnectionCount() == 1, "control stayed healthy");
}

@("rex_host.data.fallsBackToFreshTicketAndSnapshot")
@system unittest
{
    import core.thread : Thread;
    import core.time : MonoTime, msecs, seconds;
    import sparkles.rex.endpoint : RexEndpoint;
    import sparkles.rex.mock_server : MockRexServer;

    auto server = new MockRexServer(true);
    server.resumeAccepted = false;
    scope (exit) server.stop();
    auto ep = RexEndpoint.parse(server.endpoint);
    assert(ep.hasValue);
    auto ctrl = new RexController(ep.value, "host", null, "dev", null,
        1000, 1000, true, 50, false);
    scope (exit) ctrl.stop();
    ctrl.start();

    int snapshots;
    for (const deadline = MonoTime.currTime + 3.seconds; MonoTime.currTime < deadline;)
    {
        foreach (u; ctrl.pollUpdates())
            if (u.kind == RexUpdateKind.snapshot && u.blockId == "block:1")
                snapshots++;
        if (snapshots >= 1 && server.dataConnectionCount() >= 1)
            break;
        Thread.sleep(10.msecs);
    }
    assert(snapshots >= 1);

    server.dataConnectFailures = 1;

    server.dropDataConnections();
    for (const deadline = MonoTime.currTime + 4.seconds; MonoTime.currTime < deadline;)
    {
        foreach (u; ctrl.pollUpdates())
            if (u.kind == RexUpdateKind.snapshot && u.blockId == "block:1")
                snapshots++;
        if (snapshots >= 2 && server.dataConnectionCount() >= 3)
            break;
        Thread.sleep(10.msecs);
    }
    assert(snapshots >= 2, "a fresh snapshot replaced the failed stream");
    assert(server.rejectCount() >= 1 && server.dataConnectionCount() >= 3);
    assert(server.dataConnectCount() >= 3, "the failed replacement ticket retried");
    assert(server.controlConnectionCount() == 1, "control stayed healthy");
    assert(ctrl.currentView() !is null && ctrl.currentView().revision == 1);
}

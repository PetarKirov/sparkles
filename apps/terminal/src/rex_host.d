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
import std.typecons : Nullable;

import sparkles.base.logger : trace, warning;
import sparkles.base.sync.mutex : Mutex;
import sparkles.rex : RexApcKind, RexApcParser, RexApcPart, RexApcPartKind,
    RexBlockClosedPayload, RexBootstrapRequest, RexBootstrapResult, RexControl,
    RexDataConnectReply, RexDataConnectRequest, RexDataStream, RexEndpoint, RexErrorKind,
    RexEvent, RexSessionAttachRequest, RexSessionDestroyedPayload, RexSessionInfo,
    RexSessionView, RexSessionViewChangedPayload, SnapshotBuffer, parseAttach,
    parseBootstrap, rexTerminalSubprotocol, runRexWorker;
import sparkles.rex.json : decodeWire;
import sparkles.wired : WireName, WireOptional, WireSkip;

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
    inputOverflow,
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

private struct RexBlockSpec
{
    string flavor = "com.superlogical.terminal.shell";
}

private struct RexLayoutSpec
{
    RexBlockSpec block;
}

private struct RexWindowSpec
{
    RexLayoutSpec layout;
}

private struct RexPastePayload
{
    string text;
}

private struct RexPasteEvent
{
    string type = "paste";
    RexPastePayload payload;
}

private struct RexBlockEventRequest
{
    @WireName("session_id") string sessionId;
    @WireName("block_id") string blockId;
    RexPasteEvent event;
}

private struct RexTerminalResizeArgs
{
    @WireName("columns") ushort columns;
    @WireName("rows") ushort rows;
    @WireName("cell_width_px") @WireOptional(WireSkip.whenEmpty) Nullable!int cellWidthPx;
    @WireName("cell_height_px") @WireOptional(WireSkip.whenEmpty) Nullable!int cellHeightPx;
}

private struct RexTerminalResizeRequest
{
    @WireName("session_id") string sessionId;
    @WireName("block_id") string blockId;
    RexTerminalResizeArgs args;
}

private struct RexTerminalWriteArgs
{
    string data;
}

private struct RexTerminalWriteRequest
{
    @WireName("session_id") string sessionId;
    @WireName("block_id") string blockId;
    RexTerminalWriteArgs args;
}

private struct RexBlockIdsRequest
{
    @WireName("session_id") string sessionId;
    @WireName("block_ids") string[] blockIds;
    @WireOptional(WireSkip.whenDefault) string mode;
}

private struct RexBlockRequest
{
    @WireName("session_id") string sessionId;
    @WireName("block_id") string blockId;
}

private struct RexZoomRequest
{
    @WireName("session_id") string sessionId;
    @WireName("block_id") string blockId;
    bool zoom;
}

private struct RexNewTabRequest
{
    @WireName("session_id") string sessionId;
    RexLayoutSpec layout;
    bool focus = true;
}

private struct RexNewSplitRequest
{
    @WireName("session_id") string sessionId;
    @WireName("anchor_id") @WireOptional(WireSkip.whenDefault) string anchorId;
    string direction;
    string side = "after";
    RexLayoutSpec layout;
    bool focus = true;
}

private struct RexWindowRequest
{
    @WireName("session_id") string sessionId;
    @WireName("window_id") string windowId;
}

private struct RexNewSessionRequest
{
    @WireName("initial_windows") RexWindowSpec[] initialWindows;
}

private struct RexSessionCreateReply
{
    @WireName("session_id") @WireOptional(WireSkip.whenDefault) string sessionId;
}

/// One ordered piece of remote pane input.
struct RexBridgeInput
{
    bool paste;
    ubyte[] bytes;
    string text;
}

private struct RexBridgePaste
{
    size_t at;
    string text;
}

/// A pane's input bytes and pastes, collected on the loop thread and drained by
/// the control worker. The send hook is `nothrow @nogc`, so byte storage is inline.
class RexPaneBridge
{
    RexController ctrl;
    string blockId;
    Mutex lock;
    ubyte[4096] bytes;
    size_t len;
    bool overflow;
    private RexBridgePaste[32] pastes;
    private size_t pasteCount;
    ushort resizeCols, resizeRows;
    int resizeCellW, resizeCellH;
    bool resizePending;

    /// Called from `TerminalView.remoteSend` on the loop thread.
    void send(scope const(ubyte)[] data) nothrow @nogc
    {
        auto g = lock.guard();
        if (ctrl is null || atomicLoad(ctrl.online) == 0)
            return;
        if (data.length <= bytes.length - len)
        {
            bytes[len .. len + data.length] = data[];
            len += data.length;
        }
        else
            overflow = true;
    }

    /// Records a paste at the current input position, preserving key order.
    void paste(scope const(char)[] text) @system
    {
        auto g = lock.guard();
        if (ctrl is null || atomicLoad(ctrl.online) == 0)
            return;
        if (pasteCount == pastes.length)
        {
            overflow = true;
            return;
        }
        pastes[pasteCount++] = RexBridgePaste(len, text.idup);
    }

    /// Drains the collected input and pastes in arrival order (on the control worker).
    RexBridgeInput[] take(out bool dropped) @system
    {
        auto g = lock.guard();
        dropped = overflow;
        if (overflow)
        {
            // A missing key could change the command sent by a later Enter.
            // Reject the whole unsent batch and tell the frame loop once.
            resetInput();
            return null;
        }
        if (len == 0 && pasteCount == 0)
            return null;
        RexBridgeInput[] out_;
        out_.reserve(pasteCount * 2 + 1);
        size_t from;
        foreach (i; 0 .. pasteCount)
        {
            const at = pastes[i].at;
            if (at > from)
                out_ ~= RexBridgeInput(false, bytes[from .. at].dup, null);
            out_ ~= RexBridgeInput(true, null, pastes[i].text);
            from = at;
        }
        if (from < len)
            out_ ~= RexBridgeInput(false, bytes[from .. len].dup, null);
        resetInput();
        return out_;
    }

    /// Drops input and pastes queued before a disconnect (`TRX4`).
    void discard() @system
    {
        auto g = lock.guard();
        resetInput();
    }

    private void resetInput() @safe pure nothrow @nogc
    {
        len = 0;
        pasteCount = 0;
        overflow = false;
        foreach (ref p; pastes)
            p = RexBridgePaste.init;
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
    private shared int establishedFlag;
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

    bool established() @system
    {
        return atomicLoad(establishedFlag) != 0;
    }
    private void run()
    {
        scope (exit)
        {
            atomicStore(finishedFlag, 1);
            if (atomicLoad(stopFlag) == 0)
                ctrl.requestDataRefresh();
        }
        auto ran = runRexWorker(&receive);
        if (ran.hasError)
            ctrl.push(RexUpdate(RexUpdateKind.failed, blockId, ran.error.toString));
    }

    private void receive() @system
    {
        RexDataStream ds;
        scope (exit) if (ds !is null) ds.close();
        auto opened = RexDataStream.connect(endpoint, ticket, rexTerminalSubprotocol, 8000);
        if (opened.hasError)
        {
            ctrl.push(RexUpdate(RexUpdateKind.failed, blockId, opened.error.toString));
            return;
        }
        ds = opened.value;
        atomicStore(establishedFlag, 1);
        ctrl.requestDataRefresh();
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
            final switch (part.metadata.kind)
            {
                case RexApcKind.unknown:
                    break;
                case RexApcKind.resize:
                {
                    auto rz = part.metadata.resize;
                    RexUpdate u;
                    u.kind = RexUpdateKind.resize;
                    u.blockId = blockId;
                    u.cols = rz.cols;
                    u.rows = rz.rows;
                    u.cellW = rz.cellWidthPx;
                    u.cellH = rz.cellHeightPx;
                    ctrl.push(u);
                    break;
                }
                case RexApcKind.theme:
                {
                    auto th = part.metadata.theme;
                    RexUpdate u;
                    u.kind = RexUpdateKind.theme;
                    u.blockId = blockId;
                    u.foreground = th.foreground;
                    u.background = th.background;
                    u.cursor = th.cursor;
                    u.palette = th.palette;
                    ctrl.push(u);
                    break;
                }
                case RexApcKind.childExited:
                {
                    RexUpdate u;
                    u.kind = RexUpdateKind.exit;
                    u.blockId = blockId;
                    u.exitCode = part.metadata.exitCode;
                    ctrl.push(u);
                    break;
                }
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

    /// Records a paste for a remote pane in the bridge's ordered input queue.
    void paste(string blockId, scope const(char)[] text) @system
    {
        if (atomicLoad(online) == 0)
            return;
        bridge(blockId).paste(text);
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
                if (cmd.kind != RexCmdKind.input)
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
        auto ran = runRexWorker(&runControl);
        if (ran.hasError)
            push(RexUpdate(RexUpdateKind.failed, null, ran.error.toString));
    }

    private void runControl() @system
    {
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
        RexBootstrapRequest args;
        args.eventScope = "all";
        args.preferredSessionId = preferredSession.length ? preferredSession : null;
        auto reply = ctl.value.request("session.bootstrap", args);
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
                RexSessionAttachRequest(sessionId));
            if (attach.hasValue)
            {
                auto attached = parseAttach(attach.value.payload);
                if (attached.hasValue && attached.value.view.sessionId.length)
                {
                    view = attached.value.view;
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
            bool dropped;
            auto inputs = b.take(dropped);
            if (dropped)
                push(RexUpdate(RexUpdateKind.inputOverflow, b.blockId,
                    "Rex input buffer full. Pending keys and pastes were discarded."));
            foreach (item; inputs)
            {
                if (item.paste)
                {
                    RexBlockEventRequest req;
                    req.sessionId = sessionId;
                    req.blockId = b.blockId;
                    req.event.payload.text = item.text;
                    request("block.event", req);
                    continue;
                }
                RexTerminalWriteRequest req;
                req.sessionId = sessionId;
                req.blockId = b.blockId;
                req.args.data = cast(string) item.bytes;
                auto r = control.request("com.superlogical.terminal.write", req);
                if (r.hasError)
                    warning(i"rex: write to $(b.blockId) failed: $(r.error.toString)");
            }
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
                case RexCmdKind.resize:
                {
                    RexTerminalResizeRequest req;
                    req.sessionId = sessionId;
                    req.blockId = cmd.blockId;
                    req.args.columns = cmd.cols;
                    req.args.rows = cmd.rows;
                    if (cmd.cellW > 0 && cmd.cellH > 0)
                    {
                        req.args.cellWidthPx = Nullable!int(cmd.cellW);
                        req.args.cellHeightPx = Nullable!int(cmd.cellH);
                    }
                    request("com.superlogical.terminal.resize", req);
                    break;
                }
                case RexCmdKind.own:
                {
                    RexBlockIdsRequest req;
                    req.sessionId = sessionId;
                    req.blockIds = [cmd.blockId];
                    req.mode = "take";
                    request("session.own_block", req);
                    refreshView();
                    break;
                }
                case RexCmdKind.disown:
                {
                    RexBlockIdsRequest req;
                    req.sessionId = sessionId;
                    req.blockIds = [cmd.blockId];
                    request("session.disown_block", req);
                    refreshView();
                    break;
                }
                case RexCmdKind.focus:
                {
                    RexBlockRequest req;
                    req.sessionId = sessionId;
                    req.blockId = cmd.blockId;
                    request("session.focus_block", req);
                    break;
                }
                case RexCmdKind.zoom:
                {
                    RexZoomRequest req;
                    req.sessionId = sessionId;
                    req.blockId = cmd.blockId;
                    req.zoom = cmd.zoom;
                    request("session.zoom_block", req);
                    break;
                }
                case RexCmdKind.newTab:
                {
                    RexNewTabRequest req;
                    req.sessionId = sessionId;
                    request("session.new_window", req);
                    break;
                }
                case RexCmdKind.splitRight:
                case RexCmdKind.splitDown:
                {
                    RexNewSplitRequest req;
                    req.sessionId = sessionId;
                    req.anchorId = cmd.blockId.length ? cmd.blockId : null;
                    req.direction = cmd.kind == RexCmdKind.splitRight ? "horizontal" : "vertical";
                    request("session.new_split", req);
                    break;
                }
                case RexCmdKind.closeBlock:
                {
                    RexBlockRequest req;
                    req.sessionId = sessionId;
                    req.blockId = cmd.blockId;
                    request("block.close", req);
                    break;
                }
                case RexCmdKind.closeWindow:
                {
                    RexWindowRequest req;
                    req.sessionId = sessionId;
                    req.windowId = cmd.windowId;
                    request("session.close_window", req);
                    break;
                }
                case RexCmdKind.focusWindow:
                {
                    RexWindowRequest req;
                    req.sessionId = sessionId;
                    req.windowId = cmd.windowId;
                    request("session.focus_window", req);
                    break;
                }
                case RexCmdKind.newSession:
                {
                    RexNewSessionRequest req;
                    req.initialWindows = [RexWindowSpec.init];
                    auto r = control.request("session.create", req);
                    if (r.hasValue)
                    {
                        auto reply = decodeWire!RexSessionCreateReply(r.value.payload);
                        if (reply.hasValue && reply.value.sessionId.length)
                        {
                            sessionId = reply.value.sessionId;
                            preferredSession = sessionId;
                            request("session.attach", RexSessionAttachRequest(sessionId));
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
                    auto r = control.request("session.attach", RexSessionAttachRequest(cmd.sessionId));
                    if (r.hasValue)
                    {
                        auto attached = parseAttach(r.value.payload);
                        if (attached.hasValue && attached.value.view.sessionId.length)
                        {
                            sessionId = cmd.sessionId;
                            preferredSession = sessionId;
                            view = attached.value.view;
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

    private void request(Payload)(string method, Payload payload)
    {
        auto r = control.request(method, payload);
        if (r.hasError)
            trace(i"rex: $(method) failed: $(r.error.toString)");
    }

    private void requestSessionList()
    {
        if (control is null)
            return;
        auto list = control.sessionList();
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
            auto p = decodeWire!RexSessionViewChangedPayload(e.payload);
            if (p.hasValue && p.value.revision > viewRevision)
                refreshView();
        }
        else if (e.name == "block_closed")
        {
            auto p = decodeWire!RexBlockClosedPayload(e.payload);
            if (p.hasValue && p.value.blockId.length)
            {
                stopDataWorker(p.value.blockId);
                push(RexUpdate(RexUpdateKind.blockClosed, p.value.blockId));
            }
        }
        else if (e.name == "session_destroyed")
        {
            auto p = decodeWire!RexSessionDestroyedPayload(e.payload);
            if (p.hasValue && p.value.sessionId == sessionId)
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
        auto vr = control.sessionView(sessionId);
        if (vr.hasError)
            return;
        auto v = vr.value;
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
                {
                    if ((*w).established())
                        dataRetries.remove(block.blockId);
                    continue;
                }
                dataWorkers.remove(block.blockId);
                scheduleDataRetry(block.blockId);
            }
            if (auto retry = block.blockId in dataRetries)
                if (retry.next > MonoTime.currTime)
                    continue;
            RexDataConnectRequest req;
            req.sessionId = sessionId;
            req.blockId = block.blockId;
            req.subprotocol = rexTerminalSubprotocol;
            auto r = ctl.request("data.connect", req);
            if (r.hasError)
            {
                trace(i"rex: data.connect $(block.blockId) failed: $(r.error.toString)");
                scheduleDataRetry(block.blockId);
                continue;
            }
            auto reply = decodeWire!RexDataConnectReply(r.value.payload);
            if (reply.hasError || reply.value.ticket.length == 0)
            {
                scheduleDataRetry(block.blockId);
                continue;
            }
            auto w = new RexDataWorker(this, block.blockId, endpoint, reply.value.ticket);
            dataWorkers[block.blockId] = w;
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


@("rex_host.input.overflowRejectsWholeBatchAndReportsOnce")
@system unittest
{
    auto ctrl = new RexController(RexEndpoint.init, "host");
    atomicStore(ctrl.online, 1);
    auto bridge = ctrl.bridge("block:1");
    ubyte[4097] large;
    bridge.send(large[]);
    bridge.send(cast(const(ubyte)[]) "\r");
    ctrl.processBridges();
    ctrl.processBridges();
    auto updates = ctrl.pollUpdates();
    assert(updates.length == 1 && updates[0].kind == RexUpdateKind.inputOverflow);
    foreach (_; 0 .. 33)
        bridge.paste("text");
    ctrl.processBridges();
    updates = ctrl.pollUpdates();
    assert(updates.length == 1 && updates[0].blockId == "block:1");
    bridge.send(cast(const(ubyte)[]) "x");
    bool dropped;
    auto next = bridge.take(dropped);
    assert(!dropped && next.length == 1 && next[0].bytes == [cast(ubyte) 'x']);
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
    ulong writeIndex = ulong.max;
    ulong pasteIndex = ulong.max;
    auto records = server.requestRecords();
    foreach (i, r; records)
    {
        if (writeIndex == ulong.max && r.canFind("\"data\":\"z\""))
            writeIndex = i;
        if (pasteIndex == ulong.max && r.canFind("fresh-paste"))
            pasteIndex = i;
    }
    assert(writeIndex != ulong.max && pasteIndex != ulong.max && writeIndex < pasteIndex,
        "typed input reached the server before the paste");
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

@("rex_host.data.handshakeFailuresBackOffUntilEstablished")
@system unittest
{
    import core.thread : Thread;
    import core.time : MonoTime, msecs, seconds;
    import sparkles.rex.endpoint : RexEndpoint;
    import sparkles.rex.mock_server : MockRexServer;

    auto server = new MockRexServer(true);
    server.dataHandshakeFailures = 2;
    scope (exit) server.stop();
    auto ep = RexEndpoint.parse(server.endpoint);
    assert(ep.hasValue);
    auto ctrl = new RexController(ep.value, "host", null, "dev", null,
        1000, 1000, true, 200, false);
    scope (exit) ctrl.stop();
    ctrl.start();

    for (const deadline = MonoTime.currTime + 3.seconds; MonoTime.currTime < deadline;)
    {
        if (server.dataConnectionCount() >= 1 && server.dataConnectCount() >= 1)
            break;
        Thread.sleep(10.msecs);
    }
    assert(server.dataConnectionCount() >= 1 && server.dataConnectCount() >= 1);
    Thread.sleep(60.msecs);
    assert(server.dataConnectCount() == 1, "a rejected handshake bypassed the retry delay");

    bool snapshot;
    for (const deadline = MonoTime.currTime + 5.seconds; MonoTime.currTime < deadline;)
    {
        foreach (u; ctrl.pollUpdates())
            if (u.kind == RexUpdateKind.snapshot && u.blockId == "block:1")
                snapshot = true;
        if (snapshot && server.dataConnectionCount() >= 3)
            break;
        Thread.sleep(10.msecs);
    }
    assert(snapshot, "a snapshot arrived after the rejected handshakes");
    assert(server.dataConnectCount() >= 3, "each rejected handshake got a fresh ticket");
    assert(server.controlConnectionCount() == 1);
}

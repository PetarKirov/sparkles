/**
The Rex host controller (`TRX`): a task on Rex's event loop speaks the control
protocol for a saved host, reads one data connection per terminal block, and
passes typed updates to the frame loop. The UI never blocks on a socket.
*/
module rex_host;

import core.atomic : atomicLoad, atomicStore;
import core.time : MonoTime, msecs, seconds;
import std.algorithm.iteration : filter;
import std.algorithm.searching : any, canFind;
import std.array : array;
import std.conv : to;
import std.typecons : Nullable;

import sparkles.base.logger : trace, warning;
import sparkles.base.sync : AutoResetEvent, Mutex, WaitStatus;
import sparkles.event_horizon.sched : Sched;
import sparkles.event_horizon.scope_ : checkCancellation, Scope;
import sparkles.rex : RexApcKind, RexApcParser, RexApcPart, RexApcPartKind,
    RexBlockClosedPayload, RexBlockEventPayload, RexBootstrapRequest, RexClient, RexControl, RexCopyPayload,
    RexCopyReadArgs, RexCopyReader, RexCopyReadReply, RexCopySource, RexDataConnectReply,
    RexDataConnectRequest, RexDataStream, RexEndpoint, RexError, RexErrorKind, RexEvent, RexSshDesk,
    RexEventDroppedPayload, RexEventOrder, RexEventScope, RexForegroundPayload, RexLoop, RexProgramStatus,
    RexProgramStatusReply, RexSessionDestroyedPayload,
    RexSessionInfo, RexSessionView, RexSessionViewChangedPayload, RexSessionViewRequest,
    SnapshotBuffer, RexTask, rexTerminalSubprotocol, copyMethod, scopeOf;
import sparkles.rex.loop : inScope;
import sparkles.rex.json : decodeWire;
import sparkles.ui_app.wake : WakeSignal;
import sparkles.wired : WireName, WireOptional, WireSkip;

/// What a data connection sends the frame loop.
enum RexChunkKind : ubyte
{
    snapshot,
    vt,
    resize,
    theme,
    exit,
}

/// What the controller sends the frame loop.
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
    sessionGone, /// the attached session no longer exists; nothing is attached
    notice,      /// a command failed; the connection goes on
    layoutDone,  /// the layout command `serial` was answered; the view may follow
    reports,     /// every status record of the block's programs, and the one that runs
    copied,      /// the whole copied `text` that `serial` asked for
    copyFailed,  /// there is none: `message` says why
}

/// One update for the frame loop.
struct RexUpdate
{
    RexUpdateKind kind;
    string blockId;
    string message;
    string clientId;
    RexSessionInfo[] sessions;
    RexSessionView view;
    RexEvent event;
    string sessionId; // of `sessionGone`
    RexChunkKind chunkKind;
    ubyte[] bytes;
    ushort cols, rows;
    int cellW, cellH;
    string foreground, background, cursor;
    string[] palette;
    long exitCode;
    ulong serial; // of `layoutDone`, `copied` and `copyFailed`
    RexProgramStatus[] statuses; // of `reports`
    string process;              // ditto
    string text; // of `copied`: private, never to be logged
}

/// What the frame loop asks the controller to do.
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
    resizeSplit,
    resizeLayer,
    moveBlock,
    moveWindow,
    floatBlock,
    layerState,
    renameBlock,
    renameWindow,
    readCopy,
    readReports,
}

/// Which side of another block a moved one goes to.
enum RexSide : ubyte
{
    left,
    right,
    above,
    below,
}

/// The longest label that the server takes, in characters.
enum size_t rexMaxLabel = 128;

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
    // Of the layout commands.
    string other; // the second block or window
    string layerId, text, cwd;
    RexSide side;
    double ratio = 0.5;
    double[4] bounds = [0, 0, 1, 1];
    ulong serial;
    // Of `readCopy`.
    RexCopyPayload copy;
    RexCopySource source;

    // Whether `next` makes this command useless: both set the same border or layer.
    bool isReplacedBy(in RexCommand next) const @safe pure nothrow @nogc
        => kind == next.kind && (kind == RexCmdKind.resizeSplit
            ? blockId == next.blockId && other == next.other && side == next.side
            : kind == RexCmdKind.resizeLayer && layerId == next.layerId);
}

/// What a block's programs reported, while it is being read. The events that arrive
/// meanwhile wait, because the answer may include them or not.
private final class RexReportRead
{
    string blockId;
    RexEvent[] behind;

    this(string blockId, RexEvent[] behind = null) @safe pure nothrow
    {
        this.blockId = blockId;
        this.behind = behind;
    }
}

private struct RexDataRetry
{
    MonoTime next;
    int delayMs;
}

private struct RexBlockOptions
{
    @WireOptional(WireSkip.whenEmpty) string[] command;
    @WireOptional(WireSkip.whenEmpty) string cwd;
}

private struct RexBlockSpec
{
    string flavor = "com.superlogical.terminal.shell";
    @WireOptional(WireSkip.whenDefault) RexBlockOptions options;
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

private struct RexPasteRequest
{
    @WireName("session_id") string sessionId;
    @WireName("block_id") string blockId;
    RexPasteEvent event;
}

// Input that is encoded already, as a key that the server only passes on. In contrast
// to `com.superlogical.terminal.write`, whose calls may overtake each other, the server
// executes a connection's `block.event`s in order.
private struct RexKeyPayload
{
    string text;
    string key = "unidentified";
    string mods = "";
    @WireName("consumed_mods") string consumedMods = "";
    @WireName("unshifted_codepoint") uint unshiftedCodepoint;
    bool composing;
    string action = "press";
}

private struct RexKeyEvent
{
    string type = "key";
    RexKeyPayload payload;
}

private struct RexKeyRequest
{
    @WireName("session_id") string sessionId;
    @WireName("block_id") string blockId;
    RexKeyEvent event;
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

private struct RexReadRequest
{
    @WireName("session_id") string sessionId;
    @WireName("block_id") string blockId;
}

private struct RexCopyReadRequest
{
    @WireName("session_id") string sessionId;
    @WireName("block_id") string blockId;
    RexCopyReadArgs args;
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

private struct RexResizePaneRequest
{
    @WireName("session_id") string sessionId;
    string direction;
    @WireName("before_block_id") string beforeBlockId;
    @WireName("after_block_id") string afterBlockId;
    double ratio;
}

private struct RexMoveBlockRequest
{
    @WireName("session_id") string sessionId;
    @WireName("block_id") string blockId;
    @WireName("anchor_block_id") string anchorBlockId;
    string direction;
    string side;
}

private struct RexMoveWindowRequest
{
    @WireName("session_id") string sessionId;
    @WireName("window_id") string windowId;
    @WireName("before_window_id") @WireOptional(WireSkip.whenDefault) string beforeWindowId;
}

private struct RexFloatBlockRequest
{
    @WireName("session_id") string sessionId;
    @WireName("block_id") string blockId;
    double[4] bounds;
}

private struct RexResizeLayerRequest
{
    @WireName("session_id") string sessionId;
    @WireName("layer_id") string layerId;
    double[4] bounds;
}

private struct RexLayerStateRequest
{
    @WireName("session_id") string sessionId;
    @WireName("layer_id") string layerId;
    string state;
    @WireOptional(WireSkip.whenDefault) bool focus;
}

private struct RexBlockLabelRequest
{
    @WireName("session_id") string sessionId;
    @WireName("block_id") string blockId;
    string label;
}

private struct RexWindowLabelRequest
{
    @WireName("session_id") string sessionId;
    @WireName("window_id") string windowId;
    string label;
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

/// A pane's input bytes and pastes, collected on the window's thread and drained on
/// Rex's loop, which each of them wakes. The send hook is `nothrow @nogc`, so byte storage is inline.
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

    /// Called from `TerminalView.remoteSend` on the window's thread.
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
        ctrl.inputReady.set();
    }

    /// Records a paste at the current input position, preserving key order.
    void paste(scope const(char)[] text) @system
    {
        auto g = lock.guard();
        if (ctrl is null || atomicLoad(ctrl.online) == 0)
            return;
        if (pasteCount == pastes.length)
            overflow = true;
        else
            pastes[pasteCount++] = RexBridgePaste(len, text.idup);
        ctrl.inputReady.set();
    }

    /// Drains the collected input and pastes in arrival order (on Rex's loop).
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

    /// Called from `TerminalView.remoteResize` on the window's thread.
    void requestResize(ushort cols, ushort rows, int cellW, int cellH) nothrow @nogc
    {
        auto g = lock.guard();
        resizeCols = cols;
        resizeRows = rows;
        resizeCellW = cellW;
        resizeCellH = cellH;
        resizePending = true;
        if (ctrl !is null)
            ctrl.work.set();
    }

    /// Drains the pending resize (on Rex's loop).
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

/// The fiber that reads one block's data connection.
private final class RexPaneStream
{
    private RexController ctrl;
    private string blockId;
    private string ticket;
    private Scope!Sched* own; // while it runs
    private bool isStopped;
    bool finished;
    bool established;

    this(RexController ctrl, string blockId, string ticket)
    {
        this.ctrl = ctrl;
        this.blockId = blockId;
        this.ticket = ticket;
    }

    /// Ends the stream; on the loop's thread.
    void stop() @system
    {
        isStopped = true;
        if (own !is null)
            own.cancel();
    }

    void run() @system
    {
        scope (exit)
        {
            finished = true;
            if (!isStopped)
                ctrl.requestDataRefresh();
        }
        if (isStopped)
            return;
        inScope(ctrl.client.executor, (ref sc) {
            own = &sc;
            scope (exit)
                own = null;
            receive();
        });
    }

    private void receive() @system
    {
        RexDataStream ds;
        scope (exit) if (ds !is null) ds.close();
        auto opened = RexDataStream.connect(*ctrl.client, ctrl.endpoint, ticket, rexTerminalSubprotocol,
            ctrl.timeoutMs);
        if (opened.hasError)
        {
            if (!ctrl.isCancelled)
                ctrl.push(RexUpdate(RexUpdateKind.failed, blockId, opened.error.toString));
            return;
        }
        ds = opened.value;
        established = true;
        ctrl.requestDataRefresh();
        auto snap = new SnapshotBuffer;
        auto apc = new RexApcParser(ds.nonce);
        bool gotSnapshot;

        for (;;)
        {
            auto chunk = ds.readChunk();
            if (chunk.hasError)
            {
                if (chunk.error.kind == RexErrorKind.cancelled)
                    return;
                const lastError = chunk.error.toString;
                auto resume = ds.disconnect();
                ds = null;
                auto resumed = RexDataStream.resume(*ctrl.client, ctrl.endpoint, resume.token, resume.offset,
                    resume.nonce, rexTerminalSubprotocol, ctrl.timeoutMs);
                if (resumed.hasValue)
                {
                    ds = resumed.value;
                    continue;
                }
                if (!ctrl.isCancelled)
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

/// One host's connections, as a task on Rex's loop.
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

    /// Who is asked what an SSH connection needs to know; set it before `start`.
    RexSshDesk desk;
    private RexTask task;
    private shared int stopFlag;
    private AutoResetEvent work;       // commands, resizes, events, data connections
    private AutoResetEvent inputReady; // keys and pastes
    private shared int online;
    private Mutex cmdLock;
    private RexCommand[] commands;
    private Mutex updateLock;
    private RexUpdate[] updates;
    private WakeSignal updateSignal; // raised after each
    private Mutex bridgeLock;
    private RexPaneBridge[string] bridges;
    // From here on, what belongs to the loop's thread.
    private RexClient* client;
    private Scope!Sched* streamScope;
    private bool dataRefresh;
    private RexDataRetry[string] dataRetries;
    private RexControl control;
    private RexPaneStream[string] dataStreams;
    private string sessionId;
    private string reconnectToken;
    private bool isHopeless; // to try again by itself
    private RexSessionView view;
    private bool[string] viewBlocks; // the ids in `view`
    private RexEventOrder order;
    private MonoTime viewRetry = MonoTime.max; // when a view that did not come is asked for again
    private string clientId;
    private RexReportRead[string] reportReads; // by block
    private RexReportRead[] reportQueue;
    private bool[string] reportsKnown;         // the blocks whose reports were asked for
    private AutoResetEvent reportReady;
    private RexCommand copyAsked; // the newest copy, which alone matters; none if its serial is 0
    private AutoResetEvent copyReady;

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

    /// Starts to connect.
    void start()
    {
        task = RexLoop.common.start(&run,
            (RexError e) { push(RexUpdate(RexUpdateKind.failed, null, e.toString)); });
    }

    /// Ends the connections, which say goodbye after this has returned;
    /// `RexLoop.finish` waits for that.
    void stop()
    {
        atomicStore(stopFlag, 1);
        atomicStore(online, 0);
        clearPendingInput();
        if (task !is null)
            task.cancel();
        task = null;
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

    /// Queues a split below `blockId` that runs a shell command line in the server's `cwd`.
    void splitRunning(string blockId, string command, string cwd)
        => queue(RexCommand(RexCmdKind.splitDown, blockId, text: command, cwd: cwd));

    /// Queues closing a block or window.
    void closeBlock(string blockId)
        => queue(RexCommand(RexCmdKind.closeBlock, blockId));
    void closeWindow(string windowId)
        => queue(RexCommand(RexCmdKind.closeWindow, windowId: windowId));
    /// Queues focusing a window (tab).
    void focusWindow(string windowId)
        => queue(RexCommand(RexCmdKind.focusWindow, windowId: windowId));

    /**
    Queues a change of the layout (`TRX8`). The server decides: its next view shows the
    change, and a refusal is a `notice` with the view as it is. Each returns the number
    that its `layoutDone` update will carry.

    Of several changes of one border or one layer that wait, only the last is sent.
    */
    ulong resizeSplit(string beforeBlock, string afterBlock, bool isVertical, double ratio)
        => layout(RexCommand(RexCmdKind.resizeSplit, beforeBlock, other: afterBlock,
            side: isVertical ? RexSide.below : RexSide.right, ratio: ratio));
    /// ditto
    ulong resizeLayer(string layerId, in double[4] bounds)
        => layout(RexCommand(RexCmdKind.resizeLayer, layerId: layerId, bounds: bounds));
    /// ditto: puts `blockId` beside `anchor`, also from a floating layer.
    ulong moveBlock(string blockId, string anchor, RexSide side)
        => layout(RexCommand(RexCmdKind.moveBlock, blockId, other: anchor, side: side));
    /// ditto: puts a window before another one, or last.
    ulong moveWindow(string windowId, string before)
        => layout(RexCommand(RexCmdKind.moveWindow, windowId: windowId, other: before));
    /// ditto
    ulong floatBlock(string blockId, in double[4] bounds)
        => layout(RexCommand(RexCmdKind.floatBlock, blockId, bounds: bounds));
    /// ditto: shows a minimized layer and focuses it.
    ulong restoreLayer(string layerId)
        => layout(RexCommand(RexCmdKind.layerState, layerId: layerId));
    /// ditto: an empty label gives the server's default back.
    ulong renameBlock(string blockId, string label)
        => layout(RexCommand(RexCmdKind.renameBlock, blockId, text: label));
    /// ditto
    ulong renameWindow(string windowId, string label)
        => layout(RexCommand(RexCmdKind.renameWindow, windowId: windowId, text: label));

    // Without a connection nothing is queued, and the number is 0: by the time there is
    // one, the layout may be another.
    private ulong layout(RexCommand cmd)
    {
        if (!isOnline)
        {
            push(RexUpdate(RexUpdateKind.notice, null, "not connected; the layout stays as it is"));
            return 0;
        }
        cmd.serial = ++lastSerial;
        queue(cmd);
        return cmd.serial;
    }

    private ulong lastSerial; // the frame loop's

    /**
    Queues reading the copied text that `copy` names, which has to be a stored one. It
    comes whole, as `RexUpdateKind.copied`, or `copyFailed` says why not. A newer one, or
    the end of the connection, ends it without either. Returns its serial, and 0 when
    there is no connection.
    */
    ulong readCopy(string blockId, RexCopySource source, RexCopyPayload copy)
    {
        if (!isOnline)
            return 0;
        RexCommand cmd = {RexCmdKind.readCopy, blockId: blockId, serial: ++lastSerial, copy: copy, source: source};
        queue(cmd);
        return cmd.serial;
    }

    /// Queues reading again what the programs of every block report.
    void readReports()
        => queue(RexCommand(RexCmdKind.readReports));

    /// Queues creating a new session.
    void newSession()
        => queue(RexCommand(RexCmdKind.newSession));
    /// Queues refreshing the server's session list.
    void listSessions()
        => queue(RexCommand(RexCmdKind.listSessions));
    /// Queues attaching to another session.
    void attachSession(string id)
        => queue(RexCommand(RexCmdKind.attachSession, sessionId: id));
    /// Whether input is taken: what is typed without a connection is not kept.
    bool isOnline() const nothrow @nogc => atomicLoad(online) != 0;

    /// Raises `signal` after each update from now on.
    void wakes(WakeSignal signal) @system
    {
        auto g = updateLock.guard();
        updateSignal = signal;
    }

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
        {
            auto g = cmdLock.guard();
            commands ~= cmd;
        }
        work.set();
    }

    private void push(RexUpdate u)
    {
        auto g = updateLock.guard();
        updates ~= u;
        if (updateSignal !is null)
            updateSignal.raise();
    }

    // A data connection began or ended.
    private void requestDataRefresh() @system
    {
        dataRefresh = true;
        work.set();
    }

    /// Drops queued input and pastes so nothing crosses a disconnect (`TRX4`).
    private void clearPendingInput() @system
    {
        {
            auto g = cmdLock.guard();
            // A change of the layout was meant for the one that was on screen.
            commands = commands.filter!(c => c.kind != RexCmdKind.input && c.serial == 0).array;
        }
        {
            auto g = bridgeLock.guard();
            foreach (ref p; bridges)
                p.discard();
        }
    }

    // The task on Rex's loop, until it is cancelled or gives up.
    private void run(ref RexClient theClient) @system
    {
        client = &theClient;
        for (;;)
        {
            if (auto ctl = connectAndBootstrap())
            {
                control = ctl;
                control.timeoutMs = requestTimeoutMs;
                atomicStore(online, atomicLoad(stopFlag) ? 0 : 1);
                push(RexUpdate(RexUpdateKind.connected));
                inScope(client.executor, (ref sc) {
                    streamScope = &sc;
                    scope (exit)
                        streamScope = null;
                    dataRefresh = true;
                    copyAsked = RexCommand.init; // one of the last connection is late
                    bool isReady = sc.trySpawn(&sendInput) && sc.trySpawn(&readCopies);
                    // Several, so that a session with many panes does not wait for
                    // a distant server once for each.
                    foreach (_; 0 .. 4)
                        isReady = isReady && sc.trySpawn(&readBlockReports);
                    if (isReady)
                        serve();
                    atomicStore(online, 0);
                    stopDataStreams();
                    sc.cancel();
                });
                clearPendingInput();
                control = null;
                ctl.close();
                if (!isCancelled)
                    push(RexUpdate(RexUpdateKind.disconnected));
            }
            if (isCancelled || !reconnect || isHopeless)
                return;
            AutoResetEvent never;
            cast(void) never.waitUntil(MonoTime.currTime + retryDelayMs.msecs, true);
            if (isCancelled)
                return;
        }
    }

    // Everything but input and data, one after the other, until the connection ends.
    private void serve() @system
    {
        control.activity = &work;
        control.onRefused = (string method, RexError e) { warning(i"rex: $(method) was refused: $(e.toString)"); };
        for (;;)
        {
            if (dataRefresh || nextDataRetry <= MonoTime.currTime)
            {
                dataRefresh = false;
                syncDataStreams();
            }
            processResizes();
            processCommands();
            if (viewRetry <= MonoTime.currTime)
            {
                viewRetry = MonoTime.max;
                refreshView();
            }
            auto events = control.nextEvents(nextDataRetry < viewRetry ? nextDataRetry : viewRetry);
            if (events.hasError)
            {
                const kind = events.error.kind;
                if (kind == RexErrorKind.cancelled)
                    return;
                warning(i"rex: the control connection ended: $(events.error.toString)");
                if (kind != RexErrorKind.closed && kind != RexErrorKind.transport)
                    push(RexUpdate(RexUpdateKind.failed, null, events.error.toString));
                return;
            }
            // Each is checked when it is its turn: what was fetched for one event may
            // include the next ones.
            foreach (e; events.value)
                if (order.admit(e))
                    handleEvent(e);
        }
    }

    // The fiber that sends keys and pastes as soon as they are there. They are
    // `block.event`s, which the server executes in the order of their arrival,
    // so none waits for the answer to the one before (TRX9).
    private void sendInput() @system
    {
        do
        {
            bool isBroken;
            drainBridges((RexPaneBridge b, RexBridgeInput item) {
                // What was typed into a pane of another session has nowhere to go.
                if (isBroken || b.blockId !in viewBlocks)
                    return;
                auto sent = item.paste
                    ? control.post("block.event", RexPasteRequest(sessionId, b.blockId,
                        RexPasteEvent("paste", RexPastePayload(item.text))))
                    : control.post("block.event", RexKeyRequest(sessionId, b.blockId,
                        RexKeyEvent("key", RexKeyPayload(cast(string) item.bytes))));
                if (!sent.hasError)
                    return;
                isBroken = control.hasEnded || isCancelled;
                warning(i"rex: input to $(b.blockId) was lost: $(sent.error.toString)");
            });
            if (isBroken)
                return;
        }
        while (inputReady.waitUntil(MonoTime.max, true) == WaitStatus.ok);
    }

    private bool isCancelled() @system
        => checkCancellation(client.executor).hasError;

    private RexControl connectAndBootstrap()
    {
        auto ctl = RexControl.connect(*client, endpoint, label, versionText, reconnectToken, timeoutMs, desk: desk);
        if (ctl.hasError)
        {
            // The user said no, the host is not the one it should be, or this system has no
            // SSH. Only the user can change that, and is not to be asked over and over.
            isHopeless = ctl.error.kind == RexErrorKind.denied;
            push(RexUpdate(RexUpdateKind.failed, null, ctl.error.toString));
            return null;
        }
        reconnectToken = ctl.value.reconnectToken;
        RexBootstrapRequest args;
        args.eventScope = "all";
        args.preferredSessionId = preferredSession.length ? preferredSession : null;
        auto boot = ctl.value.bootstrap(args);
        if (boot.hasError)
        {
            push(RexUpdate(RexUpdateKind.failed, null, boot.error.toString));
            ctl.value.close();
            return null;
        }
        // Nothing that was known on the last connection holds on this one.
        const before = sessionId;
        forgetSession();
        order.reset();
        order.listed(boot.value.seq);
        const result = &boot.value.value;
        clientId = result.clientId;
        auto u = RexUpdate(RexUpdateKind.bootstrap);
        u.clientId = result.clientId;
        u.sessions = boot.value.value.sessions;
        if (result.attached.length)
            adopt(result.attached[0].session.sessionId, boot.value.value.attached[0].view, boot.value.seq);
        else if (result.sessions.length)
        {
            auto attached = ctl.value.attach(result.sessions[0].sessionId);
            if (attached.hasValue)
                adopt(result.sessions[0].sessionId, attached.value.value.view, attached.value.seq);
            else
                push(RexUpdate(RexUpdateKind.notice, null, attached.error.toString));
        }
        u.view = view;
        push(u);
        if (before.length && sessionId.length == 0)
            push(RexUpdate(RexUpdateKind.sessionGone, sessionId: before));
        else if (before.length && before != sessionId)
            push(RexUpdate(RexUpdateKind.notice, null, "the session no longer exists; this is another one"));
        return ctl.value;
    }

    // Makes `newView` the attached session's. Whether it is news; the caller pushes it.
    private bool adopt(string session, RexSessionView newView, ulong seq) @system
    {
        if (session.length == 0)
            return false;
        if (session != sessionId)
        {
            forgetSession();
            sessionId = preferredSession = session;
        }
        if (!order.viewed(session, seq, newView.revision))
            return false;
        if (newView.sessionId.length == 0)
            newView.sessionId = session;
        view = newView;
        viewBlocks = null;
        foreach (block; view.blocks)
            viewBlocks[block.blockId] = true;
        wantNewReports();
        return true;
    }

    // Asks for the reports of the blocks that came with the view.
    private void wantNewReports() @system
    {
        const before = reportsKnown;
        reportsKnown = null;
        foreach (block; view.blocks)
            if (block.isTerminal && block.available && block.blockId.length)
            {
                reportsKnown[block.blockId] = true;
                if (block.blockId !in before)
                    wantReports(block.blockId);
            }
        foreach (id; reportReads.keys)
            if (id !in reportsKnown)
                reportReads.remove(id);
    }

    private void wantReports(string blockId) @system
    {
        // One that is under way may have missed what this is for.
        auto last = reportReads.get(blockId, null);
        auto read = new RexReportRead(blockId, last !is null ? last.behind : null);
        reportReads[blockId] = read;
        reportQueue ~= read;
        reportReady.set();
    }

    // A fiber that reads the reports of one block after another.
    private void readBlockReports() @system
    {
        do
            while (reportQueue.length)
            {
                auto read = reportQueue[0];
                reportQueue = reportQueue[1 .. $];
                if (reportQueue.length)
                    reportReady.set(); // for the next fiber
                if (reportReads.get(read.blockId, null) !is read)
                    continue;
                auto of = RexReadRequest(sessionId, read.blockId);
                auto status = control.request("com.superlogical.terminal.program_status", of);
                auto process = control.request("com.superlogical.terminal.process", of);
                if (isCancelled || control.hasEnded)
                    return;
                if (reportReads.get(read.blockId, null) !is read)
                    continue;
                reportReads.remove(read.blockId);
                RexUpdate u = {kind: RexUpdateKind.reports, blockId: read.blockId};
                if (!process.hasError)
                {
                    auto runs = decodeWire!RexForegroundPayload(process.value.payload);
                    if (!runs.hasError)
                        u.process = runs.value.foreground.label;
                }
                auto records = status.hasError ? typeof(decodeWire!RexProgramStatusReply(status.value.payload)).init
                    : decodeWire!RexProgramStatusReply(status.value.payload);
                const isRead = !status.hasError && !records.hasError;
                if (isRead)
                {
                    u.statuses = records.value.records;
                    push(u);
                }
                else
                    trace(i"rex: the program status of $(read.blockId) was not read");
                foreach (e; read.behind)
                {
                    const isOfProcess = reportOf(e).name == "process_changed";
                    if (isOfProcess ? process.hasError || e.seq > process.value.seq
                        : !isRead || e.seq > status.value.seq)
                        pushEvent(e);
                }
            }
        while (reportReady.waitUntil(MonoTime.max, true) == WaitStatus.ok);
    }

    // The report that the answer to `readBlockReports` may include, or one without a name.
    private static RexBlockEventPayload reportOf(RexEvent e) @system
    {
        if (e.name != "block_event")
            return RexBlockEventPayload.init;
        auto p = decodeWire!RexBlockEventPayload(e.payload);
        return p.hasValue && p.value.isOfTerminal && reportNames.canFind(p.value.name)
            ? p.value : RexBlockEventPayload.init;
    }

    private static immutable string[] reportNames =
        ["program_status_changed", "program_status_removed", "process_changed"];

    private void pushEvent(RexEvent e) @system
    {
        RexUpdate u = {kind: RexUpdateKind.event, event: e};
        push(u);
    }

    // The fiber that reads copied texts. One at a time: the clipboard holds the newest.
    private void readCopies() @system
    {
        do
            while (copyAsked.serial != 0)
            {
                auto ask = copyAsked;
                copyAsked = RexCommand.init;
                readCopy(ask);
            }
        while (copyReady.waitUntil(MonoTime.max, true) == WaitStatus.ok);
    }

    private void readCopy(RexCommand ask) @system
    {
        // The server does not keep it longer.
        const deadline = MonoTime.currTime + 60.seconds;
        const session = sessionId;
        auto reader = RexCopyReader(ask.copy);
        void give(RexUpdateKind kind, string why, string text = null)
        {
            RexUpdate u = {kind: kind, blockId: ask.blockId, serial: ask.serial, message: why, text: text};
            push(u);
        }

        for (;;)
        {
            auto reply = control.request(copyMethod(ask.source),
                RexCopyReadRequest(session, ask.blockId, reader.next));
            if (isCancelled || control.hasEnded || copyAsked.serial != 0
                || sessionId != session || ask.blockId !in viewBlocks)
                return;
            if (reply.hasError)
                return give(RexUpdateKind.copyFailed, reply.error.message);
            auto part = decodeWire!RexCopyReadReply(reply.value.payload);
            if (part.hasError)
                return give(RexUpdateKind.copyFailed, "the server's answer is not one");
            auto taken = reader.accept(part.value);
            if (taken.hasError)
                return give(RexUpdateKind.copyFailed, taken.error.message);
            if (taken.value)
                return give(RexUpdateKind.copied, null, reader.text);
            if (MonoTime.currTime >= deadline)
                return give(RexUpdateKind.copyFailed, "it took too long");
        }
    }

    private void forgetSession() @system
    {
        if (sessionId.length)
            order.forget(sessionId);
        sessionId = null;
        view = RexSessionView.init;
        viewBlocks = null;
        reportReads = null;
        reportQueue = null;
        reportsKnown = null;
        viewRetry = MonoTime.max;
    }

    // The server destroyed the attached session.
    private void loseSession() @system
    {
        auto u = RexUpdate(RexUpdateKind.sessionGone);
        u.sessionId = sessionId;
        forgetSession();
        preferredSession = null;
        stopDataStreams();
        push(u);
    }

    private RexPaneBridge[] allBridges() @system
    {
        auto g = bridgeLock.guard();
        return bridges.values;
    }

    private void processResizes() @system
    {
        foreach (b; allBridges)
        {
            RexCommand cmd = {kind: RexCmdKind.resize, blockId: b.blockId};
            if (b.takeResize(cmd.cols, cmd.rows, cmd.cellW, cmd.cellH))
                queue(cmd);
        }
    }

    // Hands over what was typed and pasted, in order.
    private void drainBridges(scope void delegate(RexPaneBridge, RexBridgeInput) deliver) @system
    {
        foreach (b; allBridges)
        {
            bool dropped;
            auto inputs = b.take(dropped);
            if (dropped)
                push(RexUpdate(RexUpdateKind.inputOverflow, b.blockId,
                    "Rex input buffer full. Pending keys and pastes were discarded."));
            foreach (item; inputs)
                deliver(b, item);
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
        foreach (i, cmd; cmds)
        {
            if (cmds[i + 1 .. $].any!(next => cmd.isReplacedBy(next)))
                continue;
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
                    // The user's shell finds the program; the line is an argument, not its input.
                    if (cmd.text.length)
                        req.layout.block.options = RexBlockOptions(["/bin/sh", "-c", cmd.text], cmd.cwd);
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
                    auto made = control.request("session.create", req);
                    if (made.hasError)
                    {
                        refused("the session was not made", made.error);
                        break;
                    }
                    auto reply = decodeWire!RexSessionCreateReply(made.value.payload);
                    if (reply.hasError || reply.value.sessionId.length == 0)
                    {
                        refused("the server did not name the new session", reply.hasError ? reply.error : RexError.init);
                        break;
                    }
                    switchTo(reply.value.sessionId);
                    requestSessionList();
                    break;
                }
                case RexCmdKind.listSessions:
                {
                    requestSessionList();
                    break;
                }
                case RexCmdKind.attachSession:
                    switchTo(cmd.sessionId);
                    break;
                case RexCmdKind.resizeSplit:
                    change(cmd, "the border was not moved", "session.resize_pane",
                        RexResizePaneRequest(sessionId, directionOf(cmd.side), cmd.blockId, cmd.other, cmd.ratio));
                    break;
                case RexCmdKind.resizeLayer:
                    change(cmd, "the floating pane was not moved", "session.resize_layer",
                        RexResizeLayerRequest(sessionId, cmd.layerId, cmd.bounds));
                    break;
                case RexCmdKind.moveBlock:
                    change(cmd, "the pane was not moved", "session.move_block",
                        RexMoveBlockRequest(sessionId, cmd.blockId, cmd.other, directionOf(cmd.side),
                            cmd.side == RexSide.left || cmd.side == RexSide.above ? "before" : "after"));
                    break;
                case RexCmdKind.moveWindow:
                    change(cmd, "the tab was not moved", "session.move_window",
                        RexMoveWindowRequest(sessionId, cmd.windowId, cmd.other));
                    break;
                case RexCmdKind.floatBlock:
                    change(cmd, "the pane does not float", "session.float_block",
                        RexFloatBlockRequest(sessionId, cmd.blockId, cmd.bounds));
                    break;
                case RexCmdKind.layerState:
                    change(cmd, "the floating pane is still minimized", "session.set_layer_state",
                        RexLayerStateRequest(sessionId, cmd.layerId, "normal", true));
                    break;
                case RexCmdKind.renameBlock:
                    change(cmd, "the pane was not renamed", "session.set_block_label",
                        RexBlockLabelRequest(sessionId, cmd.blockId, cmd.text));
                    break;
                case RexCmdKind.renameWindow:
                    change(cmd, "the tab was not renamed", "session.set_window_label",
                        RexWindowLabelRequest(sessionId, cmd.windowId, cmd.text));
                    break;
                case RexCmdKind.readCopy:
                    copyAsked = cmd;
                    copyReady.set();
                    break;
                case RexCmdKind.readReports:
                    foreach (id; reportsKnown.keys)
                        wantReports(id);
                    break;
            }
        }
    }

    private static string directionOf(RexSide side) @safe pure nothrow @nogc
        => side == RexSide.left || side == RexSide.right ? "horizontal" : "vertical";

    // A change of the layout. What it changed comes as an event. When the server
    // refuses it, the view that is held shows again what the window showed early.
    private void change(Payload)(in RexCommand cmd, string what, string method, Payload payload) @system
    {
        auto reply = control.request(method, payload);
        RexUpdate done = {kind: RexUpdateKind.layoutDone, serial: cmd.serial};
        push(done);
        if (!reply.hasError)
            return;
        refused(what, reply.error);
        if (sessionId.length)
            pushView();
    }

    private void request(Payload)(string method, Payload payload)
    {
        auto r = control.request(method, payload);
        if (r.hasError)
            trace(i"rex: $(method) failed: $(r.error.toString)");
    }

    private void refused(string what, RexError why) @system
    {
        push(RexUpdate(RexUpdateKind.notice, null, why == RexError.init ? what : what ~ ": " ~ why.toString));
    }

    // Shows another session. The one that is shown stays when that fails.
    private void switchTo(string session) @system
    {
        if (session == sessionId)
            return refreshView();
        auto attached = control.attach(session);
        if (attached.hasError)
            return refused("the session was not opened", attached.error);
        // A client that stays attached would keep the blocks it owns there.
        if (sessionId.length)
            request("session.detach", RexSessionViewRequest(sessionId));
        if (!adopt(session, attached.value.value.view, attached.value.seq))
            return;
        pushView();
    }

    private void pushView() @system
    {
        auto u = RexUpdate(RexUpdateKind.view);
        u.view = view;
        push(u);
        syncDataStreams();
    }

    private void requestSessionList()
    {
        auto list = control.sessionList();
        if (list.hasError)
            return;
        order.listed(list.value.seq);
        auto u = RexUpdate(RexUpdateKind.sessions);
        u.sessions = list.value.value;
        push(u);
        // The list stands for the event that would have told.
        foreach (ref s; u.sessions)
            if (s.sessionId == sessionId)
                return;
        if (sessionId.length)
            loseSession();
    }

    private void handleEvent(RexEvent e)
    {
        const report = reportOf(e);
        if (report.name.length && report.blockId in reportReads)
        {
            reportReads[report.blockId].behind ~= e;
            return;
        }
        pushEvent(e);
        if (e.name == "session_view_changed" && e.sessionId == sessionId)
        {
            auto p = decodeWire!RexSessionViewChangedPayload(e.payload);
            if (p.hasValue && order.needsView(sessionId, p.value.revision))
                refreshView();
        }
        else if (e.name == "event_dropped")
        {
            auto p = decodeWire!RexEventDroppedPayload(e.payload);
            if (!p.hasValue)
                return;
            const what = scopeOf(p.value.eventType);
            if (what == RexEventScope.list || what == RexEventScope.listAndView)
                requestSessionList();
            if (what != RexEventScope.list && p.value.sessionId == sessionId)
                refreshView();
            if (reportNames.canFind(p.value.blockEventName) && p.value.blockId in reportsKnown)
                wantReports(p.value.blockId);
        }
        else if (e.name == "block_closed")
        {
            auto p = decodeWire!RexBlockClosedPayload(e.payload);
            if (p.hasValue && p.value.blockId.length)
            {
                stopDataStream(p.value.blockId);
                push(RexUpdate(RexUpdateKind.blockClosed, p.value.blockId));
            }
        }
        else if (e.name == "session_destroyed")
        {
            auto p = decodeWire!RexSessionDestroyedPayload(e.payload);
            if (p.hasValue && sessionId.length && p.value.sessionId == sessionId)
                loseSession();
        }
    }

    private void refreshView()
    {
        if (sessionId.length == 0)
            return;
        auto now = control.sessionView(sessionId);
        if (now.hasError)
        {
            // The change that it was asked for is still to be shown. A server that
            // refuses knows the session no more and says so in an event.
            if (now.error.kind != RexErrorKind.api && !control.hasEnded)
                viewRetry = MonoTime.currTime + retryDelayMs.msecs;
            warning(i"rex: the view was not read: $(now.error.toString)");
            return;
        }
        viewRetry = MonoTime.max;
        if (adopt(sessionId, now.value.value, now.value.seq))
            pushView();
    }

    // When a block without a stream gets another one. A stream that is there says
    // itself when it ends.
    private MonoTime nextDataRetry() const @safe
    {
        auto next = MonoTime.max;
        foreach (id, ref const r; dataRetries)
            if (r.next < next && id !in dataStreams)
                next = r.next;
        return next;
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

    private void syncDataStreams() @system
    {
        if (view.sessionId.length == 0 || streamScope is null)
            return;
        bool[string] needed;
        foreach (block; view.blocks())
        {
            if (!block.isTerminal || !block.available || block.blockId.length == 0)
                continue;
            needed[block.blockId] = true;
            if (auto w = block.blockId in dataStreams)
            {
                if (!(*w).finished)
                {
                    if ((*w).established)
                        dataRetries.remove(block.blockId);
                    continue;
                }
                dataStreams.remove(block.blockId);
                scheduleDataRetry(block.blockId);
            }
            if (auto retry = block.blockId in dataRetries)
                if (retry.next > MonoTime.currTime)
                    continue;
            RexDataConnectRequest req;
            req.sessionId = sessionId;
            req.blockId = block.blockId;
            req.subprotocol = rexTerminalSubprotocol;
            auto r = control.request("data.connect", req);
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
            auto w = new RexPaneStream(this, block.blockId, reply.value.ticket);
            if (!streamScope.trySpawn(&w.run))
            {
                scheduleDataRetry(block.blockId);
                continue;
            }
            dataStreams[block.blockId] = w;
        }
        string[] remove;
        foreach (id, w; dataStreams)
            if (id !in needed)
                remove ~= id;
        foreach (id; remove)
            stopDataStream(id);
        string[] dropRetries;
        foreach (id, r; dataRetries)
            if (id !in needed)
                dropRetries ~= id;
        foreach (id; dropRetries)
            dataRetries.remove(id);
    }

    private void stopDataStream(string id) @system
    {
        if (auto w = id in dataStreams)
        {
            auto stream = *w;
            dataStreams.remove(id);
            stream.stop();
        }
    }

    private void stopDataStreams() @system
    {
        foreach (w; dataStreams)
            w.stop();
        dataStreams = null;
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
    ctrl.drainBridges((b, item) { assert(false); });
    ctrl.drainBridges((b, item) { assert(false); });
    auto updates = ctrl.pollUpdates();
    assert(updates.length == 1 && updates[0].kind == RexUpdateKind.inputOverflow);
    foreach (_; 0 .. 33)
        bridge.paste("text");
    ctrl.drainBridges((b, item) { assert(false); });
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

    auto server = new MockRexServer(true);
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

    // Nobody is accepted before the input below is entered: the controller tries
    // again soon, and then `connected` could come along with `disconnected`.
    server.holdConnections(true);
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
    server.holdConnections(false);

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
            if (r.canFind("\"text\":\"z\""))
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
        if (writeIndex == ulong.max && r.canFind("\"text\":\"z\""))
            writeIndex = i;
        if (pasteIndex == ulong.max && r.canFind("fresh-paste"))
            pasteIndex = i;
    }
    assert(writeIndex != ulong.max && pasteIndex != ulong.max && writeIndex < pasteIndex,
        "typed input reached the server before the paste");
    foreach (r; server.requestRecords())
        assert(!r.canFind("\"text\":\"q\"") && !r.canFind("stale-paste"), r);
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
    assert(vt && server.resumeCount() >= 1, "the data stream resumes");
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
    // The server's own times, which a busy machine can only move further apart.
    const asked = server.dataConnectTimes();
    assert(asked.length >= 3, "each rejected handshake got a fresh ticket");
    assert(asked[1] - asked[0] >= 200.msecs, "a rejected handshake bypassed the retry delay");
    assert(asked[2] - asked[1] >= 400.msecs, "a second rejection did not double the retry delay");
    assert(server.controlConnectionCount() == 1);
}

version (unittest)
{
    import core.time : Duration;

    import sparkles.rex.mock_server : MockRexServer;

    // Waits until `holds`, which looks at what has come so far.
    private bool comes(scope bool delegate() holds, Duration atMost) @system
    {
        import core.thread : Thread;

        const deadline = MonoTime.currTime + atMost;
        while (!holds())
        {
            if (MonoTime.currTime >= deadline)
                return false;
            Thread.sleep(1.msecs);
        }
        return true;
    }

    private RexController connected(MockRexServer server, RexUpdateKind until = RexUpdateKind.connected) @system
    {
        import core.time : seconds;
        import std.algorithm.searching : canFind;

        auto ctrl = new RexController(RexEndpoint.parse(server.endpoint).value, "host", null, "dev", null,
            5000, 5000, true, 50, false);
        ctrl.start();
        assert(comes(() => ctrl.pollUpdates.canFind!(u => u.kind == until), 5.seconds));
        return ctrl;
    }
}

@("rex_host.input.leavesAtOnceAndWaitsForNoAnswer")
@system unittest
{
    import core.time : seconds;
    import std.algorithm.searching : canFind, count;
    import std.algorithm.sorting : sort;

    auto server = new MockRexServer(true);
    server.withholdInputReplies = true;
    scope (exit) server.stop();
    auto ctrl = connected(server);
    scope (exit) ctrl.stop();

    enum keys = "abcdefghijklmnopqrst";
    Duration[keys.length] took;
    foreach (i; 0 .. keys.length)
    {
        const key = keys[i .. i + 1];
        const typed = MonoTime.currTime;
        ctrl.sendInput("block:1", cast(const(ubyte)[]) key);
        assert(comes(() => server.requestRecords.canFind!(r => r.canFind(`"text":"` ~ key ~ `"`)), 5.seconds));
        took[i] = MonoTime.currTime - typed;
    }
    sort(took[]);
    // A timer of 100 ms, as the workers once had, makes this 50 ms.
    assert(took[$ / 2] < 20.msecs, took[$ / 2].toString);
    assert(server.requestRecords.count!(r => r.canFind("block.event ")) == keys.length);
}

@("rex_host.input.aServerThatStopsReadingDelaysNobodyElse")
@system unittest
{
    import core.time : seconds;
    import std.algorithm.iteration : filter;
    import std.algorithm.searching : canFind;
    import std.array : array, replicate;
    import std.conv : text;

    auto server = new MockRexServer(true), other = new MockRexServer(true);
    scope (exit) { server.stop(); other.stop(); }
    auto ctrl = connected(server, RexUpdateKind.snapshot);
    scope (exit) ctrl.stop();

    // More than the buffers of both systems take.
    enum pastes = 30, size = 512 * 1024;
    server.stallControl(true);
    foreach (i; 0 .. pastes)
        ctrl.paste("block:1", replicate([cast(char)('a' + i % 26)], size));

    server.sendData("still here");
    assert(comes(() => ctrl.pollUpdates.canFind!(u => u.kind == RexUpdateKind.vt
        && cast(const(char)[]) u.bytes == "still here"), 2.seconds), "the pane's own connection went on");
    auto second = connected(other);
    scope (exit) second.stop();
    second.sendInput("block:1", cast(const(ubyte)[]) "k");
    assert(comes(() => other.requestRecords.canFind!(r => r.canFind(`"text":"k"`)), 2.seconds),
        "the other server got its key");

    server.stallControl(false);
    string[] got;
    string[] lost;
    assert(comes({
        foreach (u; ctrl.pollUpdates)
            lost ~= u.message;
        got = server.requestRecords.filter!(r => r.canFind(`"type":"paste"`)).array;
        return got.length == pastes;
    }, 20.seconds), text(got.length, " of ", pastes, " pastes arrived; ", lost));
    foreach (i, r; got)
        assert(r.canFind(replicate([cast(char)('a' + i % 26)], size)), "a paste arrived whole and in order");
    assert(server.controlConnectionCount == 1);
}

// The raylib arm draws a pane only with the fonts that it was opened with.
@("rex_host.openRemote.raylibPanesHaveTheirFonts")
@system unittest
{
    import sparkles.terminal_view.component : TerminalView;

    TerminalView tv;
    static if (__traits(hasMember, TerminalView, "fonts"))
    {
        typeof(*tv.fonts) set;
        assert(tv.openRemote(&set, 10, 3));
        scope (exit) tv.close();
        assert(tv.fonts is &set && tv.s.fontSize == set.size && tv.s.drawsPixels);
    }
}

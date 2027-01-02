/**
The live half of the workspace (`TSS1`, `TSS3`, `TSS6`–`TSS10`, `TSS14`): the
panes behind the ids `workspace.Workspace` holds, driven every frame.

Every live pane is pumped every frame, shown or not, so a background tab's
program keeps running (`TSS7`). A shown pane is sized to its cell rect and
painted at its pixel rect; the pointer is polled by the pane under it (or the
one a drag started in), relative to that pane (`TSS9`). An exited pane follows
`behaviour.onExit` (`TSS1`): it closes, or stays with its exit prompt — Enter
runs the command again, Esc the user's shell, Ctrl+C closes it (`TSS2`,
`TSS3`).

The embedding component (desktop window, Android activity) supplies the pane
area each frame, the options a new pane starts with ($(LREF
WorkspaceHost.paneOptions)), and the keys; it keeps the binding table.
*/
module workspace_host;

import sparkles.base.term_color : RgbColor;
import viewer_link : chromeTheme, DocViewEnv, DocViewPane, PaneKey;
import sparkles.terminal_view.component : ColorOverrides, Scrollback, TerminalView, TerminalViewOptions;
import sparkles.terminal_view.input : ExitBehavior;
import sparkles.terminal_view.pool : TerminalPool;
import sparkles.ui.components.dock : Axis, DockFrames, DockLayout, DividerFrame, PaneId;
import sparkles.ui.geometry : Rect;

import std.datetime.systime : Clock, SysTime;
import std.json : JSONValue;
import core.time : MonoTime;

import std.algorithm.comparison : min;
import std.algorithm.searching : any;

import chrome : ChromeTheme, Layer, paintLayer, place, Place;
import opener : OpenerControl, OpenerHits, pillBand, rail, usesPill;
import pane_chrome : PaneBox, paneBoxes, paneFrame, paneHeader, paneToolbar, ToolAction,
    toolbarKey;
import sparkles.ui.hit_ids : HitBlock, HitKey, HitRegistry;
import page_kit : pageClipboard;
import tab_tree : TreePane, TreeTab;
import global_tree : GlobalNode, GlobalNodeKind, GlobalTree;
import session_picker : SessionEntry, SessionPicker;
import confirmations : ClipboardRead, CloseConfirm, PasteConfirm;
import sparkles.terminal_view.notification_log : NotificationLog, NotificationRoute;
import sparkles.terminal_view.osc_scan : Notification, NotificationProtocol;
import sparkles.terminal_view.program_status : ProgramReport;
import sparkles.terminal_view.protocols : PasteConfirmRequest;
import keymap : KeyCommand, TermCommand;
import settings : ButtonLabels, LinkAction, NotificationsConfig, OnExit, OpenTarget,
    OverlayStyle, PaneChrome, RexActivityConfig, RexCloseConfirm, TabsOpener;
import links : canOpen, LinkConfirm, openUri, schemeOf;
import surfaces : pixelTarget, SurfaceContext, Surfaces;
import sparkles.ui.components.scroll_body : ScrollBody;
import sparkles.input : InputCapabilities, PointerShape;
import sparkles.ui.pointer_affordance : Affordance, PointerShapes, shapeOf;
import sparkles.ui.tokens : TargetCapabilities;
import sparkles.ui.style : Slot;
import workspace : applyRatio, dividerAt, dividerClamp, FloatFrame, FloatLayer, ratioAt, Direction, maxPanesPerTab, maxTabs, PaneSpec,
    Placement, Refusal, restored, saved, SavedWorkspace, Tab, Workspace;
import sparkles.rex : parseRexColor, parseRexPaletteEntry, RexBlockClosedPayload, RexBlockEventPayload, RexColor, RexCopyPayload,
    RexCopySource, RexDesktopNotificationPayload, RexEvent, RexForegroundPayload, RexLayer, RexLayerBlock, RexLayoutNode, RexProgramStatus, RexProgramStatusChangedPayload,
    RexProgramStatusRemovedPayload, RexPwdChangedPayload, RexSessionInfo, RexSessionView,
    RexSplit, RexTitleChangedPayload, RexWindow;
import sparkles.rex.json : decodeWire;
import sparkles.rex.ssh : RexSshAnswer, RexSshDesk, RexSshQuestion;
import rename_prompt : RenamePrompt;
import settings : RexHostConfig;
import ssh_prompts : SshHostKeyPrompt, SshSecretPrompt;
import rex_host : RexController, rexMaxLabel, RexPaneBridge, RexSide, RexUpdate, RexUpdateKind;
import rex_catalog : RexCatalog, RexCatalogSpec, RexCatalogUpdate, RexCatalogUpdateKind;

/// What a divider offers under the pointer (`TSS10`): the shape a desktop
/// pointer takes there.
enum DividerHover : ubyte
{
    none,
    across, /// a divider down the screen: resize left and right
    down, /// a divider across it: resize up and down
    both, /// a junction: resize either way
}

/// What a pane does when its program has exited (`TSS1`).
enum ExitAction : ubyte
{
    close,  /// close the pane
    prompt, /// keep it with the exit prompt
    hold,   /// keep it with a status line and no actions
}

/**
`behaviour.onExit` for one exit. A pane whose program was given explicitly
always prompts, as in zellij; a signal death (status 128 + n) is a failure.
*/
ExitAction exitActionFor(OnExit policy, bool explicitCommand, int status) @safe pure nothrow @nogc
{
    if (explicitCommand && policy != OnExit.hold)
        return ExitAction.prompt;
    final switch (policy)
    {
        case OnExit.promptOnFailure:
            return status == 0 ? ExitAction.close : ExitAction.prompt;
        case OnExit.prompt:
            return ExitAction.prompt;
        case OnExit.close:
            return ExitAction.close;
        case OnExit.hold:
            return ExitAction.hold;
    }
}

/// The direction a resize command moves the focused pane's border (`TSS8`).
private Direction resizeDirection(TermCommand c) @safe pure nothrow @nogc
    => c == TermCommand.resizeLeft ? Direction.left : c == TermCommand.resizeRight
        ? Direction.right : c == TermCommand.resizeUp ? Direction.up : Direction.down;

/// Where `open.target` puts an opened file; `external` never reaches the
/// workspace (the request is declined first) and maps to a tab.
Placement placementFor(OpenTarget t) @safe pure nothrow @nogc
{
    final switch (t)
    {
        case OpenTarget.tab:
        case OpenTarget.external:
            return Placement.tab;
        case OpenTarget.splitRight:
            return Placement.splitRight;
        case OpenTarget.splitDown:
            return Placement.splitDown;
    }
}

/// Read-only session catalog state for one configured Rex host.
struct RexHostCatalog
{
    RexCatalogSpec spec;
    bool connected;
    string error;
    RexSessionInfo[] sessions;
    RexSessionView[string] views;
    string lastSessionId, lastWindowId, lastFocusedBlockId;
    RexCatalog ctl;
}

/// The panes, their model, and the per-frame drive.
struct WorkspaceHost
{
    Workspace ws;
    // As many as there are: the limits of a tab are for the user's own splits, and a Rex
    // server has limits of its own (`TRX8`).
    TerminalPool!() pool;
    /// `behaviour.onExit`.
    OnExit onExit = OnExit.promptOnFailure;
    /// `rex.workspace.closeConfirm` for Rex pane and tab closes.
    RexCloseConfirm rexCloseConfirm = RexCloseConfirm.always;
    /**
    The options a pane starts with: the configuration's (colours, policy,
    scrollback) plus what `spec` runs — its command (null: the user's shell,
    `TSS4`) in its directory. Set by the embedder.
    */
    TerminalViewOptions delegate(in PaneSpec spec, bool shell) @system paneOptions;
    /// The last refusal, for the embedder's toast (`TSS6`); cleared on read.
    string notice;
    /// The chrome's colours (D17) and button labels (`TCF9`); the embedder
    /// keeps them current.
    ChromeTheme theme;
    /// ditto
    ButtonLabels labels;
    /// `ui.overlayStyle`: confirmations anchored or as sheets (`TCF10`).
    OverlayStyle overlayStyle;
    /// What shows over the panes: confirmations, menus, pages and toasts.
    Surfaces surfaces;
    /**
    The application's one hit-id registry (`INP27`, `INP28`): every target
    the window draws — the opener, the toolbars, the exit banners, the
    surfaces, an embedder's own chrome — carries an id it issued. $(LREF
    frame) begins each frame on it; an embedder asks it for blocks of its own.
    */
    HitRegistry hits;
    /// A desktop mouse drives the panes and the chrome, through the host's
    /// events (`notePointer`, `applyWheel`). A touch embedder turns it off
    /// and routes its gestures itself (`tapPane`, the wheel).
    bool mousePointer = true;
    bool pointerLeft;    /// left button held (a left press sets it, a left release clears it)
    // Left-press edges not yet consumed by a frame, with their positions:
    // two presses between frames are two taps at their own positions, not
    // one replayed at wherever the pointer ended up.
    private int[2][8] pressQueue;
    private uint pressQueueCount;
    /// `ui.tabsOpener` and `ui.paneChrome` (`TCF12`, `TCF13`).
    TabsOpener tabsOpener;
    /// ditto
    PaneChrome paneChrome;
    /// A phone held upright: `auto` opens the tree from a pill (`TCF12`). A
    /// touch screen also puts search fields at the bottom (`TSS13`).
    bool phonePortrait;
    /// ditto
    bool touch;
    /// `scrollbar.touchWidth` is `wide`: on a touch screen, every overlay bar
    /// is drawn at its full width (`SCV13`).
    bool wideBars;
    /**
    What the host paints for and how its pointer behaves, as its last frame
    said (`SCV14`): every scroller — the pages', the panes' scrollback —
    adopts them, so a window glides and a phone's bars fade without anything
    here choosing. A host that says nothing is a window's pixels, with hover
    unless `touch`.
    */
    TargetCapabilities target = pixelTarget;
    /// ditto: the host's pointer — without hover under `touch`, which
    /// declares a touch screen whatever pointer the host reports.
    InputCapabilities input() const @safe pure nothrow @nogc
    {
        InputCapabilities c = hostInput;
        c.hover = c.hover && !touch;
        return c;
    }

    // The host's capabilities, read each frame (`SCV14`).
    private void adoptHost(H)(ref H h)
    {
        static if (__traits(compiles, { TargetCapabilities t = h.target; }))
            target = h.target;
        static if (__traits(compiles, { InputCapabilities c = h.capabilities; }))
            hostInput = h.capabilities;
    }

    private InputCapabilities hostInput;

    /// Applies what the Rex connections have sent. They raise the host's signal for
    /// each update, which makes the next pass due (`HST23`); a host whose loop does not
    /// notice that comes around every 50 ms while there is a connection.
    void pollRex(H)(ref H h) @system
    {
        import core.time : msecs;
        import sparkles.ui_app.host : canSignal;

        bool isSignalled;
        static if (canSignal!H)
        {
            auto signal = h.wakeSignal;
            isSignalled = signal.isAttached;
            // Before the queues are emptied: what comes later raises it.
            rexDesk.wakes(&signal.raise);
            if (rex !is null)
                rex.wakes(signal);
            foreach (ref host; rexCatalogs)
                if (host.ctl !is null)
                    host.ctl.wakes(signal);
        }
        static if (__traits(compiles, h.wakeIn(50.msecs)))
            if (!isSignalled && (rex !is null || rexCatalogs.length))
                h.wakeIn(50.msecs);
        rexNotified = 0;
        askForRex();
        if (auto ctl = rex)
            foreach (u; ctl.pollUpdates())
            {
                if (rex !is ctl)
                    break; // an earlier one ended it
                applyRexUpdate(u);
            }
        foreach (ref host; rexCatalogs)
            if (host.ctl !is null)
                foreach (u; host.ctl.pollUpdates())
                    applyCatalogUpdate(host.spec.id, u);
    }

    /// Where Rex's SSH connections ask (`TRX2`). The embedder gives it the platform's
    /// secret store.
    RexSshDesk rexDesk() @safe pure nothrow
    {
        if (theRexDesk is null)
            theRexDesk = new RexSshDesk;
        return theRexDesk;
    }

    private RexSshDesk theRexDesk;
    /// The user approved this SSH key of a host; the embedder saves it as the pin.
    void delegate(string hostId, string fingerprint) onRexHostKey;
    /// The saved hosts that `rex_setup.retireRexHosts` saw last.
    RexHostConfig[] knownRexHosts;

    private static struct RexAsk
    {
        RexSshQuestion question;
        Surface surface; // none for a touch, which is only announced
    }

    private RexAsk[] rexAsks;

    // Shows what SSH connections ask, and takes back what needs no answer any more.
    private void askForRex() @system
    {
        import core.time : seconds;

        RexAsk[] open;
        foreach (ask; rexAsks)
            if (!ask.question.isOver)
                open ~= ask;
            else
                surfaces.remove(ask.surface);
        rexAsks = open;
        foreach (q; rexDesk.take)
        {
            if (q.isOver)
                continue;
            Surface s;
            final switch (q.kind)
            {
                case RexSshQuestion.Kind.hostKey:
                    s = hostKeyPrompt(q);
                    break;
                case RexSshQuestion.Kind.secret:
                    s = new SshSecretPrompt(q);
                    break;
                case RexSshQuestion.Kind.touch:
                    surfaces.toast("Touch your security key to log in to " ~ q.host, 10.seconds);
                    continue;
            }
            surfaces.push(s);
            rexAsks ~= RexAsk(q, s);
        }
    }

    private Surface hostKeyPrompt(RexSshQuestion q) @system
    {
        auto save = onRexHostKey;
        return new SshHostKeyPrompt(q, () {
            if (save !is null)
                save(q.hostId, q.fingerprint);
        });
    }

    /// `viewer.lineNumbers` and `viewer.codeLineNumbers`: a new viewer pane
    /// starts with them; `l` and `c` still toggle them in the pane.
    bool viewerLineNumbers, viewerCodeLineNumbers;
    /// The space between a pane's text and its edges, in pixels: across, and
    /// at the top (`TSS12`). The embedder sets them in dp.
    int padX = 8, padTop = 4;
    /// A divider rule's thickness, in pixels — the same across as down.
    int ruleWidth = 1;
    /// The key that opens the tree, shown beside the pill on the desktop.
    string treeHint;
    /// `links.tap`, `links.longPress` and `links.schemes` (`TPR5`, `TPR6`).
    LinkAction linkTap = LinkAction.confirm;
    /// ditto
    LinkAction linkLongPress = LinkAction.off;
    /// ditto
    string[] linkSchemes;
    /// The focused pane's accent corner, in pixels: its arms and their
    /// thickness. A dense screen sets them from dp (16 and 3); 0 keeps the
    /// cell-sized default (`TSS11`, `ACC4`).
    int cornerPx, cornerThickPx;
    /// Every pane's notifications, in one log (`TPG9`), and the config's
    /// `notifications` section its page groups by (`TPG18`).
    NotificationLog notifications;
    /// ditto
    NotificationsConfig notificationsConfig;
    import activity : ActivityModel, AlertStates, Indicator;
    import settings : ProgramStatusConfig;
    ProgramStatusConfig programStatus;
    import resume : ResumeStore, ResumePlan;
    ResumeStore resumes;
    private bool[PaneId] reviewing;

    private void decideResume(PaneId id, ResumePlan plan, bool launch) @system
    {
        if (!reviewing.remove(id))
            return;
        auto tv = pool.byId(id);
        if (!tv)
            return;
        if (launch)
        {
            if (resumes.prepare(plan, tv.opts))
            {
                restoredCommand.remove(id);
                if (auto owner = workspaceOf(id))
                    cast(void) owner.focusPane(id);
            }
            else
                surfaces.toast("Resume unavailable; using normal restore");
        }
        invalidate();
    }
    ActivityModel activities;
    private MonoTime nextAlert;

    /// What the programs of a Rex server may do here (`TRX9`): `rex.activity`,
    /// `rex.workspace.showActivity` and `rex.terminal.copyOnSelection`.
    RexActivityConfig rexActivity;
    /// ditto
    bool rexShowsActivity = true;
    /// ditto
    bool rexCopiesSelection;
    private bool[PaneId] rexReported;  // the panes whose programs' status is known
    private ulong rexCopySerial;       // the copy that is being read; 0 for none
    private RexCopySource rexCopySource; // ditto
    private size_t rexNotified;        // since the last pass

    /// Lets the next alert through, whenever the last one was.
    version (unittest) void forgetAlertLimit() @safe pure nothrow @nogc
    {
        nextAlert = MonoTime.init;
    }

    /// Applies `programStatus`. What was not taken meanwhile is asked for again.
    void setProgramStatus(in ProgramStatusConfig config) @system
    {
        const isBack = config.enabled && !programStatus.enabled;
        programStatus = config;
        if (!isBack || rex is null)
            return;
        rexReported = null;
        rex.readReports();
    }

    /// Takes over what the panes' records are after a setting changed them.
    void refreshActivities() @system
    {
        foreach (id, tv; pool)
            updateActivity(id, isKnown: true);
    }

    // `isKnown`: the user has seen it, or it is as old as the connection.
    private void updateActivity(PaneId id, bool isKnown = false) @system
    {
        import core.time : seconds;
        import sparkles.terminal_view.notification_log : routeNotification;
        import sparkles.terminal_view.program_status : ProgramState;
        import std.conv : text;

        auto tv = pool.byId(id);
        if (tv is null)
            return;
        const isRemote = tv.opts.remote;
        const states = isRemote
            ? AlertStates(rexActivity.working, rexActivity.blocked, rexActivity.error, rexActivity.done)
            : programStatus.notify ? AlertStates.needingAttention : AlertStates.init;
        const alert = activities.update(id, tv.programStatuses, states);
        if (!isKnown && alert != ProgramState.idle
            && tv.opts.hooks.notify !is null && MonoTime.currTime >= nextAlert)
        {
            nextAlert = MonoTime.currTime + 5.seconds;
            Notification n;
            // Notification titles reach the log. Only Activity gets the message.
            n.appendTitle(text("Pane ", id, " · ", alert));
            n.appendBody("Open Activity for details");
            n.isSilent = isRemote && !rexActivity.sounds;
            tv.opts.hooks.notify(n, routeNotification(tv.opts.policy.notifyWhen,
                tv.opts.visible && tv.seen));
        }
        repaint = true;
    }
    private ulong[PaneId] acknowledged;

    private Indicator indicator(PaneId id) @system
    {
        Indicator i;
        if (auto tv = pool.byId(id))
            foreach (ref r; tv.programStatuses.records)
                i.consider(r, acknowledged.get(id, 0UL));
        return i;
    }

    private string headerTitle(PaneId id) @system =>
        programStatus.showInPaneHeaders ? indicator(id).decorate(paneTitle(id)) : paneTitle(id);

    // This frame's geometry, for `paint` and the hit tests.
    private PaneBox[] boxes;
    private DividerFrame[] dividers; // in cells, beside `dividerRects`
    private Rect[] dividerRects;
    private ptrdiff_t dragging = -1; // the divider being dragged (`TSS10`)
    private int dragPos; // where it would land, in cells along its axis
    // At a junction, the divider across `dragging`'s axis, moved with it.
    private ptrdiff_t draggingCross = -1;
    private int dragCrossPos;
    private PointerShapes shapes;    // the held press's pointer shape (`INP29`)
    private PointerShape shownShape; // the shape last written
    private Rect panesArea;
    private Layer openerLayer;
    private Layer[] paneChromeLayers;
    private Layer[] floatChromeLayers; // one for each floating pane, in the boxes' order
    private Layer toolbarLayer;
    private PaneId revealed; // the pane whose toolbar shows (`reveal`)
    private PaneId toolbarPane; // the pane `toolbarLayer` was placed for
    private int cellW = 1, cellH = 1;

    /// The cell the panes were last laid out with, in pixels.
    int cellWidth() const @safe pure nothrow @nogc => cellW;
    /// ditto
    int cellHeight() const @safe pure nothrow @nogc => cellH;

    /// What every viewer pane shares (`TDV5`): grammars and the loader.
    /// Made on the first viewer, by `makeDocEnv` when the embedder supplies
    /// one (Android's asset reader), else from the environment.
    DocViewEnv* docEnv;
    /// ditto
    DocViewEnv* delegate() @system makeDocEnv;
    /// Where an opened file appears (`open.target`, `TDV2`).
    Placement openPlacement = Placement.tab;
    /// Whether open requests from a pane's program are the app's (`TDV4`,
    /// `TDV15`): off with `open.intercept = false` or `open.target = external`.
    bool openInApp = true;
    /// The credits document the `showCredits` command opens (`TPG15`):
    /// beside the executable on the desktop, `asset:credits/terminal.md` on
    /// Android; empty when the build bundles none.
    string creditsPath;
    /// The chrome's colours, which viewer panes wear (`TDV7`).
    RgbColor viewerFg = RgbColor(0xcd, 0xd6, 0xf4);
    /// ditto
    RgbColor viewerBg = RgbColor(0x1e, 0x1e, 0x2e);

    private DocViewPane*[PaneId] viewers; // the viewer panes, by id

    private bool[PaneId] prompting; // exited panes that keep their prompt
    private bool[PaneId] expanded; // prompts whose status line is open
    private SysTime[PaneId] started, ended; // when each program ran
    private Layer[PaneId] banners; // the exit prompts, placed this frame
    private int[PaneId] bannerScroll; // how far each expanded command is scrolled
    private bool[PaneId] restoredCommand; // explicit commands not yet re-run
    private PaneId pointerOwner; // the pane a drag started in
    private PaneId pointerCapture; // pane a left press started in; drag/release go there until release
    private string shownTitle;
    private bool dirty; // a structural change not yet saved
    private bool repaint = true; // the arrangement changed: every pane redraws
    private Rect lastArea; // the area of the last frame
    private PaneId lastFocused;
    private string pendingClipboard; // an OSC 52 write, set by the next frame
    private bool clipboardPending;
    /// `TRX8`: the controller when a Rex session is shown; null locally.
    RexController rex;
    /// The last server view applied.
    string rexSessionId;
    /// The sessions the server last listed.
    RexSessionInfo[] rexSessions;
    /// Our client id, from the Rex handshake.
    string rexClientId;
    /// The attached session's label.
    string rexSessionLabel;
    /// Blocks whose control was asked for on this connection, and those that the user
    /// released. Neither is taken again by itself: when another client takes control,
    /// it stays there until the user asks (`TRX9`).
    private bool[string] rexTakeAsked, rexDeclinedControl;
    /// Map a Rex block id to its workspace pane.
    PaneId[string] rexPane;
    /// The bridge for each remote pane.
    RexPaneBridge[PaneId] rexBridges;
    /// Whether a Rex session is attached.
    bool rexAttached;
    /// The local workspace kept alive while Rex is visible (`TRX8`).
    Workspace localWorkspace;
    bool hasLocalWorkspace;
    /// Last selected Rex target saved in workspace state.
    string rexRestoreHostId, rexRestoreSessionId;
    string rexRestoreWindowId, rexRestoreFocusedBlockId;
    /// Whether the Rex control connection is up.
    bool rexConnected;
    /// Last Rex connection or bootstrap error, cleared on connect.
    string rexLastError;
    /// A catalog-driven session/window/block switch waits for the next view.
    bool rexRestorePending;
    /// Read-only per-host session catalogs for the global tree.
    RexHostCatalog[] rexCatalogs;

    /// Drops the saved Rex target when `rex.workspace.restoreLast` is off.
    void clearRexRestoreTarget() @safe pure nothrow @nogc
    {
        rexRestoreHostId = null;
        rexRestoreSessionId = null;
        rexRestoreWindowId = null;
        rexRestoreFocusedBlockId = null;
    }

    @disable this(this);

    /// The workspace that owns pane `id`, active or kept local.
    private Workspace* workspaceOf(PaneId id) @safe pure nothrow @nogc return
    {
        if (ws.spec(id) !is null)
            return &ws;
        if (hasLocalWorkspace && localWorkspace.spec(id) !is null)
            return &localWorkspace;
        return null;
    }

    // ── reading ─────────────────────────────────────────────────────────

    /// The focused pane's instance, or null.
    TerminalView* focusedView() @safe pure nothrow @nogc => pool.byId(ws.focused);

    /// Whether the focused pane shows its exit prompt (the `prompt` key scope).
    bool promptOpen() const @safe pure nothrow @nogc
    {
        const f = ws.focused;
        return f != 0 && (f in prompting) !is null && prompting[f];
    }

    /// Whether a structural change happened since the last $(LREF takeDirty).
    bool takeDirty() @safe pure nothrow @nogc
    {
        const d = dirty;
        dirty = false;
        return d;
    }

    // ── panes ───────────────────────────────────────────────────────────

    /// Opens the first tab: `command` (null: the shell) in `cwd`. False when
    /// the pane could not be created.
    bool start(string cwd, string command) @system
    {
        Refusal why;
        const id = ws.newTab(cwd, command, why);
        return id != 0 && create(id);
    }

    /// Re-creates a saved workspace (`TSS14`): fresh shells in each pane's
    /// directory; a pane that ran an explicit command comes back at its exit
    /// prompt instead of running it. False when nothing usable was saved.
    bool restore(SavedWorkspace s, string workspacePath = null) @system
    {
        rexRestoreHostId = s.rexHostId;
        rexRestoreSessionId = s.rexSessionId;
        rexRestoreWindowId = s.rexWindowId;
        rexRestoreFocusedBlockId = s.rexFocusedBlockId;
        auto w = restored(s);
        if (w.empty)
            return false;
        ws = w;
        ResumeStore cleanup;
        foreach (ref spec; ws.panes)
        {
            const previous = spec.resumeKey;
            // A disabled session must never carry an old offer through to
            // the next enabled launch. Use the same ownership checks for
            // deletion and keep the cleanup store separate from capture.
            spec.resumeKey = null;
            if (previous.length && !resumes.directory.length && workspacePath.length)
            {
                if (!cleanup.directory.length)
                    cleanup.open(workspacePath, "discard", null, null);
                cleanup.discard(previous);
            }
            if (spec.command.length)
                restoredCommand[spec.id] = true;
            if (!create(spec.id))
                return false;
            ResumePlan plan;
            if (!spec.isDocument && resumes.take(previous, spec.id, plan))
                offerResume(spec.id, plan);
        }
        return true;
    }

    private void offerResume(PaneId id, ResumePlan plan) @system
    {
        import resume_page : ResumePage;

        reviewing[id] = true;
        if (resumes.trusted(plan))
            return decideResume(id, plan, true);
        auto self = &this;
        surfaces.push(new ResumePage(plan, (bool launch) { self.decideResume(id, plan, launch); }));
    }

    /// The saved form, for restore.
    SavedWorkspace snapshot() @system
    {
        if (hasLocalWorkspace || rexAttached)
        {
            SavedWorkspace out_ = hasLocalWorkspace ? saved(localWorkspace) : SavedWorkspace.init;
            out_.rexHostId = rex !is null ? rex.hostId : rexRestoreHostId;
            out_.rexSessionId = rexSessionId.length ? rexSessionId : rexRestoreSessionId;
            if (auto spec = ws.spec(ws.focused))
            {
                out_.rexWindowId = spec.rexWindowId;
                out_.rexFocusedBlockId = spec.rexBlockId;
            }
            return out_;
        }
        auto out_ = saved(ws);
        out_.rexHostId = rexRestoreHostId;
        out_.rexSessionId = rexRestoreSessionId;
        out_.rexWindowId = rexRestoreWindowId;
        out_.rexFocusedBlockId = rexRestoreFocusedBlockId;
        return out_;
    }
    /// `TRX8`: attaches a Rex controller; its view replaces the workspace while
    /// the local workspace and its panes stay alive.
    void attachRex(RexController ctl) @system
    {
        if (rex is ctl)
            return;
        if (rex !is null)
        {
            rex.stop();
            rexPane = null;
            rexBridges = null;
            rexTakeAsked = null;
            rexDeclinedControl = null;
        }
        rexCopySerial = 0;
        rex = ctl;
        rexAttached = false;
        rexConnected = false;
        rexLastError = null;
        rexRestorePending = false;
        rexSessionId = null;
        rexSessionLabel = null;
        rexClientId = null;
        if (rex !is null)
        {
            rex.desk = rexDesk;
            rex.start();
        }
    }

    /// `TRX8`: detaches the controller and restores the live local workspace.
    void detachRex() @system
    {
        if (rex !is null)
        {
            rex.stop();
            rex = null;
        }
        rexCopySerial = 0;
        rexAttached = false;
        rexConnected = false;
        rexLastError = null;
        rexRestorePending = false;
        rexSessionId = null;
        rexSessionLabel = null;
        rexClientId = null;
        rexTakeAsked = null;
        rexDeclinedControl = null;
        if (hasLocalWorkspace)
        {
            PaneId[] old;
            foreach (p; ws.panes)
                old ~= p.id;
            foreach (id; old)
                closePane(id);
            ws = localWorkspace;
            localWorkspace = Workspace.init;
            hasLocalWorkspace = false;
        }
        rexPane = null;
        rexBridges = null;
        repaint = true;
    }

    private static bool sameCatalogSpec(const ref RexCatalogSpec a,
        const ref RexCatalogSpec b) @safe
    {
        return a.id == b.id && a.label == b.label && a.endpoint == b.endpoint
            && a.versionText == b.versionText && a.timeoutMs == b.timeoutMs
            && a.requestTimeoutMs == b.requestTimeoutMs && a.reconnect == b.reconnect
            && a.retryDelayMs == b.retryDelayMs && a.takeControl == b.takeControl
            && a.isOnDemand == b.isOnDemand;
    }

    /// Synchronizes the read-only per-host session catalogs with `specs`.
    void syncRexCatalogs(RexCatalogSpec[] specs) @system
    {
        RexHostCatalog[] next;
        foreach (spec; specs)
        {
            RexHostCatalog* existing;
            foreach (ref h; rexCatalogs)
                if (h.spec.id == spec.id && sameCatalogSpec(h.spec, spec))
                {
                    existing = &h;
                    break;
                }
            if (existing !is null)
            {
                next ~= *existing;
                continue;
            }
            foreach (ref h; rexCatalogs)
                if (h.spec.id == spec.id && h.ctl !is null)
                    h.ctl.stop();
            RexHostCatalog h;
            h.spec = spec;
            if (rexRestoreHostId == spec.id)
            {
                h.lastSessionId = rexRestoreSessionId;
                h.lastWindowId = rexRestoreWindowId;
                h.lastFocusedBlockId = rexRestoreFocusedBlockId;
            }
            h.ctl = new RexCatalog(spec);
            h.ctl.desk = rexDesk;
            if (!spec.isOnDemand)
                h.ctl.start();
            next ~= h;
        }
        foreach (ref h; rexCatalogs)
        {
            bool kept;
            foreach (ref n; next)
                if (n.ctl is h.ctl)
                {
                    kept = true;
                    break;
                }
            if (!kept && h.ctl !is null)
                h.ctl.stop();
        }
        rexCatalogs = next;
    }

    /// Stops every catalog.
    void stopRexCatalogs() @system
    {
        foreach (ref h; rexCatalogs)
            if (h.ctl !is null)
                h.ctl.stop();
        rexCatalogs = null;
    }

    private RexHostCatalog* catalogFor(string hostId) @system
    {
        foreach (ref h; rexCatalogs)
            if (h.spec.id == hostId)
                return &h;
        return null;
    }

    private void applyCatalogUpdate(string hostId, RexCatalogUpdate u) @system
    {
        import sparkles.base.logger : trace, warning;

        auto host = catalogFor(hostId);
        if (host is null)
            return;
        final switch (u.kind)
        {
            case RexCatalogUpdateKind.connected:
                host.connected = true;
                host.error = null;
                trace(i"rex catalog: connected to $(host.spec.label) ($(host.spec.endpoint.toString))");
                repaint = true;
                break;
            case RexCatalogUpdateKind.disconnected:
                host.connected = false;
                repaint = true;
                break;
            case RexCatalogUpdateKind.failed:
                host.connected = false;
                if (u.message.length)
                    host.error = u.message;
                const where = host.spec.label ~ " (" ~ host.spec.endpoint.toString ~ ")";
                if (rex !is null && rex.hostId == hostId)
                    trace(i"rex catalog: $(where): $(u.message)");
                else
                    warning(i"rex catalog: $(where): $(u.message)");
                repaint = true;
                break;
            case RexCatalogUpdateKind.sessions:
                host.sessions = u.sessions;
                bool[string] live;
                foreach (s; host.sessions)
                    live[s.sessionId] = true;
                auto ids = host.views.keys;
                string[] gone;
                foreach (id; ids)
                    if ((id in live) is null)
                        gone ~= id;
                foreach (id; gone)
                    host.views.remove(id);
                repaint = true;
                break;
            case RexCatalogUpdateKind.view:
                if (u.view.sessionId.length)
                    host.views[u.view.sessionId] = u.view;
                repaint = true;
                break;
        }
    }

    private void updateCatalogTarget() @system
    {
        if (rexRestoreHostId.length == 0)
            return;
        if (auto host = catalogFor(rexRestoreHostId))
        {
            host.lastSessionId = rexRestoreSessionId;
            host.lastWindowId = rexRestoreWindowId;
            host.lastFocusedBlockId = rexRestoreFocusedBlockId;
        }
    }

    /// Focuses a Rex target in the current view when it is already active.
    private void focusRexTarget(string windowId, string blockId) @system
    {
        if (blockId.length)
            if (auto p = blockId in rexPane)
            {
                cast(void) ws.focusPane(*p);
                focusRemoteFocused();
                dirty = true;
                repaint = true;
                return;
            }
        if (windowId.length)
        {
            foreach (i; 0 .. ws.tabs.length)
            {
                const panes = ws.panesOf(i);
                if (panes.length == 0)
                    continue;
                if (auto spec = ws.spec(panes[0]))
                    if (spec.rexWindowId == windowId)
                    {
                        selectTabRex(i);
                        return;
                    }
            }
        }
    }

    /// Switches the active view to a Rex host, session, window or block.
    void attachRexHost(string hostId, string sessionId, string windowId,
        string blockId) @system
    {
        auto host = catalogFor(hostId);
        if (host is null)
        {
            surfaces.toast("no Rex host " ~ hostId);
            return;
        }
        string targetSession = sessionId;
        string targetWindow = windowId;
        string targetBlock = blockId;
        if (targetSession.length == 0 && host.lastSessionId.length)
        {
            targetSession = host.lastSessionId;
            if (targetWindow.length == 0)
                targetWindow = host.lastWindowId;
            if (targetBlock.length == 0)
                targetBlock = host.lastFocusedBlockId;
        }
        if (targetSession.length == 0 && rexRestoreHostId == hostId
            && rexRestoreSessionId.length)
        {
            targetSession = rexRestoreSessionId;
            if (targetWindow.length == 0)
                targetWindow = rexRestoreWindowId;
            if (targetBlock.length == 0)
                targetBlock = rexRestoreFocusedBlockId;
        }

        if (rex !is null && rex.hostId == hostId && rexConnected)
        {
            if (targetSession.length == 0 || targetSession == rexSessionId)
            {
                focusRexTarget(targetWindow, targetBlock);
                return;
            }
            rexRestoreHostId = hostId;
            rexRestoreSessionId = targetSession;
            rexRestoreWindowId = targetWindow;
            rexRestoreFocusedBlockId = targetBlock;
            rexRestorePending = true;
            rex.attachSession(targetSession);
            return;
        }

        if (rex !is null && rex.hostId != hostId && rexAttached)
            detachRex();
        rexRestoreHostId = hostId;
        rexRestoreSessionId = targetSession;
        rexRestoreWindowId = targetWindow;
        rexRestoreFocusedBlockId = targetBlock;
        rexRestorePending = false;
        auto ctl = new RexController(host.spec.endpoint, host.spec.id, host.spec.label,
            host.spec.versionText, targetSession.length ? targetSession : null,
            host.spec.timeoutMs, host.spec.requestTimeoutMs, host.spec.reconnect,
            host.spec.retryDelayMs, host.spec.takeControl);
        attachRex(ctl);
    }

    /// `TRX8`: maps one server window to a tab.
    private void applyRexWindow(ref Workspace next, string hostId, string sessionId,
        const ref RexWindow w, ref PaneId[string] paneByBlock) @system
    {
        const(RexLayerBlock)[] blocks;
        foreach (ref l; w.layers)
            foreach (ref b; l.blocks)
                blocks ~= b;

        void collect(const(RexLayoutNode) node)
        {
            if (node is null)
                return;
            if (node.blockId.length)
            {
                bool found;
                foreach (ref b; blocks)
                    if (b.blockId == node.blockId)
                    {
                        found = true;
                        break;
                    }
                if (!found)
                {
                    RexLayerBlock b;
                    b.blockId = node.blockId;
                    b.label = node.blockId;
                    blocks ~= b;
                }
            }
            if (node.split !is null)
            {
                collect(node.split.before);
                collect(node.split.after);
            }
        }
        foreach (ref l; w.layers)
            collect(l.layout);

        PaneId paneFor(const ref RexLayerBlock block)
        {
            if (auto p = block.blockId in paneByBlock)
                return *p;
            PaneId id;
            if (auto old = block.blockId in rexPane)
            {
                const oldId = *old;
                if (auto oldSpec = ws.spec(oldId))
                    if (oldSpec.remote && oldSpec.rexHostId == hostId
                        && oldSpec.rexSessionId == sessionId && pool.byId(oldId) !is null)
                    {
                        id = oldId;
                        next.panes ~= *oldSpec;
                        if (auto s = next.spec(id))
                        {
                            // A view says nothing of the title that a program set.
                            if (s.rexLabel != block.label)
                                s.titlePin = s.rexLabel = block.label;
                            s.rexHostId = hostId;
                            s.rexSessionId = sessionId;
                            s.rexWindowId = w.windowId;
                            s.rexBlockId = block.blockId;
                            s.rexCreator = block.creatorName;
                            s.rexFlavor = block.flavor;
                            s.rexOwner = block.owner;
                        }
                    }
            }
            if (id == 0)
                id = next.mintRemote(block.label, hostId, sessionId, w.windowId,
                    block.blockId, block.creatorName, block.flavor, block.owner);
            paneByBlock[block.blockId] = id;
            return id;
        }
        foreach (ref b; blocks)
            cast(void) paneFor(b);

        bool[string] placed;

        uint build(ref DockLayout layout, const(RexLayoutNode) node)
        {
            if (node is null)
                return uint.max;
            if (node.split !is null)
            {
                const a = build(layout, node.split.before);
                const b = build(layout, node.split.after);
                if (a == uint.max)
                    return b;
                if (b == uint.max)
                    return a;
                uint[] kids = [cast(uint) a, cast(uint) b];
                const idx = layout.addSplit(node.split.direction == "vertical" ? Axis.y : Axis.x, kids);
                // What the user set and the server has not answered yet stays shown.
                const asked = borderKey(next, layout, a, b) in rexBorders;
                applyRatio(layout, a, b, asked !is null ? asked.ratio : node.split.ratio);
                return idx;
            }
            if (node.blockId.length)
                if (auto p = node.blockId in paneByBlock)
                {
                    placed[node.blockId] = true;
                    return layout.addLeaf(*p);
                }
            return uint.max;
        }

        // The layer's own arrangement, and beside it what the server placed nowhere in it.
        DockLayout arranged(const(RexLayoutNode) node, const(RexLayerBlock)[] own)
        {
            DockLayout layout;
            uint root = build(layout, node);
            foreach (ref b; own)
            {
                if (b.blockId in placed)
                    continue;
                const leaf = layout.addLeaf(paneByBlock[b.blockId]);
                placed[b.blockId] = true;
                if (root == uint.max)
                    root = leaf;
                else
                {
                    uint[] kids = [root, leaf];
                    root = layout.addSplit(Axis.x, kids);
                }
            }
            if (root == uint.max)
                return DockLayout.init;
            layout.root = root;
            return layout;
        }

        DockLayout layout;
        FloatLayer[] floats;
        foreach (i, ref l; w.layers)
        {
            auto own = arranged(l.layout, l.blocks);
            if (!own.nodes.length)
                continue;
            if (l.isTiled && !layout.nodes.length)
            {
                layout = own;
                continue;
            }
            FloatLayer f;
            f.layerId = l.layerId;
            f.minimized = l.state == "minimized";
            f.layout = own;
            if (l.bounds.valid)
            {
                f.x = l.bounds.x;
                f.y = l.bounds.y;
                f.width = l.bounds.w;
                f.height = l.bounds.h;
            }
            if (auto asked = l.layerId in rexLayers)
                asked.applyTo(f);
            floats ~= f;
        }
        if (!layout.nodes.length && !floats.length)
            return;

        PaneId focused = layout.nodes.length ? layout.firstPane(layout.root)
            : floats[0].layout.firstPane(floats[0].layout.root);
        if (w.focusedBlockId.length)
            if (auto p = w.focusedBlockId in paneByBlock)
                focused = *p;
        PaneId zoomed;
        if (w.zoomedBlockId.length)
        {
            if (auto p = w.zoomedBlockId in paneByBlock)
                zoomed = *p;
        }
        else if (w.tiledZoomedBlockId.length)
        {
            if (auto p = w.tiledZoomedBlockId in paneByBlock)
                zoomed = *p;
        }
        auto tab = Tab(w.label, layout, focused, zoomed);
        tab.floats = floats;
        next.tabs ~= tab;
    }

    // A border or a layer that the user moved, shown until the server has answered.
    private struct AskedBorder
    {
        ulong serial;
        double ratio;
    }

    private struct AskedLayer
    {
        ulong serial;
        double[4] bounds;

        void applyTo(ref FloatLayer f) const @safe pure nothrow @nogc
        {
            f.x = bounds[0];
            f.y = bounds[1];
            f.width = bounds[2];
            f.height = bounds[3];
        }
    }

    private AskedBorder[string] rexBorders;
    private AskedLayer[string] rexLayers;

    // The blocks on both sides of a border, which name it to the server as well.
    private static string borderKey(const ref Workspace w, const ref DockLayout layout, uint before, uint after) @safe
    {
        string a, b;
        return borderBlocks(w, layout, before, after, a, b) ? a ~ "|" ~ b : null;
    }

    private static bool borderBlocks(const ref Workspace w, const ref DockLayout layout, uint before, uint after,
        out string a, out string b) @safe
    {
        const x = w.spec(layout.firstPane(before)), y = w.spec(layout.firstPane(after));
        if (x is null || y is null || !x.remote || !y.remote)
            return false;
        a = x.rexBlockId;
        b = y.rexBlockId;
        return a.length && b.length;
    }

    // Shows divider `d` at `pos` and asks the server for it.
    private bool moveRexDivider(in DividerFrame d, int pos) @system
    {
        pos = dividerClamp(d, pos);
        if (pos == dividerAt(d))
            return false;
        auto layout = &ws.tabs[ws.current].layout;
        // The dock leaves the one behind the divider at least a cell, no more is fixed.
        const ratio = ratioAt(d, pos, d.hi + 1);
        string a, b;
        if (!borderBlocks(ws, *layout, d.beforeNode, d.afterNode, a, b))
            return false;
        const serial = rex.resizeSplit(a, b, d.axis == Axis.y, ratio);
        if (serial == 0)
            return false;
        rexBorders[a ~ "|" ~ b] = AskedBorder(serial, ratio);
        ws.setRatio(d.beforeNode, d.afterNode, ratio);
        return true;
    }

    private bool moveDivider(in DividerFrame d, int pos) @system
        => isRexShown ? moveRexDivider(d, pos) : ws.moveDivider(d, pos);

    // Shows a floating layer at `r`, in cells of the panes' area, and asks the server for it.
    // A move keeps the size that it has for the server, whatever cells that is here.
    private bool moveFloat(string layerId, in Rect r, bool resizes) @system
    {
        const cols = panesArea.width / cellW, rows = panesArea.height / cellH;
        if (!isRexShown || cols <= 0 || rows <= 0)
            return false;
        double[4] bounds = [r.x / double(cols), r.y / double(rows), r.width / double(cols), r.height / double(rows)];
        if (!resizes)
            foreach (ref f; ws.tabs[ws.current].floats)
                if (f.layerId == layerId)
                    bounds[2 .. 4] = [f.width, f.height];
        // The sum may be a little more than the whole.
        foreach (i; 0 .. 2)
            if (bounds[i] + bounds[i + 2] > 1)
            {
                if (resizes || bounds[i + 2] > 1)
                    bounds[i + 2] = 1 - bounds[i];
                else
                    bounds[i] = 1 - bounds[i + 2];
            }
        const serial = rex.resizeLayer(layerId, bounds);
        if (serial == 0)
            return false;
        rexLayers[layerId] = AskedLayer(serial, bounds);
        foreach (ref f; ws.tabs[ws.current].floats)
            if (f.layerId == layerId)
                rexLayers[layerId].applyTo(f);
        repaint = dirty = true;
        return true;
    }

    private void layoutAnswered(ulong serial) @safe
    {
        static void forget(T)(ref T[string] asked, ulong serial) @safe
        {
            string[] over;
            foreach (key, ref const a; asked)
                if (a.serial <= serial)
                    over ~= key;
            foreach (key; over)
                asked.remove(key);
        }

        forget(rexBorders, serial);
        forget(rexLayers, serial);
    }

    private bool isRexShown() const @safe pure nothrow @nogc => rexAttached && rex !is null;

    /// Records the focused Rex pane as the target to restore on reconnect.
    private void rememberRexTarget() @system
    {
        if (!rexAttached)
            return;
        rexRestoreHostId = rex !is null ? rex.hostId : rexRestoreHostId;
        if (rexSessionId.length)
            rexRestoreSessionId = rexSessionId;
        if (auto spec = ws.spec(ws.focused))
        {
            rexRestoreWindowId = spec.rexWindowId;
            rexRestoreFocusedBlockId = spec.rexBlockId;
        }
        else
        {
            rexRestoreWindowId = null;
            rexRestoreFocusedBlockId = null;
        }
        updateCatalogTarget();
    }

    /// `TRX8`: maps a server session view onto the workspace, preserving pane
    /// ids for blocks that remain. `restoreTarget` applies the saved target on
    /// connect; ordinary view updates follow the server's active window.
    void applyRexView(const ref RexSessionView view, bool restoreTarget = false) @system
    {
        Workspace next;
        next.lastId = ws.lastId;
        PaneId[string] paneByBlock;
        PaneId[] oldIds;
        foreach (ref p; ws.panes)
            oldIds ~= p.id;
        if (!rexAttached && !hasLocalWorkspace)
        {
            localWorkspace = ws;
            hasLocalWorkspace = true;
        }

        const hostId = rex !is null ? rex.hostId : null;
        const restoring = restoreTarget && rexRestoreSessionId.length
            && view.sessionId == rexRestoreSessionId;
        string wantWindow = restoring ? rexRestoreWindowId : null;
        string wantBlock = restoring ? rexRestoreFocusedBlockId : null;
        size_t current;
        size_t restoreTab;
        bool haveCurrent, haveRestoreTab;
        foreach (i, ref w; view.windows)
        {
            const before = next.tabs.length;
            applyRexWindow(next, hostId, view.sessionId, w, paneByBlock);
            if (next.tabs.length > before)
            {
                if (w.windowId == view.activeWindowId)
                {
                    current = next.tabs.length - 1;
                    haveCurrent = true;
                }
                if (restoring && wantWindow.length && w.windowId == wantWindow)
                {
                    restoreTab = next.tabs.length - 1;
                    haveRestoreTab = true;
                }
            }
        }
        next.current = next.tabs.length ? (haveCurrent ? current : 0) : 0;
        if (restoring)
        {
            if (haveRestoreTab)
                next.current = restoreTab;
            if (wantBlock.length)
                if (auto p = wantBlock in paneByBlock)
                    cast(void) next.focusPane(*p);
        }
        if (rexSessionId != view.sessionId)
        {
            rexTakeAsked = null;
            rexDeclinedControl = null;
        }
        ws = next;
        rexPane = paneByBlock;
        rexSessionId = view.sessionId;
        rexSessionLabel = view.label;
        rexAttached = true;
        rememberRexTarget();
        if (restoring && rex !is null)
        {
            if (auto spec = ws.spec(ws.focused))
                if (spec.remote)
                {
                    string serverWindow = view.activeWindowId;
                    string serverBlock;
                    foreach (ref w; view.windows)
                        if (w.windowId == serverWindow)
                        {
                            serverBlock = w.focusedBlockId;
                            break;
                        }
                    if (spec.rexWindowId.length && spec.rexWindowId != serverWindow)
                        rex.focusWindow(spec.rexWindowId);
                    if (spec.rexBlockId.length && spec.rexBlockId != serverBlock)
                        rex.focus(spec.rexBlockId);
                }
        }
        dirty = true;
        foreach (id; oldIds)
            if (ws.spec(id) is null)
            {
                if (hasLocalWorkspace && localWorkspace.spec(id) !is null)
                    continue;
                closePane(id);
            }
        foreach (ref spec; ws.panes)
            if (pool.byId(spec.id) is null)
                cast(void) create(spec.id);
        if (rex !is null && rex.takeControl)
        {
            foreach (ref spec; ws.panes)
            {
                if (!spec.remote || spec.rexBlockId.length == 0)
                    continue;
                const blockId = spec.rexBlockId;
                if (rexClientId.length && spec.rexOwner == rexClientId)
                {
                    rexTakeAsked[blockId] = true;
                    rexDeclinedControl.remove(blockId);
                    continue;
                }
                if (blockId in rexDeclinedControl || blockId in rexTakeAsked)
                    continue;
                rexTakeAsked[blockId] = true;
                rex.own(blockId, true);
                requestPaneResize(blockId, spec.id);
            }
        }
        repaint = true;
    }

    private TerminalView* paneForBlock(string blockId) @system
    {
        if (auto p = blockId in rexPane)
            return pool.byId(*p);
        return null;
    }

    private void requestPaneResize(string blockId, PaneId pane) @system
    {
        if (rex is null)
            return;
        if (auto tv = pool.byId(pane))
        {
            ushort cols, rows;
            int cw, ch;
            tv.remotePaneGrid(cols, rows, cw, ch);
            if (cols > 0 && rows > 0)
                rex.resize(blockId, cols, rows, cw, ch);
        }
    }

    private static ColorOverrides rexTheme(const ref RexUpdate u) @system
    {
        static bool read(string text, out RgbColor into)
        {
            RexColor color;
            if (!parseRexColor(text, color))
                return false;
            into = RgbColor(color.red, color.green, color.blue);
            return true;
        }

        ColorOverrides c;
        c.hasForeground = read(u.foreground, c.foreground);
        c.hasBackground = read(u.background, c.background);
        c.hasCursor = read(u.cursor, c.cursor);
        foreach (entry; u.palette)
        {
            RexColor color;
            ubyte index;
            if (!parseRexPaletteEntry(entry, index, color) || index >= c.palette.length)
                continue;
            c.palette[index] = RgbColor(color.red, color.green, color.blue);
            c.paletteMask |= cast(ushort)(1 << index);
        }
        return c;
    }

    private void applyRexEvent(RexEvent e) @system
    {
        if (e.name == "block_closed")
        {
            auto p = decodeWire!RexBlockClosedPayload(e.payload);
            const id = p.hasValue ? p.value.blockId : null;
            if (id.length)
                if (auto pane = id in rexPane)
                {
                    const closed = *pane;
                    rexPane.remove(id);
                    closePane(closed);
                }
            return;
        }
        string blockId;
        string name = e.name;
        auto payload = e.payload;
        if (name == "block_event")
        {
            auto be = decodeWire!RexBlockEventPayload(e.payload);
            if (!be.hasValue)
                return;
            blockId = be.value.blockId;
            if (!be.value.isOfTerminal)
                return;
            name = be.value.name;
            payload = be.value.payload;
        }
        else
        {
            auto bp = decodeWire!RexBlockEventPayload(e.payload);
            blockId = bp.hasValue ? bp.value.blockId : null;
        }
        if (blockId.length && (blockId in rexPane) !is null)
            if (auto spec = ws.spec(rexPane[blockId]))
            {
                if (auto tv = pool.byId(spec.id))
                    applyRexReport(*spec, *tv, name, payload);
                repaint = true;
            }
    }

    // What a program of a remote pane reports. Its texts are as untrusted as those that
    // a local program writes, and go the same ways.
    private void applyRexReport(ref PaneSpec spec, ref TerminalView tv, string name, JSONValue payload) @system
    {
        import sparkles.base.logger : trace, warning;
        import sparkles.terminal_view.osc_scan : isOscText, maxTitleBytes, sanitizeTitle;
        import sparkles.terminal_view.protocols : maxPendingNotifications;

        const id = spec.id;
        switch (name)
        {
            case "title_changed":
            {
                auto t = decodeWire!RexTitleChangedPayload(payload);
                if (!t.hasValue)
                    return;
                char[maxTitleBytes] title;
                const n = sanitizeTitle(t.value.title, title);
                spec.titlePin = n ? title[0 .. n].idup : spec.rexLabel;
                return;
            }
            case "pwd_changed":
            {
                auto p = decodeWire!RexPwdChangedPayload(payload);
                const directory = p.hasValue ? p.value.directory : null;
                if (directory.length && isOscText(directory))
                    spec.cwd = tv.remoteDirectory = directory;
                return;
            }
            case "process_changed":
            {
                auto p = decodeWire!RexForegroundPayload(payload);
                if (p.hasValue)
                    tv.remoteProcess = plainName(p.value.foreground.label);
                return;
            }
            case "program_status_changed":
            {
                auto p = decodeWire!RexProgramStatusChangedPayload(payload);
                if (!p.hasValue)
                    return;
                auto record = p.value.record;
                record.id = p.value.id;
                tv.takeRemoteStatus(programReport(record));
                return updateActivity(id);
            }
            case "program_status_removed":
            {
                auto p = decodeWire!RexProgramStatusRemovedPayload(payload);
                if (!p.hasValue)
                    return;
                foreach (one; p.value.ids)
                    tv.removeRemoteStatus(one);
                return updateActivity(id);
            }
            case "desktop_notification":
            {
                auto p = decodeWire!RexDesktopNotificationPayload(payload);
                if (!p.hasValue || !rexActivity.programMessages)
                    return;
                if (++rexNotified > maxPendingNotifications)
                {
                    if (rexNotified == maxPendingNotifications + 1)
                        warning(i"rex: more than $(maxPendingNotifications) notifications at once; the others are dropped");
                    return;
                }
                Notification n;
                n.protocol = p.value.title.length ? NotificationProtocol.osc777 : NotificationProtocol.osc9;
                n.appendTitle(p.value.title);
                n.appendBody(p.value.body);
                return tv.notifyRemote(n);
            }
            case "clipboard_written":
            case "selection_copied":
            {
                const source = name == "clipboard_written" ? RexCopySource.program : RexCopySource.selection;
                auto p = decodeWire!RexCopyPayload(payload);
                // Its size only: it may be a password (`TPG6`).
                if (!p.hasValue)
                    trace(i"rex: pane $(id): a copy that is malformed");
                else if (!takesRexCopy(spec, tv, source))
                    trace(i"rex: pane $(id): a copy of $(p.value.bytes) bytes is not for this client");
                else
                    applyRexCopy(spec, source, p.value);
                return;
            }
            default:
                return;
        }
    }

    // A label for the title bar, the log and a toast.
    private static string plainName(scope const(char)[] name) @safe
    {
        import sparkles.terminal_view.osc_scan : maxTitleBytes, sanitizeTitle;

        char[maxTitleBytes] plain;
        return plain[0 .. sanitizeTitle(name, plain)].idup;
    }

    private static ProgramReport programReport(return scope const RexProgramStatus r) @safe
        => ProgramReport(r.id, r.state, r.kind, r.app, r.title, r.message,
            r.progress.isNull ? -1 : r.progress.get, hashOf(r.updatedAt));

    /**
    Whether a copy made in a remote pane is this user's: the policy for programs'
    clipboard writes allows it (`TPR20`), and no other client has control of the pane. What
    was selected with the mouse, which the server shows to every client, counts only with
    `copyOnSelection` and when this client has control.
    */
    private bool takesRexCopy(in PaneSpec spec, in TerminalView tv, RexCopySource source) const @safe pure nothrow @nogc
    {
        const isMine = rexClientId.length && spec.rexOwner == rexClientId;
        return tv.opts.policy.osc52Write && (source == RexCopySource.program
            ? isMine || spec.rexOwner.length == 0 : isMine && rexCopiesSelection);
    }

    private void applyRexCopy(in PaneSpec spec, RexCopySource source, RexCopyPayload copy) @system
    {
        final switch (copy.delivery) with (RexCopyPayload.Delivery)
        {
            case none:
                return;
            case here:
                return takeRexCopy(spec.id, copy.text);
            case stored:
                rexCopySource = source;
                rexCopySerial = rex !is null ? rex.readCopy(spec.rexBlockId, source, copy) : 0;
                return;
            case tooLarge:
                return loseRexCopy(spec.id, "it is over 8 MiB");
            case lost:
                return loseRexCopy(spec.id, "the server did not keep it");
            case malformed:
                return loseRexCopy(spec.id, "the server's answer is not one");
        }
    }

    private void takeRexCopy(PaneId id, string text) @system
    {
        auto tv = pool.byId(id);
        if (tv !is null && tv.opts.hooks.clipboardWrite !is null)
            tv.opts.hooks.clipboardWrite(text);
    }

    private void loseRexCopy(PaneId id, string why) @system
    {
        rexCopySerial = 0; // an older one would be taken for this one
        surfaces.toast("The copy by " ~ programName(id) ~ " did not arrive: " ~ why);
    }

    private void applyRexUpdate(RexUpdate u) @system
    {
        import sparkles.base.logger : info, trace, warning;

        const where = rex !is null
            ? rex.hostId ~ " (" ~ rex.endpoint.toString ~ ")" : "Rex";
        final switch (u.kind)
        {
            case RexUpdateKind.connected:
                rexConnected = true;
                rexLastError = null;
                info(i"rex: connected to $(where)");
                break;
            case RexUpdateKind.disconnected:
                rexConnected = false;
                rexCopySerial = 0;
                if (rex !is null && rex.reconnect)
                    warning(i"rex: disconnected from $(where); retrying in $(rex.retryDelayMs) ms");
                else
                    warning(i"rex: disconnected from $(where)");
                break;
            case RexUpdateKind.inputOverflow:
                warning(i"rex: $(where) block $(u.blockId): $(u.message)");
                notice = u.message;
                surfaces.toast(u.message);
                break;
            case RexUpdateKind.notice:
                warning(i"rex: $(where): $(u.message)");
                notice = u.message;
                surfaces.toast(u.message);
                break;
            case RexUpdateKind.layoutDone:
                layoutAnswered(u.serial);
                break;
            case RexUpdateKind.reports:
                if (auto tv = paneForBlock(u.blockId))
                {
                    import std.algorithm.iteration : map;
                    import std.array : array;

                    const id = rexPane[u.blockId];
                    tv.remoteProcess = plainName(u.process);
                    tv.replaceRemoteStatuses(u.statuses.map!programReport.array);
                    // What a pane already had when it came is no news. What changed
                    // while the connection was away is.
                    updateActivity(id, isKnown: id !in rexReported);
                    rexReported[id] = true;
                }
                break;
            case RexUpdateKind.copied:
            case RexUpdateKind.copyFailed:
                if (u.serial != rexCopySerial || u.serial == 0)
                    break; // another copy is newer
                rexCopySerial = 0;
                if (auto pane = u.blockId in rexPane)
                {
                    if (u.kind == RexUpdateKind.copyFailed)
                        loseRexCopy(*pane, u.message);
                    else if (auto spec = ws.spec(*pane))
                    {
                        // It was asked for when this was so, and that may have changed.
                        auto tv = pool.byId(*pane);
                        if (tv !is null && takesRexCopy(*spec, *tv, rexCopySource))
                            takeRexCopy(*pane, u.text);
                    }
                }
                break;
            case RexUpdateKind.sessionGone:
                if (rexSessionId.length && u.sessionId != rexSessionId)
                    break;
                warning(i"rex: $(where): the session ended");
                surfaces.toast("the Rex session ended");
                detachRex();
                break;
            case RexUpdateKind.failed:
                if (u.blockId.length)
                {
                    if (u.message.length)
                        warning(i"rex: $(where) block $(u.blockId): $(u.message)");
                }
                else
                {
                    rexConnected = false;
                    if (u.message.length)
                    {
                        rexLastError = u.message;
                        warning(i"rex: $(where): $(u.message)");
                        const text = "rex " ~ (rex !is null ? rex.hostId : "Rex")
                            ~ ": " ~ u.message;
                        notice = text;
                        surfaces.toast(text);
                    }
                }
                break;
            case RexUpdateKind.bootstrap:
                rexConnected = true;
                rexLastError = null;
                if (u.clientId.length)
                    rexClientId = u.clientId;
                if (u.sessions.length)
                    rexSessions = u.sessions;
                rexTakeAsked = null; // a new connection
                rexBorders = null;
                rexLayers = null;
                if (u.view.sessionId.length || u.view.windows.length)
                    applyRexView(u.view, true);
                rexRestorePending = false;
                break;
            case RexUpdateKind.sessions:
                rexSessions = u.sessions;
                repaint = true;
                break;
            case RexUpdateKind.view:
                if (u.view.sessionId.length || u.view.windows.length)
                {
                    applyRexView(u.view, rexRestorePending);
                    rexRestorePending = false;
                }
                break;
            case RexUpdateKind.event:
                applyRexEvent(u.event);
                break;
            case RexUpdateKind.snapshot:
                if (auto tv = paneForBlock(u.blockId))
                {
                    if (tv.feedRemoteSnapshot(u.bytes))
                        repaint = true;
                    else
                        trace(i"rex: snapshot for $(u.blockId) did not decode");
                }
                break;
            case RexUpdateKind.vt:
                if (auto tv = paneForBlock(u.blockId))
                    tv.feedRemoteVt(u.bytes);
                break;
            case RexUpdateKind.resize:
                if (auto tv = paneForBlock(u.blockId))
                    tv.applyRemoteResize(u.cols, u.rows, u.cellW, u.cellH);
                break;
            case RexUpdateKind.theme:
                if (auto tv = paneForBlock(u.blockId))
                    tv.recolor(rexTheme(u));
                break;
            case RexUpdateKind.exit:
                if (auto tv = paneForBlock(u.blockId))
                {
                    tv.markRemoteExit(u.exitCode);
                    repaint = true;
                }
                break;
            case RexUpdateKind.blockClosed:
                if (auto p = u.blockId in rexPane)
                {
                    const pane = *p;
                    rexPane.remove(u.blockId);
                    closePane(pane);
                }
                break;
        }
    }

    /**
    Each pane's directory, where its program does not report one with OSC 7
    (`TPR4`): read from the shell's own `/proc` entry. Bash as most
    distributions ship it never sends OSC 7, and without this a restored pane
    or a new split started in the home directory rather than where the shell
    was (`TSS14`, `TSS8`).

    $(B Desktop Linux only.) On Android the pane's process is proot, which
    emulates `chdir`: its `/proc` entry never moves, and one spawned without a
    directory reads `/` — saving that put restored panes in `/`. There OSC 7
    is the only source; elsewhere too.
    */
    void refreshCwds() @system
    {
        version (Android) {}
        else version (linux)
        {
            import std.conv : text;
            import std.file : readLink;

            foreach (id, tv; pool)
            {
                if ((id in osc7) !is null || tv.s.child <= 0 || tv.s.childExited)
                    continue;
                try
                {
                    if (auto w = workspaceOf(id))
                        if (auto s = w.spec(id))
                        {
                            const dir = readLink(text("/proc/%d/cwd", tv.s.child));
                            if (s.cwd != dir)
                                w.setCwd(id, dir);
                        }
                }
                catch (Exception) {} // the shell went: keep the last known
            }
        }
    }

    private bool[PaneId] osc7; // panes whose program reports its directory

    private bool create(PaneId id) @system
    {
        auto spec = ws.spec(id);
        assert(spec !is null);
        if (spec.isDocument)
            return createViewer(id, spec.document);
        TerminalViewOptions o = paneOptions !is null
            ? paneOptions(*spec, spec.command.length == 0 || (id in restoredCommand) !is null)
            : TerminalViewOptions.init;
        if (auto rc = id in restoredCommand)
        {
            // Restore shows the command it ran, at its prompt, without running
            // it: Enter re-runs it (`TSS14`).
            o.program = "/bin/sh";
            o.argv = restoredArgv(spec.command);
            o.shellCommand = null;
        }
        // The workspace owns the exit policy and the window: a pane never
        // quits the application or retitles the window itself.
        o.exitBehavior = ExitBehavior.hold;
        o.builtinChords = false;
        // Every pane's bar is the workspace's overlay bar in its padding
        // (`paintPaneBar`, `SCV13`): the view's own sat over the last column.
        o.internalScrollbar = false;
        o.embedded = true;
        if (spec.remote)
        {
            o.remote = true;
            if (rex !is null)
            {
                auto bridge = rex.bridge(spec.rexBlockId);
                rexBridges[id] = bridge;
                const blockId = spec.rexBlockId;
                o.remoteSend = (scope const(ubyte)[] bytes) nothrow @nogc {
                    if (bridge !is null)
                        bridge.send(bytes);
                };
                o.remotePaste = (scope const(char)[] text) {
                    if (rex !is null)
                        rex.paste(blockId, text);
                };
                o.remoteResize = (ushort cols, ushort rows, int cw, int ch) nothrow @nogc {
                    if (bridge !is null)
                        bridge.requestResize(cols, rows, cw, ch);
                };
                o.remoteExited = (long code) nothrow @nogc {};
            }
        }
        auto self = &this;
        // Every protocol event reaches the log at `trace` — "debug" in the
        // log page (`TPG7`). What a program put on the clipboard is logged by
        // size only: it may be a password (`TPG6`).
        import sparkles.base.logger : trace;

        o.hooks.titleChanged = (scope const(char)[] t) { trace(i"pane $(id): title \"$(t)\""); };
        o.hooks.programStatusChanged = () { self.updateActivity(id); };
        if (!o.remote && resumes.directory.length && o.adoptMaster < 0)
        {
            import sparkles.terminal_view.program_resume : ResumeCandidate;
            import std.uuid : randomUUID;

            spec.resumeKey = randomUUID().toString();
            const key = spec.resumeKey;
            o.programResume = true;
            o.hooks.resumeChanged = (in ResumeCandidate c) {
                if (auto pane = self.pool.byId(id))
                    if (!self.resumes.update(key, id, pane.s.child, c))
                        self.surfaces.toast("Could not save program resume data");
            };
        }
        // What the pane asks of the user (`TPR19`, `TPR21`) goes on the
        // surface stack; what it says goes in a toast (`TPR9`, `TPR20`).
        auto inner = o.hooks.notify;
        o.hooks.notify = (in Notification n, NotificationRoute route) {
            import std.conv : to;

            const what = n.title.length ? n.title : n.body;
            trace(i"pane $(id): notification \"$(what)\" ($(route.to!string))");
            if (route == NotificationRoute.toast)
                self.surfaces.toast(n.title.length ? n.title.idup ~ ": " ~ n.body.idup
                    : n.body.idup);
            if (inner !is null)
                inner(n, route);
        };
        o.hooks.pasteConfirm = (in PasteConfirmRequest r) {
            trace(i"pane $(id): paste of $(r.lines) lines held for confirmation");
            if (auto tv = self.pool.byId(id))
                self.surfaces.push(new PasteConfirm(tv, r.lines, r.text.idup));
        };
        o.hooks.clipboardReadRequest = () {
            trace(i"pane $(id): OSC 52 clipboard read requested");
            if (auto tv = self.pool.byId(id))
                self.surfaces.push(new ClipboardRead(tv, self.programName(id),
                    self.paneWhere(id)));
        };
        // OSC 5379, what the openers on the pane's PATH write (`TDV15`).
        o.hooks.openRequest = (scope const(char)[] target, scope const(char)[] cwd) {
            trace(i"pane $(id): open request for $(target)");
            self.openRequested(id, target.idup, cwd.idup);
        };
        o.hooks.clipboardWrite = (scope const(char)[] text) {
            trace(i"pane $(id): OSC 52 clipboard write, $(text.length) bytes");
            self.setClipboard(text.idup);
            self.surfaces.toast("Copied by " ~ self.programName(id));
        };
        // Ctrl+click on a link (`TPR7`), through the allow-list (`TPR6`).
        o.hooks.openLink = (scope const(char)[] uri) {
            trace(i"pane $(id): open $(uri)");
            self.open(uri.idup);
        };
        o.hooks.cwdChanged = (scope const(char)[] p) {
            trace(i"pane $(id): directory $(p)");
            self.osc7[id] = true;
            if (auto w = self.workspaceOf(id))
                w.setCwd(id, p.idup);
            self.dirty = true;
        };
        // One log for every pane, each entry naming its pane (`TPG9`, `TPG10`).
        o.notificationLog = &notifications;
        o.notificationSource = id;
        o.hooks.tabTitle = () => self.tabTitle(id);
        auto tv = pool.create(id, o);
        if (tv is null)
        {
            ws.close(id);
            notice = "too many panes";
            return false;
        }
        started[id] = Clock.currTime;
        tv.setProgramStatusEnabled(programStatus.enabled);
        dirty = true;
        return true;
    }

    private static const(char)*[] restoredArgv(string command) @system
    {
        import std.string : toStringz;

        const script = "printf '%s\\n' \"$1\"; exit 0";
        return ["-sh".ptr, "-c".ptr, script.toStringz, "-sh".ptr, command.toStringz, null];
    }

    // A viewer pane for `path` (`TDV5`). A file that cannot be shown still
    // makes the pane — restore shows where the file went, as a located error.
    private bool createViewer(PaneId id, string path) @system
    {
        if (docEnv is null)
        {
            import sparkles.syntax : GrammarRegistry;

            docEnv = makeDocEnv !is null ? makeDocEnv()
                : DocViewEnv.create(GrammarRegistry.fromEnvironment());
        }
        auto p = new DocViewPane;
        // Set before `open`, which builds the first view: no line numbers by
        // default (`TDV13`). The prose stays in the cell font, beside the
        // tables and code blocks that need it, until the design system sets
        // the viewer's proportional type (`TDV13`).
        p.vm.lineNumbers = viewerLineNumbers;
        p.vm.codeLineNumbers = viewerCodeLineNumbers;
        // Read on the pane's second paint: never before the window's first
        // frame, and a hidden tab's document only once its tab is shown.
        p.deferLoad = true;
        auto self = &this;
        p.clipboard = pageClipboard((string text) { self.setClipboard(text); });
        cast(void) p.open(docEnv, path, chromeTheme(viewerFg, viewerBg));
        viewers[id] = p;
        dirty = true;
        return true;
    }

    /**
    Opens `path` in a viewer pane per `openPlacement`, beside `from` — the
    pane whose program asked, 0 when unknown (`TDV2`) — and focuses it. False
    with `notice` set when the workspace refused.
    */
    bool openDocument(string path, PaneId from) @system
    {
        Refusal why;
        // The tabs are the server's, and its next view would take the document away.
        if (isRexShown)
        {
            notice = "a Rex session is shown; go back to the local tabs to open files";
            return false;
        }
        const id = ws.openDocument(path, openPlacement, from, why);
        if (!id)
        {
            notice = why == Refusal.tooManyTabs ? "at most 32 tabs"
                : why == Refusal.tooManyPanes ? "at most 16 panes in a tab" : "cannot open " ~ path;
            return false;
        }
        repaint = true;
        return create(id);
    }

    /**
    An open request from pane `from`'s program (`TDV15`): `target` resolved
    against `cwd` — the pane's directory as OSC 7 reported it — or else the
    directory the pane last had; a local file the viewer shows opens beside
    that pane (`TDV2`), anything else says why in a toast.
    */
    void openRequested(PaneId from, string target, string cwd) @system
    {
        version (Posix)
        {
            import std.path : baseName;
            import open_request : checkOpen, localPathOf, OpenVerdict;

            if (!openInApp)
                return surfaces.toast("Not opened: files open outside the app (open.target)");
            const spec = ws.spec(from);
            const path = localPathOf(target, cwd.length ? cwd : spec !is null ? spec.cwd : null);
            if (path is null)
                return surfaces.toast("Not opened: " ~ target ~ " is not a local file");
            const check = checkOpen(path);
            final switch (check.verdict)
            {
                case OpenVerdict.open:
                    if (!openDocument(path, from))
                        surfaces.toast("Not opened: " ~ notice);
                    break;
                case OpenVerdict.refuse:
                    surfaces.toast("Not opened: " ~ check.message);
                    break;
                case OpenVerdict.decline:
                    surfaces.toast("Not opened: the viewer does not show " ~ path.baseName);
                    break;
            }
        }
    }

    /// The viewer pane `id`, or null when it is a terminal pane.
    DocViewPane* viewer(PaneId id) @safe pure nothrow @nogc
    {
        if (auto p = id in viewers)
            return *p;
        return null;
    }

    /// Re-themes every viewer pane to the chrome's colours (`TDV7`).
    void setViewerColors(RgbColor fg, RgbColor bg) @system
    {
        if (fg == viewerFg && bg == viewerBg)
            return;
        viewerFg = fg;
        viewerBg = bg;
        foreach (p; viewers)
            p.setTheme(chromeTheme(fg, bg));
        repaint = true;
    }

    /// Scrolls viewer pane `id` by `rows` (a touch drag); false when `id` is
    /// not a viewer, so the caller scrolls a terminal pane instead.
    /// A wheel notch or a drag `w` at window pixel (`x`, `y`) on viewer pane
    /// `id`: a code block or a table under it first, else the document,
    /// between rows (`TDV6`, `SCV12`). False when `id` is no viewer.
    bool scrollViewer(PaneId id, int x, int y, in WheelEvent w) @system
    {
        auto p = viewer(id);
        if (p is null)
            return false;
        if (p.wheel(x, y, w))
            repaint = true;
        return true;
    }

    /**
    Opens what programs asked for since the last frame (`TDV1`): each request
    beside the pane its process descends from, answered so the requesting
    command can return (`TDV3`).
    */
    private void takeOpenRequests() @system
    {
        version (Posix)
        {
            import open_request : answerOpen, paneOfProcess, takeRequests = takeOpenRequests;

            foreach (r; takeRequests())
            {
                const from = cast(PaneId) paneOfProcess(r.pid, (int pid) {
                    foreach (id, tv; pool)
                        if (tv.s.child == pid)
                            return cast(ulong) id;
                    return 0UL;
                });
                const ok = openDocument(r.path, from);
                answerOpen(r.id, ok, ok ? null : notice);
            }
        }
    }

    /**
    Tells the user about configuration problems once (`TCF4`): one toast for
    the warnings not reported before, naming the first and counting the rest;
    each is in the log in full. A reload that repeats a known problem stays
    quiet, a new one speaks again.
    */
    void reportConfigWarnings(in string[] warnings) @safe
    {
        import core.time : seconds;
        import std.conv : text;

        string first;
        size_t fresh;
        foreach (w; warnings)
            if (w !in reportedWarnings)
            {
                reportedWarnings[w] = true;
                if (fresh++ == 0)
                    first = toastForm(w);
            }
        if (fresh)
            surfaces.toast(fresh == 1 ? first
                : text(first, " (and ", fresh - 1, " more in the log)"), 6.seconds);
    }

    private bool[string] reportedWarnings;

    // A warning as a toast says it: the log line's `config: /abs/path/x.json:`
    // becomes `x.json:` — the path is in the log, and on a phone it would be
    // all the toast had room for.
    private static string toastForm(string w) @safe pure
    {
        import std.algorithm.searching : findSplit, startsWith;
        import std.path : baseName;

        if (w.startsWith("config: "))
            w = w["config: ".length .. $];
        if (w.startsWith("/"))
            if (auto parts = w.findSplit(": "))
                return baseName(parts[0]) ~ ": " ~ parts[2];
        return w;
    }

    private bool rexCloseAsks(const ref PaneSpec spec) @safe pure nothrow @nogc
    {
        final switch (rexCloseConfirm)
        {
            case RexCloseConfirm.always:
                return true;
            case RexCloseConfirm.ifProgram:
                return spec.rexFlavor != "com.superlogical.terminal.shell";
            case RexCloseConfirm.never:
                return false;
        }
    }

    private bool rexCloseWindowAsks(string windowId) @system
    {
        final switch (rexCloseConfirm)
        {
            case RexCloseConfirm.always:
                return true;
            case RexCloseConfirm.never:
                return false;
            case RexCloseConfirm.ifProgram:
                foreach (ref p; ws.panes)
                    if (p.rexWindowId == windowId && rexCloseAsks(p))
                        return true;
                return false;
        }
    }

    private void closeRexBlock(PaneId id, const ref PaneSpec spec) @system
    {
        if (rex is null)
            return;
        const blockId = spec.rexBlockId;
        if (!rexCloseAsks(spec))
        {
            rex.closeBlock(blockId);
            return;
        }
        auto self = &this;
        const detail = paneWhere(id) ~ ": " ~ paneTitle(id);
        surfaces.push(new CloseConfirm("Close pane?", detail, () {
            if (self.rex !is null)
                self.rex.closeBlock(blockId);
        }));
        repaint = true;
    }

    private void closeRexWindow(PaneId pane, const ref PaneSpec spec) @system
    {
        if (rex is null)
            return;
        const windowId = spec.rexWindowId;
        if (!rexCloseWindowAsks(windowId))
        {
            rex.closeWindow(windowId);
            return;
        }
        auto self = &this;
        const name = tabTitle(pane);
        const detail = name.length ? "Tab \"" ~ name ~ "\"" : paneWhere(pane);
        surfaces.push(new CloseConfirm("Close tab?", detail, () {
            if (self.rex !is null)
                self.rex.closeWindow(windowId);
        }));
        repaint = true;
    }

    /// Closes pane `id`: its program is hung up, its tab closes with it when
    /// it was the last.
    void closePane(PaneId id) @system
    {
        auto owner = workspaceOf(id);
        auto spec = owner !is null ? owner.spec(id) : null;
        if (rexAttached && rex !is null && spec !is null && spec.remote
            && (spec.rexBlockId in rexPane) !is null)
        {
            closeRexBlock(id, *spec);
            return;
        }
        reviewing.remove(id);
        if (spec !is null && !spec.remote)
            resumes.discard(spec.resumeKey);
        if (auto p = id in viewers)
        {
            (*p).release();
            viewers.remove(id);
        }
        pool.closeFor(id);
        rexBridges.remove(id);
        prompting.remove(id);
        expanded.remove(id);
        bannerScroll.remove(id);
        osc7.remove(id);
        started.remove(id);
        ended.remove(id);
        banners.remove(id);
        restoredCommand.remove(id);
        acknowledged.remove(id);
        activities.remove(id);
        rexReported.remove(id);
        if (owner !is null)
            owner.close(id);
        else
            ws.close(id);
        dirty = true;
    }

    // ── the frame ───────────────────────────────────────────────────────

    /**
    Drives every pane for one frame within `area` (window pixels): lays out
    the opener and the panes with their chrome, opens new panes at their size,
    resizes, pumps all of them, applies the exit policy, and keeps the window
    title on the focused pane's.
    */
    void frame(H)(ref H h, in Rect area) @system
    {
        import core.time : msecs;

        // Every target of this frame asks for its ids anew; what the last
        // frame did not ask for is freed (`INP27`).
        hits.beginFrame();
        adoptHost(h);
        pollRex(h);

        // Files programs asked to open (`TDV1`) become panes before the layout
        // is read; a quarter-second wake bounds how long a request waits on an
        // idle window.
        takeOpenRequests();
        static if (__traits(compiles, h.wakeIn(250.msecs)))
            h.wakeIn(250.msecs);
        version (TerminalVulkan)
        {
            cellW = h.cellWidth > 0 ? h.cellWidth : 1;
            cellH = h.cellHeight > 0 ? h.cellHeight : 1;
        }
        else
        {
            auto c = h.canvas;
            minThumbPx = c.minThumbPx; // what the bars paint with, for their hits
            cellW = c.fonts.cellW() > 0 ? c.fonts.cellW() : 1;
            cellH = c.fonts.cellH() > 0 ? c.fonts.cellH() : 1;
        }
        // A new area (a rotation, a resized window) is a new frame, whatever
        // the panes say: a viewer pane has nothing dirty, and the old frame,
        // stretched to the new surface, stayed up until a tap.
        if (area != lastArea)
        {
            lastArea = area;
            repaint = true;
        }
        layout(area);

        // The pointer belongs to the pane under it — or, during a drag, to the
        // pane the drag began in (`TSS9`). A press there also focuses it. The
        // host's events say where it is (`notePointer`), on every arm.
        if (mousePointer)
        {
            if (pressQueueCount > 0)
            {
                const px = pressQueue[0][0], py = pressQueue[0][1];
                foreach (i; 1 .. pressQueueCount)
                    pressQueue[i - 1] = pressQueue[i];
                pressQueueCount--;
                cast(void) applyPointer(h, px, py, pointerLeft, true);
                // A second press queued between frames is the next frame's.
                static if (__traits(compiles, h.requestFrame()))
                    if (pressQueueCount > 0)
                        h.requestFrame();
            }
            else
                cast(void) applyPointer(h, hoverX, hoverY, pointerLeft, false);
        }

        bool any = repaint || dirty || ws.focused != lastFocused;
        repaint = false;
        lastFocused = ws.focused;
        foreach (id, tv; pool)
        {
            if (id in reviewing)
                continue;
            const b = boxOf(id);
            tv.opts.visible = b !is null;
            tv.opts.pollMouse = false; // its mouse arrives as events (`notePointer`)
            if (b !is null)
                any |= tv.frame(h, b.cols, b.rows);
            else if (tv.s.terminal !is null)
            {
                tv.pump();
                tv.wakeOnOutput(h); // a hidden tab's shell keeps writing
                tv.deliverEvents(h);
            }
        }

        // A viewer reloads its file when it changed on disk (`TDV8`). Only a
        // shown one asks for a frame: a hidden tab's viewer is never painted,
        // so it would want one on every tick, and the window would redraw
        // continuously. Showing it changes the arrangement, which repaints.
        foreach (id, p; viewers)
        {
            const changed = p.poll();
            if (boxOf(id) !is null)
                any |= changed || p.needsPaint;
        }

        applyExits();
        placeChrome();
        placeBanners();
        // Scroll motions advance before the surfaces build on them; one in
        // flight keeps the frames coming (`SCV12`).
        if (animate())
        {
            repaint = true;
            static if (__traits(compiles, h.requestFrame()))
                h.requestFrame();
        }
        placeSurfaces(area);
        if (clipboardPending)
        {
            clipboardPending = false;
            static if (__traits(compiles, h.clipboard(pendingClipboard)))
                h.clipboard(pendingClipboard);
        }
        if (surfaces.expire() || surfaces.changed)
        {
            surfaces.changed = false;
            repaint = true;
        }
        if (surfaces.toasts.length)
            static if (__traits(compiles, h.wakeIn(surfaces.nextExpiry)))
                h.wakeIn(surfaces.nextExpiry);
        // A page may show what changes without input (the log's tail).
        if (surfaces.modal)
            static if (__traits(compiles, h.wakeIn(surfaces.nextExpiry)))
            {
                import core.time : msecs;

                h.wakeIn(500.msecs);
            }
        // One pane changed: the whole window repaints (panes share it); none:
        // the last frame stays up (`HST6`).
        if (!any && !repaint)
            h.skipFrame();
        const(char)[] t;
        if (auto tv = focusedView())
            t = tv.title;
        else if (auto v = viewer(ws.focused))
            t = v.title;
        if (t != shownTitle)
        {
            shownTitle = t.idup;
            static if (__traits(compiles, h.title(t)))
                h.title(t.length ? t : "sparkles:terminal");
        }
    }

    /**
    The pointer's frame, from wherever its state came: the pane under
    (`mx`, `my`), the pane toolbar's reveal (`TSS11`), the overlay bars
    (`SCV13`), the dividers and their cursor, a press on the chrome, and
    the focus a press gives. Returns the pane the pointer belongs to now.
    */
    private PaneId applyPointer(H)(ref H h, int mx, int my, bool leftDown, bool pressed)
    {
        hoverX = mx;
        hoverY = my;
        PaneId under;
        if (auto b = contentAt(mx, my))
            under = b.id;
        // `reveal`: a pane's toolbar shows while the pointer is at its top
        // or on the toolbar itself (`TSS11`).
        if (paneChrome == PaneChrome.reveal && !leftDown)
        {
            PaneId top;
            // A floating pane's title is what it is moved by: its toolbar is below.
            if (auto b = boxAt(mx, my))
                if (my < b.outer.y + (b.layer ? 3 : 2) * cellH && (!b.layer || my >= b.outer.y + cellH))
                    top = b.id;
            if (top != revealed && !(revealed && toolbarLayer.contains(mx, my)))
            {
                revealed = top;
                repaint = true;
            }
        }
        // What a press lands on, before the bar, a divider or the chrome take
        // it: its shape stays until the release (`INP29`).
        const pressedOn = pressed ? affordanceAt(mx, my) : Affordance.inert;
        // The overlay bar under the pointer takes it first (`SCV13`).
        const onBar = barPointer(mx, my, leftDown, pressed, cellW, touch: false);
        if (!onBar)
            dragDivider(mx, my, leftDown, pressed);
        // The frame's one pointer shape (`INP29`): a held press's, else the
        // topmost element's under the pointer — a divider resizes across or
        // down (at a junction either way, a grab), a bar its axis, the text
        // an I-beam, a link and the chrome's controls the hand.
        if (pressed)
            shapes.pressed(pressedOn);
        if (!leftDown)
            shapes.released();
        const want = shapes.wanted(pointerInside ? affordanceAt(mx, my) : Affordance.inert);
        if (want != shownShape || shapes.held)
        {
            shownShape = want;
            static if (__traits(compiles, h.pointerShape(want)))
                h.pointerShape(want); // re-asserted while held (`INP30`)
        }
        if (draggingDivider)
            under = pointerOwner = 0;
        if (!leftDown)
            pointerOwner = under;
        // A click on the chrome is the chrome's, not the pane's.
        if (!onBar && !draggingDivider && pressed && tap(h, mx, my))
            under = pointerOwner = 0;
        if (pressed && under)
        {
            pointerOwner = under;
            if (under != ws.focused)
            {
                cast(void) ws.focusPane(under);
                focusRemoteFocused();
            }
        }
        return under;
    }

    // Whether a press at (`x`, `y`) lands on chrome drawn over the panes —
    // the opener, a revealed toolbar, an exit banner — which `tap` takes in
    // the frame, so the pane beneath must not see it too.
    private bool chromeAt(int x, int y) const @safe
    {
        if (openerLayer.contains(x, y) || (revealed && toolbarLayer.contains(x, y)))
            return true;
        foreach (ref l; banners)
        {
            const r = l.backdrop.width > 0 ? l.backdrop : l.pixelBounds;
            if (contains(r, x, y) || contains(l.panel, x, y))
                return true;
        }
        return false;
    }

    /**
    What kind of element is topmost at window pixel (`x`, `y`) (`INP29`), in
    paint order reversed: the top surface (its bar, its targets; the scrim
    is inert), the chrome over the panes — the opener, a revealed toolbar,
    an exit prompt — whose targets are controls, a pane's overlay bar, a
    divider, then the pane itself: a terminal says what its grid is under
    the pointer (`TerminalView.pointerAffordance`), a document viewer is read
    and scrolled, not selected, so it is inert.
    */
    Affordance affordanceAt(int x, int y) @system
    {
        // A bar's band, with a cell of slack before it: where it hovers.
        bool onBar(PaneId pane)
        {
            BarTarget t;
            return barTarget(pane, t) && contains(Rect(t.band.x - cellW, t.band.y,
                t.band.width + cellW, t.band.height), x, y);
        }

        if (surfaces.modal)
            return onBar(PaneId.init) ? Affordance.scrollY : surfaces.affordanceAt(x, y);
        static Affordance control(ref const Layer l, int x, int y) @safe
            => l.hitAt(x, y) ? Affordance.activate : Affordance.inert;
        if (openerLayer.contains(x, y))
            return control(openerLayer, x, y);
        if (revealed && toolbarLayer.contains(x, y))
            return control(toolbarLayer, x, y);
        foreach (ref l; banners)
        {
            const r = l.backdrop.width > 0 ? l.backdrop : l.pixelBounds;
            if (contains(r, x, y) || contains(l.panel, x, y))
                return control(l, x, y);
        }
        const pane = paneUnder(x, y);
        if (pane && onBar(pane))
            return Affordance.scrollY;
        final switch (dividerHover(x, y))
        {
            case DividerHover.across: return Affordance.divideX;
            case DividerHover.down: return Affordance.divideY;
            case DividerHover.both: return Affordance.drag;
            case DividerHover.none: break;
        }
        if (floatGrip(x, y) != FloatGrip.none)
            return Affordance.drag;
        if (auto b = contentAt(x, y))
            if (auto tv = pool.byId(b.id))
                return tv.pointerAffordance;
        return Affordance.inert;
    }

    /**
    The frame's pointer shape for an embedder that routes its own gestures
    (`mousePointer` off — the Android terminal), from one pointer event
    (`INP29`, `INP30`). A mouse, a touchpad or a hovering stylus moves with
    no button down, which no finger does: from the first such move the
    pointer is composed as on the desktop — the topmost element's shape, a
    press's kept until its release, nothing once it has left — and written
    to the host, whose window writes it as Android's pointer icon. A finger
    alone never hovers, and is never shaped.
    */
    void shapePointer(H)(ref H h, in PointerEvent p)
    {
        import sparkles.input.events : PointerAction, PointerButton;

        if (p.action == PointerAction.move)
            hoverPointer = true;
        if (!hoverPointer)
            return;
        const inside = p.action != PointerAction.leave;
        const at = inside ? affordanceAt(p.pos.x, p.pos.y) : Affordance.inert;
        if (p.action == PointerAction.press && p.button == PointerButton.left)
            shapes.pressed(at);
        if (p.action == PointerAction.release || !inside)
            shapes.released();
        const want = shapes.wanted(at);
        if (want != shownShape || shapes.held)
        {
            shownShape = want;
            static if (__traits(compiles, h.pointerShape(want)))
                h.pointerShape(want);
        }
        if (!inside)
            hoverPointer = false;
    }

    private bool hoverPointer; // a pointer that hovers is over the window

    private import surfaces : Surface;
    private Surface pressedSurface;
    private int pressedX, pressedY;

    void notePointer(in PointerEvent p)
    {
        import sparkles.input.events : PointerAction, PointerButton, Point;

        hoverX = p.pos.x;
        hoverY = p.pos.y;
        // Gone from the window: nothing is under it to hover (`SCV13`) or to
        // shape (`INP29`).
        pointerInside = p.action != PointerAction.leave;
        const leftPress = p.action == PointerAction.press && p.button == PointerButton.left;
        const leftRelease = p.action == PointerAction.release && p.button == PointerButton.left;
        if (leftPress)
            pointerLeft = true;
        else if (leftRelease)
            pointerLeft = false;
        // A `leave` only says where the pointer went: a button held then is
        // still held, and its release arrives (the button holds a grab).
        // A drag carries no reliable button here: it must not set
        // `pointerLeft` by itself, only preserve the press's state.

        // Desktop pages receive discrete clicks here. Touch already gets a
        // gesture-level tap from the Android host. Never accept a release
        // from the pane below as consent on a newly opened page.
        if (surfaces.modal)
        {
            repaint |= surfaces.pointer(p);
            if (mousePointer && leftPress)
            {
                pressedSurface = surfaces.stack[$-1];
                pressedX = p.pos.x;
                pressedY = p.pos.y;
            }
            if (leftRelease)
            {
                import std.math : abs;
                if (pressedSurface is surfaces.stack[$-1]
                    && abs(p.pos.x - pressedX) <= 3 && abs(p.pos.y - pressedY) <= 3)
                    repaint |= surfaces.tap(p.pos.x, p.pos.y);
                pressedSurface = null;
                pointerCapture = 0;
            }
            return;
        }
        pressedSurface = null;
        if (leftPress && pressQueueCount < pressQueue.length)
            pressQueue[pressQueueCount++] = [p.pos.x, p.pos.y];

        // Chrome over the panes (the frame's `tap`) owns presses there, so
        // the pane beneath must not also see them.
        if (leftPress && chromeAt(p.pos.x, p.pos.y))
            return;

        // Target: the captured pane for a drag/release (position may stray
        // outside it, even negative relative to it — `pointerInPane` must
        // still see the release so a selection ends), else the pane whose
        // *content* (not the padded outer box) is under the pointer.
        PaneId target;
        int left, top;
        const captured = pointerCapture != 0 && (p.action == PointerAction.drag
            || leftRelease || p.action == PointerAction.leave);
        if (captured)
        {
            target = pointerCapture;
            foreach (ref b; boxes)
                if (b.id == target)
                {
                    left = b.content.x;
                    top = b.content.y;
                    break;
                }
        }
        else if (auto b = contentAt(p.pos.x, p.pos.y))
        {
            target = b.id;
            left = b.content.x;
            top = b.content.y;
        }
        if (target == 0)
        {
            if (leftRelease)
                pointerCapture = 0;
            return;
        }
        if (auto tv = pool.byId(target))
        {
            PointerEvent rel = p;
            rel.pos = Point(p.pos.x - left, p.pos.y - top);
            tv.pointerInPane(rel);
            if (leftPress)
                pointerCapture = target;
        }
        // Forward first, then drop the capture, so the pane sees its release.
        // A `leave` keeps it: the release that ends the drag is still to come.
        if (leftRelease)
            pointerCapture = 0;
    }

    void applyWheel(in WheelEvent w)
    {
        // A modal surface owns the wheel too; nothing beneath scrolls.
        if (surfaces.modal)
            return;
        // Viewer-first, as before: the pane the pointer belongs to.
        if (auto v = viewer(pointerOwner))
        {
            cast(void) v.wheel(w.pos.x, w.pos.y, w);
            return;
        }
        import sparkles.input.events : Point;

        // The pane whose *content* is under the wheel, as in `notePointer`.
        if (auto b = contentAt(w.pos.x, w.pos.y))
            if (auto tv = pool.byId(b.id))
            {
                WheelEvent rel = w;
                rel.pos = Point(w.pos.x - b.content.x, w.pos.y - b.content.y);
                tv.wheelInPane(rel);
            }
    }

    /// The pill band or the rail, the panes' area, and where the tree opens
    /// (`TSS13`); the panes' boxes in it (`TSS11`).
    private void layout(in Rect area) @system
    {
        const pill = usesPill(tabsOpener, phonePortrait);
        const rows = theme.targetRows > 2 ? theme.targetRows : 2;
        Rect openerRect;
        Rect panelRect;
        auto tabs = treeTabs(compact: !pill);
        const ids = OpenerHits.ask(hits, tabs.length);
        if (pill)
        {
            openerRect = Rect(area.x, area.y, area.width, rows * cellH);
            panesArea = Rect(area.x, area.y + rows * cellH, area.width, area.height - rows * cellH);
            const inset = touch ? cellW : 0;
            const wide = touch ? panesArea.width - 2 * inset : min(panesArea.width, 44 * cellW);
            panelRect = Rect(panesArea.x + inset, panesArea.y, wide, panesArea.height);
            openerLayer = place(pillBand(tabs, ids, rows, touch, treeHint, guide: touch),
                area.width / cellW, rows, area.x, area.y, cellW, cellH, Place.top);
        }
        else
        {
            const railCols = (rows * cellH + cellW - 1) / cellW;
            openerRect = Rect(area.x, area.y, railCols * cellW, area.height);
            panesArea = Rect(area.x + railCols * cellW, area.y, area.width - railCols * cellW,
                area.height);
            panelRect = Rect(panesArea.x, panesArea.y, min(panesArea.width, 36 * cellW),
                panesArea.height);
            openerLayer = place(rail(tabs, ids, railCols, area.height / cellH, rows, guide: touch),
                railCols, area.height / cellH, area.x, area.y, cellW, cellH, Place.top);
        }
        this.panelRect = panelRect;

        DockFrames f;
        const cells = Rect(0, 0, panesArea.width / cellW, panesArea.height / cellH);
        ws.frames(cells, f);
        boxes = paneBoxes(f, panesArea, cellW, cellH, paneChrome, ws.focused, padX, padTop);
        keepDividerDrag(f.dividers);
        dividers = f.dividers.dup;
        dividerRects.length = 0;
        foreach (ref d; f.dividers)
            dividerRects ~= Rect(panesArea.x + d.rect.x * cellW, panesArea.y + d.rect.y * cellH,
                d.rect.width * cellW, d.rect.height * cellH);
        // The part of a cell left over at the right and the bottom belongs to
        // whatever reaches that edge: a pane's background and a divider's rule
        // run to the window's edge rather than stopping at the last cell.
        const gridRight = panesArea.x + panesArea.width / cellW * cellW;
        const gridBottom = panesArea.y + panesArea.height / cellH * cellH;
        foreach (ref b; boxes)
            stretchToEdges(b.outer, gridRight, gridBottom, panesArea);
        foreach (ref r; dividerRects)
            stretchToEdges(r, gridRight, gridBottom, panesArea);
        // The floating panes lie over the others, each with a frame that says so.
        floatFrames = ws.floatFrames(cells);
        foreach (i, ref l; floatFrames)
            foreach (b; paneBoxes(l.inside, panesArea, cellW, cellH, PaneChrome.framed, ws.focused, padX, padTop))
            {
                b.layer = i + 1;
                boxes ~= b;
            }
        if (floatDrag.isHeld && !floatFrames.any!(l => l.layerId == floatDrag.layerId))
            floatDrag = FloatDrag.init;
        this.openerRect = openerRect;
    }

    private FloatFrame[] floatFrames; // in cells, back to front

    /// The topmost pane at a window pixel, its padding and chrome included.
    private const(PaneBox)* boxAt(int x, int y) const @safe pure nothrow @nogc
    {
        foreach_reverse (ref b; boxes)
            if (contains(b.outer, x, y))
                return &b;
        return null;
    }

    /// ditto, where it is the pane's content that is there.
    private const(PaneBox)* contentAt(int x, int y) const @safe pure nothrow @nogc
    {
        auto b = boxAt(x, y);
        return b !is null && contains(b.content, x, y) ? b : null;
    }

    // A view may come while a divider is held, and number the dividers anew: the drag goes
    // on with the one between the same panes, or ends with it.
    private void keepDividerDrag(in DividerFrame[] now) @safe
    {
        if (dragging < 0)
            return;
        const layout = &ws.tabs[ws.current].layout;
        ptrdiff_t again(in PaneId[2] sides, Axis axis)
        {
            foreach (i, ref d; now)
                if (d.axis == axis && layout.firstPane(d.beforeNode) == sides[0]
                    && layout.firstPane(d.afterNode) == sides[1])
                    return i;
            return -1;
        }

        const axis = dividers[dragging].axis;
        dragging = again(dragSides, axis);
        draggingCross = draggingCross < 0 ? -1 : again(dragCrossSides, axis == Axis.x ? Axis.y : Axis.x);
        if (dragging < 0)
            draggingCross = -1;
    }

    private PaneId[2] sidesOf(in DividerFrame d) const @safe
        => [ws.tabs[ws.current].layout.firstPane(d.beforeNode), ws.tabs[ws.current].layout.firstPane(d.afterNode)];

    private PaneId[2] dragSides, dragCrossSides;

    // What a press on a floating pane's frame takes.
    private enum FloatGrip : ubyte
    {
        none,
        move,   // its title
        size, // its right or bottom edge
    }

    private FloatGrip floatGrip(int x, int y, int slop = 4) const @safe pure nothrow @nogc
    {
        auto b = boxAt(x, y);
        if (b is null || !b.layer || surfaces.modal || toolbarLayer.contains(x, y))
            return FloatGrip.none;
        const r = pixelsOf(floatFrames[b.layer - 1].rect);
        if (x >= r.x + r.width - slop || y >= r.y + r.height - slop)
            return FloatGrip.size;
        return y < r.y + cellH ? FloatGrip.move : FloatGrip.none;
    }

    private Rect pixelsOf(in Rect cells) const @safe pure nothrow @nogc
        => Rect(panesArea.x + cells.x * cellW, panesArea.y + cells.y * cellH, cells.width * cellW,
            cells.height * cellH);

    // A floating layer that the pointer moves or sizes. It is shown as an outline, and the
    // server is asked once, at the release.
    private struct FloatDrag
    {
        string layerId;
        FloatGrip grip;
        int x, y; // where the press was
        Rect from, to; // in cells

        bool isHeld() const @safe pure nothrow @nogc => grip != FloatGrip.none;
    }

    private FloatDrag floatDrag;

    // True while the pointer is the floating pane's.
    private bool dragFloat(int mx, int my, bool down, bool pressed, int slop) @system
    {
        if (!floatDrag.isHeld)
        {
            const grip = pressed ? floatGrip(mx, my, slop) : FloatGrip.none;
            if (grip == FloatGrip.none)
                return false;
            const b = boxAt(mx, my);
            const l = &floatFrames[b.layer - 1];
            floatDrag = FloatDrag(l.layerId, grip, mx, my, l.rect, l.rect);
            if (b.id != ws.focused)
            {
                cast(void) ws.focusPane(b.id);
                focusRemoteFocused();
            }
            return true;
        }
        const cols = panesArea.width / cellW, rows = panesArea.height / cellH;
        floatDrag.to = draggedFloat(floatDrag.from, floatDrag.grip == FloatGrip.size,
            (mx - floatDrag.x) / cellW, (my - floatDrag.y) / cellH, cols, rows);
        repaint = true;
        if (down)
            return true;
        const done = floatDrag;
        floatDrag = FloatDrag.init;
        if (done.to != done.from)
            cast(void) moveFloat(done.layerId, done.to, done.grip == FloatGrip.size);
        return true;
    }

    /// Where a layer at `from` is after a drag by (`dx`, `dy`) cells: inside `cols` by
    /// `rows`, and not smaller than 8 by 3.
    static Rect draggedFloat(in Rect from, bool resizes, int dx, int dy, int cols, int rows) @safe pure nothrow @nogc
    {
        import std.algorithm.comparison : clamp, max;

        if (resizes)
            return Rect(from.x, from.y, clamp(from.width + dx, min(8, cols - from.x), max(1, cols - from.x)),
                clamp(from.height + dy, min(3, rows - from.y), max(1, rows - from.y)));
        return Rect(clamp(from.x + dx, 0, max(0, cols - from.width)),
            clamp(from.y + dy, 0, max(0, rows - from.height)), from.width, from.height);
    }

    // `r` widened to `area`'s right edge when it ends at `gridRight`, and
    // lengthened to its bottom when it ends at `gridBottom`.
    private static void stretchToEdges(ref Rect r, int gridRight, int gridBottom, in Rect area)
        @safe pure nothrow @nogc
    {
        if (r.x + r.width == gridRight)
            r.size.width = area.x + area.width - r.x;
        if (r.y + r.height == gridBottom)
            r.size.height = area.y + area.height - r.y;
    }

    private Rect openerRect; // the pill band or the rail, to the window's edges

    /**
    The touch half of a divider drag (`TSS10`), for an embedder that polls
    the raw contact (`mousePointer` off): `down` while one finger is on the
    screen at (`x`, `y`), `slop` the target's widening (a finger: about
    16 dp). True while a divider is held — the embedder then keeps the
    contact from scrolling or tapping the panes.
    */
    bool touchDivider(int x, int y, bool down, int slop) @system
    {
        const pressed = down && !touchWasDown;
        touchWasDown = down;
        // A lifted finger has no position: the drag ends where it was last.
        if (down)
        {
            touchX = x;
            touchY = y;
        }
        else
        {
            x = touchX;
            y = touchY;
        }
        if (!draggingDivider && !pressed)
            return false;
        dragDivider(x, y, down, pressed, slop);
        return draggingDivider;
    }

    /**
    A contact at (`x`, `y`), `down` or lifted, on a touch screen: a press on
    the top surface's overlay bar grabs it (`SCV13`), a drag moves the view.
    True while the bar holds the contact — its wheel steps and its lift are
    then the bar's, not the content's. `zone` is how wide, in pixels, the
    band a finger may take the thumb in is (44 dp, `TOK11`).
    */
    bool touchBar(int x, int y, bool down, int zone) @system
    {
        const pressed = down && !barWasDown;
        barWasDown = down;
        return barPointer(x, y, down, pressed, zone, touch: true);
    }

    /// Raw contacts reach continuous controls before gesture scrolling.
    bool touchSurface(int x, int y, bool down) @system
    {
        import sparkles.input.events : PointerAction, PointerButton, Point;

        const pressed = down && !surfaceWasDown;
        if (down)
        {
            surfaceX = x;
            surfaceY = y;
        }
        const released = !down && surfaceWasDown;
        surfaceWasDown = down;
        if (!surfaces.modal || (!down && !released))
            return false;
        const used = surfaces.pointer(PointerEvent(
            action: pressed ? PointerAction.press : released ? PointerAction.release : PointerAction.drag,
            button: PointerButton.left, pos: Point(surfaceX, surfaceY)));
        repaint |= used;
        return used;
    }

    private bool surfaceWasDown;
    private int surfaceX, surfaceY;

    private bool barWasDown;
    private bool barHeld;

    /**
    The overlay bar's pointer (`SCV13`): `pressed` is the frame the pointer
    went down. A press in the bar's band grabs it — on a touch screen only
    where the thumb is, while the bar shows, so a tap on a row's control
    beside it stays the control's — and a drag moves the view. True while a
    bar holds the pointer.
    */
    bool barPointer(int x, int y, bool down, bool pressed, int zone, bool touch) @system
    {
        import sparkles.ui.canvas : RuleEdge;
        import sparkles.ui.components.chrome : fracByte;
        import sparkles.ui.pixel_geometry : railExpandedPx, railIdlePx,
            scrollbarRailPx;

        BarTarget t;
        if (!down)
        {
            if (barHeld && barTarget(barPane, t))
                t.body.bar.release();
            const was = barHeld;
            barHeld = false;
            if (was)
                repaint = true;
            return was;
        }
        // A press takes the bar under it: the top surface's while one is up,
        // else the pane's; a drag keeps the one it took.
        if (pressed && !barHeld)
            barPane = surfaces.modal ? PaneId.init : paneUnder(x, y);
        if (!barTarget(barPane, t) || cellW <= 0)
            return barHeld = false;
        const whole = cast(long) t.pos;
        const idle = railIdlePx(cellW);
        const thickness = idle + (railExpandedPx(cellW) - idle) * t.body.expandPercent / 100;
        const rail = scrollbarRailPx(t.band, RuleEdge.right, t.content, t.viewport,
            whole, fracByte(cast(float)(t.pos - whole)), thickness, minThumbPx);
        if (!rail.live)
            return barHeld = false;
        if (pressed && !barHeld)
        {
            if (touch && (t.body.fadePercent == 0
                    || y < rail.thumb.y - zone / 4 || y >= rail.thumb.y + rail.thumb.height + zone / 4))
                return false;
            double pos = t.pos;
            if (!t.body.bar.press(x, y, rail.track, rail.thumb, zone, t.content, t.viewport, pos))
                return false;
            t.moveTo(pos);
            barHeld = true;
            repaint = true;
            return true;
        }
        if (barHeld)
        {
            t.moveTo(t.body.bar.dragTo(y, rail.track, rail.thumb, t.content, t.viewport));
            repaint = true;
        }
        return barHeld;
    }

    private PaneId barPane; // the pane whose bar is held; none: the surface's
    private int hoverX = -1, hoverY = -1; // the pointer, last frame (desktop)
    private bool pointerInside;           // it has not left the window since
    private int minThumbPx = 24; // the canvas's, last frame (`SCV13`)

    // One overlay bar a pointer may take (`SCV13`): where it is, in window
    // pixels, the extents it shows, what moving it does, and its scroller,
    // which grabs, hovers, lights, holds and fades it (`SCV14`).
    private struct BarTarget
    {
        ScrollBody* body;
        Rect band;
        long content, viewport;
        double pos;
        void delegate(double) @system moveTo;
    }

    // The bar of pane `pane` — none: the top surface's.
    private bool barTarget(PaneId pane, out BarTarget t) @system
    {
        if (pane == PaneId.init)
        {
            Layer l;
            auto sb = surfaces.topScrolling(l);
            if (sb is null || sb.barNode >= l.frames.length)
                return false;
            const r = l.frames[sb.barNode].rect;
            t = BarTarget(sb, Rect(l.x + r.x * l.cellW, l.y + r.y * l.cellH,
                r.width * l.cellW, r.height * l.cellH), sb.content, sb.viewport,
                sb.motion.pos, (double p) { sb.barTo(p); });
            return true;
        }
        if (auto tv = pool.byId(pane))
        {
            auto b = boxOf(pane);
            if (b is null)
                return false;
            const sb = tv.scrollback();
            if (sb.total <= sb.len)
                return false;
            t = BarTarget(paneBar(pane), barBand(*b), sb.total, sb.len, tv.scrollPos(),
                (double p) { tv.scrollTo(p); });
            return true;
        }
        if (auto v = viewer(pane))
        {
            Rect band;
            long content, view;
            if (!v.barGeometry(band, content, view))
                return false;
            t = BarTarget(&v.scroller, band, content, view, v.motion.pos,
                (double p) { v.barTo(p); });
            return true;
        }
        return false;
    }

    // The pane whose box holds window pixel (`x`, `y`), padding included.
    private PaneId paneUnder(int x, int y) const @safe pure nothrow @nogc
    {
        auto b = boxAt(x, y);
        return b !is null ? b.id : PaneId.init;
    }

    /// Whether the opener's `⋯` was tapped since the last call: the embedder
    /// opens its touch guide (`TSS16`), as it does for `MENU`.
    bool takeGuideRequest() @safe pure nothrow @nogc
    {
        const r = guideRequested;
        guideRequested = false;
        return r;
    }

    private bool guideRequested;

    /// Whether a divider (`TSS10`) or a floating pane's frame is held.
    bool draggingDivider() const @safe pure nothrow @nogc => dragging >= 0 || floatDrag.isHeld;

    private bool touchWasDown;
    private int touchX, touchY; // the last contact while down

    /**
    A divider drag (`TSS10`): a press on a divider (or within a few pixels of
    it) picks it up, moving shows where it would land, and the release
    resizes the split — once, so each program sees one settled size rather
    than one per frame. A press where a divider across meets one down (a
    junction: ┼ ├ ┤ ┬ ┴) picks up both, and the drag moves each along its
    own axis. `slop` widens a divider's target: a few pixels for a mouse, a
    finger's width on a touch screen. A press on a revealed toolbar is the
    toolbar's.
    */
    private void dragDivider(int mx, int my, bool down, bool pressed, int slop = 4) @system
    {
        if (dragging < 0 && dragFloat(mx, my, down, pressed, slop))
            return;

        int along(in DividerFrame d) const => d.axis == Axis.x
            ? (mx - panesArea.x) / cellW : (my - panesArea.y) / cellH;

        if (dragging < 0)
        {
            // A surface captures the pointer (the key guide over a split):
            // what is under it is not there to be resized (`TSS10`).
            if (!pressed || toolbarLayer.contains(mx, my) || surfaces.modal || isFloatAt(mx, my))
                return;
            dividersNear(dividers, dividerRects, mx, my, slop, dragging, draggingCross);
            if (dragging < 0)
            {
                dragging = draggingCross;
                draggingCross = -1;
            }
            if (dragging >= 0)
            {
                dragPos = dividerAt(dividers[dragging]);
                dragSides = sidesOf(dividers[dragging]);
            }
            if (draggingCross >= 0)
            {
                dragCrossPos = dividerAt(dividers[draggingCross]);
                dragCrossSides = sidesOf(dividers[draggingCross]);
            }
            return;
        }
        const d = dividers[dragging];
        const pos = dividerClamp(d, along(d));
        if (pos != dragPos)
        {
            dragPos = pos;
            repaint = true;
        }
        int crossPos;
        if (draggingCross >= 0)
        {
            crossPos = dividerClamp(dividers[draggingCross], along(dividers[draggingCross]));
            if (crossPos != dragCrossPos)
            {
                dragCrossPos = crossPos;
                repaint = true;
            }
        }
        if (down)
            return;
        dragging = -1;
        repaint = true; // the preview goes, wherever it was
        if (moveDivider(d, pos))
            dirty = true;
        if (draggingCross >= 0)
        {
            const c = dividers[draggingCross];
            draggingCross = -1;
            if (moveDivider(c, crossPos))
                dirty = true;
        }
    }

    private bool isFloatAt(int x, int y) const @safe pure nothrow @nogc
    {
        auto b = boxAt(x, y);
        return b !is null && b.layer;
    }

    /**
    The dividers within `slop` of (`mx`, `my`): the nearest one down the
    screen (`across`, a horizontal-axis split) and the nearest one across
    it (`down`); -1 for none. Both at a junction.
    */
    static void dividersNear(in DividerFrame[] dividers, in Rect[] dividerRects, int mx,
        int my, int slop, out ptrdiff_t across,
        out ptrdiff_t down) @safe pure nothrow @nogc
    {
        across = down = -1;
        int bestAcross = int.max, bestDown = int.max;
        foreach (i, r; dividerRects)
        {
            if (!contains(Rect(r.x - slop, r.y - slop, r.width + 2 * slop, r.height + 2 * slop),
                mx, my))
                continue;
            if (dividers[i].axis == Axis.x)
            {
                const dist = mx < r.x ? r.x - mx : mx - r.x;
                if (dist < bestAcross)
                {
                    bestAcross = dist;
                    across = i;
                }
            }
            else
            {
                const dist = my < r.y ? r.y - my : my - r.y;
                if (dist < bestDown)
                {
                    bestDown = dist;
                    down = i;
                }
            }
        }
    }

    /// What a divider offers under (`x`, `y`) — the pointer shape a desktop
    /// shows there: none, resize across, resize down, or both at a junction.
    DividerHover dividerHover(int x, int y, int slop = 4) const @safe pure nothrow @nogc
    {
        if (dragging >= 0)
            return draggingCross >= 0 ? DividerHover.both
                : dividers[dragging].axis == Axis.x
                    ? DividerHover.across : DividerHover.down;
        if (toolbarLayer.contains(x, y) || surfaces.modal || isFloatAt(x, y))
            return DividerHover.none;
        ptrdiff_t a, d;
        dividersNear(dividers, dividerRects, x, y, slop, a, d);
        return a >= 0 && d >= 0 ? DividerHover.both : a >= 0 ? DividerHover.across
            : d >= 0 ? DividerHover.down : DividerHover.none;
    }

    private Rect panelRect; // where the tree opens

    /// Pane `id`'s box this frame, or null when it is not shown.
    private const(PaneBox)* boxOf(PaneId id) const @safe pure nothrow @nogc
    {
        foreach (ref b; boxes)
            if (b.id == id)
                return &b;
        return null;
    }

    // The rule drawn for divider rect `d` (a boundary: zero wide across its
    // axis) `width` px thick, centred on it.
    static Rect ruleRect(in Rect d, Axis axis, int width) @safe pure nothrow @nogc
        => axis == Axis.x
            ? Rect(d.x - width / 2, d.y, width, d.height)
            : Rect(d.x, d.y - width / 2, d.width, width);

    /// The band a pane's overlay bar is drawn in (`SCV13`): its right
    /// padding, beside the text, for the text's height.
    static Rect barBand(in PaneBox b) @safe pure nothrow @nogc
    {
        const right = b.content.x + b.content.width;
        return Rect(right, b.content.y, b.outer.x + b.outer.width - right, b.content.height);
    }

    // The panes' bars (`SCV13`, `SCV14`): each a scroller's bar — adopted,
    // hovered, held, faded — whose position is the pane's scrollback.
    private ScrollBody[PaneId] paneBars;
    private double[PaneId] paneBarPos;     // where each was last frame

    // Pane `id`'s bar, adopting this frame's capabilities.
    private ScrollBody* paneBar(PaneId id) @safe
    {
        auto pb = &paneBars.require(id, ScrollBody.init);
        pb.adopt(target, input);
        pb.thinOnTouch = !wideBars;
        return pb;
    }

    // A viewer pane's scroller takes this frame's capabilities, as a pane's
    // bar does (`SCV14`): its user's touch width included.
    private void adoptViewer(DocViewPane* v) @safe
    {
        v.scroller.adopt(target, input);
        v.scroller.thinOnTouch = !wideBars;
    }

    // A terminal pane's overlay bar, where its scrollback is — fraction
    // included, so the thumb slides with the rows (`SCV13`) — in the theme's
    // thumb colours, lit under the pointer and pressed while held (`SCV14`).
    private void paintPaneBar(C)(ref C c, in PaneBox b, TerminalView* tv) @system
    {
        import sparkles.ui.canvas : Scrollbar;

        const sb = tv.scrollback();
        if (sb.total <= sb.len)
            return;
        const drawn = paneScrollbar(*paneBar(b.id), theme, sb.total, sb.len, tv.scrollPos());
        static if (__traits(compiles, c.scrollbarPx(barBand(b), drawn)))
            c.scrollbarPx(barBand(b), drawn);
        else
        {
            const band = barBand(b);
            Scrollbar cellBar = drawn;
            cellBar.rect = Rect(band.x / cellW, band.y / cellH, 1,
                band.height / cellH);
            c.scrollbar(cellBar);
        }
    }

    /// The scrollback bar `bar` paints over `total` rows, `len` shown from
    /// row `pos` (fraction included): the theme's thumb, lit under the
    /// pointer with its track, pressed while held (`SCV13`, `SCV14`).
    static auto paneScrollbar(in ScrollBody bar, in ChromeTheme theme, long total, long len,
        double pos) @safe pure nothrow @nogc
    {
        import sparkles.ui.canvas : RuleEdge, Scrollbar;
        import sparkles.ui.components.chrome : fracByte;
        import sparkles.ui.style : InteractionState, resolveSlot, StateSet;

        const whole = cast(long) pos;
        const states = bar.held ? StateSet.of(InteractionState.pressed)
            : bar.lit ? StateSet.of(InteractionState.hover) : StateSet.init;
        const thumb = resolveSlot(theme.palette, Slot.thumb, theme.fg, theme.bg, states);
        const track = resolveSlot(theme.palette, Slot.track, theme.fg, theme.bg);
        return Scrollbar(
            content: cast(int) total,
            viewport: cast(int) len,
            offset: cast(int) whole,
            offsetFrac: fracByte(cast(float)(pos - whole)),
            fg: thumb.fg,
            fgAlpha: thumb.fgAlpha,
            trackColor: track.fg,
            trackAlpha: track.fgAlpha,
            trackLit: bar.lit,
            edge: RuleEdge.right,
            expandPercent: bar.expandPercent,
            fadePercent: bar.fadePercent,
        );
    }

    private static bool contains(in Rect r, int x, int y) @safe pure nothrow @nogc
        => x >= r.x && x < r.x + r.width && y >= r.y && y < r.y + r.height;

    /// The headers, frames and the revealed toolbar (`TSS11`).
    private void placeChrome() @system
    {
        paneChromeLayers.length = 0;
        floatChromeLayers.length = 0;
        toolbarLayer = Layer.init;
        foreach (ref b; boxes)
        {
            const cols = b.outer.width / cellW, rows = b.outer.height / cellH;
            if (b.layer)
                floatChromeLayers ~= place(paneFrame(headerTitle(b.id), b.focused, cols, rows),
                    cols, rows, b.outer.x, b.outer.y, cellW, cellH, Place.top);
            if (b.layer && paneChrome != PaneChrome.reveal)
                continue;
            final switch (paneChrome)
            {
                case PaneChrome.reveal:
                    // Inset by the pane's padding, clear of the dividers on
                    // its edges, so a press beside the toolbar still grabs
                    // a divider and one on it is the toolbar's.
                    if (b.id == revealed)
                    {
                        const tcols = (b.outer.width - 2 * padX) / cellW;
                        auto spec = ws.spec(b.id);
                        const remote = spec !is null && spec.remote && rexAttached && rex !is null;
                        const owned = remote && rexClientId.length && spec.rexOwner == rexClientId;
                        toolbarPane = b.id;
                        toolbarLayer = place(paneToolbar(
                            hits.block(toolbarKey(b.id), ToolAction.max + 1),
                            headerTitle(b.id), paneDetail(b.id),
                            labels, theme.targetRows, tcols, remote, owned), tcols, rows,
                            b.outer.x + (b.outer.width - tcols * cellW) / 2,
                            b.outer.y + padTop + (b.layer ? cellH : 0),
                            cellW, cellH, Place.top);
                    }
                    break;
                case PaneChrome.header:
                    paneChromeLayers ~= place(paneHeader(headerTitle(b.id), paneDetail(b.id),
                        b.focused, cols), cols, 1, b.outer.x, b.outer.y, cellW, cellH, Place.top);
                    break;
                case PaneChrome.framed:
                    paneChromeLayers ~= place(paneFrame(headerTitle(b.id), b.focused, cols, rows),
                        cols, rows, b.outer.x, b.outer.y, cellW, cellH, Place.top);
                    break;
            }
        }
    }

    /// What a pane is called: the user's pin, the program's title, the program.
    string paneTitle(PaneId id) @system
    {
        if (auto s = ws.spec(id))
            if (s.titlePin.length)
                return s.titlePin;
        if (auto v = viewer(id))
            return owned(titles, id, v.title);
        if (auto tv = pool.byId(id))
            if (tv.title.length)
                return owned(titles, id, tv.title);
        return programName(id);
    }

    // The tab tree asks for every pane's title and icon on each frame it
    // builds; a pane's text rarely changes between them, so the last copy is
    // reused until it does.
    private string[PaneId] titles, icons;
    private static string owned(ref string[PaneId] copies, PaneId id, scope const(char)[] now) @safe
    {
        if (auto last = id in copies)
            if (*last == now)
                return *last;
        return copies[id] = now.idup;
    }

    /// The line under a pane's title: how it ended, or where it is.
    private string paneDetail(PaneId id) @system
    {
        import std.conv : text;

        if (auto tv = pool.byId(id))
            if (tv.s.childExited && tv.s.childReaped)
                return tv.s.childStatus == 0 ? "exited" : text("exited ", tv.s.childStatus);
        if (auto s = ws.spec(id))
            return homeShortened(s.cwd);
        return null;
    }

    private static string homeShortened(string path) @safe
    {
        import std.process : environment;

        // Read once: every frame that builds the tab tree shortens each
        // pane's directory.
        static string home;
        static bool read;
        if (!read)
        {
            home = environment.get("HOME");
            read = true;
        }
        return shortenHome(path, home);
    }

    /// `path` with a leading `home` directory written `~`; a sibling that
    /// only shares the prefix (`/home/ann-old` beside `/home/ann`) stays.
    static string shortenHome(string path, string home) @safe pure nothrow
    {
        if (home.length && path.length >= home.length && path[0 .. home.length] == home
            && (path.length == home.length || path[home.length] == '/'))
            return "~" ~ path[home.length .. $];
        return path;
    }

    private bool isRemotePane(PaneId id) @safe pure nothrow
    {
        auto spec = ws.spec(id);
        return spec !is null && spec.remote;
    }

    /// The tabs and panes, as the opener and the tree show them (`TSS12`).
    TreeTab[] treeTabs(bool compact = false) @system
    {
        TreeTab[] tabs;
        foreach (ti, ref t; ws.tabs)
        {
            TreeTab tab;
            Indicator strongest;
            tab.current = ti == ws.current;
            foreach (id; ws.panesOf(ti))
            {
                TreePane p;
                p.id = id;
                p.title = paneTitle(id);
                if (programStatus.showInTabs && (rexShowsActivity || !isRemotePane(id)))
                {
                    const mark = indicator(id);
                    p.title = mark.decorate(p.title);
                    if (mark.rank > strongest.rank)
                        strongest = mark;
                }
                auto tv = pool.byId(id);
                p.icon = tv !is null && tv.icon.length ? owned(icons, id, tv.icon) : "❯";
                p.detail = paneDetail(id);
                p.focused = tab.current && id == ws.focused;
                p.failed = tv !is null && tv.s.childExited && tv.s.childStatus != 0;
                // Unseen notifications mark the pane and count on its tab (`TPG11`).
                const unseen = notifications.unseenFrom(id);
                p.unread = unseen != 0;
                tab.unread += unseen;
                tab.panes ~= p;
            }
            const lead = t.focused ? t.focused : (tab.panes.length ? tab.panes[0].id : 0);
            tab.title = t.titlePin.length ? t.titlePin : lead ? paneTitle(lead) : "tab";
            tab.title = strongest.decorate(tab.title);
            foreach (ref p; tab.panes)
                if (p.id == lead)
                    tab.icon = p.icon;
            // The narrow rail has no title. The tree and pill retain the
            // program's own icon, with the full status beside the title.
            if (compact && strongest.rank)
                tab.icon = strongest.glyph;
            tabs ~= tab;
        }
        return tabs;
    }

    private GlobalNode[] localTreeNodes() @system
    {
        import std.conv : text;

        GlobalNode root;
        root.kind = GlobalNodeKind.localRoot;
        root.title = "Local";
        root.icon = "⌂";
        root.badge = rexAttached || hasLocalWorkspace ? "saved" : "active";
        root.current = !rexAttached && !hasLocalWorkspace;
        root.searchText = "local workspace native tabs panes";
        if (!rexAttached && !hasLocalWorkspace)
        {
            foreach (ti, ref t; treeTabs())
            {
                if (t.panes.length == 1)
                {
                    const p = t.panes[0];
                    GlobalNode node;
                    node.kind = GlobalNodeKind.localPane;
                    node.title = t.title;
                    node.icon = t.icon;
                    node.badge = (p.unread ? "● " : "") ~ p.detail;
                    node.searchText = p.title ~ " " ~ p.detail;
                    node.current = t.current;
                    node.focused = p.focused;
                    node.failed = p.failed;
                    node.unread = p.unread;
                    node.tabIndex = ti;
                    node.paneId = p.id;
                    root.children ~= node;
                }
                else
                {
                    GlobalNode tn;
                    tn.kind = GlobalNodeKind.localTab;
                    tn.title = t.title;
                    tn.icon = t.icon;
                    tn.badge = (t.unread ? "● " : "") ~ text(t.panes.length, " panes");
                    tn.current = t.current;
                    tn.unread = t.unread != 0;
                    tn.tabIndex = ti;
                    tn.searchText = t.title;
                    foreach (ref p; t.panes)
                    {
                        GlobalNode node;
                        node.kind = GlobalNodeKind.localPane;
                        node.title = p.title;
                        node.icon = p.icon;
                        node.badge = (p.unread ? "● " : "") ~ p.detail;
                        node.searchText = p.title ~ " " ~ p.detail;
                        node.focused = p.focused;
                        node.failed = p.failed;
                        node.unread = p.unread;
                        node.tabIndex = ti;
                        node.paneId = p.id;
                        tn.children ~= node;
                    }
                    root.children ~= tn;
                }
            }
        }
        else
        {
            foreach (ti, ref t; localWorkspace.tabs)
            {
                const ids = t.layout.panes();
                GlobalNode[] panes;
                foreach (id; ids)
                {
                    PaneSpec* spec;
                    foreach (ref p; localWorkspace.panes)
                        if (p.id == id)
                        if (p.id == id)
                        {
                            spec = &p;
                            break;
                        }
                    GlobalNode node;
                    node.kind = GlobalNodeKind.localPane;
                    node.title = spec !is null ? savedPaneTitle(*spec) : "pane";
                    node.icon = spec !is null && spec.document.length ? "≡" : "❯";
                    node.badge = spec !is null ? savedPaneDetail(*spec) : "";
                    node.searchText = node.title ~ " " ~ node.badge;
                    node.tabIndex = ti;
                    node.paneId = id;
                    panes ~= node;
                }
                if (panes.length == 1)
                {
                    auto node = panes[0];
                    node.title = t.titlePin.length ? t.titlePin : node.title;
                    root.children ~= node;
                }
                else
                {
                    GlobalNode tn;
                    tn.kind = GlobalNodeKind.localTab;
                    tn.title = t.titlePin.length ? t.titlePin
                        : (panes.length ? panes[0].title : "tab");
                    tn.icon = panes.length ? panes[0].icon : "❯";
                    tn.badge = text(panes.length, panes.length == 1 ? " pane" : " panes");
                    tn.tabIndex = ti;
                    tn.searchText = tn.title;
                    tn.children = panes;
                    root.children ~= tn;
                }
            }
        }
        return [root];
    }

    private static string savedPaneTitle(const ref PaneSpec spec) @system
    {
        if (spec.titlePin.length)
            return spec.titlePin;
        if (spec.document.length)
            return spec.document;
        if (spec.command.length)
            return spec.command;
        return "shell";
    }

    private static string savedPaneDetail(const ref PaneSpec spec) @system
    {
        if (spec.document.length)
            return spec.document;
        return spec.cwd.length ? homeShortened(spec.cwd) : "";
    }

    private GlobalNode[] rexHostNodes() @system
    {
        import std.conv : text;

        GlobalNode[] hosts;
        foreach (ref h; rexCatalogs)
        {
            GlobalNode hn;
            hn.kind = GlobalNodeKind.host;
            hn.title = h.spec.label.length ? h.spec.label : h.spec.id;
            hn.icon = h.connected ? "◉" : "○";
            hn.badge = h.connected ? "connected" : h.error.length ? h.error
                : h.spec.isOnDemand ? "on demand" : "offline";
            hn.failed = !h.connected && h.error.length > 0;
            hn.hostId = h.spec.id;
            hn.current = rexAttached && rex !is null && rex.hostId == h.spec.id;
            hn.searchText = h.spec.id ~ " " ~ h.spec.label ~ " "
                ~ h.spec.endpoint.toString ~ " " ~ h.error;
            const activeHost = hn.current;
            foreach (ref s; h.sessions)
            {
                const(RexSessionView)* vp = s.sessionId in h.views;
                GlobalNode sn;
                sn.kind = GlobalNodeKind.session;
                sn.title = s.label.length ? s.label
                    : (vp !is null && vp.label.length ? vp.label : s.sessionId);
                sn.icon = "▤";
                sn.hostId = h.spec.id;
                sn.sessionId = s.sessionId;
                sn.current = activeHost && rexSessionId == s.sessionId;
                sn.searchText = s.sessionId ~ " " ~ s.label;
                if (vp is null)
                    sn.badge = "loading";
                else
                {
                    const view = *vp;
                    sn.badge = text(view.windows.length,
                        view.windows.length == 1 ? " window" : " windows");
                    foreach (ref w; view.windows)
                    {
                        GlobalNode wn;
                        wn.kind = GlobalNodeKind.window;
                        wn.title = w.label.length ? w.label : w.windowId;
                        wn.icon = "▭";
                        wn.hostId = h.spec.id;
                        wn.sessionId = s.sessionId;
                        wn.windowId = w.windowId;
                        wn.current = sn.current && view.activeWindowId == w.windowId;
                        wn.searchText = w.windowId ~ " " ~ w.label;
                        bool[string] seen;
                        foreach (ref layer; w.layers)
                            foreach (ref b; layer.blocks)
                            {
                                if ((b.blockId in seen) !is null)
                                    continue;
                                seen[b.blockId] = true;
                                GlobalNode pn;
                                pn.kind = GlobalNodeKind.pane;
                                pn.title = b.label.length ? b.label : b.blockId;
                                pn.icon = b.isTerminal() ? "❯" : "▤";
                                pn.badge = !b.available
                                    ? (b.availabilityReason.length ? b.availabilityReason : "unavailable")
                                    : "";
                                pn.failed = !b.available;
                                pn.hostId = h.spec.id;
                                pn.sessionId = s.sessionId;
                                pn.windowId = w.windowId;
                                pn.blockId = b.blockId;
                                pn.focused = sn.current && view.activeWindowId == w.windowId
                                    && w.focusedBlockId == b.blockId;
                                pn.searchText = b.blockId ~ " " ~ b.label ~ " " ~ b.creatorName
                                    ~ " " ~ b.flavor ~ " " ~ b.owner ~ " " ~ b.availabilityReason;
                                wn.children ~= pn;
                            }
                        wn.badge = text(wn.children.length,
                            wn.children.length == 1 ? " pane" : " panes");
                        sn.children ~= wn;
                    }
                }
                hn.children ~= sn;
            }
            if (!h.connected && h.sessions.length)
                hn.badge ~= " · cached";
            hosts ~= hn;
        }
        return hosts;
    }

    /// The local workspace and every configured host for the global tree.
    GlobalNode[] globalTree() @system
    {
        auto nodes = localTreeNodes();
        nodes ~= rexHostNodes();
        return nodes;
    }

    private void pickGlobalNode(GlobalNode node) @system
    {
        final switch (node.kind)
        {
            case GlobalNodeKind.localRoot:
                if (rexAttached || hasLocalWorkspace)
                    detachRex();
                repaint = true;
                break;
            case GlobalNodeKind.localTab:
                if (rexAttached || hasLocalWorkspace)
                    detachRex();
                cast(void) ws.selectTab(node.tabIndex);
                dirty = true;
                repaint = true;
                break;
            case GlobalNodeKind.localPane:
                if (rexAttached || hasLocalWorkspace)
                    detachRex();
                if (node.paneId)
                    cast(void) ws.focusPane(node.paneId);
                dirty = true;
                repaint = true;
                break;
            case GlobalNodeKind.host:
                attachRexHost(node.hostId, null, null, null);
                repaint = true;
                break;
            case GlobalNodeKind.session:
                attachRexHost(node.hostId, node.sessionId, null, null);
                repaint = true;
                break;
            case GlobalNodeKind.window:
                attachRexHost(node.hostId, node.sessionId, node.windowId, null);
                repaint = true;
                break;
            case GlobalNodeKind.pane:
                attachRexHost(node.hostId, node.sessionId, node.windowId, node.blockId);
                repaint = true;
                break;
        }
    }

    private void newTabFromTree() @system
    {
        if (rexAttached && rex !is null)
        {
            rex.newTab();
            return;
        }
        Refusal why;
        refreshCwds();
        const from = ws.spec(ws.focused);
        const id = ws.newTab(from !is null ? from.cwd : null, null, why);
        if (id)
            cast(void) create(id);
        dirty = true;
        repaint = true;
    }

    /// Opens `uri` if its scheme is allowed (`TPR6`); otherwise says why not.
    void open(string uri) @system
    {
        version (Android)
            enum android = true;
        else
            enum android = false;
        if (canOpen(uri, linkSchemes, android))
            openUri(uri);
        else
            surfaces.toast("Not opened: " ~ (schemeOf(uri).length ? schemeOf(uri) : "this")
                ~ " links are not in links.schemes");
    }

    /**
    A tap (or, `longPress`, a long-press) at pixel (`x`, `y`) on a link: what
    `links.tap` or `links.longPress` says (`TPR5`) — the confirmation
    (L1/L2), opening at once, or nothing (the gesture falls through). True
    when the link took the gesture.
    */
    bool tapLink(int x, int y, bool longPress) @system
    {
        import sparkles.terminal_view.component : LinkSpan;

        const action = longPress ? linkLongPress : linkTap;
        if (action == LinkAction.off)
            return false;
        int left, top;
        const id = paneAt(x, y, left, top);
        auto tv = id ? pool.byId(id) : null;
        LinkSpan link;
        if (tv is null || !tv.linkAt((x - left) / cellW, (y - top) / cellH, link))
            return false;
        if (action == LinkAction.open)
        {
            open(link.uri);
            return true;
        }
        version (Android)
            enum android = true;
        else
            enum android = false;
        const where = Rect(left + link.startCol * cellW, top + link.row * cellH,
            (link.endCol - link.startCol + 1) * cellW, cellH);
        const spec = ws.spec(id);
        auto self = &this;
        surfaces.push(new LinkConfirm(link.uri, link.hyperlink,
            canOpen(link.uri, linkSchemes, android), android,
            spec !is null ? homeShortened(spec.cwd) : null, where, (string text) {
                self.setClipboard(text);
                self.surfaces.toast("Copied");
            }));
        repaint = true;
        return true;
    }

    /// Opens the global tree of local tabs/panes and every Rex host, or closes it.
    void toggleTree() @system
    {
        if (surfaces.stack.length && cast(GlobalTree) surfaces.stack[$ - 1] !is null)
        {
            surfaces.cancel();
            return;
        }
        auto self = &this;
        auto tree = new GlobalTree(() => self.globalTree(), (GlobalNode node) {
            self.pickGlobalNode(node);
        }, () {
            self.newTabFromTree();
        });
        tree.clipboard(pageClipboard((string text) { self.setClipboard(text); }));
        surfaces.push(tree);
        repaint = true;
    }

    /// Opens the session switcher (`TRX8`), or closes it when open.
    void openSessions() @system
    {
        if (surfaces.stack.length && cast(SessionPicker) surfaces.stack[$ - 1] !is null)
        {
            surfaces.cancel();
            return;
        }
        if (rex is null)
        {
            surfaces.toast("no Rex host configured");
            return;
        }
        if (!rexAttached)
        {
            string msg;
            if (rexConnected)
                msg = "connected to Rex host " ~ rex.hostId ~ ", but no session is attached";
            else
            {
                msg = "not connected to Rex host " ~ rex.hostId
                    ~ " (" ~ rex.endpoint.toString ~ ")";
                if (rexLastError.length)
                    msg ~= ": " ~ rexLastError;
            }
            surfaces.toast(msg);
            return;
        }
        if (!rexConnected)
            surfaces.toast("Rex host " ~ rex.hostId ~ " disconnected; showing last sessions");
        rex.listSessions();
        auto self = &this;
        surfaces.push(new SessionPicker(() => self.sessionEntries(),
            (string id) {
                if (self.rex !is null && id.length)
                    self.rex.attachSession(id);
            }, () {
                if (self.rex !is null)
                    self.rex.newSession();
            }));
        repaint = true;
    }

    private SessionEntry[] sessionEntries() @system
    {
        SessionEntry[] entries;
        bool foundCurrent;
        foreach (ref s; rexSessions)
        {
            const current = s.sessionId == rexSessionId;
            if (current)
                foundCurrent = true;
            entries ~= SessionEntry(s.sessionId, s.label.length ? s.label : s.sessionId, current);
        }
        if (!foundCurrent && rexSessionId.length)
            entries ~= SessionEntry(rexSessionId,
                rexSessionLabel.length ? rexSessionLabel : rexSessionId, true);
        return entries;
    }

    /**
    Paints the opener, every shown pane at its box, the dividers, the panes'
    chrome, the exit prompts and — unless `withSurfaces` is false — the
    surfaces. An embedder that draws over the panes itself (the selection's
    handles, the Autofill chip) passes false and calls $(LREF paintSurfaces)
    after, so a page or a menu stays on top of them.
    */
    void paint(H)(ref H h, in Rect, RgbColor divider, RgbColor accent,
        bool withSurfaces = true) @system
    {
        import chrome : fillPixels;

        // Keep pumping sessions in frame(), but skip painting through a page.
        if (surfaces.coversWorkspace)
        {
            if (withSurfaces)
                paintSurfaces(h);
            return;
        }

        void fill(int x, int y, int w, int ht, RgbColor c) { fillPixels(h, x, y, w, ht, c); }

        // The opener's band to the window's edges, and its rule — the extra
        // keys' thickness — along the side that faces the panes.
        const pill = usesPill(tabsOpener, phonePortrait);
        fill(openerRect.x, openerRect.y, openerRect.width, openerRect.height,
            theme.slotFill(pill ? Slot.surfaceSunken : Slot.chrome));
        paintLayer(h, openerLayer, theme);
        const rule = theme.slotInk(Slot.border);
        if (pill)
            fill(openerRect.x, openerRect.y + openerRect.height - ruleWidth,
                openerRect.width, ruleWidth, rule);
        else
            fill(openerRect.x + openerRect.width - ruleWidth, openerRect.y, ruleWidth,
                openerRect.height, rule);
        auto canvas = h.canvas;
        // Each pane's background fills its whole box, so its padding reads as
        // part of the pane, not as a margin around it.
        void paintBox(const ref PaneBox b)
        {
            if (auto tv = pool.byId(b.id))
            {
                if (b.id in reviewing)
                    return;
                fill(b.outer.x, b.outer.y, b.outer.width, b.outer.height, tv.background);
                tv.paintPanePx(h, b.content.x, b.content.y, b.content.width, b.content.height);
                paintPaneBar(canvas, b, tv);
            }
            else if (auto v = viewer(b.id))
            {
                fill(b.outer.x, b.outer.y, b.outer.width, b.outer.height, viewerBg);
                // The overlay bar in the pane's right padding (`SCV13`).
                adoptViewer(v); // the host's target and pointer (`SCV14`)
                const right = b.content.x + b.content.width;
                const band = Rect(right, b.content.y, b.outer.x + b.outer.width - right,
                    b.content.height);
                // The native canvas draws in device pixels at the cells the
                // panes are laid out in; raylib's knows its own.
                static if (is(typeof(canvas) == P*, P))
                    v.paint(canvas, cellW, cellH, b.content.x, b.content.y, b.content.width,
                        b.content.height, focused: b.focused, barBand: band);
                else
                    v.paint(canvas, b.content.x, b.content.y, b.content.width,
                        b.content.height, focused: b.focused, barBand: band);
            }
        }

        foreach (ref b; boxes)
            if (!b.layer)
                paintBox(b);
        // A rule on each boundary, `ruleWidth` thick either way.
        foreach (i, ref d; dividerRects)
        {
            const r = ruleRect(d, dividers[i].axis, ruleWidth);
            fill(r.x, r.y, r.width, r.height, divider);
        }
        // Where a dragged divider would land.
        void preview(ptrdiff_t i, int pos)
        {
            if (i < 0)
                return;
            const d = dividers[i];
            const r = dividerRects[i];
            const thick = ruleWidth * 2 + 1;
            if (d.axis == Axis.x)
                fill(panesArea.x + pos * cellW - thick / 2, r.y, thick, r.height, accent);
            else
                fill(r.x, panesArea.y + pos * cellH - thick / 2, r.width, thick, accent);
        }
        if (dragging >= 0)
        {
            preview(dragging, dragPos);
            preview(draggingCross, dragCrossPos);
        }
        foreach (ref l; paneChromeLayers)
            paintLayer(h, l, theme);
        // The floating panes, back to front, each with its frame.
        size_t floating;
        foreach (ref b; boxes)
            if (b.layer)
            {
                paintBox(b);
                if (floating < floatChromeLayers.length)
                    paintLayer(h, floatChromeLayers[floating++], theme);
            }
        if (floatDrag.isHeld)
        {
            const r = pixelsOf(floatDrag.to);
            const thick = ruleWidth * 2 + 1;
            fill(r.x, r.y, r.width, thick, accent);
            fill(r.x, r.y + r.height - thick, r.width, thick, accent);
            fill(r.x, r.y, thick, r.height, accent);
            fill(r.x + r.width - thick, r.y, thick, r.height, accent);
        }
        // `reveal`: the focused pane's accent corner, with more than one pane.
        if (paneChrome == PaneChrome.reveal && boxes.length > 1)
            foreach (ref b; boxes)
                if (b.focused && !b.layer)
                {
                    const len = cornerPx > cellH ? cornerPx : cellH > 6 ? cellH : 6;
                    const w = cornerThickPx > 3 ? cornerThickPx : 3;
                    fill(b.outer.x, b.outer.y, len, w, accent);
                    fill(b.outer.x, b.outer.y, w, len, accent);
                }
        foreach (ref l; banners)
            paintLayer(h, l, theme);
        paintLayer(h, toolbarLayer, theme);
        if (withSurfaces)
            paintSurfaces(h);
    }

    /// ditto — the toasts, then the surface stack, bottom to top.
    void paintSurfaces(H)(ref H h) @system => surfaces.paint(h, theme);

    /// Whether a full-screen page is up (D49): the embedder then hides what
    /// it draws beside the workspace, such as the extra keys.
    bool pageShown() @safe => surfaces.pageShown;

    /**
    Lays out the exit prompt of every shown pane that keeps one, along the
    bottom of its content (`TSS2`, mockup E1).
    */
    private void placeBanners() @system
    {
        import exit_banner : ExitControl, exitBanner, exitBannerKey, ExitInfo;

        banners = null;
        foreach (ref b; boxes)
        {
            const kept = b.id in prompting;
            auto tv = pool.byId(b.id);
            if (kept is null || tv is null)
                continue;
            const spec = ws.spec(b.id);
            ExitInfo info;
            info.status = tv.s.childStatus;
            info.command = spec !is null && spec.command.length ? spec.command : shellName();
            info.cwd = spec !is null ? spec.cwd : null;
            if (auto s = b.id in started)
                info.started = *s;
            if (auto e = b.id in ended)
                info.ended = *e;
            const open = (b.id in expanded) !is null;
            // The command wraps across the pane and takes at most half of it;
            // a longer one scrolls (`TSS2`).
            import exit_banner : commandLines, commandScroll;

            const wrapCols = b.cols - 2;
            const commandRows = b.rows / 2 - 3 > 3 ? b.rows / 2 - 3 : 3;
            const scroll = cast(int) commandScroll(commandLines(info.command, wrapCols).length,
                commandRows, bannerScroll.get(b.id, 0));
            bannerScroll[b.id] = scroll;
            const ids = hits.block(exitBannerKey(b.id), ExitControl.max + 1);
            banners[b.id] = place(exitBanner(info, ids, open, *kept, labels, theme.targetRows,
                wrapCols, commandRows, scroll),
                b.cols, b.rows, b.content.x, b.content.y, cellW, cellH, Place.bottom);
        }
    }

    /**
    Lays out the surfaces for this frame; a confirmation anchors at the
    focused pane's cursor line (`TCF10`), the tree in its panel (`TSS13`).
    */
    private void placeSurfaces(in Rect area) @system
    {
        SurfaceContext ctx = {area: panesArea, cellW: cellW, cellH: cellH, labels: labels,
            style: overlayStyle, targetRows: theme.targetRows, target: target, input: input,
            panelArea: panelRect, panelFull: !usesPill(tabsOpener, phonePortrait),
            ruleWidth: ruleWidth,
            pageArea: area, wideBars: wideBars};
        if (auto tv = focusedView())
            if (auto b = boxOf(ws.focused))
            {
                const c = tv.cursor;
                if (c.inViewport)
                    ctx.subject = Rect(b.content.x, b.content.y + c.y * cellH, b.content.width,
                        cellH);
            }
        surfaces.place(ctx, hits);
    }

    /// Who is running in pane `id`: its foreground program, else its title.
    private string programName(PaneId id) @system
    {
        auto tv = pool.byId(id);
        if (tv is null)
            return "a program";
        const p = tv.foregroundProcessName;
        return p.length ? p.idup : tv.title.length ? tv.title.idup : "a program";
    }

    /// "Tab 'nvim', pane 2" — where pane `id` is, for a confirmation.
    private string paneWhere(PaneId id) @system
    {
        import std.conv : text;

        auto w = workspaceOf(id);
        if (w is null)
            return "A pane";
        const t = w.tabOf(id);
        if (t == size_t.max)
            return "A pane";
        const panes = w.panesOf(t);
        size_t n = 1;
        foreach (i, p; panes)
            if (p == id)
                n = i + 1;
        return text("Tab \"", tabTitle(id), "\", pane ", n);
    }

    /// The title of the tab pane `id` is in: its pinned title, else its first
    /// pane's program.
    private string tabTitle(PaneId id) @system
    {
        auto w = workspaceOf(id);
        if (w is null)
            return null;
        const t = w.tabOf(id);
        if (t == size_t.max)
            return null;
        return w.tabs[t].titlePin.length ? w.tabs[t].titlePin : programName(w.panesOf(t)[0]);
    }

    /**
    A wheel or a drag of `rows` (positive: down) at window pixel (`x`, `y`):
    over an expanded exit prompt, its command scrolls (`TSS2`). False when the
    point is on no expanded prompt — the pane's then.
    */
    bool scrollBanner(int x, int y, int rows) @safe
    {
        foreach (id, ref l; banners)
            if ((id in expanded) !is null && l.contains(x, y))
            {
                bannerScroll[id] = bannerScroll.get(id, 0) + rows;
                repaint = true; // `placeBanners` clamps it next frame
                return true;
            }
        return false;
    }

    private MonoTime animatedAt;

    /**
    One frame of every scroll motion — the top surface's — true while one
    needs the next. The step is the wall-clock time since the last one,
    capped: the first frame after an idle gap steps one frame's worth, not
    the gap.
    */
    private bool animate() @system
    {
        const now = MonoTime.currTime;
        float dt = animatedAt == MonoTime.init ? 1.0f / 60
            : (now - animatedAt).total!"usecs" / 1e6f;
        if (dt > 0.05f)
            dt = 0.05f;
        // The bar under the pointer is hovered (`SCV13`, `SCV14`): it widens
        // and lights, through its scroller's own easing; on a touch screen no
        // bar is (`ScrollBody.hover`).
        BarTarget hot;
        const hp = surfaces.modal ? PaneId.init : paneUnder(hoverX, hoverY);
        const hit = mousePointer && pointerInside && barTarget(hp, hot)
            && contains(Rect(hot.band.x - cellW, hot.band.y, hot.band.width + cellW,
                hot.band.height), hoverX, hoverY);
        {
            Layer l;
            if (auto sb = surfaces.topScrolling(l))
                sb.hover(hit && hot.body is sb);
        }
        bool more = surfaces.animate(dt);
        // A viewer pane's bar is its document's scroller's: adopted, hovered
        // from the same hit test, eased and faded by its own axis.
        foreach (id, v; viewers)
        {
            adoptViewer(v);
            v.scroller.hover(hit && hot.body is &v.scroller);
            more |= v.animate(dt);
        }
        // A pane's bar shows while its scrollback moves, then fades on a touch
        // screen; under a pointer it widens while hovered (the scrollback's
        // own motion runs in `TerminalView.frame`).
        foreach (ref b; boxes)
            if (auto tv = pool.byId(b.id))
            {
                const p = tv.scrollPos();
                auto last = b.id in paneBarPos;
                auto bar = paneBar(b.id);
                if (last !is null && *last != p)
                    bar.reveal();
                paneBarPos[b.id] = p;
                bar.hover(hit && hot.body is bar);
                more |= bar.animate(dt);
            }
        animatedAt = more ? now : MonoTime.init;
        return more;
    }

    /**
    A wheel or a drag (`w.exactY` positive: towards the end) while a surface
    is modal: the top one scrolls — itself when `Scrollable`, between cells
    (`SCV12`); any other as by its whole rows of arrow keys. False when no
    surface is shown — the panes' then.
    */
    bool scrollSurface(in WheelEvent w) @system
    {
        import sparkles.input.events : Key;

        if (!surfaces.modal)
            return false;
        if (!surfaces.topScrolls)
        {
            const rows = w.dy;
            foreach (_; 0 .. rows < 0 ? -rows : rows)
                cast(void) surfaces.key(KeyEvent(rows < 0 ? Key.up : Key.down));
        }
        else
            cast(void) surfaces.scroll(w);
        repaint = true;
        return true;
    }

    /// Puts `text` on the clipboard with the next frame (a page's Copy).
    void setClipboard(string text) @safe pure nothrow @nogc
    {
        pendingClipboard = text;
        clipboardPending = true;
        rexCopySerial = 0; // one that is still being read is older
    }

    /// The user's shell, by name, for a pane that ran no command.
    private static string shellName() @safe
    {
        import std.path : baseName;
        import std.process : environment;

        const sh = environment.get("SHELL");
        return sh.length ? sh.baseName : "shell";
    }

    /**
    A tap or click at pixel (`x`, `y`): true when an exit prompt took it —
    its status line expands or collapses, its buttons re-run, start the
    shell or close the pane (`TSS2`, `TSS3`).
    */
    bool tap(H)(ref H h, int x, int y) @system
    {
        import exit_banner : ExitControl, exitBannerKey;

        if (surfaces.tap(x, y))
        {
            repaint = true;
            // The tap may be the last event for a while: draw what it changed.
            static if (__traits(compiles, h.requestFrame()))
                h.requestFrame();
            return true;
        }
        // The opener: the tree, a tab, a new tab (`TSS13`).
        if (openerLayer.contains(x, y))
        {
            const hit = openerLayer.hitAt(x, y);
            const ids = OpenerHits.find(hits);
            size_t i;
            if (ids.controls.indexOf(hit, i))
                final switch (cast(OpenerControl) i)
                {
                    case OpenerControl.tree:
                        toggleTree();
                        break;
                    case OpenerControl.newTab:
                        cast(void) run(h, KeyCommand(TermCommand.newTab), Rect.init);
                        break;
                    case OpenerControl.guide:
                        guideRequested = true; // the embedder opens it (`TSS16`)
                        break;
                }
            else if (ids.tabs.indexOf(hit, i) && i < ws.tabs.length)
                selectTabRex(i);
            repaint = true;
            return true;
        }
        // A revealed pane's toolbar: split, zoom, close (`TSS11`).
        if (toolbarLayer.contains(x, y))
        {
            const hit = toolbarLayer.hitAt(x, y);
            size_t action;
            if (hits.find(toolbarKey(toolbarPane)).indexOf(hit, action))
            {
                const pane = toolbarPane;
                cast(void) ws.focusPane(pane);
                focusRemoteFocused();
                final switch (cast(ToolAction) action)
                {
                    case ToolAction.splitRight:
                        cast(void) run(h, KeyCommand(TermCommand.splitRight), Rect.init);
                        break;
                    case ToolAction.splitDown:
                        cast(void) run(h, KeyCommand(TermCommand.splitDown), Rect.init);
                        break;
                    case ToolAction.zoom:
                        cast(void) run(h, KeyCommand(TermCommand.zoomPane), Rect.init);
                        break;
                    case ToolAction.own:
                        if (rexAttached && rex !is null)
                            if (auto spec = ws.spec(pane))
                                if (spec.remote && spec.rexBlockId.length)
                                {
                                    const take = !(rexClientId.length && spec.rexOwner == rexClientId);
                                    rex.own(spec.rexBlockId, take);
                                    if (take)
                                    {
                                        rexDeclinedControl.remove(spec.rexBlockId);
                                        rexTakeAsked[spec.rexBlockId] = true;
                                        if (rexClientId.length)
                                            spec.rexOwner = rexClientId;
                                        requestPaneResize(spec.rexBlockId, pane);
                                    }
                                    else
                                    {
                                        rexDeclinedControl[spec.rexBlockId] = true;
                                        spec.rexOwner = null;
                                    }
                                    surfaces.toast(take ? "Controlling pane" : "Released pane");
                                    repaint = true;
                                }
                        break;
                    case ToolAction.close:
                        closePane(pane);
                        break;
                }
                revealed = 0;
            }
            repaint = true;
            return true;
        }
        foreach (id, ref l; banners)
        {
            if (!l.contains(x, y))
                continue;
            const hit = l.hitAt(x, y);
            cast(void) ws.focusPane(id);
            focusRemoteFocused();
            size_t control;
            if (hits.find(exitBannerKey(id)).indexOf(hit, control))
                final switch (cast(ExitControl) control)
                {
                    case ExitControl.toggle:
                        if (id in expanded)
                            expanded.remove(id);
                        else
                            expanded[id] = true;
                        break;
                    case ExitControl.rerun:
                        respawnFocused(h, false);
                        break;
                    case ExitControl.shell:
                        respawnFocused(h, true);
                        break;
                    case ExitControl.close:
                        closePane(id);
                        break;
                }
            repaint = true;
            return true;
        }
        return false;
    }

    /// The exit policy, for every pane whose program has exited and been
    /// reaped since the last frame (`TSS1`).
    private void applyExits() @system
    {
        PaneId[] closing;
        foreach (id, tv; pool)
        {
            if (!tv.s.childExited || !tv.s.childReaped || (id in prompting) !is null)
                continue;
            auto owner = workspaceOf(id);
            const spec = owner !is null ? owner.spec(id) : null;
            const explicit = spec !is null && spec.command.length > 0;
            const action = spec !is null && spec.remote ? ExitAction.hold
                : exitActionFor(onExit, explicit || (id in restoredCommand) !is null, tv.s.childStatus);
            final switch (action)
            {
                case ExitAction.close:
                    closing ~= id;
                    break;
                case ExitAction.prompt:
                    prompting[id] = true;
                    tv.s.embedderOwnsExit = true;
                    ended[id] = Clock.currTime;
                    repaint = true;
                    break;
                case ExitAction.hold:
                    prompting[id] = false;
                    tv.s.embedderOwnsExit = true;
                    ended[id] = Clock.currTime;
                    repaint = true;
                    break;
            }
        }
        foreach (id; closing)
            closePane(id);
    }

    /// Repaint every shown pane on the next frame (the chrome around them
    /// changed).
    void invalidate() @safe pure nothrow @nogc
    {
        repaint = true;
    }

    /**
    The pane whose content is at pixel (`x`, `y`) this frame, and its
    content's top-left in pixels; 0 when there is none.
    */
    PaneId paneAt(int x, int y, out int left, out int top) const @safe
    {
        foreach (ref b; boxes)
            if (contains(b.outer, x, y))
            {
                left = b.content.x;
                top = b.content.y;
                return b.id;
            }
        return 0;
    }

    /**
    A tap on a pane (touch): it is focused and, under `reveal`, its toolbar
    shows until the next tap elsewhere (`TSS9`, `TSS11`). Returns the pane.
    */
    PaneId tapPane(int x, int y) @system
    {
        int left, top;
        const id = paneAt(x, y, left, top);
        if (id && id != ws.focused)
        {
            cast(void) ws.focusPane(id);
            focusRemoteFocused();
        }
        if (paneChrome == PaneChrome.reveal)
            revealed = revealed == id ? 0 : id;
        repaint = true;
        return id;
    }

    // ── input ───────────────────────────────────────────────────────────

    /// A key the table left to the program: to the focused pane, unless its
    /// program is gone (`TKM2`).
    void forward(H)(ref H h, in KeyEvent k) @system
    {
        import sparkles.input : Event;
        import sparkles.input.events : KeyAction;

        // A viewer pane has no program: its keys are the viewer's, and
        // `q`/`Esc` close it (`TDV6`).
        if (auto v = viewer(ws.focused))
        {
            final switch (v.key(k))
            {
                case PaneKey.ignored:
                    break;
                case PaneKey.handled:
                    repaint = true;
                    break;
                case PaneKey.close:
                    closePane(ws.focused);
                    repaint = true;
                    break;
            }
            return;
        }
        // A pane opens on its first frame with a box: until then (split this
        // frame, or too small to show) it has no terminal to take a key.
        if (auto tv = focusedView())
            if (tv.s.terminal !is null && !tv.s.childExited)
            {
                const gen = tv.programStatuses.generation;
                if (k.action != KeyAction.release && gen && acknowledged.get(ws.focused, 0UL) != gen)
                {
                    acknowledged[ws.focused] = gen;
                    repaint = true;
                }
                tv.handle(h, Event(k));
            }
    }

    /// Selects tab `i` and asks the server to focus its window (`TRX8`).
    private void selectTabRex(size_t i) @system
    {
        if (!ws.selectTab(i))
            return;
        if (rexAttached && rex !is null)
        {
            rememberRexTarget();
            if (auto spec = ws.spec(ws.focused))
                if (spec.remote && spec.rexWindowId.length)
                    rex.focusWindow(spec.rexWindowId);
        }
        dirty = true;
        repaint = true;
    }

    private void focusRemoteFocused() @system
    {
        if (!rexAttached || rex is null)
            return;
        rememberRexTarget();
        if (auto spec = ws.spec(ws.focused))
            if (spec.remote && spec.rexBlockId.length)
            {
                // Focus alone neither raises a layer nor shows a minimized one.
                const tab = &ws.tabs[ws.current];
                const f = tab.floatOf(ws.focused);
                if (f != size_t.max && (f + 1 < tab.floats.length || tab.floats[f].minimized))
                    cast(void) rex.restoreLayer(tab.floats[f].layerId);
                rex.focus(spec.rexBlockId);
            }
        dirty = true;
        repaint = true;
    }

    /**
    Runs a workspace command; false when `c` is not one. `area` is the pane
    area in cells, for directional focus.
    */
    bool run(H)(ref H h, KeyCommand c, in Rect cellArea) @system
    {
        refreshCwds(); // a new pane starts where the focused shell is
        Refusal why;
        // Geometry in the cells the panes are laid out in (`layout`): the
        // caller's area includes the opener, and a resize measured there
        // would fix the wrong extent.
        const panes = panesArea.width > 0
            ? Rect(0, 0, panesArea.width / cellW, panesArea.height / cellH) : cellArea;
        final switch (c.cmd)
        {
            case TermCommand.newTab:
                if (rexAttached && rex !is null)
                {
                    rex.newTab();
                    break;
                }
                const from = ws.spec(ws.focused);
                const id = ws.newTab(from !is null ? from.cwd : null, null, why);
                if (id)
                    cast(void) create(id);
                break;
            case TermCommand.closeTab:
                if (rexAttached && rex !is null)
                {
                    const tabPanes = ws.panesOf(ws.current);
                    if (tabPanes.length)
                        if (auto spec = ws.spec(tabPanes[0]))
                            if (spec.rexWindowId.length)
                                closeRexWindow(tabPanes[0], *spec);
                    break;
                }
                foreach (id; ws.panesOf(ws.current))
                    closePane(id);
                break;
            case TermCommand.nextTab:
                if (rexAttached && rex !is null)
                {
                    if (ws.tabs.length > 1)
                        selectTabRex((ws.current + 1) % ws.tabs.length);
                    break;
                }
                cast(void) ws.cycleTab(1);
                break;
            case TermCommand.prevTab:
                if (rexAttached && rex !is null)
                {
                    if (ws.tabs.length > 1)
                        selectTabRex((ws.current + ws.tabs.length - 1) % ws.tabs.length);
                    break;
                }
                cast(void) ws.cycleTab(-1);
                break;
            case TermCommand.goToTab:
                if (rexAttached && rex !is null)
                {
                    if (c.arg < ws.tabs.length)
                        selectTabRex(c.arg);
                    break;
                }
                cast(void) ws.selectTab(c.arg);
                break;
            case TermCommand.splitRight:
            case TermCommand.splitDown:
                if (rexAttached && rex !is null)
                {
                    if (auto spec = ws.spec(ws.focused))
                        if (spec.rexBlockId.length)
                            rex.split(spec.rexBlockId, c.cmd == TermCommand.splitRight);
                    break;
                }
                const id = ws.split(c.cmd == TermCommand.splitRight
                    ? Axis.x : Axis.y, why);
                if (id)
                    cast(void) create(id);
                break;
            case TermCommand.focusLeft:
                cast(void) ws.focusToward(Direction.left, panes);
                focusRemoteFocused();
                break;
            case TermCommand.focusRight:
                cast(void) ws.focusToward(Direction.right, panes);
                focusRemoteFocused();
                break;
            case TermCommand.focusUp:
                cast(void) ws.focusToward(Direction.up, panes);
                focusRemoteFocused();
                break;
            case TermCommand.focusDown:
                cast(void) ws.focusToward(Direction.down, panes);
                focusRemoteFocused();
                break;
            case TermCommand.resizeLeft:
            case TermCommand.resizeRight:
            case TermCommand.resizeUp:
            case TermCommand.resizeDown:
                if (resizeFocused(resizeDirection(c.cmd), panes))
                    repaint = dirty = true;
                break;
            case TermCommand.movePaneLeft:
                moveFocused(Direction.left, panes);
                break;
            case TermCommand.movePaneRight:
                moveFocused(Direction.right, panes);
                break;
            case TermCommand.movePaneUp:
                moveFocused(Direction.up, panes);
                break;
            case TermCommand.movePaneDown:
                moveFocused(Direction.down, panes);
                break;
            case TermCommand.moveTabLeft:
                moveTab(-1);
                break;
            case TermCommand.moveTabRight:
                moveTab(1);
                break;
            case TermCommand.floatPane:
                toggleFloat();
                break;
            case TermCommand.renameTab:
                askName(ofTab: true);
                break;
            case TermCommand.renamePane:
                askName(ofTab: false);
                break;
            case TermCommand.zoomPane:
                if (rexAttached && rex !is null)
                {
                    if (auto spec = ws.spec(ws.focused))
                        if (spec.rexBlockId.length)
                            rex.zoom(spec.rexBlockId, ws.tabs[ws.current].zoomed == 0);
                    break;
                }
                ws.toggleZoom();
                break;
            case TermCommand.sessions:
                openSessions();
                break;
            case TermCommand.tabTree:
                toggleTree();
                break;
            case TermCommand.closePane:
            case TermCommand.promptClose:
                closePane(ws.focused);
                break;
            case TermCommand.promptRerun:
            case TermCommand.promptShell:
                respawnFocused(h, c.cmd == TermCommand.promptShell);
                break;
            case TermCommand.openAbout:
            case TermCommand.openLogs:
            case TermCommand.openNotifications:
            case TermCommand.openActivity:
                import pages : openPage;

                openPage(this, c.cmd);
                return true;
            case TermCommand.showCredits:
                // `TPG15`/`TDV10`: the credits are a document like any other,
                // in a tab of their own.
                if (isRexShown)
                    notice = "a Rex session is shown; go back to the local tabs to read the credits";
                else if (creditsPath.length)
                {
                    const id = ws.openDocument(creditsPath, Placement.tab, 0, why);
                    if (id)
                        cast(void) create(id);
                }
                else
                    notice = "no credits bundled with this build";
                break;
            case TermCommand.none:
            case TermCommand.copy:
            case TermCommand.paste:
            case TermCommand.fontLarger:
            case TermCommand.fontSmaller:
            case TermCommand.fontReset:
            case TermCommand.showGuide:
            case TermCommand.openSettings:
            case TermCommand.toggleExtraKeys:
            case TermCommand.dismiss:
            case TermCommand.confirm:
                return false;
        }
        final switch (why)
        {
            case Refusal.none:
            case Refusal.nothing:
                break;
            case Refusal.tooManyTabs:
                notice = "at most 32 tabs";
                break;
            case Refusal.tooManyPanes:
                notice = "at most 16 panes in a tab";
                break;
        }
        if (notice.length)
        {
            surfaces.toast(notice);
            notice = null;
        }
        dirty = true;
        return true;
    }

    // The focused pane's border, or the size of the layer it floats in.
    private bool resizeFocused(Direction d, in Rect area) @system
    {
        enum step = 2;
        if (!isRexShown)
            return ws.resizeToward(d, area, step);
        foreach (ref l; ws.floatFrames(area))
            foreach (ref p; l.inside.panes)
                if (p.pane == ws.focused)
                    return moveFloat(l.layerId, draggedFloat(l.rect, true,
                        d == Direction.left ? -step : d == Direction.right ? step : 0,
                        d == Direction.up ? -1 : d == Direction.down ? 1 : 0, area.width, area.height), true);
        DividerFrame border;
        int pos;
        return ws.borderToward(d, area, step, border, pos) && moveRexDivider(border, pos);
    }

    // Puts the focused pane on the far side of its neighbour in `d`, or moves the layer it
    // floats in.
    private void moveFocused(Direction d, in Rect area) @system
    {
        import sparkles.ui.components.dock : DockZone;

        if (isRexShown)
            foreach (ref l; ws.floatFrames(area))
                foreach (ref p; l.inside.panes)
                    if (p.pane == ws.focused)
                    {
                        cast(void) moveFloat(l.layerId, draggedFloat(l.rect, false,
                            d == Direction.left ? -4 : d == Direction.right ? 4 : 0,
                            d == Direction.up ? -2 : d == Direction.down ? 2 : 0, area.width, area.height), false);
                        return;
                    }
        const beside = ws.neighbour(d, area);
        if (beside == 0)
            return;
        if (!isRexShown)
        {
            static immutable DockZone[Direction.max + 1] zones = [DockZone.left, DockZone.right, DockZone.top,
                DockZone.bottom];
            auto tab = &ws.tabs[ws.current];
            tab.layout = tab.layout.redocked(ws.focused, beside, zones[d]);
            repaint = dirty = true;
            return;
        }
        static immutable RexSide[Direction.max + 1] sides = [RexSide.left, RexSide.right, RexSide.above,
            RexSide.below];
        const moved = ws.spec(ws.focused), anchor = ws.spec(beside);
        if (moved.rexBlockId.length && anchor !is null && anchor.rexBlockId.length)
            cast(void) rex.moveBlock(moved.rexBlockId, anchor.rexBlockId, sides[d]);
    }

    private void moveTab(int step) @system
    {
        const to = cast(ptrdiff_t) ws.current + step;
        if (to < 0 || to >= ws.tabs.length)
            return;
        if (!isRexShown)
        {
            ws.swapTabs(ws.current, to);
            repaint = dirty = true;
            return;
        }
        string windowOf(size_t i)
        {
            auto panes = ws.panesOf(i);
            auto spec = panes.length ? ws.spec(panes[0]) : null;
            return spec !is null ? spec.rexWindowId : null;
        }

        const moved = windowOf(ws.current);
        // A window is put before another one, so to the right it goes before the next but one.
        const before = step < 0 ? windowOf(to) : to + 1 < ws.tabs.length ? windowOf(to + 1) : null;
        if (moved.length)
            cast(void) rex.moveWindow(moved, before);
    }

    private void toggleFloat() @system
    {
        const spec = ws.spec(ws.focused);
        if (!isRexShown || spec is null || spec.rexBlockId.length == 0)
        {
            notice = "only the panes of a Rex session float";
            return;
        }
        auto tab = &ws.tabs[ws.current];
        if (tab.floatOf(ws.focused) == size_t.max)
        {
            cast(void) rex.floatBlock(spec.rexBlockId, [0.15, 0.15, 0.7, 0.7]);
            return;
        }
        const beside = tab.layout.nodes.length ? ws.spec(tab.layout.firstPane(tab.layout.root)) : null;
        if (beside is null)
            notice = "there is no tiled pane to put it beside";
        else
            cast(void) rex.moveBlock(spec.rexBlockId, beside.rexBlockId, RexSide.right);
    }

    // Asks for the current tab's or the focused pane's name.
    private void askName(bool ofTab) @system
    {
        const id = ws.focused;
        const spec = ws.spec(id);
        if (spec is null)
            return;
        const windowId = spec.rexWindowId, blockId = spec.rexBlockId;
        const isRemote = isRexShown && spec.remote;
        auto self = &this;
        surfaces.push(new RenamePrompt(ofTab ? "Rename tab" : "Rename pane",
            ofTab ? ws.tabs[ws.current].titlePin : spec.titlePin, rexMaxLabel,
            pageClipboard((string text) { self.setClipboard(text); }), (string name) {
            // The view may have changed while the question was there; the ids say what was meant.
            if (isRemote)
            {
                if (self.rex !is null)
                    cast(void)(ofTab ? self.rex.renameWindow(windowId, name) : self.rex.renameBlock(blockId, name));
                return;
            }
            const tab = self.ws.tabOf(id);
            if (tab == size_t.max)
                return;
            if (ofTab)
                self.ws.tabs[tab].titlePin = name;
            else
                self.ws.spec(id).titlePin = name;
            self.repaint = self.dirty = true;
        }));
        repaint = true;
    }

    /// Runs `command` in a new pane split from the focused one — the
    /// selection menu's Run (`TSE5`); false, with a toast, when none opens.
    bool runInNewPane(string command) @system
    {
        Refusal why;
        // In a Rex session the command is for the machine that the pane is on.
        if (isRexShown)
        {
            const beside = ws.spec(ws.focused);
            if (beside is null || beside.rexBlockId.length == 0)
                return false;
            rex.splitRunning(beside.rexBlockId, command, beside.cwd);
            return true;
        }
        const id = ws.split(Axis.y, why);
        if (id == 0)
        {
            surfaces.toast(why == Refusal.tooManyPanes ? "at most 16 panes in a tab"
                : "no pane to split");
            return false;
        }
        ws.spec(id).command = command;
        dirty = true;
        return create(id);
    }

    /// Enter: the same command again; Esc (`shell`): the user's shell in the
    /// pane's last directory (`TSS3`, `TSS4`). A failed start keeps the prompt.
    private void respawnFocused(H)(ref H h, bool shell) @system
    {
        const id = ws.focused;
        auto tv = pool.byId(id);
        if (tv is null || !promptOpen)
            return;
        auto spec = ws.spec(id);
        if (spec is null || spec.remote)
            return;
        if (shell)
            spec.command = null;
        restoredCommand.remove(id);
        if (paneOptions !is null)
        {
            auto o = paneOptions(*spec, shell);
            tv.opts.program = o.program;
            tv.opts.argv = o.argv;
            tv.opts.env = o.env;
            tv.opts.cwd = o.cwd;
            tv.opts.shellCommand = o.shellCommand;
            tv.opts.requireCwd = false;
        }
        resumes.discard(spec.resumeKey);
        if (tv.respawn(h))
        {
            prompting.remove(id);
            expanded.remove(id);
            ended.remove(id);
            banners.remove(id);
            started[id] = Clock.currTime;
            tv.s.embedderOwnsExit = false;
            repaint = true;
        }
    }
}

import sparkles.input : KeyEvent, PointerEvent, WheelEvent;

// ─────────────────────────────────────────────────────────────────────────────
// Tests.
// ─────────────────────────────────────────────────────────────────────────────

/// A choice in one restored pane never authorizes another pane's command.
@("workspace_host.resume.independentOffersAndDisabledRestore")
@system unittest
{
    import core.sys.posix.unistd : getuid;
    import resume : ResumePlan;
    import sparkles.input.events : Key;
    import sparkles.test_runner.skip : skipTest;
    import sparkles.test_utils.tmpfs : TmpFS;
    import sparkles.wired.json : toJSON;
    import std.conv : octal;
    import std.file : exists, setAttributes, write;
    import std.path : buildPath;
    import std.string : fromStringz;
    import std.uuid : randomUUID;

    if (!getuid())
        return skipTest("elevated resume is disabled");
    auto tmp = TmpFS.create();
    const file = buildPath(tmp.dir, "workspace.json");
    auto h = new WorkspaceHost;
    scope (exit) h.pool.closeAll();
    assert(h.resumes.open(file, "test", "/", "/bin"));
    Workspace w;
    Refusal why;
    const a = w.newTab("/", "original command", why);
    const b = w.newTab("/", "other command", why);
    string record(PaneId id)
    {
        const key = randomUUID().toString();
        w.spec(id).resumeKey = key;
        const path = buildPath(h.resumes.directory, key);
        auto json = toJSON(ResumePlan(uid: getuid(), pane: id, context: "test",
            argv: ["/bin/sh", "literal argument"]));
        assert(!json.hasError);
        write(path, json.value[]);
        setAttributes(path, octal!600);
        return path;
    }
    const first = record(a), second = record(b);
    assert(h.restore(saved(w), file));
    assert(!first.exists && !second.exists && h.reviewing.length == 2);
    assert(h.ws.spec(a).resumeKey != w.spec(a).resumeKey);
    h.surfaces.cancel();
    assert(b in h.restoredCommand && b !in h.reviewing);
    assert(h.surfaces.key(KeyEvent(Key.char_, 'r')));
    h.surfaces.confirm();
    assert(!h.reviewing.length && !h.surfaces.modal);
    assert(a !in h.restoredCommand && b in h.restoredCommand);
    assert(h.pool.byId(a).opts.argv[1].fromStringz == "literal argument");
    const inactive = record(a);
    auto off = new WorkspaceHost;
    scope (exit) off.pool.closeAll();
    assert(off.restore(saved(w), file));
    assert(!inactive.exists && !off.ws.spec(a).resumeKey.length);
    assert(!off.surfaces.modal && !off.pool.byId(a).opts.programResume);
}

@("workspace_host.exitActionFor.thePolicy")
@safe pure nothrow @nogc unittest
{
    // `TSS1`: the default closes a clean exit and prompts after a failure or a
    // signal; an explicit command always prompts; `hold` never acts.
    assert(exitActionFor(OnExit.promptOnFailure, false, 0) == ExitAction.close);
    assert(exitActionFor(OnExit.promptOnFailure, false, 1) == ExitAction.prompt);
    assert(exitActionFor(OnExit.promptOnFailure, false, 128 + 9) == ExitAction.prompt);
    assert(exitActionFor(OnExit.close, false, 1) == ExitAction.close);
    assert(exitActionFor(OnExit.prompt, false, 0) == ExitAction.prompt);
    assert(exitActionFor(OnExit.close, true, 0) == ExitAction.prompt);
    assert(exitActionFor(OnExit.hold, true, 1) == ExitAction.hold);
}

/// A hidden pane can raise an alert, but a progress update or another
/// task inside the rate limit cannot trigger another interruption.
@("workspace_host.activity.transitionsAndPrivacy")
@system unittest
{
    import sparkles.terminal_view.osc_query : OscScanner;
    import sparkles.terminal_view.protocols : observeOsc;
    import std.algorithm.searching : canFind;

    auto h = new WorkspaceHost;
    scope (exit) h.pool.closeAll();
    assert(h.start("/", null));
    const id = h.ws.focused;
    auto tv = h.focusedView();
    tv.opts.visible = false;
    const originalIcon = h.treeTabs()[0].icon;
    int alerts;
    tv.opts.hooks.notify = (in Notification n, NotificationRoute route) {
        assert(route == NotificationRoute.system);
        assert(!n.title.canFind("secret") && !n.body.canFind("secret"));
        ++alerts;
    };
    void report(string fields)
    {
        OscScanner sc;
        sc.payload ~= "7501;" ~ fields;
        observeOsc(tv.s.protocol, sc, -1);
        tv.opts.hooks.programStatusChanged();
    }
    report("state=done");
    assert(!alerts);
    h.programStatus.notify = true;
    report("state=blocked:msg=c2VjcmV0");
    assert(alerts == 1 && h.activities.rows[0].label.canFind("secret"));
    assert(h.treeTabs(compact: true)[0].icon == "?");
    assert(h.treeTabs()[0].icon == originalIcon);
    report("state=error:id=b");
    assert(alerts == 1);
    h.nextAlert = MonoTime.init;
    report("state=blocked:progress=45");
    assert(alerts == 1);
    report("state=done:id=b");
    assert(alerts == 2);
    h.closePane(id);
    assert(!h.activities.rows.length);
}

@("workspace_host.reportConfigWarnings.onceEach")
@system unittest
{
    auto h = new WorkspaceHost;
    h.reportConfigWarnings(["config.json:4:27: tabWidth", "config.json:5:19: paths[1]"]);
    assert(h.surfaces.toasts.length == 1);
    assert(h.surfaces.toasts[0].text == "config.json:4:27: tabWidth (and 1 more in the log)");

    // A reload with the same problems is quiet; a new one speaks.
    h.reportConfigWarnings(["config.json:4:27: tabWidth", "config.json:5:19: paths[1]"]);
    assert(h.surfaces.toasts.length == 1);
    h.reportConfigWarnings(["config.json:2:3: font"]);
    assert(h.surfaces.toasts.length == 2 && h.surfaces.toasts[1].text == "config.json:2:3: font");

    // The toast names the file, not its path; the log keeps the path.
    h.reportConfigWarnings(["config: /home/u/.config/sparkles-terminal/config.json: bad"]);
    assert(h.surfaces.toasts[2].text == "config.json: bad");
}

@("workspace_host.dividersNear.aJunctionTakesBoth")
@safe pure nothrow unittest
{
    // ├ on the right half: a divider down the middle at x = 100, and one
    // across the right half at y = 50.
    DividerFrame down = {axis: Axis.x};
    DividerFrame across = {axis: Axis.y};
    const DividerFrame[] ds = [down, across];
    const Rect[] rects = [Rect(100, 0, 0, 100), Rect(100, 50, 100, 0)];
    ptrdiff_t a, d;
    WorkspaceHost.dividersNear(ds, rects, 103, 52, 8, a, d);
    assert(a == 0 && d == 1, "at the junction: both, each along its own axis");
    WorkspaceHost.dividersNear(ds, rects, 103, 20, 8, a, d);
    assert(a == 0 && d == -1, "up the divider down the screen: that one only");
    WorkspaceHost.dividersNear(ds, rects, 160, 47, 8, a, d);
    assert(a == -1 && d == 1, "along the one across: that one only");
    WorkspaceHost.dividersNear(ds, rects, 50, 50, 8, a, d);
    assert(a == -1 && d == -1, "beside the junction, off both");
}

@("workspace_host.barBand.thePaddingBesideTheText")
@safe pure nothrow @nogc unittest
{
    // A pane 300 wide, its text inset 24 px either side.
    PaneBox b = {outer: Rect(0, 0, 300, 400), content: Rect(24, 0, 252, 400)};
    assert(WorkspaceHost.barBand(b) == Rect(276, 0, 24, 400),
        "right of the text, inside the pane, as tall as the text");
}
@("workspace_host.stretchToEdges.theLeftoverCellGoesToTheEdge")
@safe pure nothrow @nogc unittest
{
    // A 103 × 47 area of 10 × 10 cells: the grid ends at 100 and 40.
    const area = Rect(0, 0, 103, 47);
    auto right = Rect(50, 0, 50, 40), inner = Rect(0, 0, 50, 20);
    WorkspaceHost.stretchToEdges(right, 100, 40, area);
    WorkspaceHost.stretchToEdges(inner, 100, 40, area);
    assert(right == Rect(50, 0, 53, 47), "a pane at the corner reaches both edges");
    assert(inner == Rect(0, 0, 50, 20), "one inside the grid keeps its box");
}

@("workspace_host.shortenHome.onlyTheHomeDirectoryItself")
@safe pure nothrow unittest
{
    assert(WorkspaceHost.shortenHome("/home/ann", "/home/ann") == "~");
    assert(WorkspaceHost.shortenHome("/home/ann/src", "/home/ann") == "~/src");
    assert(WorkspaceHost.shortenHome("/home/ann-old/src", "/home/ann") == "/home/ann-old/src",
        "a sibling sharing the prefix is not home");
    assert(WorkspaceHost.shortenHome("/home/annabel", "/home/ann") == "/home/annabel");
    assert(WorkspaceHost.shortenHome("/tmp", "") == "/tmp");
}

@("workspace_host.notePointer.eventsRouteWhenNotPolling")
@system unittest
{
    import sparkles.input.events : Point, PointerAction, PointerButton;

    // The desktop: events arrive through `notePointer`. It must record the
    // button and queue the press edge for the frame's chrome arbitration.
    auto h = new WorkspaceHost;
    h.notePointer(PointerEvent(action: PointerAction.press,
        button: PointerButton.left, pos: Point(5, 6)));
    assert(h.pointerLeft, "a left press is recorded without polling");
    assert(h.pressQueueCount == 1 && h.pressQueue[0] == [5, 6],
        "the press edge is queued at its own position");
    h.notePointer(PointerEvent(action: PointerAction.press,
        button: PointerButton.left, pos: Point(7, 8)));
    assert(h.pressQueueCount == 2 && h.pressQueue[1] == [7, 8],
        "a second press before the frame is not coalesced away");
    h.notePointer(PointerEvent(action: PointerAction.release,
        button: PointerButton.left, pos: Point(7, 8)));
    assert(!h.pointerLeft, "a left release clears the button");
    h.notePointer(PointerEvent(action: PointerAction.drag,
        button: PointerButton.right, pos: Point(9, 9)));
    assert(!h.pointerLeft, "a drag alone never sets the left button");
}

@("workspace_host.notePointer.aPressOnTheRevealedToolbarIsNotThePanes")
@system unittest
{
    import chrome : Place, place;
    import sparkles.ui.widget : Builder, Widget, WidgetKind;

    // A press on the revealed toolbar is the frame's `tap`; forwarding it
    // to the pane under it as well would start a selection (`TSS11`).
    auto h = new WorkspaceHost;
    auto b = Builder();
    const label = b.add(Widget(kind: WidgetKind.text, text: "split"));
    h.toolbarLayer = place(b.finish(b.container(WidgetKind.row, [label])), 10, 1, 0, 0, 8, 16,
        Place.top);
    h.revealed = 1;
    assert(h.chromeAt(4, 4), "on the toolbar");
    assert(!h.chromeAt(4, 40), "below it");
    h.revealed = 0;
    assert(!h.chromeAt(4, 4), "a toolbar that is not shown takes nothing");
}

/// `INP27`, `INP28`: one frame's targets — the opener, two panes' toolbars,
/// an exit banner, a confirmation and a page — each carry an id no other
/// carries, and a press armed on one frame names the same control on the
/// next, though a banner appeared and asked for its ids first.
@("workspace_host.hits.aFramesTargetsNeverShareAnId")
@system unittest
{
    import std.algorithm.searching : canFind;

    import exit_banner : ExitControl, exitBanner, exitBannerKey, ExitInfo;
    import notification_page : NotificationPage;
    import page_kit : PageServices;

    HitRegistry hits;
    auto paste = new PasteConfirm(null, 2, "a\nb");
    auto log = new NotificationLog;
    auto page = new NotificationPage(log, NotificationsConfig.init, null, PageServices.init);
    const tabs = [TreeTab("~/sparkles", "❯", 0, true), TreeTab("build", "▶", 0, false)];
    SurfaceContext ctx = {area: Rect(0, 0, 80, 40), cellW: 1, cellH: 1};

    // One frame, the way `frame` builds it; `banner` puts an exit prompt first.
    size_t[] frame(bool banner)
    {
        size_t[] ids;
        void collect(in Layer l)
        {
            foreach (ref t; l.hits)
                ids ~= t.hitId;
        }

        hits.beginFrame();
        if (banner)
            collect(place(exitBanner(ExitInfo(1, "make"),
                hits.block(exitBannerKey(2), ExitControl.max + 1), false, true,
                ButtonLabels.iconText), 60, 20, 0, 0, 1, 1));
        collect(place(rail(tabs, OpenerHits.ask(hits, tabs.length), 4, 20, 2, guide: true),
            4, 20, 0, 0, 1, 1, Place.top));
        foreach (PaneId pane; [1, 2])
            collect(place(paneToolbar(hits.block(toolbarKey(pane), ToolAction.max + 1), "zsh",
                "~", ButtonLabels.icon, 1, 40), 40, 3, 0, 0, 1, 1, Place.top));
        collect(place(paste.build(ctx, 60, hits), 60, 20, 0, 0, 1, 1, Place.top));
        collect(place(page.build(ctx, 80, hits), 80, 40, 0, 0, 1, 1, Place.top));
        return ids;
    }

    const first = frame(banner: false);
    assert(first.length >= 4 + 2 * 4 + 3 + 1);
    foreach (i, id; first)
    {
        assert(id != 0, "every target is numbered");
        assert(!first[i + 1 .. $].canFind(id), "two targets share an id");
    }
    const tree = OpenerHits.find(hits)[OpenerControl.tree];
    const close = hits.find(toolbarKey(2))[ToolAction.close];

    const second = frame(banner: true);
    foreach (i, id; second)
        assert(!second[i + 1 .. $].canFind(id), "the banner shares an id");
    size_t control;
    assert(OpenerHits.find(hits).controls.indexOf(tree, control)
        && control == OpenerControl.tree, "the press on ☰ still names ☰");
    assert(hits.find(toolbarKey(2)).indexOf(close, control) && control == ToolAction.close);
    assert(!hits.find(toolbarKey(1)).contains(close), "and no other pane's button");
}

version (unittest)
{
    import page_kit : Page, PageServices;
    import sparkles.ui.hit_ids : HitRegistry;
    import sparkles.ui.widget : WidgetTree;

    // A page of sixty rows: a body to scroll and a bar to take.
    private final class Rows : Page
    {
        this() @safe { super(PageServices.init); }

        override WidgetTree buildPage(in SurfaceContext ctx, int cols, int rows,
            ref HitRegistry hits) @safe
        {
            import chrome : column, label;
            import page_kit : bodyRowsFor, finishPage, header;
            import sparkles.ui.widget : Builder;

            Builder b;
            uint[] items;
            foreach (i; 0 .. 60)
                items ~= label(b, "row");
            uint[] top = [header(b, "Rows", ctx, backHit)];
            viewRows = bodyRowsFor(b, top, null, cols, rows);
            return finishPage(b, top, column(b, items), null, viewRows, scrollBody, cols, rows);
        }

        override bool onHit(size_t id) @system => false;
    }

    // A host showing a `Rows` page over 80 × 20 cells of 10 × 20 pixels.
    private WorkspaceHost* pageHost(out Rows page) @system
    {
        auto h = new WorkspaceHost;
        h.cellW = 10;
        h.cellH = 20;
        h.panesArea = Rect(0, 0, 800, 400);
        page = new Rows;
        h.surfaces.push(page);
        h.placeSurfaces(h.panesArea);
        return h;
    }

    // `frames` frames of a sixtieth of a second each, the surfaces rebuilt.
    private void frames(WorkspaceHost* h, int frames) @system
    {
        foreach (_; 0 .. frames)
        {
            h.animatedAt = MonoTime.init;
            cast(void) h.animate();
            h.placeSurfaces(h.panesArea);
        }
    }
}

/// `SCV13`, `SCV14`: the bar under the desktop's pointer is hovered from the
/// host's hit test — it widens and lights — and the pointer away, it narrows.
@("workspace_host.animate.thePageBarUnderThePointerHovers")
@system unittest
{
    import sparkles.input.events : Point, PointerAction;

    Rows page;
    auto h = pageHost(page);
    WorkspaceHost.BarTarget t;
    assert(h.barTarget(PaneId.init, t) && t.body is &page.scrollBody);
    const x = t.band.x + t.band.width / 2, y = t.band.y + t.band.height / 2;
    h.notePointer(PointerEvent(action: PointerAction.move, pos: Point(x, y)));
    frames(h, 10);
    assert(page.scrollBody.lit && page.scrollBody.expandPercent > 0);
    h.notePointer(PointerEvent(action: PointerAction.move, pos: Point(20, y)));
    frames(h, 60);
    assert(!page.scrollBody.lit && page.scrollBody.expandPercent == 0);

    // A touch screen: no hover, whatever the pointer's last position.
    h.touch = true;
    h.notePointer(PointerEvent(action: PointerAction.move, pos: Point(x, y)));
    frames(h, 10);
    assert(!page.scrollBody.lit && page.scrollBody.touch);
}

/// `SCV14`: a pane's scrollback bar adopts the host — hovering under a mouse,
/// never on a touch screen — and paints the theme's thumb, lit with its track
/// under the pointer and pressed while held.
@("workspace_host.paneScrollbar.litUnderThePointerPressedWhileHeld")
@system unittest
{
    import sparkles.ui.style : InteractionState, resolveSlot, Slot, StateSet;

    auto h = new WorkspaceHost;
    h.theme = ChromeTheme.of(RgbColor(0xcd, 0xd6, 0xf4), RgbColor(0x1e, 0x1e, 0x2e));
    auto pb = h.paneBar(7);
    const rest = WorkspaceHost.paneScrollbar(*pb, h.theme, 100, 10, 5.5);
    assert(!rest.trackLit && rest.offset == 5 && rest.offsetFrac == 128);
    pb.hover(true);
    const lit = WorkspaceHost.paneScrollbar(*pb, h.theme, 100, 10, 5.5);
    assert(lit.trackLit && lit.fg == resolveSlot(h.theme.palette, Slot.thumb, h.theme.fg,
        h.theme.bg, StateSet.of(InteractionState.hover)).fg);
    assert(lit.fg != rest.fg, "the hover colour is the theme's, not the rest one");
    pb.bar.grabbed = true;
    const held = WorkspaceHost.paneScrollbar(*pb, h.theme, 100, 10, 5.5);
    assert(held.fg == resolveSlot(h.theme.palette, Slot.thumb, h.theme.fg, h.theme.bg,
        StateSet.of(InteractionState.pressed)).fg);
    pb.bar.release();
    pb.hover(false);

    h.touch = true;
    pb = h.paneBar(7);
    assert(pb.touch && !pb.motion.instant, "a phone: bars fade, the window still glides");
    pb.hover(true);
    assert(!pb.lit && !WorkspaceHost.paneScrollbar(*pb, h.theme, 100, 10, 5).trackLit);
}

version (unittest)
{
    // A host that keeps every shape it is asked to show.
    private struct ShapeHost
    {
        PointerShape[] shapes;
        void pointerShape(PointerShape s) @safe pure nothrow { shapes ~= s; }
        PointerShape shown() const @safe pure nothrow @nogc
            => shapes.length ? shapes[$ - 1] : PointerShape.default_;
    }
}

/// `INP29`, `INP31`: the frame's one shape, element by element — a page's
/// bar its resize arrows, its Back the hand, its blank space nothing, its
/// search field the I-beam; a divider across, down or at a junction; and a
/// press on the bar keeps the arrows off it until the release, after which
/// what is under the pointer decides again, and gone from the window,
/// nothing.
@("workspace_host.applyPointer.oneShapePerFrameAPressFirst")
@system unittest
{
    import sparkles.input.events : Point, PointerAction;
    import sparkles.ui.components.dock : DividerFrame;

    Rows page;
    auto h = pageHost(page);
    ShapeHost s;
    void at(int x, int y, bool down = false, bool pressed = false)
    {
        h.notePointer(PointerEvent(action: down ? PointerAction.drag : PointerAction.move,
            pos: Point(x, y)));
        cast(void) h.applyPointer(s, x, y, down, pressed);
        h.placeSurfaces(h.panesArea);
    }

    WorkspaceHost.BarTarget t;
    assert(h.barTarget(PaneId.init, t));
    const bx = t.band.x + t.band.width / 2, by = t.band.y + t.band.height / 2;
    at(bx, by);
    assert(s.shown == PointerShape.nsResize, "over the bar");
    // Back: the page's one control, wherever a wide screen centres the page.
    int kx = -1, ky = -1;
    foreach (y; 0 .. 3)
        foreach (x; 0 .. 80)
            if (kx < 0 && h.affordanceAt(x * 10 + 5, y * 20 + 5) == Affordance.activate)
            {
                kx = x * 10 + 5;
                ky = y * 20 + 5;
            }
    assert(kx >= 0, "Back is somewhere on the header");
    at(kx, ky);
    assert(s.shown == PointerShape.pointer, "over Back");
    at(200, by);
    assert(s.shown == PointerShape.default_, "over a label: nothing to do");
    assert(page.affordanceOf(page.searchHit) == Affordance.text, "a search field");

    at(bx, by, down: true, pressed: true);
    assert(page.scrollBody.held && s.shown == PointerShape.nsResize, "held");
    at(kx, ky, down: true);
    assert(s.shown == PointerShape.nsResize, "held, off the bar: the press decides");
    at(kx, ky);
    assert(s.shown == PointerShape.pointer, "released, what is under it");
    h.notePointer(PointerEvent(action: PointerAction.leave, pos: Point(kx, ky)));
    cast(void) h.applyPointer(s, kx, ky, false, false);
    assert(s.shown == PointerShape.default_, "gone from the window, nothing stays");

    // The panes' dividers, with no surface over them: ├ at x = 100, y = 200.
    h.surfaces.stack = null;
    h.placeSurfaces(h.panesArea);
    DividerFrame down = {axis: Axis.x};
    DividerFrame across = {axis: Axis.y};
    h.dividers = [down, across];
    h.dividerRects = [Rect(100, 0, 0, 400), Rect(100, 200, 700, 0)];
    at(102, 100);
    assert(s.shown == PointerShape.ewResize, "a divider down the screen");
    at(300, 201);
    assert(s.shown == PointerShape.nsResize, "one across it");
    at(102, 201);
    assert(s.shown == PointerShape.grab, "at a junction, either way");
    at(50, 300);
    assert(s.shown == PointerShape.default_, "no pane, nothing");
}

/// `INP29`, `INP30`: where the embedder routes its own gestures (Android),
/// a mouse or a hovering stylus is still shaped — the bar its arrows, Back
/// the hand, a press's shape kept off its element until the release, and
/// nothing once it has left — while a finger, which never hovers, is not.
@("workspace_host.shapePointer.aHoveringPointerIsShapedAFingerIsNot")
@system unittest
{
    import sparkles.input.events : Point, PointerAction, PointerButton;

    Rows page;
    auto h = pageHost(page);
    h.mousePointer = false;
    ShapeHost s;
    void ev(PointerAction a, int x, int y)
    {
        const b = a == PointerAction.press || a == PointerAction.release
            ? PointerButton.left : PointerButton.none;
        h.shapePointer(s, PointerEvent(action: a, button: b, pos: Point(x, y)));
        h.placeSurfaces(h.panesArea);
    }

    WorkspaceHost.BarTarget t;
    assert(h.barTarget(PaneId.init, t));
    const bx = t.band.x + t.band.width / 2, by = t.band.y + t.band.height / 2;
    ev(PointerAction.press, bx, by);
    ev(PointerAction.drag, bx, by + 20);
    ev(PointerAction.release, bx, by + 20);
    assert(s.shapes.length == 0, "a finger is never shaped");

    ev(PointerAction.move, bx, by);
    assert(s.shown == PointerShape.nsResize, "a mouse over the bar");
    int kx = -1, ky = -1;
    foreach (y; 0 .. 3)
        foreach (x; 0 .. 80)
            if (kx < 0 && h.affordanceAt(x * 10 + 5, y * 20 + 5) == Affordance.activate)
            {
                kx = x * 10 + 5;
                ky = y * 20 + 5;
            }
    ev(PointerAction.move, kx, ky);
    assert(s.shown == PointerShape.pointer, "over Back");
    ev(PointerAction.press, kx, ky);
    ev(PointerAction.drag, 200, by);
    assert(s.shown == PointerShape.pointer, "held, the press decides");
    ev(PointerAction.release, 200, by);
    assert(s.shown == PointerShape.default_, "released over a label");
    ev(PointerAction.move, bx, by);
    ev(PointerAction.leave, bx, by);
    assert(s.shown == PointerShape.default_, "gone, nothing stays");
    const written = s.shapes.length;
    ev(PointerAction.press, bx, by);
    assert(s.shapes.length == written, "and a finger after it is not shaped");
}

@("workspace_host.rexTheme.readsServerColors")
@system unittest
{
    RexUpdate u = {foreground: "c0caf5", background: "#1a1b26", palette: ["1=f7768e", "15=ffffff", "200=000000", "2"]};
    const c = WorkspaceHost.rexTheme(u);
    assert(c.hasForeground && c.foreground == RgbColor(0xc0, 0xca, 0xf5));
    assert(c.hasBackground && c.background == RgbColor(0x1a, 0x1b, 0x26) && !c.hasCursor);
    assert(c.paletteMask == (1 << 1 | 1 << 15) && c.palette[1] == RgbColor(0xf7, 0x76, 0x8e));
}

@("workspace_host.applyRexView.mapsWindowsBlocksAndKeepsIds")
@system unittest
{
    auto h = new WorkspaceHost;
    h.paneOptions = (in PaneSpec spec, bool shell) => TerminalViewOptions.init;

    RexWindow window(string id, string label, string focused, string a, string b)
    {
        RexWindow w;
        w.windowId = id;
        w.label = label;
        w.focusedBlockId = focused;
        RexLayer layer;
        layer.kind = "tiled";
        RexLayerBlock ba;
        ba.blockId = a;
        ba.label = "A";
        ba.creatorName = "com.superlogical.terminal";
        ba.ui = ["terminal"];
        RexLayerBlock bb;
        bb.blockId = b;
        bb.label = "B";
        bb.creatorName = "com.superlogical.terminal";
        bb.ui = ["terminal"];
        layer.blocks = [ba, bb];
        auto root = new RexLayoutNode;
        auto split = new RexSplit;
        split.direction = "horizontal";
        split.ratio = 0.25;
        auto left = new RexLayoutNode;
        left.blockId = a;
        auto right = new RexLayoutNode;
        right.blockId = b;
        split.before = left;
        split.after = right;
        root.split = split;
        layer.layout = root;
        w.layers = [layer];
        return w;
    }

    RexSessionView view;
    view.revision = 7;
    view.sessionId = "session:1";
    view.activeWindowId = "window:2";
    view.windows = [
        window("window:1", "one", "block:2", "block:1", "block:2"),
        window("window:2", "two", "block:3", "block:3", "block:4"),
    ];
    h.applyRexView(view);

    assert(h.rexAttached && h.rexSessionId == "session:1");
    assert(h.ws.tabs.length == 2 && h.ws.current == 1);
    assert(h.ws.tabs[0].titlePin == "one" && h.ws.tabs[1].titlePin == "two");
    assert(h.ws.panes.length == 4);
    assert(h.rexPane.length == 4);
    const id1 = h.rexPane["block:1"];
    const id2 = h.rexPane["block:2"];
    assert(id1 && id2 && h.ws.panesOf(0).length == 2);
    assert(h.ws.tabs[0].focused == id2, "server focus");
    assert(h.ws.spec(id1).remote && h.ws.spec(id1).rexBlockId == "block:1");
    assert(h.pool.byId(id1) !is null && h.pool.byId(id1).opts.remote);

    const layout = h.ws.tabs[0].layout;
    const n1 = layout.nodeOf(id1);
    const n2 = layout.nodeOf(id2);
    import std.conv : text;
    assert(layout.nodes[n1].weight == 250_000 && layout.nodes[n2].weight == 750_000,
        text("weights ", layout.nodes[n1].weight, " ", layout.nodes[n2].weight));
    assert(h.rexRestoreSessionId == "session:1");
    assert(h.rexRestoreWindowId == "window:2" && h.rexRestoreFocusedBlockId == "block:3");
    h.rexRestoreWindowId = "window:1";
    h.rexRestoreFocusedBlockId = "block:1";
    h.applyRexView(view, true);
    assert(h.ws.current == 0 && h.ws.focused == id1, "saved target restored on connect");
    assert(h.rexRestoreWindowId == "window:1" && h.rexRestoreFocusedBlockId == "block:1");
    h.applyRexView(view);
    assert(h.ws.current == 1 && h.ws.focused == h.rexPane["block:3"],
        "ordinary view update follows the server");
    assert(h.rexRestoreWindowId == "window:2" && h.rexRestoreFocusedBlockId == "block:3");

    // What the server writes for its terminals, and a block that is none.
    import std.json : JSONValue;
    void report(string creator, string name, string payload)
    {
        RexEvent e = {sessionId: "session:1", name: "block_event"};
        e.payload = decodeWire!JSONValue(text(`{"block_id":"block:1","creator_name":"`, creator,
            `","name":"`, name, `","payload":`, payload, "}")).value;
        h.applyRexEvent(e);
    }
    report("com.superlogical.terminal", "title_changed", `{"title":"build","owner":null}`);
    report("com.superlogical.terminal", "pwd_changed", `{"pwd":"file://host/srv/a%20b","owner":null}`);
    report("com.example.editor", "title_changed", `{"title":"not a terminal's"}`);
    assert(h.ws.spec(id1).titlePin == "build" && h.ws.spec(id1).cwd == "/srv/a b");

    RexSessionView next;
    next.revision = 8;
    next.sessionId = "session:1";
    next.activeWindowId = "window:1";
    next.windows = [window("window:1", "one", "block:1", "block:1", "block:5")];
    h.applyRexView(next);
    assert(h.ws.tabs.length == 1 && h.ws.panes.length == 2);
    assert(h.rexPane["block:1"] == id1, "surviving block keeps its pane");
    assert(h.pool.byId(id2) is null, "removed block's pane closes");
    assert(h.rexPane["block:5"] != 0);
    assert(h.ws.tabs[0].focused == id1);
}

@("workspace_host.openSessions.reportsConnection")
@system unittest
{
    auto h = new WorkspaceHost;
    h.openSessions();
    assert(h.surfaces.toasts.length == 1);
    assert(h.surfaces.toasts[0].text == "no Rex host configured");

    import sparkles.rex.endpoint : RexEndpoint;

    auto ep = RexEndpoint.parse("ws://10.100.0.8:7297");
    assert(ep.hasValue);
    h.rex = new RexController(ep.value, "rungen");
    h.rexLastError = "connection timed out";
    h.openSessions();
    assert(h.surfaces.toasts.length == 2);
    assert(h.surfaces.toasts[1].text
        == "not connected to Rex host rungen (tcp://10.100.0.8:7297): connection timed out");

    h.applyRexUpdate(RexUpdate(RexUpdateKind.failed, message: "timed out"));
    assert(!h.rexConnected && h.rexLastError == "timed out");
    assert(h.surfaces.toasts.length == 3
        && h.surfaces.toasts[2].text == "rex rungen: timed out");
    h.applyRexUpdate(RexUpdate(RexUpdateKind.connected));
    assert(h.rexConnected && h.rexLastError.length == 0);
    h.applyRexUpdate(RexUpdate(RexUpdateKind.failed, "block:1", "stream lost"));
    assert(h.rexConnected && h.rexLastError.length == 0);
    assert(h.surfaces.toasts.length == 3);
}

@("workspace_host.globalTree.localNodesPickAndToggle")
@system unittest
{
    auto h = new WorkspaceHost;
    Refusal why;
    const first = h.ws.newTab("/tmp", null, why);
    const second = h.ws.newTab("/tmp", null, why);
    assert(first && second && first != second);

    auto roots = h.globalTree();
    assert(roots.length == 1 && roots[0].kind == GlobalNodeKind.localRoot);
    assert(roots[0].children.length == 2);
    foreach (ref node; roots[0].children)
        assert(node.kind == GlobalNodeKind.localPane);
    assert(roots[0].children[0].paneId == first && roots[0].children[1].paneId == second);

    h.pickGlobalNode(roots[0].children[0]);
    assert(h.ws.focused == first && h.ws.current == 0);
    assert(h.repaint);

    h.toggleTree();
    assert(h.surfaces.stack.length == 1);
    assert(cast(GlobalTree) h.surfaces.stack[$ - 1] !is null);
    h.toggleTree();
    assert(h.surfaces.stack.length == 0);
}

@("workspace_host.catalogs.updatesBuildTheHostTree")
@system unittest
{
    import sparkles.rex.endpoint : RexEndpoint;

    auto h = new WorkspaceHost;
    auto ep = RexEndpoint.parse("ws://10.100.0.8:7297");
    assert(ep.hasValue);
    RexCatalogSpec spec;
    spec.id = "rungen";
    spec.label = "Desk";
    spec.endpoint = ep.value;
    RexHostCatalog catalog;
    catalog.spec = spec;
    h.rexCatalogs = [catalog];

    h.applyCatalogUpdate("rungen", RexCatalogUpdate(RexCatalogUpdateKind.connected));
    assert(h.rexCatalogs[0].connected && h.rexCatalogs[0].error.length == 0);
    assert(h.repaint);

    RexSessionInfo info;
    info.sessionId = "s1";
    info.label = "Baringa";
    RexCatalogUpdate listed;
    listed.kind = RexCatalogUpdateKind.sessions;
    listed.sessions = [info];
    h.applyCatalogUpdate("rungen", listed);
    assert(h.rexCatalogs[0].sessions.length == 1);
    assert(h.rexCatalogs[0].sessions[0].sessionId == "s1");

    RexSessionView view;
    view.sessionId = "s1";
    view.label = "Baringa";
    view.revision = 3;
    view.activeWindowId = "w1";
    RexWindow w;
    w.windowId = "w1";
    w.label = "shell";
    w.focusedBlockId = "b1";
    RexLayer layer;
    layer.kind = "tiled";
    RexLayerBlock b1;
    b1.blockId = "b1";
    b1.label = "zsh";
    b1.creatorName = "com.superlogical.terminal";
    b1.ui = ["terminal"];
    RexLayerBlock b2;
    b2.blockId = "b2";
    b2.label = "logs";
    b2.creatorName = "com.superlogical.terminal";
    b2.ui = ["terminal"];
    b2.available = false;
    b2.availabilityReason = "starting";
    layer.blocks = [b1, b2];
    w.layers = [layer];
    view.windows = [w];
    RexCatalogUpdate gotView;
    gotView.kind = RexCatalogUpdateKind.view;
    gotView.view = view;
    h.applyCatalogUpdate("rungen", gotView);
    assert(("s1" in h.rexCatalogs[0].views) !is null);

    bool foundHost;
    foreach (ref root; h.globalTree())
        if (root.kind == GlobalNodeKind.host && root.hostId == "rungen")
        {
            foundHost = true;
            assert(root.badge == "connected" && !root.failed);
            assert(root.children.length == 1);
            const session = root.children[0];
            assert(session.kind == GlobalNodeKind.session && session.sessionId == "s1");
            assert(session.badge == "1 window" && session.children.length == 1);
            const window = session.children[0];
            assert(window.kind == GlobalNodeKind.window && window.windowId == "w1");
            assert(window.badge == "2 panes" && window.children.length == 2);
            const pane = window.children[1];
            assert(pane.kind == GlobalNodeKind.pane && pane.blockId == "b2");
            assert(pane.title == "logs" && pane.failed && pane.badge == "starting");
        }
    assert(foundHost);

    RexCatalogUpdate gone;
    gone.kind = RexCatalogUpdateKind.sessions;
    h.applyCatalogUpdate("rungen", gone);
    assert(h.rexCatalogs[0].sessions.length == 0);
    assert(h.rexCatalogs[0].views.length == 0);

    h.applyCatalogUpdate("rungen", RexCatalogUpdate(RexCatalogUpdateKind.failed, message: "timed out"));
    assert(!h.rexCatalogs[0].connected && h.rexCatalogs[0].error == "timed out");
    foreach (ref root; h.globalTree())
        if (root.kind == GlobalNodeKind.host && root.hostId == "rungen")
            assert(root.failed && root.badge == "timed out");

    h.syncRexCatalogs([]);
    assert(h.rexCatalogs.length == 0);
}

version (unittest)
{
    private class TestRex : RexController
    {
        int blocks, windows;

        this(string hostId = "rungen")
        {
            import sparkles.rex.endpoint : RexEndpoint;
            auto ep = RexEndpoint.parse("tcp://127.0.0.1:1");
            assert(ep.hasValue);
            super(ep.value, hostId);
        }

        override void closeBlock(string id) { blocks++; }
        override void closeWindow(string id) { windows++; }
        override void own(string id, bool take) {}
        override void focus(string id) {}
        override void focusWindow(string id) {}
        override void paste(string id, scope const(char)[] text) {}
        override void sendInput(string id, scope const(ubyte)[] bytes) {}
        override void resize(string id, ushort cols, ushort rows, int cw, int ch) {}
    }

    private RexSessionView sampleRemoteView()
    {
        RexSessionView view;
        view.sessionId = "session:1";
        view.label = "Baringa";
        view.revision = 1;
        view.activeWindowId = "window:1";
        RexWindow w;
        w.windowId = "window:1";
        w.label = "shell";
        w.focusedBlockId = "block:1";
        RexLayer layer;
        layer.kind = "tiled";
        RexLayerBlock b;
        b.blockId = "block:1";
        b.label = "zsh";
        b.creatorName = "com.superlogical.terminal";
        b.flavor = "com.superlogical.terminal.shell";
        b.ui = ["terminal"];
        layer.blocks = [b];
        w.layers = [layer];
        view.windows = [w];
        return view;
    }

    private RexSessionView sampleRemoteViewWithProgram(bool shellFirst)
    {
        RexSessionView view;
        view.sessionId = "session:1";
        view.label = "Baringa";
        view.revision = 1;
        view.activeWindowId = "window:1";
        RexWindow w;
        w.windowId = "window:1";
        w.label = "shell";
        RexLayer layer;
        layer.kind = "tiled";
        RexLayerBlock shell;
        shell.blockId = "block:shell";
        shell.label = "zsh";
        shell.creatorName = "com.superlogical.terminal";
        shell.flavor = "com.superlogical.terminal.shell";
        shell.ui = ["terminal"];
        RexLayerBlock program;
        program.blockId = "block:program";
        program.label = "nvim";
        program.creatorName = "com.superlogical.terminal";
        program.flavor = "com.superlogical.terminal.program";
        program.ui = ["terminal"];
        layer.blocks = shellFirst ? [shell, program] : [program, shell];
        w.focusedBlockId = layer.blocks[0].blockId;
        w.layers = [layer];
        view.windows = [w];
        return view;
    }
}

/// The host's part that `pollRex` sees.
version (unittest)
struct SignalledHost
{
    import core.time : Duration;
    import sparkles.ui_app.wake : WakeSignal;

    WakeSignal wakeSignal;
    Duration asked = Duration.max;

    void wakeIn(Duration d) { asked = min(asked, d); }
}

@("workspace_host.pollRex.isWokenByUpdatesAndNotByTime")
@system unittest
{
    import core.thread : Thread;
    import core.time : Duration, msecs, seconds;
    import sparkles.base.sync : AutoResetEvent, WaitStatus;
    import sparkles.rex.endpoint : RexEndpoint;
    import sparkles.rex.mock_server : MockRexServer;
    import sparkles.ui_app.wake : WakeSignal;

    auto server = new MockRexServer(true);
    scope (exit) server.stop();
    auto host = new WorkspaceHost;
    host.paneOptions = (in PaneSpec spec, bool shell) => TerminalViewOptions.init;
    scope (exit) cast(void) host.pool.closeAll();

    auto h = SignalledHost(new WakeSignal);
    AutoResetEvent sleeping;
    h.wakeSignal.attach(() nothrow @nogc { sleeping.set(); });
    host.attachRex(new RexController(RexEndpoint.parse(server.endpoint).value, "host", null, "dev",
        null, 1000, 500, true, 20, false));
    scope (exit) host.rex.stop();

    // The passes of a loop that sleeps until it is woken.
    for (const deadline = MonoTime.currTime + 10.seconds; !host.rexAttached;)
    {
        h.wakeSignal.beginPass();
        host.pollRex(h);
        assert(h.asked == Duration.max, "no timed wake");
        if (host.rexAttached)
            break;
        assert(sleeping.waitUntil(deadline) == WaitStatus.ok, "an update that nobody was woken for");
    }

    // One that does not notice a raise comes around by itself.
    h.wakeSignal.detach();
    host.pollRex(h);
    assert(h.asked == 50.msecs);
}

@("workspace_host.detachRex.keepsLocalPanesAlive")
@system unittest
{
    import core.thread : Thread;
    import core.time : msecs, seconds;
    import std.algorithm.searching : canFind;

    static immutable(char)*[4] argv = ["sh", "-c",
        "printf 'LOCAL-READY\\n'; while :; do sleep 1; done", null];
    auto h = new WorkspaceHost;
    h.paneOptions = (in PaneSpec spec, bool shell) {
        if (spec.remote)
            return TerminalViewOptions.init;
        return TerminalViewOptions(program: "/bin/sh", argv: cast(const(char)*[]) argv[],
            exitBehavior: ExitBehavior.hold);
    };
    assert(h.start("/tmp", null));
    const localId = h.ws.focused;
    auto tv = h.pool.byId(localId);
    assert(tv !is null && tv.openCore(40, 4, 0, 0));
    scope (exit) cast(void) h.pool.closeAll();
    for (const deadline = MonoTime.currTime + 5.seconds; MonoTime.currTime < deadline;)
    {
        tv.pump();
        if (tv.screenText().canFind("LOCAL-READY"))
            break;
        Thread.sleep(10.msecs);
    }
    assert(tv.screenText().canFind("LOCAL-READY"), tv.screenText());
    const pid = tv.s.child;
    assert(pid > 0 && !tv.s.childExited);

    auto rex = new TestRex;
    rex.takeControl = false;
    h.rex = rex;
    const view = sampleRemoteView();
    h.applyRexView(view);
    assert(h.ws.focused != localId);
    assert(h.pool.byId(localId) is tv, "local pane stays alive under Rex");
    assert(tv.s.child == pid && !tv.s.childExited);
    assert(tv.screenText().canFind("LOCAL-READY"));

    // Activity and notifications can target a live pane behind the Rex view.
    import pages : servicesFor;
    auto services = servicesFor(*h);
    assert(services.focusPane(localId));
    assert(!h.rexAttached && !h.hasLocalWorkspace);
    assert(h.ws.focused == localId && h.pool.byId(localId) is tv);
    assert(tv.s.child == pid && !tv.s.childExited, "the shell PID survives");
    assert(tv.screenText().canFind("LOCAL-READY"), "scrollback survives");
    bool jobAlive;
    for (const deadline = MonoTime.currTime + seconds(2); MonoTime.currTime < deadline;)
    {
        tv.pump();
        if (tv.foregroundProcessName.length)
        {
            jobAlive = true;
            break;
        }
        Thread.sleep(10.msecs);
    }
    assert(jobAlive, "the running job survives");

    rex = new TestRex;
    rex.takeControl = false;
    h.rex = rex;
    const second = sampleRemoteView();
    h.applyRexView(second);
    assert(h.ws.focused != localId);
    h.applyRexUpdate(RexUpdate(RexUpdateKind.sessionGone, sessionId: "another"));
    assert(h.ws.focused != localId, "not the one that is shown");
    h.applyRexUpdate(RexUpdate(RexUpdateKind.sessionGone, sessionId: "session:1"));
    assert(h.ws.focused == localId && h.pool.byId(localId) is tv);
    assert(tv.s.child == pid && !tv.s.childExited);
    assert(tv.screenText().canFind("LOCAL-READY"));
    bool picked;
    foreach (ref root; h.globalTree())
        if (root.kind == GlobalNodeKind.localRoot)
            foreach (ref node; root.children)
                if (node.kind == GlobalNodeKind.localPane && node.paneId == localId)
                {
                    h.pickGlobalNode(node);
                    picked = true;
                }
    assert(picked);
    assert(h.ws.focused == localId && h.pool.byId(localId) is tv);
    assert(tv.s.child == pid && !tv.s.childExited);
}

version (unittest)
{
    // Writes down what it would ask of the server.
    private class LayoutRex : TestRex
    {
        string[] asked;
        ulong serial;

        private ulong ask(T...)(T what)
        {
            import std.conv : text;

            static if (T.length)
                asked ~= text(what);
            return ++serial;
        }

        override ulong resizeSplit(string a, string b, bool isVertical, double ratio)
            => ask("split ", a, " ", b, isVertical ? " down" : " across");
        override ulong resizeLayer(string layerId, in double[4] bounds)
        {
            last = bounds;
            return ask("layer ", layerId);
        }
        override ulong moveBlock(string id, string anchor, RexSide side) => ask("move ", id, " ", side, " ", anchor);
        override ulong moveWindow(string id, string before) => ask("window ", id, " before ", before);
        override ulong floatBlock(string id, in double[4] bounds) => ask("float ", id);
        override ulong restoreLayer(string layerId) => ask("restore ", layerId);
        override ulong renameBlock(string id, string label) => ask("block ", id, " is ", label);
        override ulong renameWindow(string id, string label) => ask("window ", id, " is ", label);
        override void splitRunning(string id, string command, string cwd) { cast(void) ask("run ", id, " ", command); }

        double[4] last;
    }

    private RexLayerBlock remoteBlock(string id)
        => RexLayerBlock(blockId: id, label: id, creatorName: "com.superlogical.terminal", ui: ["terminal"]);

    private RexLayoutNode leafOf(string id)
    {
        auto n = new RexLayoutNode;
        n.blockId = id;
        return n;
    }

    // Side by side, each split in two again on its right.
    private RexLayer tiledLayer(string[] ids, double ratio = 0.5)
    {
        RexLayer l = {layerId: "layer:tiled", kind: "tiled"};
        foreach (id; ids)
            l.blocks ~= remoteBlock(id);
        RexLayoutNode right;
        foreach_reverse (id; ids)
        {
            auto leaf = leafOf(id);
            if (right is null)
            {
                right = leaf;
                continue;
            }
            auto n = new RexLayoutNode;
            n.split = new RexSplit;
            n.split.direction = "horizontal";
            n.split.ratio = ratio;
            n.split.before = leaf;
            n.split.after = right;
            right = n;
        }
        l.layout = right;
        return l;
    }

    private RexLayer floatingLayer(string layerId, string block, double x, double y, double w, double h)
    {
        import sparkles.rex : RexRect;

        RexLayer l = {layerId: layerId, kind: "floating", bounds: RexRect(x, y, w, h, true)};
        l.blocks = [remoteBlock(block)];
        l.layout = leafOf(block);
        return l;
    }

    private RexSessionView viewOfWindows(RexWindow[] windows...)
    {
        RexSessionView v = {sessionId: "session:1", revision: 1, activeWindowId: windows[0].windowId};
        v.windows = windows.dup;
        return v;
    }

    private RexWindow windowOf(string id, string focused, RexLayer[] layers...)
    {
        RexWindow w = {windowId: id, label: id, focusedBlockId: focused};
        w.layers = layers.dup;
        return w;
    }

    // A host of 90 by 24 cells of 10 by 20 pixels, that shows a Rex session.
    private WorkspaceHost* layoutHost(LayoutRex rex)
    {
        auto h = new WorkspaceHost;
        h.paneOptions = (in PaneSpec spec, bool shell) => TerminalViewOptions.init;
        h.theme = ChromeTheme.of(RgbColor(0xcd, 0xd6, 0xf4), RgbColor(0x1e, 0x1e, 0x2e));
        h.cellW = 10;
        h.cellH = 20;
        h.rex = rex;
        return h;
    }

    private void show(WorkspaceHost* h, const RexSessionView view) { h.applyRexView(view); }

    private enum testArea = Rect(0, 0, 900, 480);
}

@("workspace_host.applyRexView.floatingMinimizedAndZoomedLayers")
@system unittest
{
    auto rex = new LayoutRex;
    auto h = layoutHost(rex);
    scope (exit) cast(void) h.pool.closeAll();
    auto hidden = floatingLayer("layer:hidden", "block:3", 0, 0, 0.5, 0.5);
    hidden.state = "minimized";
    auto view = viewOfWindows(
        windowOf("window:1", "block:2", tiledLayer(["block:1"]), hidden,
            floatingLayer("layer:front", "block:2", 0.25, 0.25, 0.5, 0.5)),
        windowOf("window:2", "block:4", floatingLayer("layer:only", "block:4", 0, 0, 1, 1)));
    h.applyRexView(view);

    assert(h.ws.tabs.length == 2 && h.ws.panesOf(0).length == 3, "no block is lost");
    assert(h.ws.tabs[0].floats.length == 2 && h.ws.tabs[0].floats[0].minimized);
    assert(h.ws.focused == h.rexPane["block:2"]);
    assert(h.ws.tabs[1].layout.nodes.length == 0 && h.ws.panesOf(1) == [h.rexPane["block:4"]],
        "a window may have floating panes only");

    h.layout(testArea);
    assert(h.boxes.length == 2 && h.boxes[1].layer == 1 && h.boxes[1].id == h.rexPane["block:2"]);
    const r = h.boxes[1].outer;
    // The one in front has the pointer where it lies, its frame is no content.
    assert(h.boxAt(r.x + r.width / 2, r.y + r.height / 2).id == h.rexPane["block:2"]);
    assert(h.contentAt(r.x + r.width / 2, r.y + 2) is null);
    assert(h.boxAt(r.x - 3, r.y - 3).id == h.rexPane["block:1"]);

    // The minimized one comes back when the user picks it.
    assert(h.ws.focusPane(h.rexPane["block:3"]));
    h.focusRemoteFocused();
    assert(rex.asked == ["restore layer:hidden"]);

    h.ws.current = 1;
    h.layout(testArea);
    assert(h.boxes.length == 1 && h.boxes[0].id == h.rexPane["block:4"]);

    view.windows[0].zoomedBlockId = "block:2";
    view.revision = 2;
    h.applyRexView(view);
    h.layout(testArea);
    assert(h.boxes.length == 1 && h.boxes[0].outer == h.panesArea, "the zoomed one is alone");
}

@("workspace_host.applyRexView.moreThanTheLocalLimits")
@system unittest
{
    import std.conv : text;

    auto h = layoutHost(new LayoutRex);
    scope (exit) cast(void) h.pool.closeAll();
    RexWindow[] windows;
    foreach (w; 0 .. maxTabs + 3)
    {
        string[] ids;
        foreach (b; 0 .. w == 0 ? maxPanesPerTab + 4 : 1)
            ids ~= text("block:", w, "-", b);
        windows ~= windowOf(text("window:", w), ids[$ - 1], tiledLayer(ids, 1.0 / ids.length));
    }
    show(h, viewOfWindows(windows));
    enum panes = maxTabs + 2 + maxPanesPerTab + 4;
    assert(h.ws.tabs.length == windows.length && h.ws.panesOf(0).length == maxPanesPerTab + 4);
    assert(h.rexPane.length == panes && h.pool.length == panes);
    foreach (block, id; h.rexPane)
        assert(h.pool.byId(id) !is null && h.ws.spec(id).rexBlockId == block);

    // Each window is in the tree, and the last one can be shown.
    h.layout(testArea);
    assert(h.treeTabs(compact: false).length == windows.length);
    h.ws.current = windows.length - 1;
    h.layout(testArea);
    assert(h.boxes.length == 1 && h.boxes[0].id == h.rexPane[text("block:", windows.length - 1, "-0")]);

    // With as many tabs the user's own rule is unchanged.
    Refusal why;
    assert(h.ws.split(Axis.x, why) != 0);
    h.ws.current = 0;
    assert(h.ws.split(Axis.x, why) == 0 && why == Refusal.tooManyPanes);
}

@("workspace_host.moveDivider.theServerHasTheLastWord")
@system unittest
{
    auto rex = new LayoutRex;
    auto h = layoutHost(rex);
    scope (exit) cast(void) h.pool.closeAll();
    auto view = viewOfWindows(windowOf("window:1", "block:1", tiledLayer(["block:1", "block:2"])));

    int shown()
    {
        h.layout(testArea);
        return dividerAt(h.dividers[0]);
    }

    h.applyRexView(view);
    const middle = shown;
    assert(h.moveDivider(h.dividers[0], middle + 10));
    assert(rex.asked == ["split block:1 block:2 across"]);
    assert(shown == middle + 10, "at once");

    // A view that was on its way knows nothing of it yet.
    h.applyRexView(view);
    assert(shown == middle + 10, "no jump back while the server has not answered");
    h.applyRexUpdate(RexUpdate(RexUpdateKind.layoutDone, serial: rex.serial));
    assert(shown == middle + 10);

    // Refused, or moved by another client meanwhile: what the server says counts.
    h.applyRexView(view);
    assert(shown == middle);

    // The answer to an older drag leaves the newer one alone.
    assert(h.moveDivider(h.dividers[0], middle + 5));
    const older = rex.serial;
    shown;
    assert(h.moveDivider(h.dividers[0], middle + 8));
    h.applyRexUpdate(RexUpdate(RexUpdateKind.layoutDone, serial: older));
    h.applyRexView(view);
    assert(shown == middle + 8);

    // Nor does a new connection keep anything of it.
    h.applyRexUpdate(RexUpdate(RexUpdateKind.bootstrap, view: view));
    assert(shown == middle);
}

@("workspace_host.dragDivider.aViewComesInTheMiddle")
@system unittest
{
    auto rex = new LayoutRex;
    auto h = layoutHost(rex);
    scope (exit) cast(void) h.pool.closeAll();
    show(h, viewOfWindows(windowOf("window:1", "block:2", tiledLayer(["block:1", "block:2"]))));
    h.layout(testArea);

    void press()
    {
        h.layout(testArea);
        const r = h.dividerRects[$ - 1];
        h.dragDivider(r.x, r.y + 100, true, true);
        assert(h.draggingDivider);
    }

    void drag(int x, bool down) { h.dragDivider(x, h.dividerRects[0].y + 100, down, false); }

    // Another client adds a pane on the left: the border between the two goes on moving.
    press;
    drag(600, true);
    show(h, viewOfWindows(windowOf("window:1", "block:2",
        tiledLayer(["block:0", "block:1", "block:2"], 0.25))));
    h.layout(testArea);
    assert(h.draggingDivider);
    foreach (x; [610, 620, 630])
        drag(x, true);
    assert(rex.asked.length == 0, "nothing is sent while it moves");
    drag(640, false);
    assert(rex.asked == ["split block:1 block:2 across"] && !h.draggingDivider);

    // The pane behind it goes: there is nothing to drag, and nothing is sent.
    press;
    show(h, viewOfWindows(windowOf("window:1", "block:0", tiledLayer(["block:0", "block:1"]))));
    h.layout(testArea);
    assert(!h.draggingDivider);
    drag(300, false);
    // So does the whole window.
    press;
    show(h, viewOfWindows(windowOf("window:2", "block:9", tiledLayer(["block:9"]))));
    h.layout(testArea);
    assert(!h.draggingDivider && h.dividers.length == 0);
    h.dragDivider(300, 100, false, false);
    assert(rex.asked.length == 1);
}

@("workspace_host.dragFloat.movesSizesAndEndsWithItsLayer")
@system unittest
{
    auto rex = new LayoutRex;
    auto h = layoutHost(rex);
    scope (exit) cast(void) h.pool.closeAll();
    auto view = viewOfWindows(windowOf("window:1", "block:1", tiledLayer(["block:1"]),
        floatingLayer("layer:1", "block:2", 0.25, 0.25, 0.5, 0.5)));
    h.applyRexView(view);
    h.layout(testArea);
    const Rect was = h.boxes[1].outer;

    // By its title. It follows as an outline and is sent once.
    assert(h.affordanceAt(was.x + 50, was.y + 5) == Affordance.drag);
    h.dragDivider(was.x + 50, was.y + 5, true, true);
    assert(h.draggingDivider && h.ws.focused == h.rexPane["block:2"], "a press focuses it");
    rex.asked = null;
    foreach (i; 1 .. 5)
        h.dragDivider(was.x + 50 + 20 * i, was.y + 5 + 20, true, false);
    assert(rex.asked.length == 0);
    h.dragDivider(was.x + 50 + 80, was.y + 5 + 20, false, false);
    assert(rex.asked == ["layer layer:1"] && !h.draggingDivider);
    h.layout(testArea);
    Rect now = h.boxes[1].outer;
    assert(now.x == was.x + 80 && now.y == was.y + 20 && now.width == was.width && now.height == was.height);
    assert(rex.last[2 .. 4] == [0.5, 0.5], "its size is exactly what it was");

    // By its corner, far beyond the window: it ends at the window's.
    h.dragDivider(now.x + now.width - 2, now.y + now.height - 2, true, true);
    h.dragDivider(5000, 5000, false, false);
    assert(rex.asked.length == 2 && rex.last[0] + rex.last[2] <= 1 && rex.last[1] + rex.last[3] <= 1);
    h.layout(testArea);
    now = h.boxes[1].outer;
    assert(now.x + now.width == h.panesArea.x + h.panesArea.width / 10 * 10);

    // The layer is closed while it is held.
    h.dragDivider(now.x + 50, now.y + 5, true, true);
    assert(h.draggingDivider);
    show(h, viewOfWindows(windowOf("window:1", "block:1", tiledLayer(["block:1"]))));
    h.layout(testArea);
    assert(!h.draggingDivider);
    h.dragDivider(now.x + 90, now.y + 5, false, false);
    assert(rex.asked.length == 2);

    // A tab with no room for it still has it inside.
    const r = WorkspaceHost.draggedFloat(Rect(0, 0, 5, 2), true, -10, -10, 5, 2);
    assert(r == Rect(0, 0, 5, 2));
}

@("workspace_host.run.layoutCommandsGoToTheServer")
@system unittest
{
    auto rex = new LayoutRex;
    auto h = layoutHost(rex);
    scope (exit) cast(void) h.pool.closeAll();
    auto view = viewOfWindows(
        windowOf("window:1", "block:1", tiledLayer(["block:1", "block:2"])),
        windowOf("window:2", "block:3", tiledLayer(["block:3"])),
        windowOf("window:3", "block:4", tiledLayer(["block:4"]),
            floatingLayer("layer:1", "block:5", 0.1, 0.1, 0.5, 0.5)));
    h.applyRexView(view);
    h.layout(testArea);
    const before = h.ws.panesOf(0);

    string[] run(TermCommand c)
    {
        rex.asked = null;
        auto host = SignalledHost(null);
        cast(void) h.run(host, KeyCommand(c), Rect.init);
        return rex.asked;
    }

    assert(run(TermCommand.movePaneRight) == ["move block:1 right block:2"]);
    assert(run(TermCommand.movePaneLeft) == [], "nothing is there");
    assert(run(TermCommand.resizeRight) == ["split block:1 block:2 across"]);
    assert(run(TermCommand.floatPane) == ["float block:1"]);
    assert(run(TermCommand.moveTabLeft) == []);
    assert(run(TermCommand.moveTabRight) == ["window window:1 before window:3"]);
    assert(h.ws.current == 0 && h.ws.panesOf(0) == before, "the layout is the server's to change");

    h.ws.current = 1;
    assert(run(TermCommand.moveTabLeft) == ["window window:2 before window:1"]);
    assert(run(TermCommand.moveTabRight) == ["window window:2 before "], "last");

    h.ws.current = 2;
    assert(h.ws.focusPane(h.rexPane["block:5"]));
    h.layout(testArea);
    assert(run(TermCommand.movePaneRight) == ["layer layer:1"] && rex.last[0] > 0.1);
    assert(run(TermCommand.resizeDown) == ["layer layer:1"]);
    assert(run(TermCommand.floatPane) == ["move block:5 right block:4"], "back among the tiled ones");

    rex.asked = null;
    assert(h.runInNewPane("make -j4") && rex.asked == ["run block:5 make -j4"]);
    assert(h.ws.panesOf(2).length == 2 && !h.openDocument("/tmp/x.md", h.ws.focused));
}

@("workspace_host.askName.sendsTheNameOfWhatWasAsked")
@system unittest
{
    auto rex = new LayoutRex;
    auto h = layoutHost(rex);
    scope (exit) cast(void) h.pool.closeAll();
    auto view = viewOfWindows(windowOf("window:1", "block:1", tiledLayer(["block:1"])),
        windowOf("window:2", "block:2", tiledLayer(["block:2"])));
    h.applyRexView(view);

    void answer(string more)
    {
        auto prompt = cast(RenamePrompt) h.surfaces.stack[$ - 1];
        assert(prompt !is null);
        prompt.paste(more);
        assert(prompt.confirm());
    }

    // Another client shows another tab while the question is there.
    h.askName(ofTab: true);
    view.activeWindowId = "window:2";
    h.applyRexView(view);
    answer(" build");
    assert(rex.asked == ["window window:1 is window:1 build"] && h.ws.tabs[0].titlePin == "window:1", "until the view says so");
    h.askName(ofTab: false);
    answer(" logs");
    assert(rex.asked[$ - 1] == "block block:2 is block:2 logs");
}

@("workspace_host.detachRex.clearsPaneMappingsAndMintsOnReturn")
@system unittest
{
    auto h = new WorkspaceHost;
    h.paneOptions = (in PaneSpec spec, bool shell) => TerminalViewOptions.init;
    scope (exit) cast(void) h.pool.closeAll();

    auto rex = new TestRex;
    rex.takeControl = false;
    h.rex = rex;
    const view = sampleRemoteView();
    h.applyRexView(view);
    const first = h.rexPane["block:1"];
    assert(first && h.ws.spec(first) !is null && h.pool.byId(first) !is null);

    h.detachRex();
    assert(h.rexPane.length == 0 && h.rexBridges.length == 0);
    assert(h.ws.panes.length == 0);

    rex = new TestRex;
    rex.takeControl = false;
    h.rex = rex;
    const returned = sampleRemoteView();
    h.applyRexView(returned);
    const again = h.rexPane["block:1"];
    assert(again && h.ws.spec(again) !is null && h.pool.byId(again) !is null,
        "the same Rex block mints a live pane after returning");
    assert(h.ws.panes.length == 1);
}

@("workspace_host.rexClose.confirmPaneAndTab")
@system unittest
{
    auto h = new WorkspaceHost;
    h.paneOptions = (in PaneSpec spec, bool shell) => TerminalViewOptions.init;
    scope (exit) cast(void) h.pool.closeAll();

    auto rex = new TestRex;
    rex.takeControl = false;
    h.rex = rex;
    const view = sampleRemoteView();
    h.applyRexView(view);
    const pane = h.rexPane["block:1"];
    assert(pane && h.ws.spec(pane) !is null);

    // Pane close: always asks; cancelling sends nothing, confirming sends once.
    h.closePane(pane);
    assert(rex.blocks == 0 && h.surfaces.stack.length == 1);
    assert(cast(CloseConfirm) h.surfaces.stack[$ - 1] !is null);
    h.surfaces.cancel();
    assert(rex.blocks == 0 && h.surfaces.stack.length == 0);
    h.closePane(pane);
    h.surfaces.confirm();
    assert(rex.blocks == 1 && h.surfaces.stack.length == 0);

    // Tab close follows the same policy.
    h.rexCloseConfirm = RexCloseConfirm.always;
    h.closeRexWindow(pane, *h.ws.spec(pane));
    assert(rex.windows == 0 && h.surfaces.stack.length == 1);
    h.surfaces.cancel();
    assert(rex.windows == 0 && h.surfaces.stack.length == 0);
    h.closeRexWindow(pane, *h.ws.spec(pane));
    h.surfaces.confirm();
    assert(rex.windows == 1 && h.surfaces.stack.length == 0);

    // Never closes immediately; ifProgram skips a shell block.
    h.rexCloseConfirm = RexCloseConfirm.never;
    h.closeRexWindow(pane, *h.ws.spec(pane));
    assert(rex.windows == 2 && h.surfaces.stack.length == 0);
    h.rexCloseConfirm = RexCloseConfirm.ifProgram;
    h.closePane(pane);
    assert(rex.blocks == 2 && h.surfaces.stack.length == 0);
}

@("workspace_host.rexClose.tabEvaluatesAllPanes")
@system unittest
{
    foreach (bool shellFirst; [true, false])
    {
        auto h = new WorkspaceHost;
        h.paneOptions = (in PaneSpec spec, bool shell) => TerminalViewOptions.init;
        scope (exit) cast(void) h.pool.closeAll();

        auto rex = new TestRex;
        rex.takeControl = false;
        h.rex = rex;
        const view = sampleRemoteViewWithProgram(shellFirst);
        h.applyRexView(view);
        h.rexCloseConfirm = RexCloseConfirm.ifProgram;
        const tabPanes = h.ws.panesOf(h.ws.current);
        assert(tabPanes.length == 2);
        const first = tabPanes[0];
        assert(first && h.ws.spec(first) !is null);

        h.closeRexWindow(first, *h.ws.spec(first));
        assert(rex.windows == 0 && h.surfaces.stack.length == 1);
        h.surfaces.cancel();
        assert(rex.windows == 0 && h.surfaces.stack.length == 0);
        h.closeRexWindow(first, *h.ws.spec(first));
        h.surfaces.confirm();
        assert(rex.windows == 1 && h.surfaces.stack.length == 0);
    }
}

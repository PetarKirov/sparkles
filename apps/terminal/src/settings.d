/**
The configuration schema (`TCF1`, docs/specs/terminal/config.md): one D
aggregate, `TerminalConfig`, whose JSON form is what `sparkles:wired` makes of
it. A field's name, type and default are declared here and nowhere else — the
config file, `terminal config show`, the starter file and the settings page
all reflect this declaration.

Sections are in the order a user meets them; the settings page shows fields
in declaration order (`TSP7`), so reordering a struct reorders the page.

Enum members are wire vocabulary (wired serialises them by name). A value
spelled with a keyword (`auto`) carries a `@WireName` instead of leaking an
underscore into every config file.

NOTE: no module-level `@safe:` — wired's decode/encode infers `@system` for
aggregates, and the templates instantiated against this schema must stay free
to infer.
*/
module settings;

import sparkles.metadata : colorValue, Description, Label, NumericInput, PreferredInput, Range, Section;
import sparkles.wired.overlay : WireSection;
import sparkles.wired.policy : WireName, WireOptional;

// The protocol policies are the emulator's own vocabulary: one declaration,
// which the configuration names (`TCF1`).
import sparkles.terminal_view.notification_log : NotifyWhen;
import sparkles.terminal_view.protocols : ClipboardReadPolicy, PasteConfirm;

import extra_keys : defaultExtraKeysSpec;
import keymap : defaultLeader, KeysConfig;

// ─────────────────────────────────────────────────────────────────────────────
// Closed domains.
// ─────────────────────────────────────────────────────────────────────────────

/// `TCF7`: when the extra-keys row shows.
enum ExtraKeysVisibility : ubyte
{
    /// While the soft keyboard is shown; hidden with a hardware keyboard.
    @WireName("auto") automatic,
    /// Always.
    always,
    /// Never.
    never,
}

/// `TSS1`: what a pane does when its program exits.
enum OnExit : ubyte
{
    /// Close on status 0, prompt otherwise.
    promptOnFailure,
    /// Always prompt (rerun, shell, close).
    prompt,
    /// Always close.
    close,
    /// Keep the screen with a status line.
    hold,
}

/// `TPR5`: what a tap (or long-press) on a link does.
enum LinkAction : ubyte
{
    /// Highlight it and confirm before opening.
    confirm,
    /// Open at once.
    open,
    /// Nothing: the gesture falls through.
    off,
}

/// `TCF9`: how buttons and menu items are labelled.
enum ButtonLabels : ubyte
{
    /// Icon and text.
    iconText,
    /// Text only.
    text,
    /// Icon only (the text stays the accessible name).
    icon,
}

/// `TCF10`: how confirmations over a pane are presented.
enum OverlayStyle : ubyte
{
    /// A card anchored at its subject (a sheet when no place fits).
    anchored,
    /// A bottom sheet.
    sheet,
}

/// `TCF11`: the touch selection menu.
enum SelectionMenu : ubyte
{
    /// The card on a large screen (a tablet, `TCF14`), the sheet on a phone.
    @WireName("auto") automatic,
    /// A bottom sheet with a swipeable action row.
    sheet,
    /// An anchored card of labelled actions.
    card,
    /// An anchored pill of icon-only actions.
    compact,
}

/// `TCF12`: what opens the tab and pane tree.
enum TabsOpener : ubyte
{
    /// The pill on a phone in portrait, the rail otherwise (a tablet too).
    @WireName("auto") automatic,
    /// A pill naming the current tab.
    pill,
    /// A rail of tab icons.
    rail,
}

/// `TCF13`: how panes are marked and labelled.
enum PaneChrome : ubyte
{
    /// No chrome; a pane's header shows on hover or tap.
    reveal,
    /// A one-line header on every pane.
    header,
    /// A frame with the title in its border.
    framed,
}

/// `SCV13`: how wide an overlay scrollbar is drawn on a touch screen.
enum ScrollbarWidth : ubyte
{
    /// A thin rail beside the content.
    thin,
    /// The full, expanded width: easier to see while it moves.
    wide,
}

/// `TDV2`: where a file opened from a pane appears.
enum OpenTarget : ubyte
{
    /// A new tab.
    tab,
    /// A split to the right of the requesting pane.
    splitRight,
    /// A split below it.
    splitDown,
    /// The platform's own handler.
    external,
}

// Rex (`TRX`).

/// `TRX2`: how a saved host routes to its server.
enum RexRoute : ubyte
{
    /// Connect directly to the endpoint.
    direct,
    /// Use the built-in Tailscale node (later slice).
    builtin,
}

/// `TRX8`: where a new Rex tab starts.
enum RexNewTabCwd : ubyte
{
    /// The focused pane's directory.
    inherit,
    /// The host's home directory.
    home,
    /// `rex.workspace.newTabCwdPath`.
    custom,
}

/// `TRX8`: when closing a Rex pane or tab asks first.
enum RexCloseConfirm : ubyte
{
    always,
    @WireName("if_program") ifProgram,
    never,
}

/// `TRX8`: the Undo Close window.
enum RexUndoClose : ubyte
{
    off,
    @WireName("30s") sec30,
    @WireName("1m") min1,
    @WireName("2m") min2,
    @WireName("5m") min5,
}

/// `TRX7`: which terminal theme the client declares to the server.
enum RexThemeChoice : ubyte
{
    @WireName("follow_server") followServer,
    @WireName("rex_default") rexDefault,
    @WireName("follow_chrome") followChrome,
    named,
}

/// `TRX7`: how typed input is echoed locally.
enum RexLocalEcho : ubyte
{
    off,
    adaptive,
    always,
}

/// `TRX7`: where a selection's foreground or background comes from.
enum RexSelectionColor : ubyte
{
    theme,
    foreground,
    background,
}

/// `TRX7`: how links that ask to open an app are handled.
enum RexAppLinks : ubyte
{
    @WireName("ask_first") askFirst,
    @WireName("always_open") alwaysOpen,
    @WireName("never_open") neverOpen,
}

// ─────────────────────────────────────────────────────────────────────────────
// Platform defaults (declared once, here).
// ─────────────────────────────────────────────────────────────────────────────

version (Android)
    /// The font the APK bundles (falling back to Android's own monospace).
    enum defaultFontFamily = "FiraCodeNerdFontMono";
else
    /// fontconfig's monospace on the desktop.
    enum defaultFontFamily = "monospace";

// ─────────────────────────────────────────────────────────────────────────────
// Sections.
// ─────────────────────────────────────────────────────────────────────────────

/// ditto
@WireSection
struct FontConfig
{
    @Description("Font path, family name or fontconfig-style preference list.")
    string family = defaultFontFamily;

    @Description("Font size in points.")
    @Range(6, 72, 1)
    @PreferredInput(NumericInput.slider)
    int size = 13;

    @Description("Family for the bold face; empty derives it from the primary.")
    string bold;

    @Description("Family for the italic face; empty derives it from the primary.")
    string italic;

    @Description("Family for the bold-italic face; empty derives it from the primary.")
    @Label("bold italic")
    string boldItalic;

    @Description("Codepoint routes: RANGE[,RANGE...]=FAMILY per entry.")
    @Label("codepoint map")
    string[] codepointMap;

    @Description("Directories searched for fonts instead of fontconfig.")
    @Label("font directories")
    string[] fontDir;
}

/// One colour scheme: `#rrggbb` (or `#rgb`) strings; an empty entry keeps the
/// emulator's own colour for that slot.
@WireSection
struct SchemeColors
{
    @Description("Default text colour.")
    @colorValue
    string foreground;

    @Description("Default background colour.")
    @colorValue
    string background;

    @Description("Cursor colour.")
    @colorValue
    string cursor;

    @Description("The 16-colour palette, color0 to color15.")
    @colorValue
    string[] palette;
}

/// The built-in dark scheme (Catppuccin Mocha).
enum SchemeColors builtinDark = SchemeColors(
    foreground: "#cdd6f4",
    background: "#1e1e2e",
    cursor: "#f5e0dc",
    palette: ["#45475a", "#f38ba8", "#a6e3a1", "#f9e2af", "#89b4fa", "#f5c2e7",
        "#94e2d5", "#bac2de", "#585b70", "#f38ba8", "#a6e3a1", "#f9e2af",
        "#89b4fa", "#f5c2e7", "#94e2d5", "#a6adc8"],
);

/// The built-in light scheme (Catppuccin Latte).
enum SchemeColors builtinLight = SchemeColors(
    foreground: "#4c4f69",
    background: "#eff1f5",
    cursor: "#dc8a78",
    palette: ["#5c5f77", "#d20f39", "#40a02b", "#df8e1d", "#1e66f5", "#ea76cb",
        "#179299", "#acb0be", "#6c6f85", "#d20f39", "#40a02b", "#df8e1d",
        "#1e66f5", "#ea76cb", "#179299", "#bcc0cc"],
);

/// ditto
@WireSection
struct ColorsConfig
{
    @Description("The scheme used while the system is dark.")
    SchemeColors dark = builtinDark;

    @Description("The scheme used while the system is light.")
    SchemeColors light = builtinLight;
}

/// ditto
@WireSection
struct Appearance
{
    FontConfig font;
    ColorsConfig colors;

    @Description("Switch between the dark and light schemes with the system.")
    @Label("follow system")
    bool followSystem = true;

    @Description("A built-in theme for the app's own chrome; empty derives it from the terminal colours.")
    @Label("chrome theme")
    string chromeTheme;
}

/// ditto
@WireSection
struct ExtraKeysConfig
{
    @Description("When the extra-keys row shows: auto, always or never.")
    ExtraKeysVisibility visible = ExtraKeysVisibility.automatic;

    @Description("The rows of keys, in Termux's extra-keys syntax.")
    string layout = defaultExtraKeysSpec;
}

/// ditto
@WireSection
struct Behaviour
{
    @Description("What a pane does when its program exits.")
    @Label("on exit")
    OnExit onExit = OnExit.promptOnFailure;

    @Description("Scrollback lines kept per pane; -1 keeps everything, 0 none.")
    @Range(-1, 10_000_000, 1000)
    long scrollback = -1;

    @Description("Reopen the last session's tabs, splits and directories at start.")
    bool restore = true;
}

/// ditto
@WireSection
struct LinksConfig
{
    @Description("What a tap on a link does: confirm, open or off.")
    LinkAction tap = LinkAction.confirm;

    @Description("What a long-press on a link does: confirm, open or off (off selects).")
    @Label("long press")
    LinkAction longPress = LinkAction.off;

    @Description("URI schemes Open may launch, beyond http, https and mailto.")
    string[] schemes;
}

/// ditto
@WireSection
struct PasteConfig
{
    @Description("When a paste is confirmed first: multiline, always or never.")
    PasteConfirm confirm = PasteConfirm.multiline;
}

/// ditto
@WireSection
struct Osc52Config
{
    @Description("Let programs set the clipboard (OSC 52).")
    bool write = true;

    @Description("Whether programs may read the clipboard: ask, allow or deny.")
    ClipboardReadPolicy read = ClipboardReadPolicy.ask;
}

/// ditto
@WireSection
struct ClipboardConfig
{
    @Label("OSC 52")
    Osc52Config osc52;
}

/// One grouping rule of the notification log (`TPG18`): the first rule whose
/// set fields all match assigns its group.
struct NotificationGroupRule
{
    @Description("Foreground program names, separated by |.")
    string app;

    @Description("A working-directory glob.")
    string cwd;

    @Description("A tab-title glob.")
    string tab;

    @Description("The group a matching notification falls in.")
    string group;
}

/// ditto
@WireSection
struct NotificationsConfig
{
    @Description("Turn program notifications (OSC 9, 99, 777) into toasts and system notifications.")
    bool enabled = true;

    @Description("When a notification reaches the system: unseen, always or never.")
    NotifyWhen when = NotifyWhen.unseen;

    @Description("The notification log's grouping rules, first match wins.")
    NotificationGroupRule[] groups;

    @Description("Processes the log groups as coding agents, beyond claude, codex, aider and the like.")
    string[] agents;
}

/// ditto
@WireSection
struct ProgramResumeConfig
{
    @Description("Offer authenticated local commands on next startup. Applies to new sessions.")
    ResumeMode mode;
    @Description("Allow unattended resume only for this exact absolute argv and reported directory in trusted mode.")
    string[] trustedArgv;
    @Description("Required absolute directory for trusted resume.")
    string trustedCwd;
    @Description("Android bootstrap profile only: absolute path to the guest resume adapter.")
    string guestLauncher;
}

enum ResumeMode : ubyte { off, ask, trusted }

/// ditto
@WireSection
struct ProgramStatusConfig
{
    @Description("Accept program activity reports (OSC 7501).")
    bool enabled = true;
    @Description("Show program activity in the tab tree.")
    bool showInTabs = true;
    @Description("Show program activity beside pane titles.")
    bool showInPaneHeaders = true;
    @Description("Notify on blocked, completed and failed tasks using the notification policy.")
    bool notify;
}

/// ditto
@WireSection
struct LanternConfig
{
    @Description("Show the key guide while a chord sequence is pending.")
    bool enabled = true;

    @Description("Milliseconds before the guide appears; 0 shows it at once.")
    @Label("delay (ms)")
    @Range(0, 5000, 50)
    int delayMs = 400;

    @Description("The chord that opens the guide: ctrl+shift+space, or ctrl+alt+space on Android.")
    string leader = defaultLeader;
}

/// ditto
@WireSection
struct UiConfig
{
    @Description("How buttons are labelled: iconText, text or icon.")
    @Label("button labels")
    ButtonLabels buttonLabels = ButtonLabels.iconText;

    @Description("Confirmations as an anchored card or a bottom sheet.")
    @Label("overlay style")
    OverlayStyle overlayStyle = OverlayStyle.anchored;

    @Description("The touch selection menu: auto (a card on a tablet, a sheet on a phone), "
        ~ "sheet, card or compact.")
    @Label("selection menu")
    SelectionMenu selectionMenu = SelectionMenu.automatic;

    @Description("What opens the tab and pane tree: auto, pill or rail.")
    @Label("tabs opener")
    TabsOpener tabsOpener = TabsOpener.automatic;

    @Description("How panes are marked: reveal, header or framed.")
    @Label("pane chrome")
    PaneChrome paneChrome = PaneChrome.reveal;
}

/// ditto
@WireSection
struct OpenConfig
{
    @Description("Where a file opened from a pane appears: tab, splitRight, splitDown or external.")
    OpenTarget target = OpenTarget.tab;

    @Description("Answer the openers in the terminal's sessions: xdg-open, open on macOS, sparkles-open.")
    bool intercept = true;
}

/// ditto
@WireSection
struct ViewerConfig
{
    @Description("Number the document's lines in the viewer.")
    @Label("line numbers")
    bool lineNumbers = false;

    @Description("Number the lines of its code blocks.")
    @Label("code line numbers")
    bool codeLineNumbers = false;
}

/// ditto
@WireSection
struct ScrollbarConfig
{
    @Description("How wide scrollbars are on a touch screen: thin or wide.")
    @Label("touch width")
    ScrollbarWidth touchWidth = ScrollbarWidth.thin;
}

/// `TRX2`: one saved Rex host.
@WireSection
struct RexHostConfig
{
    @WireOptional()
    @Description("Stable host id used by workspace state and SSH keys; empty derives from endpoint.")
    string id;

    @WireOptional()
    @Description("Host display name.")
    string label;

    @WireOptional()
    @Description("unix:///path.sock, ws://host:port, wss://host:port, http(s)://..., or ssh://user@host[:port][/socket].")
    string endpoint;

    @WireOptional()
    @Description("Default shell for new sessions, tabs and splits on this host; empty uses the server login shell.")
    string shell;

    @WireOptional()
    @Description("Accept remote-control actions from this host.")
    bool remoteControl = false;

    @WireOptional()
    @Description("Take control of remote panes on connect and resize them to this viewport.")
    @Label("take control")
    bool takeControl = true;

    @WireOptional()
    @Description("Allow Lua prompts from this host.")
    bool prompts = true;

    @WireOptional()
    @Description("Connect only on demand, for hardware keys; pauses automatic retries.")
    bool pauseRetries = false;

    @WireOptional()
    @Description("SSH login name when not written in the endpoint.")
    string sshUser;

    @WireOptional()
    @Description("SSH key file, or the SHA256:... fingerprint of a key in the agent; empty lets ssh choose.")
    string sshKey;

    @WireOptional()
    @Description("Pinned SSH host-key fingerprint (SHA256:...); empty asks on first connect, and after you clear it.")
    string sshHostKey;

    @WireOptional()
    @Description("Per-host connection timeout in ms; 0 uses rex.connection.connectTimeoutMs.")
    int connectTimeoutMs = 0;

    @WireOptional()
    @Description("Tailscale route: direct or builtin (builtin reserved for later).")
    RexRoute route = RexRoute.direct;
}

/// `TRX2`: SSH settings shared by saved hosts.
@WireSection
struct RexSshConfig
{
    @Description("SSH agent socket path; empty uses SSH_AUTH_SOCK.")
    string agent;
}

/// `TRX3`–`TRX4`: connection and retry settings.
@WireSection
struct RexConnectionConfig
{
    @Description("Control connection timeout in ms.")
    int connectTimeoutMs = 8000;

    @Description("Request timeout in ms.")
    int requestTimeoutMs = 8000;

    @Description("Reconnect automatically after transport loss.")
    bool reconnect = true;

    @Description("Delay between reconnect attempts in ms.")
    int retryDelayMs = 3000;

    @Description("Keep data streams and the control connection alive with pings.")
    bool keepalive = true;
}

/// `TRX8`: workspace and close policy for Rex sessions.
@WireSection
struct RexWorkspaceConfig
{
    @Description("Follow the server's active window and focused block.")
    bool followFocus = false;

    @Description("Allow commands and events to switch session and tab.")
    bool allowSessionTabSwitching = true;

    @Description("New tab working directory: inherit, home or custom.")
    RexNewTabCwd newTabCwd = RexNewTabCwd.inherit;

    @Description("Absolute path on the host for newTabCwd = custom.")
    string newTabCwdPath;

    @Description("Generate tab and pane titles from the foreground program and directory when no label is set.")
    bool generatedTitles = false;

    @Description("When closing a pane, tab or session asks first: always, if_program or never.")
    RexCloseConfirm closeConfirm = RexCloseConfirm.always;

    @Description("Undo Close time limit: off, 30s, 1m, 2m or 5m.")
    RexUndoClose undoClose = RexUndoClose.min1;

    @Description("Restore the last selected host, session, tab and pane on launch.")
    bool restoreLast = true;

    @Description("Show tab numbers.")
    bool tabNumbers = false;

    @Description("Show activity in tabs.")
    bool showActivity = true;
}

/// `TRX7`: local display and server-theme policy for Rex panes.
@WireSection
struct RexTerminalConfig
{
    @Description("Theme declared to the server: follow_server, rex_default, follow_chrome or named.")
    RexThemeChoice theme = RexThemeChoice.followServer;

    @Description("Theme name when theme = named.")
    string themeName;

    @Description("Local echo: off, adaptive or always.")
    RexLocalEcho localEcho = RexLocalEcho.off;

    @Description("Keep program-set cell backgrounds.")
    bool keepProgramBackground = false;

    @Description("Copy on selection.")
    bool copyOnSelection = false;

    @Description("Own PRIMARY selection.")
    bool primarySelection = false;

    @Description("Shift+middle click pastes.")
    bool shiftMiddleClickPaste = false;

    @Description("Selection foreground source.")
    RexSelectionColor selectionForeground = RexSelectionColor.theme;

    @Description("Selection background source.")
    RexSelectionColor selectionBackground = RexSelectionColor.theme;

    @Description("Show recent paths in the path browser.")
    bool showRecentPaths = true;

    @Description("Scroll speed multiplier (0.25 to 5.0).")
    float scrollMultiplier = 1.0;

    @Description("How app links open: ask_first, always_open or never_open.")
    RexAppLinks linksOpenApps = RexAppLinks.askFirst;
}

/// `TRX9`: activity and notification policy for Rex programs.
@WireSection
struct RexActivityConfig
{
    @Description("Notify on working state.")
    bool working = false;

    @Description("Notify on blocked/needs-input state.")
    bool blocked = true;

    @Description("Notify on error.")
    bool error = true;

    @Description("Notify on done.")
    bool done = true;

    @Description("Pass through program desktop notifications.")
    bool programMessages = true;

    @Description("Play activity sounds where available.")
    bool sounds = false;
}

/// `TRX10`: Tailscale settings, reserved until Tailscale support lands.
@WireSection
struct RexTailscaleConfig
{
    @Description("Use the built-in Tailscale node when available.")
    bool builtin = false;
}

/// `TRX2`, `TRX11`: the Rex configuration section.
@WireSection
struct RexConfig
{
    @Description("Saved Rex hosts.")
    RexHostConfig[] hosts;

    @Description("Client label shown to servers; empty uses hostname.")
    string clientLabel;

    @Description("Sync shared hosts from the connected server's hosts.list.")
    bool syncSharedHosts = true;

    @Description("Layer this computer's Rex config over other hosts (future).")
    bool localRexConfig = true;

    @Description("Pass --session-naming to rex skill setup (future).")
    bool agentSessionNaming = false;

    @Description("Download directory; empty uses the platform download folder.")
    string downloadDirectory;

    RexConnectionConfig connection;
    RexWorkspaceConfig workspace;
    RexTerminalConfig terminal;
    RexActivityConfig activity;
    RexSshConfig ssh;
    RexTailscaleConfig tailscale;
}
/// The whole configuration (`TCF1`). `TerminalConfig.init` is the defaults
/// layer.
struct TerminalConfig
{
    @Section("Appearance")
    Appearance appearance;
    @Label("extra keys") @Section("Keyboard")
    ExtraKeysConfig extraKeys;
    @Section("When a program exits")
    Behaviour behaviour;
    @Section("Links")
    LinksConfig links;
    @Section("Paste")
    PasteConfig paste;
    @Section("Clipboard")
    ClipboardConfig clipboard;
    @Section("Notifications")
    NotificationsConfig notifications;
    @Section("Program status")
    ProgramStatusConfig programStatus;
    @Section("Program resume")
    ProgramResumeConfig programResume;
    @Section("Key guide")
    LanternConfig lantern;
    @Label("interface") @Section("Interface")
    UiConfig ui;
    @Label("opening files") @Section("Opening files")
    OpenConfig open;
    @Section("Viewer")
    ViewerConfig viewer;
    @Section("Scrollbars")
    ScrollbarConfig scrollbar;
    /// The binding overlay: context → chord path → command, `null` unbinding
    /// (`TKM8`). Contexts are `overlay` and `pane`; `leader` spells the leader.
    @Description("Key bindings over the defaults: context, chord path, command or null.")
    KeysConfig keys;
    @Section("Rex")
    RexConfig rex;
}

// ─────────────────────────────────────────────────────────────────────────────
// Tests.
// ─────────────────────────────────────────────────────────────────────────────

@("settings.TerminalConfig.roundTripsThroughWired")
@system unittest
{
    import sparkles.wired.json : fromJSON, toJSON;

    auto text = toJSON(TerminalConfig.init);
    assert(!text.hasError, text.error.toString);
    auto back = fromJSON!TerminalConfig(text.value[]);
    assert(!back.hasError, back.error.toString);
    assert(back.value == TerminalConfig.init);
}

@("settings.TerminalConfig.keywordMembersKeepTheirSpelling")
@system unittest
{
    import std.algorithm.searching : canFind;

    import sparkles.wired.json : fromJSON, toJSON;

    auto text = toJSON(TerminalConfig.init);
    assert(text.value[].canFind(`"visible":"auto"`), text.value[]);
    assert(text.value[].canFind(`"tabsOpener":"auto"`), text.value[]);

    auto r = fromJSON!ExtraKeysConfig(`{"visible":"never","layout":"[]"}`);
    assert(!r.hasError, r.error.toString);
    assert(r.value.visible == ExtraKeysVisibility.never);
}

@("settings.RexHostConfig.partialHostDecodes")
@system unittest
{
    import sparkles.wired.json : fromJSON;
    import sparkles.wired.overlay : Sparse;

    auto one = fromJSON!RexHostConfig(`{"endpoint":"ws://host:1"}`);
    assert(!one.hasError, one.error.toString);
    assert(one.value.endpoint == "ws://host:1" && one.value.prompts
        && !one.value.remoteControl && one.value.takeControl
        && one.value.route == RexRoute.direct);

    auto cfg = fromJSON!(Sparse!TerminalConfig)(`{"rex":{"hosts":[{"endpoint":"ws://host:1"}]}}`);
    assert(!cfg.hasError, cfg.error.toString);
}

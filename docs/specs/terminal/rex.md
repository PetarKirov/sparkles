---
status: accepted
owner: sparkles:terminal
reviewed: 2027-01-01
---

# Rex remote terminals (`TRX`)

## Abstract

`sparkles:terminal` can attach to a Rex server and present its sessions in the
same workspace as local panes. A Rex server owns the shells, their processes,
the layout of tabs and splits, and the terminal streams; the app is a client
that mirrors them. The protocol lives in `sparkles:rex`, the pane mirror in
`sparkles:terminal-view`, and the host, workspace and settings integration in
`apps/terminal`.

## Introduction

A terminal is useful on one machine, but people often have a shell running on
another: a desktop in the room, a server in a tailnet, a phone that wants to
join the same session. Rex exposes those sessions over a WebSocket control
protocol and per-block data streams carrying Ghostty snapshots and live VT
output. The reference clients show the model: a server has sessions; a session
has windows (tabs), layers and blocks (panes); a terminal block has a data
connection, input methods, ownership and status events.

Sparkles already has the emulator, the workspace, the settings page and the
transport seams. The hard part is keeping one authority: the server owns the
layout, while the app owns its chrome, input and local panes. Mirroring a
remote terminal means suppressing the local pty's answers, feeding the
snapshot and live bytes into the same `TerminalView`, and mapping server
windows and blocks onto the existing tabs and panes without inventing layout.

This page specifies the first slice: desktop and Android WebSocket and Unix
socket connections, session attach and view, tiled terminal blocks, the remote
mirror, basic input, resize and ownership, the `rex` configuration section and
host editing, and desktop connections over SSH. Tailscale, uploads, downloads, ports,
program resume and Lua actions follow in later slices. The wire protocol is specified here; the
terminal's own configuration, keymap and session pages keep their
responsibilities.

## 1. Endpoints and hosts (`TRX1`)

**TRX1: Endpoint vocabulary.** An endpoint **must** be one of:

- `unix:///absolute/path.sock`, with percent escapes decoded in the path, or a
  bare absolute path;
- `ws://host[:port]`, `http://host[:port]`, `tcp://host:port` for a plaintext
  WebSocket, defaulting to port 80 for `ws://` and `http://`;
- `wss://host[:port]`, `https://host[:port]` for TLS, defaulting to port 443;
- `ssh://[user@]host[:port][/socket]` for a server's Unix socket on another machine
  ([TRX2](#_1-1-ssh-trx2)).

Scheme and host names **must** be lower-cased and canonicalized; default ports
and a trailing slash are dropped from the canonical spelling. A WebSocket
endpoint with a path, query or fragment is refused. IPv6 hosts are bracketed.
`REX_SERVER`, when non-blank, overrides the default local endpoint; otherwise
Linux uses `$XDG_RUNTIME_DIR/rex/server.sock` (or `/run/user/<uid>/rex/server.sock`)
and macOS uses `~/Library/Application Support/rex/server.sock`.

**TRX2: Host configuration.** A saved Rex host **must** carry a stable id, a
label, an endpoint, an optional default shell, remote-control and prompt flags,
SSH fields and a connection timeout. Non-secret host fields live in
`config.json` under `rex.hosts`; the host id keys runtime state and platform
secrets. An endpoint override from the command line or `REX_SERVER` **must**
not be written into `config.json`. A host with `pauseRetries` **must** connect only
when the user opens it: not at start, not for its catalog, and not again by itself after
a loss.

### 1.1. SSH (`TRX2`)

**One connection.** The system's OpenSSH client **must** make the connection, started
with an argument vector and never through a shell. One process for each host, login name,
key and remote socket **must** carry the control connection, the terminals, the catalog
and the host test, after one login, over a forward of the remote Unix socket. The local end **must**
be a Unix socket with mode 0600 in a directory with mode 0700, made for this connection
and removed with it; no TCP port is opened. Agent, X11 and every other forwarding of
`ssh_config` is off. The process **must** end 15 s after its last user, at once when the
program ends, and also when the program is killed: the command on the host reads a pipe
that closes then.

**Precedence.** The address wins over `sshUser`; `sshUser`, `sshKey` and
`rex.ssh.agent` win over the user's `ssh_config`, which may still name the host, a jump
host and keys. What `ssh_config` says about host keys, forwarding, commands and
multiplexing has no effect on the host itself; a jump host is reached as `ssh_config`
and the user's known hosts say. `sshKey` is a file, or the `SHA256:…` fingerprint of a
key in the agent; if it is not there the connection **must** fail instead of trying
others. An address from the command line or `REX_SERVER` has no saved host, so it has no
key, no pin and no stored secret.

**The remote socket.** A path in the address is used as it is. Without one, the host
**must** be asked, in the same connection, which of a server's default places
(`$XDG_RUNTIME_DIR/rex/server.sock`, `/run/user/<uid>/rex/server.sock`,
`~/Library/Application Support/rex/server.sock`) holds a socket; when none does, the
error says so. The answer is untrusted: an absolute path of at most 107 bytes without
control characters, or it is refused. The command is the same text for every host.

**Trust.** Before any login, a handshake without authentication **must** learn the key
that the host offers. It **must** equal the pin `sshHostKey`, or, without a pin, be
approved by the user, who sees the address, the type and the `SHA256:…` fingerprint. The
login **must** then accept exactly that key. Enter alone does not approve it, since the
question can appear while the user types. An approval is saved as the host's pin; for an
address without a saved host it lasts until the program ends. A key that differs from the
pin or from the approved one **must** be refused without a question, before the login;
only clearing the pin in the settings leads to a new question. A saved pin stays when the
address of its host changes, because the same machine can have a new address; another
machine is then refused.

**Secrets.** A passphrase, password or PIN that `ssh` needs **must** be asked for in the
program, without being shown, and go to `ssh` through a private pipe. It **must not**
appear in arguments, the environment, files, logs, messages, `config.json` or saved
workspace state. On request it is kept in the platform's secret store, and only once it
has worked, under the host's stable id together with the words of the question, so that
it never answers for another machine such as a jump host. A stored secret that fails is
tried once. Removing the host removes its secrets. On Linux the store is the Secret
Service of the session bus; elsewhere nothing is stored, and the agent serves that
purpose. One-time codes and PINs are never offered for storing.

**Questions.** Only what the user started may ask: opening a host, or its test. A catalog
**must not**; it reports that the host needs an answer, makes no further attempts, and
joins the connection once the user has made one. A question **must** disappear when its
connection is given up. A refusal, an unaccepted login or a wrong key **must** end the
automatic retries; transport failures keep them. While one host waits for its user, every
other connection **must** go on, and detaching **must** return at once.

**Platforms.** Linux and macOS use the `ssh` on `PATH`. The Android app has no SSH client
of its own: an `ssh://` host **must** fail there with a message that names the
alternatives, a forward made in a terminal or a `wss://` address, and **must not** fall
back to anything else or try again by itself.

## 2. Control connection (`TRX3`–`TRX4`)

**TRX3: Handshake.** The control connection **must** open `/api/control` with
subprotocol `rex.control.v1`. The client **must** send a `hello` under 512 bytes
within five seconds, advertising API revision 64 and minimum 0, with its client
name, platform, version, optional label and optional reconnect token. The
server's first message **must** be a `welcome` with protocol `rex.control.v1` and
a nonzero `limits.max_message_bytes`; any other first message is refused. The
negotiated `api_revision` **must** be within the offered range.

**TRX4: Ordering and reconnect.** Requests **must** carry nonempty string ids;
responses **must** be matched by id, with server errors surfaced as API errors.
The client **must** queue events in arrival order. A response's `seq` is the
last event queued before the request started, and stands for the events up to it
as far as it reports them: a session list for the changes of the list, a view for
the changes of its own session, and no response for what a program reported. The
caller applies the response first, skips the events that it stands for, and applies
each later event once, when its turn comes. It **must** check this for each event of
a batch, since a request made for one event may answer the next ones. A request
that failed stands for nothing, and what it was made for **must** be fetched again
unless the server refused it. A server sends `event_dropped` in place of an event
that is too large, and the client **must** fetch what it changed. A field whose value is `null` **must** be read as absent;
any other malformed value **must** be an error. A `session_view_changed` event carries only a revision, so
the client **must** fetch `session.view` when the revision is higher than the
held view, and **must** drop a view that is older than the held one. Revisions and
sequence numbers count different things and are never compared. Each connection
counts from 1. On reconnect the client **must** send the latest reconnect token,
forget the order and the views of the last connection, reload every session view,
and resume data streams where possible. When the attached session is gone, in an
event, in a list or after a reconnect, the client **must** return to the local
workspace, or say that it shows another session. Switching sessions **must** detach
the old one, and a refused switch keeps it. Input
**must** not be replayed across a disconnect. A stream of pings or fragments
**must not** extend a request's deadline. A complete event read at expiry
**must** reach the event queue exactly once even when the request times out.

## 3. Sessions, windows, layers and blocks (`TRX5`)

**TRX5: Server-authoritative view.** The client **must** treat `session.bootstrap`
and `session.view` as authoritative: windows are tabs in view order, tiled
layers define pane splits and ratios, floating layers sit over tiled content,
zoomed blocks fill the window, and blocks are panes. `session.bootstrap` with
event scope `all` attaches the selected session or the requested session ids.
The client **must** ignore unknown fields and events. A block with `ui`
containing `terminal` is a terminal pane; an older server's blocks are
classified by creator `com.superlogical.terminal`. Detached blocks belong in a
block list, not a tab.

## 4. Terminal data stream (`TRX6`)

**TRX6: Data handshake and framing.** For an attached terminal block the client
**must** request `data.connect` with `data_ref_id = "terminal"` and subprotocol
`rex.data.terminal.v1`, decode the 22-character base64url ticket to 16 bytes, and
open `/api/data` with that subprotocol. The binary handshake **must** send HELLO
(`0x01` + 16 ticket bytes) or RESUME (`0x02` + 16 token bytes + little-endian
`u64` consumed offset), accept a 32-byte WELCOME (`0x81` + token + 3 zero bytes

- `u32` retention + nonzero `u64` nonce), and report REJECT (`0x82` + reason).
  After WELCOME, binary chunks are 1 to 65536 bytes and chunk boundaries are not
  record boundaries. The stream **must** start with `GHOSTSNP\x01\x00`; the client
  **must** find the FINISH record (tag 6) across chunk splits, treat the bytes
  after FINISH as live VT output, and cap the snapshot at 128 MiB. Rex APCs
  `ESC _ rex1;<nonce>;<JSON> ESC \\` **must** be parsed across chunk splits, matched
  against the connection nonce, and removed from VT output; `resize`, `theme` and
  `child_exited` are handled and unknown types ignored. A theme's colors are
  `RRGGBB` or `#RRGGBB`, its palette entries are `index=RRGGBB`, and each theme
  replaces the one before it. The byte count for RESUME
  **must** include WELCOME's post-handshake bytes (snapshot, VT and APCs), not
  bytes read ahead. A normal close is 1000; a dropped connection resumes within
  the server's retention window; overflow or a rejected RESUME starts over with a
  fresh ticket and snapshot.

## 5. Remote pane mirror (`TRX7`)

**TRX7: Remote mirror.** `TerminalView` **must** support a remote mode with no
pty or child: it creates the terminal at the pane's grid and cell metrics,
replaces it with the snapshot-decoded terminal, feeds live VT bytes without the
host OSC scanner or local protocol replies, and applies `resize`, `theme` and
`child_exited` APCs without echoing them back. It **must** keep selection,
scrollback, links, kitty graphics, synchronized output and painting. Local OSC
52 answers, focus reports, title and directory hooks **must** be suppressed for
remote panes; Rex block events supply titles, directories, notifications and
clipboard copies. A remote pane **must** not respawn locally; `child_exited`
keeps the last screen and shows the exit state.

## 6. Workspace and commands (`TRX8`)

**TRX8: Workspace mapping.** The workspace **must** map each Rex window to a
tab and each placed terminal block to a pane, preserving server focus and zoom.
Tab, split, close, focus, zoom, resize, rename, move and float commands **must**
call the corresponding `session.*` or `block.*` methods rather than mutating
server layout locally; the server view remains the final state. Ordinary
attachment **must** not create or destroy sessions or layout.

A change of the layout is one request: `session.resize_pane` with the blocks on
both sides of the border, `session.move_block`, `session.move_window`,
`session.float_block`, `session.resize_layer`, `session.set_layer_state`,
`session.set_block_label` or `session.set_window_label`. A drag of a border or of
a floating pane **must** send its final position, and of several positions that
wait for the connection only the last. The client **may** show the new position
of a border or a floating pane at once, and **must** keep it over views that are
older than the answer. After a refusal it **must** show the server's layout and
say why. A change that waits when the connection ends **must** be dropped: the
layout it was made for may be gone. A border drag **must** go on by the blocks on
its sides when a new view arrives, and end when one of them has left.

A floating layer is drawn over the tiled panes, from the back to the front, with
a frame whose title moves it and whose right and bottom edges size it. A
minimized layer is not drawn, but its panes stay in the tree, and picking one
restores the layer. `zoomed_block_id` fills the tab alone;
`tiled_zoomed_block_id` fills it behind the floating layers. A window without
tiled blocks is still a tab. Borders inside a floating layer are not dragged.

Commands that open something local **must not** change a Rex session's tabs: a
document is refused with a message, and a command from the selection menu runs on
the server, in a new pane below the one it came from. Closing a remote
pane or tab follows Rex close semantics and does not use the local
`behaviour.onExit` policy. The workspace's local limits (`TSS6`) **must** not
apply to a Rex session: the client shows every window and block that the server
has, and the server refuses what exceeds its own limits.

With `rex.workspace.restoreLast`, the client **must** save the last host, session,
window and focused block, prefer that session in `session.bootstrap`, and restore
and focus the saved window and block on connect. Local tab and pane focus changes
**must** be sent to the server so a reconnect keeps them.

## 7. Input, ownership, clipboard and status (`TRX9`)

**TRX9: Input and events.** Input **must** reach the focused remote pane in the
order the user made it. Encoded bytes **must** go as `block.event` with a `key`
event whose `text` is the bytes, because the server carries out the block
events of one control connection in the order they arrive.
`com.superlogical.terminal.write` **must not** be used for typing: the server
may reorder calls of it that overlap
([observed by another client](https://github.com/shulhi/rexling/blob/fa9d21fb3a428763a6f0aa2af4cb905f24219b10/rexling-android/PROTOCOL.md)). A
paste **must** go as a `paste` event of the same method. A key **must** leave as
soon as it is typed, without waiting for the server's answer to the one before
it. At most 64 input requests may be unanswered; further input waits in the
pane's buffer. When the oldest stays unanswered for the request timeout while
64 are waiting, the connection **must** end, also when no further input comes.

Resize goes through `com.superlogical.terminal.resize`. Ownership
**must** use `session.own_block` and `session.disown_block`; size and theme
changes apply when the client owns the block or no client does. A `block_event`
names the block, its creator and the event, and the client **must** read the
names of a terminal's events only from a terminal's creator. A reported directory
is a `file://` URL or a plain path, and the client **must** store the path. Taking
control **must** be on by default per host (`takeControl`), taking ownership and requesting the
client's viewport size on connect; turning it off leaves ownership manual. The
client **must** ask once per terminal and connection: when another client takes
control, or the user releases it, it stays so until the user asks.
When the pending input buffer overflows, the client **must** discard the
whole unsent batch and notify the user once. A missing key could change the
command a later Enter would submit.

What a program of a remote pane reports **must** go the way that a local program's
report goes, under the same limits, because it is as little trusted: a title, a
directory and a process name lose their control characters, a status record has the
limits of [TPS1](./program-status.md), and at most 32 notifications are taken in one
pass. An event or a field that is unknown or malformed changes nothing. A title that a
program sets **must** stay until the program clears it or the server's label changes; a
view of the session says nothing of it.

The server holds the status records. For each terminal that comes with a view, and for
each new connection, the client **must** read `program_status` and `process`, hold back
the events that arrive meanwhile, and then apply those that the answer does not include.
Activity **must** show the records of every pane. An alert follows `rex.activity`, which
names the states that interrupt the user, in place of `programStatus.notify`; the
route, the rate limit and what an alert may say are those of
[TPS4](./program-status.md). What a pane had already when it came is no news, and
neither is a record that is the same after a reconnection; a state that changed
meanwhile is. `rex.activity.sounds`, off by default, decides whether an alert asks the
desktop's notification server for silence. `rex.activity.programMessages` lets
`desktop_notification` through to the pane's notification route and log.
`rex.workspace.showActivity` shows the marks in the tabs, when
`programStatus.showInTabs` does too. All of these **must** apply at once.
`programStatus.enabled` withdraws remote records too, and reads them again when it is
turned on.

A copy **must** reach the clipboard only when the policy for programs' writes
([TPR20](./protocols.md)) allows it, and through the same hook and message. Every
client of a session hears of every copy, so `clipboard_written` counts only when this
client has control of the pane or nobody has, and `selection_copied` only when this
client has control and `rex.terminal.copyOnSelection` is on. A text that the event
leaves out is read with `com.superlogical.terminal.clipboard_read` or `blob_read`:
with the id of the event, by byte offsets, up to 8 MiB in all. The client **must**
refuse an answer with another id or total, one that goes beyond the total, ends early,
has no end or brings nothing; the clipboard gets the whole text or none of it. At most
one copy is read at a time. A newer copy, anything that the user copies in the
workspace, a lost connection, another session and a detach **must** end it, and whether
it is allowed is decided again when it is complete. An event without a text, an id and
a size is left alone, because an older server writes the same for an empty text and for
one that is too large. The text **must not** be logged, and a message about it names
only the program. The host's `remoteControl` setting is about other actions and decides
nothing here.

## 8. Transports and Android (`TRX10`)

**TRX10: Transports.** Every platform **must** provide Unix sockets, TCP and TLS
through one client: the [WebSocket client](../websocket/SPEC.md) over the
[HTTP client](../http/client.md), with [TLS](../tls/SPEC.md) that checks the
certificate against the system's trust and the name of the host, with no
insecure bypass. Android uses the same client, so the APK contains the TLS
library and still no DEX. The client **must** request its subprotocol and
refuse a server that chose another, and **must** respect the server's maximum
message size.

Every connection of the process **must** run on one thread with one event loop:
the attached host's, its data streams, the catalogs' and the host editor's
test. Nothing may run on a timer to look for work: an arriving message, a typed
key or a command wakes its own fiber. A server that stops reading or answering
**must not** delay another connection, and **must not** make a message arrive
in part. The loop **must** work on both the native host (no `spawnDaemon`) and
the raylib host; VT mutation stays on the frame loop. Each update **must** wake the
frame loop through the host's signal ([`HST23`](../ui-app/feature-requirements.md)),
and an idle connection **must not** cause frame passes; only a loop that cannot be
interrupted looks for updates every 50 ms. Detaching **must** return
at once, and the goodbye to the server **must** take at most 300 ms.

## 9. Configuration and host editor (`TRX11`)

**TRX11: Rex settings.** `TerminalConfig` **must** include a `rex` section with
hosts, connection, workspace, terminal, activity, SSH and Tailscale settings,
reflected by `sparkles:wired` like every other section. The settings page
**must** edit existing hosts; because generic arrays cannot add or remove
elements, a Rex host surface **must** add, remove, reorder and test hosts and
save the whole `rex.hosts` array. Live-apply rules **must** reconnect when a
host endpoint or its SSH settings change and apply local display and activity settings
live; SSH secrets stay in the platform secret store ([TRX2](#_1-1-ssh-trx2)). Malformed hosts produce located
warnings and do not stop the app.

## 10. Global tree and catalogs (`TRX12`)

The tab tree **must** also present every configured Rex host beside the local
workspace: each host is a root with its sessions, each session its windows and
each window its blocks as panes. Each host **must** carry live connection state
and its last connection error, and remain visible when offline. A host label,
session or window label, pane title, program, directory, owner, flavor and
availability reason **must** be searchable, ranked by `sparkles:fuzzy`, with
matching ancestors opened and the current host, session, tab and pane marked.
Picking a local entry **must** return to the local workspace and focus its tab
or pane; picking a Rex entry **must** switch to that host and session when
needed and focus its window and block.

Hosts **must** be browsed through read-only catalogs that use only the
control connection, open no data streams and take no ownership. A catalog
**must** list sessions, fetch each session's view, refresh on
`session_view_changed` and session list events, and retain the last known
catalog when a host disconnects or fails. Catalog updates **must** be applied
on the frame loop, and a catalog **must** stop when the app shuts down
or its host leaves the configuration.

## Status (`TRX`)

| ID      | Status                                                                                                                                                                                | Traces to                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                               |
| ------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `TRX1`  | full                                                                                                                                                                                  | `RexEndpoint`, `RexEndpoint.parse`, `RexEndpoint.discover`, `RexEndpoint.wsUrl`                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                         |
| `TRX2`  | full: saved hosts, overrides, SSH with pins, approval, agent and key selection, and the Secret Service on Linux; Android refuses `ssh://` and macOS stores no secrets, both by design | `RexHostConfig`, `resolveRexLaunch`, `RexSshAccess`, `RexSshDesk`, `reachOverSsh`, `forwardedSocket`, `RexSecretStore`, `SecretService`, `SshHostKeyPrompt`, `SshSecretPrompt`, `pinRexHost`, `retireRexHosts`, `rex.ssh.firstUseShowsTheKeyAndOneLoginServesAll`, `rex.ssh.aKeyThatIsNotApprovedGetsNoLogin`, `rex.ssh.aChangedKeyIsRefused`, `rex.ssh.aPassphraseIsAskedForAndKeptOnceItWorked`, `rex.ssh.theNamedKeyAloneLogsIn`, `rex.ssh.givingUpTakesTheQuestionBack`, `rex_ssh.openingAHostAsksOnceAndSharesTheLogin`, `rex_ssh.aNoEndsTheAttempts`, `rex_ssh.aHostOnDemandWaitsForTheUser`, `rex_live.ssh.aRealServerBehindSsh` |
| `TRX3`  | full                                                                                                                                                                                  | `RexControlCore.hello`, `RexControlCore.accept`, `RexControl.connect`                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                   |
| `TRX4`  | full                                                                                                                                                                                  | `RexEventOrder`, `RexSequenced`, `RexControl.bootstrap`, `RexControl.sessionView`, `RexController`, `RexCatalog`, `rex_order.controller.bootstrapIncludesTheEventsBeforeIt`, `rex_order.controller.aReconnectStartsANewOrder`, `rex_order.catalog.readsAgainWhatFailed`                                                                                                                                                                                                                                                                                                                                                                 |
| `TRX5`  | full                                                                                                                                                                                  | `parseView`, `parseBootstrap`, `parseSessionList`, `RexSessionView`                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                     |
| `TRX6`  | full                                                                                                                                                                                  | `RexDataStream`, `RexDataStream.resume`, `RexPaneStream`, `SnapshotBuffer`, `RexApcParser`, `parseResizeApc`, `parseThemeApc`, `parseChildExitApc`                                                                                                                                                                                                                                                                                                                                                                                                                                                                                      |
| `TRX7`  | full                                                                                                                                                                                  | `TerminalView`, `TerminalView.openRemote`, `feedRemoteSnapshot`, `feedRemoteVt`, `applyRemoteResize`, `markRemoteExit`                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  |
| `TRX8`  | full                                                                                                                                                                                  | `Workspace.mintRemote`, `WorkspaceHost.applyRexView`, `WorkspaceHost.rememberRexTarget`, `WorkspaceHost.run`, `applySavedRexSession`, `SessionPicker`, `RexController.resizeSplit`, `RexController.moveBlock`, `RexController.floatBlock`, `WorkspaceHost.moveRexDivider`, `WorkspaceHost.dragFloat`, `FloatLayer`, `RenamePrompt`, `rex_layout.controller.ofManyMovesOnlyTheLastIsSent`, `workspace_host.moveDivider.theServerHasTheLastWord`, `workspace_host.applyRexView.moreThanTheLocalLimits`, `rex_live.app.layoutChangesGoThroughTheServer`                                                                                    |
| `TRX9`  | full                                                                                                                                                                                  | `RexPaneBridge`, `RexControl.post`, `rexMaxPosted`, `RexEvent`, `ToolAction`, `RexHostConfig`, `RexCopyReader`, `RexController.readCopy`, `WorkspaceHost.applyRexReport`, `WorkspaceHost.takesRexCopy`, `TerminalView.replaceRemoteStatuses`, `AlertStates`, `rex.terminal.copyReader.refusals`, `rex_report.activity.statesSettingsAndReconnection`, `rex_report.copies.policyOwnershipAndSettings`, `rex_report.copies.refusedCancelledAndOutdated`, `rex_live.app.activityNotificationsAndCopies`                                                                                                                                    |
| `TRX10` | full: one client for Unix sockets, TCP and TLS on every platform, on one event-loop thread; both Android apps attach, type and judge certificates in the emulator                     | `RexLoop`, `RexTask`, `RexSocket`, `openSocket`, `closeSocket`, `WorkspaceHost.pollRex`, `WakeSignal`, `workspace_host.pollRex.isWokenByUpdatesAndNotByTime`                                                                                                                                                                                                                                                                                                                                                                                                                                                                            |
| `TRX11` | full                                                                                                                                                                                  | `RexConfig`, `RexSshConfig`, `TerminalSettingsStore`, `RexController`, `matchesRexController`, `settings_store.pinRexHost.writesThePinAndNothingElse`, `rex_ssh.editedAndRemovedHostsAreForgotten`                                                                                                                                                                                                                                                                                                                                                                                                                                      |
| `TRX12` | full: read-only per-host catalogs, global tree of local tabs/panes and Rex hosts, sessions, windows and blocks, fuzzy search, picking and host status/error                           | `RexCatalog`, `RexCatalogSpec`, `rexCatalogSpecs`, `WorkspaceHost.syncRexCatalogs`, `WorkspaceHost.globalTree`, `WorkspaceHost.pickGlobalNode`, `GlobalTree`, `GlobalNode`                                                                                                                                                                                                                                                                                                                                                                                                                                                              |

## Open questions

- Which `ui` kind should a non-terminal Rex block use before viewer panes are
  mapped? The first slice shows a placeholder pane with its label and creator.
- Should the workspace keep local tabs beside Rex tabs, or swap the whole
  workspace to the attached session? The first slice swaps to the attached
  session and keeps local restore state untouched.
- How should a saved host's label default when empty: the endpoint's host name,
  the session's label, or the endpoint itself?

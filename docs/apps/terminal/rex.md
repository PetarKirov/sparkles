# Rex sessions

The terminal is a client of Rex servers. A server keeps
the shells and the arrangement of tabs and panes; the terminal shows them, and several
clients can show the same session. Your local tabs stay as they are behind it.

## Connect

Open the settings, go to **Rex → Hosts**, choose **Add host** and set its label and
endpoint: `ws://host:port`, `wss://host:port`, `tcp://host:port` or `unix:///path`.
**Test connection** tries it. On a desktop `REX_SERVER`, or `--rex-endpoint`, names a
server for one run.

With **Take control** on, the terminal owns each pane that it shows, and the pane has the
size of your window. When another client takes control, it keeps it until you ask for it
again with the button on the pane.

## Arrange tabs and panes

The keys are the same as for local panes (see [the bindings](./reference/bindings.md)),
and the change goes to the server, so every client sees it. The server decides: when it
refuses a change, a message says why and the arrangement stays as it was.

| To                            | Do                                                               |
| ----------------------------- | ---------------------------------------------------------------- |
| resize panes                  | drag the line between them, or `Leader p` and `H` `J` `K` `L`    |
| move a pane                   | `Leader p` and an arrow: it goes beyond its neighbour there      |
| make a pane float, or tile it | `Leader p f`                                                     |
| move or size a floating pane  | drag its title, or its right or bottom edge; the same keys do it |
| rename a pane or a tab        | `Leader p r` or `Leader t r`; an empty name gives the default    |
| move a tab                    | `Leader t h` and `Leader t l`                                    |

A session may have more tabs, and more panes in a tab, than you could open locally; all of
them are shown. A floating pane that another client has minimized is not drawn, but it is
in the tree of tabs and panes: pick it there to bring it back.

Lines between panes inside one floating group cannot be dragged here yet. Files and the
credits do not open while a session is shown; go back to the local tabs for them.

## What programs report

A program on the server is treated as a local one: its title and directory name the pane,
its notifications are shown and logged as theirs are, and its
[status](./getting-started.md#track-a-task) is in Activity (`Leader i`)
and on the tabs. What was there when you attached, or is still there after a
reconnection, does not notify you again.

Settings, under **Rex**, which apply at once:

| Setting                                 | Default | What it does                                                         |
| --------------------------------------- | ------- | -------------------------------------------------------------------- |
| `rex.activity.blocked`, `error`, `done` | on      | notify when a program enters this state                              |
| `rex.activity.working`                  | off     | the same when one starts to work                                     |
| `rex.activity.programMessages`          | on      | pass on the notifications that programs send themselves              |
| `rex.activity.sounds`                   | off     | let the desktop play its sound for the alerts above                  |
| `rex.workspace.showActivity`            | on      | show the marks on the tabs                                           |
| `rex.terminal.copyOnSelection`          | off     | take over what is selected with the mouse in a pane that you control |

A program's copy (OSC 52) goes to your clipboard when the setting `clipboard.osc52.write` allows
it and no other client has control of the pane. Texts up to 8 MiB arrive, whole or not at
all; a message says when one did not.

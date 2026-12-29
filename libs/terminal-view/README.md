# `sparkles:terminal-view`

An embeddable terminal pane with a PTY, a libghostty-vt screen and a
host-supplied renderer. See the [embedding guide](../../docs/libs/terminal-view/index.md)
for the frame loop and protocol hooks.

## Read a task's current status

This example feeds two OSC 7501 reports through the same observer the
terminal uses. A worker can report before its parent. Looking up the worker
after both reports gives it the parent's application name.

```d
#!/usr/bin/env dub
/+ dub.sdl:
    name "readme_program_status"
    dependency "sparkles:terminal-view" version="*"
    subConfiguration "sparkles:terminal-view" "core"
+/

import sparkles.terminal_view.osc_query : OscScanner, oscScanByte;
import sparkles.terminal_view.protocols : ProtocolInbox, observeOsc;
import std.stdio : writeln;

void main() @system
{
    OscScanner scanner;
    ProtocolInbox inbox;
    foreach (char b; "\x1b]7501;id=build/tests:state=working:progress=45\x07"
            ~ "\x1b]7501;id=build:state=idle:app=demo\x1b\\")
        if (oscScanByte(scanner, b))
            observeOsc(inbox, scanner, -1);

    auto task = inbox.statuses.find("build/tests");
    assert(task !is null);
    writeln(inbox.statuses.effectiveApp(task.id), ": ", task.id, " ", task.progress, "%");
}
```

```ansi
demo: build/tests 45%
```

A live pane supplies the PTY file descriptor so feature probes get replies.
Hosts can use `programStatusChanged` to refresh a view after each batch.
Status text is untrusted. Only the separate, opt-in
[OSC 7577 protocol](../../docs/specs/terminal/program-resume.md) can supply
a resume candidate, and the host decides whether to offer it.

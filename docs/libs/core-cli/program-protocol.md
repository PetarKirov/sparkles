# Program status and resume

An application can tell its terminal what needs attention ([OSC 7501](https://www.superlogical.com/rex/docs/build/program-status.md))
and offer a command to restart it ([OSC 7577](https://www.superlogical.com/rex/docs/build/program-resume.md)).
The two features work independently.

## Try a restart

Run `dub run --single libs/core-cli/examples/resumable-pipeline.d` in
[Sparkles Terminal](../../apps/terminal/getting-started.md#offer-to-resume-a-program).
Enable workspace restore and set `programResume.mode` to `ask` before
starting the terminal. Leave the tab during the simulated test run. Open
Activity (`Ctrl+Shift+Space`, then `i` on desktop) and follow the blocked
row back. Press `?` for details, then `r` to retry or `s` to skip.

At deployment approval, quit the whole terminal application. Reopen it,
review the command and press `r`, then Enter. The executable must still
exist at the reported path. The new process starts at `--resume approval`
with the same seed and skip decision. Press `y` to finish or `n` to
cancel. Either choice withdraws the offer. No deployment takes place.

Append `-- --trace` for a transcript or `-- --auto --interval 20` for a
quick run. With output piped, the simulation makes the same choices as
`--auto` and prints only the transition log.

## Send a report

`sparkles.core_cli.program_protocol` writes complete sequences to an output
range. Use a buffer so each report can be flushed together. Each writer
returns `false` without writing any bytes on invalid input. A successful
write gives no guarantee that the emulator accepted the report.

- `writeStatus(writer, status)` takes plain single-line UTF-8. Send a complete
  `ProgramStatus` on each change. An empty `id` addresses the root. Only `app`
  is inherited by children such as `tests/unit`. Progress is `-1` (unknown)
  or `0` through `100` for working and blocked jobs. A blocked job can
  specify `WaitKind.question`, `permission` or `auth`.
- Use `StatusState.clear` on a branch to remove it and its descendants.
  Clearing the root removes **all** records on the PTY. Report `idle` on
  cancellation and `done` or `error` on exit. Those last two survive the
  next shell prompt; the emulator decides how to acknowledge them.
- `writeResume(writer, owner, token, argv, cwd)` accepts a bare executable
  name or absolute POSIX path, up to 64 arguments including the executable,
  and an optional absolute directory. Each argument stays separate, even
  empty strings. The entire sequence must fit in 2048 bytes. `owner` is a
  `ResumeOwner` with the process ID and current Unix time in seconds.
  Use the PTY's `OSC7577_TOKEN` and keep it out of logs, arguments and
  child environments. There is no resume probe or acknowledgement.
- Reissue a fresh report on restart or when the command changes. Use
  `writeResumeClear(writer, owner, token)` to withdraw a stale command,
  on completion, or when the user cancels. Leave the offer intact on
  terminal loss, SIGHUP or SIGTERM. Design the command to be safe to repeat.

## Use a foreground terminal

`sparkles.core_cli.program_terminal.ProgramTerminal` handles byte input on
POSIX. Call `begin()` once and arrange `scope (exit) terminal.finish();`
to restore input. If `begin()` returns false (including redirected streams,
`TERM=dumb`, Windows and native Android builds), use a plain output path.
While active, use `key(timeoutMs)` exclusively for ASCII input. Ctrl+C
arrives as a key; Ctrl+D also represents EOF. The adapter owns the input
mode and consumes escape sequences. Use the writers directly with an
existing event loop.

`begin()` sends `statusQuery` followed by primary device attributes, waiting
up to 350 ms by default. `begin(colours: true)` also requests OSC 10/11 and
the colour scheme. `report` skips unsupported status output. `checkpoint`
supplies the current executable, PID, time and working directory; pass only
the new arguments. `withdraw` removes the last offer. `finish` restores
input independently of withdrawal. The optional `trace` callback receives
printable sequences with resume arguments, directory and MAC redacted.

# Terminal view

`sparkles:terminal-view` embeds a PTY and a libghostty-vt screen in a
`TerminalView`. See the [host contract](../../specs/ui-app/terminal-view.md)
for pumping, rendering and shutdown.

## Observe program activity

Set `TerminalViewOptions.hooks.programStatusChanged` before opening the
pane. On delivery, read `view.s.protocol.statuses.records`. Each record
has an `id`, `state`, `kind`, `progress`, `title`, `message` and update
generation. `progress == -1` means indeterminate. Use `effectiveApp(id)`
on the store for inherited app names.

The slices borrow pane storage. Copy what the UI needs before the next
pump. Treat text as untrusted plain text. A host that drives the pane
manually calls `deliverEvents` after pumping, including for hidden panes.
Setting `view.s.protocol.statusDisabled` suppresses reports and probes;
call `view.s.protocol.statuses.reset()` when turning the feature off.

## Receive resume candidates

On supported local Linux PTYs set both `TerminalViewOptions.programResume`
and `hooks.resumeChanged` before spawning the child. The hook receives a
borrowed `ResumeCandidate`. Copy `argument(i)` for each index below `count`
and the optional `cwd`. A zero `pid` withdraws the candidate. Keep pumping
and delivering for owner exit detection. Never log the arguments or reuse
the child's environment. Close or respawn also requires the host to remove
its saved candidate.

The library verifies reports and never launches them. Embedders own private
storage and user authorization. Review the [resume threat model](../../specs/terminal/program-resume.md)
before enabling this feature.

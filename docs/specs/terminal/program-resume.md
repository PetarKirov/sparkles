---
status: draft
owner: sparkles:terminal
reviewed: 2026-12-29
---

# Program resume (`TRS`)

## Abstract

A local program can describe how to start a new process that opens its
saved state. The terminal authenticates the report and offers a one-use
launch at workspace restore. Resume is disabled by default.

## Introduction

Replaying the command the user typed can repeat destructive operations.
[TSS14](./sessions.md) preserves explicit commands at an inactive prompt.
[Program Resume 0.6](https://www.superlogical.com/rex/docs/build/program-resume.md)
adds a separate, authenticated argument vector. Its sender still chooses
what would run. A review therefore shows every argument and the directory.

## Authority and lifetime

**TRS1: Advertise locally.** Every newly enabled PTY **must** replace any
inherited `OSC7577_TOKEN` with an independent 32-byte random value encoded
as lowercase hex. Disabled sessions strip inherited tokens. Only the initial
child environment receives the token. Elevated sessions, adopted masters
and platforms without the owner checks **must not** advertise. There is no
query reply. The terminal cannot distinguish programs that inherited the
token from other processes able to read it. Programs **should** remove it
before launching restricted children or forwarding an environment off-host.

**TRS2: Verify before interpreting.** Hash the exact bytes before the final
`:mac=`, a colon and the token with SHA-256. Missing, truncated, mismatched,
stale (more than 60 seconds either way) or backwards reports **must** leave
the previous candidate intact. Equal times are valid. Authenticated invalid
replacements and explicit clear remove the matching owner's candidate.
Accept at least 2048 wire bytes and 64 arguments. Reject duplicate keys,
unsupported required extensions, malformed text, invalid paths and any
combination other than exactly one of argv or clear. An empty noninitial
argument **must** remain empty.

**TRS3: Lifetime.** Keep one candidate per PTY. Validate the Linux owner's
UID, session, controlling terminal and process start ticks. A PID supplies
lifetime information only. Observe owner loss with a short shutdown grace
period. Deliberate pane closure and respawn withdraw the candidate. A full
or soft VT reset, prompt mark, alternate screen or scrollback operation
**must not** affect it.

## Restore

**TRS4: Private storage.** On delivery, replace the private record or remove
it. The workspace holds an opaque key. Private records **must** be owned by
the user, inaccessible to other users and bound to the pane, configuration,
execution context and UID. Neither the token nor an environment snapshot
belongs in the file. Consume a record before offering it so a failed launch
cannot retry on the next restart. Restoring a workspace while resume is
disabled drops the old keys and discards their files when the store is
accessible. A restored program must report again for a further restart.
Use [owner-only atomic writes](../base/vfs/SPEC.md#vfo9-atomic-write).
Restore claims the name with a rename relative to the private directory,
then verifies and reads the same open regular file. Reject symbolic links,
multiple hard links, nonregular files and records larger than 64 KiB.

**TRS5: Consent.** With `programResume.mode` set to `ask`, the pane **must**
wait for a decision. Show escaped arguments, context and cwd. Only the
Resume button or `r` followed by Enter accepts. Discard, Back and Enter
alone retain ordinary restore behavior. In `trusted` mode an unattended
launch additionally requires an exact configured vector with an absolute
executable, an exact explicitly reported absolute cwd and an initial-process
owner in a local environment. Other candidates require review.

**TRS6: Execute.** Use the reported cwd, else an observed local owner cwd,
else the session default. Do not trust OSC 7 for a resume. A missing required
directory **must** prevent the command. Direct launches use explicit argv
and the launch environment. For a Bash child job, an interactive startup
file reads NUL-separated data once, runs the normal startup file and starts
the job at the first prompt. No argument becomes shell source. Android
plain shells use the app's session environment. A bootstrap profile requires
an explicit guest adapter, responsible for resolving guest paths and
starting the vector inside the guest. No guest launch may fall through to
a host execution. [TPF8](./profiles.md) governs named profile integration.

## Verification

| Requirement | Status  | Evidence                                                                                                                                                                                                                                                                                                |
| ----------- | ------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| TRS1–TRS3   | partial | `child_env.privateToken`, `program_resume.upstreamVectorsAndReplay`, `program_resume.strictRejectionAndEmptyArgs`, `program_resume.minimumCapacityOwnerIsolationAndReplay`, `terminal_view.component.resumePerPtyAndAuthenticatedWithdrawal`. PID reuse and elevated sessions still need native checks. |
| TRS4        | partial | `resume.privateSingleUseAndLiteralArguments`, `resume.claimRejectsLinksAndSpecialFiles`. The two-process restore check covers desktop Linux. Power loss during a write remains untested.                                                                                                                |
| TRS5        | partial | `workspace_host.resume.independentOffersAndDisabledRestore`, `resume_page.explicitConsentOnly`, `resume_page.longArgumentsAreVisibleInFull`, `resume.trustRequiresExactContextVectorAndDirectory`. Touch approval has emulator coverage only.                                                           |
| TRS6        | partial | `resume.bashReadsDataOnceAfterStartup`, `resume.guestPathsStayInTheGuest`. The desktop check covers Bash, sh and fish. Physical Android devices remain unverified.                                                                                                                                      |

See the [evidence ledger](./testing.md#evidence-ledger) for platform results.
The restart check kills the application after the private file appears.
Restart once and decline, then repeat and accept. A marker must appear only
after consent. A further restart must offer nothing without a new report.
Repeat with a different context, missing directory and owner exit. On
Android, verify both the launch namespace and the argument boundaries.

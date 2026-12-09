---
status: draft
owner: sparkles:ci
reviewed: 2026-12-09
---

# What `ci` prints — Specification

## Abstract

Every `ci` command writes for one of two readers. A person at a terminal gets
a live view that redraws in place. Everyone else gets a log: a GitHub Actions
job, a pipe, a file, or a coding agent reading the output. A log line is final
once it is written, a successful step takes one line, and a failure says what
it was doing and how to repeat it. Nothing `ci` runs may stay silent for more
than 10 seconds, and nothing it waits on may wait forever.

## Introduction

From 2026-11-27 to 2026-12-09 every deployment of the CI dashboard failed the
same way. The step that builds the site (`ci perf site`) printed nothing for 19
minutes, GitHub's 20-minute job limit cancelled it, and the log ended with
`Terminate orphan process: pid (3628) (git)`. The same command took 7 seconds
on a workstation. The log could not say which of its git calls had stopped,
because no call said anything while it ran and none had a limit of its own.

The opposite failure costs as much. A log that prints every line a tool
writes (Nix's `copying path …` lines, git's credential cleanup, a progress
counter per file) hides the one line that matters. For a coding agent, every
line also costs tokens. Both failures come from the same place: no rule says
what a `ci` command must print, when, and for whom.

This specification states those rules. The live view (`liveViewWanted`) and
the task-DAG reporter's transcript
([§7 of the task-DAG specification](../../build-primitives/task-dag/SPEC.md))
already exist; these rules extend them to every command, the ones that do not
run on the task graph included.

## Contract at a glance

1. **Two modes.** _live_ on a terminal outside CI, _log_ everywhere else
   (CIO4).
2. **No silent stretch over 10 s.** A call still running says what it waits
   on at 10, 20, 40, 80 s and so on (CIO1).
3. **Every external call has a label and a limit.** At the limit it is
   killed and fails, naming itself (CIO2).
4. **A long step shows progress**, or is split into steps that do not need
   to (CIO3).
5. **One line per successful step** in a log; a failure is expanded (CIO5).
6. **Noise is removed where it comes from**, not left for the reader (CIO6).
7. **The log is tested** like any other output (CIO7).

## 1. Terms

- **Step:** a unit of work a command reports as one: a task of the task
  graph, or a named phase of a command that does not run on it (such as
  `ci perf site`'s read of the history).
- **External call:** a process `ci` starts and waits for, or a network
  request it makes.
- **Heartbeat:** a line saying that something is still running, what, and for
  how long.
- **Log mode, live mode:** see CIO4.

## 2. Requirements

**CIO1: No silent stretch over 10 seconds.** In log mode, a step or external
call still running 10 seconds after it started **must** print one heartbeat
line naming what it waits on and how long it has waited, and another each time
that wait doubles (20, 40, 80 s and so on), so a call that never ends costs a
handful of lines, not one per interval:

```text
… git fetch of 803 objects (10 s)
… git fetch of 803 objects (20 s)
```

When the amount of work is known, the line **should** carry it
(`212/580 records`). In live mode the same information is shown in place, with
no limit on how often it changes.

**CIO2: Every external call is labelled and bounded.** Each external call
**must** have a label saying what it does in a reader's terms and a time
limit. At the limit `ci` **must** stop the call (SIGTERM, then SIGKILL two
seconds later) and fail it with its label, the limit, the command line and the
last lines of its standard error. The default limit is 120 seconds; a call
known to take longer states its own. The call's input and output **must not**
pass through pipes that both processes can fill, so that no amount of data
can deadlock them.

**CIO3: A step over 10 seconds shows progress.** A step whose median duration
in the run records exceeds 10 seconds **must** either report progress as
`done/total` or be split into named steps that each finish within 10 seconds.
The steps that break this rule are found from the history on `refs/perf/data`,
not by reading code.

**CIO4: Two modes, chosen by where the output goes.** A command **must** use
live mode when standard output is a terminal and the command does not run
under a CI provider, and log mode otherwise; `--output live` and
`--output log` override the choice. A coding agent reads `ci` through a pipe
and therefore gets log mode; `ci` **must not** detect agents by name, since a
third output shape would be a third thing to keep correct.

**CIO5: A log line is final, and a success is one line.** In log mode no line
is rewritten or erased. A step that succeeds **must** print one line: its
outcome, its name, its result in a few words, and its duration rounded to the
reader's precision.

```text
✓ perf site   223 pull requests, 233 files   7.2 s
```

A step that fails **must** print what it was doing, the last lines of its
output, and the command that reproduces it. Detail that a reader rarely needs
goes behind `-v` or, on GitHub Actions, inside a `::group::` fold.

**CIO6: Noise is removed at its source.** Output of a tool `ci` runs that
carries no information for the reader (Nix's `copying path …`, its warnings
about untrusted flake settings, git's credential cleanup) **must** be dropped
or folded by the code that runs that tool, not left in the log. `ci` itself
prints no banner and no restatement of its environment.

**CIO7: The log is tested.** With durations turned off, a command's log for
the same inputs and outcomes **must** be byte-identical (as the task-DAG
transcript already is), so golden tests can pin its shape. A successful run's
log **should** stay within one line per step plus five lines of summary.

## 3. Status

| ID   | Status  | Evidence                                                                                                                               |
| ---- | ------- | -------------------------------------------------------------------------------------------------------------------------------------- |
| CIO1 | partial | `runBounded` prints the doubling heartbeat for every git call of the perf history (`perf_history.git`); the task reporter does not yet |
| CIO2 | partial | `runBounded`, `gitLabel`, `perf_history.git`; GitHub API requests keep their curl timeouts; other process calls are not yet bounded    |
| CIO3 | planned | a `ci stats` query listing steps whose median exceeds 10 s without progress                                                            |
| CIO4 | partial | `liveViewWanted` for the graph commands; `--output` is planned                                                                         |
| CIO5 | planned | the task reporter's one-line success                                                                                                   |
| CIO6 | planned | filters in the code that runs Nix and git                                                                                              |
| CIO7 | partial | the task-DAG transcript's determinism (task-DAG TDO3); the line budget is planned                                                      |

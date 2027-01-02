---
status: draft
owner: sparkles:terminal-view
reviewed: 2026-12-29
---

# Program status (`TPS`)

## Abstract

A program can report several tasks, including tasks waiting for input. A
terminal pane holds their latest reports. The tab tree summarizes them and
Activity lets the user return to the reporting pane.

## Introduction

A notification says something happened. A task may already have recovered
when the user sees the notification. A live list needs replacement, removal
and lifetime rules, including when a background program dies without sending
a final report. [Program Status 0.4](https://www.superlogical.com/rex/docs/build/program-status.md)
defines these rules for OSC 7501. [TPR](./protocols.md) owns the transport.

## Requirements

**TPS1: In-order capture.** A supporting pane **must** accept unsolicited
reports and answer `7501;?` with the same payload and terminator before a
following DA1 reply. A disabled pane **must** ignore both. The 4096-byte
limit counts the complete sequence, including either BEL or ESC backslash.
Oversize reports, invalid ids, unknown states, invalid encoded text and
decoded controls **must** leave the whole store unchanged. Parsing applies
the upstream pair, field, size and UTF-8 rules before mutation.

**TPS2: Per-PTY state.** An update **must** replace its whole record. A
missing id names the root. Resolve `app` from the closest ancestor at read
time. Clear by whole path segments, including descendants. The 257th
distinct record evicts the least recently updated. OSC 133 A and process
exit drop working and blocked records; idle, done and error remain. RIS,
respawn and disabling status clear all records. DECSTR and alternate screen
transitions preserve them. OSC 9;4 **must not** overwrite a record.

**TPS3: Delivery.** The PTY feed **must not** call the embedder. Deliver
one change signal per changed snapshot at frame time, including hidden
tabs. Consumers borrow records until the next mutation. No status is saved
with the workspace.

**TPS4: Presentation.** The app **must** retain pinned titles, identify the
source pane, use plain text and neutralize direction overrides. Priority is
blocked, error, working, done, idle. A forwarded key acknowledges earlier
completion and failure marks in that pane. Activity (`Leader i`) retains
the live rows, including acknowledged results. Reordering preserves the
keyboard selection and a held press by pane and task id
([INP28](../ui/input.md)). Selecting a row follows
[TSS15](./sessions.md). Optional alerts use the pane's notification route,
only on entering blocked, done or error, at most once per five seconds per
workspace. The alert carries the pane and state only.

## Verification

| Requirement | Status  | Evidence                                                                                                                                                                                                                                                                      |
| ----------- | ------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| TPS1–TPS2   | partial | `program_status.atomicValidation`, `program_status.evictLeastRecentlyUpdated`, `program_status.replaceHierarchyAndLifetime`, `protocol_oracle.programStatus.orderAndLifecycle`. The recording PTY still needs an exit with both transient and persistent records.             |
| TPS3        | partial | `protocol_oracle.programStatus.wireLimitAndDisabled` covers coalescing and withdrawal. Delivery to hidden tabs has a desktop check only.                                                                                                                                      |
| TPS4        | partial | `activity.priorityAndAcknowledgement`, `activity.disarmDirectionOverrides`, `activity_page.highestPriorityFocusesOrigin`, `workspace_host.activity.transitionsAndPrivacy`, `activity.batchPriorityAndLifetime`. A held press through a reorder still needs a physical device. |

See the [evidence ledger](./testing.md#evidence-ledger) for platform results.
The device check is a blocked child in a background tab: select its Activity
row, check focus, let the task finish and check that a key acknowledges the
mark. A second blocked update within five seconds must produce no second alert.

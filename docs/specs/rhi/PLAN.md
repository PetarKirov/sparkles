---
status: draft
owner: sparkles:rhi
reviewed: 2027-01-02
---

# `sparkles:rhi` — Delivery plan

## Introduction

This plan orders the delivery of [the specification](./SPEC.md). It is the
one milestone tracker; requirement text lives on the topic pages and evidence
in [testing.md](./testing.md). The research prototypes established that the
model is feasible on every backend, and the slices below build the library
from them, contract first, each with its own tests.

Each slice names its obligations, prerequisites, acceptance and exclusions.
R6 and R8 stay coarse until the decisions they depend on are made; the other
slices are detailed.

## Stage 0

The specification is a draft. Its gate requires:

- [ ] The owner accepts the scope, the library boundaries and the
      requirements, or names the changes. On 2027-01-02 the owner delegated this
      acceptance to the independent reviewer's verdict (RHI-D116), so the item
      stays open until that verdict is given. It was given by name for R1 to
      R5 and R7 at `d4c4701ba` (2027-01-02), again for R1, R4 and R5 at
      `124ce0690`, and R6 and R8 have none.
- [x] A first cold read of the abstract and introduction, per
      [Writing Specification Prose](../../guidelines/spec-prose.md#test-the-opening-with-a-cold-read),
      and a first adversarial review; their findings are addressed.
- [x] A second cold read of the revised opening: the reader's restatement
      matched, apart from the abstract's omission of the emulated path,
      which the abstract now names.
- [x] A review of the revision by a reviewer other than the author; its
      findings are addressed.
- [x] Publication checks: sidebar, glossary and spec-evidence checks pass.
- [x] An independent architecture review of the draft (2026-12-19). The
      owner's decisions RHI-D9 to RHI-D17 answer its questions, and the
      revision addresses its findings.
- [x] A second independent review, of that revision (2026-12-19): accept
      with mandatory amendments. The owner's decisions RHI-D18 to RHI-D23
      answer its questions, and the revision addresses its twelve findings.
- [x] A review of the amended revision by a reviewer other than the author:
      two rounds, cleared on 2026-12-19.
- [x] A third independent review, of the amended revision (2026-12-19):
      accept with mandatory amendments. The owner's decisions RHI-D24 to
      RHI-D29 answer its questions, and the revision addresses its findings.
- [x] A review of that amendment by a reviewer other than the author:
      three rounds completed on 2026-12-20. Its last round raised no
      blocking finding; the two reviews below then found more.
- [x] A fourth review, and an independent one written from a hand-off
      prompt, of that amendment (2026-12-20): both accept with mandatory
      amendments. The owner's decisions RHI-D30 to RHI-D36 answer their
      questions, and the revision addresses their findings.
- [x] A review of the RHI-D30 to RHI-D36 amendment by a reviewer other than
      the author: three rounds, the last finding nothing blocking on
      2026-12-20. Its reports, and those of the earlier author-side reviews,
      are in the reports repository's `rhi-review-author-side/`.
- [x] The independent reviewer's second round, of that amendment
      (2026-12-20): accept with mandatory amendments. The owner's decisions
      RHI-D37 to RHI-D43 answer its questions.
- [x] A review of the RHI-D37 to RHI-D43 amendment by a reviewer other than
      the author: three rounds, the last finding nothing blocking on
      2026-12-20 (`rhi-review-author-side/d37-d43-round-*.md`).
- [x] The independent reviewer's third round, of that amendment
      (2026-12-20): accept with three mandatory amendments. The owner's
      decisions RHI-D44 to RHI-D50 answer it.
- [x] A review of the RHI-D44 to RHI-D50 amendment by a reviewer other than
      the author: three rounds, the last finding nothing blocking on
      2026-12-21 (`rhi-review-author-side/d44-d50-round-*.md`).
- [x] The independent reviewer's fourth round, of that amendment
      (2026-12-21): accept with three mandatory amendments. The owner's
      decisions RHI-D51 to RHI-D53 answer it.
- [x] A review of the RHI-D51 to RHI-D53 amendment by a reviewer other than
      the author: two rounds, the last finding nothing blocking on
      2026-12-21 (`rhi-review-author-side/d51-d53-round-*.md`).
- [x] The independent reviewer's fifth round, of that amendment
      (2026-12-21): accept, with four optional wording changes, all made.
- [x] The independent reviewer's sixth round, of that wording
      (2026-12-22): accept, with one finding the owner's decision RHI-D54
      answers and one optional wording change, made.
- [x] A review of the RHI-D54 amendment by a reviewer other than the
      author: two rounds, the last finding nothing blocking on 2026-12-22
      (`rhi-review-author-side/d54-round-*.md`).
- [x] The independent reviewer's seventh round, of that amendment
      (2026-12-22): accept, with three wording findings: two made as wording, the
      third answered by the owner's decision RHI-D55.
- [x] Two independent reviews of that amendment, made apart, the eighth
      round at `dffaf1abe` and the ninth at `07c1ec129` (2026-12-22): both
      accept with mandatory amendments. The owner's decisions RHI-D56 to
      RHI-D68 answer them, RHI-D58 reversing RHI-D18 and RHI-D33.
- [x] A review of the RHI-D56 to RHI-D68 amendment by a reviewer other than
      the author: three rounds, the last finding nothing blocking on
      2026-12-22 (`rhi-review-author-side/d56-d68-round-*.md`).
- [x] Two readers classify each trace of oracle 23, as it stood with the
      RHI-D56 to RHI-D68 amendment, independently and agree on its legality,
      release owners, outcomes, native cleanup and
      expected coverage. The third review's appendix is one reading of the
      traces before the L3, F1 and P1 revisions; the independent review's
      frozen table is one reading of them at `f12488934`, and its second round
      re-read the changed traces at `81955dda3`, its third at `31c635716`,
      its fourth at `583121821`, its fifth at `fcd391aab`, its sixth at
      `4d7bbc630` and its seventh at `e840200e9`, the same reader. The second
      and fifth rounds read those commits before later fixes were folded into
      them. The review directories carry the hashes the rounds read before
      the branch's history was squashed: `1c8656923`, `023d65d2f`,
      `a5ba1af04`, `7c2eb2407`, `6def9e46e`, `fbe56c651` and `e6f496242`.
      The eighth round's frozen table, read at `dffaf1abe`, counts as the
      second reading, its reader being of the same model family as the
      first, on condition that its differences from the ninth round's
      reading at `07c1ec129` are reconciled (RHI-D60): S1's access kinds,
      S2's root, where the error falls when L3's slot target is destroyed,
      and whether P1 includes the observation of a consuming submission.
      Oracle 23 states the reconciled readings. Both readings precede
      RHI-D58; the traces it rewrote (L2, L3) and those the RHI-D56 to
      RHI-D68 amendment extended (S1 to S3, L1, F1, P1) were confirmed at
      `fe248d3cc` by the tenth round's reader, who wrote the eighth, and the
      eleventh's, who wrote the ninth, each agreeing with RHI-D60's
      reconciliation, with qualifications the RHI-D69 to RHI-D76 amendment
      answers. Both readers are Claude models and neither is new, so this
      is not a new independent pair; the owner accepts it as the second
      reading on that understanding (RHI-D60). The fixtures the RHI-D69 to
      RHI-D76 amendment adds have one classification, by the twelfth
      round's reader at `113415873`, a returning reader, who wrote the
      eighth and tenth; the author-side review below classified no traces
      of its own. The thirteenth round, at `11dfe5ff8` and rechecked at
      `62b7904a5`, classified them again with the RHI-D77 to RHI-D81
      fixtures of oracles 25 and 28, by the same reader, so it is not the
      second reading. The fourteenth round, at `5f0bc1654`, by the same
      returning reader, classified them again with the fixtures RHI-D82 to
      RHI-D84 add to oracles 9, 25 and 28, so it is not the second reading
      either. The fifteenth round, at `e7e948ef7`, by the same returning
      reader, classified them again with the fixtures RHI-D85 and RHI-D86
      add to oracles 9, 25 and 28, so it is not the second reading either.
      The sixteenth round, at `158606e17`, by the same returning reader,
      agreed with oracle 23's verdicts and again declined to count as the
      second reading. The seventeenth round, at `08bc38198`, by the same
      returning reader, agreed with oracle 23's verdicts and again declined
      to count as the second reading; the fixtures RHI-D87 to RHI-D101 add
      have no second classification. The later fixtures are the
      next item's.
- [x] Two readers classify each fixture of oracle 23 that is newer than that
      amendment, and agree. The eighteenth round's reader, astra, a GPT-6.3
      model and so the first that is not a Claude model, classified every
      trace at `3af473450` (RHI-D115). With the returning reader's tables of
      rounds 12 to 17, that gives the fixtures of RHI-D69 to RHI-D96 two
      readings, but for the parts astra read differently, which RHI-D104,
      RHI-D107, RHI-D109 and RHI-D110 rewrote. Astra and a Claude model read
      those, and the fixtures of RHI-D97 to RHI-D101 and RHI-D103 to RHI-D117,
      at `3f83c2ff7` (`rhi-review-3f83c2ff7-astra-19/`,
      `rhi-review-3f83c2ff7-traces/`), and the author counts the pair as two
      readings (RHI-D136), neither blind. What they agreed on needs no more.
      What was rewritten after them was read at `f69af2362` by astra and a
      Claude model again (`rhi-review-f69af2362-astra-20/`,
      `rhi-review-f69af2362-traces/`), which adds two agreeing readings for
      L1, the reports at the end of L3, F1's cancellation, and P1's recorded
      caps, lost surface as an answer, first failed reservation and mixed pair
      (RHI-D144): every trace R2, R3 and R4 rely on now has its two. What the
      answers to that round rewrote, the first use of a lease, a kept
      recording with its open twin, and the recovery after a creation that
      failed (RHI-D137 to RHI-D139), was read at `0c81037b3` by astra and a
      Claude model (`rhi-review-0c81037b3-astra-21/`,
      `rhi-review-0c81037b3-traces/`), who agree with each other and the page
      on all three (RHI-D149). The variants added to them since, an open
      recording ended after a failed command, after a loss or after more
      commands, the recovery with its two proofs in the other order and after
      a discard, a copy as a lease's first access, and the results on a lost
      device, were read at `9eb523bc0` by the same two
      (`rhi-review-9eb523bc0-astra-22/`, `rhi-review-9eb523bc0-traces/`), who
      agree again (RHI-D154). P1's three controls of RHI-D151, a draw in a
      pass left open when the lease ended, a loss observed just before the
      present, and a texture that only a dropped copy names, were read at
      `e703b4e78` by both (`rhi-review-e703b4e78-astra-23/`,
      `rhi-review-e703b4e78-traces/`), who agree (RHI-D158). What RHI-D159 to
      RHI-D161 rewrote or added in P1, six groups of variants about slices, a
      lost surface and the last reading of the loss mark, was read at
      `bf2e828bd` by both (`rhi-review-bf2e828bd-astra-25/`,
      `rhi-review-bf2e828bd-traces/`), who agree (RHI-D167). What RHI-D162 to
      RHI-D164 added, four groups about the borrow, a present's lock, a failed
      enqueue and the deadlines, was read at `62facbc59` by both
      (`rhi-review-62facbc59-astra-26/`, `rhi-review-62facbc59-traces/`), who
      agree (RHI-D172). What RHI-D168 to RHI-D171 rewrote or added, seven
      groups about a destruction without a borrow, the clock's end, the drain,
      an image's return, ended and foreign borrows, the calls without a borrow
      and the fence reset in F1, was read at `c11bb0687` by both
      (`rhi-review-c11bb0687-astra-27/`, `rhi-review-c11bb0687-traces/`), who
      agree (RHI-D178). What RHI-D173 to RHI-D176 rewrote or added, eight
      groups about unknown waits, a loss a submission or `waitIdle` itself
      reports, two X11 connections, destructions without a borrow, a refused
      cleanup and a fence reset twice, was read at `5dce6cf94` by both
      (`rhi-review-5dce6cf94-astra-28/`, `rhi-review-5dce6cf94-traces/`), who
      agree (RHI-D183). What RHI-D179 to RHI-D182 rewrote or added, six groups
      of P1 about a cleanup's failures and two of F1, was read at `583837959`
      by both (`rhi-review-583837959-astra-29/`,
      `rhi-review-583837959-traces/`), who agree (RHI-D190), and F1 has
      nothing unread left. What RHI-D184 to RHI-D187 and RHI-D191 added, six
      groups of P1 about a refused submission beside an image's return, a
      presenter's creation, reattachment and rebuild, refused predicates,
      ended and foreign leases, calls on a live device and the format and
      image count, was read at `c2e7b7e13` by both
      (`rhi-review-c2e7b7e13-astra-30/`, `rhi-review-c2e7b7e13-traces/`), who
      agree (RHI-D197). What RHI-D192 to RHI-D194 and RHI-D196 added, eight
      groups of P1 about a loss while a presenter is made or between two steps
      of a cleanup, a size without area, the format, failed rebuilds, missing
      predicates, a reattachment's first reservation and a lease of the device
      lost before, was read at `4551ab8f7` by both
      (`rhi-review-4551ab8f7-astra-31/`, `rhi-review-4551ab8f7-traces/`), who
      agree (RHI-D203). What RHI-D198 to RHI-D201 added, five groups of P1
      about a passed size the surface's own extent replaces, a grant after a
      failed rebuild, a loss at two releases, one during a discard's
      submission and one during a reattachment's first reservation, was read
      at `a5b75492f` by both (`rhi-review-a5b75492f-astra-32/`,
      `rhi-review-a5b75492f-traces/`), who agree (RHI-D208). What RHI-D204 to
      RHI-D207 added, six groups of P1 about an extent that changes on one
      side alone, a loss inside the last release, a generation that never
      acquired an image, a loss without a quarantine, an out-of-date swapchain
      whose rebuild failed and a rebuild on a lost device, was read at
      `f72eac39b` by both (`rhi-review-f72eac39b-astra-33/`,
      `rhi-review-f72eac39b-traces/`), who agree (RHI-D212). What RHI-D209 to
      RHI-D211 added, five groups of P1 about an acquire whose own leases
      exceed the bound, the destruction of an attached presenter with no
      native object left, two faults in the checks of one generation, and the
      extent's read failing, or a loss marked inside it, on a swapchain that
      fits, was read at `67551788f` by both (`rhi-review-67551788f-astra-34/`,
      `rhi-review-67551788f-traces/`), who agree (RHI-D215). What RHI-D213
      added, one group of P1 about the two proofs of one frame, on a retired
      swapchain and on one that still grants, was read at `06c1dbb0b` by both
      (`rhi-review-06c1dbb0b-astra-35/`, `rhi-review-06c1dbb0b-traces/`), who
      agree (RHI-D220). What RHI-D216 to RHI-D219 added, four groups of P1
      about a fault met once after a present and after a discard, a presenter
      that runs out of semaphores and fences, a retired swapchain's fence
      withheld, with another that can grant and without, and a surface lost
      between two looks at one fence, was read at `5424ce0be` by both
      (`rhi-review-5424ce0be-astra-36/`, `rhi-review-5424ce0be-traces/`), who
      agree (RHI-D224). What RHI-D221 to RHI-D223 added, a set of
      semaphores and fence whose second object fails, alone and with the device
      quarantined meanwhile, each look at a withheld proof as a wait of zero,
      and a timeline destroyed after its frame was observed, was read at
      `e0102dcc3` by both (`rhi-review-e0102dcc3-astra-37/`,
      `rhi-review-e0102dcc3-traces/`), who agree (RHI-D227). What
      RHI-D225 and RHI-D226 changed, the assertions narrowed to what a
      requirement forbids and a timeline destroyed after its frame was
      observed through a join on another queue, was read at `0c4f4d05b` by both
      (`rhi-review-0c4f4d05b-astra-38/`, `rhi-review-0c4f4d05b-traces/`), who
      agree (RHI-D232), and R5 was cleared there. What RHI-D229 added to those
      cases, a second frame on the destroyed timeline among them, was read at
      `d4c4701ba` by both (`rhi-review-d4c4701ba-astra-39/`,
      `rhi-review-d4c4701ba-traces/`), who agree (RHI-D234). What RHI-D233
      added, a present, a discard and a destruction after that timeline is gone,
      was read at `a8db2a591` by astra (`rhi-review-a8db2a591-astra-40/`),
      and at `124ce0690` by a Claude model (`rhi-review-124ce0690-traces/`) and
      again by astra (`rhi-review-124ce0690-astra-41/`), who agree
      (RHI-D246), so no trace lacks a reading.
      Oracle 33, which stands
      for
      P1
      and F1 on
      Metal and is no trace of oracle 23, needs no second reading, though both
      read it. Oracle 23 requires two readers of a trace before a slice relies
      on it.
- [x] Two independent reviews of the RHI-D56 to RHI-D68 amendment, the
      tenth and eleventh rounds, both at `fe248d3cc` (2026-12-22): both
      accept with mandatory amendments. The owner's decisions RHI-D69 to
      RHI-D76 answer them.
- [x] A review of the RHI-D69 to RHI-D76 amendment by a reviewer other than
      the author: three rounds, the last finding only a typo, fixed, on
      2026-12-23 (`rhi-review-author-side/d69-d76-round-*.md`).
- [x] The twelfth independent round, of the RHI-D69 to RHI-D76 amendment,
      at `113415873` (2026-12-24): accept with mandatory amendments. The
      owner's decisions RHI-D77 to RHI-D81 answer them; its three wording
      findings are made.
- [x] A review of the RHI-D77 to RHI-D81 amendment by a reviewer other than
      the author: three rounds, the last finding nothing blocking on
      2026-12-24 (`rhi-review-author-side/d77-d81-round-*.md`).
- [x] The thirteenth independent round, of the RHI-D77 to RHI-D81
      amendment, at `11dfe5ff8` and rechecked at `62b7904a5` (2026-12-24):
      accept with mandatory amendments. The owner's decisions RHI-D82 to
      RHI-D84 answer them; its wording findings are made.
- [x] A review of the RHI-D82 to RHI-D84 amendment by a reviewer other than
      the author: one round, finding nothing blocking on 2026-12-24
      (`rhi-review-author-side/d82-d84-round-1.md`).
- [x] The fourteenth independent round, of the RHI-D82 to RHI-D84
      amendment, at `5f0bc1654` (2026-12-29): accept with mandatory
      amendments. The owner's decisions RHI-D85 and RHI-D86 answer them;
      its wording findings are made.
- [x] A review of the RHI-D85 and RHI-D86 amendment by a reviewer other
      than the author: two rounds, the last finding nothing blocking on
      2026-12-29 (`rhi-review-author-side/d85-d86-round-*.md`).
- [x] The fifteenth independent round, of the RHI-D85 and RHI-D86
      amendment, at `e7e948ef7` (2026-12-29): accept with mandatory
      amendments. The owner's decisions RHI-D87 and RHI-D88 answer them,
      RHI-D89 is the owner's addition, and its wording findings are made.
- [x] A review of the RHI-D87 to RHI-D89 amendment by a reviewer other
      than the author: two rounds, the last finding nothing blocking on
      2026-12-29 (`rhi-review-author-side/d87-d89-round-*.md`).
- [x] The sixteenth independent round, of the RHI-D87 to RHI-D89
      amendment, at `158606e17` (2026-12-30): accept with mandatory
      amendments. The owner's decision RHI-D90 answers its mandatory
      finding, and RHI-D91 to RHI-D96 its lower ones.
- [x] A review of the RHI-D90 to RHI-D96 amendment by a reviewer other
      than the author: three rounds, the last finding nothing blocking on
      2026-12-30 (`rhi-review-author-side/d90-d96-round-*.md`).
- [x] The seventeenth independent round, of the RHI-D90 to RHI-D96
      amendment, at `08bc38198` (2026-12-31): accept with mandatory
      amendments. The owner's decisions RHI-D97 and RHI-D98 answer its
      mandatory findings, M-1 and M-2, and RHI-D99 and RHI-D100 its lower
      ones.
- [x] A review of the RHI-D97 to RHI-D100 amendment by a reviewer other
      than the author: three rounds, the last finding nothing blocking on
      2026-12-31 (`rhi-review-author-side/d97-d100-round-*.md`).
- [x] A review of the RHI-D101 amendment, which records `sparkles.base.sync`'s
      fix to the explorer's bound and keeps F1's rule, by a reviewer other
      than the author: four rounds, the last finding nothing blocking on
      2027-01-01 (`rhi-review-author-side/d101-round-*.md`).
- [x] A review of the RHI-D102 amendment, which corrects RHI-D4's account
      of the original's presentation, by a reviewer other than the author:
      two rounds, the last finding nothing blocking on 2027-01-02
      (`rhi-review-author-side/d102-round-*.md`).
- [x] The eighteenth independent round, of the whole specification as an
      implementer would read it, at `3af473450` (2027-01-02), by astra, a new
      reader: not ready, with eight blocking findings. The decisions RHI-D103
      to RHI-D116, which the author took under the owner's delegation, answer
      seven of them and its lower ones, and RHI-D119 to RHI-D125, from
      prototype P9, the eighth, Metal's presenter
      (`rhi-review-3af473450-astra-18/`).
- [x] The nineteenth independent round, of the RHI-D103 to RHI-D125 amendment,
      at `3f83c2ff7` (2027-01-02), by astra, with a verdict for each slice by
      name and nine blocking findings: R1 ready; R2, R3, R4, R5 and R7 not
      ready; no verdict on R6 and R8. The decisions RHI-D126 to RHI-D135, which
      the author took under the owner's delegation, answer the findings, and
      RHI-D136 the readings of the traces
      (`rhi-review-3f83c2ff7-astra-19/`).
- [x] The twentieth independent round, of the RHI-D126 to RHI-D136 amendment,
      at `f69af2362` (2027-01-02), by astra, with a verdict for each slice by
      name and four blocking findings: R1, R2, R3 and R4 ready; R5 not ready,
      for the first use of a lease and the recovery with no current swapchain;
      R7 not ready, for the first use of a lease, the barrier for a wait and a
      late drawable under quarantine; no verdict on R6 and R8. The decisions
      RHI-D137 to RHI-D143, which the author took under the owner's delegation,
      answer the findings, and RHI-D144 the readings of the traces
      (`rhi-review-f69af2362-astra-20/`).
- [x] The twenty-first independent round, of the RHI-D137 to RHI-D144
      amendment, at `0c81037b3` (2027-01-02), by astra, with two blocking
      findings: R1, R2, R3 and R4 ready; R5 not ready, for the result of ending
      a recording whose lease ended; R7 not ready, for the same and for a test
      that refused a grouping of commits the backend may choose; no verdict on
      R6 and R8. The decisions RHI-D145 to RHI-D148, which the author took under
      the owner's delegation, answer the findings, and RHI-D149 the readings of
      the traces (`rhi-review-0c81037b3-astra-21/`).
- [x] The twenty-second independent round, of the RHI-D145 to RHI-D149
      amendment, at `9eb523bc0` (2027-01-02), by astra, with three blocking
      findings: R1, R3 and R4 ready; R2 not ready, for the unnamed value of a
      recording past its reservation; R5 not ready, for the same and for the
      checks that still run once a lease has ended; R7 not ready, for both and
      for two tests that refused what the backend may do; no verdict on R6 and
      R8. The decisions RHI-D150 to RHI-D153, which the author took under the
      owner's delegation, answer the findings, and RHI-D154 the readings of the
      traces (`rhi-review-9eb523bc0-astra-22/`).
- [x] The twenty-third independent round, of the RHI-D150 to RHI-D154
      amendment, at `e703b4e78` (2027-01-02), by astra, with three blocking
      findings, each in what the round before had added: R1, R2 and R4 ready;
      R3 not ready, for the programmer error that poisons a recording; R5 not
      ready, for a clipped swapchain without copies; R7 not ready, for a test
      that asked for a redundant native barrier; no verdict on R6 and R8. The
      decisions RHI-D155 to RHI-D157, which the author took under the owner's
      delegation, answer the findings, and RHI-D158 the readings of the traces
      (`rhi-review-e703b4e78-astra-23/`).
- [x] The twenty-fourth independent round, of the RHI-D155 to RHI-D158
      amendment, at `2ae7c99c0` (2027-01-02), by astra, with three blocking
      findings, all in older rules of presentation: R1, R2, R3 and R4 ready; R5
      not ready, for a wait that a loss only the library marked cannot end and
      for a lost surface whose cleanup runs out of time at a lock; R7 not
      ready, for a loss while a drawable is presented; no verdict on R6 and R8.
      The decisions RHI-D159 to RHI-D161, which the author took under the
      owner's delegation, answer the findings
      (`rhi-review-2ae7c99c0-astra-24/`).
- [x] The twenty-fifth independent round, of the RHI-D159 to RHI-D161
      amendment, at `bf2e828bd` (2027-01-02), by astra, with three blocking
      findings: R1, R2, R3, R4 and R7 ready; R5 not ready, for a loss found
      while an accepted present waits for a lock, for a wait for a lock that
      could still have no deadline, and for a borrow of Wayland's display that
      waits and runs callbacks inside a presenter's call; no verdict on R6 and
      R8. The decisions RHI-D162 to RHI-D164, which the author took under the
      owner's delegation, answer the findings, and RHI-D167 the readings of the
      traces (`rhi-review-bf2e828bd-astra-25/`).
- [x] The twenty-sixth independent round, of the RHI-D162 to RHI-D167
      amendment, at `62facbc59` (2027-01-02), by astra, with three blocking
      findings: R1, R2, R3, R4 and R7 ready; R5 not ready, for a slice cut to
      the one reading a lock takes for no deadline, for a destruction without a
      borrow that could wait before it marked the loss, and for an acquisition
      that no queue waited for and the drain therefore missed; no verdict on R6
      and R8. The decisions RHI-D168 to RHI-D171, which the author took under
      the owner's delegation, answer the findings, and RHI-D172 the readings of
      the traces (`rhi-review-62facbc59-astra-26/`).
- [x] The twenty-seventh independent round, of the RHI-D168 to RHI-D172
      amendment, at `c11bb0687` (2027-01-02), by astra, with three blocking
      findings: R1, R2, R3, R4 and R7 ready; R5 not ready, for a native loss
      taken as proof of a wait nobody knows was made, for a counter's verdict
      that could report a drain its own steps had failed to reach, and for a
      parked release that did not name its connection; no verdict on R6 and R8.
      The decisions RHI-D173 to RHI-D176, which the author took under the
      owner's delegation, answer the findings, RHI-D177 corrects three rules for
      R1's code, and RHI-D178 records the readings of the traces
      (`rhi-review-c11bb0687-astra-27/`).
- [x] The twenty-eighth independent round, of the RHI-D173 to RHI-D178
      amendment, at `5dce6cf94` (2027-01-02), by astra, with four blocking
      findings, all in the cleanup on a live device: R1, R2, R3, R4 and R7
      ready; R5 not ready, for an image's return made twice, for an enqueued
      present that could leave older cleanup undone, for a discard without a
      result of its own, and for an acquire's refused cleanup, whose result and
      end were open; no verdict on R6 and R8. The decisions RHI-D179 to
      RHI-D182, which the author took under the owner's delegation, answer the
      findings, and RHI-D183 records the readings of the traces
      (`rhi-review-5dce6cf94-astra-28/`).
- [x] The twenty-ninth independent round, of the RHI-D179 to RHI-D183
      amendment, at `583837959` (2027-01-02): R1, R2, R3, R4 and R7 ready; R5
      not, for the order of a cleanup's steps, for what fails while a presenter
      is made, and for a new surface without the promised mode or copies; no
      verdict on R6 and R8. The decisions RHI-D184 to RHI-D188, which the
      author took under the owner's delegation, answer the findings, RHI-D189
      states what the review of R2's first code asked for, and RHI-D190 records
      the readings of the traces (`rhi-review-583837959-astra-29/`).
- [x] The thirtieth independent round, of the RHI-D184 to RHI-D191 amendment,
      at `c2e7b7e13` (2027-01-02): R1, R4 and R7 ready; R2 and R3 not, for an
      overflow buffer whose second `end` was required and refused at once; R5
      not, for the release of what a failed creation made under quarantine, for
      a window without area at a creation or a reattachment, and for the format
      a rebuild keeps; no verdict on R6 and R8. The decisions RHI-D192 to
      RHI-D196, which the author took under the owner's delegation, answer the
      findings, and RHI-D197 records the readings of the traces
      (`rhi-review-c2e7b7e13-astra-30/`).
- [x] The thirty-first independent round, of the RHI-D192 to RHI-D197
      amendment, at `4551ab8f7` (2027-01-02): R1 to R4 and R7 ready; R5 not,
      for the extent a creation judges, for when a failed rebuild is tried
      again, and for what a loss during a retirement leaves; no verdict on R6
      and R8. The decisions RHI-D198 to RHI-D201, which the author took under
      the owner's delegation, answer the findings, RHI-D202 answers the second
      review of R2's code (`rhi-review-d18302b22-r2a-code/`), and RHI-D203
      records the readings of the traces (`rhi-review-4551ab8f7-astra-31/`).
- [x] The thirty-second independent round, of the RHI-D198 to RHI-D203
      amendment, at `a5b75492f` (2027-01-02): R1 to R4 and R7 ready, R2 on
      RHI-D202 too; R5 not, for when an acquire reads the surface's extent, for
      a loss inside the last release of its cleanup, and for the order of a
      generation without an acquisition; no verdict on R6 and R8. The decisions
      RHI-D204 to RHI-D207, which the author took under the owner's delegation,
      answer the findings with one list of an acquire's steps (RHW2), and
      RHI-D208 records the readings of the traces
      (`rhi-review-a5b75492f-astra-32/`).
- [x] The thirty-third independent round, of the RHI-D204 to RHI-D208
      amendment, at `f72eac39b` (2027-01-02): R1 to R4 and R7 ready; R5 not,
      for the bound an acquire's cleanup goes by, for the order of the checks
      within a generation, and for the window of an attached presenter with no
      native object left; no verdict on R6 and R8. The decisions RHI-D209 to
      RHI-D211, which the author took under the owner's delegation, answer the
      findings, and RHI-D212 records the readings of the traces
      (`rhi-review-f72eac39b-astra-33/`).
- [x] The thirty-fourth independent round, of the RHI-D209 to RHI-D212
      amendment, at `67551788f` (2027-01-02): R1 to R4 and R7 ready; R5 not,
      for the order of a presented frame's two proofs; no verdict on R6 and R8.
      The decisions RHI-D213 and RHI-D214, which the author took under the
      owner's delegation, answer the finding and the notes, and RHI-D215
      records the readings of the traces (`rhi-review-67551788f-astra-34/`).
- [x] The thirty-fifth independent round, of the RHI-D213 to RHI-D215
      amendment, at `06c1dbb0b` (2027-01-02): R1 to R4 and R7 ready; R5 not,
      for whether a present looks at its own proofs, for an acquire that finds
      no free semaphore and fence, and for a wait for a retired swapchain while
      another can grant; no verdict on R6 and R8. The decisions RHI-D216 to
      RHI-D219, which the author took under the owner's delegation, answer the
      findings and the notes, and RHI-D220 records the readings of the traces
      (`rhi-review-06c1dbb0b-astra-35/`).
- [x] The thirty-sixth independent round, of the RHI-D216 to RHI-D220
      amendment, at `5424ce0be` (2027-01-02): R1 to R4 and R7 ready; R5 not,
      for the release of an unfinished set on a quarantined device, and for a
      test that refused a wait of zero; no verdict on R6 and R8. The decisions
      RHI-D221 to RHI-D223, which the author took under the owner's delegation,
      answer the findings and the notes, and RHI-D224 records the readings of
      the traces (`rhi-review-5424ce0be-astra-36/`).
- [x] The thirty-seventh independent round, of the RHI-D221 to RHI-D224
      amendment, at `e0102dcc3` (2027-01-02): R1 to R4 and R7 ready; R5 not,
      for two cases of P1 that refused a lock over the device's own lists; no
      verdict on R6 and R8. The decisions RHI-D225 and RHI-D226, which the
      author took under the owner's delegation, answer the finding and the
      notes, and RHI-D227 records the readings of the traces
      (`rhi-review-e0102dcc3-astra-37/`).
- [x] The thirty-eighth independent round, of the RHI-D225 to RHI-D227
      amendment, at `0c4f4d05b` (2027-01-02): R1 to R5 ready; R7 not, for a
      case of oracle 33 that refused the last call of the acquisition thread
      after its acquire had timed out; no verdict on R6 and R8. The decisions
      RHI-D228 to RHI-D231, which the author took under the owner's
      delegation, answer the finding and the notes, and RHI-D232 records the
      readings of the traces (`rhi-review-0c4f4d05b-astra-38/`).
- [x] The thirty-ninth independent round, of the RHI-D228 to RHI-D232
      amendment, at `d4c4701ba` (2027-01-02): R1 to R5 and R7 ready, each by
      name; no verdict on R6 and R8. The decision RHI-D233, which the author
      took under the owner's delegation, answers the notes with changes to
      tests and wording only, and RHI-D234 records the readings of the traces
      (`rhi-review-d4c4701ba-astra-39/`).
- [x] The fortieth independent round, of the RHI-D235 to RHI-D238 amendment,
      which building R2 and reviewing its code asked for, at `a8db2a591`
      (2027-01-02): R1, R4 and R5 ready; R2, R3 and R7 not, for a blend bound
      without a value at ordinary inputs, a report that claimed a module's
      origin, a creation with two required values and a report nobody could
      classify; no verdict on R6 and R8. The decisions RHI-D239 to RHI-D242,
      which the author took under the owner's delegation, answer the findings,
      and RHI-D243 records the reading of three traces
      (`rhi-review-a8db2a591-astra-40/`).
- [x] The forty-first independent round, of the RHI-D239 to RHI-D243 amendment,
      at `124ce0690` (2027-01-02): R1, R4 and R5 ready; R2 and R7 not, for
      blend inputs without an interval, and R3 not, for a timestamp that owed
      both no report and one; no verdict on R6 and R8. The decisions RHI-D244
      and RHI-D245, which the author took under the owner's delegation, answer
      the findings, and RHI-D246 records the readings of the traces
      (`rhi-review-124ce0690-astra-41/`).
- [x] The forty-second independent round, of the RHI-D244 to RHI-D246 amendment,
      at `938eb2460` (2027-01-02): R1, R4 and R5 ready; R2, R3 and R7 not, for
      four cases that a second listing of the blends and the recording errors
      found with no answer or with two; no verdict on R6 and R8. The decision
      RHI-D247, which the author took under the owner's delegation, answers them
      (`rhi-review-938eb2460-astra-42/`).
- [x] The forty-third independent round, of the RHI-D247 amendment, at
      `63350f74c` (2027-01-02): R1 to R5 and R7 ready, each by name; no verdict
      on R6 and R8. Its one note, that a misplaced draw after a compute PSO is
      one error, made a word of RHC4 exact
      (`rhi-review-63350f74c-astra-43/`).
- [x] The forty-fourth independent round, of RHI-D248, at `a85c175ab`
      (2027-01-02): R1 and R4 ready; R2 not ready, for two colour slots on one
      subresource, a clear outside the render area, no place for a pass's two ends
      and a depth clear outside 0 to 1; R3 not ready, for the first and the third;
      R5 not ready, for a command that names an ended lease in a fresh recording; R7
      not ready, for all five; no verdict on R6 and R8. RHI-D249 to RHI-D252, which
      the author took under the owner's delegation, answer them, with what a listing
      of every field of a pass against both native APIs found besides
      (`rhi-review-a85c175ab-astra-44/`).
- [x] The forty-fifth independent round, of RHI-D249 to RHI-D252, at `21a408679`
      (2027-01-02): R1, R4 and R5 ready; R2, R3 and R7 not, for two depth planes
      in one pass, a pass's own first and last accesses, a suspended pass whose
      break nobody was to report, and an object of another device; no verdict on
      R6 and R8. RHI-D253 to RHI-D258, which the author took under the owner's
      delegation, answer them, with what a listing of every argument of the
      library's interface found besides (`rhi-review-21a408679-astra-45/`).
- [x] The forty-sixth independent round, of RHI-D253 to RHI-D258, at `247598a65`
      (2027-01-02): R1, R4 and R5 ready; R2, R3 and R7 not, for a command of no
      work, a region's slices and depth, and, some of them, the indices of an
      indirect draw, a barrier judged after its stages were dropped, oracle 30,
      the size of a workgroup, the largest value of a timeline and a cube's
      view; no verdict on R6 and R8. RHI-D259 to RHI-D266, which the author took
      under the owner's delegation, answer them, with what a reading of the
      general rules and the oracles against each requirement found besides
      (`rhi-review-247598a65-astra-46/`).
- [x] The forty-seventh independent round, of RHI-D259 to RHI-D266, at `04878c821`
      (2027-01-02): R1, R4 and R5 ready; R2, R3 and R7 not, for tests whose setup
      breaks another rule, of a dispatch between two segments, of a full pool inside
      a pass and of a position on a boundary, and, R3, for the index bytes of a draw
      with a count of zero and two points of one submission that are too far apart;
      no verdict on R6 and R8. RHI-D267 to RHI-D269, which the author took under the
      owner's delegation, answer them, with what a walk through every test changed
      since the forty-fourth round found besides
      (`rhi-review-04878c821-astra-47/`).
- [x] The forty-eighth independent round, of RHI-D267 to RHI-D269 and the changed
      tests, at `02e35d23d` (2027-01-02): R1, R4, R5 and R7 ready; R2 not, for the
      index bound of an indirect record with a count of zero, and R2 and R3 not, for
      a satisfied wait whose submission has not completed; no verdict on R6 and R8.
      RHI-D270 and RHI-D271, which the author took under the owner's delegation,
      answer them (`rhi-review-02e35d23d-astra-48/`).
- [x] The forty-ninth independent round, of RHI-D270 and RHI-D271, at `c2f1d8261`
      (2027-01-02): R1, R2, R3, R4, R5 and R7 ready, with no blocking finding; no
      verdict on R6 and R8 (`rhi-review-c2f1d8261-astra-49/`).
- [x] The fiftieth independent round, of RHI-D272 to RHI-D277, at `571fde61e`
      (2027-01-02): R1, R2, R4, R5 and R7 ready; R3 not, for an older write that a
      pass's clear hid, the bytes of a copy, the use of a replaced texture and the
      pin of the debug mode's lock; no verdict on R6 and R8. RHI-D278 to RHI-D283,
      which the author took under the owner's delegation, answer them, with the
      reads that filled the history, which the code review of stage A found
      (`rhi-review-571fde61e-astra-50/`, `rhi-review-15487bf85-r3a-code/`).
- [x] The fifty-first independent round, of RHI-D278 to RHI-D283, at `88024b0e6`
      (2027-01-02): R1, R2, R4, R5 and R7 ready; R3 not, for a conservative pointer
      dropped whole, the generic check of the access table, a fresh texture under a
      broken chain and a write mask that selects nothing; RHI-D282 held, by a proof
      and a search; no verdict on R6 and R8. RHI-D284 answers the first and the
      amended pages the others. RHI-D285 to RHI-D289 answer the questions of R5's
      stage A. The author took them under the owner's delegation
      (`rhi-review-88024b0e6-astra-51/`).
- [x] The fifty-second independent round, of RHI-D284 to RHI-D289 and the amended
      RHC3, RHC5 and oracle 25, at `a67731d22` (2027-01-02): R1, R2, R4 and R7
      ready; R3 not, for a write through a root that the GPU wrote, and R5 not, for
      an Android window that the system withdraws and the claim on it; no verdict on
      R6 and R8. RHI-D290 to RHI-D292, which the author took under the owner's
      delegation, answer them (`rhi-review-a67731d22-astra-52/`).
- [x] The fifty-third independent round, of RHI-D290 to RHI-D292, at `e07f940f5`
      (2027-01-02): R1, R2, R4 and R7 ready; R3 not, for a heap made between replay
      and acceptance, the count of the host's report and oracle 19; R5 not, for what
      touches an Android window after its callback and a surface's loss across a
      reattachment; no verdict on R6 and R8. RHI-D293 to RHI-D296, which the author
      took under the owner's delegation, answer them, RHI-D295 by making Android a
      slice of its own, R9, which is not cleared (`rhi-review-e07f940f5-astra-53/`).
- [x] The fifty-fourth independent round, of RHI-D293 to RHI-D296, without R9, at
      `57cec07d2` (2027-01-02): R1, R2, R4, R5 and R7 ready; R3 not, for oracle 19,
      which asked scenarios without a declared conflict to lose one; no verdict on
      R6, R8 and R9. RHI-D297, which the author took under the owner's delegation,
      answers it, and RHI-D298 a question of R3's builder
      (`rhi-review-57cec07d2-astra-54/`).
- [x] The fifty-fifth independent round, of RHI-D297 and RHI-D298, at `f2d80b9a5`
      (2027-01-02): R1 to R5 and R7 ready, no blocking finding; no verdict on R6, R8
      and R9 (`rhi-review-f2d80b9a5-astra-55/`).

A slice **may** start once the independent reviewer's verdict clears it by
name, and every slice it depends on too
([RHI-D116](./decisions.md#rhi-d116-each-slice-has-its-own-gate)). R1 to
R5 and R7 are cleared, at `f2d80b9a5`, R5 without Android's presentation.
R6, R8 and R9 have no verdict that clears them, so none of the three is cleared to start. The open items above
hold only the slices that verdict does
not clear, and the traces have their two readings.

## Slices

### R1: Range allocators

**Obligations:** RAL1–RAL18. **Prerequisites:** none beyond the gate (RHI-D7
and RHI-D8 settle the extent and the package, RHI-D71 the shared
parent, which two retiring allocators with a clock never share, RHI-D79
the bulk reset's point and what a returned none means, RHI-D80 the
combinators that forward the retirement mark, RHI-D82 which uses a
returned answer covers, RHI-D83 the spaces a list makes later and,
under a retiring allocator with a clock, their reaching no allocator by
reference, however it reaches the list, RHI-D86 and RHI-D88 the bytes a point
covers, which nothing else uses between, RAL10's search through marked
allocators held by reference, visiting each type once (RHI-D94), its mark
checked at every reference and a claim made for each parent reached
(RHI-D98), and its
rules naming range allocators only, and RAL10's refused reset, which changes
nothing at any level; RHI-D103 settles which parent a binding restores from a
copy, RHI-D112 the prototype of every primitive, RHI-D165 how RAL16's time is
judged, and RHI-D166 the readings the implementation needed). **Deliverable:**
the
allocators, moved from the prototype into `sparkles:range-alloc`, with the
interval-set models as the test suite and the trace benchmark as a
benchmark matrix that also replays the C++ allocator. **Acceptance:** every
model test passes through the test runner, with seeds retained; placements
equal the C++ allocator's on the recorded traces; RAL16's bound holds;
the ownership models (oracle 28) pass, the reviews' witnesses
included, the refused sharing of a parent, a sharing hidden behind a
combinator or behind a list's later spaces, marked or not, a list or a
marked collector held by pointer, a space made again on other bytes
(RHI-D86) or on bytes another list used between (RHI-D88), a list of
bitmaps over a pooled host allocator, which builds, the bulk reset, a refused
reset of a combinator, and the routes to a returned none or an older point among them,
and so do the last-use points of RAL10 (oracle 5), in debug and optimized builds; RAL15 and RAL16 are measured again
with double-free detection on (RHI-D23).
**Excludes:** thread safety, multiple clocks or timelines per retiring
allocator. **Status:** built on the branch `feat/range-alloc`, with the
slice's evidence in its own copy of the ledger; the review of that code
(`rhi-review-8f1ca9102-r1-code/`) is outstanding, and the slice is not done
before it.

### R2: The Vulkan heap path

**Obligations:** RHG1–RHG14, RHM1–RHM9, RHD1–RHD8, RHP1–RHP7, RHP11–RHP12,
the heap-path buffer half of RHP8, RHC1–RHC11, RHS1–RHS7, RHQ1–RHQ16 except
the presenter clauses of RHQ5 and RHQ8 (R5), RHB1–RHB2, RHB18, and RHB15 and RHB17 for the heap
path. **Prerequisites:** R1; RHI-D78 settles the stages and access kinds a
queue offers, RHI-D81 what a native wait's success proves, RHC8 and
RHC10 which copies and timestamp stages a queue accepts, and RHQ4 and
RHB18 what `waitIdle`'s success and a counter above every submitted value
prove, RHI-D85 the order in which that bound is loaded and applied,
RHI-D87 the fences around it and after an observation's read, RHI-D89
the locks and the platform policy the handshake and the bound are
written over, RHI-D90 the pinning of a caller for any call that may take
a lock, RHI-D97 the pinning of a call that runs the program's
completions, RHI-D91 the preemption bound F1 runs at, RHI-D100 the
complete search it requires, RHI-D101 that the search be exhaustive, and
RHI-D92 what the bound's litmus test must show, and
RHC8 and RHV4 that a timestamp at a stage its queue does not offer, or
inside a render pass at a stage other than vertex or fragment, is a programmer
error, RHI-D113 that its stage is a lower bound and never `host`, RHI-D143
what its tests can hold and probe, RHI-D150 and RHI-D189 which value each
failure gives, RHI-D195 what a pool past its reservation hands out, RHI-D202
when a far timeline value is refused early, RHI-D151 that a dropped command
uses nothing, and RHI-D235 to RHI-D248 how far a blend may be off and what
R2's code asked of clears, shader capabilities, refusals, pointees and targets, and
RHI-D249 to RHI-D251 which device is selected, what a pass does to its attachments
and where it begins and ends, and RHI-D253 to RHI-D258 what a subresource is,
how a pass orders its own accesses and its segments follow each other, what
every argument may be, and where a mesh draw's stages stand, and RHI-D259 to
RHI-D266 what an empty command records, how a barrier and a region are judged,
which size a workgroup has, how far a timeline goes, where a cube's view
starts and what a retire queue refuses, and RHI-D267, RHI-D268, RHI-D270 and
RHI-D271 what a count of zero asks of a range, in a call and in a record, and
which values a submission may wait for and how long they count.
**Deliverable:** `sparkles:rhi` with the Vulkan heap path, written to the
contract, with the ported functional tests, the hazard corpus and oracles 8
and 10 to 14 as its suite. **Acceptance:** the functional tests, every correct corpus
variant and the trace models S1–S5, L2, L3 and the submission half of F1
(oracle 23) pass on each driver their eligibility records name
([testing](./testing.md#where-each-check-can-run), RHI-D111) — a multi-queue
trace natively on RADV and through the model on lavapipe —
their broken twins classified by the CPU model and never run on a driver
(RHI-D127), since the debug mode comes in R3; the corpus and P1's upload
tests are migrated first (oracle 4), its debug-mode half running in R3;
barriers on compute-only and copy-only queues lower only the stages and
access kinds their queue offers, clean under validation (oracle 25,
RHI-D78);
L3's two-queue reuse, which waits for the writer's point, is clean under
synchronization validation, and no native semaphore is destroyed before
every batch that names it has completed (RHQ4, RHI-D57), a wait whose
injected success the counter does not confirm returns `deviceLost`
(RHB18, F1), as do a `waitIdle` whose success a counter does not
confirm and a counter read above every value handed to the driver; no order
of a query racing a `submit` loses a healthy device, and a rejected counter
read raises no maximum (RHI-D85), the race explored with the query's
loads, and the `submit`'s record and call, reorderable unless a fence
separates them, and the bound's litmus test over `sparkles.base.sync`'s
native and weakened platforms, where the weakened platform and the
variant without the reader's fence lose a healthy device on arm64 and the
variant without the writer's fence is run and its count recorded, F1
run at a preemption bound no less than its scenario's length, its
mutants failing at that bound, its search exhaustive and complete
(RHI-D87, RHI-D89, RHI-D91, RHI-D92, RHI-D100, RHI-D101); and the
retire-queue scripts retire no release of what a `submit` names before
that call has returned (RHQ10), and a collection whose completion waits
pins its caller, so no other fiber of its thread enters the queue
meanwhile (oracle 23's F2, RHI-D97), production use
further needing the corpus, L2 and L3 on a non-coherent GPU and the
bound's litmus test on an Arm host in CI, outside these slices; oracle 31's
rewrite of a slot from one kind to the other reads the new texture; and the
wire-schema goldens, allocation instrumentation, profile conformance and the
portable profile (oracles 26, 29, 30 and 32) pass; the layers report
nothing (RHV6); a minimal painter replays the recorded frames within
RHB15's tolerance on both drivers, against the reference canvas.
**Excludes:** presentation, the debug mode, other paths, D shaders that read
the descriptor heaps. **Status:** built on the branch `feat/rhi-vulkan`,
reviewed and accepted at `7c0aac2ed` (`rhi-review-7c0aac2ed-r2-final/`); not
merged.

### R3: The debug mode

**Obligations:** RHV1–RHV11, and the debug-mode halves of RHD7, RHM4, RHM9,
RHC4, RHS2 and RHG4. **Prerequisites:** R2; RHI-D142 settles what the history
keeps until a submission's outcome is known, RHI-D143 how a `submit` is held,
RHI-D155, RHI-D242, RHI-D245, RHI-D247, RHI-D248, RHI-D250, RHI-D251 and
RHI-D255 to RHI-D257 which commands of a poisoned recording are checked and
which errors are reported, and how often, RHI-D253, RHI-D254 and RHI-D258 what
the tracker keeps apart and what orders it, RHI-D259 to RHI-D262, RHI-D264 and
RHI-D266 to RHI-D272 what it enters for an empty and an indirect command and
for a broken chain, its initializations among it, and how it judges a barrier,
a region, a range and a submission's points, RHI-D273 to RHI-D277 and RHI-D298
its lock, a barrier to the host on a queue that waited, which writes subsume
an access, a
declared pointer into no heap and a CPU access too early, RHI-D278 to RHI-D283
what a pass ends and when, which bytes a copy accesses, a replaced texture,
how long the lock pins, when a read ends a read and what every command
accesses, RHI-D284 what a pointer past its heap contributes, RHI-D290 and
RHI-D293 which bytes the replay may read, RHI-D294 when the host's report is
due, and RHI-D195 that
an
overflow
buffer's are not. **Deliverable:** the tracker,
pipeline access declarations and the programmer-error corpus.
**Acceptance:** on lavapipe in CI, every broken corpus variant and every
programmer error, captured before the native call and never run (RHI-D127), is
reported (each broken variant by the kind of report the
corpus records for it, a hazard or, for a missing initialization, an API
error; each programmer error in one diagnostic) and every correct program is
clean
(RHV5); the model half of oracle 31 passes; the tracker
probes (oracle 25), the timeline-order checks (oracle 27: natively on
RADV's two queues, through the model on lavapipe) and trace F2 of oracle 23
pass; the overhead benchmark meets RHV1.
**Excludes:** declarations derived from typed roots, and every check of RHV4
that needs a presenter, which comes with it (R5): ended leases, the owner
thread, a window's second presenter, presenter state left at a device's
destruction, and `releaseParkedPresenters` as a quiesced operation.
**Status:** stage A, the tracker with the pipeline access declarations and the
reports, is built on the branch `feat/rhi-debug` at `51e55577b` and in review,
with RHI-D273 to RHI-D284, RHI-D290, RHI-D293, RHI-D294, RHI-D297 and RHI-D298
to follow; the
programmer-error corpus
and the
overhead benchmark come after it. Not merged.

### R4: Retiring texture and slot allocators

**Obligations:** RHM10. **Prerequisites:** R1, R2; RHI-D266 settles what a
free returns between a loss and the drain. **Deliverable:** a
retiring texture allocator over texture heaps and a retiring slot allocator
over descriptor heaps, both on the range allocators, with the adapters that
bind an extent to a texture or a slot. **Acceptance:** a
painter that redraws a recording ten times keeps its heaps and slots
constant from the first pass on, with every frame unchanged, each texture
heap a new native heap or the same bytes for its index, which nothing
else uses between (RHI-D86, RHI-D88), and
trace L1 of oracle 23 passes. **Excludes:**
allocation from several threads.

### R5: Presentation on Vulkan

**Obligations:** RHW1–RHW9 on the Vulkan paths, and the checks of RHV4 that
need a presenter. **Prerequisites:** R2, and R3 for those checks; RHI-D90
settles that a presenter admits one call at a
time, a fiber's included, and RHI-D93 and RHI-D99 the acquire's longest
timeout, compared with the room left on the clock and converted without
wrapping, RHI-D109 what P1 bounds and only records, RHI-D110 each failure to
prepare the present fence, RHI-D114 what a lease allows once its generation
has retired, RHI-D130, RHI-D138 and RHI-D145 what its end does to recordings,
RHI-D151 in which order a call is judged after it, RHI-D252 what a command that
names its handles then does to another recording, RHI-D257 what else they may
do,
RHI-D131
when the cleanup memory is reserved, RHI-D137 that it starts initialized,
RHI-D139 how an acquire recovers once no swapchain is current, RHI-D147 which
result comes first, RHI-D148 what stands in for the window system when a
present is captured, RHI-D156 that every swapchain is unclipped, RHI-D159 the
slices a wait is made in, RHI-D160 that a lost surface comes before a
`timeout`, RHI-D161 and RHI-D163 which reading of the loss mark decides a
presentation, RHI-D164 and RHI-D168 that its wait for a lock always has a
finite deadline, and
RHI-D162 and RHI-D169 that the program makes the borrow ready and what a
destruction does without it, and RHI-D170 what the drain waits for once a
device has a presenter, and RHI-D171 the order of a present's locks and where
cleanup waits for a borrow, RHI-D173 and RHI-D174 what an unknown wait ends in
and which step gives `waitIdle`'s result, and RHI-D175 which window systems
require a borrow and how a parked release names its connection, and RHI-D176
and RHI-D179 to RHI-D181 and RHI-D184 when a present, a discard and an acquire
do the presenter's cleanup, in which order, and what they return when it
fails, RHI-D185 and RHI-D186 what a failure while a presenter is made or
rebuilt gives, RHI-D187 what a call gives that no state of the presenter
allows, RHI-D191 and RHI-D194 which format and how many images a creation asks
for, RHI-D192 and RHI-D200 what a loss between two steps of a call does and
who releases what, RHI-D193 and RHI-D198 the size a presenter is made at, and
RHI-D199 when a failed rebuild is tried again, RHI-D204 to RHI-D206 and
RHI-D209 the steps of an acquire, its read of the extent, the order of its
releases and the choice of its waits, RHI-D213 and RHI-D216 the order of a
frame's two proofs and the call that looks at them, RHI-D217 and RHI-D221 the
semaphores and fence an acquire makes and releases, RHI-D218 what it waits for
while a swapchain can
grant, RHI-D210 what a destruction does with the window, and RHI-D230,
RHI-D231 and RHI-D289 what the lock over the device's lists and a
destruction's own failure decide, RHI-D285 what a presenter makes beside its
swapchain, RHI-D286 its package, RHI-D288 who orders a lease's end with its
recordings, RHI-D292 what a claim is on, RHI-D295 that an Android window is
refused, and RHI-D296 that a surface's loss goes with it. RHI-D170,
with
RHI-D173 and RHI-D174, is this slice's alone: R2's `waitIdle`
leaves one place for it, before its native wait on a device marked lost, and
the means to go there and wait again when it marks the loss itself, and
nothing else changes there. RHI-D162 asks for two
changes beneath, which this slice makes first. `sparkles:wsi`'s
`beginNativeIo` becomes the program's own call and hands out the ready borrow
as a value a presenter can ask, without a wait, whether it is ready, which
`endNativeIo` ends even when it then fails to start the read again; today the
state is private, and the cancellation waits without a deadline and runs other
callbacks, which its documentation has to say. It also guards itself before it
drives the cancellation, so that such a callback cannot borrow a second time:
today it sets its flag only afterwards. And it holds when such a callback
stops the loop (`EventLoop.stop`), after which `runOnce` dispatches nothing
and the cancellation never ends: it finishes with the stop still requested, or
returns an error with the poll still owned. Every backend of `sparkles:wsi`
gives out, on its owner thread and with no window needed, the value that names
its connection (RHI-D175): on Wayland and AppKit the borrow, on AppKit a new
pair of calls with nothing to prepare, which R7 uses too, and on X11 and Win32
a token, where today the only name is the display handle read from a window
that is ready. Every window's handles carry an identity that the process never
gives out again (RHW1, RHI-D292): the same one each time they are asked for,
and another for each window, two on one display included.
`sparkles:vulkan-wsi`'s
`presentFrame` and `rebuild` call the two around each native call, and return
the second's error in place of an image already acquired or a present already
made; they take the ready borrow and leave both calls to their caller. Its
swapchain helper also gives its errors as strings, or as an empty list, where
RHW1's table needs the native result, and creates clipped swapchains.
**Deliverable:** `sparkles:rhi-present` (RHI-D286), the presenter
on Vulkan.
**Acceptance:** the presentation runs on Xvfb, Weston and a real compositor
session read back every frame exact and match the compositor's screen; two
windows on one device, a resize, a zero-area window, a lost surface and an
injected device loss each run, as do trace P1 and the present half of F1
of oracle 23, every exit of RHW9 under fault injection (oracle 10), and the
debug mode's checks that need a presenter, each in one diagnostic with its
twin clean. P1's timing leg requires the remaining
present to exceed twice the unblocked 95th percentile of a call, counting a
`submit` only when the presenter took its lock first, and a blocked or
wrong-lock run with fewer than 95 of its 100 calls overlapped is inconclusive,
the present-free control exempt (RHI-D76); on a shared queue an inconclusive
record completes the leg, and the reserved queue's case runs in a mock
([testing](./testing.md#where-each-check-can-run), RHI-D111); a
present fence a loss signalled replaces only its own wait, and no native
release precedes RHW5's observations or the drain (RHW9).
**Excludes:** the Metal presenter (R7), presentation on Android (R9), on which
no verdict on this slice is one, devices without swapchain present fences
(Q3). **Status:** stage A, the presenter, is built on the branch
`feat/rhi-present` at `c697398fb` and in review, with RHI-D285, RHI-D286,
RHI-D288, RHI-D289, RHI-D292, RHI-D295 and RHI-D296 to follow; the debug
mode's checks come with R3. Not
merged.

### R6: The emulated Vulkan path

**Obligations:** RHB3–RHB9, RHB16, RHP9, and RHB15, RHB17, RHB18, RHG9–RHG14
and RHS7 for the emulated path.
**Prerequisites:** R2; Q3 decides whether it also serves older devices, and
presenting on those that run Android would need R9 too.
**Acceptance:** the functional tests, the corpus and the painter replay pass
on KosmicKrisp and on lavapipe forced onto the emulated path, and
so do the concurrent descriptor copies (oracle 24), oracle 31's rewrite of a
slot from one kind to the other and the portable profile (oracle 32).
**Excludes:**
MoltenVK and pre-1.4 drivers until Q3.

### R7: Metal 4

**Obligations:** RHB10–RHB14, RHB19–RHB21, RHP10, RHB15, RHB17, RHG9–RHG14 and RHS7
for Metal, and RHW1–RHW9 with their Metal parts. **Prerequisites:** R2 and R3;
RHI-D132 settles the one queue, RHI-D140, RHI-D146, RHI-D152 and RHI-D157
which waits need a barrier, how the commits divide and what the tests may ask
of native
calls, and for
the presenter RHI-D119 to RHI-D125,
which resolve Q8, RHI-D130, RHI-D133, RHI-D134, RHI-D137, RHI-D138, RHI-D141,
RHI-D145, RHI-D147, RHI-D148, RHI-D151, RHI-D161, RHI-D169, RHI-D175,
RHI-D187, RHI-D191 to RHI-D193, RHI-D286, which puts the presenter in R5's
package, and RHI-D288, and R5's tests of
the parts every backend shares, and RHI-D235, RHI-D237 to RHI-D239, RHI-D241, RHI-D242,
RHI-D244, RHI-D245, RHI-D247, RHI-D248, RHI-D250, RHI-D251 and RHI-D253 to
RHI-D268, RHI-D270 and RHI-D271 as for R2, RHI-D263 being most of all this
slice's, and RHI-D252 and
RHI-D257 as for R5. The backend reports mesh shading only where a device takes
RHC6's counts. Where Apple's documents settle that it does not, no draw is
made to find out. Elsewhere a run of its own, under validation, draws
`drawMesh` of (1025, 1, 1), of 65,535 in each dimension in turn and of (2048,
2048, 1) workgroups, with a mesh stage alone and with a task stage first that
asks for one mesh workgroup, each with negligible output and a mark that the
last workgroup leaves; (2048, 2049, 1), past the limit, is captured and never
run. Apple's
[tables](https://developer.apple.com/metal/Metal-Feature-Set-Tables.pdf) give
no limit to the grid of a task stage and one to that of a mesh stage, 1,024 on
Apple7 and Apple8, without saying whether a draw with a mesh stage alone
counts there. Where a device does not take the counts, the feature is reported
absent. The wire schema of a
struct that points to
itself, directly or through others, needs care: Slang 2026.20 fails to emit Metal
code for the cycle, so the declaration for Metal spells the pointer that closes
it as a 64-bit address, at the same offset, and the shader casts it (RHI-D246).
Apple's compiler and a readback (oracle 26) are to confirm it.
**Acceptance:** the functional tests, the portable profile (oracle 32), the
hazard corpus and the painter replay pass on an Apple GPU under Metal API and
shader validation, the corpus
with its barrier chains, barriers that reach earlier submissions and the
barriers that stand for waits, which reach later submissions and another
timeline's prefix (RHB20), and observations that certify earlier command
buffers, which gates
the backend (RHB12, RHI-D69, RHI-D75), the chain that crosses command
buffers among them, with the first barrier of each command buffer taking
every stage on both sides (RHI-D77) and later barriers widened only by
those after the first (RHI-D84), a render pass followed by a
compute-to-compute barrier and a chain that reaches the host through the
first barrier, whose destination always takes `host`, among them, whose cost
in time is measured, and the Metal drain model of oracle 8 holds (RHB17); the
device reports one queue, every trace and scenario that needs two is
classified by the model and recorded as unavailable on Metal, never as passed,
and the record of native calls shows no event wait in any run (RHB20,
RHI-D132); the Metal presenter passes oracle
33 under API and shader validation: a layer that answers `nil`, runs out,
answers late or for an old size, every exit of RHW9's Metal table, a resize,
two windows, a loss, a reattachment and a failed one. One passing run on an
unlocked, visible session, as oracle 33 defines it, gates making Metal the
macOS default (RHB14, RHI-D125, RHI-D134) and nothing else of the slice; a run
that fails or is inconclusive is recorded and changes nothing. **Excludes:**
Metal before Metal 4,
and a second Metal queue (RHI-D132).

### R8: Painters

**Obligations:** none of this specification's; R8 is its consumer.
**Prerequisites:** R2, R4, R5. A painter on the library replaces the
reference canvas in one application, and moves to the redesigned UI backend
seam when that design settles. **Acceptance:** the application's recorded
frames stay within RHB15's tolerance against the canvas, and its CPU time
per frame on the GPU-facing half is no worse than the canvas's on RADV.
**Excludes:** the seam redesign itself, and the application's Android build,
which needs R9 first and keeps `sparkles:ui-vulkan`'s presentation until then.

### R9: Presentation on Android

**Obligations:** RHW10. **Prerequisites:** R5, and R3 for the debug mode's
checks, as there; RHI-D287, RHI-D291 and the Android part of RHI-D292, each as
a draft, and RHI-D295. **Not cleared:** no round has found it ready, and
nothing of it **may** be built before its own verdict, but for the prototype
that is its first step. What is open, as the input to that step and no rule
yet:

- _The end of every native call_ (B-50, `rhi-review-e07f940f5-astra-53/`). The
  system's callback forbids touching the window once it has returned, and giving
  an image back or destroying a surface may touch it, on a live device too. Either
  the acknowledgement certifies that every call that can touch the window is over,
  the cleanup included, or those calls are shown to be harmless later.
- _What is parked_ by a loss before that. Its release comes after a drain, which can
  be after the callback. It is released before the acknowledgement, or shown to be
  harmless after it, or never released.
- _A present that the driver holds_, as FIFO can, on the owner thread, which then
  cannot hear of the withdrawal, and _a callback that runs out of time_ with such a
  call in progress. Admission has to close at the withdrawal, for a creation from
  handles the program kept as well, and a timeout is no acknowledgement. Whether the
  platform offers a way to end the call, or only a failure that ends the program, is
  to be found out.
- _A loss of the surface, then of the device_ (B-51). Proposed: the loss belongs to
  the attachment; a successful reattachment to the same window, still current,
  clears it, and a failed one leaves the presenter detached; a withdrawal forbids
  the reattachment. Its test runs both orders.
- _Arrivals out of order._ The next native window can arrive before the last one's
  withdrawal, and that late notice is neither dropped nor taken for the new
  window's, so events and acknowledgements name the arrival. The window system's
  specification, which now empties its queue of events instead, changes with it. A
  native window that the system lends again while an old surface holds it can take
  no second surface.
- _What `sparkles:wsi` offers:_ a withdrawal as an event of its own that names the
  window, where today it is a size of zero; no handles of a withdrawn window; an
  acknowledgement by the program, where today it takes the event's being read, or
  two seconds, for one; its reference kept until then; and an identity for each
  native window, where today one serves the process.

**First step:** a prototype on the Android emulator, and on a device where
there is one, that records the callback's return against every native call on
the window, with a lease held, a present held, a loss before the cleanup, and
a parked state. Its results settle the points above, in RHW10 and oracle 34,
and then a round decides. **Acceptance:** oracle 34 passes, and an activity
that goes to the background and returns, and one that is relaunched, draw
again on the emulator and on a device. **Excludes:** devices below R2's, and
the emulated path's (R6, Q3).

### Later

D-specific improvements, each measured against the prototypes: typed GPU
pointers in roots (which feed RHV2), one struct shared by host and shader,
and capability checks by introspection. D shaders that read the descriptor
heaps, and D modules for the emulated and Metal paths (the rest of RHP8),
need toolchain work, tracked by the toolchain's own upstreaming process.

# Text layout

**Status:** in progress: one subject ([pretext](./pretext/index.md)) and its
[comparison](./comparison.md) with `sparkles:text-layout`.
**Last reviewed:** December 9, 2026

Paragraph layout that never asks a renderer how tall text is: prepare a
paragraph once (analyse it, measure it), then lay it out at any width by
arithmetic. [Pretext](./pretext/index.md) made that pattern popular in the
browser. `sparkles` has every layer under it natively, from Unicode algorithms
to shaping to the canvas, so this survey asks what that buys and what it still
lacks.

## The questions this survey answers

| #   | Question                                                              | Where                                                   |
| --- | --------------------------------------------------------------------- | ------------------------------------------------------- |
| Q1  | How does pretext measure and break lines, and what does it leave out? | [Pretext](./pretext/index.md)                           |
| Q2  | Which features does each have, and which does neither?                | [Comparison: features](./comparison.md#feature-matrix)  |
| Q3  | Is sparkles faster on the same work, on the same machine?             | [Comparison: performance](./comparison.md#performance)  |
| Q4  | Can every pretext demo be built natively, and what did that take?     | [Comparison: demo ports](./comparison.md#demo-ports)    |
| Q5  | What should `sparkles:text-layout` do next?                           | [Comparison: gaps](./comparison.md#gaps-and-next-steps) |

## Master catalog

| Subject  | Language   | Measurement                  | Shaping  | Bidi   | Optimal breaking | Link                            |
| -------- | ---------- | ---------------------------- | -------- | ------ | ---------------- | ------------------------------- |
| pretext  | TypeScript | Browser canvas, per segment  | Canvas's | None   | No               | [deep-dive](./pretext/index.md) |
| sparkles | D          | HarfBuzz via `sparkles:font` | HarfBuzz | UAX #9 | Knuth–Plass      | [comparison](./comparison.md)   |

## Reading paths

- **Using `sparkles:text-layout`:** [comparison § Feature matrix](./comparison.md#feature-matrix),
  then the [specification](../../specs/text-layout/SPEC.md).
- **Judging performance claims:** [comparison § Performance](./comparison.md#performance)
  and the harnesses it links.
- **Porting a pretext demo:** [comparison § Demo ports](./comparison.md#demo-ports).

## Sources

- [chenglou/pretext](https://github.com/chenglou/pretext/tree/6ed1edd294698374ab2fb0d3eb36276527084879)
  at `6ed1edd2`.
- `libs/text-layout`, `libs/base/src/sparkles/base/text`, `libs/font`,
  `apps/text-demos` in this repository.

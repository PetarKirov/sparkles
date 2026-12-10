// pretext's engine under Node with a deterministic stand-in canvas, timed per
// UTF-16 unit — the same rows as libs/text-layout/examples/corpus-bench.d run
// without --font. Usage: PRETEXT=<checkout> node --import ./hooks.mjs bench.ts
import { readFileSync } from 'node:fs';

const pretext = process.env.PRETEXT;
if (!pretext) throw new Error('set PRETEXT to a pretext checkout');

// width = 0.55 em per scalar; ideographs and emoji 1.1 em (as corpus-bench's fixed face)
class Ctx {
  font = '16px X';
  letterSpacing = '0px';
  measureText(t: string) {
    const px = parseFloat(this.font.match(/([\d.]+)px/)![1]);
    let w = 0;
    for (const ch of t) {
      const c = ch.codePointAt(0)!;
      w += (c >= 0x2e80 && c < 0xffff) || c >= 0x1f000 ? 1.1 * px : 0.55 * px;
    }
    return {
      width: w,
      actualBoundingBoxAscent: px * 0.8,
      actualBoundingBoxDescent: px * 0.2,
      actualBoundingBoxLeft: 0,
      actualBoundingBoxRight: w,
    };
  }
}
(globalThis as any).OffscreenCanvas = class {
  getContext() {
    return new Ctx();
  }
};
const { prepare, layout, prepareWithSegments, layoutWithLines, clearCache } =
  await import(`${pretext}/src/layout.ts`);
// The "lines + text" output contract (soft hyphens shown, taken or not, as
// corpus-bench.d shows them) and its checks, shared with chromium-bench.
const { checkResult, checkSoftHyphenFixtures, fold } =
  await import('../lines-contract.mjs');
const files = [
  'en-gatsby-opening.txt',
  'zh-guxiang.txt',
  'ar-risalat-al-ghufran-part-1.txt',
  'hi-eidgah.txt',
];
for (const f of files) {
  const paras = readFileSync(`${pretext}/corpora/${f}`, 'utf8')
    .split(/\n\s*\n/)
    .map(s => s.trim())
    .filter(Boolean);
  const units = paras.reduce((n, p) => n + p.length, 0);
  clearCache();
  let t0 = performance.now();
  const prep = paras.map(p => prepare(p, '16px X'));
  const tNew = performance.now() - t0;
  t0 = performance.now();
  for (const p of paras) prepare(p, '16px X');
  const tSeen = performance.now() - t0;
  const widths = [200, 240, 280, 320, 360, 400, 480, 560, 640, 720];
  for (let r = 0; r < 20; r++)
    for (const w of widths) for (const p of prep) layout(p, w, 20);
  const R = 50;
  t0 = performance.now();
  let lines = 0;
  for (let r = 0; r < R; r++)
    for (const w of widths)
      for (const p of prep) lines += layout(p, w + r * 0.25, 20).lineCount;
  const tLayout = (performance.now() - t0) / (R * widths.length);
  // Lines + text: a sweep of 50 widths from 320 px, 0.25 px apart (as
  // corpus-bench.d), timed as one interval. Inside it, each result is
  // folded into a checksum (`fold`: its line count and each line's width),
  // so none is discarded unseen. An untimed second pass makes the same
  // calls, checks every result against the output contract and folds it
  // the same way: the two checksums must agree, so the results the timed
  // calls returned have, line for line, the widths of ones that passed.
  // (Keeping the timed results to check them instead kept them alive
  // through the young generation, and the collector's copying took two to
  // four times the calls' own time.)
  const prepS = paras.map(p => prepareWithSegments(p, '16px X'));
  let timedSum = 2166136261;
  t0 = performance.now();
  for (let r = 0; r < R; r++)
    for (const p of prepS)
      timedSum = fold(timedSum, layoutWithLines(p, 320 + r * 0.25, 20));
  const tLines = (performance.now() - t0) / R;
  let sum = 2166136261;
  for (let r = 0; r < R; r++)
    for (let i = 0; i < prepS.length; i++)
      sum = checkResult(
        sum,
        layoutWithLines(prepS[i], 320 + r * 0.25, 20),
        paras[i],
        `layoutWithLines at ${320 + r * 0.25}px`,
      );
  if (sum !== timedSum)
    throw new Error(
      `layoutWithLines: the timed results differ from the checked ones`,
    );
  const ns = (ms: number) => ((ms / units) * 1e6).toFixed(2);
  console.log(
    `${f.padEnd(36)} paras=${paras.length} units=${units}  prepare(new)=${ns(tNew)} ns/unit  prepare(seen)=${ns(tSeen)} ns/unit  layout=${ns(tLayout)} ns/unit (${(tLayout * 1000).toFixed(1)} µs/corpus)  layoutWithLines=${ns(tLines)} ns/unit [${lines % 7} ${(sum >>> 0).toString(16).padStart(8, '0')}]`,
  );
}
// The soft-hyphen fixtures, taken and untaken, against texts written out.
// Run after the corpora: run first, their soft hyphens changed how the
// engine was compiled for the corpora, which hold none, and zh's lines
// + text read a tenth slower.
checkSoftHyphenFixtures(prepareWithSegments, layoutWithLines, '16px X');

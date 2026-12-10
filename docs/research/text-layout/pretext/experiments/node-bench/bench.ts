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
// What layoutWithLines returned must be every line of the paragraph: the
// line count agrees, and the lines' text, whitespace and soft hyphens left
// out, is the paragraph's. Checked outside the timed interval; the result
// folds into a checksum printed with the row, as corpus-bench.d does.
const squeeze = (s: string) => s.replace(/[\s\u00ad]+/g, '');
function check(
  sum: number,
  r: { lineCount: number; lines: { text: string; width: number }[] },
  para: string,
  maxWidth: number,
): number {
  if (r.lineCount !== r.lines.length || r.lines.length === 0)
    throw new Error(
      `layoutWithLines at ${maxWidth}px: ${r.lineCount} lines, ${r.lines.length} records`,
    );
  const text = squeeze(r.lines.map(l => l.text).join(''));
  if (text !== squeeze(para))
    throw new Error(
      `layoutWithLines at ${maxWidth}px lost text: ${text.slice(0, 40)}…`,
    );
  for (const l of r.lines) {
    if (!(l.width >= 0))
      throw new Error(`layoutWithLines at ${maxWidth}px: width ${l.width}`);
    sum =
      (Math.imul(sum ^ l.text.length, 16777619) + Math.round(l.width * 64)) >>>
      0;
  }
  return sum;
}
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
  // corpus-bench.d), timed as one interval. Each result's line count goes
  // into a sum, so none can be discarded unseen; an untimed second pass
  // over the same calls checks every result and must count the same lines.
  const prepS = paras.map(p => prepareWithSegments(p, '16px X'));
  let timedLines = 0;
  t0 = performance.now();
  for (let r = 0; r < R; r++)
    for (const p of prepS)
      timedLines += layoutWithLines(p, 320 + r * 0.25, 20).lines.length;
  const tLines = (performance.now() - t0) / R;
  let checkedLines = 0;
  let sum = 2166136261;
  for (let r = 0; r < R; r++)
    for (let i = 0; i < prepS.length; i++) {
      const res = layoutWithLines(prepS[i], 320 + r * 0.25, 20);
      sum = check(sum, res, paras[i], 320 + r * 0.25);
      checkedLines += res.lines.length;
    }
  if (checkedLines !== timedLines)
    throw new Error(
      `layoutWithLines: ${timedLines} lines timed, ${checkedLines} checked`,
    );
  const ns = (ms: number) => ((ms / units) * 1e6).toFixed(2);
  console.log(
    `${f.padEnd(36)} paras=${paras.length} units=${units}  prepare(new)=${ns(tNew)} ns/unit  prepare(seen)=${ns(tSeen)} ns/unit  layout=${ns(tLayout)} ns/unit (${(tLayout * 1000).toFixed(1)} µs/corpus)  layoutWithLines=${ns(tLines)} ns/unit [${lines % 7} ${sum.toString(16).padStart(8, '0')}]`,
  );
}

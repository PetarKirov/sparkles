// The output contract of the comparison's "lines + text" row, shared by the
// Node and Chromium harnesses; libs/text-layout/examples/corpus-bench.d
// checks its records by the same rule (its `LineRecord`).
//
// A line's text is what it shows. A soft hyphen (U+00AD) it does not break
// at shows nothing and is left out; a line that ends at one shows a hyphen,
// `-`, at the end of its text, and its width counts it. Whitespace aside,
// the lines' texts in order are the paragraph's, each taken soft hyphen
// shown as that `-`.
const SHY = '\u00ad';
const squeeze = s => s.replace(/\s+/g, '');

// Checks `lines` (each `{ text, width }`) against the contract for the
// paragraph `para`; returns how many soft hyphens the lines took, and
// throws, naming `where`, on a violation.
export function checkLines(lines, para, where) {
  const p = squeeze(para);
  let at = 0;
  let hyphens = 0;
  for (const line of lines) {
    if (!(line.width >= 0)) throw new Error(`${where}: width ${line.width}`);
    const t = squeeze(line.text);
    for (let i = 0; i < t.length; i++) {
      if (t[i] === SHY) throw new Error(`${where}: a line shows a soft hyphen`);
      if (i === t.length - 1 && t[i] === '-' && p[at] === SHY) {
        at++;
        hyphens++;
        continue;
      }
      while (p[at] === SHY) at++;
      if (p[at] !== t[i])
        throw new Error(
          `${where}: the lines' text is not the paragraph's at ${at}: ${t.slice(0, 40)}…`,
        );
      at++;
    }
  }
  while (p[at] === SHY) at++;
  if (at !== p.length)
    throw new Error(`${where}: the lines leave out the paragraph's end`);
  return hyphens;
}

// Folds a `layoutWithLines` result into `sum`: FNV-1a over its line count
// and each line's width in 1/64 px. Cheap enough to run inside a timed
// interval on the result the timed call returned (a line's text length
// too cost the interval a few percent).
export function fold(sum, r) {
  const lines = r.lines;
  sum = Math.imul(sum ^ lines.length, 16777619);
  for (let i = 0; i < lines.length; i++)
    sum = Math.imul(sum ^ ((lines[i].width * 64) | 0), 16777619);
  return sum;
}

// Checks one `layoutWithLines` result for `para` against the contract, then
// folds it into `sum` (`fold`).
export function checkResult(sum, r, para, where) {
  if (r.lineCount !== r.lines.length || r.lines.length === 0)
    throw new Error(
      `${where}: ${r.lineCount} lines, ${r.lines.length} records`,
    );
  checkLines(r.lines, para, where);
  return fold(sum, r);
}

// The soft-hyphen fixtures, against texts written out: untaken at a width
// the word fits, the soft hyphen shows nothing; taken a pixel short of it,
// the first line ends in the hyphen.
export function checkSoftHyphenFixtures(
  prepareWithSegments,
  layoutWithLines,
  font,
) {
  const para = `co${SHY}operate`;
  const p = prepareWithSegments(para, font);
  const wide = layoutWithLines(p, 10000, 20).lines;
  const untaken = wide.map(l => l.text);
  if (
    untaken.join('|') !== 'cooperate' ||
    checkLines(wide, para, 'untaken fixture') !== 0
  )
    throw new Error(`an untaken soft hyphen: ${JSON.stringify(untaken)}`);
  const narrow = layoutWithLines(p, wide[0].width - 1, 20).lines;
  const taken = narrow.map(l => l.text);
  if (
    taken.join('|') !== 'co-|operate' ||
    checkLines(narrow, para, 'taken fixture') !== 1
  )
    throw new Error(`a taken soft hyphen: ${JSON.stringify(taken)}`);
}

# Hyphenate, and break lines by language

By default lines break where untailored UAX #14 lets them: at spaces and
hyphens, between ideographs, at soft hyphens. Some text needs to know its
language. A narrow column of English wants its long words hyphenated, a Thai
sentence has no spaces between its words, and a short Japanese line may start
with `ー`. Each is data or a mode you name when you prepare a paragraph. The
library ships no data, picks no language, and reads no files.

## Compile the data ahead of time

Preparation reads two compact formats, compiled from sources you choose:

| Data                 | Sources                                                             | Format |
| -------------------- | ------------------------------------------------------------------- | ------ |
| Hyphenation patterns | a TeX pattern file of [hyph-utf8](http://www.hyphenation.org/tex)   | `HYP1` |
| Words                | lists of a word a line, such as ICU's for Thai, Lao, Khmer, Myanmar | `WRD1` |

```bash
cd libs/text-layout/examples
./compile-language-data.d patterns en-us.hyp hyph-en-us.tex --license "stated in hyph-en-us.tex"
./compile-language-data.d words sea.wrd thaidict.txt laodict.txt --name icu-78.3 --license Unicode-3.0
```

Every source has its own licence: read it, ship its notice, and record it with
`--license`. The development shell has the English and German patterns and
ICU's four lists under `$SPARKLES_LANGUAGE_DATA`.

A program can compile at its start instead, with
`sparkles.text_layout.language_compiler`: the English patterns take about 10 ms
and 230 kB, the four word lists together 0.3 s and 2.3 MB.

## Open it, and name it for a paragraph

A `TextEngine` borrows the bytes as it borrows a font's: keep them as long as
the engine.

```d
const english = engine.openHyphenation(hypBytes, HyphenationMinima(2, 3)).value;
const words = engine.openWordList(wrdBytes).value;

const options = PrepareOptions(hyphenation: english, words: words);
prepare(engine, p, text, font, options).value;
```

`HyphenationMinima` is the fewest grapheme clusters left before and after a
hyphen; a pattern file's header states its language's (`hyphenmins`).
Everything downstream is as before: `nextLine` and `OptimalBreaker` break at the
new places, `LineRange.hyphenated` says a line ends with a hyphen, and
`lineRuns` draws it. `p.text` is never changed: no soft hyphen is inserted.

An item in another language names its own patterns, or none:

```d
auto german = InlineItem.of("Silbentrennung", font);
german.hyphenation = germanPatterns;
auto code = InlineItem.of("prepareInline", mono);
code.hyphenation = HyphenationId.off;
```

Words are left whole when patterns would guess: beside a digit, in a file or
host name (`example.com`), where the author typed a soft hyphen, in an `atomic`
or `nowrap` item, and where the word goes on in the next item.

## Choose how strictly East Asian lines break

`PrepareOptions.lineBreak` is CSS `line-break`. Set `chineseOrJapanese` when the
text is, as CSS allows some breaks in those languages alone.

| `LineBreak`           | A line may also start with                                                 |
| --------------------- | -------------------------------------------------------------------------- |
| `automatic`, `strict` | nothing more than UAX #14 allows                                           |
| `normal`              | small kana and `ー`; `〜` and `゠` in Chinese and Japanese                 |
| `loose`               | `々` and its like, `…` after `…`; `・`, `！`, `％` in Chinese and Japanese |
| `anywhere`            | any grapheme cluster                                                       |

Browsers take `normal` for CSS `line-break: auto`; `automatic` here is no
tailoring at all.

## What it costs

A paragraph that names no language data runs the code it ran before. Preparing
a paragraph again, on one workstation, took 40 ns a byte of English prose
plain and 115 hyphenated, and 23 ns a byte of Thai plain and 48 with the word
lists. Counting lines loses its fastest path in a hyphenated paragraph, as with
typed soft hyphens.

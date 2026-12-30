# Notices

The demos in this app are ports of the demo pages of
[pretext](https://github.com/chenglou/pretext) by Cheng Lou and the Pretext
contributors, released under the MIT License. Layout constants, algorithms
and demo strings are adapted from pretext's `pages/demos/`. Each page credits
the author of the demo it ports: Maxwell Ingham
([@somnai_dreams](https://x.com/somnai_dreams)) made Variable Typographic
ASCII, Editorial Engine and Justification Comparison; Cheng Lou made the
others.

- **Editorial Engine** (`src/pages/editorial_text.d`): the essay, pull quotes
  and headline are pretext's (`pages/demos/editorial-engine.ts`, MIT). The
  original demo's design is credited to @somnai_dreams.
- **Dynamic Layout** (`src/pages/dynamic_layout_text.d`): the copy is the
  opening of Ralph Waldo Emerson's "Self-Reliance" (_Essays: First Series_,
  1841), in the public domain, as in Project Gutenberg's ebook 2944. Pretext's
  own essay and logos are not used; the two emblems are original shapes drawn
  by `src/emblems.d`.
- **Variable Typographic ASCII** (`src/pages/ascii.d`, `src/pages/ascii_model.d`): the palette, glyph matching and particle
  simulation of `variable-typographic-ascii.ts`; the original demo is by
  @somnai_dreams.
- **Rich Text** (`src/pages/rich_note.d`): the note's items, fonts and
  paddings are pretext's (`pages/demos/rich-note.model.ts`); the custom emoji
  and the image are original drawings.
- **Justification Comparison** (`src/pages/justification.d`,
  `src/pages/justification_model.d`): the paragraphs, pretext's DP scoring,
  the metrics and the river colours are pretext's
  (`pages/demos/justification-comparison.*.ts`); the original demo is by
  Maxwell Ingham (@somnai_dreams). Words are hyphenated by
  `assets/hyph-en-us.tex`, the American English patterns of the
  [hyph-utf8](http://www.hyphenation.org/tex) project, unchanged: Copyright
  (C) 1990, 2004, 2005 Gerard D.C. Kuiken. "Copying and distribution of this
  file, with or without modification, are permitted in any medium without
  royalty provided the copyright notice and this notice are preserved."
- **Ellipsis** (`src/pages/ellipsis.d`): the texts and the clamp, middle and
  "more" algorithms are pretext's (`pages/demos/ellipsis.model.ts`).
- **Bubbles** (`src/pages/bubbles.d`) and **Masonry** (`src/pages/masonry.d`):
  the chat messages and `assets/shower-thoughts.json` (1,904 cards) are
  pretext's (`pages/demos/bubbles.html`, `pages/demos/masonry/`).
- **Markdown Chat** (`src/chat_data.d`, `src/chat_markdown.d`,
  `src/chat_model.d`, `src/pages/markdown_chat.d`): the 44 seed messages,
  the right-to-left message and the message generator are pretext's
  (`pages/demos/markdown-chat.data.ts`); `assets/markdown-chat/seed-sentences.txt`
  is derived from them by pretext's sentence filter. The other files in
  `assets/markdown-chat/` are the sentences pretext's filters keep from
  public-domain texts in pretext's corpora: F. Scott Fitzgerald, _The Great
  Gatsby_ (1925); Abu al-ʿAlāʾ al-Maʿarrī, _Risālat al-Ghufrān_ (11th
  century); Premchand, _Idgah_ (1933; the author died in 1936); Lu Xun, _故乡_
  (_My Old Home_, 1921; the author died in 1936).

```text
MIT License

Copyright (c) 2026 Pretext contributors

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

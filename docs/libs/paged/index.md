# sparkles:paged

Sets a Markdown document on pages and writes it as PDF: justified paragraphs,
colored code, tables whose heads repeat, page numbers, an outline.

From a shell, that is `hue export README.md -o readme.pdf`. From D:

```d
import std.file : read, readText, write;

import sparkles.paged;
import sparkles.syntax.md.model : extractMarkdown;
import sparkles.syntax.ts.registry : GrammarRegistry;

void main()
{
    auto registry = GrammarRegistry.fromEnvironment();
    auto document = extractMarkdown(registry, readText("README.md"));

    PageFonts fonts = {
        regular: FontFile(cast(const(ubyte)[]) read("NotoSans.ttf")),
        mono: FontFile(cast(const(ubyte)[]) read("DejaVuSansMono.ttf")),
    };
    const made = exportPdf(document, fonts, letterPage());
    if (made.hasValue)
        write("readme.pdf", made.value.file);
}
```

## Choosing fonts

Only `regular` is needed. A bold or italic with no file of its own is taken from the
regular file's axes when it is variable. `fallbacks` hold what those lack: a script, or
emoji (`emoji: true`). `icons` is a Nerd Font for the marks of callouts and task lists. The library never searches the system, so the same call gives
the same file everywhere.

## Coloring code

`PageOptions.highlight` is asked for the colored parts of each code block, given its
language and text. Without it code is one color.

## What was left out

`Exported.report` counts what a page could not show: images (their description is set
instead), raw HTML, and characters no font could show. The
[specification](../../specs/paged/SPEC.md#_4-not-supported) lists the limits.

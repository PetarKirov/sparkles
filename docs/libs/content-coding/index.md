# `sparkles:content-coding`

Decompresses `gzip`, brotli (`br`) and Zstandard (`zstd`), the codings of HTTP
bodies, for data that nobody trusts. A few hundred bytes can expand to
gigabytes, so a decoder writes only into the room that you give it, and uses at
most 9 MiB for `gzip` and `zstd` and 17 MiB for `br`, whatever the data
declares. It is `@safe nothrow @nogc`.

The [HTTP client](../http/how-to/make-requests.md#decode-compressed-bodies) takes
it as it is. Use it alone for data from elsewhere:

```d
#!/usr/bin/env dub
/+ dub.sdl:
    name "gunzip_in_steps"
    dependency "sparkles:content-coding" path="../../.."
    buildType "checked" {
        buildOptions "optimize" "inline" "debugInfo"
    }
+/

import std.stdio : writeln;
import std.zlib : Compress, HeaderFormat;

import sparkles.content_coding;

void main()
{
    auto coder = new Compress(HeaderFormat.gzip);
    auto input = cast(const(ubyte)[]) (coder.compress("one small step, one small step") ~ coder.flush);

    Decoder decoder;
    assert(decoder.open(Coding.gzip) == DecodeError.none);
    ubyte[12] room; // small, to show the steps
    for (;;)
    {
        const step = decoder.decode(input, room[]);
        if (step.error != DecodeError.none)
            return writeln(step.error.describe);
        writeln('"', cast(const(char)[]) room[0 .. step.produced], '"');
        input = input[step.consumed .. $];
        if (input.length == 0 && step.needsInput)
            return writeln(step.isAtEnd ? "complete" : "cut off");
    }
}
```

```ansi
"one small st"
"ep, one smal"
"l step"
complete
```

- **Decide how much is enough.** The package does not limit the decoded size. Add
  up `produced`, and stop when it is more than you want.
- **Look at `isAtEnd` when the input is over.** Without it the data was cut off.
- **Members and frames that follow each other count as one**, as the formats of
  `gzip` and `zstd` say. Anything else behind the end is the error `trailing`.

## Which libraries it links

`gzip` uses the zlib that is part of Phobos. The configuration `library`, the
default, adds libbrotlidec and libzstd. `gzip-only` links neither, and its
`availableCodings` says so:

```sdl
dependency "sparkles:content-coding" version="*"
subConfiguration "sparkles:content-coding" "gzip-only"
```

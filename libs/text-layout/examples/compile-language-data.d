#!/usr/bin/env dub
/+ dub.sdl:
    name "compile_language_data"
    dependency "sparkles:text-layout" path="../../.."
    targetPath "build"
    dflags "-preview=in" "-preview=dip1000"

    buildType "checked" {
        buildOptions "optimize" "inline" "debugInfo"
    }
+/
/**
Compiles the language data `sparkles:text-layout` reads, ahead of time:

---
compile-language-data.d patterns en-us.hyp hyph-en-us.tex --license "stated in hyph-en-us.tex"
compile-language-data.d words sea.wrd thaidict.txt laodict.txt --name icu-78.3 --license Unicode-3.0
compile-language-data.d    # a demonstration on data of its own
---

`patterns` takes one TeX pattern file of the hyph-utf8 project and writes
`HYP1`; `words` takes word lists, a word a line, and writes one `WRD1` that
holds them all. The licence is recorded in the output, not checked.
*/
module compile_language_data;

import std.algorithm : map;
import std.array : join;
import std.exception : enforce;
import std.file : readText, write;
import std.getopt : getopt;
import std.stdio : stderr, writefln, writeln;

import sparkles.text_layout;
import sparkles.text_layout.language_compiler;

int main(string[] args)
{
    string license, name, language;
    try
    {
        getopt(args, "license", &license, "name", &name, "language", &language);
        if (args.length == 1)
            return demonstrate();
        enforce(args.length >= 4, "usage: (patterns OUT IN.tex | words OUT IN.txt… --name NAME) --license LICENCE");
        enforce(license.length, "--license says what the sources are used under");
        auto engine = new TextEngine;
        switch (args[1])
        {
        case "patterns":
            enforce(args.length == 4, "one pattern file at a time");
            const bytes = compileHyphenation(parseTexPatterns(readText(args[3]), license, language));
            const id = engine.openHyphenation(bytes).value; // it reads back
            write(args[2], bytes);
            writefln!"%s: %s, %s bytes, sha256 %s"(args[2], engine.hyphenation(id).language, bytes.length,
                engine.hyphenation(id).contentHash);
            return 0;
        case "words":
            enforce(name.length, "--name says which list this is, and its version");
            const words = args[3 .. $].map!(path => parseWordLines(readText(path))).join;
            const bytes = compileWordList(words, WordListSource(name, license));
            const list = &engine.wordList(engine.openWordList(bytes).value);
            write(args[2], bytes);
            writefln!"%s: %s words read, %s edges, %s bytes, sha256 %s"(args[2], words.length, list.edgeCount,
                bytes.length, list.contentHash);
            return 0;
        default:
            throw new Exception("neither patterns nor words: " ~ args[1]);
        }
    }
    catch (Exception e)
    {
        stderr.writeln("compile-language-data: ", e.msg);
        return 1;
    }
}

/// Sets two lines with a hyphen and with a break between Thai words.
int demonstrate()
{
    const patterns = compileHyphenation(PatternSource(["1ph", "1a1t"], ["ta-ble"], "x-demo", "CC0-1.0"));
    const words = compileWordList(["ภาษา", "ไทย"], WordListSource("demo", "CC0-1.0"));
    auto engine = new TextEngine;
    const font = Font(FontStack(engine.fixedFace(500).value), 16); // 8 px a scalar
    const options = PrepareOptions(hyphenation: engine.openHyphenation(patterns).value,
        words: engine.openWordList(words).value);
    Prepared p;
    foreach (text; ["hyphenation", "ภาษาไทย"])
    {
        prepare(*engine, p, text, font, options).value;
        walkLines!((in LineRange l) { writeln(lineText(p, l), l.hyphenated ? "-" : ""); })(p, 50);
    }
    return 0;
}

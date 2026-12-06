/**
Whether a function body parses: the parse check of the build graph's
interface cutoff (build-graph SPEC BGK10).

A dependant's compile parses every body of every module it imports, even the
bodies it never analyses, and a body that no longer parses fails it, or makes
it warn. So the graph may mask a body only while DMD's parser takes it
without a diagnostic. This package carries planning's DMD parser (D56), so
the check lives here, beside the layout lint.
*/
module sparkles.unittest_layout.body_parse;

// Not `imported!`: see sparkles.d_source.bodies.
import dmd.errorsink : ErrorSink;
import sparkles.d_source.bodies : BodyKind;

/**
Whether `text`, a function body from its first token to its last (`{ … }`,
or `=> …;`), parses with DMD's parser without an error, a warning, a
deprecation or a message.

The parser's settings are the strictest it has, whatever a compile passes:
`-preview=in` (which rejects `in ref` and `in scope`), `-transition=in`
(which reports each `in` parameter) and the latest edition (which rejects
`alias x y;` and `body`). A body that parses so parses without a diagnostic
under any of them.
*/
bool bodyParses(const(char)[] text, BodyKind kind) @safe
{
    import sparkles.d_source.dmd_globals : withDmdGlobals;

    bool parses;
    // DMD's parser is not `@safe`; it reads only `text`'s copy.
    (() @trusted => withDmdGlobals(() { parses = parseBody(text); }))();
    return parses;
}

///
@("unittest_layout.bodyParses.basic")
@safe unittest
{
    assert(bodyParses("{ return x + 1; }", BodyKind.block));
    assert(bodyParses("=> x + 1;", BodyKind.shortened));
    assert(bodyParses("{ auto f = (a, b) => a + b; foreach (i; 0 .. 3) { } }", BodyKind.block));
    // A syntax error, and a deprecated form.
    assert(!bodyParses("{ int x = ; }", BodyKind.block));
    assert(!bodyParses("{ goto done; done: ) }", BodyKind.block));
    assert(!bodyParses("{ if (x) ; else ) }", BodyKind.block));
    assert(!bodyParses("=> (a) => { return a; };", BodyKind.shortened));
    // What only some settings reject: `in ref` under `-preview=in`, an `in`
    // parameter under `-transition=in`, `alias x y;` in the 2024 edition.
    assert(!bodyParses("{ void h(in ref int y) { } }", BodyKind.block));
    assert(!bodyParses("{ void h(in int y) { } }", BodyKind.block));
    assert(!bodyParses("{ alias int I; }", BodyKind.block));
}

private bool parseBody(const(char)[] text) @system
{
    import dmd.astcodegen : ASTCodegen;
    import dmd.astenums : Edition;
    import dmd.common.charactertables : IdentifierCharLookup, IdentifierTable;
    import dmd.lexer : CompileEnv;
    import dmd.dmodule : Module;
    import dmd.globals : global;
    import dmd.identifier : Identifier;
    import dmd.location : Loc;
    import dmd.parse : Parser;
    import dmd.tokens : TOK;
    import sparkles.unittest_layout.lint : ensureFrontend;

    ensureFrontend();
    // Nothing holds a location past the call (see the layout lint).
    Loc._init();
    // A function of its own, as the parser reads any function's body; the
    // lexer stops at the 0 byte.
    enum head = "void __body()\n";
    auto buf = new char[](head.length + text.length + 2);
    buf[0 .. head.length] = head;
    buf[head.length .. $ - 2] = text[];
    buf[$ - 2 .. $] = "\n\0";
    auto m = new Module("__body.d", Identifier.idPool("__body"), 0, 0);
    m.edition = Edition.max;
    CompileEnv strictest;
    strictest.previewIn = true;
    strictest.transitionIn = true;
    strictest.versionNumber = 1;
    strictest.vendor = "DLF";
    // The tables the parser takes by default, as the build graph's lexer does.
    strictest.cCharLookupTable = IdentifierCharLookup.forTable(IdentifierTable.LR);
    strictest.dCharLookupTable = IdentifierCharLookup.forTable(IdentifierTable.LR);
    scope sink = new BodyParseSink;
    scope parser = new Parser!ASTCodegen(m, buf[0 .. $ - 1], false, sink, &strictest, false);
    // The statement the parser makes of a broken one asserts that an error was
    // counted there, where `sink` counts none.
    const gagged = global.gaggedErrors;
    ++global.gaggedErrors;
    scope (exit)
        global.gaggedErrors = gagged;
    parser.nextToken();
    auto members = parser.parseModule();
    return sink.count == 0 && parser.token.value == TOK.endOfFile && members !is null && members.length == 1;
}

// Counts what the parser reports, any kind.
private final class BodyParseSink : ErrorSink
{
    import core.stdc.stdarg : va_list;
    import dmd.location : Loc;

    size_t count;

nothrow:
extern (C++):
override:
    void verror(Loc loc, const(char)* format, va_list ap) { ++count; }
    void verrorSupplemental(Loc loc, const(char)* format, va_list ap) { }
    void vwarning(Loc loc, const(char)* format, va_list ap) { ++count; }
    void vwarningSupplemental(Loc loc, const(char)* format, va_list ap) { }
    void vmessage(Loc loc, const(char)* format, va_list ap) { ++count; }
    void vdeprecation(Loc loc, const(char)* format, va_list ap) { ++count; }
    void vdeprecationSupplemental(Loc loc, const(char)* format, va_list ap) { }
}

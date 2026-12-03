module sparkles.dql.parser;

import core.lifetime : move;
import std.algorithm.comparison : among;
import std.regex : regex;
import std.string : strip;
import std.sumtype : SumType, get, match;

import sparkles.base.expected : Expected, err, ok;
import sparkles.base.buffer : UniqueBuffer;
import sparkles.base.text.float_conv : readDecimalFloat;
import sparkles.base.text.readers : readQuotedString;
import sparkles.base.text.span : TextSpan;
import sparkles.dql.ast;
import sparkles.dql.engine : DqlEngine, DqlParseError;
import sparkles.dql.schema : dqlUnitsFor, isDqlCategory, isDqlPath;
version (DqlNoFuzzy) {}
else
{
    import sparkles.fuzzy.common : PathFlavor;
    import sparkles.fuzzy.glob : compileGlob, GlobProgram;
    import sparkles.fuzzy.query : parseQuery;
}

@safe:

/// Token kinds produced by DQL lexer.
enum DqlTokenKind : ubyte
{
    eof,
    identifier,
    stringLiteral,
    numberLiteral,
    boolLiteral,
    nullLiteral,
    opEq,         // ==
    opNeq,        // !=
    opLt,         // <
    opLte,        // <=
    opGt,         // >
    opGte,        // >=
    kwAnd,        // &&
    kwOr,         // || or ,
    kwNot,        // ! or -
    lParen,       // (
    rParen,       // )
    comma,        // ,
    fnRegexMatch, // regexMatch
    fnGlobMatch,  // globMatch
    fnFuzzyMatch, // fuzzyMatch
}

/// Operator syntax accepted by `DqlLexer` / `parseDql`.
enum DqlSyntaxMode : ubyte
{
    /// Standard D-native operators: `&&`, `||`, `==` (SPEC §1).
    standard,
    /// Also accepts single-character `&`, `|`, `=` shorthands.
    shorthand,
}

/// Token with byte span and typed payload.
struct DqlToken
{
    DqlTokenKind kind;
    TextSpan text;
    double numberValue = 0.0;
    bool boolValue = false;
    TextSpan span;
    DqlValue number;
    /// Optional unit suffix attached to a `numberLiteral` (empty when unsuffixed).
    TextSpan unit;
}

/// Tokenizer for DQL expressions.
struct DqlLexer
{
    const(char)[] source;
    size_t cursor;
    UniqueBuffer!(char, 64) unescapeBuffer;
    DqlSyntaxMode mode = DqlSyntaxMode.standard;

    @safe:

    bool empty() const pure nothrow @nogc => cursor >= source.length;

    void skipWs() pure nothrow @nogc
    {
        while (cursor < source.length && source[cursor].among!(' ', '\t', '\r', '\n'))
            cursor++;
    }

    Expected!(DqlToken, DqlParseError) nextToken(ref DqlEngine engine)
    {
        skipWs();
        if (empty)
            return ok!DqlParseError(DqlToken(DqlTokenKind.eof, engine.intern(""), 0, false, TextSpan.of(cast(uint) cursor, cast(uint) cursor)));

        const size_t start = cursor;
        const char c = source[cursor];

        // 1. Quoted string literals
        if (c == '"' || c == '\'' || c == '`')
        {
            unescapeBuffer.length = 0;
            const size_t beforeLen = source.length - cursor;
            auto rest = source[cursor .. $];
            auto readRes = readQuotedString(rest, unescapeBuffer);
            if (!readRes.hasValue)
            {
                return err!DqlToken(DqlParseError(
                    "unterminated or invalid string literal",
                    start,
                    cursor + 1 - start
                ));
            }
            const size_t consumed = beforeLen - rest.length;
            cursor += consumed;
            auto interned = engine.intern(unescapeBuffer[]);
            return ok!DqlParseError(DqlToken(
                DqlTokenKind.stringLiteral,
                interned,
                0,
                false,
                TextSpan.of(cast(uint) start, cast(uint) cursor)
            ));
        }

        // 2. Operators & punctuation
        if (cursor + 1 < source.length)
        {
            const s2 = source[cursor .. cursor + 2];
            if (s2 == "==") { cursor += 2; return ok!DqlParseError(DqlToken(DqlTokenKind.opEq, engine.intern("=="), 0, false, TextSpan.of(cast(uint) start, cast(uint) cursor))); }
            if (s2 == "!=") { cursor += 2; return ok!DqlParseError(DqlToken(DqlTokenKind.opNeq, engine.intern("!="), 0, false, TextSpan.of(cast(uint) start, cast(uint) cursor))); }
            if (s2 == "<=") { cursor += 2; return ok!DqlParseError(DqlToken(DqlTokenKind.opLte, engine.intern("<="), 0, false, TextSpan.of(cast(uint) start, cast(uint) cursor))); }
            if (s2 == ">=") { cursor += 2; return ok!DqlParseError(DqlToken(DqlTokenKind.opGte, engine.intern(">="), 0, false, TextSpan.of(cast(uint) start, cast(uint) cursor))); }
            if (s2 == "&&") { cursor += 2; return ok!DqlParseError(DqlToken(DqlTokenKind.kwAnd, engine.intern("&&"), 0, false, TextSpan.of(cast(uint) start, cast(uint) cursor))); }
            if (s2 == "||") { cursor += 2; return ok!DqlParseError(DqlToken(DqlTokenKind.kwOr, engine.intern("||"), 0, false, TextSpan.of(cast(uint) start, cast(uint) cursor))); }
        }

        if (c == '<') { cursor++; return ok!DqlParseError(DqlToken(DqlTokenKind.opLt, engine.intern("<"), 0, false, TextSpan.of(cast(uint) start, cast(uint) cursor))); }
        if (c == '>') { cursor++; return ok!DqlParseError(DqlToken(DqlTokenKind.opGt, engine.intern(">"), 0, false, TextSpan.of(cast(uint) start, cast(uint) cursor))); }
        if (c == '!') { cursor++; return ok!DqlParseError(DqlToken(DqlTokenKind.kwNot, engine.intern("!"), 0, false, TextSpan.of(cast(uint) start, cast(uint) cursor))); }
        if (c == ',') { cursor++; return ok!DqlParseError(DqlToken(DqlTokenKind.kwOr, engine.intern(","), 0, false, TextSpan.of(cast(uint) start, cast(uint) cursor))); }
        if (c == '(') { cursor++; return ok!DqlParseError(DqlToken(DqlTokenKind.lParen, engine.intern("("), 0, false, TextSpan.of(cast(uint) start, cast(uint) cursor))); }
        if (c == ')') { cursor++; return ok!DqlParseError(DqlToken(DqlTokenKind.rParen, engine.intern(")"), 0, false, TextSpan.of(cast(uint) start, cast(uint) cursor))); }
        if (mode == DqlSyntaxMode.shorthand)
        {
            if (c == '&') { cursor++; return ok!DqlParseError(DqlToken(DqlTokenKind.kwAnd, engine.intern("&"), 0, false, TextSpan.of(cast(uint) start, cast(uint) cursor))); }
            if (c == '|') { cursor++; return ok!DqlParseError(DqlToken(DqlTokenKind.kwOr, engine.intern("|"), 0, false, TextSpan.of(cast(uint) start, cast(uint) cursor))); }
            if (c == '=') { cursor++; return ok!DqlParseError(DqlToken(DqlTokenKind.opEq, engine.intern("="), 0, false, TextSpan.of(cast(uint) start, cast(uint) cursor))); }
        }

        // 3. Numbers
        if ((c >= '0' && c <= '9')
            || (c == '-' && cursor + 1 < source.length
                && source[cursor + 1] >= '0' && source[cursor + 1] <= '9'))
            return numberToken(engine);

        if (c == '-') { cursor++; return ok!DqlParseError(DqlToken(DqlTokenKind.kwNot, engine.intern("!"), 0, false, TextSpan.of(cast(uint) start, cast(uint) cursor))); }

        // 4. Identifiers, keywords, booleans, function names
        size_t idEnd = cursor;
        while (idEnd < source.length)
        {
            const ch = source[idEnd];
            // A quoted path segment (`["my.tool"]`, SPEC §2.1) stays inside
            // the path's token, whatever bytes its string holds.
            if (ch == '[' && idEnd + 1 < source.length && source[idEnd + 1] == '"')
            {
                size_t close = idEnd + 2;
                while (close < source.length && source[close] != '"')
                    close += source[close] == '\\' ? 2 : 1;
                if (close >= source.length)
                    return err!DqlToken(DqlParseError("unterminated quoted path segment",
                        idEnd, source.length - idEnd));
                idEnd = close + 1;
                continue;
            }
            if (ch == ' ' || ch == '\t' || ch == '\r' || ch == '\n' ||
                ch == '(' || ch == ')' || ch == ',' || ch == '=' || ch == '!' ||
                ch == '<' || ch == '>' || ch == '&' || ch == '|' || ch == '"' ||
                ch == '\'' || ch == '`')
                break;
            idEnd++;
        }

        const idSlice = source[cursor .. idEnd];
        cursor = idEnd;

        if (idSlice == "true")
            return ok!DqlParseError(DqlToken(DqlTokenKind.boolLiteral, engine.intern("true"), 1.0, true, TextSpan.of(cast(uint) start, cast(uint) cursor)));
        if (idSlice == "false")
            return ok!DqlParseError(DqlToken(DqlTokenKind.boolLiteral, engine.intern("false"), 0.0, false, TextSpan.of(cast(uint) start, cast(uint) cursor)));
        if (idSlice == "null")
            return ok!DqlParseError(DqlToken(DqlTokenKind.nullLiteral, engine.intern("null"), 0, false, TextSpan.of(cast(uint) start, cast(uint) cursor)));
        if (idSlice == "regexMatch")
            return ok!DqlParseError(DqlToken(DqlTokenKind.fnRegexMatch, engine.intern("regexMatch"), 0, false, TextSpan.of(cast(uint) start, cast(uint) cursor)));
        if (idSlice == "globMatch")
            return ok!DqlParseError(DqlToken(DqlTokenKind.fnGlobMatch, engine.intern("globMatch"), 0, false, TextSpan.of(cast(uint) start, cast(uint) cursor)));
        if (idSlice == "fuzzyMatch")
            return ok!DqlParseError(DqlToken(DqlTokenKind.fnFuzzyMatch, engine.intern("fuzzyMatch"), 0, false, TextSpan.of(cast(uint) start, cast(uint) cursor)));

        return ok!DqlParseError(DqlToken(
            DqlTokenKind.identifier,
            engine.intern(idSlice),
            0,
            false,
            TextSpan.of(cast(uint) start, cast(uint) cursor)
        ));
    }

    private Expected!(DqlToken, DqlParseError) numberToken(ref DqlEngine engine)
    {
        const start = cursor;
        const negative = source[cursor] == '-';
        if (negative)
            cursor++;

        ubyte radix = 10;
        bool based;
        if (cursor + 1 < source.length && source[cursor] == '0')
        {
            switch (source[cursor + 1])
            {
                case 'x': case 'X': radix = 16; based = true; break;
                case 'b': case 'B': radix = 2; based = true; break;
                case 'o': case 'O': radix = 8; based = true; break;
                default: break;
            }
            if (based)
                cursor += 2;
        }

        ulong magnitude;
        bool anyDigit;
        bool previousUnderscore;
        bool floating;
        unescapeBuffer.length = 0;
        if (negative)
            unescapeBuffer ~= '-';

        while (cursor < source.length)
        {
            const ch = source[cursor];
            if (ch == '_')
            {
                if (!anyDigit || previousUnderscore)
                    return numberError(start, "invalid numeric separator");
                previousUnderscore = true;
                cursor++;
                continue;
            }

            uint digit;
            if (ch >= '0' && ch <= '9')
                digit = ch - '0';
            else if (ch >= 'a' && ch <= 'f')
                digit = ch - 'a' + 10;
            else if (ch >= 'A' && ch <= 'F')
                digit = ch - 'A' + 10;
            else
                digit = uint.max;

            if (digit < radix)
            {
                anyDigit = true;
                previousUnderscore = false;
                unescapeBuffer ~= ch;
                if (magnitude > (ulong.max - digit) / radix)
                    return numberError(start, "integer literal overflow");
                magnitude = magnitude * radix + digit;
                cursor++;
                continue;
            }

            if (!based && (ch == '.' || ((ch == 'e' || ch == 'E')
                && cursor + 1 < source.length
                && ((source[cursor + 1] >= '0' && source[cursor + 1] <= '9')
                    || source[cursor + 1] == '+' || source[cursor + 1] == '-'))))
            {
                floating = true;
                break;
            }
            break;
        }

        if (!anyDigit || previousUnderscore)
            return numberError(start, "invalid numeric literal");

        if (floating)
        {
            while (cursor < source.length)
            {
                const ch = source[cursor];
                if ((ch >= '0' && ch <= '9') || ch == '.' || ch == 'e'
                    || ch == 'E' || ch == '+' || ch == '-')
                {
                    // Stop before an exponent marker only if it actually begins
                    // a unit suffix (e.g. `1.5GiB` stops at `G`; `1.5e2` keeps `e`).
                    if ((ch == 'e' || ch == 'E') && !(cursor + 1 < source.length
                        && ((source[cursor + 1] >= '0' && source[cursor + 1] <= '9')
                            || source[cursor + 1] == '+' || source[cursor + 1] == '-')))
                        break;
                    unescapeBuffer ~= ch;
                    cursor++;
                    continue;
                }
                if (ch == '_')
                {
                    cursor++;
                    continue;
                }
                break;
            }
            auto rest = cast(const(char)[]) unescapeBuffer[];
            auto parsed = readDecimalFloat(rest);
            if (parsed.hasError || rest.length)
                return numberError(start, "invalid floating-point literal");
            const unitSpan = scanUnitSuffix(engine);
            return makeNumberToken(engine, start, DqlValue(parsed.value), unitSpan);
        }

        const unitSpan = based ? TextSpan.init : scanUnitSuffix(engine);

        if (negative)
        {
            enum limit = cast(ulong) long.max + 1;
            if (magnitude > limit)
                return numberError(start, "signed integer literal overflow");
            const value = magnitude == limit ? long.min : -cast(long) magnitude;
            return makeNumberToken(engine, start, DqlValue(value), unitSpan);
        }
        if (magnitude <= long.max)
            return makeNumberToken(engine, start, DqlValue(cast(long) magnitude), unitSpan);
        return makeNumberToken(engine, start, DqlValue(magnitude), unitSpan);
    }

    private TextSpan scanUnitSuffix(ref DqlEngine engine)
    {
        if (cursor >= source.length)
            return TextSpan.init;
        const c0 = source[cursor];
        if (!((c0 >= 'a' && c0 <= 'z') || (c0 >= 'A' && c0 <= 'Z')))
            return TextSpan.init;
        const unitStart = cursor;
        while (cursor < source.length)
        {
            const ch = source[cursor];
            if ((ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z')
                || (ch >= '0' && ch <= '9') || ch == '_')
                cursor++;
            else
                break;
        }
        return engine.intern(source[unitStart .. cursor]);
    }

    private Expected!(DqlToken, DqlParseError) makeNumberToken(
        ref DqlEngine engine, size_t start, DqlValue value, TextSpan unit = TextSpan.init)
    {
        DqlToken token = DqlToken(
            DqlTokenKind.numberLiteral,
            engine.intern(source[start .. cursor]),
            0,
            false,
            TextSpan.of(cast(uint) start, cast(uint) cursor),
        );
        token.number = value;
        token.unit = unit;
        return ok!DqlParseError(token);
    }

    private Expected!(DqlToken, DqlParseError) numberError(
        size_t start, string message)
        => err!DqlToken(DqlParseError(message, start, cursor - start));
}

private struct PendingUnit
{
    uint nodeIndex;
    TextSpan unit;
    TextSpan span;
}

/// Recursive Pratt parser with binding-power operator precedence.
struct DqlParser
{
    DqlEngine* engine;
    DqlLexer lexer;
    DqlToken currentToken;
    DqlFilter filter;
    PendingUnit[] pendingUnits;

    @safe:

    this(ref DqlEngine eng, scope const(char)[] source,
        DqlSyntaxMode mode = DqlSyntaxMode.standard) @trusted
    {
        engine = &eng;
        lexer = DqlLexer(source, 0);
        lexer.mode = mode;
    }

    Expected!(DqlFilter, DqlParseError) parseFilter()
    {
        auto t = lexer.nextToken(*engine);
        if (!t.hasValue)
            return err!DqlFilter(t.error);
        currentToken = t.value;

        if (currentToken.kind == DqlTokenKind.eof)
            return ok!DqlParseError(DqlFilter.init);

        auto rootRes = parseExpression(0);
        if (!rootRes.hasValue)
            return err!DqlFilter(rootRes.error);

        if (currentToken.kind != DqlTokenKind.eof)
            return err!DqlFilter(DqlParseError("unexpected trailing token", currentToken.span.startOffset, currentToken.span.length));

        filter.rootIndex = rootRes.value;
        return ok!DqlParseError(filter);
    }

    Expected!(uint, DqlParseError) parseExpression(ubyte minBindingPower)
    {
        auto leftRes = parsePrefix();
        if (!leftRes.hasValue)
            return leftRes;

        uint leftIndex = leftRes.value;

        while (currentToken.kind != DqlTokenKind.eof)
        {
            // A token that is not an infix operator (a group's `)`) ends the
            // expression; its binding power of zero would otherwise pass
            // the check at the outermost level.
            const binding = infixBindingPower(currentToken.kind);
            if (binding[0] == 0 || binding[0] < minBindingPower)
                break;

            const opKind = currentToken.kind;
            const opSpan = currentToken.span;

            auto nextT = lexer.nextToken(*engine);
            if (!nextT.hasValue)
                return err!uint(nextT.error);
            currentToken = nextT.value;

            auto rightRes = parseExpression(binding[1]);
            if (!rightRes.hasValue)
                return rightRes;

            const uint rightIndex = rightRes.value;
            const nodeKind = (opKind == DqlTokenKind.kwAnd) ? DqlNodeKind.and_ : DqlNodeKind.or_;
            const span = TextSpan.of(filter.nodes[leftIndex].span.startOffset, filter.nodes[rightIndex].span.endOffset);

            uint nodeIdx = cast(uint) filter.nodes.length;
            filter.nodes ~= DqlAstNode(nodeKind, BinaryPayload(leftIndex, rightIndex), span);
            leftIndex = nodeIdx;
        }

        return ok!DqlParseError(leftIndex);
    }

    private Expected!(uint, DqlParseError) parsePrefix()
    {
        const token = currentToken;

        // Unary NOT: ! or -
        if (token.kind == DqlTokenKind.kwNot)
        {
            auto nextT = lexer.nextToken(*engine);
            if (!nextT.hasValue)
                return err!uint(nextT.error);
            currentToken = nextT.value;

            auto childRes = parseExpression(30); // Prefix binding power
            if (!childRes.hasValue)
                return childRes;

            const uint childIdx = childRes.value;
            const span = TextSpan.of(token.span.startOffset, filter.nodes[childIdx].span.endOffset);

            uint nodeIdx = cast(uint) filter.nodes.length;
            filter.nodes ~= DqlAstNode(DqlNodeKind.not_, UnaryPayload(childIdx), span);
            return ok!DqlParseError(nodeIdx);
        }

        // Grouping: (...)
        if (token.kind == DqlTokenKind.lParen)
        {
            auto nextT = lexer.nextToken(*engine);
            if (!nextT.hasValue)
                return err!uint(nextT.error);
            currentToken = nextT.value;

            auto innerRes = parseExpression(0);
            if (!innerRes.hasValue)
                return innerRes;

            if (currentToken.kind != DqlTokenKind.rParen)
                return err!uint(DqlParseError("expected ')'", currentToken.span.startOffset, currentToken.span.length));

            const endSpan = currentToken.span;
            auto nextT2 = lexer.nextToken(*engine);
            if (!nextT2.hasValue)
                return err!uint(nextT2.error);
            currentToken = nextT2.value;

            return innerRes;
        }

        // Functions: regexMatch(path, pattern), globMatch(path, pattern), fuzzyMatch(path, query)
        if (token.kind == DqlTokenKind.fnRegexMatch || token.kind == DqlTokenKind.fnGlobMatch || token.kind == DqlTokenKind.fnFuzzyMatch)
            return parseFunctionCall(token.kind, token.span);

        // Identifier or Comparison: path == val, or category token
        if (token.kind == DqlTokenKind.identifier)
        {
            auto nextT = lexer.nextToken(*engine);
            if (!nextT.hasValue)
                return err!uint(nextT.error);
            currentToken = nextT.value;

            // Check if comparison operator follows
            if (isComparisonOp(currentToken.kind))
            {
                const cmpToken = currentToken;
                const op = tokenToOp(cmpToken.kind);

                auto valT = lexer.nextToken(*engine);
                if (!valT.hasValue)
                    return err!uint(valT.error);
                currentToken = valT.value;

                filter.hasFineGrainedPredicates = true;
                const valToken = currentToken;

                auto advanceT = lexer.nextToken(*engine);
                if (!advanceT.hasValue)
                    return err!uint(advanceT.error);
                currentToken = advanceT.value;

                if (valToken.kind == DqlTokenKind.nullLiteral)
                {
                    const span = TextSpan.of(token.span.startOffset, valToken.span.endOffset);
                    uint nodeIdx = cast(uint) filter.nodes.length;
                    filter.nodes ~= DqlAstNode(DqlNodeKind.nullCheck, NullCheckPayload(token.text, op == DqlOp.eq), span);
                    return ok!DqlParseError(nodeIdx);
                }

                DqlValue dqlVal;
                if (valToken.kind == DqlTokenKind.numberLiteral)
                    dqlVal = valToken.number;
                else if (valToken.kind == DqlTokenKind.boolLiteral)
                    dqlVal = DqlValue(valToken.boolValue);
                else if (valToken.kind == DqlTokenKind.stringLiteral || valToken.kind == DqlTokenKind.identifier)
                    dqlVal = DqlValue(valToken.text);
                else
                    return err!uint(DqlParseError("expected comparison target value", valToken.span.startOffset, valToken.span.length));

                const span = TextSpan.of(token.span.startOffset, valToken.span.endOffset);
                uint nodeIdx = cast(uint) filter.nodes.length;
                filter.nodes ~= DqlAstNode(DqlNodeKind.compare, ComparePayload(token.text, op, dqlVal), span);
                if (valToken.kind == DqlTokenKind.numberLiteral && valToken.unit.length > 0)
                    pendingUnits ~= PendingUnit(nodeIdx, valToken.unit, valToken.span);
                return ok!DqlParseError(nodeIdx);
            }

            // Bare identifier is an event category token
            uint nodeIdx = cast(uint) filter.nodes.length;
            filter.nodes ~= DqlAstNode(DqlNodeKind.category, CategoryPayload(token.text), token.span);
            return ok!DqlParseError(nodeIdx);
        }

        return err!uint(DqlParseError("unexpected token in filter expression", token.span.startOffset, token.span.length));
    }

    private Expected!(uint, DqlParseError) parseFunctionCall(DqlTokenKind fnKind, TextSpan fnSpan)
    {
        auto pT = lexer.nextToken(*engine);
        if (!pT.hasValue) return err!uint(pT.error);
        currentToken = pT.value;

        if (currentToken.kind != DqlTokenKind.lParen)
            return err!uint(DqlParseError("expected '(' after function name", currentToken.span.startOffset, currentToken.span.length));

        // Argument 1: path (identifier or string)
        auto pathT = lexer.nextToken(*engine);
        if (!pathT.hasValue) return err!uint(pathT.error);
        currentToken = pathT.value;

        if (currentToken.kind != DqlTokenKind.identifier && currentToken.kind != DqlTokenKind.stringLiteral)
            return err!uint(DqlParseError("expected path argument in function call", currentToken.span.startOffset, currentToken.span.length));

        const path = currentToken.text;

        // Comma
        auto commaT = lexer.nextToken(*engine);
        if (!commaT.hasValue) return err!uint(commaT.error);
        currentToken = commaT.value;

        if (currentToken.kind != DqlTokenKind.comma && currentToken.kind != DqlTokenKind.kwOr)
            return err!uint(DqlParseError("expected ',' in function argument list", currentToken.span.startOffset, currentToken.span.length));

        // Argument 2: pattern or query string
        auto patT = lexer.nextToken(*engine);
        if (!patT.hasValue) return err!uint(patT.error);
        currentToken = patT.value;

        if (currentToken.kind != DqlTokenKind.stringLiteral && currentToken.kind != DqlTokenKind.identifier)
            return err!uint(DqlParseError("expected pattern/query argument in function call", currentToken.span.startOffset, currentToken.span.length));

        const pattern = currentToken.text;

        // Closing paren
        auto closeT = lexer.nextToken(*engine);
        if (!closeT.hasValue) return err!uint(closeT.error);
        currentToken = closeT.value;

        if (currentToken.kind != DqlTokenKind.rParen)
            return err!uint(DqlParseError("expected ')' after function arguments", currentToken.span.startOffset, currentToken.span.length));

        const endSpan = currentToken.span;
        auto advanceT = lexer.nextToken(*engine);
        if (!advanceT.hasValue) return err!uint(advanceT.error);
        currentToken = advanceT.value;

        // Token advancement interns into the pool and may relocate it.
        const patSlice = engine.textOf(pattern);

        filter.hasFineGrainedPredicates = true;
        const span = TextSpan.of(fnSpan.startOffset, endSpan.endOffset);
        uint nodeIdx = cast(uint) filter.nodes.length;

        if (fnKind == DqlTokenKind.fnRegexMatch)
        {
            try
            {
                auto re = regex(patSlice);
                const uint rIdx = engine.registerRegex(RegexHolder(re));
                filter.nodes ~= DqlAstNode(DqlNodeKind.regex, RegexPayload(path, rIdx), span);
            }
            catch (Exception e)
            {
                return err!uint(DqlParseError("invalid regular expression: " ~ e.msg, fnSpan.startOffset, fnSpan.length));
            }
        }
        else if (fnKind == DqlTokenKind.fnGlobMatch)
        {
            version (DqlNoFuzzy)
            {
                return err!uint(DqlParseError("globMatch is disabled in this build (DqlNoFuzzy)", fnSpan.startOffset, fnSpan.length));
            }
            else
            {
                GlobProgram!() prog;
                auto compileRes = compileGlob(patSlice, PathFlavor.unix, false, prog,
                    engine.matcherWorkspace().textWorkspace());
                if (compileRes.hasError)
                    return err!uint(DqlParseError("invalid glob pattern: " ~ compileRes.error.context, fnSpan.startOffset, fnSpan.length));
                const uint gIdx = engine.registerGlob(prog);
                filter.nodes ~= DqlAstNode(DqlNodeKind.glob, GlobPayload(path, gIdx), span);
            }
        }
        else if (fnKind == DqlTokenKind.fnFuzzyMatch)
        {
            version (DqlNoFuzzy)
            {
                return err!uint(DqlParseError("fuzzyMatch is disabled in this build (DqlNoFuzzy)", fnSpan.startOffset, fnSpan.length));
            }
            else
            {
                auto qRes = parseQuery(patSlice,
                    engine.matcherWorkspace().textWorkspace());
                if (!qRes.hasValue)
                    return err!uint(DqlParseError("invalid fuzzy query", fnSpan.startOffset, fnSpan.length));
                const uint fIdx = engine.registerFuzzy(qRes.value);
                filter.nodes ~= DqlAstNode(DqlNodeKind.fuzzy, FuzzyPayload(path, fIdx), span);
            }
        }

        return ok!DqlParseError(nodeIdx);
    }

    private static ubyte[2] infixBindingPower(DqlTokenKind kind) pure nothrow @nogc
    {
        switch (kind)
        {
            case DqlTokenKind.kwOr:
                return [10, 11]; // Left-associative OR
            case DqlTokenKind.kwAnd:
                return [20, 21]; // Left-associative AND
            default:
                return [0, 0];
        }
    }

    private static bool isComparisonOp(DqlTokenKind kind) pure nothrow @nogc
    {
        return kind == DqlTokenKind.opEq || kind == DqlTokenKind.opNeq
            || kind == DqlTokenKind.opLt || kind == DqlTokenKind.opLte
            || kind == DqlTokenKind.opGt || kind == DqlTokenKind.opGte;
    }

    private static DqlOp tokenToOp(DqlTokenKind kind) pure nothrow @nogc
    {
        switch (kind)
        {
            case DqlTokenKind.opEq:  return DqlOp.eq;
            case DqlTokenKind.opNeq: return DqlOp.neq;
            case DqlTokenKind.opLt:  return DqlOp.lt;
            case DqlTokenKind.opLte: return DqlOp.lte;
            case DqlTokenKind.opGt:  return DqlOp.gt;
            case DqlTokenKind.opGte: return DqlOp.gte;
            default:                 return DqlOp.eq;
        }
    }
}

private ulong unitGcd(ulong a, ulong b) @safe pure nothrow @nogc
{
    while (b != 0)
    {
        const t = a % b;
        a = b;
        b = t;
    }
    return a == 0 ? 1 : a;
}

/// Applies an exact rational unit scale (`num / den`) to a parsed numeric literal.
private Expected!(DqlValue, string) applyUnitScale(in DqlValue raw, in DqlUnitDef unit) @safe pure nothrow @nogc
{
    if (unit.den == 0)
        return err!DqlValue("unit denominator must be non-zero");
    const g = unitGcd(unit.num, unit.den);
    const num = unit.num / g;
    const den = unit.den / g;

    return raw.match!((auto ref v) {
        alias V = typeof(v);
        static if (is(V == const(long)) || is(V == long))
        {
            const neg = v < 0;
            const ulong mag = neg ? (v == long.min ? cast(ulong) long.max + 1 : cast(ulong)(-v)) : cast(ulong) v;
            const g2 = unitGcd(mag, den);
            const mRed = mag / g2;
            const dRed = den / g2;
            if (dRed == 1)
            {
                if (num != 0 && mRed > ulong.max / num)
                    return err!DqlValue("scaled numeric literal overflow");
                const scaled = mRed * num;
                if (neg)
                {
                    enum limit = cast(ulong) long.max + 1;
                    if (scaled > limit)
                        return err!DqlValue("scaled signed literal overflow");
                    return ok!string(DqlValue(scaled == limit ? long.min : -cast(long) scaled));
                }
                return scaled <= long.max
                    ? ok!string(DqlValue(cast(long) scaled))
                    : ok!string(DqlValue(scaled));
            }
            return ok!string(DqlValue(cast(double) v * (cast(double) num / cast(double) den)));
        }
        else static if (is(V == const(ulong)) || is(V == ulong))
        {
            const g2 = unitGcd(v, den);
            const mRed = v / g2;
            const dRed = den / g2;
            if (dRed == 1)
            {
                if (num != 0 && mRed > ulong.max / num)
                    return err!DqlValue("scaled numeric literal overflow");
                return ok!string(DqlValue(mRed * num));
            }
            return ok!string(DqlValue(cast(double) v * (cast(double) num / cast(double) den)));
        }
        else static if (is(V == const(double)) || is(V == double))
        {
            return ok!string(DqlValue(v * (cast(double) num / cast(double) den)));
        }
        else
            return err!DqlValue("unit suffix requires a numeric literal");
    });
}

/// Parses a DQL filter expression using `engine`.
Expected!(DqlFilter, DqlParseError) parseDql(ref DqlEngine engine, scope const(char)[] expr,
    DqlSyntaxMode mode = DqlSyntaxMode.standard)
{
    const(char)[] s = expr.strip;
    if (s.length == 0)
        return ok!DqlParseError(DqlFilter.init);

    DqlParser parser = DqlParser(engine, s, mode);
    auto parsed = parser.parseFilter();
    if (parsed.hasError)
        return move(parsed);
    if (parser.pendingUnits.length > 0)
    {
        const pu = parser.pendingUnits[0];
        return err!DqlFilter(DqlParseError(
            "unit suffix \"" ~ engine.textOf(pu.unit).idup ~ "\" requires a DQL schema",
            pu.span.startOffset, pu.span.length));
    }
    return move(parsed);
}

/// Parses and validates an expression against a reflected schema, resolving any
/// unit suffixes against the target field's declared unit table.
Expected!(DqlFilter, DqlParseError) parseDql(Schema)(ref DqlEngine engine,
    scope const(char)[] expr, DqlSyntaxMode mode = DqlSyntaxMode.standard)
{
    const(char)[] s = expr.strip;
    if (s.length == 0)
        return ok!DqlParseError(DqlFilter.init);

    DqlParser parser = DqlParser(engine, s, mode);
    auto parsed = parser.parseFilter();
    if (parsed.hasError)
        return err!DqlFilter(parsed.error);

    foreach (ref const node; parsed.value.nodes)
    {
        bool valid = true;
        node.payload.match!(
            (in CategoryPayload value) {
                valid = isDqlCategory!Schema(engine.textOf(value.name));
            },
            (in ComparePayload value) {
                valid = isDqlPath!Schema(engine.textOf(value.path));
            },
            (in RegexPayload value) {
                valid = isDqlPath!Schema(engine.textOf(value.path));
            },
            (in GlobPayload value) {
                valid = isDqlPath!Schema(engine.textOf(value.path));
            },
            (in FuzzyPayload value) {
                valid = isDqlPath!Schema(engine.textOf(value.path));
            },
            (in NullCheckPayload value) {
                valid = isDqlPath!Schema(engine.textOf(value.path));
            },
            (_) {},
        );
        if (!valid)
            return err!DqlFilter(DqlParseError(
                "path or category is not present in the DQL schema",
                node.span.startOffset, node.span.length));
    }

    foreach (ref const pu; parser.pendingUnits)
    {
        auto cmp = parsed.value.nodes[pu.nodeIndex].payload.get!ComparePayload;
        const path = engine.textOf(cmp.path);
        const unitText = engine.textOf(pu.unit);
        const units = dqlUnitsFor!Schema(path);
        if (units.length == 0)
            return err!DqlFilter(DqlParseError(
                "unit \"" ~ unitText.idup ~ "\" is not valid for dimensionless field \"" ~ path.idup ~ "\"",
                pu.span.startOffset, pu.span.length));

        bool found;
        DqlUnitDef matched;
        foreach (ref const u; units)
        {
            if (u.symbol == unitText)
            {
                matched = u;
                found = true;
                break;
            }
        }
        if (!found)
            return err!DqlFilter(DqlParseError(
                "unknown unit \"" ~ unitText.idup ~ "\" for field \"" ~ path.idup ~ "\"",
                pu.span.startOffset, pu.span.length));

        auto scaled = applyUnitScale(cmp.target, matched);
        if (scaled.hasError)
            return err!DqlFilter(DqlParseError(scaled.error, pu.span.startOffset, pu.span.length));
        cmp.target = scaled.value;
        parsed.value.nodes[pu.nodeIndex].payload = cmp;
    }

    return move(parsed);
}

@("dql.parser: parse expressions, operators, and functions")
@safe
unittest
{
    DqlEngine engine;
    auto res1 = parseDql(engine, "!motion && !scroll");
    assert(!res1.hasError);
    assert(res1.value.nodes[res1.value.rootIndex].kind == DqlNodeKind.and_);

    auto res2 = parseDql(engine, "pointer.phase == pressed && pointer.button == left");
    assert(!res2.hasError);
    assert(res2.value.nodes[res2.value.rootIndex].kind == DqlNodeKind.and_);

    auto res3 = parseDql(engine, "pointer.logicalPosition.x > 400 || modifiers.ctrl == true");
    assert(!res3.hasError);
    assert(res3.value.nodes[res3.value.rootIndex].kind == DqlNodeKind.or_);

    auto res4 = parseDql(engine, "regexMatch(text.text, `^[0-9]+$`)");
    assert(!res4.hasError);
    assert(res4.value.nodes[res4.value.rootIndex].kind == DqlNodeKind.regex);

    version (DqlNoFuzzy)
    {
        assert(parseDql(engine, "globMatch(path, `*.png`)").hasError);
        assert(parseDql(engine, "fuzzyMatch(title, `wsi echo`)").hasError);
    }
    else
    {
        auto res5 = parseDql(engine, "globMatch(path, `*.png`)");
        assert(!res5.hasError);
        assert(res5.value.nodes[res5.value.rootIndex].kind == DqlNodeKind.glob);

        auto res6 = parseDql(engine, "fuzzyMatch(title, `wsi echo`)");
        assert(!res6.hasError);
        assert(res6.value.nodes[res6.value.rootIndex].kind == DqlNodeKind.fuzzy);
    }

    auto res7 = parseDql(engine, "text.text != null");
    assert(!res7.hasError);
    assert(res7.value.nodes[res7.value.rootIndex].kind == DqlNodeKind.nullCheck);

    // Test commas inside quoted regex / glob
    auto res8 = parseDql(engine, `regexMatch(text.text, "^[a,b]+$")`);
    assert(!res8.hasError);
}

@("dql.parser: a quoted path segment stays inside its path token")
@safe
unittest
{
    DqlEngine engine;
    auto quoted = parseDql(engine, `["dflags.ldc"] == null && a["x (y) == z"].b != 1`);
    assert(!quoted.hasError);
    const left = quoted.value.nodes[0].payload.get!NullCheckPayload;
    assert(engine.textOf(left.path) == `["dflags.ldc"]`);
    const right = quoted.value.nodes[1].payload.get!ComparePayload;
    assert(engine.textOf(right.path) == `a["x (y) == z"].b`);

    version (DqlNoFuzzy) {} else
    {
        auto escaped = parseDql(engine, `globMatch(a["q\"]"], "*")`);
        assert(!escaped.hasError);
        assert(engine.textOf(escaped.value.nodes[0].payload.get!GlobPayload.path) == `a["q\"]"]`);
    }

    assert(parseDql(engine, `a["open == 1`).hasError);
}

@("dql.parser: a group's closing parenthesis ends its expression")
@safe
unittest
{
    DqlEngine engine;
    auto grouped = parseDql(engine, "(a || b) && c");
    assert(!grouped.hasError);
    assert(grouped.value.nodes[grouped.value.rootIndex].kind == DqlNodeKind.and_);

    auto negated = parseDql(engine, "!(a != null || b == c)");
    assert(!negated.hasError);
    assert(negated.value.nodes[negated.value.rootIndex].kind == DqlNodeKind.not_);

    auto nested = parseDql(engine,
        "pointer && (pointer.phase == pressed || (pointer.button == left)) && x >= 1");
    assert(!nested.hasError);

    assert(parseDql(engine, "a)").hasError);
    assert(parseDql(engine, "(a").hasError);
}

version (DqlNoFuzzy) {} else
@("dql.parser: stored fuzzy query text survives later string pool growth")
@safe
unittest
{
    import sparkles.dql.eval : evalDql;
    import sparkles.dql.schema : DqlSchema;

    struct TitleEvent { string title; }
    alias Schema = DqlSchema!(SumType!TitleEvent);
    DqlEngine engine;
    auto first = parseDql!Schema(engine, "fuzzyMatch(title.title, `needle`)");
    assert(first.hasValue);

    char[4096] filler;
    filler[] = 'x';
    cast(void) engine.intern(filler[]);
    auto second = parseDql!Schema(engine, "fuzzyMatch(title.title, `second`)");
    assert(second.hasValue);
    foreach (_; 0 .. 16)
        cast(void) engine.intern(filler[]);

    assert(engine.fuzzyQueries[0].source == "needle");
    assert(engine.fuzzyQueries[1].source == "second");
    SumType!TitleEvent event = TitleEvent("needle");
    assert(evalDql!Schema(engine, first.value, event));
    event = TitleEvent("second");
    assert(evalDql!Schema(engine, second.value, event));
    assert(!evalDql!Schema(engine, first.value, event));
}

@("dql.parser: integer literals retain exact signedness and value")
@safe
unittest
{
    DqlEngine engine;

    void check(T)(string text, T expected)
    {
        auto parsed = parseDql(engine, "n == " ~ text);
        assert(parsed.hasValue, parsed.error.message);
        const cmp = parsed.value.nodes[parsed.value.rootIndex]
            .payload.get!ComparePayload;
        assert(cmp.target.match!((T value) => value == expected, _ => false));
    }

    check("42", 42L);
    check("9_007_199_254_740_993", 9_007_199_254_740_993L);
    check("0x20", 32L);
    check("0b1010", 10L);
    check("0o17", 15L);
    check("-9223372036854775808", long.min);
    check("18446744073709551615", ulong.max);

    auto realValue = parseDql(engine, "n == 1.25e2");
    assert(realValue.hasValue);
    const cmp = realValue.value.nodes[realValue.value.rootIndex]
        .payload.get!ComparePayload;
    assert(cmp.target.match!((double value) => value == 125.0, _ => false));

    assert(parseDql(engine, "n == 18446744073709551616").hasError);
    assert(parseDql(engine, "n == 1__0").hasError);
}

@("dql.parser: reflected schemas reject unknown paths and categories")
@safe
unittest
{
    import sparkles.dql.schema : DqlSchema;

    struct ClickEvent { int x; }
    alias Schema = DqlSchema!(SumType!ClickEvent);
    DqlEngine engine;
    assert(parseDql!Schema(engine, "click.x == 1").hasValue);
    assert(parseDql!Schema(engine, "click.typo == 1").hasError);
    assert(parseDql!Schema(engine, "missing").hasError);
}

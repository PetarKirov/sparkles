/// The framing of chunked bodies (section 2 of `docs/specs/http/http1.md`).
module sparkles.http.chunks;

import sparkles.http.errors : HttpLimit;
import sparkles.http.framing : Role;
import sparkles.http.syntax : isBlank, isDigit, isHexDigit, isTextByte;

@safe pure nothrow @nogc:

/// Reads the framing and leaves the data to the caller.
package struct ChunkReader
{
@safe pure nothrow @nogc:
    private enum At : ubyte
    {
        size, sizeBlank, extension, sizeFeed, data, dataReturn, dataFeed, last,
    }

    /// What the caller has to do.
    enum Step : ubyte
    {
        more,    /// give more input
        data,    /// take up to `left` bytes of data, and report them with `took`
        last,    /// the last chunk was read; trailers follow
        refused, /// `rule` says why, and `limit` if it was one
    }

    private At _at;
    private ubyte _digits;
    private uint _line;      // bytes of the current chunk line
    private ulong _overhead; // bytes of framing beyond what the data and the chunks allow
    private ulong _allowed;
    ulong left;              /// bytes of data until the end of the chunk
    HttpLimit limit;         ///
    string rule;             ///

    /// Reads framing from `input` and counts it in `used`.
    Step next(scope const(ubyte)[] input, ref size_t used, Role role, uint maxLine, uint maxOverhead)
    {
        Step refuse(string why, HttpLimit row = HttpLimit.none)
        {
            rule = why;
            limit = row;
            return Step.refused;
        }

        if (_at == At.data && left != 0)
            return used < input.length ? Step.data : Step.more;
        if (_at == At.data)
            _at = At.dataReturn;
        while (used < input.length)
        {
            const c = cast(char) input[used++];
            ++_overhead;
            if (_at <= At.sizeFeed && ++_line > maxLine)
                return refuse("a chunk line is too long", HttpLimit.chunkLine);
            final switch (_at)
            {
                case At.size:
                    if (isHexDigit(c))
                    {
                        if (++_digits > 16 || left > long.max >> 4)
                            return refuse("the size of a chunk is too large");
                        left = left << 4 | (isDigit(c) ? c - '0' : (c | 0x20) - 'a' + 10);
                        break;
                    }
                    if (_digits == 0)
                        return refuse("a chunk has no size");
                    _at = At.sizeBlank;
                    goto case;
                case At.sizeBlank:
                    if (c == ';')
                        _at = At.extension;
                    else if (c == '\r')
                    {
                        if (role == Role.server && _line != _digits + 1)
                            return refuse("a blank behind the size of a chunk");
                        _at = At.sizeFeed;
                    }
                    else if (!isBlank(c))
                        return refuse("the size of a chunk is not hexadecimal");
                    break;
                case At.extension:
                    if (c == '\r')
                        _at = At.sizeFeed;
                    else if (!isTextByte(c))
                        return refuse("a chunk extension has a control byte");
                    break;
                case At.sizeFeed:
                    if (c != '\n')
                        return refuse("a chunk line does not end with CRLF");
                    _allowed += 16;
                    if (_overhead > _allowed + maxOverhead)
                        return refuse("too much chunk framing for little data", HttpLimit.chunkOverhead);
                    _line = _digits = 0;
                    if (left == 0)
                    {
                        _at = At.last;
                        return Step.last;
                    }
                    _at = At.data;
                    return used < input.length ? Step.data : Step.more;
                case At.dataReturn:
                    if (c != '\r')
                        return refuse("the data of a chunk is longer than its size");
                    _at = At.dataFeed;
                    break;
                case At.dataFeed:
                    if (c != '\n')
                        return refuse("the data of a chunk does not end with CRLF");
                    _at = At.size;
                    break;
                case At.data:
                case At.last:
                    assert(false);
            }
        }
        return Step.more;
    }

    /// The caller took `n` bytes of data.
    void took(size_t n)
    in (_at == At.data && n <= left)
    {
        left -= n;
        _allowed += 2 * n;
    }
}

/// Dates in the form that HTTP writes them (RFC 9110 §5.6.7).
module sparkles.http.dates;

import sparkles.http.syntax : isDigit;

/**
Reads a date such as `Sun, 06 Nov 1994 08:49:37 GMT`, as seconds since 1970. The two
older forms, which nobody has sent for a long time, and everything else give `long.min`.
*/
long readHttpDate(scope const(char)[] text) @safe pure nothrow @nogc
{
    static immutable string[12] months = [
        "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
    ];
    static immutable string[7] weekdays = ["Thu", "Fri", "Sat", "Sun", "Mon", "Tue", "Wed"];
    enum shape = "www, 00 mmm 0000 00:00:00 GMT";

    if (text.length != shape.length)
        return long.min;
    foreach (i, c; shape)
        if (c == '0' ? !isDigit(text[i]) : c != 'w' && c != 'm' && c != text[i])
            return long.min;

    int number(size_t from, size_t length)
    {
        int value;
        foreach (c; text[from .. from + length])
            value = value * 10 + (c - '0');
        return value;
    }

    int month;
    foreach (i, name; months)
        if (text[8 .. 11] == name)
            month = cast(int) i + 1;
    const day = number(5, 2), year = number(12, 4);
    const hour = number(17, 2), minute = number(20, 2), second = number(23, 2);
    static immutable ubyte[12] lengths = [31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31];
    const isLeap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0);
    if (month == 0 || day == 0 || day > lengths[month - 1] + (month == 2 && isLeap)
        || hour > 23 || minute > 59 || second > 60)
        return long.min;

    // Days since 1970: years that begin in March, in eras of 400.
    const y = month <= 2 ? year - 1 : year;
    const era = (y >= 0 ? y : y - 399) / 400;
    const ofEra = y - era * 400;
    const ofYear = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1;
    const days = era * 146_097L + ofEra * 365 + ofEra / 4 - ofEra / 100 + ofYear - 719_468;
    if (text[0 .. 3] != weekdays[cast(size_t)((days % 7 + 7) % 7)])
        return long.min;
    return days * 86_400 + hour * 3600 + minute * 60 + second;
}

///
@("dates.readHttpDate")
@safe pure nothrow @nogc unittest
{
    assert(readHttpDate("Sun, 06 Nov 1994 08:49:37 GMT") == 784_111_777);
    assert(readHttpDate("Thu, 01 Jan 1970 00:00:00 GMT") == 0);
    assert(readHttpDate("Thu, 29 Feb 2024 23:59:59 GMT") == 1_709_251_199);
    assert(readHttpDate("Wed, 31 Dec 1969 23:59:59 GMT") == -1);
    static immutable string[9] wrong = [
        "", "Sun, 06 Nov 1994 08:49:37 UTC", "Mon, 06 Nov 1994 08:49:37 GMT", "Sun, 06 Nov 1994 24:49:37 GMT",
        "Sunday, 06-Nov-94 08:49:37 GMT", "Sun Nov  6 08:49:37 1994", "Sun, 00 Nov 1994 08:49:37 GMT",
        "Wed, 29 Feb 2023 00:00:00 GMT", "Sun, 06 Nov 1994 08:4x:37 GMT",
    ];
    foreach (text; wrong)
        assert(readHttpDate(text) == long.min, text);
}

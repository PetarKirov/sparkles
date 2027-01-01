/**
The time of the system's clock, which decides whether a certificate is valid.
*/
module sparkles.tls.clock;

// The `time` of druntime has 32 bits on Windows, and Microsoft's library has no
// function of that name.
version (Windows)
    private extern (C) long _time64(long*) @system nothrow @nogc;
else
    import core.stdc.time : time;

/// Seconds since 1970.
long secondsNow() @trusted nothrow @nogc
{
    version (Windows)
        return _time64(null);
    else
        return time(null);
}

@("tls.clock.isInThePresent")
@safe nothrow @nogc
unittest
{
    assert(secondsNow > 1_750_000_000);
}

/// One fiber tells another one to look again.
module sparkles.http.signal;

import sparkles.event_horizon.admission : Admission;
import sparkles.event_horizon.errors : IoResult;

/// At most one fiber waits. Telling it several times before it looks is telling it once.
package struct Signal
{
    private Admission _news = Admission(1, 1);
    private bool _isTold;

    @disable this(this);

    void tell() @safe nothrow @nogc
    {
        if (_isTold)
            return;
        _isTold = true;
        _news.release();
    }

    /// Parks until somebody tells, or the caller is interrupted, which is an error.
    IoResult!void wait(X)(ref X exec)
    {
        auto told = _news.acquire(exec);
        if (!told.hasError)
            _isTold = false;
        return told;
    }
}

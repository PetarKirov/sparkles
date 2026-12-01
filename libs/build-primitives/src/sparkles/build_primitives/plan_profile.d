/**
Where planning's time goes: named spans, summed per name, reported on
`stderr` when `SPARKLES_CI_PLAN_PROFILE` is set. Off, a span costs one
branch on a flag read once.
*/
module sparkles.build_primitives.plan_profile;

import core.time : Duration, MonoTime;

private __gshared bool enabled_;
private __gshared bool read_;
private __gshared Duration[string] totals_;
private __gshared size_t[string] counts_;
private __gshared string[] order_;

/// Whether spans are measured.
bool planProfiling() @trusted nothrow
{
    if (!read_)
    {
        import std.process : environment;

        try
            enabled_ = environment.get("SPARKLES_CI_PLAN_PROFILE", "").length > 0;
        catch (Exception)
            enabled_ = false;
        read_ = true;
    }
    return enabled_;
}

/// A span; its time is added to `name`'s total when it ends.
struct PlanSpan
{
    private string name;
    private MonoTime began;

    @disable this(this);

    ///
    this(string name) @safe nothrow
    {
        if (!planProfiling)
            return;
        this.name = name;
        began = MonoTime.currTime;
    }

    ~this() @safe nothrow
    {
        planSpanEnd(OpenSpan(name, began));
    }
}

/// Writes every span's total to `stderr`, in first-seen order, and clears them.
void reportPlanProfile() @trusted
{
    import std.stdio : stderr;

    if (!planProfiling)
        return;
    foreach (n; order_)
        stderr.writefln("plan-profile %-40s %10.1f ms  ×%s", n, totals_[n].total!"usecs" / 1000.0, counts_[n]);
    totals_ = null;
    counts_ = null;
    order_ = null;
}

/// A span begun, for code whose span cannot be a scope: no allocation, and
/// nothing recorded unless $(LREF planSpanEnd) ends it (an early return or a
/// throw records nothing).
struct OpenSpan
{
    private string name;
    private MonoTime began;
}

/// ditto
OpenSpan planSpanBegin(string name) @safe nothrow
    => planProfiling ? OpenSpan(name, MonoTime.currTime) : OpenSpan.init;

/// ditto
void planSpanEnd(const OpenSpan s) @trusted nothrow
{
    if (s.name is null)
        return;
    const d = MonoTime.currTime - s.began;
    if (auto t = s.name in totals_)
    {
        *t += d;
        ++counts_[s.name];
    }
    else
    {
        totals_[s.name] = d;
        counts_[s.name] = 1;
        order_ ~= s.name;
    }
}

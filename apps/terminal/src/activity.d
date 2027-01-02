/// Presentation policy for OSC 7501. The workspace owns acknowledgement,
/// leaving the program's records available for the Activity page.
module activity;

import std.conv : text;

import sparkles.terminal_view.program_status : BlockedKind, ProgramState, ProgramStatus,
    ProgramStatuses;
import sparkles.ui.components.dock : PaneId;

/// Disarm invisible formatting outside the grid. Input has passed UTF-8 validation.
string displayLine(scope const(char)[] input) @safe pure
{
    string result;
    foreach (dchar c; input)
        result ~= c == 0xad || c == 0x61c || (c >= 0x200b && c <= 0x200f)
            || (c >= 0x2028 && c <= 0x202e) || (c >= 0x2060 && c <= 0x206f)
            || c == 0xfeff ? '�' : c;
    return result;
}

///
@("activity.disarmDirectionOverrides")
@safe pure unittest
{
    assert(displayLine("hello\u202e\u2066") == "hello��");
}

/// The strongest unacknowledged mark in a pane or tab.
struct Indicator
{
    int rank;
    string label;
    ulong updated;
    string glyph;

    void consider(in ProgramStatus r, ulong acknowledged) @safe pure
    {
        const priority = priorityOf(r.state);
        if (!priority || priority < rank || (priority == rank && updated >= r.updated))
            return;
        if ((r.state == ProgramState.done || r.state == ProgramState.error)
            && r.updated <= acknowledged)
            return;
        rank = priority;
        updated = r.updated;
        final switch (r.state)
        {
            case ProgramState.idle: break;
            case ProgramState.working: label = "◐"; break;
            case ProgramState.done: label = "✓"; break;
            case ProgramState.error: label = "✗"; break;
            case ProgramState.blocked:
                label = r.kind == BlockedKind.permission ? "Approve?"
                    : r.kind == BlockedKind.auth ? "Auth" : "?";
                break;
        }
        glyph = r.state == ProgramState.blocked ? "?" : label;
        if (r.progress >= 0)
            label ~= text(" ", r.progress, "%");
    }

    string decorate(string title) const @safe pure => rank ? label ~ " " ~ title : title;
}

private int priorityOf(ProgramState state) @safe pure nothrow @nogc
{
    final switch (state)
    {
        case ProgramState.blocked: return 4;
        case ProgramState.error: return 3;
        case ProgramState.working: return 2;
        case ProgramState.done: return 1;
        case ProgramState.idle: return 0;
    }
}

///
@("activity.priorityAndAcknowledgement")
@safe pure unittest
{
    Indicator i;
    i.consider(ProgramStatus(ProgramState.error, updated: 3), 3);
    assert(i.decorate("pin") == "pin");
    i.consider(ProgramStatus(ProgramState.working, progress: 0, updated: 4), 3);
    assert(i.decorate("pin") == "◐ 0% pin" && i.glyph == "◐");
    i.consider(ProgramStatus(ProgramState.blocked, BlockedKind.auth, updated: 1), 3);
    i.consider(ProgramStatus(ProgramState.error, updated: 5), 3);
    assert(i.decorate("pin") == "Auth pin" && i.glyph == "?");
}

/// The states that interrupt the user when a task enters them.
struct AlertStates
{
    bool working, blocked, error, done;

    /// Those of `programStatus.notify`.
    enum AlertStates needingAttention = AlertStates(blocked: true, error: true, done: true);

    bool has(ProgramState state) const @safe pure nothrow @nogc
    {
        final switch (state)
        {
            case ProgramState.idle: return false;
            case ProgramState.working: return working;
            case ProgramState.blocked: return blocked;
            case ProgramState.error: return error;
            case ProgramState.done: return done;
        }
    }
}

/// Task ids are scoped to a single PTY. Titles and progress can change at
/// any time without changing which task a key or a tap names.
struct ActivityRow
{
    PaneId pane;
    string task;
    string label;
    ProgramState state;
}

/// Own the displayed strings beyond the PTY's next mutation. Rebuild only
/// the reporting pane and defer ordering the rows until a page needs them.
struct ActivityModel
{
    private ActivityRow[string][PaneId] panes;
    private ActivityRow[] ordered;
    private bool dirty;

    /// Return the highest priority transition in this batch to one of `alerts`, or idle.
    ProgramState update(PaneId id, in ProgramStatuses store,
        AlertStates alerts = AlertStates.needingAttention) @safe
    {
        const old = panes.get(id, null);
        ActivityRow[string] current;
        auto alert = ProgramState.idle;
        foreach (ref r; store.records)
        {
            Indicator mark;
            mark.consider(r, 0);
            const name = r.id.idup;
            string title = text("Pane ", id, " · ", mark.decorate(text(r.state)));
            const app = store.effectiveApp(r.id);
            if (app.length)
                title ~= " · " ~ app;
            if (name.length)
                title ~= " / " ~ name;
            if (r.title.length)
                title ~= " · " ~ displayLine(r.title);
            if (r.message.length)
                title ~= " · " ~ displayLine(r.message);
            current[name] = ActivityRow(id, name, title, r.state);
            if (alerts.has(r.state) && priorityOf(r.state) > priorityOf(alert)
                && old.get(name, ActivityRow.init).state != r.state)
                alert = r.state;
        }
        remove(id);
        if (current.length)
            panes[id] = current;
        return alert;
    }

    /// Drop every task when its pane closes.
    void remove(PaneId id) @safe
    {
        panes.remove(id);
        ordered = null;
        dirty = true;
    }

    /// A snapshot for one page build. Equal priorities have a deterministic
    /// order independent of the current progress and message.
    const(ActivityRow)[] rows() @safe
    {
        import std.algorithm.sorting : sort;

        if (dirty)
        {
            foreach (ref group; panes)
                foreach (ref r; group)
                    ordered ~= r;
            ordered.sort!((a, b) => a.state != b.state
                ? priorityOf(a.state) > priorityOf(b.state)
                : a.pane != b.pane ? a.pane < b.pane : a.task < b.task);
            dirty = false;
        }
        return ordered;
    }
}

/// A batch can include more than one alert. Progress alone never re-arms it.
@("activity.batchPriorityAndLifetime")
@system unittest
{
    import sparkles.terminal_view.osc_query : OscScanner;
    import sparkles.terminal_view.protocols : ProtocolInbox, observeOsc;

    ActivityModel model;
    ProtocolInbox inbox;
    foreach (fields; ["id=x:state=done", "id=y:state=blocked", "id=z:state=error"])
    {
        OscScanner sc;
        sc.payload ~= "7501;" ~ fields;
        observeOsc(inbox, sc, -1);
    }
    assert(model.update(1, inbox.statuses) == ProgramState.blocked);
    assert(model.rows[0].task == "y" && model.rows[1].task == "z");
    const snapshot = model.rows;
    assert(snapshot is model.rows);
    assert(model.update(1, inbox.statuses) == ProgramState.idle);
    model.remove(1);
    assert(model.update(1, inbox.statuses, AlertStates(working: true, done: true)) == ProgramState.done);
    model.remove(1);
    assert(!model.rows.length && snapshot.length == 3);
}

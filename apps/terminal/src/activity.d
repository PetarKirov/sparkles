/// Presentation policy for OSC 7501. The workspace owns acknowledgement,
/// leaving the program's records available for the Activity page.
module activity;

import sparkles.terminal_view.program_status : ProgramState, BlockedKind, ProgramStatus;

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

struct Indicator
{
    int rank;
    string label;
    ulong updated;
    string glyph;

    void consider(in ProgramStatus r, ulong acknowledged) @safe pure
    {
        import std.conv : text;

        static immutable priorities = [0, 2, 1, 4, 3];
        const priority = priorities[r.state];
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

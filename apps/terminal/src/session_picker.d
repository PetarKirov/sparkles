/**
The session picker: the server's workspaces as a sheet of tappable rows, the
current one marked, with a New session row at the end (`TRX8`).
 */
module session_picker;

import sparkles.input.events : KeyEvent;
import sparkles.ui.geometry : Insets, SizeSpec;
import sparkles.ui.hit_ids : HitBlock, HitKey, HitRegistry;
import sparkles.ui.style : BorderStyle, Decoration, Slot;
import sparkles.ui.widget : Builder, Widget, WidgetKind, WidgetTree;

import chrome : band, uiLabel;
import surfaces : Placement, Surface, SurfaceContext;

/// One session row.
struct SessionEntry
{
    string id;
    string label;
    bool current;
}

private enum HitKey sessionsKey = HitKey("terminal.sessions");

/// The Rex session switcher.
final class SessionPicker : Surface
{
    private SessionEntry[] delegate() snapshot;
    private void delegate(string id) pick;
    private void delegate() createNew;
    private SessionEntry[] entries;
    private HitBlock hits_;

    this(SessionEntry[] delegate() snapshot, void delegate(string id) pick,
        void delegate() createNew = null) @safe pure nothrow
    {
        this.snapshot = snapshot;
        this.pick = pick;
        this.createNew = createNew;
    }

    WidgetTree build(in SurfaceContext ctx, int cols, ref HitRegistry hits) @safe
    {
        entries = snapshotEntries();
        hits_ = hits.block(sessionsKey, entries.length + 1);
        Builder b;
        uint[] rows;
        rows ~= uiLabel(b, "Sessions", Slot.muted, bold: true);
        foreach (i, ref e; entries)
            rows ~= row(b, (e.current ? "● " : "  ") ~ e.label, hits_[i], e.current,
                ctx.targetRows);
        rows ~= row(b, "＋ New session", hits_[entries.length], false, ctx.targetRows);
        return b.finish(band(b, rows, fullWidth: true));
    }

    private SessionEntry[] snapshotEntries() @trusted
    {
        return snapshot ? snapshot() : null;
    }

    private uint row(ref Builder b, string text, size_t hit, bool current, int targetRows) @safe
    {
        return b.add(Widget(kind: WidgetKind.row,
            children: [uiLabel(b, text, current ? Slot.accentPrimary : Slot.textPrimary,
                bold: current)],
            width: SizeSpec.grow(),
            height: targetRows > 1 ? SizeSpec.fixed(targetRows) : SizeSpec.fit_,
            padding: Insets(0, 1, 0, 1), hitId: hit,
            slot: current ? Slot.selection : Slot.inherit, paintBackground: current,
            decoration: Decoration(borderStyle: BorderStyle.solid,
                borderWidth: Insets(0, 0, 1, 0), borderSlot: Slot.border)));
    }

    Placement placement() const @safe => Placement.sheet;

    bool activate(size_t id) @system
    {
        size_t i;
        if (!hits_.indexOf(id, i))
            return false;
        if (i < entries.length)
        {
            if (pick !is null)
                pick(entries[i].id);
            return true;
        }
        if (createNew !is null)
            createNew();
        return true;
    }

    bool confirm() @system => false;
    void cancel() @system {}
    bool key(in KeyEvent k) @system => false;
}

@("session_picker.activatePicksSessionOrCreates")
@system unittest
{
    SessionEntry[] entries = [
        SessionEntry("s1", "one", true),
        SessionEntry("s2", "two", false),
    ];
    string picked;
    bool created;
    auto picker = new SessionPicker(() => entries, (string id) { picked = id; }, () {
        created = true;
    });
    HitRegistry hits;
    hits.beginFrame();
    SurfaceContext ctx;
    picker.build(ctx, 20, hits);
    assert(picker.activate(picker.hits_[1]));
    assert(picked == "s2");
    assert(picker.activate(picker.hits_[2]));
    assert(created);
}

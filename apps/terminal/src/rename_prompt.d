/**
Asks for the name of a tab or a pane (`TRX8`): a field with the name it has, which Enter
confirms. An empty field gives the default name back.
*/
module rename_prompt;

import sparkles.input.events : Key, KeyAction, KeyEvent;
import sparkles.ui.hit_ids : HitBlock, HitKey, HitRegistry;
import sparkles.ui.style : Slot, TypeStep;
import sparkles.ui.widget : Builder, WidgetTree;

import chrome : band, button, row, uiLabel;
import page_kit : PageClipboard, prose, QueryField, searchRow;
import surfaces : Pasteable, Placement, Surface, SurfaceContext, TextInputSurface;

private enum Target : ubyte
{
    field,
    cancel,
    rename,
}

/// ditto
final class RenamePrompt : Surface, Pasteable, TextInputSurface
{
    private string title;
    private size_t limit;
    private void delegate(string) accept;
    private QueryField field;
    private HitBlock hits_;

    /// `limit` is the longest name, in characters; `accept` gets a name without control
    /// characters and without space around it.
    this(string title, string current, size_t limit, PageClipboard clipboard,
        void delegate(string) accept) @safe pure nothrow
    {
        this.title = title;
        this.limit = limit;
        this.accept = accept;
        field.clipboard(clipboard);
        field.set(current);
    }

    WidgetTree build(in SurfaceContext ctx, int cols, ref HitRegistry hits) @safe
    {
        hits_ = hits.block(HitKey("terminal.rename"), Target.max + 1);
        Builder b;
        uint[] body_ = [uiLabel(b, title, Slot.textPrimary, bold: true, step: TypeStep.title),
            searchRow(b, field.text, true, "Name", hits_[Target.field], ctx.targetRows,
                inBand: true, isSearch: false),
            prose(b, "An empty name gives the default one back.", Slot.muted),
            row(b, [
                button(b, "×", "Cancel", ctx.labels, hits_[Target.cancel], minRows: ctx.targetRows),
                button(b, "✓", "Rename", ctx.labels, hits_[Target.rename], primary: true,
                    minRows: ctx.targetRows),
            ])];
        return b.finish(band(b, body_, fullWidth: false));
    }

    Placement placement() const @safe => Placement.anchored;

    bool editing() const @safe pure nothrow @nogc => true;

    bool activate(size_t id) @system
    {
        size_t i;
        if (!hits_.indexOf(id, i))
            return false;
        final switch (cast(Target) i)
        {
            case Target.field: return false;
            case Target.cancel: return true;
            case Target.rename: return confirm();
        }
    }

    bool confirm() @system
    {
        accept(cleanName(field.text, limit));
        return true;
    }

    void cancel() @system {}

    bool key(in KeyEvent k) @system
    {
        if (k.key == Key.enter || k.key == Key.escape)
            return false;
        return k.action == KeyAction.release || field.key(k).handled;
    }

    bool paste(scope const(char)[] text) @system => field.paste(text).handled;
}

/// `name` as a label: without control characters and the space around it, and at most
/// `limit` characters long.
string cleanName(string name, size_t limit) @safe pure
{
    import std.algorithm.iteration : filter;
    import std.conv : to;
    import std.range : take;
    import std.string : strip;
    import std.uni : isControl;

    return name.filter!(c => !c.isControl).to!string.strip.take(limit).to!string;
}

@("rename_prompt.cleanName.keepsWhatALabelMayHold")
@safe pure unittest
{
    assert(cleanName("  build\x1b[31m\n ", 128) == "build[31m");
    assert(cleanName("ééééé", 3) == "ééé");
    assert(cleanName(" \t", 128) == "");
}

@("rename_prompt.enterRenamesAndCancelDoesNot")
@system unittest
{
    string[] names;
    auto p = new RenamePrompt("Rename tab", "old", 5, PageClipboard.init, (string n) { names ~= n; });
    HitRegistry hits;
    hits.beginFrame();
    cast(void) p.build(SurfaceContext.init, 40, hits);
    assert(p.activate(p.hits_[Target.cancel]) && names.length == 0);
    assert(p.key(KeyEvent(Key.char_, 'q')), "a letter is text, not a command");
    assert(!p.key(KeyEvent(Key.enter)));
    assert(p.confirm && names == ["oldq"]);
    assert(p.paste("longer") && p.confirm && names[1] == "oldql");
}

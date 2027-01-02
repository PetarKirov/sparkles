/**
What a Rex host behind SSH asks (`TRX2`), as surfaces (`surfaces.Surface`):

$(LIST
    * $(LREF SshHostKeyPrompt) — whether an unknown host is the right one: its
        address and the fingerprint of its key. Enter alone does not accept,
        because the card can come while the user types into a terminal: it
        takes the button, or the word "yes".
    * $(LREF SshSecretPrompt) — a passphrase or a password, which is not shown,
        and whether the system's keyring keeps it.
)

Each answers its question; closed any other way, the answer is no.
*/
module ssh_prompts;

import sparkles.input.events : Key, KeyAction, KeyEvent;
import sparkles.rex.ssh : RexSshAnswer, RexSshQuestion;
import sparkles.ui.hit_ids : HitBlock, HitKey, HitRegistry;
import sparkles.ui.style : Slot, TypeStep;
import sparkles.ui.widget : Builder, WidgetTree;

import chrome : band, button, label, row, uiLabel;
import page_kit : prose, QueryField, searchRow;
import surfaces : Pasteable, Placement, Surface, SurfaceContext, TextInputSurface;

/// The host key's buttons, by their index in its hit block.
private enum KeyButton : ubyte
{
    field,
    cancel,
    trust,
}

/// Asks whether a host is the right one.
final class SshHostKeyPrompt : Surface, Pasteable, TextInputSurface
{
    private RexSshQuestion question;
    private void delegate() onTrust;
    private QueryField field;
    private HitBlock hits_;

    /// `onTrust` is called after the user accepted the key.
    this(RexSshQuestion question, void delegate() onTrust) @safe pure nothrow
    {
        this.question = question;
        this.onTrust = onTrust;
    }

    WidgetTree build(in SurfaceContext ctx, int cols, ref HitRegistry hits) @safe
    {
        hits_ = hits.block(HitKey("terminal.ssh-host-key"), KeyButton.max + 1);
        Builder b;
        uint[] body_ = [
            uiLabel(b, "⚠ Is this " ~ question.host ~ "?", Slot.warn, bold: true, step: TypeStep.title),
            prose(b, "The terminal has not connected to it before. Compare this fingerprint with that "
                ~ "of the machine's own key; if they differ, something else answers in its place. "
                ~ "To accept it press Trust, or type yes and Enter."),
            label(b, question.address, Slot.code),
            label(b, question.keyType, Slot.code),
            label(b, question.fingerprint, Slot.code),
            searchRow(b, field.text, true, "Type yes to trust it", hits_[KeyButton.field], ctx.targetRows,
                inBand: true, isSearch: false),
            row(b, [
                button(b, "×", "Cancel", ctx.labels, hits_[KeyButton.cancel], minRows: ctx.targetRows),
                button(b, "✓", "Trust", ctx.labels, hits_[KeyButton.trust], primary: true,
                    minRows: ctx.targetRows),
            ]),
        ];
        return b.finish(band(b, body_, fullWidth: false));
    }

    Placement placement() const @safe => Placement.anchored;

    bool editing() const @safe pure nothrow @nogc => true;

    bool activate(size_t id) @system
    {
        size_t i;
        if (!hits_.indexOf(id, i))
            return false;
        final switch (cast(KeyButton) i)
        {
            case KeyButton.field: return false;
            case KeyButton.cancel: cancel(); return true;
            case KeyButton.trust: return trust();
        }
    }

    private bool trust() @system
    {
        question.answer(RexSshAnswer(true));
        onTrust();
        return true;
    }

    bool confirm() @system => field.text == "yes" && trust();
    void cancel() @system => question.answer(RexSshAnswer.init);

    bool key(in KeyEvent k) @system
    {
        // A held Enter answers one card, not the next one too.
        if (k.key == Key.enter || k.key == Key.escape)
            return k.action == KeyAction.repeat;
        return k.action == KeyAction.release || field.key(k).handled;
    }

    bool paste(scope const(char)[] text) @system => true; // the word is to be typed
}

/// The secret's buttons, by their index in its hit block.
private enum SecretButton : ubyte
{
    field,
    keep,
    cancel,
    logIn,
}

/// Asks for a secret.
final class SshSecretPrompt : Surface, Pasteable, TextInputSurface
{
    private RexSshQuestion question;
    private QueryField field; // without a clipboard: what is typed cannot be copied
    private bool isKept;
    private HitBlock hits_;

    this(RexSshQuestion question) @safe pure nothrow
    {
        this.question = question;
    }

    WidgetTree build(in SurfaceContext ctx, int cols, ref HitRegistry hits) @safe
    {
        hits_ = hits.block(HitKey("terminal.ssh-secret"), SecretButton.max + 1);
        Builder b;
        uint[] body_ = [
            uiLabel(b, "SSH login to " ~ question.host, Slot.textPrimary, bold: true, step: TypeStep.title)];
        if (question.isRepeated)
            body_ ~= prose(b, "That was not accepted. Try again.", Slot.warn);
        body_ ~= prose(b, question.prompt, Slot.textSecondary);
        body_ ~= searchRow(b, masked(field.text), true, "Not shown", hits_[SecretButton.field], ctx.targetRows,
            inBand: true, isSearch: false);
        if (question.mayKeep)
            body_ ~= row(b, [button(b, isKept ? "☑" : "☐", "Keep in the system keyring", ctx.labels,
                hits_[SecretButton.keep], minRows: ctx.targetRows)]);
        body_ ~= row(b, [
            button(b, "×", "Cancel", ctx.labels, hits_[SecretButton.cancel], minRows: ctx.targetRows),
            button(b, "✓", "Log in", ctx.labels, hits_[SecretButton.logIn], primary: true,
                minRows: ctx.targetRows),
        ]);
        return b.finish(band(b, body_, fullWidth: false));
    }

    Placement placement() const @safe => Placement.anchored;

    bool editing() const @safe pure nothrow @nogc => true;

    bool activate(size_t id) @system
    {
        size_t i;
        if (!hits_.indexOf(id, i))
            return false;
        final switch (cast(SecretButton) i)
        {
            case SecretButton.field: return false;
            case SecretButton.keep: isKept = !isKept; return false;
            case SecretButton.cancel: cancel(); return true;
            case SecretButton.logIn: return confirm();
        }
    }

    bool confirm() @system
    {
        question.answer(RexSshAnswer(true, field.text, isKept && question.mayKeep));
        field.clear();
        return true;
    }

    void cancel() @system
    {
        field.clear();
        question.answer(RexSshAnswer.init);
    }

    bool key(in KeyEvent k) @system
    {
        // A held Enter answers one card, not the next one too.
        if (k.key == Key.enter || k.key == Key.escape)
            return k.action == KeyAction.repeat;
        return k.action == KeyAction.release || field.key(k).handled;
    }

    bool paste(scope const(char)[] text) @system => field.paste(text).handled;
}

// A dot for each character.
private string masked(string secret) @safe pure
{
    import std.array : replicate;
    import std.utf : count;

    return "•".replicate(secret.count);
}

@("ssh_prompts.hostKey.enterAloneTrustsNothing")
@system unittest
{
    auto q = new RexSshQuestion;
    uint trusted;
    auto p = new SshHostKeyPrompt(q, () { trusted++; });
    assert(!p.confirm() && !q.isOver);
    p.paste("yes");
    assert(!p.confirm() && !q.isOver);
    p.field.set("yes");
    assert(p.confirm() && q.isOver && trusted == 1);

    auto refused = new RexSshQuestion;
    HitRegistry hits;
    hits.beginFrame();
    auto other = new SshHostKeyPrompt(refused, () { trusted++; });
    cast(void) other.build(SurfaceContext.init, 40, hits);
    assert(other.activate(other.hits_[KeyButton.cancel]) && refused.isOver && trusted == 1);
}

@("ssh_prompts.secret.isNeverDrawn")
@system unittest
{
    import std.algorithm.searching : canFind;

    auto q = new RexSshQuestion;
    q.host = "box";
    q.mayKeep = true;
    auto p = new SshSecretPrompt(q);
    p.paste("hunter2é");
    HitRegistry hits;
    hits.beginFrame();
    auto tree = p.build(SurfaceContext.init, 40, hits);
    bool hasDots;
    foreach (ref node; tree.nodes)
    {
        assert(!node.text.canFind("hunter2"));
        hasDots |= node.text.canFind("••••••••") && !node.text.canFind("•••••••••");
    }
    assert(hasDots);
    assert(!p.activate(p.hits_[SecretButton.keep]) && p.isKept);
    assert(!p.key(KeyEvent(Key.enter)) && p.key(KeyEvent(Key.enter, action: KeyAction.repeat)));
    assert(p.confirm() && q.isOver && p.field.empty);
}

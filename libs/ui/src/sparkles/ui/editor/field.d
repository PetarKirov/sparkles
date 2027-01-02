/**
`EditorField`: an editor ready to embed as a text field (`EDU4`).

It owns the editor state, a small pool for the text that keys and pastes
carry, and the target's default key table. A host routes a focused field's
keys and pastes to it and reads back whether the text changed, was
submitted or was cancelled, and whether the field asked for the clipboard.
The kill ring is the host session's when the host provides one (`EDY1`),
else the field's own.

Specification: `docs/specs/ui/editor.md` §5–8.
*/
module sparkles.ui.editor.field;

import core.time : MonoTime;

import sparkles.base.buffer : SharedBuffer;
import sparkles.base.pool.text_pool : TextPool;
import sparkles.input.events : CompositionEvent, InputTextTag, Key, KeyAction, KeyEvent, TextId;
import sparkles.text_buffer.text : Text;
import sparkles.ui.editor.command : EditCommand, EditKind;
import sparkles.ui.editor.context : LogicalContext, isEditContext;
import sparkles.ui.editor.effect : EditEffects, EffectKind, NoopReason;
import sparkles.ui.editor.keys : EditorTarget, editorCommand;
import sparkles.ui.editor.kill_ring : KillRing;
import sparkles.ui.editor.line_edit : autoIndentAt;
import sparkles.ui.editor.state : EditorOptions, EditorState;
import sparkles.ui.editor.step : stepInPlace;

/// The pool a field interns key and paste text in; each text is released
/// as soon as its step has copied it.
alias FieldTextPool = TextPool!(InputTextTag, 4, 4096);

/// What one input did to a field.
struct FieldResult
{
    /// The field consumed the input; otherwise it falls through (`EDK5`).
    bool handled;
    /// The text changed.
    bool changed;
    /// Enter in a single-line field, or an explicit submit.
    bool submitted;
    /// Escape with nothing left to collapse.
    bool cancelled;
    /// The field asks for the clipboard: answer with `pasteAnswer(request, …)`.
    uint clipboardRequest;
    /// Text the field asks to put on the clipboard, or empty.
    Text clipboardWrite;
    /// Every effect, for a host that needs more (`EDT9`).
    EditEffects effects;
}

/// An editor embedded as a field, answering layout queries from `Context`,
/// whose attributes its steps have.
struct EditorFieldOf(Context)
if (isEditContext!Context)
{
    EditorState state;
    /// The host session's kill ring, or `null` for the field's own.
    KillRing* sessionRing;
    /// Which default key table applies.
    EditorTarget target = EditorTarget.terminal;
    /// The layout's answers; a field without wrapping uses logical lines. Set
    /// `context.clipboardRead` when the host answers the field's clipboard
    /// requests (`EDY5`).
    Context context;
    /**
    The clipboard work the field's inputs asked for and its host has not yet
    served (`EDY5`): text to copy, and a read's request. A host that sees
    only a wrapper's answer serves it from here with `serveClipboard`.
    */
    Text pendingCopy;
    /// ditto
    uint pendingRead;

    private KillRing ownRing;
    private SharedPool pool;

    /// A field holding `text`, caret at its end.
    static EditorFieldOf make(scope const(char)[] text = "", EditorOptions options = EditorOptions.init,
        EditorTarget target = EditorTarget.terminal) @safe pure nothrow @nogc
    {
        EditorFieldOf field;
        field.state = EditorState.create(text, options);
        field.target = target;
        return field;
    }

    /// A single-line field (`EDT8`).
    static EditorFieldOf singleLine(scope const(char)[] text = "",
        EditorTarget target = EditorTarget.terminal) @safe pure nothrow @nogc
    {
        EditorOptions options;
        options.singleLine = true;
        return make(text, options, target);
    }

    /// The text, copied.
    string text() const @safe pure nothrow
    {
        auto bytes = new char[state.text.length];
        state.text.copyTo(0, bytes.length, bytes);
        return (() @trusted => cast(string) bytes)(); // unique and never written again
    }

    /// Whether the field holds no text.
    bool empty() const @safe pure nothrow @nogc => state.text.length == 0;

    /// Replace the text, caret at its end; history starts afresh.
    void setText(scope const(char)[] text) @safe pure nothrow
    {
        state = EditorState.create(text, state.options);
    }

    /// Route a key (`EDI1`, `EDK5`). An unbound key is not handled.
    FieldResult key(in KeyEvent event, MonoTime now = MonoTime.init) @safe
    {
        EditCommand command;
        if (!editorCommand(event, target, *texts, command))
            // A typed key whose text came with another one is the field's all the same: no
            // binding of the host is to answer it.
            return FieldResult(handled: event.key == Key.char_ && event.ch == 0
                && event.text.length == 0 && event.action != KeyAction.release
                && !(event.mods.ctrl || event.mods.alt || event.mods.super_));
        return run(command, now);
    }

    /// Insert `text`, as typed or as a paste (`EDI4`). Text of any length
    /// goes in whole.
    FieldResult insert(scope const(char)[] text, bool paste = false, MonoTime now = MonoTime.init)
        @safe
    {
        auto source = Given(text);
        return runWith(EditCommand.insert(TextId.init, paste), source, now);
    }

    /// Compute inserted UTF-8 per selection from the current text and head position.
    /// All replacements share the editor's protection, length and undo machinery.
    FieldResult insertEach(Insertion)(Insertion insertion, MonoTime now = MonoTime.init)
    {
        auto source = PerSelection!Insertion(insertion);
        return runWith(EditCommand.insert(TextId.init, true), source, now);
    }

    /**
    Enter with per-selection line-break bytes (`EDC1`): `ending(text, position)`
    gives each range's break, such as a document's CRLF convention, and with
    `options.indent.autoIndent` the leading blanks of the line holding the
    range's head, up to the head, follow it (`EDC12`). All breaks are one undo
    transaction, as `insertEach`; a single-line field submits instead.
    */
    FieldResult newlineEach(Ending)(Ending ending, MonoTime now = MonoTime.init)
    {
        if (state.options.singleLine)
            return run(EditCommand.of(EditKind.insertNewline), now);
        auto source = NewlineEach!Ending(ending, state.options.indent.autoIndent);
        return runWith(EditCommand.insert(TextId.init, true), source, now);
    }

    /// A paste (`EDI4`), or, when `request` is not 0, the answer to the
    /// field's clipboard read (`EDY5`): what a host's paste event carries.
    FieldResult paste(scope const(char)[] text, uint request = 0, MonoTime now = MonoTime.init)
        @safe
        => request ? pasteAnswer(request, text, now) : insert(text, true, now);

    /**
    An input method's composition update (`EDI3`), with its preedit already
    read from the host's pool (`CompositionEvent.preedit` names it only until
    the host's next poll); an empty `preedit` ends the composition. The
    committed text arrives afterwards as typed text, through `key` or
    `insert`.
    */
    FieldResult compose(in CompositionEvent update, scope const(char)[] preedit,
        MonoTime now = MonoTime.init) @safe
    {
        auto source = Given(preedit);
        CompositionEvent served = update;
        // `Given` serves `preedit` for any id; only a valid one says there is one.
        served.preedit = preedit.length ? TextId(0, 1) : TextId.init;
        return runWith(EditCommand.compose(served), source, now);
    }

    /// Answer clipboard request `request` with `text` (`EDY5`).
    FieldResult pasteAnswer(uint request, scope const(char)[] text, MonoTime now = MonoTime.init)
        @safe
    {
        auto source = Given(text);
        return runWith(EditCommand.pasteAnswer(request, TextId.init), source, now);
    }

    /// Run `command`.
    FieldResult run(EditCommand command, MonoTime now = MonoTime.init) @safe
    {
        auto result = runWith(command, *texts, now);
        if (command.text.valid)
            cast(void) texts.release(command.text);
        return result;
    }

    private FieldResult runWith(Texts)(EditCommand command, ref scope Texts source, MonoTime now)
    {
        const before = state.text;
        context.now = now;
        auto ring = sessionRing !is null ? sessionRing : (() @trusted => &ownRing)();
        FieldResult result;
        result.handled = true;
        result.effects = stepInPlace(state, *ring, source, command, context);
        // Vertical motion in a single line is a no-op the application can use:
        // a picker moves its list with Up and Down (`EDK5`).
        if (result.effects.has(EffectKind.noop)
            && result.effects.first(EffectKind.noop).reason == NoopReason.singleLine)
            result.handled = false;
        result.changed = state.text != before;
        result.submitted = result.effects.has(EffectKind.submit);
        result.cancelled = result.effects.has(EffectKind.cancel);
        if (result.effects.has(EffectKind.readClipboard))
            pendingRead = result.clipboardRequest = result.effects.first(EffectKind.readClipboard).request;
        if (result.effects.has(EffectKind.writeClipboard))
            pendingCopy = result.clipboardWrite = Text(result.effects.first(EffectKind.writeClipboard).text);
        return result;
    }

    private FieldTextPool* texts() return @safe pure nothrow @nogc
    {
        if (pool.box is null)
            pool = SharedPool.make();
        return pool.get();
    }
}

/// A field over logical lines: the default for single-line and unwrapped fields.
alias EditorField = EditorFieldOf!LogicalContext;

/// One text a field already holds, served for whatever id its command names:
/// an insert or a paste needs no pool, so no length limits it.
private struct Given
{
    const(char)[] text;

    void withText(Fn)(in TextId, scope Fn fn) const => fn(text);
}

private struct PerSelection(Insertion)
{
    Insertion insertion;

    void withText(Fn)(in TextId, scope Fn accept) => accept("");

    void withTextAt(Fn)(in TextId, in Text text, size_t position, scope Fn accept)
        => accept(insertion(text, position));
}

private struct NewlineEach(Ending)
{
    Ending ending;
    bool indent;

    void withText(Fn)(in TextId, scope Fn accept) => accept("");

    void withTextAt(Fn)(in TextId, in Text text, size_t position, scope Fn accept)
    {
        SharedBuffer!(char, 64) bytes;
        bytes.put(ending(text, position));
        if (indent)
            foreach (chunk; autoIndentAt(text, position).chunks)
                bytes.put(chunk.bytes);
        accept(bytes[]);
    }
}

/// A document's line-break convention and auto-indent combine, every caret
/// taking its own line's blanks, as one undo step.
@("editor.indent.newlineEachKeepsTheConvention")
@safe pure nothrow unittest
{
    import sparkles.ui.editor.selection : EditRange, SelectionSet;
    auto field = EditorField.make("  a\r\n\tb");
    field.state.options.indent.autoIndent = true;
    EditRange[2] ranges = [EditRange.caret(3), EditRange.caret(field.state.text.length)];
    field.state.selection = SelectionSet.of(ranges[], 1);
    const result = field.newlineEach((in Text source, size_t at) @safe pure nothrow @nogc
        => at < 5 ? "\r\n" : "\n");
    assert(result.changed && field.text == "  a\r\n  \r\n\tb\n\t");
    field.run(EditCommand.of(EditKind.undo));
    assert(field.text == "  a\r\n\tb");
    field.state.options.indent.autoIndent = false;
    field.newlineEach((in Text source, size_t at) => "\r\n");
    assert(field.text == "  a\r\n\r\n\tb\r\n");
}

/// Position-dependent insertions remain one shared edit and one undo transaction.
@("editor.field.insertEach.oneUndoForSeveralInsertions")
@safe pure nothrow unittest
{
    import sparkles.ui.editor.selection : EditRange, SelectionSet;
    auto field = EditorField.make("abc");
    EditRange[2] ranges = [EditRange.caret(1), EditRange.caret(3)];
    field.state.selection = SelectionSet.of(ranges[], 0);
    const result = field.insertEach((in Text source, size_t at) @safe pure nothrow @nogc
        => at == 1 ? "A" : "B");
    assert(result.changed && field.text == "aAbcB");
    field.run(EditCommand.of(EditKind.undo));
    assert(field.text == "abc" && field.state.selection.ranges.length == 2);
    assert(field.state.selection.ranges[0].head == 1 && field.state.selection.ranges[1].head == 3);
}

/// Length admission and protected spans use the same rules as ordinary insertion.
@("editor.field.insertEach.boundsAndProtection")
@safe pure nothrow unittest
{
    import sparkles.ui.editor.selection : EditRange, SelectionSet;
    import sparkles.ui.editor.state : ReadOnlySpan;
    import sparkles.ui.editor.effect : EffectKind;
    auto field = EditorField.make("abc");
    EditRange[2] ranges = [EditRange.caret(1), EditRange.caret(3)];
    field.state.selection = SelectionSet.of(ranges[], 0);
    field.state.options.maxLength = 4;
    const tooLong = field.insertEach((in Text source, size_t at) => "X");
    assert(!tooLong.changed && field.text == "abc");
    field.state.options.maxLength = 0;
    field.state.readOnly.put(ReadOnlySpan(0, 2));
    const protected_ = field.insertEach((in Text source, size_t at) => "X");
    assert(protected_.changed && protected_.effects.has(EffectKind.rejectedReadOnly));
    assert(field.text == "abcX");
    field.run(EditCommand.of(EditKind.undo));
    assert(field.text == "abc");
}

/// A failed input policy leaves document, selection and undo history usable.
@("editor.field.insertEach.throwingPolicyPreservesState")
@safe unittest
{
    auto field = EditorField.make("abc");
    field.insert("X");
    const selection = field.state.selection;
    bool failed;
    try
    {
        field.insertEach((in Text source, size_t position) @safe {
            throw new Exception("insertion policy failed");
            return "";
        });
    }
    catch (Exception) { failed = true; }
    assert(failed && field.text == "abcX" && field.state.selection == selection);
    field.run(EditCommand.of(EditKind.undo));
    assert(field.text == "abc");
}

/// Per-selection insertion observes text after the ordinary preedit commit.
@("editor.field.insertEach.commitsCompositionFirst")
@safe pure nothrow unittest
{
    import sparkles.ui.editor.selection : EditRange, SelectionSet;
    auto field = EditorField.make("abc");
    EditRange[2] ranges = [EditRange.caret(1), EditRange.caret(3)];
    field.state.selection = SelectionSet.of(ranges[], 0);
    field.compose(CompositionEvent.init, "xy");
    field.insertEach((in Text source, size_t at) @safe pure nothrow @nogc {
        assert(source.length == 7);
        return at < 5 ? "A" : "B";
    });
    assert(!field.state.composition.active && field.text == "axyAbcxyB");
    field.run(EditCommand.of(EditKind.undo));
    assert(field.text == "axybcxy");
    field.run(EditCommand.of(EditKind.undo));
    assert(field.text == "abc");
}

/**
The field's text pool, shared by copies of a field and freed with the last:
out of the collector, so routing a key allocates nothing it must collect.
*/
private struct SharedPool
{
    private static struct Box
    {
        shared size_t refs;
        FieldTextPool pool;
    }

    private Box* box;

    static SharedPool make() @trusted pure nothrow @nogc
    {
        import core.exception : onOutOfMemoryError;
        import core.lifetime : emplace;
        import core.memory : pureMalloc;

        auto memory = cast(Box*) pureMalloc(Box.sizeof);
        if (memory is null)
            onOutOfMemoryError();
        emplace(memory);
        memory.refs = 1;
        SharedPool result;
        result.box = memory;
        return result;
    }

    this(ref scope const SharedPool other) @trusted pure nothrow @nogc
    {
        import core.atomic : atomicOp;

        box = cast(Box*) cast(size_t) other.box;
        if (box !is null)
            atomicOp!"+="(box.refs, 1);
    }

    ~this() @trusted pure nothrow @nogc
    {
        import core.atomic : atomicOp;
        import core.memory : pureFree;

        if (box !is null && atomicOp!"-="(box.refs, 1) == 0)
            pureFree(box);
    }

    FieldTextPool* get() return @trusted pure nothrow @nogc => &box.pool;
}

///
@("editor.field.singleLine")
@safe pure nothrow
unittest
{
    import sparkles.input.events : Key, Mods;

    auto field = EditorField.singleLine("ab");
    assert(field.key(KeyEvent(Key.char_, 'c')).changed);
    // A key whose text another key of the same frame carried.
    const textless = field.key(KeyEvent(Key.char_, 0));
    assert(textless.handled && !textless.changed && field.text == "abc");
    assert(field.text == "abc");
    assert(field.key(KeyEvent(Key.char_, 'w', Mods(ctrl: true))).changed);
    assert(field.text == "");
    const yanked = field.key(KeyEvent(Key.char_, 'y', Mods(ctrl: true)));
    assert(yanked.changed && field.text == "abc");
    assert(field.key(KeyEvent(Key.enter)).submitted);
    assert(!field.key(KeyEvent(Key.char_, 'g', Mods(ctrl: true))).handled, "falls through");
    assert(!field.key(KeyEvent(Key.down)).handled, "a single line declines vertical motion");
    assert(field.insert("x\ny", true).changed && field.text == "abcx y");
    assert(field.key(KeyEvent(Key.escape)).cancelled);
}

/// Two fields sharing a session ring yank each other's kills (`EDY1`).
@("editor.field.sessionRing")
@safe pure nothrow
unittest
{
    import sparkles.input.events : Key, Mods;

    auto ring = new KillRing;
    auto a = EditorField.singleLine("hello");
    auto b = EditorField.singleLine();
    a.sessionRing = ring;
    b.sessionRing = ring;
    a.key(KeyEvent(Key.char_, 'u', Mods(ctrl: true)));
    b.key(KeyEvent(Key.char_, 'y', Mods(ctrl: true)));
    assert(a.text == "" && b.text == "hello");
}

/// EDI4: a paste longer than any key's text goes in whole.
@("editor.field.longPasteIsWhole")
@safe pure nothrow
unittest
{
    auto field = EditorField.make();
    auto big = new char[100_000];
    big[] = 'x';
    assert(field.insert(big, true).changed);
    assert(field.state.text.length == big.length);
}

/**
How a host sets up the fields it creates: the key table (`EDK1`) and what
its clipboard can do (`EDY5`). A component that creates fields on its own,
such as a filter that starts afresh, keeps one and creates them with it.
*/
struct FieldSetup
{
    EditorTarget target = EditorTarget.terminal;
    bool clipboardWrite;
    bool clipboardRead;

    /// The setup of a host with `clipboard` (see `FieldClipboard`,
    /// `RequestClipboard`).
    static FieldSetup of(Clipboard)(EditorTarget target, in Clipboard clipboard)
        => FieldSetup(target, clipboard.write !is null, readsClipboard(clipboard));

    /// A single-line field set up this way.
    EditorField singleLine(scope const(char)[] text = "") const @safe pure nothrow @nogc
    {
        auto field = EditorField.singleLine(text);
        applyTo(field);
        return field;
    }

    /// Set up an existing `field` this way; its text and history stay.
    void applyTo(C)(ref EditorFieldOf!C field) const
    {
        field.target = target;
        field.context.clipboardWrite = clipboardWrite;
        field.context.clipboardRead = clipboardRead;
    }
}

/**
What a host's clipboard can do, for a host that reads it at once (`EDY5`).
Either member may be null; the field then reports that capability absent
(`EDI5`). `useClipboard` declares it to a field and `serveClipboard` does a
result's clipboard work.
*/
struct FieldClipboard(Write, Read)
{
    /// Puts text on the clipboard.
    Write write;
    /// Returns the clipboard's text.
    Read read;
}

/// ditto
FieldClipboard!(Write, Read) fieldClipboard(Write, Read)(Write write, Read read)
    => FieldClipboard!(Write, Read)(write, read);

/// Declare what `clipboard` can do to `field`, so paste, copy and cut are
/// offered only when the host carries them out.
void useClipboard(Clipboard, C)(ref EditorFieldOf!C field, in Clipboard clipboard)
{
    field.context.clipboardWrite = clipboard.write !is null;
    field.context.clipboardRead = readsClipboard(clipboard);
}

/**
What a host's clipboard can do, for a host that reads it by request
(`INP25`): `write` as $(LREF FieldClipboard)'s, and `ask(request, text)`
in place of a read. `ask` returns true with the clipboard's text once the
host's answer is in hand; until then it returns false (passing the read on to
the host the first time it sees `request`), and the field keeps waiting:
$(LREF serveClipboard) leaves its read pending, so a later serve, with the
answer in hand, pastes it through the same path. Either member may be null.
*/
struct RequestClipboard(Write, Ask)
{
    /// Puts text on the clipboard.
    Write write;
    /// Answers a field's read, or passes it on and answers later.
    Ask ask;
}

/// ditto
RequestClipboard!(Write, Ask) requestClipboard(Write, Ask)(Write write, Ask ask)
    => RequestClipboard!(Write, Ask)(write, ask);

// Whether `clipboard` reads at all, at once or by request.
private bool readsClipboard(Clipboard)(in Clipboard clipboard)
{
    static if (__traits(hasMember, Clipboard, "ask"))
        return clipboard.ask !is null;
    else
        return clipboard.read !is null;
}

/**
Do `result`'s clipboard work: write the text it copied and answer the read
it asked for with the clipboard's text. Returns the result with the
answer's change folded in.
*/
FieldResult serveClipboard(Clipboard, C)(ref EditorFieldOf!C field, FieldResult result,
    in Clipboard clipboard)
{
    const answer = serveClipboard(field, clipboard);
    result.changed = result.changed || answer.changed;
    if (answer.handled)
        result.clipboardRequest = 0;
    return result;
}

/**
Do the clipboard work `field` has pending: write the text it copied and
answer its read with the clipboard's text. Returns the answer's result;
not `handled` when nothing was read.
*/
FieldResult serveClipboard(Clipboard, C)(ref EditorFieldOf!C field, in Clipboard clipboard)
{
    if (field.pendingCopy.length && clipboard.write !is null)
    {
        auto bytes = new char[field.pendingCopy.length];
        field.pendingCopy.copyTo(0, bytes.length, bytes);
        clipboard.write(bytes);
    }
    field.pendingCopy = Text.init;
    const request = field.pendingRead;
    static if (__traits(hasMember, Clipboard, "ask"))
    {
        // Read by request: the read waits, pending, for the host's answer.
        if (request == 0)
            return FieldResult.init;
        const(char)[] text;
        if (clipboard.ask !is null && !clipboard.ask(request, text))
            return FieldResult.init;
        field.pendingRead = 0;
        return clipboard.ask is null ? FieldResult.init : field.pasteAnswer(request, text);
    }
    else
    {
        field.pendingRead = 0;
        if (request && clipboard.read !is null)
            return field.pasteAnswer(request, clipboard.read());
        return FieldResult.init;
    }
}

/// A host serving a field's clipboard.
@("editor.field.serveClipboard")
@safe pure nothrow
unittest
{
    import sparkles.input.events : Key, Mods;
    import sparkles.ui.editor.keys : EditorTarget;

    string board = "pasted";
    auto clipboard = fieldClipboard((scope const(char)[] t) { board = t.idup; },
        () => board);
    auto field = EditorField.singleLine("abc", EditorTarget.window);
    assert(field.key(KeyEvent(Key.char_, 'v', Mods(ctrl: true))).effects.has(EffectKind.noop),
        "undeclared, paste is absent");

    useClipboard(field, clipboard);
    field.key(KeyEvent(Key.char_, 'a', Mods(ctrl: true))); // select all
    serveClipboard(field, field.key(KeyEvent(Key.char_, 'x', Mods(ctrl: true))), clipboard);
    assert(board == "abc" && field.empty, "cut puts the text on the board");
    const r = serveClipboard(field, field.key(KeyEvent(Key.char_, 'v', Mods(ctrl: true))), clipboard);
    assert(r.changed && field.text == "abc", "paste reads it back");
}

/// A host that reads by request: the paste waits for the answer, which a
/// later serve pastes through the same path; the read is asked for once.
@("editor.field.serveClipboard.byRequest")
@safe pure nothrow
unittest
{
    import sparkles.input.events : Key, Mods;
    import sparkles.ui.editor.keys : EditorTarget;

    uint asked, asks;
    string answer;
    bool answered;
    auto clipboard = requestClipboard((scope const(char)[] t) {},
        (uint request, out const(char)[] text) {
            if (!answered)
            {
                if (request != asked)
                    ++asks;
                asked = request;
                return false;
            }
            text = answer;
            return true;
        });
    auto field = FieldSetup.of(EditorTarget.window, clipboard).singleLine("ab");
    assert(field.context.clipboardRead, "a request clipboard declares paste");

    auto r = serveClipboard(field, field.key(KeyEvent(Key.char_, 'v', Mods(ctrl: true))), clipboard);
    assert(!r.changed && field.text == "ab" && asked != 0, "the read went to the host");
    r = serveClipboard(field, clipboard);
    assert(!r.changed && asks == 1, "a waiting read is asked for once");

    answer = "c";
    answered = true;
    r = serveClipboard(field, clipboard);
    assert(r.changed && field.text == "abc", "the answer pastes");
    r = serveClipboard(field, clipboard);
    assert(!r.changed && field.text == "abc", "once");
}

/**
Hand `field`'s pending clipboard work to `host`, a host that reads the
clipboard by request (`INP25`): copied text to `host.clipboard(text)`, and
a read to `host.readClipboard(request)`, whose answer arrives later as a
paste carrying the request, for `EditorField.paste`. Work the host has no
member for is dropped; declare only what it can do (`FieldSetup`).

An optional `route` maps the field-local request into a host-wide identity.
The caller translates replies back to the captured local request before
calling paste. Returning zero declines the read and invalidates its pending
answer, without sending an ambiguous request to the host.
Without a mapper, a host offering `allocateClipboardRequest` supplies the
identity directly and the field retains it for its answer. A boolean read
result can reject synchronously; legacy void-returning hosts remain accepted.
*/
void forwardClipboard(Host, C, Route = ClipboardRequestIdentity)(ref EditorFieldOf!C field,
    ref Host host, scope Route route = Route.init)
{
    if (field.pendingCopy.length)
    {
        auto bytes = new char[field.pendingCopy.length];
        field.pendingCopy.copyTo(0, bytes.length, bytes);
        static if (__traits(compiles, host.clipboard(bytes)))
            host.clipboard(bytes);
    }
    field.pendingCopy = Text.init;
    if (field.pendingRead)
        static if (__traits(compiles, host.readClipboard(1u)))
        {
            uint request;
            static if (is(Route == ClipboardRequestIdentity)
                && __traits(compiles, host.allocateClipboardRequest()))
            {
                request = host.allocateClipboardRequest();
                if (field.state.record.pendingRequest == field.pendingRead)
                    field.state.record.pendingRequest = request;
            }
            else request = route(field.pendingRead);
            const pending = field.state.record.pendingRequest;
            bool accepted;
            if (request)
            {
                static if (is(typeof(host.readClipboard(request)) == bool))
                    accepted = host.readClipboard(request);
                else { host.readClipboard(request); accepted = true; }
            }
            if (!accepted && field.state.record.pendingRequest == pending)
                field.state.record.pendingRequest = 0;
        }
    field.pendingRead = 0;
}

private struct ClipboardRequestIdentity
{
    uint opCall(uint request) const @safe pure nothrow @nogc => request;
}

/// A host that answers reads later: the request goes out, the paste comes back.
@("editor.field.forwardClipboard")
@safe pure nothrow
unittest
{
    import sparkles.input.events : Key, Mods;
    import sparkles.ui.editor.keys : EditorTarget;

    static struct Host
    {
        string written;
        uint asked;
        void clipboard(scope const(char)[] text) { written = text.idup; }
        void readClipboard(uint request) { asked = request; }
    }

    Host host;
    auto field = FieldSetup(EditorTarget.window, true, true).singleLine("abc");
    field.key(KeyEvent(Key.char_, 'a', Mods(ctrl: true)));
    field.key(KeyEvent(Key.char_, 'c', Mods(ctrl: true)));
    field.key(KeyEvent(Key.char_, 'v', Mods(ctrl: true)));
    forwardClipboard(field, host);
    assert(host.written == "abc" && host.asked != 0);
    assert(field.paste("xyz", host.asked).changed && field.text == "xyz");
    assert(!field.paste("late", host.asked).changed, "an answer counts once");
}

/// Host identities may differ from local ones, and declined reads cannot later edit the field.
@("editor.field.forwardClipboard.routedRequests")
@safe pure nothrow unittest
{
    import sparkles.input.events : Key, Mods;
    static struct Host
    {
        uint asked;
        void readClipboard(uint request) @safe pure nothrow @nogc { asked = request; }
    }
    Host host;
    auto field = FieldSetup(EditorTarget.window, true, true).singleLine();
    field.key(KeyEvent(Key.char_, 'v', Mods(ctrl: true)));
    const local = field.pendingRead;
    forwardClipboard(field, host, (uint request) => 77u);
    assert(host.asked == 77 && field.paste("accepted", local).changed);
    field.key(KeyEvent(Key.char_, 'v', Mods(ctrl: true)));
    const cancelled = field.pendingRead;
    forwardClipboard(field, host, (uint request) => 0u);
    assert(host.asked == 77 && !field.paste("declined", cancelled).changed);
    assert(field.text == "accepted");
}

/// A host allocator separates default consumers, and a rejected read invalidates its answer.
@("editor.field.forwardClipboard.hostNamespace")
@safe pure nothrow unittest
{
    import sparkles.input.events : Key, Mods;
    static struct Host
    {
        uint next;
        uint[] requests;
        bool accept = true;
        uint allocateClipboardRequest() @safe pure nothrow @nogc => ++next;
        bool readClipboard(uint request) @safe pure nothrow
        { requests ~= request; return accept; }
    }
    Host host;
    auto first = FieldSetup(EditorTarget.window, true, true).singleLine();
    auto second = FieldSetup(EditorTarget.window, true, true).singleLine();
    const paste = KeyEvent(Key.char_, 'v', Mods(ctrl: true));
    first.key(paste);
    second.key(paste);
    forwardClipboard(first, host);
    forwardClipboard(second, host);
    assert(host.requests == [1u, 2u]);
    assert(!second.paste("wrong", 1).changed);
    assert(first.paste("A", 1).changed && second.paste("B", 2).changed);
    host.accept = false;
    first.key(paste);
    forwardClipboard(first, host);
    assert(!first.paste("rejected", 3).changed && first.text == "A");
}

/// EDI3 through a field: the host reads the preedit from its pool and the
/// committed text arrives as typed text.
@("editor.field.compose")
@safe pure nothrow
unittest
{
    import sparkles.input.events : Key;

    auto field = EditorField.singleLine("a");
    CompositionEvent update;
    update.cursor = 3;
    const r = field.compose(update, "に");
    assert(r.handled && !r.changed && field.state.composition.active);
    assert(r.effects.has(EffectKind.imeArea));
    KeyEvent typed = KeyEvent(Key.char_, '日');
    typed.text = "日";
    assert(field.key(typed).changed && field.text == "a日" && !field.state.composition.active);
    field.compose(update, "x");
    assert(field.key(KeyEvent(Key.escape)).effects.has(EffectKind.cancelComposition));
    assert(field.text == "a日" && !field.state.composition.active);
}

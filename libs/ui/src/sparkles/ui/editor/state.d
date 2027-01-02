/**
The editor's state (`EDT1`): a Regular value advanced only by `step`.

Specification: `docs/specs/ui/editor.md` §2.
*/
module sparkles.ui.editor.state;

import core.time : Duration, MonoTime, msecs;

import sparkles.base.buffer : SharedBuffer;
import sparkles.input.events : CompositionRun, maxCompositionRuns;
import sparkles.text_buffer.change_set : ChangeSet;
import sparkles.text_buffer.history : History;
import sparkles.text_buffer.text : Text;
import sparkles.ui.editor.command : EditKind;
import sparkles.ui.editor.line_edit : IndentOptions;
import sparkles.ui.editor.selection : EditRange, SelectionSet;

/// How an editor behaves.
struct EditorOptions
{
    /// The state never holds a line break; Enter submits (`EDT8`).
    bool singleLine;
    /// `insertTab` and `outdent` edit; otherwise they do nothing and the key
    /// falls through to the application, which moves focus.
    bool tabInserts = true;
    /// Tabs or spaces, the indent width and auto-indent (`EDC12`).
    IndentOptions indent;
    /// The language's line-comment token, such as `//`, or `null` when it
    /// has none: then `toggleLineComment` is a no-op (`EDC13`).
    string lineComment;
    /// Typed insertions and one-grapheme deletions closer than this coalesce
    /// into one undo step (`EDT6`).
    Duration coalesceInterval = 500.msecs;
    /// Typed and inserted text is accepted only when every scalar passes;
    /// `null` accepts everything (`EDU4`: a go-to-line field takes digits).
    bool function(dchar) @safe pure nothrow @nogc accepts;
    /// The most bytes the text may hold; 0 is unbounded. An insertion,
    /// paste or yank that would exceed it is refused whole.
    size_t maxLength;
}

/// A protected range of the text (`EDT10`).
struct ReadOnlySpan
{
    size_t start;
    size_t end;
}

/**
What the step remembers about the commands before this one: enough to
coalesce typing (`EDT6`), join consecutive kills (`EDY2`), cycle yanks
(`EDY3`) and match a clipboard answer to its request (`EDY5`).
*/
struct CommandRecord
{
    /// The previous command's kind and direction.
    EditKind last;
    byte lastDirection;
    /// The previous command was an edit that a like edit may join, and the
    /// ranges and time it left.
    bool coalescible;
    SelectionSet afterEdit;
    MonoTime lastEditTime;
    /// Ranges of the current kill run, or 0 outside one.
    size_t killRun;
    /// The spans the last yank inserted, and how many kills back it was.
    SharedBuffer!(EditRange, 2) yanked;
    size_t yankAge;
    /// The clipboard read awaiting its answer, or 0; the next number to use.
    uint pendingRequest;
    uint nextRequest = 1;
}

/**
An input method's composition in progress (`EDI3`): shown in place of each
range and not part of the text until committed. The preedit is a copy; the
event that carried it names text only until the host's next poll.
*/
struct Composition
{
    /// The preedit; empty when no composition is in progress.
    Text preedit;
    /// The preedit cursor, in bytes from its start.
    size_t cursor;
    /// The preedit's styled runs, in bytes from its start.
    CompositionRun[maxCompositionRuns] runs;
    /// ditto
    ubyte runCount;

    /// A composition is in progress.
    bool active() const scope @safe pure nothrow @nogc => preedit.length != 0;

    /// The styled runs.
    const(CompositionRun)[] styled() const return @safe pure nothrow @nogc
        => runs[0 .. runCount];
}

/**
The edits since a text someone still shows something of, such as its syntax
colours, composed into one change set: `EditorState.trail`. It is kept only
once asked for with `begin`, and dropped past `maxPieces`.
*/
struct EditTrail
{
    /// Every later edit is composed with the whole trail, so one that reaches
    /// more places than this (an edit at 32,768 cursors) ends it: typing after
    /// it must not pay for them.
    enum size_t maxPieces = 1 << 16;

    /// Every edit since `begin` is in `changes`.
    bool kept;
    /// From the text at `begin` to the state's.
    ChangeSet changes;

@safe pure nothrow @nogc:

    /// Start from `text`, the state's now.
    void begin(in Text text)
    {
        kept = true;
        changes = ChangeSet.identity(text.length);
    }

    /// Follow no more edits.
    void stop()
    {
        this = EditTrail.init;
    }

    /// `set` was applied to the state's text.
    package void add(in ChangeSet set)
    {
        if (!kept)
            return;
        if (set.pieces <= maxPieces)
            changes = changes.compose(set);
        if (set.pieces > maxPieces || changes.pieces > maxPieces)
            stop();
    }
}

/// The editor's whole state.
struct EditorState
{
    Text text;
    SelectionSet selection;
    History!SelectionSet history;
    SharedBuffer!(ReadOnlySpan, 1) readOnly;
    Composition composition;
    EditorOptions options;
    CommandRecord record;
    /// The edits since its `begin`; a new text stops it.
    EditTrail trail;

    /// A state holding `text` with a caret at its end.
    static EditorState create(Text text, EditorOptions options = EditorOptions.init,
        MonoTime time = MonoTime.init) @safe pure nothrow @nogc
    {
        EditorState state;
        state.text = text;
        state.options = options;
        state.selection = SelectionSet.caret(text.length);
        state.history = History!SelectionSet(state.selection, text.length, time);
        return state;
    }

    /// ditto
    static EditorState create(scope const(char)[] text,
        EditorOptions options = EditorOptions.init, MonoTime time = MonoTime.init)
        @safe pure nothrow @nogc
        => create(Text(text), options, time);
}

/// The trail composes the edits, and ends at one in too many places rather
/// than make every later edit pay for it.
@("editor.state.trail")
@safe pure nothrow unittest
{
    import sparkles.text_buffer.change_set : ChangeSetStatus, Edit;

    static ChangeSet insertions(size_t length, size_t count)
    {
        auto edits = new Edit[count];
        foreach (i, ref edit; edits)
            edit.from = edit.to = i;
        foreach (ref edit; edits)
            edit.inserted = Text("x");
        ChangeSet set;
        assert(ChangeSet.of(length, edits, set) == ChangeSetStatus.ok);
        return set;
    }

    EditTrail trail;
    trail.add(insertions(5, 1));
    assert(!trail.kept, "nobody asked for it");

    const text = Text("alpha");
    trail.begin(text);
    trail.add(insertions(5, 2));
    trail.add(insertions(7, 1));
    assert(trail.kept && trail.changes.apply(text) == "xxaxlpha");

    enum length = EditTrail.maxPieces;
    foreach (at; [length / 2 - 2, length / 2 + 2])
    {
        trail.begin(Text(new char[length]));
        trail.add(insertions(length, at));
        assert(trail.kept == (at < length / 2));
    }
    assert(trail.changes == ChangeSet.init);
}

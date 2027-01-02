/**
The editor's one transition (`EDT2`):
`step(state, ring, texts, command, context) → (state, ring, effects)`.

The step is weakly pure and deterministic: it reads no clock, clipboard or
layout, only its arguments. `texts` resolves the `TextId`s a command
carries (any type with `withText(id, fn)`, such as a `TextPool`), and
`context` answers the time and the visual-line queries (`isEditContext`).

Specification: `docs/specs/ui/editor.md` §2–5.
*/
module sparkles.ui.editor.step;

import core.time : MonoTime;

import sparkles.base.buffer : SharedBuffer, UniqueBuffer;
import sparkles.base.text.seek : WordSegmentKind, isGraphemeBoundary, nextGraphemeBoundary,
    nextWordSegment, previousBlankDelimited, previousGraphemeBoundary, previousWordSegment;
import sparkles.base.text.unicode_tables : UnicodeProperty, unicodeProperty;
import sparkles.input.events : CompositionRun, TextId;
import sparkles.text_buffer.change_set : ChangeSet, ChangeSetStatus, Edit, PositionMapper;
import sparkles.text_buffer.history : HistoryStatus, HistoryStep;
import sparkles.text_buffer.summary : Affinity, tokenAt;
import sparkles.text_buffer.text : Text;
import sparkles.ui.editor.command : Boundary, EditCommand, EditKind;
import sparkles.ui.editor.context : CaretTarget, clusterCells, LogicalContext, VisualLine, isEditContext;
import sparkles.ui.editor.effect : EditEffect, EditEffects, EffectKind, NoopReason;
import sparkles.ui.editor.kill_ring : KillEntry, KillRing;
import sparkles.ui.editor.line_edit : autoIndentAt, columnOf, indentAt, planIndent, planOutdent,
    planToggleComment, spansLines, touchedLines;
import sparkles.ui.editor.selection : EditRange, SelectionSet;
import sparkles.ui.editor.state : Composition, EditorState, ReadOnlySpan;
import sparkles.ui.geometry : Rect;

/// What one step returns.
struct StepResult
{
    EditorState state;
    KillRing ring;
    EditEffects effects;
    /// The command being run, for the motion lambdas.
    EditCommand cmd;
}

/// Whether `T` resolves input text ids: `texts.withText(id, (scope const(char)[] s) {})`.
enum bool isTextSource(T) = is(typeof((ref T texts, TextId id) {
    texts.withText(id, (scope const(char)[] s) {});
}));

/// Apply `command` to `state` (`EDT2`).
StepResult step(Texts, Context)(EditorState state, KillRing ring, ref scope Texts texts,
    in EditCommand command, ref Context context)
if (isTextSource!Texts && isEditContext!Context)
{
    import core.lifetime : move;

    // The stepper keeps the two addresses only while this call runs; dip1000
    // cannot see that it does not escape, so the borrow is vouched for here.
    auto textsAt = () @trusted { return &texts; }();
    auto contextAt = () @trusted { return &context; }();
    auto s = Stepper!(Texts, Context)(move(state), move(ring), textsAt, contextAt);
    s.run(command);
    return StepResult(move(s.state), move(s.ring), move(s.effects));
}

/**
`step` applied in place. Nonthrowing providers move `state` and `ring` in
and back without copying. Potentially throwing providers use a value copy
and publish only after success, preserving the caller's state on unwinding.
*/
EditEffects stepInPlace(Texts, Context)(ref EditorState state, ref KillRing ring,
    ref scope Texts texts, in EditCommand command, ref Context context)
if (isTextSource!Texts && isEditContext!Context)
{
    import core.lifetime : move;

    StepResult result;
    static if (__traits(compiles, () nothrow {
        cast(void) step(state, ring, texts, command, context);
    }))
        result = step(move(state), move(ring), texts, command, context);
    else
        result = step(state, ring, texts, command, context);
    state = move(result.state);
    ring = move(result.ring);
    return move(result.effects);
}

/**
Replace each of `spans` in `state` as one undoable revision, through the
same commit path as every command (`EDT5`, `EDT6`): the entry point of
`sparkles.ui.editor.search`'s replacements. Spans that would change
protected bytes are dropped and their count is stored in `skipped`.
*/
package(sparkles.ui.editor) EditEffects replaceSpansInPlace(ref EditorState state,
    scope const(Edit)[] spans, MonoTime now, out size_t skipped) @safe pure nothrow @nogc
{
    size_t dropped;
    auto effects = withStepper!((ref s) { dropped = s.replaceSpans(spans); })(state, now);
    skipped = dropped;
    return effects;
}

/// Set `state`'s ranges to `ranges`, snapped and normalized, `primary`
/// naming the primary one; the history is untouched, as for `setRange`.
package(sparkles.ui.editor) EditEffects selectRangesInPlace(ref EditorState state,
    scope const(EditRange)[] ranges, size_t primary, MonoTime now) @safe pure nothrow @nogc
    => withStepper!((ref s) { s.selectRanges(ranges, primary); })(state, now);

private:

/// Run `fn` on a stepper over `state`, then end the command as `run` does:
/// no kill run or yank carries past it, and coalescing stops.
EditEffects withStepper(alias fn)(ref EditorState state, MonoTime now)
{
    import core.lifetime : move;

    static struct NoTexts
    {
        void withText(F)(in TextId, scope F f) const => f("");
    }

    NoTexts texts;
    LogicalContext context;
    context.now = now;
    // As in `step`: the addresses do not outlive this call.
    auto textsAt = () @trusted { return &texts; }();
    auto contextAt = () @trusted { return &context; }();
    auto s = Stepper!(NoTexts, LogicalContext)(move(state), KillRing.init, textsAt, contextAt);
    fn(s);
    state = move(s.state);
    state.record.last = EditKind.none;
    state.record.killRun = 0;
    state.record.yanked = typeof(state.record.yanked).init;
    state.record.yankAge = 0;
    state.record.coalescible = false;
    return move(s.effects);
}

enum Coalesce : ubyte
{
    none,
    typing,
    deleteBack,
    deleteForward,
}

/// One range's edit: replace `[from, to)` with `inserted`.
struct RangeEdit
{
    size_t from;
    size_t to;
    Text inserted;
}

enum Motion : ubyte
{
    grapheme,
    word,
    lineBoundary,
    document,
}

enum Mapping : ubyte
{
    word,
    line,
    wordOfCaret,
}

enum KillSpan : ubyte
{
    word,
    blankWord,
    line,
}

/// Where a range goes after its edit.
enum Placement : ubyte
{
    /// A caret after the inserted text.
    afterInserted,
    /// A caret where the deleted text was.
    atStart,
    /// The inserted text selected (a yank: so `yankPop` can replace it).
    selectInserted,
}

/// A line-wise edit (`EDC12`, `EDC13`).
enum LineEdit : ubyte
{
    indent,
    outdent,
    toggleComment,
}

bool isKill(EditKind kind) @safe pure nothrow @nogc
    => kind == EditKind.killWord || kind == EditKind.killBlankWord
        || kind == EditKind.killToLineBoundary;

bool whiteSpaceAt(in Text text, size_t at) @safe pure nothrow @nogc
{
    if (at >= text.length)
        return false;
    char[4] bytes;
    const n = text.length - at < 4 ? text.length - at : 4;
    text.copyTo(at, at + n, bytes[0 .. n]);
    return unicodeProperty(tokenAt(bytes[0 .. n]).scalar, UnicodeProperty.WSpace);
}

struct Stepper(Texts, Context)
{
    EditorState state;
    KillRing ring;
    Texts* texts;
    Context* context;
    EditEffects effects;
    /// The command being run, for the motion lambdas.
    EditCommand cmd;

    this(EditorState state, KillRing ring, Texts* texts, Context* context)
    {
        import core.lifetime : move;

        this.state = move(state);
        this.ring = move(ring);
        this.texts = texts;
        this.context = context;
    }

    ref const(Text) text() const return => state.text;

    void run(in EditCommand c)
    {
        cmd = c;
        const textBefore = state.text;
        const selectionBefore = state.selection;
        const compositionBefore = state.composition;
        const last = state.record.last;
        const lastDirection = state.record.lastDirection;
        bool keepKillRun;
        bool keepYank;

        // EDI3: any command but composition, motion within the preedit or
        // cancel commits the preedit as typed first.
        if (state.composition.active && !keepsComposition(c))
            commitComposition(state.composition.preedit, last);

        final switch (c.kind)
        {
        case EditKind.none:
            break;
        case EditKind.insertText:
            static if (__traits(hasMember, Texts, "withTextAt"))
                insertEach(c.text, last);
            else
            {
                // Typed text during a composition is the input method's commit.
                if (state.composition.active)
                    commitComposition(resolve(c.text), last);
                else
                    insertText(resolve(c.text), c.paste,
                        c.paste ? Coalesce.none : Coalesce.typing, last);
            }
            break;
        case EditKind.insertNewline:
            if (state.options.singleLine)
                effects.put(EditEffect(EffectKind.submit));
            else if (state.options.indent.autoIndent)
                insertNewlineIndented(last);
            else
                insertText(Text("\n"), false, Coalesce.none, last);
            break;
        case EditKind.insertTab:
            if (!state.options.tabInserts)
                break;
            if (!state.options.singleLine && spansLines(text, state.selection))
                editLines(LineEdit.indent, last);
            else
                insertIndent(last);
            break;
        case EditKind.outdent:
            if (state.options.tabInserts)
                editLines(LineEdit.outdent, last);
            break;
        case EditKind.toggleLineComment:
            if (state.options.lineComment.length == 0)
                effects.put(noop(NoopReason.noLineComment));
            else
                editLines(LineEdit.toggleComment, last);
            break;
        case EditKind.moveGrapheme:
            if (state.composition.active)
                movePreeditCursor(c.direction);
            else
                moveEach(Motion.grapheme, c.extend);
            break;
        case EditKind.deleteGrapheme:
            deleteGrapheme(c.direction, last, lastDirection);
            break;
        case EditKind.moveWord:
            moveEach(Motion.word, c.extend);
            break;
        case EditKind.killWord:
            kill(KillSpan.word, cmd.direction < 0, last);
            keepKillRun = true;
            break;
        case EditKind.killBlankWord:
            kill(KillSpan.blankWord, true, last);
            keepKillRun = true;
            break;
        case EditKind.moveLineBoundary:
            moveEach(Motion.lineBoundary, c.extend);
            break;
        case EditKind.killToLineBoundary:
            kill(KillSpan.line, c.boundary == Boundary.start, last);
            keepKillRun = true;
            break;
        case EditKind.moveLine:
        case EditKind.movePage:
            if (state.options.singleLine)
            {
                effects.put(noop(NoopReason.singleLine));
                break;
            }
            const steps = c.kind == EditKind.moveLine ? 1 : context.viewportLines;
            moveVertical(c.direction, steps, c.extend);
            break;
        case EditKind.moveDocument:
            moveEach(Motion.document, c.extend);
            break;
        case EditKind.selectAll:
            setSelection(SelectionSet.single(EditRange(0, text.length)));
            break;
        case EditKind.selectWord:
            mapEach(Mapping.word);
            break;
        case EditKind.selectLine:
            mapEach(Mapping.line);
            break;
        case EditKind.collapseToPrimary:
            collapseToPrimary();
            break;
        case EditKind.setRange:
            setSelection(SelectionSet.single(EditRange(clampSnap(c.a, Affinity.before),
                clampSnap(c.b, Affinity.before))));
            break;
        case EditKind.addNextOccurrence:
            addNextOccurrence(false);
            break;
        case EditKind.skipOccurrence:
            addNextOccurrence(true);
            break;
        case EditKind.selectAllOccurrences:
            selectAllOccurrences();
            break;
        case EditKind.addCursorVertical:
            addCursorVertical(c.direction);
            break;
        case EditKind.splitIntoLines:
            splitIntoLines();
            break;
        case EditKind.addRangeAt:
            addRangeAt(c.a);
            break;
        case EditKind.removeRangeAt:
            removeRangeAt(c.a);
            break;
        case EditKind.columnSelect:
            columnSelect(c.a, c.b);
            break;
        case EditKind.undo:
            travel(state.history.undo(), NoopReason.nothingToUndo);
            break;
        case EditKind.redo:
            travel(state.history.redo(), NoopReason.nothingToRedo);
            break;
        case EditKind.earlier:
            travel(state.history.earlier(c.a), NoopReason.nothingToUndo);
            break;
        case EditKind.later:
            travel(state.history.later(c.a), NoopReason.nothingToRedo);
            break;
        case EditKind.yank:
            yank();
            keepYank = true;
            break;
        case EditKind.yankPop:
            keepYank = yankPop(last);
            break;
        case EditKind.copy:
            copy();
            break;
        case EditKind.cut:
            if (copy())
                deleteRanges(Coalesce.none, last);
            break;
        case EditKind.paste:
            paste();
            break;
        case EditKind.pasteAnswer:
            pasteAnswer(c.request, c.text, last);
            break;
        case EditKind.compose:
            compose(c);
            break;
        case EditKind.commitComposition:
            commitComposition(resolve(c.text), last);
            break;
        case EditKind.submit:
            effects.put(EditEffect(EffectKind.submit));
            break;
        case EditKind.escape:
            if (state.composition.active)
                cancelComposition();
            else if (state.selection.length > 1 || !state.selection.primary.empty)
                collapseToPrimary();
            else
                effects.put(EditEffect(EffectKind.cancel));
            break;
        case EditKind.cancel:
            if (state.composition.active)
                cancelComposition();
            else
                effects.put(EditEffect(EffectKind.cancel));
            break;
        case EditKind.blur:
            state.record.pendingRequest = 0;
            break;
        }

        // EDT5: a command that changed nothing says why.
        const composed = state.composition != compositionBefore;
        if (effects.length == 0 && state.text == textBefore && state.selection == selectionBefore
            && !composed && c.kind != EditKind.blur && c.kind != EditKind.none)
            effects.put(noop(NoopReason.nothingToDo));

        // EDI6: the input method's candidates follow the caret.
        static if (__traits(hasMember, Context, "caretArea"))
            if (composed || state.selection.primary != selectionBefore.primary)
                effects.put(EditEffect(EffectKind.imeArea, area: imeArea()));

        state.record.last = c.kind;
        state.record.lastDirection = c.direction;
        if (!keepKillRun)
            state.record.killRun = 0;
        if (!keepYank)
        {
            state.record.yanked = typeof(state.record.yanked).init;
            state.record.yankAge = 0;
        }
        // EDT6: anything but an edit ends a run of coalescing edits.
        if (state.text == textBefore)
            state.record.coalescible = false;
    }

    static EditEffect noop(NoopReason reason) => EditEffect(EffectKind.noop, reason);

    Text resolve(TextId id)
    {
        Text result;
        texts.withText(id, (scope const(char)[] bytes) { result = Text(bytes); });
        return result;
    }

    // ------------------------------------------------------------ positions

    /// `p` moved to a grapheme boundary of the current text (`EDT3`).
    size_t snap(size_t p, Affinity affinity) const
    {
        if (p >= text.length)
            return text.length;
        if (isGraphemeBoundary(text, p))
            return p;
        return affinity == Affinity.before ? previousGraphemeBoundary(text, p)
            : nextGraphemeBoundary(text, p);
    }

    size_t clampSnap(size_t p, Affinity affinity) const
        => snap(p > text.length ? text.length : p, affinity);

    /// A selection with every endpoint snapped, then normalized.
    SelectionSet normalized(scope const(EditRange)[] ranges, size_t primary) const
    {
        SharedBuffer!(EditRange, 4) snapped;
        foreach (r; ranges)
        {
            EditRange s = r;
            s.anchor = snap(r.anchor, r.forward ? Affinity.before : Affinity.after);
            s.head = snap(r.head, r.affinity);
            snapped.put(s);
        }
        return SelectionSet.of(snapped[], primary);
    }

    void setSelection(SelectionSet selection)
    {
        state.selection = normalized(selection.ranges, selection.primaryIndex);
    }

    // --------------------------------------------------------------- motion

    /// Every range's head moved by `motion`; the anchor follows unless
    /// `extend`. A goal column is kept only by vertical motion.
    void moveEach(Motion motion, bool extend)
    {
        SharedBuffer!(EditRange, 4) moved;
        foreach (r; state.selection.ranges)
        {
            const next = caretTarget(motion, r, extend);
            moved.put(EditRange(extend ? r.anchor : next.position, next.position, next.affinity));
        }
        state.selection = normalized(moved[], state.selection.primaryIndex);
    }

    CaretTarget caretTarget(Motion motion, in EditRange range, bool extend)
    {
        static if (is(typeof(context.horizontalCaret(text, range, cmd.direction, extend)) == CaretTarget))
            if (motion == Motion.grapheme)
                return context.horizontalCaret(text, range, cmd.direction, extend);
        static if (is(typeof(context.lineBoundaryCaret(text, range.head, range.affinity, cmd.boundary)) == CaretTarget))
            if (motion == Motion.lineBoundary)
                return context.lineBoundaryCaret(text, range.head, range.affinity, cmd.boundary);
        return CaretTarget(target(motion, range));
    }

    size_t target(Motion motion, in EditRange r)
    {
        final switch (motion)
        {
        case Motion.grapheme:
            return graphemeTarget(r, cmd.direction, cmd.extend);
        case Motion.word:
            return wordTarget(r.head, cmd.direction);
        case Motion.lineBoundary:
            return lineBoundaryTarget(r.head, cmd.boundary);
        case Motion.document:
            return cmd.boundary == Boundary.start ? 0 : text.length;
        }
    }

    /// Every range replaced by its `mapping`.
    void mapEach(Mapping mapping)
    {
        SharedBuffer!(EditRange, 4) mapped;
        foreach (r; state.selection.ranges)
        {
            final switch (mapping)
            {
            case Mapping.word:
                mapped.put(wordAround(r.head));
                break;
            case Mapping.line:
                mapped.put(lineAround(r.head));
                break;
            case Mapping.wordOfCaret:
                mapped.put(r.empty ? wordAround(r.head) : r);
                break;
            }
        }
        state.selection = normalized(mapped[], state.selection.primaryIndex);
    }

    size_t graphemeTarget(in EditRange r, int direction, bool extend) const
    {
        // EDC2: moving a non-empty range collapses it instead.
        if (!extend && !r.empty)
            return direction < 0 ? r.start : r.end;
        return direction < 0 ? previousGraphemeBoundary(text, r.head)
            : nextGraphemeBoundary(text, r.head);
    }

    /// EDC3: skip segments that are not words, then one word.
    size_t wordTarget(size_t p, int direction) const
    {
        if (direction > 0)
        {
            while (p < text.length)
            {
                const segment = nextWordSegment(text, p);
                p = segment.end;
                if (segment.kind == WordSegmentKind.word)
                    break;
            }
            return p;
        }
        while (p > 0)
        {
            const segment = previousWordSegment(text, p);
            p = segment.start;
            if (segment.kind == WordSegmentKind.word)
                break;
        }
        return p;
    }

    VisualLine lineAt(size_t p) => context.lineAt(text, p, Affinity.before);

    size_t firstNonBlank(VisualLine line)
    {
        size_t p = line.start;
        while (p < line.end && whiteSpaceAt(text, p))
            p = nextGraphemeBoundary(text, p);
        return p;
    }

    /// EDC4: line start, toggling to the first non-blank when already there.
    size_t lineBoundaryTarget(size_t p, Boundary boundary)
    {
        const line = lineAt(p);
        if (boundary == Boundary.end)
            return line.end;
        return p == line.start ? firstNonBlank(line) : line.start;
    }

    /// EDC4: where a line kill from `p` ends; the line break itself when `p`
    /// is already at the boundary.
    size_t killLineTarget(size_t p, Affinity affinity, Boundary boundary)
    {
        // A caret at a soft wrap kills on the row it is drawn on.
        const line = context.lineAt(text, p, affinity);
        if (boundary == Boundary.end)
        {
            if (p < line.end)
                return line.end;
            VisualLine below;
            return context.lineBelow(text, line, below) ? below.start : p;
        }
        if (p > line.start)
            return line.start;
        VisualLine above;
        return context.lineAbove(text, line, above) ? above.end : p;
    }

    void moveVertical(int direction, size_t steps, bool extend)
    {
        SharedBuffer!(EditRange, 4) moved;
        foreach (r; state.selection.ranges)
        {
            // A layout distinguishes a soft wrap's two sides by affinity.
            auto line = context.lineAt(text, r.head, r.affinity);
            size_t goal = r.goal;
            if (goal == EditRange.noGoal)
            {
                static if (is(typeof(context.caretColumn(text, line, CaretTarget.init)) : size_t))
                    goal = context.caretColumn(text, line, CaretTarget(r.head, r.affinity));
                else
                    goal = context.columnOf(text, line, r.head);
            }
            size_t head = r.head;
            Affinity affinity = Affinity.before;
            foreach (_; 0 .. steps)
            {
                VisualLine next;
                const found = direction < 0 ? context.lineAbove(text, line, next)
                    : context.lineBelow(text, line, next);
                if (!found)
                {
                    head = direction < 0 ? 0 : text.length;
                    affinity = direction < 0 ? Affinity.after : Affinity.before;
                    break;
                }
                line = next;
                static if (is(typeof(context.caretAt(text, line, goal)) == CaretTarget))
                {
                    const at = context.caretAt(text, line, goal);
                    head = at.position;
                    affinity = at.affinity;
                }
                else
                    head = context.positionAt(text, line, goal);
            }
            static if (!is(typeof(context.caretAt(text, line, goal)) == CaretTarget))
                affinity = Affinity.before;
            auto range = EditRange(extend ? r.anchor : head, head, affinity);
            range.goal = goal;
            moved.put(range);
        }
        state.selection = normalized(moved[], state.selection.primaryIndex);
    }

    // ------------------------------------------------------------ selection

    EditRange wordAround(size_t p) const
    {
        const forward = nextWordSegment(text, p);
        if (forward.kind == WordSegmentKind.word && forward.start < forward.end)
            return EditRange(forward.start, forward.end);
        const backward = previousWordSegment(text, p);
        if (backward.kind == WordSegmentKind.word && backward.start < backward.end)
            return EditRange(backward.start, backward.end);
        return forward.start < forward.end ? EditRange(forward.start, forward.end)
            : EditRange(backward.start, backward.end);
    }

    EditRange lineAround(size_t p) const
    {
        const line = text.lineOf(p);
        const end = line + 1 < text.lineCount ? text.lineStart(line + 1) : text.length;
        return EditRange(text.lineStart(line), end);
    }

    void collapseToPrimary()
    {
        const primary = state.selection.primary;
        if (state.selection.length > 1)
            state.selection = SelectionSet.single(primary);
        else if (!primary.empty)
            state.selection = SelectionSet.caret(primary.head);
    }

    // ------------------------------------------------------ multiple cursors

    bool wholeWord(in EditRange r) const
    {
        if (r.empty)
            return false;
        const segment = nextWordSegment(text, r.start);
        return segment.kind == WordSegmentKind.word && segment.start == r.start
            && segment.end == r.end;
    }

    /// The first occurrence of the primary range's text starting at or
    /// after `from`, wrapping, not already selected; `false` with no match.
    bool findOccurrence(size_t from, out EditRange found)
    {
        const primary = state.selection.primary;
        const needle = text.slice(primary.start, primary.end);
        const whole = wholeWord(primary);
        size_t[2] starts = [from, 0];
        size_t[2] limits = [text.length, from];
        foreach (pass; 0 .. 2)
        {
            size_t at = starts[pass];
            while (true)
            {
                const match = find(needle, at, limits[pass]);
                if (match == size_t.max)
                    break;
                const candidate = EditRange(match, match + needle.length);
                if (!selected(candidate) && (!whole || wholeWord(candidate)))
                {
                    found = candidate;
                    return true;
                }
                at = match + 1;
            }
        }
        return false;
    }

    bool selected(in EditRange candidate) const
    {
        foreach (r; state.selection.ranges)
            if (r.start == candidate.start && r.end == candidate.end)
                return true;
        return false;
    }

    /// Start of the first occurrence of `needle` starting in `[from, limit)`.
    size_t find(in Text needle, size_t from, size_t limit) const
    {
        const n = needle.length;
        if (n == 0 || n > text.length)
            return size_t.max;
        // Knuth–Morris–Pratt over the text's chunks.
        SharedBuffer!(char, 32) pattern;
        foreach (chunk; needle.chunks)
            pattern.put(chunk.bytes);
        const p = pattern[];
        SharedBuffer!(size_t, 32) failure;
        foreach (_; 0 .. n)
            failure.put(0);
        auto fail = failure[];
        for (size_t i = 1, k = 0; i < n; ++i)
        {
            while (k && p[i] != p[k])
                k = fail[k - 1];
            if (p[i] == p[k])
                ++k;
            fail[i] = k;
        }
        if (from >= text.length || from >= limit)
            return size_t.max;
        size_t matched;
        foreach (chunk; text.chunks(from))
        {
            foreach (j, ch; chunk.bytes)
            {
                const at = chunk.start + j;
                if (at < from)
                    continue;
                if (at + 1 >= limit + n)
                    return size_t.max; // any match ending here starts past the limit
                while (matched && ch != p[matched])
                    matched = fail[matched - 1];
                if (ch == p[matched])
                    ++matched;
                if (matched == n)
                {
                    const start = at + 1 - n;
                    // A match must not split a cluster at either end.
                    if (isGraphemeBoundary(text, start) && isGraphemeBoundary(text, at + 1))
                        return start;
                    matched = fail[matched - 1];
                }
            }
        }
        return size_t.max;
    }

    void addNextOccurrence(bool skip)
    {
        // A caret first selects its word.
        bool anyCaret;
        foreach (r; state.selection.ranges)
            anyCaret = anyCaret || r.empty;
        if (anyCaret)
        {
            mapEach(Mapping.wordOfCaret);
            return;
        }
        size_t after;
        foreach (r; state.selection.ranges)
            if (r.end > after)
                after = r.end;
        EditRange found;
        if (!findOccurrence(after, found))
        {
            effects.put(noop(NoopReason.noMatch));
            return;
        }
        SharedBuffer!(EditRange, 4) next;
        foreach (i, r; state.selection.ranges)
            if (!skip || i != state.selection.primaryIndex)
                next.put(r);
        next.put(found);
        state.selection = normalized(next[], next.length - 1);
    }

    void selectAllOccurrences()
    {
        const primary = state.selection.primary;
        if (primary.empty)
        {
            mapEach(Mapping.wordOfCaret);
            if (state.selection.primary.empty)
                return;
        }
        const p = state.selection.primary;
        const needle = text.slice(p.start, p.end);
        const whole = wholeWord(p);
        SharedBuffer!(EditRange, 4) all;
        size_t primaryAt;
        for (size_t at = 0;;)
        {
            const match = find(needle, at, text.length);
            if (match == size_t.max)
                break;
            const candidate = EditRange(match, match + needle.length);
            if (!whole || wholeWord(candidate))
            {
                if (match == p.start)
                    primaryAt = all.length;
                all.put(candidate);
            }
            at = match + 1;
        }
        state.selection = normalized(all[], primaryAt);
    }

    /// A visual line's width in the layout's unit: its widest caret column,
    /// which in a right-to-left row is not its logical end's.
    size_t lineCells(VisualLine line)
    {
        static if (is(typeof(context.lineCells(text, line)) : size_t))
            return context.lineCells(text, line);
        else
            return context.columnOf(text, line, line.end);
    }

    void addCursorVertical(int direction)
    {
        const ranges = state.selection.ranges;
        const from = direction < 0 ? ranges[0] : ranges[$ - 1];
        auto line = context.lineAt(text, from.head, from.affinity);
        const goal = from.goal != EditRange.noGoal ? from.goal : context.columnOf(text, line, from.head);
        while (true)
        {
            VisualLine next;
            const found = direction < 0 ? context.lineAbove(text, line, next)
                : context.lineBelow(text, line, next);
            if (!found)
            {
                effects.put(noop(NoopReason.nothingToDo));
                return;
            }
            line = next;
            // Skip lines too short to reach the goal column.
            if (lineCells(line) < goal)
                continue;
            auto caret = EditRange.caret(context.positionAt(text, line, goal));
            caret.goal = goal;
            SharedBuffer!(EditRange, 4) next2;
            foreach (r; ranges)
                next2.put(r);
            next2.put(caret);
            state.selection = normalized(next2[], next2.length - 1);
            return;
        }
    }

    void splitIntoLines()
    {
        SharedBuffer!(EditRange, 4) split;
        size_t primary;
        foreach (i, r; state.selection.ranges)
        {
            if (i == state.selection.primaryIndex)
                primary = split.length;
            if (r.empty)
            {
                split.put(r);
                continue;
            }
            const first = text.lineOf(r.start);
            const last = text.lineOf(r.end);
            foreach (line; first .. last + 1)
            {
                const start = line == first ? r.start : text.lineStart(line);
                const end = line == last ? r.end : text.lineEnd(line);
                if (line == last && end == start && line != first)
                    continue; // a range ending at a line start covers no more of it
                split.put(EditRange(start, end));
            }
        }
        state.selection = normalized(split[], primary);
    }

    void addRangeAt(size_t position)
    {
        SharedBuffer!(EditRange, 4) next;
        foreach (r; state.selection.ranges)
            next.put(r);
        next.put(EditRange.caret(clampSnap(position, Affinity.before)));
        state.selection = normalized(next[], next.length - 1);
    }

    void removeRangeAt(size_t position)
    {
        const ranges = state.selection.ranges;
        if (ranges.length < 2)
            return;
        SharedBuffer!(EditRange, 4) next;
        size_t primary = state.selection.primaryIndex;
        bool removed;
        foreach (i, r; ranges)
        {
            if (!removed && position >= r.start && position <= r.end)
            {
                removed = true;
                if (i < primary)
                    --primary;
                else if (i == primary)
                    primary = 0;
                continue;
            }
            next.put(r);
        }
        if (removed)
            state.selection = normalized(next[], primary < next.length ? primary : next.length - 1);
    }

    void columnSelect(size_t from, size_t to)
    {
        from = clampSnap(from, Affinity.before);
        to = clampSnap(to, Affinity.before);
        auto line = lineAt(from);
        const target = lineAt(to);
        const fromColumn = context.columnOf(text, line, from);
        const toColumn = context.columnOf(text, target, to);
        const down = to >= from;
        SharedBuffer!(EditRange, 4) ranges;
        while (true)
        {
            ranges.put(EditRange(context.positionAt(text, line, fromColumn),
                context.positionAt(text, line, toColumn)));
            if (line == target)
                break;
            VisualLine next;
            if (!(down ? context.lineBelow(text, line, next) : context.lineAbove(text, line, next)))
                break;
            line = next;
        }
        state.selection = normalized(ranges[], ranges.length - 1);
    }

    // -------------------------------------------------------------- editing

    /// Text as the options allow it: line breaks become spaces in
    /// single-line mode (`EDT8`); `null` when a scalar is not accepted.
    bool admit(ref Text inserted)
    {
        if (state.options.accepts !is null)
        {
            foreach (chunk; inserted.chunks)
                for (size_t i; i < chunk.bytes.length;)
                {
                    const token = tokenAt(chunk.bytes[i .. $]);
                    if (!state.options.accepts(token.scalar))
                        return false;
                    i += token.length;
                }
        }
        if (!state.options.singleLine)
            return true;
        bool hasBreak;
        foreach (chunk; inserted.chunks)
            foreach (ch; chunk.bytes)
                hasBreak = hasBreak || ch == '\n' || ch == '\r';
        if (!hasBreak)
            return true;
        SharedBuffer!(char, 64) flat;
        bool afterCr;
        foreach (chunk; inserted.chunks)
            foreach (ch; chunk.bytes)
            {
                if (ch == '\n' && afterCr)
                {
                    afterCr = false;
                    continue; // CR LF is one break
                }
                afterCr = ch == '\r';
                flat.put(ch == '\n' || ch == '\r' ? ' ' : ch);
            }
        inserted = Text(flat[]);
        return true;
    }

    /// The parts `text` gives each range (`EDY4`): one line per range when the
    /// counts match, else the whole text to every range.
    void distribute(in Text whole, ref UniqueBuffer!(Text, 4) parts)
    {
        const n = state.selection.length;
        if (n > 1)
        {
            // Split on line breaks, dropping one trailing break.
            SharedBuffer!(size_t, 8) cuts; // start of each line, then the end
            size_t end = whole.length;
            if (end && whole.byteAt(end - 1) == '\n')
                end -= end >= 2 && whole.byteAt(end - 2) == '\r' ? 2 : 1;
            else if (end && whole.byteAt(end - 1) == '\r')
                end -= 1;
            cuts.put(0);
            for (size_t i; i < end; ++i)
            {
                const ch = whole.byteAt(i);
                if (ch == '\n' || (ch == '\r' && !(i + 1 < end && whole.byteAt(i + 1) == '\n')))
                    cuts.put(i + 1);
            }
            if (cuts.length == n)
            {
                foreach (i; 0 .. n)
                {
                    size_t stop = i + 1 < n ? cuts[i + 1] - 1 : end;
                    if (i + 1 < n && stop > cuts[i] && whole.byteAt(stop - 1) == '\r')
                        --stop;
                    parts.put(whole.slice(cuts[i], stop));
                }
                return;
            }
        }
        foreach (i; 0 .. n)
            parts.put(whole.slice(0, whole.length));
    }

    /// Whether `edits` leave the text within `maxLength`; when not, the
    /// insertion is refused whole with a no-op.
    bool fits(scope const(RangeEdit)[] edits)
    {
        if (state.options.maxLength == 0)
            return true;
        size_t length = text.length;
        foreach (ref e; edits)
            length = length - (e.to - e.from) + e.inserted.length;
        if (length <= state.options.maxLength)
            return true;
        effects.put(noop(NoopReason.nothingToDo));
        return false;
    }

    void insertText(Text inserted, bool paste, Coalesce coalesce, EditKind last)
    {
        if (!admit(inserted))
        {
            effects.put(noop(NoopReason.nothingToDo));
            return;
        }
        if (inserted.length == 0 && allEmpty)
            return;
        UniqueBuffer!(RangeEdit, 4) edits;
        const ranges = state.selection.ranges;
        if (paste)
        {
            UniqueBuffer!(Text, 4) parts;
            distribute(inserted, parts);
            foreach (i, r; ranges)
                edits.put(RangeEdit(r.start, r.end, parts[i]));
        }
        else
            foreach (r; ranges)
                edits.put(RangeEdit(r.start, r.end, inserted));
        if (fits(edits[]))
            applyEdits(edits[], Placement.afterInserted, coalesce, last);
    }

    /// Position-aware input providers compute generic inserted text, not command semantics.
    void insertEach(TextId id, EditKind last)
    {
        static if (__traits(hasMember, Texts, "withTextAt"))
        {
            UniqueBuffer!(RangeEdit, 4) edits;
            foreach (range; state.selection.ranges)
            {
                Text inserted;
                texts.withTextAt(id, text, range.head,
                    (scope const(char)[] bytes) { inserted = Text(bytes); });
                if (!admit(inserted))
                {
                    effects.put(noop(NoopReason.nothingToDo));
                    return;
                }
                edits.put(RangeEdit(range.start, range.end, inserted));
            }
            if (fits(edits[])) applyEdits(edits[], Placement.afterInserted, Coalesce.none, last);
        }
    }

    bool allEmpty() const
    {
        foreach (r; state.selection.ranges)
            if (!r.empty)
                return false;
        return true;
    }

    void deleteGrapheme(int direction, EditKind last, byte lastDirection)
    {
        UniqueBuffer!(RangeEdit, 4) edits;
        const single = allEmpty;
        foreach (r; state.selection.ranges)
        {
            if (!r.empty)
                edits.put(RangeEdit(r.start, r.end));
            else if (direction < 0)
                edits.put(RangeEdit(previousGraphemeBoundary(text, r.head), r.head));
            else
                edits.put(RangeEdit(r.head, nextGraphemeBoundary(text, r.head)));
        }
        const coalesce = !single ? Coalesce.none
            : direction < 0 ? Coalesce.deleteBack : Coalesce.deleteForward;
        applyEdits(edits[], Placement.atStart, coalesce, last);
    }

    void deleteRanges(Coalesce coalesce, EditKind last)
    {
        UniqueBuffer!(RangeEdit, 4) edits;
        foreach (r; state.selection.ranges)
            edits.put(r.empty ? RangeEdit(r.head, r.head) : RangeEdit(r.start, r.end));
        applyEdits(edits[], Placement.atStart, coalesce, last);
    }

    /// EDC12: a line break and the leading blanks of each range's line, up
    /// to the range's start.
    void insertNewlineIndented(EditKind last)
    {
        UniqueBuffer!(RangeEdit, 4) edits;
        foreach (r; state.selection.ranges)
        {
            Text inserted = Text("\n").append(autoIndentAt(text, r.start));
            if (!admit(inserted))
            {
                effects.put(noop(NoopReason.nothingToDo));
                return;
            }
            edits.put(RangeEdit(r.start, r.end, inserted));
        }
        if (fits(edits[]))
            applyEdits(edits[], Placement.afterInserted, Coalesce.none, last);
    }

    /// EDC12: each range replaced by one indent level at its column.
    void insertIndent(EditKind last)
    {
        const options = state.options.indent;
        UniqueBuffer!(RangeEdit, 4) edits;
        foreach (r; state.selection.ranges)
        {
            const lineStart = text.lineStart(text.lineOf(r.start));
            Text inserted = indentAt(columnOf(text, lineStart, r.start, options.stop), options);
            if (!admit(inserted))
            {
                effects.put(noop(NoopReason.nothingToDo));
                return;
            }
            edits.put(RangeEdit(r.start, r.end, inserted));
        }
        if (fits(edits[]))
            applyEdits(edits[], Placement.afterInserted, Coalesce.none, last);
    }

    /// Whether `line` shares a byte with a protected span.
    bool protectedLine(size_t line) const
    {
        const start = text.lineStart(line);
        const end = text.lineEnd(line);
        foreach (span; state.readOnly[])
        {
            if (span.start >= span.end)
                continue;
            if (start < end ? start < span.end && span.start < end
                : span.start <= start && start < span.end)
                return true;
        }
        return false;
    }

    /**
    EDC12, EDC13: edit every line the selection touches as one change set
    and one revision. A plan that would edit a line sharing a byte with a
    protected span is refused whole, with `rejectedReadOnly`. A caret, and a
    range's end, stay after text inserted where they are; a range's start
    stays before it, so a selection of whole lines keeps covering them.
    */
    void editLines(LineEdit which, EditKind last)
    {
        SharedBuffer!(size_t, 8) lines;
        touchedLines(text, state.selection, lines);
        UniqueBuffer!(Edit, 4) edits;
        final switch (which)
        {
        case LineEdit.indent:
            planIndent(text, lines[], state.options.indent, edits);
            break;
        case LineEdit.outdent:
            planOutdent(text, lines[], state.options.indent, edits);
            break;
        case LineEdit.toggleComment:
            planToggleComment(text, lines[], state.options.lineComment, state.options.indent,
                edits);
            break;
        }
        if (edits.length == 0)
            return;
        size_t length = text.length;
        foreach (ref e; edits[])
        {
            if (protectedLine(text.lineOf(e.from)))
            {
                effects.put(EditEffect(EffectKind.rejectedReadOnly));
                return;
            }
            if (e.inserted.length && !admit(e.inserted))
            {
                effects.put(noop(NoopReason.nothingToDo));
                return;
            }
            length = length - (e.to - e.from) + e.inserted.length;
        }
        if (state.options.maxLength && length > state.options.maxLength)
        {
            effects.put(noop(NoopReason.nothingToDo));
            return;
        }
        ChangeSet set;
        const status = ChangeSet.of(text.length, edits[], set);
        assert(status == ChangeSetStatus.ok);
        SelectionSet before = state.selection;
        const inverse = set.invert(text);
        SharedBuffer!(EditRange, 4) mapped;
        auto mapper = set.mapper;
        foreach (r; before.ranges)
        {
            EditRange m = r;
            m.anchor = mapper.mapPos(r.anchor, r.empty || !r.forward ? Affinity.after : Affinity.before);
            m.head = mapper.mapPos(r.head, r.empty || r.forward ? Affinity.after : Affinity.before);
            m.goal = EditRange.noGoal;
            mapped.put(m);
        }
        state.trail.add(set);
        state.text = set.apply(text);
        state.selection = normalized(mapped[], before.primaryIndex);
        mapReadOnly(set);
        record(set, inverse, before, Coalesce.none, last);
        effects.put(EditEffect(EffectKind.changed, changes: set));
        effects.put(EditEffect(EffectKind.scrollToPrimary));
    }

    /// Read-only spans follow the text; their edges let edits in.
    void mapReadOnly(in ChangeSet set)
    {
        if (state.readOnly.length == 0)
            return;
        auto mapper = set.mapper;
        foreach (ref span; state.readOnly[])
            span = ReadOnlySpan(mapper.mapPos(span.start, Affinity.after),
                mapper.mapPos(span.end, Affinity.before));
    }

    /// `true` when an edit at `[from, to)` would change protected bytes.
    bool protectedEdit(in RangeEdit e) const
    {
        foreach (span; state.readOnly[])
        {
            if (e.from < span.end && e.to > span.start)
                return true; // deletes protected bytes
            if (e.from == e.to && e.from > span.start && e.from < span.end)
                return true; // inserts strictly inside
        }
        return false;
    }

    /**
    EDT5: one change set from every range's edit, every range mapped
    through it, one history revision (or an amended one), and the effects.
    `edits` is in range order, one per range of the selection.
    */
    void applyEdits(scope RangeEdit[] edits, Placement placement, Coalesce coalesce, EditKind last)
    {
        UniqueBuffer!(Edit, 4) kept;
        SharedBuffer!(bool, 4) dropped;
        bool rejected;
        bool changes;
        foreach (e; edits)
        {
            const blocked = protectedEdit(e);
            rejected = rejected || blocked;
            dropped.put(blocked);
            if (!blocked)
            {
                kept.put(Edit(e.from, e.to, e.inserted));
                changes = changes || e.from != e.to || e.inserted.length;
            }
        }
        if (rejected)
            effects.put(EditEffect(EffectKind.rejectedReadOnly));
        if (!changes)
            return;
        ChangeSet set;
        const status = ChangeSet.of(text.length, kept[], set);
        assert(status == ChangeSetStatus.ok);
        SelectionSet before = state.selection;
        const inverse = set.invert(text);

        // Every range through the change: an edited range by its placement,
        // any other by its endpoints.
        SharedBuffer!(EditRange, 4) mapped;
        SharedBuffer!(EditRange, 2) inserted;
        auto mapper = set.mapper;
        foreach (i, r; before.ranges)
        {
            if (i < edits.length && !dropped[i])
            {
                const e = edits[i];
                const start = mapper.mapPos(e.from, Affinity.before);
                const end = mapper.mapPos(e.to, Affinity.after);
                final switch (placement)
                {
                case Placement.afterInserted:
                    mapped.put(EditRange.caret(end));
                    break;
                case Placement.atStart:
                    mapped.put(EditRange.caret(start));
                    break;
                case Placement.selectInserted:
                    mapped.put(EditRange.caret(end));
                    inserted.put(EditRange(start, end));
                    break;
                }
            }
            else
                mapped.put(mapThrough(mapper, r));
        }
        if (placement == Placement.selectInserted)
            state.record.yanked = inserted;
        commitChange(set, inverse, before, mapped[], coalesce, last);
    }

    /// `r` carried through `set`'s change by its endpoints; its goal column is dropped.
    static EditRange mapThrough(ref PositionMapper set, in EditRange r)
    {
        EditRange m = r;
        m.anchor = set.mapPos(r.anchor, r.forward ? Affinity.before : Affinity.after);
        m.head = set.mapPos(r.head, r.affinity);
        m.goal = EditRange.noGoal;
        return m;
    }

    /// Apply `set`, take `mapped` as the new ranges, carry the read-only
    /// spans along, and record one revision with its effects.
    void commitChange(ref ChangeSet set, in ChangeSet inverse, SelectionSet before,
        scope const(EditRange)[] mapped, Coalesce coalesce, EditKind last)
    {
        state.trail.add(set);
        state.text = set.apply(text);
        state.selection = normalized(mapped, before.primaryIndex);
        mapReadOnly(set);
        record(set, inverse, before, coalesce, last);
        effects.put(EditEffect(EffectKind.changed, changes: set));
        effects.put(EditEffect(EffectKind.scrollToPrimary));
    }

    /**
    Replace each of `spans` (in source coordinates, in any order) as one
    revision: the search's replacements (`EDS4`). A span that would change
    protected bytes is dropped, and counted in the result (`EDT10`); every
    range is carried through by its endpoints. A composition in progress is
    committed first, as any other edit commits it.
    */
    size_t replaceSpans(scope const(Edit)[] spans)
    {
        const last = state.record.last;
        if (state.composition.active)
            commitComposition(state.composition.preedit, last);
        UniqueBuffer!(Edit, 4) kept;
        size_t skipped;
        bool changes;
        foreach (ref e; spans)
        {
            Text inserted = e.inserted;
            if (protectedEdit(RangeEdit(e.from, e.to, inserted)))
            {
                ++skipped;
                continue;
            }
            // Like any insertion: the options' scalar filter, and single-line
            // fields flatten line breaks (`EDT8`).
            if (inserted.length && !admit(inserted))
            {
                effects.put(noop(NoopReason.nothingToDo));
                return 0;
            }
            kept.put(Edit(e.from, e.to, inserted));
            changes = changes || e.from != e.to || inserted.length;
        }
        if (skipped)
            effects.put(EditEffect(EffectKind.rejectedReadOnly));
        if (!changes)
            return skipped;
        // A replacement past `maxLength` is refused whole, as any edit is.
        if (state.options.maxLength)
        {
            size_t length = text.length;
            foreach (ref e; kept[])
                length = length - (e.to - e.from) + e.inserted.length;
            if (length > state.options.maxLength)
            {
                effects.put(noop(NoopReason.nothingToDo));
                return skipped;
            }
        }
        ChangeSet set;
        if (ChangeSet.of(text.length, kept[], set) != ChangeSetStatus.ok)
        {
            effects.put(noop(NoopReason.nothingToDo));
            return skipped;
        }
        SelectionSet before = state.selection;
        const inverse = set.invert(text);
        SharedBuffer!(EditRange, 4) mapped;
        auto mapper = set.mapper;
        foreach (r; before.ranges)
            mapped.put(mapThrough(mapper, r));
        commitChange(set, inverse, before, mapped[], Coalesce.none, last);
        return skipped;
    }

    /// Set the ranges outright, snapped and normalized: the search's
    /// selections (`EDS3`). A composition in progress is committed first.
    void selectRanges(scope const(EditRange)[] ranges, size_t primary)
    {
        if (state.composition.active)
            commitComposition(state.composition.preedit, state.record.last);
        state.selection = normalized(ranges, primary);
    }

    /// Commit or amend the history (`EDT6`).
    void record(in ChangeSet set, in ChangeSet inverse, SelectionSet before,
        Coalesce coalesce, EditKind last)
    {
        const now = context.now;
        auto rec = &state.record;
        const joins = coalesce != Coalesce.none && rec.coalescible
            && lastCoalesce(last, rec.lastDirection) == coalesce
            && before == rec.afterEdit
            && now - rec.lastEditTime < state.options.coalesceInterval;
        if (!(joins && state.history.amend(set, inverse, state.selection, now) == HistoryStatus.ok))
            state.history.commit(set, inverse, before, state.selection, now);
        rec.coalescible = coalesce != Coalesce.none;
        rec.afterEdit = state.selection;
        rec.lastEditTime = now;
    }

    static Coalesce lastCoalesce(EditKind kind, byte direction)
    {
        if (kind == EditKind.insertText)
            return Coalesce.typing;
        if (kind == EditKind.deleteGrapheme)
            return direction < 0 ? Coalesce.deleteBack : Coalesce.deleteForward;
        return Coalesce.none;
    }

    // ------------------------------------------------------------ kill ring

    /// The span a kill of kind `which` takes from the caret `r`.
    EditRange killSpan(KillSpan which, in EditRange r)
    {
        final switch (which)
        {
        case KillSpan.word:
            return EditRange(r.head, wordTarget(r.head, cmd.direction));
        case KillSpan.blankWord:
            return EditRange(r.head, previousBlankDelimited(text, r.head).start);
        case KillSpan.line:
            return EditRange(r.head, killLineTarget(r.head, r.affinity, cmd.boundary));
        }
    }

    /**
    Kill every range, a caret taking `killSpan(which)` (`EDY2`): the spans
    are first merged as a selection, each merged span's text becomes one
    part, and a kill straight after a kill with as many ranges joins the
    newest entry.
    */
    void kill(KillSpan which, bool backward, EditKind last)
    {
        const previousRun = state.record.killRun;
        SharedBuffer!(EditRange, 4) spans;
        foreach (r; state.selection.ranges)
            spans.put(r.empty ? killSpan(which, r) : EditRange(r.start, r.end));
        const merged = normalized(spans[], state.selection.primaryIndex);
        UniqueBuffer!(Text, 2) parts;
        UniqueBuffer!(RangeEdit, 4) edits;
        bool any;
        foreach (r; merged.ranges)
        {
            parts.put(text.slice(r.start, r.end));
            edits.put(RangeEdit(r.start, r.end));
            any = any || !r.empty;
        }
        // An empty kill still continues the run, as Readline's `rl_kill_text`
        // counts one with nothing to kill.
        state.record.killRun = merged.length;
        if (!any)
            return;
        auto entry = KillEntry.of(parts[]);
        const joins = isKill(last) && previousRun == merged.length && ring.length
            && ring.at(0).parts == entry.parts;
        if (joins)
            ring.replaceNewest(ring.at(0).extended(entry, backward));
        else if (ring.push(entry))
            effects.put(EditEffect(EffectKind.killRingFull));
        state.record.killRun = merged.length;
        state.selection = merged;
        applyEdits(edits[], Placement.atStart, Coalesce.none, last);
    }

    void yank()
    {
        if (ring.empty)
        {
            effects.put(noop(NoopReason.nothingToYank));
            return;
        }
        insertEntry(ring.at(0));
        state.record.yankAge = 0;
    }

    void insertEntry(in KillEntry entry)
    {
        UniqueBuffer!(RangeEdit, 4) edits;
        const ranges = state.selection.ranges;
        if (entry.parts == ranges.length)
            foreach (i, r; ranges)
                edits.put(RangeEdit(r.start, r.end, entry.part(i)));
        else
        {
            Text whole = entry.joinedByLine;
            foreach (r; ranges)
                edits.put(RangeEdit(r.start, r.end, whole));
        }
        if (fits(edits[]))
            applyEdits(edits[], Placement.selectInserted, Coalesce.none, EditKind.yank);
    }

    bool yankPop(EditKind last)
    {
        const yanked = state.record.yanked[];
        if ((last != EditKind.yank && last != EditKind.yankPop) || ring.empty || yanked.length == 0)
        {
            effects.put(noop(NoopReason.nothingToYank));
            return false;
        }
        const age = state.record.yankAge + 1;
        const entry = ring.at(age);
        // Replace each yanked span with the older entry, amending the yank.
        UniqueBuffer!(Edit, 4) edits;
        Text whole = entry.joinedByLine;
        foreach (i, span; yanked)
            edits.put(Edit(span.start, span.end,
                entry.parts == yanked.length ? entry.part(i) : whole));
        ChangeSet set;
        const status = ChangeSet.of(text.length, edits[], set);
        assert(status == ChangeSetStatus.ok);
        const inverse = set.invert(text);
        SharedBuffer!(EditRange, 4) carets;
        SharedBuffer!(EditRange, 2) spans;
        auto mapper = set.mapper;
        foreach (span; yanked)
        {
            const start = mapper.mapPos(span.start, Affinity.before);
            const end = mapper.mapPos(span.end, Affinity.after);
            carets.put(EditRange.caret(end));
            spans.put(EditRange(start, end));
        }
        state.trail.add(set);
        state.text = set.apply(text);
        state.selection = normalized(carets[], state.selection.primaryIndex);
        if (state.history.amend(set, inverse, state.selection, context.now) != HistoryStatus.ok)
            state.history.commit(set, inverse, state.selection, state.selection, context.now);
        state.record.yanked = spans;
        state.record.yankAge = age;
        effects.put(EditEffect(EffectKind.changed, changes: set));
        effects.put(EditEffect(EffectKind.scrollToPrimary));
        return true;
    }

    /// Put the ranges' text on the clipboard; `false` when every range is
    /// empty or no host writes the clipboard, so a cut never loses text.
    bool copy()
    {
        static if (__traits(hasMember, Context, "clipboardWrite"))
            if (!context.clipboardWrite)
            {
                effects.put(noop(NoopReason.capabilityAbsent));
                return false;
            }
        Text joined;
        bool any;
        foreach (i, r; state.selection.ranges)
        {
            if (i)
                joined = joined.append(Text("\n"));
            joined = joined.append(text.slice(r.start, r.end));
            any = any || !r.empty;
        }
        if (!any)
            return false;
        effects.put(EditEffect(EffectKind.writeClipboard, text: joined));
        return true;
    }

    void paste()
    {
        static if (__traits(hasMember, Context, "clipboardRead"))
            if (!context.clipboardRead)
            {
                effects.put(noop(NoopReason.capabilityAbsent));
                return;
            }
        const request = state.record.nextRequest++;
        state.record.pendingRequest = request;
        effects.put(EditEffect(EffectKind.readClipboard, request: request));
    }

    void pasteAnswer(uint request, TextId id, EditKind last)
    {
        if (request == 0 || request != state.record.pendingRequest)
        {
            effects.put(noop(NoopReason.staleAnswer));
            return;
        }
        state.record.pendingRequest = 0;
        insertText(resolve(id), true, Coalesce.none, last);
    }

    // ---------------------------------------------------------- composition

    /// Commands a composition survives (`EDI3`): its own, typed text (the
    /// input method's commit), grapheme motion within the preedit, cancel.
    static bool keepsComposition(in EditCommand c)
    {
        switch (c.kind)
        {
        case EditKind.none:
        case EditKind.compose:
        case EditKind.commitComposition:
        case EditKind.escape:
        case EditKind.cancel:
            return true;
        case EditKind.insertText:
            return !c.paste;
        case EditKind.moveGrapheme:
            return !c.extend;
        default:
            return false;
        }
    }

    /// Record the preedit at each range; the text does not change. An empty
    /// preedit ends the composition with no edit.
    void compose(in EditCommand c)
    {
        Composition next;
        if (c.text.valid)
            next.preedit = resolve(c.text);
        if (!next.preedit.length)
        {
            state.composition = Composition.init;
            return;
        }
        const length = next.preedit.length;
        next.cursor = c.composition.cursor < length ? c.composition.cursor : length;
        const count = c.composition.runCount < next.runs.length
            ? c.composition.runCount : next.runs.length;
        foreach (run; c.composition.runs[0 .. count])
        {
            if (run.start >= length)
                continue;
            const end = run.start + run.length < length ? run.start + run.length : length;
            next.runs[next.runCount++] = CompositionRun(run.start,
                cast(ushort)(end - run.start), run.style);
        }
        state.composition = next;
    }

    /// Replace every range with `committed` as one revision and end the
    /// composition; empty, it only ends it.
    void commitComposition(Text committed, EditKind last)
    {
        state.composition = Composition.init;
        if (committed.length)
            insertText(committed, false, Coalesce.none, last);
    }

    /// Drop the composition and tell the input method (`EDC11`).
    void cancelComposition()
    {
        state.composition = Composition.init;
        effects.put(EditEffect(EffectKind.cancelComposition));
    }

    /// Move the preedit's cursor by one grapheme within it.
    void movePreeditCursor(int direction)
    {
        auto c = &state.composition;
        if (direction < 0)
            c.cursor = c.cursor == 0 ? 0 : previousGraphemeBoundary(c.preedit, c.cursor);
        else
            c.cursor = c.cursor >= c.preedit.length ? c.preedit.length
                : nextGraphemeBoundary(c.preedit, c.cursor);
    }

    /// Where the input method's candidates go (`EDI6`): the primary caret, or
    /// the composition's cursor within the preedit shown at the primary range.
    Rect imeArea()
    {
        const primary = state.selection.primary;
        // A layout that tells a soft wrap's or bidi boundary's sides apart
        // places the area where the caret is drawn.
        enum withAffinity = is(typeof(context.caretArea(text, CaretTarget.init, size_t(0))) == Rect);
        if (!state.composition.active)
        {
            static if (withAffinity)
                return context.caretArea(text, CaretTarget(primary.head, primary.affinity), 0);
            else
                return context.caretArea(text, primary.head, 0);
        }
        size_t cells;
        const preedit = state.composition.preedit;
        static if (is(typeof(context.extentOf(preedit, size_t(0))) : size_t))
            cells = context.extentOf(preedit, state.composition.cursor);
        else for (size_t at; at < state.composition.cursor;)
        {
            const next = nextGraphemeBoundary(preedit, at);
            cells += clusterCells(preedit, at, next);
            at = next;
        }
        static if (withAffinity)
            return context.caretArea(text, CaretTarget(primary.start,
                primary.empty ? primary.affinity : Affinity.before), cells);
        else
            return context.caretArea(text, primary.start, cells);
    }

    // -------------------------------------------------------------- history

    void travel(HistoryStep!SelectionSet step, NoopReason nothing)
    {
        if (!step.ok)
        {
            effects.put(noop(nothing));
            return;
        }
        state.trail.add(step.changes);
        state.text = step.changes.apply(text);
        state.selection = step.state;
        state.record.coalescible = false;
        effects.put(EditEffect(EffectKind.changed, changes: step.changes));
        effects.put(EditEffect(EffectKind.scrollToPrimary));
    }
}

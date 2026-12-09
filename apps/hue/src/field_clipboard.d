/**
The workspace fields' clipboard, on whichever host the workspace runs on
(`INP25`, hue plan `H3`).

A field copies and asks to read while the workspace handles a key, and that
pass has no host. So the seam keeps both as errands — the text to write, a
read to ask for — and $(LREF FieldClipboardSeam.serve) hands them to the
host once one is in hand. The host answers a read later, as `PasteEvent`s
carrying the read's request; $(LREF FieldClipboardSeam.take) gathers them,
and the fields, served again, find the answer waiting
(`RequestClipboard`'s contract).

The window's own loop had the same seam bound to its window; this one is
bound to nothing, so the terminal's host and a recorded run serve it as
well as the window does.
*/
module field_clipboard;

import sparkles.input : PasteEvent;

/// The errands between the fields and the host's clipboard.
struct FieldClipboardSeam
{
    private char[] toWrite;
    private bool writing;

    private uint forwarded;   // the field's read the seam is answering
    private bool asking;      // ... not yet passed to the host
    private uint hostRequest; // the host read it became (0: none in flight)
    private uint issued;
    private char[] gathered;
    private bool ready;

    /// `RequestClipboard.write`: the text goes to the host at the next serve.
    void write(scope const(char)[] text) @safe pure nothrow
    {
        toWrite = text.dup;
        writing = true;
    }

    /// `RequestClipboard.ask`: the answer when it is in hand, else false,
    /// asking the host for it the first time `request` is seen.
    bool ask(uint request, out const(char)[] text) @safe pure nothrow
    {
        if (ready)
        {
            text = gathered;
            ready = false;
            forwarded = 0;
            return true;
        }
        if (request != forwarded)
        {
            forwarded = request;
            asking = true;
            gathered = null;
        }
        return false;
    }

    /// Hands the waiting errands to `h`. A host that cannot read the
    /// clipboard drops the read, and the field's paste does nothing.
    void serve(H)(ref H h)
    {
        if (writing)
        {
            writing = false;
            h.clipboard(toWrite);
            toWrite = null;
        }
        if (!asking)
            return;
        asking = false;
        static if (__traits(compiles, h.readClipboard(1u)))
        {
            static if (__traits(compiles, h.allocateClipboardRequest()))
                hostRequest = h.allocateClipboardRequest();
            else
                hostRequest = ++issued;
            bool accepted = hostRequest != 0;
            if (accepted)
            {
                static if (is(typeof(h.readClipboard(hostRequest)) == bool))
                    accepted = h.readClipboard(hostRequest);
                else
                    h.readClipboard(hostRequest);
            }
            if (!accepted)
            {
                hostRequest = 0;
                forwarded = 0;
            }
        }
        else
            forwarded = 0;
    }

    /// Takes `p` when it is (part of) the answer to the seam's read.
    bool take(in PasteEvent p) @safe pure nothrow
    {
        if (p.request == 0 || p.request != hostRequest)
            return false;
        gathered ~= p.text[];
        if (p.last)
        {
            ready = true;
            hostRequest = 0;
        }
        return true;
    }

    /// An answer waits for the field that asked.
    bool answerReady() const @safe pure nothrow @nogc => ready;

    /// The fields were served: an answer none took (its field closed or
    /// lost the focus) is dropped rather than pasted somewhere else later.
    void settle() @safe pure nothrow @nogc
    {
        if (ready)
        {
            ready = false;
            forwarded = 0;
        }
    }
}

/// A field's paste on a host that answers by request: asked once, passed
/// to the host at its serve, answered by the host's paste events.
@("field_clipboard.readByRequest")
@safe
unittest
{
    import sparkles.input : Event, match, pasteChunks;

    static struct Host
    {
        uint next = 41;
        uint[] reads;
        string[] writes;
        uint allocateClipboardRequest() => ++next;
        bool readClipboard(uint request) { reads ~= request; return true; }
        void clipboard(scope const(char)[] text) { writes ~= text.idup; }
    }

    FieldClipboardSeam seam;
    Host h;
    const(char)[] text;
    assert(!seam.ask(7, text), "nothing in hand yet");
    assert(!seam.ask(7, text) && h.reads.length == 0, "asked once, served later");
    seam.write("copied");
    seam.serve(h);
    assert(h.reads == [42u] && h.writes == ["copied"]);

    bool tookAll = true, readyEarly;
    void feed(uint request, string paste)
    {
        pasteChunks(paste, (Event e) {
            e.match!((in PasteEvent p) {
                tookAll &= seam.take(p);
                readyEarly |= !p.last && seam.answerReady;
            }, (_) {});
        }, request);
    }
    feed(1, "another read's answer");
    assert(!tookAll && !seam.answerReady, "another read's answer is not this one's");

    tookAll = true;
    enum long_ = "a paste that is longer than one chunk of forty bytes";
    feed(42, long_);
    assert(tookAll && !readyEarly && seam.answerReady, "every chunk, then ready");
    assert(seam.ask(7, text) && text == long_);
    assert(!seam.answerReady, "answered once");
}

/// A host without a read drops it, and an answer nobody took is not kept
/// for a later field.
@("field_clipboard.unreadableHostAndSettle")
@safe
unittest
{
    import sparkles.input : Event, match, pasteChunks;

    static struct WriteOnly
    {
        void clipboard(scope const(char)[]) {}
    }

    FieldClipboardSeam seam;
    WriteOnly w;
    const(char)[] text;
    assert(!seam.ask(3, text));
    seam.serve(w);
    assert(!seam.ask(3, text) && seam.asking, "a dropped read is asked for again");

    static struct Reader
    {
        bool readClipboard(uint) => true;
        void clipboard(scope const(char)[]) {}
    }

    Reader r;
    seam.serve(r);
    pasteChunks("x", (Event e) {
        e.match!((in PasteEvent p) { assert(seam.take(p)); }, (_) {});
    }, 1);
    seam.settle();
    assert(!seam.answerReady && !seam.ask(4, text),
        "a settled answer is not handed to the next field");
}

/// The states of the two sides of an HTTP/1.1 connection (H1C1 of
/// `docs/specs/http/http1.md`).
module sparkles.http.states;

/// The state of one side: what it has sent of its message in this exchange.
enum SideState : ubyte
{
    idle,       /// nothing; the next exchange can begin
    head,       /// its head is awaited, or a part of it came
    body_,      /// its head is complete, and the end of its message is not reached
    done,       /// its message is complete
    mustClose,  /// it is complete, and no other may follow on this connection
    closed,     /// it ended its direction of the connection
    handedOver, /// its direction belongs to another protocol
    failed,     /// its message broke a rule or off, or a send failed
}

/// What can happen to a side.
enum SideEvent : ubyte
{
    begins,      /// a request begins or is sent; a response is awaited
    headEnds,    /// the head of a request or the final head of a response is complete
    bodyEnds,    /// the message is complete
    restarts,    /// both messages are complete, and the connection can be used again
    lastOne,     /// the message is complete, and the connection cannot be used again
    handsOver,   /// another protocol was agreed on, or a tunnel
    closes,      /// the direction ended where it may end
    fails,       /// anything else
}

private enum SideState none = cast(SideState) 0xff;

/// Where each event leads from each state. `none` stands for what cannot happen:
/// a command that is an error of the caller.
private immutable SideState[SideEvent.max + 1][SideState.max + 1] table = () {
    with (SideState)
    {
        SideState[SideEvent.max + 1][SideState.max + 1] t = [
            //              begins headEnds bodyEnds restarts lastOne    handsOver   closes  fails
            idle:       [   head,  none,    none,    none,    none,      none,       closed, failed],
            head:       [   none,  body_,   none,    none,    none,      handedOver, none,   failed],
            body_:      [   none,  none,    done,    none,    mustClose, handedOver, none,   failed],
            done:       [   none,  none,    none,    idle,    mustClose, handedOver, closed, failed],
            mustClose:  [   none,  none,    none,    none,    mustClose, none,       closed, failed],
            closed:     [   none,  none,    none,    none,    closed,    none,       closed, failed],
            handedOver: [   none,  none,    none,    none,    none,      none,       none,   none],
            failed:     [   none,  none,    none,    none,    failed,    none,       failed, failed],
        ];
        return t;
    }
}();

/// Moves a side; false if the event cannot happen in its state, which then stays.
package bool step(ref SideState side, SideEvent event) @safe pure nothrow @nogc
{
    const next = table[side][event];
    if (next == none)
        return false;
    side = next;
    return true;
}

/// H1C1: every pair of state and event, against the sentences of the
/// specification and not against the table.
@("states.everyPair")
@safe pure nothrow @nogc unittest
{
    foreach (from; SideState.min .. cast(SideState)(SideState.max + 1))
        foreach (event; SideEvent.min .. cast(SideEvent)(SideEvent.max + 1))
        {
            SideState side = from;
            const happened = step(side, event);
            assert(happened || side == from);
            // Nothing leads back to `idle` but a restart of a complete message.
            if (happened && side == SideState.idle)
                assert(from == SideState.done && event == SideEvent.restarts);
            // What was given away is never touched again.
            if (from == SideState.handedOver)
                assert(!happened);
            // A failure stays one.
            if (from == SideState.failed && happened)
                assert(side == SideState.failed);
            // A message begins only on an idle side, and nothing follows the last one.
            if (event == SideEvent.begins)
                assert(happened == (from == SideState.idle));
            if (from == SideState.mustClose && happened)
                assert(side == SideState.mustClose || side == SideState.closed || side == SideState.failed);
            // Everything else can fail.
            if (event == SideEvent.fails && from != SideState.handedOver)
                assert(side == SideState.failed);
        }
}

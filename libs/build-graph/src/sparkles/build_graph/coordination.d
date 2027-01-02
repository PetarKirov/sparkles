/**
The build graph's coordination core: the decisions a run makes among its
fibers, apart from the I/O they decide about, so that a deterministic
scheduler can drive them (the interleaving harness) and the run uses the
same code.

$(UL
$(LI `materialize`: BGS5's making of producers only a digest record served,
    with every consumer of one producer waiting for the same verdict.)
$(LI `runStoreOp`: ST36's store operations, each one job of the run's serial
    executor, with its caller's own results.)
)
*/
module sparkles.build_graph.coordination;

/// What making a producer ended in, as every consumer of it sees it (BGS5).
struct Verdict
{
    string why;    /// why it could not be made; null when it was
    bool differed; /// its outputs, or its inputs', differ from their digest records
    /// Its making was cancelled, the run interrupted (a signal, or another
    /// task's failure under fail-fast): no failure of its own, nor of its
    /// consumers (agy review 28, finding 5). `why` says so too.
    bool cancelled;
}

/**
A producer being made: from when a consumer takes it from the recorded set
until it is published or has failed. `Event` is a one-shot event: `wait()`
returns once `set()` has been called.
*/
final class Making(Event)
{
    Event done;      ///
    Verdict verdict; /// final once `done` is set
}

/**
BGS5: makes the producers `consumer` reads that only a digest record served,
each after its own such producers, and publishes each. `making` holds the
producers being made, shared by every consumer of the run.

`H` supplies the run's I/O:
$(UL
$(LI `string[] producersOf(string task)`: the producers `task` reads.)
$(LI `bool takeRecorded(string producer, out H.Recorded rec)`: removes a
    producer served by its digest record from the recorded set; false when
    it is not there.)
$(LI `bool planned(string producer)`.)
$(LI `string make(string producer, const ref H.Recorded rec, out string digest, out bool cancelled)`:
    runs it and checks its outputs; null, or why it failed, `cancelled` when
    its run was cancelled rather than failed.)
$(LI `string digestOf(string producer, string fallback)` and
    `void setDigest(string producer, string digest)`: the digest its
    consumers' keys rest on (BGK1).)
$(LI `string publish(string producer, const ref H.Recorded rec, out string linked)`:
    null, or why it failed; `linked` is the digest of what the run links to
    once it is published, its own or an adopted winner's, and null when it
    was not published and its own outputs stay in the run.)
$(LI `void notice(string message)` and `void beforeMaterializing(string task)`.)
)
*/
string materialize(H, Event)(ref H h, ref Making!Event[string] making, string consumer, ref bool differed,
    ref bool cancelled)
{
    h.beforeMaterializing(consumer);
    foreach (producer; h.producersOf(consumer))
    {
        H.Recorded rec;
        if (!h.takeRecorded(producer, rec))
        {
            // Being made by another consumer: wait until it is published
            // and take its verdict, never run against its staging (codex
            // review 22).
            if (auto m = producer in making)
            {
                auto mk = *m;
                mk.done.wait();
                if (mk.verdict.why !is null)
                {
                    cancelled = mk.verdict.cancelled;
                    return mk.verdict.why;
                }
                if (mk.verdict.differed)
                    differed = true;
            }
            continue;
        }
        auto mk = new Making!Event;
        making[producer] = mk;
        scope (exit)
            mk.done.set(); // after its publication, or its failure
        // A maker that throws wakes its waiters with a failure, never a
        // success (codex review 23).
        scope (failure)
            if (mk.verdict.why is null)
                mk.verdict.why = "making " ~ producer ~ " failed";
        string fail(string why)
        {
            mk.verdict.why = why;
            return why;
        }
        if (!h.planned(producer))
            return fail("cannot make " ~ producer ~ ": it is not planned");
        // Its own producers' verdict, kept apart: a producer whose inputs
        // differ from their records runs on the new bytes, and its recorded
        // key no longer names them (codex review 23).
        bool inputsDiffered;
        if (const why = materialize(h, making, producer, inputsDiffered, cancelled))
        {
            mk.verdict.cancelled = cancelled;
            return fail(why);
        }
        if (inputsDiffered)
        {
            differed = true;
            mk.verdict.differed = true;
        }
        string digest;
        bool makeCancelled;
        if (const why = h.make(producer, rec, digest, makeCancelled))
        {
            cancelled = mk.verdict.cancelled = makeCancelled;
            return fail(why);
        }
        // The digest its consumers' keys were computed from. Its own bytes'
        // digest stays private until what the run links to is settled: a
        // consumer keying while it is published reads the served one, which
        // `keyHolds` then checks (codex review 24, blocker 1).
        const served = h.digestOf(producer, digest);
        // What settling established, not what it was handed: outputs
        // changed since their listing settle no digest, which no consumer's
        // key names, the one that made them included (codex review 33,
        // finding 6; agy review 33, finding 1).
        void settled(string p, string was)
        {
            const now = h.digestOf(p, null);
            if (now == was)
                return;
            differed = true;
            mk.verdict.differed = true;
            h.notice(now is null ? p ~ "'s outputs changed after they were listed: its consumers run unkeyed (BGK1)"
                : "nondeterministic: " ~ p ~ " differs from its digest record (BGS5)");
        }
        if (inputsDiffered)
        {
            // Its recorded key rests on inputs it did not read: its outputs
            // stay in the run, unpublished.
            h.notice("not published: " ~ producer ~ "'s inputs differ from their digest records (BGS5)");
            h.setDigest(producer, digest);
            settled(producer, served);
            continue;
        }
        string linked;
        if (const why = h.publish(producer, rec, linked))
            return fail(why);
        // What its run links to now, an adopted winner's included, against
        // what its consumers' keys assumed (codex review 23).
        const effective = linked !is null ? linked : digest;
        h.setDigest(producer, effective);
        settled(producer, served);
    }
    return null;
}

/// What a consumer's key names now (BGS5): see `keyState`.
enum KeyState
{
    holds,  /// every producer it was built from still has the digest it read
    moved,  /// one has other bytes now: no hit or digest record serves the key
    failed, /// the making of one failed: the consumer fails, with its reason
    cancelled, /// the making of one was cancelled: so is the consumer (agy review 28, finding 5)
}

/**
BGS5: whether the key `consumer` built still names its producers' bytes.
`keyedOn` holds the digest the key read of each producer it was built
from. Every producer of the consumer being made is waited for first, until
none is (a making begun while another is waited for is waited for too),
and then all are compared in one pass that does not park, so no producer
settles between its check and the answer. A making that failed is the
consumer's failure, its reason in `why` (codex and agy review 25). A key
that no longer names its producers' bytes serves nothing, a hit or a
digest record: the consumer misses, and runs without publishing under it
(codex review 24, blocker 1). The caller asks again after any wait of its
own, immediately before it serves.

`H` supplies `producersOf` and `digestOf`, as for `materialize`.
*/
KeyState keyState(H, Event)(ref H h, ref Making!Event[string] making, string consumer,
    const string[string] keyedOn, out string why)
{
    const producers = h.producersOf(consumer);
    // Wait until none is being made.
    for (bool waited = true; waited;)
    {
        waited = false;
        foreach (p; producers)
            if (auto m = p in making)
                if (!(*m).done.isSet)
                {
                    (*m).done.wait();
                    waited = true;
                }
    }
    // One pass, without parking.
    foreach (p; producers)
        if (auto m = p in making)
            if ((*m).verdict.why !is null)
            {
                why = (*m).verdict.why;
                return (*m).verdict.cancelled ? KeyState.cancelled : KeyState.failed;
            }
    foreach (p; producers)
        if (auto k = p in keyedOn)
            if (h.digestOf(p, null) != *k)
                return KeyState.moved;
    return KeyState.holds;
}

/**
ST36: runs the store operation `op` whole, as one job of the run's serial
executor when the caller must not run it itself (a scheduler fiber), with
the caller's own results: its slot is installed on the thread that runs
the job, and taken back from it, when `op` throws too, before the caller
reads it. What `op` threw is thrown again to the caller.

`G` supplies:
$(UL
$(LI `G.Slot* slotOf()`: the calling fiber's (or thread's) slot.)
$(LI `void install(ref G.Slot slot)` and `void uninstall(ref G.Slot slot)`:
    put the slot's results, and its forced rehash, on the running thread,
    and take them back from it, leaving it none.)
$(LI `bool mustSubmit()`: whether the caller may not run a store operation
    itself.)
$(LI `void submitWhole(void delegate() job)`: runs `job` on the executor,
    the caller parked until it ends.)
$(LI `void assertIdle()`: that the executor runs nothing while the caller
    runs a store operation itself.)
)
*/
T runStoreOp(T, G)(ref G g, scope T delegate() op)
{
    auto mine = g.slotOf();
    G.Slot slot = *mine;
    static if (!is(T == void))
    {
        import std.traits : Unqual;

        Unqual!T result;
    }
    Throwable thrown;
    void whole()
    {
        g.install(slot);
        scope (exit)
            g.uninstall(slot);
        try
        {
            static if (is(T == void))
                op();
            else
                result = op();
        }
        catch (Throwable t)
            thrown = t;
    }
    if (g.mustSubmit())
        g.submitWhole(&whole);
    else
    {
        g.assertIdle();
        whole();
    }
    *mine = slot;
    if (thrown !is null)
        throw thrown;
    static if (!is(T == void))
        return result;
}

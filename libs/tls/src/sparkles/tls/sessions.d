/**
Sessions that later connections resume (TLV7 of `docs/specs/tls/SPEC.md`).
*/
module sparkles.tls.sessions;

import core.memory : pureFree, pureMalloc;

import sparkles.tls.c;
import sparkles.tls.config : TlsClientConfig;
import sparkles.tls.name : PeerName;

/// A session of the TLS library, owned.
struct TlsSession
{
    package SSL_SESSION* handle;

nothrow @nogc:

    @disable this(this);

    ~this() @trusted
    {
        if (handle !is null)
            SSL_SESSION_free(handle);
        handle = null;
    }

    package static TlsSession owning(SSL_SESSION* session) @system
    {
        TlsSession made;
        made.handle = session;
        return made;
    }

    ///
    bool isSet() const @safe pure => handle !is null;

    /// Whether it may be offered once only: with TLS 1.3 an observer could link
    /// two connections that use one ticket.
    bool isSingleUse() const @trusted
        => SSL_SESSION_get_protocol_version(cast(SSL_SESSION*) handle) >= TLS1_3_VERSION;
}

/// Everything that a resumed connection does not check again.
struct TlsSessionKey
{
    PeerName name;    ///
    ushort service;   /// the port of the origin, not that of a proxy
    ulong identity;   /// of the configuration, which fixes trust, protocols and credentials

    ///
    this(in PeerName name, ushort service, in TlsClientConfig config) @safe nothrow @nogc
    {
        this(name, service, config.identity);
    }

    package this(in PeerName name, ushort service, ulong identity) @safe pure nothrow @nogc
    {
        this.name = name;
        this.service = service;
        this.identity = identity;
    }

    private bool matches(in TlsSessionKey other) const @safe pure nothrow @nogc
        => service == other.service && identity == other.identity && name.text == other.name.text
            && name.isAddress == other.name.isAddress;
}

/**
The sessions of one loop, in memory. It holds $(LREF maxSessions) and drops the
oldest for a new one. It belongs to one thread.
*/
struct TlsSessionStore
{
    /// The most sessions held.
    enum size_t maxSessions = 256;

    private static struct Entry
    {
        TlsSessionKey key;
        SSL_SESSION* session;
    }

    private Entry* _entries; // the oldest first
    private size_t _count, _room;

nothrow @nogc:

    @disable this(this);

    ~this() @trusted
    {
        foreach (ref entry; _entries[0 .. _count])
            SSL_SESSION_free(entry.session);
        pureFree(_entries);
        _entries = null;
        _count = 0;
    }

    /// The number of sessions held.
    size_t length() const @safe pure => _count;

    /// Keeps `session`. One that cannot be resumed, or that finds no memory, is
    /// dropped.
    void put(in TlsSessionKey key, TlsSession session) @trusted
    {
        import core.stdc.string : memmove;

        if (!session.isSet || SSL_SESSION_is_resumable(session.handle) != 1)
            return;
        if (_count == maxSessions)
            remove(0);
        if (_count == _room)
        {
            const room = _room == 0 ? 8 : _room * 2;
            auto grown = cast(Entry*) pureMalloc(room * Entry.sizeof);
            if (grown is null)
                return;
            if (_count)
                memmove(grown, _entries, _count * Entry.sizeof);
            pureFree(_entries);
            _entries = grown;
            _room = room;
        }
        _entries[_count++] = Entry(key, session.handle);
        session.handle = null;
    }

    /// The newest session with an equal key; not set if there is none. One that
    /// may be offered once is not kept.
    TlsSession take(in TlsSessionKey key) @trusted
    {
        import core.lifetime : move;

        foreach_reverse (i; 0 .. _count)
        {
            if (!_entries[i].key.matches(key))
                continue;
            auto found = TlsSession.owning(_entries[i].session);
            SSL_SESSION_up_ref(found.handle);
            if (found.isSingleUse)
                remove(i);
            return move(found);
        }
        return TlsSession.init;
    }

    private void remove(size_t i) @system
    {
        import core.stdc.string : memmove;

        SSL_SESSION_free(_entries[i].session);
        memmove(_entries + i, _entries + i + 1, (_count - i - 1) * Entry.sizeof);
        --_count;
    }
}

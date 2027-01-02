/**
Secrets in the desktop's keyring (`TRX2`): the Secret Service of the session bus,
which GNOME Keyring, KWallet and KeePassXC provide.

An item is found by the host's stable id and by the words of the question it answers.
The second is part of the key because one host can ask more than one: what answers for
the host must not go to a machine on the way to it.

The bus is waited for on a thread of its own, so a keyring that asks the user to unlock
it holds up one login and nothing else.
*/
module secret_store;

version (linux)  :

import core.thread : Thread;
import core.time : Duration, MonoTime, msecs, seconds;

import sparkles.base.sync : ManualResetEvent, Mutex;
import sparkles.rex.ssh : RexSecretStore;

import dbus_conn : BusConnection;
import dbus_wire : Message, MessageType, Outgoing, WireReader, WireWriter;

private enum serviceName = "org.freedesktop.secrets";
private enum servicePath = "/org/freedesktop/secrets";
private enum serviceIface = "org.freedesktop.Secret.Service";
private enum collectionIface = "org.freedesktop.Secret.Collection";
private enum itemIface = "org.freedesktop.Secret.Item";
private enum promptIface = "org.freedesktop.Secret.Prompt";

private enum Duration callTime = 5.seconds;
private enum Duration userTime = 120.seconds; // for the keyring's own question

/// The store for Rex's SSH connections.
final class SecretService : RexSecretStore
{
    private string address;

    /// `address` is the session bus's.
    this(string address) @safe pure nothrow @nogc
    {
        this.address = address;
    }

    /// The store of this session, or null without a session bus.
    static SecretService ofSession() @safe
    {
        import std.file : exists;
        import std.process : environment;

        const address = environment.get("DBUS_SESSION_BUS_ADDRESS", "");
        if (address.length)
            return new SecretService(address);
        const runtime = environment.get("XDG_RUNTIME_DIR", "");
        return runtime.length && exists(runtime ~ "/bus") ? new SecretService("unix:path=" ~ runtime ~ "/bus") : null;
    }

    string find(string hostId, string prompt, bool mayAsk) @system
        => apart((ref Keyring k) {
            auto items = k.search(hostId, prompt, mayAsk);
            return items.length ? k.secretOf(items[0]) : null;
        });

    string save(string hostId, string prompt, string secret) @system
        => apart((ref Keyring k) => k.store(hostId, prompt, secret) ? null
            : k.bus.error.length ? k.bus.error : "the keyring did not take it", "there is no keyring");

    void forget(string hostId) @system
    {
        const at = address;
        auto t = new Thread({
            Keyring k;
            if (k.open(at))
                foreach (item; k.search(hostId, null, false, locked: true))
                    k.remove(item);
        });
        t.isDaemon = true;
        t.start();
    }

    // Runs `work` on a thread while this fiber waits. If the fiber is cancelled, the
    // thread ends by itself.
    private string apart(string delegate(ref Keyring) work, string whenClosed = null) @system
    {
        static final class Job
        {
            string result;
            ManualResetEvent isDone;
        }

        auto job = new Job;
        const at = address;
        auto t = new Thread({
            scope (exit)
                job.isDone.set();
            Keyring k;
            if (k.open(at))
                job.result = work(k);
            else
                job.result = whenClosed;
        });
        t.isDaemon = true;
        t.start();
        cast(void) job.isDone.waitUntil(MonoTime.max, true);
        return job.result;
    }
}

// One conversation with the service.
private struct Keyring
{
    BusConnection bus;
    private string session;

    bool open(string address) @system
    {
        if (!bus.open(address, callTime))
            return false;
        // The bus is private to this user, so the secret needs no second cipher.
        WireWriter w;
        w.str("plain");
        w.signature("s");
        w.str("");
        Message reply;
        if (!call(servicePath, serviceIface, "OpenSession", "sv", w.data, reply))
            return false;
        auto r = reply.bodyReader;
        const(char)[] sig = "v";
        r.skip(sig);
        session = r.str().idup;
        return !r.failed && session.length != 0;
    }

    private bool call(string path, string iface, string member, string signature, const(ubyte)[] body,
        out Message reply) @system
    {
        Outgoing m = {
            destination: serviceName, path: path, iface: iface, member: member,
            signature: signature, body: body,
        };
        return bus.callSync(m, callTime, reply);
    }

    // The items for a host, and for one question unless `prompt` is null. Locked ones
    // are unlocked if the keyring `mayAsk`, and come as they are with `locked`.
    string[] search(string hostId, string prompt, bool mayAsk, bool locked = false) @system
    {
        WireWriter w;
        writeAttributes(w, hostId, prompt);
        Message reply;
        if (!call(servicePath, serviceIface, "SearchItems", "a{ss}", w.data, reply))
            return null;
        auto r = reply.bodyReader;
        auto open = readPaths(r), closed = readPaths(r);
        if (r.failed)
            return null;
        if (locked)
            return open ~ closed;
        if (open.length == 0 && closed.length && mayAsk && unlock(closed[0 .. 1]))
            return closed[0 .. 1];
        return open;
    }

    private bool unlock(string[] paths) @system
    {
        WireWriter w;
        writePaths(w, paths);
        Message reply;
        if (!call(servicePath, serviceIface, "Unlock", "ao", w.data, reply))
            return false;
        auto r = reply.bodyReader;
        cast(void) readPaths(r);
        const prompt = r.str().idup;
        return !r.failed && answered(prompt);
    }

    // Lets the keyring ask the user. True when there was nothing to ask, or it was granted.
    private bool answered(string prompt) @system
    {
        if (prompt == "/")
            return true;
        bus.addMatch("type='signal',interface='" ~ promptIface ~ "',member='Completed'");
        WireWriter w;
        w.str("");
        Message m;
        if (!call(prompt, promptIface, "Prompt", "s", w.data, m))
            return false;
        const deadline = MonoTime.currTime + userTime;
        while (bus.wait(m, deadline))
            if (m.type == MessageType.signal && m.member == "Completed" && m.path == prompt)
            {
                auto r = m.bodyReader;
                const isDismissed = r.boolean();
                return !r.failed && !isDismissed;
            }
        return false;
    }

    string secretOf(string item) @system
    {
        WireWriter w;
        w.str(session);
        Message reply;
        if (!call(item, itemIface, "GetSecret", "o", w.data, reply))
            return null;
        auto r = reply.bodyReader;
        r.alignTo(8);
        cast(void) r.str();
        readBytes(r); // the cipher's parameters; "plain" has none
        const value = readBytes(r);
        return r.failed ? null : (cast(const(char)[]) value).idup;
    }

    bool store(string hostId, string prompt, string secret) @system
    {
        Message reply;
        WireWriter a;
        a.str("default");
        if (!call(servicePath, serviceIface, "ReadAlias", "s", a.data, reply))
            return false;
        auto r = reply.bodyReader;
        const collection = r.str().idup;
        if (r.failed || collection == "/" || !unlock([collection]))
            return false;

        WireWriter w;
        auto properties = w.beginArray(8);
        w.beginStruct();
        w.str(itemIface ~ ".Label");
        w.signature("s");
        w.str("SSH login of the Rex host " ~ hostId);
        w.beginStruct();
        w.str(itemIface ~ ".Attributes");
        w.signature("a{ss}");
        writeAttributes(w, hostId, prompt);
        w.endArray(properties);
        w.beginStruct();
        w.str(session);
        w.endArray(w.beginArray(1));
        auto value = w.beginArray(1);
        foreach (c; secret)
            w.u8(c);
        w.endArray(value);
        w.str("text/plain; charset=utf8");
        w.boolean(true); // replaces the one with these attributes
        if (!call(collection, collectionIface, "CreateItem", "a{sv}(oayays)b", w.data, reply))
            return false;
        r = reply.bodyReader;
        cast(void) r.str();
        const question = r.str().idup;
        return !r.failed && answered(question);
    }

    void remove(string item) @system
    {
        Message reply;
        if (!call(item, itemIface, "Delete", null, null, reply))
            return;
        auto r = reply.bodyReader;
        const question = r.str().idup;
        if (!r.failed)
            cast(void) answered(question);
    }
}

private void writeAttributes(ref WireWriter w, string hostId, string prompt) @safe
{
    auto list = w.beginArray(8);
    void put(string name, string value)
    {
        w.beginStruct();
        w.str(name);
        w.str(value);
    }

    put("application", "sparkles-terminal");
    put("rex-host", hostId);
    if (prompt !is null)
        put("question", prompt);
    w.endArray(list);
}

private void writePaths(ref WireWriter w, in string[] paths) @safe
{
    auto list = w.beginArray(4);
    foreach (path; paths)
        w.str(path);
    w.endArray(list);
}

private string[] readPaths(ref WireReader r) @safe
{
    const end = r.u32() + r.pos;
    string[] paths;
    while (!r.failed && r.pos < end)
        paths ~= r.str().idup;
    return paths;
}

private const(ubyte)[] readBytes(ref WireReader r) @safe
{
    const length = r.u32();
    if (r.failed || length > 64 * 1024)
        return null;
    ubyte[] bytes;
    foreach (_; 0 .. length)
        bytes ~= r.u8();
    return bytes;
}

version (unittest)
{
    import dbus_conn : PrivateBus;

    /// A keyring that is locked until it may ask, on a thread of its own.
    private final class FakeKeyring
    {
        private struct Item
        {
            string path;
            string[string] attributes;
            string secret;
            bool isLocked;
        }

        private BusConnection conn;
        private Thread thread;
        private Mutex lock;
        private Item[] items;
        private bool isEnding;
        private uint made;
        uint prompts;

        this(string address) @system
        {
            assert(conn.open(address, 2.seconds), conn.error);
            WireWriter w;
            w.str(serviceName);
            w.u32(4);
            Outgoing request = {
                destination: "org.freedesktop.DBus", path: "/org/freedesktop/DBus", iface: "org.freedesktop.DBus",
                member: "RequestName", signature: "su", body: w.data,
            };
            Message reply;
            assert(conn.callSync(request, 2.seconds, reply), conn.error);
            thread = new Thread(&serve);
            thread.start();
        }

        void stop() @system
        {
            {
                auto g = lock.guard();
                isEnding = true;
            }
            thread.join();
        }

        void lockAll() @system
        {
            auto g = lock.guard();
            foreach (ref item; items)
                item.isLocked = true;
        }

        string[] secrets() @system
        {
            auto g = lock.guard();
            string[] all;
            foreach (ref item; items)
                all ~= item.secret;
            return all;
        }

        private void serve() @system
        {
            for (;;)
            {
                Message m;
                const has = conn.wait(m, MonoTime.currTime + 20.msecs);
                auto g = lock.guard();
                if (isEnding)
                    return;
                if (has && m.type == MessageType.methodCall)
                    answer(m);
            }
        }

        private void reply(in Message to, string signature, WireWriter w) @system
        {
            Outgoing m = {
                type: MessageType.methodReturn, destination: to.sender, replySerial: to.serial,
                signature: signature, body: w.data,
            };
            conn.send(m);
        }

        private static string[string] readAttributes(ref WireReader r) @system
        {
            string[string] a;
            const length = r.u32();
            r.alignTo(8);
            const end = r.pos + length;
            while (!r.failed && r.pos < end)
            {
                r.alignTo(8);
                const name = r.str().idup;
                a[name] = r.str().idup;
            }
            return a;
        }

        private void answer(in Message m) @system
        {
            import std.algorithm.iteration : filter, map;
            import std.array : array;
            import std.conv : text;

            auto r = m.bodyReader;
            WireWriter w;
            switch (m.member)
            {
                case "OpenSession":
                    assert(r.str() == "plain" && r.signature() == "s");
                    w.signature("s");
                    w.str("");
                    w.str("/session/1");
                    return reply(m, "vo", w);
                case "SearchItems":
                    const wanted = readAttributes(r);
                    bool matches(ref Item item)
                    {
                        foreach (name, value; wanted)
                            if (item.attributes.get(name, null) != value)
                                return false;
                        return true;
                    }

                    writePaths(w, items.filter!(i => matches(i) && !i.isLocked).map!(i => i.path).array);
                    writePaths(w, items.filter!(i => matches(i) && i.isLocked).map!(i => i.path).array);
                    return reply(m, "aoao", w);
                case "Unlock":
                    const paths = readPaths(r);
                    const isLocked = items.canFindLocked(paths);
                    writePaths(w, isLocked ? null : paths);
                    w.str(isLocked ? "/prompt/1" : "/");
                    return reply(m, "aoo", w);
                case "Prompt":
                    prompts++;
                    foreach (ref item; items)
                        item.isLocked = false;
                    reply(m, null, w);
                    WireWriter done;
                    done.boolean(false);
                    done.signature("s");
                    done.str("");
                    Outgoing signal = {
                        type: MessageType.signal, path: m.path, iface: promptIface, member: "Completed",
                        signature: "bv", body: done.data,
                    };
                    conn.send(signal);
                    return;
                case "ReadAlias":
                    w.str("/collection/login");
                    return reply(m, "o", w);
                case "CreateItem":
                    Item item;
                    const length = r.u32();
                    r.alignTo(8);
                    const end = r.pos + length;
                    while (r.pos < end)
                    {
                        r.alignTo(8);
                        const name = r.str().idup;
                        const(char)[] type = r.signature();
                        if (name == itemIface ~ ".Attributes")
                            item.attributes = readAttributes(r);
                        else
                            r.skip(type);
                    }
                    r.alignTo(8);
                    assert(r.str() == "/session/1");
                    assert(readBytes(r).length == 0);
                    item.secret = (cast(const(char)[]) readBytes(r)).idup;
                    cast(void) r.str();
                    assert(r.boolean() && !r.failed);
                    items = items.filter!(i => i.attributes != item.attributes).array;
                    item.path = text("/item/", ++made);
                    items ~= item;
                    w.str(item.path);
                    w.str("/");
                    return reply(m, "oo", w);
                case "GetSecret":
                    foreach (ref item; items)
                        if (item.path == m.path)
                        {
                            w.beginStruct();
                            w.str("/session/1");
                            w.endArray(w.beginArray(1));
                            auto value = w.beginArray(1);
                            foreach (c; item.secret)
                                w.u8(c);
                            w.endArray(value);
                            w.str("text/plain");
                            return reply(m, "(oayays)", w);
                        }
                    return;
                case "Delete":
                    items = items.filter!(i => i.path != m.path).array;
                    w.str("/");
                    return reply(m, "o", w);
                default:
                    return;
            }
        }
    }

    private bool canFindLocked(FakeKeyring.Item[] items, in string[] paths) @safe
    {
        import std.algorithm.searching : any, canFind;

        return items.any!(i => i.isLocked && paths.canFind(i.path));
    }
}

@("secret_store.SecretService.keepsUnlocksAndForgets")
@system unittest
{
    import sparkles.test_runner.skip : skipTest;

    PrivateBus daemon;
    if (!daemon.start())
        skipTest("no dbus-daemon on PATH");
    auto keyring = new FakeKeyring(daemon.address);
    scope (exit)
        keyring.stop();
    auto store = new SecretService(daemon.address);

    enum question = "me@box's password: ";
    assert(store.find("host-1", question, true) is null);
    assert(store.save("host-1", question, "old") is null);
    assert(store.save("host-1", question, "pässword") is null);
    assert(store.save("host-2", question, "other") is null);
    assert(store.find("host-1", question, false) == "pässword");
    assert(store.find("host-1", "me@jump's password: ", true) is null, "another machine's question");

    keyring.lockAll();
    assert(store.find("host-1", question, false) is null, "who may not ask finds nothing");
    assert(keyring.prompts == 0);
    assert(store.find("host-1", question, true) == "pässword" && keyring.prompts == 1);

    store.forget("host-1");
    const deadline = MonoTime.currTime + 5.seconds;
    while (keyring.secrets.length > 1 && MonoTime.currTime < deadline)
        Thread.sleep(5.msecs);
    assert(keyring.secrets == ["other"]);

    auto nowhere = new SecretService("unix:path=/nonexistent/bus");
    assert(nowhere.find("host-1", question, true) is null);
}

/**
Whom to trust (TLV3 and TLV4 of `docs/specs/tls/SPEC.md`): the operating
system's judgement, or authorities that the program names.
*/
module sparkles.tls.trust;

import sparkles.base.expected : err, Expected, ok;
import sparkles.base.text.errors : NoGcHook;
import sparkles.tls.c;
import sparkles.tls.errors : TlsErrorKind, TlsResult, tlsErr, tlsOk;
import sparkles.tls.handle : Handle;
import sparkles.tls.system_verdict : systemJudges;

/// Who says whether a certificate chain is trusted.
package enum Decider : ubyte
{
    library, /// the TLS library, with the authorities of `TrustBody.store`
    system,  /// the operating system, asked while the handshake is paused
    nobody,  /// every certificate is accepted
}

package struct TrustBody
{
    Decider decider;
    X509_STORE* store;

    void release() nothrow @nogc
    {
        X509_STORE_free(store);
    }
}

/// A reference to a set of trusted authorities, or to the operating system's
/// judgement. Copies share it, also across threads.
struct TlsTrust
{
    package Handle!TrustBody handle;

@safe nothrow @nogc:
    /// False for a value that no function of this module made.
    bool isSet() const pure => handle.isSet;

    /**
    Trusts the certificates in a PEM text and no others. Fails if there is
    none, or one that cannot be read.
    */
    static TlsResult!TlsTrust fromPem(scope const(char)[] pem) @trusted
    {
        auto trust = withStore();
        if (!trust.isSet)
            return tlsErr!TlsTrust(TlsErrorKind.outOfMemory, "no memory for a certificate store");
        int bad;
        const added = pem.length > int.max ? 0
            : stls_store_add_pem(trust.handle.get.store, pem.ptr, pem.length, &bad);
        if (added <= 0 || bad != 0)
            return tlsErr!TlsTrust(TlsErrorKind.configuration, bad != 0
                ? "an authority's certificate cannot be read" : "the text holds no certificate");
        return tlsOk(trust);
    }

    /// Trusts one certificate in DER form and no others.
    static TlsResult!TlsTrust fromDer(scope const(ubyte)[] der) @trusted
    {
        auto trust = withStore();
        if (!trust.isSet)
            return tlsErr!TlsTrust(TlsErrorKind.outOfMemory, "no memory for a certificate store");
        if (der.length > int.max || !stls_store_add_der(trust.handle.get.store, der.ptr, der.length))
        {
            ERR_clear_error();
            return tlsErr!TlsTrust(TlsErrorKind.configuration, "an authority's certificate cannot be read");
        }
        return tlsOk(trust);
    }

    private static TlsTrust withStore() @trusted
    {
        TlsTrust trust;
        trust.handle = Handle!TrustBody.create();
        if (!trust.isSet)
            return trust;
        trust.handle.get.store = X509_STORE_new();
        return trust.handle.get.store is null ? TlsTrust.init : trust;
    }

    /// Who judges.
    package Decider decider() const pure => handle.get.decider;

    /// Trust without authorities, for the other two deciders.
    package static TlsTrust decidedBy(Decider who) @trusted
    in (who != Decider.library)
    {
        TlsTrust trust;
        trust.handle = Handle!TrustBody.create();
        if (trust.isSet)
            trust.handle.get.decider = who;
        return trust;
    }
}

/// Why the system's trust is not available: every place that was tried.
struct SystemTrustError
{
@safe nothrow @nogc:
    private char[1024] _text;
    private ushort _length;

    ///
    const(char)[] text() const pure return => _text[0 .. _length];

    /// Appends; what does not fit is cut.
    private void add(scope const(char)[] part) pure
    {
        const room = _text.length - _length;
        const n = part.length < room ? part.length : room;
        _text[_length .. _length + n] = part[0 .. n];
        _length += cast(ushort) n;
    }
}

/// The result of $(LREF systemTrust).
alias SystemTrustResult = Expected!(TlsTrust, SystemTrustError, NoGcHook);

/// Where a system without a judgement of its own keeps its authorities.
private struct Places
{
    const(char)* file, directories, nixFile; // the values of environment variables, or null
    immutable(char*)[] bundles;              // files
    immutable(char*)[] folders;              // directories
}

// The files that Go tries, in its order (crypto/x509/root_linux.go).
private static immutable char*[] linuxBundles = [
    "/etc/ssl/certs/ca-certificates.crt",
    "/etc/pki/tls/certs/ca-bundle.crt",
    "/etc/ssl/ca-bundle.pem",
    "/etc/pki/tls/cacert.pem",
    "/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem",
    "/etc/ssl/cert.pem",
];

// Since Android 14 the first one is updated apart from the system.
private static immutable char*[] androidFolders = [
    "/apex/com.android.conscrypt/cacerts",
    "/system/etc/security/cacerts",
];

/**
The authorities that this system trusts, or its own judgement where it has one.

It reads files and so blocks. Keep the result; it does not follow later changes.
On Linux the first of these that can be read is used, and has to hold a
certificate: the files and directories in `SSL_CERT_FILE` and `SSL_CERT_DIR`, the
file in `NIX_SSL_CERT_FILE`, then the places that distributions use. macOS,
Windows and, in an app, Android judge every chain themselves: a handshake then asks
for a verdict, which $(REF systemVerdict, sparkles,tls,verdict) gives. A program on
Android that is no app reads the directory of the system's authorities, and so misses
what the user changed in the settings.
*/
SystemTrustResult systemTrust() @safe nothrow @nogc
{
    version (Android)
        return systemJudges ? askingTheSystem() : firstOf(Places(folders: androidFolders));
    else version (Posix)
    {
        import core.stdc.stdlib : getenv;

        version (OSX)
            return askingTheSystem();
        else
            return firstOf((() @trusted => Places(getenv("SSL_CERT_FILE"), getenv("SSL_CERT_DIR"),
                getenv("NIX_SSL_CERT_FILE"), linuxBundles))());
    }
    else
        return askingTheSystem();
}

private SystemTrustResult askingTheSystem() @safe nothrow @nogc
{
    auto trust = TlsTrust.decidedBy(Decider.system);
    return trust.isSet ? ok!(SystemTrustError, NoGcHook)(trust) : refuse("no memory");
}

private SystemTrustResult refuse(scope const(char)[] why) @safe nothrow @nogc
{
    SystemTrustError error;
    error.add(why);
    return err!(TlsTrust, NoGcHook)(error);
}

version (Posix)
private SystemTrustResult firstOf(in Places places) @trusted nothrow @nogc
{
    import core.stdc.string : strlen;

    auto trust = TlsTrust.withStore();
    if (!trust.isSet)
        return refuse("no memory for a certificate store");
    auto store = trust.handle.get.store;
    SystemTrustError tried;
    tried.add("no trusted certificate found in: ");
    size_t count;

    // Returns whether it could be read; `added` counts across several places.
    bool look(const(char)* path, bool folder, ref int added)
    {
        if (path is null || *path == 0)
            return false;
        if (count++ != 0)
            tried.add(", ");
        tried.add(path[0 .. strlen(path)]);
        int bad;
        const n = folder ? addFolder(store, path) : stls_store_add_file(store, path, &bad);
        ERR_clear_error();
        if (n < 0)
            return false;
        added += n;
        return true;
    }

    SystemTrustResult decide(int added)
        => added > 0 ? ok!(SystemTrustError, NoGcHook)(trust) : err!(TlsTrust, NoGcHook)(tried);

    int added;
    bool readable = look(places.file, false, added);
    if (places.directories !is null)
        foreach (folder; eachPath(places.directories))
            readable |= look(folder.ptr, true, added);
    if (readable)
        return decide(added);
    if (look(places.nixFile, false, added))
        return decide(added);
    foreach (bundle; places.bundles)
        if (look(bundle, false, added))
            return decide(added);
    foreach (folder; places.folders)
        if (look(folder, true, added))
            return decide(added);
    return decide(0);
}

/// The parts of a list of paths separated by colons, each ending in NUL.
version (Posix)
private struct eachPath
{
nothrow @nogc:
    private const(char)* _rest;
    private char[4096] _path = 0;
    private bool _done;

    this(const(char)* list)
    {
        _rest = list;
        popFront();
    }

    bool empty() const => _done;
    char[] front() return => _path[];

    void popFront()
    {
        size_t n;
        do
        {
            if (*_rest == 0)
            {
                _done = true;
                return;
            }
            for (n = 0; *_rest != 0 && *_rest != ':'; ++_rest)
                if (n < _path.length - 1)
                    _path[n++] = *_rest;
            _path[n] = 0;
            if (*_rest == ':')
                ++_rest;
        }
        while (n == 0);
    }
}

/**
Adds every certificate of the files in `folder`, whatever their names, and
returns how many; -1 if the directory cannot be read. The TLS library's own
lookup would open files by a hash of the subject during a handshake.
*/
version (Posix)
private int addFolder(X509_STORE* store, const(char)* folder) nothrow @nogc
{
    import core.stdc.stdio : snprintf;
    import core.sys.posix.dirent : closedir, opendir, readdir;

    auto listing = opendir(folder);
    if (listing is null)
        return -1;
    scope (exit) closedir(listing);
    int added;
    char[4096] path;
    while (true)
    {
        const entry = readdir(listing);
        if (entry is null)
            return added;
        if (entry.d_name[0] == '.')
            continue;
        const n = snprintf(path.ptr, path.length, "%s/%s", folder, entry.d_name.ptr);
        if (n <= 0 || n >= path.length)
            continue;
        int bad;
        const got = stls_store_add_file(store, path.ptr, &bad);
        added += got > 0 ? got : 0;
    }
}

version (unittest) version (Posix)
{
    import sparkles.test_utils.tmpfs : TmpFS;
    import sparkles.tls.testing : TestAuthority;
}

/// TLV3: the first place that can be read decides, and names in a directory do
/// not matter.
version (Posix)
@("trust.system.places")
@system unittest
{
    import std.string : toStringz;

    auto authority = new TestAuthority;
    auto disk = TmpFS.create();
    disk.writeFileAt("good.pem", authority.pem);
    disk.writeFileAt("empty.pem", "");
    disk.writeFileAt("folder/no particular name", authority.pem);
    disk.writeFileAt("folder/notes.txt", "not a certificate");
    disk.writeFileAt("hollow/notes.txt", "not a certificate");
    const(char)* at(string leaf) => (disk.dir ~ "/" ~ leaf).toStringz;

    static immutable char*[] nothing = [];
    bool found(Places places) => firstOf(places).hasValue;

    assert(found(Places(file: at("good.pem"))));
    assert(found(Places(directories: at("folder"))));
    assert(found(Places(directories: (disk.dir ~ "/missing::" ~ disk.dir ~ "/folder:").toStringz)));
    assert(found(Places(nixFile: at("good.pem"))));
    // A sandbox names a file that does not exist: the next place counts.
    assert(found(Places(file: at("missing.pem"), nixFile: at("good.pem"))));
    // One that can be read and trusts nobody is a decision.
    assert(!found(Places(file: at("empty.pem"), nixFile: at("good.pem"))));
    assert(!found(Places(directories: at("hollow"), nixFile: at("good.pem"))));
    assert(found(Places(file: at("empty.pem"), directories: at("folder"))), "the two count together");
    assert(!found(Places()));
}

/// TLL2: a static library has the places of the machine that built it compiled in,
/// which mean nothing here. Linked to one, as on Android, this needs none of them.
version (Posix)
@("trust.system.compiledInPlacesAreNotUsed")
@system unittest
{
    import std.file : exists;
    import std.string : fromStringz;
    import sparkles.test_runner.skip : skipTest;

    if (X509_get_default_cert_dir().fromStringz.exists || X509_get_default_cert_file().fromStringz.exists)
        skipTest("the TLS library was built for this machine");
    assert(systemTrust().hasValue);
}

/// TLV3: the failure names every place.
version (Posix)
@("trust.system.namesEveryPlace")
@system unittest
{
    import std.algorithm.searching : canFind;

    static immutable char*[2] bundles = ["/nowhere/a.crt", "/nowhere/b.pem"];
    auto none = firstOf(Places("/nowhere/file", "/nowhere/one:/nowhere/two", "/nowhere/nix", bundles[]));
    assert(none.hasError);
    foreach (path; ["/nowhere/file", "/nowhere/one", "/nowhere/two", "/nowhere/nix", "/nowhere/a.crt",
            "/nowhere/b.pem"])
        assert(none.error.text.canFind(path), path);

    char[3000] endless = 'x';
    endless[$ - 1] = 0;
    assert(firstOf(Places(file: endless.ptr)).error.text.length == 1024);
}

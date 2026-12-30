/**
The Android socket transport for `sparkles:rex`: plain TCP and TLS through
the framework's `java.net.Socket` and `javax.net.ssl.SSLSocket`, with the
system trust store and HTTPS endpoint identification, and Unix sockets through
the POSIX layer. No TLS library is shipped in the APK and no Java code either;
the calls are JNI into framework classes.
*/
module sparkles.android.net;

version (Android):

import std.algorithm.searching : canFind;
import std.conv : to;
import std.string : toLower;

import sparkles.android.jni;
import sparkles.android.activity : nativeActivity;
import sparkles.rex.endpoint : RexEndpoint, RexScheme;
import sparkles.rex.errors : RexErrorKind, RexResult, rexFail;
import sparkles.rex.stream : RexStream;
import sparkles.rex.transport : PosixStream;

private bool jniAttached;

private JniFrame openFrame() @trusted nothrow @nogc
{
    auto f = JniFrame.open(16);
    if (f.ok)
        jniAttached = true;
    return f;
}

/// Detaches the calling worker thread from the Java VM when it exits.
void detachCurrentThread() nothrow @nogc
{
    if (!jniAttached)
        return;
    auto vm = cast(JavaVM*) nativeActivity().vm;
    if (vm !is null)
        (*vm).DetachCurrentThread(vm);
    jniAttached = false;
}

/// A blocking Android socket stream; input and output are global Java refs.
class AndroidSocketStream : RexStream
{
    private jobject socketRef;
    private jobject inputRef;
    private jobject outputRef;
    private bool closed;

    /// Connects to `ep` using the framework's socket/TLS stack.
    static RexResult!RexStream connect(const ref RexEndpoint ep, int timeoutMs = 8000) @system
    {
        if (ep.scheme == RexScheme.unix)
            return PosixStream.connectUnix(ep.socketPath, timeoutMs);
        if (ep.scheme == RexScheme.ssh)
            return rexFail!RexStream(RexErrorKind.unavailable,
                "ssh:// endpoints are not implemented yet; forward the socket or use a ws(s):// endpoint");

        auto f = openFrame();
        if (!f.ok)
            return rexFail!RexStream(RexErrorKind.transport, "cannot attach to the Java VM");
        auto env = f.env;

        auto host = f.newString(ep.host.to!wstring);
        if (host is null)
            return rexFail!RexStream(RexErrorKind.transport, "cannot allocate the host name");
        jvalue[2] args;
        args[0] = jv(host);
        args[1] = jv(cast(int) ep.port);

        jobject sock;
        if (ep.scheme == RexScheme.tls)
        {
            auto factory = f.callStaticObject("javax/net/ssl/SSLSocketFactory", "getDefault",
                "()Ljavax/net/ssl/SSLSocketFactory;");
            if (factory is null)
                return fail!RexStream(f, "cannot get the default SSL socket factory");
            sock = f.callObject(factory, "createSocket",
                "(Ljava/lang/String;I)Ljava/net/Socket;", args[]);
            if (sock is null)
                return fail!RexStream(f, "cannot open the TLS socket");
            auto params = f.newObject("javax/net/ssl/SSLParameters", "()V");
            if (params is null)
                return fail!RexStream(f, "cannot create SSL parameters");
            auto https = (*env).NewStringUTF(env, "HTTPS");
            f.callVoid(params, "setEndpointIdentificationAlgorithm",
                "(Ljava/lang/String;)V", [jv(https)]);
            f.callVoid(sock, "setSSLParameters",
                "(Ljavax/net/ssl/SSLParameters;)V", [jv(params)]);
            if (f.failed)
                return fail!RexStream(f, "cannot configure TLS hostname verification");
        }
        else
        {
            sock = f.newObject("java/net/Socket", "(Ljava/lang/String;I)V", args[]);
            if (sock is null)
                return fail!RexStream(f, "cannot open the socket");
        }
        f.callVoid(sock, "setSoTimeout", "(I)V", [jv(timeoutMs)]);
        f.callVoid(sock, "setTcpNoDelay", "(Z)V", [jv(true)]);
        if (f.failed)
            return fail!RexStream(f, "cannot configure the socket");

        if (ep.scheme == RexScheme.tls)
        {
            f.callVoid(sock, "startHandshake", "()V");
            if (f.failed)
                return fail!RexStream(f, "TLS handshake with " ~ ep.host ~ " failed");
        }

        auto input = f.callObject(sock, "getInputStream", "()Ljava/io/InputStream;");
        auto output = f.callObject(sock, "getOutputStream", "()Ljava/io/OutputStream;");
        if (input is null || output is null)
            return fail!RexStream(f, "cannot get the socket streams");

        auto stream = new AndroidSocketStream;
        stream.socketRef = (*env).NewGlobalRef(env, sock);
        stream.inputRef = (*env).NewGlobalRef(env, input);
        stream.outputRef = (*env).NewGlobalRef(env, output);
        if (stream.socketRef is null || stream.inputRef is null || stream.outputRef is null)
            return fail!RexStream(f, "cannot retain the socket");
        return RexResult!RexStream(cast(RexStream) stream);
    }

    override RexResult!ptrdiff_t read(scope ubyte[] buf) @system
    {
        if (closed || inputRef is null)
            return rexFail!ptrdiff_t(RexErrorKind.closed, "the socket is closed");
        if (buf.length == 0)
            return RexResult!ptrdiff_t(0);
        auto f = openFrame();
        if (!f.ok)
            return rexFail!ptrdiff_t(RexErrorKind.transport, "cannot attach to the Java VM");
        auto env = f.env;
        auto jbuf = (*env).NewByteArray(env, cast(jsize) buf.length);
        if (jbuf is null)
            return rexFail!ptrdiff_t(RexErrorKind.transport, "out of memory");
        const n = f.callInt(inputRef, "read", "([B)I", [jv(jbuf)]);
        if (f.failed)
        {
            const why = pendingMessage(f);
            const lower = why.toLower;
            if (why.length && (lower.canFind("timeout") || lower.canFind("timed out")))
                return rexFail!ptrdiff_t(RexErrorKind.timeout, "the socket read timed out");
            return rexFail!ptrdiff_t(RexErrorKind.transport, "read: " ~ (why.length ? why : "socket error"));
        }
        if (n < 0)
            return RexResult!ptrdiff_t(0);
        if (n > 0)
            (*env).GetByteArrayRegion(env, jbuf, 0, n, cast(jbyte*) buf.ptr);
        return RexResult!ptrdiff_t(cast(ptrdiff_t) n);
    }

    override RexResult!void write(scope const(ubyte)[] data) @system
    {
        if (closed || outputRef is null)
            return rexFail!void(RexErrorKind.closed, "the socket is closed");
        if (data.length == 0)
            return RexResult!void();
        auto f = openFrame();
        if (!f.ok)
            return rexFail!void(RexErrorKind.transport, "cannot attach to the Java VM");
        auto env = f.env;
        size_t done;
        while (done < data.length)
        {
            const chunk = data.length - done > 65536 ? 65536 : data.length - done;
            auto jbuf = (*env).NewByteArray(env, cast(jsize) chunk);
            if (jbuf is null)
                return rexFail!void(RexErrorKind.transport, "out of memory");
            (*env).SetByteArrayRegion(env, jbuf, 0, cast(jsize) chunk,
                cast(const(jbyte)*) data.ptr + done);
            f.callVoid(outputRef, "write", "([B)V", [jv(jbuf)]);
            if (f.failed)
            {
                const why = pendingMessage(f);
                const lower = why.toLower;
                if (why.length && (lower.canFind("timeout") || lower.canFind("timed out")))
                    return rexFail!void(RexErrorKind.timeout, "the socket write timed out");
                return rexFail!void(RexErrorKind.transport, "write: " ~ (why.length ? why : "socket error"));
            }
            done += chunk;
        }
        return RexResult!void();
    }

    override void setTimeout(int ms) nothrow
    {
        withJni((ref JniFrame f) nothrow {
            if (!f.ok || socketRef is null)
                return;
            f.callVoid(socketRef, "setSoTimeout", "(I)V", [jv(ms)]);
        });
    }

    override void close() nothrow
    {
        if (closed)
            return;
        closed = true;
        withJni((ref JniFrame f) nothrow {
            if (!f.ok)
                return;
            auto env = f.env;
            if (inputRef !is null)
                f.callVoid(inputRef, "close", "()V");
            if (outputRef !is null)
                f.callVoid(outputRef, "close", "()V");
            if (socketRef !is null)
                f.callVoid(socketRef, "close", "()V");
            if (inputRef !is null)
                (*env).DeleteGlobalRef(env, inputRef);
            if (outputRef !is null)
                (*env).DeleteGlobalRef(env, outputRef);
            if (socketRef !is null)
                (*env).DeleteGlobalRef(env, socketRef);
        });
        inputRef = null;
        outputRef = null;
        socketRef = null;
    }
}

private RexResult!T fail(T)(ref JniFrame f, string what) @system
{
    const why = pendingMessage(f);
    return rexFail!T(RexErrorKind.transport, why.length ? what ~ ": " ~ why : what);
}

private string pendingMessage(ref JniFrame f) @system
{
    auto env = f.env;
    auto ex = (*env).ExceptionOccurred(env);
    if (ex is null)
        return "";
    (*env).ExceptionClear(env);
    auto cls = (*env).GetObjectClass(env, ex);
    auto toString = (*env).GetMethodID(env, cls, "toString", "()Ljava/lang/String;");
    if (toString is null)
        return "";
    auto s = cast(jstring) (*env).CallObjectMethodA(env, ex, toString, null);
    if ((*env).ExceptionCheck(env))
    {
        (*env).ExceptionClear(env);
        return "";
    }
    return f.toDString(s);
}

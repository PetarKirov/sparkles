/**
Android's judgement of a certificate chain: `X509TrustManagerExtensions`,
which knows the authorities that the user added or disabled and the app's
network security configuration. It is reached through JNI, without any Java in
the APK.

A call blocks, and has to run on a real thread: Java code that runs on the
stack of a fiber ends the process ($(REF withJni, sparkles,android,jni)).
*/
module sparkles.android.trust;

version (Android):

import sparkles.android.activity : nativeActivity;
import sparkles.android.jni;

/// What the trust manager says.
enum ChainAnswer : ubyte
{
    trusted,          ///
    unknownAuthority, /// the chain leads to no authority that is trusted
    expired,          /// a certificate is not valid now
    revoked,          /// a certificate was withdrawn
    refused,          /// for another reason, or it could not be asked
}

/// Whether there is somebody to ask: a program without an activity, such as one
/// started from `adb shell`, has no Java virtual machine.
bool hasTrustManager() @trusted nothrow @nogc
{
    const activity = nativeActivity();
    return activity !is null && activity.vm !is null;
}

/**
Asks the trust manager about a server's chain, at the present time.

$(B It does not say whether the certificate is for `host`.) The name selects the
pins and the rules of the app's network security configuration; whoever trusts
the answer has to match the name too.

Params:
    certificates = the chain in DER form, one after another, the server's own first
    ends = where each of them ends
    host = a DNS name or an address, in ASCII
    onlyRoot = for tests: trust this authority, in DER form, and no other
*/
ChainAnswer askTrustManager(scope const(ubyte)[] certificates, scope const(uint)[] ends,
    scope const(char)[] host, scope const(ubyte)[] onlyRoot = null) @trusted nothrow @nogc
{
    char[256] name = 0;
    if (ends.length == 0 || host.length == 0 || host.length >= name.length || !hasTrustManager)
        return ChainAnswer.refused;
    name[0 .. host.length] = host;

    auto attached = Attachment.open();
    auto f = JniFrame.open(cast(int) (64 + ends.length * 4));
    if (!f.ok)
        return ChainAnswer.refused;
    auto env = f.env;

    auto manager = trustManager(f, onlyRoot);
    auto extensions = manager is null ? null : f.newObject("android/net/http/X509TrustManagerExtensions",
        "(Ljavax/net/ssl/X509TrustManager;)V", [jv(manager)]);
    if (extensions is null)
        return ChainAnswer.refused;

    auto chain = (*env).NewObjectArray(env, cast(jsize) ends.length,
        (*env).FindClass(env, "java/security/cert/X509Certificate"), null);
    uint start;
    foreach (i, end; ends)
    {
        auto one = certificate(f, certificates[start .. end]);
        if (one is null || chain is null)
            return ChainAnswer.refused;
        (*env).SetObjectArrayElement(env, chain, cast(jsize) i, one);
        start = end;
    }

    // `GENERIC`: how keys were agreed has no say since TLS 1.3.
    auto how = (*env).NewStringUTF(env, "GENERIC");
    auto forHost = (*env).NewStringUTF(env, name.ptr);
    if (how is null || forHost is null)
        return ChainAnswer.refused;
    cast(void) f.callObject(extensions, "checkServerTrusted",
        "([Ljava/security/cert/X509Certificate;Ljava/lang/String;Ljava/lang/String;)Ljava/util/List;",
        [jv(chain), jv(how), jv(forHost)]);

    auto thrown = (*env).ExceptionOccurred(env);
    if (thrown is null)
        return ChainAnswer.trusted;
    (*env).ExceptionClear(env);
    return reasonOf(f, thrown);
}

private:

// The calling thread's place in the virtual machine, given back at the end if it
// was taken here: a thread that ends while it is attached ends the process.
struct Attachment
{
nothrow @nogc:
    JavaVM* vm;

    @disable this(this);

    static Attachment open()
    {
        Attachment a;
        auto machine = cast(JavaVM*) nativeActivity().vm;
        void* env;
        if ((*machine).GetEnv(machine, &env, JNI_VERSION_1_6) == JNI_OK)
            return a;
        JNIEnv* own;
        // As a daemon, so that the machine does not wait for it.
        if ((*machine).AttachCurrentThreadAsDaemon(machine, &own, null) == JNI_OK)
            a.vm = machine;
        return a;
    }

    ~this()
    {
        if (vm !is null)
            (*vm).DetachCurrentThread(vm);
    }
}

// The app's trust manager, or one that trusts `onlyRoot` alone.
jobject trustManager(ref JniFrame f, scope const(ubyte)[] onlyRoot) nothrow @nogc
{
    auto env = f.env;
    jobject store;
    if (onlyRoot.length)
    {
        store = f.callStaticObject("java/security/KeyStore", "getInstance",
            "(Ljava/lang/String;)Ljava/security/KeyStore;",
            [jv(f.callStaticObject("java/security/KeyStore", "getDefaultType", "()Ljava/lang/String;"))]);
        auto root = certificate(f, onlyRoot);
        auto label = f.failed ? null : (*env).NewStringUTF(env, "root");
        if (root is null || label is null
            || !f.callVoid(store, "load", "(Ljava/io/InputStream;[C)V",
                [jv(cast(jobject) null), jv(cast(jobject) null)])
            || !f.callVoid(store, "setCertificateEntry",
                "(Ljava/lang/String;Ljava/security/cert/Certificate;)V", [jv(label), jv(root)]))
            return null;
    }
    enum factoryName = "javax/net/ssl/TrustManagerFactory";
    auto factory = f.callStaticObject(factoryName, "getInstance",
        "(Ljava/lang/String;)Ljavax/net/ssl/TrustManagerFactory;",
        [jv(f.callStaticObject(factoryName, "getDefaultAlgorithm", "()Ljava/lang/String;"))]);
    if (!f.callVoid(factory, "init", "(Ljava/security/KeyStore;)V", [jv(store)]))
        return null;
    auto managers = f.callObject(factory, "getTrustManagers", "()[Ljavax/net/ssl/TrustManager;");
    return managers is null || (*env).GetArrayLength(env, managers) == 0 ? null
        : (*env).GetObjectArrayElement(env, managers, 0);
}

jobject certificate(ref JniFrame f, scope const(ubyte)[] der) nothrow @nogc
{
    if (f.failed)
        return null;
    auto env = f.env;
    auto bytes = (*env).NewByteArray(env, cast(jsize) der.length);
    auto kind = bytes is null ? null : (*env).NewStringUTF(env, "X.509");
    if (kind is null)
        return null;
    (*env).SetByteArrayRegion(env, bytes, 0, cast(jsize) der.length, cast(const(jbyte)*) der.ptr);
    auto factory = f.callStaticObject("java/security/cert/CertificateFactory", "getInstance",
        "(Ljava/lang/String;)Ljava/security/cert/CertificateFactory;", [jv(kind)]);
    auto input = f.newObject("java/io/ByteArrayInputStream", "([B)V", [jv(bytes)]);
    return f.callObject(factory, "generateCertificate",
        "(Ljava/io/InputStream;)Ljava/security/cert/Certificate;", [jv(input)]);
}

// What an exception of `checkServerTrusted` means. The reason is in one of its
// causes; messages are for people and change.
ChainAnswer reasonOf(ref JniFrame f, jobject thrown) nothrow @nogc
{
    enum validator = "java/security/cert/CertPathValidatorException";
    auto cause = thrown;
    foreach (_; 0 .. 8)
    {
        if (cause is null)
            break;
        if (isA(f, cause, "java/security/cert/CertificateExpiredException")
            || isA(f, cause, "java/security/cert/CertificateNotYetValidException"))
            return ChainAnswer.expired;
        if (isA(f, cause, "java/security/cert/CertificateRevokedException"))
            return ChainAnswer.revoked;
        if (isA(f, cause, validator))
        {
            auto reason = f.callObject(cause, "getReason", "()L" ~ validator ~ "$Reason;");
            enum basic = validator ~ "$BasicReason";
            if (isField(f, reason, basic, "EXPIRED") || isField(f, reason, basic, "NOT_YET_VALID"))
                return ChainAnswer.expired;
            if (isField(f, reason, basic, "REVOKED"))
                return ChainAnswer.revoked;
            if (isField(f, reason, "java/security/cert/PKIXReason", "NO_TRUST_ANCHOR"))
                return ChainAnswer.unknownAuthority;
            // Conscrypt says that it found no authority in words only: it blames no
            // certificate, gives no reason, and has no cause.
            if (isField(f, reason, basic, "UNSPECIFIED") && f.callInt(cause, "getIndex", "()I") == -1
                && f.callObject(cause, "getCause", "()Ljava/lang/Throwable;") is null)
                return ChainAnswer.unknownAuthority;
        }
        cause = f.callObject(cause, "getCause", "()Ljava/lang/Throwable;");
    }
    cast(void) f.clearException();
    return ChainAnswer.refused;
}

bool isA(ref JniFrame f, jobject o, const(char)* className) nothrow @nogc
{
    if (f.failed)
        return false;
    auto env = f.env;
    auto type = (*env).FindClass(env, className);
    return type !is null && (*env).IsInstanceOf(env, o, type);
}

// Whether `o` is the constant `name` of the enumeration `className`.
bool isField(ref JniFrame f, jobject o, string className, const(char)* name) nothrow @nogc
{
    if (o is null || f.failed)
        return false;
    char[128] type = 0, signature = 0;
    assert(className.length + 3 <= signature.length);
    type[0 .. className.length] = className;
    signature[0] = 'L';
    signature[1 .. 1 + className.length] = className;
    signature[1 + className.length] = ';';
    auto env = f.env;
    auto holder = (*env).FindClass(env, type.ptr);
    auto field = holder is null ? null : (*env).GetStaticFieldID(env, holder, name, signature.ptr);
    return field !is null && (*env).IsSameObject(env, o, (*env).GetStaticObjectField(env, holder, field));
}

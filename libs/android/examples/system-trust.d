#!/usr/bin/env dub
/+ dub.sdl:
    name "system_trust"
    dependency "sparkles:android" path="../../.."
    dependency "sparkles:wsi" path="../../.."
    targetPath "build"
    platforms "android"
    buildType "checked" {
        buildOptions "optimize" "inline" "debugInfo"
    }
+/
/**
Asks Android's trust manager about certificate chains from native code, the way
a TLS library's client would (`docs/specs/tls/decisions.md`, TLS-D4). There is
no Java in the APK: `X509TrustManagerExtensions` is reached through JNI.

It needs no network. The accepted chains are a root of the device's own store
and a leaf under a throwaway authority that only this process trusts; their
private keys were deleted. The trust manager judges at the time of the device,
so the leaf is refused after 2027-03-30, and the example says so.

Results go to logcat under the tag `sparkles-trust`; the last line is `ok:` or
`failed:`.

---
apk=$(nix build --no-link --print-out-paths \
    .#legacyPackages.x86_64-linux.androidExamples.android.system-trust)
adb install -r "$apk"/`*`.apk
adb shell am start -W -n \
    dev.petar_kirov.sparkles.example.android.system_trust/android.app.NativeActivity
adb logcat -s sparkles-trust
---
*/
module system_trust;

version (Android):

import core.time : MonoTime;
import std.algorithm.sorting : sort;
import std.base64 : Base64;
import std.conv : text;
import std.exception : collectException;
import std.file : SpanMode, dirEntries;
import std.range : walkLength;
import std.string : toStringz;

import sparkles.android.jni;
import sparkles.wsi.platform.android : AndroidWsiMain;

private extern (C) int __android_log_write(int priority, const(char)* tag,
    const(char)* message) nothrow @nogc;

mixin AndroidWsiMain!run;

static immutable ubyte[] authority = Base64.decode(
    "MIIBpjCCAU2gAwIBAgIUVSR7X2r1r+hD1dPmwBwg/qcek5owCgYIKoZIzj0EAwIwITEfMB0GA1UEAwwWU3BhcmtsZXMgZXhw"
    ~ "ZXJpbWVudCBDQTAeFw0yNjEyMzAyMjA1MzlaFw0zNjEyMjcyMjA1MzlaMCExHzAdBgNVBAMMFlNwYXJrbGVzIGV4cGVyaW1l"
    ~ "bnQgQ0EwWTATBgcqhkjOPQIBBggqhkjOPQMBBwNCAATxxkUFTO99+xkwOCETRLnCZI9g9vJ0EbnAnU7XZpkEw1yBC+8Q8T3f"
    ~ "c9D6GnS044WLLF8t7xcgHd0rqjhRICCDo2MwYTAdBgNVHQ4EFgQUq8lJE4w2IZg7y4pCoSbY5Bq2oEowHwYDVR0jBBgwFoAU"
    ~ "q8lJE4w2IZg7y4pCoSbY5Bq2oEowDwYDVR0TAQH/BAUwAwEB/zAOBgNVHQ8BAf8EBAMCAgQwCgYIKoZIzj0EAwIDRwAwRAIg"
    ~ "VASy6uQOfGC+BcTMRQvF45/CKeXGMrhccwLxB9gToX8CIFpBVTJ8CVSNBga0m3f467nclixY8yxDJl1JTvcSIouV");
static immutable ubyte[] leaf = Base64.decode(
    "MIIBwjCCAWigAwIBAgIUP09OKoxfGSd2H/oXdFcsIS2VxeAwCgYIKoZIzj0EAwIwITEfMB0GA1UEAwwWU3BhcmtsZXMgZXhw"
    ~ "ZXJpbWVudCBDQTAeFw0yNjEyMzAyMjA1MzlaFw0yNzAzMzAyMjA1MzlaMA8xDTALBgNVBAMMBGxlYWYwWTATBgcqhkjOPQIB"
    ~ "BggqhkjOPQMBBwNCAARFEq7VEDXgO8MN3WCgeFPdmVoGlgCN7mpNC+Rna73gvLKk0JMJK9iJZiZwOHLWbQchkEIOrOwsiYcA"
    ~ "/+IyIdUjo4GPMIGMMBcGA1UdEQQQMA6CDGV4YW1wbGUudGVzdDAMBgNVHRMBAf8EAjAAMA4GA1UdDwEB/wQEAwIHgDATBgNV"
    ~ "HSUEDDAKBggrBgEFBQcDATAfBgNVHSMEGDAWgBSryUkTjDYhmDvLikKhJtjkGragSjAdBgNVHQ4EFgQUl+Yh8H26hjcLwlFi"
    ~ "wwPR5e/VlvowCgYIKoZIzj0EAwIDSAAwRQIhAK8VhYMFbEHo2f38eumx+dKtftrO6mJVkUUAgIzYKUFyAiADlrV+twTxkIa8"
    ~ "Gh4lmpis2GZ7Rlbnnsg7iTic7/aXyw==");

private void say(string line) nothrow
{
    __android_log_write(4, "sparkles-trust", line.toStringz);
}

private uint failures;

private void check(bool held, string what) nothrow
{
    failures += !held;
    say(text(held ? "held: " : "NOT HELD: ", what));
}

/// The trust manager's answer; `null` is acceptance, else the exception.
private string verdict(ref JniFrame f, jobject manager, scope jobject[] chain, string host) nothrow
{
    auto env = f.env;
    auto extensions = f.newObject("android/net/http/X509TrustManagerExtensions",
        "(Ljavax/net/ssl/X509TrustManager;)V", [jv(manager)]);
    auto certificates = (*env).NewObjectArray(env, cast(jsize) chain.length,
        (*env).FindClass(env, "java/security/cert/X509Certificate"), null);
    if (extensions is null || certificates is null)
        return "no trust manager";
    foreach (i, c; chain)
        (*env).SetObjectArrayElement(env, certificates, cast(jsize) i, c);
    cast(void) f.callObject(extensions, "checkServerTrusted",
        "([Ljava/security/cert/X509Certificate;Ljava/lang/String;Ljava/lang/String;)Ljava/util/List;",
        [jv(certificates), jv((*env).NewStringUTF(env, "GENERIC")),
        jv((*env).NewStringUTF(env, host.toStringz))]);
    auto thrown = (*env).ExceptionOccurred(env);
    if (thrown is null)
        return null;
    (*env).ExceptionClear(env);
    return f.toDString(cast(jstring) f.callObject(thrown, "toString", "()Ljava/lang/String;"));
}

private jobject certificate(ref JniFrame f, in ubyte[] der) nothrow
{
    auto env = f.env;
    auto bytes = (*env).NewByteArray(env, cast(jsize) der.length);
    (*env).SetByteArrayRegion(env, bytes, 0, cast(jsize) der.length, cast(const(jbyte)*) der.ptr);
    auto factory = f.callStaticObject("java/security/cert/CertificateFactory", "getInstance",
        "(Ljava/lang/String;)Ljava/security/cert/CertificateFactory;",
        [jv((*env).NewStringUTF(env, "X.509"))]);
    return f.callObject(factory, "generateCertificate",
        "(Ljava/io/InputStream;)Ljava/security/cert/Certificate;",
        [jv(f.newObject("java/io/ByteArrayInputStream", "([B)V", [jv(bytes)]))]);
}

/// The trust manager over `store`, or over the system's when that is null.
private jobject trustManager(ref JniFrame f, jobject store) nothrow
{
    auto env = f.env;
    enum factoryName = "javax/net/ssl/TrustManagerFactory";
    auto factory = f.callStaticObject(factoryName, "getInstance",
        "(Ljava/lang/String;)Ljavax/net/ssl/TrustManagerFactory;",
        [jv(f.callStaticObject(factoryName, "getDefaultAlgorithm", "()Ljava/lang/String;"))]);
    if (!f.callVoid(factory, "init", "(Ljava/security/KeyStore;)V", [jv(store)]))
        return null;
    auto managers = f.callObject(factory, "getTrustManagers", "()[Ljavax/net/ssl/TrustManager;");
    return managers is null ? null : (*env).GetObjectArrayElement(env, managers, 0);
}

/// A store that holds `authority` alone.
private jobject storeOf(ref JniFrame f, jobject authority) nothrow
{
    auto env = f.env;
    auto store = f.callStaticObject("java/security/KeyStore", "getInstance",
        "(Ljava/lang/String;)Ljava/security/KeyStore;",
        [jv(f.callStaticObject("java/security/KeyStore", "getDefaultType",
            "()Ljava/lang/String;"))]);
    cast(void) f.callVoid(store, "load", "(Ljava/io/InputStream;[C)V", [jv(cast(jobject) null),
        jv(cast(jobject) null)]);
    cast(void) f.callVoid(store, "setCertificateEntry",
        "(Ljava/lang/String;Ljava/security/cert/Certificate;)V",
        [jv((*env).NewStringUTF(env, "own")), jv(authority)]);
    return store;
}

private void run()
{
    foreach (directory; ["/system/etc/security/cacerts", "/apex/com.android.conscrypt/cacerts"])
    {
        size_t files;
        const failed = collectException(files = dirEntries(directory, SpanMode.shallow).walkLength);
        say(text(directory, ": ", failed is null ? text(files, " files") : "not readable"));
    }

    withJni((ref JniFrame f) {
        auto env = f.env;
        auto system = trustManager(f, null);
        auto roots = f.callObject(system, "getAcceptedIssuers",
            "()[Ljava/security/cert/X509Certificate;");
        const count = roots is null ? 0 : (*env).GetArrayLength(env, roots);
        say(text("the system trusts ", count, " roots"));
        check(count > 0, "the system's store is reachable from native code");
        if (count == 0)
            return;

        auto ca = certificate(f, authority), end = certificate(f, leaf);
        const strange = verdict(f, system, [end, ca], "example.test");
        check(strange !is null, text("an unknown authority is refused: ", strange));

        auto root = (*env).GetObjectArrayElement(env, roots, 0);
        const own = verdict(f, system, [root], "example.test");
        check(own is null, text("a root of the store is accepted", own is null ? "" : ": " ~ own));

        auto mine = trustManager(f, storeOf(f, ca));
        const good = verdict(f, mine, [end, ca], "example.test");
        check(good is null, text("a leaf under an added authority is accepted",
            good is null ? "" : ": " ~ good));
        const short_ = verdict(f, mine, [end], "example.test");
        check(short_ is null, "so it is without the authority in the chain");
        // The host selects pins and the app's network configuration. Whoever
        // trusts this answer has to match the name too.
        const other = verdict(f, mine, [end, ca], "other.test");
        check(other is null, "the name is NOT part of the verdict");

        long[21] times;
        foreach (ref t; times)
        {
            const start = MonoTime.currTime;
            cast(void) verdict(f, mine, [end, ca], "example.test");
            t = (MonoTime.currTime - start).total!"usecs";
        }
        times[].sort();
        say(text("one verdict: median ", times[$ / 2], " us"));
    });
    say(failures == 0 ? "ok: every case came out as expected" : text("failed: ", failures, " cases"));
}

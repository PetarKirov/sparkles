#!/usr/bin/env dub
/+ dub.sdl:
    name "android_fetch"
    dependency "sparkles:android" path="../../.."
    dependency "sparkles:content-coding" path="../../.."
    dependency "sparkles:event-horizon" path="../../.."
    dependency "sparkles:http-event-horizon" path="../../.."
    dependency "sparkles:wsi" path="../../.."
    targetPath "build"
    platforms "android"
    buildType "checked" {
        buildOptions "optimize" "inline" "debugInfo"
    }
+/
/**
An Android app that fetches a page with HTTPS, twice on one connection. Android
resolves the name, its trust manager judges the certificate, and the body is
decoded. There is no Java in the APK. It needs a network.

Results go to logcat under the tag `sparkles-http`; the last line is `ok:` or
`failed:`. Run it with `libs/http-event-horizon/scripts/verify-android-emulator.sh`.
*/
module android_fetch;

version (Android):

import std.array : appender;
import std.conv : text;
import std.string : toStringz;

import sparkles.content_coding : Decoder;
import sparkles.http.blocking : BlockingClient;
import sparkles.http.client : ClientConfig;
import sparkles.wsi.platform.android : AndroidWsiMain;

private extern (C) int __android_log_write(int priority, const(char)* tag, const(char)* message) nothrow @nogc;

mixin AndroidWsiMain!run;

private enum string page = "https://example.com/";

private void say(string line) nothrow
{
    __android_log_write(4, "sparkles-http", line.toStringz);
}

private void run()
{
    string wrong;
    try
        wrong = fetch();
    catch (Throwable e)
        wrong = e.toString;
    say(wrong is null ? "ok: " ~ page ~ " was fetched twice" : "failed: " ~ wrong);
}

// Why it did not work, or null.
private string fetch()
{
    ClientConfig config;
    config.followRedirects = 10;
    config.decode!Decoder(maximum: 10 << 20);
    auto client = BlockingClient.create(config);
    if (client.hasError)
        return text("no client: ", client.error);
    foreach (i; 0 .. 2)
    {
        auto got = client.value.get(page);
        if (got.hasError)
            return text(got.error);
        auto content = appender!string;
        auto read = got.value.readAll(content, ulong.max);
        if (read.hasError)
            return text(read.error);
        const coding = got.value.fields.get("Content-Encoding").value;
        say(text("status ", got.value.status, ", ", content[].length, " bytes, coding: ", coding.length ? coding : "none",
            ", from ", got.value.timings.address, got.value.timings.isReused ? " on the same connection" : ""));
        if (got.value.status != 200 || content[].length == 0 || got.value.isDecoded != (coding.length != 0))
            return "an unexpected answer";
        if (got.value.timings.isReused != (i == 1))
            return "the connection was not used again";
    }
    return null;
}

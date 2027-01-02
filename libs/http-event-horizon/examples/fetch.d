#!/usr/bin/env dub
/+ dub.sdl:
    name "fetch"
    dependency "sparkles:content-coding" path="../../.."
    dependency "sparkles:http-event-horizon" path="../../.."
    targetPath "build"
    dflags "-preview=in" "-preview=dip1000"
    buildType "checked" {
        buildOptions "optimize" "inline" "debugInfo"
    }
+/
/**
Fetches a URL and writes the body to standard output. It follows redirects, decodes
compressed bodies, and uses the proxies that `https_proxy` and its siblings name.

    ./fetch.d https://example.org/
    ./fetch.d http://localhost/containers/json /var/run/docker.sock
*/
module fetch;

import std.stdio : stderr, stdout;

import sparkles.content_coding : Decoder;
import sparkles.http.blocking : BlockingClient;
import sparkles.http.client;
import sparkles.http.environment : proxyFromEnvironment;

int main(string[] args)
{
    if (args.length < 2)
    {
        stderr.writeln("usage: fetch.d <url> [path of a Unix-domain socket]");
        return 2;
    }

    auto proxies = proxyFromEnvironment();
    if (proxies.hasError)
        return fail(proxies.error);
    ClientConfig config = {proxies: &proxies.value(), followRedirects: 10};
    config.decode!Decoder(maximum: 1 << 30);

    auto client = BlockingClient.create(config);
    if (client.hasError)
        return fail(client.error);
    auto got = client.value.send(Request(args[1], unixSocket: args.length > 2 ? args[2] : null));
    if (got.hasError)
        return fail(got.error);

    stderr.writeln("status ", got.value.status);
    foreach (i; 0 .. got.value.fields.length)
        stderr.writeln(got.value.fields[i].name, ": ", got.value.fields[i].value);
    for (;;)
    {
        auto piece = got.value.read;
        if (piece.hasError)
            return fail(piece.error);
        if (piece.value.length == 0)
            return 0;
        stdout.rawWrite(piece.value);
    }
}

private int fail(E)(in E error)
{
    stderr.writeln(error);
    return 1;
}

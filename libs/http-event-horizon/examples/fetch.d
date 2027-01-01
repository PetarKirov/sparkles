#!/usr/bin/env dub
/+ dub.sdl:
    name "fetch"
    dependency "sparkles:event-horizon" path="../../.."
    dependency "sparkles:http-event-horizon" path="../../.."
    targetPath "build"
    dflags "-preview=in" "-preview=dip1000"
    buildType "checked" {
        buildOptions "optimize" "inline" "debugInfo"
    }
+/
/**
Fetches a URL and writes the body to standard output.

    ./fetch.d https://example.org/
    ./fetch.d http://localhost/containers/json /var/run/docker.sock
*/
module fetch;

import std.conv : text;
import std.stdio : stderr, stdout;

import sparkles.event_horizon;
import sparkles.http.client;

int main(string[] args)
{
    if (args.length < 2)
    {
        stderr.writeln("usage: fetch.d <url> [path of a Unix-domain socket]");
        return 2;
    }
    const request = Request(args[1], unixSocket: args.length > 2 ? args[2] : null);
    int status = 1;
    Sched sched;
    auto created = Sched.create(sched);
    if (created.hasError)
    {
        stderr.writeln("no event loop: ", created.error.context);
        return 1;
    }
    cast(void) sched.run(() {
        auto done = withHttpClient!((ref client) => print(client, request))(sched);
        if (done.hasError)
            stderr.writeln(text(done.error));
        else
            status = 0;
    });
    return status;
}

private ClientResult!void print(Client)(ref Client client, in Request request)
{
    auto got = client.send(request);
    if (got.hasError)
        return clientErr!void(got.error);
    stderr.writeln("status ", got.value.status);
    foreach (i; 0 .. got.value.fields.length)
        stderr.writeln(got.value.fields[i].name, ": ", got.value.fields[i].value);
    for (;;)
    {
        auto piece = got.value.read;
        if (piece.hasError)
            return clientErr!void(piece.error);
        if (piece.value.length == 0)
            return clientOk();
        stdout.rawWrite(piece.value);
    }
}

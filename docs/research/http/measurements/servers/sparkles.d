#!/usr/bin/env dub
/+ dub.sdl:
    name "httpbench_sparkles"
    dependency "sparkles:http-legacy" path="../../../../.."
    platforms "linux"
    targetPath "build"
    buildType "checked" {
        buildOptions "optimize" "inline" "debugInfo"
    }
+/
/**
 * The server of `libs/http-legacy/examples/plaintext-server.d` on a fixed port, with
 * the bodies of the other servers here. HTTP/1.1 over cleartext only.
 *
 * `serve` sends head and body as two segments and sets no socket option, so
 * Nagle's algorithm holds the body until the peer acknowledges the head. With
 * `nodelay`, every accepted socket has `TCP_NODELAY`: the control that isolates that effect.
 *
 * usage: sparkles <http-port> [nodelay]
 */
module httpbench_sparkles;

import core.lifetime : move;
import std.conv : to;
import std.stdio : writeln;
import std.typecons : No;

import sparkles.event_horizon;
import sparkles.http_legacy;

void main(string[] args)
{
    LoopGroup group;
    if (LoopGroup.start(group, LoopGroupConfig(pinToCpu: No.pinToCpu)).hasError)
    {
        writeln("SKIP: io_uring unavailable");
        return;
    }
    scope (exit) group.shutdown();
    static immutable kilobyte = () { char[1024] b = 'x'; return b; }();
    auto megabyte = new char[](1 << 20);
    megabyte[] = 'x';

    group.run((ref RootScope sc, ref Env env) {
        ListenOptions options;
        options.accepted.noDelay = args.length > 2 && args[2] == "nodelay";
        auto listening = env.net.listen(ipv4("127.0.0.1", args[1].to!ushort), options);
        auto listener = move(listening.value);
        Handler handler = (ref const Request request) {
            switch (request.target)
            {
            case "/13":
                return Response.ok("Hello, World!");
            case "/1k":
                return Response.ok(kilobyte[]);
            case "/1m":
                return Response.ok(megabyte);
            default:
                return Response.notFound();
            }
        };
        cast(void) serve(sc, listener, handler);
    });
}

#!/usr/bin/env dub
/+ dub.sdl:
    name "autobahn-client"
    dependency "sparkles:event-horizon" path="../../.."
    dependency "sparkles:http-event-horizon" path="../../.."
    dependency "sparkles:websocket-event-horizon" path="../../.."
    targetPath "build"
    dflags "-preview=in" "-preview=dip1000"
    buildType "checked" {
        buildOptions "optimize" "inline" "debugInfo"
    }
+/
/**
Runs the WebSocket client against the Autobahn test suite (section 7 of
`docs/specs/websocket/SPEC.md`).

    wstest -m fuzzingserver -s fuzzingserver.json
    autobahn.d <port>
*/
module autobahn;

import std.conv : text, to;
import std.stdio : stderr, writeln;

import sparkles.event_horizon;
import sparkles.http.client;
import sparkles.websocket.client;

int main(string[] args)
{
    if (args.length != 2)
    {
        stderr.writeln("usage: autobahn.d <port>");
        return 2;
    }
    Sched sched;
    if (Sched.create(sched).hasError)
        return 1;
    bool done;
    cast(void) sched.run(() {
        auto outcome = withHttpClient!((ref client) {
            uint cases;
            string first(string path)
            {
                auto socket = connectWebSocket(client, text("ws://127.0.0.1:", args[1], path));
                if (socket.hasError)
                    return null;
                auto message = socket.value.receiveMessage(100);
                return message.hasValue ? message.value.text.idup : null;
            }

            cases = first("/getCaseCount").to!uint;
            writeln(cases, " cases");
            foreach (i; 1 .. cases + 1)
                echo(client, text("ws://127.0.0.1:", args[1], "/runCase?case=", i, "&agent=sparkles-event-horizon"));
            cast(void) first("/updateReports?agent=sparkles-event-horizon");
        })(sched);
        done = !outcome.hasError;
    });
    return done ? 0 : 1;
}

private void echo(Client)(ref Client client, string url)
{
    WebSocketOptions options;
    options.limits.engine.misbehaviour = 100_000; // some cases send a message byte by byte
    auto socket = connectWebSocket(client, url, options);
    if (socket.hasError)
        return stderr.writeln(text(socket.error));
    for (;;)
    {
        auto message = socket.value.receiveMessage(64 << 20);
        if (message.hasError)
            return;
        const sent = message.value.type == WsType.text ? socket.value.sendText(message.value.text)
            : socket.value.sendBinary(message.value.data);
        if (sent.hasError)
            return;
    }
}

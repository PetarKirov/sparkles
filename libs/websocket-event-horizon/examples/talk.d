#!/usr/bin/env dub
/+ dub.sdl:
    name "talk"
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
Sends messages to a WebSocket and prints what comes back, as long as the server
says something at least every five seconds.

    ./talk.d wss://echo.websocket.org/ hello "how are you"
*/
module talk;

import core.time : seconds;
import std.conv : text;
import std.stdio : stderr, writeln;

import sparkles.event_horizon;
import sparkles.http.client;
import sparkles.websocket.client;

int main(string[] args)
{
    if (args.length < 2)
    {
        stderr.writeln("usage: talk.d <url> [message]...");
        return 2;
    }
    Sched sched;
    auto created = Sched.create(sched);
    if (created.hasError)
    {
        stderr.writeln("no event loop: ", created.error.context);
        return 1;
    }
    int status = 1;
    cast(void) sched.run(() {
        cast(void) withHttpClient!((ref client) {
            auto socket = connectWebSocket(client, args[1]);
            if (socket.hasError)
                return stderr.writeln(text(socket.error));
            status = talk(sched, socket.value, args[2 .. $]);
        })(sched);
    });
    return status;
}

private int talk(Socket)(ref Sched sched, ref Socket socket, string[] messages)
{
    foreach (message; messages)
    {
        auto sent = socket.sendText(message);
        if (sent.hasError)
        {
            stderr.writeln(text(sent.error));
            return 1;
        }
    }
    for (;;)
    {
        bool isOver = true;
        cast(void) withDeadline!((ref sc) {
            auto got = socket.receiveMessage(maximum: 1 << 20);
            isOver = got.hasError;
            if (isOver)
                stderr.writeln(text(got.error));
            else if (got.value.type == WsType.text)
                writeln(got.value.text);
            else
                writeln("(", got.value.data.length, " bytes)");
        })(sched, 5.seconds);
        if (isOver)
            break;
    }
    return socket.close.hasError ? 1 : 0;
}

#!/usr/bin/env dub
/+ dub.sdl:
    name "tls_https_head"
    dependency "sparkles:tls-event-horizon" path="../../.."
    targetPath "build"
    buildType "checked" {
        buildOptions "optimize" "inline" "debugInfo"
    }
+/

/// Connects to a host by its name over TLS, with the certificates that this
/// system trusts, and prints how the server answers a `HEAD` request:
/// `./https-head.d example.com`.
module tls_https_head;

import core.lifetime : move;
import core.time : seconds;
import std.stdio : stderr, write, writeln;

import sparkles.event_horizon;
import sparkles.event_horizon.live : RingClock;
import sparkles.event_horizon.socket : RingNet;
import sparkles.tls;
import sparkles.tls.stream : awaitSystemTrust, connectTls, TlsFailure, TlsStreamResult;

/// Makes a connected stream ready: the race of the addresses goes to the first
/// one whose handshake succeeds.
struct Handshake
{
    Sched* exec;
    TlsClientConfig config;
    PeerName name;

    TlsStreamResult!(RingNet.Stream, Sched) opCall(RingNet.Stream stream)
        => connectTls(*exec, move(stream), config, name);
}

int main(string[] args)
{
    if (args.length != 2)
    {
        writeln("usage: https-head HOST");
        return 0;
    }
    const host = args[1];
    auto name = PeerName.parse(host);
    if (name.hasError)
    {
        stderr.writeln(name.error.text);
        return 2;
    }

    Sched sched;
    if (Sched.create(sched).hasError)
    {
        stderr.writeln("no event loop on this system");
        return 1;
    }
    int status = 1;
    auto ran = sched.run(() {
        auto outcome = withDeadline!((ref sc) {
            auto trust = awaitSystemTrust();
            if (trust.hasError)
                return stderr.writeln(trust.error.tried.text);
            auto config = TlsClientConfig.create(trust.value, ["http/1.1"]);
            auto net = RingNet(&sched);
            auto clock = RingClock(&sched);
            SystemResolver resolver;

            Handshake handshake = {exec: &sched, config: config.value, name: name.value};
            auto made = connectHost(sched, net, resolver, clock, host, 443,
                handshake, AnyAddress.init);
            if (made.hasError)
                return stderr.writeln("no connection: ", made.error.fromReady ? made.error.readyError
                    : TlsFailure(io: made.error.error));

            auto stream = move(made.value);
            writeln(stream.connection.protocolVersion, ", ", stream.connection.protocol);
            auto sent = stream.sendAll(cast(const(ubyte)[]) "HEAD / HTTP/1.1\r\nHost: ",
                cast(const(ubyte)[]) host, cast(const(ubyte)[]) "\r\nConnection: close\r\n\r\n");
            if (sent.hasError)
                return stderr.writeln("not sent: ", TlsFailure(io: sent.status.error));
            ubyte[4096] memory;
            for (;;)
            {
                auto got = stream.recvInto(memory[]);
                if (got.hasError)
                    return stderr.writeln(stream.isTruncated ? "cut short" : "not received");
                if (got.value == 0)
                    break;
                write(cast(const(char)[]) memory[0 .. got.value]);
            }
            stream.close();
            status = 0;
        })(sched, 15.seconds);
        if (outcome.hasError)
            stderr.writeln("no answer within 15 s");
    });
    return ran.hasError ? 1 : status;
}

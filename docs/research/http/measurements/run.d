#!/usr/bin/env dub
/+ dub.sdl:
    name "httpbench_run"
    platforms "linux"
    targetPath "build"
    buildType "checked" {
        buildOptions "optimize" "inline" "debugInfo"
    }
+/
/**
 * Builds and runs the measurements of `index.md`.
 *
 * usage: run.d build|clients|servers|counters <work-directory> [<rounds> [<filter>]]
 *
 * - `build` compiles the programs below `clients/` and `servers/` into the
 *   work directory and creates the certificate and the bodies there.
 * - `clients` drives every client, pinned to one CPU, against one server:
 *   nginx for HTTP/1.1, h2o for HTTP/2.
 * - `servers` drives every server, pinned to one CPU, with h2load.
 * - `counters` reports CPU time (task-clock), instructions and system calls
 *   per request of the clients, from the difference between two run lengths.
 *
 * Run it from its own directory; tools come from PATH (see `index.md`). Each measurement also goes to
 * `<work-directory>/<mode>.jsonl`; the tables on standard output are medians
 * with the minimum and maximum of the rounds. The runner starts every server
 * itself, on ports it found free, and stops it before it returns.
 */
module httpbench_run;

import core.sys.posix.signal : SIGKILL, SIGTERM;
import core.sys.posix.sys.resource : getrusage, rusage, RUSAGE_CHILDREN;
import core.thread : Thread;
import core.time : msecs, seconds;
import std.algorithm;
import std.array : array, join, replace, split;
import std.conv : text, to;
import std.datetime.stopwatch : StopWatch, AutoStart;
import std.exception : enforce;
import std.file : append, copy, exists, getAttributes, mkdirRecurse, readText, rmdirRecurse, setAttributes, write;
import std.format : format;
import std.json : JSONValue, parseJSON;
import std.path : absolutePath, baseName, buildNormalizedPath, buildPath, dirName;
import std.process;
import std.range : repeat;
import std.socket : InternetAddress, TcpSocket;
import std.stdio : File, stderr, stdout, writefln, writeln;
import std.string : strip;

// CPU 10 is one core of the second CCD (its SMT sibling is CPU 26); 12-15 are
// four other cores that share its L3.
enum measuredCpu = "10";
enum otherCpus = "12-15";
enum httpPort = "28180", httpsPort = "28443";
enum concurrency = 64;

string sources, work;

struct Case
{
    string label, path, scheme, protocol;
    int requests, warmup, concurrency = .concurrency;

    string url() const
        => scheme == "https"
            ? "https://127.0.0.1:" ~ httpsPort ~ path
            : "http://127.0.0.1:" ~ httpPort ~ path;
}

struct Client
{
    string name;
    string[] command;
    bool cleartextH1Only, noH2;
    string[string] env;
    int divisor = 1; /// shortens the runs of a client too slow for the full ones
}

struct Server
{
    string name;
    string[] command;
    bool cleartextH1Only, noH2;
}

/// The runtimes with a JIT need the longer warm-up; every client gets it.
immutable clientCases = [
    Case("h1, 13 B", "/13", "http", "h1", 200_000, 150_000),
    Case("h1, 1 KiB", "/1k", "http", "h1", 200_000, 150_000),
    Case("h1, 1 KiB, one connection", "/1k", "http", "h1", 60_000, 60_000, 1),
    Case("h1, 1 MiB", "/1m", "http", "h1", 4_000, 2_000),
    Case("h1 + TLS 1.3, 1 KiB", "/1k", "https", "h1", 200_000, 150_000),
    Case("h2 + TLS 1.3, 1 KiB", "/1k", "https", "h2", 200_000, 150_000),
];

immutable serverCases = [
    Case("h1, 13 B", "/13", "http", "h1", 400_000, 200_000),
    Case("h1, 1 KiB", "/1k", "http", "h1", 400_000, 200_000),
    Case("h1, 1 MiB", "/1m", "http", "h1", 10_000, 2_000),
    Case("h1 + TLS 1.3, 1 KiB", "/1k", "https", "h1", 300_000, 150_000),
    Case("h2 + TLS 1.3, 1 KiB", "/1k", "https", "h2", 300_000, 150_000),
];

Client[] clients()
{
    const bin = (string name) => buildPath(work, "bin", name);
    const js = buildPath(work, "node", "client.mjs");
    return [
        Client("raw epoll", [bin("raw-epoll")], cleartextH1Only: true),
        Client("raw event-horizon", [bin("raw-horizon")], cleartextH1Only: true),
        Client("libcurl multi", [bin("curl-multi")]),
        Client("hyper-util", [bin("hyper-client")]),
        Client("Go net/http", [bin("go-client")]),
        Client(".NET HttpClient", ["dotnet", buildPath(work, "dotnet-client", "client.dll")]),
        Client("java.net.http", ["java", "-cp", buildPath(work, "java"), "Client"], divisor: 4),
        Client("undici (Node)", ["node", js]),
        Client("Bun fetch", ["bun", js], noH2: true, env: ["API": "fetch"]),
    ];
}

Server[] servers()
{
    const bin = (string name) => buildPath(work, "bin", name);
    const cert = buildPath(work, "root", "cert.pem"), key = buildPath(work, "root", "key.pem");
    const tail = [httpPort, httpsPort, cert, key];
    return [
        nginx(1),
        h2o(1),
        Server("hyper", [bin("hyper-server")] ~ tail),
        Server("Go net/http", [bin("go-server"), "net"] ~ tail),
        Server("fasthttp", [bin("go-server"), "fast"] ~ tail, noH2: true),
        Server("Kestrel", ["dotnet", buildPath(work, "dotnet-server", "server.dll")] ~ tail),
        Server("Node", ["node", buildPath(sources, "servers", "node.mjs")] ~ tail),
        Server("Bun", ["bun", buildPath(sources, "servers", "bun.mjs")] ~ tail, noH2: true),
        Server("sparkles:http", [bin("sparkles"), httpPort], cleartextH1Only: true),
        Server("sparkles:http, NODELAY", [bin("sparkles"), httpPort, "nodelay"], cleartextH1Only: true),
    ];
}

Server nginx(int workers)
    => Server("nginx", ["nginx", "-p", buildPath(work, "root"), "-e", "stderr",
        "-c", configure("nginx.conf", workers)]);

Server h2o(int workers)
    => Server("h2o", ["h2o", "-c", configure("h2o.conf", workers)]);

/// The server behind the client matrix. An HTTP/2 client multiplexes over one
/// connection, so one thread serves it: h2o's carries three times nginx's rate.
Server clientPeer(string protocol)
    => protocol == "h2" ? h2o(4) : nginx(4);

/// The bodies that servers read from files are on tmpfs: with them on ZFS, nginx
/// answered the 1 KiB file at 45,000 or at 137,000 requests/s from run to run.
string www()
    => buildPath(environment["XDG_RUNTIME_DIR"], "httpbench-www");

/// Fills a server's configuration template; returns the result's path.
string configure(string name, int workers)
{
    if (!www.exists)
    {
        www.mkdirRecurse;
        foreach (file, size; ["13": 0, "1k": 1024, "1m": 1 << 20])
            buildPath(www, file).write(size ? 'x'.repeat(size).array.to!string : "Hello, World!");
    }
    const path = buildPath(work, "root", name);
    path.write(buildPath(sources, "servers", name).readText
        .replace("@ROOT@", buildPath(work, "root"))
        .replace("@WWW@", www)
        .replace("@1K@", 'x'.repeat(1024).array.to!string)
        .replace("@HTTP@", httpPort).replace("@HTTPS@", httpsPort)
        .replace("@WORKERS@", workers.text)
        .replace("master_process off;", workers == 1 ? "master_process off;" : ""));
    return path;
}

int main(string[] args)
{
    enforce(args.length >= 3, "usage: run.d build|clients|servers|counters <work-directory> [<rounds> [<filter>]]");
    sources = ".".absolutePath.buildNormalizedPath;
    enforce(buildPath(sources, "clients").exists, "run it from docs/research/http/measurements");
    work = args[2].absolutePath;
    const rounds = args.length > 3 ? args[3].to!int : 7;
    const filter = args.length > 4 ? args[4] : "";
    scope (exit)
        if (www.exists)
            www.rmdirRecurse;
    switch (args[1])
    {
    case "build":
        build();
        break;
    case "clients":
        runClients(rounds, filter);
        break;
    case "servers":
        runServers(rounds, filter);
        break;
    case "counters":
        runCounters(filter);
        break;
    default:
        stderr.writeln("unknown mode ", args[1]);
        return 2;
    }
    return 0;
}

// ── building ────────────────────────────────────────────────────────────────

void build()
{
    foreach (directory; ["bin", "node", "java", "root/tmp"])
        buildPath(work, directory).mkdirRecurse;
    const bin = buildPath(work, "bin");
    const clientDir = buildPath(sources, "clients"), serverDir = buildPath(sources, "servers");

    const curl = ["pkg-config", "--cflags", "--libs", "libcurl"].output.split;
    (["cc", "-O2", "-Wall", buildPath(clientDir, "curl-multi.c"), "-o", buildPath(bin, "curl-multi")] ~ curl).check;

    foreach (source; ["clients/raw-epoll", "clients/raw-horizon", "servers/sparkles"])
    {
        ["dub", "build", "--single", buildPath(sources, source ~ ".d"), "-b", "checked"].check(sources);
        const product = "httpbench_" ~ (source == "servers/sparkles" ? "sparkles" : source.baseName.replace("-", "_"));
        const target = buildPath(bin, source.baseName);
        buildPath(sources, source.dirName, "build", product).copy(target);
        target.setAttributes(target.getAttributes | octalExecutable);
    }

    ["go", "build", "-o", buildPath(bin, "go-client"), "."].check(buildPath(clientDir, "go"));
    ["go", "build", "-o", buildPath(bin, "go-server"), "."].check(buildPath(serverDir, "go"));

    const cargo = buildPath(work, "cargo");
    ["cargo", "build", "--release", "--locked", "--target-dir", cargo].check(buildPath(clientDir, "hyper"));
    foreach (program; ["client", "server"])
    {
        const target = buildPath(bin, "hyper-" ~ program);
        buildPath(cargo, "release", program).copy(target);
        target.setAttributes(target.getAttributes | octalExecutable);
    }

    // The .NET SDK writes `obj/` beside the project: build copies.
    foreach (part; [["client", buildPath(clientDir, "dotnet")], ["server", buildPath(serverDir, "dotnet")]])
    {
        const project = buildPath(work, "dotnet-src", part[0]);
        project.mkdirRecurse;
        foreach (name; [part[0] ~ ".csproj", "Program.cs"])
            buildPath(part[1], name).copy(buildPath(project, name));
        ["dotnet", "build", "-c", "Release", "-nodeReuse:false", "-p:UseSharedCompilation=false", "-o", buildPath(work, "dotnet-" ~ part[0])].check(project);
    }

    foreach (name; ["client.mjs", "package.json", "package-lock.json"])
        buildPath(clientDir, "node", name).copy(buildPath(work, "node", name));
    ["npm", "ci"].check(buildPath(work, "node"));
    ["javac", "-d", buildPath(work, "java"), buildPath(clientDir, "java", "Client.java")].check;

    const root = buildPath(work, "root");
    ["openssl", "req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-nodes",
        "-keyout", buildPath(root, "key.pem"), "-out", buildPath(root, "cert.pem"), "-days", "30",
        "-subj", "/CN=localhost", "-addext", "subjectAltName=IP:127.0.0.1"].check;
}

enum octalExecutable = 73; // 0111

void check(const string[] command, string directory = null)
{
    writeln("$ ", command.join(" "));
    stdout.flush();
    const status = command.spawnProcess(workDir: directory).wait;
    enforce(status == 0, text(command[0], " exited with ", status));
}

string output(const string[] command)
{
    const result = command.execute;
    enforce(result.status == 0, command.join(" ") ~ ": " ~ result.output);
    return result.output;
}

// ── processes ───────────────────────────────────────────────────────────────

bool listening(string port)
{
    try
    {
        scope socket = new TcpSocket(new InternetAddress("127.0.0.1", port.to!ushort));
        socket.close();
        return true;
    }
    catch (Exception)
        return false;
}

/// Starts `server` on `cpus`, runs `action` with its pid, and stops it.
void serving(in Server server, string cpus, scope void delegate(int pid) action)
{
    foreach (port; [httpPort, httpsPort])
        enforce(!listening(port), "port " ~ port ~ " belongs to another process");
    auto log = File(buildPath(work, "server.log"), "w");
    auto process = (["taskset", "-c", cpus] ~ server.command)
        .spawnProcess(File("/dev/null"), log, log);
    scope (exit)
    {
        process.kill(SIGTERM);
        foreach (_; 0 .. 50)
        {
            if (process.tryWait.terminated)
                break;
            Thread.sleep(100.msecs);
        }
        if (!process.tryWait.terminated)
        {
            process.kill(SIGKILL);
            process.wait;
        }
    }
    foreach (_; 0 .. 100)
    {
        enforce(!process.tryWait.terminated, server.name ~ " did not start; see server.log");
        if (listening(httpPort) && (server.cleartextH1Only || listening(httpsPort)))
            break;
        Thread.sleep(100.msecs);
    }
    // `taskset` replaces itself, so this is the server's own pid.
    action(process.processID);
}

/// Fields 14 and 15 of `/proc/<pid>/stat`, in microseconds (USER_HZ is 100).
long[2] cpuOf(int pid)
{
    const stat = text("/proc/", pid, "/stat").readText.findSplitAfter(") ")[1].split;
    return [stat[11].to!long * 10_000, stat[12].to!long * 10_000];
}

long peakRssKb(int pid)
    => text("/proc/", pid, "/status").readText.findSplitAfter("VmHWM:")[1].split[0].to!long;

string loadAverage()
    => "/proc/loadavg".readText.split[0];

// ── the client matrix ───────────────────────────────────────────────────────

string[] clientCommand(in Client client, in Case c, int requests, int warmup)
    => ["taskset", "-c", measuredCpu] ~ client.command.dup
        ~ [c.url, requests.text, c.concurrency.text, warmup.text, c.protocol];

bool supports(T)(in T subject, in Case c)
    => !(subject.cleartextH1Only && (c.scheme == "https" || c.protocol == "h2"))
        && !(subject.noH2 && c.protocol == "h2");

void runClients(int rounds, string filter)
{
    JSONValue[][string] samples;
    foreach (round; 0 .. rounds)
        foreach (protocol; ["h1", "h2"])
            serving(clientPeer(protocol), otherCpus, (pid) {
                // Rotated, so that no client always follows the same neighbour.
                foreach (c; clientCases.filter!(c => c.protocol == protocol))
                    foreach (client; clients.rotated(round))
                    {
                        if (!client.supports(c) || !(client.name ~ c.label).canFind(filter))
                            continue;
                        const load = loadAverage;
                        const result = client.clientCommand(c, c.requests / client.divisor, c.warmup / client.divisor)
                            .execute(env: client.env);
                        enforce(result.status == 0, client.name ~ ", " ~ c.label ~ ": " ~ result.output);
                        auto sample = result.output.strip.split("\n")[$ - 1].parseJSON;
                        enforce(sample["errors"].integer == 0, text(client.name, ": ", sample));
                        enforce(sample["bytes"].integer >= sample["requests"].integer * (c.path == "/13" ? 13 : 1024));
                        record("clients", samples, client.name, c.label, round, load, sample);
                    }
            });
    foreach (c; clientCases)
        report(c.label, clients.map!(client => client.name).array, samples);
}

void record(string mode, ref JSONValue[][string] samples, string name, string label,
    int round, string load, JSONValue sample)
{
    const n = sample["requests"].number;
    const cpu = sample["user_us"].number + sample["sys_us"].number;
    sample["rps"] = n / (sample["wall_us"].number / 1e6);
    sample["cpu_per_request"] = cpu / n;
    sample["user_per_request"] = sample["user_us"].number / n;
    sample["sys_per_request"] = sample["sys_us"].number / n;
    sample["utilisation"] = cpu / sample["wall_us"].number;
    sample["name"] = name;
    sample["case"] = label;
    sample["round"] = round;
    sample["load"] = load.to!double;
    samples[name ~ "/" ~ label] ~= sample;
    buildPath(work, mode ~ ".jsonl").append(sample.toString ~ "\n");
    stderr.writefln("%s  %-24s %-28s %9.0f req/s  %7.2f us CPU/req  load %s",
        round, name, label, sample["rps"].number, sample["cpu_per_request"].number, load);
}

double number(in JSONValue value)
{
    import std.json : JSONType;

    return value.type == JSONType.integer ? value.integer : value.floating;
}

void report(string label, string[] names, JSONValue[][string] samples)
{
    writefln!"\n### %s\n"(label);
    writeln("| Subject | req/s (min–max) | CPU µs/req (min–max) | user + sys | busy | p50 µs | p99 µs | RSS MiB |");
    writeln("| --- | --- | --- | --- | --- | --- | --- | --- |");
    foreach (name; names)
        if (auto rows = name ~ "/" ~ label in samples)
        {
            const column = (string key) => (*rows).map!(row => row[key].number).array.sort.release;
            const rps = column("rps"), cpu = column("cpu_per_request");
            writefln!"| %s | %.0f k (%.0f–%.0f) | %.2f (%.2f–%.2f) | %.2f + %.2f | %.0f%% | %.0f | %.0f | %.1f |"(
                name, rps.median / 1e3, rps[0] / 1e3, rps[$ - 1] / 1e3,
                cpu.median, cpu[0], cpu[$ - 1],
                column("user_per_request").median, column("sys_per_request").median,
                column("utilisation").median * 100, column("p50_us").median, column("p99_us").median,
                column("rss_kb").median / 1024);
        }
}

double median(in double[] sorted)
    => sorted.length % 2 ? sorted[$ / 2] : (sorted[$ / 2 - 1] + sorted[$ / 2]) / 2;

T[] rotated(T)(T[] items, int by)
    => items[by % $ .. $] ~ items[0 .. by % $];

// ── the server matrix ───────────────────────────────────────────────────────

void runServers(int rounds, string filter)
{
    JSONValue[][string] samples;
    foreach (round; 0 .. rounds)
        foreach (server; servers.rotated(round))
            if (server.name.canFind(filter))
                serving(server, measuredCpu, (pid) {
                    foreach (c; serverCases)
                    {
                        if (!server.supports(c))
                            continue;
                        // At 41 ms a request, the full length takes minutes.
                        const few = server.name == "sparkles:http" ? 40 : 1;
                        h2load(c, max(c.concurrency, c.warmup / few));
                        const load = loadAverage;
                        const before = cpuOf(pid);
                        auto sample = h2load(c, c.requests / few);
                        const after = cpuOf(pid);
                        sample["user_us"] = after[0] - before[0];
                        sample["sys_us"] = after[1] - before[1];
                        sample["rss_kb"] = peakRssKb(pid);
                        record("servers", samples, server.name, c.label, round, load, sample);
                    }
                });
    foreach (c; serverCases)
        report(c.label, servers.map!(server => server.name).array, samples);
}

/// One closed-loop h2load run: 64 connections, or for HTTP/2 four connections
/// of 16 streams each.
JSONValue h2load(in Case c, int requests)
{
    const shape = c.protocol == "h2" ? ["-c4", "-m16"] : ["--h1", text("-c", c.concurrency)];
    const result = (["taskset", "-c", otherCpus, "h2load", "-t4", "-n", requests.text] ~ shape ~ c.url).execute;
    enforce(result.status == 0 && result.output.canFind(text(requests, " succeeded, 0 failed")), result.output);
    const lines = result.output.split("\n");
    const summary = lines.find!(l => l.startsWith("finished in "))[0].split;
    const latency = lines.find!(l => l.startsWith("request "))[0].split;
    // request : min max median p95 p99 mean sd +/-sd
    return JSONValue([
        "requests": JSONValue(requests),
        "wall_us": JSONValue(summary[2].stripRight(',').microseconds),
        "p50_us": JSONValue(latency[4].microseconds),
        "p99_us": JSONValue(latency[6].microseconds),
    ]);
}

double microseconds(string duration)
{
    foreach (unit, factor; ["us": 1.0, "ms": 1e3])
        if (duration.endsWith(unit))
            return duration[0 .. $ - unit.length].to!double * factor;
    return duration.stripRight('s').to!double * 1e6;
}

// ── counters ────────────────────────────────────────────────────────────────

/// The difference between a run of 3 n and one of n requests, so that start-up,
/// warm-up and exit cancel out.
void runCounters(string filter)
{
    writeln("| Client | Case | task-clock µs/req | instructions:u /req | instructions:k /req | system calls /req | the most frequent |");
    writeln("| --- | --- | --- | --- | --- | --- | --- |");
    foreach (protocol; ["h1", "h2"])
        serving(clientPeer(protocol), otherCpus, (pid) {
            foreach (c; clientCases.filter!(c => c.protocol == protocol))
                foreach (client; clients)
                {
                    if (!client.supports(c) || !(client.name ~ c.label).canFind(filter))
                        continue;
                    const n = c.path == "/1m" ? 2_000 : 50_000;
                    const double[3][2] counts = [perfCounters(client, c, n), perfCounters(client, c, 3 * n)];
                    const perRequest = (int i) => (counts[1][i] - counts[0][i]) / (2.0 * n);
                    const calls = [systemCalls(client, c, n / 5), systemCalls(client, c, 3 * n / 5)];
                    double[string] perCall;
                    foreach (name, count; calls[1])
                        perCall[name] = (count - calls[0].get(name, 0)) / (2.0 * n / 5);
                    const names = perCall.keys.sort!((a, b) => perCall[a] > perCall[b]).array;
                    writefln!"| %s | %s | %.2f | %.0f | %.0f | %.2f | %s |"(client.name, c.label,
                        perRequest(0) / 1e3, perRequest(1), perRequest(2),
                        perCall.values.sum,
                        names.filter!(name => perCall[name] >= 0.01)
                            .map!(name => format!"`%s` %.2f"(name, perCall[name])).join(", "));
                    stdout.flush();
                }
        });
}

/// On-CPU nanoseconds and user and kernel instructions of one run, each the
/// median of three. The task clock runs through softirq processing on the
/// task's back, which `getrusage` leaves out under CONFIG_IRQ_TIME_ACCOUNTING.
double[3] perfCounters(in Client client, in Case c, int requests)
{
    const path = buildPath(work, "perf.csv");
    double[][3] columns;
    foreach (_; 0 .. 3)
    {
        const result = (["perf", "stat", "-x", ",", "-o", path, "-e", "task-clock,instructions:u,instructions:k"]
            ~ client.clientCommand(c, requests, c.warmup / client.divisor)).execute(env: client.env);
        enforce(result.status == 0, result.output);
        const rows = path.readText.split("\n")
            .filter!(l => l.canFind(",task-clock") || l.canFind(",instructions:")).array;
        enforce(rows.length == 3, path.readText);
        foreach (i, row; rows)
            // The task clock is in milliseconds.
            columns[i] ~= row.split(",")[0].to!double * (i == 0 ? 1e6 : 1);
    }
    return [columns[0].sort.release.median, columns[1].sort.release.median, columns[2].sort.release.median];
}

long[string] systemCalls(in Client client, in Case c, int requests)
{
    const path = buildPath(work, "strace.txt");
    const result = (["strace", "-f", "-c", "-o", path]
        ~ client.clientCommand(c, requests, 1_000)).execute(env: client.env);
    enforce(result.status == 0, result.output);
    long[string] counts;
    foreach (row; path.readText.split("\n").map!split)
        // % time, seconds, usecs/call, calls, [errors,] syscall
        if (row.length >= 5 && row[0].canFind('.') && row[$ - 1] != "total")
            counts[row[$ - 1]] = row[3].to!long;
    return counts;
}

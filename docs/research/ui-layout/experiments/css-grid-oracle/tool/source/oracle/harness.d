/**
 * The browser side: a one-page localhost server per engine, the launchers of
 * the three Nix-pinned engines (from the `ui-research` dev shell), the
 * calibration check, and the raw run each engine produces.
 *
 * No WebDriver: each engine is started headless on the page's URL; the page
 * `POST`s its calibration, then every fixture's boxes, and the engine is
 * killed (with its whole process group).
 */
module oracle.harness;

import core.time : Duration, MonoTime, msecs, seconds;
import std.algorithm : canFind, startsWith;
import std.array : appender, split;
import std.conv : to;
import std.exception : enforce;
import std.file : mkdirRecurse, rmdirRecurse, tempDir;
import std.format : format;
import std.json : JSONType, JSONValue, parseJSON;
import std.path : buildPath;
import std.process : environment, execute, Pid, spawnProcess, tryWait, wait, Config;
import std.socket;
import std.stdio : File, stderr;
import std.string : indexOf, strip, toLower;

/// What one engine's run produced: the page's `POST`, or why there is none.
struct EngineResult
{
    string engine, version_;
    string error;
    JSONValue result; /// `{ua, calibration, timing, fixtures}`
    double wallSeconds = 0;
}

/// The command line that starts `engine` on `url` with a fresh profile in `profile`.
string[] launcher(string engine, string url, string profile)
{
    switch (engine)
    {
    case "chromium":
        return [environment.get("CHROME_BIN", "chromium"), "--headless", "--no-sandbox", "--disable-gpu",
            "--user-data-dir=" ~ profile, "--no-first-run", "--disable-extensions", url];
    case "firefox":
        return [environment.get("FIREFOX", "firefox"), "--headless", "--no-remote", "--profile", profile, url];
    case "webkit":
        // WebKitGTK under Xvfb's default DPI scales every length (a 10 px box
        // measured 9.9965): -dpi 96 is required, and the probe checks it.
        const mb = environment.get("MINIBROWSER", null);
        enforce(mb.length, "$MINIBROWSER is not set: run from `nix develop .#ui-research`");
        return [environment.get("XVFB_RUN", "xvfb-run"), "-a", "-s", "-screen 0 1280x1024x24 -dpi 96", "sh",
            "-c", `unset WAYLAND_DISPLAY; export GDK_BACKEND=x11 XDG_CACHE_HOME="$1"; exec "$2" "$0"`, url,
            profile, mb];
    default:
        throw new Exception("unknown engine " ~ engine);
    }
}

/// The engine's version, as goldens record it ("Chromium 156.0.8078.47", "Firefox 158.0.1", "WebKitGTK 2.54.1").
string engineVersion(string engine)
{
    string[] cmd;
    switch (engine)
    {
    case "chromium": cmd = [environment.get("CHROME_BIN", "chromium"), "--version"]; break;
    case "firefox": cmd = [environment.get("FIREFOX", "firefox"), "--version"]; break;
    case "webkit": cmd = [environment.get("MINIBROWSER", "MiniBrowser"), "--version"]; break;
    default: throw new Exception("unknown engine " ~ engine);
    }
    auto r = execute(cmd);
    enforce(r.status == 0, engine ~ ": " ~ cmd[0] ~ " --version failed");
    auto v = r.output.strip;
    if (v.startsWith("Mozilla "))
        v = v["Mozilla ".length .. $];
    return v;
}

/// Checks the calibration probe: a 10 px box is 10 px, Ahem "HHHH" is 40 px, one device pixel per CSS px.
string calibrationError(in JSONValue cal)
{
    double n(string k)
    {
        auto v = k in cal.object;
        if (v is null)
            return double.nan;
        return v.type == JSONType.integer ? v.integer : v.type == JSONType.float_ ? v.floating : double.nan;
    }

    if (n("box") != 10)
        return format!"calibration: a 10px box measures %s"(n("box"));
    if (n("text") != 40)
        return format!"calibration: Ahem HHHH measures %s, not 40 (font not loaded, or scaled)"(n("text"));
    if (n("dpr") != 1)
        return format!"calibration: devicePixelRatio %s"(n("dpr"));
    return null;
}

/// Serves `page` to one `engine`, launched headless, until it `POST`s its result or `timeout` passes.
EngineResult runEngine(string engine, string page, Duration timeout)
{
    EngineResult r;
    r.engine = engine;
    r.version_ = engineVersion(engine);

    auto listener = new TcpSocket;
    scope (exit)
        listener.close();
    listener.setOption(SocketOptionLevel.SOCKET, SocketOption.REUSEADDR, true);
    listener.bind(new InternetAddress("127.0.0.1", InternetAddress.PORT_ANY));
    listener.listen(64);
    const port = (cast(InternetAddress) listener.localAddress).port;
    const url = format!"http://127.0.0.1:%d/"(port);

    const profile = buildPath(tempDir, format!"css-grid-oracle-%s-%d"(engine, port));
    mkdirRecurse(profile);
    scope (exit)
        rmdirRecurse(profile);

    auto log = File(buildPath(profile, "..", format!"css-grid-oracle-%s-%d.log"(engine, port)), "w");
    // setsid: the engine and every helper it forks form one process group, killed together.
    auto pid = spawnProcess(["setsid"] ~ launcher(engine, url, profile), File("/dev/null"), log, log);
    scope (exit)
        killGroup(pid);

    const t0 = MonoTime.currTime;
    auto set = new SocketSet;
    while (MonoTime.currTime - t0 < timeout)
    {
        if (tryWait(pid).terminated && engine != "webkit")
        {
            r.error = engine ~ " exited before reporting";
            break;
        }
        set.reset();
        set.add(listener);
        if (Socket.select(set, null, null, 500.msecs) <= 0)
            continue;
        auto conn = listener.accept();
        scope (exit)
            conn.close();
        conn.setOption(SocketOptionLevel.SOCKET, SocketOption.RCVTIMEO, 5.seconds);
        string method, path;
        string body_;
        if (!readRequest(conn, method, path, body_))
            continue;
        if (method == "GET" && (path == "/" || path.startsWith("/?")))
            respond(conn, 200, "text/html; charset=utf-8", page);
        else if (method == "POST" && path == "/calibration")
        {
            respond(conn, 204, null, null);
            const err = calibrationError(parseJSON(body_));
            if (err !is null)
            {
                r.error = engine ~ ": " ~ err;
                break;
            }
        }
        else if (method == "POST" && path == "/result")
        {
            respond(conn, 204, null, null);
            r.result = parseJSON(body_);
            break;
        }
        else
            respond(conn, 404, "text/plain", "not found");
    }
    r.wallSeconds = (MonoTime.currTime - t0).total!"msecs" / 1000.0;
    if (r.error is null && r.result.type != JSONType.object)
        r.error = format!"%s: no result within %s"(engine, timeout);
    return r;
}

private void killGroup(Pid pid)
{
    import core.sys.posix.signal : kill, SIGKILL, SIGTERM;
    import core.thread : Thread;

    const p = pid.processID;
    kill(-p, SIGTERM);
    foreach (_; 0 .. 50)
    {
        if (tryWait(pid).terminated)
            return;
        Thread.sleep(100.msecs);
    }
    kill(-p, SIGKILL);
    wait(pid);
}

/// Reads one HTTP/1.1 request: the request line, the headers, a `Content-Length` body.
private bool readRequest(Socket s, out string method, out string path, out string body_)
{
    auto buf = appender!(char[]);
    char[65536] chunk;
    ptrdiff_t headEnd = -1;
    size_t contentLength = 0;
    while (true)
    {
        const n = s.receive(chunk[]);
        if (n <= 0)
            return false;
        buf.put(chunk[0 .. n]);
        if (headEnd < 0)
        {
            headEnd = buf[].indexOf("\r\n\r\n");
            if (headEnd >= 0)
            {
                const head = buf[][0 .. headEnd].idup;
                auto lines = head.split("\r\n");
                auto first = lines[0].split(" ");
                if (first.length < 2)
                    return false;
                method = first[0];
                path = first[1];
                foreach (l; lines[1 .. $])
                {
                    const c = l.indexOf(':');
                    if (c > 0 && l[0 .. c].strip.toLower == "content-length")
                        contentLength = l[c + 1 .. $].strip.to!size_t;
                }
            }
        }
        if (headEnd >= 0 && buf[].length >= headEnd + 4 + contentLength)
        {
            body_ = buf[][headEnd + 4 .. headEnd + 4 + contentLength].idup;
            return true;
        }
    }
}

private void respond(Socket s, int status, string type, string body_)
{
    const reason = status == 200 ? "OK" : status == 204 ? "No Content" : "Not Found";
    auto h = format!"HTTP/1.1 %d %s\r\nConnection: close\r\nCache-Control: no-store\r\nContent-Length: %d\r\n"(status,
        reason, body_.length);
    if (type.length)
        h ~= "Content-Type: " ~ type ~ "\r\n";
    h ~= "\r\n";
    sendAll(s, h);
    sendAll(s, body_);
}

private void sendAll(Socket s, const(char)[] data)
{
    while (data.length)
    {
        const n = s.send(data);
        if (n <= 0)
            return;
        data = data[n .. $];
    }
}

/// Private, one-use program resume records. Workspace metadata holds only a
/// random lookup key. The command never enters the exit banner or log.
module resume;

import core.sys.posix.sys.stat : lstat, mkdir, stat_t, S_ISDIR, S_ISREG;
import core.sys.posix.unistd : getuid, geteuid, getgid, getegid, access, X_OK, unlink;
import sparkles.terminal_view.program_resume : ResumeCandidate;
import sparkles.terminal_view.component : TerminalViewOptions;
import sparkles.wired.json : readJSONFile, toJSON;
import settings : ProgramResumeConfig, ResumeMode;
import std.algorithm.searching : canFind;
import std.conv : text;
import std.file : exists, isDir, isFile, mkdirRecurse, readLink;
import std.path : buildPath, dirName;
import std.string : toStringz;

struct ResumePlan
{
    int format = 1;
    uint uid;
    uint pane;
    string context;
    string[] argv;
    string cwd;
    bool required;
    bool first;
}

private bool validKey(string key) @safe pure nothrow @nogc
{
    if (key.length != 36)
        return false;
    foreach (char c; key)
        if (!(c >= '0' && c <= '9' || c >= 'a' && c <= 'f' || c == '-'))
            return false;
    return true;
}

private bool usable(string s) @safe pure nothrow @nogc
{
    foreach (char c; s)
        if (c < ' ' || c == 127)
            return false;
    return true;
}

private bool valid(in ResumePlan plan) @safe pure
{
    if (plan.format != 1 || !plan.argv.length || plan.argv.length > 64
        || !plan.argv[0].length || plan.argv[0][0] == '-'
        || (plan.argv[0][0] != '/' && plan.argv[0].canFind('/'))
        || !usable(plan.cwd) || (plan.required && !plan.cwd.length)
        || (plan.cwd.length && plan.cwd[0] != '/'))
        return false;
    foreach (arg; plan.argv)
        if (!usable(arg))
            return false;
    return true;
}

struct ResumeStore
{
    string directory;
    string context;
    string defaultCwd;
    string path;
    ProgramResumeConfig policy;
    string guestLauncher;
    string bash;

    /// Only a literal absolute command and explicit working directory can
    /// qualify. Never grant trust to a PATH lookup, guest or shell startup.
    bool trusted(in ResumePlan p) const @safe pure =>
        policy.mode == ResumeMode.trusted && !guestLauncher.length && valid(p)
        && p.context == context && p.first && p.required && p.argv[0][0] == '/'
        && p.argv == policy.trustedArgv && p.cwd == policy.trustedCwd;

    /// Keep a private directory even with a permissive umask. Refuse an
    /// unsafe state root, symlink or inherited elevated privileges.
    bool open(string workspace, string identity, string cwd, string searchPath) @system
    {
        this = ResumeStore.init;
        if (!getuid() || getuid() != geteuid() || getgid() != getegid()
            || !workspace.length || workspace[0] != '/' || !identity.length)
            return false;
        const parent = workspace.dirName;
        try
            mkdirRecurse(parent);
        catch (Exception)
            return false;
        stat_t st;
        if (lstat(parent.toStringz, &st) || !S_ISDIR(st.st_mode)
            || st.st_uid != getuid() || (st.st_mode & 0x12)) // group/other writable
            return false;
        const dir = buildPath(parent, "resume");
        import std.conv : octal;
        mkdir(dir.toStringz, octal!700);
        if (lstat(dir.toStringz, &st) || !S_ISDIR(st.st_mode)
            || st.st_uid != getuid() || (st.st_mode & octal!777) != octal!700)
            return false;
        directory = dir;
        context = identity;
        defaultCwd = cwd;
        path = searchPath;
        return true;
    }

    bool discard(string key) @system
    {
        import core.stdc.errno : errno, ENOENT;

        if (!directory.length || !validKey(key))
            return false;
        return unlink(buildPath(directory, key).toStringz) == 0 || errno == ENOENT;
    }

    bool update(string key, uint pane, int child, in ResumeCandidate candidate) @system
    {
        if (!candidate.pid)
            return discard(key);
        ResumePlan p;
        p.uid = getuid();
        p.context = context;
        p.pane = pane;
        p.first = child == candidate.pid;
        foreach (i; 0 .. candidate.count)
            p.argv ~= candidate.argument(i).idup;
        p.required = candidate.cwd.length != 0;
        if (p.required)
            p.cwd = candidate.cwd.idup;
        else if (!guestLauncher.length)
        {
            try
            {
                const dir = readLink(text("/proc/", candidate.pid, "/cwd"));
                if (usable(dir) && dir.isDir)
                    p.cwd = dir;
            }
            catch (Exception) {}
        }
        return store(key, p);
    }

    private bool store(string key, ResumePlan plan) @system
    {
        if (!directory.length || !validKey(key))
            return false;
        if (valid(plan) && publish(buildPath(directory, key), plan))
            return true;
        discard(key); // an old command is no longer current
        return false;
    }

    private bool publish(string file, ResumePlan plan) @system
    {
        auto json = toJSON(plan);
        return !json.hasError && writePrivate(file, json.value[]);
    }

    private bool writePrivate(string file, scope const(char)[] bytes) @system
    {
        import core.sys.posix.fcntl : openFile = open, O_WRONLY, O_CREAT, O_EXCL, O_CLOEXEC;
        import core.sys.posix.unistd : close, write, fsync;
        import core.stdc.stdio : rename;
        import std.conv : octal;
        import std.uuid : randomUUID;

        const tmp = buildPath(directory, ".tmp-" ~ randomUUID().toString());
        const fd = openFile(tmp.toStringz, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, octal!600);
        if (fd < 0)
            return false;
        scope (exit) unlink(tmp.toStringz);
        const ok = write(fd, bytes.ptr, bytes.length) == bytes.length && !fsync(fd);
        return !close(fd) && ok && !rename(tmp.toStringz, file.toStringz);
    }

    /// Only a successful unlink can authorize an offer. Two instances
    /// racing to restore the same workspace cannot both use this file.
    bool take(string key, uint pane, out ResumePlan plan) @system
    {
        import std.conv : octal;

        if (!directory.length || !validKey(key))
            return false;
        const file = buildPath(directory, key);
        stat_t st;
        if (lstat(file.toStringz, &st) || !S_ISREG(st.st_mode) || st.st_uid != getuid())
            return false;
        if ((st.st_mode & octal!77) || st.st_nlink != 1 || st.st_size > 64 * 1024)
        {
            discard(key);
            return false;
        }
        auto r = readJSONFile!ResumePlan(file);
        if (unlink(file.toStringz) || r.hasError || !valid(r.value)
            || r.value.uid != getuid() || r.value.context != context || r.value.pane != pane)
            return false;
        plan = r.value;
        return true;
    }

    /// Resolve a bare name against the launch environment. Never pass an
    /// argument through a shell parser or a shell's builtin lookup.
    bool prepare(in ResumePlan plan, ref TerminalViewOptions o) @system
    {
        import std.algorithm.iteration : splitter;

        if (!valid(plan) || plan.uid != getuid() || getuid() != geteuid()
            || plan.context != context || !directory.length)
            return false;
        string cwd = plan.cwd;
        try
        {
            if (guestLauncher.length)
            {
                // Only the adapter knows the guest namespace. Never probe a
                // guest path or run its command directly on Android.
                if (guestLauncher[0] != '/' || !guestLauncher.isFile
                    || access(guestLauncher.toStringz, X_OK) || o.env is null)
                    return false;
                o.program = guestLauncher.toStringz;
                o.argv = [o.program, plan.cwd.toStringz];
                foreach (arg; plan.argv)
                    o.argv ~= arg.toStringz;
                o.argv ~= null;
                o.shellCommand = null;
                o.cwd = defaultCwd.toStringz;
                o.requireCwd = true;
                return true;
            }
            if (!cwd.length || !cwd.isDir || access(cwd.toStringz, X_OK))
            {
                if (plan.required)
                    return false;
                cwd = defaultCwd;
            }
            if (!cwd.length || cwd[0] != '/' || !cwd.isDir)
                return false;
            if (!plan.first && bash.length)
                return prepareBash(plan, cwd, o);
            string exe = plan.argv[0];
            if (exe[0] != '/')
            {
                foreach (dir; path.splitter(':'))
                {
                    if (!dir.length || dir[0] != '/')
                        continue;
                    const candidate = buildPath(dir, exe);
                    if (candidate.exists && candidate.isFile && !access(candidate.toStringz, X_OK))
                    {
                        exe = candidate;
                        break;
                    }
                }
            }
            if (exe[0] != '/' || !exe.isFile || access(exe.toStringz, X_OK))
                return false;
            o.program = exe.toStringz;
            o.argv = null;
            foreach (arg; plan.argv)
                o.argv ~= arg.toStringz;
            o.argv ~= null;
            o.shellCommand = null;
            o.cwd = cwd.toStringz;
            o.requireCwd = true;
            return true;
        }
        catch (Exception)
            return false;
    }

    private bool prepareBash(in ResumePlan plan, string cwd, ref TerminalViewOptions o) @system
    {
        import std.uuid : randomUUID;

        if (bash[0] != '/' || !bash.isFile || access(bash.toStringz, X_OK))
            return false;
        const rc = buildPath(directory, ".bash-" ~ randomUUID().toString());
        string data;
        foreach (arg; plan.argv)
            data ~= arg ~ '\0';
        if (!writePrivate(rc, bashStartup))
            return false;
        if (!writePrivate(rc ~ ".args", data))
        {
            unlink(rc.toStringz);
            return false;
        }
        o.program = bash.toStringz;
        o.argv = ["bash".ptr, "--rcfile".ptr, rc.toStringz, "-i".ptr, null];
        o.cwd = cwd.toStringz;
        o.requireCwd = true;
        o.shellCommand = null;
        return true;
    }
}

// Fixed source only. Load the vector once, before startup files run. Append
// the foreground job after the user's prompt hooks, then remove our hook.
private enum bashStartup = `
if ! builtin mapfile -d '' -t __sparkles_args < "${BASH_SOURCE[0]}.args"; then
    builtin exit 126
fi
command rm -f -- "${BASH_SOURCE[0]}" "${BASH_SOURCE[0]}.args" || builtin exit 126
__sparkles_dir=$PWD
if [[ -f ~/.bashrc ]]; then builtin source ~/.bashrc; fi
__sparkles_resume() {
    builtin unset 'PROMPT_COMMAND[-1]'
    builtin unset -f __sparkles_resume
    local -a argv=("${__sparkles_args[@]}")
    local dir=$__sparkles_dir
    builtin unset __sparkles_args __sparkles_dir
    (builtin cd -- "$dir" && builtin exec -a "${argv[0]}" -- "${argv[@]}")
}
PROMPT_COMMAND+=('__sparkles_resume')
`;

/// Quote every argument independently. Even invisible Unicode formatting
/// shows up as explicit bytes on the review surface.
string quoted(string s) @safe pure
{
    enum hex = "0123456789abcdef";
    string result = `"`;
    foreach (char c; s)
        if (c <= ' ' || c > '~' || c == '"' || c == '\\')
            result ~= `\x` ~ hex[c >> 4] ~ hex[c & 15];
        else
            result ~= c;
    return result ~ `"`;
}

///
@("resume.privateSingleUseAndLiteralArguments")
@system unittest
{
    import sparkles.test_utils.tmpfs : TmpFS;
    import sparkles.test_runner.skip : skipTest;
    import std.string : fromStringz;
    import std.uuid : randomUUID;

    if (!getuid())
        return skipTest("elevated resume is disabled");
    auto tmp = TmpFS.create();
    ResumeStore store;
    assert(store.open(buildPath(tmp.dir, "workspace.json"), "linux", "/", "/bin:/usr/bin"));
    const key = randomUUID().toString();
    ResumePlan plan;
    plan.context = "linux";
    plan.uid = getuid();
    plan.argv = ["sh", "", "$(echo unsafe)", "a; b", "a\u202eb"];
    assert(quoted(plan.argv[$-1]) == `"a\xe2\x80\xaeb"`);
    assert(quoted(" a  b ") == `"\x20a\x20\x20b\x20"`);
    assert(store.store(key, plan));
    ResumePlan restored;
    assert(store.take(key, 0, restored));
    assert(restored == plan);
    TerminalViewOptions o;
    assert(store.prepare(restored, o));
    foreach (i, arg; plan.argv)
        assert(o.argv[i].fromStringz == arg);
    assert(o.shellCommand is null && o.argv[$-1] is null);
    assert(!store.take(key, 0, restored));
    import std.file : setAttributes;
    import std.conv : octal;

    assert(store.store(key, plan));
    const file = buildPath(store.directory, key);
    setAttributes(file, octal!644);
    assert(!store.take(key, 0, restored) && !file.exists);
    assert(store.store(key, plan));
    assert(!store.take(key, 1, restored) && !file.exists);
    ++plan.uid;
    assert(store.store(key, plan));
    assert(!store.take(key, 0, restored) && !file.exists);
    --plan.uid;
    plan.required = true;
    plan.cwd = buildPath(tmp.dir, "missing");
    assert(!store.prepare(plan, o));
    assert(store.store(key, plan));
    store.context = "different";
    assert(!store.take(key, 0, restored));
    assert(!store.discard("../workspace.json"));
}

///
@("resume.trustRequiresExactContextVectorAndDirectory")
@safe pure unittest
{
    ResumeStore store;
    store.context = "local";
    store.policy = ProgramResumeConfig(ResumeMode.trusted, ["/bin/example", "ok"], "/home");
    ResumePlan plan;
    plan.context = "local";
    plan.required = plan.first = true;
    plan.cwd = "/home";
    plan.argv = ["/bin/example", "ok"];
    assert(store.trusted(plan));
    plan.argv ~= "";
    assert(!store.trusted(plan));
    plan.argv = store.policy.trustedArgv;
    plan.cwd = "/tmp";
    assert(!store.trusted(plan));
    plan.cwd = "/home";
    store.guestLauncher = "/adapter";
    assert(!store.trusted(plan));
}

///
@("resume.guestPathsStayInTheGuest")
@system unittest
{
    import std.string : fromStringz;

    ResumeStore store;
    store.directory = "/private";
    store.context = "guest:test";
    store.guestLauncher = "/bin/sh"; // stand-in, inspect only
    store.defaultCwd = "/";
    ResumePlan plan;
    plan.uid = getuid();
    plan.context = store.context;
    plan.cwd = "/guest-only/home";
    plan.required = true;
    plan.argv = ["/guest-only/program", "", "two words", "a; b"];
    TerminalViewOptions o;
    assert(!store.prepare(plan, o)); // no session environment
    o.env = ["PATH=/guest-only/bin".ptr, null];
    assert(store.prepare(plan, o));
    assert(o.program.fromStringz == store.guestLauncher && o.cwd.fromStringz == "/");
    assert(o.argv[1].fromStringz == plan.cwd);
    foreach (i, arg; plan.argv)
        assert(o.argv[i+2].fromStringz == arg);
    store.guestLauncher = "/guest-adapter-missing";
    assert(!store.prepare(plan, o));
}

///
@("resume.bashReadsDataOnceAfterStartup")
@system unittest
{
    import sparkles.test_utils.tmpfs : TmpFS;
    import sparkles.test_runner.skip : skipTest;
    import std.file : write;
    import std.process : executeShell, execute;
    import std.string : fromStringz, strip;

    auto shell = executeShell("command -v bash");
    if (!getuid() || shell.status)
        return skipTest("requires unprivileged user and bash");
    auto tmp = TmpFS.create();
    auto root = tmp.dir;
    ResumeStore store;
    assert(store.open(buildPath(root, "workspace.json"), "bash", root, "/bin"));
    store.bash = shell.output.strip;
    write(buildPath(root, ".bashrc"), "PROMPT_COMMAND='echo prompt-hook'\n");
    ResumePlan p;
    p.uid = getuid();
    p.context = "bash";
    p.argv = ["printf", "data=<%s>|<%s>|<%s>", "", "a; b", "$(echo unsafe)"];
    TerminalViewOptions o;
    assert(store.prepare(p, o));
    const rc = o.argv[2].fromStringz.idup;
    // The test shell reads EOF, so it leaves immediately after its first prompt.
    const probe = execute(["/bin/sh", "-c", `exec "$@" </dev/null`, "probe",
        store.bash, "--rcfile", rc, "-i"], ["HOME":root]);
    assert(probe.output.canFind("prompt-hook\ndata=<>|<a; b>|<$(echo unsafe)>"), probe.output);
    assert(!rc.exists && !(rc ~ ".args").exists);
}

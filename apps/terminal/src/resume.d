/// Private, one-use program resume records. Workspace metadata holds only a
/// random lookup key. The command never enters the exit banner or log.
module resume;

import core.sys.posix.sys.stat : fstat, lstat, stat_t, S_ISDIR, S_ISREG;
import core.sys.posix.unistd : access, getegid, geteuid, getgid, getuid, X_OK;

import std.algorithm.searching : canFind;
import std.conv : octal, text;
import std.file : exists, isDir, isFile, mkdirRecurse, readLink;
import std.path : buildPath, dirName;
import std.string : toStringz;
import std.uuid : randomUUID;

import sparkles.base.vfs : ambientAuthority, AtomicMode, CreateDefault, Dir, ErrorKind,
    openRoot, OpenMode, Rights;
import sparkles.event_horizon.sys.vfs : BlockingVfs;
import sparkles.terminal_view.component : TerminalViewOptions;
import sparkles.terminal_view.osc_scan : isOscText;
import sparkles.terminal_view.program_resume : ResumeCandidate;
import sparkles.wired.json : fromJSON, toJSON;

import settings : ProgramResumeConfig, ResumeMode;

/// The private record. Only a random key crosses into the workspace file.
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

private bool valid(in ResumePlan plan) @safe pure
{
    if (plan.format != 1 || !plan.argv.length || plan.argv.length > ResumeCandidate.maxArguments
        || !plan.argv[0].length || plan.argv[0][0] == '-'
        || (plan.argv[0][0] != '/' && plan.argv[0].canFind('/'))
        || !isOscText(plan.cwd) || (plan.required && !plan.cwd.length)
        || (plan.cwd.length && plan.cwd[0] != '/'))
        return false;
    foreach (arg; plan.argv)
        if (!isOscText(arg))
            return false;
    return true;
}

/// All filesystem operations are relative to a checked private directory.
/// A separate handle per operation keeps the workspace free of open files.
struct ResumeStore
{
    private enum Rights rights = cast(Rights)(Rights.lookup | Rights.create | Rights.write
        | Rights.read | Rights.rename | Rights.remove);
    private alias Directory = Dir!(BlockingVfs, rights);
    private enum maximumBytes = 64 * 1024;
    private enum durable = AtomicMode(syncDirectory: true);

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
        Directory handle;
        if (!openDirectory(parent, handle, create: true))
            return false;
        directory = buildPath(parent, "resume");
        context = identity;
        defaultCwd = cwd;
        path = searchPath;
        return true;
    }

    // The workspace path comes from the platform. Refuse a linked state
    // directory and compare the open handle with the entry we inspected.
    // openDir then resolves the one child without following a symlink.
    private static bool openDirectory(string parent, out Directory dir, bool create = false) @system
    {
        import core.lifetime : move;
        import sparkles.base.text.cstring : toTempStringz;

        stat_t entry, st;
        if (lstat(parent.toTempStringz.ptr, &entry) || !S_ISDIR(entry.st_mode))
            return false;
        auto fs = new BlockingVfs;
        auto root = openRoot!rights(fs, parent, ambientAuthority(), create: CreateDefault.ownerOnly);
        if (root.hasError || fstat(fs.borrowFd(root.value.backendHandle).fd, &st)
            || st.st_dev != entry.st_dev || st.st_ino != entry.st_ino
            || st.st_uid != getuid() || (st.st_mode & octal!22))
            return false;
        if (create)
        {
            auto made = root.value.mkdirAt("resume");
            if (made.hasError && made.error.kind != ErrorKind.exists)
                return false;
        }
        auto child = root.value.openDir("resume");
        if (child.hasError || fstat(fs.borrowFd(child.value.backendHandle).fd, &st)
            || st.st_uid != getuid() || (st.st_mode & octal!777) != octal!700)
            return false;
        dir = move(child.value);
        return true;
    }

    /// Withdraw a record, including one whose owner has already cleared it.
    bool discard(string key) @system
    {
        Directory dir;
        if (!directory.length || !validKey(key) || !openDirectory(directory.dirName, dir))
            return false;
        auto removed = dir.unlinkAt(key);
        return !removed.hasError || removed.error.kind == ErrorKind.notFound;
    }

    /// Capture the owner's local cwd only when its paths have host meaning.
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
                if (isOscText(dir) && dir.isDir)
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
        Directory dir;
        if (!openDirectory(directory.dirName, dir))
            return false;
        if (valid(plan))
        {
            auto json = toJSON(plan);
            if (!json.hasError && json.value.length <= maximumBytes
                && !dir.writeFileAtomic!durable(key, json.value[]).hasError)
                return true;
        }
        dir.unlinkAt(key); // an old command is no longer current
        return false;
    }

    /// A rename claims the record before reading. Another restorer cannot
    /// claim it too, and publishing a newer report cannot change this read.
    bool take(string key, uint pane, out ResumePlan plan) @system
    {
        Directory dir;
        if (!directory.length || !validKey(key) || !openDirectory(directory.dirName, dir))
            return false;
        const claim = ".take-" ~ randomUUID().toString();
        if (dir.renameAt(key, dir, claim).hasError)
            return false;
        auto file = dir.openFile!(OpenMode.regularRead)(claim);
        if (file.hasError)
        {
            dir.unlinkAt(claim);
            return false;
        }
        stat_t st;
        const checked = fstat(file.value.borrowFd.fd, &st) == 0 && S_ISREG(st.st_mode)
            && st.st_uid == getuid() && !(st.st_mode & octal!77) && st.st_nlink == 1
            && st.st_size > 0 && st.st_size <= maximumBytes;
        if (dir.unlinkAt(claim).hasError || !checked)
            return false;
        auto bytes = new ubyte[cast(size_t) st.st_size];
        size_t used;
        while (used < bytes.length)
        {
            auto n = file.value.read(bytes[used .. $]);
            if (n.hasError || !n.value)
                return false;
            used += n.value;
        }
        auto r = fromJSON!ResumePlan(cast(const(char)[]) bytes);
        if (r.hasError || !valid(r.value)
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
        Directory dir;
        if (bash[0] != '/' || !bash.isFile || access(bash.toStringz, X_OK)
            || !openDirectory(directory.dirName, dir))
            return false;
        const name = ".bash-" ~ randomUUID().toString();
        const rc = buildPath(directory, name);
        string data;
        foreach (arg; plan.argv)
            data ~= arg ~ '\0';
        if (dir.writeFileAtomic!(AtomicMode.createNew)(name, bashStartup).hasError)
            return false;
        if (dir.writeFileAtomic!(AtomicMode.createNew)(name ~ ".args", data).hasError)
        {
            dir.unlinkAt(name);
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
    import std.file : setAttributes, write;

    assert(store.store(key, plan));
    const file = buildPath(store.directory, key);
    // A private JSON file can still be malformed. Decoding it must not
    // widen the set of commands we accept from the wire.
    auto invalid = plan;
    invalid.argv = ["sh", "a\u009bb"];
    write(file, toJSON(invalid).value[]);
    assert(!store.take(key, 0, restored) && !file.exists);
    assert(store.store(key, plan));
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

/// Neither a replaced directory nor a linked or nonregular command file
/// authorizes execution. The target outside the store is never modified.
@("resume.claimRejectsLinksAndSpecialFiles")
@system unittest
{
    import core.sys.posix.sys.stat : mkfifo;
    import core.sys.posix.unistd : link;
    import std.file : rename, remove, symlink, setAttributes, write;

    import sparkles.test_runner.skip : skipTest;
    import sparkles.test_utils.tmpfs : TmpFS;

    if (!getuid())
        return skipTest("elevated resume is disabled");
    auto tmp = TmpFS.create();
    ResumeStore store;
    assert(store.open(buildPath(tmp.dir, "workspace.json"), "local", "/", "/bin"));
    const key = randomUUID().toString();
    const path = buildPath(store.directory, key);
    const target = buildPath(tmp.dir, "other");
    ResumePlan plan;
    plan.context = "local";
    plan.uid = getuid();
    plan.argv = ["true"];
    assert(store.store(key, plan));
    rename(path, target);
    ResumePlan restored;
    symlink(target, path);
    assert(!store.take(key, 0, restored) && target.exists);
    assert(link(target.toStringz, path.toStringz) == 0);
    assert(!store.take(key, 0, restored) && target.exists);
    assert(mkfifo(path.toStringz, octal!600) == 0);
    assert(!store.take(key, 0, restored) && !path.exists);
    write(path, new ubyte[ResumeStore.maximumBytes + 1]);
    setAttributes(path, octal!600);
    assert(!store.take(key, 0, restored) && !path.exists);
    const moved = buildPath(tmp.dir, "moved");
    rename(store.directory, moved);
    symlink(moved, store.directory);
    assert(!store.store(key, plan) && !store.discard(key));
    assert(!buildPath(moved, key).exists);
    remove(store.directory);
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

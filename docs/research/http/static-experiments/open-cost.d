#!/usr/bin/env dub
/+ dub.sdl:
    name "http_static_open_cost"
    targetType "executable"
    targetPath "build"
    platforms "linux"
    dependency "sparkles:base" path="../../../.."
    dependency "sparkles:event-horizon-sys" path="../../../.."
    // Optimised, assertions live: see docs/guidelines/AGENTS.md, build types.
    buildType "checked" {
        buildOptions "optimize" "inline" "debugInfo"
    }
+/
/**
 * What finding a file costs a static server (`docs/research/http/static-files.md`).
 *
 * Every variant takes a request path to an open descriptor whose size and
 * times are known, then closes it. They differ in how they keep the request
 * inside the served directory:
 *
 * - `join + open`: string concatenation, no containment against links;
 * - `stat, then open`: the same, with the check most small servers add;
 * - `openat2(BENEATH)`: the kernel resolves the whole path beneath a held root;
 * - `… + NO_SYMLINKS`: the same, refusing every link;
 * - `openat2(CACHED), else without`: the same, failing with `EAGAIN` where it might
 *   have to block, so that an event loop can call it. The kernel may say so for
 *   a cached path as well: every mount on the machine, in any namespace, disturbs
 *   the calls that run meanwhile. The path is then opened without the flag, and
 *   the last line counts how often;
 * - `openat per component`: the walk used where the kernel has no `openat2`;
 * - `realpath + prefix`: canonicalize, compare with the root, open;
 * - `sparkles vfs`: `Dir.walk` to the parent, then `openFile` and `stat`.
 *
 * `decode the path` is the user-space part alone, and `pread 4 KiB` is what a
 * server with a descriptor cache would still pay, so the two frame the rest.
 *
 * The name cache is warm, one thread runs, and the variants alternate within
 * each round. Prints the median of the rounds in nanoseconds per request. A cold
 * name cache is not measured: dropping it needs root.
 *
 * ---
 * ci run docs/research/http/static-experiments/open-cost.d
 * ---
 */
module http_static_open_cost;

import core.stdc.errno : EAGAIN, ENOSYS, EPERM, errno;
import core.stdc.stdio : printf;
import core.stdc.stdlib : free;
import core.sys.linux.fcntl : O_PATH;
import core.sys.linux.unistd : syscall;
import core.sys.posix.fcntl;
import core.sys.posix.stdlib : realpath;
import core.sys.posix.sys.stat : fstat, stat, stat_t;
import core.sys.posix.unistd : close, pread;
import core.stdc.string : strlen, strncmp;
import core.time : MonoTime;

import std.algorithm.sorting : sort;
import std.array : replicate;
import std.file : exists, mkdirRecurse, rmdirRecurse, tempDir, write;
import std.path : buildPath, dirName;
import std.string : fromStringz, toStringz;

import sparkles.base.vfs;
import sparkles.event_horizon.sys.vfs : BlockingVfs;

enum rounds = 9;
enum perRound = 4_000;

enum RESOLVE_NO_MAGICLINKS = 0x02, RESOLVE_NO_SYMLINKS = 0x04, RESOLVE_BENEATH = 0x08,
    RESOLVE_CACHED = 0x20;
enum SYS_openat2 = 437;

struct open_how
{
    ulong flags, mode, resolve;
}

int openat2(int dir, const(char)* path, ulong resolve)
{
    auto how = open_how(O_RDONLY | O_CLOEXEC | O_NONBLOCK, 0, resolve);
    return cast(int) syscall(SYS_openat2, dir, path, &how, how.sizeof);
}

/// The served tree and the buffers one request needs.
struct Bench
{
    int root;
    const(char)[] rootPath;
    string request; // as it arrives: percent-encoded, with the leading slash
    size_t size;
    int held;       // the file, already open
    char[4096] path;
    char[4096] joined;
    ubyte[4096] body;

    /// Splits on raw slashes, decodes each segment, refuses what cannot be one
    /// name, and leaves a NUL-terminated relative path in `path`.
    const(char)[] decode() return
    {
        size_t n;
        const(char)[] rest = request[1 .. $];
        while (true)
        {
            size_t end;
            while (end < rest.length && rest[end] != '/')
                end++;
            const from = n;
            for (size_t i = 0; i < end; i++)
            {
                char c = rest[i];
                if (c == '%')
                {
                    assert(i + 2 < end, "a cut escape");
                    const hi = hex(rest[i + 1]), lo = hex(rest[i + 2]);
                    assert(hi < 16 && lo < 16, "a bad escape");
                    c = cast(char)(hi << 4 | lo);
                    i += 2;
                }
                assert(c != 0 && c != '/' && c != '\\', "a byte no name holds");
                path[n++] = c;
            }
            const segment = path[from .. n];
            assert(segment.length && segment != "." && segment != "..", "not a name");
            if (end == rest.length)
                break;
            path[n++] = '/';
            rest = rest[end + 1 .. $];
        }
        path[n] = 0;
        return path[0 .. n];
    }

    const(char)* join(const(char)[] relative) return
    {
        joined[0 .. rootPath.length] = rootPath;
        joined[rootPath.length] = '/';
        joined[rootPath.length + 1 .. rootPath.length + 1 + relative.length] = relative;
        joined[rootPath.length + 1 + relative.length] = 0;
        return joined.ptr;
    }

    void finish(int fd)
    {
        if (fd < 0)
        {
            printf("errno %d\n", errno);
            assert(false, "the open failed");
        }
        stat_t st = void;
        const r = fstat(fd, &st);
        assert(r == 0 && st.st_size == size, "the wrong file");
        close(fd);
    }
}

uint hex(char c)
{
    if (c >= '0' && c <= '9')
        return c - '0';
    c |= 0x20;
    return c >= 'a' && c <= 'f' ? c - 'a' + 10 : 16;
}

void joinOpen(ref Bench b)
{
    b.finish(open(b.join(b.decode()), O_RDONLY | O_CLOEXEC | O_NONBLOCK));
}

void statOpen(ref Bench b)
{
    const p = b.join(b.decode());
    stat_t st = void;
    const r = stat(p, &st);
    assert(r == 0);
    b.finish(open(p, O_RDONLY | O_CLOEXEC | O_NONBLOCK));
}

void beneath(ulong extra)(ref Bench b)
{
    b.finish(openat2(b.root, b.decode().ptr, RESOLVE_BENEATH | RESOLVE_NO_MAGICLINKS | extra));
}

/// Calls that `RESOLVE_CACHED` sent away.
size_t notCached;

void cachedFirst(ref Bench b)
{
    enum flags = RESOLVE_BENEATH | RESOLVE_NO_MAGICLINKS;
    const path = b.decode().ptr;
    int fd = openat2(b.root, path, flags | RESOLVE_CACHED);
    if (fd < 0 && errno == EAGAIN)
    {
        notCached++;
        fd = openat2(b.root, path, flags);
    }
    b.finish(fd);
}

void perComponent(ref Bench b)
{
    char[] rest = b.path[0 .. b.decode().length + 1];
    int dir = b.root;
    while (true)
    {
        size_t end;
        while (rest[end] != '/' && rest[end] != 0)
            end++;
        const last = rest[end] == 0;
        rest[end] = 0;
        const fd = openat(dir, rest.ptr, last ? O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK
                : O_PATH | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
        if (dir != b.root)
            close(dir);
        if (last)
            return b.finish(fd);
        assert(fd >= 0);
        dir = fd;
        rest = rest[end + 1 .. $];
    }
}

void canonical(ref Bench b)
{
    char* p = realpath(b.join(b.decode()), null);
    assert(p !is null);
    assert(strncmp(p, b.rootPath.ptr, b.rootPath.length) == 0 && p[b.rootPath.length] == '/');
    b.finish(open(p, O_RDONLY | O_CLOEXEC | O_NONBLOCK));
    free(p);
}

BlockingVfs vfs;
typeof(openRoot!(Rights.readOnly)(&vfs, "", ambientAuthority()).value()) vfsRoot;

void capability(ref Bench b)
{
    const relative = b.decode();
    size_t cut = relative.length;
    while (cut > 0 && relative[cut - 1] != '/')
        cut--;
    void leaf(D)(scope ref D parent)
    {
        auto file = parent.openFile!(OpenMode.read)(relative[cut .. $]);
        assert(!file.hasError);
        auto st = file.value.stat();
        assert(!st.hasError && st.value.size == b.size);
    }

    if (cut == 0)
        return leaf(vfsRoot);
    auto parent = vfsRoot.walk(relative[0 .. cut - 1]);
    assert(!parent.hasError);
    leaf(parent.value);
}

void decodeOnly(ref Bench b)
{
    const r = b.decode();
    assert(r.length);
}

void readHeld(ref Bench b)
{
    const n = pread(b.held, b.body.ptr, b.body.length, 0);
    assert(n == b.body.length);
}

void readOpened(ref Bench b)
{
    const fd = openat2(b.root, b.decode().ptr, RESOLVE_BENEATH | RESOLVE_NO_MAGICLINKS);
    stat_t st = void;
    const r = fstat(fd, &st);
    assert(r == 0);
    const n = pread(fd, b.body.ptr, b.body.length, 0);
    assert(n == b.body.length);
    close(fd);
}

struct Variant
{
    string name;
    void function(ref Bench) run;
}

immutable variants = [
    Variant("decode the path", &decodeOnly),
    Variant("pread 4 KiB, held descriptor", &readHeld),
    Variant("join + open", &joinOpen),
    Variant("stat, then open", &statOpen),
    Variant("openat2(BENEATH)", &beneath!0),
    Variant("openat2(BENEATH|NO_SYMLINKS)", &beneath!RESOLVE_NO_SYMLINKS),
    Variant("openat2(CACHED), else without", &cachedFirst),
    Variant("openat per component", &perComponent),
    Variant("realpath + prefix + open", &canonical),
    Variant("sparkles vfs: walk + openFile", &capability),
    Variant("openat2(BENEATH) + pread 4 KiB", &readOpened),
];

/// A request path of `depth` names, one of them percent-encoded.
string requestOf(int depth) => "/assets-%30".replicate(depth - 1) ~ "/index%2Dfile.html";

void measure(string base)
{
    const top = buildPath(base, "sparkles-open-cost");
    if (top.exists)
        rmdirRecurse(top);
    mkdirRecurse(top);
    scope (exit)
        rmdirRecurse(top);

    static immutable depths = [1, 3, 8];
    notCached = 0;
    long[depths.length][variants.length] medians;
    foreach (di, depth; depths)
    {
        Bench b;
        char* resolved = realpath(top.toStringz, null);
        b.rootPath = resolved.fromStringz;
        b.root = open(resolved, O_PATH | O_DIRECTORY | O_CLOEXEC);
        b.request = requestOf(depth);
        b.size = 4096;
        const file = buildPath(top, b.decode());
        mkdirRecurse(file.dirName);
        write(file, new ubyte[b.size]);
        b.held = open(file.toStringz, O_RDONLY | O_CLOEXEC);
        auto opened = openRoot!(Rights.readOnly)(&vfs, b.rootPath, ambientAuthority());
        assert(!opened.hasError);
        import core.lifetime : move;

        vfsRoot = move(opened.value);

        long[rounds][variants.length] taken;
        foreach (round; 0 .. rounds)
            foreach (vi, ref v; variants)
            {
                const start = MonoTime.currTime;
                foreach (_; 0 .. perRound)
                    v.run(b);
                taken[vi][round] = (MonoTime.currTime - start).total!"nsecs" / perRound;
            }
        foreach (vi, ref t; taken)
            medians[vi][di] = sort(t[])[rounds / 2];
        close(b.held);
        close(b.root);
    }

    printf("\n%.*s: ns per request, median of %d rounds of %d\n", cast(int) base.length, base.ptr,
        rounds, perRound);
    printf("%-32s %8s %8s %8s\n", "names in the path".ptr, "1".ptr, "3".ptr, "8".ptr);
    foreach (vi, ref v; variants)
        printf("%-32.*s %8lld %8lld %8lld\n", cast(int) v.name.length, v.name.ptr,
            medians[vi][0], medians[vi][1], medians[vi][2]);
    printf("not cached, says the kernel: %zu of %zu\n", notCached, rounds * perRound * depths.length);
}

int main(string[] args)
{
    const probe = openat2(AT_FDCWD, ".".toStringz, RESOLVE_BENEATH);
    if (probe < 0 && (errno == ENOSYS || errno == EPERM))
    {
        printf("SKIP: this kernel (or its seccomp policy) has no openat2\n");
        return 0;
    }
    close(probe);

    string[] bases = args[1 .. $];
    if (!bases.length)
        bases = "/dev/shm".exists ? ["/dev/shm", tempDir] : [tempDir];
    foreach (base; bases)
        measure(base);
    return 0;
}

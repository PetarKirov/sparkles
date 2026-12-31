#!/usr/bin/env dub
/+ dub.sdl:
    name "http_static_file_changes"
    targetType "executable"
    targetPath "build"
    platforms "linux"
    // Optimised, assertions live: see docs/guidelines/AGENTS.md, build types.
    buildType "checked" {
        buildOptions "optimize" "inline" "debugInfo"
    }
+/
/**
 * What a static server sees when a file changes under it
 * (`docs/research/http/static-files.md`).
 *
 * 1. Two contents, one time stamp. A file is rewritten in place with another
 *    content of the same length, and its status read after each write, as a
 *    server does that answers one request between the two. Counts how often
 *    size and time are equal although the content is not, for the whole second
 *    (nginx, h2o), for the nanosecond field (Caddy) and with the change time added.
 * 2. A preserved time. A later rewrite with the old modification time put back, as
 *    `cp -p`, `tar` and `rsync -t` do.
 * 3. A replaced root. The served directory is deleted and made again, as build
 *    tools do, while the server holds a descriptor of the old one.
 * 4. A file cut short between `fstat` and the read.
 *
 * ---
 * ci run docs/research/http/static-experiments/file-changes.d
 * ---
 */
module http_static_file_changes;

import core.stdc.errno : ENOENT, errno;
import core.stdc.stdio : printf;
import core.sys.linux.fcntl : O_PATH;
import core.sys.posix.fcntl;
import core.sys.posix.sys.stat;
import core.sys.posix.time : timespec;
import core.sys.posix.unistd;

import std.file : exists, mkdir, rmdirRecurse, tempDir, write;
import std.path : buildPath;
import std.string : toStringz;

enum rewrites = 20_000;

long nsOf(in timespec t) => t.tv_sec * 1_000_000_000L + t.tv_nsec;

stat_t statusOf(int fd)
{
    stat_t st = void;
    const r = fstat(fd, &st);
    assert(r == 0);
    return st;
}

/// Rewrites the file and counts the changes its status does not show.
void sameTime(int fd)
{
    ubyte[64] content;
    size_t second, nanosecond, withChange;
    long step = long.max; // the finest distance between two times seen
    stat_t before = statusOf(fd);
    foreach (i; 0 .. rewrites)
    {
        content[] = cast(ubyte) i;
        const w = pwrite(fd, content.ptr, content.length, 0);
        assert(w == content.length);
        const after = statusOf(fd);
        if (before.st_mtim.tv_sec == after.st_mtim.tv_sec)
            second++;
        if (before.st_mtim.nsOf == after.st_mtim.nsOf)
            nanosecond++;
        else if (after.st_mtim.nsOf - before.st_mtim.nsOf < step)
            step = after.st_mtim.nsOf - before.st_mtim.nsOf;
        if (before.st_mtim.nsOf == after.st_mtim.nsOf && before.st_ctim.nsOf == after.st_ctim.nsOf)
            withChange++;
        before = after;
    }
    printf("  %d rewrites, all with other content and the same size; unnoticed by\n", rewrites);
    printf("    size + mtime in seconds       %6zu\n", second);
    printf("    size + mtime in nanoseconds   %6zu\n", nanosecond);
    printf("    … + ctime                     %6zu\n", withChange);
    if (step != long.max)
        printf("  smallest step between two times: %lld ns\n", step);
}

void inDirectory(string base)
{
    const top = buildPath(base, "sparkles-file-changes");
    if (top.exists)
        rmdirRecurse(top);
    mkdir(top);
    scope (exit)
        rmdirRecurse(top);
    printf("%s\n", base.toStringz);

    const file = buildPath(top, "a.txt");
    write(file, new ubyte[64]);
    const fd = open(file.toStringz, O_RDWR | O_CLOEXEC);
    assert(fd >= 0);
    sameTime(fd);

    // 2. Put the old modification time back, long enough after for any clock.
    usleep(50_000);
    const old = statusOf(fd);
    ubyte[64] other = 0xAB;
    const w = pwrite(fd, other.ptr, other.length, 0);
    assert(w == other.length);
    timespec[2] times = [old.st_atim, old.st_mtim];
    const u = futimens(fd, times);
    assert(u == 0);
    const now = statusOf(fd);
    printf("  time put back: mtime %s, ctime %s\n",
        (now.st_mtim.nsOf == old.st_mtim.nsOf ? "equal" : "differs").ptr,
        (now.st_ctim.nsOf == old.st_ctim.nsOf ? "equal" : "differs").ptr);

    // 3. Replace the root.
    const site = buildPath(top, "dist");
    mkdir(site);
    write(buildPath(site, "index.html"), "old");
    const root = open(site.toStringz, O_PATH | O_DIRECTORY | O_CLOEXEC);
    assert(root >= 0);
    rmdirRecurse(site);
    mkdir(site);
    write(buildPath(site, "index.html"), "new");
    const held = openat(root, "index.html", O_RDONLY | O_CLOEXEC);
    printf("  root replaced: the held descriptor finds index.html: %s; by path: %s\n",
        (held >= 0 ? "yes" : errno == ENOENT ? "no, ENOENT" : "no").ptr,
        (buildPath(site, "index.html").exists ? "yes" : "no").ptr);
    if (held >= 0)
        close(held);
    close(root);

    // 4. Cut the file short after its size went into Content-Length.
    const promised = statusOf(fd).st_size;
    const t = ftruncate(fd, 10);
    assert(t == 0);
    ubyte[64] got;
    const first = pread(fd, got.ptr, got.length, 0);
    const second = pread(fd, got.ptr, got.length, first);
    printf("  promised %lld bytes, read %lld, then %lld\n", cast(long) promised,
        cast(long) first, cast(long) second);
    close(fd);
}

int main(string[] args)
{
    string[] bases = args[1 .. $];
    if (!bases.length)
        bases = "/dev/shm".exists ? ["/dev/shm", tempDir] : [tempDir];
    foreach (base; bases)
        inDirectory(base);
    return 0;
}

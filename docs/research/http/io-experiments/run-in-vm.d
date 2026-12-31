#!/usr/bin/env dub
/+ dub.sdl:
    name "http_io_run_in_vm"
    targetType "executable"
    targetPath "build"
    platforms "linux"
    // Optimised, assertions live: see docs/guidelines/AGENTS.md, build types.
    buildType "checked" {
        buildOptions "optimize" "inline" "debugInfo"
    }
+/
/**
 * Runs one built experiment as root of a throw-away virtual machine, so what
 * needs `CAP_NET_ADMIN`, a module or another kernel can be tried without root on
 * this machine. The image holds the program, the libraries it links, a static
 * busybox and the modules named below; nothing of the host is mounted.
 *
 * The guest has `lo`, a virtio-net and an e1000e card (QEMU's user network), a
 * veth pair and a netdevsim device, each named after its driver. The word `SINK`
 * among the arguments becomes the address and port, through the e1000e card, of a
 * TCP sink this program opens on the host's loopback for the run; `VIRTIO-SINK`
 * is the same sink through the virtio-net card.
 *
 * ---
 * nix build nixpkgs#linuxPackages_latest.kernel^out,modules -o k
 * nix build nixpkgs#pkgsStatic.busybox -o bb
 * ci run docs/research/http/io-experiments/run-in-vm.d -- \
 *     k k-modules bb/bin/busybox docs/research/http/io-experiments/build/http_io_zcrx
 * ---
 */
module http_io_run_in_vm;

import core.stdc.stdlib : _Exit;
import core.thread : Thread;
import std.algorithm : canFind, endsWith, filter, map, startsWith;
import std.array : array, join, replace, split;
import std.conv : to;
import std.file : copy, dirEntries, exists, getSize, mkdirRecurse, readText, rmdirRecurse, setAttributes, SpanMode,
    tempDir, write;
import std.path : baseName, buildPath, dirName;
import std.process : environment, execute, pipeProcess, Redirect, thisProcessID, wait;
import std.socket : AddressFamily, InternetAddress, Socket, SocketType, TcpSocket;
import std.stdio : File, stdout, writefln, writeln;
import std.string : lineSplitter, stripRight;

/// Modules the experiments use, each loaded after what it depends on.
immutable wanted = ["virtio_pci", "virtio_net", "e1000e", "veth", "netdevsim", "tls", "gcm", "ctr", "ghash_generic", "aesni_intel",
    "sch_fq"];

int main(string[] args)
{
    if (args.length < 5)
    {
        writeln("SKIP: usage: run-in-vm <kernel dir> <modules dir> <static busybox> <program> [arguments]");
        return 0;
    }
    if (!exists("/dev/kvm"))
    {
        writeln("SKIP: no /dev/kvm");
        return 0;
    }
    const dir = buildPath(tempDir, "http-io-vm-" ~ thisProcessID.to!string);
    scope (failure)
        rmdirRecurse(dir);
    const root = buildPath(dir, "root");
    foreach (d; ["bin", "dev", "proc", "sys", "m", "tmp"])
        mkdirRecurse(buildPath(root, d));

    string[] load = modules(args[2], buildPath(root, "m"));
    copy(args[3], buildPath(root, "bin/busybox"));
    copy(args[4], buildPath(root, "bin/program"));
    foreach (f; ["bin/busybox", "bin/program"])
        setAttributes(buildPath(root, f), 7 * 64 + 5 * 8 + 5);
    foreach (library; libraries(args[4]))
    {
        const to = root ~ library;
        mkdirRecurse(to.dirName);
        if (!to.exists)
            copy(library, to);
        setAttributes(to, 7 * 64 + 5 * 8 + 5);
    }

    auto sink = new TcpSocket(AddressFamily.INET);
    sink.bind(new InternetAddress("127.0.0.1", 0));
    sink.listen(8);
    const port = (cast(InternetAddress) sink.localAddress).port;
    auto reader = new Thread({ serve(sink); });
    reader.isDaemon = true;
    reader.start();

    const command = args[5 .. $].map!(a => a == "SINK" ? "10.0.3.2 " ~ port.to!string
            : a == "VIRTIO-SINK" ? "10.0.2.2 " ~ port.to!string : a).join(" ");
    write(buildPath(root, "init"), "#!/bin/busybox sh\n"
        ~ "/bin/busybox --install -s /bin\nexport PATH=/bin\n"
        ~ "mount -t proc proc /proc; mount -t sysfs sys /sys; mount -t devtmpfs dev /dev\n"
        ~ load.map!(m => "insmod /m/" ~ m ~ " 2>/dev/null\n").join
        ~ "ip link set lo up\n"
        ~ "echo '1 1' > /sys/bus/netdevsim/new_device\n"
        ~ "for n in /sys/class/net/eth*; do ip link set ${n##*/} name $(basename $(readlink $n/device/driver)); done\n"
        ~ "ip addr add 10.0.2.15/24 dev virtio_net; ip addr add 10.0.3.15/24 dev e1000e\n"
        ~ "ip link add vetha type veth\n"
        ~ "for n in virtio_net e1000e netdevsim vetha; do ip link set $n up; done\n"
        ~ "sleep 3\necho '--- program'\n/bin/program " ~ command ~ "\necho \"--- exit status $?\"\n"
        ~ "dmesg | grep -E 'WARNING:|BUG:|Oops|panic:' | head -5\npoweroff -f\n");
    setAttributes(buildPath(root, "init"), 7 * 64 + 5 * 8 + 5);

    const image = buildPath(dir, "initrd");
    const packed = execute(["sh", "-c", "cd \"$1\" && find . | \"$2\" cpio -o -H newc > \"$3\"", "sh", root, args[3], image]);
    if (packed.status != 0)
    {
        writeln(packed.output);
        return 1;
    }
    auto guest = pipeProcess(["timeout", "25", "qemu-system-x86_64", "-enable-kvm", "-cpu", "host", "-smp", "4", "-m",
        "1024", "-nographic", "-no-reboot", "-kernel", buildPath(args[1], "bzImage"), "-initrd", image, "-append",
        "console=ttyS0 quiet panic=-1 net.ifnames=0", "-nic", "user,model=virtio-net-pci", "-nic", "user,model=e1000e,net=10.0.3.0/24"],
        Redirect.stdout | Redirect.stderrToStdout | Redirect.stdin);
    bool show = environment.get("VM_LOG") !is null;
    foreach (line; guest.stdout.byLineCopy)
    {
        show |= line.canFind("--- program");
        if (show)
            writeln(line.stripRight);
        stdout.flush();
    }
    wait(guest.pid);
    stdout.flush();
    rmdirRecurse(dir);
    _Exit(show ? 0 : 1); // the sink's threads still wait for connections
}

/// Accepts connections and throws away what they carry.
void serve(Socket listener)
{
    for (;;)
    {
        auto peer = listener.accept();
        auto t = new Thread({
            auto buffer = new ubyte[](1 << 20);
            while (peer.receive(buffer) > 0) {}
            peer.close();
        });
        t.isDaemon = true;
        t.start();
    }
}

string[] libraries(string program) => execute(["ldd", program]).output
    .split
    .filter!(w => w.startsWith("/") && exists(w))
    .array;

/// Unpacks the wanted modules and their dependencies; returns them in load order.
string[] modules(string dir, string to)
{
    string tree;
    foreach (e; dirEntries(buildPath(dir, "lib/modules"), SpanMode.shallow))
        tree = e.name;
    string[][string] needs;
    string[string] pathOf;
    foreach (line; readText(buildPath(tree, "modules.dep")).lineSplitter)
    {
        const parts = line.split(":");
        const name = plain(parts[0]);
        pathOf[name] = parts[0];
        needs[name] = parts[1].split.map!plain.array;
    }
    string[] order;
    void add(string name)
    {
        if (name !in pathOf || order.canFind(name ~ ".ko"))
            return;
        foreach (d; needs[name])
            add(d);
        if (order.canFind(name ~ ".ko"))
            return;
        const source = buildPath(tree, pathOf[name]);
        const target = buildPath(to, name ~ ".ko");
        const r = execute(["sh", "-c", source.endsWith(".xz") ? "xz -dc \"$1\" > \"$2\"" : "cat \"$1\" > \"$2\"", "sh",
            source, target]);
        assert(r.status == 0, r.output);
        order ~= name ~ ".ko";
    }
    foreach (w; wanted)
        add(w);
    return order;
}

string plain(string path) => path.baseName.split(".")[0].replace("-", "_");

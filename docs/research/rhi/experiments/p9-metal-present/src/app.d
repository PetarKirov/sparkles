/// `p9 <scenario>…`: see `run.sh` and the README.
module app;

import std.stdio : _IONBF, stderr, stdout, writefln, writeln;
import std.string : fromStringz;

import layer;
import nga;
import nga.metal.bindings : AutoreleasePool;
import rig;
import raw;
import checks;

void printError(const(char)* message, bool fatal) nothrow @nogc
{
    import core.stdc.stdio : fprintf, stderr;
    fprintf(stderr, "nga: %s%s\n", message, fatal ? " (fatal)".ptr : "".ptr);
}

int main(string[] args)
{
    stdout.setvbuf(0, _IONBF);
    setErrorCallback(&printError);
    Desktop desktop;
    desktop.open();
    environment(desktop);
    auto init = createDevice();
    if (init.error != GpuError.none) return 1;
    auto device = cast(Device*) init.device;
    writefln("device: %s", getDeviceCaps(device).deviceName.fromStringz);
    Scene scene;
    scene.create(device);
    foreach (what; args[1 .. $])
    {
        auto pool = AutoreleasePool.push();
        switch (what)
        {
            case "env": break;
            case "feedback": feedback(desktop, device, scene); break;
            case "hold": hold(desktop, device); break;
            case "frames": frames(desktop, device, scene); break;
            case "lifetime": lifetime(desktop, device, scene); break;
            case "order": order(desktop, device, scene); break;
            case "discards": discards(desktop, device, scene); break;
            case "resize": resize(desktop, device, scene); break;
            case "visibility": visibility(desktop, device, scene); break;
            case "two": two(desktop, device, scene); break;
            case "pacing": pacing(desktop, device, scene); break;
            case "threads": threads(desktop, device, scene); break;
            case "no-signal", "double-signal", "signal-after-present", "double-present":
                misuse(desktop, device, scene, what); break;
            case "acquire": acquires(desktop, device, scene); break;
            case "exits": exits(desktop, device, scene); break;
            case "losses": losses(desktop); break;
            case "run": run(desktop, 300); break;
            default: stderr.writeln("unknown scenario ", what); return 2;
        }
    }
    waitIdle(device);
    scene.destroy();
    destroyDevice(device);
    environment(desktop);
    writefln("%s failed checks", failures);
    return failures != 0;
}

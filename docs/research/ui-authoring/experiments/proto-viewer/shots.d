#!/usr/bin/env dub
/+ dub.sdl:
    name "proto_viewer_shots"
+/
/**
Regenerates `out/*.png`: each page at three widths, headless (Xvfb and
lavapipe), each shot cropped to the surface and quantised small. Run it in the
dev shell from the viewer's directory, after building both configurations:

    ./run.sh 'dub run --single shots.d'
*/
module proto_viewer_shots;

import std.algorithm : splitter, startsWith;
import std.array : split;
import std.format : format;
import std.process : environment, execute, pipeProcess, Redirect, wait;
import std.stdio : stderr, writeln;
import std.string : strip;

struct Run
{
    string bin, page, unit, sweep, at;
    int height;
}

void main()
{
    enum lavapipe = "/run/opengl-driver/share/vulkan/icd.d/lvp_icd.x86_64.json";
    auto env = environment.toAA;
    if ("VK_ICD_FILENAMES" !in env)
        env["VK_ICD_FILENAMES"] = lavapipe;
    Run[] runs;
    foreach (page; ["dashboard", "cards", "subgrid-cards", "forms", "toolbar-grid", "nested"])
        runs ~= Run("proto-viewer", page, "px", "360:1280:4", "360,768,1280", 900);
    runs ~= Run("proto-viewer", "stats", "px", "360:1280:4", "360,768,1280", 700);
    foreach (page; ["toolbar", "popups", "virtual", "scroll", "flip", "splitter"])
        runs ~= Run("proto-viewer", page, "cells", "24:120:1", "24,48,120", 24);
    foreach (page; ["stats", "settings", "calendar"])
        runs ~= Run("proto-viewer-primitives", page, "cells", "24:120:1", "24,48,120", 30);
    foreach (r; runs)
    {
        auto p = pipeProcess(["xvfb-run", "-a", "-s", "-screen 0 1920x1200x24", "./build/" ~ r.bin, "--gui",
            "--window-system", "x11", "--no-hud", "--page", r.page, "--unit", r.unit, "--sweep", r.sweep,
            "--shot-at", r.at, "--height", format("%s", r.height), "--shot-dir", "out"],
            Redirect.stderr | Redirect.stdout, env);
        string[2][] shots;
        foreach (line; p.stderr.byLine)
            if (line.startsWith("shot: "))
            {
                const parts = line[6 .. $].idup.split(" ");
                shots ~= [parts[0], parts[1]];
            }
        const status = wait(p.pid);
        if (status != 0)
            stderr.writefln("%s %s: exit %s", r.bin, r.page, status);
        foreach (s; shots)
        {
            const crop = execute(["magick", s[0], "-crop", s[1] ~ "+0+0", "+repage", "-strip", "-colors", "64",
                "-define", "png:compression-level=9", s[0]]);
            if (crop.status != 0)
                stderr.writeln(crop.output);
            writeln(s[0], " ", s[1]);
        }
    }
}

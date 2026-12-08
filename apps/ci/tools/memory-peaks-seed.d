#!/usr/bin/env dub
/+ dub.sdl:
    name "memory_peaks_seed"
    targetPath "build"
    buildType "checked" {
        buildOptions "optimize" "inline" "debugInfo"
    }
+/
/**
 * Writes `ci`'s memory-peak seed (`apps/ci/src/memory_peaks_seed.d`, ci
 * CIC23) from a host's recorded peaks: what a run predicts for an action
 * its own host has not measured yet.
 *
 * It keeps the compiles and links that succeeded of the packages a tracked
 * `dub.sdl` names: a test leg's peak grows with the host's cores, an example
 * or another branch's package is not every checkout's, and a kill records
 * only a lower bound.
 *
 * Run from the repository's root with:
 * `dub run --single apps/ci/tools/memory-peaks-seed.d -- [PEAKS] > apps/ci/src/memory_peaks_seed.d`
 * (`PEAKS` defaults to `$XDG_CACHE_HOME/sparkles/memory/peaks-v3`).
 */
module memory_peaks_seed;

import std.algorithm.iteration : filter, splitter;
import std.algorithm.searching : findSplitAfter, startsWith;
import std.algorithm.sorting : sort;
import std.array : array;
import std.file : readText;
import std.path : buildPath, expandTilde;
import std.process : environment, execute;
import std.stdio : writeln;
import std.string : lineSplitter;

int main(string[] args)
{
    const path = args.length > 1 ? args[1]
        : buildPath(environment.get("XDG_CACHE_HOME", "~/.cache".expandTilde), "sparkles/memory/peaks-v3");
    // The packages a tracked recipe names, as an identity spells them.
    bool[string] known;
    const listed = execute(["git", "ls-files", "*dub.sdl"]);
    if (listed.status != 0)
        throw new Exception("git ls-files: " ~ listed.output);
    foreach (recipe; listed.output.lineSplitter)
        foreach (line; recipe.readText.lineSplitter)
            if (auto rest = line.findSplitAfter(`name "`))
            {
                known["sparkles." ~ rest[1].splitter('"').front] = true;
                break;
            }
    string[] lines;
    foreach (line; path.readText.lineSplitter)
    {
        const fields = line.splitter(' ').array;
        if (fields.length != 2
            || !(fields[1].startsWith("compile:") || fields[1].startsWith("link:")))
            continue;
        const parts = fields[1].splitter(':').array;
        if (parts.length > 1 && parts[1] in known)
            lines ~= line.idup;
    }
    lines.sort!((a, b) => a.splitter(' ').array[1] < b.splitter(' ').array[1]);
    // A D module, not a view: the Nix source filter keeps a package's `.d`
    // files whatever its views are.
    writeln("/**\nRecorded memory peaks, one `<bytes> <identity>` a line, that a run");
    writeln("predicts for an action its host has not measured (ci CIC23,");
    writeln("`run_resources.seedPeaks`). Written by");
    writeln("`apps/ci/tools/memory-peaks-seed.d`; do not edit.\n*/");
    writeln("module memory_peaks_seed;\n");
    writeln("/// ditto");
    writeln(`enum string memoryPeaksSeed = q"EOS`);
    foreach (line; lines)
        writeln(line);
    writeln("EOS\";");
    return 0;
}

/**
The development shell's `dub` (ci CIC30): `dub build|test|run` of a package
of a sparkles checkout runs on the build graph through `ci`; everything else
reaches the pinned dub unchanged. See `dub_forward.rules` for the rules and
`dub_forward.launch` for the variables it reads.
*/
module app;

import std.file : getcwd;
import std.process : environment;
import std.stdio : stderr;

import dub_forward.launch : forward, Host;

int main(string[] args) @system => forward(args[1 .. $], Host(getcwd, environment.toAA), stderr);

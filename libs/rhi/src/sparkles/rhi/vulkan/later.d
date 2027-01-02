/**
The commands of the later steps of slice R2, declared with their whole shape and
no body: a read finds nothing, and a command poisons its buffer with
`unsupported`, so a program that reaches one learns it at `endCommands`.
*/
module sparkles.rhi.vulkan.later;

import std.typecons : Nullable;

import sparkles.rhi.types : CommandBuffer, GpuError;
import sparkles.rhi.vulkan.commands : poison;

package(sparkles.rhi) @system nothrow @nogc:

/// A read of a timestamp.
Nullable!ulong noTimestamp() => Nullable!ulong.init;

/// A command.
void command(string name)(CommandBuffer* commands)
    => poison(commands, GpuError.unsupported, name ~ " is not implemented yet");

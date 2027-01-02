/**
A graphics library over Vulkan: GPU memory by address, global barriers, and
timelines. The functions are in $(MREF sparkles,rhi,api), and the
$(LINK2 ../../../../docs/specs/rhi/SPEC.md, specification) says what each
promises.
*/
module sparkles.rhi;

public import sparkles.rhi.api;
public import sparkles.rhi.format;
public import sparkles.rhi.retire : Release, RetireQueueT;
public import sparkles.rhi.stages : Access, QueueKind, Stage;
public import sparkles.rhi.types;
public import sparkles.rhi.wire;

/// The retire queue of a device: set `clock.device`, then `reserve`.
alias RetireQueue = RetireQueueT!DeviceClock;

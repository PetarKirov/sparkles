# P1: a faithful D port of NoGraphicsAPI (Vulkan, headless)

Prototype P1 of the [RHI prototypes](../README.md). It ports the public API and
the Vulkan backend of Sebastian Aaltonen's [NoGraphicsAPI][nga] (at `ffd9f2ab`,
analysed in [the implementation page](../../no-graphics-api/implementation.md))
to D, function by function. It then runs the original's tests against the
port and measures what a draw costs on the CPU, next to the C++ original
running the same program.

**The question:** does the model work end to end in D, and what does a draw
cost on the CPU?

## The answer in brief

- **It works end to end.** Ten ported tests pass on Mesa 26.2.5 RADV
  (RX 9070 XT) and on lavapipe, each checked by readback as the original
  checks it. They cover root data written by the CPU and by the GPU, indirect
  dispatch, indexed and indirect draws by device address, the shader root
  ABI, texture and sampler descriptor heaps with overlapping copies, 3D, array,
  cube and BC7 copy pitches, and a render pass split across three threads
  with timestamps. The port runs the very SPIR-V the original's CMake builds:
  `shaders/build.sh` reproduces it byte for byte.
- **A draw costs the same as in C++: about 50–60 ns on the CPU**, on RADV and
  on lavapipe alike. On RADV the D port is 4–7 % faster than the original
  (the median of five process rounds, each the median of 15 runs). On lavapipe
  the two are within noise. About 90 % of the recording time is spent inside
  the driver. The port's own code is about 4 % of samples in D, where LDC
  inlines `draw` into the loop, and about 7.5 % in C++, where `gpu::draw` stays
  out of line. Live assertions (`-b bench-exe`) cost nothing measurable
  against `-b bench-exe-unchecked`.
- **Batched, the model is about 25× cheaper on the CPU than today's canvas.**
  One draw per quad (above) is twice the canvas's cost per quad, but the
  canvas batches its quads into instanced runs. Drawn the same way, as one
  draw of N instances whose 32-byte records the CPU writes straight into a
  `cpuVisible` heap, a quad costs **1–3 ns** to record, against **26–36 ns**
  on the [`ui-vulkan` canvas baseline](../p1-canvas-baseline/). At
  N = 100 000 on RADV that is 0.12 ms against 2.7 ms of recording, and 0.10 ms
  of GPU time against 0.32–0.36 ms for the canvas's submit and wait. A
  readback checks every quad's colour. Not all of the gap is the model: the
  canvas also resolves styles, density and clips per quad. But no upload copy
  and no per-run descriptor work remain (Against today's canvas, below).
- **The validation layers report nothing, but that proves less than it
  seems.** Under the Khronos layer (1.4.363), with synchronization validation
  and GPU-AV, the port and the original both get only the layer's own settings
  notices, in the same kinds and counts. A probe shows the limit:
  synchronization validation reports a missing barrier before
  `vkCmdCopyImageToBuffer2`, but not the same barrier missing before
  `vkCmdCopyImageToMemoryKHR`. Every NoGraphicsAPI copy, index bind and
  indirect draw is an address command of that kind (Surprises, below).
- **D helped more than it hurt.** ImportC compiled the newest Vulkan headers,
  with every new extension in them, and needed no hand-written bindings. Two
  CTFE name lists generate the command tables. Every function is
  `nothrow @nogc` without any effort. The costs were D's transitive `const`
  meeting ImportC's dropped `const`, which takes a dozen casts, and a name clash
  with `object.Error`.

## What was built

| File                         | Lines | What                                                                                                                                                                                                                                         |
| ---------------------------- | ----: | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `src/nga/api.d`              |   760 | `NoGraphicsAPI.hpp` transliterated: the same types, enum values, defaults and contract comments (as DDoc), and `getTextureFormatInfo`, which runs in CTFE. Layout `static assert`s copied from `api_test.cpp`.                               |
| `src/nga/vulkan/state.d`     |   782 | The backend's object definitions (`struct Device` …), the error reporting (`report_vk_failure`, `error_from_vk` …), the enum conversions (a CTFE table for `Format`), and memory-type selection with heap creation.                          |
| `src/nga/vulkan/backend.d`   |  2134 | Every P1 function, ported from `src/NoGraphicsAPI.cpp` in its order, each one citing the C++ line range it comes from.                                                                                                                       |
| `src/nga/vulkan/commands.d`  |   130 | The Vulkan entry points as two name lists and a `mixin`: core commands taken from `libvulkan.so.1`'s exports (what the C++ build links), and extension commands loaded per device through `vkGetDeviceProcAddr`, as the original loads them. |
| `src/tests_*.d`              |  1014 | The ported tests (below), the shared fixtures (`tests_common.d`) and the syncval probe.                                                                                                                                                      |
| `src/bench.d`, `bench_cpp/*` |   409 | The benchmark, written once in D and once in C++ against the original, plus the C++ build script. `bench.d` also runs the instanced variant (`shaders/bench_instanced.slang`) and checks it by readback.                                     |
| `shaders/`                   |       | The original's test shaders and `shader.slang`, copied verbatim (tabs expanded), the benchmark's `bench_quad.slang`, `build.sh` (the original's exact `slangc` and `spirv-val` flags) and the compiled `spv/`.                               |
| `run.sh`, `summarize.d`      |   133 | Build and run on a chosen driver, with or without validation; fold the benchmark rounds into one table.                                                                                                                                      |
| `results/`                   |       | Raw benchmark output (`{radv,lvp}-{d,cpp}.txt`), a perf profile (`radv-perf.txt`), every validation run (`validation-*.txt`) and the probe (`syncval-probe.txt`).                                                                            |

The tests, each a port of the original test of the same name:

| D test (`@("…")`)                                            | Original                       | Checks, by readback                                                                                  |
| ------------------------------------------------------------ | ------------------------------ | ---------------------------------------------------------------------------------------------------- |
| `nga.api.*` (`tests_api.d`, `nga/api.d`)                     | `api_test.cpp`                 | Opaque handles, enum widths and values, the format table, every default, struct layouts (all CTFE)   |
| `nga.rootData.gpuWrittenRootsAndIndirectArguments`           | `root_data_test.cpp`           | Roots in a CPU-visible arena, two pools interleaved, roots and dispatch arguments written by the GPU |
| `nga.rootData.aligned`                                       | `test_root_data_aligned`       | The same with `GPU_ROOT(…, 16)`                                                                      |
| `nga.commandAddresses.indexedIndirectOffsetsAndStrides`      | `command_addresses_test.cpp`   | `drawIndexed` / `drawIndirect` / `drawIndexedIndirect` with offsets, strides and GPU-only arguments  |
| `nga.shaderAbi.rootLayoutPointersDescriptorSlots`            | `shader_abi_test.cpp`          | Root layout, matrices, GPU pointers; texture and sampler heaps; cross-heap and overlapping copies    |
| `nga.textureCopy.pitchRoundTrips`                            | `texture_copy_test.cpp`        | 3D, array, cube and BC7 copies with row and slice pitches                                            |
| `nga.renderContinuation.parallelSegmentsTimestampsPoolReuse` | `render_continuation_test.cpp` | Suspend/resume across three threads and pools, then in one buffer; timestamps; pool reuse            |
| `nga.shaderAbi.concurrentDisjointSlots`                      | none (not in the original)     | The shader ABI test's descriptors written and copied by four threads at once, each on its own slots  |
| `nga.vulkan.growArray`                                       | none (not in the original)     | The submit arrays' checked growth (no GPU)                                                           |
| `nga.deviceSelection.namesWhatIsMissing`                     | none (not in the original)     | With extensions or features hidden (`hideCapabilities`), creation fails and names each one           |
| `nga.textureHeap.placementOffsetsChecked`                    | none (not in the original)     | `createTexture` refuses misaligned, past-the-end and wrapping offsets                                |
| `nga.gpuHeap.cpuPointerByType`                               | none (not in the original)     | A CPU pointer for `cpuVisible` and `readback` heaps, none for `gpuOnly`                              |

## What is out of scope

- **Presentation:** swapchains, `acquire`, `submit_and_present`,
  `set_swapchain_format` and `get_drawable_extent`. These are P6. The original
  is headless on Linux as well: a non-null `DeviceDesc.window` returns
  `unsupported`, as the original does on every non-Windows platform.
  [P6](../p6-present/) later added a presentation-capable device
  (`DeviceDesc.presentation`) and device loss as an error value to this
  backend, each change marked "P6"; the presenter itself lives in P6.
- **Mesh shading:** `create_mesh_pso`, `draw_meshlets` and
  `draw_meshlets_indirect`. Device creation still requires and enables
  `VK_EXT_mesh_shader`, as the original does.
- **The `BufferAddressMap` fallback.** P1 requires
  `VK_KHR_device_address_commands`, following the "newest hardware" policy.
  P3 later ported the fallback back as a test-only validation twin
  (`NGA_CLASSIC_COMMANDS=1`, [P3](../p3-sync/)).
  `inspectCandidate` adds that extension and its feature to the original's
  required list and reports it as missing like any other, so that is the one
  behavioural difference in device selection.
- **Queues beyond the general family.** `DeviceDesc`'s three queue counts are
  honoured and `createCommandPool` / `submit` take any queue index, as in the
  original. Only the general queue is tested, because the copy-only and
  compute-only tests were not ported.
- **The utility library**, apart from a 20-line `BumpAllocator` inside the
  tests. Not ported either: `set_error_callback`'s thread-safety tests, the
  multithreading, queue-family, task-shader, texture-alias, timeline-retirement,
  startup-failure and upload tests.

## How to run

From this directory. `run.sh` selects the driver with `VK_DRIVER_FILES`,
because the host's own Mesa (25.2.6) lacks `VK_EXT_descriptor_heap`, and it
builds inside the repository's dev shell:

```bash
./run.sh radv test                 # 16 passed (lvp: the same)
./run.sh radv bench                # D: -b bench-exe and -b bench-exe-unchecked (LDC)
./run.sh radv bench-cpp            # C++: bench_cpp/build.sh, plain and -flto
./run.sh radv test --validate      # + VK_LAYER_KHRONOS_validation, syncval, GPU-AV
./run.sh radv bench --validate     # N = 1000 only; never time with --validate
NGA_BUILD=/path/to/original/build ./run.sh radv ctest-control --validate
shaders/build.sh                   # rebuild the SPIR-V (slangc 2026.20, spirv-val)
dub run --single summarize.d -- results/radv-cpp.txt results/radv-d.txt
```

Without `VK_DRIVER_FILES` every GPU test is skipped, with the backend's own
diagnostic as the reason (for example "llvmpipe: missing required Vulkan
extensions: VK_EXT_descriptor_heap …"). A missing driver never counts as a
pass.

## Results

AMD Ryzen 9 7940HX, RX 9070 XT, Mesa 26.2.5, Vulkan loader and headers
1.4.363, LDC 1.43.0, clang 21.1.8, December 13, 2026, with a load average of
about 6 on 32 threads. The scenario is one render pass into a 1024×1024 rgba8
target and N quads of 8×8 px. Each quad is `draw(commands, root, 6)`, with
its six corners pulled from a GPU heap through the root and its colour taken
from the root. Every draw has its own 48-byte root, bump-allocated in a
`cpuVisible` heap and written while recording. The PSO is bound once. "Record"
is the CPU time from `beginCommands` to `endCommands`, root writes included.
GPU time comes from two timestamps around the pass. Each figure is the median
across 5 process rounds of the median of 15 runs (3 warm-up runs).

D builds: `-b bench-exe` keeps assertions live; `-b bench-exe-unchecked` has
none, as in the C++ Release build. Both use `-O3 -mcpu=native`. The C++
original is built with its own Release flags (`-O3 -DNDEBUG -std=gnu++20
-fno-exceptions -fno-rtti`) plus `-march=native`, with the backend in its own
translation unit. A second build adds `-flto`.

### CPU recording time, ns per draw

| Driver   | N       | C++ original | C++ `-flto` | D `bench-exe` | D `bench-exe-unchecked` | D vs C++ |
| -------- | ------- | -----------: | ----------: | ------------: | ----------------------: | -------: |
| RADV     | 1 000   |         54.2 |        54.1 |          51.9 |                    51.9 |     −4 % |
| RADV     | 10 000  |         51.9 |        51.5 |          49.7 |                    50.2 |     −4 % |
| RADV     | 100 000 |         60.6 |        59.2 |          56.6 |                    57.0 |     −7 % |
| lavapipe | 1 000   |         69.0 |        62.2 |          60.8 |                    59.0 |    noise |
| lavapipe | 10 000  |         50.1 |        47.5 |          42.4 |                    43.0 |    noise |
| lavapipe | 100 000 |         62.1 |        59.0 |          57.9 |                    59.1 |    noise |

The spread of the five round medians is about ±2 ns/draw on RADV. On lavapipe
it is up to ±10 ns/draw: 41.7–56.6 for C++ and 32.1–47.1 for D at N = 10 000.
The software rasterizer's worker threads share the CPU with the recording
thread. The full table, with spreads, is `summarize.d`'s output over
`results/*-{d,cpp}.txt`.

### Submit and GPU time (medians)

| Driver   | N       | submit µs, C++ / D |   GPU µs, C++ / D |
| -------- | ------- | -----------------: | ----------------: |
| RADV     | 1 000   |        11.4 / 11.6 |       30.0 / 30.0 |
| RADV     | 10 000  |        12.3 / 13.1 |     255.0 / 255.1 |
| RADV     | 100 000 |        24.1 / 23.5 |     1 871 / 1 871 |
| lavapipe | 1 000   |          4.9 / 4.8 |   19 578 / 19 056 |
| lavapipe | 10 000  |          5.5 / 5.6 | 101 258 / 102 799 |
| lavapipe | 100 000 |          6.0 / 6.0 | 370 236 / 374 962 |

The GPU work is the same, as it should be, because both submit the same
commands. Some RADV runs at N = 100 000 measure 2.5 ms instead of 1.87 ms on
either side (`results/radv-*.txt`), which looks like a GPU clock state, not
the API.

### Where recording time goes (RADV, `results/radv-perf.txt`)

`perf record` over a whole benchmark run. About 65–67 % of samples are in
`libvulkan_radeon.so` and most of the rest in the kernel and the dynamic
loader (setup). The program's own code (benchmark loop plus port) is 4.1 %
of samples in D, `draw` inlined into `bench.run`, against 7.5 % in C++:
3.4 % `main` and 2.6 % `gpu::draw`, which stays out of line. The top
driver functions are `radv_CmdDraw`, `radv_emit_all_graphics_states`,
`radv_flush_constants` and `radv_emit_inline_push_consts`: RADV re-emits its
push constants on every draw, because every draw pushes a new 8-byte root
address with `vkCmdPushDataEXT`. That is the cost of the one-root-per-draw
model on this driver. It does not come from either language.

### Against today's canvas (instanced)

The benchmark's second table (`results/{radv,lvp}-d-instanced.txt`) draws the
same N quads as **one** `draw(commands, root, 6, N)`. The root points at an
array of 32-byte `BenchInstance` records (colour and offset) that the CPU
writes straight into a `cpuVisible` (ReBAR) heap; the vertex shader indexes
it with `SV_InstanceID` (`shaders/bench_instanced.slang`). Recording time
includes writing every instance. After the timed runs at each N, a readback
checks the centre texel of every visible quad, so the numbers are for frames
that draw correctly. The canvas column is
[`../p1-canvas-baseline`](../p1-canvas-baseline/) (`results/*.txt` there):
N solid 8×8 quads through `fillPx`, timed from `beginFrame` to `endFrame`.

| Driver   | N       | RHI, one draw per quad (ns/quad) | RHI, instanced (ns/quad) | `ui-vulkan` canvas (ns/quad) | RHI instanced GPU (µs) | canvas submit+wait (µs) |
| -------- | ------- | -------------------------------: | -----------------------: | ---------------------------: | ---------------------: | ----------------------: |
| RADV     | 1 000   |                             52.4 |                      3.2 |                         36.1 |                    8.1 |                     149 |
| RADV     | 10 000  |                             50.9 |                      1.5 |                         27.3 |                   21.5 |                     178 |
| RADV     | 100 000 |                             56.3 |                      1.2 |                         27.8 |                  104.5 |                     361 |
| lavapipe | 1 000   |                             67.2 |                      2.1 |                         47.1 |                    615 |                     660 |
| lavapipe | 10 000  |                             39.8 |                      1.0 |                         34.2 |                  2 576 |                   4 265 |
| lavapipe | 100 000 |                             59.4 |                      1.1 |                         33.7 |                 20 226 |                  47 030 |

What this does and does not show:

- **The per-quad cost of the model, batched, is the cost of writing 32
  bytes.** Nothing is copied: no staging buffer, no upload command, no
  descriptor update. The canvas spends its ~30 ns per quad on its own
  bookkeeping (styles, density scaling, clip and run splitting) and on
  staging its instance data.
- **It is not yet a like-for-like painter.** The canvas handles images,
  glyphs, clips and blend runs; this quad has none of them. P2 gives the
  model the canvas's real work and measures again.
- **One root per draw is the expensive way to use this API on RADV.** The
  per-draw cost is dominated by the driver re-emitting push data (above), so
  a painter on this RHI should batch into instanced or indirect draws, as the
  canvas already does.

### Validation

`./run.sh {radv,lvp} {test,bench,bench-cpp,ctest-control} --validate`, with
`VK_INSTANCE_LAYERS=VK_LAYER_KHRONOS_validation`,
`VK_KHRONOS_VALIDATION_VALIDATE_SYNC=1` and
`VK_KHRONOS_VALIDATION_GPUAV_ENABLE=1`. The layer confirms "Current Validation
Enabled: Core Checks, Synchronization, …", and GPU-AV makes recording about
40 times slower.

| Run                                          | RADV                     | lavapipe                 |
| -------------------------------------------- | ------------------------ | ------------------------ |
| D tests (16)                                 | 16 passed, notices only  | 16 passed, notices only  |
| C++ original's tests (the 6 ported), control | all exit 0, notices only | all exit 0, notices only |
| D benchmark, N = 1000                        | notices only             | notices only             |
| C++ benchmark, N = 1000                      | notices only             | notices only             |

"Notices only" means: per device created, one `VALIDATION-SETTINGS`
(GPU-AV together with core checks is slow) and three
`WARNING-Setting-Limit-Adjusted` (GPU-AV forcing `shaderInt64` and similar
features, disabling ray-tracing checks). These are identical for the port
and the original: 6 and 18 for six devices on each side. The D test build
also echoes them through its debug messenger (`NoGraphicsAPI validation: …`),
because a `-debug` build enables `VK_EXT_debug_utils` the way the original's
non-`NDEBUG` build does. **No message is specific to either program, so there
is no layer gap that only one of them hits and no port bug.**

## What was surprising

- **Synchronization validation does not see the address commands.**
  `tests_syncval_probe.d` records a render pass and then an image readback
  with no barrier between them. With `vkCmdCopyImageToBuffer2`, syncval
  reports a `READ_AFTER_WRITE` hazard at `VK_PIPELINE_STAGE_2_COPY_BIT` on
  both drivers. With
  `vkCmdCopyImageToMemoryKHR` (`copyTextureToMemory`) it reports nothing
  (`results/syncval-probe.txt`). The race is real: removing the same barrier
  from the command-addresses test made its readback wrong on RADV, and the
  layer stayed silent. All buffer access in this model goes through device
  addresses, which syncval cannot track in shaders anyway. Its copy, index
  and indirect commands are now invisible to it as well. That leaves
  synchronization validation with render-pass attachments and little else.
  This is P3's question, and it argues for P3's GPU-memory counters or for
  a validation layer of our own.
- **The D port is no slower; if anything it is a little faster.** It does
  exactly the same Vulkan work, call for call. The only structural difference
  is that LDC's cross-module inlining puts `draw` and `emitRootPointer` into
  the caller's loop, which a static C++ library cannot do. Even `-flto` on
  the C++ side does not close the gap at N = 100 000 on RADV (59.2 against
  56.6). The difference is small either way: the driver dominates.
- **Live assertions are free here.** `bench-exe` and `bench-exe-unchecked`
  are within noise. The asserts on the recording path are null checks and
  one alignment check per draw, small next to the driver's ~50 ns.
- **The validation layer found a bug in our test, not in the port.** The
  first render-continuation run got a `THREADING ERROR` from the layer: a
  `VkCommandPool` was used by two threads at once. In D, a closure created in a
  `foreach` body captures the function's single frame, not one per
  iteration, so all three threads recorded into the last worker's pool. A
  per-thread factory fixed it.
- **lavapipe's recording cost equals RADV's.** The CPU side of a draw
  (command encoding) costs the same on a software rasterizer, while its GPU
  time is 200 to 650 times longer. For P1's question lavapipe is a usable
  stand-in in CI.

## Porting notes

**Where D helped**

- **ImportC compiled `vulkan.h` 1.4.363 as it is.** `VK_EXT_descriptor_heap`,
  `VK_KHR_device_address_commands` and `VK_KHR_shader_untyped_pointers` were
  all available, with their structs and `PFN_` types, the day the headers
  shipped. No binding generator was involved.
- **Command tables from CTFE.** `commands.d` is two lists of names and a
  `mixin`. `loadVulkanLoader` and `DeviceFunctions.load` are `static foreach`
  over the same lists, so a missing command is reported by name and cannot be
  left out of the table.
- **Tables instead of switches, checked at compile time.** `toVk(Format)` is
  an indexed array literal, `[Format.r8Srgb: VK_FORMAT_R8_SRGB, …]`, with a
  `static foreach` assertion that no format was missed. The C++ `static_assert`s on
  `to_vk(Stage)` and on the layouts became `static assert`s over CTFE calls
  and `.offsetof`.
- **`nothrow @nogc` everywhere at no cost.** The backend allocates its handle
  objects with `calloc`. Diagnostics are `snprintf` into stack buffers, as in
  the original.
- **Named struct literals** (`VkBufferCreateInfo info = { sType: …, size: … }`,
  `TextureDesc(extent: …, usage: …)`) read like C++20 designated initializers,
  in the same order and with the same omissions.

**Where D hurt**

- **Transitive `const` meets ImportC's missing `const`.** ImportC turns
  `const VkViewport*` parameters into `VkViewport*`, while D's `const`
  propagates through pointers: a `const GpuHeap` makes the GPU memory it
  points at `const` too, and a handle read through a `const` state comes out
  `const`. C++ has neither problem. The port needs about a dozen casts for this (`gpuRange`,
  `submit`'s slices, image views read from `in RenderingDesc`), and the tests
  hold `GpuHeap`s as mutable values where the originals use `const GpuHeap`.
- **`Error` collides with `object.Error`.** Every D module imports druntime's
  `Error` class implicitly, so the enum is called `GpuError`. It is the only
  public name that is not a mechanical translation.
- **`SubmitDesc.commands`** is `Span<CommandBuffer* const>` in C++. D cannot
  make the slice `const` without making the buffers `const` too, so the field
  is a plain `CommandBuffer*[]`.
- **Self-referential `pNext` chains.** `QueriedFeatures` links its members in
  its constructor. D structs can be moved, so the port builds it in place and
  calls `link()`. The same applies to `PreparedTexture`.
- **Smaller traps.** `import("x.spv")` data is not 4-byte aligned, so shaders
  are copied to `malloc`ed memory, as the C++ tests do. druntime's
  `string[] args` slices are not NUL-terminated, so `bench.d` reads
  `Runtime.cArgs`. A `library` dub target skips pkg-config, so the ImportC
  include path disappears unless the configuration is a `sourceLibrary`.
- **The test runner's 384 KiB worker stack** cannot hold the original's
  stack arrays (512 `VkExtensionProperties` in `inspect_candidate`, 133 KB)
  together with a driver's pipeline compiler. GPU test bodies therefore run
  on an 8 MiB thread (`onBigStack`).

## Open problems

- Synchronization validation is blind to `VK_KHR_device_address_commands`
  in layer 1.4.363, and to shader access through pointers by design. Check a
  newer layer, and file an upstream issue with `tests_syncval_probe.d` as the
  reproducer. [P3](../p3-sync/#drafted-upstream-issue-not-filed) drafts it.
- That GPU-AV instruments descriptor-heap pipelines was not verified beyond
  the slowdown it causes. A deliberate out-of-bounds descriptor index would
  settle it.
- The per-draw cost is RADV's push-constant re-emission. Whether a draw that
  reuses the previous root, or several roots in one push, is cheaper is a
  question for the D-specific improvements after P1–P6.

<!-- References -->

[nga]: https://github.com/sebbbi/NoGraphicsAPI/tree/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89

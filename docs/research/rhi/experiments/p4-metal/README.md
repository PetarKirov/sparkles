# P4: a native Metal 4 backend for the D port

Prototype P4 of the [RHI prototypes](../README.md). It ports the Metal 4
backend of Sebastian Aaltonen's [NoGraphicsAPI][nga] (`src/NoGraphicsAPIMetal.mm`
at `ffd9f2ab`) into [P1's package](../p1-nga-port/), beside its Vulkan backend
and behind the same `src/nga/api.d`. It then runs P1's tests and benchmark and
[P2's painter](../p2-painter/) on it, on an Apple M4 Max, next to the C++
original's Metal backend running the same programs.

**The question:** does the API survive a second backend unchanged?

## The answer in brief

- **Yes: `api.d` did not change.** The Metal backend implements every P1
  function with the Vulkan backend's signatures, and macOS selects it with
  `version (OSX)`. The tests, the benchmark and the painter build against
  either backend. The only change they need is which compiled shaders to
  load: SPIR-V or a metallib, both from the same Slang source.
- **It works, and fails only where the original fails.** On Metal, the four
  API tests and five of the six GPU tests pass, each checked by readback. The
  sixth, render continuation, draws every pixel right. It fails its timestamp
  check: one render-encoder timestamp in six stays unwritten, in iterations
  0, 2 and 4. The C++ original fails the same way on this Mac. Its CTest suite
  passes 38 of 39, the one failure being this test, and its
  [`docs/repro-metal-render-timestamps.md`][repro] traces it to the driver.
  The test metallibs our `shaders/build.sh metal` makes are byte-identical to
  the ones the original's CMake makes.
- **A draw costs the same as in C++: about 130–150 ns on the CPU**, 2.5 times
  what it costs on RADV (P1: 50–60 ns). D and C++ are within 1 % at every N.
  About 88 % of the time is inside Apple's `drawPrimitives`: the AGX driver
  re-emits each stage's argument state because every draw moves the root in
  argument-table slot 0. The port's own code is 0.7 % of samples. This is
  P1's finding on RADV, where push data is re-emitted on every draw, made
  stronger.
- **Batched, a quad costs 0.7–11 ns to record** (one instanced draw, records
  written straight into a `cpuVisible` heap), and a readback checks every
  quad. At N = 100 000 that is 0.07 ms of recording and 0.17 ms of GPU time.
- **P2's painter draws sparkles' frames on Metal as the canvas does.** The
  canvas ran on MoltenVK on the same GPU. Of 178 frames, 166 are
  pixel-identical to it. Eight differ by 1 of 255 in 1–5 pixels each: 4 in
  text-demos-bubbles, 4 in text-demos-editorial. The other four are
  text-lab's loupe, which the RHI cannot draw because it is a blit, as in P2.
  Against the lavapipe references made on Linux, the Metal painter differs
  exactly as much as the MoltenVK canvas does, within one pixel per frame.
  That difference comes from the GPU, not from the RHI.
- **Validation reports nothing.** With `MTL_DEBUG_LAYER=1` and
  `MTL_SHADER_VALIDATION=1`, P1's tests, the benchmark (N = 1000, readback
  checked), all 178 painter frames and the original's CTest suite run with
  the same results and no message besides the banner that turns validation on.
- **The friction is real, but the original already wrote it into the
  contract.** Seventeen places do not map one to one onto Metal (the friction
  list, below). In most of them the C++ header already states a rule that
  exists only for Metal: at most 64 live GPU heaps, rebind a compute PSO
  after a render pass, `threadgroup_size` must match the shader. P1's D docs
  dropped those rules, because only the Vulkan backend existed. A client
  that is correct by P1's docs can still fail on Metal. That is a doc gap,
  not an API change, and the spec must close it.

## What was built

| File                                   | Lines | What                                                                                                                                                                                                                                                        |
| -------------------------------------- | ----: | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `p1-nga-port/src/nga/metal/bindings.d` |   730 | Hand-declared `extern (Objective-C)` bindings for the part of Metal 4, Foundation, libdispatch, Mach and `os` the backend calls, copied from the macOS 27.2 SDK headers. Protocols and Metal's classes are `extern interface`s, created by name at run time |
| `p1-nga-port/src/nga/metal/state.d`    |   490 | The object definitions (`DeviceState` …), `report_error`, the `Format` → `MTLPixelFormat` table (checked complete at compile time), `barrier_stages`, and `BufferAddressMap.hpp`                                                                            |
| `p1-nga-port/src/nga/metal/backend.d`  | 1 540 | Every P1 function, in the order of `NoGraphicsAPIMetal.mm`, each naming the line range it comes from                                                                                                                                                        |
| `p1-nga-port/src/nga/package.d`        |       | `version (OSX)` selects the Metal backend, anything else the Vulkan one                                                                                                                                                                                     |
| `p1-nga-port/shaders/build.sh metal`   |       | The original's Apple branch of `NoGraphicsAPI_compile_slang`: `slangc -target metal -DNOGRAPHICSAPI_METAL`, then Xcode's `metal -std=metal4.0` and `metallib`, into `shaders/metallib/`. P2's `shaders/build.sh metal` does the same                        |
| `p1-nga-port/bench_cpp/build-metal.sh` |       | The C++ benchmark against the original's Metal backend: Xcode's clang, the original's flags (`-O3 -DNDEBUG -std=gnu++20 -fno-exceptions -fno-rtti`, `-fno-objc-arc`) plus `-mcpu=native`, plain and `-flto`                                                 |
| `p1-nga-port/src/tests_*.d`, `bench.d` |       | The tests pick their shaders with `shader!"root_data.comp"` (`tests_common.d`), the benchmark with a per-platform directory and extension                                                                                                                   |
| `p2-painter/src/painter.d`             |       | Imports the painter's metallibs on macOS. Nothing else changed                                                                                                                                                                                              |
| `run.sh`, `paint.sh`, `compare.d`      |       | Build and run the tests, benchmarks and CTest control on macOS, with or without validation; replay and paint P2's recordings; compare two directories of frames with P2's comparison                                                                        |
| `results/`                             |       | Every run below, raw                                                                                                                                                                                                                                        |

### How the backend maps the model

As the original does, and as [the implementation page](../../no-graphics-api/implementation.md)
describes:

- **GPU heaps** are placement `MTLHeap`s holding one `MTLBuffer` each. The
  buffer's `gpuAddress` is the heap's GPU pointer. `cpuVisible` uses shared,
  write-combined storage, `readback` shared storage and `gpuOnly` private
  storage. Everything is untracked and lives in one device-wide
  `MTLResidencySet` that every queue uses.
- **Roots** go to slot 0 of a per-command-buffer `MTL4ArgumentTable`. The
  texture heap's base resource ID (one 8-byte buffer) goes to slot 1 and the
  sampler heap (an array of 8-byte sampler resource IDs) to slot 2.
- **Texture descriptor heaps** are `MTLTextureViewPool`s. A shader forms a
  texture handle as `baseResourceID + index`, which works because the pool's
  IDs are contiguous (the backend asserts it on every write).
- **Address commands:** indexed, indirect and indirect-dispatch commands take
  the GPU address directly, as Metal 4 accepts. Copies resolve their ranges
  to an `MTLBuffer` and offset through the address map, because Metal 4's
  copy commands still take buffers.
- **Synchronization:** compute and copy work share an implicit
  `MTL4ComputeCommandEncoder`. A barrier is one `barrierAfterStages:
beforeQueueStages:visibilityOptions:` on it, after which the encoder ends.
  Timelines are `MTLSharedEvent`s. A submission signals the queue's own
  event, for pool retirement, and the caller's timeline point.
- **Render passes** set a full-target viewport mirrored in Y, so that clip
  space matches Vulkan's, a full scissor and the default depth state.
  Suspending and resuming end and start native command buffers.

## What is out of scope

Presentation (`CAMetalLayer`, `acquire`, `submit_and_present`) belongs to P6:
a non-null `DeviceDesc.window` returns `unsupported`. Mesh shading is out, as
in P1. P1's D-shader test (`nga.rootData.dShader`) runs only on Vulkan,
because P5 has no Metal target. Additional queues work as in the original,
but only the general queue is tested, as in P1.

## How to run

From this directory, on macOS 26+ with Xcode's Metal toolchain. D builds run
in the repository's dev shell; the C++ builds use Xcode's clang. `$NGA` is a
checkout of the original at `ffd9f2ab`, built with
`cmake -S . -B build -G Ninja -DCMAKE_BUILD_TYPE=Release -DNOGRAPHICSAPI_BUILD_TESTS=ON -DCMAKE_OSX_DEPLOYMENT_TARGET=26.0`
(Slang 2026.20 and CMake from `nix shell --inputs-from <repo> nixpkgs#shader-slang nixpkgs#cmake nixpkgs#ninja`).

```bash
./run.sh shaders                    # P1's and P2's metallibs (committed)
./run.sh test                       # P1's tests on Metal: 9 passed, 1 failed (render timestamps)
./run.sh test --validate            # + MTL_DEBUG_LAYER=1 MTL_SHADER_VALIDATION=1
./run.sh bench 5                    # D: -b bench-exe and -b bench-exe-unchecked, 5 rounds
./run.sh bench-cpp 5                # C++ original's Metal backend, plain and -flto
./run.sh ctest [--validate]         # the original's own CTest suite (the control)
./paint.sh oracle                   # P2's recordings through the canvas on MoltenVK → out-mvk/
./paint.sh paint                    # the RHI painter on Metal against them
P2_OUT=out-lvp ./paint.sh paint     # against lavapipe references made on Linux (P2's oracle.sh)
./paint.sh time 15 5                # canvas (MoltenVK) and RHI (Metal) timing, 5 rounds of 15
dub run --single compare.d -- ../p2-painter/out-mvk ../p2-painter/out-lvp
```

`paint.sh` needs the Linux build of `sparkles-fonts` in `$P4_FONTS` (Surprises,
below).

## Results

Apple M4 Max (MacBook Pro), macOS 27.2.1, Xcode 27.2 (Metal 32023.922), LDC
1.43.0, Apple clang from Xcode 27.2, Slang 2026.20, December 14, 2026. The
load average was 1.4–3. The scenario is P1's: one render pass into a
1024×1024 rgba8 target and N quads of 8×8 px, each with its own 48-byte root,
written while recording. Each figure is the median across 5 process rounds of
the median of 15 runs, after 3 warm-up runs. On macOS both benchmarks time
with `CLOCK_UPTIME_RAW`, because `CLOCK_MONOTONIC` there ticks in
microseconds.

### CPU recording time, ns per draw (`results/bench-summary.txt`)

| N       | C++ original | C++ `-flto` | D `bench-exe` | D `bench-exe-unchecked` | D vs C++ | P1 on RADV, D |
| ------- | -----------: | ----------: | ------------: | ----------------------: | -------: | ------------: |
| 1 000   |        146.2 |       143.6 |         146.7 |                   148.0 |    noise |          51.9 |
| 10 000  |        134.3 |       132.8 |         134.0 |                   134.3 |    noise |          49.7 |
| 100 000 |        133.8 |       130.7 |         133.5 |                   133.9 |    noise |          56.6 |

The spread of the five round medians is within ±2 ns/draw, except C++ at
N = 1000 (144.6–154.5). Submission takes 2–8 µs on either side. GPU time is
identical, because both submit the same commands: 134 µs at N = 1000,
540 µs at N = 10 000 and 5.64 ms at N = 100 000. That is 56 ns per draw at
large N, so a draw per quad is GPU-bound on this GPU too.

**Where the time goes** (`results/profile-d-per-draw.txt`, Instruments' Time
Profiler over one benchmark run, 280 samples): 88 % of the samples are inside
`-[AGXG16XFamilyRenderContext_mtlnext drawPrimitives:…]`, and 82 % are in the
`AGXMetalG16X` driver itself. Its top functions are
`getDirtyArguments<FragmentProgramVariantESLState>` (37 % self),
`extractProgramVariantArgumentDirtyBits` and
`emitFragmentProgramVariantAndArguments`. The driver re-derives and re-emits
the stages' argument state on every draw, because every draw writes a new
root address into the argument table. Autorelease pools, `objc_msgSend` and
the port's own code are about 4 % together. One root per draw is the
expensive way to use this API on Metal as on RADV, only more so.

### Batched: one instanced draw (`results/m4max-d.txt`)

| N       | ns/quad to record | GPU µs | P1 on RADV: ns/quad, GPU µs |
| ------- | ----------------: | -----: | --------------------------: |
| 1 000   |              11.0 |    4.5 |                    3.2, 8.1 |
| 10 000  |               1.6 |   22.4 |                   1.5, 21.5 |
| 100 000 |               0.7 |  165.3 |                  1.2, 104.5 |

As on RADV, recording a batched quad costs about as much as writing its 32
bytes, and every run's readback checks each quad's centre texel.

### P2's painter (`results/painter-mvk.txt`, `results/painter-mvk-pixels.txt`)

The references come from P2's `p2-replay`, the recording replayed through
today's `ui-vulkan` canvas. Here it ran on MoltenVK 1.4.2 (the dev shell's
Vulkan driver) on the same M4 Max, so the canvas and the RHI share the GPU,
as they shared RADV or lavapipe in P2.

| Frames                  | Against the canvas on MoltenVK                               |
| ----------------------- | ------------------------------------------------------------ |
| 166 of 178              | pixel-identical                                              |
| text-demos-bubbles, 4   | 1 pixel of 1 045 440 off by 1 of 255                         |
| text-demos-editorial, 4 | 3–5 pixels off by 1                                          |
| text-lab, 4             | the loupe is missing: a blit, which the RHI lacks (as in P2) |

The ±1 pixels are within the precision of the two shader paths. The canvas's
shaders reach Metal as SPIR-V through SPIRV-Cross. The painter's are P2's
Slang port, through Slang's MSL backend. P2 saw the same kind of single
pixel on lavapipe.

**Against lavapipe** (`results/painter-lvp-refs.txt`): the lavapipe
references and lowered frames were made on Linux with P2's own `oracle.sh`
and copied over. Against them, 116 of the 178 Metal frames are exact and the
rest differ by at most 4 of 255, apart from the loupe. The canvas on MoltenVK
differs from the same references (`results/canvas-mvk-vs-lvp.txt`) frame for
frame by the same amounts, to within one pixel per frame (bubbles: 10 047
against 10 046 pixels off by more than 1). That is Apple's rasterizer against
llvmpipe's, not the RHI.

**Timing** (`results/time-m4max-summary.txt`, `./paint.sh time 15 5`, medians
of 5 rounds of 15 draws per frame):

| Recording            | Quads | Canvas record µs | RHI record µs | Canvas GPU µs | RHI GPU µs |
| -------------------- | ----: | ---------------: | ------------: | ------------: | ---------: |
| gallery-primitives   |   635 |             99.9 |          15.2 |          99.5 |       85.5 |
| gallery-table        | 1 096 |            172.5 |          13.7 |          70.0 |      128.7 |
| terminal             |   919 |            134.7 |          17.5 |          59.4 |      212.6 |
| text-demos-bubbles   | 2 200 |            413.1 |          19.6 |         197.1 |      205.3 |
| text-demos-editorial | 1 487 |            251.2 |          14.7 |         242.2 |      265.5 |
| text-lab-noloupe     | 1 158 |            191.9 |          15.0 |          79.0 |      128.4 |

"Canvas record" is the whole canvas frame, above the seam included. The
canvas's `endFrame`, the part that corresponds to the RHI's record, takes
1.3–5.4 µs. As in P2, the GPU-facing half is cheap on either API. GPU times
disagree more than on Linux: the RHI is 1.0–3.6 times the canvas in 12 of
13 recordings. The two numbers come from different clocks, though. The
RHI's are Metal 4 counter-heap timestamps at command-buffer boundaries.
The canvas's are Vulkan timestamps that MoltenVK emulates. This comparison
is therefore not trustworthy yet (Open problems).

### Validation

`MTL_DEBUG_LAYER=1` (Metal API validation) and `MTL_SHADER_VALIDATION=1`
(GPU shader validation), as the original's `docs/metal-validation.md` runs
its tests. Metal reports an API error by stopping the process, and both
tools print a banner when they are on.

| Run                                        | Result                                                   |
| ------------------------------------------ | -------------------------------------------------------- |
| D tests (`results/validation-d-tests.txt`) | 9 passed, the same render-timestamp failure, no messages |
| D benchmark, N = 1000, both builds         | readback right, no messages                              |
| C++ benchmark, N = 1000, both builds       | no messages                                              |
| P2 painter, 178 frames                     | the same 166 exact frames, no messages                   |
| The original's CTest suite (39 tests)      | 38 passed, the same render-timestamp failure             |

Under shader validation the backend switches to per-resource residency, as
the original does, because MetalTools cannot enumerate placed resources
through a heap's residency. So these runs also cover that second path.

## The friction list

Each row is a place where the API does not map one to one onto Metal 4.
"Original" says how `NoGraphicsAPIMetal.mm` and the C++ header handle it. P4
handles each row the same way. No row needed `api.d` to change.

| #   | API clause (P1)                                                             | What Metal 4 does                                                                                                                                             | Original                                                                                                           | Consequence                                                                                                                                |
| --- | --------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------ | ------------------------------------------------------------------------------------------------------------------------------------------ |
| 1   | `ShaderStage.code`: "Precompiled SPIR-V on Vulkan (4-byte-aligned words)"   | Takes a metallib: an `MTLB` archive of any length, made by Xcode's compiler                                                                                   | The header says "metallib on Metal"; asserts the `MTLB` magic                                                      | Clients choose binaries per platform, and nothing in the API tags the format. P1's doc omits Metal                                         |
| 2   | `ShaderStage.threadgroupSize`: "must match the compiled numthreads"         | Takes the group size from the pipeline, not from the code. MSL kernels carry none, so a wrong value cannot be checked                                         | The same clause                                                                                                    | Ignored by Vulkan, silently wrong on Metal: a portability trap only a test on Metal finds                                                  |
| 3   | GPU heaps: no count limit in P1                                             | Copy commands take an `MTLBuffer` and offset, not an address                                                                                                  | "Metal and Vulkan without device-address commands support at most 64 live GPU heaps"; an address map of 64 entries | The 65th live heap asserts on Metal and works on Vulkan. The spec needs the limit, or a growable map                                       |
| 4   | Command ranges                                                              | A copy's range must resolve to one buffer                                                                                                                     | "Command GPU ranges must lie within one GPU heap"                                                                  | Holds on Vulkan too in practice. P1 does not say it                                                                                        |
| 5   | `barrier(…, afterAccess)`                                                   | Producer barriers only: no destination access scope, and no cache invalidation on the consumer side                                                           | Ignores `after_access`; a write before it requests device visibility                                               | The access half of the API is one-sided on Metal. Correct either way, but P3's hazard tracker would see more detail than Metal can act on  |
| 6   | `barrier` inside a render pass                                              | Not allowed: barriers live on the compute encoder                                                                                                             | Asserts outside render passes; the header is silent                                                                | The Vulkan backend accepts it. An unstated contract clause                                                                                 |
| 7   | `barrier` with a `host` destination                                         | No host stage; a shared event's completion gives host visibility                                                                                              | Returns without a barrier                                                                                          | Correct only because `waitTimeline` is the only host wait. Keep it that way                                                                |
| 8   | Compute dispatches and copies                                               | Need an encoder. Metal 4 has no blit encoder; copies go on the compute encoder                                                                                | An implicit compute encoder, ended by a barrier, render pass, timestamp or `endCommands`                           | Every barrier costs an encoder split, and bindings are re-applied after it                                                                 |
| 9   | Compute PSO binding across a render pass                                    | A render pass ends the compute encoder and its bindings                                                                                                       | "Render-pass boundaries invalidate the current PSO selection; rebind a compute PSO"                                | Binding once and dispatching after a pass works on Vulkan and asserts on Metal. P1's docs lack the clause                                  |
| 10  | `writeTimestamp(…, stage)`: "stage must map to a single GPU pipeline stage" | Inside a render pass, only "after vertex/fragment/object/mesh", and the driver leaves some entries unwritten. Outside, a command-buffer marker without stages | Maps the stage inside passes, ignores it outside; documents the driver issue                                       | `nga.renderContinuation` fails on Metal in both languages. Outside-pass GPU times are approximate                                          |
| 11  | `setDepthStencil(DepthStencilState)`: dynamic state                         | Depth and stencil state are immutable `MTLDepthStencilState` objects; only the stencil reference is dynamic                                                   | A per-pool cache: 17 states made with the pool, others on first use while recording                                | A new combination allocates and creates a driver object during recording                                                                   |
| 12  | `setViewport`, `setScissor`, `setDepthStencil` outside a render pass        | State is per render encoder                                                                                                                                   | No-ops outside passes; "begin_render_pass resets a full render-area viewport and scissor"                          | The same observable behaviour as Vulkan's, but only because both reset at `beginRenderPass`. P1's docs state it only in the Vulkan backend |
| 13  | Viewport orientation                                                        | Y points up in clip space                                                                                                                                     | The backend mirrors every viewport                                                                                 | Invisible to clients: P1's and P2's pixels match Vulkan's                                                                                  |
| 14  | `beginRenderPass(…, suspending/resuming)`                                   | Native suspend/resume, across command buffers committed together                                                                                              | Ends the native command buffer at each suspended segment; "submit the complete chain in one batch"                 | One API command buffer becomes several native ones. Works                                                                                  |
| 15  | `draw*` with a root per draw                                                | The root is an argument-table address; changing it dirties every stage's arguments                                                                            | `setAddress:atIndex:0` per draw                                                                                    | 130–150 ns per draw on the CPU, 2.5 times RADV. Batch, as P1 and P2 already recommend                                                      |
| 16  | Formats and copies                                                          | No `bgra8Uint`, no `d24UnormS8Uint`, no copies of combined depth-stencil textures, BC optional                                                                | `supportsTextureFormat` returns false                                                                              | The API's query covers it, so this is no friction, only a portability fact                                                                 |
| 17  | `DeviceCaps`                                                                | No push data, no queue families (queues are software), mach-timebase timestamps                                                                               | `maxPushDataSize = 256`, queue counts as requested, `timestampPeriodNs` from `mach_timebase_info`                  | Some caps are placeholders on Metal; a client must not size anything by `maxPushDataSize`                                                  |

Not friction: `initializeTexture` is a no-op on Metal, and descriptor heaps
fit because the API's descriptor heaps are opaque. Their write and copy
calls map onto `MTLTextureViewPool` and a resource-ID array unchanged.

## What was surprising

- **The D port runs the original's Metal behaviour exactly**, down to the
  failure pattern. `nga.renderContinuation` and `test_render_continuation`
  both fail in iterations 0, 2 and 4, with one unwritten timestamp of six,
  and zero pixel errors.
- **Nix's Apple SDK predates Metal 4.** The dev shell links with it, so an
  `extern (Objective-C) extern class MTL4RenderPassDescriptor` fails to link:
  `_OBJC_CLASS_$_MTL4…` is not in its `.tbd`. LDC references the class
  symbol for every extern class the code names, even only as a type. So the
  bindings declare Metal's classes as protocols and create them with
  `objc_getClass(name)` and `+new` at run time. That works with any SDK.
  The C++ build uses Xcode's SDK and never meets this.
- **D's Objective-C support was otherwise enough.** LDC's
  `extern (Objective-C)` handled protocols, struct arguments and returns
  (`MTLSize`, `MTLViewport`, `MTLSizeAndAlign`) and class methods with no
  workaround. The traps were small. `nothrow @nogc:` at module scope does
  not reach into an `extern interface` body. Converting between two `id`
  types needs a reinterpreting cast (`as!T`), never a D interface cast.
  druntime declares no `clock_gettime` for Darwin.
- **The recordings' fonts are not portable.** `sparkles-fonts` built on
  macOS is not byte-identical to the Linux build, which the recordings name
  by length and hash (`MapleMono-NF-CN-Regular.ttf` differs). The replay
  needs the Linux bundle copied over (`$P4_FONTS`). A recording that names
  its blobs by hash is only as portable as the font build.
- **MoltenVK runs today's canvas headless on the same GPU,** so the same-GPU
  oracle P2 had on RADV and lavapipe exists on the Mac too, and P4 did not
  need KosmicKrisp.

## Open problems

- **GPU time against the canvas.** The RHI's GPU times (Metal 4
  counter-heap timestamps at command-buffer boundaries) and the canvas's
  (Vulkan timestamps that MoltenVK emulates) do not share a method. The
  RHI's are 1.0–3.6 times the canvas's in 12 of 13 recordings, and 3.6
  times in the terminal. One clock should time both (Metal's commit
  feedback, `GPUStartTime`/`GPUEndTime`, or Instruments' GPU track) before
  anyone concludes anything. If the gap is real, suspect the fragment path
  first: the painter's textures come through the view pool by
  `baseResourceID + index`, while the canvas binds them.
- **The per-draw cost.** Binding the argument table to the vertex and
  fragment stages only, not object and mesh too, or setting the root once
  per batch, may cut the 88 % the driver spends. That is a question for the
  D-specific improvements, as P1's push-data cost is.
- **No negative control for Metal validation.** Whether API or shader
  validation notices a missing barrier or an out-of-bounds pointer read
  through a root was not tested. P1's syncval probe has no Metal
  counterpart yet; P3's hazard tracker is the safer bet.
- **The contract clauses Metal imposes are not in P1's docs** (rows 1, 3, 4,
  6, 9 and 12). The spec should state them once for every backend.

<!-- References -->

[nga]: https://github.com/sebbbi/NoGraphicsAPI/tree/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89
[repro]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/docs/repro-metal-render-timestamps.md

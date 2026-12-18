# P4a: KosmicKrisp, with the descriptor heaps emulated

Prototype P4a of the [RHI prototypes](../README.md). KosmicKrisp is Mesa's
Vulkan driver on Metal. It is conformant Vulkan 1.4, but it has neither
`VK_EXT_descriptor_heap` nor `VK_KHR_device_address_commands`, the two
extensions [P1's port](../p1-nga-port/) requires. P4a gives P1's Vulkan backend
a second binding model for such drivers. The texture and sampler heaps become
ranges of one descriptor-indexing set, the root pointer becomes a push
constant, and copies, index binds and indirect draws take P3's classic-command
path. P1's tests and benchmark and [P2's painter](../p2-painter/) then run
through it on an M4 Max, on KosmicKrisp and, for comparison, on MoltenVK.

**The question:** how far does Vulkan on Metal get the RHI, and at what cost?

## The answer in brief

- **All the way, unchanged at the API.** With the heaps emulated, all of
  P1's tests that do not need P5's heap-only D shaders pass on KosmicKrisp
  (Mesa 26.2.5), checked by readback, but for an intermittent timestamp
  failure of the driver (the committed run: 9 passed, 1 failed, 1 skipped;
  10 passed, 1 skipped in the runs without it). The 178 frames of P2's 13
  recordings come out pixel-identical to today's `ui-vulkan` canvas on the
  same driver, apart from text-lab's loupe, which the RHI cannot draw on any
  driver. `nga/api.d` did not change. The places where its contract bends are
  listed below (Where the API is not honoured).
- **The cost of the emulation itself is small, and none of it is per draw.**
  A draw still pushes one 8-byte value. It is `vkCmdPushConstants` instead of
  `vkCmdPushDataEXT`, and the global set is bound once per command buffer.
  Selecting a heap pushes 4 bytes. What the emulation costs is descriptor
  writes: each texture slot needs its own `VkImageView`. A write takes about
  560 ns on KosmicKrisp and 64 ns on MoltenVK, against 126 ns for the heap
  path on RADV. A descriptor copy takes 190 ns on KosmicKrisp, where the heap
  path does a 1 ns `memcpy`. All descriptor writes also go through one lock,
  because the whole device shares one set.
- **The cost of KosmicKrisp is per draw, and it is large.** One root per draw
  costs 160–330 ns to record on KosmicKrisp, plus 75 ns at submit, about
  400 ns in all. MoltenVK takes about 125 ns, and RADV with real descriptor
  heaps 57 ns (P1). KosmicKrisp's own profile says why. Every push dirties
  its 2.1 KB root table, which it copies into fresh command memory for the
  next draw. Its submit then makes every one of those 128 KB blocks resident.
  If the root does not change, a draw costs about 100 ns, mostly Metal's
  own encoding. **Batched, the gap closes.** One instanced draw costs
  0.7 ns per quad at N = 100 000, and 230 µs of GPU time against MoltenVK's
  0.5 ns and 192 µs. In P2's real frames the RHI's half costs 22–32 µs on
  KosmicKrisp and 1–5 µs on MoltenVK. KosmicKrisp has a fixed cost of about
  20 µs per command buffer; MoltenVK defers its work to submit.
- **KosmicKrisp has one correctness bug that matters here.** A timestamp
  written inside a render pass reads back as zero in 199 of 200 frames. The
  query pool's per-encoder remap table is never reset, and it matches a new
  render encoder at a recycled address. P1's render-continuation test fails
  about once in four runs because of it. A minimal reproducer is in
  `tests_heap_emulation_probe.d`. Every other result was right.
- **Validation is clean on KosmicKrisp and sees more than it does on RADV.**
  With synchronization validation and GPU-AV, the tests, the benchmark and
  the painter report only the layer's notices about its own settings. With no
  address commands the copies are classic commands, so syncval catches the
  missing barrier that P1 found invisible on RADV. GPU-AV reports an
  unwritten slot and an index past the set by binding and index. It cannot
  report an index past one heap into the next heap's slots.
- **MoltenVK runs it too, with caveats.** It reports `maxPerSetDescriptors`
  1212 and says the 139 264-descriptor set is unsupported. Honouring that
  shrinks the set until P1's 4000-slot sampler heap and P2's 4096-slot
  texture heap no longer fit. Past the limit (`NGA_EMULATION_IGNORE_LAYOUT_SUPPORT=1`)
  everything passes, and 8 of P2's frames differ by 1 of 255 in a few pixels.
  GPU-AV's instrumented shaders fail to compile through SPIRV-Cross, and
  timestamps can read `VK_NOT_READY` after their submission is observed
  complete.
- **Recommendation: a stopgap, not the macOS backend.** KosmicKrisp is
  correct enough to run the whole model today. It makes a good fallback and
  CI target for an Apple machine without Metal 4, and a way to keep one
  Vulkan backend testable on a Mac. As the macOS path it costs what native
  Metal 4 would avoid. That means 7× RADV's per-draw cost (driver work that
  could be fixed in Mesa), a view or sampler object per descriptor, a
  device-wide descriptor lock, the 64-heap address map of the classic
  commands, and two binding models to keep in sync in every shader. Native
  Metal 4 (P4) has argument buffers and GPU addresses as the model wants
  them. If P4 lands, KosmicKrisp should stay a test target, not ship.

## What was built

| Where                                                       | Lines | What                                                                                                                                                                                                                                                                                                                |
| ----------------------------------------------------------- | ----: | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `p1-nga-port/src/nga/vulkan/emulation.d`                    |   521 | The heap emulation: the global set, its layout, pool and the shared pipeline layout; slot ranges for heaps; reference-counted image views; the sampler cache; descriptor writes and overlapping copies; binding and pushes while recording                                                                          |
| `p1-nga-port/src/nga/vulkan/{backend,state,commands}.d`     |  +489 | `NGA_HEAP_EMULATION=1` selects the emulation per device. Device selection requires descriptor indexing and `shaderInt64` instead of the heap, untyped-pointer and mesh extensions. A missing address-command extension selects P3's classic commands. Portability enumeration for MoltenVK; the macOS loader lookup |
| `p1-nga-port/shaders/include-di/NoGraphicsAPI/shader.slang` |    74 | The shader header for the emulation, with `GPU_ROOT`, `gpu_texture` and `gpu_sampler` as before (The shader ABI, below)                                                                                                                                                                                             |
| `p1-nga-port/shaders/build-di.sh`, `spv-di/`                |    35 | P1's shaders built for the emulation, under the names `build.sh` gives them                                                                                                                                                                                                                                         |
| `p1-nga-port/dub.sdl`, `src/tests_common.d`                 |       | `-c unittest-di`: the same tests with `spv-di/`. A device whose binding model does not match the imported SPIR-V is skipped, never run                                                                                                                                                                              |
| `p1-nga-port/src/tests_heap_emulation_probe.d`              |   143 | Reproducers: GPU-AV against bad slots (three modes) and KosmicKrisp's timestamps inside a render pass                                                                                                                                                                                                               |
| `p1-nga-port/src/tests_descriptor_cost_probe.d`             |    73 | Descriptor write and copy cost, in either binding model                                                                                                                                                                                                                                                             |
| `p1-nga-port/src/bench.d`                                   |   +25 | A macOS clock, and `P4A_BENCH_SAME_ROOT=1`, which pushes the root once per frame to isolate what a root change costs                                                                                                                                                                                                |
| `p2-painter/dub.sdl`, `shaders/build-di.sh`, `spv-di/`      |       | `-c painter-di`, the painter on the emulation                                                                                                                                                                                                                                                                       |
| `p2-painter/src/painter.d`                                  |   +40 | `Painter.release`: everything destroyed before exit (Driver and tool issues, below)                                                                                                                                                                                                                                 |
| `run.sh`, `summarize.d`                                     |   195 | Build and run tests, benchmark, painter, timing and validation on `kk` or `mvk`; fold the benchmark rounds                                                                                                                                                                                                          |
| `repro/slang-static-root.slang`                             |       | A Slang code-generation bug hit on the way (Driver and tool issues)                                                                                                                                                                                                                                                 |
| `results/`                                                  |       | Every table below, raw                                                                                                                                                                                                                                                                                              |

### The binding model

| NGA concept                       | Descriptor heap (P1, RADV, lavapipe)                                                           | Heap emulation (P4a)                                                                                                        |
| --------------------------------- | ---------------------------------------------------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------- |
| Root pointer, per draw            | `vkCmdPushDataEXT`, 8 bytes; the shader's `ConstantBuffer` maps to the pushed address          | `vkCmdPushConstants`, 8 bytes at offset 0; the shader reads the root through a physical-storage-buffer pointer              |
| `TextureDescriptorHeap(capacity)` | A `cpuVisible` buffer with `VK_BUFFER_USAGE_DESCRIPTOR_HEAP_BIT_EXT`                           | `capacity` slots of the global set's image bindings, first fit                                                              |
| `SamplerDescriptorHeap(capacity)` | Likewise, for samplers                                                                         | `capacity` slots of its sampler binding                                                                                     |
| `writeTextureDescriptor`          | `vkWriteResourceDescriptorsEXT` from a `VkImageViewCreateInfo`, into a CPU shadow and the heap | `vkCreateImageView` from the same create info, then `vkUpdateDescriptorSets`; the slot owns the view                        |
| `writeSamplerDescriptor`          | `vkWriteSamplerDescriptorsEXT`                                                                 | A `VkSampler` per distinct `SamplerDesc`, cached for the device's lifetime                                                  |
| `copy*Descriptors` (may overlap)  | `memmove` in the shadow, `memcpy` to the heap                                                  | The views move in a shadow and gain references; the destination slots are rewritten (`VkCopyDescriptorSet` forbids overlap) |
| `set*DescriptorHeap`              | `vkCmdBindResourceHeapEXT` / `vkCmdBindSamplerHeapEXT`                                         | Push the heap's first slot (bytes 8–11 or 12–15); the set is bound once per command buffer                                  |
| PSO                               | `VK_PIPELINE_CREATE_2_DESCRIPTOR_HEAP_BIT_EXT`, no layout, a root mapping per stage            | One shared `VkPipelineLayout`: the set and a 16-byte push range                                                             |
| Copies, index binds, indirect     | `VK_KHR_device_address_commands`                                                               | The same where the extension exists, else P3's classic commands through the `BufferAddressMap`                              |

The set is three bindings, all update-after-bind, partially bound and
updatable while pending: samplers (binding 0, 8 192 slots by default),
sampled images (2) and storage images (3), 65 536 slots each. A texture slot
has the same index in bindings 2 and 3 and is live in the one its last write
chose. Separate bindings rather than `VK_EXT_mutable_descriptor_type` keep
MoltenVK, which lacks it, in reach. Both drivers' update-after-bind limits
allow far more slots: 1 048 576 on KosmicKrisp. `NGA_EMULATED_TEXTURE_SLOTS`
and `NGA_EMULATED_SAMPLER_SLOTS` change the sizes.

**Why a push constant and a storage-buffer pointer for the root.** Without
`VK_EXT_descriptor_heap` no mechanism maps a pushed address to a uniform
buffer. The alternatives were worse. A uniform buffer reached through
`VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER_DYNAMIC` needs one set per GPU heap, a
`vkCmdBindDescriptorSets` per draw and a fixed root size. Pushing the whole
root inline would tie the root size to `maxPushConstantsSize` (256 bytes on
KosmicKrisp) and change the API's root-in-memory model. The pointer keeps
both the API and the draw's single 8-byte push. What it loses is the
constant-buffer path: the root is ordinary device memory to the compiler,
which may not assume that the shader's own stores leave it unchanged, so it
reloads root fields after a store.

### The shader ABI

The shaders are unchanged. `build-di.sh` compiles them with
`-I include-di` ahead of `include`, without `-capability spvDescriptorHeapEXT`,
and with `-bindless-space-index 0`. The header differs from the original's
Vulkan branch in four places:

| Header                    | Original (`include/`)                                                     | Emulation (`include-di/`)                                                                                                                                            |
| ------------------------- | ------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `GPU_ROOT(type, name)`    | `[[vk::binding(0, 0)]] ConstantBuffer<type> name`                         | `static Ptr<type> name = (type*)gpu_push.root`, with `[[vk::push_constant]] ConstantBuffer<GpuPushData> gpu_push`                                                    |
| `gpu_texture<T>(i)`       | `getDescriptorFromHandle(DescriptorHandle<T>(uint2(i, 0)))`, a heap index | The same with `NonUniformResourceIndex(gpu_push.texture_base + i)`                                                                                                   |
| `gpu_sampler(i)`          | Likewise                                                                  | The same with `NonUniformResourceIndex(gpu_push.sampler_base + i)`                                                                                                   |
| `getDescriptorFromHandle` | Slang's, lowered to `OpUntypedVariableKHR` heap accesses                  | Overridden: `defaultGetDescriptorFromHandle(h, BindlessDescriptorOptions.None)`, Slang's global arrays `__slang_resource_heap` at set 0, bindings 0, 2 and 3 by kind |

The SPIR-V loses `SPV_KHR_untyped_pointers` and the descriptor-heap
instructions. It gains `Int64` and `RuntimeDescriptorArray`, and in every
module that indexes a heap `ShaderNonUniform` and
`SampledImageArrayNonUniformIndexing` (`StorageImageArrayNonUniformIndexing`
for storage images): each index is marked non-uniform, because lanes may
index different slots, as the heap path allows (What was surprising). The root is no
longer a `Uniform` block at set 0 binding 0. It is a `PhysicalStorageBuffer`
pointer converted from the push constant, and Slang loads each field where it
is used, as it does from the uniform buffer. `GPU_ROOT`'s alignment argument
is ignored. `spirv-val` passes every module for Vulkan 1.3.

## Where the API is not honoured

`nga/api.d` is unchanged. Under the emulation these parts of its contract
bend:

1. **Heap capacity is a device-wide budget.** All texture heaps together hold
   at most the set's texture slots, and all sampler heaps the set's sampler
   slots. `create*DescriptorHeap` returns null with a diagnostic once a heap
   does not fit, where the heap model fails only when memory runs out.
   MoltenVK's 1212-descriptor limit makes this real there (below).
2. **Writes take a lock.** `vkUpdateDescriptorSets` needs its set externally
   synchronized, and there is one set, so writes to different heaps from
   different threads serialize. The heap model's writes to different heaps
   are independent.
3. **A failed write is silent to the caller.** A texture write creates a
   `VkImageView` and a sampler write may create a `VkSampler`. Either can fail
   for lack of memory, or past `maxSamplerAllocationCount` (4 000 distinct
   descriptions on KosmicKrisp). `write*Descriptor` returns nothing, so the
   failure reaches only the error callback, and the slot keeps its old
   contents.
4. **Heaps are not isolated.** An index past a heap's capacity reads the
   neighbouring heap's slots, silently, even under GPU-AV. On the heap path it
   reads the heap's reserved range or beyond. Either is undefined, but this
   one looks like valid data.
5. **The classic commands cap the GPU heaps at 64.** Without address
   commands, every copy, index bind and indirect draw resolves its address
   through P3's `BufferAddressMap`, which holds 64 heaps and asserts past
   them. The API states no such limit.
6. **Smaller things.** `Access.descriptorRead` and `Stage.task`/`Stage.mesh`
   have no meaning and are dropped from barriers. `DeviceCaps.maxPushDataSize`
   reports `maxPushConstantsSize`, and `indirectMeshDraw` is false.
   `GPU_ROOT`'s alignment is a no-op. P5's D shaders have no emulation
   variant, so `nga.rootData.dShader` is skipped.

**The two limits named in the plan do not bite.** The model allocates
heaps, not resources. P1's benchmark holds 5 `vkAllocateMemory` allocations
and P2's painter 6, against `maxMemoryAllocationCount` 4 096. Image views and
samplers are not allocations. The push range is 16 of KosmicKrisp's 256
bytes. Only an RHI that pushed root data inline, instead of a pointer, would
feel the 256.

## What is out of scope

- **Linux, at first.** The emulation runs on any Vulkan 1.4 driver with
  descriptor indexing, but it was measured only on the Mac. On Linux, P1's
  heap path was rerun to check that nothing changed there: 11 of 11 pass on
  lavapipe. The heap path's descriptor costs on RADV and lavapipe are the
  comparison for the emulation's. Its tests and P2's painter were run on
  Linux later, after the fix described under "Indices that differ per lane".
- **Presentation, mesh shading and P3's hazard corpus.** These are P6 and
  P1's exclusions. KosmicKrisp has no mesh shading.
- **Native Metal 4.** That is P4, on another branch. These numbers are for
  comparison with it.

## How to run

On the Mac, inside the repository's dev shell, from this directory:

```bash
../p1-nga-port/shaders/build-di.sh && ../p2-painter/shaders/build-di.sh   # spv-di/ (committed)
./run.sh kk test                  # P1: -c unittest-di, then -c unittest (which must skip)
./run.sh kk bench 5               # P1's benchmark on spv-di, 5 process rounds of 15 runs
P2_BLOB_PATH=DIR ./run.sh kk paint            # P2: canvas references, then the painter, compared
P2_BLOB_PATH=DIR ./run.sh kk time 15 5        # P2 timing
./run.sh kk validate              # all of it under the Khronos layer, syncval and GPU-AV
dub run --single summarize.d -- results/bench-kk.txt results/bench-mvk.txt
(cd ../p2-painter && dub run --single summarize.d -- ../p4a-kosmickrisp/results/time-kk)
```

`mvk` instead of `kk` selects MoltenVK. Add
`NGA_EMULATION_IGNORE_LAYOUT_SUPPORT=1` to give it the full set. The
probes run as `./build/p1-nga-port-test-unittest-di -t 1 -i probe.timestamps`
(`probe.gpuav`, `probe.syncval`, `probe.cost`), the GPU-AV ones under
`VK_INSTANCE_LAYERS=VK_LAYER_KHRONOS_validation VK_KHRONOS_VALIDATION_GPUAV_ENABLE=1`.

P2's recordings name their font files by length and hash. The macOS build
of `sparkles-fonts` differs from the Linux build in 36 of its 376 files, so
the recordings' fonts are not found on the Mac. `P2_BLOB_PATH` names a
directory holding the Linux build's copies of those 36 files (128 MB).

## Results

Apple M4 Max (14 cores), macOS 27.2, KosmicKrisp from Mesa 26.2.5 (Vulkan
1.4.354, conformant 1.4.3.2), MoltenVK 1.4.2 (the dev shell's), Vulkan loader
and layer 1.4.363, LDC 1.43.0, Slang 2026.20, December 14, 2026. The load
average was about 2. The P4 agent shares the machine.

### Tests

| Configuration                    | KosmicKrisp                                | MoltenVK                                                                          |
| -------------------------------- | ------------------------------------------ | --------------------------------------------------------------------------------- |
| `-c unittest-di` (emulation)     | 9 passed, 1 failed, 1 skipped (`dShader`)¹ | 9 passed, 1 failed, 1 skipped: `shaderAbi`'s 4000-slot sampler heap does not fit² |
| the same, full set (ignore 1212) | —                                          | 10 passed, 1 skipped                                                              |
| `-c unittest` (heap SPIR-V)      | every GPU test skips: missing extensions   | every GPU test skips                                                              |
| Linux, `-c unittest`, lavapipe   | 11 passed: the heap path is unchanged      |                                                                                   |

On Linux (Mesa 26.2.5), after the fix described under "Indices that differ
per lane", `-c unittest-di` passes 15 and skips 1 (`dShader`) on lavapipe and
on RADV under the Khronos layer with synchronization validation and GPU-AV,
which report only settings notices (`results/test-di-lvp.txt`,
`results/test-di-radv.txt`); P1's suite had grown to 16 tests by then. P2's
`painter-di` draws every recording with the same verdicts as the heap path's
painter on both drivers (`results/paint-di-*.txt`). The KosmicKrisp and
MoltenVK runs above predate the fix.

¹ The failure is `nga.renderContinuation`, which fails 10 of 40 runs on
KosmicKrisp, on timestamps read back as zero (`results/probe-timestamps.txt`);
the other 30 runs pass 10. It never fails on MoltenVK (0 of 40).
² The 1212-descriptor set MoltenVK supports.

### Benchmark: CPU per draw (`results/bench-*.txt`)

P1's scenario, unchanged: N quads of 8×8 px into a 1024×1024 target, each
`draw(root, 6)` with its own 48-byte root written while recording, then the
same N as one instanced draw. A readback checks every quad's colour.
`-b bench-exe` (assertions live); the median of 5 process rounds of the
median of 15 runs. `-b bench-exe-unchecked` is within 2 % of it
(`summarize.d`'s full table).

| Driver                     | N       | record ns/draw | submit µs | CPU ns/draw, record + submit | GPU µs |
| -------------------------- | ------- | -------------: | --------: | ---------------------------: | -----: |
| KosmicKrisp                | 1 000   |          156.5 |       4.6 |                          161 |    305 |
| KosmicKrisp                | 10 000  |          288.8 |       449 |                          334 |    653 |
| KosmicKrisp                | 100 000 |          328.5 |     7 533 |                          404 |  8 543 |
| MoltenVK                   | 1 000   |           17.4 |       123 |                          140 |    151 |
| MoltenVK                   | 10 000  |           17.8 |     1 001 |                          118 |    644 |
| MoltenVK                   | 100 000 |           18.5 |    10 692 |                          125 |  5 162 |
| RADV, descriptor heap (P1) | 100 000 |           56.6 |      23.5 |                           57 |  1 871 |

GPU time on KosmicKrisp spreads from 7.1 to 9.9 ms between rounds at
N = 100 000. Its timestamps tick at 41.7 ns.

**Where KosmicKrisp's time goes** (`results/profile-kk-per-draw.txt`, from
`sample`). Of the samples in `vkCmdDraw`, 59 % are in
`kk_upload_descriptor_root`. That function copies the whole
`kk_root_descriptor_table` into freshly allocated command memory: vertex
state, 256 push bytes, 32 set addresses and 64 dynamic buffers, about 2.1 KB.
It runs on every draw whose root is dirty, and every push dirties it
(`kk_cmd_buffer.c`, Mesa 26.2.5). Then 128 KB command blocks run out every
~60 draws, and `kk_alloc_bo` creates a new Metal buffer. Submit makes all of
them resident (`kk_device_make_resources_resident`). That is why the
per-draw cost grows with N and why submit takes 7.5 ms. Metal's own
`drawPrimitives` encoding is 32 %. `vkCmdPushConstants` itself is 2 %.

**What a root change costs** (`results/bench-same-root.txt`). With the root
pushed once per frame (`P4A_BENCH_SAME_ROOT=1`), a draw records in 100 ns on
KosmicKrisp and submit drops to 8 µs. On MoltenVK it records in 7 ns, plus
66 ns at submit. So a per-draw root costs KosmicKrisp about 300 ns and
MoltenVK about 50 ns. RADV re-emits its push data on every draw too (P1),
and its whole draw costs 57 ns. KosmicKrisp could cut its cost by copying
only the range a push changed.

### Benchmark: instanced, one draw of N quads

| Driver      | N       | record ns/quad | submit µs | GPU µs |
| ----------- | ------- | -------------: | --------: | -----: |
| KosmicKrisp | 1 000   |           21.3 |       4.9 |   69.2 |
| KosmicKrisp | 10 000  |            2.6 |       3.6 |   86.3 |
| KosmicKrisp | 100 000 |            0.7 |       3.1 |  230.3 |
| MoltenVK    | 1 000   |            1.3 |      28.3 |   41.1 |
| MoltenVK    | 10 000  |            0.7 |      25.7 |   47.3 |
| MoltenVK    | 100 000 |            0.5 |      23.0 |  192.2 |
| RADV (P1)   | 100 000 |            1.2 |           |  104.5 |

At N = 1 000 KosmicKrisp spends about 20 µs per command buffer whatever it
records, and MoltenVK spends the same at submit. Per quad, both are the cost
of writing 32 bytes, as on RADV.

### Descriptor writes (`results/descriptor-cost.txt`)

ns per slot, medians of 9 passes over 4 096 texture slots and 256 sampler
slots (`probe.cost`, `-b bench`). The Linux machine is a Ryzen 9 7940HX, so
compare the models, not the CPUs.

| Driver, model                  | sampled-texture write | storage-texture write | texture copy | sampler write |
| ------------------------------ | --------------------: | --------------------: | -----------: | ------------: |
| KosmicKrisp, emulation         |                   560 |                   720 |          195 |            12 |
| MoltenVK, emulation            |                    64 |                    88 |           48 |            20 |
| RADV, descriptor heap (P1)     |                   126 |                   126 |            1 |            57 |
| lavapipe, descriptor heap (P1) |                   163 |                   165 |            2 |            57 |

A texture write in the emulation is a `vkCreateImageView`, a
`vkUpdateDescriptorSets` and a `vkDestroyImageView` for the view it
replaces. KosmicKrisp makes a Metal texture view each time. A copy is a
rewrite, not a `memcpy`. A sampler write that hits the cache is one
`vkUpdateDescriptorSets`, cheaper than encoding the descriptor.

### P2's frames (`results/paint-*.txt`, `results/time-*.txt`)

Each recording is replayed through today's `ui-vulkan` canvas on the same
driver, which gives the reference. Then the painter draws it on the
emulation.

| Driver      | Frames | Identical                              | Different                                                                                |
| ----------- | -----: | -------------------------------------- | ---------------------------------------------------------------------------------------- |
| KosmicKrisp |    178 | 174, the synthetic sRGB frame included | text-lab's 4, its loupe (78.76 % exact, as on RADV and lavapipe)                         |
| MoltenVK³   |    178 | 166                                    | text-lab's 4; text-demos-bubbles' and -editorial's 8, by 1 of 255 in a handful of pixels |

³ With the full set. Without it, the painter's 4096-slot texture heap does
not fit and it stops at its first frame.

The canvas and the painter, medians of 15 draws per frame, the median of 5
rounds, last frame of each recording (`summarize.d` in `../p2-painter`):

| Recording            | Quads | Runs | canvas endFrame µs, KK / MVK | RHI record µs, KK / MVK | canvas GPU µs, KK / MVK | RHI GPU µs, KK / MVK |
| -------------------- | ----: | ---: | ---------------------------: | ----------------------: | ----------------------: | -------------------: |
| gallery-primitives   |   635 |   34 |                   16.1 / 3.0 |              27.3 / 2.4 |                 90 / 52 |             102 / 77 |
| gallery-table        | 1 096 |   17 |                   14.7 / 2.7 |              25.8 / 2.2 |                 90 / 55 |             103 / 93 |
| terminal             |   919 |   43 |                   17.9 / 3.5 |              28.0 / 2.9 |                 84 / 59 |             94 / 173 |
| text-demos-bubbles   | 2 200 |   52 |                   20.2 / 5.4 |              31.6 / 4.7 |               240 / 198 |            259 / 204 |
| text-demos-editorial | 1 487 |   23 |                   15.9 / 4.2 |              26.2 / 2.9 |               291 / 239 |            286 / 250 |
| source-view          |   123 |    6 |                   11.5 / 1.2 |              21.5 / 1.1 |                 95 / 77 |             108 / 87 |
| synthetic            |    37 |    7 |                   14.0 / 2.0 |              21.7 / 0.9 |                110 / 96 |             148 / 68 |

On KosmicKrisp the RHI records each frame in 22–32 µs and the canvas's
`endFrame` takes 11–23 µs. Both sit on its 20 µs per-command-buffer floor.
MoltenVK records anything in 1–5 µs and does its work at submit. GPU times
on the M4 Max are noisy at these sizes, often 2× between frames of one
recording. On KosmicKrisp the RHI's GPU time is 8–34 % above the canvas's
in 11 of 13 recordings and below it in the other two. The canvas itself
takes 15–75 % more GPU time on KosmicKrisp than on MoltenVK.

### Validation (`results/validation-*.txt`, `results/probe-*.txt`)

`./run.sh <driver> validate`: the tests, the benchmark at N = 1 000 and all
13 recordings through the painter, under `VK_LAYER_KHRONOS_validation`
1.4.363 with synchronization validation and GPU-AV.

| Driver      | Result                                                                                                                                                                                                                                  |
| ----------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| KosmicKrisp | Notices only (`VALIDATION-SETTINGS`, `WARNING-Setting-Limit-Adjusted`); 10 tests pass; every painter frame as without the layer                                                                                                         |
| MoltenVK    | `VUID-vkCreateDescriptorSetLayout-support-09582` per device (the 1212 limit, ignored on purpose). GPU-AV's instrumented compute shaders fail in SPIRV-Cross (`reinterpret_cast from 'uint' to 'ulong'`), so GPU-AV checks nothing there |

The probes, on KosmicKrisp:

- **Synchronization validation sees the copies again.** P1's syncval probe
  copies a render target to memory with no barrier. Here both modes report
  `SYNC-HAZARD-READ-AFTER-WRITE`, because without address commands
  `copyTextureToMemory` is the classic `vkCmdCopyImageToBuffer2`. On RADV,
  P1 found the address-command form invisible.
- **GPU-AV checks descriptor indexing.** Four written slots report nothing.
  Four unwritten slots inside the heap report `VUID-vkCmdDispatch-None-08114`
  ("never been updated"), and an index past the set reports
  `VUID-vkCmdDispatch-None-10068` with the index and the array's length. An
  index past the heap into another heap's written slots reports nothing:
  the layer sees one set, not heaps.

## Driver and tool issues

| Issue                                                                                                                                                                                                                                   | Where                                  | Reproducer                               | Effect here                                              |
| --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | -------------------------------------- | ---------------------------------------- | -------------------------------------------------------- |
| Timestamps inside a render pass read back zero (199 of 200). `pool->ts.stage_map` (`kk_query_pool.c`) is never reset, and a new render encoder at a recycled address matches a stale entry, so the query is remapped and never resolved | KosmicKrisp, Mesa 26.2.5               | `probe.timestamps.insideRenderPass`      | `nga.renderContinuation` fails 1 run in 4                |
| Every root push copies the 2.1 KB root table into new command memory at the next draw; the blocks are made resident at submit                                                                                                           | KosmicKrisp, Mesa 26.2.5 (performance) | `P4A_BENCH_SAME_ROOT=1 ./build/p1-bench` | ~300 ns per draw, 7.5 ms of submit at 100 000 draws      |
| `vkGetQueryPoolResults` returns `VK_NOT_READY` after the submission's timeline signal has been waited on                                                                                                                                | MoltenVK 1.4.2                         | P1's benchmark                           | `readTimestamps` retries with `VK_QUERY_RESULT_WAIT_BIT` |
| `maxPerSetDescriptors` 1212, and `vkGetDescriptorSetLayoutSupport` refuses larger sets that work                                                                                                                                        | MoltenVK 1.4.2                         | `-c unittest-di`                         | Heaps capped; `NGA_EMULATION_IGNORE_LAYOUT_SUPPORT=1`    |
| GPU-AV's instrumentation does not survive SPIRV-Cross to MSL                                                                                                                                                                            | MoltenVK 1.4.2 with layer 1.4.363      | `./run.sh mvk validate`                  | No GPU-AV on MoltenVK                                    |
| `static const T root = *(T*)address;` emits an `OpAccessChain` into the C-layout array wrapper without its member index (invalid SPIR-V); `static const Ptr<T>` is rejected as not constant                                             | Slang 2026.20                          | `repro/slang-static-root.slang`          | The header uses `static Ptr<T>`                          |
| A process that exits with its device alive aborts in the Khronos layer ("The VkDevice dispatch handle was not found") on macOS                                                                                                          | layer 1.4.363 on macOS                 | P2's painter before `release`            | `Painter.release` destroys everything                    |
| `sparkles-fonts` is not reproducible across platforms: 36 of 376 files differ between the Linux and macOS builds                                                                                                                        | this repository's flake                | `sha256sum` of both outputs              | P2's recordings need `P2_BLOB_PATH` on the Mac           |

## What was surprising

- **Indices that differ per lane.** On Linux (Mesa 26.2.5, `-c unittest-di`),
  `nga.shaderAbi.rootLayoutPointersDescriptorSlots` and
  `nga.shaderAbi.concurrentDisjointSlots` failed on lavapipe and on RADV
  alike: every lane sampled lane 0's texture with lane 0's sampler. The
  shader indexes the heaps with `base + lane`, which the heap path allows.
  A descriptor array does not: an index that differs within one invocation
  group must carry `NonUniform`, or the driver may use one lane's index for
  all, which both Mesa drivers do. KosmicKrisp and MoltenVK happened to
  honour each lane. The emulation's shader header
  (`../p1-nga-port/shaders/include-di/NoGraphicsAPI/shader.slang`) now marks
  every texture and sampler index non-uniform, which keeps the heap path's
  rule for every shader, and the backend requires the two non-uniform
  indexing features. Both tests then pass on both drivers. The failure dated
  from P4a's own commit; the earlier suspicion of a lavapipe sampler limit
  was wrong.

- **The heap model emulates cheaply; the driver is the cost.** The emulation
  adds nothing per draw except swapping one 8-byte push for another. Every
  per-draw nanosecond above MoltenVK's comes from how KosmicKrisp handles
  that push. The NGA model sends one root per draw, the case this driver is
  worst at.
- **KosmicKrisp encodes Metal while recording; MoltenVK at submit.** The
  same work shows up in different columns: KosmicKrisp's `endCommands`
  versus MoltenVK's `submit`. Compare record and submit together, never
  recording alone.
- **Losing address commands helps validation.** The classic-command path
  that P3 built as a validation twin is the only path here, and with it
  syncval sees every copy. On Apple hardware the gap P1 found is closed, by
  accident.
- **Two binding models, one shader source.** Slang lowers the same
  `DescriptorHandle` either to heap accesses or to a global array, and an
  overridable `getDescriptorFromHandle` picks the bindings. The one hard
  part was the root, which had to become a pointer, and the first way of
  writing that hit a Slang bug.

## Open problems

- **The fix for divergent indices never ran on the Mac.** The emulation
  now requires `shaderSampledImageArrayNonUniformIndexing` and
  `shaderStorageImageArrayNonUniformIndexing`, and the rebuilt `spv-di`
  shaders use them (see "Indices that differ per lane"). KosmicKrisp and
  MoltenVK must still be shown to offer both and to pass with them.
- **The GPU-AV probes run in the default suite.** `probe.gpuav.unwrittenSlots`
  and `probe.gpuav.pastTheSet` make deliberate faults for GPU-AV to report and
  fail without it; they should skip unless the layer is loaded.
- **Backend selection.** Since the merge with P4, the Metal configurations set
  `version (NgaMetal)` on macOS and the `-di` configurations (`unittest-di`,
  `library-di`, P2's `painter-di`) build the Vulkan backend there instead.

- **Measure against native Metal 4 (P4).** Its per-draw and per-frame costs,
  and whether its argument tables keep a per-draw root cheap, decide how much
  of KosmicKrisp's 400 ns is driver and how much is Metal.
- **KosmicKrisp's root upload** is worth an upstream issue: copy only the
  dirty range, or bind push constants through Metal's own argument path. The
  timestamp bug also needs an issue, with the probe as its reproducer. The
  minimal fix resets `stage_map` per command buffer, or keys it on more than
  the encoder's address. Neither is filed.
- **An RHI that avoids the per-draw root on such drivers.** One way is a root
  index in `firstInstance` into a root array. It would make KosmicKrisp's
  per-draw path its 100 ns encoding floor, and it is an API change.
- **The 64-heap address map** should grow or become a tree before the RHI
  runs real applications on a driver without address commands.
- **MoltenVK's set limit.** Either trust `NGA_EMULATION_IGNORE_LAYOUT_SUPPORT`
  (it works) or split the global set by binding. Nothing beyond the P1 tests
  and P2 was tried on MoltenVK.
- **GPU time on the M4 Max** needs longer runs, or GPU counters, before any
  per-frame GPU difference here means anything.

# sparkles:rhi-oracle

Test-only: a minimal painter on [`sparkles:rhi`](../../docs/libs/rhi/index.md)
checked against the
[reference canvas](../../docs/glossary.md#reference-canvas) of
`sparkles:ui-vulkan` on the same GPU, as
[RHB15](../../docs/specs/rhi/backends.md) asks.

```bash
dub test :rhi-oracle
```

Thirteen recordings, 178 frames, are drawn by both on RADV and on lavapipe of the
pinned Mesa (`$SPARKLES_RHI_MESA`), and compared texel by texel. On the RX 9070 XT
and on lavapipe no texel may differ; on another driver a channel may, by 1, in at
most 8 pixels of a frame. Each test prints its worst frame. The layers run with
synchronization validation and must say nothing. A driver that is missing skips
its test, but for one that `$SPARKLES_RHI_REQUIRE` names (`lavapipe`, as CI's
shell does, or `discrete`): its test fails.

- `painter.d` uses the library's public API alone: records read by address, one
  instanced draw for each of the canvas's runs, atlas pages and images by slot,
  and the loupe of `text-lab` by a blit. It waits for every frame.
- `canvas.d` replays a recording through the canvas and gives each frame's
  records beside its texels.
- `recordings/` holds the recordings of
  [the prototype P2](../../docs/research/rhi/experiments/p2-painter/README.md)
  and `sha256.txt`, which pins them and, for each driver by its full name, what
  the canvas draws of them. That checks the reference, which a change of the canvas
  or of a driver could move together with the painter. The name holds LLVM's
  version, so a new Mesa is an unknown driver: its frames are compared all the same,
  but the test fails at its end where `$SPARKLES_RHI_REQUIRE` names the driver.

After a change of the canvas or of the pinned Mesa, write the hashes anew on a
host with both drivers, and look at the frames that changed:

```bash
SPARKLES_RHI_WRITE_REFERENCES=1 dub test :rhi-oracle
```

The painter's shaders are `libs/rhi/test/shaders/painter.slang`, compiled, hashed
and audited with the other tests' shaders of `sparkles:rhi`.

## What a draw costs

`tools/draw-bench.d` is the benchmark of
[the prototype P1](../../docs/research/rhi/experiments/p1-nga-port/README.md) on
`sparkles:rhi`, printed in the same columns: N draws with a root each, then one
draw of N instances.

```bash
ci run libs/rhi-oracle/tools/draw-bench.d -b bench -- "RX 9070"
```

Take several runs. RADV's `vkCmdDraw` takes four times as long, in a whole run,
where the program's stack lies at a few of its 256 positions within a page: one
of them for this benchmark, and one for the prototype's. A larger frame on the
stack of whoever calls it makes them more.

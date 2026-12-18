# P1 baseline: a quad on today's `ui-vulkan` canvas

The second of [P1](../p1-nga-port/)'s two baselines (see the
[plan](../README.md)): what one quad costs the CPU on the canvas sparkles ships
today, in the scenario P1's RHI benchmark draws.

One frame is N solid 8×8-pixel quads, each a different colour, tiled over a
1024×1024 `rgba8` target through `VulkanCanvas.fillPx`. "Record" is the CPU
time from `beginFrame` to `endFrame`: the canvas's whole recording, its instance
staging included. "submit+wait" is ending the command buffer, submitting it
and waiting for its fence. Two warm-up frames, then the median of nine. The
device is opened without the validation layer, which would dominate the time.
The canvas batches the quads into instanced runs, so N quads are not N draws.

| Driver (Mesa 26.2.5) | N       | record (ns/quad) | record (ms) | submit+wait (ms) |
| -------------------- | ------- | ---------------: | ----------: | ---------------: |
| RADV, RX 9070 XT     | 1 000   |             36.1 |       0.036 |            0.149 |
| RADV, RX 9070 XT     | 10 000  |             27.3 |       0.273 |            0.178 |
| RADV, RX 9070 XT     | 100 000 |             27.8 |       2.782 |            0.361 |
| lavapipe             | 1 000   |             47.1 |       0.047 |            0.660 |
| lavapipe             | 10 000  |             34.2 |       0.342 |            4.265 |
| lavapipe             | 100 000 |             33.7 |       3.373 |           47.030 |

The raw output is in `results/`. The comparison with the RHI is in
[P1's README](../p1-nga-port/README.md#against-todays-canvas-instanced).

```bash
./run.sh radv   # or lvp; builds with -b bench-exe (LDC) and runs
```

The program reads `libs/ui-vulkan` and changes nothing in it.

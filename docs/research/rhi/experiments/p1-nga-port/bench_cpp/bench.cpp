// P1 per-draw CPU benchmark against the C++ original (sebbbi/NoGraphicsAPI @ ffd9f2ab).
// src/bench.d is the same program against the D port; keep the two in step.
//
// One render pass into a 1024x1024 rgba8 texture; N small quads, each drawn with
// draw(commands, root, 6): six float2 corners vertex-pulled from a GPU heap through
// the root pointer, the colour from the root. Every draw has its own 48-byte root,
// bump-allocated from a cpu_visible heap and written by the CPU while recording.
// The PSO is bound once. Measured per run: CPU time from begin_commands to
// end_commands (root writes included), CPU time of submit, and GPU time between
// two timestamps around the render pass.
#include <NoGraphicsAPI/NoGraphicsAPI.hpp>
#include "../shaders/bench_quad_shared.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

using namespace gpu;

namespace
{

constexpr uint32 target_size = 1024;
constexpr uint32 grid = 128; // 128 x 128 cells of 8 x 8 pixels
constexpr uint32 warmup_runs = 3;
constexpr uint32 measured_runs = 15;
constexpr uint32 max_draws = 100000;

uint64 now_ns() noexcept
{
    timespec ts;
#if defined(__APPLE__)
    // P4: CLOCK_MONOTONIC ticks in microseconds on macOS; CLOCK_UPTIME_RAW is
    // mach_absolute_time (41.7 ns ticks). src/bench.d uses the same clock.
    clock_gettime(CLOCK_UPTIME_RAW, &ts);
#else
    clock_gettime(CLOCK_MONOTONIC, &ts);
#endif
    return uint64(ts.tv_sec) * 1000000000ull + uint64(ts.tv_nsec);
}

Span<byte> load(const char* path) noexcept
{
    FILE* file = fopen(path, "rb");
    if (!file) { fprintf(stderr, "cannot open %s\n", path); exit(1); }
    fseek(file, 0, SEEK_END);
    const long size = ftell(file);
    rewind(file);
    byte* data = static_cast<byte*>(malloc(size_t(size)));
    if (fread(data, 1, size_t(size), file) != size_t(size)) exit(1);
    fclose(file);
    return {data, uint64(size)};
}

int compare(const void* a, const void* b) noexcept
{
    const uint64 x = *static_cast<const uint64*>(a), y = *static_cast<const uint64*>(b);
    return x < y ? -1 : x > y;
}

uint64 median(uint64* values, uint32 count) noexcept
{
    qsort(values, count, sizeof(uint64), compare);
    return values[count / 2];
}

} // namespace

int main(int argc, char** argv)
{
    #if defined(__APPLE__)
    // P4: the Metal backend takes metallibs built from the same Slang sources.
    const char* shader_dir = argc > 1 ? argv[1] : "shaders/metallib";
    const char* shader_extension = "metallib";
#else
    const char* shader_dir = argc > 1 ? argv[1] : "shaders/spv";
    const char* shader_extension = "spv";
#endif
    const DeviceInit init = create_device();
    if (init.error != Error::none) { fprintf(stderr, "create_device failed (%u)\n", uint32(init.error)); return 77; }
    Device* device = init.device;
    const DeviceCaps& caps = get_device_caps(device);

    char path[512];
    snprintf(path, sizeof(path), "%s/bench_quad.vert.%s", shader_dir, shader_extension);
    const Span<byte> vertex = load(path);
    snprintf(path, sizeof(path), "%s/bench_quad.frag.%s", shader_dir, shader_extension);
    const Span<byte> fragment = load(path);
    PSO* pso = create_graphics_pso(device, {
        .vertex = {.code = {vertex.data, vertex.size}, .entry_point = "vertexMain"},
        .fragment = {.code = {fragment.data, fragment.size}, .entry_point = "fragmentMain"},
        .color_targets = {{.format = Format::rgba8_unorm}},
    });
    free(vertex.data);
    free(fragment.data);
    if (!pso) return 1;

    const TextureDesc target_desc{.extent = {.x = target_size, .y = target_size, .z = 1},
        .format = Format::rgba8_unorm, .usage = TextureUsage::color_attachment | TextureUsage::transfer_source};
    const TextureHeap texture_heap = create_texture_heap(device, get_texture_size_align(device, target_desc).size);
    Texture* target = create_texture(device, target_desc, texture_heap, 0);
    RenderView* view = create_render_view(target);

    const GpuHeap vertices = create_gpu_heap(device, 6 * sizeof(float2));
    const float2 corners[6]{{0, 0}, {1, 0}, {0, 1}, {0, 1}, {1, 0}, {1, 1}};
    memcpy(vertices.range.cpu, corners, sizeof(corners));
    const GpuHeap roots = create_gpu_heap(device, uint64(max_draws) * sizeof(BenchQuadRoot));

    CommandPool* pool = create_command_pool(device);
    TimelinePoint timeline{.semaphore = create_timeline_semaphore(device)};
    CommandBuffer* commands = begin_commands(pool);
    initialize_texture(commands, target);
    end_commands(commands);
    ++timeline.value;
    submit(device, {.commands = {commands}, .completion = timeline});
    wait_timeline(timeline);

    printf("# NoGraphicsAPI C++ original, device: %s\n", caps.device_name);
    printf("# draws  record_ns_per_draw(median)  record_us(median,min)  submit_us(median)  gpu_us(median)  runs\n");
    const uint32 draw_counts[]{1000, 10000, 100000};
    // Optional second argument: the largest N to run (validation runs use 1000).
    const uint32 max_n = argc > 2 ? uint32(atoi(argv[2])) : max_draws;
    for (const uint32 draws : draw_counts)
    {
        if (draws > max_n) break;
        uint64 record[measured_runs], submit_time[measured_runs], gpu[measured_runs];
        for (uint32 run = 0; run < warmup_runs + measured_runs; ++run)
        {
            reset_command_pool(pool);
            uint64 stamps[2]{};
            uint64 offset = 0; // bump allocator over the root heap, 16-byte aligned
            const uint64 t0 = now_ns();
            commands = begin_commands(pool);
            write_timestamp(commands, &stamps[0]);
            const ColorAttachment color{.render_view = view, .load = LoadOp::clear, .clear = {.x = 0, .y = 0, .z = 0, .w = 1}};
            begin_render_pass(commands, {.colors = {&color, 1}});
            bind_pso(commands, pso);
            for (uint32 i = 0; i < draws; ++i)
            {
                BenchQuadRoot* cpu = reinterpret_cast<BenchQuadRoot*>(roots.range.cpu + offset);
                const BenchQuadRoot* gpu_root = reinterpret_cast<const BenchQuadRoot*>(roots.range.gpu + offset);
                offset += (sizeof(BenchQuadRoot) + 15) & ~uint64(15);
                const uint32 cell = i % (grid * grid);
                *cpu = {
                    .vertices = reinterpret_cast<float2*>(vertices.range.gpu),
                    .offset = {.x = float(cell % grid) * (2.0f / grid) - 1.0f, .y = float(cell / grid) * (2.0f / grid) - 1.0f},
                    .color = {.x = float(i & 255) / 255.0f, .y = float((i >> 8) & 255) / 255.0f, .z = 0.5f, .w = 1.0f},
                    .scale = {.x = 1.5f / grid, .y = 1.5f / grid},
                };
                draw(commands, gpu_root, 6);
            }
            end_render_pass(commands);
            write_timestamp(commands, &stamps[1]);
            end_commands(commands);
            const uint64 t1 = now_ns();
            ++timeline.value;
            submit(device, {.commands = {commands}, .completion = timeline});
            const uint64 t2 = now_ns();
            wait_timeline(timeline);
            read_timestamps(pool);
            if (run >= warmup_runs)
            {
                record[run - warmup_runs] = t1 - t0;
                submit_time[run - warmup_runs] = t2 - t1;
                gpu[run - warmup_runs] = uint64(double(stamps[1] - stamps[0]) * caps.timestamp_period_ns);
            }
        }
        uint64 record_sorted[measured_runs];
        memcpy(record_sorted, record, sizeof(record));
        const uint64 record_median = median(record_sorted, measured_runs);
        printf("%-6u  %10.1f  %10.1f %10.1f  %8.1f  %10.1f  %u\n", draws, double(record_median) / draws,
            double(record_median) / 1000.0, double(record_sorted[0]) / 1000.0,
            double(median(submit_time, measured_runs)) / 1000.0, double(median(gpu, measured_runs)) / 1000.0, measured_runs);
        printf("# raw record_ns:");
        for (uint32 i = 0; i < measured_runs; ++i) printf(" %llu", static_cast<unsigned long long>(record[i]));
        printf("\n");
    }

    wait_idle(device);
    destroy_command_pool(pool);
    destroy_timeline_semaphore(timeline.semaphore);
    destroy_gpu_heap(roots);
    destroy_gpu_heap(vertices);
    destroy_render_view(view);
    destroy_texture(target);
    destroy_texture_heap(texture_heap);
    destroy_pso(pso);
    destroy_device(device);
    return 0;
}

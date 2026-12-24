#!/usr/bin/env python3
"""Run with python3 pipeline-provenance.py /path/to/patched-vkd3d-proton.

Compile the actual diagnostic helpers with a fake Vulkan call and clock; no
GPU, Wine prefix, or shader binaries are needed. CC selects the C compiler.
"""

import os
from pathlib import Path
import shlex
import subprocess
import sys
import tempfile


STUBS = r'''
#include <assert.h>
#include <inttypes.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdio.h>
#include <string.h>

#define VKD3D_MAX_SHADER_STAGES 5
#define VKD3D_CONFIG_FLAG_IS_SET(flag) (enabled)
#define VKD3D_EXPECT_FALSE(condition) (condition)
#define VK_CALL(f) (vk_procs->f)
#define INFO(...) snprintf(line, sizeof(line), __VA_ARGS__)
#define vkd3d_memory_order_relaxed __ATOMIC_RELAXED
#define vkd3d_atomic_uint32_load_explicit __atomic_load_n
static uint32_t vkd3d_atomic_uint32_compare_exchange(uint32_t *p, uint32_t old,
        uint32_t new_value, int success, int failure)
{
    __atomic_compare_exchange_n(p, &old, new_value, false, success, failure);
    return old;
}

static bool enabled;
static char line[256];
static unsigned clock_reads, vk_calls;
static uint64_t now, delay;
static uint64_t vkd3d_get_current_time_ns(void)
{
    ++clock_reads;
    return now;
}

typedef int VkResult, VkDevice, VkPipelineCache, VkPipeline, VkGraphicsPipelineCreateInfo;
struct vkd3d_vk_device_procs
{
    VkResult (*vkCreateGraphicsPipelines)(VkDevice, VkPipelineCache, unsigned,
            const VkGraphicsPipelineCreateInfo *, const void *, VkPipeline *);
};
struct d3d12_device
{
    VkDevice vk_device;
    struct vkd3d_vk_device_procs vk_procs;
};
struct d3d12_pipeline_state
{
    struct { uint64_t dxbc_blob_hashes[VKD3D_MAX_SHADER_STAGES]; } pipeline_cache_compat;
};

static VkResult fake_create(VkDevice device, VkPipelineCache cache, unsigned count,
        const VkGraphicsPipelineCreateInfo *info, const void *allocator, VkPipeline *pipeline)
{
    assert(device == 1 && cache == 2 && count == 1 && *info == 3 && !allocator);
    ++vk_calls;
    now += delay;
    *pipeline = 4;
    return -7;
}
'''

TEST = r'''
static struct d3d12_device device = {1, {fake_create}};

static void invoke(struct vkd3d_fw_pipeline_request *request, const char *kind, uint64_t duration)
{
    VkGraphicsPipelineCreateInfo info = 3;
    VkPipeline output = 0;
    unsigned before = vk_calls;
    delay = duration;
    line[0] = '\0';
    assert(vkd3d_create_graphics_pipeline(&device, 2, &info, &output, request, kind) == -7);
    assert(vk_calls == before + 1 && output == 4);
}

int main(void)
{
    struct d3d12_pipeline_state state = {{{0xdecafbad01234567ull, 2}}}, empty = {0};
    struct vkd3d_fw_pipeline_request storage, *request;
    unsigned i, before;
    uint64_t key[VKD3D_MAX_SHADER_STAGES] = {0};
    bool overflow = false;

    request = vkd3d_fw_begin_pipeline_request(&storage, &state, false);
    assert(!request);
    invoke(request, "pipeline", FW_PIPELINE_SLOW_NS);
    assert(!line[0] && !clock_reads);

    enabled = true;
    /* No Vulkan call means no history insertion. The first real call is fast,
     * but its following link/retry calls must retain the first observation. */
    vkd3d_fw_begin_pipeline_request(&storage, &state, false);
    request = vkd3d_fw_begin_pipeline_request(&storage, &state, false);
    assert(request && request->hashes);
    invoke(request, "shader-library", FW_PIPELINE_SLOW_NS - 1);
    assert(!line[0] && clock_reads == 2);
    invoke(request, "link", FW_PIPELINE_SLOW_NS);
    assert(strstr(line, "phase=pso-create call=link shaders=unseen result=-7"));
    assert(strstr(line, "elapsed_us=100000"));
    assert(!strstr(line, "decafbad"));
    invoke(request, "retry", FW_PIPELINE_SLOW_NS);
    assert(strstr(line, "call=retry shaders=unseen"));

    request = vkd3d_fw_begin_pipeline_request(&storage, &state, true);
    invoke(request, "vertex-input", FW_PIPELINE_SLOW_NS);
    assert(strstr(line, "phase=draw-variant call=vertex-input shaders=seen"));
    invoke(request, "fragment-output", FW_PIPELINE_SLOW_NS);
    assert(strstr(line, "phase=draw-variant call=fragment-output shaders=seen"));

    request = vkd3d_fw_begin_pipeline_request(&storage, &empty, true);
    invoke(request, "pipeline", FW_PIPELINE_SLOW_NS);
    assert(strstr(line, "shaders=unknown"));
    before = clock_reads;
    now = UINT64_MAX - 1;
    invoke(request, "pipeline", FW_PIPELINE_SLOW_NS);
    assert(!line[0] && clock_reads == before + 2);

    /* Two eager lines already emitted. Exhaust only that phase's quota. */
    request = vkd3d_fw_begin_pipeline_request(&storage, &state, false);
    for (i = 2; i < FW_PIPELINE_LOG_LIMIT; ++i)
    {
        invoke(request, "pipeline", FW_PIPELINE_SLOW_NS);
        assert(line[0]);
    }
    state.pipeline_cache_compat.dxbc_blob_hashes[1] = 3;
    request = vkd3d_fw_begin_pipeline_request(&storage, &state, false);
    before = clock_reads;
    invoke(request, "pipeline", FW_PIPELINE_SLOW_NS);
    assert(!line[0] && clock_reads == before);
    request = vkd3d_fw_begin_pipeline_request(&storage, &state, true);
    invoke(request, "pipeline", FW_PIPELINE_SLOW_NS);
    assert(strstr(line, "phase=draw-variant call=pipeline shaders=seen"));

    /* Distinct tuples still compare in full, even when their initial slots
     * collide. Saturation must not report an untracked tuple as unseen. */
    for (i = 1; i <= FW_PIPELINE_HISTORY_SIZE + 1; ++i)
    {
        enum vkd3d_fw_shader_history result;
        key[0] = i;
        result = vkd3d_fw_observe_shaders(key);
        assert(result != VKD3D_FW_SHADER_SEEN);
        /* A large startup pass must leave space to classify gameplay requests. */
        if (i <= 20000)
        {
            assert(result == VKD3D_FW_SHADER_UNSEEN);
            assert(vkd3d_fw_observe_shaders(key) == VKD3D_FW_SHADER_SEEN);
        }
        if (result == VKD3D_FW_SHADER_UNKNOWN)
            overflow = true;
    }
    assert(overflow);
    assert(vkd3d_fw_observe_shaders(state.pipeline_cache_compat.dxbc_blob_hashes) == VKD3D_FW_SHADER_SEEN);
    puts("pipeline provenance diagnostic helpers: OK");
    return 0;
}
'''


def main():
    if len(sys.argv) != 2:
        raise SystemExit(__doc__)
    tree = Path(sys.argv[1])
    state = (tree / "libs/vkd3d/state.c").read_text()
    hashes = (tree / "include/private/hashmap.h").read_text()
    # Guard that the eager and late phase are checked outside the wrapper.
    for anchor in ("vkd3d_fw_begin_pipeline_request(&request, state, false)",
                   "vkd3d_fw_begin_pipeline_request(&request, state, true)"):
        if state.count(anchor) != 1:
            raise SystemExit(f"expected exactly one activation site: {anchor}")
    helpers = state[state.index("#define FW_PIPELINE_HISTORY_SIZE"):
                    state.index("\nVkPipeline vkd3d_vertex_input_pipeline_create")]
    fnv = []
    for name in ("hash_fnv1_init", "hash_fnv1_iterate_u32", "hash_fnv1_iterate_u64"):
        start = hashes.index(f"static inline uint64_t {name}(")
        end = hashes.index("\n}", start) + 2
        fnv.append(hashes[start:end])
    # Compile the pinned hash primitives too, rather than cloning their behavior.
    with tempfile.TemporaryDirectory() as tmp:
        source = Path(tmp, "provenance.c")
        binary = Path(tmp, "provenance")
        source.write_text("\n".join((STUBS, *fnv, helpers, TEST)))
        subprocess.run([*shlex.split(os.getenv("CC", "cc")), "-std=c11", "-Wall", "-Wextra", "-Werror",
                        "-pthread", str(source), "-o", str(binary)], check=True)
        subprocess.run([str(binary)], check=True)


if __name__ == "__main__":
    main()

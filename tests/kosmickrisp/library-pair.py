#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""python3 -I library-pair.py <patched Mesa tree> on macOS.

Run the driver's cache and dispatch code with counted stand-ins for Metal
libraries. Force all sources to have the same hash. Set SANITIZE to thread
or address,undefined to instrument the helper.
"""
import os
from pathlib import Path
import subprocess
import sys
import tempfile


STUBS = r'''
#include <assert.h>
#include <dispatch/dispatch.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>
#include "mtl_compiler.h"

#define ARRAY_SIZE(x) (sizeof(x) / sizeof((x)[0]))
#define VK_SUCCESS 0
#define VK_ERROR_INVALID_SHADER_NV (-1)
typedef int VkResult;
#define mtx_lock pthread_mutex_lock
#define mtx_unlock pthread_mutex_unlock
#define cnd_wait pthread_cond_wait
#define cnd_broadcast pthread_cond_broadcast
#define _mesa_hash_data(p, n) 7u
static _Thread_local unsigned vk_meta_pipeline_depth;
static _Atomic unsigned calls, live, dispatches;
static _Atomic bool fail_vertex;
static struct kk_device {
   struct {
      bool enabled, parallel;
      pthread_mutex_t lock;
      pthread_cond_t ready;
      uint64_t clock;
      struct kk_library_slot slots[128];
   } libraries;
   mtl_compiler *mtl_compiler_handle;
   struct { enum mtl_language_version msl_version; } info;
} dev = { .libraries = { .enabled = true, .parallel = true,
                         .lock = PTHREAD_MUTEX_INITIALIZER, .ready = PTHREAD_COND_INITIALIZER } };
#define kk_device_physical(d) (d)
struct kk_pipeline_handles { struct { mtl_library *vertex_library, *fragment_library; } gfx; };
struct library { atomic_uint refs; char *source; };
static void *mtl_retain(void *lib) {
   struct library *l = lib;
   assert(atomic_fetch_add(&l->refs, 1) > 0);
   return l;
}
static void mtl_release(void *lib) {
   struct library *l = lib;
   if (l && atomic_fetch_sub(&l->refs, 1) == 1) {
      free(l->source);
      free(l);
      --live;
   }
}
static struct finewine_shader_activity *kk_shader_compile_begin(void) { return NULL; }
#define kk_shader_compile_end(fw) ((void)(fw))
uint64_t mtl_fw_stat_now(void) { return 0; }
void mtl_fw_stat_add(enum mtl_fw_stat stat, uint64_t start, uint64_t bytes) { (void)stat; (void)start; (void)bytes; }
static void unexpected(void *p) { (void)p; abort(); }
mtl_library *mtl_new_library(mtl_compiler *c, const char *src, enum mtl_language_version version,
                             enum mtl_math_mode math, enum mtl_math_floating_point_functions fp) {
   (void)c; (void)version;
   assert(math == MTL_MATH_MODE_FAST && fp == MTL_MATH_FLOATING_POINT_FUNCTIONS_FAST);
   ++calls;
   if (fw_request) {
      assert(fw_request->start == 123 && *fw_request->compiles - fw_request->before == 1);
      assert(!mtl_fw_try_parallel_libraries(unexpected, NULL, NULL));
   }
   if (!strcmp(src, "bad-vs") && atomic_load(&fail_vertex)) return NULL;
   struct library *l = malloc(sizeof(*l));
   atomic_init(&l->refs, 1);
   l->source = strdup(src);
   ++live;
   return l;
}
static bool counted(void (*build)(void *), void *v, void *f) {
   bool ran = mtl_fw_try_parallel_libraries(build, v, f);
   if (ran) ++dispatches;
   return ran;
}
#define mtl_fw_try_parallel_libraries counted
'''

TEST = r'''
static void pair(const char *v, const char *f, bool success) {
   struct kk_pipeline_handles pipe = {0};
   int r = kk_graphics_libraries(&dev, v, f, &pipe);
   assert(r == (success ? VK_SUCCESS : VK_ERROR_INVALID_SHADER_NV));
   struct library *vs = pipe.gfx.vertex_library, *fs = pipe.gfx.fragment_library;
   if (success) assert(vs && fs);
   if (vs) assert(!strcmp(vs->source, v));
   if (fs) assert(!strcmp(fs->source, f));
   mtl_release(vs);
   mtl_release(fs);
}
static void busy_pair(void *arg) {
   if (arg) pair("bad-vs", "other", false);
}
static void clear(void) {
   for (unsigned i = 0; i < ARRAY_SIZE(dev.libraries.slots); ++i) {
      struct kk_library_slot *s = &dev.libraries.slots[i];
      assert(!!s->code == !!s->library);
      mtl_release(s->library);
      free(s->code);
      *s = (struct kk_library_slot){0};
   }
   assert(!live);
   calls = dispatches = 0;
}
int main(void) {
   unsigned count = 5;
   struct mtl_fw_request req = { .kind = "graphics", .start = 123, .compiles = &count, .before = 4 };
   assert(!mtl_fw_set_request(&req));
   pair("v", "f", true);
   assert(mtl_fw_set_request(NULL) == &req);
   assert(calls == 2 && dispatches == 1);
   for (unsigned i = 0; i < 64; i++) pair("v", "f", true);
   assert(calls == 2 && dispatches == 1);
   pair("v", "g", true);
   pair("w", "f", true);
   assert(calls == 4 && dispatches == 1);
   pair("v", "f", true);
   pair("v", "h", true);
   pair("w", "f", true);
   assert(calls == 5 && dispatches == 1 && live == 4);
   clear();
   pair("same", "same", true);
   assert(calls == 1 && !dispatches);
   vk_meta_pipeline_depth = 1;
   pair("meta-v", "meta-f", true);
   vk_meta_pipeline_depth = 0;
   assert(calls == 3 && !dispatches);
   clear();
   for (unsigned parallel = 0; parallel < 2; parallel++) {
      dev.libraries.parallel = parallel;
      fail_vertex = true;
      pair("bad-vs", "other", false);
      assert(calls == 1 + parallel);
      fail_vertex = false;
      pair("bad-vs", "other", true);
      assert(calls == 3 && dispatches == parallel);
      clear();
   }
   /* Occupy the dispatch slot so the nested pair must fall back to serial
    * after reserving both stages. A failed VS must cancel the unstarted FS. */
   dev.libraries.parallel = true;
   fail_vertex = true;
   assert(mtl_fw_try_parallel_libraries(busy_pair, &dev, NULL));
   assert(calls == 1 && dispatches == 1 && !live);
   for (unsigned i = 0; i < ARRAY_SIZE(dev.libraries.slots); ++i)
      assert(!dev.libraries.slots[i].code && !dev.libraries.slots[i].library);
   fail_vertex = false;
   pair("bad-vs", "other", true);
   assert(calls == 3 && dispatches == 2);
   clear();
   /* Opposite order: a second-stage lookup must not wait if we already
    * own another slot. Unrelated work can bypass a fully busy set. */
   struct kk_library_job held[4] = { {.dev=&dev,.code="a"}, {.dev=&dev,.code="b"},
                                     {.dev=&dev,.code="c"}, {.dev=&dev,.code="d"} };
   for (unsigned i = 0; i < 4; ++i) assert(kk_reserve_library(&held[i], true) && held[i].slot);
   struct kk_library_job blocked = {.dev=&dev, .code="b"};
   assert(!kk_reserve_library(&blocked, false));
   pair("e", "f", true);
   assert(calls == 2 && !dispatches);
   for (unsigned i = 0; i < 4; ++i) kk_publish_library(&held[i]);
   clear();
   dispatch_apply(8, DISPATCH_APPLY_AUTO, ^(size_t i) {
      for (unsigned j = 0; j < 256; j++) {
         if ((i+j)&1) pair("a", "b", true); else pair("b", "a", true);
      }
   });
   assert(calls == 2 && dispatches <= 1);
   clear();
   dev.libraries.enabled = false;
   pair("v", "f", true);
   pair("v", "f", true);
   assert(calls == 4 && !dispatches);
   clear();
   puts("library pair: collisions, cold-only dispatch, retry, ownership and concurrency OK");
}
'''


def main():
    if len(sys.argv) != 2:
        raise SystemExit(__doc__)
    kk = Path(sys.argv[1]).resolve() / 'src/kosmickrisp'
    device = (kk / 'vulkan/kk_device.h').read_text()
    shader = (kk / 'vulkan/kk_shader.c').read_text()
    bridge = (kk / 'bridge/mtl_compiler.m').read_text()
    slot = device[device.index('struct kk_library_slot {'):].split('};', 1)[0] + '};'
    scheduler = bridge[bridge.index('static _Thread_local struct mtl_fw_request *fw_request;'):
                       bridge.index('#ifndef FW_SLOW_METAL_NS')]
    jobs = shader[shader.index('struct kk_library_job {'):shader.index('static VkResult\nkk_compile_compute_pipeline')]
    code = STUBS.replace('static _Thread_local unsigned vk_meta_pipeline_depth;',
                         slot + '\n' + scheduler + '\nstatic _Thread_local unsigned vk_meta_pipeline_depth;')
    with tempfile.TemporaryDirectory() as tmp:
        src, exe = Path(tmp, 'pair.c'), Path(tmp, 'pair')
        src.write_text(code + jobs + TEST)
        flags = ['-fsanitize=' + os.environ['SANITIZE']] if os.environ.get('SANITIZE') else []
        subprocess.run(['clang', '-std=gnu11', '-O2', '-Wall', '-Wextra', '-Werror', '-fblocks',
                        '-I' + str(kk / 'bridge'), *flags, src, '-o', exe], check=True)
        subprocess.run([exe], timeout=30, check=True)


if __name__ == '__main__':
    main()

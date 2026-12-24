/* SPDX-License-Identifier: MIT */
/* Direct Metal bridge regression. Spaces keep the kernels cheap while
 * putting the distinguishing bytes past the small cache's size limit. */
#import <Metal/Metal.h>
#import <Foundation/Foundation.h>
#include "mtl_compiler.h"
#include "vulkan/wsi/wsi_metal_frame_stats.h"
#include <stdarg.h>
#include <time.h>

void
mesa_log(int level, const char *tag, const char *format, ...)
{
   va_list args;
   va_start(args, format);
   vfprintf(stderr, format, args);
   fputc('\n', stderr);
   va_end(args);
}

static void
require(bool ok, const char *why)
{
   if (!ok) {
      fprintf(stderr, "%s\n", why);
      exit(1);
   }
}

static uint64_t
builds(void)
{
   struct wsi_metal_activity a = {0};
   mtl_fw_read_activity(&a);
   return a.libraries;
}

static char *
source(size_t length, const char *name)
{
   char *src = malloc(length + 1);
   require(src != NULL, "test allocation failed");
   memset(src, ' ', length);
   int n = snprintf(src + length - 80, 81, "kernel void %s(device uint *p [[buffer(0)]]) { p[0] = 73; }", name);
   require(n > 0 && n < 80, "test kernel too long");
   src[length - 80 + n] = ' ';
   src[length] = 0;
   return src;
}

static void
check(mtl_compiler *compiler, const char *src, const char *name, bool fast)
{
   @autoreleasepool {
      id<MTLLibrary> lib = (id)mtl_new_library(compiler, src, (enum mtl_language_version)MTLLanguageVersion3_2,
         fast ? MTL_MATH_MODE_FAST : MTL_MATH_MODE_SAFE, MTL_MATH_FLOATING_POINT_FUNCTIONS_PRECISE);
      require([lib.functionNames containsObject:[NSString stringWithUTF8String:name]], "incorrect library");
      [lib release];
   }
}

int
main(void)
{
   @autoreleasepool {
      bool hot = !getenv("FW_KK_HOT_CACHE") || strcmp(getenv("FW_KK_HOT_CACHE"), "0");
      id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
      mtl_compiler *compiler = mtl_new_compiler((mtl_device *)dev);
      require(compiler && mtl_fw_stats_on(), "need Metal and FW_KK_COMPILE_STATS=1");
      char *a = source(512 * 1024, "alpha"), *b = source(512 * 1024, "bravo");
      uint64_t before = builds();
      dispatch_apply(4, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^(size_t i) {
         check(compiler, a, "alpha", false);
      });
      require(builds() == before + (hot ? 1 : 4), "identical concurrent builds");
      before = builds();
      check(compiler, b, "bravo", false);
      check(compiler, a, "alpha", true);
      require(builds() == before + 2, "source and math mode must both match");
      before = builds();
      uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
      for (unsigned i = 0; i < 64; ++i)
         check(compiler, i & 1 ? a : b, i & 1 ? "alpha" : "bravo", false);
      printf("64 revisits: %llu Metal calls, %.3f ms\n", builds() - before,
             (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start) / 1e6);
      require(builds() == before + (hot ? 0 : 64), "revisit count");
      for (unsigned i = 0; i < 5; ++i) {
         char name[16];
         snprintf(name, sizeof(name), "entry%u", i);
         char *s = source(256 * 1024, name);
         check(compiler, s, name, false);
         free(s);
      }
      before = builds();
      check(compiler, a, "alpha", false);
      require(builds() == before + 1, "old entry not evicted");
      for (unsigned i = 0; i < 2; ++i) {
         char *s = source(i ? 1024 * 1024 + 1 : 256 * 1024 - 1, "outside");
         before = builds();
         check(compiler, s, "outside", false);
         check(compiler, s, "outside", false);
         require(builds() == before + 2, "bridge must bypass out-of-range sources");
         free(s);
      }
      /* Intentionally fail twice. A failed slot must neither keep a nil
       * result nor leave the next caller waiting for a departed builder. */
      char *bad = source(256 * 1024, "invalid entry");
      before = builds();
      for (unsigned i = 0; i < 2; ++i) {
         mtl_library *lib = mtl_new_library(compiler, bad, (enum mtl_language_version)MTLLanguageVersion3_2,
            MTL_MATH_MODE_SAFE, MTL_MATH_FLOATING_POINT_FUNCTIONS_PRECISE);
         require(!lib, "invalid test shader unexpectedly compiled");
      }
      require(builds() == before + 2, "failed build was cached");
      free(bad);
      free(a);
      free(b);
      [(id)compiler release];
      [dev release];
   }
}

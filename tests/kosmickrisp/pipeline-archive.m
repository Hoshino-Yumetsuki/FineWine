/* SPDX-License-Identifier: MIT */
/* Link with the prepared Mesa mtl_compiler.m.o, Metal, Foundation and zlib.
 * Usage: pipe-archive write|read|gate fresh-scratch-directory MiB
 * In write mode the directory must be empty, except for optional staging files.
 */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <Metal/MTL4Archive.h>

#include "mtl_compiler.h"

#include <stdarg.h>
#include <stdatomic.h>
#include <unistd.h>

static dispatch_semaphore_t drain_timed_out;
static atomic_uint drain_timeouts;

/* Only the bridge's logging dependency, not the archive implementation. */
void
mesa_log(int level, const char *tag, const char *format, ...)
{
   va_list args;
   va_start(args, format);
   vfprintf(stderr, format, args);
   fputc('\n', stderr);
   va_end(args);
   if (drain_timed_out && strstr(format, "builds still running")) {
      atomic_fetch_add(&drain_timeouts, 1);
      dispatch_semaphore_signal(drain_timed_out);
   }
}

static void
require(bool ok, const char *message)
{
   if (!ok) {
      fprintf(stderr, "%s\n", message);
      exit(1);
   }
}

static NSSet<NSString *> *
chunks(NSString *dir)
{
   NSMutableSet *ret = [NSMutableSet set];
   for (NSString *name in [[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir error:nil]) {
      if ([name hasSuffix:@".mtl4archive"])
         [ret addObject:name];
   }
   return ret;
}

static void
check_archives(id<MTLDevice> dev, NSString *dir, NSSet<NSString *> *committed)
{
   for (NSString *name in committed) {
      NSURL *url = [NSURL fileURLWithPath:[dir stringByAppendingPathComponent:name]];
      id<MTL4Archive> archive = [dev newArchiveWithURL:url error:nil];
      require(archive != nil, "published file is unreadable by Metal");
      [archive release];
   }
}

static void
compile(mtl_compiler *compiler, unsigned value)
{
   char src[256];
   snprintf(src, sizeof(src), "#include <metal_stdlib>\n"
            "kernel void test(device uint *a [[buffer(0)]]) { a[0] = %u; }", value);
   mtl_library *lib = mtl_new_library(compiler, src, (enum mtl_language_version)MTLLanguageVersion3_2,
      MTL_MATH_MODE_SAFE, MTL_MATH_FLOATING_POINT_FUNCTIONS_PRECISE);
   require(lib != NULL, "could not compile Metal shader");
   mtl_function_descriptor *fn = mtl_new_library_function_descriptor(lib, "test");
   mtl_compute_pipeline_state *pipeline = mtl_new_compute_pipeline_state(compiler, fn, 32, false);
   require(pipeline != NULL, "could not compile Metal pipeline");
   [(id)pipeline release];
   [(id)fn release];
   [(id)lib release];
}

int
main(int argc, char **argv)
{
   require(argc == 4, "usage: pipe-archive write|read|gate scratch-directory MiB");
   bool write = !strcmp(argv[1], "write");
   bool gate = !strcmp(argv[1], "gate");
   require(write || gate || !strcmp(argv[1], "read"), "invalid mode");
   if (gate) {
      drain_timed_out = dispatch_semaphore_create(0);
      setenv("FW_KK_PIPELINE_ARCHIVE_FLUSH_S", "1", 1);
   }
   setenv("FW_KK_PIPELINE_ARCHIVE_DIR", argv[2], 1);
   setenv("FW_KK_PIPELINE_ARCHIVE_MAX_MB", argv[3], 1);
   setenv("FW_KK_PIPELINE_ARCHIVE_MAX_FILES", "1", 1);
   unsetenv("FW_KK_RECIPES_DIR");
   @autoreleasepool {
      NSString *dir = [NSString stringWithUTF8String:argv[2]];
      id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
      require(dev != nil, "no Metal device");
      mtl_compiler *compiler = mtl_new_compiler((mtl_device *)dev);
      require(compiler != NULL, "could not create Metal compiler");
      NSSet *previous = [chunks(dir) retain];
      if (write) {
         require(previous.count == 0, "expected an empty archive directory");
         bool bounded = !strcmp(argv[3], "1");
         bool evicted = false;
         for (unsigned i = 0; i < (bounded ? 180u : 12u) && !evicted; i++) {
            @autoreleasepool {
               compile(compiler, i);
               mtl_fw_pipeline_archive_write();

               NSSet *committed = chunks(dir);
               NSMutableSet *newer = [committed mutableCopy];
               [newer minusSet:previous];
               require(newer.count == 1, "newest checkpoint missing after publication");
               check_archives(dev, dir, newer);
               if (bounded && committed.count <= previous.count) {
                  evicted = true;
                  NSArray *older = [[previous allObjects] sortedArrayUsingSelector:@selector(compare:)];
                  bool retained = false;
                  for (NSString *name in older) {
                     if ([committed containsObject:name])
                        retained = true;
                     else
                        require(!retained, "checkpoint evicted newer chunks before older ones");
                  }
               }
               [newer release];
               [previous release];
               previous = [committed retain];
            }
         }
         if (!strcmp(argv[3], "0"))
            require(previous.count == 12, "unlimited mode removed completed checkpoints");
         if (bounded)
            require(evicted, "test did not exceed the active byte budget");
      } else if (gate) {
         require(previous.count == 0, "expected an empty archive directory");
         mtl_fw_build_begin(); /* Stand in for a long-running Metal build. */
         compile(compiler, 42);
         require(!dispatch_semaphore_wait(drain_timed_out, dispatch_time(DISPATCH_TIME_NOW, 8 * NSEC_PER_SEC)),
                 "periodic checkpoint did not attempt to drain the active build");
         require(dispatch_semaphore_wait(drain_timed_out, dispatch_time(DISPATCH_TIME_NOW, 6 * NSEC_PER_SEC)) != 0,
                 "periodic checkpoint drained the same long build again without cooldown");
         require(chunks(dir).count == 0, "checkpoint serialized during an active build");
         mtl_fw_build_end();
         /* The periodic checkpoint must work without release and without waiting out the cooldown. */
         for (unsigned i = 0; i < 40 && chunks(dir).count == 0; i++) {
            @autoreleasepool { usleep(50000); }
         }
         NSSet *saved = chunks(dir);
         require(saved.count == 1, "checkpoint did not recover when builds became idle");
         check_archives(dev, dir, saved);
         require(atomic_load(&drain_timeouts) == 1, "unexpected extra drain timeouts");
      } else {
         check_archives(dev, dir, previous);
      }
      [previous release];
      uint64_t bytes = 0;
      NSSet *committed = chunks(dir);
      for (NSString *name in committed) {
         NSString *path = [dir stringByAppendingPathComponent:name];
         bytes += [[[NSFileManager defaultManager] attributesOfItemAtPath:path error:nil] fileSize];
      }
      printf("%lu chunks, %llu bytes\n", (unsigned long)committed.count, (unsigned long long)bytes);
      if (!strcmp(argv[3], "1"))
         require(bytes <= (1u << 20), "active archive exceeds its byte budget");
      [(id)compiler release];
   }
}

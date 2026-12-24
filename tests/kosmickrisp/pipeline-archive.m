/* SPDX-License-Identifier: MIT */
/* Link with the prepared Mesa mtl_compiler.m.o, Metal, Foundation and zlib.
 * Usage: pipe-archive write|read|gate|batch|burst|recover|seed|replay|mixed|stale|idle|large|prime scratch-directory MiB
 * Use a fresh directory for write, gate, batch or seed. Run burst and recover
 * twice each, with a fresh unlimited directory per pair. For deduplication, run seed,
 * replay, mixed, replay, stale, replay in separate processes against the same
 * unlimited directory. Stale damages the index, not the Metal binaries.
 * For prime use a fresh copy of seed (or the first large chunk) per process.
 * Compare FW_KK_PRIME_ARCHIVES=0 and 1. No wall-time pass/fail thresholds.
 */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <Metal/MTL4Archive.h>
#import <Metal/MTL4RenderPipeline.h>

#include "mtl_compiler.h"
#include "../vulkan/finewine_shader_activity.h"

/* Only the pipeline calls in this direct bridge test are instrumented. */
__attribute__((visibility("default"), used))
struct finewine_shader_activity finewine_shader_activity = {
   FINEWINE_SHADER_ACTIVITY_VERSION, sizeof(struct finewine_shader_activity)
};

#include <stdarg.h>
#include <stdatomic.h>
#include <sys/xattr.h>
#include <time.h>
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
compile_request(mtl_compiler *compiler, id<MTLDevice> dev, unsigned value, bool prime)
{
   char src[256];
   snprintf(src, sizeof(src), "#include <metal_stdlib>\n"
            "kernel void test(device uint *a [[buffer(0)]]) { a[0] = %u; }", value);
   mtl_library *lib = mtl_new_library(compiler, src, (enum mtl_language_version)MTLLanguageVersion3_2,
      MTL_MATH_MODE_SAFE, MTL_MATH_FLOATING_POINT_FUNCTIONS_PRECISE);
   require(lib != NULL, "could not compile Metal shader");
   mtl_function_descriptor *fn = mtl_new_library_function_descriptor(lib, "test");
   mtl_compute_pipeline_state *pipeline = mtl_new_compute_pipeline_state(compiler, fn, 32, false, true);
   require(pipeline != NULL, "could not compile Metal pipeline");
   if (prime) {
      uint64_t t = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
      mtl_fw_prime_archive_lookup(compiler, fn, 32);
      mtl_fw_prime_archive_lookup(compiler, fn, 32);
      printf("prime: %.3f ms\n", (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t) / 1e6);
   }
   if (dev) {
      id<MTLBuffer> buffer = [dev newBufferWithLength:sizeof(unsigned) options:MTLResourceStorageModeShared];
      id<MTLCommandQueue> queue = [dev newCommandQueue];
      id<MTLCommandBuffer> cmd = [queue commandBuffer];
      id<MTLComputeCommandEncoder> enc = [cmd computeCommandEncoder];
      *(unsigned *)buffer.contents = ~value;
      [enc setComputePipelineState:(id<MTLComputePipelineState>)pipeline];
      [enc setBuffer:buffer offset:0 atIndex:0];
      [enc dispatchThreads:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
      [enc endEncoding];
      [cmd commit];
      [cmd waitUntilCompleted];
      require(cmd.status == MTLCommandBufferStatusCompleted && *(unsigned *)buffer.contents == value,
              "pipeline did not execute the requested shader");
      [queue release];
      [buffer release];
   }
   [(id)pipeline release];
   [(id)fn release];
   [(id)lib release];
}

static void
compile_and_check(mtl_compiler *compiler, id<MTLDevice> dev, unsigned value)
{
   compile_request(compiler, dev, value, false);
}

static void
compile(mtl_compiler *compiler, unsigned value)
{
   compile_and_check(compiler, nil, value);
}

static void
compile_render(mtl_compiler *compiler, MTLPixelFormat format)
{
   const char *src = "#include <metal_stdlib>\n"
      "vertex float4 vert(uint i [[vertex_id]]) { return float4(i == 0, i == 1, 0, 1); }\n"
      "fragment float4 frag() { return float4(1, 0, 0, 1); }";
   mtl_library *lib = mtl_new_library(compiler, src, (enum mtl_language_version)MTLLanguageVersion3_2,
      MTL_MATH_MODE_SAFE, MTL_MATH_FLOATING_POINT_FUNCTIONS_PRECISE);
   require(lib != NULL, "could not compile Metal render shaders");
   mtl_function_descriptor *vert = mtl_new_library_function_descriptor(lib, "vert");
   mtl_function_descriptor *frag = mtl_new_library_function_descriptor(lib, "frag");
   MTL4RenderPipelineDescriptor *desc = (MTL4RenderPipelineDescriptor *)mtl_new_render_pipeline_descriptor();
   mtl_render_pipeline_descriptor_set_vertex_shader((mtl_render_pipeline_descriptor *)desc, vert);
   mtl_render_pipeline_descriptor_set_fragment_shader((mtl_render_pipeline_descriptor *)desc, frag);
   desc.colorAttachments[0].pixelFormat = format;
   mtl_render_pipeline_state *pipeline = mtl_new_render_pipeline(compiler, (mtl_render_pass_descriptor *)desc, true);
   require(pipeline != NULL, "could not compile Metal render pipeline");
   [(id)pipeline release];
   [desc release];
   [(id)frag release];
   [(id)vert release];
   [(id)lib release];
}

static void
rotate_indexes(NSString *dir, NSArray<NSString *> *files)
{
   const char *attr = "org.finewine.kk-pipelines.v1";
   const char *paths[3];
   uint64_t keys[3][64];
   ssize_t sizes[3];
   for (unsigned i = 0; i < 3; i++) {
      paths[i] = [dir stringByAppendingPathComponent:files[i]].fileSystemRepresentation;
      sizes[i] = getxattr(paths[i], attr, keys[i], sizeof(keys[i]), 0, XATTR_NOFOLLOW);
      require(sizes[i] > 0, "could not read checkpoint index");
   }
   for (unsigned i = 0; i < 3; i++) {
      unsigned next = (i + 1) % 3;
      require(!setxattr(paths[i], attr, keys[next], sizes[next], 0, XATTR_NOFOLLOW),
              "could not rotate checkpoint indexes");
   }
}

int
main(int argc, char **argv)
{
   require(argc == 4, "usage: pipe-archive write|read|gate|batch|burst|recover|seed|replay|mixed|stale|idle|large|prime scratch-directory MiB");
   bool write = !strcmp(argv[1], "write");
   bool gate = !strcmp(argv[1], "gate");
   bool batch = !strcmp(argv[1], "batch");
   bool burst = !strcmp(argv[1], "burst");
   bool recover = !strcmp(argv[1], "recover");
   bool seed = !strcmp(argv[1], "seed");
   bool replay = !strcmp(argv[1], "replay");
   bool mixed = !strcmp(argv[1], "mixed");
   bool stale = !strcmp(argv[1], "stale");
   bool idle = !strcmp(argv[1], "idle");
   bool large = !strcmp(argv[1], "large");
   bool prime = !strcmp(argv[1], "prime");
   require(write || gate || batch || burst || recover || seed || replay || mixed || stale || idle || large || prime ||
           !strcmp(argv[1], "read"), "invalid mode");
   if (idle) {
      setenv("FW_KK_PIPELINE_ARCHIVE_FLUSH_S", "2", 1);
      setenv("FW_KK_PIPELINE_ARCHIVE_IDLE_S", "1", 1);
   }
   if (burst || recover || large)
      setenv("FW_KK_PIPELINE_ARCHIVE_FLUSH_S", "120", 1);
   if (gate || batch) {
      drain_timed_out = dispatch_semaphore_create(0);
      setenv("FW_KK_PIPELINE_ARCHIVE_FLUSH_S", batch ? "120" : "1", 1);
   }
   setenv("FW_KK_PIPELINE_ARCHIVE_DIR", argv[2], 1);
   setenv("FW_KK_PIPELINE_ARCHIVE_MAX_MB", argv[3], 1);
   setenv("FW_KK_PIPELINE_ARCHIVE_MAX_FILES", "1", 1);
   unsetenv("FW_KK_RECIPES_DIR");
   @autoreleasepool {
      NSString *dir = [NSString stringWithUTF8String:argv[2]];
      id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
      require(dev != nil, "no Metal device");
      if (stale) {
         NSArray *saved = [chunks(dir) allObjects];
         require(saved.count == 3, "run seed and mixed before rotating indexes");
         rotate_indexes(dir, saved);
      }
      mtl_compiler *compiler = mtl_new_compiler((mtl_device *)dev);
      require(compiler != NULL, "could not create Metal compiler");
      NSSet *previous = [chunks(dir) retain];
      if (prime) {
         require(previous.count > 0, "seed the directory first");
         compile_request(compiler, dev, 0, true);
         compile_render(compiler, MTLPixelFormatRGBA8Unorm);
         mtl_fw_pipeline_archive_write();
         require(!finewine_shader_activity.started && [previous isEqualToSet:chunks(dir)],
                 "priming triggered visible compilation or publication");
         uint64_t t = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
         compile_render(compiler, MTLPixelFormatBGRA8Unorm);
         printf("first render miss: %.3f ms\n", (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t) / 1e6);
         compile_and_check(compiler, dev, 777);
         mtl_fw_pipeline_archive_write();
         NSSet *saved = chunks(dir);
         require(finewine_shader_activity.started == 2 && finewine_shader_activity.finished == 2 &&
                 saved.count == previous.count + 1 && [previous isSubsetOfSet:saved],
                 "expected only two new captures");
         NSMutableSet *added = [saved mutableCopy];
         [added minusSet:previous];
         NSString *file = [dir stringByAppendingPathComponent:added.anyObject];
         require(getxattr(file.fileSystemRepresentation, "org.finewine.kk-pipelines.v1", NULL, 0, 0,
                          XATTR_NOFOLLOW) == 2 * sizeof(uint64_t), "unexpected checkpoint index");
         [added release];
      } else if (write) {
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
      } else if (gate || batch) {
         require(previous.count == 0, "expected an empty archive directory");
         mtl_fw_build_begin(); /* Stand in for a long-running Metal build. */
         compile(compiler, 42);
         if (batch) {
            /* Reach the 64-call threshold before the 120 s timer is due. */
            for (unsigned i = 1; i < 64; i++) {
               mtl_fw_build_begin();
               mtl_fw_build_end();
            }
         }
         uint64_t longest = 0, start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
         /* Probe admission, not the time to compile a shader. Keep the timer
          * case below the batch threshold until its first checkpoint. */
         do {
            uint64_t t = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
            mtl_fw_build_begin();
            uint64_t elapsed = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t;
            longest = MAX(longest, elapsed);
            mtl_fw_build_end();
         } while (dispatch_semaphore_wait(drain_timed_out, dispatch_time(DISPATCH_TIME_NOW,
                     (batch ? 1 : 50) * NSEC_PER_MSEC)) &&
                  clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start < 8 * NSEC_PER_SEC);
         uint64_t elapsed = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start;
         printf("%s: longest admission wait %.3f ms, first deferral %.3f ms\n", argv[1],
                longest / 1e6, elapsed / 1e6);
         require(atomic_load(&drain_timeouts) == 1, "checkpoint did not attempt to drain the active build");
         /* Allow for scheduling jitter and, for the timer, an extra tick. */
         require(longest < 500 * NSEC_PER_MSEC && elapsed < (batch ? 1 : 3) * NSEC_PER_SEC,
                 "background checkpoint stalled new builds");
         require(dispatch_semaphore_wait(drain_timed_out, dispatch_time(DISPATCH_TIME_NOW, 6 * NSEC_PER_SEC)) != 0,
                 "checkpoint drained the same long build again without cooldown");
         if (batch) {
            /* New captures must trigger another attempt before the 30 s cooldown. */
            for (unsigned i = 0; i < 64; i++) {
               mtl_fw_build_begin();
               mtl_fw_build_end();
            }
            require(!dispatch_semaphore_wait(drain_timed_out, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)),
                    "another full batch did not retry the drain");
         }
         require(chunks(dir).count == 0, "checkpoint serialized during an active build");
         mtl_fw_build_end();
         /* The periodic checkpoint must work without release and without waiting out the cooldown. */
         for (unsigned i = 0; i < 40 && chunks(dir).count == 0; i++) {
            @autoreleasepool { usleep(50000); }
         }
         NSSet *saved = chunks(dir);
         require(saved.count == 1, "checkpoint did not recover when builds became idle");
         check_archives(dev, dir, saved);
         require(atomic_load(&drain_timeouts) == (batch ? 2u : 1u), "unexpected extra drain timeouts");
         NSString *path = [dir stringByAppendingPathComponent:saved.anyObject];
         require(getxattr(path.fileSystemRepresentation, "org.finewine.kk-pipelines.v1", NULL, 0, 0,
                          XATTR_NOFOLLOW) == sizeof(uint64_t), "deferral lost the pending pipeline key");
      } else if (recover) {
         if (!previous.count) {
            /* Block only the first private staging path in this disposable directory. */
            NSString *root = [dir stringByAppendingPathComponent:@".staging"];
            NSArray *sessions = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:root error:nil];
            require(sessions.count == 1, "expected a private staging directory");
            NSString *session = sessions.firstObject;
            NSString *blocked = [[root stringByAppendingPathComponent:session]
               stringByAppendingPathComponent:[session stringByAppendingString:@"-0000.mtl4archive"]];
            FILE *file = fopen(blocked.fileSystemRepresentation, "wx");
            require(file != NULL, "could not reserve first staging path");
            fclose(file);
            compile(compiler, 10);
            mtl_fw_pipeline_archive_write();
            require(chunks(dir).count == 0, "staging failure published a chunk");

            mtl_fw_build_begin();
            uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
            mtl_fw_pipeline_archive_write();
            uint64_t elapsed = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start;
            mtl_fw_build_end();
            require(elapsed >= 2 * NSEC_PER_SEC && !chunks(dir).count,
                    "release did not wait for the held build");
            mtl_fw_pipeline_archive_write();
            require(chunks(dir).count == 1, "release lost deferred captures");
            compile(compiler, 11); /* Only atexit can save this one. */
         } else {
            require(previous.count == 2, "expected release and exit checkpoints");
            check_archives(dev, dir, previous);
            compile_and_check(compiler, dev, 10);
            compile_and_check(compiler, dev, 11);
            require(!finewine_shader_activity.started, "recovery required recompilation");
         }
      } else if (burst) {
         enum { workers = 6, per_worker = 32, count = workers * per_worker };
         bool cold = !previous.count;
         __block atomic_bool progress = false;
         dispatch_apply(workers, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^(size_t worker) {
            for (unsigned i = 0; i < per_worker; i++) {
               @autoreleasepool {
                  unsigned value = (unsigned)worker * per_worker + i;
                  if (cold) {
                     if (i && !atomic_load(&progress) && chunks(dir).count)
                        atomic_store(&progress, true);
                     compile(compiler, value);
                     /* Simulate an overlapping slow capture without nesting a gate. */
                     mtl_fw_build_begin();
                     usleep(6000);
                     mtl_fw_build_end();
                  } else {
                     compile_and_check(compiler, dev, value);
                  }
               }
            }
         });
         mtl_fw_pipeline_archive_write();
         NSSet *saved = chunks(dir);
         check_archives(dev, dir, saved);
         require(finewine_shader_activity.started == finewine_shader_activity.finished &&
                 finewine_shader_activity.finished == (cold ? count : 0), "unexpected burst compile count");
         if (cold) {
            require(atomic_load(&progress), "no checkpoint during sustained compilation");
            size_t bytes = 0;
            for (NSString *name in saved) {
               NSString *path = [dir stringByAppendingPathComponent:name];
               ssize_t n = getxattr(path.fileSystemRepresentation, "org.finewine.kk-pipelines.v1", NULL, 0, 0,
                                    XATTR_NOFOLLOW);
               require(n > 0 && !(n % sizeof(uint64_t)), "missing burst checkpoint index");
               bytes += n;
            }
            require(bytes == count * sizeof(uint64_t), "burst checkpoint key count mismatch");
         } else {
            require([previous isEqualToSet:saved], "burst replay wrote more chunks");
         }
      } else if (idle || large) {
         /* Release all shader, PSO and compiler references before revisiting.
          * A hot cache hit must not hide a missing archive lookup. Hold one
          * build across the large run to force a single oversized batch. */
         const unsigned count = large ? 520 : 16;
         if (!previous.count) {
            if (large)
               mtl_fw_build_begin();
            for (unsigned i = 0; i < count; i++) {
               @autoreleasepool { compile(compiler, i); }
            }
            compile_render(compiler, MTLPixelFormatRGBA8Unorm);
            if (large) {
               mtl_fw_build_end();
            } else {
               for (unsigned i = 0; i < 160 && !chunks(dir).count; i++) {
                  @autoreleasepool { usleep(50000); }
               }
               require(chunks(dir).count == 1, "no automatic idle checkpoint");
            }
            mtl_fw_pipeline_archive_write(); /* also fences the background publisher */
            require(chunks(dir).count == 1, "expected a single initial checkpoint");
         }
         [(id)compiler release];
         compiler = mtl_new_compiler((mtl_device *)dev);
         require(compiler != NULL, "could not recreate compiler");
         NSSet *saved = chunks(dir);
         uint64_t before = finewine_shader_activity.started;
         uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
         dispatch_apply(4, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^(size_t worker) {
            for (unsigned i = (unsigned)worker; i < count; i += 4) {
               @autoreleasepool { compile_and_check(compiler, dev, i); }
            }
         });
         compile_render(compiler, MTLPixelFormatRGBA8Unorm);
         printf("%s: %u requests, %llu compiler calls on revisit, %.2f ms including dispatch/readback\n",
                argv[1], count + 1, finewine_shader_activity.started - before,
                (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start) / 1e6);
         mtl_fw_pipeline_archive_write();
         require(finewine_shader_activity.started == before && [saved isEqualToSet:chunks(dir)],
                 "revisiting archived pipelines triggered compilation or publication");
         if (!previous.count) {
            compile_render(compiler, MTLPixelFormatBGRA8Unorm);
            compile_and_check(compiler, dev, count);
            mtl_fw_pipeline_archive_write();
            require(finewine_shader_activity.finished == before + 2 && chunks(dir).count == 2,
                    "new render format or new shader was incorrectly reused");
         }
      } else if (seed || replay || mixed || stale) {
         require(seed ? previous.count == 0 : previous.count > 0, "unexpected initial dedup archive state");
         /* Changed MSL keeps the same function name. Dispatch each state so a false
          * hit cannot pass merely by returning some other valid state. */
         dispatch_apply(8, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^(size_t i) {
            @autoreleasepool { compile_and_check(compiler, dev, (unsigned)i); }
         });
         compile_render(compiler, MTLPixelFormatRGBA8Unorm);
         mtl_fw_pipeline_archive_write();
         NSSet *saved = chunks(dir);
         if (seed) {
            require(saved.count == 1, "cold pipelines did not create one checkpoint");
         } else if (stale) {
            compile_and_check(compiler, dev, 99);
            compile_render(compiler, MTLPixelFormatBGRA8Unorm);
            mtl_fw_pipeline_archive_write();
            saved = chunks(dir);
            require(saved.count > previous.count && [previous isSubsetOfSet:saved],
                    "incorrect archive indexes did not fall back to compilation");
         } else {
            require([saved isEqualToSet:previous], "warm pipelines created another checkpoint");
            if (mixed || previous.count > 1) {
               compile_and_check(compiler, dev, 99);
               mtl_fw_pipeline_archive_write();
               saved = chunks(dir);
               require(saved.count == previous.count + mixed && [previous isSubsetOfSet:saved],
                       "changed shader did not follow the expected archive path");
               compile_render(compiler, MTLPixelFormatBGRA8Unorm);
               mtl_fw_pipeline_archive_write();
               saved = chunks(dir);
               require(saved.count == previous.count + 2 * mixed && [previous isSubsetOfSet:saved],
                       "changed render descriptor did not follow the expected archive path");
            }
         }
         require(finewine_shader_activity.started == finewine_shader_activity.finished,
                 "unbalanced pipeline compile counter");
         if (!stale)
            require(finewine_shader_activity.finished == (seed ? 9 : mixed ? 2 : 0),
                    "an archive hit counted as a compile or a compiler call was lost");
         check_archives(dev, dir, saved);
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

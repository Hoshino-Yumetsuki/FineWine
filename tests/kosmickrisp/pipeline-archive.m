/* SPDX-License-Identifier: MIT */
/* Link with the prepared Mesa mtl_compiler.m.o, Metal, Foundation and zlib.
 * Usage: pipe-archive write|read|gate|seed|replay|mixed|stale scratch-directory MiB
 * Use a fresh directory for write, gate or seed. For deduplication, run seed,
 * replay, mixed, replay, stale, replay in separate processes against the same
 * unlimited directory. Stale damages the index, not the Metal binaries.
 */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <Metal/MTL4Archive.h>
#import <Metal/MTL4RenderPipeline.h>

#include "mtl_compiler.h"

#include <stdarg.h>
#include <stdatomic.h>
#include <sys/xattr.h>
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
compile_and_check(mtl_compiler *compiler, id<MTLDevice> dev, unsigned value)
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
   mtl_render_pipeline_state *pipeline = mtl_new_render_pipeline(compiler, (mtl_render_pass_descriptor *)desc);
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
   require(argc == 4, "usage: pipe-archive write|read|gate|seed|replay|mixed|stale scratch-directory MiB");
   bool write = !strcmp(argv[1], "write");
   bool gate = !strcmp(argv[1], "gate");
   bool seed = !strcmp(argv[1], "seed");
   bool replay = !strcmp(argv[1], "replay");
   bool mixed = !strcmp(argv[1], "mixed");
   bool stale = !strcmp(argv[1], "stale");
   require(write || gate || seed || replay || mixed || stale || !strcmp(argv[1], "read"), "invalid mode");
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
      if (stale) {
         NSArray *saved = [chunks(dir) allObjects];
         require(saved.count == 3, "run seed and mixed before rotating indexes");
         rotate_indexes(dir, saved);
      }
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

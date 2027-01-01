# SPDX-License-Identifier: LGPL-2.1-or-later
"""Optional, offline DXMT capture adapter. Apply only to a temporary export after 0022.

Both native DXMT and Wine's winemetal compile this Objective-C bridge. Attach
translated library identities before the functions outlive their libraries and
record the actual Metal descriptor after a successful game PSO. No MSL, device
identity, guest pointers, executable paths or KK/cloud lists are synthesized.

Build seam: runpy.run_path(.../shader-recipes.py)['apply'](src). Runtime seam:
only a trusted host may supply FW_DXMT_RECIPES_DIR, a precreated private local
directory. Do not set it for the iCloud preference, or pass it into Wine guests.
The matching local reader is FineWineCore/Graphics/DXMTShaderRecipes.swift.
"""

from pathlib import Path


BRIDGE = Path('src/winemetal/unix/winemetal_unix.c')

# Non-ARC, as in both winemetal builds. Record the bridge's own LC_UUID, not
# the executable's: a virgl worker and an ARM Wine game have different loaders.
RECORDER = r'''
#include <CommonCrypto/CommonDigest.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <mach-o/loader.h>
#include <objc/runtime.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <unistd.h>

static char fw_dxmt_library_key;
static int fw_dxmt_recipe_fd = -1;
static NSString *fw_dxmt_recipe_driver;
static dispatch_queue_t fw_dxmt_recipe_queue;
static dispatch_semaphore_t fw_dxmt_recipe_slots;

static NSString *fw_dxmt_hex(const unsigned char *bytes, size_t length) {
  char text[2 * CC_SHA256_DIGEST_LENGTH + 1];
  for (size_t i = 0; i < length; ++i) snprintf(text + 2*i, 3, "%02x", bytes[i]);
  return [NSString stringWithUTF8String:text];
}

static void fw_dxmt_recipe_drain(void) {
  dispatch_sync(fw_dxmt_recipe_queue, ^{});
}

static bool fw_dxmt_recording(void) {
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    const char *path = getenv("FW_DXMT_RECIPES_DIR");
    const char *archive = getenv("FW_DXMT_PIPELINE_ARCHIVE_DIR");
    Dl_info image;
    if (!path || path[0] != '/' || !archive || archive[0] != '/' || !strcmp(path, archive) ||
        !dladdr(&fw_dxmt_library_key, &image)) return;
    const struct mach_header_64 *header = image.dli_fbase;
    if (!header || header->magic != MH_MAGIC_64) return;
    const struct load_command *cmd = (const struct load_command *)(header + 1);
    for (unsigned i = 0; i < header->ncmds; i++) {
      if (cmd->cmd == LC_UUID && cmd->cmdsize == sizeof(struct uuid_command)) {
        fw_dxmt_recipe_driver = [fw_dxmt_hex(((const struct uuid_command *)cmd)->uuid, 16) retain];
        break;
      }
      cmd = (const struct load_command *)((const char *)cmd + cmd->cmdsize);
    }
    if (!fw_dxmt_recipe_driver) return;
    int fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC);
    if (fd < 0) return;
    struct stat s;
    struct statfs volume;
    if (fstat(fd, &s) || s.st_uid != geteuid() || (s.st_mode & 0077) ||
        fstatfs(fd, &volume) || !(volume.f_flags & MNT_LOCAL)) { close(fd); return; }
    fw_dxmt_recipe_fd = fd;
    fw_dxmt_recipe_queue = dispatch_queue_create("org.finewine.dxmt.recipes", DISPATCH_QUEUE_SERIAL);
    fw_dxmt_recipe_slots = dispatch_semaphore_create(8);
    atexit(fw_dxmt_recipe_drain);
  });
  return fw_dxmt_recipe_fd >= 0;
}

/* Content addressed and immutable across Neptune workers. Never replace or
 * open a destination supplied by a prior session. Only link complete files. */
static NSString *fw_dxmt_save(NSData *data, NSString *suffix) {
  unsigned char digest[CC_SHA256_DIGEST_LENGTH];
  CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
  NSString *key = fw_dxmt_hex(digest, sizeof(digest));
  NSString *name = [key stringByAppendingString:suffix];
  int base = fw_dxmt_recipe_fd;
  struct stat st;
  if (fstatat(base, name.UTF8String, &st, AT_SYMLINK_NOFOLLOW) == 0)
    return S_ISREG(st.st_mode) && st.st_uid == geteuid() && st.st_nlink == 1 &&
           !(st.st_mode & 0077) && st.st_size == (off_t)data.length ? key : nil;
  const char *tmp = [NSUUID UUID].UUIDString.UTF8String;
  int fd = openat(base, tmp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
  if (fd < 0) return nil;
  size_t written = 0;
  while (written < data.length) {
    ssize_t count = write(fd, (const char *)data.bytes + written, data.length - written);
    if (count <= 0) break;
    written += count;
  }
  bool ok = close(fd) == 0 && written == data.length && linkat(base, tmp, base, name.UTF8String, 0) == 0;
  unlinkat(base, tmp, 0);
  return ok ? key : nil;
}

/* Keep the immutable dispatch data only until the serial writer has published
 * the library. Functions retain the small token, not the entire metallib. */
static void fw_dxmt_bind_library(id library, dispatch_data_t data) {
  if (!library || !data || !fw_dxmt_recording() || dispatch_data_get_size(data) > (16u << 20) ||
      dispatch_semaphore_wait(fw_dxmt_recipe_slots, DISPATCH_TIME_NOW)) return;
  NSMutableDictionary *token = [NSMutableDictionary dictionary];
  objc_setAssociatedObject(library, &fw_dxmt_library_key, token, OBJC_ASSOCIATION_RETAIN);
  dispatch_retain(data);
  dispatch_async(fw_dxmt_recipe_queue, ^{ @autoreleasepool {
    const void *bytes = NULL;
    size_t length = 0;
    dispatch_data_t mapped = dispatch_data_create_map(data, &bytes, &length);
    if (mapped && length >= 4 && !memcmp(bytes, "MTLB", 4)) {
      NSData *blob = [NSData dataWithBytesNoCopy:(void *)bytes length:length freeWhenDone:NO];
      token[@"lib"] = fw_dxmt_save(blob, @".metallib");
    }
    if (mapped) dispatch_release(mapped);
    dispatch_release(data);
    dispatch_semaphore_signal(fw_dxmt_recipe_slots);
  }});
}

static void fw_dxmt_bind_function(id library, id function) {
  if (!function || !fw_dxmt_recording()) return;
  id token = objc_getAssociatedObject(library, &fw_dxmt_library_key);
  if (token) objc_setAssociatedObject(function, &fw_dxmt_library_key, token, OBJC_ASSOCIATION_RETAIN);
}

/* Never wait on I/O on a draw thread. A full queue drops a sample rather than
 * stalling a game. Capture normal functions only, not function constants. */
static void fw_dxmt_emit(id<MTLFunction> primary, id<MTLFunction> fragment, NSDictionary *fields) {
  NSDictionary *a = objc_getAssociatedObject(primary, &fw_dxmt_library_key);
  NSDictionary *b = fragment ? objc_getAssociatedObject(fragment, &fw_dxmt_library_key) : nil;
  if (!a || (fragment && !b) || dispatch_semaphore_wait(fw_dxmt_recipe_slots, DISPATCH_TIME_NOW)) return;
  NSString *name = primary.name, *pixel = fragment.name;
  dispatch_async(fw_dxmt_recipe_queue, ^{ @autoreleasepool {
    if (a[@"lib"] && name.length && (!b || (b[@"lib"] && pixel.length))) {
      NSMutableDictionary *record = [NSMutableDictionary dictionaryWithDictionary:fields];
      record[@"version"] = @1;
      record[@"driver"] = fw_dxmt_recipe_driver;
      record[@"function"] = @{@"name": name, @"library": a[@"lib"]};
      if (b) record[@"fragment"] = @{@"name": pixel, @"library": b[@"lib"]};
      NSData *data = [NSJSONSerialization dataWithJSONObject:record options:NSJSONWritingSortedKeys error:NULL];
      if (data.length && data.length <= 16384) fw_dxmt_save(data, @".dxmtrecipe");
    }
    dispatch_semaphore_signal(fw_dxmt_recipe_slots);
  }});
}

static void fw_dxmt_capture_compute(MTLComputePipelineDescriptor *d, uint32_t buffers) {
  fw_dxmt_emit(d.computeFunction, nil, @{
    @"kind": @"compute", @"buffers": @(buffers), @"icb": @(d.supportIndirectCommandBuffers),
    @"multiple": @(d.threadGroupSizeIsMultipleOfThreadExecutionWidth)
  });
}

static void fw_dxmt_capture_render(MTLRenderPipelineDescriptor *d, uint32_t vertex, uint32_t pixel) {
  NSMutableArray *colors = [NSMutableArray array];
  for (unsigned i = 0; i < 8; ++i) {
    MTLRenderPipelineColorAttachmentDescriptor *a = d.colorAttachments[i];
    [colors addObject:@{
      @"format": @(a.pixelFormat), @"mask": @(a.writeMask), @"blend": @(a.blendingEnabled),
      @"rgb": @(a.rgbBlendOperation), @"alpha": @(a.alphaBlendOperation),
      @"srcRGB": @(a.sourceRGBBlendFactor), @"dstRGB": @(a.destinationRGBBlendFactor),
      @"srcAlpha": @(a.sourceAlphaBlendFactor), @"dstAlpha": @(a.destinationAlphaBlendFactor)
    }];
  }
  fw_dxmt_emit(d.vertexFunction, d.fragmentFunction, @{
    @"kind": @"render", @"buffers": @(vertex), @"icb": @(d.supportIndirectCommandBuffers),
    @"render": @{@"colors": colors, @"fragmentBuffers": @(pixel), @"depth": @(d.depthAttachmentPixelFormat),
                 @"stencil": @(d.stencilAttachmentPixelFormat), @"samples": @(d.rasterSampleCount),
                 @"coverage": @(d.alphaToCoverageEnabled), @"rasterize": @(d.rasterizationEnabled),
                 @"topology": @(d.inputPrimitiveTopology), @"partition": @(d.tessellationPartitionMode),
                 @"step": @(d.tessellationFactorStepFunction), @"winding": @(d.tessellationOutputWindingOrder),
                 @"factor": @(d.maxTessellationFactor)}
  });
}
'''


def apply(src):
    """Stage after the existing archive patch. Fail closed on bridge drift."""
    file = Path(src) / BRIDGE
    if not file.is_file() or file.is_symlink() or file.resolve() != file.absolute():
        raise ValueError('expected a private, non-redirected DXMT source export')
    text = file.read_text()
    if 'fw_dxmt_recording(' in text or 'fw_dxmt_archive_ensure_init(' not in text:
        raise ValueError('expected DXMT archive patch 0022, without a recipe adapter')

    def hook(function, anchor, addition):
        nonlocal text
        name = function + '(void *obj) {'
        if text.count(name) != 1:
            raise ValueError('unexpected DXMT bridge entry: ' + function)
        start = text.index(name)
        end = text.index('\n}', start)
        if text.count(anchor, start, end) != 1:
            raise ValueError('unexpected DXMT bridge body: ' + function)
        at = text.index(anchor, start, end)
        text = text[:at] + addition + '\n' + text[at:]

    hook('_MTLDevice_newLibrary', '  params->ret_error =',
         '  if (!err) fw_dxmt_bind_library((id)params->ret_library, (dispatch_data_t)params->data);')
    hook('_MTLLibrary_newFunction', '  [name release];', '  fw_dxmt_bind_function(library, (id)params->ret);')
    hook('_MTLDevice_newComputePipelineState', '  [descriptor release];', '''  if (use_fw_archive && params->ret_pso && !params->ret_error && fw_dxmt_recording())
    fw_dxmt_capture_compute(descriptor, info->immutable_buffers);''')
    hook('_MTLDevice_newRenderPipelineState', '  [descriptor release];', '''  if (use_fw_archive && params->ret_pso && !params->ret_error && !info->logic_operation_enabled && fw_dxmt_recording())
    fw_dxmt_capture_render(descriptor, info->immutable_vertex_buffers, info->immutable_fragment_buffers);''')
    marker = 'static NTSTATUS\n_MTLDevice_newLibrary(void *obj) {'
    if text.count(marker) != 1:
        raise ValueError('unexpected DXMT library declaration')
    file.write_text(text.replace(marker, RECORDER + '\n' + marker))

/* SPDX-License-Identifier: MIT */
/* CPU-only regression. Use the prepared Mesa build's kk_shader.c compiler
 * flags and include paths from compile_commands.json. Link with -Wl,-dead_strip,
 * libmesa_util.a, libvulkan_util.a, vk_to_mtl_map.c.o, kk_format.c.o and -lz.
 * Run once normally and again with FW_KK_PACK_MSL=0. */
#include <stddef.h>
#include <zlib.h>
#include "util/compress.h"

static unsigned packs, inflates;

static int
counted_compress(Bytef *out, uLongf *out_size, const Bytef *in, uLong in_size, int level)
{
   packs++;
   return compress2(out, out_size, in, in_size, level);
}

static bool
counted_inflate(const uint8_t *in, size_t in_size, uint8_t *out, size_t out_size)
{
   inflates++;
   return util_compress_inflate(in, in_size, out, out_size);
}

#define compress2 counted_compress
#define util_compress_inflate counted_inflate
#include "kk_shader.c"
#undef util_compress_inflate
#undef compress2

uint64_t
mtl_fw_stat_now(void)
{
   return 1;
}

void
mtl_fw_stat_add(enum mtl_fw_stat stat, uint64_t start, uint64_t bytes)
{
   (void)stat;
   (void)start;
   (void)bytes;
}

static void
check(bool ok, const char *what)
{
   if (!ok) {
      fprintf(stderr, "msl-packing: %s\n", what);
      exit(1);
   }
}

static void
init_msl(struct msl_compile_data *data, const char *name)
{
   char text[512];
   snprintf(text, sizeof(text), "%480svoid %s() {}", "", name);
   data->code = ralloc_strdup(NULL, text);
   data->entrypoint_name = ralloc_strdup(NULL, name);
}

static void
save(struct kk_shader *s, struct blob *out)
{
   blob_init(out);
   check(kk_shader_serialize(NULL, &s->vk, out), "serialize");
}

/* Build a single-stage cache record using the pre-packing layout, without
 * calling either of the driver's serialization helpers. */
static void
reference_fragment(struct kk_shader *s, struct blob *out)
{
   const struct msl_compile_data *msl = &s->msl_data[MESA_SHADER_FRAGMENT];
   const uint32_t name_size = strlen(msl->entrypoint_name) + 1;
   const uint32_t code_size = strlen(msl->code) + 1;

   blob_init(out);
   blob_write_bytes(out, &s->info, sizeof(s->info));
   blob_write_uint32(out, name_size);
   blob_write_uint32(out, code_size);
   blob_write_bytes(out, msl->entrypoint_name, name_size);
   blob_write_bytes(out, msl->code, code_size);
   check(!out->out_of_memory, "reference record");
}

static void
verify_and_free(struct kk_shader *s, struct blob *expected, unsigned packed_count)
{
   struct blob b;
   unsigned before = inflates;
   blob_init_fixed(&b, NULL, SIZE_MAX);
   check(kk_shader_serialize(NULL, &s->vk, &b) && b.size == expected->size,
         "size query");
   check(inflates == before, "inflated text just to get the size");
   save(s, &b);
   check(inflates - before == packed_count, "unexpected inflate count on write");
   check(b.size == expected->size && !memcmp(b.data, expected->data, b.size),
         "cache bytes changed");
   blob_finish(&b);
   blob_init_fixed(&b, expected->data, expected->size - 1);
   check(!kk_shader_serialize(NULL, &s->vk, &b), "accepted short buffer");
   blob_finish(expected);
   for (unsigned i = 0; i < MESA_SHADER_STAGES; i++)
      kk_msl_free(&s->msl_data[i]);
   kk_msl_free(&s->gs_main);
   kk_msl_free(&s->gs_count);
   kk_msl_free(&s->gs_pre);
}

int
main(void)
{
   const char *option = getenv("FW_KK_PACK_MSL");
   bool packing = !option || strcmp(option, "0");
   struct kk_shader vs = {.info.stage = MESA_SHADER_VERTEX, .vk.stage = MESA_SHADER_VERTEX};
   struct kk_shader gs = {.info.stage = MESA_SHADER_GEOMETRY, .vk.stage = MESA_SHADER_GEOMETRY};
   struct kk_shader fs = {.info.stage = MESA_SHADER_FRAGMENT, .vk.stage = MESA_SHADER_FRAGMENT};
   struct kk_shader *stages[] = {&vs, &gs, &fs};
   struct blob v, g, f;
   gs.info.gs.xfb = gs.info.gs.prefix_sum = true;
   init_msl(&vs.msl_data[MESA_SHADER_VERTEX], "vert");
   init_msl(&gs.msl_data[MESA_SHADER_GEOMETRY], "rast");
   init_msl(&gs.gs_main, "main_pass");
   init_msl(&gs.gs_count, "count");
   init_msl(&gs.gs_pre, "pre");
   init_msl(&fs.msl_data[MESA_SHADER_FRAGMENT], "frag");
   save(&gs, &g);
   reference_fragment(&fs, &f);

   const struct vk_graphics_pipeline_state state = {
      .rp = &(struct vk_render_pass_state){0},
      .ia = &(struct vk_input_assembly_state){0},
      .mv = &(struct vk_multiview_state){0},
   };
   gather_graphics_pipeline_create_info(&state, stages, ARRAY_SIZE(stages));
   save(&vs, &v);
   check(kk_pack_pipeline_msl(stages, ARRAY_SIZE(stages)), "pack linked MSL");
   check(packs == (packing ? 6 : 0), "unexpected compression count");
   check(!!gs.gs_count.packed == packing, "geometry kernel storage");

   /* Each stage must still serialize once the linked VS is gone. */
   verify_and_free(&vs, &v, packing ? 6 : 0);
   verify_and_free(&gs, &g, packing ? 4 : 0);
   verify_and_free(&fs, &f, packing ? 1 : 0);
   puts("msl-packing: ok");
   return 0;
}

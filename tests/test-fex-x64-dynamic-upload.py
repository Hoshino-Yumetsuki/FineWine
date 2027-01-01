#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Offline Neptune texture upload ordering, before and after 0008.

python3 -IB tests/test-fex-x64-dynamic-upload.py -v
FEX_NEPTUNE_SOURCE may name a different local checkout of the pinned source.
Only a temporary native C harness runs; no Wine, FEX, GPU or live reaper.
"""
import os
from pathlib import Path
import runpy
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
BUILD = runpy.run_path(str(ROOT / 'scripts/fex-x64/build-components.py'))
PIN = BUILD['NEPTUNE']
REPO = Path(os.environ.get('FEX_NEPTUNE_SOURCE', BUILD['LOCAL'] / PIN.path))
PATCHES = ROOT / 'patches/fex-darwin/neptune'
FIX = PATCHES / '0008-d3d11-dynamic-upload.patch'
GUEST = Path('mesa') / BUILD['DRIVER']
git = BUILD['PREP']['git']  # offline, no hooks, replacements or lazy fetches


def export(work):
    if git(REPO, 'rev-parse', '--verify', PIN.commit + '^{tree}') != PIN.tree:
        raise ValueError('unexpected Neptune tree')
    git(work, 'init', '-q', '--template=')
    git(REPO, 'archive', '--format=tar', '--output=' + str(work / 'guest.tar'), PIN.commit, GUEST)
    subprocess.run(['/usr/bin/tar', '-xf', 'guest.tar'], cwd=work, check=True)
    for patch in sorted(PATCHES.glob('*.patch')):
        if patch.name[:4] < '0008':
            git(work, 'apply', patch)


def block(text, start, end):
    i = text.index(start)
    return text[i:text.index(end, i)]


def compile_guest(work, name):
    guest = work / GUEST
    context = (guest / 'npt_overrides_d3d11_context.c').read_text()
    resource = (guest / 'npt_resource.c').read_text()
    ring = (guest / 'npt_ring.c').read_text()
    dispatch = (guest / 'npt_dispatch.c').read_text()
    # Compile the same functions twice, not a Python rewrite of the slot logic.
    # Only replace the transport, synchronous Map response and reaper worker.
    code = HARNESS.replace('/* completion */', block(ring, 'static inline bool\nnpt_ring_seqno_status(',
                                                    'void\nnpt_ring_wait_all('))
    code = code.replace('/* resource */', resource[resource.index('void\nnpt_d3d_map_ring_init('):])
    code = code.replace('/* dispatch */', block(dispatch, 'static void\nfill_unmap_cmd(', '/* D3D12 flavors:'))
    code = code.replace('/* context */', '\n'.join((
        block(context, 'static uint32_t\nnpt_d3d11_map_to_access_flags(', '\n\n/*'),
        block(context, 'static HRESULT\nctx_Map_texture(', 'static void\nctx_Unmap_buffer('),
        block(context, 'static void\nctx_Unmap_texture(', '\n\n/*'))))
    subprocess.run(['cc', '-std=c11', '-Wall', '-Werror', '-pthread', '-O2', '-I', guest,
                    '-x', 'c', '-', '-o', name], input=code, text=True, cwd=work, check=True, timeout=30)


@unittest.skipUnless((REPO / '.git').exists(), 'set FEX_NEPTUNE_SOURCE to a local pinned Neptune checkout')
class DynamicUpload(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        tmp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(tmp.cleanup)
        cls.work = Path(tmp.name).resolve()
        export(cls.work)
        compile_guest(cls.work, 'before')
        git(cls.work, 'apply', '--whitespace=error', FIX)
        compile_guest(cls.work, 'after')

    def check_case(self, case, binary='after', expected=0):
        p = subprocess.run([self.work / binary, case], cwd=self.work, capture_output=True, text=True, timeout=5)
        self.assertEqual(p.returncode, expected, p.stdout + p.stderr)
        return p.stdout.strip()

    def test_first_discard_order(self):
        self.assertEqual(self.check_case('order', 'before', 1), 'readback=22,22')
        self.assertEqual(self.check_case('order'), 'readback=11,22')

    def test_wrap_and_reclaim(self):
        self.check_case('wrap')

    def test_growth_failure_waits_for_zero_seqno(self):
        self.check_case('no-grow')

    def test_drop_texture_while_pool_still_owns_slots(self):
        self.check_case('release')

    def test_failed_publication(self):
        self.check_case('publish')

    def test_failed_sync_map(self):
        self.check_case('map-failure')

    def test_staging_stays_paired(self):
        for binary in ('before', 'after'):
            self.check_case('staging', binary)


HARNESS = r'''
#include <assert.h>
#include <inttypes.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#define NPT_COMMON_H
#define NPT_COM_H
#define unlikely(x) (x)
#define npt_log(...) ((void)fprintf(stderr, __VA_ARGS__))
typedef pthread_mutex_t mtx_t;
#define mtx_init(m,kind) pthread_mutex_init(m,NULL)
#define mtx_destroy pthread_mutex_destroy
#define mtx_lock pthread_mutex_lock
#define mtx_unlock pthread_mutex_unlock
#include "npt_transport_defs.h"
#include "npt_object.h"
#include "npt_shmem_pool.c"
#include "npt_resource.h"

struct npt_ring { uint32_t head, cursor, buffer_size; };
struct npt_device { struct npt_ring *ring; struct npt_renderer *renderer; struct npt_shmem_pool map_pool; };
struct npt_com_base { struct npt_object base; void *aux; void (*aux_destroy)(void *); };
static struct npt_ring commands = {.buffer_size = 65536}, primary;
static struct npt_ring *npt_com_self_ring(void *self) { return ((struct npt_com_base *)self)->base.instance_ring; }
#define npt_ring_load_head(r) ((r)->head)
#define npt_ring_seqno_now(r) ((r)->cursor)
/* completion */

enum { PITCH = 64, HEIGHT = 3, BYTES = PITCH * HEIGHT, MAX = 32 };
static struct npt_renderer_shmem *live[MAX];
static unsigned created, destroyed, waits, maps, pushed, retired;
static bool no_grow, fail_publish, fail_map;
static struct npt_cmd_unmap_resource queued[MAX];
static uint8_t seen[MAX];

static struct npt_renderer_shmem *allocate(struct npt_renderer *r, size_t size)
{
    if (no_grow) return NULL;
    struct npt_renderer_shmem *s = calloc(1, sizeof(*s));
    ++created;
    assert(s && created < MAX);
    npt_refcount_init(&s->refcount);
    s->res_id = created;
    s->size = size;
    s->mmap_ptr = calloc(1, size);
    assert(s->mmap_ptr);
    live[created] = s;
    return s;
}
static void destroy(struct npt_renderer *r, struct npt_renderer_shmem *s)
{
    assert(live[s->res_id] == s);
    for (unsigned i = retired; i < pushed; ++i) assert(queued[i].shmem_res_id != s->res_id);
    live[s->res_id] = NULL;
    free(s->mmap_ptr);
    free(s);
    ++destroyed;
}
#define shmem_reaper_unref npt_renderer_shmem_unref

/* Like the host, resolve the slot and read its bytes at consumption, NOT
 * when the guest writes the command. No scheduling or timeouts involved. */
static void consume(void)
{
    assert(retired < pushed);
    const struct npt_cmd_unmap_resource *cmd = &queued[retired];
    struct npt_renderer_shmem *s = live[cmd->shmem_res_id];
    assert(s && cmd->shmem_offset + cmd->byte_size <= s->size);
    const uint8_t *src = (uint8_t *)s->mmap_ptr + cmd->shmem_offset;
    for (unsigned i = 1; i < BYTES; ++i) assert(src[i] == src[0]);
    seen[retired++] = src[0];
    commands.head += sizeof(*cmd);
}
static void drain(void) { while (retired < pushed) consume(); }
static uint32_t npt_ring_wait_seqno(struct npt_ring *ring, uint32_t seqno)
{
    assert(ring == &commands);
    ++waits;
    while (!npt_ring_seqno_status(ring, seqno)) consume();
    return 0; /* The real API returns an iteration count, not a success flag. */
}
/* resource */

static bool npt_ring_submit_raw_seqno(struct npt_ring *ring, const void *data, uint32_t len, uint32_t *seqno)
{
    const struct npt_cmd_unmap_resource *cmd = data;
    assert(ring == &commands && len == sizeof(*cmd) && pushed < MAX);
    assert(cmd->header.cmd_type == NPT_TRANSPORT_CMD_TYPE(NPT_TRANSPORT_SUBGROUP_RESOURCE,
                                                         NPT_TRANSPORT_RESOURCE_UNMAP));
    assert(!cmd->header.cmd_flags && cmd->context_id == 41 && cmd->resource_id == 42);
    assert(!cmd->subresource && cmd->byte_size == BYTES);
    if (!fail_publish) {
        queued[pushed++] = *cmd;
        ring->cursor += len;
    }
    if (seqno) *seqno = ring->cursor; /* even a failed reservation can return the cursor */
    return !fail_publish;
}
static bool npt_ring_submit_raw(struct npt_ring *ring, const void *data, uint32_t len)
{
    return npt_ring_submit_raw_seqno(ring, data, len, NULL);
}
/* dispatch */
static HRESULT npt_dispatch_resource_map(struct npt_ring *ring, uint64_t ctx, uint64_t id, uint32_t sub,
        uint32_t access, uint32_t flags, uint32_t rid, uint64_t size, uint32_t h, uint32_t d,
        uint32_t offset, uint32_t *row, uint32_t *depth)
{
    assert(ring == &commands && ctx == 41 && id == 42 && !sub && !flags);
    assert(live[rid] && offset + size <= live[rid]->size && h == HEIGHT && d == 1);
    drain();
    ++maps;
    if (fail_map) return NPT_E_FAIL;
    *row = PITCH;
    *depth = BYTES;
    return NPT_S_OK;
}
/* context */

static struct npt_com_base ctx = {.base = {.id = 41, .instance_ring = &commands}};
static struct npt_com_base tex = {.base = {.id = 42}};
static struct npt_d3d11_texture *t;
static struct npt_d3d_map_ring *slots;
static void write_texture(D3D11_MAP mode, uint8_t value)
{
    D3D11_MAPPED_SUBRESOURCE map = {0};
    assert(ctx_Map_texture(&ctx, t, 0, mode, 0, &map) == NPT_S_OK);
    assert(map.pData && map.RowPitch == PITCH && map.DepthPitch == BYTES);
    memset(map.pData, value, BYTES);
    ctx_Unmap_texture(&ctx, t);
    assert(!npt_d3d11_texture_get_is_mapped(t));
}

int main(int argc, char **argv)
{
    assert(argc == 2);
    const char *test = argv[1];
    const bool staging = !strcmp(test, "staging");
    struct npt_renderer renderer = {.shmem_ops = {.create = allocate, .destroy = destroy}};
    struct npt_device dev = {.ring = &primary, .renderer = &renderer};
    npt_shmem_pool_init(&dev.map_pool, !strcmp(test, "no-grow") ? 1024 : 2048);
    tex.base.device = &dev;
    tex.aux = calloc(1, sizeof(struct npt_d3d11_texture_aux));
    npt_d3d11_texture_aux_init(&tex, &dev, tex.base.id);
    t = npt_d3d11_texture_cast(&tex);
    slots = &((struct npt_d3d11_texture_aux *)tex.aux)->map_ring;
    npt_d3d11_texture_set_desc(t, &(struct npt_d3d11_texture_desc){
        .format = DXGI_FORMAT_R8G8B8A8_UNORM, .width = 13, .height = HEIGHT,
        .usage = staging ? D3D11_USAGE_STAGING : D3D11_USAGE_DYNAMIC,
        .cpu_access_flags = D3D11_CPU_ACCESS_WRITE});
    int result = 0;
    if (!strcmp(test, "order")) {
        write_texture(D3D11_MAP_WRITE_DISCARD, 0x11);
        write_texture(D3D11_MAP_WRITE_DISCARD, 0x22);
        assert(maps == 1 && pushed == 2 && !retired && !waits);
        assert(!queued[0].access_flags && queued[1].access_flags == (NPT_MAP_ACCESS_WRITE | NPT_MAP_ACCESS_DISCARD));
        assert(queued[0].shmem_res_id == queued[1].shmem_res_id);
        drain();
        printf("readback=%02x,%02x\n", seen[0], seen[1]);
        result = seen[0] != 0x11 || seen[1] != 0x22;
    } else if (!strcmp(test, "wrap") || !strcmp(test, "no-grow")) {
        commands.head = commands.cursor = 0u - (uint32_t)sizeof(queued[0]);
        write_texture(D3D11_MAP_WRITE_DISCARD, 1);
        assert(slots->slots[0].in_flight && slots->slots[0].pending_seqno == 0);
        assert(slots->slots[0].pending_ring == &commands);
        no_grow = !strcmp(test, "no-grow");
        const unsigned cap = no_grow ? 1 : NPT_D3D_MAP_SLOT_MAX;
        for (unsigned i = 1; i <= cap * 2; ++i) {
            write_texture(D3D11_MAP_WRITE_DISCARD, i + 1);
            assert(waits == (i >= cap ? i + 1 - cap : 0) && retired == waits);
        }
        assert(slots->active_count == cap && maps == 1 && pushed == cap * 2 + 1);
        assert(!destroyed && (no_grow ? created == 1 : created > 1));
        drain();
        for (unsigned i = 0; i < pushed; ++i) assert(seen[i] == i + 1);
    } else if (!strcmp(test, "release")) {
        /* A slot ref is not the pool's own ref. Drop the wrapper with
         * both Unmaps queued in one live pool; neither may be lost. */
        write_texture(D3D11_MAP_WRITE_DISCARD, 0x11);
        write_texture(D3D11_MAP_WRITE_DISCARD, 0x22);
        assert(created == 1 && pushed == 2 && !retired);
        tex.aux_destroy(tex.aux);
        tex.aux = NULL;
        assert(!destroyed && atomic_load(&dev.map_pool.shmem->refcount.count) == 1);
        drain();
        assert(seen[0] == 0x11 && seen[1] == 0x22);
    } else if (!strcmp(test, "publish")) {
        for (unsigned i = 0; i < 2; ++i) {
            fail_publish = true;
            write_texture(D3D11_MAP_WRITE_DISCARD, 0xee);
            assert(pushed == i && !slots->slots[slots->current_slot].in_flight);
            assert(!npt_d3d11_texture_get_cached_row_pitch(t) && !npt_d3d11_texture_get_cached_depth_pitch(t));
            fail_publish = false;
            write_texture(D3D11_MAP_WRITE_DISCARD, 0x11 + i);
            assert(maps == i + 2 && pushed == i + 1 && !queued[i].access_flags);
        }
        drain();
        assert(seen[0] == 0x11 && seen[1] == 0x12);
    } else if (!strcmp(test, "map-failure")) {
        D3D11_MAPPED_SUBRESOURCE map = {0};
        fail_map = true;
        assert(ctx_Map_texture(&ctx, t, 0, D3D11_MAP_WRITE_DISCARD, 0, &map) == NPT_E_FAIL);
        assert(!map.pData && !slots->is_mapped && !slots->slots[0].in_flight && !pushed);
        fail_map = false;
        write_texture(D3D11_MAP_WRITE_DISCARD, 0x11);
        assert(maps == 2 && pushed == 1 && !queued[0].access_flags);
        drain();
    } else if (staging) {
        write_texture(D3D11_MAP_WRITE, 0x11);
        write_texture(D3D11_MAP_WRITE, 0x22);
        assert(maps == 2 && waits == 0 && !queued[0].access_flags && !queued[1].access_flags);
        assert(slots->active_count == 1 && !slots->slots[0].in_flight);
        drain();
        assert(seen[0] == 0x11 && seen[1] == 0x22);
    } else return 2;
    assert(pushed == retired);
    if (tex.aux) tex.aux_destroy(tex.aux);
    npt_shmem_pool_fini(&renderer, &dev.map_pool);
    assert(created && created == destroyed);
    return result;
}
'''

if __name__ == '__main__':
    unittest.main()

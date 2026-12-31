/* SPDX-License-Identifier: MIT
 * Native Darwin LKD regression and A/B benchmark. Run with mm-watch.py.
 * Real host mappings and page permissions; only the JIT invalidation sink is a fake. */
#include <fcntl.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#include "fake_engine.h"
#include "lkd_fs.h"
#include "lkd_mm_watch.h"
#include "mm_priv.h"
#include "vfs.h"

#define CHECK(expr) do { if (!(expr)) { fprintf(stderr, "mm-watch:%d: %s\n", __LINE__, #expr); exit(1); } } while (0)
#define RW (LX_PROT_READ | LX_PROT_WRITE)
#define RX (LX_PROT_READ | LX_PROT_EXEC)
#define SH (LX_MAP_SHARED | LX_MAP_FIXED)
#define PRIVATE (LX_MAP_PRIVATE | LX_MAP_ANONYMOUS | LX_MAP_FIXED)
#define MiB (1ull << 20)
#define HP (4 * GP)

static lkd_task *task;
static lkd_mm *mm;
static uint64_t start;
static lkd_fdobj *file, *reopened, *other;

static uint64_t ns(void)
{
    struct timespec ts;
    CHECK(!clock_gettime(CLOCK_MONOTONIC, &ts));
    return (uint64_t)ts.tv_sec * 1000000000ull + ts.tv_nsec;
}

static lkd_fdobj *backing(lkd_fdobj **second)
{
    char path[] = "mm-watch.XXXXXX";
    int fd = mkstemp(path), fd2 = second ? open(path, O_RDWR) : -1;
    lkd_fdobj *o = NULL;
    CHECK(fd >= 0 && !unlink(path));
    CHECK(!ftruncate(fd, 1024 * MiB));
    CHECK(!lkd_fs_wrap_host_fd(fd, LX_O_RDWR, NULL, &o));
    if (second) CHECK(fd2 >= 0 && !lkd_fs_wrap_host_fd(fd2, LX_O_RDWR, NULL, second));
    return o;
}

static void setup(void)
{
    task->mm = mm = lkd_mm_create();
    CHECK(mm && mm_hps == HP && lkd_mm_window_size() >= 3072 * MiB);
    start = lkd_mm_window_guest_lo() + 16 * MiB;
    fake_engine_reset();
}

static void teardown(void)
{
    CHECK(!vt_check(&mm->vt));
    lkd_mm_put(mm);
    task->mm = mm = NULL;
}

static void map_at(uint64_t addr, uint64_t len, int prot, int flags, lkd_fdobj *o, uint64_t off)
{
    int64_t result = lkd_mm_map(mm, addr, len, prot, flags, o, off, NULL);
    if (result != (int64_t)addr) fprintf(stderr, "map %#llx + %#llx off %#llx: %lld\n", addr, len, off, result);
    CHECK(result == (int64_t)addr);
}

static void unmap(uint64_t addr, uint64_t len) { CHECK(!lkd_mm_unmap(mm, addr, len)); }
static void watch(uint64_t addr, uint64_t len) { CHECK(!lkd_mm_watch_code(addr, len)); }

static int protection(uint64_t addr)
{
    mach_vm_address_t p = (uintptr_t)lkd_g2h(addr), original = p;
    mach_vm_size_t size;
    vm_region_basic_info_data_64_t info;
    mach_msg_type_number_t n = VM_REGION_BASIC_INFO_COUNT_64;
    mach_port_t port = MACH_PORT_NULL;
    CHECK(mach_vm_region(mach_task_self(), &p, &size, VM_REGION_BASIC_INFO_64,
                         (vm_region_info_t)&info, &n, &port) == KERN_SUCCESS);
    if (port != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), port);
    CHECK(p <= original && p + size > original);
    return info.protection & (VM_PROT_READ | VM_PROT_WRITE);
}

static int invalidated(uint64_t addr)
{
    int hits = 0;
    CHECK(fake_invalidate_count <= 16);
    for (int i = 0; i < fake_invalidate_count; ++i)
        if (fake_inval_start[i] == HP_DOWN(addr) && fake_inval_len[i] == HP) ++hits;
    return hits;
}

/* Split VMAs in one private region instead of allocating thousands of backing files. */
static void fragment(unsigned n)
{
    if (!n) return;
    map_at(start, n * GP, RW, PRIVATE, NULL, 0);
    for (unsigned i = 0; i < n; i += 2) CHECK(!lkd_mm_protect(mm, start + i * GP, GP, LX_PROT_READ));
    CHECK(mm->vt.n == n);
}

static void aliases(void)
{
    setup();
    fragment(4096);
    const uint64_t code = start + 256 * MiB, len = 8 * HP;
    uint64_t a[12];
    map_at(code, len, RX, SH, file, 0);
    watch(code + 3 * HP - 1, 2); /* one translated range straddles a host boundary */
    for (unsigned i = 0; i < 12; ++i) {
        a[i] = code + (i + 1) * MiB;
        /* Both signs of displacement; distinct open descriptions of the same inode. */
        if (i & 1) a[i] = code - (i + 1) * MiB;
        map_at(a[i], len, RW, SH, i & 1 ? reopened : file, 0);
        for (unsigned j = 0; j < 8; ++j) {
            int watched = j == 2 || j == 3;
            CHECK(lkd_mm_code_watched(a[i] + j * HP) == watched);
            CHECK(protection(a[i] + j * HP) == (watched ? VM_PROT_READ : VM_PROT_READ | VM_PROT_WRITE));
        }
    }
    CHECK(!lkd_mm_code_write_fault(code + 2 * HP)); /* RX stays RX */
    fake_engine_reset();
    CHECK(lkd_mm_code_write_fault(a[5] + 2 * HP + 9) == 1);
    CHECK(fake_invalidate_count == 13 && invalidated(code + 2 * HP) == 1);
    for (unsigned i = 0; i < 12; ++i) {
        CHECK(invalidated(a[i] + 2 * HP) == 1);
        CHECK(!lkd_mm_code_watched(a[i] + 2 * HP) && lkd_mm_code_watched(a[i] + 3 * HP));
        CHECK(protection(a[i] + 2 * HP) & VM_PROT_WRITE);
    }
    *(volatile uint8_t *)lkd_g2h(a[5] + 2 * HP + 9) = 73;
    CHECK(*(volatile uint8_t *)lkd_g2h(code + 2 * HP + 9) == 73);
    CHECK(protection(code + 2 * HP) == VM_PROT_READ);
    fake_engine_reset();
    lkd_mm_file_written(file, 3 * HP, 1);
    CHECK(!lkd_mm_code_watched(code + 3 * HP) && invalidated(code + 3 * HP) == 1);
    teardown();
}

/* Run a competing operation while the first invalidation is still in the
 * engine. The worker finishes before we record the callback: no sleeps or
 * concurrent access to the recording fake. Inspect the actual VM rights. */
enum overlap { NONE, WRITER, REWATCH, NEW_VIEW, REPLACE_VIEW };
static enum overlap overlap;
static uint64_t writer, alias, code;
static unsigned early_writes;

#ifdef MM_WATCH_FAULTS
/* Observe the exact instant another compiler could take the lock-free path.
 * Protect real mappings, refusing the last protection in the rollback case. */
static int arming, arm_calls, refuse_last;
static uint64_t refuse_alias;
static int exposed;
int mm_watch_protect(uint64_t addr, uint64_t len, int prot)
{
    if (refuse_alias && addr == refuse_alias && !(prot & VM_PROT_WRITE)) {
        refuse_alias = 0;
        exposed = protection(addr) & VM_PROT_WRITE;
        return -LX_ENOMEM;
    }
    if (arming && !(prot & VM_PROT_WRITE)) {
        CHECK(!lkd_mm_code_watched(code) && !lkd_mm_code_watched(writer) && !lkd_mm_code_watched(alias));
        if (++arm_calls == 3 && refuse_last) return -LX_ENOMEM;
    }
    return mm_host_protect(addr, len, prot);
}

static void publication(void)
{
    setup();
    code = start;
    writer = code + MiB;
    alias = writer + MiB;
    map_at(code, HP, RX, SH, file, 0);
    map_at(writer, HP, RW, SH, reopened, 0);
    map_at(alias, HP, RW, SH, file, 0);
    arming = refuse_last = 1;
    CHECK(lkd_mm_watch_code(code, 1) == -LX_ENOMEM && arm_calls == 3);
    CHECK(!lkd_mm_code_watched(code) && !lkd_mm_code_watched(writer) && !lkd_mm_code_watched(alias));
    CHECK((protection(writer) & VM_PROT_WRITE) && (protection(alias) & VM_PROT_WRITE));
    arm_calls = refuse_last = 0;
    watch(code, 1);
    watch(writer, 1);
    CHECK(arm_calls == 3);
    arming = 0;
    CHECK(lkd_mm_code_watched(code) && lkd_mm_code_watched(writer) && lkd_mm_code_watched(alias));
    CHECK(protection(writer) == VM_PROT_READ && protection(alias) == VM_PROT_READ);
    CHECK(lkd_mm_code_write_fault(alias) == 1 && invalidated(code));
    teardown();
    puts("mm-watch: publish only after all protections succeed PASS");
}

static void late_alias(uint64_t len)
{
    setup();
    fragment(128);
    code = start + 16 * MiB;
    writer = code + MiB;
    map_at(code, len, RX, SH, file, 0);
    watch(code, len);
    refuse_alias = HP_DOWN(writer + len - 1);
    CHECK(lkd_mm_map(mm, writer, len, RW, SH, reopened, 0, NULL) == -LX_ENOMEM);
    CHECK(!refuse_alias && !exposed && !vt_find(&mm->vt, writer));
    watch(code, len);
    for (uint64_t off = 0; off < len; off += HP) {
        CHECK(lkd_mm_code_watched(code + off) && !lkd_mm_code_watched(writer + off));
        CHECK(!(protection(writer + off) & VM_PROT_WRITE));
    }
    map_at(writer, len, RW, SH, reopened, 0);
    CHECK(lkd_mm_code_watched(writer) && protection(writer) == VM_PROT_READ);
    fake_engine_reset();
    CHECK(lkd_mm_code_write_fault(writer) == 1 && invalidated(code));
    teardown();
}

static void late_remap(int move)
{
    setup();
    code = start;
    writer = code + MiB;
    uint64_t dst = move ? writer + MiB : writer;
    unsigned flags = move ? LX_MREMAP_MAYMOVE | LX_MREMAP_FIXED : 0;
    map_at(code, 2 * HP, RX, SH, file, 0);
    map_at(writer, HP, RW, SH, reopened, 0);
    watch(code, 2 * HP);
    refuse_alias = dst + HP;
    CHECK(lkd_mm_remap(mm, writer, HP, 2 * HP, flags, dst) == -LX_ENOMEM);
    CHECK(!refuse_alias && !exposed && !vt_find(&mm->vt, dst + HP));
    CHECK(vt_find(&mm->vt, writer) && vt_find(&mm->vt, writer)->end == writer + HP);
    CHECK(!move || (!vt_find(&mm->vt, dst) && !lkd_mm_code_watched(dst)));
    watch(code, 2 * HP);
    CHECK(lkd_mm_code_watched(writer) && protection(writer) == VM_PROT_READ);
    CHECK(lkd_mm_remap(mm, writer, HP, 2 * HP, flags, dst) == (int64_t)dst);
    CHECK(lkd_mm_code_watched(dst + HP) && protection(dst + HP) == VM_PROT_READ);
    fake_engine_reset();
    CHECK(lkd_mm_code_write_fault(dst + HP) == 1 && invalidated(code + HP));
    teardown();
}
#endif

static void *second_writer(void *unused)
{
    CHECK(lkd_mm_code_write_fault(writer + 8) == 1);
    if ((protection(writer) & VM_PROT_WRITE) && !invalidated(code)) {
        fputs("second writer could store before invalidation\n", stderr);
        ++early_writes;
    }
    return NULL;
}

static void during_invalidation(uint64_t addr, uint64_t len)
{
    enum overlap action = overlap;
    overlap = NONE;
    if (action == WRITER) {
        pthread_t thread;
        CHECK(!pthread_create(&thread, NULL, second_writer, NULL));
        CHECK(!pthread_join(thread, NULL));
    } else if (action != NONE && (protection(alias) & VM_PROT_WRITE)) {
        fputs("a shared view could store before invalidation\n", stderr);
        ++early_writes;
    }
    fake_engine_ops.invalidate_code(addr, len);
    if (action == REWATCH) watch(code, 1);
    if (action == NEW_VIEW) map_at(alias + MiB, HP, RW, SH, reopened, 0);
    if (action == REPLACE_VIEW) map_at(alias, HP, RW, SH, other, 0);
}

static void ordering(void)
{
    alarm(10);
    setup();
    writer = code = start;
    map_at(writer, HP, RW, PRIVATE, NULL, 0);
    watch(code, 1);
    fake_engine_reset();
    overlap = WRITER;
    CHECK(lkd_mm_code_write_fault(writer) == 1);
    CHECK(invalidated(code) && (protection(writer) & VM_PROT_WRITE));
    teardown();

    for (enum overlap action = REWATCH; action <= REPLACE_VIEW; action++) {
        setup();
        writer = start;
        code = writer + MiB;
        alias = code + MiB;
        map_at(writer, HP, RW, SH, file, 0);
        map_at(code, HP, RX, SH, file, 0);
        map_at(alias, HP, RW, SH, reopened, 0);
        watch(code, 1);
        if (action == REPLACE_VIEW) {
            map_at(alias + MiB, HP, RX, SH, other, 0);
            watch(alias + MiB, 1);
        }
        fake_engine_reset();
        overlap = action;
        CHECK(lkd_mm_code_write_fault(writer) == 1);
        CHECK(invalidated(code));
        if (action == REPLACE_VIEW) {
            /* The old flush must not reopen a new view of unrelated translated bytes. */
            CHECK(lkd_mm_code_watched(alias) && protection(alias) == VM_PROT_READ);
            fake_engine_reset();
            CHECK(lkd_mm_code_write_fault(alias) == 1);
            CHECK(invalidated(alias + MiB) && !invalidated(code));
            CHECK(protection(alias) & VM_PROT_WRITE);
            *(volatile uint8_t *)lkd_g2h(alias) = 92;
            CHECK(*(volatile uint8_t *)lkd_g2h(alias + MiB) == 92);
            CHECK(lkd_mm_code_write_fault(writer) == 1);
            CHECK(invalidated(code) && !lkd_mm_code_watched(writer));
            teardown();
            continue;
        }
        CHECK(protection(writer) == VM_PROT_READ && protection(alias) == VM_PROT_READ);
        if (action == NEW_VIEW) CHECK(protection(alias + MiB) == VM_PROT_READ);
        fake_engine_reset();
        CHECK(lkd_mm_code_write_fault(alias) == 1);
        CHECK(invalidated(code) && (protection(writer) & VM_PROT_WRITE));
        *(volatile uint8_t *)lkd_g2h(writer) = 81;
        CHECK(*(volatile uint8_t *)lkd_g2h(code) == 81);
        CHECK(protection(code) == VM_PROT_READ);
        if (action == NEW_VIEW) CHECK(protection(alias + MiB) & VM_PROT_WRITE);
        teardown();
    }
    alarm(0);
    CHECK(!early_writes);
    puts("mm-watch: overlapping writer, retranslation, late and replacement views PASS");
}

static void holes(void)
{
    setup();
    fragment(256);
    uint64_t a = start + 64 * MiB, b = a + 4 * MiB;
    map_at(a, 10 * HP, RX, SH, file, 0);
    CHECK(!lkd_mm_protect(mm, a + HP + GP, GP, LX_PROT_READ));
    watch(a + 2 * HP - 1, 2);
    /* Same addresses, but the object, placement, or sharing changed. All are
     * watched: a bitmap-only shortcut would incorrectly protect the new view. */
    unmap(a + 3 * HP, 4 * HP);
    map_at(a + 3 * HP, HP, RX, SH, other, 3 * HP);
    map_at(a + 4 * HP, HP, RX, SH, file, 20 * HP);
    map_at(a + 5 * HP, HP, RX, LX_MAP_PRIVATE | LX_MAP_FIXED, file, 5 * HP);
    watch(a + 3 * HP, 3 * HP);
    watch(a + 7 * HP, 1);
    map_at(b, 8 * HP, RW, SH, reopened, HP);
    for (unsigned i = 0; i < 8; i++) CHECK(lkd_mm_code_watched(b + i * HP) == (i == 0 || i == 1 || i == 6));
    unmap(b, 8 * HP);
    unmap(a, 10 * HP);
    map_at(a, 10 * HP, RW, SH, other, 0);
    watch(a, 10 * HP);
    map_at(b, 10 * HP, RW, SH, file, 0);
    for (int i = 0; i < 10; ++i) CHECK(!lkd_mm_code_watched(b + i * HP));
    unmap(b, 10 * HP);
    map_at(b, 10 * HP, RW, SH, other, 0);
    for (int i = 0; i < 10; ++i) CHECK(lkd_mm_code_watched(b + i * HP));
    teardown();
}

static void edges(void)
{
    setup();
    fragment(128);
    uint64_t a = start + 32 * MiB, b = a + 16 * MiB;
    map_at(a + GP, 5 * HP - 2 * GP, RX, SH, file, GP);
    watch(a + GP, 1);
    watch(a + 2 * HP + GP, 1);
    watch(a + 4 * HP + GP, 1);
    map_at(b + GP, 5 * HP - 2 * GP, RW, SH, reopened, GP);
    for (unsigned i = 0; i < 5; ++i) CHECK(lkd_mm_code_watched(b + i * HP + GP) == !(i & 1));
    /* A first/last partial mapping can be the source of a full interior watch. */
    unmap(b + GP, 5 * HP - 2 * GP);
    CHECK(lkd_mm_map(mm, b, 5 * HP, RW, SH, file, 0, "mm-watch.dll") == (int64_t)b);
    CHECK(lkd_mm_code_watched(b) && lkd_mm_code_watched(b + 4 * HP));
    CHECK(!lkd_mm_protect(mm, b + 2 * HP + GP, GP, 0));
    CHECK(!protection(b + 2 * HP));
    CHECK(!lkd_mm_code_write_fault(b + 2 * HP + GP));
    CHECK(lkd_mm_code_watched(a + 2 * HP));
    CHECK(!lkd_mm_protect(mm, b + 2 * HP + GP, GP, RW));
    CHECK(protection(b + 2 * HP) == VM_PROT_READ);
    CHECK(lkd_mm_code_write_fault(b + 2 * HP + GP));
    CHECK(!lkd_mm_code_watched(a + 2 * HP));
    teardown();
}

static void churn(void)
{
    setup();
    fragment(1024);
    uint64_t a = start + 128 * MiB, b = a + 16 * MiB;
    map_at(a, 128 * HP, RX, SH, file, 0);
    for (int i = 0; i < 128; ++i) {
        if (i & 1) CHECK(!lkd_mm_protect(mm, a + i * HP, HP, LX_PROT_READ));
        if (i % 3 == 0) watch(a + i * HP, 1);
    }
    for (unsigned k = 0; k < 256; ++k) {
        uint64_t dst = b + k * 16 * HP;
        unsigned off = (k * 37) % 119;
        map_at(dst, 9 * HP, RW, SH, k & 1 ? reopened : file, off * HP);
        for (unsigned i = 0; i < 9; ++i) CHECK(lkd_mm_code_watched(dst + i * HP) == ((off + i) % 3 == 0));
        unmap(dst, 9 * HP);
        CHECK(!lkd_mm_code_watched(dst));
    }
    /* More than 32 fragments containing watched pages: no truncation. */
    map_at(b, 128 * HP, RW, SH, reopened, 0);
    for (int i = 0; i < 128; ++i) CHECK(lkd_mm_code_watched(b + i * HP) == (i % 3 == 0));
    teardown();
}

static void window_edges(void)
{
    setup();
    fragment(256);
    /* Projecting 64 MiB onto these one-page placements crosses the window
     * boundary on each side. Only the live pages may supply watch bits. */
    uint64_t low = lkd_mm_window_guest_lo() + MiB;
    uint64_t high = lkd_mm_window_guest_hi() - HP;
    uint64_t dst = start + 256 * MiB;
    map_at(low, HP, RX, SH, file, 32 * MiB);
    map_at(high, HP, RX, SH, file, HP);
    watch(low, 1);
    watch(high, 1);
    map_at(dst, 64 * MiB, RW, SH, reopened, 0);
    for (uint64_t i = 0; i < 64 * MiB; i += HP)
        CHECK(lkd_mm_code_watched(dst + i) == (i == HP || i == 32 * MiB));
    teardown();
}

static int64_t syscall3(unsigned nr, uint64_t a, uint64_t b, uint64_t c)
{
    lkd_sysreq r = { nr, { a, b, c } };
    return lkd_dispatch(task, &r);
}

static void other_backings(void)
{
    setup();
    fragment(256);
    uint64_t a = start + 128 * MiB, b = a + 16 * MiB;
    int64_t id = syscall3(LKD_NR_shmget, 0, 3 * HP, 01000 | 0600);
    CHECK(id >= 0);
    CHECK(syscall3(LKD_NR_shmat, id, a, 0) == (int64_t)a);
    watch(a + HP, 2);
    CHECK(syscall3(LKD_NR_shmat, id, b, 0) == (int64_t)b);
    CHECK(!syscall3(LKD_NR_shmctl, id, 0, 0)); /* IPC_RMID */
    CHECK(lkd_mm_code_watched(b + HP) && !lkd_mm_code_watched(b));
    fake_engine_reset();
    CHECK(lkd_mm_code_write_fault(b + HP) && invalidated(a + HP));
    CHECK(!syscall3(LKD_NR_shmdt, a, 0, 0) && !syscall3(LKD_NR_shmdt, b, 0, 0));
    map_at(a, HP, RW, SH | LX_MAP_ANONYMOUS, NULL, 0);
    watch(a, 1);
    map_at(b, HP, RW, SH | LX_MAP_ANONYMOUS, NULL, 0);
    CHECK(!lkd_mm_code_watched(b) && (protection(b) & VM_PROT_WRITE));
    unmap(a, HP);
    unmap(b, HP);

    /* Nonzero memfd host bias, with an interior alias at a different guest file offset. */
    task->fdt = lkd_fdtable_new();
    task->fsctx = lkd_fsctx_new();
    int64_t fd = syscall3(LKD_NR_memfd_create, (uintptr_t)"watch", LX_MFD_CLOEXEC, 0);
    CHECK(fd >= 0 && !syscall3(LKD_NR_ftruncate, fd, 6 * HP, 0));
    lkd_fdobj *o = lkd_fd_get(task, (int)fd, NULL);
    CHECK(o);
    map_at(a + 3 * GP, 4 * HP, RX, SH, o, 0);
    CHECK(vt_find(&mm->vt, a + 3 * GP)->bk->hbias == 3 * GP);
    watch(a + 2 * HP - 1, 2);
    map_at(b, 3 * HP, RW, SH, o, GP);
    CHECK(lkd_mm_code_watched(b) && lkd_mm_code_watched(b + HP) && !lkd_mm_code_watched(b + 2 * HP));
    fake_engine_reset();
    CHECK(lkd_mm_code_write_fault(b + HP) && invalidated(a + 2 * HP));
    CHECK(lkd_mm_code_watched(a + HP) && !lkd_mm_code_watched(a + 2 * HP));
    lkd_fdobj_put(o);
    lkd_fdtable_put(task->fdt);
    task->fdt = NULL;
    lkd_fsctx_put(task->fsctx);
    task->fsctx = NULL;
    teardown();
}

#ifdef MM_WATCH_FAULTS
/* Only the separate vma.c fault-injection object redirects realloc here. */
static int fail_growth;
void *mm_watch_realloc(void *ptr, size_t size)
{
    if (fail_growth) { fail_growth = 0; return NULL; }
    return realloc(ptr, size);
}

static void missing_index(void)
{
    setup();
    fragment(128);
    uint64_t a = start + 128 * MiB, b = a + 16 * MiB;
    fail_growth = 1;
    map_at(a, 3 * HP, RX, SH, file, 0);
    CHECK(!fail_growth && !mm->vt.nviews);
    watch(a, 3 * HP);
    map_at(b + GP, 3 * HP - 2 * GP, RW, SH, reopened, GP);
    for (int i = 0; i < 3; ++i) {
        CHECK(lkd_mm_code_watched(b + i * HP));
        fake_engine_reset();
        CHECK(lkd_mm_code_write_fault(b + i * HP + GP));
        CHECK(!lkd_mm_code_watched(a + i * HP) && invalidated(a + i * HP) == 1);
    }
    teardown();
    puts("mm-watch: forced placement allocation failure PASS");
}

/* Deterministically reuse the same allocation for another inode at the old
 * placement. A fresh description of that inode must still find the view. */
static void recycled_backing(void)
{
    vtree tree;
    vt_init(&tree, 0);
    struct mm_backing backing = { .kind = MB_FILE, .file = file, .ino = 1 };
    mm_vma v = { .start = HP, .end = HP * 2, .vflags = VF_HOSTSHARED, .bk = &backing };
    vt_insert(&tree, &v);
    vt_remove(&tree, &v);
    backing.file = other;
    backing.ino = 2;
    vt_insert(&tree, &v);
    struct mm_backing lookup = { .kind = MB_FILE, .ino = 2, .file = reopened };
    unsigned hits = 0;
    for (uint32_t i = 0; i < tree.nviews; ++i)
        if (tree.views[i].base == HP && vt_view_same_object(&tree.views[i], &lookup)) ++hits;
    CHECK(hits == 1 && !vt_check(&tree));
    vt_remove(&tree, &v);
    free(tree.views);
    puts("mm-watch: recycled backing identity PASS");
}
#endif

static void bench(const char *name, unsigned fragments, unsigned aliases, unsigned pages, unsigned edge,
                  unsigned iterations)
{
    setup();
    fragment(fragments);
    uint64_t addr = start + 1536 * MiB + edge, len = pages * HP - 2 * edge;
    uint64_t off = pages > 1024 ? 32 * MiB : 0;
    for (unsigned i = 0; i < aliases; ++i) {
        uint64_t src = start + (512 + i) * MiB;
        map_at(src, HP, RX, SH, file, off);
        if (!i) watch(src + GP, 1);
    }
    map_at(addr, len, RW, SH, reopened, edge);
    CHECK(lkd_mm_code_watched(addr + off) == !!aliases);
    CHECK(!(protection(addr + off) & VM_PROT_WRITE) == !!aliases);
    if (pages > 1) CHECK(!lkd_mm_code_watched(addr + off + HP));
    size_t mappings = mm->vt.n;
    /* Time the lock-held operation separately from complete map/unmap cycles. */
    mm_lock(mm);
    uint64_t t = ns();
    for (unsigned i = 0; i < iterations; ++i) mm_watch_alias_sync(mm, addr, addr + len);
    double sync_ns = (double)(ns() - t) / iterations;
    mm_unlock(mm);
    unmap(addr, len);
    t = ns();
    for (unsigned i = 0; i < iterations; ++i) {
        map_at(addr, len, RW, SH, reopened, edge);
        CHECK(lkd_mm_code_watched(addr + off) == !!aliases);
        unmap(addr, len);
    }
    double cycle_ns = (double)(ns() - t) / iterations;
    printf("%s %zu %u %.1f %.1f\n", name, mappings, iterations, sync_ns, cycle_ns);
    teardown();
}

int main(int argc, char **argv)
{
    int order = argc == 2 && !strcmp(argv[1], "--order");
    lkd_engine_ops ops = fake_engine_ops;
    if (order) ops.invalidate_code = during_invalidation;
    CHECK(!lkd_init(&ops));
    CHECK((task = fake_make_task()));
    file = backing(&reopened);
    other = backing(NULL);
    if (order) {
        ordering();
    } else if (argc == 1) {
        aliases();
        holes();
        edges();
        churn();
        window_edges();
        other_backings();
#ifdef MM_WATCH_FAULTS
        publication();
        late_alias(GP);
        late_alias(HP);
        late_alias(2 * HP);
        late_remap(0);
        late_remap(1);
        puts("mm-watch: late alias, partial insertion, extension and move rollback PASS");
        missing_index();
        recycled_backing();
#endif
        puts("mm-watch: aliases, invalidation, holes, edges, remap churn, SysV, anonymous and phased memfd PASS");
    } else if (argc == 2 && !strcmp(argv[1], "--controls")) {
        bench("empty", 0, 0, 1, 0, 30000);
        bench("one", 0, 1, 1, 0, 30000);
    } else {
        CHECK(argc == 2 && !strcmp(argv[1], "--bench"));
        bench("empty", 0, 0, 1, 0, 3000);
        bench("one", 0, 1, 1, 0, 3000);
        bench("fragments", 4096, 1, 1, 0, 256);
        bench("aliases", 4096, 12, 4, 0, 192);
        bench("edges", 4096, 2, 4, GP, 192);
        bench("sparse-1GiB", 4096, 1, 65536, 0, 48);
        bench("heavy", 24576, 1, 1, 0, 48);
    }
    lkd_fdobj_put(file);
    lkd_fdobj_put(reopened);
    lkd_fdobj_put(other);
    return 0;
}

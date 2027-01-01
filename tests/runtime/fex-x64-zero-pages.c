/* SPDX-License-Identifier: LGPL-2.1-or-later
 * A bounded mapping experiment. The Mac parent measures only its own FEX child.
 * See fex-x64-zero-pages.py. No Wine, prefix or other application. */
#ifdef __APPLE__
#include <libproc.h>
#include <stdint.h>
#include <sys/proc_info.h>
#include <sys/resource.h>

int measure(int pid, uint64_t addr, uint64_t *out)
{
    struct rusage_info_v4 ru;
    struct proc_regioninfo r;
    if (proc_pid_rusage(pid, RUSAGE_INFO_V4, (rusage_info_t *)&ru)) return -1;
    out[0] = ru.ri_phys_footprint;
    out[1] = ru.ri_resident_size;
    if (proc_pidinfo(pid, PROC_PIDREGIONINFO, addr, &r, sizeof(r)) != sizeof(r)) return -2;
    if (r.pri_address > addr || addr - r.pri_address >= r.pri_size) return -3;
    out[2] = r.pri_protection;
    out[3] = r.pri_size;
    out[4] = r.pri_share_mode;
    out[5] = r.pri_pages_dirtied;
    out[6] = r.pri_pages_resident;
    out[7] = r.pri_pages_shared_now_private;
    return 0;
}
#else
#define _GNU_SOURCE
#include <assert.h>
#include <errno.h>
#include <fcntl.h>
#include <setjmp.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/wait.h>
#include <unistd.h>

/* Standalone AMD64 ELF; dynamically linked against the runner's own glibc. */
__asm__(".text\n.globl _start\n_start:\n"
        "xor %ebp,%ebp\nmov %rdx,%r9\npop %rsi\nmov %rsp,%rdx\nand $-16,%rsp\n"
        "push %rax\npush %rsp\nxor %ecx,%ecx\nxor %r8d,%r8d\nlea main(%rip),%rdi\n"
        "call __libc_start_main@PLT\nud2\n");

#define CHECK(cond) do { if (!(cond)) { fprintf(stderr, "zero:%d: %s (errno=%d)\n", __LINE__, #cond, errno); _exit(1); } } while (0)
#define RW (PROT_READ | PROT_WRITE)
#define RX (PROT_READ | PROT_EXEC)
enum { gp = 4096, hp = 4 * gp, chunk = 1024 * 1024, size = 4 * chunk };
typedef unsigned char byte;

/* Use the real 0036 helpers. The guest's Wine mask is 4 KiB, not Darwin's.
 * Do not silently count anonymous fallback as successful file backing. */
typedef uintptr_t UINT_PTR;
static const UINT_PTR host_page_mask = gp - 1;
#define min(a,b) ((a) < (b) ? (a) : (b))
static void *checked_map(void *p, size_t len, int prot, int flags, int fd, off_t off)
{
    CHECK(!(((UINT_PTR)p | len) & host_page_mask));
    CHECK(fd >= 0 && off == 0 && len <= chunk && flags == (MAP_PRIVATE | MAP_FIXED));
    void *result = mmap(p, len, prot, flags, fd, off);
    CHECK(result == p);
    return result;
}
#define mmap checked_map
#include "shared-zero.h"
#undef mmap

static sigjmp_buf jump;
static volatile sig_atomic_t armed;
static volatile int sink;

static void signal_fault(int sig)
{
    if (!armed) _exit(128 + sig);
    armed = 0;
    siglongjmp(jump, 1);
}

/* 0 = test read, 1 = test write, 2 = call our constant-return function. */
static int faults(byte *p, int op)
{
    if (sigsetjmp(jump, 1)) return 1;
    armed = 1;
    if (op == 0) sink = *(volatile byte *)p;
    if (op == 1) *(volatile byte *)p = 0x33;
    if (op == 2) sink = ((int (*)(void))p)();
    armed = 0;
    return 0;
}

static void sample(const char *stage, byte *p)
{
    char c;
    printf("sample %s %p\n", stage, (void *)p);
    fflush(stdout);
    CHECK(read(0, &c, 1) == 1 && c == '+');
}

static int backing(const char *kind)
{
    int fd;
    if (!strcmp(kind, "anon"))
    {
        zero_pages_init();
        CHECK(zero_pages_fd == -1);
        return -1;
    }
    if (!strcmp(kind, "sealed"))
    {
        fd = memfd_create("fw-zero-test", MFD_CLOEXEC | MFD_ALLOW_SEALING);
        CHECK(fd >= 0 && !ftruncate(fd, chunk));
        int seals = F_SEAL_WRITE | F_SEAL_GROW | F_SEAL_SHRINK | F_SEAL_SEAL;
        CHECK(!fcntl(fd, F_ADD_SEALS, seals) && fcntl(fd, F_GET_SEALS) == seals);
        CHECK(pwrite(fd, "a", 1, 0) == -1 && errno == EPERM);
        zero_pages_fd = fd;
        return zero_pages_fd;
    }
    CHECK(!strcmp(kind, "file"));
    zero_pages_init();
    CHECK(zero_pages_fd >= 0 && (fcntl(zero_pages_fd, F_GETFD) & FD_CLOEXEC));
    return zero_pages_fd;
}

/* Only replace memory in our own reservation, never a live application view. */
static void replace(byte *p, size_t n, int fd, int prot)
{
    if (fd == -1) CHECK(mmap(p, n, prot, MAP_PRIVATE | MAP_FIXED | MAP_ANONYMOUS, -1, 0) == p);
    else zero_pages_map(p, n, prot);
}

static void footprint(int fd, byte *p)
{
    volatile byte *bytes = p;
    for (int j = 0; j < 2; ++j)
    {
        if (j) sample("baseline", p);
        replace(p, size, fd, PROT_NONE);
        CHECK(!mprotect(p, size, RW));
        if (j) sample("mapped", p);
        for (int i = 0; i < size; i += gp) CHECK(bytes[i] == 0);
        if (j) sample("read", p);
        /* Only reset pages that are already private. Check the clean-file
         * discard decision separately, with instrumented I/O, not a real
         * pread into a clean mapping of the same file. */
        for (int i = 0; i < size; i += hp) bytes[i] = (byte)(i / chunk + 1);
        for (int i = 0; i < size; i += hp) CHECK(bytes[i] == i / chunk + 1);
        if (j) sample("write", p);
        CHECK(!madvise(p, size, MADV_DONTNEED));
        if (j) sample("reset", p);
        for (int i = 0; i < size; i += gp) CHECK(bytes[i] == 0);
        if (j) sample("reset_read", p);
        replace(p, size, fd, PROT_NONE);
        if (j) sample("decommit", p);
        CHECK(!mprotect(p, size, RW));
        for (int i = 0; i < size; i += gp) CHECK(bytes[i] == 0);
        if (j) sample("recommit_read", p);
        replace(p, size, -1, PROT_NONE);
        /* A zero file at offset zero no longer matches this guest address mod 16K. */
        replace(p + gp, chunk, fd, PROT_NONE);
        if (j) sample("misaligned", p + hp);
        CHECK(!mprotect(p + gp, chunk, RW));
        for (int i = gp; i < chunk + gp; i += gp) CHECK(bytes[i] == 0);
        replace(p, size, -1, PROT_NONE);
    }
}

static void boundaries(int fd, byte *p)
{
    const int n = 3 * hp;
    for (int off = 0; off < hp; off += gp)
        for (int len = gp; len <= 2 * hp; len += gp)
        {
            replace(p, n, fd, RW);
            memset(p, 0x72, n);
            replace(p + off, len, fd, PROT_NONE);
            CHECK(!mprotect(p + off, len, RW));
            for (int i = 0; i < n; ++i) CHECK(p[i] == (i >= off && i < off + len ? 0 : 0x72));
            memset(p, 0x54, n);
            CHECK(!madvise(p + off, len, MADV_DONTNEED));
            for (int i = 0; i < n; ++i) CHECK(p[i] == (i >= off && i < off + len ? 0 : 0x54));
        }
    puts("boundaries=32");
    replace(p, hp, fd, RW);
    memset(p, 0x61, hp);
    CHECK(!mprotect(p + gp, gp, PROT_NONE));
    sample("mixed_none", p + gp);
    int subread = faults(p + gp, 0);
    CHECK(!mprotect(p + gp, gp, PROT_READ));
    sample("mixed_ro", p + gp);
    int subwrite = faults(p + gp, 1);
    CHECK(!mprotect(p, hp, PROT_NONE));
    sample("whole_none", p);
    int noaccess = faults(p, 0);
    CHECK(!mprotect(p, hp, PROT_READ));
    sample("whole_ro", p);
    int readonly = faults(p, 1);
    printf("protection whole_none=%d whole_ro=%d mixed_none=%d mixed_ro=%d\n", noaccess, readonly, subread, subwrite);
    CHECK(noaccess && readonly);
    replace(p, hp, fd, RW);
    errno = 0;
    int wipe = madvise(p, hp, MADV_WIPEONFORK);
    int err = errno;
    if (!wipe) CHECK(!madvise(p, hp, MADV_KEEPONFORK));
    printf("wipeonfork=%d errno=%d\n", wipe, err);
}

static void code(int fd, byte *p)
{
    const byte ret42[] = {0xb8, 42, 0, 0, 0, 0xc3}; /* mov eax,42; ret */
    replace(p, hp, fd, RW);
    memcpy(p, ret42, sizeof(ret42));
    sample("rw", p);
    int nx = faults(p, 2);
    CHECK(!mprotect(p, hp, RX));
    CHECK(!faults(p, 2) && sink == 42);
    sample("rx", p);
    int readonly = faults(p + 16, 1);
    CHECK(!mprotect(p, hp, RW));
    int revoked = faults(p, 2);
    p[1] = 43;
    CHECK(!mprotect(p, hp, RX));
    CHECK(!faults(p, 2) && sink == 43);
    replace(p, hp, fd, PROT_NONE);
    CHECK(!mprotect(p, hp, RW));
    for (int i = 0; i < hp; ++i) CHECK(!p[i]);
    memcpy(p, ret42, sizeof(ret42));
    CHECK(!mprotect(p, hp, RX));
    CHECK(!faults(p, 2) && sink == 42);
    printf("code nx=%d rx_ro=%d revoked=%d values=42,43,42\n", nx, readonly, revoked);
    CHECK(nx && readonly && revoked);

    /* A translated 4 KiB code page and an adjacent RW data page occupy one
     * host page. Check both the decoder and the write-side protections. */
    replace(p, hp, fd, RW);
    memcpy(p, ret42, sizeof(ret42));
    CHECK(!mprotect(p, gp, RX));
    CHECK(!faults(p, 2) && sink == 42);
    sample("mixed_rx", p);
    int data_ok = !faults(p + gp, 1);
    sample("mixed_after_data", p);
    int rx_ro = faults(p + 16, 1);
    CHECK(!mprotect(p, gp, RW));
    int mixed_nx = faults(p, 2);
    printf("mixed_code data_write=%d mixed_rx_ro=%d mixed_revoked=%d\n", data_ok, rx_ro, mixed_nx);
    CHECK(data_ok && mixed_nx);
}

static void cow(int fd, byte *p)
{
    byte *q = p + hp;
    replace(p, hp, fd, RW);
    replace(q, hp, fd, RW);
    p[0] = 17;
    CHECK(q[0] == 0);
    pid_t child = fork();
    CHECK(child >= 0);
    if (!child)
    {
        CHECK(p[0] == 17 && !q[0]);
        p[0] = 21;
        q[0] = 22;
        CHECK(p[0] == 21 && q[0] == 22);
        replace(p, hp, fd, PROT_NONE);
        CHECK(!mprotect(p, hp, RW));
        CHECK(!p[0] && q[0] == 22);
        _exit(0);
    }
    int status;
    CHECK(waitpid(child, &status, 0) == child && WIFEXITED(status) && WEXITSTATUS(status) == 0);
    CHECK(p[0] == 17 && !q[0]);
    byte value = 1;
    if (fd >= 0) CHECK(pread(fd, &value, 1, 0) == 1 && !value);
    puts("private_alias=PASS fork_cow=PASS");
}

int main(int argc, char **argv)
{
    CHECK(argc == 2 && sysconf(_SC_PAGESIZE) == gp);
    struct sigaction act = {.sa_handler = signal_fault};
    sigemptyset(&act.sa_mask);
    CHECK(!sigaction(SIGSEGV, &act, NULL) && !sigaction(SIGBUS, &act, NULL));
    int fd = backing(argv[1]);
    byte *raw = mmap(NULL, size + 2 * hp, PROT_NONE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    CHECK(raw != MAP_FAILED);
    byte *p = (byte *)(((uintptr_t)raw + hp) & ~(uintptr_t)(hp - 1));
    printf("case=%s page=%d size=%d\n", argv[1], gp, size);
    sample("warm", p);
    footprint(fd, p);
    boundaries(fd, p);
    cow(fd, p);
    code(fd, p);
    CHECK(!munmap(raw, size + 2 * hp));
    if (fd >= 0) CHECK(!close(fd));
    puts("done");
    return 0;
}
#endif

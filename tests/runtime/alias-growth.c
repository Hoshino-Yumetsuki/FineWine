/* SPDX-License-Identifier: MIT
 * Linux x86-64: cc -O2 -static alias-growth.c -o alias-growth
 * Writing through a new MAP_SHARED alias must update already translated code. */
#define _GNU_SOURCE
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

enum { UNIT = 16 * 1024 }; /* Align addresses and file offsets to Darwin pages. */
enum change { MAP_ALIAS, GROW, MOVE_GROW, MOVE, KEEP };

/* Each section contains just one relocation-free leaf. */
__attribute__((used, noinline, section("alias_before")))
static int before(void) { return 17; }
extern const unsigned char __stop_alias_before[];

__attribute__((used, noinline, section("alias_after")))
static int after(void) { return 42; }
extern const unsigned char __stop_alias_after[];

/* Serialize instruction fetch after modifying code through another address.
 * The memory clobber also forces fresh loads from the RX alias. */
static void sync_code(void)
{
    unsigned int eax = 0;
    __asm__ volatile("cpuid" : "+a"(eax) : : "rbx", "rcx", "rdx", "memory");
}

static const char *run(int fd, unsigned char *base, enum change op)
{
    const size_t old_size = (uintptr_t)__stop_alias_before - (uintptr_t)before;
    const size_t new_size = (uintptr_t)__stop_alias_after - (uintptr_t)after;
    if (!old_size || old_size > UNIT || !new_size || new_size > UNIT)
        return "invalid leaf section";
    /* Seed the file without ever mapping its code page writable. */
    if (ftruncate(fd, 2 * UNIT) || pwrite(fd, (const void *)before, old_size, UNIT) != (ssize_t)old_size)
        return "cannot seed memfd";

    /* Guard | RX | guard | RW, growth slot | guard | move target x2 | guard.
     * Replace only our reservations. Open the in-place gap before translation. */
    unsigned char *rx = base + UNIT, *rw = base + 3 * UNIT, *dest = base + 6 * UNIT;
    const int flags = MAP_SHARED | MAP_FIXED, write_access = PROT_READ | PROT_WRITE;
    const size_t span = op == MOVE || op == KEEP ? 2 * UNIT : UNIT;
    if (mmap(rx, UNIT, PROT_READ | PROT_EXEC, flags, fd, UNIT) != rx ||
        mmap(rw, span, write_access, flags, fd, 0) != rw)
        return "initial mmap failed";
    if (op == GROW && munmap(rw + UNIT, UNIT)) return "cannot open growth slot";
    rw[0] = 1;
    int (*call)(void) = (int (*)(void))rx;
    sync_code();
    if (memcmp(rx, (const void *)before, old_size) || !memcmp(rx, (const void *)after, new_size))
        return "invalid initial bytes";
    if (call() != 17) return "wrong initial result";

    switch (op) {
    case MAP_ALIAS:
        if (mmap(rw + UNIT, UNIT, write_access, flags, fd, UNIT) != rw + UNIT)
            return "alias mmap failed";
        break;
    case GROW:
        if (mremap(rw, UNIT, 2 * UNIT, 0) != rw) return "in-place mremap failed";
        break;
    case MOVE_GROW:
    case MOVE:
    case KEEP:
        if (mremap(rw, span, 2 * UNIT, MREMAP_MAYMOVE | MREMAP_FIXED |
                   (op == KEEP ? MREMAP_DONTUNMAP : 0), dest) != dest)
            return "moved mremap failed";
        rw = dest;
        break;
    }
    if (rw[0] != 1 || memcmp(rw + UNIT, (const void *)before, old_size))
        return "incorrect prefix or file offset";
    /* Ensure RX is hot even if creating the alias invalidated it. */
    if (call() != 17) return "wrong result before write";
    memcpy(rw + UNIT, (const void *)after, new_size);
    sync_code();
    if (memcmp(rx, (const void *)after, new_size)) return "RX bytes did not change correctly";
    int value = call();
    if (value == 17) return "stale translation despite updated RX bytes";
    return value == 42 ? NULL : "wrong result after write";
}

int main(void)
{
    static const char *const names[] = { "mmap", "grow", "move+grow", "move", "dontunmap" };
    const size_t count = sizeof(names) / sizeof(names[0]);
    const size_t length = (count * 9 + 1) * UNIT;
    unsigned char *arena = mmap(NULL, length, PROT_NONE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (arena == MAP_FAILED) { perror("mmap arena"); return 1; }
    unsigned char *base = arena + (-(uintptr_t)arena % UNIT);
    int failed = 0;
    for (size_t i = 0; i < count; ++i) {
        int fd = memfd_create("alias-growth", MFD_CLOEXEC);
        if (fd < 0) { perror("memfd_create"); return 1; }
        const char *error = run(fd, base + i * 9 * UNIT, (enum change)i);
        printf("alias-growth: %s %s%s%s\n", error ? "FAIL" : "PASS", names[i],
               error ? ": " : "", error ? error : "");
        if (error) failed = 1;
        if (close(fd)) { perror("close"); return 1; }
    }
    if (munmap(arena, length)) { perror("munmap arena"); return 1; }
    return failed;
}

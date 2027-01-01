#define _GNU_SOURCE
#include <errno.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

enum { PAGE = 4096, GROUP = 4, GRANULE = GROUP * PAGE, PAGES = 2 * GROUP,
       FILE_SIZE = 2 * GRANULE, PRIVATE = -1 };
typedef unsigned char byte;

enum variant { SINGLE, HIDDEN, SHRINK, PHASE, WHOLE, COMPATIBLE };
struct test {
    const char *name;
    int src_offset, dst_offset; /* memfd byte offsets, or PRIVATE for anonymous */
    enum variant variant;
    bool conflict;
};

static const struct test cases[] = {
    { "private-into-shared",        PRIVATE, 0,       SINGLE,     true  },
    { "private-none-into-shared",   PRIVATE, 0,       HIDDEN,     true  },
    { "private-shrink-into-shared", PRIVATE, 0,       SHRINK,     true  },
    { "shared-wrong-offset",        GRANULE, 0,       SINGLE,     true  },
    { "shared-shrink-wrong-offset", GRANULE, 0,       SHRINK,     true  },
    { "shared-wrong-phase",         0,       PRIVATE, PHASE,      true  },
    { "shared-into-private",        0,       PRIVATE, SINGLE,     true  },
    { "whole-private-replacement",  PRIVATE, 0,       WHOLE,      false },
    { "compatible-shared",          0,       0,       COMPATIBLE, false },
};

struct page {
    const char *perms; /* NULL for a hole */
    const byte *data;
    int offset;
};

static byte file_data[FILE_SIZE], private_data[PAGES * PAGE];

static bool map_group(byte *base, struct page *pages, int first, int fd, int offset)
{
    byte *address = base + first * PAGE;
    if (offset == PRIVATE) {
        memcpy(address, private_data + first * PAGE, GRANULE);
    } else if (mmap(address, GRANULE, PROT_READ | PROT_WRITE, MAP_FIXED | MAP_SHARED,
                    fd, offset) != address) {
        return false;
    }
    for (int i = 0; i < GROUP; ++i) {
        int n = first + i;
        if (offset == PRIVATE)
            pages[n] = (struct page){ "rw-p", private_data + n * PAGE, PRIVATE };
        else
            pages[n] = (struct page){ "rw-s", file_data + offset + i * PAGE, offset + i * PAGE };
    }
    return true;
}

/* Bits 0..3 describe the source, bits 4..7 the destination. Check guest VMAs
 * before touching any bytes: a failed fixed move can still have punched holes. */
static unsigned bad_layout(const byte *base, const struct page *pages)
{
    unsigned bad = 0;
    for (int i = 0; i < PAGES; ++i)
        if (pages[i].perms) bad |= 1u << i;

    FILE *maps = fopen("/proc/self/maps", "r");
    if (!maps) return (1u << PAGES) - 1;
    char *line = NULL;
    size_t size = 0;
    while (getline(&line, &size, maps) >= 0) {
        unsigned long lo, hi, off;
        char perms[5];
        if (sscanf(line, "%lx-%lx %4s %lx", &lo, &hi, perms, &off) != 4) break;
        for (int i = 0; i < PAGES; ++i) {
            uintptr_t addr = (uintptr_t)(base + i * PAGE);
            if (addr < lo || addr + PAGE > hi) continue;
            const struct page *p = &pages[i];
            if (!p->perms || strcmp(perms, p->perms) ||
                (p->offset != PRIVATE && off + (addr - lo) != (unsigned long)p->offset))
                bad |= 1u << i;
            else
                bad &= ~(1u << i);
        }
    }
    if (!feof(maps) || ferror(maps)) bad = (1u << PAGES) - 1;
    free(line);
    fclose(maps);
    return bad;
}

static unsigned bad_data(byte *base, const struct page *pages, unsigned skip)
{
    unsigned bad = 0;
    for (int i = 0; i < PAGES; ++i) {
        const struct page *p = &pages[i];
        if (!p->perms || (skip & (1u << i))) continue;
        byte *address = base + i * PAGE;
        if ((p->perms[0] == '-' && mprotect(address, PAGE, PROT_READ)) ||
            memcmp(address, p->data, PAGE))
            bad |= 1u << i;
    }
    return bad;
}

static bool run(const struct test *t, bool native)
{
    bool reject = t->conflict && !native;
    bool ok = false;
    byte *reservation = MAP_FAILED;
    int fd = memfd_create("fw-move", MFD_CLOEXEC);
    for (int i = 0; i < PAGES; ++i) {
        memset(file_data + i * PAGE, 0x31 + i, PAGE);
        memset(private_data + i * PAGE, 0x91 + i, PAGE);
    }
    if (fd < 0 || ftruncate(fd, FILE_SIZE) ||
        pwrite(fd, file_data, FILE_SIZE, 0) != FILE_SIZE) goto setup_error;

    /* All fixed addresses lie within this private reservation, even if its
     * original address was only guest-page aligned. */
    reservation = mmap(NULL, 3 * GRANULE, PROT_READ | PROT_WRITE,
                       MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (reservation == MAP_FAILED) goto setup_error;
    byte *base = reservation + (-(uintptr_t)reservation & (GRANULE - 1));
    struct page pages[PAGES];
    if (!map_group(base, pages, 0, fd, t->src_offset) ||
        !map_group(base, pages, GROUP, fd, t->dst_offset)) goto setup_error;

    int from = t->variant == WHOLE ? 0 : 1;
    int to = GROUP + (t->variant == PHASE ? 0 : from);
    int count = t->variant == WHOLE ? GROUP : 1;
    int old_count = t->variant == SHRINK ? 2 : count;
    byte *src = base + from * PAGE;
    byte *dst = base + to * PAGE;
    if (t->variant == HIDDEN) {
        if (mprotect(src, PAGE, PROT_NONE)) goto setup_error;
        pages[from].perms = "---p";
    } else if (t->variant == PHASE) {
        /* Isolate address/offset incongruence from surviving-neighbour checks. */
        if (munmap(dst + PAGE, GRANULE - PAGE)) goto setup_error;
        for (int i = to + 1; i < PAGES; ++i) pages[i] = (struct page){0};
    } else if (t->variant == COMPATIBLE) {
        /* Same bytes and offset: transferred write permission distinguishes a
         * real replacement from merely dropping the source. */
        if (mprotect(dst, PAGE, PROT_READ)) goto setup_error;
        pages[to].perms = "r--s";
    }

    unsigned layout = bad_layout(base, pages);
    if (layout) {
        printf("FW_MOVE case=%s ok=0 setup_layout_bad=%02x\n", t->name, layout);
        goto done;
    }
    void *moved = mremap(src, old_count * PAGE, count * PAGE,
                         MREMAP_FIXED | MREMAP_MAYMOVE, dst);
    int error = moved == MAP_FAILED ? errno : 0;
    bool result = reject ? moved == MAP_FAILED && error == EINVAL : moved == dst;
    if (!reject) {
        for (int i = 0; i < count; ++i) pages[to + i] = pages[from + i];
        for (int i = 0; i < old_count; ++i) pages[from + i] = (struct page){0};
    }

    layout = bad_layout(base, pages);
    byte disk[FILE_SIZE + 1];
    bool backing = pread(fd, disk, sizeof disk, 0) == FILE_SIZE &&
                   !memcmp(disk, file_data, FILE_SIZE);
    unsigned data = bad_data(base, pages, layout);
    ok = result && !layout && backing && !data;
    if (ok) {
        /* Verify actual file aliases and private isolation, not just equal
         * initial bytes. Only change the disposable file after the checks. */
        for (int i = 0; i < PAGES; ++i) file_data[i * PAGE] ^= 0xff;
        ok = pwrite(fd, file_data, FILE_SIZE, 0) == FILE_SIZE;
        if (ok) {
            data = bad_data(base, pages, 0);
            ok = !data;
        }
    }
    printf("FW_MOVE case=%s ok=%d errno=%d result_ok=%d layout_bad=%02x data_bad=%02x backing_ok=%d\n",
           t->name, ok, error, result, layout, data, backing);
    goto done;

setup_error:
    printf("FW_MOVE case=%s ok=0 setup_errno=%d\n", t->name, errno);
done:
    if (reservation != MAP_FAILED) munmap(reservation, 3 * GRANULE);
    if (fd >= 0) close(fd);
    return ok;
}

int main(int argc, char **argv)
{
    bool native = argc == 2 && !strcmp(argv[1], "--linux");
    if (argc != 1 && !native) {
        fputs("usage: fixed-neighbours [--linux]\n", stderr);
        return 2;
    }
    if (sysconf(_SC_PAGESIZE) != PAGE) {
        fputs("FW_MOVE case=guest-page-size ok=0\n", stderr);
        return 1;
    }
    bool ok = true;
    for (size_t i = 0; i < sizeof cases / sizeof cases[0]; ++i)
        if (!run(&cases[i], native)) ok = false;
    if (!ok) return 1;
    puts("FW_MOVE complete=1");
    return 0;
}

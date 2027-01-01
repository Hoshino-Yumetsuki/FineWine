#define _GNU_SOURCE
#include <errno.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <unistd.h>

enum { PAGE = 4096, GROUP = 4, GRANULE = GROUP * PAGE, PAGES = 2 * GROUP,
       FILE_SIZE = 2 * GRANULE, PRIVATE = -1 };
typedef unsigned char byte;

enum variant { SINGLE, HIDDEN, SHRINK, PHASE, WHOLE, COMPATIBLE, TAIL, TAIL_SIBLING };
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
    { "shared-shrink-tail",         0,       0,       TAIL,         false },
    { "shared-shrink-tail-sibling", 0,       0,       TAIL_SIBLING, true  },
};

struct page {
    const char *perms; /* NULL for a hole */
    const byte *data;
    int offset;
};

static byte file_data[FILE_SIZE], private_data[PAGES * PAGE];

/* Keep every fixed address inside a reservation owned by this test. */
static byte *reserve(byte **reservation, size_t span)
{
    *reservation = mmap(NULL, span + GRANULE, PROT_READ | PROT_WRITE,
                        MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (*reservation == MAP_FAILED) return NULL;
    return *reservation + (-(uintptr_t)*reservation & (GRANULE - 1));
}

static bool map_pages(byte *base, struct page *pages, int first, int count, int fd, int offset)
{
    byte *address = base + first * PAGE;
    if (offset == PRIVATE) {
        memcpy(address, private_data + first * PAGE, count * PAGE);
    } else if (mmap(address, count * PAGE, PROT_READ | PROT_WRITE, MAP_FIXED | MAP_SHARED,
                    fd, offset) != address) {
        return false;
    }
    for (int i = 0; i < count; ++i) {
        int n = first + i;
        if (offset == PRIVATE)
            pages[n] = (struct page){ "rw-p", private_data + n * PAGE, PRIVATE };
        else
            pages[n] = (struct page){ "rw-s", file_data + offset + i * PAGE, offset + i * PAGE };
    }
    return true;
}

/* Bit i describes page i. Check guest VMAs before touching any bytes:
 * a failed fixed move can still have punched holes. */
static unsigned bad_layout(const byte *base, const struct page *pages, int count)
{
    unsigned bad = 0;
    for (int i = 0; i < count; ++i)
        if (pages[i].perms) bad |= 1u << i;

    FILE *maps = fopen("/proc/self/maps", "r");
    if (!maps) return (1u << count) - 1;
    char *line = NULL;
    size_t size = 0;
    while (getline(&line, &size, maps) >= 0) {
        unsigned long lo, hi, off;
        char perms[5];
        if (sscanf(line, "%lx-%lx %4s %lx", &lo, &hi, perms, &off) != 4) break;
        for (int i = 0; i < count; ++i) {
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
    if (!feof(maps) || ferror(maps)) bad = (1u << count) - 1;
    free(line);
    fclose(maps);
    return bad;
}

static unsigned bad_data(byte *base, const struct page *pages, int count)
{
    unsigned bad = 0;
    for (int i = 0; i < count; ++i) {
        const struct page *p = &pages[i];
        if (!p->perms) continue;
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
    for (int i = 0; i < PAGES; ++i)
        memset(file_data + i * PAGE, 0x31 + i, PAGE);
    if (fd < 0 || ftruncate(fd, FILE_SIZE) ||
        pwrite(fd, file_data, FILE_SIZE, 0) != FILE_SIZE) goto setup_error;

    byte *base = reserve(&reservation, PAGES * PAGE);
    if (!base) goto setup_error;
    struct page pages[PAGES] = {0};
    bool tail = t->variant == TAIL || t->variant == TAIL_SIBLING;
    if (tail) {
        /* [1,5) shrinks to one page at 5. Page 4 goes away with the
         * tail, but pages 6 and 7, if present, must keep their offsets. */
        int mapped = t->variant == TAIL ? 5 : PAGES;
        if (munmap(base, PAGES * PAGE) ||
            !map_pages(base, pages, 0, mapped, fd, 0)) goto setup_error;
    } else if (!map_pages(base, pages, 0, GROUP, fd, t->src_offset) ||
               !map_pages(base, pages, GROUP, GROUP, fd, t->dst_offset)) {
        goto setup_error;
    }

    int from = t->variant == WHOLE ? 0 : 1;
    int to = GROUP + (t->variant == PHASE ? 0 : from);
    int count = t->variant == WHOLE ? GROUP : 1;
    int old_count = tail ? 4 : t->variant == SHRINK ? 2 : count;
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

    unsigned layout = bad_layout(base, pages, PAGES);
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

    layout = bad_layout(base, pages, PAGES);
    byte disk[FILE_SIZE + 1];
    bool backing = pread(fd, disk, sizeof disk, 0) == FILE_SIZE &&
                   !memcmp(disk, file_data, FILE_SIZE);
    unsigned data = !layout && backing ? bad_data(base, pages, PAGES) : 0;
    ok = result && !layout && backing && !data;
    if (ok && !reject && pages[to].offset != PRIVATE) {
        /* In the tail case this must write through to offset PAGE, not
         * the old host page's file offset at the destination. */
        int off = pages[to].offset;
        byte observed;
        file_data[off] ^= 0x40;
        dst[0] = file_data[off];
        backing = pread(fd, &observed, 1, off) == 1 && observed == file_data[off];
        ok = backing;
    }
    if (ok) {
        /* Verify actual file aliases and private isolation, not just equal
         * initial bytes. Only change the disposable file after the checks. */
        for (int i = 0; i < PAGES; ++i) file_data[i * PAGE] ^= 0xff;
        ok = pwrite(fd, file_data, FILE_SIZE, 0) == FILE_SIZE;
        if (ok) {
            data = bad_data(base, pages, PAGES);
            ok = !data;
        }
    }
    printf("FW_MOVE case=%s ok=%d errno=%d result_ok=%d layout_bad=%02x data_bad=%02x backing_ok=%d\n",
           t->name, ok, error, result, layout, data, backing);
    goto done;

setup_error:
    printf("FW_MOVE case=%s ok=0 setup_errno=%d\n", t->name, errno);
done:
    if (reservation != MAP_FAILED) munmap(reservation, PAGES * PAGE + GRANULE);
    if (fd >= 0) close(fd);
    return ok;
}

enum clone_setup { EMPTY, ALIAS, READONLY_ALIAS, SPLIT };
struct clone_test {
    const char *name;
    int from, to, count;
    enum clone_setup setup;
    bool conflict;
};

/* Pages [0,8) are a single shared anonymous object. The optional view
 * [8,12) aliases [4,8). No clone extends past the end of the object. */
static const struct clone_test clones[] = {
    { "anon-clone",              4, 8, 4, EMPTY,          false },
    { "anon-clone-compatible",   5, 9, 1, READONLY_ALIAS, false },
    { "anon-clone-wrong-offset", 0, 8, 1, ALIAS,          true  },
    /* Replacing [4,12) would remove both live views of the second half
     * before it can be aliased. Linux retains the shmem object itself. */
    { "anon-clone-endangered",   0, 4, 8, ALIAS,          true  },
    /* [1,5) and [5,9) are disjoint. Page 4 is a hole, so replacing
     * [5,8) would destroy the only remaining backing for that hole. */
    { "anon-clone-split",        1, 5, 4, SPLIT,          true  },
};

static bool run_clone(const struct clone_test *t, bool native)
{
    enum { TOTAL = PAGES + GROUP };
    bool ok = false, reject = t->conflict && !native;
    byte *reservation;
    byte *base = reserve(&reservation, TOTAL * PAGE);
    struct page pages[TOTAL] = {0};
    if (!base || munmap(base + PAGES * PAGE, GRANULE) ||
        mmap(base, PAGES * PAGE, PROT_READ | PROT_WRITE,
             MAP_FIXED | MAP_SHARED | MAP_ANONYMOUS, -1, 0) != base) goto setup_error;
    for (int i = 0; i < PAGES; ++i) {
        memset(private_data + i * PAGE, 0x91 + i, PAGE);
        pages[i] = (struct page){ "rw-s", private_data + i * PAGE, i * PAGE };
    }
    memcpy(base, private_data, PAGES * PAGE);
    byte *dst = base + t->to * PAGE;
    if (t->setup == SPLIT) {
        if (munmap(base + GRANULE, PAGE)) goto setup_error;
        pages[GROUP] = (struct page){0};
    } else if (t->setup != EMPTY) {
        byte *alias = base + PAGES * PAGE;
        if (mremap(base + GRANULE, 0, GRANULE, MREMAP_MAYMOVE | MREMAP_FIXED, alias) != alias)
            goto setup_error;
        memcpy(pages + PAGES, pages + GROUP, GROUP * sizeof *pages);
        if (t->setup == READONLY_ALIAS) {
            if (mprotect(dst, PAGE, PROT_READ)) goto setup_error;
            pages[t->to].perms = "r--s";
        }
    }
    unsigned layout = bad_layout(base, pages, TOTAL);
    unsigned data = layout ? 0 : bad_data(base, pages, TOTAL);
    if (layout || data) {
        printf("FW_MOVE case=%s ok=0 setup_layout_bad=%03x setup_data_bad=%03x\n",
               t->name, layout, data);
        goto done;
    }

    void *moved = mremap(base + t->from * PAGE, 0, t->count * PAGE,
                         MREMAP_MAYMOVE | MREMAP_FIXED, dst);
    int error = moved == MAP_FAILED ? errno : 0;
    int expected = t->setup == SPLIT ? ENOMEM : EINVAL;
    bool result = reject ? moved == MAP_FAILED && error == expected : moved == dst;
    if (!reject) {
        memmove(pages + t->to, pages + t->from, t->count * sizeof *pages);
        if (t->setup == SPLIT)
            pages[PAGES] = (struct page){ "rw-s", private_data + GRANULE, GRANULE };
    }
    layout = bad_layout(base, pages, TOTAL);
    data = layout ? 0 : bad_data(base, pages, TOTAL);
    if (result && !layout && !data) {
        /* A distinct byte per virtual page tests writes in both directions
         * and detects aliases to the wrong part of the object. */
        for (int i = 0; i < TOTAL; ++i) {
            if (!pages[i].perms) continue;
            int off = pages[i].offset + i;
            private_data[off] ^= 0xff;
            base[i * PAGE + i] = private_data[off];
        }
        data = bad_data(base, pages, TOTAL);
        ok = !data;
    }
    printf("FW_MOVE case=%s ok=%d errno=%d result_ok=%d layout_bad=%03x data_bad=%03x\n",
           t->name, ok, error, result, layout, data);
    goto done;

setup_error:
    printf("FW_MOVE case=%s ok=0 setup_errno=%d\n", t->name, errno);
done:
    if (reservation != MAP_FAILED) munmap(reservation, TOTAL * PAGE + GRANULE);
    return ok;
}

static long locked_kb(void)
{
    FILE *status = fopen("/proc/self/status", "r");
    if (!status) return -1;
    long kb = -1;
    char line[128];
    while (fgets(line, sizeof line, status))
        if (sscanf(line, "VmLck: %ld", &kb) == 1) break;
    fclose(status);
    return kb;
}

enum lock_model { TRANSLATED, LINUX_UNKNOWN, LINUX_EARLY, LINUX_UNMAP_FIRST };

/* The source and two locked neighbours use three pages. At that limit
 * Linux 7.0.14 checks growth before unmapping, while 6.12 checks after
 * unmapping. Use the same ordering for both overlaps and the failure. */
static bool locked_growth(const char *name, int first, int count, bool headroom,
                          enum lock_model *model)
{
    enum { FROM = 1, TO = 5, KB = PAGE / 1024 };
    static const byte zero[PAGE];
    static const char *const accounting[] = {
        "translated", "linux-unknown", "linux-early", "linux-unmap-first"
    };
    bool ok = false, over = count == 3;
    byte *reservation;
    byte *base = reserve(&reservation, PAGES * PAGE);
    struct page pages[PAGES];
    if (!base || !map_pages(base, pages, 0, PAGES, -1, PRIVATE)) goto setup_error;
    byte *src = base + FROM * PAGE, *dst = base + TO * PAGE;
    if (mlock(src, PAGE) || mlock(base + first * PAGE, 2 * PAGE)) goto setup_error;
    unsigned layout = bad_layout(base, pages, PAGES);
    long before = locked_kb();
    if (layout || before != 3 * KB) {
        printf("FW_MOVE case=%s ok=0 setup_layout_bad=%02x setup_locked_kb=%ld\n",
               name, layout, before);
        goto done;
    }

    void *moved = mremap(src, PAGE, count * PAGE, MREMAP_MAYMOVE | MREMAP_FIXED, dst);
    int error = moved == MAP_FAILED ? errno : 0;
    bool again = moved == MAP_FAILED && error == EAGAIN;
    if (*model == LINUX_UNKNOWN && !over && !headroom) {
        if (again) *model = LINUX_EARLY;
        else if (moved == dst) *model = LINUX_UNMAP_FIRST;
    }
    bool reject = over || (!headroom && *model == LINUX_EARLY);
    bool result = reject ? again : moved == dst;
    int remaining = 2;
    if (!reject) {
        pages[TO] = pages[FROM];
        pages[FROM] = (struct page){0};
        pages[TO + 1] = (struct page){ "rw-p", zero, PRIVATE };
        remaining = TO - first;
    } else if (over && *model == LINUX_UNMAP_FIRST) {
        /* Only this ordering loses the entire fixed destination on EAGAIN. */
        for (int i = 0; i < count; ++i) pages[TO + i] = (struct page){0};
        remaining = TO - first;
    }
    layout = bad_layout(base, pages, PAGES);
    unsigned data = layout ? 0 : bad_data(base, pages, PAGES);
    long after = locked_kb();
    int release = reject ? 1 : count;
    bool locks = after == (release + remaining) * KB;
    if (result && !layout && !data && locks) {
        /* Check where the charge resides, not just its total. */
        locks = !munlock(reject ? src : dst, release * PAGE) &&
                locked_kb() == remaining * KB;
        if (locks && remaining)
            locks = !munlock(base + first * PAGE, remaining * PAGE) && locked_kb() == 0;
        ok = locks;
    }
    printf("FW_MOVE case=%s ok=%d errno=%d result_ok=%d layout_bad=%02x data_bad=%02x "
           "locked_kb=%ld locks_ok=%d accounting=%s\n",
           name, ok, error, result, layout, data, after, locks, accounting[*model]);
    goto done;

setup_error:
    printf("FW_MOVE case=%s ok=0 setup_errno=%d\n", name, errno);
done:
    if (reservation != MAP_FAILED) munmap(reservation, PAGES * PAGE + GRANULE);
    return ok;
}

static bool run_locked(bool native)
{
    struct rlimit saved;
    if (getrlimit(RLIMIT_MEMLOCK, &saved)) goto limit_error;
    struct rlimit limit = saved;
    limit.rlim_cur = 3 * PAGE;
    if (setrlimit(RLIMIT_MEMLOCK, &limit)) goto limit_error;
    enum lock_model model = native ? LINUX_UNKNOWN : TRANSLATED;
    bool ok = locked_growth("locked-grow-replace", 5, 2, false, &model);
    if (!locked_growth("locked-grow-partial", 4, 2, false, &model)) ok = false;
    if (!locked_growth("locked-grow-over-limit", 4, 3, false, &model)) ok = false;

    limit.rlim_cur = 4 * PAGE;
    if (setrlimit(RLIMIT_MEMLOCK, &limit)) {
        printf("FW_MOVE case=memlock-headroom ok=0 setup_errno=%d\n", errno);
        ok = false;
    } else {
        if (!locked_growth("locked-grow-replace-headroom", 5, 2, true, &model)) ok = false;
        if (!locked_growth("locked-grow-partial-headroom", 4, 2, true, &model)) ok = false;
    }
    if (setrlimit(RLIMIT_MEMLOCK, &saved)) goto limit_error;
    return ok;

limit_error:
    printf("FW_MOVE case=memlock-limit ok=0 setup_errno=%d\n", errno);
    return false;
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
    for (int i = 0; i < PAGES; ++i)
        memset(private_data + i * PAGE, 0x91 + i, PAGE);
    for (size_t i = 0; i < sizeof cases / sizeof cases[0]; ++i)
        if (!run(&cases[i], native)) ok = false;
    if (!run_locked(native)) ok = false;
    for (size_t i = 0; i < sizeof clones / sizeof clones[0]; ++i)
        if (!run_clone(&clones[i], native)) ok = false;
    if (!ok) return 1;
    puts("FW_MOVE complete=1");
    return 0;
}

/* SPDX-License-Identifier: LGPL-2.1-or-later
 * The renderer and window server are separate native processes. No function
 * pointers, guest addresses, locks or AppKit objects are shared. See run-fex.
 */
#pragma once
#include <fcntl.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

typedef struct {
    uint32_t version, size;
    uint64_t started, finished;
    uint64_t pipelines_started, pipelines_finished, pipelines_cached;
} FWShaderCounters;

/* Map once per process; the mapping lives as long as the helper. Unlinking a
 * previous session's file never recycles its counters for the next session. */
static inline FWShaderCounters *FWShaderMap(bool writable)
{
    const char *path = getenv("FINEWINE_SHADER_ACTIVITY");
    struct stat st;
    void *addr = MAP_FAILED;
    if (!path || *path != '/' || sizeof(FWShaderCounters) != 48) return NULL;
    int fd = open(path, (writable ? O_RDWR : O_RDONLY) | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
    if (fd < 0) return NULL;
    if (!fstat(fd, &st) && S_ISREG(st.st_mode) && st.st_nlink == 1 && st.st_uid == geteuid() &&
        !(st.st_mode & 0077) && st.st_size == (off_t)sizeof(FWShaderCounters))
        addr = mmap(NULL, sizeof(FWShaderCounters), PROT_READ | (writable ? PROT_WRITE : 0), MAP_SHARED, fd, 0);
    close(fd);
    if (addr == MAP_FAILED) return NULL;
    FWShaderCounters *counters = (FWShaderCounters *)addr;
    if (counters->version == 1 && counters->size == sizeof(*counters)) return counters;
    munmap(addr, sizeof(*counters));
    return NULL;
}

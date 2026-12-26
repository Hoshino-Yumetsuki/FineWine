#!/bin/sh
# Exercise the actual driver arithmetic without creating system-wide pressure.
# Usage: sh tests/kosmickrisp/memory-headroom.sh <patched Mesa tree>
set -eu
src=${1:?expected a patched Mesa tree}/src/kosmickrisp/vulkan/kk_physical_device.c
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
awk '
/^kk_sysmem_(heap_budget|available)\(/ { print prev; copy=1; n++ }
copy { print; if (/^}/) copy=0 }
{ prev=$0 }
END { if (copy || n != 2) exit 1 }
' "$src" > "$tmp/policy.inc"
"${CC:-cc}" -std=c11 -Wall -Werror -fsanitize=integer,undefined -fno-sanitize-recover=all \
    -I"$tmp" -x c - -o "$tmp/test" <<'C'
#include <assert.h>
#include <mach/mach.h>
#include <stdint.h>
#define MIN2(a,b) ((a) < (b) ? (a) : (b))
#define MAX2(a,b) ((a) > (b) ? (a) : (b))
#include "policy.inc"
int main(void)
{
    const uint64_t page = 16384;
    vm_statistics64_data_t vm = { .free_count = 30, .inactive_count = 80,
                                  .external_page_count = 50, .speculative_count = 10 };
    assert(kk_sysmem_available(&vm, page, 0, 0) == 0);
    assert(kk_sysmem_available(&vm, page, 100 * page, 0) == 70 * page);
    uint64_t room = kk_sysmem_available(&vm, page, 100 * page, 80 * page);
    assert(room == 20 * page);
    assert(kk_sysmem_heap_budget(80 * page, 40 * page, room) == 58 * page);
    assert(kk_sysmem_available(&vm, page, 100 * page, UINT64_MAX) == 0);
    vm.inactive_count = 15;
    assert(kk_sysmem_available(&vm, 4096, UINT64_MAX, 0) == 45 * 4096);
    vm.external_page_count = 5; /* counter skew must not wrap */
    assert(kk_sysmem_available(&vm, page, UINT64_MAX, 0) == 30 * page);
    vm.free_count = vm.inactive_count = vm.external_page_count = UINT32_MAX;
    vm.speculative_count = 0;
    assert(kk_sysmem_available(&vm, page, UINT64_MAX, 0) == 2 * page * UINT32_MAX);
    assert(kk_sysmem_heap_budget(100, 0, 0) == 1);
    assert(kk_sysmem_heap_budget(100, 60, 0) == 60);
    assert(kk_sysmem_heap_budget(100, 110, 50) == 100);
    assert(kk_sysmem_heap_budget(UINT64_MAX, UINT64_MAX - 1, UINT64_MAX) == UINT64_MAX);
    return 0;
}
C
"$tmp/test"
printf 'KosmicKrisp memory headroom: ok\n'

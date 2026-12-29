/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Partial MDLs in Wine's driver host. No hardware or physical pages required.
 */
#ifdef __MINGW32__
#include <ntifs.h>
#else
#include <stdarg.h>
#include <ntstatus.h>
#define WIN32_NO_STATUS
#include <windef.h>
#include <winternl.h>
#include <winioctl.h>
#include <ddk/ntddk.h>
#endif

#define CHECK(x) do { if (!(x)) { DbgPrint("partial mdl: line %u: %s\n", __LINE__, #x); \
                                  goto done; } } while (0)

/* Use distinct upper halves to catch a four-byte copy in a 64-bit host. */
static PFN_NUMBER marker(ULONG i)
{
    return ~(ULONG_PTR)0 / 255 * (i + 1);
}

static NTSTATUS test_partial(void)
{
    NTSTATUS result = STATUS_ASSERTION_FAILURE;
    unsigned char *pool, *base, *sub;
    MDL *source = NULL, *target = NULL, *child = NULL;
    PPFN_NUMBER entries;
    unsigned int i;
    CSHORT capacity;

    pool = ExAllocatePool(NonPagedPool, 6 * PAGE_SIZE);
    CHECK(pool != NULL);
    base = (unsigned char *)PAGE_ALIGN(pool + PAGE_SIZE) + 17;
    sub = base + 2 * PAGE_SIZE - 19; /* two bytes before page 2 */
    CHECK(sizeof(PFN_NUMBER) == sizeof(void *));
    CHECK(MmSizeOfMdl(PAGE_ALIGN(base), PAGE_SIZE) == sizeof(MDL) + sizeof(void *));
    CHECK(MmSizeOfMdl(sub, 2) == sizeof(MDL) + sizeof(void *));
    CHECK(MmSizeOfMdl(sub, 3) == sizeof(MDL) + 2 * sizeof(void *));
    CHECK(MmSizeOfMdl(PAGE_ALIGN(base), 0) == sizeof(MDL));
    CHECK(MmSizeOfMdl(PAGE_ALIGN(base), ~(SIZE_T)0) ==
          sizeof(MDL) + ((~(SIZE_T)0 >> PAGE_SHIFT) + 1) * sizeof(void *));

    source = IoAllocateMdl(base, 4 * PAGE_SIZE, FALSE, FALSE, NULL);
    target = IoAllocateMdl(base, 4 * PAGE_SIZE, FALSE, FALSE, NULL);
    child = IoAllocateMdl(base, 1, FALSE, FALSE, NULL);
    CHECK(source && target && child);
    capacity = target->Size;
    CHECK((USHORT)capacity == sizeof(MDL) + 5 * sizeof(void *));
    CHECK(source->Size == capacity);
    MmProbeAndLockPages(source, KernelMode, IoReadAccess);
    for (i = 0; i < 5; ++i) MmGetMdlPfnArray(source)[i] = marker(i);
    entries = MmGetMdlPfnArray(target);
    entries[2] = marker(6);
    /* Wine rejects out-of-range slices and undersized targets without
     * partially modifying the destination. These are host-only checks. */
    MmGetMdlPfnArray(child)[0] = marker(7);
    IoBuildPartialMdl(source, child, sub, 3);
    IoBuildPartialMdl(source, child, base - 1, 1);
    IoBuildPartialMdl(source, child, base + 4 * PAGE_SIZE - 1, 2);
    CHECK(!child->MdlFlags && child->ByteCount == 1 && MmGetMdlPfnArray(child)[0] == marker(7));
    target->MdlFlags |= MDL_ALLOCATED_FIXED_SIZE;
    IoBuildPartialMdl(source, target, sub, 3);
    CHECK(target->MdlFlags == (MDL_PARTIAL | MDL_ALLOCATED_FIXED_SIZE));
    CHECK(target->Size == capacity && target->StartVa == PAGE_ALIGN(sub));
    CHECK(target->ByteOffset == PAGE_SIZE - 2 && target->ByteCount == 3);
    CHECK(entries[0] == marker(1) && entries[1] == marker(2) && entries[2] == marker(6));
    CHECK(MmGetSystemAddressForMdlSafe(target, NormalPagePriority) == sub);
    CHECK(target->MdlFlags & MDL_PARTIAL_HAS_BEEN_MAPPED);
    CHECK(!(source->MdlFlags & MDL_MAPPED_TO_SYSTEM_VA));
    MmPrepareMdlForReuse(target);
    CHECK(!(target->MdlFlags & (MDL_MAPPED_TO_SYSTEM_VA | MDL_PARTIAL_HAS_BEEN_MAPPED)));

    /* Use the original virtual address for the offset, not the system alias. */
    CHECK(MmGetSystemAddressForMdlSafe(source, NormalPagePriority) == base);
    IoBuildPartialMdl(source, target, sub, 0);
    CHECK(target->ByteCount == 2 * PAGE_SIZE + 19 && target->Size == capacity);
    for (i = 0; i < 4; ++i) CHECK(entries[i] == marker(i + 1));
    CHECK(target->MdlFlags & MDL_PARENT_MAPPED_SYSTEM_VA);
    CHECK(!(target->MdlFlags & MDL_PARTIAL_HAS_BEEN_MAPPED));
    CHECK(MmGetSystemAddressForMdlSafe(target, NormalPagePriority) == sub);
    IoBuildPartialMdl(target, child, sub + 2, 1);
    CHECK(MmGetMdlPfnArray(child)[0] == marker(2));
    CHECK(MmGetSystemAddressForMdlSafe(child, NormalPagePriority) == sub + 2);
    MmPrepareMdlForReuse(child);
    CHECK(child->MdlFlags & MDL_MAPPED_TO_SYSTEM_VA);
    CHECK(source->MappedSystemVa == base && (source->MdlFlags & MDL_PAGES_LOCKED));
    IoFreeMdl(child);
    child = NULL;
    MmPrepareMdlForReuse(target);
    MmUnmapLockedPages(base, source);
    MmUnlockPages(source);

    MmInitializeMdl(source, base, 4 * PAGE_SIZE);
    MmBuildMdlForNonPagedPool(source);
    IoBuildPartialMdl(source, target, base + 1, PAGE_SIZE);
    CHECK(target->MdlFlags & MDL_SOURCE_IS_NONPAGED_POOL);
    CHECK(!(target->MdlFlags & (MDL_PARENT_MAPPED_SYSTEM_VA | MDL_PARTIAL_HAS_BEEN_MAPPED)));
    CHECK(MmGetSystemAddressForMdlSafe(target, NormalPagePriority) == base + 1);
    result = STATUS_SUCCESS;

done:
    if (child) IoFreeMdl(child);
    if (target) IoFreeMdl(target);
    if (source)
    {
        if (source->MdlFlags & MDL_MAPPED_TO_SYSTEM_VA) MmUnmapLockedPages(source->MappedSystemVa, source);
        if (source->MdlFlags & MDL_PAGES_LOCKED) MmUnlockPages(source);
        IoFreeMdl(source);
    }
    if (pool) ExFreePool(pool);
    return result;
}

/* A 64 KiB PFN array does not fit in the descriptor's 16-bit Size.
 * The partial descriptor can be reused for a longer span after a short one. */
static NTSTATUS test_large(void)
{
    const ULONG pages = 65536 / sizeof(void *), length = pages * PAGE_SIZE;
    NTSTATUS result = STATUS_ASSERTION_FAILURE;
    MDL *source = NULL, *target = NULL;
    unsigned char *pool, *base;

    pool = ExAllocatePool(NonPagedPool, length + PAGE_SIZE);
    CHECK(pool != NULL);
    base = (unsigned char *)PAGE_ALIGN(pool + PAGE_SIZE);
    CHECK(MmSizeOfMdl(base, length) == 65536 + sizeof(MDL));
    source = IoAllocateMdl(base, length, FALSE, FALSE, NULL);
    target = IoAllocateMdl(base, length, FALSE, FALSE, NULL);
    CHECK(source && target);
    MmBuildMdlForNonPagedPool(source);
    MmGetMdlPfnArray(source)[pages - 1] = marker(8);
    IoBuildPartialMdl(source, target, base + length - 1, 1);
    CHECK(target->ByteCount == 1 && MmGetMdlPfnArray(target)[0] == marker(8));
    MmPrepareMdlForReuse(target);
    IoBuildPartialMdl(source, target, base + 1, 0);
    CHECK(target->ByteCount == length - 1 && MmGetMdlPfnArray(target)[pages - 1] == marker(8));
    CHECK(MmGetSystemAddressForMdlSafe(target, NormalPagePriority) == base + 1);
    result = STATUS_SUCCESS;

done:
    if (target) IoFreeMdl(target);
    if (source) IoFreeMdl(source);
    if (pool) ExFreePool(pool);
    return result;
}

static void NTAPI unload(DRIVER_OBJECT *driver)
{
    (void)driver;
}

NTSTATUS NTAPI DriverEntry(DRIVER_OBJECT *driver, UNICODE_STRING *path)
{
    NTSTATUS status;
    (void)path;
    driver->DriverUnload = unload;
    status = test_partial();
    if (status == STATUS_SUCCESS) status = test_large();
    return status;
}

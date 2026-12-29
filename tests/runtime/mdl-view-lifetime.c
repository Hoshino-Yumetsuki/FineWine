/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Wine-only kernel regression. Use a disposable Wine prefix, not native Windows.
 * DriverEntry fails service startup on assertion failure; WINEDEBUG=+debugstr
 * records the assertion line via DbgPrint. See the patch header for invocation.
 */

#include <stdarg.h>
#include <ntstatus.h>
#define WIN32_NO_STATUS
#include <windef.h>
#include <winbase.h>
#include <winternl.h>
#include <winioctl.h>
#include <ddk/ntddk.h>

/* These private Wine exports are available at runtime but not in the import library. */
static NTSTATUS (WINAPI *create_section)(HANDLE *, ACCESS_MASK, const OBJECT_ATTRIBUTES *,
                                         const LARGE_INTEGER *, ULONG, ULONG, HANDLE);
static NTSTATUS (WINAPI *query_memory)(HANDLE, PVOID, ULONG, PVOID, SIZE_T, SIZE_T *);

struct basic_memory_info  /* MemoryBasicInformation (class 0) */
{
    void *base, *allocation_base;
    ULONG allocation_protect;
    SIZE_T region_size;
    ULONG state, protect, type;
};

#define PAGE_STRIDE 0x4000  /* Distinct pages even on 16 KiB hosts. */
#define NOT_MAPPED_VIEW ((NTSTATUS)0xc0000019)

#define CHECK(expr) do { if (!(expr)) { \
    DbgPrint("mdl-view-lifetime: line %u: %s (last status %#lx)\n", \
             (unsigned int)__LINE__, #expr, (unsigned long)status); \
    goto done; \
} } while (0)

struct unmap_work
{
    void *addr;
    NTSTATUS status;
};

static void NTAPI unmap_section(void *arg)
{
    struct unmap_work *work = arg;

    work->status = ZwUnmapViewOfSection(NtCurrentProcess(), work->addr);
    PsTerminateSystemThread(STATUS_SUCCESS);
}

static void release_mdl(MDL **mdl)
{
    if (!*mdl) return;
    if ((*mdl)->MdlFlags & MDL_MAPPED_TO_SYSTEM_VA) MmUnmapLockedPages((*mdl)->MappedSystemVa, *mdl);
    if ((*mdl)->MdlFlags & MDL_PAGES_LOCKED) MmUnlockPages(*mdl);
    IoFreeMdl(*mdl);
    *mdl = NULL;
}

/* Two disjoint MDLs in one view, neither containing either unmap address.
 * Run both release orders, and race the first release against section unmap.
 */
static NTSTATUS test_lifetime(BOOL race)
{
    HANDLE section = NULL, worker = NULL;
    OBJECT_ATTRIBUTES attr;
    LARGE_INTEGER size;
    SIZE_T view_size = 0;
    void *base = NULL;
    MDL *first = NULL, *second = NULL, *late = NULL;
    volatile unsigned char *a, *b;
    struct unmap_work work;
    struct basic_memory_info mem;
    NTSTATUS status = STATUS_SUCCESS, result = STATUS_UNSUCCESSFUL;

    size.QuadPart = 3 * PAGE_STRIDE;
    InitializeObjectAttributes(&attr, NULL, OBJ_KERNEL_HANDLE, NULL, NULL);
    status = create_section(&section, SECTION_MAP_READ | SECTION_MAP_WRITE, &attr, &size,
                            PAGE_READWRITE, SEC_COMMIT, NULL);
    CHECK(NT_SUCCESS(status));
    status = ZwMapViewOfSection(section, NtCurrentProcess(), &base, 0, 0, NULL, &view_size,
                               ViewUnmap, 0, PAGE_READWRITE);
    CHECK(NT_SUCCESS(status));
    a = (unsigned char *)base + 64;
    b = (unsigned char *)base + PAGE_STRIDE + 64;
    *a = 0x2d;
    *b = 0x71;

    first = IoAllocateMdl((void *)a, 64, FALSE, FALSE, NULL);
    second = IoAllocateMdl((void *)b, 64, FALSE, FALSE, NULL);
    CHECK(first && second);
    MmProbeAndLockPages(first, KernelMode, IoReadAccess);
    MmProbeAndLockPages(second, KernelMode, IoReadAccess);
    CHECK(MmMapLockedPages(first, KernelMode) == a);
    CHECK(MmMapLockedPages(first, KernelMode) == a);  /* no duplicate reference */
    CHECK(MmMapLockedPagesSpecifyCache(second, KernelMode, MmCached, NULL, FALSE, NormalPagePriority) == b);

    work.addr = (char *)base + 2 * PAGE_STRIDE + 64;
    if (race)
    {
        status = PsCreateSystemThread(&worker, THREAD_ALL_ACCESS, &attr, NULL, NULL, unmap_section, &work);
        CHECK(NT_SUCCESS(status));
        release_mdl(&first);
        status = ZwWaitForSingleObject(worker, FALSE, NULL);
        CHECK(status == STATUS_SUCCESS);
        status = work.status;
    }
    else status = ZwUnmapViewOfSection(NtCurrentProcess(), base);
    CHECK(status == STATUS_SUCCESS);
    status = ZwUnmapViewOfSection(NtCurrentProcess(), base);
    CHECK(status == NOT_MAPPED_VIEW);
    status = query_memory(NtCurrentProcess(), (void *)b, 0, &mem, sizeof(mem), NULL);
    CHECK(NT_SUCCESS(status) && mem.state == MEM_COMMIT && mem.allocation_base == base);
    CHECK(*b == 0x71);

    late = IoAllocateMdl((void *)b, 64, FALSE, FALSE, NULL);
    CHECK(late != NULL);
    MmProbeAndLockPages(late, KernelMode, IoReadAccess);
    CHECK(!MmMapLockedPages(late, KernelMode));
    CHECK(!(late->MdlFlags & MDL_MAPPED_TO_SYSTEM_VA));

    if (race) MmUnlockPages(second);  /* Releases the system alias implicitly. */
    else
    {
        IoFreeMdl(second);
        second = NULL;
        status = query_memory(NtCurrentProcess(), (void *)a, 0, &mem, sizeof(mem), NULL);
        CHECK(NT_SUCCESS(status) && mem.state == MEM_COMMIT && mem.allocation_base == base);
        CHECK(*a == 0x2d);
        release_mdl(&first);
    }
    status = query_memory(NtCurrentProcess(), base, 0, &mem, sizeof(mem), NULL);
    CHECK(NT_SUCCESS(status) && mem.state == MEM_FREE);
    status = ZwUnmapViewOfSection(NtCurrentProcess(), base);
    CHECK(status == NOT_MAPPED_VIEW);
    result = STATUS_SUCCESS;

done:
    if (worker)
    {
        ZwWaitForSingleObject(worker, FALSE, NULL);
        ZwClose(worker);
    }
    release_mdl(&late);
    release_mdl(&second);
    release_mdl(&first);
    if (base) ZwUnmapViewOfSection(NtCurrentProcess(), base);
    if (section) ZwClose(section);
    return result;
}

/* An already mapped parent lends its alias; otherwise the partial MDL
 * acquires and drops its own section reference, including on reuse. */
static NTSTATUS test_partial_view(BOOL mapped_parent, BOOL reuse)
{
    NTSTATUS status = STATUS_SUCCESS, result = STATUS_UNSUCCESSFUL;
    MDL *parent = NULL, *part = NULL;
    struct basic_memory_info mem;
    HANDLE section = NULL;
    OBJECT_ATTRIBUTES attr;
    LARGE_INTEGER size;
    SIZE_T view_size = 0;
    void *base = NULL;
    unsigned char *sub;

    size.QuadPart = 2 * PAGE_STRIDE;
    InitializeObjectAttributes(&attr, NULL, OBJ_KERNEL_HANDLE, NULL, NULL);
    status = create_section(&section, SECTION_MAP_READ | SECTION_MAP_WRITE, &attr, &size,
                            PAGE_READWRITE, SEC_COMMIT, NULL);
    CHECK(NT_SUCCESS(status));
    status = ZwMapViewOfSection(section, NtCurrentProcess(), &base, 0, 0, NULL, &view_size,
                               ViewUnmap, 0, PAGE_READWRITE);
    CHECK(NT_SUCCESS(status));
    sub = (unsigned char *)base + PAGE_STRIDE - 5;
    parent = IoAllocateMdl(base, 2 * PAGE_STRIDE, FALSE, FALSE, NULL);
    part = IoAllocateMdl(sub, 16, FALSE, FALSE, NULL);
    CHECK(parent && part);
    MmProbeAndLockPages(parent, KernelMode, IoReadAccess);
    if (mapped_parent) CHECK(MmMapLockedPages(parent, KernelMode) == base);
    IoBuildPartialMdl(parent, part, sub, 16);
    CHECK(MmGetSystemAddressForMdlSafe(part, NormalPagePriority) == sub);
    CHECK(MmGetSystemAddressForMdlSafe(part, NormalPagePriority) == sub);
    status = ZwUnmapViewOfSection(NtCurrentProcess(), base);
    CHECK(status == STATUS_SUCCESS);
    status = query_memory(NtCurrentProcess(), base, 0, &mem, sizeof(mem), NULL);
    CHECK(NT_SUCCESS(status) && mem.state == MEM_COMMIT);
    if (reuse) MmPrepareMdlForReuse(part);
    else
    {
        IoFreeMdl(part);
        part = NULL;
    }
    if (mapped_parent)
    {
        status = query_memory(NtCurrentProcess(), base, 0, &mem, sizeof(mem), NULL);
        CHECK(NT_SUCCESS(status) && mem.state == MEM_COMMIT);
        release_mdl(&parent);
    }
    status = query_memory(NtCurrentProcess(), base, 0, &mem, sizeof(mem), NULL);
    CHECK(NT_SUCCESS(status) && mem.state == MEM_FREE);
    base = NULL;
    result = STATUS_SUCCESS;

done:
    if (part) IoFreeMdl(part);
    release_mdl(&parent);
    if (base) ZwUnmapViewOfSection(NtCurrentProcess(), base);
    if (section) ZwClose(section);
    return result;
}

static void NTAPI unload(DRIVER_OBJECT *driver)
{
    (void)driver;
}

NTSTATUS NTAPI DriverEntry(DRIVER_OBJECT *driver, UNICODE_STRING *path)
{
    UNICODE_STRING name;
    NTSTATUS status;
    (void)path;

    RtlInitUnicodeString(&name, L"ZwCreateSection");
    create_section = MmGetSystemRoutineAddress(&name);
    RtlInitUnicodeString(&name, L"ZwQueryVirtualMemory");
    query_memory = MmGetSystemRoutineAddress(&name);
    if (!create_section || !query_memory) return STATUS_PROCEDURE_NOT_FOUND;
    driver->DriverUnload = unload;
    status = test_lifetime(FALSE);
    if (status == STATUS_SUCCESS) status = test_lifetime(TRUE);
    if (status == STATUS_SUCCESS) status = test_partial_view(FALSE, FALSE);
    if (status == STATUS_SUCCESS) status = test_partial_view(FALSE, TRUE);
    if (status == STATUS_SUCCESS) status = test_partial_view(TRUE, FALSE);
    if (status == STATUS_SUCCESS) status = test_partial_view(TRUE, TRUE);
    if (status == STATUS_SUCCESS) DbgPrint("mdl-view-lifetime: passed\n");
    return status;
}

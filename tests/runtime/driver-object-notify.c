/* SPDX-License-Identifier: LGPL-2.1-or-later
 * ARM64 FineWine, private C:-only SCM. Service start is the test result.
 */
#include <stdarg.h>
#include <ddk/ntifs.h>

#ifdef _NTDDK_INCLUDED_
/* ReactOS/MinGW declares the address of Wine's imported object pointer. */
#define process_type (*PsProcessType)
#define process_type_slot PsProcessType
#ifndef PROCESS_QUERY_LIMITED_INFORMATION
#define PROCESS_QUERY_LIMITED_INFORMATION 0x1000
#endif
/* The MinGW inline reads the host GS slot, not the kernel's KTHREAD. */
static PETHREAD current_thread(void)
{
    UNICODE_STRING name = RTL_CONSTANT_STRING(L"PsGetCurrentThread");
    PETHREAD (NTAPI *get_current)(void) = (PETHREAD (NTAPI *)(void))MmGetSystemRoutineAddress(&name);
    return get_current ? get_current() : NULL;
}
#else
extern DECLSPEC_IMPORT POBJECT_TYPE PsProcessType;
#define process_type PsProcessType
#define process_type_slot (&PsProcessType)
#define current_thread PsGetCurrentThread
#endif
extern DECLSPEC_IMPORT PEPROCESS PsInitialSystemProcess;

static PEPROCESS self;
static PETHREAD owner, system_owner;
static HANDLE host_pid;
static struct sample { unsigned int pre, post; } plain, kernel, reference, removed, system_sample, *active;
static BOOL bad;

/* Only synchronous operations on the test host itself, on the entry thread. */
static BOOL ours(void *object)
{
    return current_thread() == owner && object == self && active;
}

static OB_PREOP_CALLBACK_STATUS WINAPI pre(void *context, OB_PRE_OPERATION_INFORMATION *info)
{
    if (active == &system_sample && info->Object == self)
    {
        ++system_sample.pre;
        if (context != self || info->Operation != OB_OPERATION_HANDLE_CREATE ||
            info->ObjectType != process_type || info->KernelHandle || info->CallContext ||
            current_thread() != system_owner || PsGetCurrentProcessId() != (HANDLE)4 ||
            PsGetCurrentProcess() != PsInitialSystemProcess || !info->Parameters ||
            info->Parameters->CreateHandleInformation.OriginalDesiredAccess != PROCESS_DUP_HANDLE ||
            info->Parameters->CreateHandleInformation.DesiredAccess != PROCESS_DUP_HANDLE)
            bad = TRUE;
        else info->CallContext = &system_sample;
        return OB_PREOP_SUCCESS;
    }
    if (!ours(info->Object)) return OB_PREOP_SUCCESS;
    ++active->pre;
    if (active == &reference || active == &removed) return OB_PREOP_SUCCESS;
    if (context != self || info->Operation != OB_OPERATION_HANDLE_CREATE || info->ObjectType != process_type ||
        info->KernelHandle != (active == &kernel) || active->post || info->CallContext || !info->Parameters ||
        info->Parameters->CreateHandleInformation.OriginalDesiredAccess != PROCESS_QUERY_LIMITED_INFORMATION ||
        info->Parameters->CreateHandleInformation.DesiredAccess != PROCESS_QUERY_LIMITED_INFORMATION)
        bad = TRUE;
    else info->CallContext = active; /* Distinct cookie for each open, never change access. */
    return OB_PREOP_SUCCESS;
}

static void WINAPI post(void *context, OB_POST_OPERATION_INFORMATION *info)
{
    if (active == &system_sample && info->Object == self)
    {
        ++system_sample.post;
        if (context != self || info->Operation != OB_OPERATION_HANDLE_CREATE ||
            info->ObjectType != process_type || info->KernelHandle ||
            current_thread() != system_owner || PsGetCurrentProcessId() != (HANDLE)4 ||
            PsGetCurrentProcess() != PsInitialSystemProcess || system_sample.pre != 1 ||
            info->CallContext != &system_sample || info->ReturnStatus || !info->Parameters ||
            info->Parameters->CreateHandleInformation.GrantedAccess != PROCESS_DUP_HANDLE)
            bad = TRUE;
        return;
    }
    if (!ours(info->Object)) return;
    ++active->post;
    if (active == &reference || active == &removed) return;
    if (context != self || info->Operation != OB_OPERATION_HANDLE_CREATE || info->ObjectType != process_type ||
        info->KernelHandle != (active == &kernel) || active->pre != 1 || info->CallContext != active ||
        info->ReturnStatus || !info->Parameters ||
        info->Parameters->CreateHandleInformation.GrantedAccess != PROCESS_QUERY_LIMITED_INFORMATION)
        bad = TRUE;
}

static void WINAPI system_thread(void *context)
{
    NTSTATUS (WINAPI *open_process)(HANDLE *, ACCESS_MASK, const OBJECT_ATTRIBUTES *, const CLIENT_ID *);
    UNICODE_STRING name = RTL_CONSTANT_STRING(L"ZwOpenProcess");
    CLIENT_ID id = { host_pid, 0 };
    OBJECT_ATTRIBUTES attr;
    HANDLE process = NULL;
    NTSTATUS status;

    (void)context;
    InitializeObjectAttributes(&attr, NULL, 0, NULL, NULL);
    system_owner = current_thread();
    if (!system_owner || system_owner == owner || !PsGetCurrentThreadId()) bad = TRUE;
    open_process = MmGetSystemRoutineAddress(&name);
    if (!open_process) { bad = TRUE; return; }
    active = &system_sample;
    status = open_process(&process, PROCESS_DUP_HANDLE, &attr, &id);
    active = NULL;
    if (status || !process || process == NtCurrentProcess()) bad = TRUE;
    if (process) ZwClose(process);
}

static BOOL open_self(struct sample *sample, ULONG attributes)
{
    HANDLE handle = NULL;
    void *object = NULL;
    NTSTATUS status;
    BOOL same;

    active = sample;
    status = ObOpenObjectByPointer(self, attributes, NULL, PROCESS_QUERY_LIMITED_INFORMATION,
                                   process_type, KernelMode, &handle);
    active = NULL;
    if (status || !handle || handle == NtCurrentProcess()) return FALSE;

    active = sample == &removed ? &removed : &reference;
    status = ObReferenceObjectByHandle(handle, PROCESS_QUERY_LIMITED_INFORMATION, process_type,
                                       KernelMode, &object, NULL);
    active = NULL;
    same = !status && object == self;
    if (!status && object) ObDereferenceObject(object);
    return !ZwClose(handle) && same;
}

static void WINAPI unload(DRIVER_OBJECT *driver) { (void)driver; }

NTSTATUS WINAPI DriverEntry(DRIVER_OBJECT *driver, UNICODE_STRING *key)
{
    OB_OPERATION_REGISTRATION op = { process_type_slot, OB_OPERATION_HANDLE_CREATE, pre, post };
    OB_CALLBACK_REGISTRATION reg = { OB_FLT_REGISTRATION_VERSION, 1, RTL_CONSTANT_STRING(L"321789.42"),
                                     PsGetCurrentProcess(), &op };
    void *registration = NULL;
    HANDLE thread = NULL;
    OBJECT_ATTRIBUTES attr;
    BOOL ok;

    (void)key;
    InitializeObjectAttributes(&attr, NULL, OBJ_KERNEL_HANDLE, NULL, NULL);
    self = reg.RegistrationContext;
    owner = current_thread();
    host_pid = PsGetCurrentProcessId();
    if (!self || !owner || !process_type || ObRegisterCallbacks(&reg, &registration) || !registration)
        return STATUS_UNSUCCESSFUL;

    ok = open_self(&plain, 0);
    ok &= open_self(&kernel, OBJ_KERNEL_HANDLE);
    if (PsCreateSystemThread(&thread, THREAD_ALL_ACCESS, &attr, NULL, NULL, system_thread, NULL))
        ok = FALSE;
    if (thread && ZwWaitForSingleObject(thread, FALSE, NULL)) ok = FALSE;
    if (thread) ZwClose(thread);
    ObUnRegisterCallbacks(registration);
    ok &= open_self(&removed, OBJ_KERNEL_HANDLE);
    if (!ok || bad || plain.pre != 1 || plain.post != 1 || kernel.pre != 1 || kernel.post != 1 ||
        reference.pre || reference.post || removed.pre || removed.post ||
        system_sample.pre != 1 || system_sample.post != 1)
    {
        DbgPrint("object-notify: handles=%d bad=%d plain=%u/%u kernel=%u/%u ref=%u/%u removed=%u/%u system=%u/%u\n",
                 ok, bad, plain.pre, plain.post, kernel.pre, kernel.post,
                 reference.pre, reference.post, removed.pre, removed.post, system_sample.pre, system_sample.post);
        return STATUS_UNSUCCESSFUL;
    }
    driver->DriverUnload = unload;
    return STATUS_SUCCESS;
}

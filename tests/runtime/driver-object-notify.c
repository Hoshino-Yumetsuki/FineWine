/* SPDX-License-Identifier: LGPL-2.1-or-later
 * ARM64 FineWine, private C:-only SCM. Service start is the test result.
 */
#include <stdarg.h>
#include <windef.h>
#include <winternl.h>
#include <winioctl.h>
#include <ddk/ntifs.h>

extern DECLSPEC_IMPORT POBJECT_TYPE PsProcessType;

static PEPROCESS self;
static PETHREAD owner;
static struct sample { unsigned int pre, post; } plain, kernel, reference, removed, *active;
static BOOL bad;

/* Only synchronous operations on the test host itself, on the entry thread. */
static BOOL ours(void *object)
{
    return PsGetCurrentThread() == owner && object == self && active;
}

static OB_PREOP_CALLBACK_STATUS WINAPI pre(void *context, OB_PRE_OPERATION_INFORMATION *info)
{
    if (!ours(info->Object)) return OB_PREOP_SUCCESS;
    ++active->pre;
    if (active == &reference || active == &removed) return OB_PREOP_SUCCESS;
    if (context != self || info->Operation != OB_OPERATION_HANDLE_CREATE || info->ObjectType != PsProcessType ||
        info->KernelHandle != (active == &kernel) || active->post || info->CallContext || !info->Parameters ||
        info->Parameters->CreateHandleInformation.OriginalDesiredAccess != PROCESS_QUERY_LIMITED_INFORMATION ||
        info->Parameters->CreateHandleInformation.DesiredAccess != PROCESS_QUERY_LIMITED_INFORMATION)
        bad = TRUE;
    else info->CallContext = active; /* Distinct cookie for each open, never change access. */
    return OB_PREOP_SUCCESS;
}

static void WINAPI post(void *context, OB_POST_OPERATION_INFORMATION *info)
{
    if (!ours(info->Object)) return;
    ++active->post;
    if (active == &reference || active == &removed) return;
    if (context != self || info->Operation != OB_OPERATION_HANDLE_CREATE || info->ObjectType != PsProcessType ||
        info->KernelHandle != (active == &kernel) || active->pre != 1 || info->CallContext != active ||
        info->ReturnStatus || !info->Parameters ||
        info->Parameters->CreateHandleInformation.GrantedAccess != PROCESS_QUERY_LIMITED_INFORMATION)
        bad = TRUE;
}

static BOOL open_self(struct sample *sample, ULONG attributes)
{
    HANDLE handle = NULL;
    void *object = NULL;
    NTSTATUS status;
    BOOL same;

    active = sample;
    status = ObOpenObjectByPointer(self, attributes, NULL, PROCESS_QUERY_LIMITED_INFORMATION,
                                   PsProcessType, KernelMode, &handle);
    active = NULL;
    if (status || !handle || handle == NtCurrentProcess()) return FALSE;

    active = sample == &removed ? &removed : &reference;
    status = ObReferenceObjectByHandle(handle, PROCESS_QUERY_LIMITED_INFORMATION, PsProcessType,
                                       KernelMode, &object, NULL);
    active = NULL;
    same = !status && object == self;
    if (!status && object) ObDereferenceObject(object);
    return !ZwClose(handle) && same;
}

static void WINAPI unload(DRIVER_OBJECT *driver) { (void)driver; }

NTSTATUS WINAPI DriverEntry(DRIVER_OBJECT *driver, UNICODE_STRING *key)
{
    OB_OPERATION_REGISTRATION op = { &PsProcessType, OB_OPERATION_HANDLE_CREATE, pre, post };
    OB_CALLBACK_REGISTRATION reg = { OB_FLT_REGISTRATION_VERSION, 1, RTL_CONSTANT_STRING(L"321789.42"),
                                     PsGetCurrentProcess(), &op };
    void *registration = NULL;
    BOOL ok;

    (void)key;
    self = reg.RegistrationContext;
    owner = PsGetCurrentThread();
    if (!self || !owner || !PsProcessType || ObRegisterCallbacks(&reg, &registration) || !registration)
        return STATUS_UNSUCCESSFUL;

    ok = open_self(&plain, 0);
    ok &= open_self(&kernel, OBJ_KERNEL_HANDLE);
    ObUnRegisterCallbacks(registration);
    ok &= open_self(&removed, OBJ_KERNEL_HANDLE);
    if (!ok || bad || plain.pre != 1 || plain.post != 1 || kernel.pre != 1 || kernel.post != 1 ||
        reference.pre || reference.post || removed.pre || removed.post)
    {
        DbgPrint("object-notify: handles=%d bad=%d plain=%u/%u kernel=%u/%u ref=%u/%u removed=%u/%u\n",
                 ok, bad, plain.pre, plain.post, kernel.pre, kernel.post,
                 reference.pre, reference.post, removed.pre, removed.post);
        return STATUS_UNSUCCESSFUL;
    }
    driver->DriverUnload = unload;
    return STATUS_SUCCESS;
}

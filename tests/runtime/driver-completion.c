/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Three private devices forward a driver-created IRP. The bottom device
 * returns pending and the test completes it after dispatch has unwound.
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

#define SUCCESS_ONLY SL_INVOKE_ON_SUCCESS
#define ERROR_ONLY SL_INVOKE_ON_ERROR
#define CANCEL_ONLY SL_INVOKE_ON_CANCEL
#define ALWAYS (SUCCESS_ONLY | ERROR_ONLY | CANCEL_ONLY)

enum action { forward, consume, resume, change_status };
struct scenario
{
    NTSTATUS status;
    UCHAR flags;
    BOOLEAN cancel, invoke;
    enum action action;
};
static const struct scenario cases[] =
{
    {STATUS_SUCCESS, 0, FALSE, FALSE, forward},
    {STATUS_SUCCESS, ERROR_ONLY, FALSE, FALSE, forward},
    {STATUS_ACCESS_DENIED, SUCCESS_ONLY, FALSE, FALSE, forward},
    {STATUS_OBJECT_NAME_EXISTS, SUCCESS_ONLY, FALSE, TRUE, forward},
    {STATUS_OBJECT_NAME_EXISTS, ERROR_ONLY, FALSE, FALSE, forward},
    {STATUS_BUFFER_OVERFLOW, ERROR_ONLY, FALSE, TRUE, forward},
    {STATUS_CANCELLED, CANCEL_ONLY, FALSE, FALSE, forward},
    {STATUS_CANCELLED, CANCEL_ONLY, TRUE, TRUE, forward},
    {STATUS_CANCELLED, ERROR_ONLY, TRUE, TRUE, forward},
    {STATUS_CANCELLED, ALWAYS, TRUE, TRUE, forward},
    {STATUS_SUCCESS, SUCCESS_ONLY, FALSE, TRUE, consume},
    {STATUS_SUCCESS, ALWAYS, FALSE, TRUE, resume},
    {STATUS_ACCESS_DENIED, ALWAYS, FALSE, TRUE, change_status},
};

static DEVICE_OBJECT *devices[3];
static const struct scenario *test;
static BOOLEAN extended, failed;
static unsigned int middle_calls, upper_calls, final_calls;

static NTSTATUS NTAPI finish(DEVICE_OBJECT *device, IRP *irp, void *context)
{
    if (device || irp != context || irp->CurrentLocation != 4) failed = TRUE;
    ++final_calls;
    return STATUS_MORE_PROCESSING_REQUIRED; /* The creator frees the IRP. */
}

static NTSTATUS NTAPI upper(DEVICE_OBJECT *device, IRP *irp, void *context)
{
    if (device != devices[2] || context != test || irp->CurrentLocation != 3 ||
        irp->PendingReturned != (test->action != consume) ||
        irp->IoStatus.Status != (test->action == change_status ? STATUS_SUCCESS : test->status)) failed = TRUE;
    ++upper_calls;
    if (irp->PendingReturned) IoMarkIrpPending(irp);
    return STATUS_SUCCESS;
}

static NTSTATUS NTAPI middle(DEVICE_OBJECT *device, IRP *irp, void *context)
{
    if (device != devices[1] || context != test || irp->CurrentLocation != 2 || !irp->PendingReturned ||
        irp->IoStatus.Status != test->status || !!irp->Cancel != test->cancel) failed = TRUE;
    ++middle_calls;
    if (test->action == change_status) irp->IoStatus.Status = STATUS_SUCCESS;
    if (test->action != consume) IoMarkIrpPending(irp);
    return test->action == resume ? STATUS_MORE_PROCESSING_REQUIRED : STATUS_SUCCESS;
}

static NTSTATUS NTAPI dispatch(DEVICE_OBJECT *device, IRP *irp)
{
    PIO_COMPLETION_ROUTINE routine;
    UCHAR flags;
    NTSTATUS status;

    if (device == devices[0])
    {
        IoMarkIrpPending(irp);
        return STATUS_PENDING;
    }
    IoCopyCurrentIrpStackLocationToNext(irp);
    routine = device == devices[1] ? middle : upper;
    flags = device == devices[1] ? test->flags : (test->action == change_status ? SUCCESS_ONLY : ALWAYS);
    if (flags)
    {
        if (extended)
        {
            status = IoSetCompletionRoutineEx(device, irp, routine, (void *)test,
                                               !!(flags & SUCCESS_ONLY), !!(flags & ERROR_ONLY), !!(flags & CANCEL_ONLY));
            if (status)
            {
                irp->IoStatus.Status = status;
                IoCompleteRequest(irp, IO_NO_INCREMENT);
                return status;
            }
        }
        else IoSetCompletionRoutine(irp, routine, (void *)test,
                                    !!(flags & SUCCESS_ONLY), !!(flags & ERROR_ONLY), !!(flags & CANCEL_ONLY));
    }
    return IoCallDriver(devices[device == devices[1] ? 0 : 1], irp);
}

static BOOLEAN run_case(void)
{
    IRP *irp = IoAllocateIrp(3, FALSE);
    NTSTATUS status;

    if (!irp) return FALSE;
    failed = FALSE;
    middle_calls = upper_calls = final_calls = 0;
    IoGetNextIrpStackLocation(irp)->MajorFunction = IRP_MJ_DEVICE_CONTROL;
    IoSetCompletionRoutine(irp, finish, irp, TRUE, TRUE, TRUE);
    status = IoCallDriver(devices[2], irp);
    if (status == STATUS_PENDING)
    {
        if (test->cancel) IoCancelIrp(irp);
        irp->IoStatus.Status = test->status;
        IoCompleteRequest(irp, IO_NO_INCREMENT);
        if (test->action == resume)
        {
            if (middle_calls != 1 || upper_calls || final_calls) failed = TRUE;
            else IoCompleteRequest(irp, IO_NO_INCREMENT);
        }
    }
    else failed = TRUE;
    if (middle_calls != test->invoke || upper_calls != 1 || final_calls != 1) failed = TRUE;
    if (final_calls) IoFreeIrp(irp);
    return !failed;
}

static void NTAPI unload(DRIVER_OBJECT *driver)
{
    (void)driver;
}

NTSTATUS NTAPI DriverEntry(DRIVER_OBJECT *driver, UNICODE_STRING *path)
{
    unsigned int i, pass, failures = 0;
    NTSTATUS status;

    (void)path;
    driver->DriverUnload = unload;
    driver->MajorFunction[IRP_MJ_DEVICE_CONTROL] = dispatch;
    for (i = 0; i < 3; ++i)
    {
        status = IoCreateDevice(driver, 0, NULL, FILE_DEVICE_UNKNOWN, 0, FALSE, &devices[i]);
        if (status) goto done;
        devices[i]->Flags &= ~DO_DEVICE_INITIALIZING;
    }
    for (pass = 0; pass < 2; ++pass)
    {
        extended = pass != 0;
        for (i = 0; i < sizeof(cases) / sizeof(cases[0]); ++i)
        {
            test = &cases[i];
            if (!run_case())
            {
                DbgPrint("completion: ex %u case %u callbacks %u/%u/%u\n", pass, i, middle_calls, upper_calls, final_calls);
                ++failures;
            }
        }
    }
    DbgPrint("completion probe: %u x %u cases, %u failures\n", pass, i, failures);
    status = failures ? STATUS_ASSERTION_FAILURE : STATUS_SUCCESS;
done:
    for (i = 0; i < 3; ++i) if (devices[i]) IoDeleteDevice(devices[i]);
    return status;
}

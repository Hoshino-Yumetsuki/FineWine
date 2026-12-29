/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Kernel-built buffered IOCTLs sent only to our own unnamed device.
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

#define IOCTL_TEST CTL_CODE(FILE_DEVICE_UNKNOWN, 0x800, METHOD_BUFFERED, FILE_ANY_ACCESS)
#define PAD 4

static const UCHAR input[] = "0123456789abcdef", reply[] = "ABCDEFGHIJKLMNOP";

static const struct test_case
{
    ULONG in_len, out_len, information;
    NTSTATUS status;
    enum { immediate, delayed, retained } mode;
} cases[] =
{
    {  4, 16, 16, STATUS_SUCCESS,           immediate },
    { 16,  4,  4, STATUS_SUCCESS,           immediate },
    {  0, 16, 16, STATUS_SUCCESS,           immediate },
    { 16,  0,  0, STATUS_SUCCESS,           immediate },
    {  0,  0,  0, STATUS_SUCCESS,           immediate },
    {  4, 16,  7, STATUS_SUCCESS,           delayed   },
    {  4, 16, 16, STATUS_SUCCESS,           retained  },
    {  4, 16,  4, STATUS_INVALID_PARAMETER, immediate },
    {  4, 16,  5, STATUS_BUFFER_OVERFLOW,   immediate },
    /* A successful dispatch cannot return more than the original output size. */
    { 16,  4,  5, STATUS_SUCCESS,           retained  },
};

/* Back even a short input with the full capacity, plus guards on both sides. */
struct buffers
{
    UCHAR in[PAD + 16 + PAD], out[PAD + 16 + PAD];
};

struct request
{
    const struct test_case *test;
    struct buffers buffers;
    IRP *saved;
};

static NTSTATUS NTAPI retain(DEVICE_OBJECT *device, IRP *irp, void *context)
{
    struct request *req = context;
    (void)device;
    req->saved = irp;
    return STATUS_MORE_PROCESSING_REQUIRED;
}

static NTSTATUS NTAPI dispatch(DEVICE_OBJECT *device, IRP *irp)
{
    struct request *req = device->DeviceExtension;
    const struct test_case *test = req->test;
    IO_STACK_LOCATION *stack = IoGetCurrentIrpStackLocation(irp);
    void *system = irp->AssociatedIrp.SystemBuffer;

    /* Reject legacy pass-through before reading input or writing any reply. */
    if (irp->RequestorMode != KernelMode || irp->MdlAddress ||
        stack->Parameters.DeviceIoControl.IoControlCode != IOCTL_TEST ||
        stack->Parameters.DeviceIoControl.InputBufferLength != test->in_len ||
        stack->Parameters.DeviceIoControl.OutputBufferLength != test->out_len ||
        irp->UserBuffer != (test->out_len ? req->buffers.out + PAD : NULL) ||
        !!system != !!(test->in_len || test->out_len) ||
        system == req->buffers.in + PAD || system == req->buffers.out + PAD ||
        (test->in_len && RtlCompareMemory(system, input, test->in_len) != test->in_len))
    {
        irp->IoStatus.Status = STATUS_ASSERTION_FAILURE;
        irp->IoStatus.Information = 0;
        IoCompleteRequest(irp, IO_NO_INCREMENT);
        return STATUS_ASSERTION_FAILURE;
    }

    /* Dirty the whole output, even for a short transfer or an error. */
    if (test->out_len) RtlCopyMemory(system, reply, test->out_len);
    irp->IoStatus.Status = test->status;
    irp->IoStatus.Information = test->information;
    if (test->mode == delayed)
    {
        IoMarkIrpPending(irp);
        req->saved = irp;
        return STATUS_PENDING;
    }
    IoCompleteRequest(irp, IO_NO_INCREMENT);
    return test->status;
}

static BOOLEAN run_case(DEVICE_OBJECT *device, const struct test_case *test)
{
    struct request *req = device->DeviceExtension;
    struct buffers expected;
    IO_STATUS_BLOCK iosb;
    KEVENT event;
    NTSTATUS status;
    BOOLEAN ok, too_large = test->information > test->out_len;
    IRP *irp;

    req->test = test;
    req->saved = NULL;
    RtlFillMemory(&expected, sizeof(expected), 0xcc);
    RtlCopyMemory(expected.in + PAD, input, test->in_len);
    req->buffers = expected;
    KeInitializeEvent(&event, NotificationEvent, FALSE);
    iosb.Status = STATUS_PENDING;
    iosb.Information = ~(ULONG_PTR)0;
    irp = IoBuildDeviceIoControlRequest(IOCTL_TEST, device,
            test->in_len ? req->buffers.in + PAD : NULL, test->in_len,
            test->out_len ? req->buffers.out + PAD : NULL, test->out_len, FALSE, &event, &iosb);
    if (!irp) return FALSE;

    /* Dispatch must see the snapshot taken at build time. */
    if (test->in_len) req->buffers.in[PAD] = expected.in[PAD] = 0xff;
    if (test->mode == retained) IoSetCompletionRoutine(irp, retain, req, TRUE, FALSE, FALSE);
    status = IoCallDriver(device, irp);
    ok = status == (test->mode == delayed ? STATUS_PENDING : test->status) &&
         !!req->saved == (test->mode != immediate);
    if (req->saved)
    {
        /* Only the pending dispatch or the retaining callback gives us ownership. */
        if (KeReadStateEvent(&event)) return FALSE;
        if (iosb.Status != STATUS_PENDING || iosb.Information != ~(ULONG_PTR)0 ||
            RtlCompareMemory(&req->buffers, &expected, sizeof(expected)) != sizeof(expected)) ok = FALSE;
        IoCompleteRequest(req->saved, IO_NO_INCREMENT);
    }
    if (!too_large && !NT_ERROR(test->status)) RtlCopyMemory(expected.out + PAD, reply, test->information);
    return ok && KeReadStateEvent(&event) &&
           iosb.Status == (too_large ? STATUS_INVALID_BUFFER_SIZE : test->status) &&
           iosb.Information == (too_large ? 0 : test->information) &&
           RtlCompareMemory(&req->buffers, &expected, sizeof(expected)) == sizeof(expected);
}

static void NTAPI unload(DRIVER_OBJECT *driver)
{
    (void)driver;
}

NTSTATUS NTAPI DriverEntry(DRIVER_OBJECT *driver, UNICODE_STRING *path)
{
    DEVICE_OBJECT *device;
    NTSTATUS status;
    unsigned int i;
    (void)path;
    driver->DriverUnload = unload;
    driver->MajorFunction[IRP_MJ_DEVICE_CONTROL] = dispatch;
    status = IoCreateDevice(driver, sizeof(struct request), NULL, FILE_DEVICE_UNKNOWN, 0, FALSE, &device);
    if (status) return status;
    device->Flags &= ~DO_DEVICE_INITIALIZING;
    for (i = 0; i < sizeof(cases) / sizeof(cases[0]); ++i)
    {
        if (run_case(device, &cases[i])) continue;
        DbgPrint("buffered ioctl: case %u failed\n", i);
        status = STATUS_ASSERTION_FAILURE;
    }
    IoDeleteDevice(device);
    if (!status) DbgPrint("buffered ioctl probe: passed\n");
    return status;
}

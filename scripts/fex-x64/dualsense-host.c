/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Native side of the FEX controller bus. Stage the standard runtime's actual
 * IOHID/trigger translation into this translation unit, not the guest ELF.
 * Never open a keyboard, mouse, non-Sony controller, or raw host device path.
 * IOHID, guest requests, disconnects and removal all run on one private thread. */
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/hid/IOHIDLib.h>
#include <IOKit/usb/IOUSBLib.h>
#include <mach/mach.h>
#include <math.h>
#include <sys/stat.h>
#include <stdatomic.h>
#include <pthread.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "dualsense-wire.h"

static const char fw_controller_abi[] __attribute__((used)) = "FineWine.DualSense.WSD.v1";
typedef uint8_t BYTE;
typedef uint16_t UINT16, USHORT, WCHAR, *LPWSTR;
typedef uint32_t DWORD, UINT, UINT32;
typedef int BOOL, NTSTATUS;
typedef struct { USHORT Usage, UsagePage; } USAGE_AND_PAGE;
typedef struct { BYTE *reportBuffer; UINT reportBufferLen; BYTE reportId; } HID_XFER_PACKET;
typedef struct { UINT Information; NTSTATUS Status; } IO_STATUS_BLOCK;
enum { STATUS_SUCCESS, STATUS_UNSUCCESSFUL, STATUS_BUFFER_TOO_SMALL };
enum { BUS_TYPE_UNKNOWN, BUS_TYPE_USB, BUS_TYPE_BLUETOOTH };
struct device_desc {
    UINT vid, pid, version, interface, bus_type, bus_id, index;
    BOOL is_hidraw;
    WCHAR parent[32], manufacturer[64], product[64], serialnumber[64];
};
struct unix_device { UINT id; BOOL started; };
struct iohid_device;
#define impl_from_unix_device(device) ((struct iohid_device *)(device))
#define min(a,b) ((a) < (b) ? (a) : (b))
#define max(a,b) ((a) > (b) ? (a) : (b))
#define ARRAY_SIZE(a) (sizeof(a)/sizeof((a)[0]))
#define WARN(...) ((void)0)
#define ERR(...) ((void)0)
static struct iohid_device *fw_reserve(IOHIDDeviceRef device);
static void fw_discard(struct iohid_device *pad);
static void fw_announce(struct iohid_device *pad, const struct device_desc *desc);
static void fw_input(struct unix_device *device, BYTE *data, size_t length);
#include "dualsense-translator.inc"

static struct iohid_device *pads[FW_PAD_LIMIT];
static IOHIDManagerRef manager;
static unsigned int next_id;
static int listener = -1, events = -1, commands = -1;
static pthread_t worker;
static atomic_bool quitting;

static struct iohid_device *fw_reserve(IOHIDDeviceRef device)
{
    unsigned int slot = FW_PAD_LIMIT;
    for (unsigned i = 0; i < FW_PAD_LIMIT; ++i)
    {
        if (!pads[i]) slot = i;
        else if (pads[i]->device == device) return NULL;
    }
    if (slot == FW_PAD_LIMIT) return NULL;
    struct iohid_device *pad = calloc(1, sizeof(*pad));
    if (!pad) return NULL;
    pad->device = (IOHIDDeviceRef)CFRetain(device);
    if (!++next_id) ++next_id;
    pad->unix_device.id = next_id;
    pads[slot] = pad;
    return pad;
}

static void fw_discard(struct iohid_device *pad)
{
    for (unsigned i = 0; i < FW_PAD_LIMIT; ++i) if (pads[i] == pad) pads[i] = NULL;
    if (pad->unix_device.started) iohid_device_stop(&pad->unix_device);
    IOHIDDeviceUnscheduleFromRunLoop(pad->device, CFRunLoopGetCurrent(), kCFRunLoopDefaultMode);
    IOHIDDeviceClose(pad->device, 0);
    iohid_device_destroy(&pad->unix_device);
    CFRelease(pad->device);
    free(pad->buffer);
    free(pad);
}

static void fw_announce(struct iohid_device *pad, const struct device_desc *desc)
{
    struct {
        struct fw_pad_info info;
        BYTE descriptor[FW_PAD_MAX_DESCRIPTOR];
    } msg = {{desc->pid, desc->version, desc->index, desc->bus_type, desc->interface, desc->bus_id, {0}}, {0}};
    UINT size = 0;
    memcpy(msg.info.name, desc->product, sizeof(msg.info.name));
    if (iohid_device_get_report_descriptor(&pad->unix_device, msg.descriptor, sizeof(msg.descriptor), &size) || !size)
    {
        fw_discard(pad);
        return;
    }
    if (!fw_pad_send(events, FW_PAD_ADD, pad->unix_device.id, &msg, sizeof(msg.info) + size)) shutdown(events, SHUT_RDWR);
}

static void fw_input(struct unix_device *device, BYTE *data, size_t length)
{
    if (device->started && length && length <= FW_PAD_MAX_REPORT &&
        !fw_pad_send(events, FW_PAD_INPUT, device->id, data, length)) shutdown(events, SHUT_RDWR);
}

static void fw_removed(void *context, IOReturn result, void *sender, IOHIDDeviceRef device)
{
    for (unsigned i = 0; i < FW_PAD_LIMIT; ++i) if (pads[i] && pads[i]->device == device)
    {
        if (!fw_pad_send(events, FW_PAD_REMOVE, pads[i]->unix_device.id, NULL, 0)) shutdown(events, SHUT_RDWR);
        fw_discard(pads[i]);
        return;
    }
}

/* Restrict both matching and the callback's own checks to game controllers.
 * IOHIDManagerSetDeviceMatching(NULL) includes input-monitoring devices. */
static BOOL fw_monitor(void)
{
    static const char *const keys[] = {kIOHIDVendorIDKey, kIOHIDProductIDKey, kIOHIDDeviceUsagePageKey, kIOHIDDeviceUsageKey};
    int fields[] = {SONY_VID, DUALSENSE_PID, kHIDPage_GenericDesktop, kHIDUsage_GD_GamePad};
    CFMutableArrayRef matches = CFArrayCreateMutable(NULL, 4, &kCFTypeArrayCallBacks);
    for (unsigned i = 0; i < 4; i++)
    {
        CFMutableDictionaryRef entry = CFDictionaryCreateMutable(NULL, 4, &kCFTypeDictionaryKeyCallBacks,
                                                                &kCFTypeDictionaryValueCallBacks);
        fields[1] = i & 1 ? DS_EDGE_PID : DUALSENSE_PID;
        fields[3] = i & 2 ? kHIDUsage_GD_Joystick : kHIDUsage_GD_GamePad;
        for (unsigned k = 0; k < ARRAY_SIZE(keys); ++k)
        {
            CFStringRef key = CFStringCreateWithCString(NULL, keys[k], kCFStringEncodingUTF8);
            CFNumberRef n = CFNumberCreate(NULL, kCFNumberIntType, &fields[k]);
            CFDictionarySetValue(entry, key, n);
            CFRelease(n);
            CFRelease(key);
        }
        CFArrayAppendValue(matches, entry);
        CFRelease(entry);
    }
    manager = IOHIDManagerCreate(kCFAllocatorDefault, 0);
    if (manager) IOHIDManagerSetDeviceMatchingMultiple(manager, matches);
    CFRelease(matches);
    if (!manager) return FALSE;
    IOHIDManagerRegisterDeviceMatchingCallback(manager, handle_DeviceMatchingCallback, NULL);
    IOHIDManagerRegisterDeviceRemovalCallback(manager, fw_removed, NULL);
    IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetCurrent(), kCFRunLoopDefaultMode);
    return TRUE;
}

static void fw_disconnect(void)
{
    if (manager)
    {
        IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetCurrent(), kCFRunLoopDefaultMode);
        IOHIDManagerRegisterDeviceMatchingCallback(manager, NULL, NULL);
        IOHIDManagerRegisterDeviceRemovalCallback(manager, NULL, NULL);
        for (unsigned i = 0; i < FW_PAD_LIMIT; ++i) if (pads[i]) fw_discard(pads[i]);
        CFRelease(manager);
        manager = NULL;
    }
    if (commands >= 0) close(commands);
    if (events >= 0) close(events);
    events = commands = -1;
}

/* Only allow the controller's normal output, translated XInput output, and
 * read-only model/calibration/rumble metadata. No feature writes, vendor
 * extensions, pairing changes or arbitrary IOHID requests from the guest. */
static BOOL fw_allowed(const struct iohid_device *pad, UINT op, const struct fw_pad_command *cmd)
{
    if (!cmd->length || cmd->length > sizeof(cmd->data) || cmd->report > 255) return FALSE;
    if (op == FW_PAD_GET_FEATURE)
    {
        if (pad->xinput && cmd->report == (pad->ds4 ? XINPUT_FEATURE_ID_DS4 : XINPUT_FEATURE_ID)) return TRUE;
        if (pad->ds4) return cmd->report == 0x02 || cmd->report == 0x12 || cmd->report == 0x81 || cmd->report == 0xa3;
        return cmd->report == 0x05 || cmd->report == 0x09 || cmd->report == 0x20;
    }
    if (op != FW_PAD_OUTPUT || cmd->report != cmd->data[0]) return FALSE;
    if (pad->xinput && cmd->report == XINPUT_OUTPUT_ID) return cmd->length >= 5 && cmd->length <= 64;
    if (pad->ds4) return cmd->report == DS4_OUTPUT_ID && cmd->length == DS4_OUTPUT_SIZE;
    if (pad->bt_raw) return cmd->report == 0x31 && cmd->length == 78;
    return cmd->report == 0x02 && cmd->length == (pad->edge && !pad->as_standard ? 64 : 48);
}

static BOOL fw_request(void)
{
    struct fw_pad_header head;
    struct fw_pad_command cmd = {0};
    struct iohid_device *pad = NULL;
    if (!fw_pad_read(commands, &head, sizeof(head)) || head.version != FW_PAD_VERSION || !head.device) return FALSE;
    if (head.op == FW_PAD_START || head.op == FW_PAD_STOP)
    {
        if (head.length) return FALSE;
    }
    else if ((head.op != FW_PAD_GET_FEATURE && head.op != FW_PAD_OUTPUT) || head.length != sizeof(cmd) ||
             !fw_pad_read(commands, &cmd, sizeof(cmd))) return FALSE;
    for (unsigned i = 0; i < FW_PAD_LIMIT; ++i)
        if (pads[i] && pads[i]->unix_device.id == head.device) pad = pads[i];
    if (!pad) goto failed;
    if (head.op == FW_PAD_STOP)
    {
        fw_discard(pad);
    }
    else if (head.op == FW_PAD_START)
    {
        if (!pad->unix_device.started && iohid_device_start(&pad->unix_device)) goto failed;
        pad->unix_device.started = TRUE;
    }
    else
    {
        if (!pad->unix_device.started || !fw_allowed(pad, head.op, &cmd)) goto failed;
        HID_XFER_PACKET packet = {cmd.data, cmd.length, cmd.report};
        IO_STATUS_BLOCK io = {0, STATUS_UNSUCCESSFUL};
        if (head.op == FW_PAD_GET_FEATURE)
        {
            cmd.data[0] = cmd.report;
            iohid_device_get_feature_report(&pad->unix_device, &packet, &io);
            if (io.Status || !io.Information || io.Information > cmd.length) goto failed;
            return fw_pad_send(commands, FW_PAD_OK, head.device, cmd.data, io.Information);
        }
        iohid_device_set_output_report(&pad->unix_device, &packet, &io);
        if (io.Status) goto failed;
    }
    return fw_pad_send(commands, FW_PAD_OK, head.device, NULL, 0);
failed:
    return fw_pad_send(commands, FW_PAD_ERROR, head.device, NULL, 0);
}

static void fw_accept(void)
{
    int fd = accept(listener, NULL, NULL);
    struct fw_pad_header hello;
    struct timeval timeout = {0, 200000};
    uid_t uid;
    gid_t gid;
    if (fd < 0) return;
    if (getpeereid(fd, &uid, &gid) || uid != geteuid() ||
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout)) ||
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout)) ||
        !fw_pad_read(fd, &hello, sizeof(hello)) || hello.version != FW_PAD_VERSION || hello.device || hello.length)
        close(fd);
    else if (hello.op == FW_PAD_EVENTS && events < 0) events = fd;
    else if (hello.op == FW_PAD_COMMANDS && events >= 0 && commands < 0)
    {
        commands = fd;
        if (!fw_monitor()) fw_disconnect();
    }
    else close(fd);
}

static void *fw_controller_loop(void *unused)
{
    while (!atomic_load(&quitting))
    {
        struct pollfd pollers[] = {{listener, POLLIN, 0}, {events, POLLIN, 0}, {commands, POLLIN, 0}};
        int n = poll(pollers, ARRAY_SIZE(pollers), manager ? 2 : 100);
        if (n < 0 && errno != EINTR) break;
        if (n > 0)
        {
            if (pollers[1].revents || (pollers[2].revents && !fw_request())) fw_disconnect();
            if (pollers[0].revents & POLLIN) fw_accept();
        }
        if (manager) CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.0, false);
    }
    fw_disconnect();
    close(listener);
    return NULL;
}

static void fw_controller_stop(void)
{
    atomic_store(&quitting, true);
    pthread_join(worker, NULL);
}

int fw_dualsense_start(const char *directory)
{
    const char *enabled = getenv("FINEWINE_FEX_DUALSENSE");
    if (!enabled || strcmp(enabled, "1")) return 1;
    struct sockaddr_un address = {.sun_family = AF_UNIX};
    struct stat info;
    if (!directory || lstat(directory, &info) || !S_ISDIR(info.st_mode) || info.st_uid != geteuid() ||
        (info.st_mode & 0077) || snprintf(address.sun_path, sizeof(address.sun_path), "%s/" FW_PAD_SOCKET,
                                         directory) >= sizeof(address.sun_path)) return 0;
    listener = socket(AF_UNIX, SOCK_STREAM, 0);
    if (listener < 0) return 0;
    if (bind(listener, (struct sockaddr *)&address, sizeof(address)) || chmod(address.sun_path, 0600) ||
        listen(listener, 4) || pthread_create(&worker, NULL, fw_controller_loop, NULL))
    {
        close(listener);
        return 0;
    }
    atexit(fw_controller_stop);
    return 1;
}

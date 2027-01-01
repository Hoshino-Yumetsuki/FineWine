/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Exercise the actual staged translators and IPC without starting a HID manager.
 * Device I/O goes exclusively to these synthetic CoreFoundation dictionaries. */
#include <assert.h>
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/hid/IOHIDLib.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/usb/IOUSBLib.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

static uint8_t last[128];
static int writes, opens;
static CFTypeRef property(IOHIDDeviceRef d, CFStringRef key) { return CFDictionaryGetValue((CFDictionaryRef)d, key); }
static IOReturn set_report(IOHIDDeviceRef d, IOHIDReportType type, unsigned id, const uint8_t *data, CFIndex len)
{
    assert(d && type == kIOHIDReportTypeOutput && id == data[0] && len > 0 && len <= sizeof(last));
    memcpy(last, data, len);
    ++writes;
    return kIOReturnSuccess;
}
static IOReturn get_report(IOHIDDeviceRef d, IOHIDReportType type, unsigned id, uint8_t *data, CFIndex *len)
{
    assert(d && type == kIOHIDReportTypeFeature);
    if (!*len) return kIOReturnError;
    memset(data, 0, *len);
    data[0] = id;
    if (id == 0x20 && *len >= 46) { data[44] = 0x24; data[45] = 2; }
    return kIOReturnSuccess;
}
#define IOHIDDeviceSetReport set_report
#define IOHIDDeviceGetReport get_report
#define IOHIDDeviceGetProperty property
#define IOHIDDeviceOpen(...) (++opens, kIOReturnSuccess)
#define IOHIDDeviceClose(...) (--opens)
#define IOHIDDeviceScheduleWithRunLoop(...) ((void)0)
#define IOHIDDeviceUnscheduleFromRunLoop(...) ((void)0)
#define IOHIDDeviceRegisterInputReportCallback(...) ((void)0)
#define IOHIDDeviceGetService(...) 0
#define IOHIDManagerCreate(...) (abort(),(IOHIDManagerRef)0)
#include "dualsense-host.c"

static void number(CFMutableDictionaryRef d, CFStringRef key, int value)
{
    CFNumberRef n = CFNumberCreate(NULL, kCFNumberIntType, &value);
    CFDictionarySetValue(d, key, n);
    CFRelease(n);
}
static CFMutableDictionaryRef synthetic(unsigned vendor, unsigned product, unsigned usage)
{
    CFMutableDictionaryRef d = CFDictionaryCreateMutable(NULL, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    number(d,CFSTR(kIOHIDVendorIDKey),vendor);
    number(d,CFSTR(kIOHIDProductIDKey),product);
    number(d,CFSTR(kIOHIDPrimaryUsagePageKey),kHIDPage_GenericDesktop);
    number(d,CFSTR(kIOHIDPrimaryUsageKey),usage);
    number(d,CFSTR(kIOHIDMaxInputReportSizeKey),78);
    number(d,CFSTR(kIOHIDLocationIDKey),0x1234abcd);
    CFDictionarySetValue(d,CFSTR(kIOHIDTransportKey),CFSTR(kIOHIDTransportBluetoothValue));
    CFDataRef data = CFDataCreate(NULL, ds_usb_descriptor, sizeof(ds_usb_descriptor));
    CFDictionarySetValue(d,CFSTR(kIOHIDReportDescriptorKey),data);
    CFRelease(data);
    handle_DeviceMatchingCallback(NULL,kIOReturnSuccess,NULL,(IOHIDDeviceRef)d);
    return d;
}
static struct fw_pad_header receive(int fd, unsigned op, void *buf, unsigned size)
{
    struct fw_pad_header h;
    assert(fw_pad_read(fd, &h, sizeof(h)) && h.version == FW_PAD_VERSION && h.op == op);
    assert(h.length <= size && fw_pad_read(fd, buf, h.length));
    return h;
}
static void exchange(int fd, unsigned op, unsigned id, struct fw_pad_command *data, unsigned expected)
{
    assert(fw_pad_send(fd, op, id, data, data ? sizeof(*data) : 0));
    assert(fw_request());
    struct fw_pad_header h = receive(fd, expected, data ? data->data : NULL, data ? sizeof(data->data) : 0);
    assert(h.device == id);
}
static void translate(int ds4, int rumble_only, int raw)
{
    int socket_pair[2], control[2];
    assert(!socketpair(AF_UNIX,SOCK_STREAM,0,socket_pair) && !socketpair(AF_UNIX,SOCK_STREAM,0,control));
    events = socket_pair[0]; commands = control[0];
    CFRelease(synthetic(0x054c,DS_EDGE_PID,kHIDUsage_GD_Keyboard));
    CFRelease(synthetic(0x1111,DUALSENSE_PID,kHIDUsage_GD_GamePad));
    CFRelease(synthetic(SONY_VID,0x1234,kHIDUsage_GD_GamePad));
    assert(!opens);
    CFMutableDictionaryRef fixture = synthetic(SONY_VID,DS_EDGE_PID,kHIDUsage_GD_GamePad);
    assert(opens == 1);
    struct { struct fw_pad_info info; uint8_t descriptor[FW_PAD_MAX_DESCRIPTOR]; } event;
    struct fw_pad_header h = receive(socket_pair[1],FW_PAD_ADD,&event,sizeof(event));
    assert(h.device && event.info.index == 0x1234abcd);
    assert(event.info.bus == (raw ? BUS_TYPE_BLUETOOTH : BUS_TYPE_USB));
    assert(event.info.product == (raw ? DS_EDGE_PID : ds4 ? DS4_PID : DUALSENSE_PID));
    struct iohid_device *pad = NULL;
    for (unsigned i=0;i<FW_PAD_LIMIT;i++) if (pads[i]) pad=pads[i];
    assert(pad && pad->unix_device.id == h.device && pad->edge && pad->sony);
    assert(pad->xinput == (raw ? 0 : rumble_only ? XINPUT_RUMBLE : ds4 ? 0 : XINPUT_PAD));
    assert(pad->as_standard == (!ds4 && !raw));
    unsigned base = ds4 && !raw ? sizeof(ds4_usb_descriptor) : sizeof(ds_usb_descriptor);
    assert(h.length - sizeof(event.info) == base + (pad->xinput ? 2*sizeof(xinput_haptics_collection) : 0)
           + (pad->xinput == XINPUT_RUMBLE ? sizeof(xinput_endpoint_head)+sizeof(xinput_endpoint_tail) : 0));
    if (!raw)
    {
        assert(pad->bt);
        pad->unix_device.started = TRUE;
        uint8_t sample[78] = {0x31,0,5,6,7,8,0x9,0xb};
        handle_IOHIDDeviceIOHIDReportCallback(pad,kIOReturnSuccess,NULL,kIOHIDReportTypeInput,0x31,sample,sizeof(sample));
        uint8_t data[64];
        struct fw_pad_header input = receive(socket_pair[1],FW_PAD_INPUT,data,sizeof(data));
        assert(input.device == h.device && input.length == sizeof(data));
        assert(data[0] == 1 && data[1] == 5 && data[4] == 8 && data[ds4 ? 8 : 5] == 9 && data[ds4 ? 9 : 6] == 0xb);
        pad->unix_device.started = FALSE;
        if (pad->xinput)
        {
            struct fw_pad_command cmd = {.report = ds4 ? XINPUT_FEATURE_ID_DS4 : XINPUT_FEATURE_ID, .length = 17};
            pad->unix_device.started = TRUE;
            exchange(control[1], FW_PAD_GET_FEATURE,h.device,&cmd,FW_PAD_OK);
            assert(cmd.data[1] == 5 && cmd.data[2] == 0x10 && cmd.data[9] == 4 && cmd.data[10] == 0x10);
            cmd = (struct fw_pad_command){.report=3,.length=5,.data={3,0,0x93,0,0x55}};
            exchange(control[1], FW_PAD_OUTPUT,h.device,&cmd,FW_PAD_OK);
            assert(pad->bt->motors[0]==0x55 && pad->bt->motors[1]==0x93);
            cmd.report=0xff; exchange(control[1], FW_PAD_OUTPUT,h.device,&cmd,FW_PAD_ERROR);
            cmd.report=0x08; exchange(control[1], FW_PAD_GET_FEATURE,h.device,&cmd,FW_PAD_ERROR);
            cmd.length=129; exchange(control[1], FW_PAD_GET_FEATURE,h.device,&cmd,FW_PAD_ERROR);
            pad->unix_device.started = FALSE;
        }
    }
    fw_removed(NULL,kIOReturnSuccess,NULL,(IOHIDDeviceRef)fixture);
    struct fw_pad_header removed = receive(socket_pair[1], FW_PAD_REMOVE, NULL, 0);
    assert(removed.device == h.device && !opens);
    exchange(control[1], FW_PAD_START,h.device,NULL,FW_PAD_ERROR);
    CFRelease(fixture);
    fw_disconnect(); close(socket_pair[1]); close(control[1]);
}
static void triggers(int legacy, int replace)
{
    CFMutableDictionaryRef f = CFDictionaryCreateMutable(NULL,0,&kCFTypeDictionaryKeyCallBacks,&kCFTypeDictionaryValueCallBacks);
    number(f,CFSTR(kIOHIDMaxInputReportSizeKey),64);
    struct iohid_device pad = {.device=(IOHIDDeviceRef)f, .sony=TRUE, .model="fixture"};
    assert(!iohid_device_start(&pad.unix_device));
    assert(pad.rumble_improved == !legacy);
    assert(writes==1 && last[1]==0x0c && last[11]==0x25 && last[14]==7 && last[22]==0x21);
    assert(pad.trigger_replace[0]==replace && !pad.trigger_replace[1]);
    uint8_t report[48] = {2,0x0d}, copy[64]; report[11]=report[22]=1;
    uint8_t *merged=pad_triggers_merge(&pad,report,sizeof(report),copy,TRUE);
    assert(merged[11] == (replace?0x25:1) && merged[22]==1);
    uint8_t *motors=pad_rumble_improved(&pad,report,sizeof(report),copy,FALSE);
    assert(!!(motors[39]&4)==!legacy);
    iohid_device_stop(&pad.unix_device);
    assert(last[11]==5 && last[22]==5);
    free(pad.buffer); CFRelease(f);
}
/* The integration test hands this process a listener in its own temporary
 * directory. Use actual report callbacks and command dispatch, not a second
 * implementation of the protocol or any physical input devices. */
static void guest_test(int server)
{
    struct fw_pad_header hello;
    events = accept(server, NULL, NULL);
    assert(events >= 0 && fw_pad_read(events, &hello, sizeof(hello)));
    assert(hello.version == FW_PAD_VERSION && hello.op == FW_PAD_EVENTS && !hello.device && !hello.length);
    commands = accept(server, NULL, NULL);
    assert(commands >= 0 && fw_pad_read(commands, &hello, sizeof(hello)));
    assert(hello.version == FW_PAD_VERSION && hello.op == FW_PAD_COMMANDS && !hello.device && !hello.length);
    CFMutableDictionaryRef fixture = synthetic(SONY_VID, DS_EDGE_PID, kHIDUsage_GD_GamePad);
    struct iohid_device *pad = NULL;
    for (unsigned i=0; i<FW_PAD_LIMIT; ++i) if (pads[i]) pad = pads[i];
    assert(pad && pad->bt && pad->xinput == XINPUT_PAD);
    int matched = 0;
    for (int i=0; i<1200; ++i)
    {
        struct pollfd fds[] = {{commands, POLLIN, 0}, {events, POLLIN, 0}};
        int n = poll(fds, 2, 20);
        if (n < 0 && errno == EINTR) continue;
        assert(n >= 0);
        if (fds[1].revents || (fds[0].revents && !fw_request())) break;
        if (!opens) { pad = NULL; break; }
        if (!pad->unix_device.started) continue;
        uint8_t sample[78]={0x31,0,127,127,127,127,0x44,0x82,(uint8_t)i,8};
        handle_IOHIDDeviceIOHIDReportCallback(pad,kIOReturnSuccess,NULL,kIOHIDReportTypeInput,0x31,sample,sizeof(sample));
        pthread_mutex_lock(&pad->bt->lock);
        if (pad->bt->motors[0] == 0x55 && pad->bt->motors[1] == 0x93) matched = 1;
        pthread_mutex_unlock(&pad->bt->lock);
    }
    if (pad) fw_discard(pad);
    CFRelease(fixture);
    fw_disconnect();
    assert(matched && !opens);
    puts("PASS XInput vibration reached the controller writer: light=0x55 heavy=0x93");
}

int main(int argc, char **argv)
{
    assert(argc == 2 && !getenv("FINEWINE_FEX_DUALSENSE"));
    assert(fw_dualsense_start("/not/a/directory") && listener == -1);
    if (!strcmp(argv[1],"guest")) guest_test(STDIN_FILENO);
    else if (!strcmp(argv[1],"triggers")) triggers(pad_option("rumble_emulation=legacy"),pad_option("trigger_r2_replace=on"));
    else translate(pad_option("pad_as=dualshock4"), pad_option("xinput=rumble"),!pad_option("bluetooth=wired"));
    puts("PASS synthetic DualSense reports");
}

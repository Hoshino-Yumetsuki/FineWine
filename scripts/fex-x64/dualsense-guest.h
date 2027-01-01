/* SPDX-License-Identifier: LGPL-2.1-or-later
 * IOHID lives in the native display process; winebus owns the NT device and
 * HIDClass/XInput paths. Keep event and synchronous report streams separate:
 * Wine can ask for a descriptor or start a pad inside the add callback. */
#include <stdlib.h>
#include <string.h>
#include <sys/time.h>
#include "dualsense-wire.h"

static const char fw_pad_abi[] __attribute__((used)) = "FineWine.DualSense.Unix.v1";
struct fw_pad_device {
    struct unix_device device;
    UINT id, size;
    BYTE descriptor[FW_PAD_MAX_DESCRIPTOR];
};
static pthread_mutex_t fw_pad_lock = PTHREAD_MUTEX_INITIALIZER;
static int fw_pad_events = -1, fw_pad_commands = -1;
static struct fw_pad_device *fw_pads[FW_PAD_LIMIT];
static struct list fw_pad_queue = LIST_INIT(fw_pad_queue);

static int fw_pad_connect(UINT role)
{
    struct sockaddr_un addr = {.sun_family = AF_UNIX, .sun_path = "/run/obelisk/" FW_PAD_SOCKET};
    struct timeval timeout = {1, 0};
    int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (fd < 0) return -1;
    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0 ||
        (role == FW_PAD_COMMANDS && (setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout)) ||
                                     setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout)))) ||
        !fw_pad_send(fd, role, 0, NULL, 0))
    {
        close(fd);
        return -1;
    }
    return fd;
}

/* Caller holds fw_pad_lock. A truncated frame invalidates this pair, never
 * interpret leftover bytes as another device's response. */
static NTSTATUS fw_pad_call(struct fw_pad_device *pad, UINT op, HID_XFER_PACKET *packet, IO_STATUS_BLOCK *io)
{
    struct fw_pad_command command = {0};
    struct fw_pad_header reply;
    UINT len = 0;
    if (!pad->id || fw_pad_commands < 0) return STATUS_DEVICE_NOT_CONNECTED;
    if (packet)
    {
        if (!packet->reportBuffer || !packet->reportBufferLen || packet->reportBufferLen > sizeof(command.data))
            return STATUS_INVALID_PARAMETER;
        command.report = packet->reportId;
        command.length = packet->reportBufferLen;
        if (op == FW_PAD_OUTPUT) memcpy(command.data, packet->reportBuffer, command.length);
        len = sizeof(command);
    }
    if (!fw_pad_send(fw_pad_commands, op, pad->id, &command, len) ||
        !fw_pad_read(fw_pad_commands, &reply, sizeof(reply)) ||
        reply.version != FW_PAD_VERSION || reply.device != pad->id) goto disconnected;
    if (reply.op == FW_PAD_ERROR && !reply.length) return STATUS_NOT_SUPPORTED;
    if (reply.op != FW_PAD_OK) goto disconnected;
    if (op == FW_PAD_GET_FEATURE)
    {
        if (!reply.length || reply.length > packet->reportBufferLen ||
            !fw_pad_read(fw_pad_commands, packet->reportBuffer, reply.length)) goto disconnected;
        io->Information = reply.length;
    }
    else if (reply.length) goto disconnected;
    else if (packet) io->Information = packet->reportBufferLen;
    return STATUS_SUCCESS;
disconnected:
    shutdown(fw_pad_events, SHUT_RDWR);
    close(fw_pad_commands);
    fw_pad_commands = -1;
    return STATUS_DEVICE_NOT_CONNECTED;
}

static void fw_pad_destroy(struct unix_device *device) {}
static NTSTATUS fw_pad_start(struct unix_device *device)
{
    NTSTATUS status;
    pthread_mutex_lock(&fw_pad_lock);
    status = fw_pad_call((struct fw_pad_device *)device, FW_PAD_START, NULL, NULL);
    pthread_mutex_unlock(&fw_pad_lock);
    return status;
}
static void fw_pad_stop(struct unix_device *device)
{
    struct fw_pad_device *pad = (struct fw_pad_device *)device;
    unsigned int i;
    pthread_mutex_lock(&fw_pad_lock);
    for (i = 0; i < FW_PAD_LIMIT; i++) if (fw_pads[i] == pad) fw_pads[i] = NULL;
    fw_pad_call(pad, FW_PAD_STOP, NULL, NULL);
    pad->id = 0;
    pthread_mutex_unlock(&fw_pad_lock);
}
static NTSTATUS fw_pad_descriptor(struct unix_device *device, BYTE *buffer, UINT length, UINT *out)
{
    struct fw_pad_device *pad = (struct fw_pad_device *)device;
    *out = pad->size;
    if (length < pad->size) return STATUS_BUFFER_TOO_SMALL;
    memcpy(buffer, pad->descriptor, pad->size);
    return STATUS_SUCCESS;
}
static void fw_pad_output(struct unix_device *device, HID_XFER_PACKET *packet, IO_STATUS_BLOCK *io)
{
    io->Information = 0;
    pthread_mutex_lock(&fw_pad_lock);
    io->Status = fw_pad_call((struct fw_pad_device *)device, FW_PAD_OUTPUT, packet, io);
    pthread_mutex_unlock(&fw_pad_lock);
}
static void fw_pad_get_feature(struct unix_device *device, HID_XFER_PACKET *packet, IO_STATUS_BLOCK *io)
{
    io->Information = 0;
    pthread_mutex_lock(&fw_pad_lock);
    io->Status = fw_pad_call((struct fw_pad_device *)device, FW_PAD_GET_FEATURE, packet, io);
    pthread_mutex_unlock(&fw_pad_lock);
}
static void fw_pad_set_feature(struct unix_device *device, HID_XFER_PACKET *packet, IO_STATUS_BLOCK *io)
{
    io->Information = 0;
    io->Status = STATUS_NOT_SUPPORTED;
}
static const struct raw_device_vtbl fw_pad_vtbl = {
    fw_pad_destroy, fw_pad_start, fw_pad_stop, fw_pad_descriptor, fw_pad_output, fw_pad_get_feature, fw_pad_set_feature
};

static BOOL fw_pad_event(const struct fw_pad_header *head, const BYTE *data)
{
    unsigned int i, slot = FW_PAD_LIMIT;
    struct fw_pad_device *pad = NULL;
    for (i = 0; i < FW_PAD_LIMIT; i++)
    {
        if (!fw_pads[i]) slot = i;
        else if (fw_pads[i]->id == head->device) pad = fw_pads[i];
    }
    if (!head->device) return FALSE;
    if (head->op == FW_PAD_ADD)
    {
        struct fw_pad_info info;
        struct device_desc desc = {.vid = 0x054c, .is_hidraw = TRUE,
            .manufacturer = {'S','o','n','y'}, .parent = {'/','b','u','s','/','i','o','h','i','d'}};
        if (pad || slot == FW_PAD_LIMIT || head->length <= sizeof(info) ||
            head->length > sizeof(info) + FW_PAD_MAX_DESCRIPTOR) return FALSE;
        memcpy(&info, data, sizeof(info));
        if ((info.product != 0x0ce6 && info.product != 0x0df2 && info.product != 0x05c4) ||
            (info.bus != BUS_TYPE_USB && info.bus != BUS_TYPE_BLUETOOTH)) return FALSE;
        desc.pid = info.product;
        desc.version = info.version;
        desc.index = info.index;
        desc.bus_type = info.bus;
        desc.bus_id = info.bus_id;
        desc.interface = info.interface_number;
        memcpy(desc.product, info.name, sizeof(info.name));
        if (!(pad = raw_device_create(&fw_pad_vtbl, sizeof(*pad)))) return FALSE;
        pad->id = head->device;
        pad->size = head->length - sizeof(info);
        memcpy(pad->descriptor, data + sizeof(info), pad->size);
        if (!bus_event_queue_device_created(&fw_pad_queue, &pad->device, &desc))
        {
            free(pad);
            return FALSE;
        }
        fw_pads[slot] = pad;
        return TRUE;
    }
    if (head->op == FW_PAD_INPUT && head->length && head->length <= FW_PAD_MAX_REPORT)
        return !pad || bus_event_queue_input_report(&fw_pad_queue, &pad->device, (BYTE *)data, head->length);
    if (head->op != FW_PAD_REMOVE || head->length) return FALSE;
    if (!pad) return TRUE; /* Already rejected by Wine's HID policy. */
    for (i = 0; i < FW_PAD_LIMIT; i++) if (fw_pads[i] == pad) fw_pads[i] = NULL;
    pad->id = 0;
    return bus_event_queue_device_removed(&fw_pad_queue, &pad->device);
}

NTSTATUS iohid_bus_init(void *args)
{
    const char *enabled = getenv("FINEWINE_FEX_DUALSENSE");
    if (!enabled || strcmp(enabled, "1") || ((struct bus_options *)args)->disable_hidraw)
        return STATUS_NOT_SUPPORTED;
    if ((fw_pad_events = fw_pad_connect(FW_PAD_EVENTS)) == -1) return STATUS_NOT_SUPPORTED;
    if ((fw_pad_commands = fw_pad_connect(FW_PAD_COMMANDS)) == -1)
    {
        close(fw_pad_events);
        fw_pad_events = -1;
        return STATUS_NOT_SUPPORTED;
    }
    return STATUS_SUCCESS;
}

NTSTATUS iohid_bus_wait(void *args)
{
    struct bus_event *event = args;
    struct fw_pad_header header;
    BYTE data[sizeof(struct fw_pad_info) + FW_PAD_MAX_DESCRIPTOR];
    unsigned int i;
    BOOL ok;
    bus_event_cleanup(event);
    for (;;)
    {
        if (bus_event_queue_pop(&fw_pad_queue, event)) return STATUS_PENDING;
        if (fw_pad_events < 0) return STATUS_SUCCESS;
        ok = fw_pad_read(fw_pad_events, &header, sizeof(header)) && header.version == FW_PAD_VERSION &&
             header.length <= sizeof(data) && fw_pad_read(fw_pad_events, data, header.length);
        pthread_mutex_lock(&fw_pad_lock);
        if (!ok || !fw_pad_event(&header, data))
        {
            close(fw_pad_events);
            fw_pad_events = -1;
            if (fw_pad_commands >= 0) close(fw_pad_commands);
            fw_pad_commands = -1;
            for (i = 0; i < FW_PAD_LIMIT; i++) if (fw_pads[i])
            {
                fw_pads[i]->id = 0;
                bus_event_queue_device_removed(&fw_pad_queue, &fw_pads[i]->device);
                fw_pads[i] = NULL;
            }
        }
        pthread_mutex_unlock(&fw_pad_lock);
    }
}

NTSTATUS iohid_bus_stop(void *args)
{
    pthread_mutex_lock(&fw_pad_lock);
    if (fw_pad_events >= 0) shutdown(fw_pad_events, SHUT_RDWR);
    pthread_mutex_unlock(&fw_pad_lock);
    return STATUS_SUCCESS;
}

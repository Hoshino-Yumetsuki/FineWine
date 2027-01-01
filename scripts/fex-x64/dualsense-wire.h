/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Per-display stream protocol. Both endpoints are little-endian. No guest addresses,
 * paths, handles, controller identity supplied by the guest, or feature writes. */
#ifndef FW_DUALSENSE_WIRE_H
#define FW_DUALSENSE_WIRE_H
#include <stdint.h>
#include <errno.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

#define FW_PAD_VERSION 0x31445346u
#define FW_PAD_SOCKET "ds.sock"
#define FW_PAD_LIMIT 8
#define FW_PAD_MAX_REPORT 128
#define FW_PAD_MAX_DESCRIPTOR 4096

enum fw_pad_op { FW_PAD_EVENTS = 1, FW_PAD_COMMANDS, FW_PAD_ADD, FW_PAD_REMOVE, FW_PAD_INPUT,
                 FW_PAD_START, FW_PAD_STOP, FW_PAD_GET_FEATURE, FW_PAD_OUTPUT, FW_PAD_OK, FW_PAD_ERROR };
struct fw_pad_header { uint32_t version, op, device, length; };
struct fw_pad_info {
    uint32_t product, version, index, bus, interface_number, bus_id;
    uint16_t name[64];
};
struct fw_pad_command { uint32_t report, length; uint8_t data[FW_PAD_MAX_REPORT]; };
_Static_assert(sizeof(struct fw_pad_header) == 16, "controller header");
_Static_assert(sizeof(struct fw_pad_info) == 152, "controller descriptor");
_Static_assert(sizeof(struct fw_pad_command) == 136, "controller command");

static int fw_pad_read(int fd, void *buffer, size_t count)
{
    unsigned char *p = buffer;
    while (count)
    {
        ssize_t n = recv(fd, p, count, 0);
        if (n == -1 && errno == EINTR) continue;
        if (n <= 0) return 0;
        p += n;
        count -= n;
    }
    return 1;
}

static int fw_pad_write(int fd, const void *buffer, size_t count)
{
    const unsigned char *p = buffer;
    while (count)
    {
        ssize_t n = send(fd, p, count, MSG_NOSIGNAL);
        if (n == -1 && errno == EINTR) continue;
        if (n <= 0) return 0;
        p += n;
        count -= n;
    }
    return 1;
}

static int fw_pad_send(int fd, uint32_t op, uint32_t device, const void *data, uint32_t length)
{
    const struct fw_pad_header header = { FW_PAD_VERSION, op, device, length };
    return fw_pad_write(fd, &header, sizeof(header)) && fw_pad_write(fd, data, length);
}
#endif

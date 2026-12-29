/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Buffered requests shared by the optional KMDF timer probe and its observer. */
#ifndef FINEWINE_DRIVER_KMDF_TIMER_H
#define FINEWINE_DRIVER_KMDF_TIMER_H

#define ORCHARD_CLOCK_PATH L"\\\\.\\OrchardClock"
#define IOCTL_ORCHARD_QUERY CTL_CODE(FILE_DEVICE_UNKNOWN, 0x800, METHOD_BUFFERED, FILE_READ_ACCESS)
#define IOCTL_ORCHARD_DRAIN CTL_CODE(FILE_DEVICE_UNKNOWN, 0x801, METHOD_BUFFERED, FILE_WRITE_ACCESS)

enum orchard_state { ORCHARD_TICKING, ORCHARD_DRAINING, ORCHARD_DRAINED };
struct orchard_sample
{
    ULONG ticks;
    ULONG state;
};

/* Only the KMDF queue variant takes a ULONG input and returns this larger reply. */
struct orchard_reply
{
    struct orchard_sample sample;
    ULONG cookie;
    ULONG sequence;
};

#endif

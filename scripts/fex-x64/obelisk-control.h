/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Included in obelisk.c. Never give the reader a DIB pointer. A late, broken
 * or incomplete reply leaves the caller's pixels untouched for Wine fallback. */
#include "finewine-control.h"

#if defined(__ELF__) && __has_attribute(retain)
__attribute__((retain))
#endif
static const char fw_control_unix_marker[] __attribute__((used)) = "FineWine.Controls.Unix.v1";

/* Same layout as 0103's macdrv_draw_control_params, *not* a wire packet. */
struct obelisk_control_call {
    uint64_t bits;
    uint32_t width, height, kind, state, scale, pad;
};
_Static_assert(sizeof(struct obelisk_control_call) == 32, "control call ABI");

struct control_pending {
    uint64_t token;
    unsigned char *pixels;
    uint32_t bytes, received;
    BOOL failed;
};
static struct control_pending control_slots[4];
static uint64_t control_serial;
static BOOL control_dead;
static pthread_mutex_t control_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t control_cond = PTHREAD_COND_INITIALIZER;

static void control_event( const void *data, UINT len )
{
    struct fw_control_part part = {0};
    unsigned int i;

    if (len < sizeof(part.token)) return;
    memcpy( &part, data, len < sizeof(part) ? sizeof(part.token) : sizeof(part) );
    if (!part.token) return;
    pthread_mutex_lock( &control_lock );
    for (i = 0; i < ARRAY_SIZE(control_slots); ++i)
    {
        struct control_pending *p = &control_slots[i];
        if (part.token != p->token || p->failed || p->received == p->bytes) continue;
        if (len <= sizeof(part) || len > WSD_MAX_PAYLOAD || part.offset != p->received ||
            part.total != p->bytes || len - sizeof(part) > p->bytes - p->received)
            p->failed = TRUE;
        else
        {
            memcpy( p->pixels + p->received, (const unsigned char *)data + sizeof(part), len - sizeof(part) );
            p->received += len - sizeof(part);
        }
        if (p->failed || p->received == p->bytes) pthread_cond_broadcast( &control_cond );
        break;
    }
    pthread_mutex_unlock( &control_lock );
}

static void control_disconnect(void)
{
    pthread_mutex_lock( &control_lock );
    control_dead = TRUE;
    pthread_cond_broadcast( &control_cond );
    pthread_mutex_unlock( &control_lock );
}

static NTSTATUS obeliskdrv_control( void *arg )
{
    struct fw_control_request request;
    struct obelisk_control_call call;
    struct control_pending *slot = NULL;
    struct timespec deadline;
    unsigned char *pixels;
    unsigned int i, bytes;
    BOOL sent, ready;

    if (!(fw_wsd_caps & FW_WSD_CAP_CONTROL)) return STATUS_NOT_SUPPORTED;
    if (!arg) return STATUS_SUCCESS;  /* capability query, no I/O on cache hits */
    memcpy( &call, arg, sizeof(call) );
    request = (struct fw_control_request){ 0, call.width, call.height, call.kind, call.state, call.scale, call.pad };
    if (!call.bits || !(bytes = fw_control_size( &request ))) return STATUS_INVALID_PARAMETER;
    if (clock_gettime( CLOCK_REALTIME, &deadline )) return STATUS_UNSUCCESSFUL;
    ++deadline.tv_sec;
    pthread_mutex_lock( &control_lock );
    if (!control_dead && control_serial != UINT64_MAX)
    {
        for (i = 0; i < ARRAY_SIZE(control_slots); ++i)
        {
            if (control_slots[i].token) continue;
            if (!(pixels = malloc( bytes ))) break;
            slot = &control_slots[i];
            request.token = ++control_serial;
            *slot = (struct control_pending){ request.token, pixels, bytes, 0, FALSE };
            break;
        }
    }
    pthread_mutex_unlock( &control_lock );
    if (!slot) return STATUS_UNSUCCESSFUL;

    sent = wsd_send( FW_WSD_DRAW_CONTROL, &request, sizeof(request), NULL, 0, -1 );
    pthread_mutex_lock( &control_lock );
    while (sent && !control_dead && !slot->failed && slot->received < bytes)
        if (pthread_cond_timedwait( &control_cond, &control_lock, &deadline )) break;
    ready = sent && !slot->failed && slot->received == bytes;
    *slot = (struct control_pending){0};
    pthread_mutex_unlock( &control_lock );
    if (ready) memcpy( (void *)(uintptr_t)call.bits, pixels, bytes );
    free( pixels );
    return ready ? STATUS_SUCCESS : STATUS_UNSUCCESSFUL;
}

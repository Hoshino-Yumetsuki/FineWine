/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Included in obelisk.c. One NSColorPanel per WSD, so there is at most one
 * outstanding color selection per socket. Only the normal reader sees events.
 * Never hold color_lock across a write or while dispatching Win32 messages.
 */
#if defined(__ELF__) && __has_attribute(retain)
__attribute__((retain))
#endif
static const char fw_color_unix_marker[] __attribute__((used)) = "FineWine.Color.Unix.v1";

static pthread_mutex_t color_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t color_cond = PTHREAD_COND_INITIALIZER;
static struct fw_color_event color_reply; /* token != 0 and status == 0: waiting for SHOWN */
static UINT64 color_serial;
static BOOL color_disconnected;

static void color_event( const void *data, UINT len )
{
    struct fw_color_event event = {0};
    BOOL valid;

    if (len < sizeof(struct fw_color_key)) return;
    valid = len == sizeof(event);
    memcpy( &event, data, valid ? sizeof(event) : sizeof(struct fw_color_key) );
    if (!event.token) return;
    pthread_mutex_lock( &color_lock );
    if (event.token == color_reply.token && color_reply.status <= FW_COLOR_SHOWN)
    {
        if (valid && event.status == FW_COLOR_SHOWN && !event.color) color_reply.status = FW_COLOR_SHOWN;
        else if (!color_reply.status) color_reply.token = 0; /* failed or invalid before SHOWN */
        else if (valid && event.status == FW_COLOR_CHOSEN && event.color <= 0xffffff) color_reply = event;
        else color_reply.status = FW_COLOR_CANCELLED;
        pthread_cond_broadcast( &color_cond );
    }
    pthread_mutex_unlock( &color_lock );
}

static void color_disconnect(void)
{
    pthread_mutex_lock( &color_lock );
    color_disconnected = TRUE;
    /* Remember a delivered SHOWN even if BEGIN hasn't resumed yet. Never
     * open a second dialog after the original one was acknowledged. */
    if (color_reply.status == FW_COLOR_SHOWN) color_reply.status = FW_COLOR_CANCELLED;
    else if (!color_reply.status) color_reply.token = 0;
    pthread_cond_broadcast( &color_cond );
    pthread_mutex_unlock( &color_lock );
}

static NTSTATUS color_begin( struct obeliskdrv_color_call *args )
{
    struct fw_color_request req = { 0, args->owner, args->color };
    struct timespec until;
    BOOL sent, shown;
    NTSTATUS status;

    args->token = 0;
    if (req.color > 0xffffff) return STATUS_INVALID_PARAMETER;
    if (clock_gettime( CLOCK_REALTIME, &until )) return STATUS_UNSUCCESSFUL;
    until.tv_sec += FW_COLOR_TIMEOUT_MS / 1000;
    until.tv_nsec += (FW_COLOR_TIMEOUT_MS % 1000) * 1000000L;
    if (until.tv_nsec >= 1000000000L) { ++until.tv_sec; until.tv_nsec -= 1000000000L; }
    pthread_mutex_lock( &color_lock );
    if (color_disconnected || color_reply.token || color_serial == UINT64_MAX)
    {
        status = color_disconnected ? STATUS_CONNECTION_DISCONNECTED : STATUS_DEVICE_BUSY;
        pthread_mutex_unlock( &color_lock );
        return status;
    }
    req.token = ++color_serial;
    color_reply = (struct fw_color_event){ .token = req.token };
    pthread_mutex_unlock( &color_lock );

    sent = wsd_send( FW_WSD_COLOR_BEGIN, &req, sizeof(req), NULL, 0, -1 );
    pthread_mutex_lock( &color_lock );
    while (sent && color_reply.token == req.token && !color_reply.status)
        if (pthread_cond_timedwait( &color_cond, &color_lock, &until )) break;
    shown = sent && color_reply.token == req.token && color_reply.status;
    if (shown) status = STATUS_SUCCESS;
    else if (!sent || color_disconnected) status = STATUS_CONNECTION_DISCONNECTED;
    else if (color_reply.token != req.token) status = STATUS_CANCELLED;
    else status = STATUS_IO_TIMEOUT;
    if (shown) args->token = req.token;
    else if (color_reply.token == req.token) color_reply.token = 0;
    pthread_mutex_unlock( &color_lock );
    if (sent && !shown) wsd_send( FW_WSD_COLOR_END, &req.token, sizeof(req.token), NULL, 0, -1 );
    return status;
}

static NTSTATUS obeliskdrv_color( void *arg )
{
    struct obeliskdrv_color_call *args = arg;
    struct fw_color_key key = {args->token};
    BOOL send_end = FALSE;

    if (!(fw_wsd_caps & FW_WSD_CAP_COLOR)) return STATUS_NOT_SUPPORTED;
    if (args->op == FW_WSD_COLOR_BEGIN) return color_begin( args );
    if (!key.token || (args->op != OBELISK_COLOR_POLL && args->op != FW_WSD_COLOR_END)) return STATUS_INVALID_PARAMETER;
    pthread_mutex_lock( &color_lock );
    if (args->op == OBELISK_COLOR_POLL)
    {
        args->status = key.token == color_reply.token ? color_reply.status : FW_COLOR_CANCELLED;
        args->color = args->status == FW_COLOR_CHOSEN ? color_reply.color : 0;
    }
    else if (key.token == color_reply.token)
    {
        color_reply = (struct fw_color_event){0};
        send_end = !color_disconnected;
        pthread_cond_broadcast( &color_cond );
    }
    pthread_mutex_unlock( &color_lock );
    if (send_end) wsd_send( FW_WSD_COLOR_END, &key, sizeof(key), NULL, 0, -1 );
    return STATUS_SUCCESS;
}

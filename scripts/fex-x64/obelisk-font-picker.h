/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Included by obelisk.c. Only the WSD reader consumes events. The font panel
 * has its own single slot and token sequence, independent of the RGB picker.
 * Never keep a PE pointer or hold font_lock across a socket write.
 */
#if defined(__ELF__) && __has_attribute(retain)
__attribute__((retain))
#endif
static const char fw_font_unix_marker[] __attribute__((used)) = "FineWine.Font.Unix.v1";

static pthread_mutex_t font_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t font_cond = PTHREAD_COND_INITIALIZER;
static struct obeliskdrv_font_call font_panel; /* token without status: awaiting SHOWN */
static UINT64 font_serial;
static BOOL font_disconnected;

/* Before SHOWN, refuse and let Wine run. After SHOWN, never present twice,
 * even if the reader reaches EOF before the BEGIN caller wakes up. */
static void font_abort(void)
{
    if (!font_panel.status) font_panel.token = 0;
    else if (font_panel.status == FW_FONT_SHOWN) font_panel.status = FW_FONT_CANCELLED;
}

static void font_event( const void *data, UINT len )
{
    static const struct fw_font_value empty;
    struct fw_font_event event = {0};
    BOOL valid = len == sizeof(event);

    if (len < sizeof(struct fw_color_key)) return;
    memcpy( &event, data, valid ? sizeof(event) : sizeof(struct fw_color_key) );
    if (!event.token) return;
    pthread_mutex_lock( &font_lock );
    if (event.token == font_panel.token && font_panel.status <= FW_FONT_SHOWN)
    {
        if (valid && event.status == FW_FONT_SHOWN && !memcmp( &event.font, &empty, sizeof(empty) ))
            font_panel.status = FW_FONT_SHOWN;
        else if (valid && event.status == FW_FONT_CHOSEN && font_panel.status == FW_FONT_SHOWN &&
                 obelisk_font_valid( &event.font, font_panel.min_size, font_panel.max_size, TRUE ))
        {
            font_panel.font = event.font;
            font_panel.status = FW_FONT_CHOSEN;
        }
        else font_abort();
        pthread_cond_broadcast( &font_cond );
    }
    pthread_mutex_unlock( &font_lock );
}

static void font_disconnect(void)
{
    pthread_mutex_lock( &font_lock );
    font_disconnected = TRUE;
    font_abort();
    pthread_cond_broadcast( &font_cond );
    pthread_mutex_unlock( &font_lock );
}

static void font_end( UINT64 token )
{
    struct fw_color_key key = {token};
    wsd_send( FW_WSD_FONT_END, &key, sizeof(key), NULL, 0, -1 );
}

static NTSTATUS font_begin( struct obeliskdrv_font_call *args )
{
    struct fw_font_request req = { 0, args->owner, args->min_size, args->max_size, args->font };
    struct timespec until;
    NTSTATUS status;
    BOOL sent;

    args->token = 0;
    if (!obelisk_font_valid( &req.font, req.min_size, req.max_size, FALSE )) return STATUS_INVALID_PARAMETER;
    if (clock_gettime( CLOCK_REALTIME, &until )) return STATUS_UNSUCCESSFUL;
    until.tv_sec += FW_FONT_TIMEOUT_MS / 1000;
    until.tv_nsec += (FW_FONT_TIMEOUT_MS % 1000) * 1000000L;
    if (until.tv_nsec >= 1000000000L) { ++until.tv_sec; until.tv_nsec -= 1000000000L; }
    pthread_mutex_lock( &font_lock );
    if (font_disconnected || font_panel.token || font_serial == UINT64_MAX)
    {
        status = font_disconnected ? STATUS_CONNECTION_DISCONNECTED : STATUS_DEVICE_BUSY;
        pthread_mutex_unlock( &font_lock );
        return status;
    }
    req.token = ++font_serial;
    font_panel = (struct obeliskdrv_font_call){ .token = req.token, .min_size = req.min_size, .max_size = req.max_size };
    pthread_mutex_unlock( &font_lock );

    sent = wsd_send( FW_WSD_FONT_BEGIN, &req, sizeof(req), NULL, 0, -1 );
    pthread_mutex_lock( &font_lock );
    while (sent && font_panel.token == req.token && !font_panel.status)
        if (pthread_cond_timedwait( &font_cond, &font_lock, &until )) break;
    if (font_panel.token == req.token && font_panel.status)
    {
        args->token = req.token;
        status = STATUS_SUCCESS;
    }
    else
    {
        if (!sent || font_disconnected) status = STATUS_CONNECTION_DISCONNECTED;
        else if (font_panel.token != req.token) status = STATUS_CANCELLED;
        else status = STATUS_IO_TIMEOUT;
        if (font_panel.token == req.token) font_panel.token = 0;
    }
    pthread_mutex_unlock( &font_lock );
    if (sent && status) font_end( req.token );
    return status;
}

static NTSTATUS obeliskdrv_font( void *arg )
{
    struct obeliskdrv_font_call *args = arg;
    BOOL send_end = FALSE;

    if (!(fw_wsd_caps & FW_WSD_CAP_FONT)) return STATUS_NOT_SUPPORTED;
    if (args->op == FW_WSD_FONT_BEGIN) return font_begin( args );
    if (!args->token || (args->op != OBELISK_FONT_POLL && args->op != FW_WSD_FONT_END)) return STATUS_INVALID_PARAMETER;
    pthread_mutex_lock( &font_lock );
    if (args->op == OBELISK_FONT_POLL)
    {
        args->status = args->token == font_panel.token ? font_panel.status : FW_FONT_CANCELLED;
        args->font = args->status == FW_FONT_CHOSEN ? font_panel.font : (struct fw_font_value){0};
    }
    else if (args->token == font_panel.token)
    {
        font_panel = (struct obeliskdrv_font_call){0};
        send_end = !font_disconnected;
        pthread_cond_broadcast( &font_cond );
    }
    pthread_mutex_unlock( &font_lock );
    if (send_end) font_end( args->token );
    return STATUS_SUCCESS;
}

/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Included by obelisk.c. The socket reader is the sole consumer of WSD
 * responses. Calls from PE never read the socket or pass a pointer over it.
 */
struct file_panel
{
    UINT64 token;
    UINT status, filter, filters, size;
    BOOL multiple;
    char paths[WSD_MAX_PAYLOAD - sizeof(struct fw_file_event)];
};

static struct file_panel file_panels[WSD_MAX_WINDOWS];
static pthread_mutex_t file_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t file_cond = PTHREAD_COND_INITIALIZER;
static UINT64 file_serial;
static BOOL file_disconnected;

static struct file_panel *file_find( UINT64 token )
{
    UINT i;
    for (i = 0; i < ARRAY_SIZE(file_panels); i++)
        if (file_panels[i].token == token) return &file_panels[i];
    return NULL;
}

/* The host is responsible for the actual directory and alias checks. Still
 * reject malformed lists before handing them to the shared DOS converter. */
static BOOL file_paths_valid( const char *paths, UINT size, BOOL multiple )
{
    const char *p, *end = paths + size;
    const size_t root = sizeof(FW_FILE_ROOT) - 1;
    if (size < root + 2 || end[-1] || end[-2]) return FALSE;
    for (p = paths; p < end - 1; p += strlen(p) + 1)
    {
        const char *part;
        if ((p != paths && !multiple) || strncmp( p, FW_FILE_ROOT, root ) || (p[root] && p[root] != '/')) return FALSE;
        for (part = p + root; *part;)
        {
            size_t len;
            if (*part++ != '/') return FALSE;
            len = strcspn( part, "/\\:*?\"<>|" );
            if (!len || (len == 1 && part[0] == '.') || (len == 2 && !memcmp( part, "..", 2 ))) return FALSE;
            part += len;
        }
    }
    return p == end - 1;
}

static void file_event( const void *data, UINT len )
{
    struct fw_file_event ev;
    struct file_panel *panel;
    const char *paths = (const char *)data + sizeof(ev);
    if (len < sizeof(ev) || len > WSD_MAX_PAYLOAD) return;
    memcpy( &ev, data, sizeof(ev) );
    len -= sizeof(ev);
    if (!ev.token) return;
    pthread_mutex_lock( &file_lock );
    panel = file_find( ev.token );
    if (!panel || panel->status > FW_FILE_SHOWN) goto done;
    if (ev.status == FW_FILE_CHOSEN && panel->status == FW_FILE_SHOWN &&
        ev.filter < max( panel->filters, 1 ) && file_paths_valid( paths, len, panel->multiple ))
    {
        memcpy( panel->paths, paths, len );
        panel->size = len;
        panel->filter = ev.filter;
        panel->status = FW_FILE_CHOSEN;
    }
    else if (!len && !ev.filter && ev.status == FW_FILE_SHOWN) panel->status = FW_FILE_SHOWN;
    else if (panel->status == FW_FILE_SHOWN) panel->status = FW_FILE_CANCELLED;
    else panel->token = 0; /* refused before presentation: normal Wine fallback */
    pthread_cond_broadcast( &file_cond );
done:
    pthread_mutex_unlock( &file_lock );
}

static void file_disconnect(void)
{
    pthread_mutex_lock( &file_lock );
    file_disconnected = TRUE;
    memset( file_panels, 0, sizeof(file_panels) );
    pthread_cond_broadcast( &file_cond );
    pthread_mutex_unlock( &file_lock );
}

static NTSTATUS file_begin( struct obeliskdrv_file_call *args )
{
    struct macdrv_file_panel_request request;
    struct file_panel *panel;
    struct fw_file key;
    struct timespec until;
    BOOL sent, shown;

    args->token = 0;
    if (args->size < sizeof(request) || args->size > sizeof(args->bytes)) return STATUS_INVALID_PARAMETER;
    memcpy( &request, args->bytes, sizeof(request) );
    if (request.size != args->size || request.filter_count > 128) return STATUS_INVALID_PARAMETER;
    pthread_mutex_lock( &file_lock );
    if (file_disconnected || !(panel = file_find( 0 )))
    {
        pthread_mutex_unlock( &file_lock );
        return STATUS_UNSUCCESSFUL;
    }
    key.token = ++file_serial;
    *panel = (struct file_panel){ .token = key.token, .filters = request.filter_count,
                                  .multiple = !!(request.flags & MACDRV_FILE_PANEL_MULTIPLE) };
    pthread_mutex_unlock( &file_lock );

    clock_gettime( CLOCK_REALTIME, &until );
    until.tv_sec += FW_FILE_TIMEOUT_MS / 1000;
    sent = wsd_send( FW_WSD_FILE_BEGIN, &key, sizeof(key), args->bytes, args->size, -1 );
    pthread_mutex_lock( &file_lock );
    while (sent && panel->token == key.token && !panel->status)
        if (pthread_cond_timedwait( &file_cond, &file_lock, &until )) break;
    shown = sent && panel->token == key.token && panel->status;
    if (shown) args->token = key.token;
    else if (panel->token == key.token) panel->token = 0;
    pthread_mutex_unlock( &file_lock );
    if (sent && !shown) wsd_send( FW_WSD_FILE_END, &key, sizeof(key), NULL, 0, -1 );
    return shown ? STATUS_SUCCESS : STATUS_UNSUCCESSFUL;
}

static NTSTATUS obeliskdrv_file( void *arg )
{
    struct obeliskdrv_file_call *args = arg;
    struct file_panel *panel;
    struct fw_file key = {args->token};

    if (!(fw_wsd_caps & FW_WSD_CAP_FILE)) return STATUS_NOT_SUPPORTED;
    if (args->op == FW_WSD_FILE_BEGIN) return file_begin( args );
    if (!key.token || (args->op != OBELISK_FILE_POLL && args->op != FW_WSD_FILE_END)) return STATUS_INVALID_PARAMETER;
    pthread_mutex_lock( &file_lock );
    panel = file_find( key.token );
    if (args->op == OBELISK_FILE_POLL)
    {
        args->status = panel ? panel->status : FW_FILE_CANCELLED;
        if (panel && panel->status == FW_FILE_CHOSEN)
        {
            args->filter = panel->filter;
            args->size = panel->size;
            memcpy( args->bytes, panel->paths, panel->size );
        }
    }
    else if (panel) memset( panel, 0, sizeof(*panel) );
    pthread_mutex_unlock( &file_lock );
    if (panel && args->op == FW_WSD_FILE_END) wsd_send( FW_WSD_FILE_END, &key, sizeof(key), NULL, 0, -1 );
    return STATUS_SUCCESS;
}

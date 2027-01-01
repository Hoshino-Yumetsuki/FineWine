/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Included after cursor_pixels(). As in winemac.drv, intercept Explorer's
 * system tray call, not the fallback window's title, size or contents. */
#include "finewine-tray.h"

#if defined(__ELF__) && __has_attribute(retain)
__attribute__((retain))
#endif
static const char fw_tray_unix_marker[] __attribute__((used)) = "FineWine.Tray.Unix.v1";

struct obelisk_tray_icon
{
    uint64_t token;
    HWND owner;
    UINT id, message, version;
    BOOL hidden, pending, accepted;
};
static struct obelisk_tray_icon tray_icons[FW_TRAY_LIMIT];
static uint64_t tray_serial;
static pthread_mutex_t tray_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t tray_cond = PTHREAD_COND_INITIALIZER;

/* Explorer destroys nid->hIcon when the system tray call returns. Use the
 * same mask and alpha conversion as cursors and never retain its handle. */
static int tray_pixels( HICON image, struct fw_tray_update *update )
{
    WCHAR module_name[MAX_PATH], res_name[MAX_PATH];
    UNICODE_STRING module = { 0, sizeof(module_name) - sizeof(WCHAR), module_name };
    UNICODE_STRING res = { 0, sizeof(res_name) - sizeof(WCHAR), res_name };
    ICONINFO info;
    BITMAP bm;
    UINT *pixels;
    int fd = -1;

    if (!NtUserGetIconInfo( image, &info, &module, &res, NULL, 0 )) return -1;
    if (NtGdiExtGetObjectW( info.hbmMask, sizeof(bm), &bm ) == sizeof(bm))
    {
        update->width = bm.bmWidth;
        update->height = info.hbmColor ? bm.bmHeight : bm.bmHeight / 2;
        if (update->width && update->width <= 256 && update->height && update->height <= 256 &&
            (pixels = cursor_pixels( image, &info, update->width, update->height )))
        {
            size_t size = update->width * update->height * 4;
            fd = syscall( __NR_memfd_create, "wsd-tray", 1 /* MFD_CLOEXEC */ );
            if (fd >= 0 && pwrite( fd, pixels, size, 0 ) != (ssize_t)size)
            {
                close( fd );
                fd = -1;
            }
            free( pixels );
        }
    }
    if (info.hbmColor) NtGdiDeleteObjectApp( info.hbmColor );
    NtGdiDeleteObjectApp( info.hbmMask );
    return fd;
}

/* Called with tray_lock held. A timed-out add must not leave both the
 * fallback window and a late native item. REMOVE is ordered and idempotent. */
static BOOL tray_remove( struct obelisk_tray_icon *icon )
{
    BOOL ret = wsd_send( FW_WSD_TRAY_REMOVE, &icon->token, sizeof(icon->token), NULL, 0, -1 );
    if (icon->pending) pthread_cond_broadcast( &tray_cond );
    memset( icon, 0, sizeof(*icon) );
    return ret;
}

static void OBELISK_CleanupIcons( HWND owner )
{
    UINT i;
    pthread_mutex_lock( &tray_lock );
    for (i = 0; i < FW_TRAY_LIMIT; ++i)
        if (tray_icons[i].token && tray_icons[i].owner == owner) tray_remove( &tray_icons[i] );
    pthread_mutex_unlock( &tray_lock );
}

static LRESULT OBELISK_NotifyIcon( HWND sender, UINT msg, NOTIFYICONDATAW *nid )
{
    struct obelisk_tray_icon *icon = NULL, *slot = NULL;
    struct fw_tray_update update = {0};
    struct timespec until;
    LRESULT ret = FALSE;
    int fd = -1;
    UINT i;

    if (!(fw_wsd_caps & FW_WSD_CAP_TRAY)) return -1;
    if (msg == NIM_ADD || msg == NIM_MODIFY)
    {
        if (nid->uFlags & NIF_ICON)
        {
            if (!nid->hIcon) update.flags |= FW_TRAY_CLEAR;
            else if ((fd = tray_pixels( nid->hIcon, &update )) < 0) return msg == NIM_ADD ? -1 : FALSE;
        }
        if (nid->uFlags & NIF_TIP)
        {
            update.flags |= FW_TRAY_TIP;
            for (i = 0; i < ARRAY_SIZE(update.tip) && nid->szTip[i]; ++i) update.tip[i] = nid->szTip[i];
            update.tip_len = i;
        }
    }
    pthread_mutex_lock( &tray_lock );
    for (i = 0; i < FW_TRAY_LIMIT; ++i)
    {
        if (!tray_icons[i].token) slot = &tray_icons[i];
        else if (tray_icons[i].owner == nid->hWnd && tray_icons[i].id == nid->uID) icon = &tray_icons[i];
    }
    if (msg == NIM_ADD)
    {
        if (icon) goto done;
        ret = -1; /* let Explorer own the icon if WSD cannot present it */
        if (!slot || clock_gettime( CLOCK_REALTIME, &until )) goto done;
        until.tv_sec += 2;
        if (!++tray_serial) ++tray_serial;
        icon = slot;
        icon->token = tray_serial;
        icon->owner = nid->hWnd;
        icon->id = nid->uID;
        icon->pending = TRUE;
        update.flags |= FW_TRAY_ADD;
    }
    else if (!icon || icon->pending) goto done;
    else if (msg == NIM_DELETE) { ret = tray_remove( icon ); goto done; }
    else if (msg == NIM_SETVERSION) { icon->version = nid->uVersion; ret = TRUE; goto done; }
    else if (msg != NIM_MODIFY) { ret = -1; goto done; }

    update.token = icon->token;
    if ((nid->uFlags & NIF_STATE) && (nid->dwStateMask & NIS_HIDDEN) ? (nid->dwState & NIS_HIDDEN) : icon->hidden)
        update.flags |= FW_TRAY_HIDDEN;
    if (!wsd_send( fd >= 0 ? FW_WSD_TRAY_IMAGE : FW_WSD_TRAY_UPDATE, &update, sizeof(update), NULL, 0, fd ))
    {
        if (msg == NIM_ADD) memset( icon, 0, sizeof(*icon) );
        goto done;
    }
    icon->hidden = !!(update.flags & FW_TRAY_HIDDEN);
    if (nid->uFlags & NIF_MESSAGE) icon->message = nid->uCallbackMessage;
    if (msg == NIM_ADD)
    {
        while (icon->token == update.token && icon->pending)
            if (pthread_cond_timedwait( &tray_cond, &tray_lock, &until )) break;
        if (icon->token != update.token) goto done;
        if (!icon->accepted) { tray_remove( icon ); goto done; }
    }
    ret = TRUE;
done:
    pthread_mutex_unlock( &tray_lock );
    if (fd >= 0) close( fd );
    TRACE( "tray op %u -> %ld\n", msg, (long)ret );
    return ret;
}

static BOOL tray_notify_owner( const struct obelisk_tray_icon *icon, UINT msg, int x, int y )
{
    WPARAM wp = icon->id;
    LPARAM lp = msg;
    if (icon->version >= NOTIFYICON_VERSION_4)
    {
        wp = MAKEWPARAM( x, y );
        lp = MAKELPARAM( msg, icon->id );
    }
    return NtUserMessageCall( icon->owner, icon->message, wp, lp, NULL, NtUserSendNotifyMessage, FALSE );
}

static void tray_event( UINT type, const void *data, UINT len )
{
    static const UINT buttons[] = { WM_LBUTTONDOWN, WM_RBUTTONDOWN, WM_MBUTTONDOWN };
    struct obelisk_tray_icon icon = {0};
    struct fw_tray_button ev;
    struct fw_tray_receipt receipt;
    UINT i, msg;

    if (type == FW_WSD_TRAY_RECEIPT)
    {
        if (len != sizeof(receipt)) return;
        memcpy( &receipt, data, sizeof(receipt) );
        pthread_mutex_lock( &tray_lock );
        for (i = 0; i < FW_TRAY_LIMIT; ++i)
            if (tray_icons[i].pending && tray_icons[i].token == receipt.token)
            {
                tray_icons[i].accepted = receipt.accepted == 1;
                tray_icons[i].pending = FALSE;
                pthread_cond_broadcast( &tray_cond );
                break;
            }
        pthread_mutex_unlock( &tray_lock );
        return;
    }
    if (len != sizeof(ev)) return;
    memcpy( &ev, data, sizeof(ev) );
    if (!ev.token || ev.button >= ARRAY_SIZE(buttons) || ev.down > 1 || !ev.clicks || ev.reserved) return;
    pthread_mutex_lock( &tray_lock );
    for (i = 0; i < FW_TRAY_LIMIT; ++i)
        if (tray_icons[i].token == ev.token) { icon = tray_icons[i]; break; }
    pthread_mutex_unlock( &tray_lock );
    if (!icon.accepted || icon.hidden || !icon.message) return;
    msg = buttons[ev.button];
    if (!ev.down) msg += WM_LBUTTONUP - WM_LBUTTONDOWN;
    else if (!(ev.clicks % 2)) msg += WM_LBUTTONDBLCLK - WM_LBUTTONDOWN;
    /* Do not hold the table lock across user32 callbacks. */
    if (!tray_notify_owner( &icon, msg, ev.x, ev.y ))
    {
        if (RtlGetLastWin32Error() == ERROR_INVALID_WINDOW_HANDLE) OBELISK_CleanupIcons( icon.owner );
    }
    else if (icon.version && (msg == WM_LBUTTONUP || msg == WM_RBUTTONUP))
        tray_notify_owner( &icon, msg == WM_LBUTTONUP ? NIN_SELECT : WM_CONTEXTMENU, ev.x, ev.y );
}

static void tray_disconnect(void)
{
    pthread_mutex_lock( &tray_lock );
    memset( tray_icons, 0, sizeof(tray_icons) );
    pthread_cond_broadcast( &tray_cond );
    pthread_mutex_unlock( &tray_lock );
}

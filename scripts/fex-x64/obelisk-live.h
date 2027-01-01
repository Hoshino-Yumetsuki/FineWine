/* SPDX-License-Identifier: LGPL-2.1-or-later
 * 0110 views are requested by the painting process, never by another WSD client.
 * Keep all HWND queries and waits out of win_lock. The reader only handles ACKs. */
#include "finewine-shell.h"

#if defined(__ELF__) && __has_attribute(retain)
__attribute__((retain))
#endif
static const char fw_live_unix_marker[] __attribute__((used)) = "FineWine.LiveControls.Unix.v1";

struct live_slot {
    struct fw_live last;
    BOOL pending, accepted;
};
static struct live_slot live_slots[FW_LIVE_LIMIT];
static pthread_mutex_t live_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t live_cond = PTHREAD_COND_INITIALIZER;
static uint64_t live_serial;
static BOOL live_dead;

static BOOL live_geometry( struct fw_live *msg )
{
    HWND hwnd = ULongToHandle( msg->control.hwnd ), root, parent;
    struct fw_child child = {0};
    struct obelisk_win *win;
    DWORD pid;
    RECT bounds, rect;
    BOOL attached = FALSE;

    /* Mirror the ARM clipping policy. A view must fit entirely inside each
     * ancestor and must not be part of a scrolled or cross-process subtree. */
    if (!NtUserGetWindowThread( hwnd, &pid ) || pid != GetCurrentProcessId() ||
        !describe_child( hwnd, &child ) || !child.visible) return FALSE;
    root = ULongToHandle( child.target.root );
    for (parent = NtUserGetAncestor( hwnd, GA_PARENT ); ; parent = NtUserGetAncestor( parent, GA_PARENT ))
    {
        if (!parent || parent == NtUserGetDesktopWindow() || !NtUserGetWindowThread( parent, &pid ) ||
            pid != GetCurrentProcessId() || (NtUserGetWindowLongW( parent, GWL_STYLE ) & (WS_VSCROLL | WS_HSCROLL)) ||
            !NtUserGetClientRect( parent, &bounds, 0 ) || !NtUserGetClientRect( hwnd, &rect, 0 ) || IsRectEmpty( &rect ))
            return FALSE;
        RtlSetLastWin32Error( 0 );
        if (!NtUserMapWindowPoints( hwnd, parent, (POINT *)&rect, 2, 0 ) && RtlGetLastWin32Error()) return FALSE;
        if (rect.left < bounds.left || rect.top < bounds.top || rect.right > bounds.right || rect.bottom > bounds.bottom)
            return FALSE;
        if (parent == root) break;
    }
    pthread_mutex_lock( &win_lock );
    if ((win = get_win( root )) && win->created && win_id( win ) == child.target.slot &&
        win->menu_cookie == child.target.cookie && !win->external)
    {
        msg->cookie = child.target.cookie;
        msg->owner = child.target.root;
        msg->slot = child.target.slot;
        msg->x = win->client.left + child.region.x;
        msg->y = win->client.top + child.region.y;
        msg->width = child.region.width;
        msg->height = child.region.height;
        attached = TRUE;
    }
    pthread_mutex_unlock( &win_lock );
    return attached;
}

static void live_remove( struct live_slot *slot )
{
    struct fw_live clear = slot->last;
    clear.serial = 0;
    memset( &clear.control, 0, sizeof(clear.control) );
    clear.control.hwnd = slot->last.control.hwnd;
    if (!live_dead) wsd_send( FW_WSD_LIVE, &clear, sizeof(clear), NULL, 0, -1 );
    if (slot->pending) pthread_cond_broadcast( &live_cond );
    memset( slot, 0, sizeof(*slot) );
}

static void live_receipt( const void *data, UINT size )
{
    struct fw_live_receipt ack;
    unsigned int i;
    if (size != sizeof(ack)) return;
    memcpy( &ack, data, size );
    if (!ack.serial) return;
    pthread_mutex_lock( &live_lock );
    for (i = 0; i < FW_LIVE_LIMIT; ++i)
        if (live_slots[i].pending && live_slots[i].last.serial == ack.serial)
        {
            live_slots[i].pending = FALSE;
            live_slots[i].accepted = ack.accepted == 1;
            pthread_cond_broadcast( &live_cond );
            break;
        }
    pthread_mutex_unlock( &live_lock );
}

static void live_disconnect(void)
{
    pthread_mutex_lock( &live_lock );
    live_dead = TRUE;
    memset( live_slots, 0, sizeof(live_slots) );
    pthread_cond_broadcast( &live_cond );
    pthread_mutex_unlock( &live_lock );
}

static NTSTATUS obeliskdrv_live( void *arg )
{
    struct fw_live msg = {0};
    struct live_slot *slot = NULL;
    struct timespec deadline;
    NTSTATUS status = STATUS_UNSUCCESSFUL;
    unsigned int i;

    if (!(fw_wsd_caps & FW_WSD_CAP_LIVE)) return STATUS_NOT_SUPPORTED;
    if (!arg) return STATUS_INVALID_PARAMETER;
    memcpy( &msg.control, arg, sizeof(msg.control) );
    if (!msg.control.hwnd || msg.control.kind > 5) return STATUS_INVALID_PARAMETER;
    pthread_mutex_lock( &live_lock );
    if (live_dead) goto done;
    for (i = 0; i < FW_LIVE_LIMIT; ++i)
    {
        if (live_slots[i].last.control.hwnd == msg.control.hwnd) { slot = &live_slots[i]; break; }
        if (!slot && !live_slots[i].last.control.hwnd) slot = &live_slots[i];
    }
    if (!slot) goto done;
    if (!msg.control.kind || !live_geometry( &msg ))
    {
        if (slot->last.control.hwnd) live_remove( slot );
        if (!msg.control.kind) status = STATUS_SUCCESS;
        goto done;
    }
    if (slot->last.control.hwnd && slot->last.cookie != msg.cookie) live_remove( slot );
    if (slot->accepted)
    {
        msg.serial = slot->last.serial;
        if (!memcmp( &msg, &slot->last, sizeof(msg) )) { status = STATUS_SUCCESS; goto done; }
    }
    if (live_serial == UINT64_MAX || clock_gettime( CLOCK_REALTIME, &deadline )) goto done;
    ++deadline.tv_sec;
    msg.serial = ++live_serial;
    if (slot->pending) pthread_cond_broadcast( &live_cond );
    *slot = (struct live_slot){msg, TRUE, FALSE};
    if (wsd_send( FW_WSD_LIVE, &msg, sizeof(msg), NULL, 0, -1 ))
        while (slot->pending && slot->last.serial == msg.serial)
            if (pthread_cond_timedwait( &live_cond, &live_lock, &deadline )) break;
    /* Compensate an unacknowledged overlay before Wine paints the fallback.
     * Never clear a newer generation if this call was cancelled or superseded. */
    if (slot->last.serial == msg.serial)
    {
        if (slot->accepted) status = STATUS_SUCCESS;
        else live_remove( slot );
    }
done:
    pthread_mutex_unlock( &live_lock );
    return status;
}

static void update_live_controls( HWND hwnd, BOOL destroy )
{
    unsigned int i;
    if (!(fw_wsd_caps & FW_WSD_CAP_LIVE)) return;
    pthread_mutex_lock( &live_lock );
    for (i = 0; i < FW_LIVE_LIMIT; ++i)
    {
        struct live_slot *slot = &live_slots[i];
        struct fw_live msg = slot->last;
        HWND control = ULongToHandle( msg.control.hwnd );
        if (!control || (hwnd != control && ULongToHandle( msg.owner ) != hwnd && !NtUserIsChild( hwnd, control ))) continue;
        if (destroy || !live_geometry( &msg ) || msg.cookie != slot->last.cookie)
            live_remove( slot );
        else if (memcmp( &msg, &slot->last, sizeof(msg) ))
        {
            slot->last = msg;
            msg.serial = 0; /* relayout only; never create a view or request an ACK */
            wsd_send( FW_WSD_LIVE, &msg, sizeof(msg), NULL, 0, -1 );
        }
    }
    pthread_mutex_unlock( &live_lock );
}

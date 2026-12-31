/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Unix side of the Darwin FEX user driver. Included after the WSD helpers.
 * Never dispatch a menu callback from the socket reader, or hold win_lock
 * over application code: WM_INITMENUPOPUP can replace the bar or destroy it. */
#ifndef FINEWINE_OBELISK_MENU_H
#define FINEWINE_OBELISK_MENU_H

struct menu_bytes { unsigned char *data; UINT used, size, items; };
struct menu_popup {
    struct fw_menu_action action;
    UINT status, highlighted;
    UINT64 ready_deadline;
};
static struct menu_popup *active_popup; /* win_lock held */
static UINT menu_serial;
/* Order complete snapshots without stalling the reader on win_lock while
 * a large icon tree drains. Never acquire this mutex under win_lock. */
static pthread_mutex_t menu_tx_lock = PTHREAD_MUTEX_INITIALIZER;

static BOOL menu_enabled( BOOL bar )
{
    const char *value;
    if (!(fw_wsd_caps & FW_WSD_CAP_MENU)) return FALSE;
    if ((value = getenv( "FINEWINE_MAC_MENUS" )) && !strcmp( value, "0" )) return FALSE;
    return !bar || !(value = getenv( "FINEWINE_MAC_MENU_BAR" )) || strcmp( value, "0" );
}

static BOOL encode_menu( struct menu_bytes *out, const struct native_menu *menu, UINT depth )
{
    UINT i;
    if (!menu) return TRUE;
    if (depth > FW_MENU_MAX_DEPTH || menu->count > FW_MENU_MAX_ITEMS - out->items) return FALSE;
    out->items += menu->count;
    for (i = 0; i < menu->count; ++i)
    {
        const struct native_menu_item *item = &menu->items[i];
        struct fw_menu_item rec = {item->flags, item->submenu ? item->submenu->count : 0};
        size_t label = item->text ? wcslen( item->text ) : 0;
        size_t shortcut = item->shortcut ? wcslen( item->shortcut ) : 0;
        UINT pixels, strings, size;
        unsigned char *data;
        if (label > 65535 || shortcut > 65535) return FALSE;
        rec.text = label;
        rec.shortcut = shortcut;
        if (item->icon_bits && item->icon_width <= 64 && item->icon_height <= 64)
        {
            rec.width = item->icon_width;
            rec.height = item->icon_height;
        }
        pixels = rec.width * rec.height * 4;
        strings = ((label + shortcut) * sizeof(WCHAR) + 3) & ~3u;
        size = sizeof(rec) + strings + pixels;
        if (size > FW_MENU_MAX_BYTES - out->used) return FALSE;
        if (out->used + size > out->size)
        {
            UINT capacity = max( out->used + size, max( 1024u, out->size * 2 ));
            capacity = min( capacity, FW_MENU_MAX_BYTES );
            if (!(data = realloc( out->data, capacity ))) return FALSE;
            out->size = capacity;
            out->data = data;
        }
        data = out->data + out->used;
        memcpy( data, &rec, sizeof(rec) );
        data += sizeof(rec);
        if (label) memcpy( data, item->text, label * sizeof(WCHAR) );
        if (shortcut) memcpy( data + label * sizeof(WCHAR), item->shortcut, shortcut * sizeof(WCHAR) );
        if ((label + shortcut) & 1) memset( data + strings - 2, 0, 2 );
        if (pixels) memcpy( data + strings, item->icon_bits, pixels );
        out->used += size;
        if (!encode_menu( out, item->submenu, depth + 1 )) return FALSE;
    }
    return TRUE;
}

static void menu_target( struct obelisk_win *win, struct fw_menu_part *part, const struct native_menu *menu )
{
    part->window = (struct fw_surface){win->menu_cookie, HandleToULong( win->hwnd ), win_id( win )};
    part->count = menu ? menu->count : 0;
}

/* Use only copied bytes and the generation that was live when they were
 * captured. DESTROY may overtake a fragment; the host then ignores it. */
static BOOL send_menu( UINT op, struct fw_menu_part *part, const struct menu_bytes *out )
{
    part->bytes = out->used;
    do
    {
        UINT len = min( out->used - part->offset, WSD_MAX_PAYLOAD - sizeof(*part) );
        if (!wsd_send( op, part, sizeof(*part), len ? out->data + part->offset : NULL, len, -1 )) return FALSE;
        part->offset += len;
    } while (part->offset < out->used);
    return TRUE;
}

static const struct native_menu_item *menu_item_at( const struct native_menu *menu, UINT *index )
{
    const struct native_menu_item *item;
    UINT i;
    if (!menu || !*index) return NULL;
    for (i = 0; i < menu->count; i++)
    {
        if (!--*index) return &menu->items[i];
        if ((item = menu_item_at( menu->items[i].submenu, index ))) return item;
    }
    return NULL;
}

static UINT menu_next_serial(void)
{
    if (!++menu_serial) ++menu_serial;
    return menu_serial;
}

static void update_menu_bar( HWND hwnd )
{
    struct fw_menu_part part = {0};
    struct menu_bytes out = {0};
    struct native_menu *bar;
    struct obelisk_win *win;
    if (!menu_enabled( TRUE )) return;
    bar = __wine_native_menu_bar( hwnd );
    if (!encode_menu( &out, bar, 0 )) goto done;
    part.dpi = NtUserGetSystemDpiForProcess( NULL );
    pthread_mutex_lock( &menu_tx_lock );
    pthread_mutex_lock( &win_lock );
    if ((win = get_win( hwnd )) && win->created && win->menu_cookie && (bar || win->bar))
    {
        part.serial = menu_next_serial();
        menu_target( win, &part, bar );
        __wine_native_menu_free( win->bar );
        win->bar = bar;
        win->bar_serial = part.serial;
        bar = NULL;
    }
    pthread_mutex_unlock( &win_lock );
    if (part.serial) send_menu( FW_MENU_BAR, &part, &out );
    pthread_mutex_unlock( &menu_tx_lock );
done:
    __wine_native_menu_free( bar );
    free( out.data );
}

static void open_menu( HWND hwnd, UINT serial, UINT ticket )
{
    struct fw_menu_part part = {0};
    struct menu_bytes out = {0};
    struct native_menu *sub;
    struct obelisk_win *win;
    UINT pos, index = ticket & FW_MENU_ORDINAL_MASK;
    pthread_mutex_lock( &win_lock );
    win = get_win( hwnd );
    if (!win || win->bar_serial != serial || !win->bar || !index || index > win->bar->count ||
        !(win->bar->items[index - 1].flags & NATIVE_MENU_HAS_POPUP))
    {
        pthread_mutex_unlock( &win_lock );
        return;
    }
    pos = win->bar->items[index - 1].pos;
    win->open_serial = ticket;
    pthread_mutex_unlock( &win_lock );
    sub = __wine_native_menu_open( hwnd, pos );
    if (!encode_menu( &out, sub, 0 )) goto done;
    part.dpi = NtUserGetSystemDpiForProcess( NULL );
    pthread_mutex_lock( &menu_tx_lock );
    pthread_mutex_lock( &win_lock );
    if ((win = get_win( hwnd )) && win->open_serial == ticket)
    {
        part.serial = menu_next_serial();
        part.flags = serial;
        part.x = ticket;
        menu_target( win, &part, sub );
        __wine_native_menu_free( win->submenu );
        win->submenu = sub;
        win->sub_serial = part.serial;
        sub = NULL;
    }
    pthread_mutex_unlock( &win_lock );
    if (part.serial) send_menu( FW_MENU_SUB, &part, &out );
    pthread_mutex_unlock( &menu_tx_lock );
done:
    free( out.data );
    __wine_native_menu_free( sub );
}

static void menu_message( HWND hwnd, UINT msg, UINT serial, UINT index )
{
    const struct native_menu_item *item;
    struct native_menu_item command = {0};
    struct obelisk_win *win;
    BOOL close = FALSE;
    if (msg == WM_OBELISK_MENU_OPEN) { open_menu( hwnd, serial, index ); return; }
    pthread_mutex_lock( &win_lock );
    if ((win = get_win( hwnd )) && serial)
    {
        if (msg == WM_OBELISK_MENU_CLOSE && index && win->open_serial == index)
        {
            close = TRUE;
            win->open_serial = 0;
        }
        if (msg == WM_OBELISK_MENU_COMMAND)
        {
            item = menu_item_at( win->sub_serial == serial ? win->submenu :
                                 win->bar_serial == serial ? win->bar : NULL, &index );
            if (item && !item->submenu && !(item->flags & (NATIVE_MENU_HAS_POPUP | NATIVE_MENU_DISABLED |
                                                           NATIVE_MENU_SEPARATOR))) command = *item;
        }
    }
    pthread_mutex_unlock( &win_lock );
    if (close) __wine_native_menu_close( hwnd );
    if (command.menu) __wine_native_menu_command( hwnd, command.menu, command.pos, command.id, command.type );
}

static BOOL menu_event( const struct wsd_hdr *hdr, const char *payload )
{
    struct fw_menu_action action;
    struct obelisk_win *win;
    HWND hwnd = NULL;
    UINT msg = 0;
    if (hdr->type < FW_MENU_OPEN || hdr->type > FW_MENU_READY) return FALSE;
    if (hdr->len != sizeof(action)) return TRUE;
    memcpy( &action, payload, sizeof(action) );
    pthread_mutex_lock( &win_lock );
    if ((win = get_win_by_id( action.window.slot )) && win->menu_cookie == action.window.cookie &&
        action.window.root == HandleToULong( win->hwnd ) && action.window.cookie)
    {
        hwnd = win->hwnd;
        if (hdr->type == FW_MENU_OPEN) msg = WM_OBELISK_MENU_OPEN;
        else if (hdr->type == FW_MENU_CLOSE) msg = WM_OBELISK_MENU_CLOSE;
        else if (hdr->type == FW_MENU_COMMAND) msg = WM_OBELISK_MENU_COMMAND;
        else if (active_popup && active_popup->status == NATIVE_MENU_PENDING && active_popup->action.serial == action.serial &&
                 active_popup->action.window.cookie == action.window.cookie)
        {
            if (hdr->type == FW_MENU_READY) active_popup->ready_deadline = 0;
            else if (hdr->type == FW_MENU_HIGHLIGHT) active_popup->highlighted = action.index;
            else
            {
                active_popup->status = action.index ? NATIVE_MENU_CHOSEN : NATIVE_MENU_CANCELLED;
                active_popup->action.index = action.index;
            }
        }
    }
    pthread_mutex_unlock( &win_lock );
    if (msg) NtUserPostMessage( hwnd, msg, action.serial, action.index );
    return TRUE;
}

static void forget_menus( struct obelisk_win *win )
{
    if (active_popup && active_popup->action.window.cookie == win->menu_cookie)
        active_popup->status = NATIVE_MENU_CANCELLED;
    __wine_native_menu_free( win->bar );
    __wine_native_menu_free( win->submenu );
}

static LRESULT OBELISK_NativeMenu( UINT op, void *arg )
{
    struct native_menu_popup_params *params = arg;
    struct menu_popup *popup;
    struct obelisk_win *win;
    struct menu_bytes out = {0};
    struct fw_menu_part part = {0};
    UINT selected, highlighted;
    HWND root;
    switch (op)
    {
    case NATIVE_MENU_ENABLED: return menu_enabled( FALSE );
    case NATIVE_MENU_BAR_ENABLED: return menu_enabled( TRUE );
    case NATIVE_MENU_BAR_CHANGED: update_menu_bar( arg ); return TRUE;
    case NATIVE_MENU_POPUP_BEGIN:
        params->handle = NULL;
        if (!menu_enabled( FALSE ) || !(root = NtUserGetAncestor( params->owner, GA_ROOT ))) return FALSE;
        if (!encode_menu( &out, params->menu, 0 )) { free( out.data ); return FALSE; }
        part.dpi = params->dpi;
        part.flags = params->flags;
        part.x = params->pt.x; part.y = params->pt.y;
        part.left = params->exclude.left; part.top = params->exclude.top;
        part.right = params->exclude.right; part.bottom = params->exclude.bottom;
        pthread_mutex_lock( &menu_tx_lock );
        pthread_mutex_lock( &win_lock );
        if (!active_popup && (win = get_win( root )) && win->created && win->menu_cookie &&
            (popup = calloc( 1, sizeof(*popup) )))
        {
            part.serial = menu_next_serial();
            menu_target( win, &part, params->menu );
            popup->action.window = part.window;
            popup->action.serial = part.serial;
            /* Bound acknowledgement, never the user's selection time. */
            popup->ready_deadline = now_ns() + 1500000000ull;
            active_popup = params->handle = popup;
        }
        pthread_mutex_unlock( &win_lock );
        if (params->handle && !send_menu( FW_MENU_POPUP, &part, &out ))
        {
            pthread_mutex_lock( &win_lock );
            active_popup = NULL;
            pthread_mutex_unlock( &win_lock );
            free( params->handle );
            params->handle = NULL;
        }
        pthread_mutex_unlock( &menu_tx_lock );
        free( out.data );
        return !!params->handle;
    case NATIVE_MENU_POPUP_POLL:
        if (!(popup = params->handle)) return FALSE;
        pthread_mutex_lock( &win_lock );
        if (popup->status == NATIVE_MENU_PENDING && popup->ready_deadline && now_ns() >= popup->ready_deadline)
            popup->status = NATIVE_MENU_CANCELLED;
        params->status = popup->status;
        selected = popup->action.index;
        highlighted = popup->highlighted;
        pthread_mutex_unlock( &win_lock );
        params->chosen = menu_item_at( params->menu, &selected );
        params->highlighted = menu_item_at( params->menu, &highlighted );
        if (params->status == NATIVE_MENU_CHOSEN && (!params->chosen || params->chosen->submenu))
            params->status = NATIVE_MENU_CANCELLED;
        return TRUE;
    case NATIVE_MENU_POPUP_END:
        if (!(popup = params->handle)) return FALSE;
        pthread_mutex_lock( &win_lock );
        if (active_popup == popup) active_popup = NULL;
        pthread_mutex_unlock( &win_lock );
        wsd_send( FW_MENU_END, &popup->action, sizeof(popup->action), NULL, 0, -1 );
        free( popup );
        params->handle = NULL;
        return TRUE;
    }
    return 0;
}
#endif

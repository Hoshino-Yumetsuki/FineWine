/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Included after is_toplevel(). Merge 0108's two operations in the actual
 * obelisk_win: destroy_win() clears the state before the slot can be reused.
 */
#if defined(__ELF__) && __has_attribute(retain)
__attribute__((retain))
#endif
static const char fw_dock_unix_marker[] __attribute__((used)) = "FineWine.Dock.Unix.v1";

static NTSTATUS obeliskdrv_dock( void *arg )
{
    struct obeliskdrv_dock_call call;
    struct fw_dock_progress progress;
    struct obelisk_win *win;
    HWND hwnd;
    NTSTATUS status = STATUS_INVALID_HANDLE;
    DWORD pid;

    if (!(fw_wsd_caps & FW_WSD_CAP_DOCK)) return STATUS_NOT_SUPPORTED;
    if (!arg) return STATUS_INVALID_PARAMETER;
    memcpy( &call, arg, sizeof(call) );
    if (call.op == OBELISK_DOCK_STATE)
    {
        if (call.data != 0 && call.data != 1 && call.data != 2 && call.data != 4 && call.data != 8)
            return STATUS_INVALID_PARAMETER;
    }
    else if (call.op != OBELISK_DOCK_VALUE || call.data > 10000) return STATUS_INVALID_PARAMETER;
    hwnd = ULongToHandle( call.owner );
    if (!hwnd || !NtUserGetWindowThread( hwnd, &pid ) || pid != GetCurrentProcessId() ||
        (NtUserGetWindowLongW( hwnd, GWL_STYLE ) & WS_CHILD) || !is_toplevel( hwnd ))
        return STATUS_INVALID_HANDLE;

    /* Serialize against WINDOW_DESTROY as well as other progress changes.
     * No reply, UI callback or Win32 query while holding the window lock. */
    pthread_mutex_lock( &win_lock );
    if ((win = get_win( hwnd )) && win->created && win->menu_cookie)
    {
        if (call.op == OBELISK_DOCK_STATE) win->dock_state = call.data;
        else
        {
            win->dock_value = call.data;
            /* SetProgressValue resumes normal progress from none or indeterminate,
             * but a paused/error bar keeps its state until explicitly changed. */
            if (win->dock_state == 0 || win->dock_state == 1) win->dock_state = 2;
        }
        progress.owner = call.owner;
        progress.state = win->dock_state;
        progress.value = win->dock_state ? win->dock_value : 0;
        status = wsd_send( FW_WSD_DOCK_PROGRESS, &progress, sizeof(progress), NULL, 0, -1 )
                 ? STATUS_SUCCESS : STATUS_UNSUCCESSFUL;
    }
    pthread_mutex_unlock( &win_lock );
    if (!status) TRACE( "%s owner %#x state %u value %u\n", fw_dock_unix_marker,
                        progress.owner, progress.state, progress.value );
    return status;
}

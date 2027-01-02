/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Build the actual 0132-0136 clients against 0017/0020. Only Win32 and the
 * WSD socket are stand-ins. No process launch, file operation, prefix or UI.
 */
#define _POSIX_C_SOURCE 200809L
#include <assert.h>
#include <pthread.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include "finewine-alert.h"

typedef wchar_t WCHAR;
typedef const WCHAR *LPCWSTR;
typedef uint16_t WORD;
typedef uint32_t UINT;
typedef uint64_t UINT64, ULONGLONG, unixlib_handle_t;
typedef intptr_t LPARAM, INT_PTR;
typedef uintptr_t WPARAM;
typedef int BOOL, NTSTATUS, HWND, HICON, HINSTANCE, HMODULE;
typedef struct { UINT flags; } WINDOWPOS;
typedef struct { UINT message; WPARAM wParam; } MSG;
typedef struct { UINT size; HWND hwndOwner; HINSTANCE hInstance; LPCWSTR lpszText, lpszCaption;
                 UINT dwStyle, dwLanguageId; } MSGBOXPARAMSW;
#define CALLBACK
#define CDECL
#define ARRAY_SIZE(a) (sizeof(a) / sizeof(*(a)))
#define C_ASSERT(c) _Static_assert(c, #c)
#define HandleToUlong(h) (h)
#define MAKEINTRESOURCEW(id) ((LPCWSTR)(uintptr_t)(id))
#define MAKEWPARAM(id, code) (id)
#define IDC_STATIC (-1)
enum { FALSE, TRUE, STATUS_NOT_SUPPORTED, STATUS_INVALID_PARAMETER, STATUS_UNSUCCESSFUL };
enum { STATUS_SUCCESS, WSD_MAX_WINDOWS = 16, WSD_MAX_PAYLOAD = 4096 };
enum { IDOK = 1, IDCANCEL, IDYES = 6, IDNO, IDD_YESTOALL = 0x3207, IDC_ABOUT_LICENSE = 97,
       IDC_ABOUT_STATIC_TEXT3, IDS_LICENSE, IDS_LICENSE_CAPTION, IDC_STATIC_TXT1, IDC_STATIC_TXT2,
       ID_DETAILS, IDD_CRASH_DLG, IDD_ENDTASK, ID_DWL_MONO_DIALOG, ID_DWL_GECKO_DIALOG,
       ID_DWL_INSTALL, ID_DWL_PROGRESS, ID_DWL_STATUS };
enum { WM_QUIT, WM_WINDOWPOSCHANGING, WM_INITDIALOG, WM_TIMER, WM_DESTROY, WM_COMMAND,
       SWP_SHOWWINDOW = 8, MB_ICONINFORMATION = 64, MB_OK = 0, LANG_NEUTRAL = 0,
       shell32_hInstance = 9, hInst, SW_HIDE, SW_SHOWNORMAL, WAIT_FAILED = -1 };

/* UTF-16 even when the native libc uses 32-bit wchar_t. */
static int lstrlenW(LPCWSTR s) { int n = 0; while (s[n]) ++n; return n; }
static int copy(WCHAR *dst, LPCWSTR s, int n)
{
    int i = 0;
    while (i + 1 < n && s[i]) { dst[i] = s[i]; ++i; }
    dst[i] = 0;
    return i;
}
#define lstrcpynW copy
#define lstrcpyW(d,s) copy(d,s,lstrlenW(s)+1)
#define lstrcatW(d,s) lstrcpyW((d)+lstrlenW(d),s)
#define wcsnicmp(a,b,n) memcmp(a,b,(n)*sizeof(WCHAR))
#define HeapAlloc(heap, flags, size) malloc(size)
#define HeapFree(heap, flags, p) free(p)
static int format_w(WCHAR *dst, int len, LPCWSTR fmt, LPCWSTR arg)
{
    int pos = 0;
    while (fmt[pos] && fmt[pos] != '%') ++pos;
    assert(fmt[pos] == '%' && fmt[pos + 1] == 's');
    assert(lstrlenW(fmt) - 2 + lstrlenW(arg) < len);
    copy(dst, fmt, pos + 1);
    fmt += pos + 2;
    pos += copy(dst + pos, arg, len - pos);
    return pos + copy(dst + pos, fmt, len - pos);
}
#define swprintf format_w
static const char *build_id(void) { return "v42"; }
#define GetProcAddress(module, name) build_id
#define MultiByteToWideChar(cp, flags, src, n, dst, size) copy(dst, L"v42", size)
static int licenses;
static void MessageBoxIndirectW(const MSGBOXPARAMSW *p)
{
    assert(p->hInstance == shell32_hInstance && p->lpszText == MAKEINTRESOURCEW(IDS_LICENSE));
    assert(p->lpszCaption == MAKEINTRESOURCEW(IDS_LICENSE_CAPTION) && p->dwStyle == (MB_ICONINFORMATION | MB_OK));
    ++licenses;
}

/* Synthetic template resources, including accelerators and a surrogate pair. */
static LPCWSTR yes = L"是(&Y)", g_ProgramName = L"程序.exe";
static LPCWSTR resource(int id)
{
    switch (id)
    {
    case IDYES: return yes;
    case IDD_YESTOALL: return L"全部(&A)";
    case IDNO: return L"いいえ";
    case IDCANCEL: return L"取消";
    case IDOK: return L"決定";
    case IDC_ABOUT_LICENSE: return L"许可(&L)";
    case IDC_ABOUT_STATIC_TEXT3: return L"运行于 %s";
    case IDC_STATIC_TXT1: return L"程序 %s 出错";
    case IDC_STATIC_TXT2: return L"请看 <a href=\"url\">说明</a>";
    case ID_DETAILS: return L"详细";
    case (WORD)IDC_STATIC: return L"未保存的数据可能丢失";
    case ID_DWL_INSTALL: return L"安装";
    case ID_DWL_STATUS: return L"<a href=\"url\">组件</a> 123456789012345678901234567890123456789012345678901234567890123456789";
    default: assert(0); return NULL;
    }
}
static int hidden, enabled = TRUE, foreground, request_quit, repl, timer_ok = TRUE, shown, command, posts;
static HWND CreateDialogParamW(HINSTANCE instance, LPCWSTR name, HWND owner,
                               INT_PTR (*proc)(HWND, UINT, WPARAM, LPARAM), LPARAM arg)
{
    WINDOWPOS pos = {SWP_SHOWWINDOW};
    assert(instance && name && !owner && !hidden++);
    proc(1, WM_WINDOWPOSCHANGING, 0, (LPARAM)&pos);
    assert(!pos.flags && proc(1, WM_INITDIALOG, 0, arg));
    return 1;
}
#define GetDlgItem(hwnd, id) (id)
#define GetWindowTextLengthW(id) lstrlenW(resource(id))
#define GetWindowTextW(hwnd, dst, n) copy(dst, L"見出し", n)
#define GetDlgItemTextW(hwnd, id, dst, n) copy(dst, resource(id), n)
#define DestroyWindow(hwnd) assert(--hidden == 0)
#define GetAncestor(hwnd, kind) ((hwnd) == 17 ? 19 : 0)
#define IsWindowEnabled(hwnd) (enabled)
#define EnableWindow(hwnd, value) (enabled = (value))
#define SetForegroundWindow(hwnd) (foreground = (hwnd))
#define TranslateMessage(msg) ((void)0)
#define DispatchMessageW(msg) ((void)0)
#define PeekMessageW(msg, wnd, a, b, flags) (request_quit && (*(msg) = (MSG){WM_QUIT, 27}, TRUE))
#define PostQuitMessage(code) (repl = (code))
#define SetTimer(hwnd, id, interval, cb) (timer_ok)
#define KillTimer(hwnd, id) ((void)0)
#define ShowWindow(hwnd, how) (shown += (how) == SW_SHOWNORMAL)
#define SendMessageW(hwnd, msg, wp, lp) (command = (wp))
#define PostMessageW(hwnd, msg, wp, lp) (assert((wp) == ID_DWL_INSTALL), ++posts, TRUE)
#define LoadStringW(inst, id, dst, n) copy(dst, L"下载中", n)
#define GetModuleHandleW(name) 1
#define GetEnvironmentVariableW(key, value, n) ((void)(value), 0)
#define NtQueryVirtualMemory(proc, module, cls, handle, len, ret) (*(handle) = 1, 0)
static NTSTATUS call(void *args);
#define __wine_unix_call(handle, op, arg) call(arg)
static UINT wait_result;
#define MsgWaitForMultipleObjectsEx(n, handles, timeout, qs, flags) (wait_result)
#include "dlls/winemac.drv/maclook_alert.h"

static UINT fw_wsd_caps = FW_WSD_CAP_ALERT | FW_WSD_CAP_PROGRESS;
static BOOL wsd_send(UINT type, const void *data, UINT len, const void *extra, UINT size, int fd);
#include "progress.h"
static struct obeliskdrv_alert_submit packet;
static struct macdrv_alert_request *r = &packet.request;
static UINT status, begins, ends, updates;
static int reject, poll_error, drop_connection;
static void event(UINT type, UINT64 token, UINT answer)
{
    struct fw_progress_event e = {token, answer, 0};
    progress_event(type, &e, sizeof(e));
}
static BOOL wsd_send(UINT type, const void *data, UINT len, const void *extra, UINT size, int fd)
{
    UINT64 token = ((const struct fw_progress *)data)->token;
    assert(len == 8 && fd == -1 && token && !hidden);
    if (type == FW_WSD_ALERT_END || type == FW_WSD_PROGRESS_END) { ++ends; return TRUE; }
    if (type == FW_WSD_PROGRESS_UPDATE) { ++updates; return TRUE; }
    if (type == FW_WSD_PROGRESS_BEGIN) event(FW_WSD_PROGRESS_EVENT, token, FW_PROGRESS_SHOWN);
    else
    {
        assert(type == FW_WSD_ALERT_BEGIN && size <= sizeof(*r) + sizeof(packet.strings));
        memcpy(&packet.request, extra, size);
        assert(r->size == size && r->title == sizeof(*r));
        ++begins;
        event(FW_WSD_ALERT_EVENT, token, reject ? FW_ALERT_FAILED : FW_ALERT_SHOWN);
        if (!reject && status >= FW_ALERT_ANSWERED) event(FW_WSD_ALERT_EVENT, token, status);
    }
    return TRUE;
}
static NTSTATUS call(void *ptr)
{
    struct obeliskdrv_progress_params *a = ptr;
    if (a->op == OBELISK_PROGRESS_POLL && drop_connection) progress_disconnect();
    if (a->op == OBELISK_PROGRESS_POLL && poll_error)
    {
        a->status = FW_ALERT_ANSWERED; /* stale answer on a failed call */
        return STATUS_UNSUCCESSFUL;
    }
    if (a->op == OBELISK_PROGRESS_POLL && status == FW_ALERT_FAILED)
        event(FW_WSD_ALERT_EVENT, a->token, FW_ALERT_FAILED);
    return obeliskdrv_progress(ptr);
}
static void field(UINT offset, LPCWSTR expected)
{
    UINT size = (lstrlenW(expected) + 1) * sizeof(WCHAR);
    assert(offset >= sizeof(*r) && !(offset & 1) && offset + size <= r->size);
    assert(!memcmp((char *)&packet.request + offset, expected, size));
}

struct endtask_dlg_data { ULONGLONG alert; };
static struct { LPCWSTR dialog_template; } entry, *addon = &entry;
static HWND install_dialog;
#include "clients.h"

static LPARAM dialog_data;
#define SetWindowLongPtrW(hwnd, index, value) (dialog_data = (value))
#define GetWindowLongPtrW(hwnd, index) dialog_data
static int shutdown_proc(HWND hwnd, UINT msg, WPARAM wparam, LPARAM lparam)
{
    struct endtask_dlg_data *data;
    switch (msg)
    {
#include "shutdown.inc"
    }
    return 0;
}
static int installer_proc(HWND hwnd, UINT msg, WPARAM wParam, LPARAM lParam)
{
    switch (msg)
    {
#include "panel.inc"
    }
    return 0;
}
static int dialogs;
#define DialogBoxParamW(inst, name, owner, proc, arg) (++dialogs, proc(1, WM_INITDIALOG, 0, arg))
static void ask(void)
{
#include "ask.inc"
}

static void shell(void)
{
    const int answers[] = {IDYES, IDD_YESTOALL, IDNO, IDCANCEL};
    WCHAR huge[2100];
    UINT i, before;
    LPCWSTR caption = L"确认", body = L"覆盖 C:\\🍇.txt？";
    for (i = 0; i < ARRAY_SIZE(answers); ++i)
    {
        status = FW_ALERT_ANSWERED + i;
        assert(confirm_alert(17, caption, body, TRUE) == answers[i]);
        assert(r->owner == 19 && enabled && foreground == 19 && r->icon == MACDRV_ALERT_ICON_WARNING);
        assert(r->button_count == 4 && r->cancel_button == 3);
        field(r->title, caption); field(r->text, body); field(r->buttons[i], resource(answers[i]));
    }
    status = FW_ALERT_ANSWERED + 1;
    yes = L"&Sí";
    assert(confirm_alert(0, caption, body, FALSE) == IDNO);
    assert(!r->owner && r->button_count == 2 && r->cancel_button == 1 && !r->buttons[2] && !r->buttons[3]);
    field(r->buttons[0], yes); field(r->buttons[1], resource(IDNO));
    assert(about_alert(17, L"🍷", L"附注", 0) && licenses == 1);
    field(r->title, L"🍷"); field(r->text, L"附注\n\n运行于 v42");
    field(r->buttons[1], resource(IDC_ABOUT_LICENSE));
    assert(crash_alert() == ID_DETAILS && r->icon == MACDRV_ALERT_ICON_STOP);
    field(r->title, L"程序 程序.exe 出错"); field(r->text, L"请看 说明");
    status = FW_ALERT_FAILED;
    assert(confirm_alert(17, caption, body, TRUE) == IDCANCEL);
    assert(about_alert(0, L"X", NULL, 0) && licenses == 1 && crash_alert() == IDCANCEL);
    status = FW_ALERT_SHOWN; poll_error = 1;
    assert(confirm_alert(0, caption, body, FALSE) == IDCANCEL);
    poll_error = 0; request_quit = 1;
    assert(confirm_alert(17, caption, body, TRUE) == IDCANCEL && repl == 27 && enabled);
    request_quit = 0; wait_result = WAIT_FAILED;
    assert(confirm_alert(0, caption, body, FALSE) == IDCANCEL);
    wait_result = 0; reject = 1;
    assert(confirm_alert(0, caption, body, TRUE) == -1);
    reject = 0;
    before = begins;
    memset(huge, 1, sizeof(huge)); huge[ARRAY_SIZE(huge) - 1] = 0;
    assert(!about_alert(0, L"X", NULL, 1) && !about_alert(0, NULL, L"Y", 0));
    assert(confirm_alert(42, caption, body, TRUE) == -1);
    assert(confirm_alert(0, caption, huge, TRUE) == -1);
    yes = huge; assert(confirm_alert(0, caption, body, TRUE) == -1);
    yes = L""; assert(confirm_alert(0, caption, body, TRUE) == -1);
    yes = L"&Sí";
    fw_wsd_caps = FW_WSD_CAP_PROGRESS;
    assert(confirm_alert(0, caption, body, TRUE) == -1 && !about_alert(0, L"X", NULL, 0));
    assert(begins == before && ends == begins);
    fw_wsd_caps |= FW_WSD_CAP_ALERT;
}

static void installer(void)
{
    UINT before = begins;
    addon->dialog_template = MAKEINTRESOURCEW(999);
    ask(); assert(dialogs == 1 && !posts && begins == before); /* unknown: idle Wine dialog */
    addon->dialog_template = MAKEINTRESOURCEW(ID_DWL_GECKO_DIALOG);
    status = FW_ALERT_FAILED; ask();
    status = FW_ALERT_ANSWERED + 1; ask();
    assert(dialogs == 1 && !posts && !panel && r->cancel_button == 1);
    field(r->text, L"组件 123456789012345678901234567890123456789012345678901234567890123456789");
    status = FW_ALERT_ANSWERED; timer_ok = FALSE; ask();
    assert(!panel && !posts);
    timer_ok = TRUE;
    addon->dialog_template = MAKEINTRESOURCEW(ID_DWL_MONO_DIALOG);
    ask(); assert(panel && posts == 1);
    update_panel(NULL, 1, 2, TRUE); assert(updates == 1);
    event(FW_WSD_PROGRESS_EVENT, panel, FW_PROGRESS_CANCELLED);
    installer_proc(1, WM_TIMER, 1, 0); assert(command == IDCANCEL);
    installer_proc(1, WM_DESTROY, 0, 0); assert(!panel);
    ask(); assert(panel && posts == 2);
    event(FW_WSD_PROGRESS_EVENT, panel, FW_PROGRESS_FAILED);
    installer_proc(1, WM_TIMER, 1, 0); assert(!panel && shown == 1);
}

#define MsgWaitForMultipleObjects(n, handles, all, timeout, mask) (observed = (timeout), wait_result)
static void shutdown_wait(struct endtask_dlg_data dlg_data, UINT expected, UINT answer)
{
    enum { MESSAGE_TIMEOUT = 5000 };
    const UINT current_time = MESSAGE_TIMEOUT, start_time = 0, INFINITE = UINT32_MAX;
    struct { BOOL timed_out; } state = {0}, *cb_data = &state;
    UINT ret, observed, result = 1;
#include "wait.inc"
cleanup:
    assert(observed == expected && result == answer && state.timed_out == !answer);
}

static void shutdown_cases(void)
{
    struct endtask_dlg_data data = {0};
    UINT before;
    shutdown_wait(data, 0, 1);
    status = FW_ALERT_SHOWN; command = 0;
    shutdown_proc(1, WM_INITDIALOG, 0, (LPARAM)&data);
    assert(data.alert && !r->cancel_button);
    shutdown_wait(data, UINT32_MAX, 1);
    wait_result = WAIT_FAILED; shutdown_wait(data, UINT32_MAX, 0); wait_result = 0;
    field(r->title, L"見出し"); field(r->text, resource((WORD)IDC_STATIC)); field(r->buttons[0], resource(IDCANCEL));
    shutdown_proc(1, WM_TIMER, 1, 0); assert(data.alert && !command);
    event(FW_WSD_ALERT_EVENT, data.alert, FW_ALERT_ANSWERED + 1);
    shutdown_proc(1, WM_TIMER, 2, 0); assert(data.alert && !command);
    shutdown_proc(1, WM_TIMER, 1, 0); assert(!data.alert && command == IDOK);
    command = 0; before = ends;
    shutdown_proc(1, WM_INITDIALOG, 0, (LPARAM)&data);
    shutdown_proc(1, WM_DESTROY, 0, 0); assert(!data.alert && !command && ends == before + 1);
    timer_ok = FALSE;
    shutdown_proc(1, WM_INITDIALOG, 0, (LPARAM)&data); assert(!data.alert && shown == 2);
    timer_ok = TRUE;
    shutdown_proc(1, WM_INITDIALOG, 0, (LPARAM)&data); assert(data.alert);
    progress_disconnect();
    shutdown_proc(1, WM_TIMER, 1, 0); assert(!data.alert && command == IDCANCEL);
}

int main(int argc, char **argv)
{
    /* Disconnect is final for this process. Drop it after SHOWN, before a
     * choice. The clients must not relaunch a prompt or infer button zero. */
    if (argc == 2)
    {
        status = FW_ALERT_SHOWN;
        drop_connection = TRUE;
        if (!strcmp(argv[1], "shell"))
            assert(confirm_alert(17, L"X", L"Y", TRUE) == IDCANCEL && enabled);
        else
        {
            assert(!strcmp(argv[1], "addon"));
            addon->dialog_template = MAKEINTRESOURCEW(ID_DWL_MONO_DIALOG);
            ask();
            assert(!posts && !dialogs && !panel);
        }
        assert(begins == 1 && progress_disconnected);
        return 0;
    }
    shell();
    installer();
    shutdown_cases();
    return 0;
}

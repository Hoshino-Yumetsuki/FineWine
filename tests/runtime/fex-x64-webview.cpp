/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Offline AMD64 WebView2 liveness probe. Use a fresh, network-isolated C:\OfflineWV
 * containing this exe, Microsoft's x64 WebView2Loader.dll and Runtime\ (fixed version).
 * Build and run instructions: scripts/fex-x64/README.md (offline WebView2 probe).
 * Usage: fex-x64-webview.exe plain|canvas|chart|list rounds seconds-after-first-beat
 *        fex-x64-webview.exe soak 1 seconds-after-first-beat (2-90 or 300-900)
 */
#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>
#include <objidl.h>
#include <oaidl.h>
#include <cstdio>
#include <cwchar>
#include <cstdlib>
#include <cstdarg>
#include <vector>

#if defined(__MINGW32__) && defined(__clang__)
// Keep the SDK's own UUIDs rather than MinGW's empty MIDL_INTERFACE macro.
#undef __uuidof
#undef MIDL_INTERFACE
#define MIDL_INTERFACE(iid) struct __declspec(uuid(iid))
#endif
#include <WebView2.h>

#if !(defined(__x86_64__) || defined(_M_X64)) || defined(__arm64ec__) || defined(_M_ARM64EC)
#error Build this probe for AMD64
#endif
static constexpr wchar_t runtime[] = LR"(C:\OfflineWV\Runtime)";
static constexpr wchar_t profile[] = LR"(C:\OfflineWV\Profile)";
static constexpr wchar_t loader[] = LR"(C:\OfflineWV\WebView2Loader.dll)";
static constexpr wchar_t page[] = LR"HTML(<!doctype html><meta charset=utf-8>
<meta http-equiv="Content-Security-Policy" content="default-src 'none';script-src 'unsafe-inline';style-src 'unsafe-inline';connect-src 'none';base-uri 'none';form-action 'none'">
<style>body{background:#142137;color:#efefef;font:20px monospace;padding:20px}canvas{display:block}</style>
<div id=label>Local heartbeat</div><div id=rows></div><canvas width=400 height=120></canvas>
<script>
const round=%u, mode=%u, label=document.getElementById('label');
const ctx=(mode===1||mode===2||mode===4)?document.querySelector('canvas').getContext('2d'):null;
let n=0, frames=0;
function chart(){
  ctx.fillStyle='#1b395c';ctx.fillRect(0,0,400,120);
  ctx.strokeStyle='#5ad2ad';ctx.beginPath();
  for(let i=0;i<400;i++){
    const t=(i+frames)*0.03;
    const y=60+30*Math.sin(t)+12*Math.cos(t*3)+5*Math.sin(t*7);
    ctx.lineTo(i,y);
  }
  ctx.stroke();ctx.fillStyle='#ffffff';ctx.fillText('Frame '+(++frames),10,15);
}
function beat(){
  label.textContent='Offline / '+round+' / '+(++n);
  if(mode===1){ctx.fillStyle='#1b395c';ctx.fillRect(0,0,400,120);
    ctx.fillStyle='#5ad2ad';ctx.fillRect((n*13)%%360,38,40,40);}
  window.chrome.webview.postMessage(round+':'+n+':'+frames);
}
if(mode===2){chart();setInterval(chart,33);}
if(mode===3){
  const rows=document.getElementById('rows');
  const items=Array.from({length:512},(_,id)=>({id,value:id/10}));
  function refresh(){
    const t=++frames/15;
    const values=items.map(p=>({id:p.id,v:Math.sin(t+p.value)+Math.cos(p.value*t)}));
    values.sort((a,b)=>b.v-a.v);
    rows.replaceChildren(...values.slice(0,5).map(p=>{
      const row=document.createElement('div');
      row.textContent='Item '+p.id+' / '+p.v.toFixed(3);return row;
    }));
  }
  refresh();setInterval(refresh,50);
}
if(mode===4){
  // One document, no timers or reloads. A beat follows real animation work;
  // the WSD log, not requestAnimationFrame, is evidence of presentation.
  const send=message=>window.chrome.webview.postMessage(message);
  window.addEventListener('error',()=>send('soak:script-error'));
  window.addEventListener('unhandledrejection',()=>send('soak:script-error'));
  const valid=typeof WebAssembly==='object' && typeof WebAssembly.validate==='function' &&
      WebAssembly.validate(new Uint8Array([0,97,115,109,1,0,0,0]));
  send(valid?'soak:wasm=1':'soak:wasm=0');
  if(!ctx) send('soak:canvas-error');
  if(valid && ctx){
    ctx.canvas.addEventListener('contextlost',()=>send('soak:canvas-error'));
    const rows=document.getElementById('rows');
    let nextBeat=0;
    function level(i,t){
      return 60+32*Math.sin(i*0.2+t)+18*Math.cos(i*0.4-t*1.5);
    }
    function draw(now){
      ctx.fillStyle='#1b395c';ctx.fillRect(0,0,400,120);
      ctx.fillStyle='#5ad2ad';
      let peak=0;
      for(let i=0;i<50;i++){
        const h=level(i,now/500);
        ctx.fillRect(8*i,120-h,6,h);
        peak=Math.max(peak,h);
      }
      rows.textContent='Frame '+(++frames)+' / peak '+peak.toFixed(2);
      if(now>=nextBeat){beat();nextBeat=now+250;}
      requestAnimationFrame(draw);
    }
    requestAnimationFrame(draw);
  }
}else{beat();setInterval(beat,250);}
</script>)HTML";

static constexpr unsigned soak_mode = 4;
static bool soak_wasm;
static HWND window;
static ICoreWebView2Controller *controller;
static ICoreWebView2 *view;
static ICoreWebView2Environment8 *env8;
static EventRegistrationToken browser_token{}, process_list_token{};
static bool browser_subscribed, process_list_subscribed;
static ULONGLONG started, round_start, first_beat, last_beat;
static unsigned round_id, round_beats, total_beats, completed, failures;
static unsigned mode, frames, renderers, renderer_exits, renderer_open_failed, renderer_read_failed;
static bool renderer_av_page, renderer_av_shutdown;
static bool loaded, failed, closing, browser_exited;

static void note(const char *fmt, ...)
{
    char text[340];
    va_list args;
    va_start(args, fmt);
    vsnprintf(text, sizeof(text), fmt, args);
    va_end(args);
    printf("wv +%llums %s\n", GetTickCount64() - started, text);
    fflush(stdout);
}

static bool check(const char *what, HRESULT hr)
{
    note("%s hr=0x%08lx", what, (DWORD)hr);
    if (FAILED(hr)) failed = true;
    return SUCCEEDED(hr);
}

// One static callback per interface; the host owns the initial reference until exit.
template<class I, class A, class B> static I *handler(HRESULT (*fn)(A, B))
{
    struct Callback final : I {
        LONG refs = 1;
        HRESULT (*invoke)(A, B);
        explicit Callback(decltype(invoke) f) : invoke(f) {}
        HRESULT STDMETHODCALLTYPE QueryInterface(REFIID id, void **out) override {
            if (!out) return E_POINTER;
            *out = nullptr;
            if (id != IID_IUnknown && id != __uuidof(I)) return E_NOINTERFACE;
            *out = static_cast<I *>(this);
            AddRef();
            return S_OK;
        }
        ULONG STDMETHODCALLTYPE AddRef() override { return InterlockedIncrement(&refs); }
        ULONG STDMETHODCALLTYPE Release() override { return InterlockedDecrement(&refs); }
        HRESULT STDMETHODCALLTYPE Invoke(A a, B b) override { return invoke(a, b); }
    };
    static Callback cb(fn);
    return &cb;
}

struct Process { DWORD pid; COREWEBVIEW2_PROCESS_KIND kind; HANDLE handle; };
static std::vector<Process> processes;

// Flags, not counts: ProcessFailed and the process handle can report the same AV.
static void renderer_fault()
{
    if (closing) renderer_av_shutdown = true;
    else renderer_av_page = true;
    failed = true;
}

// Only observe processes reported by this private WebView2 environment.
static HRESULT process_list(ICoreWebView2Environment *, IUnknown *)
{
    ICoreWebView2ProcessInfoCollection *list = nullptr;
    if (!env8 || FAILED(env8->GetProcessInfos(&list)) || !list) return S_OK;
    UINT32 count = 0;
    list->get_Count(&count);
    for (UINT32 i = 0; i < count; ++i)
    {
        ICoreWebView2ProcessInfo *info = nullptr;
        if (FAILED(list->GetValueAtIndex(i, &info)) || !info) continue;
        INT32 pid = 0;
        COREWEBVIEW2_PROCESS_KIND kind{};
        bool valid = SUCCEEDED(info->get_ProcessId(&pid)) && SUCCEEDED(info->get_Kind(&kind));
        info->Release();
        if (!valid || pid <= 0) continue;
        bool known = false;
        for (auto &p : processes) if (p.pid == (DWORD)pid) known = true;
        if (known) continue;
        HANDLE h = OpenProcess(SYNCHRONIZE | PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
        DWORD error = h ? ERROR_SUCCESS : GetLastError();
        note("process kind=%d pid=%d watch=%d", (int)kind, pid, !!h);
        if (kind == COREWEBVIEW2_PROCESS_KIND_RENDERER)
        {
            ++renderers;
            if (mode == soak_mode && (renderers != 1 || !h))
            {
                note("soak renderer-unverified count=%u watch=%d", renderers, !!h);
                failed = true;
            }
            if (!h)
            {
                ++renderer_open_failed;
                note("renderer evidence=insufficient pid=%d OpenProcess error=%lu closing=%d", pid, error, closing);
            }
        }
        processes.push_back({(DWORD)pid, kind, h});
    }
    list->Release();
    return S_OK;
}

// Return only renderers still observable, never a PID whose handle could not be opened.
static unsigned exits()
{
    unsigned pending = 0;
    for (auto &p : processes)
    {
        if (!p.handle) continue;
        bool renderer = p.kind == COREWEBVIEW2_PROCESS_KIND_RENDERER;
        DWORD wait = WaitForSingleObject(p.handle, 0), code;
        if (wait == WAIT_TIMEOUT)
        {
            if (renderer) ++pending;
            continue;
        }
        if (wait != WAIT_OBJECT_0 || !GetExitCodeProcess(p.handle, &code))
        {
            if (renderer) ++renderer_read_failed;
            note("process evidence=insufficient kind=%d pid=%lu %s error=%lu closing=%d", (int)p.kind, p.pid,
                 wait == WAIT_OBJECT_0 ? "GetExitCodeProcess" : "WaitForSingleObject", GetLastError(), closing);
        }
        else
        {
            note("exit kind=%d pid=%lu available=1 code=0x%08lx closing=%d", (int)p.kind, p.pid, code, closing);
            if (renderer) ++renderer_exits;
            if (renderer && code == EXCEPTION_ACCESS_VIOLATION) renderer_fault();
            if (code && (renderer || p.kind == COREWEBVIEW2_PROCESS_KIND_BROWSER)) failed = true;
            // No navigation in soak: even a clean early renderer exit ends this run.
            if (mode == soak_mode && renderer && !closing) failed = true;
        }
        CloseHandle(p.handle);
        p.handle = nullptr;
    }
    return pending;
}

static HRESULT process_failed(ICoreWebView2 *, ICoreWebView2ProcessFailedEventArgs *args)
{
    COREWEBVIEW2_PROCESS_FAILED_KIND kind{};
    COREWEBVIEW2_PROCESS_FAILED_REASON reason{};
    int code = 0;
    bool have_kind = SUCCEEDED(args->get_ProcessFailedKind(&kind));
    bool have_reason = false, have_code = false;
    ICoreWebView2ProcessFailedEventArgs2 *details = nullptr;
    if (SUCCEEDED(args->QueryInterface(IID_PPV_ARGS(&details))))
    {
        have_reason = SUCCEEDED(details->get_Reason(&reason));
        have_code = SUCCEEDED(details->get_ExitCode(&code));
        details->Release();
    }
    note("ProcessFailed kind=%d reason=%d available=%d code=0x%08lx round=%u beats=%u closing=%d",
         have_kind ? (int)kind : -1, have_reason ? (int)reason : -1, have_code, (DWORD)code, round_id, round_beats, closing);
    if (have_kind && have_code && (DWORD)code == EXCEPTION_ACCESS_VIOLATION &&
        (kind == COREWEBVIEW2_PROCESS_FAILED_KIND_RENDER_PROCESS_EXITED ||
         kind == COREWEBVIEW2_PROCESS_FAILED_KIND_FRAME_RENDER_PROCESS_EXITED)) renderer_fault();
    ++failures;
    failed = true;
    return S_OK;
}

static HRESULT browser_exit(ICoreWebView2Environment *, ICoreWebView2BrowserProcessExitedEventArgs *args)
{
    COREWEBVIEW2_BROWSER_PROCESS_EXIT_KIND kind{};
    UINT32 pid = 0;
    args->get_BrowserProcessId(&pid);
    bool valid = SUCCEEDED(args->get_BrowserProcessExitKind(&kind));
    note("BrowserProcessExited pid=%u kind=%d closing=%d", pid, valid ? (int)kind : -1, closing);
    browser_exited = true;
    if (!closing || !valid || kind != COREWEBVIEW2_BROWSER_PROCESS_EXIT_KIND_NORMAL) failed = true;
    return S_OK;
}

static HRESULT heartbeat(ICoreWebView2 *, ICoreWebView2WebMessageReceivedEventArgs *args)
{
    LPWSTR message = nullptr;
    if (FAILED(args->TryGetWebMessageAsString(&message)) || !message) return S_OK;
    unsigned page_id, seq, count;
    bool beat = swscanf(message, L"%u:%u:%u", &page_id, &seq, &count) == 3 && page_id == round_id && seq > round_beats;
    if (mode == soak_mode && !wcscmp(message, L"soak:wasm=1") && !soak_wasm)
    {
        soak_wasm = true;
        note("soak wasm-validate=1");
    }
    else if (mode == soak_mode && !closing && (!beat || !soak_wasm || seq != round_beats + 1 || count <= frames))
    {
        if (!wcscmp(message, L"soak:wasm=0")) note("soak wasm-validate=0");
        else if (!wcscmp(message, L"soak:canvas-error")) note("soak canvas-error");
        else if (!wcscmp(message, L"soak:script-error")) note("soak script-error");
        else note("soak invalid-progress beats=%u frames=%u", round_beats, frames);
        failed = true;
    }
    else if (beat && !closing)
    {
        last_beat = GetTickCount64();
        if (!round_beats) first_beat = last_beat;
        round_beats = seq;
        frames = count;
        ++total_beats;
        note("heartbeat round=%u seq=%u frames=%u", round_id, seq, frames);
    }
    CoTaskMemFree(message);
    return S_OK;
}

static HRESULT navigated(ICoreWebView2 *, ICoreWebView2NavigationCompletedEventArgs *args)
{
    BOOL success = FALSE;
    COREWEBVIEW2_WEB_ERROR_STATUS error{};
    args->get_IsSuccess(&success);
    args->get_WebErrorStatus(&error);
    note("NavigationCompleted round=%u success=%d status=%d", round_id, success, (int)error);
    if (mode == soak_mode && loaded && !closing) { note("soak unexpected-navigation"); failed = true; }
    loaded = success;
    if (!success && !closing) failed = true;
    return S_OK;
}

static void navigate()
{
    wchar_t html[ARRAYSIZE(page) + 32];
    ++round_id;
    loaded = false;
    round_beats = frames = 0;
    round_start = GetTickCount64();
    note("begin round=%u", round_id);
    if (swprintf(html, ARRAYSIZE(html), page, round_id, mode) < 0) { failed = true; return; }
    check("NavigateToString", view->NavigateToString(html));
}

static HRESULT have_controller(HRESULT hr, ICoreWebView2Controller *result)
{
    if (!check("controller-ready", hr) || !result || closing) { failed = true; return S_OK; }
    controller = result;
    controller->AddRef();
    RECT r{};
    GetClientRect(window, &r);
    if (!check("get_CoreWebView2", controller->get_CoreWebView2(&view)) || !view) { failed = true; return S_OK; }
    EventRegistrationToken token{};
    if (check("subscribe-process", view->add_ProcessFailed(handler<ICoreWebView2ProcessFailedEventHandler>(process_failed), &token)) &&
        check("subscribe-message", view->add_WebMessageReceived(handler<ICoreWebView2WebMessageReceivedEventHandler>(heartbeat), &token)) &&
        check("subscribe-navigation", view->add_NavigationCompleted(handler<ICoreWebView2NavigationCompletedEventHandler>(navigated), &token)) &&
        check("bounds", controller->put_Bounds(r)) && check("visible", controller->put_IsVisible(TRUE)))
    {
        process_list(nullptr, nullptr);
        navigate();
    }
    return S_OK;
}

static HRESULT have_environment(HRESULT hr, ICoreWebView2Environment *env)
{
    if (!check("environment-ready", hr) || !env || closing) { failed = true; return S_OK; }
    LPWSTR version = nullptr;
    if (SUCCEEDED(env->get_BrowserVersionString(&version)) && version)
    {
        unsigned a, b, c, d;
        if (swscanf(version, L"%u.%u.%u.%u", &a, &b, &c, &d) == 4) note("runtime=%u.%u.%u.%u", a, b, c, d);
        CoTaskMemFree(version);
    }
    if (SUCCEEDED(env->QueryInterface(IID_PPV_ARGS(&env8))))
    {
        browser_subscribed = check("subscribe-browser-exit", env8->add_BrowserProcessExited(
            handler<ICoreWebView2BrowserProcessExitedEventHandler>(browser_exit), &browser_token));
        process_list_subscribed = check("subscribe-process-list", env8->add_ProcessInfosChanged(
            handler<ICoreWebView2ProcessInfosChangedEventHandler>(process_list), &process_list_token));
    }
    else note("process-list-unavailable");
    check("CreateController", env->CreateCoreWebView2Controller(window,
        handler<ICoreWebView2CreateCoreWebView2ControllerCompletedHandler>(have_controller)));
    return S_OK;
}

static LRESULT CALLBACK proc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp)
{
    if (msg == WM_CLOSE) { failed = true; return 0; }
    if (msg == WM_SIZE && controller && !closing)
    {
        RECT r{};
        GetClientRect(hwnd, &r);
        controller->put_Bounds(r);
    }
    return DefWindowProcW(hwnd, msg, wp, lp);
}

static unsigned pump(DWORD wait_ms = 25)
{
    MsgWaitForMultipleObjectsEx(0, nullptr, wait_ms, QS_ALLINPUT, MWMO_INPUTAVAILABLE);
    MSG msg;
    for (int i = 0; i < 64 && PeekMessageW(&msg, nullptr, 0, 0, PM_REMOVE); ++i)
    {
        if (msg.message == WM_QUIT) { failed = true; break; }
        TranslateMessage(&msg);
        DispatchMessageW(&msg);
    }
    return exits();
}

int wmain(int argc, wchar_t **argv)
{
    if (argc > 1 && !wcscmp(argv[1], L"canvas")) mode = 1;
    if (argc > 1 && !wcscmp(argv[1], L"chart")) mode = 2;
    if (argc > 1 && !wcscmp(argv[1], L"list")) mode = 3;
    if (argc > 1 && !wcscmp(argv[1], L"soak")) mode = soak_mode;
    if (mode == soak_mode && ((argc > 2 && wcscmp(argv[2], L"1")) ||
        (argc > 3 && (wcslen(argv[3]) > 3 || argv[3][wcsspn(argv[3], L"0123456789")])))) return 2;
    unsigned rounds = argc > 2 ? _wtoi(argv[2]) : (mode == soak_mode ? 1 : 3), seconds = argc > 3 ? _wtoi(argv[3]) : 5;
    bool long_soak = mode == soak_mode && seconds >= 300 && seconds <= 900;
    if (argc > 4 || (argc > 1 && !mode && wcscmp(argv[1], L"plain")) || !rounds || rounds > 30 ||
        seconds < 2 || (seconds > 90 && !long_soak)) return 2;
    started = GetTickCount64();
    static const char *const modes[] = {"plain", "canvas", "chart", "list", "soak"};
    note("begin mode=%s rounds=%u seconds=%u host=%lu", modes[mode], rounds, seconds, GetCurrentProcessId());
    if (!CreateDirectoryW(profile, nullptr)) { note("fresh profile required error=%lu", GetLastError()); return 2; }
    if (!SetEnvironmentVariableW(L"WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS",
            L"--disable-background-networking --disable-component-update --disable-sync --no-first-run")) return 2;
    if (!check("STA", CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED))) return 2;
    WNDCLASSW cls{};
    cls.hInstance = GetModuleHandleW(nullptr);
    cls.lpszClassName = L"FineWineOfflineWebView";
    cls.lpfnWndProc = proc;
    cls.hCursor = LoadCursorW(nullptr, MAKEINTRESOURCEW(32512));
    if (!RegisterClassW(&cls)) return 2;
    window = CreateWindowExW(0, cls.lpszClassName, L"Offline WebView probe", WS_CAPTION | WS_SYSMENU,
                             48, 48, 512, 272, nullptr, nullptr, cls.hInstance, nullptr);
    if (!window) { note("window error=%lu", GetLastError()); return 2; }
    ShowWindow(window, SW_SHOWNOACTIVATE);
    HMODULE lib = LoadLibraryW(loader);
    if (!lib) { note("loader error=%lu", GetLastError()); return 2; }
    auto create = reinterpret_cast<decltype(&CreateCoreWebView2EnvironmentWithOptions)>(
        GetProcAddress(lib, "CreateCoreWebView2EnvironmentWithOptions"));
    if (!create) { note("loader entry error=%lu", GetLastError()); return 2; }
    check("CreateEnvironment", create(runtime, profile, nullptr,
        handler<ICoreWebView2CreateCoreWebView2EnvironmentCompletedHandler>(have_environment)));
    ULONGLONG tick = 0;
    while (!failed && completed < rounds)
    {
        pump();
        ULONGLONG now = GetTickCount64();
        if (now >= tick)
        {
            note("host round=%u loaded=%d beats=%u completed=%u", round_id, loaded, round_beats, completed);
            if (controller) process_list(nullptr, nullptr);
            tick = now + 2000;
        }
        if (!round_id && now - started > 55000) { note("startup-timeout"); failed = true; }
        if (!round_id || failed) continue;
        if (now - round_start > 15000 && !round_beats) { note("no-heartbeat"); failed = true; }
        else if (round_beats && now - last_beat > 5000) { note("heartbeat-stalled"); failed = true; }
        else if (round_beats >= 2 && loaded && (mode == soak_mode ? last_beat : now) - first_beat >= seconds * 1000 &&
                 (mode < 2 || frames >= 2))
        {
            ++completed;
            if (completed < rounds) navigate();
        }
        else if (now - round_start > seconds * 1000 + 15000) { note("round-timeout"); failed = true; }
    }
    if (failed) for (ULONGLONG end = GetTickCount64() + 1500; GetTickCount64() < end;) pump();
    // Sample the last page before Close can synchronously deliver failure events.
    if (controller) process_list(nullptr, nullptr);
    exits();
    if (mode == soak_mode)
    {
        note("soak elapsed_ms=%llu frames=%u renderers=%u wasm=%d", round_beats ? last_beat - first_beat : 0,
             frames, renderers, soak_wasm);
        if (!soak_wasm || renderers != 1 || renderer_exits || renderer_read_failed) failed = true;
    }
    bool live = completed == rounds && !failed;
    note("page-loop completed=%u/%u heartbeats=%u result=%s", completed, rounds, total_beats, live ? "PASS" : "FAIL");
    closing = true;
    const ULONGLONG deadline = GetTickCount64() + 18000;
    if (controller) check("Close", controller->Close());
    if (view) { view->Release(); view = nullptr; }
    if (controller) { controller->Release(); controller = nullptr; }
    // The browser callback and renderer handles may complete in either order.
    // Keep both subscriptions alive, even on failure, under one shutdown deadline.
    unsigned pending = exits();
    while ((browser_subscribed && !browser_exited) || pending)
    {
        ULONGLONG now = GetTickCount64();
        if (now >= deadline) break;
        pending = pump(deadline - now < 25 ? (DWORD)(deadline - now) : 25);
    }
    if (!browser_exited || pending)
        note("shutdown incomplete browser-exit-event=%d pending-renderers=%u", browser_exited, pending);
    if (process_list_subscribed)
        check("unsubscribe-process-list", env8->remove_ProcessInfosChanged(process_list_token));
    if (browser_subscribed)
        check("unsubscribe-browser-exit", env8->remove_BrowserProcessExited(browser_token));
    for (auto &p : processes) if (p.handle) CloseHandle(p.handle);
    if (env8) { env8->Release(); env8 = nullptr; }
    DestroyWindow(window);
    CoUninitialize();
    note("renderer-exits=%u/%u browser-exit-event=%d", renderer_exits, renderers, browser_exited);
    bool evidence = renderers && !renderer_open_failed && !renderer_read_failed && renderer_exits == renderers;
    note("renderer evidence=%s open-failed=%u read-failed=%u pending=%u renderer_AV_page=%d renderer_AV_shutdown=%d",
         evidence ? "complete" : "insufficient", renderer_open_failed, renderer_read_failed, pending,
         renderer_av_page, renderer_av_shutdown);
    unsigned renderer_av = renderer_av_page || renderer_av_shutdown;
    bool ok = live && !failed && !renderer_av && browser_exited && evidence;
    note("summary completed=%u/%u heartbeats=%u ProcessFailed=%u renderer_AV=%u browser_exit=%d result=%s",
         completed, rounds, total_beats, failures, renderer_av, browser_exited, ok ? "PASS" : "FAIL");
    return ok ? 0 : 1;
}

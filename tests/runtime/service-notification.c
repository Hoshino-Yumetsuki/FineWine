/* Run only in a disposable FineWine prefix. Configure and inspect tracing externally. */
#define WIN32_LEAN_AND_MEAN
#define WIN32_NO_STATUS
#include <windows.h>
#include <winternl.h>
#undef WIN32_NO_STATUS
#include <ntstatus.h>
#include <stddef.h>
#include <stdio.h>
#include <string.h>

/* Not all SDKs expose the two 32-bit hard-error enums. */
typedef NTSTATUS (WINAPI *raise_fn)(NTSTATUS, ULONG, ULONG, void **, ULONG, ULONG *);
static union { FARPROC proc; raise_fn call; } hard_error;
static unsigned int calls, failures;

static void check_count(const char *name, NTSTATUS status, ULONG count, ULONG mask, void **params)
{
    const ULONG option_ok = 1, sentinel = 0x5a1ecafe;
    ULONG response = sentinel;
    NTSTATUS ret;

    fprintf(stderr, "%02u %s\n", ++calls, name);
    fflush(stderr);
    ret = hard_error.call(status, count, mask, params, option_ok, &response);
    if (ret != STATUS_NOT_IMPLEMENTED || response != sentinel)
    {
        fprintf(stderr, "FAIL %s: status=%08lx response=%08lx\n", name,
                (unsigned long)ret, (unsigned long)response);
        ++failures;
    }
}

static void check(const char *name, NTSTATUS status, ULONG mask, void **params)
{
    check_count(name, status, 4, mask, params);
}

/* End the counted UTF-16 data exactly at the first inaccessible byte. */
static UNICODE_STRING before_guard(BYTE *guard, const WCHAR *src, USHORT bytes)
{
    UNICODE_STRING str = {bytes, bytes, (WCHAR *)(guard - bytes)};
    memcpy(str.Buffer, src, bytes);
    return str;
}

#define MESSAGE(s) before_guard(guard, (s), sizeof(s) - sizeof(WCHAR))
#define CAPTION L"FW_PRIVATE_CAPTION_SENTINEL"

int main(void)
{
    static const WCHAR english[] = L"Service unavailable. Error code: 12-345678-910. Please retry.";
    static const WCHAR chinese[] = L"服务暂不可用。错误代码：12-345678-910。请稍后重试。";
    static WCHAR oversized[32767];
    const NTSTATUS service = STATUS_SERVICE_NOTIFICATION; /* 0x40000018 */
    WCHAR title[sizeof(CAPTION) / sizeof(WCHAR) - 1];
    UNICODE_STRING caption = {sizeof(title), sizeof(title), title};
    UNICODE_STRING text, valid;
    void *params[5] = {&text, &caption, (void *)(ULONG_PTR)(MB_OK | MB_ICONERROR),
                       (void *)(ULONG_PTR)INFINITE, NULL};
    HMODULE ntdll = GetModuleHandleW(L"ntdll.dll");
    SYSTEM_INFO info;
    BYTE *pages, *guard;
    DWORD span, old;
    size_t i;

    if (!ntdll || !GetProcAddress(ntdll, "__finewine_get_version") ||
        !(hard_error.proc = GetProcAddress(ntdll, "NtRaiseHardError")))
    {
        fprintf(stderr, "Requires FineWine and NtRaiseHardError\n");
        return 2;
    }

    GetSystemInfo(&info);
    /* Keep the guard separate even with 4 KiB guest pages on a 16 KiB host. */
    span = info.dwAllocationGranularity;
    pages = VirtualAlloc(NULL, 2 * span, MEM_RESERVE | MEM_COMMIT, PAGE_READWRITE);
    if (!pages || !VirtualProtect(pages + span, span, PAGE_NOACCESS, &old))
    {
        fprintf(stderr, "Cannot set up test pages: %lu\n", (unsigned long)GetLastError());
        if (pages) VirtualFree(pages, 0, MEM_RELEASE);
        return 2;
    }
    guard = pages + span;

    memcpy(title, CAPTION, sizeof(title)); /* no NUL */
    text = MESSAGE(english);
    check("english", service, 3, params);
    params[1] = guard; /* Even the caption header is off limits. */
    check("unreadable-caption", service, 3, params);
    params[1] = &caption;
    text.MaximumLength = (USHORT)(text.Length + sizeof(WCHAR)); /* spare capacity is inaccessible */
    check("spare-capacity", service, 3, params);
    text = MESSAGE(chinese);
    check("chinese", 0x50000018, 3, params);

    /* Keep the message intact while placing the vector or header against the guard. */
    text = before_guard(guard - sizeof(params), english, sizeof(english) - sizeof(WCHAR));
    check("wrong-status", 0x40000019, 3, params);
    check("wrong-mask", service, 1, params);
    check("null-array", service, 3, NULL);
    check("unreadable-array", service, 3, (void **)guard);
    memcpy(guard - 3 * sizeof(*params), params, 3 * sizeof(*params));
    check("partial-array", service, 3, (void **)(guard - 3 * sizeof(*params)));
    params[0] = NULL;
    params[1] = &text; /* A valid second slot is not a fallback. */
    check("null-header", service, 3, params);
    params[1] = &caption;
    params[0] = guard;
    check("unreadable-header", service, 3, params);
    params[0] = guard - offsetof(UNICODE_STRING, Buffer);
    memcpy(params[0], &text, offsetof(UNICODE_STRING, Buffer));
    check("partial-header", service, 3, params);
    params[0] = guard - sizeof(text);
    memcpy(params[0], &text, sizeof(text));
    check("bounded-header", service, 3, params);
    params[0] = &text;
    text = valid = MESSAGE(english);
    text.Buffer = NULL;
    check("null-text", service, 3, params);
    text.Buffer = (WCHAR *)guard;
    check("unreadable-text", service, 3, params);
    text = valid;
    text.Length = text.MaximumLength = (USHORT)(valid.Length + sizeof(WCHAR));
    check("unreadable-tail", service, 3, params);
    text = valid;
    --text.Length;
    check("odd-length", service, 3, params);
    text = valid;
    text.MaximumLength = (USHORT)(valid.Length - sizeof(WCHAR));
    check("length-over-max", service, 3, params);

    /* A valid code near the start detects accidental parsing of a truncated prefix. */
    for (i = 0; i < sizeof(oversized) / sizeof(WCHAR); ++i) oversized[i] = L'x';
    memcpy(oversized, english, sizeof(english) - sizeof(WCHAR));
    text.Buffer = oversized;
    text.Length = text.MaximumLength = sizeof(oversized);
    check("long-text", service, 3, params);
    text = MESSAGE(L"Service unavailable. Please try again later.");
    check("no-code", service, 3, params);
    text = MESSAGE(L"Error code: 12-345678-910. Error code: 98-765432-109.");
    check("ambiguous", service, 3, params);

    text = MESSAGE(english);
    text.MaximumLength = 0;
    check("no-capacity", service, 3, params);
    text = MESSAGE(L"OK");
    ++text.MaximumLength;
    check("odd-capacity", service, 3, params);
    text.Length = text.MaximumLength = 0;
    text.Buffer = NULL;
    check("empty-header", service, 3, params);
    text = MESSAGE(english);
    check_count("short-count", service, 3, 3, params);
    check_count("long-count", service, 5, 3, params);
    text = MESSAGE(L"Error code: 712-345678-910.");
    check("digit-prefix", service, 3, params);
    text = MESSAGE(L"Error code: 12-345678-9107.");
    check("digit-suffix", service, 3, params);
    /* The code is in the allocation, but not in the displayed message. */
    text = MESSAGE(L"Service unavailable.\0Error code: 12-345678-910.");
    check("embedded-nul", service, 3, params);
    text = MESSAGE(english);
    text.Length = sizeof(L"Service unavailable.") - sizeof(WCHAR);
    check("past-length", service, 3, params);

    VirtualFree(pages, 0, MEM_RELEASE);
    fprintf(stderr, "%u calls, %u failures\n", calls, failures);
    return failures != 0;
}

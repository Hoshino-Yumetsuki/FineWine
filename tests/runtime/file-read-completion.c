/* SPDX-License-Identifier: LGPL-2.1-or-later */
/* A completion port attaches to the file object, even through another handle or process. */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>

#define CHECK(x) do { if (!(x)) { \
    fprintf(stderr, "file-read-completion:%d: %s (error %lu)\n", __LINE__, #x, GetLastError()); \
    ExitProcess(1); \
} } while (0)
#define SHARING (FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE)
#define KEY(n) ((ULONG_PTR)(0x1234567800000000ULL | (n)))

static const char blocks[][8] = {"first", "cached", "alias", "quiet", "parent", "child", "reuse", "early"};
static HANDLE port, event;

static HANDLE open_reader(const WCHAR *path, SECURITY_ATTRIBUTES *sa)
{
    HANDLE file = CreateFileW(path, GENERIC_READ, SHARING, sa, OPEN_EXISTING, FILE_FLAG_OVERLAPPED, NULL);
    CHECK(file != INVALID_HANDLE_VALUE);
    return file;
}

static void read_block(HANDLE file, unsigned index, ULONG_PTR key, BOOL quiet)
{
    /* Distinct addresses let us detect a packet from an earlier read. */
    static OVERLAPPED ops[ARRAYSIZE(blocks)];
    OVERLAPPED *op = &ops[index], *packet;
    char buf[sizeof(blocks[0])] = {0};
    ULONG_PTR actual_key;
    DWORD bytes;

    CHECK(ResetEvent(event));
    op->Offset = index * sizeof(buf);
    op->hEvent = (HANDLE)((ULONG_PTR)event | quiet);
    CHECK(ReadFile(file, buf, sizeof(buf), &bytes, op) || GetLastError() == ERROR_IO_PENDING);
    CHECK(WaitForSingleObject(event, 5000) == WAIT_OBJECT_0);
    CHECK(GetOverlappedResult(file, op, &bytes, FALSE));
    CHECK(bytes == sizeof(buf) && !memcmp(buf, blocks[index], sizeof(buf)));

    if (key && !quiet)
    {
        CHECK(GetQueuedCompletionStatus(port, &bytes, &actual_key, &packet, 5000));
        CHECK(packet == op && actual_key == key && bytes == sizeof(buf));
    }
    CHECK(!GetQueuedCompletionStatus(port, &bytes, &actual_key, &packet, 0)
          && GetLastError() == WAIT_TIMEOUT && !packet);
}

static void bind_in_child(HANDLE file)
{
    WCHAR self[MAX_PATH], cmd[MAX_PATH + 64];
    STARTUPINFOW si = {sizeof(si)};
    PROCESS_INFORMATION pi;
    DWORD len, wait, code;

    len = GetModuleFileNameW(NULL, self, ARRAYSIZE(self));
    CHECK(len && len < ARRAYSIZE(self));
    CHECK(swprintf(cmd, ARRAYSIZE(cmd), L"\"%ls\" bind %llu %llu", self,
                   (unsigned long long)(ULONG_PTR)file, (unsigned long long)(ULONG_PTR)port) > 0);
    CHECK(CreateProcessW(self, cmd, NULL, NULL, TRUE, 0, NULL, NULL, &si, &pi));
    CloseHandle(pi.hThread);
    wait = WaitForSingleObject(pi.hProcess, 20000);
    if (wait != WAIT_OBJECT_0) TerminateProcess(pi.hProcess, 1);
    CHECK(wait == WAIT_OBJECT_0 && GetExitCodeProcess(pi.hProcess, &code) && !code);
    CloseHandle(pi.hProcess);
}

int main(int argc, char **argv)
{
    SECURITY_ATTRIBUTES inherit = {sizeof(inherit), NULL, TRUE};
    WCHAR path[MAX_PATH];
    HANDLE owner, file, alias;
    char buf[sizeof(blocks)];
    DWORD len, bytes;

    if (argc == 4 && !strcmp(argv[1], "bind"))
    {
        file = (HANDLE)(ULONG_PTR)strtoull(argv[2], NULL, 10);
        port = (HANDLE)(ULONG_PTR)strtoull(argv[3], NULL, 10);
        CHECK(CreateIoCompletionPort(file, port, KEY(2), 0) == port);
        return 0;
    }
    CHECK(argc == 1);

    /* Keep the synchronous control open for automatic cleanup, including on failure. */
    len = GetTempPathW(ARRAYSIZE(path), path);
    CHECK(len && len < ARRAYSIZE(path));
    CHECK(swprintf(path + len, ARRAYSIZE(path) - len, L"file-read-%lu-%lu.tmp",
                   GetCurrentProcessId(), GetTickCount()) > 0);
    owner = CreateFileW(path, GENERIC_READ | GENERIC_WRITE, SHARING, NULL, CREATE_NEW,
                        FILE_FLAG_DELETE_ON_CLOSE, NULL);
    CHECK(owner != INVALID_HANDLE_VALUE && GetFileType(owner) == FILE_TYPE_DISK);
    CHECK(WriteFile(owner, blocks, sizeof(blocks), &bytes, NULL) && bytes == sizeof(blocks));
    CHECK(SetFilePointer(owner, 0, NULL, FILE_BEGIN) == 0);
    CHECK(ReadFile(owner, buf, sizeof(buf), &bytes, NULL) && bytes == sizeof(buf));
    CHECK(!memcmp(buf, blocks, sizeof(buf)));

    event = CreateEventW(NULL, TRUE, FALSE, NULL);
    port = CreateIoCompletionPort(INVALID_HANDLE_VALUE, NULL, 0, 1);
    CHECK(event && port && SetHandleInformation(port, HANDLE_FLAG_INHERIT, HANDLE_FLAG_INHERIT));

    file = open_reader(path, NULL);
    read_block(file, 0, 0, FALSE);
    read_block(file, 1, 0, FALSE);
    CHECK(DuplicateHandle(GetCurrentProcess(), file, GetCurrentProcess(), &alias, 0, FALSE, DUPLICATE_SAME_ACCESS));
    CHECK(CreateIoCompletionPort(alias, port, KEY(1), 0) == port);
    CHECK(CloseHandle(alias));
    read_block(file, 2, KEY(1), FALSE);
    read_block(file, 3, KEY(1), TRUE);
    CHECK(CloseHandle(file));

    file = open_reader(path, &inherit);
    read_block(file, 4, 0, FALSE);
    bind_in_child(file);
    read_block(file, 5, KEY(2), FALSE);
    CHECK(CloseHandle(file));

    /* Recycle an unbound slot with an already-bound duplicate, without another bind. */
    alias = open_reader(path, NULL);
    CHECK(CreateIoCompletionPort(alias, port, KEY(3), 0) == port);
    file = open_reader(path, NULL);
    read_block(file, 6, 0, FALSE);
    CHECK(CloseHandle(file));
    CHECK(DuplicateHandle(GetCurrentProcess(), alias, GetCurrentProcess(), &file, 0, FALSE, DUPLICATE_SAME_ACCESS));
    CHECK(CloseHandle(alias));
    read_block(file, 7, KEY(3), FALSE);
    CHECK(CloseHandle(file));
    CHECK(CloseHandle(port));
    CHECK(CloseHandle(event));
    CHECK(CloseHandle(owner));
    puts("file-read-completion: ok");
    return 0;
}

/* SPDX-License-Identifier: LGPL-2.1-or-later */
/* Stock public Win32 APIs only. Run once normally, once with the single
 * argument "sync". Plain file on C:, two opens. No manual port posts or
 * event signaling. 0 = contracts met; 1 = missing lock packet; 2 = bad control. */
#define _WIN32_WINNT 0x0602
#include <windows.h>
#include <stdio.h>
#include <string.h>
#if defined(__aarch64__) || defined(_M_ARM64)
# define CPU "arm64"
#elif defined(__x86_64__) || defined(_M_AMD64)
# define CPU "amd64"
#elif defined(__i386__) || defined(_M_IX86)
# define CPU "i386"
#else
# error unexpected cpu
#endif
#ifdef _WIN64
# define KEY ((ULONG_PTR)0x6c6f636b00000135ULL)
#else
# define KEY ((ULONG_PTR)0x6c6f636b)
#endif
#ifndef FILE_SKIP_COMPLETION_PORT_ON_SUCCESS
# define FILE_SKIP_COMPLETION_PORT_ON_SUCCESS 1
#endif
#define NAME "C:\\iocp-lock-" CPU ".tmp"
#define NOW (LOCKFILE_EXCLUSIVE_LOCK | LOCKFILE_FAIL_IMMEDIATELY)
#define MUST(x) do { if (!(x)) { printf("CONTROL_FAIL line=%d error=%lu expr=%s\n",__LINE__,GetLastError(),#x); ExitProcess(2); } } while(0)
static HANDLE f, other, port;
static unsigned missing;
static OVERLAPPED ops[10];
static unsigned next_op;

/* A late, failed or duplicate packet is not a valid negative control. */
static void dequeue(const char *name, OVERLAPPED *op, BOOL want, BOOL writing)
{
    OVERLAPPED *p=NULL;
    ULONG_PTR key=0;
    DWORD bytes=0,err;
    BOOL ok=GetQueuedCompletionStatus(port,&bytes,&key,&p,want ? 1000 : 100);
    err=ok ? 0 : GetLastError();
    if (ok) {
        MUST(want && p==op && key==KEY);
        if (writing) MUST(bytes==1);
        /* A byte count for LockFileEx is not used as a Win32 oracle. */
    } else {
        if (want) printf("file-lock-completion: missing %s packet, error %lu\n",name,err);
        MUST(!writing && !p && err==WAIT_TIMEOUT);
        if (want) ++missing;
    }
    MUST(!GetQueuedCompletionStatus(port,&bytes,&key,&p,0) && GetLastError()==WAIT_TIMEOUT && !p);
}

/* A real one-byte ordinary-file operation validates the same handle, key and port. */
static void positive(void)
{
    static OVERLAPPED op;
    static const BYTE b=42;
    DWORD n;
    BOOL ok=WriteFile(f,&b,1,&n,&op);
    MUST(ok || GetLastError()==ERROR_IO_PENDING);
    dequeue("write",&op,TRUE,TRUE);
    MUST(op.Internal==0);
}

static void one(const char *name,DWORD start,DWORD flags,int event_mode,BOOL conflict,BOOL want)
{
    OVERLAPPED *op=&ops[next_op++];
    HANDLE ev=event_mode ? CreateEventW(NULL,TRUE,FALSE,NULL) : NULL;
    DWORD err,w=INFINITE,peererr=0,n;
    BOOL ok;
    MUST(!event_mode || ev);
    if (conflict) MUST(LockFile(other,start,0,6,0));
    op->Offset=start;
    op->hEvent=(HANDLE)((ULONG_PTR)ev | (event_mode==2));
    ok=LockFileEx(f,flags,0,6,0,op);
    err=ok ? 0 : GetLastError();
    if (ev) w=WaitForSingleObject(ev,0);
    if (!conflict) {
        MUST(ok && (!ev || w==WAIT_OBJECT_0));
        MUST(!LockFile(other,start+1,0,1,0)); peererr=GetLastError(); MUST(peererr==ERROR_LOCK_VIOLATION);
        MUST(GetOverlappedResult(f,op,&n,FALSE));
    } else MUST(!ok && err==ERROR_LOCK_VIOLATION && w==WAIT_TIMEOUT);
    if (port) dequeue(name,op,want,FALSE);
    MUST(UnlockFile(conflict ? other : f,start,0,6,0));
    MUST(LockFile(other,start+1,0,1,0)); MUST(UnlockFile(other,start+1,0,1,0));
    if (ev) MUST(CloseHandle(ev));
}

int main(int argc,char **argv)
{
    BOOL sync=argc==2 && !strcmp(argv[1],"sync");
    DWORD access=GENERIC_READ|GENERIC_WRITE, sharing=FILE_SHARE_READ|FILE_SHARE_WRITE;
    MUST(sync || argc==1);
    setvbuf(stdout,NULL,_IONBF,0);
    f=CreateFileA(NAME,access,sharing,NULL,CREATE_NEW,FILE_ATTRIBUTE_NORMAL|(sync?0:FILE_FLAG_OVERLAPPED),NULL);
    MUST(f!=INVALID_HANDLE_VALUE && GetFileType(f)==FILE_TYPE_DISK);
    other=CreateFileA(NAME,access,sharing,NULL,OPEN_EXISTING,FILE_ATTRIBUTE_NORMAL,NULL);
    MUST(other!=INVALID_HANDLE_VALUE);
    if (sync) one("sync-control",30,NOW,1,FALSE,FALSE);
    else {
        port=CreateIoCompletionPort(f,NULL,KEY,1); MUST(port!=NULL);
        positive();
        one("shared-noevent",10,0,0,FALSE,TRUE);
        one("exclusive",20,LOCKFILE_EXCLUSIVE_LOCK,1,FALSE,TRUE);
        one("exclusive-now",30,NOW,1,FALSE,TRUE);
        one("low-bit",40,NOW,2,FALSE,FALSE);
        one("conflict",50,NOW,1,TRUE,FALSE);
        MUST(SetFileCompletionNotificationModes(f,FILE_SKIP_COMPLETION_PORT_ON_SUCCESS));
        one("skip-success",60,NOW,1,FALSE,FALSE);
        MUST(CloseHandle(port));
    }
    MUST(CloseHandle(other)); MUST(CloseHandle(f)); MUST(DeleteFileA(NAME));
    printf("file-lock-completion: %s %s missing=%u\n",CPU,sync?"sync":"port",missing);
    return !!missing;
}

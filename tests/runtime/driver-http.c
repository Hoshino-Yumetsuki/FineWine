/* SPDX-License-Identifier: LGPL-2.1-or-later
 * No URL registration or network listener. Closing a duplicate must leave a
 * receive pending, but closing the last handle must cancel pending receives
 * even when they hold file references.
 */
#include <stdio.h>
#include <ntstatus.h>
#define WIN32_NO_STATUS
#include <windef.h>
#include <winbase.h>
#include <winternl.h>
#include <http.h>

#define CHECK(expr) do { if (!(expr)) { fprintf(stderr, "driver-http: line %u: %s (error %lu)\n", \
    (unsigned int)__LINE__, #expr, GetLastError()); return 1; } } while (0)

int main(void)
{
    HTTPAPI_VERSION version = {1, 0};
    HANDLE queue, dup;
    unsigned int i, j;

    CHECK(!HttpInitialize(version, HTTP_INITIALIZE_SERVER, NULL));
    for (j = 0; j < 32; ++j)
    {
        HTTP_REQUEST requests[2];
        OVERLAPPED ovl[2] = {0};

        CHECK(!HttpCreateHttpHandle(&queue, 0));
        CHECK(DuplicateHandle(GetCurrentProcess(), queue, GetCurrentProcess(), &dup, 0, FALSE, DUPLICATE_SAME_ACCESS));
        for (i = 0; i < 2; ++i)
        {
            ovl[i].hEvent = CreateEventW(NULL, TRUE, FALSE, NULL);
            CHECK(ovl[i].hEvent);
        }
        CHECK(HttpReceiveHttpRequest(dup, HTTP_NULL_ID, 0, &requests[0], sizeof(requests[0]), NULL,
                                     &ovl[0]) == ERROR_IO_PENDING);
        CHECK(CloseHandle(dup));

        /* Wine reports ERROR_IO_PENDING only after dispatching the receive.
         * This puts the pending check after any CLEANUP queued by closing dup. */
        CHECK(HttpReceiveHttpRequest(queue, HTTP_NULL_ID, 0, &requests[1], sizeof(requests[1]), NULL,
                                     &ovl[1]) == ERROR_IO_PENDING);
        CHECK(WaitForSingleObject(ovl[0].hEvent, 0) == WAIT_TIMEOUT);
        CHECK((NTSTATUS)ovl[0].Internal == STATUS_PENDING);

        if (j & 1)
        {
            CHECK(CancelIoEx(queue, &ovl[0]));
            CHECK(WaitForSingleObject(ovl[0].hEvent, 3000) == WAIT_OBJECT_0);
            CHECK((NTSTATUS)ovl[0].Internal == STATUS_CANCELLED);
        }
        CHECK(WaitForSingleObject(ovl[1].hEvent, 0) == WAIT_TIMEOUT);
        CHECK((NTSTATUS)ovl[1].Internal == STATUS_PENDING);
        CHECK(CloseHandle(queue));
        for (i = j & 1; i < 2; ++i)
        {
            CHECK(WaitForSingleObject(ovl[i].hEvent, 3000) == WAIT_OBJECT_0);
            CHECK((NTSTATUS)ovl[i].Internal == STATUS_CANCELLED);
        }
        for (i = 0; i < 2; ++i) CHECK(CloseHandle(ovl[i].hEvent));
    }
    CHECK(!HttpTerminate(HTTP_INITIALIZE_SERVER, NULL));
    puts("driver-http: 64 pending receives cancelled");
    return 0;
}

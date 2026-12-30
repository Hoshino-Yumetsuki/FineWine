/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Offline AMD64 probe: x86_64-w64-mingw32-gcc -O2 fex-x64-adapters.c -o fex-x64-adapters.exe -liphlpapi
 * Exercise NSI from two callers, including a second call after an error. No
 * connections, host name lookups, adapter changes or identifying output.
 */
#define _WIN32_WINNT 0x0a00
#define WIN32_LEAN_AND_MEAN
#include <winsock2.h>
#include <ws2tcpip.h>
#include <iphlpapi.h>
#include <netioapi.h>
#include <stdio.h>
#include <stdlib.h>

struct sample
{
    ULONG count;
    NET_LUID loopback;
};

static DWORD interfaces(struct sample *sample)
{
    MIB_IF_TABLE2 *table = NULL;
    DWORD err = GetIfTable2(&table);
    if (err) return err;
    if (!table) return ERROR_INVALID_DATA;
    sample->count = table->NumEntries;
    for (ULONG i = 0; i < table->NumEntries; ++i)
    {
        const MIB_IF_ROW2 *row = &table->Table[i];
        if (row->Type != IF_TYPE_SOFTWARE_LOOPBACK) continue;
        err = ConvertInterfaceIndexToLuid(row->InterfaceIndex, &sample->loopback);
        if (!err && sample->loopback.Value != row->InterfaceLuid.Value) err = ERROR_INVALID_DATA;
        break;
    }
    FreeMibTable(table);
    return err;
}

static DWORD adapters(struct sample *sample)
{
    const ULONG flags = GAA_FLAG_SKIP_DNS_SERVER | GAA_FLAG_INCLUDE_PREFIX | GAA_FLAG_INCLUDE_GATEWAYS;
    IP_ADAPTER_ADDRESSES *list = NULL;
    ULONG size = 0;
    DWORD err = GetAdaptersAddresses(AF_UNSPEC, flags, NULL, NULL, &size);
    if (!err) return ERROR_INVALID_DATA;
    /* The real list can grow between the size and data queries. */
    for (int retry = 0; err == ERROR_BUFFER_OVERFLOW && retry < 3; ++retry)
    {
        free(list);
        if (size < sizeof(*list)) return ERROR_INVALID_DATA;
        if (!(list = malloc(size))) return ERROR_OUTOFMEMORY;
        err = GetAdaptersAddresses(AF_UNSPEC, flags, NULL, list, &size);
    }
    if (!err)
    {
        for (const IP_ADAPTER_ADDRESSES *a = list; a; a = a->Next)
        {
            ++sample->count;
            if (a->IfType != IF_TYPE_SOFTWARE_LOOPBACK) continue;
            for (const IP_ADAPTER_UNICAST_ADDRESS *u = a->FirstUnicastAddress; u; u = u->Next)
            {
                const SOCKADDR *sa = u->Address.lpSockaddr;
                if (sa && (sa->sa_family == AF_INET || sa->sa_family == AF_INET6))
                    sample->loopback = a->Luid;
            }
        }
    }
    free(list);
    return err;
}

struct probe
{
    DWORD (*query)(struct sample *);
    struct sample last;
    DWORD error;
    unsigned int completed, with_loopback;
};

static DWORD WINAPI repeat_query(void *arg)
{
    struct probe *probe = arg;
    for (unsigned int i = 0; i < 2; ++i)
    {
        struct sample sample = {0};
        DWORD err = probe->query(&sample);
        if (!err && sample.loopback.Value) ++probe->with_loopback;
        if (err && !probe->error) probe->error = err;
        probe->last = sample;
        ++probe->completed;
    }
    return 0;
}

int main(void)
{
    static struct probe table = {.query = interfaces}, addresses = {.query = adapters};
    HANDLE threads[2];
    DWORD wait;

    threads[0] = CreateThread(NULL, 0, repeat_query, &table, 0, NULL);
    threads[1] = CreateThread(NULL, 0, repeat_query, &addresses, 0, NULL);
    if (!threads[0] || !threads[1]) return 1;
    wait = WaitForMultipleObjects(2, threads, TRUE, 30000);
    CloseHandle(threads[0]);
    CloseHandle(threads[1]);
    if (wait != WAIT_OBJECT_0)
    {
        fprintf(stderr, "fex-x64-adapters: enumeration %s (wait %lu)\n",
                wait == WAIT_TIMEOUT ? "timed out" : "wait failed", wait);
        return 2;
    }
    printf("GetIfTable2: calls=%u count=%lu loopback=%u error=%lu; "
           "GetAdaptersAddresses: calls=%u count=%lu loopback=%u error=%lu\n",
           table.completed, table.last.count, table.with_loopback, table.error,
           addresses.completed, addresses.last.count, addresses.with_loopback, addresses.error);
    /* Only compare loopback: LKD takes a fresh host snapshot per request.
     * An offline host need not have another interface or a default gateway. */
    return table.with_loopback != 2 || addresses.with_loopback != 2 || table.error || addresses.error ||
           table.last.loopback.Value != addresses.last.loopback.Value;
}

/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Exercise the ntdll exports independently of the driver's ntoskrnl copy.
 * Mix record sizes: deleting a two-child node must never move its successor.
 */
#include <stdarg.h>
#include <ntstatus.h>
#define WIN32_NO_STATUS
#include <windef.h>
#include <winbase.h>
#include <winternl.h>
#include <winioctl.h>
#include <ddk/ntddk.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define KEY_COUNT 257
#define CHECK(expr) do { if (!(expr)) { \
    fprintf(stderr, "ntdll-avl: operation %u, line %d: %s\n", i, __LINE__, #expr); \
    return 1; \
} } while (0)

static RTL_GENERIC_COMPARE_RESULTS WINAPI compare(RTL_AVL_TABLE *table, void *a, void *b)
{
    unsigned int x = *(unsigned int *)a, y = *(unsigned int *)b;
    (void)table;
    if (x == y) return GenericEqual;
    return x < y ? GenericLessThan : GenericGreaterThan;
}

static void *WINAPI allocate(RTL_AVL_TABLE *table, LONG size)
{
    (void)table;
    return malloc(size);
}

static void WINAPI release(RTL_AVL_TABLE *table, void *p)
{
    (void)table;
    free(p);
}

int main(void)
{
    struct record { unsigned int *addr, data[8], size; } records[KEY_COUNT] = {0};
    unsigned int i, j, key, count = 0, seed = 9137;
    RTL_AVL_TABLE table;

    RtlInitializeGenericTableAvl(&table, compare, allocate, release, NULL);
    for (i = 0; i < 50000; ++i)
    {
        struct record *record;
        seed = 1664525u * seed + 1013904223u;
        key = seed % KEY_COUNT;
        record = &records[key];
        if (seed & 0x8000)
        {
            unsigned int data[8], *entry, size = (1 + seed % 8) * sizeof(*data);
            BOOLEAN added;

            data[0] = key;
            for (j = 1; j < 8; ++j) data[j] = seed + j;
            entry = RtlInsertElementGenericTableAvl(&table, data, size, &added);
            CHECK(entry && !!added == !record->addr);
            if (added)
            {
                record->addr = entry;
                record->size = size;
                memcpy(record->data, data, size);
                ++count;
            }
            CHECK(entry == record->addr && !memcmp(entry, record->data, record->size));
        }
        else
        {
            BOOL present = record->addr != NULL;
            CHECK(!!RtlDeleteElementGenericTableAvl(&table, &key) == present);
            if (present) --count;
            record->addr = NULL;
        }
        CHECK(RtlNumberGenericTableElementsAvl(&table) == count);
        if (!(i % 128) || i == 49999)
        {
            void *restart = NULL;
            for (j = 0; j < KEY_COUNT; ++j)
            {
                record = &records[j];
                CHECK(RtlLookupElementGenericTableAvl(&table, &j) == record->addr);
                if (!record->addr) continue;
                CHECK(RtlEnumerateGenericTableWithoutSplayingAvl(&table, &restart) == record->addr);
                CHECK(!memcmp(record->addr, record->data, record->size));
            }
            CHECK(!RtlEnumerateGenericTableWithoutSplayingAvl(&table, &restart));
        }
    }
    for (j = 0; j < KEY_COUNT; ++j)
        if (records[j].addr) CHECK(RtlDeleteElementGenericTableAvl(&table, &j));
    CHECK(!table.DepthOfTree && !table.NumberGenericTableElements && !table.BalancedRoot.RightChild);
    puts("ntdll-avl: 50000 operations passed");
    return 0;
}

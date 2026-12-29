/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Generic AVL table driver for driver-checks.sh. Service startup fails on any assertion.
 */

#include <stdarg.h>
#include <ntstatus.h>
#define WIN32_NO_STATUS
#include <windef.h>
#include <winbase.h>
#include <winternl.h>
#include <winioctl.h>
#include <ddk/ntddk.h>

#define KEY_COUNT 127
#define POOL_TAG 0x546c7641 /* AvlT */
#define CHECK(expr) do { if (!(expr)) { \
    DbgPrint("driver-avl: line %u: %s\n", (unsigned int)__LINE__, #expr); \
    goto done; \
} } while (0)

struct record
{
    unsigned int key, value;
};

struct test_state
{
    struct record *records[KEY_COUNT];
    LIST_ENTRY blocks;
    unsigned int compares, attempts, allocations, frees;
    BOOL fail_alloc;
};

static RTL_GENERIC_COMPARE_RESULTS WINAPI compare(RTL_AVL_TABLE *table, void *a, void *b)
{
    struct test_state *test = table->TableContext;
    const struct record *left = a, *right = b;

    ++test->compares;
    if (left->key < right->key) return GenericLessThan;
    return left->key > right->key ? GenericGreaterThan : GenericEqual;
}

static void * WINAPI allocate(RTL_AVL_TABLE *table, LONG size)
{
    struct test_state *test = table->TableContext;
    LIST_ENTRY *block;

    ++test->attempts;
    if (test->fail_alloc || size <= 0) return NULL;
    if (!(block = ExAllocatePoolWithTag(PagedPool, sizeof(*block) + size, POOL_TAG))) return NULL;
    InsertHeadList(&test->blocks, block);
    ++test->allocations;
    return block + 1;
}

static void WINAPI release(RTL_AVL_TABLE *table, void *buffer)
{
    struct test_state *test = table->TableContext;
    LIST_ENTRY *block = (LIST_ENTRY *)buffer - 1;

    RemoveEntryList(block);
    ExFreePoolWithTag(block, POOL_TAG);
    ++test->frees;
}

/* Check the actual links, not just the enumeration results. The depth limit
 * bounds recursion even if a regression leaves behind a malformed tree. */
static int check_links(RTL_BALANCED_LINKS *node, RTL_BALANCED_LINKS *parent,
                       unsigned int budget, unsigned int *count)
{
    int left, right;

    if (!node) return 0;
    if (!budget || ++*count > KEY_COUNT || node->Parent != parent) return -1;
    if ((left = check_links(node->LeftChild, node, budget - 1, count)) < 0) return -1;
    if ((right = check_links(node->RightChild, node, budget - 1, count)) < 0) return -1;
    if (right - left < -1 || right - left > 1 || (signed char)node->Balance != right - left) return -1;
    return 1 + (left > right ? left : right);
}

static BOOL check_table(RTL_AVL_TABLE *table, unsigned int count)
{
    struct test_state *test = table->TableContext;
    RTL_BALANCED_LINKS *root = &table->BalancedRoot;
    void *restart = NULL;
    BOOLEAN first = TRUE;
    unsigned int i, nodes = 0;
    struct record probe = {0}, *entry;
    int depth;

    CHECK(RtlNumberGenericTableElementsAvl(table) == count);
    CHECK(!!RtlIsGenericTableEmptyAvl(table) == !count);
    CHECK(root->Parent == root && !root->LeftChild);
    depth = check_links(root->RightChild, root, 16, &nodes);
    CHECK(nodes == count && depth >= 0 && table->DepthOfTree == (ULONG)depth);

    for (i = 0; i < KEY_COUNT; ++i)
    {
        if (!(entry = test->records[i])) continue;
        probe.key = i;
        CHECK(RtlLookupElementGenericTableAvl(table, &probe) == entry);
        CHECK(RtlEnumerateGenericTableWithoutSplayingAvl(table, &restart) == entry);
        CHECK(RtlEnumerateGenericTableAvl(table, first) == entry);
        CHECK(entry->key == i && entry->value == i + 1000);
        first = FALSE;
    }
    CHECK(!RtlEnumerateGenericTableWithoutSplayingAvl(table, &restart));
    CHECK(!RtlEnumerateGenericTableAvl(table, first));
    return TRUE;

done:
    return FALSE;
}

static void WINAPI unload(DRIVER_OBJECT *driver)
{
    (void)driver; /* DriverEntry releases all test allocations. */
}

NTSTATUS WINAPI DriverEntry(DRIVER_OBJECT *driver, UNICODE_STRING *registry)
{
    struct test_state test = {0};
    TABLE_SEARCH_RESULT result;
    RTL_AVL_TABLE table;
    struct record probe, *entry;
    unsigned int i, compares;
    BOOLEAN added;
    void *node;

    (void)registry;
    InitializeListHead(&test.blocks);
    RtlInitializeGenericTableAvl(&table, compare, allocate, release, &test);
    CHECK(check_table(&table, 0));

    /* Visit both insertion directions, then insert in ascending order to force rotations. */
    for (i = 0; i < KEY_COUNT; ++i)
    {
        probe.key = i < 2 ? 1 - i : i;
        probe.value = probe.key + 1000;
        added = FALSE;
        if (i < 3 || i % 2)
        {
            node = NULL;
            result = TableFoundNode;
            CHECK(!RtlLookupElementGenericTableFullAvl(&table, &probe, &node, &result));
            CHECK(result == (!i ? TableEmptyTree : i == 1 ? TableInsertAsLeft : TableInsertAsRight));
            CHECK(!i || node);
            if (i == 1 || i == 2) CHECK(node == table.BalancedRoot.RightChild);
            compares = test.compares;
            entry = RtlInsertElementGenericTableFullAvl(&table, &probe, sizeof(probe), &added, node, result);
            CHECK(test.compares == compares);
        }
        else entry = RtlInsertElementGenericTableAvl(&table, &probe, sizeof(probe), &added);
        CHECK(entry && added && entry != &probe);
        test.records[probe.key] = entry;
        CHECK(check_table(&table, i + 1));
    }
    CHECK(test.attempts == KEY_COUNT && test.allocations == KEY_COUNT && !test.frees);

    /* Duplicate keys preserve both the pointer and the original value without allocating. */
    probe.key = KEY_COUNT / 2;
    probe.value = 0;
    added = TRUE;
    CHECK(RtlInsertElementGenericTableAvl(&table, &probe, sizeof(probe), &added) == test.records[probe.key]);
    CHECK(!added);
    CHECK(RtlLookupElementGenericTableFullAvl(&table, &probe, &node, &result) == test.records[probe.key]);
    CHECK(result == TableFoundNode);
    added = TRUE;
    compares = test.compares;
    CHECK(RtlInsertElementGenericTableFullAvl(&table, &probe, sizeof(probe), &added, node, result)
            == test.records[probe.key]);
    CHECK(!added && test.compares == compares && test.attempts == KEY_COUNT);

    test.fail_alloc = TRUE;
    probe.key = KEY_COUNT;
    CHECK(!RtlInsertElementGenericTableAvl(&table, &probe, sizeof(probe), &added));
    CHECK(test.attempts == KEY_COUNT + 1 && check_table(&table, KEY_COUNT));
    CHECK(!RtlLookupElementGenericTableFullAvl(&table, &probe, &node, &result));
    CHECK(result == TableInsertAsRight);
    CHECK(!RtlInsertElementGenericTableFullAvl(&table, &probe, sizeof(probe), &added, node, result));
    CHECK(test.attempts == KEY_COUNT + 2 && check_table(&table, KEY_COUNT));
    CHECK(!RtlLookupElementGenericTableAvl(&table, &probe));
    CHECK(!RtlDeleteElementGenericTableAvl(&table, &probe));
    CHECK(!test.frees);
    test.fail_alloc = FALSE;

    /* The stride visits every key in a different order from insertion. */
    for (i = 0; i < KEY_COUNT; ++i)
    {
        probe.key = i * 53 % KEY_COUNT;
        CHECK(RtlDeleteElementGenericTableAvl(&table, &probe));
        test.records[probe.key] = NULL;
        CHECK(!RtlLookupElementGenericTableAvl(&table, &probe));
        CHECK(test.frees == i + 1 && check_table(&table, KEY_COUNT - i - 1));
    }
    CHECK(test.allocations == test.frees && IsListEmpty(&test.blocks));
    driver->DriverUnload = unload;
    return STATUS_SUCCESS;

done:
    /* Do not walk a potentially corrupt tree on failure. */
    while (!IsListEmpty(&test.blocks)) ExFreePoolWithTag(RemoveHeadList(&test.blocks), POOL_TAG);
    return STATUS_ASSERTION_FAILURE;
}

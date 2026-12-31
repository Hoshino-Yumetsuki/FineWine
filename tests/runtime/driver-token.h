/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Kernel-only checks for driver-work-item-build.sh --token. No token data
 * crosses the device boundary; EXPECT records only the first failing line.
 */

/* Wine exports ZwQueryInformationToken but marks it private in the import library. */
static __typeof__(ZwQueryInformationToken) *zw_query;

static BOOL owned_sid(const void *record, ULONG size, SIZE_T start, PSID sid)
{
    ULONG_PTR offset = (ULONG_PTR)sid - (ULONG_PTR)record;

    /* Bound the header before reading SubAuthorityCount, then the whole SID
     * before comparing it. A pointer into another live result must fail. */
    return offset >= start && offset <= size && size - offset >= offsetof(SID, SubAuthority) &&
           !(offset % sizeof(DWORD)) && RtlValidSid(sid) && RtlLengthSid(sid) <= size - offset;
}

static BOOL same_record(TOKEN_INFORMATION_CLASS info, const void *ref, const void *copy, ULONG size)
{
    switch (info)
    {
    case TokenStatistics:
        return size == sizeof(TOKEN_STATISTICS) && ((const TOKEN_STATISTICS *)ref)->TokenType == TokenPrimary &&
               RtlEqualMemory(ref, copy, size);
    case TokenType:
        return size == sizeof(TOKEN_TYPE) && *(const TOKEN_TYPE *)ref == TokenPrimary &&
               *(const TOKEN_TYPE *)copy == *(const TOKEN_TYPE *)ref;
    case TokenUser:
    {
        const TOKEN_USER *a = ref, *b = copy;
        return size >= sizeof(*a) && a->User.Attributes == b->User.Attributes &&
               owned_sid(a, size, sizeof(*a), a->User.Sid) && owned_sid(b, size, sizeof(*b), b->User.Sid) &&
               RtlEqualSid(a->User.Sid, b->User.Sid);
    }
    case TokenGroups:
    {
        const TOKEN_GROUPS *a = ref, *b = copy;
        SIZE_T start = offsetof(TOKEN_GROUPS, Groups);
        ULONG i;

        /* Require a real variable-size result beyond the fixed record size. */
        if (size <= sizeof(TOKEN_STATISTICS) || !a->GroupCount || a->GroupCount != b->GroupCount ||
            a->GroupCount > (size - start) / sizeof(*a->Groups)) return FALSE;
        start += a->GroupCount * sizeof(*a->Groups);
        for (i = 0; i < a->GroupCount; ++i)
        {
            const SID_AND_ATTRIBUTES *x = &a->Groups[i], *y = &b->Groups[i];
            if (x->Attributes != y->Attributes || !owned_sid(a, size, start, x->Sid) ||
                !owned_sid(b, size, start, y->Sid) || !RtlEqualSid(x->Sid, y->Sid)) return FALSE;
        }
        return TRUE;
    }
    default:
        return FALSE;
    }
}

static BOOL check_allocated(PACCESS_TOKEN token, HANDLE handle, TOKEN_INFORMATION_CLASS info)
{
    void *ref, *first = NULL, *second = NULL;
    ULONG size = 0, returned = 0;
    BOOL ok = FALSE;

    if (zw_query(handle, info, NULL, 0, &size) != STATUS_BUFFER_TOO_SMALL || !size) return FALSE;
    if (!(ref = ExAllocatePool(PagedPool, size))) return FALSE;
    if (zw_query(handle, info, ref, size, &returned) || returned != size) goto done;

    /* Keep two results live. TokenType is also a pool buffer, never an
     * inline enum to dereference or free. Reject aliases before cleanup. */
    if (SeQueryInformationToken(token, info, &first) || !first || (ULONG_PTR)first % sizeof(void *) ||
        first == ref || first == token) goto done;
    if (!SeQueryInformationToken(token, info, &second) && second && !((ULONG_PTR)second % sizeof(void *)) &&
        second != first && second != ref && second != token)
    {
        ok = same_record(info, ref, second, size);
        ExFreePool(second);
        ok = ok && same_record(info, ref, first, size);
    }
    ExFreePool(first);
done:
    ExFreePool(ref);
    return ok;
}

static void check_session(PACCESS_TOKEN token, HANDLE handle)
{
    /* The SeQueryInformationToken DDI specifies a direct DWORD for
     * TokenSessionId. A pointer-sized store would overwrite the canary. */
    union {
        void *slot;
        struct { DWORD value, canary; } words;
    } output;
    DWORD expected, size;
    NTSTATUS status = zw_query(handle, TokenSessionId, &expected, sizeof(expected), &size);

    EXPECT(status == STATUS_SUCCESS && size == sizeof(expected));
    if (status || size != sizeof(expected)) return;
    output.words.value = ~expected;
    output.words.canary = 0xa55a3cc3;
    EXPECT(SeQueryInformationToken(token, TokenSessionId, &output.slot) == STATUS_SUCCESS);
    EXPECT(output.words.canary == 0xa55a3cc3);
    EXPECT(output.words.value == expected);
}

static void check_failure(PACCESS_TOKEN token, HANDLE handle, TOKEN_INFORMATION_CLASS info)
{
    SECURITY_IMPERSONATION_LEVEL level;
    ULONG size;
    void *out = NULL;
    NTSTATUS ref = zw_query(handle, info, &level, sizeof(level), &size);
    NTSTATUS status = SeQueryInformationToken(token, info, &out);

    if (info == TokenImpersonationLevel) EXPECT(ref == STATUS_INVALID_PARAMETER && status == ref);
    else
    {
        /* Wine 12's Zw default is NOT_IMPLEMENTED. Se has a specific DDI error. */
        EXPECT(ref == STATUS_NOT_IMPLEMENTED || ref == STATUS_INVALID_INFO_CLASS);
        EXPECT(status == STATUS_INVALID_INFO_CLASS);
    }
    EXPECT(!out);
    if (!status && out && out != token && !((ULONG_PTR)out % sizeof(void *))) ExFreePool(out);
}

static void test_primary_token(void)
{
    UNICODE_STRING name = RTL_CONSTANT_STRING(L"ZwQueryInformationToken");
    PACCESS_TOKEN token;
    HANDLE handle = NULL;
    NTSTATUS status;

    zw_query = MmGetSystemRoutineAddress(&name);
    EXPECT(zw_query && KeGetCurrentIrql() == PASSIVE_LEVEL);
    if (result.failure) return;
    token = PsReferencePrimaryToken(PsGetCurrentProcess());
    EXPECT(token != NULL);
    if (!token) return;
    status = ObOpenObjectByPointer(token, OBJ_KERNEL_HANDLE, NULL, TOKEN_QUERY, NULL, KernelMode, &handle);
    EXPECT(status == STATUS_SUCCESS && handle);
    if (!status && handle)
    {
        EXPECT(check_allocated(token, handle, TokenStatistics));
        EXPECT(check_allocated(token, handle, TokenUser));
        EXPECT(check_allocated(token, handle, TokenType));
        EXPECT(check_allocated(token, handle, TokenGroups));
        check_failure(token, handle, TokenImpersonationLevel);
        check_failure(token, handle, (TOKEN_INFORMATION_CLASS)0);
        check_session(token, handle);
        EXPECT(ZwClose(handle) == STATUS_SUCCESS);
    }
    PsDereferencePrimaryToken(token);
}

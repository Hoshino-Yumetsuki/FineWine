/* SPDX-License-Identifier: LGPL-2.1-or-later
 * AMD64 guest exception test for Darwin FEX without a thunk service.
 * x86_64-w64-mingw32-gcc -O2 -Wall -Wextra -Werror fex-x64-invalid-instruction.c -o invalid.exe
 * Default / --ud2-only: control. Use --all only on the no-thunk test host.
 */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <stdio.h>
#include <string.h>

#if !defined(__x86_64__) || defined(__arm64ec__) || defined(_M_ARM64EC)
#error Build this probe for AMD64
#endif

/* Three leaf functions with the Win64 argument in ECX. Each fault is *inside*
 * a calculation. The assembler, not the exception context, supplies the
 * expected fault address and the address of the very next instruction. */
extern unsigned calc_ud2(unsigned), calc_reserved(unsigned), calc_callback(unsigned);
extern const BYTE ud2_site[], ud2_next[], reserved_site[], reserved_next[], callback_site[], callback_next[];

__asm__(".text\n"
        ".p2align 6\n"
        ".globl calc_ud2, ud2_site, ud2_next\n"
        "calc_ud2: leal 5(%rcx,%rcx,2), %eax\n"
        "ud2_site: ud2\n"
        "ud2_next: addl $7, %eax\n"
        "ret\n"
        ".p2align 6\n"
        ".globl calc_reserved, reserved_site, reserved_next\n"
        "calc_reserved: leal 5(%rcx,%rcx,2), %eax\n"
        /* FEXCore X86Tables/SecondaryTables.cpp: ALTINST / OP_THUNK.
         * In this mode it is a reserved two-byte instruction, not a call.
         * Keep a full decoder lookahead in ordinary, readable .text. */
        "reserved_site: .byte 0x0f, 0x3f\n"
        "reserved_next: addl $7, %eax\n"
        "ret\n"
        ".fill 32, 1, 0x90\n"
        ".p2align 6\n"
        ".globl calc_callback, callback_site, callback_next\n"
        "calc_callback: leal 5(%rcx,%rcx,2), %eax\n"
        "callback_site: .byte 0x0f, 0x3e\n"
        "callback_next: addl $7, %eax\n"
        "ret\n");

struct probe {
    const char *name;
    unsigned (*calculate)(unsigned);
    const BYTE *site, *next;
};

static const struct probe probes[] = {
    {"ud2", calc_ud2, ud2_site, ud2_next},
    {"reserved", calc_reserved, reserved_site, reserved_next},
    {"callback", calc_callback, callback_site, callback_next},
};
static const struct probe *volatile armed;
static volatile LONG hits;
static volatile DWORD64 saved_rax;

static LONG CALLBACK handle_illegal(EXCEPTION_POINTERS *info)
{
    const struct probe *probe = armed;
    const EXCEPTION_RECORD *record = info->ExceptionRecord;
    CONTEXT *context = info->ContextRecord;

    /* Never continue an unrelated exception or infer the fault site from RIP. */
    if (!probe || record->ExceptionCode != STATUS_ILLEGAL_INSTRUCTION ||
        (record->ExceptionFlags & EXCEPTION_NONCONTINUABLE) ||
        record->ExceptionAddress != probe->site || context->Rip != (DWORD64)probe->site || hits)
        return EXCEPTION_CONTINUE_SEARCH;

    ++hits;
    saved_rax = context->Rax;
    context->Rip = (DWORD64)probe->next;
    return EXCEPTION_CONTINUE_EXECUTION;
}

static int check(const struct probe *probe, unsigned input)
{
    unsigned partial = 3 * input + 5;
    hits = 0;
    saved_rax = 0;
    printf("%s: expecting STATUS_ILLEGAL_INSTRUCTION at %p\n", probe->name, (void *)probe->site);
    armed = probe;
    unsigned result = probe->calculate(input);
    armed = NULL;
    if (hits != 1 || saved_rax != partial || result != partial + 7)
    {
        printf("%s: FAIL hits=%ld rax=%llu result=%u (expected 1, %u, %u)\n",
               probe->name, hits, saved_rax, result, partial, partial + 7);
        return 1;
    }
    printf("%s: status=0x%08lx rip=exact hits=1 resumed=%u\n", probe->name, STATUS_ILLEGAL_INSTRUCTION, result);
    return 0;
}

int main(int argc, char **argv)
{
    BOOL all = argc == 2 && !strcmp(argv[1], "--all");
    if (argc != 1 && !all && (argc != 2 || strcmp(argv[1], "--ud2-only")))
    {
        fputs("usage: fex-x64-invalid-instruction.exe [--ud2-only | --all]\n", stderr);
        return 2;
    }
    setvbuf(stdout, NULL, _IONBF, 0);
    void *handler = AddVectoredExceptionHandler(1, handle_illegal);
    if (!handler)
    {
        fprintf(stderr, "AddVectoredExceptionHandler failed: %lu\n", GetLastError());
        return 1;
    }
    int failed = check(&probes[0], 10);
    if (!failed && all) failed = check(&probes[1], 13);
    if (!failed && all) failed = check(&probes[2], 16);
    if (!RemoveVectoredExceptionHandler(handler))
    {
        fputs("RemoveVectoredExceptionHandler failed\n", stderr);
        return 1;
    }
    if (failed) return 1;
    printf("fex-x64-invalid-instruction: PASS (%s)\n", all ? "ud2+reserved+callback" : "ud2 only");
    return 0;
}

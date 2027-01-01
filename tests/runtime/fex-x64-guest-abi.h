/* SPDX-License-Identifier: LGPL-2.1-or-later */
#ifndef FEX_X64_GUEST_ABI_H
#define FEX_X64_GUEST_ABI_H

#include <stdint.h>

#if !defined(__x86_64__) || defined(__ILP32__) || defined(__arm64ec__)
#error Build both sides of this test for x86-64
#endif

enum { GUEST_PREPARE, GUEST_FINISH };

struct guest_limits
{
    uint64_t soft, hard;
};

struct guest_call
{
    int64_t (__attribute__((ms_abi)) *callback)(struct guest_call *);
    struct guest_limits expected, actual;
    int64_t cpu_rc, limit_rc;
    unsigned int cpu;
    int pipefd[2];
};

#endif

/* SPDX-License-Identifier: LGPL-2.1-or-later */
#pragma once
#define COBJMACROS
#define WIDL_C_INLINE_WRAPPERS   /* gives the C wrappers for methods that return a struct */
#include <windows.h>
#include <d3d12.h>
#include <dxgi1_4.h>
#include <stdio.h>
#include <string.h>

static void pump_messages(void)
{
    MSG msg;
    while (PeekMessageW(&msg, NULL, 0, 0, PM_REMOVE)) DispatchMessageW(&msg);
}

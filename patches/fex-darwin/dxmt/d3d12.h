// SPDX-License-Identifier: LGPL-2.1-or-later
// Keep DXGI's native ABI. Only the D3D12 interfaces use the explicit
// out-parameter convention of Neptune's generated host dispatch tables.
#pragma once
#include <dxgi.h>
#include <d3dcommon.h>
#define WIDL_EXPLICIT_AGGREGATE_RETURNS
#define D3D12_IGNORE_SDK_LAYERS
#include "dxmt_mingw_d3d12.h"
#undef D3D12_IGNORE_SDK_LAYERS
#undef WIDL_EXPLICIT_AGGREGATE_RETURNS

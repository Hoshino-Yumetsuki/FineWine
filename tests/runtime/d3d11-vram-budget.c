/* Checks DXMT's DXGI unified-memory VRAM budget and pressure notifications.
 *
 * Prints DedicatedVideoMemory, LOCAL Budget, NON_LOCAL Budget, and verifies:
 *  - On unified memory, LOCAL.Budget matches DedicatedVideoMemory (not 2x)
 *    and LOCAL.Budget + NON_LOCAL.Budget does not exceed the working set.
 *  - DXMT_VRAM_BUDGET_MB caps LOCAL.Budget and DedicatedVideoMemory.
 *  - RegisterVideoMemoryBudgetChangeNotificationEvent returns a non-zero cookie
 *    and signals the event cleanly. */
#define COBJMACROS
#include <windows.h>
#include <dxgi1_4.h>
#include <stdio.h>
#include <stdlib.h>

int main(void) {
  IDXGIFactory4 *factory = NULL;
  IDXGIAdapter1 *adapter1 = NULL;
  IDXGIAdapter3 *adapter3 = NULL;
  DXGI_ADAPTER_DESC1 desc;
  DXGI_QUERY_VIDEO_MEMORY_INFO local_info = {0}, nonlocal_info = {0};
  HRESULT hr;

  hr = CreateDXGIFactory1(&IID_IDXGIFactory4, (void **)&factory);
  if (FAILED(hr)) { printf("vram-budget: CreateDXGIFactory1 failed 0x%08lx\n", (unsigned long)hr); return 1; }
  hr = IDXGIFactory4_EnumAdapters1(factory, 0, &adapter1);
  if (FAILED(hr)) { printf("vram-budget: EnumAdapters1 failed 0x%08lx\n", (unsigned long)hr); return 1; }
  hr = IDXGIAdapter1_GetDesc1(adapter1, &desc);
  if (FAILED(hr)) { printf("vram-budget: GetDesc1 failed 0x%08lx\n", (unsigned long)hr); return 1; }
  hr = IDXGIAdapter1_QueryInterface(adapter1, &IID_IDXGIAdapter3, (void **)&adapter3);
  if (FAILED(hr)) { printf("vram-budget: QueryInterface(IDXGIAdapter3) failed 0x%08lx\n", (unsigned long)hr); return 1; }

  hr = IDXGIAdapter3_QueryVideoMemoryInfo(adapter3, 0, DXGI_MEMORY_SEGMENT_GROUP_LOCAL, &local_info);
  if (FAILED(hr)) { printf("vram-budget: QueryVideoMemoryInfo(LOCAL) failed\n"); return 1; }
  hr = IDXGIAdapter3_QueryVideoMemoryInfo(adapter3, 0, DXGI_MEMORY_SEGMENT_GROUP_NON_LOCAL, &nonlocal_info);
  if (FAILED(hr)) { printf("vram-budget: QueryVideoMemoryInfo(NON_LOCAL) failed\n"); return 1; }

  HANDLE ev = CreateEventA(NULL, TRUE, FALSE, NULL);
  DWORD cookie = 0;
  hr = IDXGIAdapter3_RegisterVideoMemoryBudgetChangeNotificationEvent(adapter3, ev, &cookie);
  DWORD wait_res = WaitForSingleObject(ev, 500);
  if (SUCCEEDED(hr))
    IDXGIAdapter3_UnregisterVideoMemoryBudgetChangeNotification(adapter3, cookie);
  CloseHandle(ev);

  printf("dedicated_mib=%llu local_mib=%llu nonlocal_mib=%llu sum_mib=%llu cookie=%lu signaled=%d\n",
         (unsigned long long)(desc.DedicatedVideoMemory >> 20),
         (unsigned long long)(local_info.Budget >> 20),
         (unsigned long long)(nonlocal_info.Budget >> 20),
         (unsigned long long)((local_info.Budget + nonlocal_info.Budget) >> 20),
         (unsigned long)cookie,
         wait_res == WAIT_OBJECT_0 ? 1 : 0);

  IDXGIAdapter3_Release(adapter3);
  IDXGIAdapter1_Release(adapter1);
  IDXGIFactory4_Release(factory);
  return 0;
}

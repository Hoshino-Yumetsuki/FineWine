/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Register the fictional PDOs for driver-interfaces.c in a disposable prefix.
 */
#include <windows.h>
#include <setupapi.h>
#include <cfgmgr32.h>
#include <stdio.h>
#include <wchar.h>

static const GUID setup_class = {0x4d36e97e,0xe325,0x11ce,{0xbf,0xc1,0x08,0x00,0x2b,0xe1,0x03,0x18}};
static GUID probe_class = {0x7f38e68f,0x922a,0x451f,{0x86,0xf0,0xa9,0xb6,0x97,0x3a,0x02,0xb4}};
static WCHAR ids[][24] = {L"ROOT\\OrchardBus\\0001", L"ROOT\\OrchardBus\\0002"};

#define CHECK(expr) do { if (!(expr)) { \
    fprintf(stderr, "interface-nodes: line %d: %s\n", __LINE__, #expr); \
    goto done; \
} } while (0)

int main(void)
{
    const ULONG all = CM_GET_DEVICE_INTERFACE_LIST_ALL_DEVICES;
    SP_DEVINFO_DATA devices[2] = {{0}};
    SP_DEVICE_INTERFACE_DATA iface = {0};
    union { SP_DEVICE_INTERFACE_DETAIL_DATA_W data; WCHAR storage[512]; } detail;
    WCHAR buf[512];
    HDEVINFO set;
    unsigned int i;
    ULONG need, len;
    int result = 1;

    set = SetupDiCreateDeviceInfoList(&setup_class, NULL);
    if (set == INVALID_HANDLE_VALUE) return 1;
    for (i = 0; i < 2; ++i)
    {
        devices[i].cbSize = sizeof(devices[i]);
        CHECK(SetupDiCreateDeviceInfoW(set, ids[i], &setup_class, NULL, NULL, 0, &devices[i]));
        CHECK(SetupDiRegisterDeviceInfo(set, &devices[i], 0, NULL, NULL, NULL));
    }

    /* A different class keeps the driver checks independent of this interface. */
    iface.cbSize = sizeof(iface);
    CHECK(SetupDiCreateDeviceInterfaceW(set, &devices[0], &probe_class, L"Branch-\x3042\x6f22", 0, &iface));
    detail.data.cbSize = sizeof(detail.data);
    CHECK(SetupDiGetDeviceInterfaceDetailW(set, &iface, &detail.data, sizeof(detail), NULL, NULL));
    need = wcslen(detail.data.DevicePath) + 2;
    CHECK(need < sizeof(buf) / sizeof(*buf));
    CHECK(!CM_Get_Device_Interface_List_SizeW(&len, &probe_class, ids[0], all) && len == need);
    buf[need] = 0x5555;
    CHECK(!CM_Get_Device_Interface_ListW(&probe_class, ids[0], buf, need, all));
    CHECK(!buf[need - 1] && !buf[need - 2] && buf[need] == 0x5555);
    CHECK(CompareStringOrdinal(buf, -1, detail.data.DevicePath, -1, TRUE) == CSTR_EQUAL);
    buf[need - 1] = 0x5555;
    CHECK(CM_Get_Device_Interface_ListW(&probe_class, NULL, buf, need - 1, all) == CR_BUFFER_SMALL);
    CHECK(buf[need - 1] == 0x5555);
    CHECK(!CM_Get_Device_Interface_List_SizeW(&len, &probe_class, ids[1], all) && len == 1);
    CHECK(!CM_Get_Device_Interface_ListW(&probe_class, NULL, buf, 1, CM_GET_DEVICE_INTERFACE_LIST_PRESENT) && !buf[0]);
    {
        char expected[1536], ansi[1536];
        int bytes = WideCharToMultiByte(CP_ACP, 0, detail.data.DevicePath, -1, expected, sizeof(expected), NULL, NULL);

        CHECK(bytes > 0 && (unsigned int)bytes + 1 < sizeof(ansi));
        CHECK(!CM_Get_Device_Interface_List_SizeA(&len, &probe_class, NULL, all) && len == (ULONG)bytes + 1);
        ansi[len] = '!';
        CHECK(!CM_Get_Device_Interface_ListA(&probe_class, NULL, ansi, len, all));
        CHECK(!ansi[len - 1] && !ansi[len - 2] && ansi[len] == '!');
        CHECK(!lstrcmpiA(expected, ansi));
        ansi[len - 1] = '!';
        CHECK(CM_Get_Device_Interface_ListA(&probe_class, NULL, ansi, len - 1, all) == CR_BUFFER_SMALL);
        CHECK(ansi[len - 1] == '!');
    }
    CHECK(SetupDiRemoveDeviceInterface(set, &iface));
    result = 0;
done:
    if (!SetupDiDestroyDeviceInfoList(set)) return 1;
    return result;
}

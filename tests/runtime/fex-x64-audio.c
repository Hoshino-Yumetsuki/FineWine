/* SPDX-License-Identifier: LGPL-2.1-or-later
 * x86_64-w64-mingw32-gcc -O2 -Wall -Wextra -Werror -s fex-x64-audio.c -o fex-x64-audio.exe -lole32
 * Wine 12 Obelisk shared render only. No capture, volume changes or audible data.
 */
#define _WIN32_WINNT 0x0a00
#define COBJMACROS
#include <initguid.h>
#include <windows.h>
#include <mmdeviceapi.h>
#include <audioclient.h>
#include <functiondiscoverykeys_devpkey.h>
#include <stdio.h>
#include <string.h>

#define FAIL(...) do { fprintf(stderr, "fex-x64-audio: " __VA_ARGS__); fputc('\n', stderr); goto done; } while (0)
#define EXPECT(call, want) do { HRESULT got = (call); if (got != (HRESULT)(want)) \
    FAIL("%s: got 0x%08lx, expected %s", #call, (unsigned long)got, #want); } while (0)
#define CHECK(call) EXPECT(call, S_OK)

static HRESULT silence(IAudioRenderClient *render, UINT32 frames, WORD align)
{
    BYTE *data;
    HRESULT hr = IAudioRenderClient_GetBuffer(render, frames, &data);
    if (hr != S_OK) return hr;
    memset(data, 0, (SIZE_T)frames * align);
    return IAudioRenderClient_ReleaseBuffer(render, frames, AUDCLNT_BUFFERFLAGS_SILENT);
}

static DWORD WINAPI probe(void *unused)
{
    IMMDeviceEnumerator *enumerator = NULL;
    IMMDevice *device = NULL;
    IPropertyStore *props = NULL;
    PROPVARIANT driver = {0};
    IAudioClient *client = NULL;
    IAudioRenderClient *render = NULL;
    IAudioClock *clock = NULL;
    WAVEFORMATEX *fmt = NULL;
    HANDLE event = NULL;
    UINT32 frames, padding, events[2] = {0};
    UINT64 pos, freq;
    DWORD result = 1;
    HRESULT hr, init;
    (void)unused;

    init = CoInitializeEx(NULL, COINIT_MULTITHREADED);
    if (FAILED(init)) FAIL("CoInitializeEx: 0x%08lx", (unsigned long)init);
    CHECK(CoCreateInstance(&CLSID_MMDeviceEnumerator, NULL, CLSCTX_INPROC_SERVER,
                           &IID_IMMDeviceEnumerator, (void **)&enumerator));
    hr = IMMDeviceEnumerator_GetDefaultAudioEndpoint(enumerator, eRender, eConsole, &device);
    if (hr == E_NOTFOUND) { result = 2; FAIL("no default render endpoint"); }
    if (hr != S_OK) FAIL("GetDefaultAudioEndpoint: 0x%08lx", (unsigned long)hr);
    CHECK(IMMDevice_OpenPropertyStore(device, STGM_READ, &props));
    CHECK(IPropertyStore_GetValue(props, &PKEY_Device_Driver, &driver));
    if (driver.vt != VT_LPWSTR || !driver.pwszVal || lstrcmpiW(driver.pwszVal, L"wineobeliskaudio.drv"))
    {
        result = 3;
        FAIL("default render driver is not wineobeliskaudio.drv");
    }
    CHECK(IMMDevice_Activate(device, &IID_IAudioClient, CLSCTX_INPROC_SERVER, NULL, (void **)&client));
    CHECK(IAudioClient_GetMixFormat(client, &fmt));
    if (!fmt || !fmt->nBlockAlign || !fmt->nSamplesPerSec) FAIL("invalid mix format");
    CHECK(IAudioClient_Initialize(client, AUDCLNT_SHAREMODE_SHARED,
          AUDCLNT_STREAMFLAGS_EVENTCALLBACK | AUDCLNT_STREAMFLAGS_NOPERSIST, 1000000, 0, fmt, NULL));
    CHECK(IAudioClient_GetBufferSize(client, &frames));
    CHECK(IAudioClient_GetService(client, &IID_IAudioRenderClient, (void **)&render));
    CHECK(IAudioClient_GetService(client, &IID_IAudioClock, (void **)&clock));
    CHECK(IAudioClock_GetFrequency(clock, &freq));
    if (!frames || !freq) FAIL("invalid clock or buffer");

    EXPECT(IAudioClient_Start(client), AUDCLNT_E_EVENTHANDLE_NOT_SET);
    event = CreateEventW(NULL, FALSE, FALSE, NULL);
    if (!event) FAIL("CreateEvent: %lu", GetLastError());
    CHECK(IAudioClient_SetEventHandle(client, event));
    if (WaitForSingleObject(event, 50) != WAIT_TIMEOUT) FAIL("event before first Start");

    for (unsigned int i = 0; i < 2; ++i)
    {
        UINT64 last = 0, start;
        CHECK(silence(render, frames, fmt->nBlockAlign));
        CHECK(IAudioClient_GetCurrentPadding(client, &padding));
        if (padding != frames) FAIL("cycle %u: silence not queued", i + 1);
        if (!ResetEvent(event)) FAIL("ResetEvent: %lu", GetLastError());
        CHECK(IAudioClient_Start(client));
        EXPECT(IAudioClient_Start(client), AUDCLNT_E_NOT_STOPPED);
        EXPECT(IAudioClient_Reset(client), AUDCLNT_E_NOT_STOPPED);

        /* Do not refill: only a working timer and a consuming WSD ring can drain this buffer. */
        start = GetTickCount64();
        do
        {
            UINT32 previous = padding;
            if (GetTickCount64() - start >= 5000) FAIL("cycle %u: stalled, padding=%u", i + 1, padding);
            DWORD wait = WaitForSingleObject(event, 1500);
            if (wait == WAIT_TIMEOUT) FAIL("cycle %u: timer timeout after %u events", i + 1, events[i]);
            if (wait != WAIT_OBJECT_0) FAIL("timer wait failed: %lu", GetLastError());
            ++events[i];
            CHECK(IAudioClient_GetCurrentPadding(client, &padding));
            CHECK(IAudioClock_GetPosition(clock, &pos, NULL));
            if (padding > previous || pos < last) FAIL("cycle %u: invalid progress", i + 1);
            last = pos;
        } while (padding || events[i] < 3);
        if (!pos || pos * fmt->nSamplesPerSec != frames * freq) FAIL("cycle %u: clock mismatch", i + 1);

        CHECK(IAudioClient_Stop(client));
        EXPECT(IAudioClient_Stop(client), S_FALSE);
        /* Wine keeps signaling while stopped, but must not consume the new silence. */
        CHECK(silence(render, frames, fmt->nBlockAlign));
        if (!ResetEvent(event) || WaitForSingleObject(event, 1500) != WAIT_OBJECT_0) FAIL("no stopped tick");
        CHECK(IAudioClient_GetCurrentPadding(client, &padding));
        CHECK(IAudioClock_GetPosition(clock, &pos, NULL));
        if (padding != frames || pos != last) FAIL("stream advanced while stopped");
        CHECK(IAudioClient_Reset(client));
        CHECK(IAudioClient_GetCurrentPadding(client, &padding));
        CHECK(IAudioClock_GetPosition(clock, &pos, NULL));
        if (padding || pos) FAIL("Reset did not clear buffer and clock");
        if (!ResetEvent(event) || WaitForSingleObject(event, 1500) != WAIT_OBJECT_0) FAIL("no post-Reset tick");
    }
    result = 0;

done:
    if (clock) IAudioClock_Release(clock);
    if (render) IAudioRenderClient_Release(render);
    if (client) IAudioClient_Release(client);
    /* Drop a pending tick only after the stream's timer should have been joined. */
    if (!result && (!ResetEvent(event) || WaitForSingleObject(event, 150) != WAIT_TIMEOUT))
    {
        fprintf(stderr, "fex-x64-audio: timer still signaling after Release\n");
        result = 1;
    }
    if (event) CloseHandle(event);
    CoTaskMemFree(fmt);
    PropVariantClear(&driver);
    if (props) IPropertyStore_Release(props);
    if (device) IMMDevice_Release(device);
    if (enumerator) IMMDeviceEnumerator_Release(enumerator);
    if (SUCCEEDED(init)) CoUninitialize();
    if (!result) printf("fex-x64-audio: ok wineobeliskaudio.drv cycles=2 frames=%u events=%u,%u silent\n",
                        frames, events[0], events[1]);
    return result;
}

int main(void)
{
    /* Bound initialization and final Release too, not just waits for audio events. */
    HANDLE worker = CreateThread(NULL, 0, probe, NULL, 0, NULL);
    DWORD result = 1;
    if (!worker) { fprintf(stderr, "fex-x64-audio: CreateThread: %lu\n", GetLastError()); return 1; }
    DWORD wait = WaitForSingleObject(worker, 20000);
    if (wait != WAIT_OBJECT_0)
    {
        fprintf(stderr, "fex-x64-audio: %s (including Release)\n",
                wait == WAIT_TIMEOUT ? "20s timeout" : "worker wait failed");
        TerminateProcess(GetCurrentProcess(), 4);
        return 4;
    }
    if (!GetExitCodeThread(worker, &result)) result = 1;
    CloseHandle(worker);
    return result;
}

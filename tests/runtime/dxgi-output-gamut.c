/* Asks for a display's DXGI outputs over and over, as some games do while they run, and times
 * it. Each EnumOutputs makes a new output, and DXMT used to have macOS rebuild the display's
 * ColorSync profile for every one of them (patches/dxmt/0024).
 *
 * dxgi-output-gamut.exe             prints "first_us=... repeat_us=... same=..." for the first
 *                                   output: the first request, the mean of the next 500, and
 *                                   whether the colours stayed the same
 * dxgi-output-gamut.exe threads     the same requests from eight threads at once
 * dxgi-output-gamut.exe watch SECS  prints every output's colours whenever they change; with
 *                                   tests/runtime/display-profile-change.m this shows that a
 *                                   display or profile change is noticed
 * The program pumps no messages: nothing here may depend on the game doing so. */
#define COBJMACROS
#include <windows.h>
#include <dxgi1_6.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static IDXGIAdapter1 *adapter;

static int colours(UINT index, float out[8])
{
    IDXGIOutput *output = NULL;
    IDXGIOutput6 *output6 = NULL;
    DXGI_OUTPUT_DESC1 desc;
    HRESULT hr;

    if (FAILED(IDXGIAdapter1_EnumOutputs(adapter, index, &output))) return 0;
    hr = IDXGIOutput_QueryInterface(output, &IID_IDXGIOutput6, (void **)&output6);
    IDXGIOutput_Release(output);
    if (FAILED(hr)) return 0;
    hr = IDXGIOutput6_GetDesc1(output6, &desc);
    IDXGIOutput6_Release(output6);
    if (FAILED(hr)) return 0;
    memcpy(out, desc.RedPrimary, 8);
    memcpy(out + 2, desc.GreenPrimary, 8);
    memcpy(out + 4, desc.BluePrimary, 8);
    memcpy(out + 6, desc.WhitePoint, 8);
    return 1;
}

static double now_us(void)
{
    LARGE_INTEGER t, f;
    QueryPerformanceCounter(&t);
    QueryPerformanceFrequency(&f);
    return t.QuadPart * 1e6 / f.QuadPart;
}

static float expected[8];

static DWORD WINAPI hammer(void *arg)
{
    float c[8];
    DWORD bad = 0;
    int i;
    for (i = 0; i < 2000; i++)
        if (!colours(0, c) || memcmp(c, expected, sizeof(c))) bad++;
    return bad;
}

static void watch(int seconds)
{
    float last[4][8] = {{0}}, c[8];
    int had[4] = {0}, has;
    double start = now_us();
    UINT i;

    while (now_us() - start < seconds * 1e6)
    {
        for (i = 0; i < 4; i++)
        {
            has = colours(i, c);
            if (has == had[i] && (!has || !memcmp(c, last[i], sizeof(c)))) continue;
            had[i] = has;
            if (has) memcpy(last[i], c, sizeof(c));
            if (has) printf("%7.3f output %u: red %.4f,%.4f green %.4f,%.4f blue %.4f,%.4f\n",
                            (now_us() - start) / 1e6, i, c[0], c[1], c[2], c[3], c[4], c[5]);
            else printf("%7.3f output %u: gone\n", (now_us() - start) / 1e6, i);
            fflush(stdout);
        }
        Sleep(10);
    }
}

int main(int argc, char **argv)
{
    IDXGIFactory1 *factory = NULL;
    float c[8];
    double t0, first, repeat;
    int i, same = 1;

    if (FAILED(CreateDXGIFactory1(&IID_IDXGIFactory1, (void **)&factory)) ||
        FAILED(IDXGIFactory1_EnumAdapters1(factory, 0, &adapter)))
    {
        printf("dxgi-output-gamut: no adapter\n");
        return 1;
    }
    if (argc > 2 && !strcmp(argv[1], "watch")) { watch(atoi(argv[2])); return 0; }

    t0 = now_us();
    if (!colours(0, expected)) { printf("dxgi-output-gamut: no output\n"); return 1; }
    first = now_us() - t0;

    if (argc > 1 && !strcmp(argv[1], "threads"))
    {
        HANDLE threads[8];
        DWORD bad = 0, code;
        for (i = 0; i < 8; i++) threads[i] = CreateThread(NULL, 0, hammer, NULL, 0, NULL);
        WaitForMultipleObjects(8, threads, TRUE, INFINITE);
        for (i = 0; i < 8; i++) { GetExitCodeThread(threads[i], &code); bad += code; }
        printf("dxgi-output-gamut: threads bad=%lu\n", bad);
        return bad != 0;
    }

    t0 = now_us();
    for (i = 0; i < 500; i++)
        if (!colours(0, c) || memcmp(c, expected, sizeof(c))) same = 0;
    repeat = (now_us() - t0) / 500;
    printf("dxgi-output-gamut: first_us=%.0f repeat_us=%.1f same=%d red=%.4f,%.4f\n",
           first, repeat, same, expected[0], expected[1]);
    return 0;
}

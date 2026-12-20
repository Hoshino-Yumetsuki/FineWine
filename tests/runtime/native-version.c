/* The version of a native DLL that has a Wine builtin of the same name (runtime patch 0163).
 *
 * native-version.exe <dir>   (dir holds a native vcruntime140.dll with version 99.1.2.3,
 *                              made from native-version-dll.rc; the exe runs from the same dir)
 *   1. By path, nothing loaded: Wine used to map its builtin in place of the file.
 *   2. By name, with the builtin loaded: LoadLibraryEx used to return the loaded builtin.
 * Prints "native-version: ok", or what each case read.
 *
 * native-version.exe exit <code>   ends with <code> (for the Visual C++ redistributable check:
 *                                    copies named vc_redist*.exe report 0 for 1638) */
#include <windows.h>
#include <stdio.h>
#include <stdlib.h>

static void version_of( const WCHAR *file, char *out, size_t size )
{
    DWORD handle, len = GetFileVersionInfoSizeW( file, &handle );
    VS_FIXEDFILEINFO *info;
    UINT info_len;
    BYTE *data;

    if (!len) { snprintf( out, size, "none (%lu)", GetLastError() ); return; }
    data = malloc( len );
    if (GetFileVersionInfoW( file, 0, len, data ) && VerQueryValueW( data, L"\\", (void **)&info, &info_len ))
        snprintf( out, size, "%lu.%lu.%lu.%lu", info->dwFileVersionMS >> 16, info->dwFileVersionMS & 0xffff,
                  info->dwFileVersionLS >> 16, info->dwFileVersionLS & 0xffff );
    else snprintf( out, size, "unreadable (%lu)", GetLastError() );
    free( data );
}

int wmain( int argc, WCHAR **argv )
{
    WCHAR path[MAX_PATH];
    char by_path[64], by_name[64];
    HMODULE builtin;

    if (argc == 3 && !wcscmp( argv[1], L"exit" )) ExitProcess( wcstoul( argv[2], NULL, 10 ) );
    if (argc != 2) return 2;

    swprintf( path, MAX_PATH, L"%ls\\vcruntime140.dll", argv[1] );
    version_of( path, by_path, sizeof(by_path) );

    /* the exe's folder comes first in the search, so the name finds the native file */
    builtin = LoadLibraryW( L"C:\\windows\\system32\\vcruntime140.dll" );
    version_of( L"vcruntime140.dll", by_name, sizeof(by_name) );

    if (!strcmp( by_path, "99.1.2.3" ) && !strcmp( by_name, "99.1.2.3" ) && builtin)
        printf( "native-version: ok\n" );
    else
        printf( "native-version: by path %s, by name %s (builtin %s)\n", by_path, by_name,
                builtin ? "loaded" : "not loaded" );
    return 0;
}

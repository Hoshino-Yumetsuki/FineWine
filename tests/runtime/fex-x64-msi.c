/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Build two inert x64 installer databases with Wine's own MSI API. No payload,
 * custom actions, installation transaction, product registration or UI sequence.
 * The only action checks the fixed staging path and silent UI level, or fails.
 */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <wtypes.h>
#include <msi.h>
#include <msiquery.h>
#include <msidefs.h>
#include <stdio.h>
#include <wchar.h>

#define PRODUCT L"{68A8937F-6598-4879-B44A-698FDBF3F55F}"
#define REQUIRE(expr) do { if (!(expr)) { fprintf(stderr, "msi-fixture: check failed at %d\n", __LINE__); return 1; } } while (0)

static UINT sql(MSIHANDLE db, const WCHAR *query)
{
    MSIHANDLE view = 0;
    UINT ret = MsiDatabaseOpenViewW(db, query, &view);
    if (!ret)
    {
        ret = MsiViewExecute(view, 0);
        MsiViewClose(view);
        MsiCloseHandle(view);
    }
    return ret;
}

static int build(const WCHAR *path, BOOL fail)
{
    static const WCHAR *const tables[] = {
        L"CREATE TABLE `Property` (`Property` CHAR(72) NOT NULL, `Value` CHAR(0) PRIMARY KEY `Property`)",
        L"INSERT INTO `Property` (`Property`, `Value`) VALUES ('ProductCode', '" PRODUCT L"')",
        L"INSERT INTO `Property` (`Property`, `Value`) VALUES ('ProductVersion', '1.0.0')",
        L"INSERT INTO `Property` (`Property`, `Value`) VALUES ('ProductName', 'FineWine inert test')",
        L"INSERT INTO `Property` (`Property`, `Value`) VALUES ('Manufacturer', 'FineWine')",
        L"INSERT INTO `Property` (`Property`, `Value`) VALUES ('ProductLanguage', '1033')",
        L"CREATE TABLE `InstallExecuteSequence` (`Action` CHAR(72) NOT NULL, `Condition` CHAR(255),"
        L" `Sequence` SHORT PRIMARY KEY `Action`)",
        L"INSERT INTO `InstallExecuteSequence` (`Action`, `Sequence`) VALUES ('LaunchConditions', 100)",
        L"CREATE TABLE `LaunchCondition` (`Condition` CHAR(255) NOT NULL, `Description` CHAR(255) NOT NULL"
        L" PRIMARY KEY `Condition`)"
    };
    MSIHANDLE db = 0, summary = 0;
    REQUIRE(GetFileAttributesW(path) == INVALID_FILE_ATTRIBUTES && GetLastError() == ERROR_FILE_NOT_FOUND);
    REQUIRE(!MsiOpenDatabaseW(path, MSIDBOPEN_CREATE, &db));
    for (size_t i = 0; i < ARRAYSIZE(tables); ++i) REQUIRE(!sql(db, tables[i]));
    REQUIRE(!sql(db, fail ?
        L"INSERT INTO `LaunchCondition` (`Condition`, `Description`) VALUES ('1 = 0', 'Expected refusal')" :
        L"INSERT INTO `LaunchCondition` (`Condition`, `Description`) VALUES "
        L"('UILevel = 2 AND OriginalDatabase ~= \"Z:\\request\\input.msi\"', 'Expected private staging')"));
    REQUIRE(!MsiGetSummaryInformationW(db, NULL, 5, &summary));
    REQUIRE(!MsiSummaryInfoSetPropertyW(summary, PID_TITLE, VT_LPSTR, 0, NULL, L"Installation Database"));
    REQUIRE(!MsiSummaryInfoSetPropertyW(summary, PID_TEMPLATE, VT_LPSTR, 0, NULL, L"x64;1033"));
    REQUIRE(!MsiSummaryInfoSetPropertyW(summary, PID_REVNUMBER, VT_LPSTR, 0, NULL,
        fail ? L"{095BB7B9-199D-407E-8AA3-82F197C98159}" : L"{7BF69F85-0DF7-4FBE-BBAF-A411F7AFC55A}"));
    REQUIRE(!MsiSummaryInfoSetPropertyW(summary, PID_PAGECOUNT, VT_I4, 200, NULL, NULL));
    REQUIRE(!MsiSummaryInfoSetPropertyW(summary, PID_WORDCOUNT, VT_I4, 0, NULL, NULL));
    REQUIRE(!MsiSummaryInfoPersist(summary));
    REQUIRE(!MsiCloseHandle(summary));
    REQUIRE(!MsiDatabaseCommit(db));
    REQUIRE(!MsiCloseHandle(db));
    REQUIRE(!MsiVerifyPackageW(path));
    return 0;
}

int wmain(int argc, WCHAR **argv)
{
    MsiSetInternalUI(INSTALLUILEVEL_NONE, NULL);
    REQUIRE(argc == 2);
    REQUIRE(MsiQueryProductStateW(PRODUCT) == INSTALLSTATE_UNKNOWN);
    if (!wcscmp(argv[1], L"build"))
    {
        REQUIRE(!build(L"C:\\FineWineMsiTest\\ok.msi", FALSE));
        REQUIRE(!build(L"C:\\FineWineMsiTest\\refuse.msi", TRUE));
        puts("msi-fixture: two databases ready");
    }
    else
    {
        REQUIRE(!wcscmp(argv[1], L"check"));
        REQUIRE(GetFileAttributesW(L"C:\\FineWineInput\\input.msi") == INVALID_FILE_ATTRIBUTES);
        puts("msi-fixture: no registered product or C: staging");
    }
    return 0;
}

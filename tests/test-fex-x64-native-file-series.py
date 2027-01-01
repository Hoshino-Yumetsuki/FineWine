# SPDX-License-Identifier: LGPL-2.1-or-later
"""Compile and run the Obelisk file-panel transport with an in-memory WSD peer."""
from pathlib import Path
import re
import runpy
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
SCRIPTS = ROOT / 'scripts/fex-x64'
ADAPTER = runpy.run_path(str(SCRIPTS / 'native-file-series.py'))
PANEL, = (ROOT / 'patches/runtime').glob('0056-*.patch')
DRIVER, = (ROOT / 'patches/fex-darwin/wine').glob('0021-*.patch')


class NativeFiles(unittest.TestCase):
    def test_adapt_win32_com_shell(self):
        projection = ADAPTER['adapt'](PANEL)
        self.assertEqual(tuple(re.findall(r'^\+\+\+ b/(.*)$', projection, re.M)), ADAPTER['FILES']['0056'])
        self.assertNotIn('winemac.drv"', projection)
        self.assertNotIn('FINEWINE_FILE_PANEL_ANSWER', projection)
        self.assertNotIn('FINEWINE_NATIVE_FILE_DIALOGS', projection)
        for token in ('mac_panel_get_file_name', 'show_mac_panel', 'mac_panel_abort', 'dos_paths( call.bytes',
                      'GetDesktopWindow()', 'FW_WSD_FILE_END', 'OBELISK_FILE_POLL', 'FW_WSD_FILE_BEGIN'):
            self.assertIn(token, projection)
        with tempfile.TemporaryDirectory() as folder:
            other = Path(folder) / 'runtime' / PANEL.name
            other.parent.mkdir()
            for body in ('', PANEL.read_text() * 2, PANEL.read_text().replace('begin.request', 'badfield')):
                other.write_text(body)
                with self.assertRaises(ValueError):
                    ADAPTER['adapt'](other)

    def test_socket_lifetime_and_selection_boundaries(self):
        with tempfile.TemporaryDirectory() as folder:
            work = Path(folder)
            header = PANEL.read_text().split('+++ b/dlls/winemac.drv/filepanel.h\n', 1)[1].split('diff --git', 1)[0]
            (work / 'filepanel.h').write_text(''.join(l[1:] for l in header.splitlines(True) if l.startswith('+')))
            section = DRIVER.read_text().split('+++ b/dlls/wineobelisk.drv/unixlib.h\n', 1)[1].split('diff --git', 1)[0]
            wire = ''.join(l[1:] for l in section.splitlines(True) if l.startswith('+'))
            src = TEST.replace('/* params */', wire[wire.index('enum { OBELISK_FILE_POLL'):])
            subprocess.run(['cc', '-std=c11', '-Wall', '-Werror', '-pthread', '-I', SCRIPTS, '-I', work,
                            '-x', 'c', '-', '-o', 'test'], cwd=work, input=src, text=True, check=True)
            subprocess.run([work / 'test'], cwd=work, timeout=6, check=True)


TEST = r'''
#define _POSIX_C_SOURCE 200809L
#include <assert.h>
#include <stdint.h>
#include <time.h>
#include <pthread.h>
#include <string.h>
#include "finewine-file.h"
#define FALSE 0
#define TRUE 1
#define STATUS_SUCCESS 0
#define STATUS_UNSUCCESSFUL 1
#define STATUS_INVALID_PARAMETER 2
#define STATUS_NOT_SUPPORTED 3
#define WSD_MAX_PAYLOAD 4096u
#define WSD_MAX_WINDOWS 16u
#define C_ASSERT(c) _Static_assert(c,#c)
#define ARRAY_SIZE(a) (sizeof(a)/sizeof(*(a)))
#define max(a,b) ((a)>(b)?(a):(b))
typedef unsigned int UINT;
typedef uint64_t UINT64;
typedef int BOOL, NTSTATUS;
/* params */
static UINT fw_wsd_caps, begins, ends, refuse;
static BOOL wsd_send(UINT type, const void *data, UINT len, const void *extra, UINT size, int fd);
#include "obelisk-file.h"
static void respond(UINT64 token, UINT status, UINT filter, const char *paths, UINT len)
{
    char buf[WSD_MAX_PAYLOAD];
    struct fw_file_event ev = {token, status, filter};
    assert(sizeof(ev)+len<=sizeof(buf));
    memcpy(buf,&ev,sizeof(ev));
    if (len) memcpy(buf+sizeof(ev),paths,len);
    file_event(buf,sizeof(ev)+len);
}
static BOOL wsd_send(UINT type, const void *data, UINT len, const void *extra, UINT size, int fd)
{
    const struct fw_file *key=data;
    assert(len==sizeof(*key) && key->token && fd==-1);
    if (type==FW_WSD_FILE_END) { assert(!extra && !size); ++ends; return TRUE; }
    assert(type==FW_WSD_FILE_BEGIN && extra && size==sizeof(struct macdrv_file_panel_request));
    ++begins;
    respond(key->token,refuse ? FW_FILE_FAILED : FW_FILE_SHOWN,0,NULL,0);
    return TRUE;
}
int main(void)
{
    static const char one[]=FW_FILE_ROOT "/a.txt\0";
    static const char two[]=FW_FILE_ROOT "/a.txt\0" FW_FILE_ROOT "/b.txt\0";
    static const char escape[]=FW_FILE_ROOT "/../other\0";
    static const char prefix[]=FW_FILE_ROOT "2/file\0";
    static const char empty[]=FW_FILE_ROOT "//x\0";
    struct macdrv_file_panel_request req={.size=sizeof(req), .filter_count=2};
    struct obeliskdrv_file_call a={.op=FW_WSD_FILE_BEGIN, .size=sizeof(req)}, b;
    memcpy(a.bytes,&req,sizeof(req));
    assert(obeliskdrv_file(&a)==STATUS_NOT_SUPPORTED && !begins);
    fw_wsd_caps=FW_WSD_CAP_FILE;
    refuse=1;
    assert(obeliskdrv_file(&a) && !a.token && ends==1);
    assert(file_paths_valid(one,sizeof(one),0));
    assert(!file_paths_valid(one,sizeof(one)-1,0));
    assert(!file_paths_valid(two,sizeof(two),0));
    assert(file_paths_valid(two,sizeof(two),1));
    assert(!file_paths_valid(escape,sizeof(escape),0));
    assert(!file_paths_valid(prefix,sizeof(prefix),0));
    assert(!file_paths_valid(empty,sizeof(empty),0));
    refuse=0; b=a;
    assert(!obeliskdrv_file(&a) && !obeliskdrv_file(&b) && a.token && b.token && a.token!=b.token);
    a.op=b.op=OBELISK_FILE_POLL;
    assert(!obeliskdrv_file(&a) && a.status==FW_FILE_SHOWN);
    respond(a.token,FW_FILE_CHOSEN,1,one,sizeof(one));
    respond(a.token,FW_FILE_CANCELLED,0,NULL,0);
    assert(!obeliskdrv_file(&a) && a.status==FW_FILE_CHOSEN && a.filter==1);
    assert(a.size==sizeof(one) && !memcmp(a.bytes,one,sizeof(one)));
    a.op=FW_WSD_FILE_END;
    assert(!obeliskdrv_file(&a) && ends==2 && a.status==FW_FILE_CHOSEN);
    respond(a.token,FW_FILE_CHOSEN,0,one,sizeof(one));
    assert(!obeliskdrv_file(&b) && b.status==FW_FILE_SHOWN);
    respond(b.token,FW_FILE_CHOSEN,2,one,sizeof(one));
    assert(!obeliskdrv_file(&b) && b.status==FW_FILE_CANCELLED);
    file_disconnect();
    assert(!obeliskdrv_file(&b) && b.status==FW_FILE_CANCELLED);
    return 0;
}
'''

if __name__ == '__main__':
    unittest.main()

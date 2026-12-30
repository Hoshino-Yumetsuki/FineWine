"""Offline protocol checks: python3 -IB tests/runtime/fex-x64-cross-test.py"""
# SPDX-License-Identifier: LGPL-2.1-or-later

import runpy
import unittest
from pathlib import Path

probe = runpy.run_path(str(Path(__file__).with_name('fex-x64-cross.py')))
check_wsd = probe['check_wsd']
check_submission = probe['check_submission']
RECTS = [(40, 60, 240, 140), (300, 260, 320, 200)]
HWND = 65626
SUBMITTED = (b'fex-x64-cross: phase=0 rect=40,60 240x140\r\n'
             b'fex-x64-cross: phase=1 rect=300,260 320x200\r\n'
             b'fex-x64-cross: SUBMITTED parent=216 child=296 hwnd=65626 phases=2 destroyed=1\r\n')

# Condensed cross-2 trace with deliberate slot collisions added. Cocoa frame
# sizes are points; child layouts and buffer sizes are physical pixels.
HOST = b'''wsd: client 84017: window 1 64x48 px style 0x50
wsd: client 84017: window 2 640x480 px style 0x50
wsd: window 2 [show]: visible=1 frame=(80,652 320x240) presented=0 overlay_presented=0
wsd: window 2 shown by macOS
'''
DECOY = b'''wsd: client 84023: window 1 80x48 px style 0x50
wsd: client 84023: window 2 96x48 px style 0x50
wsd: window 2 [show]: visible=1 frame=(12,780 48x24) presented=0 overlay_presented=0
wsd: window 2 shown by macOS
'''
IMAGES = b'''neptune unixlib wsi (wsd): initialized for wsd window 65626 (3 images, 240x140, swapchain 1)
wsd: client 84023: buffer 2147483664 240x140 stride 960 fmt 2 mapped 147456 bytes (no copy)
wsd: window 2: overlay plane created
'''
LAYOUT = b'wsd: window 2: overlay at px (40,60 240x140)\n'
ATTACH = b'wsd: window 2: child 65626 attached, owner 84017 presenter 84023\n'
FIRST = b'''wsd: window 2 [show+1s]: visible=1 frame=(80,652 320x240) presented=1 overlay_presented=11
wsd: window 2 [show+1s]: visible=1 frame=(12,780 48x24) presented=1 overlay_presented=0
wsd: window 2 [show+1s]: visible=1 frame=(80,652 320x240) presented=1 overlay_presented=14
'''
MOVE = b'wsd: window 2: overlay at px (300,260 320x200)\n'
REARM = b'wsd: window 2 [show]: visible=1 frame=(80,652 320x240) presented=1 overlay_presented=18\n'
SECOND = b'wsd: window 2 [show+1s]: visible=1 frame=(80,652 320x240) presented=1 overlay_presented=32\n'
DETACH = b'wsd: window 2: child 65626 detached after 36 shown\n'
DECOY_EXIT = b'wsd: window 2 [destroy]: visible=1 frame=(12,780 48x24) presented=1 overlay_presented=0\n'
PRESENTER_EXIT = b'wsd: client 84023 disconnected\n'
HOST_EXIT = b'wsd: window 2 [destroy]: visible=1 frame=(80,652 320x240) presented=1 overlay_presented=0\n'
OWNER_EXIT = b'wsd: client 84017 disconnected\n'
START = HOST + DECOY + IMAGES + LAYOUT + ATTACH + FIRST
END = DETACH + DECOY_EXIT + PRESENTER_EXIT + HOST_EXIT + OWNER_EXIT
GOOD = START + MOVE + REARM + SECOND + END


class CrossTests(unittest.TestCase):
    def reject(self, old, new, reason):
        # Change one known record in an otherwise passing trace. An unrelated
        # parse failure or a no-op substitution must not satisfy a negative test.
        self.assertEqual(GOOD.count(old), 1, old)
        self.assertNotEqual(old, new)
        with self.subTest(record=old, replacement=new), self.assertRaisesRegex(ValueError, reason):
            check_wsd(GOOD.replace(old, new), RECTS, HWND)

    def test_two_phases_and_real_child_handle(self):
        hwnd = check_submission(SUBMITTED, RECTS)
        self.assertEqual(hwnd, HWND)
        route = check_wsd(GOOD, RECTS, hwnd)
        self.assertEqual((route.owner, route.presenter, route.slot, route.shown), (84017, 84023, 2, 36))
        # The host and producer sockets can report movement in either order.
        check_wsd(START + REARM + MOVE + SECOND + END, RECTS, hwnd)
        check_wsd(GOOD.replace(b'40,60', b'0,0'), [(0, 0, 240, 140), RECTS[1]], hwnd)
        check_wsd(GOOD.replace(ATTACH, b'Wine: partial line ' + ATTACH), RECTS, hwnd)
        check_wsd(GOOD.replace(b'320x240', b'640x480').replace(b'48x24', b'96x48'), RECTS, hwnd)

    def test_stationary(self):
        check_wsd(START + END.replace(b'36 shown', b'18 shown'), RECTS[:1], HWND)

    def test_submission_is_not_compositor_evidence(self):
        for old, new in ((b'child=296', b'child=216'), (b'hwnd=65626', b'hwnd=2'), (b'40,60', b'0,0'),
                         (b'phases=2', b'phases=1'), (b'destroyed=1', b'destroyed=0')):
            with self.subTest(old=old), self.assertRaises(ValueError):
                check_submission(SUBMITTED.replace(old, new), RECTS)
        shown = b'neptune unixlib wsi (wsd): 60 presents (36 shown events), window 65626\n'
        self.reject(ATTACH, shown, 'child attach')
        self.reject(SECOND, shown, 'two new overlay')

    def test_rejected_requests_are_fatal(self):
        for failure in (b'wsd: client 84023: request 18 failed with -2',
                        b'wsd: client 84023: request 1180106754 failed with -16',
                        b'0128:err:obelisk:handle_event wsd rejected request 1180106753: -22',
                        b'WSI init failed', b'no wsd window for hwnd 0x1005a'):
            self.reject(ATTACH, ATTACH + failure + b'\n', 'presentation rejected')

    def test_matching_owner_presenter_and_hwnd(self):
        self.reject(ATTACH, ATTACH * 2, 'child attach')
        self.reject(b'owner 84017', b'owner 84023', 'presenting client')
        self.reject(b'owner 84017', b'owner 84000', 'same-slot collision')
        self.reject(b'presenter 84023', b'presenter 84000', 'presenting client')
        self.reject(b'84023: buffer', b'84017: buffer', 'presenting client')
        self.reject(b'2147483664', b'1', 'presenting client')
        self.reject(b'window 65626 (3', b'window 2 (3', 'route mismatch')
        self.reject(b'child 65626 attached', b'child 65627 attached', 'route mismatch')
        with self.assertRaisesRegex(ValueError, 'route mismatch'):
            check_wsd(GOOD, RECTS, HWND + 1)

    def test_collision_is_mandatory_and_never_the_target(self):
        self.reject(DECOY, b'', 'same-slot collision')
        self.reject(b'84017: window 1', b'84017: window 3', 'same-slot collision')
        self.reject(b'84023: window 2', b'84023: window 3', 'same-slot collision')
        self.reject(HOST, HOST.replace(b'shown by macOS', b'not shown by macOS'), 'unambiguous shown host')
        self.reject(SECOND, SECOND.replace(b'320x240', b'48x24'), 'overlay on a decoy')
        self.reject(MOVE, MOVE.replace(b'window 2:', b'window 1:'), 'overlay layout')
        self.reject(ATTACH, ATTACH.replace(b'window 2:', b'window 1:'), 'route mismatch')
        self.reject(DECOY, DECOY + b'wsd: client 99: window 2 64x64 px style 0x10\n', 'same-slot collision')
        self.reject(b'window 2: overlay plane created', b'window 1: overlay plane created', 'wrong slot')
        self.reject(SECOND, SECOND + SECOND.replace(b'window 2', b'window 1'), 'unrelated window')
        self.reject(SECOND, SECOND + b'wsd: window 2: overlay plane created\n', 'overlay plane creation')

    def test_require_fresh_evidence_after_move(self):
        self.reject(b'300,260', b'40,60', 'geometry')
        self.reject(b'320x200', b'640x480', 'geometry')
        self.reject(FIRST, b'', 'two new overlay')
        self.reject(SECOND, SECOND.replace(b'presented=1 ', b'presented=0 '), 'two new overlay')
        self.reject(REARM, b'', 'counter at move')
        self.reject(REARM, REARM.replace(b'=18', b'=9'), 'counter at move')
        self.reject(SECOND, SECOND.replace(b'=32', b'=19') * 2, 'two new overlay')
        self.reject(SECOND, SECOND.replace(b'overlay_presented', b'overlay_zero'), 'incomplete wsd')
        self.reject(b'overlay_presented=14', b'overlay_presented=10', 'counter regressed')
        self.reject(REARM, REARM * 2, 'counter at move')
        self.reject(SECOND, SECOND.replace(b'overlay_presented=32', b'overlay_presented=18'), 'two new overlay')

    def test_matching_explicit_detach_and_ordered_destruction(self):
        self.reject(DETACH, b'', 'child detach')
        self.reject(DETACH, DETACH * 2, 'child detach')
        self.reject(b'child 65626 detached', b'child 65627 detached', 'route mismatch')
        self.reject(DETACH, DETACH.replace(b'window 2:', b'window 1:'), 'route mismatch')
        self.reject(b'36 shown', b'0 shown', 'zero shown')
        self.reject(b'36 shown', b'31 shown', 'detach count')
        self.reject(DETACH + DECOY_EXIT, DECOY_EXIT + DETACH, 'decoy destruction')
        self.reject(PRESENTER_EXIT + HOST_EXIT, HOST_EXIT + PRESENTER_EXIT, 'decoy destruction')
        self.reject(HOST_EXIT, HOST_EXIT.replace(b'overlay_presented=0', b'overlay_presented=1'), 'outside')
        self.reject(HOST_EXIT, b'', 'host destruction')
        self.reject(PRESENTER_EXIT, b'', 'presenter disconnect')
        self.reject(END, PRESENTER_EXIT + DETACH + DECOY_EXIT + HOST_EXIT + OWNER_EXIT, 'outside live')


if __name__ == '__main__':
    unittest.main()

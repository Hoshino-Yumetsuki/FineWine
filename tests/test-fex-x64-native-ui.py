#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Offline mac-look capture checks. No Wine, screen, or saved screenshots needed."""

from pathlib import Path
import runpy
import struct
import unittest


probe = runpy.run_path(str(Path(__file__).parent / 'runtime/fex-x64-native-ui.py'))
check_bitmap = probe['check_control_bitmap']
WIDTH, HEIGHT = 464, 298
DARK, LIGHT = b'\x42\x42\x42\xff', b'\xff' * 4
YELLOW = b'\x00\xcc\xff\xff'  # BGR, reserved
# Sample glyph origins, independent of the checker's rectangles.
TEXT = {'Cancel': (43, 24), 'Install': (145, 24), 'Checked': (36, 58), 'Unchecked': (150, 58),
        'Mixed': (270, 58), 'Radio on': (36, 84), 'Radio off': (150, 84), 'Group': (24, 109),
        'Some text': (21, 225), 'First choice': (195, 226)}


def pixel(x, y):
    return 54 + ((HEIGHT - y - 1) * WIDTH + x) * 4


def capture(face=DARK, accent=YELLOW, ink=LIGHT, omit=None):
    bmp = bytearray(54) + face * (WIDTH * HEIGHT)
    struct.pack_into('<2sIHHIIiiHHI', bmp, 0, b'BM', len(bmp), 0, 0, 54, 40, WIDTH, HEIGHT, 1, 32, 0)
    for y in range(16, 42):
        bmp[pixel(116, y):pixel(206, y)] = accent * 90
    for label, (x, y) in TEXT.items():
        if label == omit:
            continue
        # Four H-shaped glyphs, on the local fill (not necessarily the window color).
        fill = accent if label == 'Install' else face
        for dy in range(9):
            stroke = ink * 4 if dy == 4 else ink + fill * 2 + ink
            bmp[pixel(x, y + dy):pixel(x + 24, y + dy)] = (stroke + fill * 2) * 4
    return bmp


class ControlBitmapTests(unittest.TestCase):
    def test_dark_nonblue_accent_and_light_unstyled(self):
        self.assertEqual(check_bitmap(capture()), (b'424242', b'00ccff'))
        self.assertEqual(check_bitmap(capture(LIGHT, LIGHT, DARK)), (b'ffffff', b'ffffff'))

    def test_missing_one_label_with_other_text_and_fills_intact(self):
        for label in TEXT:
            with self.subTest(label=label), self.assertRaisesRegex(ValueError, f"'{label}'.*high-contrast"):
                check_bitmap(capture(omit=label))

    def test_faint_strokes_and_solid_blocks_are_not_text(self):
        with self.assertRaisesRegex(ValueError, 'Cancel.*high-contrast'):
            check_bitmap(capture(ink=b'\x50\x50\x50\xff'))
        bmp = capture(omit='Checked')
        for y in range(58, 68):
            bmp[pixel(16, y):pixel(30, y)] = (DARK + LIGHT) * 7  # check mark area
            bmp[pixel(43, y):pixel(75, y)] = LIGHT * 32
        with self.assertRaisesRegex(ValueError, 'Checked.*high-contrast'):
            check_bitmap(bmp)

    def test_transparent_glyph_or_background_pixel(self):
        for x, y, alpha in [(43, 24, 0), (0, 0, 254)]:
            bmp = capture()
            bmp[pixel(x, y) + 3] = alpha
            with self.subTest(alpha=alpha), self.assertRaisesRegex(ValueError, 'opaque'):
                check_bitmap(bmp)

    def test_incomplete_rows_even_with_matching_file_size(self):
        bmp = capture()[:-4 * WIDTH]
        struct.pack_into('<I', bmp, 2, len(bmp))
        with self.assertRaisesRegex(ValueError, 'complete'):
            check_bitmap(bmp)

    def test_wrong_pixel_offset_depth_or_compression(self):
        for offset, value in [(10, 50), (28, 24), (30, 3)]:
            bmp = capture()
            bmp[offset] = value
            with self.subTest(offset=offset), self.assertRaisesRegex(ValueError, 'BI_RGB'):
                check_bitmap(bmp)


class PickerEvidence(unittest.TestCase):
    def test_requires_matching_host_and_guest_evidence(self):
        ownerless = b'wsd: client 17: native font panel shown owned=0\n'
        sheet = b'wsd: client 17: native font panel shown owned=1\n'
        output = (b'ownerless=1 tenths=180 dpi=96 type=0x2400\r\nowned=0 enabled=1 pumped=1 error=0\r\n'
                  b'fex-x64-font-picker: PASS\r\n')
        verify = probe['verify_font_picker']
        verify(ownerless + sheet, output, 180)
        for log in (b'', ownerless, sheet + ownerless, ownerless + sheet * 2,
                    ownerless + sheet.replace(b'17', b'18'), ownerless + sheet + b'FineWine font: fallback'):
            with self.subTest(log=log), self.assertRaises(ValueError):
                verify(log, output, 180)
        for bad in (output.replace(b'180', b'120'), output.replace(b'pumped=1', b'pumped=0'), b''):
            with self.subTest(output=bad), self.assertRaises(ValueError):
                verify(ownerless + sheet, bad, 180)


if __name__ == '__main__':
    unittest.main()

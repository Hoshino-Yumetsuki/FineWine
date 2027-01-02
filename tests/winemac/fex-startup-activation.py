#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Verify the real startup, focus and display branches with synthetic events.

Usage: fex-startup-activation.py PREPARED_WSD_DIR EXPORTED_WINE_SOURCE
No window server or device is started; link only the Foundation test harness.
"""

from pathlib import Path
import subprocess
import sys
import tempfile


def cut(s, a, b):
    assert s.count(a) == 1, (a, s.count(a))
    i = s.index(a)
    return s[i : s.index(b, i)]


def fun(s, a):
    return cut(s, a, "\n}") + "\n}\n"


def run(*args):
    return subprocess.check_output(
        args, stderr=subprocess.STDOUT, timeout=45, text=True
    )


def check(root, guest_root, folder):
    code = (root / "wsd.m").read_text()
    overlay = (root / "FineWineShaderOverlay.h").read_text()

    def out(name, s):
        (folder / name).write_text(s)

    istrial = "static BOOL fw_watch_start_activation(" in code
    assert istrial, "expected the startup activation adapter in this WSD"
    out(
        "keys.inc", cut(code, "- (BOOL)canBecomeKeyWindow {", "/* AppKit can constrain")
    )
    out("shown.inc", fun(code, "- (BOOL)shown {"))
    # Older prepared hosts have neither the pending state nor deferred focus.
    dock_pending = "clientDockPending" in code
    if dock_pending:
        # Exercise the ordering gate and focus consumption, not AppKit's z-order.
        order = cut(
            code,
            "- (void)orderInFront:(BOOL)activate {",
            "  NSWindow *front = [NSApp windowWithWindowNumber:",
        )
        out("order.inc", order.split("\n", 1)[1])
        out(
            "dock.inc",
            fun(code, "- (BOOL)clientDockPending {")
            + fun(code, "- (void)hideSoon {")
            + fun(code, "- (void)windowDidDeminiaturize:(NSNotification *)n {"),
        )
    out(
        "watch.inc",
        (
            '#include "FineWineActivation.inc"\n'
            + cut(
                overlay,
                "static BOOL overlay_transitioning(",
                "static BOOL go_to_sleep(",
            )
            + fun(
                code,
                "static BOOL fw_watch_start_activation(WsdWindow *w, BOOL showing) {",
            )
        )
        if istrial
        else "",
    )
    input_source = '#import "FineWineGameInput.h"' in code
    if input_source:
        header = (root / "FineWineGameInput.h").read_text()
        out("input.inc", fun(header, "static BOOL fw_game_has_key_plane(void)"))
    out(
        "route.inc",
        cut(code, "  case WSD_WINDOW_SHOW: {", "  case WSD_WINDOW_FULLSCREEN: {")
        + cut(code, "  case WSD_WINDOW_FOCUS: {", "  case WSD_SCREEN_SAVER: {"),
    )
    out(
        "activate.inc",
        fun(code, "- (void)applicationDidBecomeActive:(NSNotification *)n {"),
    )
    out(
        "display.inc",
        fun(code, "static WsdScale scale_for_mode(")
        + fun(code, "static WsdScale scale_at(")
        + fun(code, "static BOOL update_display(WsdClient *joining, BOOL refit) {")
        + fun(code, "static BOOL screens_changed(void) {")
        + fun(
            code,
            "static void set_display_mode(WsdClient *client, uint32_t width, uint32_t height) {",
        ),
    )
    # The separate mode ACK probe is the actual guest dispatch case with stubbed Win32 callbacks.
    guest = (guest_root / "dlls/wineobelisk.drv/obelisk.c").read_text()
    out(
        "guest.inc",
        cut(guest, "    case WSD_EV_DISPLAY:\n", "    case WSD_EV_ERROR:\n"),
    )
    for token in ("struct wsd_hello_reply {", "struct wsd_display_mode {"):
        assert cut((root / "wsd_protocol.h").read_text(), token, "};") == cut(
            (guest_root / "dlls/wineobelisk.drv/wsd_protocol.h").read_text(),
            token,
            "};",
        )
    test = folder / "synthetic"
    run(
        "/usr/bin/clang",
        "-arch",
        "arm64",
        "-fobjc-arc",
        "-Wall",
        "-Wextra",
        "-Werror",
        "-Wno-unused-parameter",
        "-fno-modules",
        "-DTRIAL=" + str(int(istrial)),
        "-DRESYNC=0",
        "-DGAME_INPUT=" + str(int(input_source)),
        "-DDOCK_PENDING=" + str(int(dock_pending)),
        "-I",
        folder,
        "-I",
        root,
        "-o",
        test,
        Path(__file__).with_suffix(".m"),
        "-framework",
        "Foundation",
    )
    deps = run("/usr/bin/otool", "-L", test)
    libs = {
        line.strip().split(" (")[0].split("/")[-1] for line in deps.splitlines()[1:]
    }
    assert libs <= {
        "Foundation",
        "libSystem.B.dylib",
        "libobjc.A.dylib",
        "CoreFoundation",
    }, deps
    print(root.name, "dependencies:", ", ".join(sorted(libs)), flush=True)
    print(run(test), end="", flush=True)


if __name__ == "__main__":
    if len(sys.argv) != 3 or not __debug__:
        sys.exit(__doc__)
    with tempfile.TemporaryDirectory() as work:
        check(
            Path(sys.argv[1]).resolve(strict=True),
            Path(sys.argv[2]).resolve(strict=True),
            Path(work),
        )

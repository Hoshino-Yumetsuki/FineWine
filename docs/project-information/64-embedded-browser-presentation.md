# 64. Embedded browser presentation in a layered window

> **Status (2026-12-24):** Tested on Apple Silicon, macOS 27.2, Wine 12.0-rc1
> and DXMT, using an isolated runtime and disposable prefixes. Also tested Vulkan
> presentation and layer state on MoltenVK and KosmicKrisp. No gameplay benchmarks.

## Two separate failures

A WPF launcher created a visible, full-opacity native window. The WPF surface
was mostly transparent by design. The page belonged to a WebView2 child of a
window in the host process. The browser log showed `DCompositionCreateDevice3`
returning `E_NOTIMPL`. `--disable-direct-composition` alone did not prevent the
forced software fallback from using that same API.

Disabling `ForceSWDCompWhenDCompFallbackRequired` let ANGLE request a swap
chain, but DXMT refused the GPU process's request for the browser process's
HWND. With `--in-process-gpu` as well, the browser owned both the swap chain
and its child HWND. `+win` showed the correct monitor rectangle, and the Metal
drawables were presented. Neither fact proved that they were on screen.

The root HWND was still in another process. In `macdrv_client_surface_update`,
`get_win_data(toplevel)` looks up local data, so the view had no superview.
Exporting its backing layer alone also failed: AppKit had not assembled the
Metal sublayer for a detached view. Patch 0190 puts the Metal layer into an
explicit Core Animation root. The host spans the window; the exported root
carries the child offset and size in points. Wine's existing client-surface
updates drive geometry changes and detach. Ordinary game swap chains do not
need this path. Patch 0191 selects the browser rendering path through the
loaded engine, not the launcher's identity. `FINEWINE_CHROMIUM_FLAGS=none`
disables the automatic browser switches.

## How to distinguish rendering from presentation

On this Mac, the host's own window snapshot omitted the other process's layer.
A native two-process test showed the same result with a solid rectangle. The
rectangle took hits only inside its bounds and stopped taking them when its
process exited. A local control rectangle remained. A diagnostic preview of
the browser's own exported context showed the home page and the changed list
after selecting another information tab. The local build has no preview or
screen capture. With that build and no browser overrides, the real launcher
in the cloned prefix hosted the browser's 2560 × 1520 surface. Four points
inside the page hit the host and two outside did not. Query at the host's
position in the window stack: windows above it can otherwise mask every hit.

Run the `webview-flags` and `d3d11-host` sections of
`scripts/test-finewine-runtime.sh` in a graphical session. The latter uses an
opaque strip to identify a transparent host, then samples window ownership at
fixed points without moving the pointer. The masks should be `0 1 6 0 6 0`:
hidden, visible, moved and enlarged, hidden, shown, destroyed. The old driver
passed back-buffer readback but never got past the initial zero. For a manual
check, open an embedded browser with no extra browser arguments, verify the
page fills only its client area, and switch tabs. A successful `Present` or a
host-only screenshot is not a substitute for checking the child.

## A second presentation defect: transparent pixels appeared black

Once the page was visible, its rounded corners had black tips. The Windows
region was empty of clipping instructions, and the browser had already drawn
its own shape. DXMT's present shader kept the source alpha, but its presenter
set every Metal layer to opaque. The Mac driver also gave the layer a black
background. Both have to change for transparent pixels to show through.
This is a presenter and window policy problem, not a limitation of Metal.

`WS_EX_LAYERED` alone is ambiguous, as is `ULW_ALPHA`. A window can supply
only a `SourceConstantAlpha`. Patch 0192 passes `AC_SRC_ALPHA` from the
blend function to winemac in a private driver flag after Win32 validation.
A second flag preserves the current mode for position-only updates.
Only a per-pixel source or the existing DWM blur-behind request enables the
window override. Whole-window opacity is applied once, to the window. A
per-pixel host keeps its own surface behind the child, including its shadow;
a blur-only host still omits its opaque GDI background. No corner radius is
inferred. The layer remembers the presenter's opaque setting for when the
window stops asking for blending.

A detached Metal view cannot inspect the host's `NSWindow`. Winemac publishes
changes of source mode as an HWND property. Exported DXMT layers and Wine's
existing offscreen Metal swap chains subscribe by context ID before reading
that property and the DWM marker. The host notifies them on attachment and
mode changes. A notification contains no policy data: the renderer reads its
own Wine server. Detach cancels the subscription. No per-frame readback or
property polling is involved. This does not implement new kinds of foreign
swap chains, or recover alpha an upstream renderer has discarded.

### Three independent checks

- The runtime tests read back four zero-alpha corners and an opaque center.
  They also switch a live host from per-pixel alpha to constant-only alpha
  and back. The trace of the same layer must show both its opaque bit and
  background alpha changing from 0 to 1 to 0. This runs locally and across
  processes. Window hits still test only geometry: even a fully transparent
  Metal pixel can take a hit.
- `tests/winemac/run-metal-alpha.sh <patched Wine tree>` builds the actual
  layer and view methods and presents a known pattern. It samples only its
  own test window. With blending, the corners, half-transparent side and
  center measured 0, 128 and 255. Ordinary and constant-only modes measured
  255 at all six points. With the 0191 driver, the per-pixel case also
  measured 255 at all six points. The test exercises DWM, reset, and a presenter
  reasserting opacity after the window selected its mode.
- In a browser-local diagnostic preview, the four extreme pixels of the
  embedded page went from opaque black to alpha 0. The edge inside the arc
  and the page interior were still opaque. The preview is not in the patch.

### Vulkan scope

The ordinary opaque `vulkan-upscale.c` window presented on both drivers. A
separate local probe targeted a layered top-level HWND in another process.
It requested the advertised post-multiplied mode on MoltenVK and premultiplied
mode on KosmicKrisp. Both kept presenting as the host switched alpha modes.
The Metal background alpha changed from 0 to 1 to 0, and the presenter’s
non-opaque choice survived. These were layer-state checks, not measurements
of the final Vulkan pixel values or a test of foreign child HWND support.

## An unresponsive window during restore (2026-12-25)

A download made a separate host-side problem easier to reproduce. With the
installed runtime through 0191 and MSync enabled, the launcher minimized but
would not come back on a macOS reopen request. Files kept changing and the
host and browser HWNDs answered `WM_NULL`. Neither proved that AppKit was
processing events. The top-level window stayed iconic at `(-32000,-32000)`.

A sample of the host showed `WineContentView.viewWillDraw` eagerly updating a
pending OpenGL context. For an attached context, `macdrv_update_opengl_context`
called `OnMainThread` from the main thread and waited for its own run loop.
Running the request inline failed on the second restore: AppKit was attaching
a latent view in `CGLSetSurface` while the WineD3D command thread resized the
backing surface in `CGLSetParameter`. Both were stuck in the OpenGL renderer.
The WebView2 Metal layer was not the blocked thread.

Patch 0194 promotes pending contexts to the active list and sets `needsUpdate`.
The existing make-current or flush path consumes it on the GL thread, just as
for an already visible view. AppKit work still goes to the main thread. No
change to the global dispatch helper, download code or browser flags is needed.

`tests/winemac/run-pending-gl.sh <patched Wine tree>` exercises the driver’s
redraw and flush methods with stand-in contexts. It fails on the original
synchronous call and checks that both kinds of pending context are handled
on the next flush. For an end-to-end check, resume a download in a disposable
prefix, use the page's minimize button, then activate and reopen the macOS
application. Check that writes continue while minimized, the native page
reappears, the host and browser respond, and the pause button stops writes.
Five cycles passed on 0191 with just this change and four on the signed
runtime through 0194, with a pause at the end of each run.

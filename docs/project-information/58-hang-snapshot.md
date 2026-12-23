# 58 — Hang snapshot: naming the code a frozen x64 program spins in

> **Status (2026-12-23).** Version 5 also names the object a loop is stuck on (`--names`), and has done so on
> the frozen game: `MonoAdvancedTrail`. What is known about that freeze is now in
> [62](62-genshin-trail-freeze.md); the section below is the working log up to that capture.
>
> **Status (2026-12-13).** Tool, build hook, capture script and runtime check written; checked
> against a test program (`tests/runtime/hang-target.c`), MSync on and off. It had not
> yet run on the frozen Genshin Impact it was made for (it has since).

## Why

A tester's Genshin Impact (CN, HoYoPlay, runtime `finewine-12.0-rc1-1` with patches to 0147) freezes for good
about a minute after entering the world, with the ABC input source as well as Pinyin. Their macOS
`sample` of the frozen game showed:

- the game's Windows main thread (created right after the Cocoa main thread) at 100%: all 2257
  samples in FEX's generated code, about 3% in the FEX dispatcher (`xtajit64.dll`), no system
  calls at all;
- every other thread waiting normally (condition variables, sleep loops, I/O completion ports),
  and the Wine server idle;
- the game's `output_log.txt` ending 04:59:16.8, about 2 s after Rewired's input maps load. The
  2026-12-08 report had the same timing.

So the main thread loops in the game's own x64 code. `sample` cannot say where: it sees host
ARM64 addresses in FEX's code cache, not x64 ones. (The tester's lead, `d3d12.dll` unloaded at
368058.6, came from Wine process `01d0`, the in-game browser's GPU process "CrGpuMain" probing
Direct3D 12 about 1:45 after the freeze. The game was Wine process `080c`.)

## The tool

`runtime-extras/hang-snapshot/hang-snapshot.c` builds into
`<runtime>/lib/finewine/hang-snapshot/x86_64-windows/finewine-hang-snapshot.exe`
(`scripts/build-hang-snapshot.sh`, run by `build-finewine-runtime.sh`). Run in the frozen
program's prefix, it:

1. picks the process (a pid, a file name, or `--busiest`: most threads, not one of Wine's own);
2. reads its modules (Toolhelp) and threads (with their names);
3. 20 times, 100 ms apart, stops each thread in turn (`SuspendThread` from a worker with a 3 s
   timeout), reads its x64 registers (`GetThreadContext`), the code around RIP, 64 bytes at every
   register that points to memory and the top 16 KB of its stack, and lets it go;
4. reports busy threads first (with every sample), then the whole code of the functions they
   were in, then threads waiting with a timeout, threads it could not stop, every thread's first
   sample, and the module list.

Under FEX, an x64 tool's `GetThreadContext` on another ARM64EC process's emulated thread gives
that thread's x64 registers (FEX 0004 lets loops be stopped).

**Busy or waiting.** Wine on macOS cannot report another process's per-thread processor time
(`get_thread_times` is Linux-only). A waiting thread is stopped inside a system call, in
`ntdll.dll` or `win32u.dll`. So a thread counts as busy when it was stopped outside those at least
once. A thread always in system call code whose registers changed is a wait with a timeout that
comes round again (a sleep loop): version 1 counted those as busy, which filled the first Genshin
report with 20 waiting threads; version 2 lists them in a short section of their own. Its instruction pointer
alone does not tell: FEX stops a thread only at certain points of its generated code, so the test
loop was seen at the top of the loop 20 times out of 20.

**Stacks** are a scan: stack words that point into a module's executable pages, just after a call
instruction (`E8 rel32`, or `FF /2` with any ModRM form, with or without REX). It is not an unwind,
so an old return address can show up; the call check keeps most noise out. Addresses get
`module+offset`, plus the nearest export before them when it is close (labelled "nearest export
before it" when it is more than 0x200 bytes away).

For busy threads the report also gives every distinct stack with counts and 256 bytes of code
around RIP, then **each sample** (version 2): the registers, 512 bytes of stack from rsp (a loop's
local variables live there) and 64 bytes at each register that points to memory, all read while
the thread was stopped. A sample identical to the one before is one line. Comparing samples shows
which values a loop changes (a counter, an index, a list's size) and which it never does (the
value its exit waits for).

**Whole functions** (version 2). For every place a busy thread was stopped, and the two nearest
return addresses of each stack, the report writes out the whole function's code, up to 32 KB each
and 24 functions. Bounds come from the module's unwind table (`.pdata`, read from the running
process; a function in several pieces is followed to its first piece). A leaf function (no calls,
no stack of its own) has no unwind entry, so it is taken as the gap between the entries before
and after it (at most 4 KB, which can include padding or another leaf); without an unwind table,
2 KB either side. The hex is in rows of 32 bytes labelled `module+offset`.

**Version 3** (2026-12-17), after the version 2 Genshin snapshot showed a fixed-timestep loop
(`while (acc >= GetStep()) { acc -= GetStep(); Simulate(GetStep()); }`) whose accumulator never
shrinks, i.e. a step of 0, without showing why:

- Each sample also has **MXCSR** in words (rounding, flush-to-zero, denormals-are-zero, masks,
  flags) and **xmm0-15** as hex and as four floats (all-zero registers on one line). They come
  from the same `GetThreadContext` (`CONTEXT_FULL` includes the float state).
- 1024 bytes of stack and 256 bytes at each pointing register (an object's fields past 0x40);
  stack and memory that are the same as in an earlier sample say "the same … as in sample N".
- **What the functions call**: the `call rel32` targets of every function written out, in the same
  module, when an unwind entry starts exactly there (not a chained piece) or, with no entry, the
  target follows padding/`ret` or is 16-byte aligned (a byte scan also finds E8 inside other
  instructions; this keeps those out). Callees of at most 0x300 bytes get their own callees too
  (a getter's value often comes from its call). Up to 4 KB each, 256 functions in all; the header
  says "called by …".
- **Data the code refers to**, under each function: rip-relative operands found by a byte scan —
  qword loads and `call/jmp [rip]` (value, and 128 bytes where a data pointer leads), `lea`
  addresses, float/double constants (`movss`/`addss`/…/`ucomiss`, f2 forms), 16-byte vectors,
  dword loads and `cmp dword/byte [rip]` flags. The target must be inside a module. Values are
  read when the report is written.
- Requests: `--code SPEC` writes out the function at SPEC (and its callees); `--mem SPEC[:LEN]`
  reads LEN bytes (default 64, max 4096) at SPEC right after each sample, shown as hex and floats.
  SPEC is `module+0xOFF`, `module!export` or `0xADDRESS`, then `,OFF` steps that each read the
  pointer so far and add OFF (`Game.exe+0x5410850,0xb8,0x10:32`). `capture-hang.sh` passes both on.
- Collect Logs now keeps up to 32 MB per file (`LogCollector.maximumFileSize`, was 2 MB), so a
  large report is not cut.

To disassemble a function: put its hex into `.byte` lines of an assembler file, assemble it with
`x86_64-w64-mingw32-clang -c`, and run `llvm-objdump -d --adjust-vma=<offset>` on the object
(`build/llvm-mingw/bin`).

**Version 6** (2026-12-23), after a snapshot of the normal game had no trail to start from, finds things no busy
thread has in hand:

- `--objects NAME@OFF[:LEN]` searches the program's own memory for the class called NAME, then for every
  object that starts with a pointer to it, and shows LEN bytes of each (256 by default). OFF is where the class
  keeps its name; `--names` shows it (`rbx+0,f0` means `@0xf0`). `@*OFF` is for a class with a pointer to its
  name, which is IL2CPP as Unity ships it (`@*0x10`; not tried on such a game). A search ends after a
  minute, and the report says so if it did not get through.
- `--code SPEC:LEN` writes out every function in LEN bytes of code: a class's methods usually lie together.
- Up to 384 functions are written out instead of 256, which the snapshot of the normal game had used up.
- Text that starts with `=` or holds a path under `Users` is left out too: a leftover piece of an
  environment variable got past the check for `NAME=value`.

Checked 2026-12-23 with the runtime script's own condition, MSync on and off; it fails when the text filter is
taken out. A test program with 6 GB in use was searched in about 3 s per pass (on a Mac with 64 GB). The full runtime test suite has
not been run with it, nor has the version been used on Genshin.

**Version 5** (2026-12-22) adds `--names SPEC`: it finds the function at SPEC in a busy thread's stack
and follows the pointers in the registers kept for it, up to 5 levels, printing the text it finds with
the path to it. Engines keep an object's name and its class's that way. Environment variables are
left out, since a report is sent to other people. The check looks for a name in ASCII and one in
UTF-16 behind the loop's object.

**Version 4** (2026-12-22), after the version 3 Genshin snapshot left out the function with the
loop. Callers used to come only from the stack scan, whose two nearest addresses were left over
from earlier calls (`+0x4d37b3`, `+0xbf14fb2`), so the real caller's code was not written out.

- Every sample of a busy thread is **unwound** through the `.pdata` tables, using the stack copied
  while the thread was stopped. It lists up to 24 real callers. The nearest four also have the
  registers kept for them (rbx, rbp, rsi, rdi, r12-15, xmm6-15): a loop's own variables are there.
- The code of the six nearest callers is written out. The scan's two nearest are used only when a
  sample cannot be unwound (stopped in an epilogue, or in ARM64EC code). Scanned stacks are still shown.
- A function that ends by jumping to another (`jmp rel32`) has that one written out too.

## Running it

`scripts/capture-hang.sh` (a tester can run it while the program is frozen):

- finds the FineWine prefix whose Wine server is running (the server folder is
  `/tmp/.wine-<uid>/server-<device>-<inode>` of the prefix), or uses `--prefix`;
- uses the runtime the running `wineserver` came from (its working directory is that server
  folder; a different Wine could not talk to it);
- sets `WINEMSYNC=1` when the prefix's `finewine.json` says `syncMode: msync` (a server setting);
- writes `~/Desktop/FineWine hang snapshot <date>.txt`.

A runtime without the tool can use a copy of `finewine-hang-snapshot.exe` placed beside the
script, or `HANG_SNAPSHOT_EXE=<path>`.

Caveat: the program's threads are each stopped for a moment, 20 times. Anti-cheat that watches
for that could react, but the program is already frozen when this is used.

## In the app

Prefix settings → **Diagnostics** (after Advanced) has a **Frozen Program** card with
**Take Hang Snapshot** and **Show Snapshots**. The Debugging card (Wine debug channels, Debug
logging, Streamline log) moved there from Advanced. The prefix's context menu and the detail
view's Diagnostics menu have **Take Hang Snapshot** too.

- The button works while something runs in the prefix and the prefix's runtime has the tool
  (`lib/finewine/hang-snapshot/x86_64-windows/finewine-hang-snapshot.exe`); otherwise it is
  disabled and a line under it says why.
- `PrefixService.captureHangSnapshot` (FineWineCore/Logging/HangSnapshot.swift) runs the tool with
  `--samples 20 --interval 100 --out <file> --busiest`, using the prefix's own environment (so
  MSync matches the running server) with `WINEDEBUG=-all`. It writes
  `Logs/<prefix>/Hang snapshots/<date> hang snapshot.txt`: a header (app version, prefix,
  runtime, sync and graphics settings) and then the tool's report.
- It then takes a 3-second macOS `sample` of the Mac process running the program the report
  names (from its `process:` line), or of the prefix's largest process when none matches:
  `<date> macOS sample.txt`. The Finder shows both files.
- Collect Logs adds the two newest snapshots under `hang-snapshots/`, keeping the start of each
  file (the busy threads come first).

Checked: the unit tests (HangSnapshotTests), and the service run against a live test prefix with
`hang-target.exe` spinning under MSync (report named `hang_spin`, sample of the target process).
The settings screen itself has not been looked at on screen yet.

## Check

`tests/runtime/hang-target.c` spins in `hang_spin` ← `hang_middle` ← `hang_outer` while three
threads wait; the loop counts in a structure (marker "HANGSTAT") it reaches through a pointer.
`test-finewine-runtime.sh` runs the snapshot on it and wants exactly one busy thread with those
three names, ten samples, the marker in a register's memory, `hang_spin` written out as a leaf
and `hang_middle` from the unwind table. Version 2 passed on the build runtime; the counter could
be seen going up from sample to sample. A snapshot of `explorer.exe` (native ARM64, all threads
waiting) listed no busy threads.

Version 3: the target's loop also takes a float step from the leaf `hang_step` (returns 0) and
keeps 1234.5 in a callee-saved SSE register across that call; `hang_report` sits on a branch the
loop never takes. The check also wants an `mxcsr` line, an xmm line with `floats 1234.5`,
`hang_report` written out as "called by … (hang_spin+0x0)", and `--mem
'hang-target.exe!hang_state_ptr,0:32'` showing the structure (`0.5 0 1234.5` as floats). Passed
three times against the installed 3.5.0 runtime with the new tool in a scratch prefix;
`capture-hang.sh --mem` passes the option on.

How version 3 reaches users: `build-finewine-runtime.sh package` builds the tool into every
runtime (`scripts/build-hang-snapshot.sh`), the app bundles that runtime, and the release workflow
builds the runtime fresh each run (no cached runtime), so the next release's runtime and app's
**Take Hang Snapshot** button produce version 3 reports with no options (callees and data are
automatic); Collect Logs picks them up as before. The runtime's `source` stamp now says
`+changes` for uncommitted edits under `runtime-extras/` too. Checked 2026-12-17: built into
`build/finewine-runtime-local`, `capture-hang.sh` used that runtime's own copy on the spinning
target (report "FineWine hang snapshot 3", xmm lines, `hang_report` as a callee). Until a release
has it, testers can use `build/hang-snapshot-tester/FineWine-hang-snapshot.zip` (tool, script,
README with the command).

Version 4: `hang_spin`'s frame now holds old return addresses (`hang_leftovers`), and `hang_middle`
keeps 4321.5 in an SSE register. The check wants `hang_middle` with that value and `hang_outer` as
the unwound callers. Passed with MSync on and off (2026-12-22); version 3 lists `hang_leftovers`
as the nearest caller there. Version 5 has since run on Genshin, normal and frozen (2026-12-23).

## The Genshin freeze: what is known (2026-12-22)

> Newer and complete: [62](62-genshin-trail-freeze.md). It corrects the count of patch switches below, and
> names the component.

From a version 3 snapshot (nightly-1469f5b, runtime patches to 0166, MSync, DXMT, 2026-12-21):

- The scene finished loading at 22:45:00.05, the game's log stops at 22:45:04.25, and the snapshot
  is from 22:45:45. The main thread is at 100% in the game's code.
- It is inside `YuanShen.exe+0xda039f0(this, dt)`, which ages and moves a trail of 26 points at
  world position (1737, 206.6, 9794). **`dt` is 0** in every sample taken in that function.
- Its caller (return address `YuanShen.exe+0xda05596`, at rsp+0x258) holds 0.0271058 in xmm6. The
  object's `+0xa8` has the same value and never changes over 20 samples. That fits the loop version 2 showed:
  `while (acc >= GetStep()) { acc -= GetStep(); Simulate(GetStep()); }` with a step of 0.
- The input method is not what it waits for: the Mac main thread is idle in its event loop, the
  "did not answer within 250 ms" line of patch 0140 is not in the log, and the game thread is not
  in a system call. The snapshot does not record input.
- **Why the step is 0 (2026-12-23 07:13 capture, version 4).** Same loop: its frame is
  a caller in 18 of the 20 samples (the other 2 were in FEX's own code). The caller is `YuanShen.exe+0xda054d0`, the component's per-frame update:
  `acc += deltaTime; if (acc > 1) reset; else while (acc >= Step()) { acc -= Step(); Simulate(Step()); }`.
  `Step()` is `+0xda013b0`: `rate = *(uint32 *)(this + 0x40); return rate ? 1.0f / rate : 0;`. The rate
  in the object is **0** (in the 22:45 capture too), so the step is rightly 0, and with a rate of 0 this
  loop cannot end on any machine. FEX's arithmetic here is right. What is wrong is the rate, or
  that this component runs at all.
- The rate is not written by any code in the report. `+0xda010b0` (reset) sets `+0xe0` to
  1 / the target frame rate, which is right (1/60). It is not a display refresh rate of 0 from us:
  winemac turns 0 into 60. All 20 of the game's own patch switches in the report (`cmp byte [flag], 1`, then a jump
  to replacement code) are off, `+0xda054d0`'s included. Whether they are on in a healthy game is
  not known; if the game normally replaces this function, that would explain why it does not freeze on
  Windows. That is a guess.
- The next capture asks for the component's name with `--names` (version 5).
- What sets it off, from the tester (2026-12-22, second round): W, A, S or D freezes it; so does Esc,
  so does a controller, and so does switching to the desktop or another full-screen window. Turning the
  camera, left-click attacks and right-click sprinting all work. So it is **not** character movement
  (sprinting moves the character), as first thought, and not the Mac keyboard path alone (a controller
  does not use it). What these have in common is not known, nor whether they all end in the same loop:
  only one frozen Genshin has been captured. The next captures are one per trigger.
- Third round (2026-12-22): every key freezes it except Command. Wine passes Command on as Alt, so one
  real key press does not freeze it; the mouse is fine, and this time the controller was fine too.
- Three captures of 2026-12-23 (06:50, 06:52, 07:00) are empty (header only). `capture-hang.sh` read the sync mode with
  `plutil`, which refuses a whole file over one `\u0000`; this prefix's `finewine.json` has them at the
  end of program folders and arguments. The script then assumed `standard`, and a tool without MSync
  cannot join an MSync server. It now takes them out first, stops if the mode cannot be read, and puts
  Wine's own errors in the report. It also finds prefixes on external drives and in custom folders.
- The object also holds 1/60 at `+0xe0`, 30 at `+0xe4` and 60 at `+0xe8`, which look like the effect's
  own rate settings. They are not 0. If the step is worked out from them, it becomes 0 on the way. None of
  the trail functions in the report reads them, so this is a guess until the getter's code is seen.

Still open: **why the step is 0**. The function around `+0xda05596` and the getter it calls are not in
the report. Version 4 writes them out by itself; version 3 does with `--code YuanShen.exe+0xda05596`
(that offset is for this build of the game).

The second capture of that day (`PetitPlanet.exe`) is not a freeze: its main thread was stopped in
different places and its render threads were working.

## What the Genshin snapshot should answer

Which module the main thread loops in (the game's code, an IL2CPP/Rewired routine, protection
code, or a Wine/ARM64EC DLL), and with the stacks, what called it. Then: what it waits for.

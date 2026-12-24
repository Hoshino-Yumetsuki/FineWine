# 63. Synchronization and shader hot paths

> **Status (2026-12-22):** Tested locally on Apple Silicon, Darwin 27.2.0.
> These are CPU microbenchmarks and targeted runtime tests, not measurements of
> game frame times. The tests used isolated runtimes and new prefixes.

## What stays in user space

The existing MSync path already pins a cached handle, checks access and tries to
acquire the object in shared memory. On a miss it registers a waiter, checks the
state again, then uses a compare-and-wait operation on macOS. Replacing that
backend would not remove a wait from the uncontended case. The changes below
remove work that was still happening *before* blocking.

- **Runtime 0174, SRW locks.** One compare/exchange claims an idle exclusive lock.
  It must match the entire zero word so it cannot skip a registered writer. Both
  readers and writers avoid a no-op compare/exchange before waiting. The last
  reader skips the wake if there are no registered writers. An exclusive release
  with no queued writers still wakes readers, who do not register in that field.
- **Runtime 0174, thread alerts.** An early notification sets `PENDING` without a
  wake. Repeated notifications coalesce. A blocking waiter changes `IDLE` to
  `ARMED`; the sender calls the wake backend only when replacing `ARMED`. The
  backend compares the word with `ARMED` before sleeping, so an intervening
  notification prevents sleep. A poll consumes only `PENDING`. A timeout clears
  only `ARMED`, preserving any racing notification. After interruption the waiter
  checks again, including when a nested wait consumed the notification first.
- **Runtime 0175, relative timeouts.** A non-alertable single wait can probe an
  already mapped event once before reading the clock. On a miss, its relative
  budget begins after that bounded probe. A cold mapping or a retrying mutex or
  semaphore acquisition gets a deadline first. Retries never restart the timer.
  Absolute deadlines, handle pins, access checks, object memory ordering, APCs,
  WaitAny and WaitAll retain their previous paths or semantics.

Cold lookups and page mappings can still involve the server. Contended waits can
still enter the kernel. A zero alert-backend count says nothing about other Wine
or emulator transitions.

## Runtime measurements

The baseline was Wine `42c95e676ec8d00245af5839d39ba330dc6576d0` with the
configured ARM and runtime patches through 0173. The candidate adds 0174 and
0175. The comparison rebuilt the affected Windows and Unix ntdll modules using
the same existing build inputs. Replaying all 187 configured patches on the
pinned Wine tree reproduced all four changed source files byte for byte.

Medians in **ns per named operation** from 12 pairs of `sync-detail` runs,
alternating which build ran first. MSync was on, `FINEWINE_SYNC_STATS` unset.
Each single-thread case used 512 warm-ups and 500,000 measured operations.

| Operation | ARM64 before | ARM64 after | x64/FEX before | x64/FEX after |
|---|---:|---:|---:|---:|
| SRW exclusive acquire + release | 7.15 | 6.00 | 13.95 | 13.70 |
| SRW shared acquire + release | 5.95 | 3.95 | 13.70 | 11.70 |
| Self-alert + zero-time consume | 131.65 | 24.35 | 3691.60 | 3600.05 |
| Empty thread-alert poll | 28.45 | 16.40 | 1795.40 | 1792.20 |
| Ready manual event, 5 s timeout | 31.15 | 15.10 | 35.80 | 20.60 |
| Unsignaled event, zero timeout | 15.25 | 15.10 | 21.15 | 20.50 |
| Mutex wait + release | 30.60 | 30.55 | 40.80 | 40.35 |
| Semaphore wait + release | 31.00 | 30.70 | 41.50 | 40.70 |
| Auto event set + consume | 31.00 | 30.80 | 41.15 | 40.90 |
| Auto event round trip, 5,000 per run | 4998.15 | 5471.40 | 6189.25 | 6195.85 |

The finite ready-event case was faster in all 12 pairs on both architectures.
In a separate diagnostic run, the main thread on ARM64 and x64 reported
`alert_wait=1001024 alert_park=0 alert_wake=0`. The high x64 cost of direct
`Nt*` calls remains; the experiment does not identify its cause.

**No consistent improvement in cross-thread handoff.** For a follow-up, a
benchmark copy used 50,000 round trips and reduced the unrelated operation and
worker counts to 512. Across 16 alternating pairs the ARM64 medians were
5613.9 and 5775.3 ns (candidate faster in 9 pairs); x64 medians were 5941.8 and
5961.4 ns (faster in 7). A separate experiment inlining the no-waiter release
check improved some event timings but produced worse x64 parallel-mutex results.
It is not in the patches.

## Zero-time WaitAny polls

**Runtime 0176 vs 0175.** A non-alertable WaitAny poll with more than one
object cannot block or retry. After `inproc_wait` validates and pins **every**
handle, MSync now looks up each shared slot as it tries it, in index order.
It no longer fills a thread-local retry array or looks up slots past the first
success. A bad later handle still fails the whole call before any signal is
consumed. Alertable waits, nonzero timeouts and WaitAll use the original path.

Run the Windows benchmark with `wait-any` instead of `sync-detail`. Each row
uses manual-reset events, 512 warm-ups and 500,000 checked calls per run.
The first or last event was set, or none were set (miss). Values are median
**ns per call**, not per handle, across 12 pairs with alternating build order,
`WINEMSYNC=1` and diagnostics off. Only Unix ntdll was rebuilt for this change.

| Handles | Ready | ARM64 0175 | ARM64 0176 | x64/FEX 0175 | x64/FEX 0176 |
|---:|---|---:|---:|---:|---:|
| 2 | First | 21.80 | 19.30 | 25.30 | 23.20 |
| 2 | Last | 21.60 | 20.15 | 25.25 | 24.55 |
| 2 | Miss | 21.50 | 20.05 | 25.45 | 24.70 |
| 8 | First | 33.90 | 30.15 | 39.40 | 35.20 |
| 8 | Last | 37.90 | 35.95 | 43.00 | 41.30 |
| 8 | Miss | 37.65 | 36.00 | 42.75 | 41.20 |
| 64 | First | 185.50 | 159.05 | 192.50 | 163.40 |
| 64 | Last | 213.15 | 206.65 | 219.65 | 212.95 |
| 64 | Miss | 213.70 | 205.40 | 221.65 | 210.70 |

With 64 handles and the first ready, 0176 was faster in all 12 pairs on both
architectures. Separate diagnostic runs showed the same number of handle-cache
hits and zero direct waits, multi-waits and waiter registrations in the benchmark
thread on **both** builds. The savings are in the warm user-space scan, not in
avoiding a kernel wait. These results do not measure cold page mappings.

`tests/runtime/msync.c` passed on ARM64, x64 and i686 with MSync both on and off
for both builds, plus eight diagnostic runs per architecture on 0176. It checks
invalid and access-denied handles after a ready event, alias order, single
consumption, the abandoned mutex index and APC delivery. With a ready event and
a queued user APC, MSync returns the APC first and the server returns the event
first on both builds. The test compares with the same backend's single-object
wait and checks that each notification is delivered once. Replaying all 188
patches from the pinned Wine source reproduced the measured `msync.c` exactly.

## Zero-time WaitAll polls

**Runtime 0177 vs 0176.** After all handles have been validated and pinned,
a non-alertable zero-time WaitAll checks each slot as it looks it up. The first
unavailable object ends the poll without consuming anything. A successful first
pass still needs a second scan: an earlier event may have been reset while the
thread was checking a later one. Only sets consisting entirely of manual-reset
objects can then skip acquisition and mutex bookkeeping. Mixed sets keep the
existing acquisition and rollback logic. Waits that need an address array use
two local pointers for up to two objects and thread-local storage above that.

Run `tests/runtime/bench.c` with `wait-all`. Each row is the median **ns per
operation** from 12 alternating pairs, with 512 warm-ups and 500,000 checked
operations per case. `WINEMSYNC=1`, `WINEDEBUG=-all`, diagnostics off. The
first three cases use manual-reset events. The mixed case replaces the last
event with a mutex and includes the cost of releasing it after every success.

| Handles | Case | ARM64 0176 | ARM64 0177 | x64/FEX 0176 | x64/FEX 0177 |
|---:|---|---:|---:|---:|---:|
| 2 | Ready | 22.60 | 22.10 | 26.50 | 25.95 |
| 2 | First clear | 22.35 | 21.50 | 26.30 | 25.45 |
| 2 | Last clear | 21.80 | 22.35 | 25.70 | 26.15 |
| 2 | Mutex + release | 38.60 | 38.75 | 46.15 | 46.05 |
| 8 | Ready | 46.20 | 41.30 | 52.20 | 45.80 |
| 8 | First clear | 34.75 | 32.30 | 40.20 | 36.00 |
| 8 | Last clear | 38.70 | 37.30 | 44.40 | 42.20 |
| 8 | Mutex + release | 62.25 | 62.25 | 71.75 | 70.50 |
| 64 | Ready | 286.00 | 247.85 | 296.00 | 253.60 |
| 64 | First clear | 188.00 | 162.40 | 194.35 | 168.35 |
| 64 | Last clear | 233.90 | 216.85 | 242.30 | 221.55 |
| 64 | Mutex + release | 303.80 | 300.45 | 317.15 | 309.90 |

All three 64-event cases were faster in every pair on both architectures.
With only two events and the last clear, polls took **0.55 ns more on ARM64
and 0.45 ns more on x64**. The nine `wait-any` control medians changed by at
most 1.3% in either direction. Separate diagnostics showed zero direct waits,
multi-waits and registrations in the benchmark thread on both builds.

An initial variant using the thread-local array for pairs slowed two ready
events by 8.2% on ARM64 and 7.3% on x64. Using two local pointers removed that
regression. A separate three-build comparison ran each of the six orders twice.
Moving the manual-event classification to the second scan helped the two-event
last-clear case but slowed the eight-handle mixed case versus 0176 by 1.6% on
ARM64 and 2.1% on x64. The patch keeps classification in the first scan.

The Windows regression passed on ARM64, x64 and i686 with MSync on and off
for both builds, plus eight diagnostic runs per architecture on 0177. The
native WaitAll fixture ran 11 cases each with infinite and zero timeouts and
one forced event reset between probes. A scratch build skipping the recheck
incorrectly returned success in the reset case. Replaying all 189 configured
patches reproduced the measured `msync.c` byte for byte.

The tests do not establish atomicity of mixed WaitAll under all races. The
existing rollback can overlap a concurrent semaphore release or event reset.
0177 does not address those interleavings or change the object memory order.

## Timed WaitAny

**Runtime 0178 vs 0177.** After validating and pinning every handle, a
non-alertable WaitAny with multiple objects and a relative timeout tries the
first event once if its slot is already mapped. Success avoids reading the
clock and looking up the remaining slots. Otherwise the relative timeout
starts after that bounded probe, before any cold mapping, mutex or semaphore
acquisition loop, or second slot. The normal scan starts again at index zero
and keeps one deadline across wakeups. Alertable waits and absolute deadlines
keep their original paths.

Run `tests/runtime/bench.c` with `wait-any-timed`, `WINEMSYNC=1`,
`WINEDEBUG=-all` and diagnostics off. One warm manual-reset event is signaled;
the timeout is 5,000 ms. These are median **ns per wait** from 12 alternating
pairs, with 512 warm-ups and 500,000 checked calls per case.

| Handles | Ready event | ARM64 0177 | ARM64 0178 | x64/FEX 0177 | x64/FEX 0178 |
|---:|---|---:|---:|---:|---:|
| 2 | First | 39.55 | 19.95 | 42.45 | 23.65 |
| 2 | Last | 40.00 | 40.35 | 43.40 | 43.40 |
| 8 | First | 50.30 | 31.05 | 53.55 | 36.10 |
| 8 | Second | 50.15 | 50.80 | 53.60 | 54.05 |
| 8 | Last | 50.55 | 50.95 | 54.55 | 55.00 |
| 64 | First | 200.60 | 161.80 | 207.15 | 167.60 |
| 64 | Second | 201.80 | 201.85 | 208.40 | 208.20 |
| 64 | Last | 236.05 | 234.00 | 242.10 | 238.95 |

First hits were faster in every pair on both architectures. When the first
probe missed, the extra lookup cost up to **1.3%** in these measurements
(second of eight on ARM64). The zero-time `wait-any` and `wait-all` control
medians changed by at most 1.2% and 2.1% respectively, in either direction.

## Threadpool timer rearms

**Runtime 0179 vs 0178.** Rearming a relative timer used to send two requests
when the absolute queue was empty: one to reset the absolute timer to infinity
and one to program the relative timer. The absolute timer is manual-reset, so
an empty queue alone does not rule out an old deadline or a pending signal.
Under the queue lock, 0179 remembers a successful reset on an empty queue.
Programming a finite deadline, a failed reset or closing the timer handles
invalidates that state. Relative updates and the 60-second worker shutdown
timeout are unchanged.

Compile `tests/runtime/threadpool-timers.c` with `-O2`. For request counts,
start a fresh server with `WINEDEBUG=-all,+server` and run `--bench 13`.
Between `RelativeResetBegin` and `RelativeResetEnd`, count `set_timer`
requests from the thread identified by the marker. On ARM64, x64 and i686
that thread sent **26 → 13** requests. All 13 relative updates succeeded on
both builds; only the 13 redundant infinite resets disappeared.

Time `--bench 30000` separately with `WINEMSYNC=1`, `WINEDEBUG=-all` and
sync diagnostics off. After 256 warm-ups the caller repeatedly sets one timer
to varying relative deadlines at least ten minutes away. These are median
**ns per rearm** from 12 alternating pairs. Both builds use the same 0178
Unix `ntdll.so`; only the Windows ntdll builds differ.

| Target | 0178 | 0179 | Change |
|---|---:|---:|---:|
| ARM64 | 10653.20 | 5374.45 | −49.6% |
| x64/FEX | 10312.65 | 5482.75 | −46.8% |
| i686 | 10741.15 | 5434.00 | −49.4% |

All 12 pairs improved on each target. No callbacks fired during timing.
This measures elapsed time to rearm, not callback latency or game frame time.
One server request per rearm remains.

### Combined checks

`tests/runtime/msync.c` and `tests/runtime/threadpool-timers.c` (no arguments)
passed on 0177 and the combined 0178 + 0179 build with MSync on and off on all
three targets: 12 configurations, plus eight diagnostic runs of both programs
per target on the combined build. The tests cover invalid later handles,
ordered auto-event consumption, timeout, timer replacement across queues,
one-shot and periodic expiry, and cancellation. A separate scratch test of the
replayed queue functions mocked failed timer settings, worker shutdown and
replacement handles. It checked retries and the shutdown interval without
waiting for a real 60-second idle restart.

Replaying all 191 configured patches from the pinned Wine source reproduced
both measured source files byte for byte. All 29 native wait cases and the
thread-alert fixture passed. The six timed WaitAny cases check clock ordering
on cold mappings and retrying acquisitions, a warm auto-event hit, APC
priority and reuse of one deadline after a spurious wake.

## Direct x64 calls on 0175

A separate probe compared linked imports with addresses resolved once before
timing. On x64/FEX an empty `NtWaitForAlertByThreadId` poll took 1766 / 1778 ns,
`NtQueryDefaultLocale` 1775 / 1769 ns and `NtQueryTimerResolution` 1770 / 1765 ns.
These are medians of 40 batches per case (four processes, ten batches each,
400,000 checked calls per batch). The corresponding ARM64 alert poll took
16.45 / 15.78 ns. The paired x64 differences showed no consistent advantage
for either import method. The similar x64 timings suggest a shared cost, but
the probe did not time individual dispatch steps or consumption of a pending
alert. No dispatch or alert behavior changed in 0176.

## Shader work

**KosmicKrisp 0057.** The vertex shader takes ownership of the linked stages'
Metal Shading Language source during pipeline compilation. After compilation,
the driver packs each source once and copies the result to stages that must
survive independently. A size query uses the original length, including the
terminator. Actual writes still emit plain source in the existing format.
`FW_KK_PACK_MSL=0` keeps uncompressed text.

In five native ARM64 trials of 200 synthetic pairs (16 KiB vertex, 128 KiB
fragment), gathering and packing took a median **83.2 → 42.1 ms**. Compression
calls fell from 600 to 400. The driver's size-only pass took **23.3 → under
0.02 ms**. This excludes Metal compilation. The CPU fixture checks the number
of actual compression and inflation calls, a separately constructed fragment
record, short buffers, and serialization after freeing the linked vertex shader.
The native `kk stress` run exercised 8,000 requests and 540 specializations.

**DXMT 0025.** The native cache bridge borrows the caller's key rather than
allocating an `NSData` wrapper. It resets the statement once, clears SQLite's
bindings before releasing the mapped value, and still copies a hit for use
after the reader unlocks. Ten interleaved runs per build, each with 100,000 warm
4 KiB hits, gave **1931 → 1901 ns/hit**. The ranges overlap. This is evidence of
less bookkeeping, not a reliable end-to-end speedup.

## Rechecking

- Compile `tests/runtime/bench.c` with `-O2` for each Windows target. Run the same
  executable with `sync-detail` under each runtime in separate prefixes with
  `WINEMSYNC=1` and `WINEDEBUG=-all`. Run `FINEWINE_SYNC_STATS=1` separately;
  `alert_park` and `alert_wake` count calls, not time asleep or successful wakes.
- Build `tests/runtime/msync.c` with `-O2 -Wall -Werror`. ARM64, x64 and i386 each
  passed on the baseline and candidate with MSync enabled and on the candidate
  with `WINEMSYNC` unset. Eight additional diagnostic runs per architecture passed.
- From the repository root, run `python3 tests/test-thread-alerts.py <patched-wine-tree>`
  and `python3 tests/test-msync-waitall.py <patched-wine-tree>`. The first compiles
  the real alert branches with controlled interruptions; the second exercises
  rollback and wakeup races. The nested-consumption case rejected an earlier
  implementation that reported the same alert twice.
- Run `tests/dxmt/run-shader-cache.sh <patched-dxmt-tree>`; append `--bench` only
  for timings. The instrumented test rejected a scratch variant that released
  the mapped bytes while SQLite still held a binding.
- Build `tests/kosmickrisp/msl-packing.c` with the compiler flags and objects in
  its header. Run with `FW_KK_PACK_MSL=1` and `0`. Both passed under ASan and
  UBSan. A scratch variant that inflated source during sizing failed the test.
  `tests/moltenvk/shader-activity.c` exercises the native driver (`kk`, `kk stress`).

The full application build, full runtime suite, Linux backend and live game
workloads were not tested in this comparison.

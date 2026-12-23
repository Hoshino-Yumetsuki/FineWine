# 62 — Genshin Impact freezes in the open world: an endless trail effect loop

> [!WARNING]
> **Status (2026-12-23): not fixed.** Where it freezes and why that loop cannot end are known. What
> leaves the effect's update rate at 0 is not, nor whether the same happens on Windows.

## In short

Genshin's main thread never leaves the per-frame update of one visual effect, a component of the
class `MonoAdvancedTrail`. The effect advances in fixed steps of `1 / rate`. Its rate is 0, the game's
code turns that into a step of 0, and a loop that subtracts 0 from the elapsed time never finishes.
The game draws nothing more and answers no input.

FEX computes this correctly: with that object in memory, the same code would loop for ever on a PC. The
fault is earlier. Either something should have set the rate, or this effect should not be running.

## Setup

| | |
|---|---|
| Game | Genshin Impact, Chinese release (`YuanShen.exe`), started from the HoYoPlay launcher |
| Runtime | `finewine-12.0-rc1-1`, nightly 1469f5b, runtime patches to 0166, MSync on, DXMT |
| Mac | M5, macOS 27.3 |
| Reported by | One tester. Not reproduced here. |

All `YuanShen.exe+0x…` offsets belong to this build of the game and move with every update.

## What sets it off

Reported by the tester in four rounds. The rounds do not fully agree.

| Action in the world | Result |
|---|---|
| Moving the camera with the mouse | Fine |
| Left click (attack), right click (sprint) | Fine |
| W, A, S or D | Freezes |
| Esc and the other keys tried | Freezes |
| Command | Fine. Wine passes it to the game as **Alt**, so one real key press does not freeze it. |
| Controller | Froze in one round, worked in a later one |
| Switching to the desktop or another full-screen window | Froze (one round) |

What these have in common is not known. It is not character movement (sprinting moves the
character), and not only the Mac keyboard path (a controller and a window switch do not use it).
Only W is tied to a snapshot by a recorded test, so the other triggers may end somewhere else.

## Evidence

Snapshots from the [hang snapshot tool](58-hang-snapshot.md), all of `YuanShen.exe`:

| Snapshot | State | Main thread | Rate (`+0x40`) | Elapsed time (`+0xa8`) |
|---|---|---|---|---|
| 2026-12-21 22:45 | Frozen | In the trail loop | 0 | 0.0271058 |
| 2026-12-23 06:50, 06:52, 07:00 | – | Empty: a fault in the capture script, since fixed | – | – |
| 2026-12-23 07:13 | Frozen | In the trail loop | 0 | 0.0283875 |
| 2026-12-23 08:47:11 | Normal, mouse only | Mostly waiting in `ntdll`; not in the trail code | – | – |
| 2026-12-23 08:47:48 | Frozen after W, same run | In the trail loop (a caller in 19 of 20 samples) | 0 | 0.0284085 |

The elapsed time does not change within a frozen snapshot. The trail was at a different place in the world on
2026-12-21 (1737, 206.6, 9794) than on 2026-12-23 at 08:47 (-1870.7, 62.2, 8988.7), so this is not one
broken object in one spot.

The snapshot files are not in the repository: they hold a tester's process memory.

## The loop

`YuanShen.exe+0xda054d0` is the component's per-frame update. Read back from its x64 code:

```c
void Update(MonoAdvancedTrail *this)
{
    this->elapsed += DeltaTime();                 /* +0xa8 */
    if (this->elapsed > 1.0f) {
        Reset(this);                              /* +0xda010b0: sets elapsed to 0 */
        Simulate(this, Step(this));               /* +0xda039f0 */
        return;
    }
    while (this->elapsed >= Step(this)) {         /* 0.028 >= 0: always true */
        this->elapsed -= Step(this);              /* minus 0 */
        Simulate(this, Step(this));               /* returns to +0xda05596 */
    }
}

float Step(MonoAdvancedTrail *this)               /* +0xda013b0 */
{
    uint32_t rate = this->rate;                   /* +0x40 */
    return rate ? 1.0f / rate : 0.0f;
}
```

The check for a rate of 0 avoids a division by zero, and causes the endless loop instead.

### The object

From the 08:47:48 snapshot. The meanings are inferred from the code; the field names are not known.

| Offset | Value | Meaning |
|---|---|---|
| `+0x18` | 0 | Kind of trail: selects which renderer `Reset` looks for |
| `+0x28` | 0.5 | `Reset` changes 0 to 0.1 here |
| `+0x40` | **0** | Updates per second. The bad value. |
| `+0xa8` | 0.0284085 | Elapsed time not yet simulated |
| `+0xe0` | 1/60 | 1 / the game's target frame rate, set by `Reset` |
| `+0xe4`, `+0xe8` | 30, 60 | `+0xe8` is the frame rate `Reset` uses when the game has none set |

The class name comes from the `--names` option of tool version 5. In the 08:47:48 snapshot both the object
(`rbx+0,f0`) and `rdi+0,f0` lead to `MonoAdvancedTrail`, and its base classes read `MonoBehaviour`,
`Behaviour`, `Component`. The many other names in that section are only memory nearby.

## Ruled out

- **FEX arithmetic.** The inputs and results in the registers agree with the code.
- **A display refresh rate of 0.** The Mac driver turns 0 into 60, and `+0xe0` is a correct 1/60. The rate at
  `+0x40` is not computed from it anywhere in the code captured.
- **The input method.** The Mac main thread is idle in its event loop, and the game's thread is not in a
  system call.
- **A lock or a lost wake-up (MSync, Wine server).** The main thread runs at 100%; it waits for nothing.
- **Code changed between normal play and the freeze.** The 4124 bytes of game code that both 08:47
  snapshots captured are identical, the update function included.

### The game's own patch switches

Many of the game's functions start with `cmp byte [switch], 1` and jump to replacement code when the switch is
on. One idea was that the game normally replaces the trail's update, and that this fails under FineWine.

- The switch of `+0xda054d0` (`YuanShen.exe+0x56d8cb6`) is off in normal play as well as in the freeze.
- All 32 switches seen in the normal snapshot and all 16 in the frozen one are off.

So pressing W does not turn a replacement off. It is **not** ruled out that the switch is on under Windows:
there is no Windows snapshot, and no switch has been seen on here at all. (Three other flags in the
normal snapshot are on. They have the same `cmp` but do not lead to replacement code. An earlier count
of "20 switches" included flags of that kind.)

## Still open

1. **Who should set `+0x40`?** None of the trail code captured writes it. It may come from the effect's asset file, from
   code that ran earlier, or from a graphics setting.
2. **Is it 0 for every trail, or only this one?** The normal snapshot cannot say: no trail was being updated,
   so `--names` had no object to start from.
3. **Is it 0 on Windows too?** If so, something else keeps this effect from running there.
4. **Why do keys start it, and not the mouse?**

## Next steps

1. **Waiting for the tester:** a normal and a frozen snapshot with version 6 of the tool, which shows every
   `MonoAdvancedTrail` in memory (`--objects`) and all the code around the class's methods (`--code` with a length),
   where its constructor and anything else that sets `+0x40` should be. Compare `+0x40` between the trails to
   answer question 2:
   - other trails have a rate, this one has not: look for what skipped or overwrote it;
   - every trail has 0: a setting or loading step that all of them share is at fault, or the effect
     should not run.
2. If a rate is set and then lost, watch that address for writes to find the code that does it.
3. Have the tester try other graphics settings (a preset, then the frame rate limit) and note whether W still
   freezes the game. This needs no new build.
4. The same capture on a Windows PC would answer question 3. The game's protection may refuse it there.

FineWine fixes such problems in the runtime where it can, so every game gains. Changing this
function in memory, or forcing a rate, would only hide this case. It would also modify a game that has
anti-cheat protection, which could put the player's account at risk.

## Capturing it again

Start the game, enter the world, take one snapshot using only the mouse, then press W and take another
in the same run. From the folder of the tester package:

```bash
HANG_SNAPSHOT_EXE="$PWD/finewine-hang-snapshot.exe" bash capture-hang.sh --process YuanShen.exe --code YuanShen.exe+0xda00800:0x5400 --names YuanShen.exe+0xda05596 --objects MonoAdvancedTrail@0xf0
```

After a game update, first take a frozen snapshot without `--code` and `--names`. Find the new return address:
the caller of the function whose loop the main thread is in. Then use that, and
a stretch of code around it. The class name and `0xf0` may stay the same.

When reading the result:

- the main thread is the first one under "threads that look busy";
- the object is at the address in `rbx` for that frame; `+0x40` is the first 4 bytes of the line
  `+040`;
- `--objects` lists the trails: compare the first 4 bytes of each `+040` line. A `+010` of 0 usually means Unity
  has destroyed the object;
- "not in a busy thread's stack" under `--names` means the trail was not being updated at that moment.

## Mistakes on the way

- **"Character movement causes it."** Sprinting with the right mouse button moves the character and is fine.
- **"macOS keeps Command from the game."** Wine passes it on as Alt (`dlls/winemac.drv/keyboard.c`).
- **Three empty snapshots.** `capture-hang.sh` read the wrong sync mode because of null characters FineWine had saved in
  `finewine.json`. Script and app are both corrected; see [58](58-hang-snapshot.md).

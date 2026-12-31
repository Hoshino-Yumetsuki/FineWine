# The game fixes file

> **Status (2026-12-24):** the tables of `GameFixes.swift` are now
> `finewine-app/Sources/FineWineCore/Launch/game-fixes.json`. No fix changed.
> Idea and next steps: [issue #181](https://github.com/stoicswe/FineWine/issues/181).

The file lists the games that need something set to run. It is compiled into the app
(`.embedInCode` in `Package.swift`), so it cannot be missing, and nothing is downloaded.
Where the fixes come from: [34](34-proton-features.md) and
[36](36-fixes-from-siliconium-and-macgamefix.md).

## In the app

A prefix whose games have known fixes shows a **Game fixes** tag beside its other tags. A click
opens a panel that says they are applied by themselves, with one switch to turn them off. It is
the same setting as Configuration → "Known fixes for games", stored at once and used from the
game's next start.

Under **Advanced** the panel lists each fix with where it comes from. One can be turned off
alone, and a plain switch or a processor limit can be added. `moltenVKOnly` is not listed: it
chooses the Vulkan driver and does not follow the switch. For a game with no known fixes the
same panel opens from Configuration → Graphics → "Game fixes in detail".

These changes are part of the prefix's settings (`gameFixChanges`), so they apply to every
program in the prefix and a **profile** carries them:

```json
"gameFixChanges": {"off": ["heapDelayFree"], "added": ["heapZeroMemory"], "processorLimit": 8}
```

They use the names of this file and are checked as strictly: no libraries, arguments or
variables can come in this way. A shared `.finewine` file with a fix this FineWine does not know,
or a value out of range, is refused whole. One that changes the fixes is written as version 2,
which an older FineWine refuses instead of leaving the fixes out.

Opening a `.finewine` file says what it sets before it is added or used, its environment
variables and library orders included. When a prefix is switched this way, the settings it had are
kept as a profile first. The launch log says when a prefix changes the fixes.

## Adding a game

Add one line to `games`, in order of Steam app id, and run `swift test` in `finewine-app/`:

```json
{"steamAppID": "19900", "name": "Far Cry 2", "fixes": {"processorLimit": 16}, "source": "Proton"}
```

| Name | What it is |
|---|---|
| `steamAppID` | The number in the game's Steam address, as text. |
| `fixes` | One or more of the fixes below. |
| `source` | Where the fix comes from: `Proton`, `Siliconium`, `FineWine`. |
| `name`, `reason`, `seen` | Optional: the game's name, what breaks without the fix, and when and on what it was seen. Give `reason` and `seen` for FineWine's own fixes. |

| Fix | Value | What it does |
|---|---|---|
| `heapDelayFree` | `true` | For games that read memory they have just freed. |
| `heapZeroMemory` | `true` | For games that read memory they never wrote. |
| `heapTopDown` | `true` | Gives out memory from the highest addresses down. |
| `processorLimit` | 1 to 64 | The most processors the game copes with. |
| `noSHAInOpenSSL` | `true` | For games whose OpenSSL crashes on the processor's SHA instructions. |
| `ignoreStartupShowWindow` | `true` | The first window ignores the show state the launcher gave. |
| `kosmicKrispFakeDepthBounds` | `true` | Reports the depth-bounds test on KosmicKrisp and skips it. |
| `dllOverrides` | `{"ddraw": "n,b"}` | Load order of a library: `n`, `b`, `n,b`, `b,n` or `d`. |
| `startupDialogs` | `["game.exe"]` | Programs whose start-up questions are answered "No". |
| `unrealEngine` | `project`, `systemSettings` | Console variables written into the game's `Engine.ini`. |

`programs` is for games that are not started through Steam. They go by `executable`, the
program's file name in lower case, and need a `name`. Their fixes are `moltenVKOnly` (`true`)
and `launchArguments` (each starting with `-`).

## What is checked

`GameFixTable` rejects the whole file for one unknown name, value out of range, repeated game or
entry without a `source`, and says which entry it was. The unit tests read the same file, so a
mistake fails there. The file has no way to name an environment variable: a new kind of fix has
to be added to `GameFixKind` and `GameFixTable.swift` first.

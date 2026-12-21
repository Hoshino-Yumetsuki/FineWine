#!/usr/bin/env bash
# bench-frames.sh — A/B frame times, 1% lows, live shader hitches, cache cold/warm comparison,
# and anti-cheat-safe GPU/CPU/memory observation for FineWine on Apple Silicon.
#
# Benchmark mode builds tests/runtime/bench-frames.c (an x64 Direct3D 11 program) and compares:
#   - two FineWine runtimes (--baseline vs --candidate)
#   - two configurations of the same runtime (--env-a vs --env-b, e.g. cache or MSync toggles)
#   - cold vs warm shader cache (--warm, exercising DXMT cache + MTLBinaryArchive)
#   - FineWine vs CrossOver (--crossover APP)
#
# Metrics printed per run, as medians, and as B-vs-A % deltas (when 2 series are compared):
#   avg ms / p50 / p99   frame time, without the first 5 frames (warm-up)
#   1% low fps           1000 / mean of the slowest 1% of frames
#   hitch max            slowest mid-loop shader-compile frame (with --hitch)
#   compile/create/first HLSL compile, D3D11 shader creation, and first-draw pipeline build
#   peak / swap+ / compr memory footprint and macOS swap/compressor growth (skip with --no-mem
#                        for zero `top` jitter on p99 / 1% low)
#
# Usage:
#   scripts/bench-frames.sh [options]
#     --finewine, --baseline RUNTIME   FineWine runtime A (default: build/finewine-runtime,
#                                      else /Applications/FineWine.app/Contents/Resources/Runtime)
#     --candidate RUNTIME              second FineWine runtime B for A/B comparison
#     --crossover APP                  CrossOver app (/Applications/CrossOver.app) to compare
#     --env-a "K=V ..."                extra env vars for run A (space-separated KEY=VALUE)
#     --env-b "K=V ..."                extra env vars for run B (compares same runtime if no --candidate)
#     --present                        draw to a real window via IDXGISwapChain::Present(0,0)
#     --hitch                          defer 16 pixel shaders until mid-loop to measure live hitches
#     --warm                           run a cold pass followed by a warm-cache pass
#     --no-mem                         do not run `top` during frames (cleanest p99 / 1% low)
#     --frames N                       frames per run (default 600, min 100)
#     --runs N                         runs per series (default 3, min 1)
#
#   scripts/bench-frames.sh --observe PID [SECONDS]
#     Samples a live process from outside (safe with anti-cheat): memory footprint, macOS swap &
#     compressor, process CPU %, and Apple GPU utilization (Device / Renderer / Tiler % via
#     ioreg IOAccelerator). Prints a bottleneck summary on exit or Ctrl-C.
#
# Needs a Windows x64 compiler for benchmark mode: build/llvm-mingw or Homebrew's mingw-w64.
set -euo pipefail
REPO="$(cd "$(dirname "$0")/.." && pwd)"

FW_RT=""; CAND_RT=""; CX_APP=""
ENV_A=""; ENV_B=""
USE_PRESENT=0; USE_HITCH=0; USE_WARM=0; NO_MEM=0
FRAMES=600; RUNS=3; OBSERVE=""; OBSERVE_SECONDS=""

while [ $# -gt 0 ]; do
  case "$1" in
    --finewine|--baseline) FW_RT="${2:?$1 needs a folder}"; shift 2 ;;
    --candidate)           CAND_RT="${2:?--candidate needs a folder}"; shift 2 ;;
    --crossover)           CX_APP="${2:?--crossover needs an app}"; shift 2 ;;
    --env-a)               ENV_A="${2:?--env-a needs KEY=VALUE pairs}"; shift 2 ;;
    --env-b)               ENV_B="${2:?--env-b needs KEY=VALUE pairs}"; shift 2 ;;
    --present)             USE_PRESENT=1; shift ;;
    --hitch)               USE_HITCH=1; shift ;;
    --warm)                USE_WARM=1; shift ;;
    --no-mem)              NO_MEM=1; shift ;;
    --frames)              FRAMES="${2:?--frames needs a number}"; shift 2 ;;
    --runs)                RUNS="${2:?--runs needs a number}"; shift 2 ;;
    --observe)             OBSERVE="${2:?--observe needs a process id}"; OBSERVE_SECONDS="${3:-}"; break ;;
    -h|--help)             sed -n '2,40p' "$0"; exit 0 ;;
    *)                     echo "unknown option: $1 (see --help)" >&2; exit 2 ;;
  esac
done

case "$FRAMES$RUNS" in *[!0-9]*) echo "--frames and --runs take whole numbers" >&2; exit 2 ;; esac
[ "$FRAMES" -ge 100 ] || { echo "--frames must be 100 or more (a 1% low needs at least one frame)" >&2; exit 2; }
[ "$RUNS" -ge 1 ] || { echo "--runs must be 1 or more" >&2; exit 2; }
if [ -n "$CAND_RT" ] && [ -n "$CX_APP" ]; then
  echo "use either --candidate or --crossover, not both" >&2; exit 2
fi

# Validate KEY=VALUE pairs passed via --env-a / --env-b so bad tokens fail at the boundary.
validate_env_pairs(){ # string
  local tok
  for tok in $1; do
    case "$tok" in
      [A-Za-z_][A-Za-z0-9_]*=*) ;;
      *) echo "invalid env entry '$tok' (expected KEY=VALUE)" >&2; exit 2 ;;
    esac
  done
}
validate_env_pairs "$ENV_A"
validate_env_pairs "$ENV_B"

PAGE_SIZE="$(/usr/sbin/sysctl -n hw.pagesize)"

footprint_mb(){ # pid...
  local args="" pid
  for pid in "$@"; do args="$args -pid $pid"; done
  # shellcheck disable=SC2086
  top -l 1 $args -stats pid,mem 2>/dev/null | awk '
    $1 ~ /^[0-9]+$/ { v = $2; sub(/[+-]$/, "", v); u = substr(v, length(v)); v = substr(v, 1, length(v) - 1)
                      if (v !~ /^[0-9.]+$/) { bad = 1; next }
                      if (u == "K") v /= 1024; else if (u == "G") v *= 1024; else if (u == "B") v /= 1048576; else if (u != "M") { bad = 1; next }
                      total += v }
    END { if (bad) exit 1; printf "%d\n", total }'
}

memory_sample(){ # pid...
  local total=0 swap comp
  if [ $# -gt 0 ]; then
    total="$(footprint_mb "$@")" || { echo "could not read the footprint from top" >&2; return 1; }
  fi
  swap="$(/usr/sbin/sysctl -n vm.swapusage | sed -n 's/.*used = \([0-9]*\)\.[0-9]*M.*/\1/p')"
  comp="$(vm_stat | sed -n 's/^Pages occupied by compressor: *\([0-9]*\)\./\1/p')"
  if [ -z "$swap" ] || [ -z "$comp" ]; then
    echo "could not read swap (sysctl vm.swapusage) or the compressor (vm_stat)" >&2; return 1
  fi
  printf '%s,%s,%s,%s\n' "$(date +%s)" "$total" "$swap" "$((comp * PAGE_SIZE / 1048576))"
}

# Read Apple GPU utilization (Device, Renderer, Tiler %) via IORegistry without sudo or attach.
gpu_sample(){
  /usr/sbin/ioreg -r -d 1 -w 0 -c IOAccelerator 2>/dev/null | awk '
    match($0, /"Device Utilization %"=([0-9]+)/)   { d = substr($0, RSTART + 23, RLENGTH - 23) }
    match($0, /"Renderer Utilization %"=([0-9]+)/) { r = substr($0, RSTART + 25, RLENGTH - 25) }
    match($0, /"Tiler Utilization %"=([0-9]+)/)    { t = substr($0, RSTART + 22, RLENGTH - 22) }
    END { if (d == "" || r == "" || t == "") exit 1; printf "%s,%s,%s\n", d, r, t }'
}

observe_loop(){ # csv seconds-or-empty pid
  local csv="$1" limit="$2" watched="$3" start mem cpu gpu
  start="$(date +%s)"
  echo "time,footprint_mb,swap_mb,compressed_mb,cpu_pct,gpu_device_pct,gpu_renderer_pct,gpu_tiler_pct" > "$csv"
  while kill -0 "$watched" 2>/dev/null; do
    mem="$(memory_sample "$watched")" || exit 1
    cpu="$(ps -o %cpu= -p "$watched" 2>/dev/null | awk '{ printf "%.1f", ($1 == "" ? 0 : $1) }')"
    gpu="$(gpu_sample 2>/dev/null || echo "-1,-1,-1")"
    printf '%s,%s,%s\n' "$mem" "$cpu" "$gpu" >> "$csv"
    if [ -n "$limit" ] && [ $(( $(date +%s) - start )) -ge "$limit" ]; then break; fi
    sleep 1
  done
}

observe_summary(){ # csv
  python3 - "$1" <<'PY'
import csv, statistics, sys

rows = list(csv.DictReader(open(sys.argv[1])))
if not rows:
    print("no samples recorded")
    sys.exit(0)

fp = [int(r["footprint_mb"]) for r in rows]
sw = [int(r["swap_mb"]) for r in rows]
cp = [int(r["compressed_mb"]) for r in rows]
cpu = [float(r["cpu_pct"]) for r in rows]
gd = [int(r["gpu_device_pct"]) for r in rows if int(r["gpu_device_pct"]) >= 0]
gr = [int(r["gpu_renderer_pct"]) for r in rows if int(r["gpu_renderer_pct"]) >= 0]
gt = [int(r["gpu_tiler_pct"]) for r in rows if int(r["gpu_tiler_pct"]) >= 0]

swap_delta = max(sw) - sw[0]
comp_delta = max(cp) - cp[0]
print("samples: %d" % len(rows))
print("memory : peak %d MB | swap+ %d MB | compressor+ %d MB" % (max(fp), swap_delta, comp_delta))
print("cpu    : p50 %.1f%% | peak %.1f%%" % (statistics.median(cpu), max(cpu)))
if gd:
    gd_p50 = statistics.median(gd)
    print("gpu    : device p50 %.0f%% (peak %d%%) | renderer p50 %.0f%% | tiler p50 %.0f%%"
          % (gd_p50, max(gd), statistics.median(gr), statistics.median(gt)))
else:
    gd_p50 = -1
    print("gpu    : unavailable (IOAccelerator counters not readable)")

hints = []
if gd_p50 >= 90:
    hints.append("GPU-bound (device p50 %.0f%%): lower resolution or disable Retina mode / enable MetalFX" % gd_p50)
if swap_delta >= 256:
    hints.append("Memory pressure (swap grew +%d MB): lower texture quality or close background apps" % swap_delta)
if not hints:
    if gd_p50 >= 0 and gd_p50 < 75 and statistics.median(cpu) >= 120:
        hints.append("CPU/translation-bound (GPU p50 %.0f%%, CPU p50 %.1f%%)" % (gd_p50, statistics.median(cpu)))
    else:
        hints.append("No severe GPU saturation or swap growth detected in this window")
print("verdict: " + "; ".join(hints))
PY
}

if [ -n "$OBSERVE" ]; then
  case "$OBSERVE" in *[!0-9]*) echo "--observe takes a process id" >&2; exit 2 ;; esac
  if [ -n "$OBSERVE_SECONDS" ]; then
    case "$OBSERVE_SECONDS" in *[!0-9]*) echo "--observe SECONDS must be a whole number" >&2; exit 2 ;; esac
  fi
  kill -0 "$OBSERVE" 2>/dev/null || { echo "no process $OBSERVE" >&2; exit 2; }
  OUT="$REPO/build/bench/observe-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT"
  echo "observing PID $OBSERVE ($(ps -o comm= -p "$OBSERVE")) -> $OUT/observe.csv; Ctrl-C stops"
  trap 'echo; observe_summary "$OUT/observe.csv"; exit 0' INT
  observe_loop "$OUT/observe.csv" "$OBSERVE_SECONDS" "$OBSERVE"
  observe_summary "$OUT/observe.csv"
  exit 0
fi

program_pids(){
  ps -axww -o pid=,command= | awk '/bench-frames\.exe/ && !/--bottle/ && !/winewrapper\.exe/ && !/awk/ { print $1 }'
}

sample_memory(){ # csv pid
  local csv="$1" watched="$2" pids
  echo "time,footprint_mb,swap_mb,compressed_mb" > "$csv"
  while kill -0 "$watched" 2>/dev/null; do
    pids="$(program_pids)"
    # shellcheck disable=SC2086
    memory_sample $pids >> "$csv" || exit 1
    sleep 1
  done
}

memory_summary(){ # csv -> "peak swap+ compr+"
  awk -F, 'NR == 2 { s0 = $3; c0 = $4 }
           NR > 1  { if ($2 > p) p = $2; if ($3 - s0 > ds) ds = $3 - s0; if ($4 - c0 > dc) dc = $4 - c0 }
           END     { printf "%d %d %d\n", p, ds, dc }' "$1"
}

check_runtime(){ # path flag
  [ -x "$1/bin/wine" ] || { echo "no FineWine runtime at $1 ($2)" >&2; exit 2; }
  [ -d "$1/lib/dxmt" ] || { echo "the runtime at $1 has no DXMT (lib/dxmt)" >&2; exit 2; }
}

if [ -z "$FW_RT" ]; then
  FW_RT="$REPO/build/finewine-runtime"
  [ -x "$FW_RT/bin/wine" ] || FW_RT="/Applications/FineWine.app/Contents/Resources/Runtime"
fi
check_runtime "$FW_RT" "--baseline"
if [ -n "$CAND_RT" ]; then check_runtime "$CAND_RT" "--candidate"; fi

CX_ROOT=""
if [ -n "$CX_APP" ]; then
  CX_ROOT="$CX_APP/Contents/SharedSupport/CrossOver"
  [ -x "$CX_ROOT/bin/wine" ] && [ -x "$CX_ROOT/bin/cxbottle" ] || { echo "no CrossOver at $CX_APP" >&2; exit 2; }
fi

CC="$REPO/build/llvm-mingw/bin/x86_64-w64-mingw32-clang"
[ -x "$CC" ] || CC="$(command -v x86_64-w64-mingw32-gcc || true)"
if [ -z "$CC" ] && [ -x /opt/homebrew/bin/x86_64-w64-mingw32-gcc ]; then CC=/opt/homebrew/bin/x86_64-w64-mingw32-gcc; fi
[ -n "$CC" ] || { echo "no Windows x64 compiler: scripts/build-fex.sh toolchain, or brew install mingw-w64" >&2; exit 2; }

WORK="$(mktemp -d)"
DXMT_CACHE="$(getconf DARWIN_USER_CACHE_DIR)dxmt/bench-frames.exe"
BOTTLE="finewine-bench-$$"
cleanup(){
  WINEPREFIX="$WORK/pfx-a" "$FW_RT/bin/wineserver" -k 2>/dev/null || true
  if [ -n "$CAND_RT" ]; then
    WINEPREFIX="$WORK/pfx-b" "$CAND_RT/bin/wineserver" -k 2>/dev/null || true
  elif [ -n "$ENV_B" ]; then
    WINEPREFIX="$WORK/pfx-b" "$FW_RT/bin/wineserver" -k 2>/dev/null || true
  fi
  if [ -n "$CX_ROOT" ]; then "$CX_ROOT/bin/cxbottle" --bottle "$BOTTLE" --delete --force >/dev/null 2>&1 || true; fi
  rm -rf "$WORK" "$DXMT_CACHE"
}
trap cleanup EXIT

"$CC" -O2 -o "$WORK/bench-frames.exe" "$REPO/tests/runtime/bench-frames.c" -ld3d11 -ld3dcompiler_47 -ldxguid -luuid \
  > "$WORK/build.log" 2>&1 || { echo "could not build tests/runtime/bench-frames.c:"; tail -n 5 "$WORK/build.log"; exit 1; }

OUT="$REPO/build/bench/$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT"
BENCH_ARGS="$FRAMES"
[ "$USE_PRESENT" = 1 ] && BENCH_ARGS="$BENCH_ARGS --present"
[ "$USE_HITCH" = 1 ] && BENCH_ARGS="$BENCH_ARGS --hitch"

LAUNCHER=""
start_fw(){ # runtime prefix extra-env frames-file stderr-file
  local rt="$1" pfx="$2" extra="$3" out="$4" err="$5"
  # shellcheck disable=SC2086
  env WINEPREFIX="$pfx" WINEDEBUG=-all WINEMSYNC=1 WINEDLLPATH="$rt/lib/dxmt" \
    WINEDLLOVERRIDES="winedbg.exe=d;winemenubuilder.exe=d;mscoree=d;mshtml=d" \
    $extra \
    "$rt/bin/wine" "$WORK/bench-frames.exe" $BENCH_ARGS </dev/null > "$out" 2> "$err" &
  LAUNCHER=$!
}
start_cx(){ # frames-file stderr-file
  # shellcheck disable=SC2086
  "$CX_ROOT/bin/wine" --bottle "$BOTTLE" --wait-children --no-convert 'C:\bench-frames.exe' $BENCH_ARGS \
    </dev/null > "$1" 2> "$2" &
  LAUNCHER=$!
}

run_one(){ # label kind rt pfx extra run-number clear-cache
  local label="$1" kind="$2" rt="$3" pfx="$4" extra="$5" n="$6" clear_cache="$7"
  local frames="$OUT/${label}-${n}-frames.txt" err="$OUT/${label}-${n}-stderr.log" csv="$OUT/${label}-${n}-memory.csv" summary="0 0 0"
  if [ "$clear_cache" = 1 ]; then
    rm -rf "$DXMT_CACHE" "$pfx/drive_c/users"/*/AppData/Local/dxmt 2>/dev/null || true
    rm -rf "$WORK/archive-${label}" 2>/dev/null || true
  fi
  if [ "$kind" = "fw" ]; then
    start_fw "$rt" "$pfx" "$extra" "$frames" "$err"
  else
    start_cx "$frames" "$err"
  fi
  if [ "$NO_MEM" = 0 ]; then
    sample_memory "$csv" "$LAUNCHER"
  fi
  wait "$LAUNCHER" || true
  tr -d '\r' < "$frames" > "$frames.tmp" && mv "$frames.tmp" "$frames"
  if ! grep -q '^frame_ms' "$frames"; then
    echo "$label run $n gave no frame times:" >&2
    tail -n 5 "$frames" >&2
    tail -n 10 "$err" >&2
    return 1
  fi
  if ! grep -qx 'dxmt 1' "$frames"; then
    echo "$label run $n did not draw with DXMT (winemetal.dll not loaded)" >&2; return 1
  fi
  if [ "$NO_MEM" = 0 ]; then
    summary="$(memory_summary "$csv")"
    if [ "${summary%% *}" = 0 ]; then
      echo "$label run $n: the program was never seen while sampling memory ($csv)" >&2; return 1
    fi
  fi
  echo "$label $n $frames $csv $summary" >> "$OUT/runs.txt"
}

LABEL_A="finewine"
LABEL_B=""
RT_B=""
if [ -n "$CAND_RT" ]; then
  LABEL_A="baseline"; LABEL_B="candidate"; RT_B="$CAND_RT"
elif [ -n "$ENV_B" ]; then
  LABEL_A="env-a"; LABEL_B="env-b"; RT_B="$FW_RT"
elif [ -n "$CX_ROOT" ]; then
  LABEL_B="crossover"
fi

echo "A ($LABEL_A): $FW_RT ($("$FW_RT/bin/wine" --version 2>/dev/null)) ${ENV_A:+env=[$ENV_A]}"
WINEPREFIX="$WORK/pfx-a" WINEDEBUG=-all WINEMSYNC=1 "$FW_RT/bin/wine" wineboot --init </dev/null >/dev/null 2>&1
WINEPREFIX="$WORK/pfx-a" "$FW_RT/bin/wineserver" -w 2>/dev/null || true
if [ -n "$RT_B" ]; then
  echo "B ($LABEL_B): $RT_B ($("$RT_B/bin/wine" --version 2>/dev/null)) ${ENV_B:+env=[$ENV_B]}"
  WINEPREFIX="$WORK/pfx-b" WINEDEBUG=-all WINEMSYNC=1 "$RT_B/bin/wine" wineboot --init </dev/null >/dev/null 2>&1
  WINEPREFIX="$WORK/pfx-b" "$RT_B/bin/wineserver" -w 2>/dev/null || true
elif [ -n "$CX_ROOT" ]; then
  echo "B (crossover): $CX_APP (bottle $BOTTLE, DXMT)"
  "$CX_ROOT/bin/cxbottle" --bottle "$BOTTLE" --create --template win10_64 \
    --param 'EnvironmentVariables:CX_GRAPHICS_BACKEND=dxmt' >/dev/null 2>&1 \
    || { echo "could not make the CrossOver bottle $BOTTLE" >&2; exit 1; }
  cp "$WORK/bench-frames.exe" "$HOME/Library/Application Support/CrossOver/Bottles/$BOTTLE/drive_c/"
fi
echo "mode: $([ "$USE_PRESENT" = 1 ] && echo present || echo offscreen), hitch=$([ "$USE_HITCH" = 1 ] && echo on || echo off), warm=$([ "$USE_WARM" = 1 ] && echo on || echo off), mem=$([ "$NO_MEM" = 1 ] && echo off || echo on)"
echo "$FRAMES frames, $RUNS runs each; results in $OUT"
: > "$OUT/runs.txt"

n=1
while [ "$n" -le "$RUNS" ]; do
  if [ "$USE_WARM" = 1 ]; then
    run_one "${LABEL_A}-cold" fw "$FW_RT" "$WORK/pfx-a" "$ENV_A" "$n" 1
    run_one "${LABEL_A}-warm" fw "$FW_RT" "$WORK/pfx-a" "$ENV_A" "$n" 0
    if [ -n "$RT_B" ]; then
      run_one "${LABEL_B}-cold" fw "$RT_B" "$WORK/pfx-b" "$ENV_B" "$n" 1
      run_one "${LABEL_B}-warm" fw "$RT_B" "$WORK/pfx-b" "$ENV_B" "$n" 0
    elif [ -n "$CX_ROOT" ]; then
      run_one "crossover-cold" cx "" "" "" "$n" 1
      run_one "crossover-warm" cx "" "" "" "$n" 0
    fi
  else
    run_one "$LABEL_A" fw "$FW_RT" "$WORK/pfx-a" "$ENV_A" "$n" 1
    if [ -n "$RT_B" ]; then
      run_one "$LABEL_B" fw "$RT_B" "$WORK/pfx-b" "$ENV_B" "$n" 1
    elif [ -n "$CX_ROOT" ]; then
      run_one "crossover" cx "" "" "" "$n" 1
    fi
  fi
  n=$((n + 1))
done

python3 - "$OUT/runs.txt" "$USE_HITCH" "$NO_MEM" <<'PY' | tee "$OUT/summary.txt"
import statistics, sys

WARM_UP = 5
show_hitch = sys.argv[2] == "1"
no_mem = sys.argv[3] == "1"
rows = {}
order = []

for line in open(sys.argv[1]):
    label, n, frames, _csv, peak, swap, comp = line.split()
    values, extra = [], {}
    for entry in open(frames):
        parts = entry.split()
        if parts[0] == "frame_ms":
            values.append(float(parts[1]))
        elif parts[0] in ("compile_ms", "create_ms", "first_use_ms", "hitch_max_ms"):
            extra[parts[0]] = float(parts[1])
    missing = {"compile_ms", "create_ms", "first_use_ms"} - extra.keys()
    if missing:
        sys.exit("%s: no %s" % (frames, ", ".join(sorted(missing))))
    values = values[WARM_UP:]
    ordered = sorted(values)
    slowest = ordered[-max(1, len(ordered) // 100):]
    row = [statistics.fmean(values), statistics.median(values), ordered[int(0.99 * (len(ordered) - 1))],
           1000.0 / statistics.fmean(slowest)]
    if show_hitch:
        row.append(extra.get("hitch_max_ms", 0.0))
    row.extend([extra["compile_ms"], extra["create_ms"], extra["first_use_ms"]])
    if not no_mem:
        row.extend([float(peak), float(swap), float(comp)])
    if label not in rows:
        order.append(label)
    rows.setdefault(label, []).append((n, row))

head = ["avg ms", "p50", "p99", "1% low fps"]
if show_hitch:
    head.append("hitch max")
head.extend(["compile", "create", "first use"])
if not no_mem:
    head.extend(["peak MB", "swap+ MB", "compr+ MB"])

print("%-20s" % "" + "".join("%11s" % h for h in head))
medians = {}
for label in order:
    runs = rows[label]
    for n, row in runs:
        print("%-20s" % ("%s #%s" % (label, n)) + "".join("%11.2f" % v for v in row))
    med = [statistics.median(r[i] for _, r in runs) for i in range(len(head))]
    medians[label] = med
    print("%-20s" % ("%s median" % label) + "".join("%11.2f" % v for v in med))

if len(order) == 2:
    a, b = medians[order[0]], medians[order[1]]
    deltas = []
    for av, bv in zip(a, b):
        if av == 0:
            deltas.append("n/a")
        else:
            deltas.append("%+.1f%%" % (100.0 * (bv - av) / av))
    print("%-20s" % "delta (B vs A)" + "".join("%11s" % d for d in deltas))
PY

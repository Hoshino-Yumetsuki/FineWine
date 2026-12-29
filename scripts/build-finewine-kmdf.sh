#!/usr/bin/env bash
# Build the KMDF runtime from pinned sources. No downloads, installation, or driver loading.
set -euo pipefail
export LC_ALL=C
REPO="$(cd "$(dirname "$0")/.." && pwd)"
source "$REPO/scripts/lib/sources-lock.sh"

usage() {
  echo "Usage: KMDF_MINGW_DIR=/path/to/x86_64-w64-mingw32 $0 WDF_CHECKOUT TUR_CHECKOUT OUTPUT_DIR"
  echo "Requires clang, lld-link, llvm-nm, llvm-dlltool, llvm-readobj, and LLVM-compatible MinGW-w64 DDK headers."
  echo "Set KMDF_ARCH=arm64 or amd64 (default amd64), KMDF_JOBS to adjust parallelism (default 8)."
}
if [ "${1:-}" = --help ]; then usage; exit 0; fi
if [ "$#" -ne 3 ]; then usage >&2; exit 2; fi
lock_load
case ${KMDF_ARCH:-amd64} in
  amd64) target=x86_64; machine=x64; dll_machine=i386:x86-64; arch_flags=(-D_AMD64_ -DAMD64 -mno-red-zone) ;;
  arm64) target=aarch64; machine=arm64; dll_machine=arm64; arch_flags=(-D_ARM64_ -DARM64 -mno-outline-atomics) ;;
  *) echo 'KMDF_ARCH must be arm64 or amd64' >&2; exit 2 ;;
esac
: "${KMDF_WDF_COMMIT:?missing WDF source pin}"
: "${KMDF_TUR_COMMIT:?missing TUR source pin}"
: "${KMDF_MINGW_DIR:?set to a local x86_64-w64-mingw32 sysroot with include/ddk/ntddk.h}"
wdf_repo="$(cd "$1" && pwd)"
tur_repo="$(cd "$2" && pwd)"
mkdir -p "$3"
out="$(cd "$3" && pwd)"
mingw="$(cd "$KMDF_MINGW_DIR" && pwd)"
ddk="$mingw/include/ddk"
kernel_lib="$mingw/lib/libntoskrnl.a"
[ -r "$ddk/ntddk.h" ] && [ -r "$kernel_lib" ] || {
  echo "Need MinGW-w64 DDK headers and lib/libntoskrnl.a under $mingw" >&2
  exit 1
}
case "${KMDF_JOBS:-8}" in
  ''|0*|*[!0-9]*) echo 'KMDF_JOBS must be a positive integer' >&2; exit 2 ;;
esac
for tool in clang lld-link llvm-nm llvm-dlltool llvm-readobj; do command -v "$tool" >/dev/null || { echo "Missing $tool on PATH" >&2; exit 1; }; done
wdf_rev="$(git -C "$wdf_repo" rev-parse --verify HEAD)"
tur_rev="$(git -C "$tur_repo" rev-parse --verify HEAD)"
lock_check Windows-Driver-Frameworks "$wdf_rev" "$KMDF_WDF_COMMIT"
lock_check TUR "$tur_rev" "$KMDF_TUR_COMMIT"

# Archive committed objects instead of trusting (or modifying) checkout contents.
work="$(mktemp -d "$out/.kmdf.XXXXXXXX")"
trap 'rm -rf "$work"' EXIT
mkdir "$work/wdf" "$work/tur" "$work/includes" "$work/obj"
git -C "$wdf_repo" archive "$wdf_rev" LICENSE src/framework src/publicinc/wdf/kmdf/1.33 | tar -xf - -C "$work/wdf"
git -C "$tur_repo" archive "$tur_rev" third-party/wdf | tar -xf - -C "$work/tur"
tur="$work/tur/third-party/wdf"
framework="$work/wdf/src/framework"
compat="$tur/compat"
cmp "$work/wdf/LICENSE" "$tur/LICENSE"
(cd "$work/wdf"; GIT_CEILING_DIRECTORIES="$work" git apply "$tur"/patches/*.patch)
public="$work/wdf/src/publicinc/wdf/kmdf/1.33"
includes="$work/includes"

# Normalize Microsoft include spelling on a scratch copy. Use explicit KMDF
# include groups so UMDF equivalents cannot shadow a kernel-mode header.
KMDF_INCLUDE_PATHS="$ddk
$mingw/include" perl -MFile::Find -e '
    my ($gen, $framework, $public, $compat) = @ARGV;
    my @dirs = ($compat, $public, "$framework/kmdf/inc/private",
      map { "$framework/shared/inc/$_" }
        qw(private/km private/common primitives/km primitives/common));
    my @source_dirs;
    find({ no_chdir => 1, wanted => sub {
      push @source_dirs, $_ if -d $_ && $_ !~ m{/(?:inc|um)(?:/|$)};
    }}, "$framework/kmdf/src", "$framework/shared");
    push @dirs, sort @source_dirs;
    my (%sal, %names, %local_names);
    for my $dir (@dirs) {
      opendir my $dh, $dir or die "$dir: $!";
      for my $name (sort readdir $dh) {
        next unless $name =~ /\.(?:h|hpp)$/i;
        my $key = lc $name;
        $local_names{"$dir/$key"} = $name;
        next if exists $names{$key};
        $names{$key} = $dir eq $compat ? $name : $key;
        if ($dir ne $compat) { symlink "$dir/$name", "$gen/$key" or die "symlink $key: $!"; }
      }
    }
    # The WDF sources were written for a case-insensitive SDK/DDK.
    my %sdk_names;
    for my $dir (split /\n/, $ENV{KMDF_INCLUDE_PATHS}) {
      opendir my $dh, $dir or die "$dir: $!";
      for my $name (readdir $dh) { $sdk_names{lc $name} //= $name if -f "$dir/$name"; }
    }
    find({ no_chdir => 1, wanted => sub {
      my $file = $_;
      return unless -f $file && $file =~ /\.(?:h|hpp|c|cpp)$/i;
      open my $in, "<", $file or die "$file: $!";
      local $/;
      my $text = <$in>;
      close $in;
      return unless defined $text;
      while ($text =~ /\b(_[A-Z][A-Za-z_0-9]*_|__(?:in(?:out)?|out|deref|drv|field|analysis|success|checkReturn|null(?:null)?terminated|post|pre|reserved|fallthrough)(?:_[a-zA-Z_0-9]+)*)\b([ \t]*\()?/g) {
        $sal{$1} ||= defined $2 ? 2 : 1;
      }
      (my $dir = $file) =~ s{/[^/]+$}{};
      $text =~ s{^([ \t]*\#\s*include\s*["<])([^">\n]+)}{
        my ($lhs, $header) = ($1, $2);
        $header =~ tr{\\}{/};
        my $lower = lc $header;
        if ($lower =~ /\.tmh$/) {
          open my $tmh, ">", "$gen/$lower" or die "$lower: $!";
        }
        my $local = $lhs =~ /"$/ ? $local_names{"$dir/$lower"} : undef;
        $lhs . ($local // $names{$lower} // ($lower =~ /\.tmh$/ ? $lower : ($sdk_names{$lower} // $header)));
      }gem;
      open my $out, ">", $file or die "$file: $!";
      print {$out} $text;
    }}, "$framework/kmdf", "$framework/shared", $public, $compat);
    open my $out, ">", "$gen/tur-sal-generated.h" or die $!;
    for my $key (sort keys %sal) {
      next unless $key =~ /^__/ || $key =~ /^_(?:In|Out|Ret|Success|Must_inspect|Check_return|IRQL|Field|When|At|Post|Pre|Analysis|Null|Maybenull|Notnull|Deref|Kernel|Readable|Writable|Reserved|Struct|Function|Use_decl|Acquires|Releases|Requires|Guarded|Interlocked|No_competing|Always|Group|Strict|COM_Outptr|Const|On_failure|Valid|Printf|Scanf|Raises|Benign|Lock|Has_lock|Create_lock|Reinitializes|Capture|Callback|Old|Frees|Allocates|Unchanged|Translates|Fallthrough|Dispatch)/;
      my $args = $sal{$key} == 2 ? "(...)" : "";
      print {$out} "#ifndef $key\n#define $key$args\n#endif\n";
    }
  ' "$includes" "$framework" "$public" "$compat"

# The MinGW C branch emits an external definition for each ntstrsafe inline
# on COFF. Give those header-only C helpers internal linkage, while leaving
# the C++ branch and all function bodies intact.
awk '
  /^#define _STRSAFE_EXTERN_C extern$/ { $NF = "static"; changed++ }
  { print }
  END { if (changed != 1) exit 1 }
' "$ddk/ntstrsafe.h" > "$includes/ntstrsafe.h" || {
  echo "Unexpected MinGW-w64 ntstrsafe.h inline definition" >&2
  exit 1
}

# MinGW marks IoFileObjectType as both dllimport and a pointer to the
# exported POBJECT_TYPE slot. The import already follows the IAT: expose
# the address of that slot to WDF, not the address of the type name.
awk '
  /^extern POBJECT_TYPE NTSYSAPI \*IoFileObjectType;$/ {
    print "extern POBJECT_TYPE NTSYSAPI IoFileObjectType;"
    print "#define IoFileObjectType (&IoFileObjectType)"
    changed++; next
  }
  { print }
  END { if (changed != 1) exit 1 }
' "$ddk/wdm.h" > "$work/wdm.h" || { echo 'Unexpected MinGW-w64 IoFileObjectType declaration' >&2; exit 1; }

# MinGW-w64 14's DDK predates ARM64. Use its 64-bit interlocked helpers,
# lookaside layout and natural I/O stack alignment, but not AMD64 intrinsics,
# CR8 access or the x86 processor control region. Only edit the scratch copy.
if [ "$machine" = arm64 ]; then
  awk '
    /^#if defined \(_M_AMD64\)$/ { print "#if defined (_M_AMD64) || defined (_M_ARM64)"; atomics++; next }
    /^#if !defined\(_AMD64_\) && !defined\(_IA64_\)$/ { print "#if !defined(_WIN64)"; layout++; next }
    /^#elif defined\(_M_ARM\)$/ { print "#elif defined(_M_ARM64)\n#include <finewine-arm64.h>"; branch++ }
    { print }
    END { if (atomics != 1 || layout != 5 || branch != 1) exit 1 }
  ' "$work/wdm.h" > "$includes/wdm.h" || { echo 'Unexpected MinGW-w64 wdm.h layout' >&2; exit 1; }
  sed 's/^#elif defined(_M_ARM)$/#elif defined(_M_ARM) || defined(_M_ARM64)/' "$ddk/ntddk.h" > "$includes/ntddk.h"
  cat > "$includes/finewine-arm64.h" <<'EOF'
#include <limits.h>
#define PASSIVE_LEVEL 0
#define LOW_LEVEL 0
#define APC_LEVEL 1
#define DISPATCH_LEVEL 2
#define HIGH_LEVEL 15
#define PAGE_SIZE 4096
#define PAGE_SHIFT 12L
#define KERNEL_STACK_SIZE 0x8000
#define YieldProcessor() __asm__ volatile("yield")
#define KeMemoryBarrier() __atomic_thread_fence(__ATOMIC_SEQ_CST)
NTHALAPI KIRQL NTAPI KeGetCurrentIrql(VOID);
NTHALAPI KIRQL NTAPI KfRaiseIrql(KIRQL);
NTHALAPI VOID NTAPI KfLowerIrql(KIRQL);
#define KeRaiseIrql(level,old) (*(old) = KfRaiseIrql(level))
#define KeLowerIrql(level) KfLowerIrql(level)
NTKERNELAPI PKTHREAD NTAPI KeGetCurrentThread(VOID);
NTKERNELAPI ULONG NTAPI KeGetCurrentProcessorNumber(VOID);
NTKERNELAPI VOID NTAPI KeQueryTickCount(PLARGE_INTEGER);
C_ASSERT(sizeof(IO_STACK_LOCATION) == 72);
C_ASSERT(sizeof(IRP) == 208);
C_ASSERT(sizeof(DRIVER_OBJECT) == 336);
EOF
else
  cp "$work/wdm.h" "$includes/wdm.h"
fi

# Use the standalone host's ACL-enforcing implementation (0225 or later).
# Wdmsec is normally a WDK static library, not a Windows kernel export.
cat > "$work/wdmsec.c" <<'EOF'
#include <ntddk.h>
#include <wdmsec.h>

const UNICODE_STRING SDDL_DEVOBJ_SYS_ALL_ADM_ALL = RTL_CONSTANT_STRING(L"D:P(A;;GA;;;SY)(A;;GA;;;BA)");
#undef IoCreateDeviceSecure
NTKERNELAPI NTSTATUS NTAPI IoCreateDeviceSecure(PDRIVER_OBJECT, ULONG, PUNICODE_STRING,
    DEVICE_TYPE, ULONG, BOOLEAN, PCUNICODE_STRING, LPCGUID, PDEVICE_OBJECT *);

NTSTATUS WdmlibIoCreateDeviceSecure(PDRIVER_OBJECT driver, ULONG extension_size,
    PUNICODE_STRING name, DEVICE_TYPE type, ULONG characteristics, BOOLEAN exclusive,
    PCUNICODE_STRING sddl, LPCGUID class_guid, PDEVICE_OBJECT *device)
{
    return IoCreateDeviceSecure(driver, extension_size, name, type, characteristics, exclusive, sddl, class_guid, device);
}
EOF

flags=(--target="$target-w64-mingw32" -ffreestanding -fms-extensions -fms-compatibility -fgnuc-version=4.2.1
  -fno-stack-protector -fno-ident -O2 -Wno-everything
  "-ffile-prefix-map=$work=." "${arch_flags[@]}"
  -D_WIN64 -DNTDDI_VERSION=0x0a00000c -D_WIN32_WINNT=0x0a00
  -DFX_CORE_KERNEL_MODE=1 -DFX_CORE_USER_MODE=2 -DFX_CORE_MODE=FX_CORE_KERNEL_MODE
  -DWDF_EVERYTHING_ALWAYS_AVAILABLE -DWDF_PRODUCTION_RELEASE=1
  -D__WDF_MAJOR_VERSION=1 -D__WDF_MINOR_VERSION=33
  -D__WDF_BUILD_NUMBER=0 -D__WDF_MAJOR_VERSION_STRING=01 -D__WDF_MINOR_VERSION_STRING=033
  -I"$compat" -I"$includes" -isystem "$ddk" -isystem "$mingw/include"
  -include "$compat/tur-wdf-prelude.h")
# Short diagnostic logs per TU keep parallel compiler errors readable.
compile() {
  local src="$1" obj="$2"
  local cxx=()
  case "$src" in *.cpp) cxx=(-std=gnu++14 -fno-exceptions -fno-rtti);; esac
  if ! clang "${flags[@]}" ${cxx[@]+"${cxx[@]}"} -c "$src" -o "$obj" > "$obj.log" 2>&1; then
    printf '\n%s\n' "$src" >&2
    cat "$obj.log" >&2
    return 1
  fi
}
objects=() pids=() failed=0
while IFS= read -r rel; do
  case "$rel" in
    ''|'#'*) continue ;;
    compat/tur-wdmsec.c) src="$work/wdmsec.c" ;;
    compat/*) src="$tur/$rel" ;;
    *) src="$framework/$rel" ;;
  esac
  obj="$work/obj/${rel//\//_}.obj"
  objects+=("$obj")
  compile "$src" "$obj" &
  pids+=("$!")
  if [ "${#pids[@]}" -ge "${KMDF_JOBS:-8}" ]; then
    for pid in "${pids[@]}"; do wait "$pid" || failed=1; done
    pids=()
    [ "$failed" = 0 ] || exit 1
  fi
done < "$tur/sources.txt"
for pid in ${pids[@]+"${pids[@]}"}; do wait "$pid" || failed=1; done
[ "$failed" = 0 ] || exit 1

# TurWdfEntry calls DriverEntry directly. Enforce its no-constructors contract
# rather than producing a driver with uninitialized C++ objects.
llvm-readobj --sections "${objects[@]}" > "$work/sections"
if grep -E 'Name: (\.ctors|\.init_array|\.CRT\$X[IC])' "$work/sections" >&2; then
  echo 'Unexpected initializer: TurWdfEntry does not run static constructors' >&2
  exit 1
fi

# Derive the unresolved set across the framework, then classify each symbol
# before building target-specific import libraries. The x64 MinGW archive
# supplies symbol names and data/function types only; it is never linked.
llvm-nm --format=posix --extern-only "${objects[@]}" | awk '$2 == "U" {print $1}' | sort -u > "$work/undefined"
llvm-nm --format=posix --extern-only --defined-only "${objects[@]}" | awk 'NF >= 2 {print $1}' | sort -u > "$work/defined"
comm -23 "$work/undefined" "$work/defined" | sed 's/^__imp_//' | sort -u > "$work/import-symbols"

# MinGW-w64's import archive describes most of the kernel ABI: a callable
# export has a thunk as well as __imp_X; a data export has only __imp_X.
# The newer exports below come from the MinGW DDK (extended timers), the
# pinned WDF build headers (newer I/O, time, pool and PoFx routines), and
# Microsoft's pinned fxverifierkm.h (two verifier routines). The archive
# need not contain them, but no other unresolved symbol may become an import.
llvm-nm --format=posix --extern-only --defined-only "$kernel_lib" > "$work/mingw-symbols"
cat > "$work/new-kernel-exports" <<'EOF'
ExAllocatePool2
ExAllocateTimer
ExCancelTimer
ExDeleteTimer
ExSetTimer
IoCreateDeviceSecure
IoGetActivityIdIrp
IoGetInitiatorProcess
IoOpenDriverRegistryKey
IoQueryFullDriverPath
IoSetActivityIdIrp
KeQuerySystemTimePrecise
PoFxActivateComponent
PoFxCompleteDevicePowerNotRequired
PoFxCompleteDirectedPowerDown
PoFxCompleteIdleCondition
PoFxCompleteIdleState
PoFxIdleComponent
PoFxRegisterDevice
PoFxReportDevicePoweredOn
PoFxSetDeviceIdleTimeout
PoFxStartDevicePowerManagement
PoFxUnregisterDevice
RtlQueryRegistryValuesEx
VfCheckNxPoolType
VfIsRuleClassEnabled
EOF
printf 'LIBRARY ntoskrnl.exe\nEXPORTS\n' > "$work/kernel.def"
printf 'LIBRARY WDFLDR.SYS\nEXPORTS\n' > "$work/loader.def"
printf 'LIBRARY hal.dll\nEXPORTS\n' > "$work/hal.def"
awk -v kernel="$work/kernel.def" -v loader="$work/loader.def" -v hal="$work/hal.def" -v machine="$machine" '
    FILENAME == ARGV[1] { if (NF >= 2) symbols[$1] = 1; next }
    FILENAME == ARGV[2] { newer[$1] = 1; next }
    $1 == "WdfRegisterLibrary" { print $1 >> loader; next }
    machine == "arm64" && /^(KeGetCurrentIrql|KfRaiseIrql|KfLowerIrql)$/ { print $1 >> hal; next }
    # The AMD64 DDK inlines these reads instead of importing them.
    machine == "arm64" && /^(KeQuerySystemTime|KeQueryTickCount)$/ { print $1 >> kernel; next }
    ("__imp_" $1) in symbols { print $1 (($1 in symbols) ? "" : " DATA") >> kernel; next }
    $1 in newer { print $1 >> kernel; next }
    { print "Unrecognized external symbol: " $1 > "/dev/stderr"; failed = 1 }
    END { exit failed }
  ' "$work/mingw-symbols" "$work/new-kernel-exports" "$work/import-symbols"
libs=()
for module in kernel loader hal; do
  if [ "$module" = hal ] && [ "$machine" != arm64 ]; then continue; fi
  llvm-dlltool -m "$dll_machine" -d "$work/$module.def" -l "$work/$module.lib"
  libs+=("$work/$module.lib")
done
lld-link /machine:"$machine" /driver /subsystem:native /entry:TurWdfEntry /nodefaultlib /timestamp:0 \
  "/out:$work/Wdf01000.sys" "${objects[@]}" "${libs[@]}"

llvm-readobj --file-headers --coff-imports "$work/Wdf01000.sys" > "$work/pe"
awk '
  /^Import \{/ { in_import = 1; next }
  /^}/ { in_import = 0 }
  in_import && $1 == "Name:" { dll = tolower($2) }
  in_import && $1 == "Symbol:" { print dll, $2 }
' "$work/pe" | sort -u > "$work/Wdf01000.imports"
{ awk 'NR > 2 { print "ntoskrnl.exe", $1 }' "$work/kernel.def"
  awk 'NR > 2 { print "wdfldr.sys", $1 }' "$work/loader.def"
  awk 'NR > 2 { print "hal.dll", $1 }' "$work/hal.def"; } | sort -u > "$work/expected-imports"
diff -u "$work/expected-imports" "$work/Wdf01000.imports"
mv "$work/Wdf01000.imports" "$work/Wdf01000.sys" "$out/"
printf 'Built %s\n' "$out/Wdf01000.sys"

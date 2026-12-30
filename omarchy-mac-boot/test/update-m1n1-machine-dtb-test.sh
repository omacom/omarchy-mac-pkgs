#!/bin/bash

set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/base-test.sh"

require_command dtc
require_command python3

# /etc/default/update-m1n1 gives stock update-m1n1 only the running Mac's own
# device tree of the newest kernel, when exactly one has the Mac's first
# compatible, and otherwise leaves DTBS to update-m1n1's default.
config=$ROOT/files/etc/default/update-m1n1
hook=$ROOT/files/usr/share/libalpm/hooks/95-omarchy-mac-m1n1-config.hook
[[ -f $config && -f $hook ]] || fail "the package ships /etc/default/update-m1n1 and its config hook"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# A device tree whose root has COMPATIBLE (space-separated).
dtb() {
  local out=$1 list="" word
  shift
  for word; do
    list="$list${list:+, }\"$word\""
  done
  mkdir -p "${out%/*}"
  printf '/dts-v1/;\n/ { #address-cells = <2>; #size-cells = <2>; compatible = %s; child { compatible = "apple,j604"; }; };\n' "$list" |
    dtc -q -I dts -O dtb -o "$out" - || fail "dtc builds the fixture $out"
}

# A fake root: the running Mac's compatible and the newest kernel's trees.
make_root() {
  local root=$1
  rm -rf "$root"
  mkdir -p "$root/proc/device-tree" "$root/usr/lib/omarchy-mac-boot/dtb-overlays" "$root/usr/bin"
  ln -s usr/lib "$root/lib"
  printf 'apple,j604\0apple,t8132\0apple,arm-platform\0' >"$root/proc/device-tree/compatible"
  dtb "$root/lib/modules/7.2.11-1-1.617-ARCH/dtbs/t8132-j604.dtb" apple,j604 apple,t8132 apple,arm-platform
  dtb "$root/lib/modules/7.3.0-1-1.703-ARCH/dtbs/t8132-j604.dtb" apple,j604 apple,t8132 apple,arm-platform
  dtb "$root/lib/modules/7.3.0-1-1.703-ARCH/dtbs/t8132-j623.dtb" apple,j623 apple,t8132 apple,arm-platform
  dtb "$root/lib/modules/7.3.0-1-1.703-ARCH/dtbs/t8122-j613.dtb" apple,j613 apple,t8122 apple,arm-platform
  dtb "$root/lib/modules/7.3.0-1-1.703-ARCH/dtbs/t8122-j613-25g83.dtb" apple,j613 apple,t8122 apple,arm-platform
}

# DTBS after update-m1n1's own `. /etc/default/update-m1n1` under sh -e, or
# "unset". OMARCHY_DTB_OVERLAYS=0 keeps the host's own overlays out.
configured() {
  local root=$1
  shift
  env -i PATH="${TEST_PATH:-/usr/bin:/bin}" OMARCHY_DTB_OVERLAYS=0 OMARCHY_DTB_OVERLAYS_ROOT="$root" "$@" sh -ec '
    . "$1"
    printf "%s" "${DTBS:-unset}"
  ' _ "$config" || fail "update-m1n1 sources the defaults file under sh -e (status $?)"
}

root=$tmp/root
newest=/lib/modules/7.3.0-1-1.703-ARCH/dtbs

make_root "$root"
[[ $(configured "$root") == "$newest/t8132-j604.dtb" ]] ||
  fail "a Mac gets its own device tree of the newest kernel ($(configured "$root"))"
[[ $(configured "$root/") == "$newest/t8132-j604.dtb" ]] ||
  fail "trailing slash in root keeps a clean DTBS path ($(configured "$root/"))"
pass "a Mac gets its own device tree of the newest kernel"

[[ $(configured "$root" DTBS=/x/y.dtb) == /x/y.dtb ]] || fail "a DTBS from the environment wins"
[[ $(configured "$root" OMARCHY_DTB_MACHINE=0) == unset ]] || fail "OMARCHY_DTB_MACHINE=0 keeps the default"
pass "a DTBS from the environment wins, and OMARCHY_DTB_MACHINE=0 keeps the default"

# Aurora's bootchain wrapper handles board filtering and kernel selection itself.
printf '#!/bin/bash\nAURORA_BOOTCHAIN=/usr/libexec/aurora/bootchain_arch.py\n' >"$root/usr/bin/update-m1n1"
[[ $(configured "$root") == unset ]] || fail "Aurora's bootchain update-m1n1 leaves DTBS unset"
rm -f "$root/usr/bin/update-m1n1"
pass "Aurora's bootchain update-m1n1 wrapper keeps DTBS unset"

printf 'apple,j613\0apple,t8122\0apple,arm-platform\0' >"$root/proc/device-tree/compatible"
[[ $(configured "$root") == unset ]] || fail "two device trees with the Mac's compatible keep the default"
printf 'apple,j999\0apple,t8199\0apple,arm-platform\0' >"$root/proc/device-tree/compatible"
[[ $(configured "$root") == unset ]] || fail "a Mac the kernel has no device tree for keeps the default"
printf 'linux,dummy-virt\0' >"$root/proc/device-tree/compatible"
[[ $(configured "$root") == unset ]] || fail "another machine keeps the default"
rm -f "$root/proc/device-tree/compatible"
[[ $(configured "$root") == unset ]] || fail "a machine without a device tree keeps the default"
pass "no device tree, another machine, or none or two matching device trees keep the default"

# Works on default installs with python3 and no dtc/fdtget, falls back to
# fdtget when python3 is absent, and leaves DTBS unset when neither is present.
make_root "$root"
mkdir -p "$tmp/bare" "$tmp/pyonly" "$tmp/fdtonly"
for tool in sh tr sort ls env grep awk; do
  ln -s "$(command -v "$tool")" "$tmp/bare/$tool"
  ln -s "$(command -v "$tool")" "$tmp/pyonly/$tool"
  ln -s "$(command -v "$tool")" "$tmp/fdtonly/$tool"
done
ln -s "$(command -v python3)" "$tmp/pyonly/python3"
[[ $(TEST_PATH=$tmp/pyonly configured "$root") == "$newest/t8132-j604.dtb" ]] ||
  fail "selects the Mac's device tree with python3 alone (no fdtget/dtc required)"
if command -v fdtget >/dev/null 2>&1; then
  ln -s "$(command -v fdtget)" "$tmp/fdtonly/fdtget"
  [[ $(TEST_PATH=$tmp/fdtonly configured "$root") == "$newest/t8132-j604.dtb" ]] ||
    fail "falls back to fdtget when python3 is absent"
fi
[[ $(TEST_PATH=$tmp/bare configured "$root") == unset ]] ||
  fail "without python3 or fdtget the default stays"
pass "selects with python3 alone (no dtc required), falls back to fdtget, and stays unset without either"

mkdir -p "$root/proc/1" && ln -s "$tmp/bare" "$root/proc/1/root"
[[ $(configured "$root") == unset ]] || fail "in a chroot (PID 1 has another root) the default stays"
rm -rf "$root/proc/1" && mkdir -p "$root/proc/1" && ln -s "$root" "$root/proc/1/root"
[[ $(configured "$root") == "$newest/t8132-j604.dtb" ]] || fail "PID 1 in the same root selects"
pass "in a chroot the default stays"

mkdir -p "$root/usr/lib/omarchy-mac-boot/dtb-overlays/t6000"
: >"$root/usr/lib/omarchy-mac-boot/dtb-overlays/t6000/ane.dtbo"
[[ $(configured "$root") == "$newest/t8132-j604.dtb" ]] || fail "an overlay for another device tree changes nothing"
mkdir -p "$root/usr/lib/omarchy-mac-boot/dtb-overlays/t8132"
: >"$root/usr/lib/omarchy-mac-boot/dtb-overlays/t8132/ane.dtbo"
[[ $(configured "$root") == unset ]] || fail "an overlay for the Mac's device tree leaves DTBS to dtb-overlays.sh"
pass "an overlay for the Mac's own device tree leaves DTBS to dtb-overlays.sh"

# Config upgrade hook sorts before 97-omarchy-mac-boot-ctxr.hook, skips
# chroots/unbooted roots/Aurora wrappers, and runs stock update-m1n1 on live boots.
[[ $(basename "$hook") < 97-omarchy-mac-boot-ctxr.hook ]] ||
  fail "config hook must sort before 97-omarchy-mac-boot-ctxr.hook"
grep -Fxq 'Target = etc/default/update-m1n1' "$hook" || fail "config hook missing etc/default/update-m1n1 target"
hook_cmd=$(sed -n "s|^Exec = /usr/bin/sh -c '\(.*\)'$|\1|p" "$hook")
mkdir -p "$tmp/hook-bin"
printf '#!/bin/bash\nexit "${CHROOT:-1}"\n' >"$tmp/hook-bin/systemd-detect-virt"
printf '#!/bin/bash\nexit "${BOOTED:-0}"\n' >"$tmp/hook-bin/systemd-notify"
printf '#!/bin/bash\necho ran >>"$HOOK_LOG"\n' >"$tmp/hook-bin/update-m1n1"
chmod +x "$tmp/hook-bin/"*
hook_cmd=${hook_cmd//\/usr\/bin\/update-m1n1/$tmp/hook-bin/update-m1n1}
export HOOK_LOG=$tmp/hook.log
: >"$HOOK_LOG"
PATH="$tmp/hook-bin:/usr/bin:/bin" sh -c "$hook_cmd"
[[ $(<"$HOOK_LOG") == ran ]] || fail "config hook runs stock update-m1n1 on a booted system"
: >"$HOOK_LOG"
CHROOT=0 PATH="$tmp/hook-bin:/usr/bin:/bin" sh -c "$hook_cmd"
BOOTED=1 PATH="$tmp/hook-bin:/usr/bin:/bin" sh -c "$hook_cmd"
[[ ! -s $HOOK_LOG ]] || fail "config hook skips chroots and unbooted roots"
printf '#!/bin/bash\n# AURORA_BOOTCHAIN\necho ran >>"$HOOK_LOG"\n' >"$tmp/hook-bin/update-m1n1"
PATH="$tmp/hook-bin:/usr/bin:/bin" sh -c "$hook_cmd"
[[ ! -s $HOOK_LOG ]] || fail "config hook skips Aurora's bootchain wrapper"
pass "95-omarchy-mac-m1n1-config.hook refreshes stock boot.bin on live upgrades only"

# The saved-modules and boot-ctxr hooks probe config with OMARCHY_DTB_MACHINE=0.
grep -Fq 'OMARCHY_DTB_OVERLAYS=0 OMARCHY_DTB_MACHINE=0 bash' "$ROOT/files/usr/share/libalpm/scripts/omarchy-mac-retire-saved-modules" ||
  fail "the saved-modules hook reads the defaults file with OMARCHY_DTB_MACHINE=0"
grep -Fq 'OMARCHY_DTB_OVERLAYS=0 OMARCHY_DTB_MACHINE=0 bash' "$ROOT/files/usr/share/libalpm/scripts/omarchy-mac-boot-ctxr" ||
  fail "the boot-ctxr hook probes the defaults file with OMARCHY_DTB_MACHINE=0"
pass "the saved-modules and boot-ctxr hooks probe the defaults file with OMARCHY_DTB_MACHINE=0"

# The variables the file uses for this are gone after it, under both sh -e and bash -euo pipefail.
leftover=$(env -i PATH=/usr/bin:/bin OMARCHY_DTB_OVERLAYS=0 OMARCHY_DTB_OVERLAYS_ROOT="$root" sh -ec '
  . "$1"
  set | grep -E "^omarchy_" || :
' _ "$config")
[[ -z $leftover ]] || fail "the defaults file leaves no omarchy_ variables ($leftover)"
bash_out=$(env -i PATH=/usr/bin:/bin OMARCHY_DTB_OVERLAYS=0 OMARCHY_DTB_OVERLAYS_ROOT="$root" bash -euo pipefail -c '
  . "$1"
  printf "%s" "${DTBS:-unset}"
' _ "$config")
[[ $bash_out == unset ]] || fail "sourcing under bash -euo pipefail succeeds cleanly ($bash_out)"
rm -rf "$root/usr/lib/modules" "$root/usr/lib/omarchy-mac-boot/dtb-overlays"
bash_empty=$(env -i PATH=/usr/bin:/bin OMARCHY_DTB_OVERLAYS=0 OMARCHY_DTB_OVERLAYS_ROOT="$root" bash -euo pipefail -c '
  . "$1"
  printf "%s" "${DTBS:-unset}"
' _ "$config")
[[ $bash_empty == unset ]] || fail "missing modules dir under bash -euo pipefail leaves DTBS unset ($bash_empty)"
pass "the defaults file leaves no variables of its own and sources cleanly under sh -e and bash -euo pipefail"

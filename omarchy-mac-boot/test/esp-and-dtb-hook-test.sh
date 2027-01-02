#!/bin/bash
# Tests for 95-omarchy-mac-dtb-overlays.hook coalescing (#457) and esp-space-guard.

set -euo pipefail
# shellcheck disable=SC1091
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/base-test.sh"

(( EUID != 0 )) || { pass "fixture roots are ignored as root; behaviour cases skipped"; exit 0; }

require_command gzip

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

overlay_hook="$ROOT/files/usr/share/libalpm/hooks/95-omarchy-mac-dtb-overlays.hook"
overlay_script="$ROOT/files/usr/share/libalpm/scripts/omarchy-mac-dtb-overlays"
space_guard="$ROOT/files/usr/lib/omarchy/mac-boot/esp-space-guard"
gate_hook="$ROOT/files/etc/boot/hooks/pre.d/05-omarchy-mac-limine-gate"
boot_update="$ROOT/bin/omarchy-mac-boot-update"

[[ -f $overlay_hook && -x $overlay_script && -x $space_guard && -x $gate_hook ]] ||
  fail "overlay hook, coalescing script, space guard, and Limine pre-hook are executable"
grep -Fxq "Exec = /usr/share/libalpm/scripts/omarchy-mac-dtb-overlays" "$overlay_hook" ||
  fail "95-omarchy-mac-dtb-overlays.hook delegates to omarchy-mac-dtb-overlays"
pass "overlay hook and ESP free-space guard files are present with expected modes"

# Stubs for findmnt, dtc/fdtoverlay/fdtget, and df (never reading host mounts).
mkdir -p "$work/bin"
cat >"$work/bin/findmnt" <<'SH'
#!/bin/bash
target=${*: -1}
if [[ ${TEST_ESP_UNMOUNTED:-0} == "1" ]]; then
  exit 1
elif [[ ${TEST_ESP_FSTYPE:-vfat} != "vfat" ]]; then
  printf '%s /\n' "$TEST_ESP_FSTYPE"
  exit 0
elif [[ -n ${TEST_MOUNTED_ESP:-} && $target == "$TEST_MOUNTED_ESP" ]]; then
  printf 'vfat /\n'
  exit 0
else
  exit 1
fi
SH
cat >"$work/bin/dtc" <<'SH'
#!/bin/bash
if [[ ${1:-} == "--version" ]]; then
  echo "Version: DTC v1.8.1"
  exit 0
fi
file=${!#}
[[ $file != /dev/null || ${*: -2:1} != -o ]] || file=/dev/stdin
[[ $(od -An -tx1 -N4 "$file" | tr -d ' \n') == "d00dfeed" ]]
SH
cat >"$work/bin/fdtoverlay" <<'SH'
#!/bin/bash
[[ $1 == "-i" && $3 == "-o" ]] || exit 1
{
  cat "$2"
  printf 'overlay %s\n' "${5##*/}"
} >"$4"
SH
cat >"$work/bin/fdtget" <<'SH'
#!/bin/bash
exit 1
SH
cat >"$work/bin/df" <<'SH'
#!/bin/bash
printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n'
printf '/dev/nvme0n1p4 %s 104857600 %s 25%% %s\n' \
  "${TEST_ESP_TOTAL_BYTES:-524288000}" "${TEST_ESP_AVAIL_BYTES:-280000000}" "${*: -1}"
SH
chmod +x "$work/bin/"*

# 1. Stage 2 content-verified coalescing in omarchy-mac-dtb-overlays (zero pacman.log reliance).
fake_root="$work/pacman-root"
calls="$work/m1n1-calls"
kver="7.3.0-aurora24-ARCH"

write_fdt() {
  local out=$1
  mkdir -p "${out%/*}"
  printf '\xd0\x0d\xfe\xeddtb %s\n' "${1##*/}" >"$out"
}

setup_overlay_fixture() {
  rm -rf "$fake_root"
  mkdir -p "$fake_root/var/lib/pacman" "$fake_root/etc/default" "$fake_root/etc/pacman.d" \
    "$fake_root/usr/lib/modules/$kver/dtbs" "$fake_root/usr/lib/asahi-boot" \
    "$fake_root/usr/lib/omarchy-mac-boot/dtb-overlays/t8132" "$fake_root/usr/bin" \
    "$fake_root/boot/efi/m1n1" "$fake_root/run"
  ln -s usr/lib "$fake_root/lib"
  write_fdt "$fake_root/usr/lib/modules/$kver/dtbs/t8132-j773g.dtb"
  write_fdt "$fake_root/usr/lib/omarchy-mac-boot/dtb-overlays/t8132/test.dtbo"
  printf 'm1n1-stage2\n' >"$fake_root/usr/lib/asahi-boot/m1n1.bin"
  printf 'u-boot-payload\n' >"$fake_root/usr/lib/asahi-boot/u-boot-nodtb.bin"
  printf 'display=2560x1440\n' >"$fake_root/etc/m1n1.conf"
  cat >"$fake_root/etc/default/update-m1n1" <<EOF
export LC_ALL=C
. "$ROOT/lib/dtb-overlays.sh"
dtb_overlays_update_m1n1 || :
EOF
  cat >"$fake_root/usr/bin/update-m1n1" <<'SH'
#!/bin/bash
set -e
echo "update-m1n1" >>"$TEST_M1N1_CALLS"
[ -e "$TEST_ROOT/etc/default/update-m1n1" ] && . "$TEST_ROOT/etc/default/update-m1n1"
[ -n "${M1N1_UPDATE_DISABLED:-}" ] && exit 0
if [[ -n ${TEST_ROOT:-} && -z ${DTBS:-} ]]; then
  DTBS=$(/bin/ls -d "$TEST_ROOT"/lib/modules/*-ARCH | sort -rV | head -1)/dtbs/*.dtb
fi
# Signature matched by dtb_overlays_supported:
: ${DTBS:=$(/bin/ls -d /lib/modules/*-ARCH | sort -rV | head -1)/dtbs/*.dtb}
: ${SOURCE:="/usr/lib/asahi-boot/"}
: ${M1N1:="$SOURCE/m1n1.bin"}
: ${U_BOOT:="$SOURCE/u-boot-nodtb.bin"}
: ${CONFIG:=/etc/m1n1.conf}
target=${1:-"$TEST_ROOT/boot/efi/m1n1/boot.bin"}
m1n1config="$TEST_ROOT/run/m1n1.conf"
: >"$m1n1config"
if [ -e "$TEST_ROOT$CONFIG" ]; then
  while read line; do
    case "$line" in
      "" | \#*) ;;
      chosen.*=* | display=* | mitigations=*) echo "$line" >>"$m1n1config" ;;
    esac
  done <"$TEST_ROOT$CONFIG"
fi
cat "$TEST_ROOT$M1N1" $DTBS >"${target}.new"
U_BOOT="$TEST_ROOT$U_BOOT"
gzip -c "$U_BOOT" >>"${target}.new"
cat "$m1n1config" >>"${target}.new"
mv -f "${target}.new" "$target"
if [[ ${TEST_PATCHED_CTXR:-0} == "1" && -f "$TEST_ROOT/boot/efi/m1n1/boot-ctxr.bin" ]]; then
  # boot-ctxr.bin marker for patched update-m1n1
  [[ ${TEST_FAIL_CTXR_STAGE:-0} != "1" ]] || exit 1
  cp -f "$target" "$TEST_ROOT/boot/efi/m1n1/boot-ctxr.bin"
fi
SH
  chmod +x "$fake_root/usr/bin/update-m1n1"
}

run_m1n1_hook() {
  PATH="$work/bin:$PATH" TEST_ROOT="$fake_root" TEST_M1N1_CALLS="$calls" \
    OMARCHY_DTB_OVERLAYS_ROOT="$fake_root" \
    bash "$fake_root/usr/bin/update-m1n1"
}

run_overlay_hook() {
  PATH="$work/bin:$PATH" TEST_ROOT="$fake_root" TEST_M1N1_CALLS="$calls" \
    TEST_MOUNTED_ESP="$fake_root/boot/efi" \
    OMARCHY_DTB_OVERLAYS_ROOT="$fake_root" \
    OMARCHY_MAC_BOOT_ROOT="$fake_root" \
    OMARCHY_ESP_PATH="$fake_root/boot/efi" \
    OMARCHY_MAC_DTB_OVERLAYS_UPDATE_M1N1="$fake_root/usr/bin/update-m1n1" \
    bash "$overlay_script"
}

# Combined kernel + overlay transaction where 95-m1n1-install.hook succeeded: skip duplicate write.
setup_overlay_fixture
: >"$fake_root/var/lib/pacman/db.lck"
: >"$calls"
run_m1n1_hook
[[ $(<"$calls") == "update-m1n1" ]] || fail "95-m1n1-install.hook built Stage 2"
: >"$calls"
run_overlay_hook || fail "overlay hook succeeds after 95-m1n1-install.hook"
[[ ! -s $calls ]] || fail "combined transaction skips duplicate update-m1n1 rebuild"
grep -aFq "overlay test.dtbo" "$fake_root/boot/efi/m1n1/boot.bin" ||
  fail "Stage 2 carries the applied overlay"
pass "combined kernel and overlay upgrade skips duplicate Stage 2 rebuild when ESP image matches"

# Standalone overlay removal with --logfile elsewhere (no pacman.log needed!): rebuilds Stage 2!
rm -f "$fake_root/usr/lib/omarchy-mac-boot/dtb-overlays/t8132/test.dtbo"
: >"$calls"
run_overlay_hook || fail "overlay removal rebuilds Stage 2"
[[ $(<"$calls") == "update-m1n1" ]] || fail "removed overlay triggers update-m1n1 without pacman.log"
! grep -aFq "overlay test.dtbo" "$fake_root/boot/efi/m1n1/boot.bin" ||
  fail "removed overlay is no longer present in Stage 2"
pass "standalone overlay removal rebuilds Stage 2 regardless of pacman --logfile or Include LogFile"

# Failed 95-m1n1-install.hook (including patched update-m1n1 failing on boot-ctxr.bin without logging to pacman.log): retries!
setup_overlay_fixture
: >"$fake_root/var/lib/pacman/db.lck"
printf 'stale-ctxr\n' >"$fake_root/boot/efi/m1n1/boot-ctxr.bin"
: >"$calls"
if TEST_PATCHED_CTXR=1 TEST_FAIL_CTXR_STAGE=1 run_m1n1_hook 2>/dev/null; then
  fail "simulated boot-ctxr.bin staging failure must fail 95-m1n1-install.hook"
fi
: >"$calls"
TEST_PATCHED_CTXR=1 run_overlay_hook || fail "overlay hook retries after failed boot-ctxr.bin stage"
[[ $(<"$calls") == "update-m1n1" ]] || fail "failed boot-ctxr.bin stage is retried by overlay hook"
cmp -s "$fake_root/boot/efi/m1n1/boot.bin" "$fake_root/boot/efi/m1n1/boot-ctxr.bin" ||
  fail "retried update-m1n1 refreshes boot-ctxr.bin to match boot.bin"
pass "failed 95-m1n1-install.hook (including boot-ctxr.bin failure) is retried without relying on pacman.log"

# Unlocked manual run (no db.lck) always runs update-m1n1, and Included DBPath is honoured.
rm -f "$fake_root/var/lib/pacman/db.lck"
: >"$calls"
run_overlay_hook || fail "unlocked manual run succeeds"
[[ $(<"$calls") == "update-m1n1" ]] || fail "unlocked manual run always executes update-m1n1"

mkdir -p "$fake_root/included-db"
: >"$fake_root/included-db/db.lck"
printf 'DBPath = /included-db\n' >"$fake_root/etc/pacman.d/custom-db.conf"
cat >"$fake_root/etc/pacman.conf" <<'CONF'
[options]
Include = /etc/pacman.d/custom-db.conf
CONF
: >"$calls"
run_overlay_hook || fail "Included DBPath coalescing succeeds"
[[ ! -s $calls ]] || fail "Included DBPath in pacman.conf is honoured"
pass "unlocked manual runs execute update-m1n1 and Included DBPath in pacman.conf is honoured"

# 2. esp-space-guard: mounted FAT check, .efi.new/.efi.tmp* cleanup, sequential multi-kernel, EST_UKI, and FALLBACK.
esp="$work/esp"
boot_dir="$work/boot"
limine_cfg="$work/limine.default"
mkdir -p "$esp/EFI/Linux" "$esp/EFI/limine" "$boot_dir"
printf 'ESP_PATH="%s"\n' "$esp" >"$limine_cfg"
truncate -s $(( 24 * 1024 * 1024 )) "$boot_dir/vmlinuz-linux-aurora"
truncate -s $(( 36 * 1024 * 1024 )) "$boot_dir/initramfs-linux-aurora.img"
truncate -s $(( 68 * 1024 * 1024 )) "$esp/EFI/Linux/omarchy_linux-aurora.efi"
: >"$esp/EFI/Linux/omarchy_linux-aurora.efi.tmp.stale"
: >"$esp/EFI/Linux/omarchy_linux-aurora.efi.new"
printf 'cmdline: rd.luks.key=/omarchy/luks-key\n' >"$esp/EFI/limine/limine.conf"

run_guard() {
  PATH="$work/bin:$PATH" \
    TEST_MOUNTED_ESP="$esp" \
    OMARCHY_ESP_PATH="$esp" \
    OMARCHY_LIMINE_DEFAULT="$limine_cfg" \
    OMARCHY_LIMINE_DROPINS="$work/no-dropins" \
    OMARCHY_BOOT_ROOT="$boot_dir" \
    bash "$space_guard"
}

# Unmounted /boot/efi directory (or non-FAT root filesystem): fails closed WITHOUT deleting files!
if TEST_ESP_UNMOUNTED=1 run_guard 2>"$work/guard.err"; then
  fail "unmounted ESP directory must fail closed"
fi
grep -Fq "not a mounted FAT filesystem" "$work/guard.err" ||
  fail "unmounted ESP error names unmounted FAT filesystem"
[[ -e $esp/EFI/Linux/omarchy_linux-aurora.efi.new ]] ||
  fail "unmounted directory is never modified by cleanup"
pass "unmounted /boot/efi directory fails closed before cleanup or df"

# Healthy mounted 500 MB FAT ESP: cleans both *.efi.new (staged-uki-copy.patch) and *.efi.tmp*!
TEST_ESP_AVAIL_BYTES=$(( 267 * 1024 * 1024 )) run_guard || fail "healthy 500 MB ESP passes preflight"
[[ ! -e $esp/EFI/Linux/omarchy_linux-aurora.efi.tmp.stale &&
   ! -e $esp/EFI/Linux/omarchy_linux-aurora.efi.new ]] ||
  fail "stale .efi.new and .efi.tmp* staging files are both cleaned"
pass "healthy mounted FAT ESP passes preflight and cleans both .efi.new and .efi.tmp* files"

# In-place single-kernel replacement with 80 MiB free (68 <= 80, post-copy 80 >= 64): passes.
TEST_ESP_AVAIL_BYTES=$(( 80 * 1024 * 1024 )) run_guard ||
  fail "in-place UKI replacement with 80 MiB free passes"

# Sequential multi-kernel hazard (140 MiB free, new 70 MiB UKI + 100 MiB in-place replacement):
# publishing the 70 MiB UKI leaves 70 MiB < 100 MiB needed to stage the replacement -> must refuse!
truncate -s $(( 30 * 1024 * 1024 )) "$boot_dir/vmlinuz-linux-aurora"
truncate -s $(( 62 * 1024 * 1024 )) "$boot_dir/initramfs-linux-aurora.img"
truncate -s $(( 100 * 1024 * 1024 )) "$esp/EFI/Linux/omarchy_linux-aurora.efi"
truncate -s $(( 24 * 1024 * 1024 )) "$boot_dir/vmlinuz-linux-extra"
truncate -s $(( 38 * 1024 * 1024 )) "$boot_dir/initramfs-linux-extra.img"
if TEST_ESP_AVAIL_BYTES=$(( 140 * 1024 * 1024 )) run_guard 2>"$work/guard.err"; then
  fail "sequential 70 MiB new UKI + 100 MiB replacement with 140 MiB free must be refused"
fi
grep -Fq "insufficient ESP headroom" "$work/guard.err" ||
  fail "sequential multi-kernel refusal reports insufficient ESP headroom"
rm -f "$boot_dir/vmlinuz-linux-extra" "$boot_dir/initramfs-linux-extra.img"
truncate -s $(( 24 * 1024 * 1024 )) "$boot_dir/vmlinuz-linux-aurora"
truncate -s $(( 36 * 1024 * 1024 )) "$boot_dir/initramfs-linux-aurora.img"
truncate -s $(( 68 * 1024 * 1024 )) "$esp/EFI/Linux/omarchy_linux-aurora.efi"
pass "sequential multi-kernel staging check catches second-copy ENOSPC before any write"

# OMARCHY_ESP_EST_UKI_MIB=128 with 140 MiB free and a net-new kernel (140 - 128 = 12 < 64): refuses!
rm -f "$esp/EFI/Linux/omarchy_linux-aurora.efi"
if OMARCHY_ESP_EST_UKI_MIB=128 TEST_ESP_AVAIL_BYTES=$(( 140 * 1024 * 1024 )) run_guard 2>"$work/guard.err"; then
  fail "OMARCHY_ESP_EST_UKI_MIB=128 with 140 MiB free on net-new UKI must fail 64 MiB floor"
fi
truncate -s $(( 68 * 1024 * 1024 )) "$esp/EFI/Linux/omarchy_linux-aurora.efi"
pass "OMARCHY_ESP_EST_UKI_MIB applies consistently to both transient staging and projected free space"

# MKINITCPIO_FALLBACK=yes with 110 MiB free, 68 MiB replacement and no existing fallback: refuses!
printf 'ESP_PATH="%s"\nMKINITCPIO_FALLBACK=yes\n' "$esp" >"$limine_cfg"
if TEST_ESP_AVAIL_BYTES=$(( 110 * 1024 * 1024 )) run_guard 2>"$work/guard.err"; then
  fail "MKINITCPIO_FALLBACK=yes with 110 MiB free and new fallback UKI must be refused"
fi
TEST_ESP_AVAIL_BYTES=$(( 267 * 1024 * 1024 )) run_guard ||
  fail "MKINITCPIO_FALLBACK=yes with 267 MiB free passes"
printf 'ESP_PATH="%s"\n' "$esp" >"$limine_cfg"
pass "MKINITCPIO_FALLBACK=yes fallback UKI space is accounted for"

# 3. 05-omarchy-mac-limine-gate boot-hook contract: 100 skips inactive Limine, 101 stops caller on low space!
cat >"$work/bin/limine-inactive" <<'SH'
#!/bin/bash
exit 100
SH
cat >"$work/bin/limine-active" <<'SH'
#!/bin/bash
exit 0
SH
chmod +x "$work/bin/limine-inactive" "$work/bin/limine-active"

# Simulate omarchy-boot-rebuild / limine-entry-tool pre-hook runner:
# rc == 0 -> run rebuild; 1..99 -> warning only, still runs rebuild;
# rc == 100 -> skip inactive loader cleanly (exit 0); rc > 100 -> fatal abort!
run_boot_hook_caller() {
  local rc=0
  "$@" || rc=$?
  if (( rc == 0 )); then
    echo "limine-update" >>"$work/caller-calls"
    return 0
  elif (( rc < 100 )); then
    echo "limine-update-after-warning-$rc" >>"$work/caller-calls"
    return 0
  elif (( rc == 100 )); then
    return 0
  else
    return "$rc"
  fi
}

: >"$work/caller-calls"
run_boot_hook_caller env OMARCHY_LIMINE_READY="$work/bin/limine-inactive" \
  OMARCHY_ESP_SPACE_GUARD="$space_guard" bash "$gate_hook" ||
  fail "inactive Limine status 100 skips cleanly without failing caller"
[[ ! -s $work/caller-calls ]] || fail "inactive Limine skips limine-update"

caller_rc=0
run_boot_hook_caller env PATH="$work/bin:$PATH" TEST_MOUNTED_ESP="$esp" \
  TEST_ESP_AVAIL_BYTES=$(( 40 * 1024 * 1024 )) \
  OMARCHY_LIMINE_READY="$work/bin/limine-active" OMARCHY_ESP_SPACE_GUARD="$space_guard" \
  OMARCHY_ESP_PATH="$esp" OMARCHY_LIMINE_DEFAULT="$limine_cfg" \
  OMARCHY_BOOT_ROOT="$boot_dir" bash "$gate_hook" 2>/dev/null || caller_rc=$?
(( caller_rc == 101 )) ||
  fail "05-omarchy-mac-limine-gate returns fatal status 101 (>=100, !=100) on low ESP space (got $caller_rc)"
[[ ! -s $work/caller-calls ]] ||
  fail "caller aborts before limine-update when 05-omarchy-mac-limine-gate returns 101"

# omarchy-mac-boot-update stops before omarchy-mac-limine-cmdline / limine-update when ESP is full or unmounted.
update_calls="$work/update-calls"
: >"$update_calls"
printf '#!/bin/bash\nexit 0\n' >"$work/bin/omarchy-hw-apple-silicon"
chmod +x "$work/bin/omarchy-hw-apple-silicon"
for stub_cmd in update-grub limine-update omarchy-mac-limine-deploy; do
  cat >"$work/bin/$stub_cmd" <<SH
#!/bin/bash
echo "$stub_cmd" >>"$update_calls"
SH
  chmod +x "$work/bin/$stub_cmd"
done
ln -sf "$ROOT/bin/omarchy-mac-limine-active" "$work/bin/omarchy-mac-limine-active"
ln -sf "$ROOT/bin/omarchy-mac-limine-cmdline" "$work/bin/omarchy-mac-limine-cmdline"
: >"$work/limine.enabled"
printf "ESP_PATH='%s' # fixture esp\nKERNEL_CMDLINE[default]=\"rw\"\n" "$esp" >"$work/limine.default"
printf 'GRUB_CMDLINE_LINUX="rd.luks.name=abc=root"\nGRUB_CMDLINE_LINUX_DEFAULT="quiet"\n' >"$work/grub.default"
printf 'UUID=root-uuid / btrfs subvol=@ 0 0\n' >"$work/fstab"

if PATH="$work/bin:$PATH" TEST_MOUNTED_ESP="$esp" TEST_ESP_AVAIL_BYTES=$(( 40 * 1024 * 1024 )) \
  OMARCHY_MAC_BOOT_UPDATE_GRUB=0 \
  OMARCHY_LIMINE_GATE="$work/limine.enabled" \
  OMARCHY_LIMINE_DEFAULT="$work/limine.default" \
  OMARCHY_GRUB_DEFAULT="$work/grub.default" \
  OMARCHY_FSTAB="$work/fstab" \
  OMARCHY_BOOT_ROOT="$boot_dir" \
  bash "$boot_update" 2>/dev/null; then
  fail "omarchy-mac-boot-update must abort before limine-update when ESP headroom fails"
fi
! grep -Fq "limine-update" "$update_calls" ||
  fail "limine-update is never called when ESP free-space preflight fails"
grep -Fxq 'KERNEL_CMDLINE[default]="rw"' "$work/limine.default" ||
  fail "limine defaults are not rewritten when ESP free-space preflight fails"
pass "05-omarchy-mac-limine-gate (exit 101) and omarchy-mac-boot-update enforce ESP preflight cleanly"

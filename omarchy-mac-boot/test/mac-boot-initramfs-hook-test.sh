#!/bin/bash

set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/base-test.sh"

hook=$ROOT/files/usr/share/libalpm/hooks/91-omarchy-mac-boot-initramfs.hook
script=$ROOT/files/usr/share/libalpm/scripts/omarchy-mac-boot-initramfs

# Hook trigger and action contract: no duplicate usr/lib/initcpio/install/* trigger.
! grep -Fxq 'Target = usr/lib/initcpio/install/*' "$hook" ||
  fail "91-omarchy-mac-boot-initramfs.hook does not duplicate usr/lib/initcpio/install/*"
for target in \
  'etc/mkinitcpio.conf.d/00-omarchy-hooks.conf' \
  'etc/mkinitcpio.conf.d/omarchy_*.conf' \
  'usr/lib/udev/rules.d/90-omarchy-mac-kbd-backlight.rules' \
  'etc/initcpio/install/*' \
  'usr/lib/omarchy/initcpio/*'; do
  grep -Fxq "Target = $target" "$hook" || fail "91-omarchy-mac-boot-initramfs.hook watches $target"
done
grep -Fxq 'Exec = /usr/share/libalpm/scripts/omarchy-mac-boot-initramfs' "$hook" &&
  grep -Fxq 'NeedsTargets' "$hook" ||
  fail "91-omarchy-mac-boot-initramfs.hook runs omarchy-mac-boot-initramfs with NeedsTargets"
pass "91-omarchy-mac-boot-initramfs.hook has deduplicated targets and invokes the content-hash helper"

(( EUID != 0 )) || { pass 'fixture roots are ignored as root; behaviour cases skipped'; exit 0; }

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

fake_root=$tmp/root
calls=$tmp/calls
received_targets=$tmp/targets
stub_mkinitcpio=$tmp/mkinitcpio-hook
state=$fake_root/var/lib/omarchy-mac-boot/initramfs.sha256

mkdir -p \
  "$fake_root/etc/mkinitcpio.conf.d" \
  "$fake_root/etc/initcpio/install" \
  "$fake_root/usr/lib/omarchy/initcpio" \
  "$fake_root/usr/lib/udev/rules.d"

cat >"$stub_mkinitcpio" <<'SH'
#!/bin/bash
set -euo pipefail
echo "$*" >>"$TEST_CALLS"
cat >"$TEST_TARGETS"
if [[ -n ${FAIL_MKINITCPIO:-} ]]; then
  exit 1
fi
SH
chmod +x "$stub_mkinitcpio"

printf 'HOOKS=(base systemd)\n' >"$fake_root/etc/mkinitcpio.conf.d/00-omarchy-hooks.conf"
printf 'MODULES=(btrfs)\n' >"$fake_root/etc/mkinitcpio.conf.d/90-omarchy-mac.conf"
printf 'build() { :; }\n' >"$fake_root/etc/initcpio/install/omarchy-vendorfw"
printf '#!/bin/bash\n' >"$fake_root/usr/lib/omarchy/initcpio/omarchy-mac-encrypt"
printf 'ACTION=="add"\n' >"$fake_root/usr/lib/udev/rules.d/90-omarchy-mac-kbd-backlight.rules"

run_hook() {
  local input=${1:-etc/mkinitcpio.conf.d/00-omarchy-hooks.conf}
  printf '%s\n' "$input" |
    TEST_CALLS=$calls \
    TEST_TARGETS=$received_targets \
    OMARCHY_MAC_BOOT_ROOT=$fake_root \
    OMARCHY_MAC_BOOT_MKINITCPIO_HOOK=$stub_mkinitcpio \
    OMARCHY_MAC_BOOT_INITRAMFS_STATE=$state \
    bash "$script"
}

# Without any kernel preset, the hook exits cleanly without recording a hash.
: >"$calls"
run_hook || fail "hook exits 0 when no mkinitcpio presets exist"
[[ ! -s $calls && ! -e $state ]] ||
  fail "no presets means no rebuild and no state file written"
pass "missing presets skip rebuild without recording state"

# First run with a preset rebuilds once, forwards targets, and records the hash.
mkdir -p "$fake_root/etc/mkinitcpio.d"
printf "PRESETS=('default')\n" >"$fake_root/etc/mkinitcpio.d/linux-aurora.preset"
: >"$calls"
: >"$received_targets"
run_hook $'etc/mkinitcpio.conf.d/00-omarchy-hooks.conf\netc/initcpio/install/omarchy-splash' ||
  fail "initial run rebuilds when no prior state exists"
[[ $(cat "$calls") == "install" ]] || fail "initial run calls mkinitcpio install once" "$(cat "$calls")"
grep -Fxq 'etc/mkinitcpio.conf.d/00-omarchy-hooks.conf' "$received_targets" &&
  grep -Fxq 'etc/initcpio/install/omarchy-splash' "$received_targets" ||
  fail "initial run forwards pacman targets to mkinitcpio install"
[[ -s $state ]] || fail "initial run writes the SHA-256 state file"
pass "initial run rebuilds, forwards targets, and records the content hash"

# Byte-identical reinstall (e.g. routine omarchy-settings upgrade) skips rebuild.
: >"$calls"
run_hook || fail "unchanged inputs exit 0"
[[ ! -s $calls ]] || fail "byte-identical inputs skip mkinitcpio install" "$(cat "$calls")"
pass "unchanged initramfs inputs skip redundant rebuild"

# Pacman backup files (.pacnew/.pacsave/.pacorig) do not trigger a rebuild.
printf 'backup\n' >"$fake_root/etc/mkinitcpio.conf.d/00-omarchy-hooks.conf.pacnew"
printf 'backup\n' >"$fake_root/etc/initcpio/install/omarchy-vendorfw.pacsave"
printf 'backup\n' >"$fake_root/usr/lib/omarchy/initcpio/omarchy-mac-encrypt.pacorig"
: >"$calls"
run_hook || fail "pacnew/pacsave/pacorig files exit 0"
[[ ! -s $calls ]] || fail "pacnew/pacsave/pacorig files do not trigger a rebuild" "$(cat "$calls")"
rm -f \
  "$fake_root/etc/mkinitcpio.conf.d/00-omarchy-hooks.conf.pacnew" \
  "$fake_root/etc/initcpio/install/omarchy-vendorfw.pacsave" \
  "$fake_root/usr/lib/omarchy/initcpio/omarchy-mac-encrypt.pacorig"
pass "pacman backup files are ignored by the content hash"

# Changing any watched drop-in, hook, payload, or udev rule triggers a rebuild.
printf 'HOOKS=(base systemd sd-encrypt)\n' >"$fake_root/etc/mkinitcpio.conf.d/00-omarchy-hooks.conf"
: >"$calls"
run_hook || fail "modified drop-in rebuilds"
[[ $(cat "$calls") == "install" ]] || fail "modified 00-omarchy-hooks.conf triggers rebuild"

printf 'build() { add_binary foo; }\n' >"$fake_root/etc/initcpio/install/omarchy-vendorfw"
: >"$calls"
run_hook || fail "modified etc/initcpio/install hook rebuilds"
[[ $(cat "$calls") == "install" ]] || fail "modified etc/initcpio/install file triggers rebuild"

printf '#!/bin/bash\n# updated\n' >"$fake_root/usr/lib/omarchy/initcpio/omarchy-mac-encrypt"
: >"$calls"
run_hook || fail "modified usr/lib/omarchy/initcpio payload rebuilds"
[[ $(cat "$calls") == "install" ]] || fail "modified usr/lib/omarchy/initcpio file triggers rebuild"

printf 'ACTION=="add", ATTR{brightness}="128"\n' >"$fake_root/usr/lib/udev/rules.d/90-omarchy-mac-kbd-backlight.rules"
: >"$calls"
run_hook || fail "modified kbd backlight rule rebuilds"
[[ $(cat "$calls") == "install" ]] || fail "modified udev rule triggers rebuild"
pass "changes to drop-ins, initcpio hooks, payload scripts, and udev rules trigger rebuilds"

# Symlink target changes and edits through symlinks both trigger rebuilds.
printf 'v1\n' >"$tmp/link-target"
ln -s "$tmp/link-target" "$fake_root/usr/lib/omarchy/initcpio/linked-helper"
: >"$calls"
run_hook || fail "added symlink rebuilds"
[[ $(cat "$calls") == "install" ]] || fail "added symlink triggers rebuild"

printf 'v2\n' >"$tmp/link-target"
: >"$calls"
run_hook || fail "edit through symlink rebuilds"
[[ $(cat "$calls") == "install" ]] || fail "content change through symlink triggers rebuild"

rm "$fake_root/usr/lib/omarchy/initcpio/linked-helper"
: >"$calls"
run_hook || fail "removed payload file rebuilds"
[[ $(cat "$calls") == "install" ]] || fail "removed payload file triggers rebuild"
pass "symlink additions, target edits, and file removals trigger rebuilds"

# Failed mkinitcpio install exits non-zero and does not advance the recorded hash.
previous_state=$(cat "$state")
printf 'MODULES=(btrfs apple_pmp)\n' >"$fake_root/etc/mkinitcpio.conf.d/90-omarchy-mac.conf"
: >"$calls"
if FAIL_MKINITCPIO=1 run_hook; then
  fail "failed mkinitcpio install propagates non-zero exit status"
fi
[[ $(cat "$calls") == "install" ]] || fail "failed run attempted mkinitcpio install"
[[ $(cat "$state") == "$previous_state" ]] ||
  fail "failed rebuild leaves previous state hash intact so the next run retries"

: >"$calls"
run_hook || fail "retry after failed rebuild succeeds"
[[ $(cat "$calls") == "install" ]] || fail "retry after failed rebuild runs mkinitcpio install"
[[ $(cat "$state") != "$previous_state" ]] || fail "successful retry advances the recorded hash"
pass "failed rebuilds preserve the prior hash and retry cleanly on the next run"

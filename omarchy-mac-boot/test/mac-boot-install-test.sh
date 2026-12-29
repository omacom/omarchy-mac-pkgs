#!/bin/bash

set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/base-test.sh"

# install DESTDIR stages the whole omarchy-mac-boot package from this source:
# commands, sourced modules and the initramfs/first-boot payload in files/.
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
stage=$tmp/stage

if bash "$ROOT/install" relative 2>/dev/null; then fail "a relative staging directory is refused"; fi
if bash "$ROOT/install" / 2>/dev/null; then fail "the live root is refused"; fi
bash "$ROOT/install" "$stage"
pass "install stages into an absolute directory only"

while IFS= read -r -d '' file; do
  path=${file#"$ROOT/files/"}
  staged=$stage/$path
  if [[ -L $file ]]; then
    [[ -L $staged && $(readlink "$staged") == "$(readlink "$file")" ]] || fail "$path stays a symlink to $(readlink "$file")"
    continue
  fi
  cmp -s "$file" "$staged" || fail "$path is staged byte for byte"
  mode=644
  [[ -x $file ]] && mode=755
  [[ $(stat -c %a "$staged") == "$mode" ]] || fail "$path is staged with mode $mode"
done < <(find "$ROOT/files" \( -type f -o -type l \) -print0)
[[ ! -e $stage/boot ]] || fail "staging writes nothing to the boot partition"
cmp -s "$ROOT/LICENSE" "$stage/usr/share/licenses/omarchy-mac-boot/LICENSE" || fail "the license is staged"
for file in "$ROOT"/bin/*; do
  [[ -x $stage/usr/bin/${file##*/} ]] || fail "${file##*/} is staged as a command"
done
pass "every payload file keeps its installed path, content and mode"

# omarchy-lifecycle-dispatch runs only root-owned entrypoints nobody else can write.
for file in "$ROOT"/entrypoints/*; do
  staged=$stage/usr/lib/omarchy/mac-boot/${file##*/}
  cmp -s "$file" "$staged" && [[ $(stat -c %a "$staged") == 755 ]] ||
    fail "${file##*/} is staged as a mode 755 dispatch entrypoint"
done
[[ $(stat -c %a "$stage/usr/lib/omarchy/mac-boot") == 755 ]] || fail "the entrypoint directory is writable by root only"
for operation in provision-prepare provision-commit provision-verify luks-slots; do
  [[ -x $stage/usr/lib/omarchy/mac-boot/$operation ]] || fail "$operation is staged"
done
pass "the provisioning entrypoints are staged where omarchy-lifecycle-dispatch looks for them"

# Speaker protection is omarchy-mac's alone: these presets enable their own units
# and leave speakersafetyd to Arch's catch-all disable.
require_command systemctl
for unit in speakersafetyd NetworkManager; do
  install -Dm644 /dev/stdin "$stage/usr/lib/systemd/system/$unit.service" <<<$'[Service]\nExecStart=/usr/bin/true\n[Install]\nWantedBy=multi-user.target'
done
echo 'disable *' >"$stage/usr/lib/systemd/system-preset/99-default.preset"
systemctl --root="$stage" preset speakersafetyd.service NetworkManager.service >/dev/null 2>&1
[[ -L $stage/etc/systemd/system/multi-user.target.wants/NetworkManager.service ]] || fail "the boot presets enable their own units"
[[ $(systemctl --root="$stage" is-enabled speakersafetyd.service 2>/dev/null) == disabled ]] ||
  fail "the boot presets leave speakersafetyd to omarchy-mac"
pass "the boot presets leave speakersafetyd to omarchy-mac"

# Every shipped mkinitcpio drop-in and initcpio payload rebuilds the initramfs
# (usr/lib/initcpio/* is already covered by 90-mkinitcpio-install.hook and
# 90-mkinitcpio-apple-install.hook).
hook=$ROOT/files/usr/share/libalpm/hooks/91-omarchy-mac-boot-initramfs.hook
settings_hook=$ROOT/files/usr/share/libalpm/hooks/92-omarchy-mac-boot-settings-initramfs.hook
for dropin in "$ROOT"/files/etc/mkinitcpio.conf.d/*.conf; do
  grep -Fxq "Target = etc/mkinitcpio.conf.d/${dropin##*/}" "$hook" || fail "the ALPM hook matches ${dropin##*/}"
done
for target in 'etc/initcpio/install/omarchy-vendorfw' 'usr/lib/omarchy/initcpio/*'; do
  grep -Fxq "Target = $target" "$hook" || fail "the ALPM hook matches $target"
done
! grep -Fxq 'Target = usr/lib/initcpio/install/*' "$hook" ||
  fail "the ALPM hook does not duplicate usr/lib/initcpio/install/* from 90-mkinitcpio hooks"
grep -Fxq 'Exec = /usr/share/libalpm/scripts/mkinitcpio install' "$hook" ||
  fail "91-omarchy-mac-boot-initramfs.hook keeps the mkinitcpio install Exec contract"
grep -Fxq 'Exec = /usr/share/libalpm/scripts/omarchy-mac-boot-initramfs' "$settings_hook" ||
  fail "92-omarchy-mac-boot-settings-initramfs.hook invokes omarchy-mac-boot-initramfs"
[[ -f $stage/usr/share/libalpm/hooks/92-omarchy-mac-boot-settings-initramfs.hook ]] ||
  fail "92-omarchy-mac-boot-settings-initramfs.hook is staged"
[[ -x $stage/usr/share/libalpm/scripts/omarchy-mac-boot-initramfs ]] ||
  fail "omarchy-mac-boot-initramfs is staged as executable"
[[ -x $stage/usr/lib/initcpio/post/omarchy-mac-boot-initramfs ]] ||
  fail "initcpio post hook omarchy-mac-boot-initramfs is staged as executable"
pass "the ALPM hooks rebuild the initramfs for every shipped drop-in, initcpio file, and settings asset"

# The device tree overlay directory is this package's, empty, for other
# packages to drop overlays into. Its hook fires on an overlay, never on the
# directory alone, so upgrading this package does not rebuild m1n1 stage 2.
overlays=usr/lib/omarchy-mac-boot/dtb-overlays
[[ -d $stage/$overlays && -z $(ls -A "$stage/$overlays") && $(stat -c %a "$stage/$overlays") == 755 ]] ||
  fail "the empty overlay directory is staged"
hook=$ROOT/files/usr/share/libalpm/hooks/95-omarchy-mac-dtb-overlays.hook
target=$(sed -n 's/^Target = //p' "$hook")
[[ $target == "$overlays/*/*.dtbo" ]] || fail "the overlay hook targets the overlays: $target"
# pacman matches hook targets with fnmatch(3) and no flags: * crosses slashes.
for path in "$overlays/t8103/omarchy-ane.dtbo" "$overlays/t6001-j316c/omarchy-ane.dtbo"; do
  # shellcheck disable=SC2053 # the target is a pattern
  [[ $path == $target ]] || fail "the overlay hook fires on $path"
done
for path in "$overlays/" "$overlays/t8103/" usr/lib/omarchy-mac/boot/dtb-overlays.sh; do
  # shellcheck disable=SC2053
  [[ $path != $target ]] || fail "the overlay hook ignores $path"
done
pass "the package owns the empty overlay directory, and its hook fires on overlays only"

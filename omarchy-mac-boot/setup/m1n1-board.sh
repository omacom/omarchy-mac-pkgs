# An image carries every Mac's device tree. Stage 1 on T8132 can refuse a Stage 2 that large
# and the boot check wants this Mac's tree alone, so its first boot rebuilds both images.
# omarchy-mac-stage2-retry.service runs this again at each start until a rebuild finishes.
[[ -n ${OMARCHY_IMAGE_BOOT_REBUILD:-}${OMARCHY_MAC_STAGE2_RETRY:-} && ${OMARCHY_MAC_IMAGE_BUILD:-} != "1" ]] || return 0
omarchy-hw-apple-silicon || return 0
[[ -d ${OMARCHY_SYSTEMD_RUN:-/run/systemd/system} ]] || return 0
systemd-detect-virt --quiet --chroot 2>/dev/null && return 0
grep -Fxzqs 'apple,t8132' "${OMARCHY_DEVICE_TREE_COMPATIBLE:-/proc/device-tree/compatible}" || return 0

# One image is built beside the live ones, checked, and flushed before it replaces either.
# Stage 1 has no fallback, and FAT can keep a rename without the data behind it.
m1n1_board_rebuild() {
  local images=$1/m1n1 new=$1/m1n1/.stage2-rebuild name size staged live disabled="" target=""
  local config=${OMARCHY_MAC_UPDATE_M1N1_CONFIG:-/etc/default/update-m1n1}
  local advice="Remove the setting to rebuild stage 2 or create /etc/omarchy-mac-boot/owner-boot-chain to manage the boot chain yourself."
  # Disabling device-tree selection here can hide a TARGET the real updater would use.
  if [[ -e $config ]]; then
    { IFS= read -r -d '' disabled && IFS= read -r -d '' target; } < <(env -i PATH=/usr/bin:/bin bash --noprofile --norc -ec '
      . "$0" >/dev/null
      printf "%s\0%s\0" "${M1N1_UPDATE_DISABLED-}" "${TARGET-}"
    ' "$config" "$new") || {
      echo "m1n1-board: could not read $config" >&2
      return 1
    }
  fi
  if [[ -n $disabled ]]; then
    echo "m1n1-board: $config sets M1N1_UPDATE_DISABLED. $advice" >&2
    return 1
  fi
  if grep -Fqs AURORA_BOOTCHAIN "$(command -v update-m1n1)"; then
    # Aurora's replaces and tries both images itself.
    sudo update-m1n1 && sudo sync -f "$1"
    return
  fi
  # update-m1n1 takes TARGET over the staged path, and would write there unchecked.
  if [[ -n $target ]]; then
    echo "m1n1-board: $config sets TARGET. $advice" >&2
    return 1
  fi
  # A copy left by an interrupted rename can take the last free space on the ESP.
  sudo rm -f "$new" "$new.boot.bin" "$new.boot-ctxr.bin" "$new.backup" && sudo update-m1n1 "$new" || return 1
  size=$(sudo stat -c %s "$new") || {
    echo "m1n1-board: update-m1n1 wrote no image" >&2
    return 1
  }
  if (( size == 0 || size > 16 << 20 )); then
    echo "m1n1-board: the new image is $size bytes, outside the 16 MiB slot" >&2
    return 1
  fi
  for name in boot.bin boot-ctxr.bin; do
    live=$images/$name
    if [[ $name == "boot-ctxr.bin" ]] && sudo test ! -f "$live"; then continue; fi
    if sudo cmp -s "$new" "$live"; then
      sudo sync "$live" || return 1
      continue
    fi
    # Keep the build itself for boot-ctxr.bin so neither backup can crowd it out.
    staged=$new
    if [[ $name == "boot.bin" ]] && sudo test -f "$images/boot-ctxr.bin"; then
      staged=$new.$name
      sudo cp -f "$new" "$staged" || return 1
    fi
    # Keep the filesystem writeback check. FAT requests a device flush on fsync.
    sudo sync -f "$1" && sudo sync "$staged" || return 1
    if sudo test -f "$live"; then
      if sudo cp --preserve=timestamps -f "$live" "$new.backup"; then
        sudo sync "$new.backup" && sudo mv -f "$new.backup" "$live.old" || return 1
        sudo sync -f "$1" && sudo sync "$images" || return 1
      else
        echo "m1n1-board: could not keep $name.old" >&2
        sudo rm -f "$new.backup" || return 1
      fi
    fi
    sudo mv -f "$staged" "$live" || return 1
  done
  sudo sync -f "$1" && sudo sync "$images" || return 1
  sudo rm -f "$new" "$new.new" "$new.old" || true
}

# On /boot, which no snapshot holds, and on disk before either image changes.
m1n1_board_pending=${OMARCHY_MAC_STAGE2_PENDING:-/boot/.omarchy-mac-stage2-pending}
if sudo touch "$m1n1_board_pending" && sudo sync "$m1n1_board_pending" "${m1n1_board_pending%/*}"; then
  m1n1_board_saved=1
else
  m1n1_board_saved=0
  echo "m1n1-board: could not save $m1n1_board_pending; a failed rebuild may not be retried" >&2
fi
if m1n1_board_esp=$(sudo omarchy-mac-esp) && m1n1_board_rebuild "$m1n1_board_esp"; then
  echo "m1n1-board: rebuilt m1n1 stage 2 for this Mac"
  sudo rm -f "$m1n1_board_pending" || echo "m1n1-board: could not remove $m1n1_board_pending; the next start rebuilds again" >&2
elif (( m1n1_board_saved )) && sudo test -e "$m1n1_board_pending"; then
  echo "m1n1-board: could not rebuild m1n1 stage 2 for this Mac. The next start tries again" >&2
else
  echo "m1n1-board: could not rebuild m1n1 stage 2 for this Mac. Fix the error and make sure the system ESP is mounted, then run sudo update-m1n1 and sudo /usr/share/libalpm/scripts/omarchy-mac-boot-ctxr" >&2
fi

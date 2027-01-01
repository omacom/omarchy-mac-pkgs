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
  local images=$1/m1n1 new=$1/m1n1/.stage2-rebuild name size disabled="" target=""
  local config=${OMARCHY_MAC_UPDATE_M1N1_CONFIG:-/etc/default/update-m1n1}
  # Read as omarchy-mac-boot-ctxr does: what update-m1n1 takes from its configuration.
  { IFS= read -r -d '' disabled; IFS= read -r -d '' target; } < <(env -i PATH=/usr/bin:/bin OMARCHY_DTB_OVERLAYS=0 OMARCHY_DTB_MACHINE=0 bash --noprofile --norc -c '
    . "$1" >/dev/null 2>&1
    printf "%s\0%s\0" "${M1N1_UPDATE_DISABLED-}" "${TARGET-}"
  ' _ "$config") || true
  if [[ -n $disabled ]]; then
    echo "m1n1-board: $config sets M1N1_UPDATE_DISABLED; remove it to have this Mac's stage 2 rebuilt" >&2
    return 1
  fi
  if grep -Fqs AURORA_BOOTCHAIN "$(command -v update-m1n1)"; then
    # Aurora's replaces and tries both images itself.
    sudo update-m1n1 && sudo sync -f "$1"
    return
  fi
  # update-m1n1 takes TARGET over the staged path, and would write there unchecked.
  if [[ -n $target ]]; then
    echo "m1n1-board: $config sets TARGET; remove it to have this Mac's stage 2 rebuilt" >&2
    return 1
  fi
  # A copy left by an interrupted rename can take the last free space on the ESP.
  sudo rm -f "$new" "$new.boot.bin" "$new.boot-ctxr.bin" && sudo update-m1n1 "$new" || return 1
  size=$(sudo stat -c %s "$new") || {
    echo "m1n1-board: update-m1n1 wrote no image" >&2
    return 1
  }
  if (( size == 0 || size > 16 << 20 )); then
    echo "m1n1-board: the new image is $size bytes, outside the 16 MiB slot" >&2
    return 1
  fi
  for name in boot.bin boot-ctxr.bin; do
    if sudo test ! -f "$images/$name"; then
      [[ $name == "boot.bin" ]] || continue
    # A retry finds the new image in place and must not put it over the one that last booted.
    elif ! sudo cmp -s "$new" "$images/$name"; then
      sudo cp --preserve=timestamps -f "$images/$name" "$images/$name.old" || echo "m1n1-board: could not keep $name.old" >&2
    fi
    sudo cp -f "$new" "$new.$name" && sudo sync -f "$1" && sudo mv -f "$new.$name" "$images/$name" || return 1
  done
  sudo sync -f "$1" || return 1
  sudo rm -f "$new" "$new.new" "$new.old" || true
}

# On /boot, which no snapshot holds, and on disk before either image changes.
m1n1_board_pending=${OMARCHY_MAC_STAGE2_PENDING:-/boot/.omarchy-mac-stage2-pending}
if ! sudo touch "$m1n1_board_pending" || ! sudo sync "$m1n1_board_pending" "${m1n1_board_pending%/*}"; then
  echo "m1n1-board: could not save $m1n1_board_pending; a failed rebuild may not be retried" >&2
fi
if m1n1_board_esp=$(sudo omarchy-mac-esp) && m1n1_board_rebuild "$m1n1_board_esp"; then
  echo "m1n1-board: rebuilt m1n1 stage 2 for this Mac"
  sudo rm -f "$m1n1_board_pending" || echo "m1n1-board: could not remove $m1n1_board_pending; the next start rebuilds again" >&2
else
  echo "m1n1-board: could not rebuild m1n1 stage 2 for this Mac. The next start tries again" >&2
fi

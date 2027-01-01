# An image carries every Mac's device tree. Stage 1 on T8132 can refuse a Stage 2 that large
# and the boot check wants this Mac's tree alone, so its first boot rebuilds both images.
[[ -n ${OMARCHY_IMAGE_BOOT_REBUILD:-} && ${OMARCHY_MAC_IMAGE_BUILD:-} != "1" ]] || return 0
omarchy-hw-apple-silicon || return 0
[[ -d ${OMARCHY_SYSTEMD_RUN:-/run/systemd/system} ]] || return 0
systemd-detect-virt --quiet --chroot 2>/dev/null && return 0
grep -Fxzqs 'apple,t8132' "${OMARCHY_DEVICE_TREE_COMPATIBLE:-/proc/device-tree/compatible}" || return 0

# Either command can fail after an image has changed. Flush those writes before the UKI rebuild.
m1n1_board_failed=0
if ! sudo update-m1n1 || ! sudo "${OMARCHY_MAC_BOOT_CTXR:-/usr/share/libalpm/scripts/omarchy-mac-boot-ctxr}"; then
  m1n1_board_failed=1
fi
if sync && (( ! m1n1_board_failed )); then
  echo "m1n1-board: ran update-m1n1 and the boot-ctxr.bin rebuild"
else
  echo "m1n1-board: could not rebuild and sync m1n1 stage 2 for this Mac. Run sudo update-m1n1, sudo /usr/share/libalpm/scripts/omarchy-mac-boot-ctxr and sync" >&2
fi

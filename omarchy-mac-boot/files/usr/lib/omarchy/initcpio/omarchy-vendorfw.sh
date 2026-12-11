#!/usr/bin/sh
set -eu
extract=${OMARCHY_VENDORFW_EXTRACT:-/run/omarchy-vendorfw-extract}
record=${OMARCHY_VENDORFW_STAGED:-/run/omarchy-vendorfw-initrd.staged}
dst=${OMARCHY_VENDORFW_SYSROOT_DEST:-/sysroot/lib/firmware/vendor}
proc_mounts=${OMARCHY_VENDORFW_PROC_MOUNTS:-/proc/mounts}
vendorfw_dir=${OMARCHY_VENDORFW_DIR:-/vendorfw}

# Reuse the firmware already staged before cryptsetup instead of remounting
# the ESP, re-extracting firmware.cpio, and leaking /run/omarchy-vendorfw-extract.
if [ -e "$record" ]; then
    if [ -d "$extract" ] && grep -Fq " $extract " "$proc_mounts" 2>/dev/null &&
        grep -Fq " $vendorfw_dir " "$proc_mounts" 2>/dev/null; then
        mkdir -p "$dst"
        mount --bind "$extract" "$dst"
        # The firmware is now in the new root. A driver still loading through
        # /lib/firmware/vendor keeps these busy; detach them lazily rather than
        # failing the unit (the mounts go with the initramfs at switch-root).
        umount "$vendorfw_dir" || umount -l "$vendorfw_dir"
        umount "$extract" || umount -l "$extract"
        rmdir "$extract" 2>/dev/null || true
        exit 0
    fi
    if [ -d "$vendorfw_dir" ]; then
        mkdir -p "$dst"
        mount -t tmpfs -o mode=0755 vendorfw "$dst"
        cp -a "$vendorfw_dir"/. "$dst"/
        if [ -d "$extract" ]; then
            if grep -Fq " $extract " "$proc_mounts" 2>/dev/null; then
                umount "$extract"
            fi
            rm -rf "$extract"
        fi
        exit 0
    fi
fi

dt=${OMARCHY_VENDORFW_DEVICE_TREE_ESP:-/proc/device-tree/chosen/asahi,efi-system-partition}
[ -e "$dt" ] || exit 0
esp=$(tr -d '\0' <"$dt")
[ -n "$esp" ] || exit 0

mnt=${OMARCHY_VENDORFW_ESP_MOUNT:-/run/omarchy-vendorfw-esp}
extract_root=${OMARCHY_VENDORFW_EXTRACT_ROOT:-/}
esp_mnt=
mounted_esp=0

cleanup_esp() {
    if [ "$mounted_esp" -eq 1 ]; then
        umount "$esp_mnt" || umount -l "$esp_mnt" || true
        rmdir "$esp_mnt" 2>/dev/null || true
        mounted_esp=0
    fi
}
trap cleanup_esp EXIT

if command -v findmnt >/dev/null 2>&1; then
    IFS= read -r esp_mnt <<EOF
$(findmnt -fnluo TARGET -S "PARTUUID=$esp" 2>/dev/null || true)
EOF
fi

if [ -z "$esp_mnt" ] || [ ! -d "$esp_mnt" ]; then
    esp_mnt=$mnt
    mkdir -p "$esp_mnt"
    if ! mount -o ro "PARTUUID=$esp" "$esp_mnt"; then
        printf 'omarchy-vendorfw: failed to mount ESP (PARTUUID=%s); continuing without vendor firmware\n' "$esp" >&2
        rmdir "$esp_mnt" 2>/dev/null || true
        exit 0
    fi
    mounted_esp=1
fi

if [ -f "$esp_mnt/vendorfw/firmware.cpio" ]; then
    (cd "$extract_root" && cpio -i <"$esp_mnt/vendorfw/firmware.cpio")
fi
cleanup_esp
[ -d "$vendorfw_dir" ] || exit 0
mkdir -p "$dst"
mount -t tmpfs -o mode=0755 vendorfw "$dst"
cp -a "$vendorfw_dir"/. "$dst"/

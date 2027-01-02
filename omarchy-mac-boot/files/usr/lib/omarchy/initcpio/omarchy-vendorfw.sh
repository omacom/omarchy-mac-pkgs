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

find_esp() {
    # Only a visible mount of the whole partition can supply the archive.
    IFS= read -r esp_mnt <<EOF
$(findmnt -nluo TARGET -S "PARTUUID=$esp" --uniq --filter 'FSROOT == "/"' 2>/dev/null || true)
EOF
    [ -d "$esp_mnt" ]
}

if ! find_esp; then
    esp_mnt=${OMARCHY_VENDORFW_ESP_MOUNT:-/run/omarchy-vendorfw-esp}
    mkdir -p "$esp_mnt"
    if mount -o ro "PARTUUID=$esp" "$esp_mnt"; then
        trap 'umount "$esp_mnt" || umount -l "$esp_mnt" || true
              rmdir "$esp_mnt" 2>/dev/null || true' EXIT
    else
        rmdir "$esp_mnt" 2>/dev/null || true
        # Another unit may have mounted the ESP since our first lookup.
        if ! find_esp; then
            printf 'omarchy-vendorfw: failed to mount ESP (PARTUUID=%s); continuing without vendor firmware\n' "$esp" >&2
            exit 0
        fi
    fi
fi

if [ -f "$esp_mnt/vendorfw/firmware.cpio" ]; then
    (cd "${OMARCHY_VENDORFW_EXTRACT_ROOT:-/}" && cpio -i <"$esp_mnt/vendorfw/firmware.cpio")
fi
[ -d "$vendorfw_dir" ] || exit 0
mkdir -p "$dst"
mount -t tmpfs -o mode=0755 vendorfw "$dst"
cp -a "$vendorfw_dir"/. "$dst"/

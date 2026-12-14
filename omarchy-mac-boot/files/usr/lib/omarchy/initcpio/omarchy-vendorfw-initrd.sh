#!/usr/bin/sh
# Unpack ESP vendorfw/firmware.cpio before cryptsetup so MTP firmware is
# on /lib/firmware/vendor for the sd-encrypt passphrase prompt.
# Does not overlay sysroot; omarchy-vendorfw.service still copies onto
# the unlocked root after sysroot.mount.
#
# Missing ESP or firmware.cpio is loud and recorded, but this helper
# still exits 0: a blocked passphrase prompt is worse than a trackpad
# without firmware (the keyboard needs none). The late unit and a boot
# check can read /run/omarchy-vendorfw-initrd.status.
set -eu

image_esp_uuid=4F4D-5801
mnt=/run/omarchy-vendorfw-esp
extract=/run/omarchy-vendorfw-extract
record=/run/omarchy-vendorfw-initrd.staged
status=/run/omarchy-vendorfw-initrd.status

if [ -e "$record" ]; then
    exit 0
fi

# One journal line; the unit has no console, and the status record is what
# the late unit and the boot check read.
log_missing() {
    printf 'omarchy-vendorfw-initrd: %s; continuing so the passphrase prompt is not blocked\n' "$1" >&2
    printf 'missing\n' >"$status"
    exit 0
}

esp=
dt=${OMARCHY_VENDORFW_DEVICE_TREE_ESP:-/proc/device-tree/chosen/asahi,efi-system-partition}
if [ -e "$dt" ]; then
    esp=$(tr -d '\0' <"$dt")
fi

dev=
i=0
# About fourteen seconds, the unit's JobTimeoutSec, for the NVMe to come up.
# The device tree's ESP is the only one when it names one: this boot used it,
# the late omarchy-vendorfw.sh mounts it, and beside another Omarchy the image
# ESP serial may be the other install's ESP. Only a Mac whose device tree
# names no ESP falls back to the image ESP serial.
while [ "$i" -lt 140 ]; do
    if [ -n "$esp" ]; then
        if [ -e "/dev/disk/by-partuuid/$esp" ]; then
            dev="/dev/disk/by-partuuid/$esp"
            break
        fi
        if command -v blkid >/dev/null 2>&1; then
            found=$(blkid -l -t "PARTUUID=$esp" -o device 2>/dev/null || true)
            if [ -n "$found" ]; then
                dev=$found
                break
            fi
        fi
    else
        if [ -e "/dev/disk/by-uuid/$image_esp_uuid" ]; then
            dev="/dev/disk/by-uuid/$image_esp_uuid"
            break
        fi
        if command -v blkid >/dev/null 2>&1; then
            found=$(blkid -U "$image_esp_uuid" 2>/dev/null || true)
            if [ -n "$found" ]; then
                dev=$found
                break
            fi
        fi
    fi
    sleep 0.1
    i=$((i + 1))
done
if [ -z "$dev" ]; then
    if [ -n "$esp" ]; then
        log_missing "the device tree's ESP (PARTUUID $esp) is not available; vendor firmware was not staged"
    fi
    log_missing "the device tree names no ESP and the image ESP $image_esp_uuid is not available; vendor firmware was not staged"
fi

mkdir -p "$mnt"
mount -o ro "$dev" "$mnt"
if [ ! -f "$mnt/vendorfw/firmware.cpio" ]; then
    umount "$mnt"
    log_missing "ESP $dev has no vendorfw/firmware.cpio; vendor firmware was not staged"
fi

mkdir -p "$extract"
mount -t tmpfs -o mode=0755 omarchy-vendorfw-extract "$extract"
(cd "$extract" && cpio -i <"$mnt/vendorfw/firmware.cpio")
umount "$mnt"
rmdir "$mnt" 2>/dev/null || true

# Hoist vendorfw/ contents to the root of the tmpfs in place (O(1), preserving
# hardlinks) so the late unit can bind-mount $extract directly onto sysroot.
if [ -d "$extract/vendorfw" ]; then
    for _entry in "$extract/vendorfw"/* "$extract/vendorfw"/.[!.]* "$extract/vendorfw"/..?*; do
        [ -e "$_entry" ] || [ -L "$_entry" ] || continue
        mv "$_entry" "$extract/"
    done
    rmdir "$extract/vendorfw" 2>/dev/null || true
fi

dir_is_empty() {
    for _entry in "$1"/* "$1"/.[!.]* "$1"/..?*; do
        if [ -e "$_entry" ] || [ -L "$_entry" ]; then
            return 1
        fi
    done
    return 0
}

vendor=/lib/firmware/vendor
if [ -L "$vendor" ]; then
    dest=/vendorfw
    mkdir -p "$dest"
elif [ -d "$vendor" ]; then
    dest=$vendor
else
    mkdir -p /lib/firmware
    dest=/vendorfw
    mkdir -p "$dest"
    ln -s /vendorfw "$vendor"
fi
# Bind-mount the already-extracted tmpfs when $dest is empty (zero copy, keeps
# hardlinks and avoids duplicating ~56 MB in initramfs rootfs); fall back to
# cp -a when $dest already holds files so existing firmware is never hidden.
if grep -Fq " $extract " /proc/mounts 2>/dev/null && dir_is_empty "$dest"; then
    mount --bind "$extract" "$dest"
else
    cp -a "$extract"/. "$dest"/
    if grep -Fq " $extract " /proc/mounts 2>/dev/null; then
        umount "$extract"
        rmdir "$extract" 2>/dev/null || true
    fi
fi

{
    printf 'dev=%s\n' "$dev"
    printf 'dest=%s\n' "$dest"
    printf 'extract=%s\n' "$extract"
} >"$record"

if command -v udevadm >/dev/null 2>&1; then
    # Replay the keyboard and trackpad side and wait for those events only.
    # A global "udevadm settle" also waits for events this helper never
    # queued, such as a display driver still probing (its firmware startup
    # takes 6.6 s on an M4 MacBook Pro), and the passphrase prompt waits for
    # this unit. Bounded like the settle it replaces.
    bound=
    if command -v timeout >/dev/null 2>&1; then
        bound="timeout 10"
    fi
    $bound udevadm trigger --settle --action=add --subsystem-match=hid --subsystem-match=input --subsystem-match=spi || true
    # Platform devices are replayed afterwards and not waited for: udevd
    # holds an event while one for the same device, a parent or a child is
    # still running, so this replay can sit behind such a probe.
    udevadm trigger --action=add --subsystem-match=platform || true
fi

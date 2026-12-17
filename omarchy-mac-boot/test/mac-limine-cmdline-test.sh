#!/bin/bash

set -euo pipefail

source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/base-test.sh"

cmdline="$ROOT/bin/omarchy-mac-limine-cmdline"
test_tmp=$(mktemp -d)
trap 'rm -rf "$test_tmp"' EXIT

grub="$test_tmp/grub"
limine="$test_tmp/limine"
fstab="$test_tmp/fstab"
root_uuid=4f4d5801-524f-4f54-8000-000000000001
luks=1111aaaa-2222-bbbb-3333-cccc4444dddd

cat >"$grub" <<CONF
GRUB_CMDLINE_LINUX="rd.luks.name=$luks=root rd.luks.key=$luks=/omarchy/luks-key:UUID=boot rootflags=x-systemd.device-timeout=0"
GRUB_CMDLINE_LINUX_DEFAULT="zswap.enabled=0 rootfstype=btrfs rootflags=x-systemd.device-timeout=0 quiet splash root=/dev/wrong rw"
CONF
printf 'UUID=%s / btrfs subvol=@,x-systemd.growfs 0 0\nUUID=boot /boot ext4 defaults 0 2\n' "$root_uuid" >"$fstab"
cat >"$limine" <<'CONF'
ESP_PATH="/boot/efi"
TARGET_OS_NAME="Omarchy"
KERNEL_CMDLINE[default]=""
BOOT_ORDER="linux-aurora, *, Snapshots"
CONF

identity_log="$test_tmp/identity.log"
identity_status=0
identity="$test_tmp/omarchy-mac-identity"
cat >"$identity" <<SH
#!/bin/bash
printf '%s\n' "\$*" >>"$identity_log"
if [[ \$1 == root-uuid ]]; then
  [[ ! -e $test_tmp/identity.root-status ]] || exit "\$(cat "$test_tmp/identity.root-status")"
  [[ ! -e $test_tmp/identity.root ]] || cat "$test_tmp/identity.root"
  exit 0
fi
exit "\$(cat "$test_tmp/identity.status")"
SH
chmod +x "$identity"

run() {
  printf '%s\n' "$identity_status" >"$test_tmp/identity.status"
  OMARCHY_GRUB_DEFAULT="$grub" OMARCHY_LIMINE_DEFAULT="$limine" OMARCHY_FSTAB="$fstab" \
    OMARCHY_CRYPTTAB_INITRAMFS="${crypttab_initramfs:-$test_tmp/crypttab.initramfs}" \
    OMARCHY_CRYPTTAB="${crypttab_file:-$test_tmp/crypttab}" OMARCHY_MAC_IDENTITY="$identity" bash "$cmdline"
}

run || fail "omarchy-mac-limine-cmdline succeeds"
want="KERNEL_CMDLINE[default]+=\"root=UUID=$root_uuid rw rootflags=subvol=@,x-systemd.device-timeout=0 rd.luks.name=$luks=root rd.luks.key=$luks=/omarchy/luks-key:UUID=boot zswap.enabled=0 rootfstype=btrfs quiet splash rd.luks.options=$luks=tries=0\""
grep -Fxq "$want" "$limine" ||
  fail "the command line is root=UUID from fstab, rw, one merged rootflags with subvol=@, then GRUB's words without repeats and tries=0" "$(cat "$limine")"
(( $(grep -c '^KERNEL_CMDLINE\[default\]' "$limine") == 1 )) || fail "exactly one KERNEL_CMDLINE[default] line"
grep -Fxq 'TARGET_OS_NAME="Omarchy"' "$limine" && grep -Fxq 'BOOT_ORDER="linux-aurora, *, Snapshots"' "$limine" ||
  fail "the other Limine keys are kept in place"
! grep -q 'root=/dev/wrong' "$limine" || fail "a root= in GRUB's variables is dropped in favour of the filesystem UUID"
pass "the Limine command line is derived from GRUB's defaults"

grep -Fxq 'check /boot/efi /boot' "$identity_log" || fail "the ESP_PATH and /boot are checked as this install's" "$(cat "$identity_log")"
cp "$limine" "$test_tmp/before"
sed -i.bak 's/zswap.enabled=0/zswap.enabled=1/' "$grub"
identity_status=1
status=0
run 2>"$test_tmp/err" || status=$?
(( status == 100 )) || fail "another install's ESP aborts the rebuild with 100" "status $status"
cmp -s "$limine" "$test_tmp/before" || fail "another install's ESP leaves Limine's command line alone"
grep -q 'not this install' "$test_tmp/err" || fail "the refusal says why" "$(cat "$test_tmp/err")"
identity_status=0
sed -i.bak 's/zswap.enabled=1/zswap.enabled=0/' "$grub"
pass "the UKI is never rebuilt onto another install's ESP"

# The ESP's record names this install's root: it wins over an fstab that still
# names the shared root (a factory root or the first-boot conversion's chroot).
own_root=bbbbbbbb-cccc-4ddd-8eee-ffffffffffff
echo "$own_root" >"$test_tmp/identity.root"
cp "$limine" "$test_tmp/before"
run || fail "a recorded root succeeds"
grep -Fq "KERNEL_CMDLINE[default]+=\"root=UUID=$own_root rw " "$limine" && ! grep -Fq "$root_uuid" "$limine" ||
  fail "the record's root is the command line's root=UUID=, never the shared one fstab names" "$(cat "$limine")"
grep -Fxq 'root-uuid /boot/efi' "$identity_log" || fail "the root UUID is asked of ESP_PATH's record" "$(cat "$identity_log")"
[[ $(grep -n . "$identity_log" | grep -E 'check|root-uuid' | tail -n 2 | cut -d: -f2 | cut -d' ' -f1 | tr '\n' ' ') == "check root-uuid " ]] ||
  fail "the ESP is checked as this install's before its record is read" "$(cat "$identity_log")"
echo 1 >"$test_tmp/identity.root-status"
status=0
run 2>"$test_tmp/err" || status=$?
(( status == 100 )) || fail "an unusable record aborts the rebuild with 100" "status $status"
grep -q 'unusable identity record' "$test_tmp/err" || fail "the refusal says why" "$(cat "$test_tmp/err")"
rm -f "$test_tmp/identity.root" "$test_tmp/identity.root-status"
cp "$test_tmp/before" "$limine"
pass "the ESP's identity record names the root the UKI boots"

cp "$limine" "$test_tmp/before"
run || fail "second run succeeds"
cmp -s "$limine" "$test_tmp/before" || fail "a second run changes nothing"
pass "deriving the command line is idempotent"

# The rd.luks.key= drop of the owner's re-key reaches Limine on the next run.
sed -i.bak "s| rd.luks.key=[^ \"]*||" "$grub"
run || fail "run after re-key succeeds"
! grep -q 'rd.luks.key=' "$limine" || fail "rd.luks.key= leaves the Limine command line once GRUB's defaults drop it"
grep -q "rd.luks.name=$luks=root" "$limine" || fail "rd.luks.name= stays"
pass "GRUB's defaults stay the source of truth after the re-key"

# No UUID in fstab: the mounted root's.
printf '/dev/mapper/root / btrfs subvol=@ 0 0\n' >"$fstab"
stub_bin="$test_tmp/bin"
mkdir -p "$stub_bin"
cat >"$stub_bin/findmnt" <<'SH'
#!/bin/bash
[[ "$*" == "-no UUID /" ]] && echo mounted-root-uuid
SH
chmod +x "$stub_bin/findmnt"
PATH="$stub_bin:$PATH" run || fail "run with a device root row succeeds"
grep -q 'root=UUID=mounted-root-uuid ' "$limine" || fail "without a UUID in fstab the mounted root's UUID is used" "$(cat "$limine")"
pass "the mounted root is the fallback for the UUID"

# A snapshot boot: no fstab row, an overlay root, the UUID from the cmdline.
# The next UKI mounts @, not the snapshot the Mac booted.
printf '# omarchy-mac-snapshot-overlay: UUID=x / btrfs subvol=@ 0 0\n' >"$fstab"
printf 'root=UUID=booted-root rw rootflags=subvol=/@/.snapshots/8/snapshot quiet\n' >"$test_tmp/cmdline"
snapshot_boot() {
  OMARCHY_CMDLINE="$test_tmp/cmdline" PATH="$stub_bin:$PATH" run || fail "run in a snapshot boot $1 succeeds"
  grep -q 'root=UUID=booted-root ' "$limine" || fail "a snapshot boot $1 takes the UUID from the kernel command line" "$(cat "$limine")"
  grep -Fq ' rootflags=subvol=@,x-systemd.device-timeout=0 ' "$limine" || fail "a snapshot boot $1 writes subvol=@" "$(cat "$limine")"
}
cat >"$stub_bin/findmnt" <<'SH'
#!/bin/bash
[[ $* == "-no FSTYPE,OPTIONS /" ]] && echo "overlay rw,lowerdir=/sysroot"
SH
snapshot_boot "on an overlay root"
printf '#!/bin/bash\nexit 1\n' >"$stub_bin/findmnt"
snapshot_boot "without findmnt"
pass "the booted root is the last fallback for the UUID, and a snapshot boot's next UKI mounts @"

# No UUID anywhere: the file keeps its line and the run fails.
cp "$limine" "$test_tmp/before"
OMARCHY_CMDLINE=/dev/null PATH="$stub_bin:$PATH" run 2>/dev/null && fail "an unknown root UUID fails the derivation"
cmp -s "$limine" "$test_tmp/before" || fail "an unknown root UUID changes nothing"
pass "no UUID, no change, a failure"

# Nothing to derive from: the file is left alone.
cp "$limine" "$test_tmp/before"
OMARCHY_GRUB_DEFAULT="$test_tmp/missing" OMARCHY_LIMINE_DEFAULT="$limine" OMARCHY_FSTAB="$fstab" bash "$cmdline" ||
  fail "a missing GRUB default file is not an error"
cmp -s "$limine" "$test_tmp/before" || fail "a missing GRUB default file changes nothing"
pass "no GRUB defaults, no change"

# The root filesystem decides the subvolume: ext4 takes no subvol= (the kernel
# refuses it and the boot stops in the emergency shell), btrfs its own.
printf '#!/bin/bash\nexit 1\n' >"$stub_bin/findmnt"
printf 'GRUB_CMDLINE_LINUX_DEFAULT="quiet splash"\n' >"$grub"
printf 'UUID=%s / ext4 rw,relatime 0 1\n' "$root_uuid" >"$fstab"
PATH="$stub_bin:$PATH" run || fail "run on an ext4 root succeeds"
grep -Fxq "KERNEL_CMDLINE[default]+=\"root=UUID=$root_uuid rw quiet splash\"" "$limine" ||
  fail "an ext4 root gets no rootflags" "$(cat "$limine")"
printf 'GRUB_CMDLINE_LINUX_DEFAULT="rootflags=x-systemd.device-timeout=0 quiet"\n' >"$grub"
PATH="$stub_bin:$PATH" run || fail "run on an ext4 root with GRUB rootflags succeeds"
grep -Fxq "KERNEL_CMDLINE[default]+=\"root=UUID=$root_uuid rw rootflags=x-systemd.device-timeout=0 quiet\"" "$limine" ||
  fail "an ext4 root keeps GRUB's rootflags without subvol=" "$(cat "$limine")"
printf 'UUID=%s / btrfs rw,noatime,subvol=/@root 0 0\n' "$root_uuid" >"$fstab"
PATH="$stub_bin:$PATH" run || fail "run on a btrfs root with its own subvolume succeeds"
grep -Fxq "KERNEL_CMDLINE[default]+=\"root=UUID=$root_uuid rw rootflags=subvol=@root,x-systemd.device-timeout=0 quiet\"" "$limine" ||
  fail "a btrfs root boots the subvolume fstab mounts" "$(cat "$limine")"
printf 'UUID=%s / btrfs rw,noatime 0 0\n' "$root_uuid" >"$fstab"
PATH="$stub_bin:$PATH" run || fail "run on a btrfs root with no subvolume succeeds"
grep -Fxq "KERNEL_CMDLINE[default]+=\"root=UUID=$root_uuid rw rootflags=x-systemd.device-timeout=0 quiet\"" "$limine" ||
  fail "a btrfs root mounted without a subvolume boots its default one" "$(cat "$limine")"
# No fstab row: the mounted root.
printf '# nothing\n' >"$fstab"
cat >"$stub_bin/findmnt" <<'SH'
#!/bin/bash
case "$*" in
  "-no UUID /") echo mounted-root-uuid ;;
  "-no FSTYPE,OPTIONS /") echo "ext4 rw,relatime" ;;
  *) exit 1 ;;
esac
SH
PATH="$stub_bin:$PATH" run || fail "run on a mounted ext4 root succeeds"
grep -Fxq 'KERNEL_CMDLINE[default]+="root=UUID=mounted-root-uuid rw rootflags=x-systemd.device-timeout=0 quiet"' "$limine" ||
  fail "without an fstab row the mounted root's filesystem decides" "$(cat "$limine")"
pass "rootflags carry the subvolume only a btrfs root mounts"

# A btrfs root fstab selects by subvolid= keeps that selector; subvol=/ is the
# top level.
printf 'UUID=%s / btrfs rw,subvolid=256 0 0\n' "$root_uuid" >"$fstab"
PATH="$stub_bin:$PATH" run || fail "run on a btrfs root selected by subvolid succeeds"
grep -Fq 'rootflags=subvolid=256,x-systemd.device-timeout=0 ' "$limine" || fail "subvolid= is kept" "$(cat "$limine")"
printf 'UUID=%s / btrfs rw,subvol=/ 0 0\n' "$root_uuid" >"$fstab"
PATH="$stub_bin:$PATH" run || fail "run on a btrfs top-level root succeeds"
grep -Fq 'rootflags=subvol=/,x-systemd.device-timeout=0 ' "$limine" || fail "subvol=/ stays the top level" "$(cat "$limine")"
pass "subvolid= and the top-level subvolume are kept"

# A command line that cannot be written stops limine-entry-tool's rebuild: its
# hook runner aborts only on 100 and above.
cp "$limine" "$test_tmp/before"
printf 'GRUB_CMDLINE_LINUX_DEFAULT="quiet splash changed"\n' >"$grub"
printf '#!/bin/bash\nexit 1\n' >"$stub_bin/install"
chmod +x "$stub_bin/install"
status=0
PATH="$stub_bin:$PATH" run 2>/dev/null || status=$?
(( status >= 100 )) || fail "a failed write aborts the rebuild (status $status)"
cmp -s "$limine" "$test_tmp/before" || fail "a failed write leaves the defaults unchanged"
rm "$stub_bin/install"
printf '#!/bin/bash\nexit 1\n' >"$stub_bin/mktemp"
chmod +x "$stub_bin/mktemp"
status=0
PATH="$stub_bin:$PATH" run 2>/dev/null || status=$?
(( status >= 100 )) || fail "a failed staging file aborts the rebuild (status $status)"
rm "$stub_bin/mktemp"
pass "write failures abort the UKI rebuild"

# Encrypted roots get tries=0 unless tries= is already set, preserving owner options.
other=2222bbbb-3333-cccc-4444-dddd5555eeee
printf 'UUID=%s / btrfs rw,subvol=@ 0 0\n' "$root_uuid" >"$fstab"

printf 'GRUB_CMDLINE_LINUX="rd.luks.name=%s=root rd.luks.options=%s=discard"\nGRUB_CMDLINE_LINUX_DEFAULT="quiet splash"\n' "$luks" "$luks" >"$grub"
run || fail "merging tries=0 into UUID-scoped options succeeds"
grep -Fq "rd.luks.options=$luks=discard,tries=0" "$limine" ||
  fail "UUID-scoped options keep discard and gain tries=0" "$(cat "$limine")"

printf 'GRUB_CMDLINE_LINUX="rd.luks.name=%s=root rd.luks.options=discard"\nGRUB_CMDLINE_LINUX_DEFAULT="quiet splash"\n' "$luks" >"$grub"
run || fail "merging tries=0 alongside global options succeeds"
grep -Fq ' rd.luks.options=discard ' "$limine" &&
  grep -Fq "rd.luks.options=$luks=discard,tries=0" "$limine" ||
  fail "global options stay intact while root gets discard,tries=0" "$(cat "$limine")"

printf 'GRUB_CMDLINE_LINUX="rd.luks.name=%s=root rd.luks.options=%s=discard"\nGRUB_CMDLINE_LINUX_DEFAULT="quiet splash"\n' "$luks" "$other" >"$grub"
run || fail "other-UUID options stay isolated"
grep -Fq "rd.luks.options=$other=discard" "$limine" &&
  grep -Fq "rd.luks.options=$luks=tries=0" "$limine" ||
  fail "another volume's options stay untouched while root gets tries=0" "$(cat "$limine")"

printf 'GRUB_CMDLINE_LINUX="rd.luks.name=%s=root rd.luks.options=%s=tries=5"\nGRUB_CMDLINE_LINUX_DEFAULT="quiet splash"\n' "$luks" "1111AAAA2222BBBB3333CCCC4444DDDD" >"$grub"
run || fail "non-exact UUID spelling does not suppress root tries=0"
grep -Fq "rd.luks.options=$luks=tries=0" "$limine" ||
  fail "exact UUID lookup ignores differently formatted UUIDs so root still gets tries=0" "$(cat "$limine")"

printf 'GRUB_CMDLINE_LINUX="rd.luks.name=%s=root rd.luks.options=abc=discard"\nGRUB_CMDLINE_LINUX_DEFAULT="quiet splash"\n' "$luks" >"$grub"
run || fail "short hex prefix is not treated as a global option"
grep -Fq "rd.luks.options=$luks=tries=0" "$limine" &&
  ! grep -Fq "rd.luks.options=$luks=abc=discard" "$limine" ||
  fail "hex/hyphen prefixes are per-device and never merged as global options" "$(cat "$limine")"

for explicit in "rd.luks.options=$luks=tries=5" "rd.luks.options=$luks=tries=+5" "rd.luks.options=$luks=tries=0x5" "rd.luks.options=$luks=tries=010" "rd.luks.options=$luks=tries=0b101" "rd.luks.options=$luks=tries=0b+101" "rd.luks.options=$luks=tries=0o5" "rd.luks.options=$luks=tries=0o+5" "rd.luks.options=$luks=tries=-0" "rd.luks.options=tries=3" "luks.options=discard,tries=4"; do
  printf 'GRUB_CMDLINE_LINUX="rd.luks.name=%s=root %s"\nGRUB_CMDLINE_LINUX_DEFAULT="quiet splash"\n' "$luks" "$explicit" >"$grub"
  run || fail "explicit $explicit succeeds"
  grep -Fq "$explicit" "$limine" && ! grep -Eq '(^|[,=])tries=0([, "]|$)' "$limine" ||
    fail "an explicit owner tries= ($explicit) is preserved" "$(cat "$limine")"
done

for invalid in "rd.luks.options=$luks=tries=08" "rd.luks.options=$luks=tries=4294967296" "rd.luks.options=$luks=tries=+0b1"; do
  printf 'GRUB_CMDLINE_LINUX="rd.luks.name=%s=root %s"\nGRUB_CMDLINE_LINUX_DEFAULT="quiet splash"\n' "$luks" "$invalid" >"$grub"
  run || fail "invalid $invalid succeeds"
  grep -Fq "$invalid,tries=0" "$limine" ||
    fail "invalid systemd tries= ($invalid) still receives tries=0" "$(cat "$limine")"
done

printf 'GRUB_CMDLINE_LINUX="rd.luks.name=%s=root rd.luks.options=%s=tries=5"\nGRUB_CMDLINE_LINUX_DEFAULT="rd.luks.options=%s=discard rd.luks.options=%s=tries=5"\n' "$luks" "$luks" "$luks" "$luks" >"$grub"
run || fail "repeated option tokens keep last-wins order"
! grep -Fq 'tries=0' "$limine" &&
  grep -Fq "rd.luks.options=$luks=discard rd.luks.options=$luks=tries=5" "$limine" ||
  fail "duplicate rd.luks.options keeps last-wins order matching GRUB/systemd" "$(cat "$limine")"

printf 'GRUB_CMDLINE_LINUX="rd.luks.name=%s=root rd.luks.options=%s=tries=5 rd.luks.options=%s="\nGRUB_CMDLINE_LINUX_DEFAULT="quiet splash"\n' "$luks" "$luks" "$luks" >"$grub"
run || fail "trailing empty <uuid>= does not displace scoped tries=5"
! grep -Fq 'tries=0' "$limine" ||
  fail "empty <uuid>= is global in systemd and must not displace scoped tries=5" "$(cat "$limine")"

printf 'root UUID=%s none tries=5,discard' "$luks" >"$test_tmp/crypttab.initramfs"
printf 'GRUB_CMDLINE_LINUX="rd.luks.name=%s=root"\nGRUB_CMDLINE_LINUX_DEFAULT="quiet splash"\n' "$luks" >"$grub"
run || fail "crypttab.initramfs root entry without trailing newline succeeds"
! grep -Fq 'rd.luks.options=' "$limine" ||
  fail "owner crypttab.initramfs root entry (even without trailing newline) is preserved" "$(cat "$limine")"
printf 'root UUID=%s none tries=5\n' "$other" >"$test_tmp/crypttab.initramfs"
run || fail "different-UUID crypttab.initramfs entry does not block root tries=0"
grep -Fq "rd.luks.options=$luks=tries=0" "$limine" ||
  fail "crypttab.initramfs entry for another UUID still lets root get tries=0" "$(cat "$limine")"
rm -f "$test_tmp/crypttab.initramfs"

printf 'root UUID=%s none luks,x-initrd.attach,tries=5' "$luks" >"$test_tmp/crypttab"
run || fail "crypttab x-initrd.attach root entry succeeds"
! grep -Fq 'rd.luks.options=' "$limine" ||
  fail "owner crypttab x-initrd.attach root entry is preserved" "$(cat "$limine")"
printf 'root UUID=%s none tries=5\n' "$other" >"$test_tmp/crypttab.initramfs"
run || fail "unrelated crypttab.initramfs takes precedence over crypttab x-initrd.attach"
grep -Fq "rd.luks.options=$luks=tries=0" "$limine" ||
  fail "when crypttab.initramfs exists, sd-encrypt ignores /etc/crypttab so root still gets tries=0" "$(cat "$limine")"
rm -f "$test_tmp/crypttab.initramfs"
printf 'root UUID=%s none luks\n' "$luks" >"$test_tmp/crypttab"
run || fail "plain crypttab without x-initrd.attach gets tries=0"
grep -Fq "rd.luks.options=$luks=tries=0" "$limine" ||
  fail "plain /etc/crypttab without x-initrd.attach still gets tries=0" "$(cat "$limine")"
rm -f "$test_tmp/crypttab"

printf 'GRUB_CMDLINE_LINUX="cryptdevice=UUID=%s:root"\nGRUB_CMDLINE_LINUX_DEFAULT="quiet splash"\n' "$luks" >"$grub"
run || fail "legacy cryptdevice line succeeds"
! grep -Fq 'rd.luks.options=' "$limine" || fail "legacy cryptdevice gets no rd.luks.options" "$(cat "$limine")"
pass "encrypted roots default to tries=0 while preserving owner options and explicit tries="

# A Mac set up before += keeps a plain = line; the next run rewrites it, so
# drop-ins reach its entries from the next UKI rebuild on.
printf 'GRUB_CMDLINE_LINUX_DEFAULT="quiet"\n' >"$grub"
printf 'UUID=%s / ext4 rw 0 1\n' "$root_uuid" >"$fstab"
printf 'ESP_PATH="/boot/efi"\nKERNEL_CMDLINE[default]="root=UUID=old rw quiet"\n' >"$limine"
run || fail "the run over an old = line succeeds"
grep -Fxq "KERNEL_CMDLINE[default]+=\"root=UUID=$root_uuid rw quiet\"" "$limine" &&
  ! grep -q '^KERNEL_CMDLINE\[default\]=' "$limine" || fail "an old = line becomes +=" "$(cat "$limine")"
printf 'ESP_PATH="/boot/efi"\n  KERNEL_CMDLINE[default]="root=UUID=old rw quiet"\n' >"$limine"
run || fail "the run over an indented = line succeeds"
[[ $(grep -c 'KERNEL_CMDLINE\[default\]' "$limine") == 1 ]] && ! grep -q 'root=UUID=old' "$limine" ||
  fail "an indented = line is replaced, not left beside the new one" "$(cat "$limine")"
# The helper owns the file's command lines, so an owner's own += line goes too;
# customisations belong in /etc/limine-entry-tool.d/.
printf 'ESP_PATH="/boot/efi"\nKERNEL_CMDLINE[default]+="root=UUID=old rw quiet"\n  KERNEL_CMDLINE[default]+=" custom=1"\n' >"$limine"
run || fail "the run over an indented += line succeeds"
[[ $(grep -c 'KERNEL_CMDLINE\[default\]' "$limine") == 1 ]] && ! grep -q 'custom=1' "$limine" &&
  grep -Fxq "KERNEL_CMDLINE[default]+=\"root=UUID=$root_uuid rw quiet\"" "$limine" ||
  fail "an indented += line is removed with the rest" "$(cat "$limine")"
pass "an existing = line is rewritten with +=, and the helper's line is the only one"

# limine-entry-tool loads /etc/limine-entry-tool.d/*.conf before
# /etc/default/limine, so only += keeps what a drop-in appended. Runs the real
# tool in a user namespace with stand-ins bound over its config paths.
if command -v limine-entry-tool >/dev/null && unshare -rm true 2>/dev/null &&
  [[ -d /etc/limine-entry-tool.d && -f /etc/default/limine ]]; then
  stand_in=$test_tmp/entry-tool
  mkdir -p "$stand_in/d" "$stand_in/esp" "$stand_in/empty-dir"
  : >"$stand_in/empty-file"
  printf 'KERNEL_CMDLINE[default]+=" initramfs_async=0"\nKERNEL_CMDLINE[default]+=" systemd.tty.term.console=dumb"\n' \
    >"$stand_in/d/10-defaults.conf"
  printf 'ESP_PATH="%s"\n' "$stand_in/esp" >"$limine"
  run || fail "the run for the entry tool succeeds"
  # shellcheck disable=SC2016 # expanded by the namespace's shell
  result=$(unshare -rm bash -c '
    mount --bind "$1/d" /etc/limine-entry-tool.d && mount --bind "$2" /etc/default/limine || exit 1
    [[ ! -f /etc/limine-entry-tool.conf ]] || mount --bind "$1/empty-file" /etc/limine-entry-tool.conf || exit 1
    [[ ! -d /usr/share/limine-entry-tool.d ]] || mount --bind "$1/empty-dir" /usr/share/limine-entry-tool.d || exit 1
    limine-entry-tool --get-cmdline linux-aurora --no-mutex --no-hooks | tail -n 1' _ "$stand_in" "$limine") ||
    fail "limine-entry-tool reads the command line"
  [[ $result == "root=UUID=$root_uuid rw quiet "* && " $result " == *" initramfs_async=0 "* &&
    " $result " == *" systemd.tty.term.console=dumb "* ]] ||
    fail "the drop-in's words follow the derived line in limine-entry-tool's command line" "$result"
  pass "limine-entry-tool appends the drop-ins' words to the derived command line"
else
  printf 'skip - %s\n' "limine-entry-tool, a user namespace or its config paths are unavailable; its command line is not checked here"
fi

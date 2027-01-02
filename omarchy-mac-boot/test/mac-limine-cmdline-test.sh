#!/bin/bash

set -euo pipefail

source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/base-test.sh"

cmdline="$ROOT/bin/omarchy-mac-limine-cmdline"
test_tmp=$(mktemp -d)
trap 'rm -rf "$test_tmp"' EXIT

grub="$test_tmp/grub"
limine="$test_tmp/limine"
fstab="$test_tmp/fstab"
dropins="$test_tmp/limine-entry-tool.d"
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

mkdir -p "$test_tmp/run-systemd" "$test_tmp/default-bin"
printf '#!/bin/bash\nexit "${TEST_CHROOT:-1}"\n' >"$test_tmp/default-bin/systemd-detect-virt"
chmod +x "$test_tmp/default-bin/systemd-detect-virt"

unset OMARCHY_DEVICE_TREE_COMPATIBLE OMARCHY_SYSTEMD_RUN TEST_CHROOT

run() {
  PATH="$test_tmp/default-bin:$PATH" \
    OMARCHY_GRUB_DEFAULT="$grub" OMARCHY_LIMINE_DEFAULT="$limine" OMARCHY_FSTAB="$fstab" OMARCHY_LIMINE_DROPINS="$dropins" \
    OMARCHY_CRYPTTAB_INITRAMFS="${crypttab_initramfs:-$test_tmp/crypttab.initramfs}" \
    OMARCHY_CRYPTTAB="${crypttab_file:-$test_tmp/crypttab}" \
    OMARCHY_DEVICE_TREE_COMPATIBLE="$test_tmp/compatible" \
    OMARCHY_SYSTEMD_RUN="${OMARCHY_SYSTEMD_RUN:-$test_tmp/run-systemd}" bash "$cmdline"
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

cp "$limine" "$test_tmp/before"
run || fail "second run succeeds"
cmp -s "$limine" "$test_tmp/before" || fail "a second run changes nothing"
pass "deriving the command line is idempotent"

if (( EUID != 0 )); then
  chmod 000 "$grub"
  status=0
  run 2>/dev/null || status=$?
  chmod 644 "$grub"
  (( status >= 100 )) || fail "unreadable GRUB defaults abort the rebuild (status $status)"
  cmp -s "$limine" "$test_tmp/before" || fail "unreadable GRUB defaults leave Limine's command line intact"
  pass "a GRUB read error stops the rebuild before replacing the command line"
fi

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
OMARCHY_GRUB_DEFAULT="$test_tmp/missing" OMARCHY_LIMINE_DEFAULT="$limine" OMARCHY_FSTAB="$fstab" OMARCHY_LIMINE_DROPINS="$dropins" bash "$cmdline" ||
  fail "a missing GRUB default file is not an error"
cmp -s "$limine" "$test_tmp/before" || fail "a missing GRUB default file changes nothing"
pass "no GRUB defaults, no change"

printf 'UUID=%s / btrfs subvol=@ 0 0\n' "$root_uuid" >"$fstab"
printf "GRUB_CMDLINE_LINUX=old\n  GRUB_CMDLINE_LINUX='rd.luks.name=%s=root rd.luks.key=%s=/omarchy/luks-key:UUID=boot' # retry\n" "$luks" "$luks" >"$grub"
run || fail "run after a failed re-key succeeds"
grep -Fxq "KERNEL_CMDLINE[default]+=\"root=UUID=$root_uuid rw rootflags=subvol=@ rd.luks.name=$luks=root rd.luks.key=$luks=/omarchy/luks-key:UUID=boot rd.luks.options=$luks=tries=0\"" "$limine" ||
  fail "Limine reads the restored key from the last assignment without its comment" "$(cat "$limine")"
pass "an indented GRUB assignment restores the staged unlock for Limine"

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
printf '#!/bin/bash\nexit 1\n' >"$stub_bin/mv"
chmod +x "$stub_bin/mv"
status=0
PATH="$stub_bin:$PATH" run 2>/dev/null || status=$?
(( status >= 100 )) || fail "a failed write aborts the rebuild (status $status)"
cmp -s "$limine" "$test_tmp/before" || fail "a failed write leaves the defaults unchanged"
[[ -z $(find "$test_tmp" -maxdepth 1 -name '.limine.*') ]] || fail "a failed write leaves no staging file beside the defaults"
rm "$stub_bin/mv"
printf '#!/bin/bash\nexit 1\n' >"$stub_bin/mktemp"
chmod +x "$stub_bin/mktemp"
status=0
PATH="$stub_bin:$PATH" run 2>/dev/null || status=$?
(( status >= 100 )) || fail "a failed staging file aborts the rebuild (status $status)"
rm "$stub_bin/mktemp"
pass "write failures abort the UKI rebuild"

# The defaults are replaced by a rename, never rewritten in place, and keep
# their mode; a link to them stays a link.
printf 'GRUB_CMDLINE_LINUX_DEFAULT="quiet splash renamed"\n' >"$grub"
chmod 640 "$limine"
ln "$limine" "$test_tmp/old-inode"
PATH="$stub_bin:$PATH" run || fail "the run replacing the defaults succeeds"
grep -q ' renamed"$' "$limine" && ! grep -q ' renamed"$' "$test_tmp/old-inode" ||
  fail "the new defaults replace the file by a rename" "$(cat "$limine")"
[[ $(stat -c %a "$limine") == 640 ]] || fail "the defaults keep their mode" "$(stat -c %a "$limine")"
rm "$test_tmp/old-inode"
mv "$limine" "$test_tmp/limine-real"
ln -s limine-real "$limine"
printf 'GRUB_CMDLINE_LINUX_DEFAULT="quiet splash linked"\n' >"$grub"
PATH="$stub_bin:$PATH" run || fail "the run through a linked defaults file succeeds"
[[ -L $limine ]] && grep -q ' linked"$' "$test_tmp/limine-real" || fail "a linked defaults file stays a link to the new contents"
rm "$limine"
mv "$test_tmp/limine-real" "$limine"
chmod 644 "$limine"
[[ -z $(find "$test_tmp" -maxdepth 1 -name '.limine.*') ]] || fail "no staging file is left beside the defaults"
pass "the defaults are replaced atomically, keeping their mode"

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
# Every line naming root= is Omarchy's, an older Mac line or a duplicate, so
# none moves: a moved root= would override the derived one on every boot.
printf 'ESP_PATH="/boot/efi"\nKERNEL_CMDLINE[default]+="root=UUID=old rw quiet"\nKERNEL_CMDLINE[default]+=" root=/dev/sda2 extra=1"\nKERNEL_CMDLINE[default]+=""\n' >"$limine"
run 2>"$test_tmp/err" || fail "the run over several Omarchy lines succeeds"
[[ $(grep -c 'KERNEL_CMDLINE\[default\]' "$limine") == 1 ]] && ! grep -q 'extra=1' "$limine" &&
  grep -Fxq "KERNEL_CMDLINE[default]+=\"root=UUID=$root_uuid rw quiet\"" "$limine" ||
  fail "lines naming root= and empty lines are replaced by the helper's one line" "$(cat "$limine")"
[[ ! -e $dropins ]] || fail "nothing moves when every line is Omarchy's" "$(ls -A "$dropins")"
# The words such a line loses are named; its own root= and the derived words are not.
grep -q 'leave the command line: extra=1\.' "$test_tmp/err" ||
  fail "the words a replaced root= line loses are reported" "$(cat "$test_tmp/err")"
# The Mac's own line changes with GRUB's defaults, as after a re-key, silently.
sed -i 's|quiet"$|quiet rd.luks.key=gone"|' "$limine"
run 2>"$test_tmp/err" || fail "the run over the helper's own line succeeds"
! grep -q 'rd.luks.key=gone' "$limine" && [[ ! -s $test_tmp/err ]] ||
  fail "replacing the helper's own line drops its old words and reports nothing" "$(cat "$limine" "$test_tmp/err")"
pass "an existing = line is rewritten with +=, and the helper's line is the only one"

# An owner's own lines move once to a drop-in, in order and as written, before
# the defaults are rewritten; = becomes +=, which in a drop-in keeps what
# earlier drop-ins add. Comments and other keys stay where they were.
owner_dropin=$dropins/90-owner-cmdline.conf
cat >"$limine" <<'CONF'
ESP_PATH="/boot/efi"
# the owner's note
KERNEL_CMDLINE[default]="root=UUID=old rw quiet"
KERNEL_CMDLINE[default]+=" custom=1"
  KERNEL_CMDLINE[default]="assigned=1 two=2"
KERNEL_CMDLINE[default] += "spaced=1"
BOOT_ORDER="linux-aurora, *"
CONF
run 2>"$test_tmp/err" || fail "the run over owner lines succeeds" "$(cat "$test_tmp/err")"
want="KERNEL_CMDLINE[default]+=\"root=UUID=$root_uuid rw quiet\""
[[ $(cat "$limine") == "ESP_PATH=\"/boot/efi\""$'\n'"# the owner's note"$'\n'"$want"$'\n'"BOOT_ORDER=\"linux-aurora, *\"" ]] ||
  fail "the defaults keep their other lines in place and one command line" "$(cat "$limine")"
[[ -f $owner_dropin ]] || fail "the owner's lines move to 90-owner-cmdline.conf" "$(ls -A "$dropins" 2>&1)"
[[ $(stat -c %a "$owner_dropin") == 644 ]] || fail "the drop-in is readable like the others"
grep -v '^#' "$owner_dropin" >"$test_tmp/moved-lines"
[[ $(cat "$test_tmp/moved-lines") == 'KERNEL_CMDLINE[default]+=" custom=1"'$'\n''KERNEL_CMDLINE[default]+="assigned=1 two=2"'$'\n''KERNEL_CMDLINE[default] += "spaced=1"' ]] ||
  fail "the owner's lines move in order, unindented, with = turned into +=" "$(cat "$owner_dropin")"
grep -B1 -Fx 'KERNEL_CMDLINE[default]+="assigned=1 two=2"' "$owner_dropin" | head -n 1 | grep -q '^# Was = in ' ||
  fail "a line that was = says so" "$(cat "$owner_dropin")"
head -n 1 "$owner_dropin" | grep -Fq "# Moved here from $limine by omarchy-mac-limine-cmdline" ||
  fail "the drop-in says where its lines came from" "$(cat "$owner_dropin")"
grep -Fq "$owner_dropin" "$test_tmp/err" || fail "the move is reported" "$(cat "$test_tmp/err")"
pass "the owner's lines move to a drop-in, with = turned into +="

cp "$limine" "$test_tmp/before"
cp "$owner_dropin" "$test_tmp/dropin-before"
run || fail "the run after the move succeeds"
cmp -s "$limine" "$test_tmp/before" && cmp -s "$owner_dropin" "$test_tmp/dropin-before" ||
  fail "a second run moves nothing" "$(cat "$limine" "$owner_dropin")"
[[ $(ls -A "$dropins") == 90-owner-cmdline.conf ]] || fail "no staging file is left behind" "$(ls -A "$dropins")"
pass "moving the owner's lines is idempotent"

# A line added later joins the drop-in after what it holds; a line the drop-in
# already has, as after a run that stopped between the two writes, is not
# added again.
printf '%s\nKERNEL_CMDLINE[default]+=" later=1"\nKERNEL_CMDLINE[default]+=" custom=1"\n' "$(cat "$test_tmp/before")" >"$limine"
run 2>/dev/null || fail "the run over a later owner line succeeds"
cmp -s "$limine" "$test_tmp/before" || fail "the later line leaves the defaults" "$(cat "$limine")"
[[ $(head -c "$(stat -c %s "$test_tmp/dropin-before")" "$owner_dropin") == "$(cat "$test_tmp/dropin-before")" ]] ||
  fail "the drop-in keeps what it held" "$(cat "$owner_dropin")"
[[ $(tail -n 1 "$owner_dropin") == 'KERNEL_CMDLINE[default]+=" later=1"' ]] &&
  (( $(grep -c 'custom=1' "$owner_dropin") == 1 )) ||
  fail "only the new line is appended" "$(cat "$owner_dropin")"
(( $(grep -c '^# Moved here from' "$owner_dropin") == 1 )) && ! grep -q '^$' "$owner_dropin" ||
  fail "an append adds no second header and no blank line" "$(cat "$owner_dropin")"
pass "later owner lines are appended once"

# Another run that appends between this run's read of the drop-in and its
# write, as an overlapping pacman rebuild can, does not get its line repeated:
# the new drop-in is built from the copy the dedupe read.
cp "$owner_dropin" "$test_tmp/dropin-before"
real_mktemp=$(command -v mktemp)
cat >"$stub_bin/mktemp" <<SH
#!/bin/bash
[[ \$* != *.90-owner-cmdline.* ]] || printf 'KERNEL_CMDLINE[default]+=" raced=1"\n' >>"$owner_dropin"
exec "$real_mktemp" "\$@"
SH
chmod +x "$stub_bin/mktemp"
printf '%s\nKERNEL_CMDLINE[default]+=" raced=1"\n' "$(cat "$test_tmp/before")" >"$limine"
PATH="$stub_bin:$PATH" run 2>/dev/null || fail "the run racing another succeeds"
rm "$stub_bin/mktemp"
(( $(grep -c 'raced=1' "$owner_dropin") == 1 )) && cmp -s "$limine" "$test_tmp/before" ||
  fail "a line another run appended meanwhile is not appended twice" "$(cat "$owner_dropin")"
cp "$test_tmp/dropin-before" "$owner_dropin"
pass "an overlapping run does not repeat a moved line"

# Words choosing the root filesystem never move: last on the line, a
# rootflags= would replace the subvolume and the Mac would not boot. They are
# reported, and the rest of the line moves.
printf '%s\nKERNEL_CMDLINE[default]+=" rootflags=compress=zstd kept=2 rootfstype=xfs quiet"\nKERNEL_CMDLINE[default]="rd.luks.name=other=root"\nKERNEL_CMDLINE[default]+=" rootflags=compress=zstd dyndbg="file  foo.c +p" foo=1"\n' "$(cat "$test_tmp/before")" >"$limine"
run 2>"$test_tmp/err" || fail "the run over owner root filesystem words succeeds"
cmp -s "$limine" "$test_tmp/before" || fail "lines with root filesystem words leave the defaults" "$(cat "$limine")"
[[ $(tail -n 1 "$owner_dropin") == 'KERNEL_CMDLINE[default]+="dyndbg="file  foo.c +p" foo=1"' ]] &&
  grep -Fxq 'KERNEL_CMDLINE[default]+="kept=2 quiet"' "$owner_dropin" &&
  ! grep -Eq 'rootflags=compress|rootfstype=|luks\.name=' "$owner_dropin" ||
  fail "only the words not choosing the root filesystem move" "$(cat "$owner_dropin")"
grep -B1 -Fx 'KERNEL_CMDLINE[default]+="kept=2 quiet"' "$owner_dropin" | head -n 1 | grep -q '^# Left out of this line' ||
  fail "a shortened line says so" "$(cat "$owner_dropin")"
grep -q 'leave the command line: rootflags=compress=zstd rootfstype=xfs rd.luks.name=other=root\.' "$test_tmp/err" ||
  fail "the root filesystem words left out are reported" "$(cat "$test_tmp/err")"
cp "$owner_dropin" "$test_tmp/dropin-before"
pass "words choosing the root filesystem are left out and reported"

# The kernel drops the double quotes around a word or its value, and systemd
# unquotes too, so a quoted root word is left out, and reported as written.
printf '%s\nKERNEL_CMDLINE[default]+=" quoted_kept=1 "rootfstype=xfs" rootflags="subvol=@x""\n' "$(cat "$test_tmp/before")" >"$limine"
run 2>"$test_tmp/err" || fail "the run over quoted root words succeeds"
cmp -s "$limine" "$test_tmp/before" || fail "a line with quoted root words leaves the defaults" "$(cat "$limine")"
[[ $(tail -n 1 "$owner_dropin") == 'KERNEL_CMDLINE[default]+="quoted_kept=1"' ]] &&
  ! grep -Eq 'rootfstype=|subvol=@x' "$owner_dropin" ||
  fail "quoted root words do not move" "$(cat "$owner_dropin")"
grep -Fq 'leave the command line: "rootfstype=xfs" rootflags="subvol=@x".' "$test_tmp/err" ||
  fail "quoted root words are reported as written" "$(cat "$test_tmp/err")"
cp "$test_tmp/dropin-before" "$owner_dropin"
pass "quoted root words are left out and reported"

# systemd also quotes with single quotes and escapes with backslashes, so a
# word the kernel reads as one can hide root words that systemd reads on their
# own. Such a line cannot be split safely, as a leftover quote would hide every
# later word from systemd, so it stays out whole, every word reported. A
# trailing comment does not shield a quoted root word.
printf '%s\n%s\n%s\n%s\n' "$(cat "$test_tmp/before")" \
  "KERNEL_CMDLINE[default]+=\" mixed_kept=1 'a \"b' rd.luks.options=$luks=tries=3 rootflags=subvol=@x \"c'\"" \
  'KERNEL_CMDLINE[default]+=" escaped_kept=1 x=\"a rootfstype=xfs\""' \
  'KERNEL_CMDLINE[default]+="rootfstype=ext4" # note' >"$limine"
run 2>"$test_tmp/err" || fail "the run over mixed quotes succeeds"
cmp -s "$limine" "$test_tmp/before" || fail "lines with hidden root words leave the defaults" "$(cat "$limine")"
tail -n 2 "$owner_dropin" | grep -v '^#' >"$test_tmp/moved-lines"
[[ $(cat "$test_tmp/moved-lines") == 'KERNEL_CMDLINE[default]+="# note"' ]] &&
  ! grep -Eq "mixed_kept|'a|escaped_kept|tries=3|subvol=@x|rootfstype=" "$owner_dropin" ||
  fail "lines with words hiding root words from the kernel stay out whole" "$(cat "$owner_dropin")"
grep -Fq "leave the command line: mixed_kept=1 'a \"b' rd.luks.options=$luks=tries=3 rootflags=subvol=@x \"c' escaped_kept=1 x=\\\"a rootfstype=xfs\\\" \"rootfstype=ext4\"." "$test_tmp/err" ||
  fail "every word of those lines is reported as written" "$(cat "$test_tmp/err")"
cp "$test_tmp/dropin-before" "$owner_dropin"
pass "root words hidden by single quotes, backslashes or a trailing comment are left out"

# A root= inside a double-quoted value is part of that word, for the kernel
# and systemd alike: the line is the owner's and moves whole, even before the
# Mac's line.
printf 'ESP_PATH="/boot/efi"\nKERNEL_CMDLINE[default]+=" some_param=\"a root=b\" keep=1"\n%s\n' "$(grep '^KERNEL_CMDLINE' "$test_tmp/before")" >"$limine"
run 2>"$test_tmp/err" || fail "the run over a quoted root= value succeeds"
[[ $(grep -c '^KERNEL_CMDLINE' "$limine") == 1 ]] && grep -Fxq "$(grep '^KERNEL_CMDLINE' "$test_tmp/before")" "$limine" ||
  fail "the Mac's line stays the defaults' one line" "$(cat "$limine")"
[[ $(tail -n 1 "$owner_dropin") == 'KERNEL_CMDLINE[default]+=" some_param="a root=b" keep=1"' ]] ||
  fail "a line with root= inside a quoted value moves whole" "$(cat "$owner_dropin")"
[[ ! -s $test_tmp/err ]] || ! grep -q 'leave the command line' "$test_tmp/err" ||
  fail "nothing is reported for a quoted root= value" "$(cat "$test_tmp/err")"
cp "$test_tmp/dropin-before" "$owner_dropin"
pass "root= inside a quoted value is not a root word"

# A second root= line names a quoted value it loses whole, and not its own
# root= or a derived word, quoted or not.
printf '%s\nKERNEL_CMDLINE[default]+=" "root=/dev/sda2" "quiet" dyndbg="file foo.c +p""\n' "$(cat "$test_tmp/before")" >"$limine"
run 2>"$test_tmp/err" || fail "the run over a second root= line with a quoted value succeeds"
grep -Fq 'leave the command line: dyndbg="file foo.c +p". ' "$test_tmp/err" ||
  fail "a quoted value on a second root= line is reported whole" "$(cat "$test_tmp/err")"
cmp -s "$owner_dropin" "$test_tmp/dropin-before" || fail "a second root= line moves nothing" "$(cat "$owner_dropin")"
pass "a second root= line's quoted value is reported whole"

# On an encrypted root, the LUKS words unlock the root: moved after the derived
# rd.luks.options=<root>=...,tries=0 they would replace it, and a renamed
# mapping misses the units keyed on root. They stay in GRUB's defaults.
encrypted_limine=$test_tmp/encrypted-limine
printf 'GRUB_CMDLINE_LINUX="rd.luks.name=%s=root rootflags=x-systemd.device-timeout=0"\nGRUB_CMDLINE_LINUX_DEFAULT="quiet"\n' "$luks" >"$test_tmp/encrypted-grub"
printf 'UUID=%s / btrfs subvol=@ 0 0\n' "$root_uuid" >"$test_tmp/encrypted-fstab"
cat >"$encrypted_limine" <<CONF
ESP_PATH="/boot/efi"
KERNEL_CMDLINE[default]+=" rd.luks.options=$luks=discard enc_kept=1"
KERNEL_CMDLINE[default]+=" luks.options=discard "rd.luks.options=$luks=tries=3" 'rd.luks.options=$luks=tries=4'"
KERNEL_CMDLINE[default]+=" rd.luks.name=$luks=cryptroot enc_kept=2"
KERNEL_CMDLINE[default]+=" rd.luks.options=discard rd.luks.key=$luks=/other-key rd.luks=0"
CONF
encrypted_dropins=$test_tmp/encrypted-dropins
grub="$test_tmp/encrypted-grub" limine="$encrypted_limine" fstab="$test_tmp/encrypted-fstab" dropins="$encrypted_dropins" \
  run 2>"$test_tmp/err" || fail "the run over owner LUKS words succeeds"
[[ $(cat "$encrypted_limine") == 'ESP_PATH="/boot/efi"'$'\n'"KERNEL_CMDLINE[default]+=\"root=UUID=$root_uuid rw rootflags=subvol=@,x-systemd.device-timeout=0 rd.luks.name=$luks=root quiet rd.luks.options=$luks=tries=0\"" ]] ||
  fail "the defaults keep the root's tries=0 and none of the owner's LUKS words" "$(cat "$encrypted_limine")"
grep -v '^#' "$encrypted_dropins/90-owner-cmdline.conf" >"$test_tmp/moved-lines"
[[ $(cat "$test_tmp/moved-lines") == 'KERNEL_CMDLINE[default]+="enc_kept=1"'$'\n''KERNEL_CMDLINE[default]+="enc_kept=2"' ]] ||
  fail "only the words not unlocking the root move" "$(cat "$encrypted_dropins/90-owner-cmdline.conf")"
grep -Fq "leave the command line: rd.luks.options=$luks=discard luks.options=discard \"rd.luks.options=$luks=tries=3\" 'rd.luks.options=$luks=tries=4' rd.luks.name=$luks=cryptroot rd.luks.options=discard rd.luks.key=$luks=/other-key rd.luks=0. Root filesystem words belong in $test_tmp/encrypted-grub" "$test_tmp/err" ||
  fail "the LUKS words left out are reported, pointing at GRUB's defaults" "$(cat "$test_tmp/err")"
pass "LUKS words on an encrypted root are left out and reported"

# A drop-in of that name the owner wrote is kept, and appended to with its mode.
rm -rf "$dropins"
mkdir -p "$dropins"
printf '# mine\nKERNEL_CMDLINE[default]+=" mine=1"' >"$owner_dropin"
chmod 600 "$owner_dropin"
printf '%s\nKERNEL_CMDLINE[default]+=" moved=1"\n' "$(cat "$test_tmp/before")" >"$limine"
run 2>/dev/null || fail "the run with the owner's own drop-in succeeds"
[[ $(head -n 2 "$owner_dropin") == '# mine'$'\n''KERNEL_CMDLINE[default]+=" mine=1"' ]] &&
  [[ $(tail -n 1 "$owner_dropin") == 'KERNEL_CMDLINE[default]+=" moved=1"' ]] &&
  [[ $(stat -c %a "$owner_dropin") == 600 ]] ||
  fail "the owner's drop-in keeps its lines and mode, and gains the moved one" "$(cat "$owner_dropin")"
# A link or directory under that name is left alone; the lines go beside it.
rm -rf "$dropins"
mkdir -p "$dropins/90-owner-cmdline.conf"
ln -s /dev/null "$dropins/90-owner-cmdline-1.conf"
printf '%s\nKERNEL_CMDLINE[default]+=" beside=1"\n' "$(cat "$test_tmp/before")" >"$limine"
run 2>/dev/null || fail "the run beside a directory and a link succeeds"
[[ -d $dropins/90-owner-cmdline.conf && -L $dropins/90-owner-cmdline-1.conf ]] ||
  fail "the directory and link are left alone"
grep -Fxq 'KERNEL_CMDLINE[default]+=" beside=1"' "$dropins/90-owner-cmdline-2.conf" ||
  fail "the lines go to the next free name" "$(ls -A "$dropins")"
pass "an existing drop-in is appended to, never replaced"

# A drop-in that cannot be read is never replaced by one without its lines.
if (( $(id -u) != 0 )); then
  rm -rf "$dropins"
  mkdir -p "$dropins"
  printf 'KERNEL_CMDLINE[default]+=" mine=1"\n' >"$owner_dropin"
  chmod 000 "$owner_dropin"
  printf '%s\nKERNEL_CMDLINE[default]+=" unread=1"\n' "$(cat "$test_tmp/before")" >"$limine"
  cp "$limine" "$test_tmp/with-owner-line"
  status=0
  run 2>/dev/null || status=$?
  chmod 644 "$owner_dropin"
  (( status >= 100 )) || fail "an unreadable drop-in aborts the rebuild (status $status)"
  [[ $(cat "$owner_dropin") == 'KERNEL_CMDLINE[default]+=" mine=1"' ]] && cmp -s "$limine" "$test_tmp/with-owner-line" ||
    fail "an unreadable drop-in and the defaults stay as they were" "$(cat "$owner_dropin" "$limine")"
  pass "an unreadable drop-in stops the move"
else
  printf 'skip - %s\n' "running as root, a drop-in cannot be made unreadable"
fi

# A drop-in that cannot be written stops the rebuild with the defaults intact;
# a defaults file that cannot be written after the move keeps the lines in the
# drop-in, and the next run finishes without repeating them.
rm -rf "$dropins"
printf '%s\nKERNEL_CMDLINE[default]+=" kept=1"\n' "$(cat "$test_tmp/before")" >"$limine"
cp "$limine" "$test_tmp/with-owner-line"
printf '#!/bin/bash\nexit 1\n' >"$stub_bin/mv"
chmod +x "$stub_bin/mv"
status=0
PATH="$stub_bin:$PATH" run 2>/dev/null || status=$?
rm "$stub_bin/mv"
(( status >= 100 )) || fail "a drop-in that cannot be written aborts the rebuild (status $status)"
cmp -s "$limine" "$test_tmp/with-owner-line" || fail "a drop-in that cannot be written leaves the defaults unchanged" "$(cat "$limine")"
[[ ! -e $owner_dropin && -z $(ls -A "$dropins") ]] || fail "a failed drop-in leaves nothing behind" "$(ls -A "$dropins")"
real_mv=$(command -v mv)
cat >"$stub_bin/mv" <<SH
#!/bin/bash
[[ \${!#} != "$(readlink -f "$limine")" ]] || exit 1
exec "$real_mv" "\$@"
SH
chmod +x "$stub_bin/mv"
status=0
PATH="$stub_bin:$PATH" run 2>/dev/null || status=$?
rm "$stub_bin/mv"
(( status >= 100 )) || fail "defaults that cannot be written abort the rebuild (status $status)"
cmp -s "$limine" "$test_tmp/with-owner-line" || fail "defaults that cannot be written stay unchanged"
grep -Fxq 'KERNEL_CMDLINE[default]+=" kept=1"' "$owner_dropin" || fail "the owner's line is in the drop-in before the defaults change"
run 2>/dev/null || fail "the run after the failure succeeds"
cmp -s "$limine" "$test_tmp/before" && (( $(grep -c 'kept=1' "$owner_dropin") == 1 )) ||
  fail "the next run finishes the move without repeating the line" "$(cat "$limine" "$owner_dropin")"
pass "the owner's lines are never lost when a write fails"
rm -rf "$dropins"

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
  # An owner's = line moved into a drop-in that loads after 10-defaults.conf.
  printf 'ESP_PATH="%s"\nKERNEL_CMDLINE[default]="owner_assigned=1"\n' "$stand_in/esp" >"$limine"
  dropins=$stand_in/d run 2>/dev/null || fail "the run for the entry tool succeeds"
  [[ -f $stand_in/d/90-owner-cmdline.conf ]] || fail "the owner's line moves beside the other drop-ins"
  # shellcheck disable=SC2016 # expanded by the namespace's shell
  result=$(unshare -rm bash -c '
    mount --bind "$1/d" /etc/limine-entry-tool.d && mount --bind "$2" /etc/default/limine || exit 1
    [[ ! -f /etc/limine-entry-tool.conf ]] || mount --bind "$1/empty-file" /etc/limine-entry-tool.conf || exit 1
    [[ ! -d /usr/share/limine-entry-tool.d ]] || mount --bind "$1/empty-dir" /usr/share/limine-entry-tool.d || exit 1
    limine-entry-tool --get-cmdline linux-aurora --no-mutex --no-hooks | tail -n 1' _ "$stand_in" "$limine") ||
    fail "limine-entry-tool reads the command line"
  [[ $result == "root=UUID=$root_uuid rw quiet "* && " $result " == *" initramfs_async=0 "* &&
    " $result " == *" systemd.tty.term.console=dumb "* && " $result " == *" owner_assigned=1 "* ]] ||
    fail "the drop-ins' words, the owner's moved line too, follow the derived line in limine-entry-tool's command line" "$result"
  pass "limine-entry-tool appends the drop-ins' words, the owner's moved line too, to the derived command line"
else
  printf 'skip - %s\n' "limine-entry-tool, a user namespace or its config paths are unavailable; its command line is not checked here"
fi

# M5 (apple,t8142): omarchy-mac-limine-cmdline ensures arm64.nomte on booted
# T8142 Macs even before setup-boot reruns, without duplicating or affecting
# M1-M4 or M5 Pro/Max (apple,t6050).
printf 'UUID=%s / btrfs subvol=@ 0 0\n' "$root_uuid" >"$fstab"
printf 'GRUB_CMDLINE_LINUX="zswap.enabled=0"\nGRUB_CMDLINE_LINUX_DEFAULT="quiet splash"\n' >"$grub"
printf 'ESP_PATH="/boot/efi"\nKERNEL_CMDLINE[default]=""\n' >"$limine"
for board in apple,j813 apple,j815 apple,j704; do
  printf '%s\0apple,t8142\0apple,arm-platform\0' "$board" >"$test_tmp/compatible"
  run || fail "Limine cmdline derivation on $board succeeds"
  grep -Fxq "KERNEL_CMDLINE[default]+=\"root=UUID=$root_uuid rw rootflags=subvol=@ zswap.enabled=0 quiet splash arm64.nomte\"" "$limine" ||
    fail "booted $board (apple,t8142) gets arm64.nomte in Limine" "$(cat "$limine")"
  cp "$limine" "$test_tmp/before-m5"
  run || fail "second Limine cmdline derivation on $board succeeds"
  cmp -s "$limine" "$test_tmp/before-m5" || fail "Limine cmdline derivation on $board is idempotent" "$(cat "$limine")"
  [[ $(grep -o 'arm64\.nomte' "$limine" | wc -l) == 1 ]] || fail "arm64.nomte appears once in Limine for $board"
done
printf 'GRUB_CMDLINE_LINUX="zswap.enabled=0 arm64.nomte"\nGRUB_CMDLINE_LINUX_DEFAULT="quiet splash"\n' >"$grub"
run || fail "Limine cmdline derivation with existing arm64.nomte succeeds"
[[ $(grep -o 'arm64\.nomte' "$limine" | wc -l) == 1 ]] || fail "existing arm64.nomte in GRUB_CMDLINE_LINUX is not duplicated in Limine" "$(cat "$limine")"
printf 'GRUB_CMDLINE_LINUX="zswap.enabled=0"\nGRUB_CMDLINE_LINUX_DEFAULT="quiet arm64.nomte splash"\n' >"$grub"
run || fail "Limine cmdline derivation with arm64.nomte in _DEFAULT succeeds"
[[ $(grep -o 'arm64\.nomte' "$limine" | wc -l) == 1 ]] || fail "existing arm64.nomte in GRUB_CMDLINE_LINUX_DEFAULT is not duplicated in Limine" "$(cat "$limine")"

printf 'GRUB_CMDLINE_LINUX="zswap.enabled=0"\nGRUB_CMDLINE_LINUX_DEFAULT="quiet splash"\n' >"$grub"
for non_t8142 in 'apple,j274\0apple,t8103\0apple,arm-platform\0' 'apple,j716s\0apple,t6050\0apple,arm-platform\0' 'apple,j813\0apple,t8142x\0apple,arm-platform\0'; do
  printf '%b' "$non_t8142" >"$test_tmp/compatible"
  run || fail "Limine cmdline derivation on non-T8142 succeeds"
  ! grep -Fq 'arm64.nomte' "$limine" || fail "non-T8142 compatible gets no arm64.nomte in Limine" "$(cat "$limine")"
done
printf 'apple,j813\0apple,t8142\0apple,arm-platform\0' >"$test_tmp/compatible"
TEST_CHROOT=0 run || fail "Limine cmdline derivation in chroot succeeds"
! grep -Fq 'arm64.nomte' "$limine" || fail "a chroot on T8142 gets no arm64.nomte in Limine" "$(cat "$limine")"
OMARCHY_SYSTEMD_RUN="$test_tmp/no-systemd" run || fail "Limine cmdline derivation without systemd succeeds"
! grep -Fq 'arm64.nomte' "$limine" || fail "an unbooted root on T8142 gets no arm64.nomte in Limine" "$(cat "$limine")"
rm -f "$test_tmp/compatible"
pass "omarchy-mac-limine-cmdline adds arm64.nomte once on booted T8142 and leaves other SoCs and chroots untouched"

run || fail "Limine cmdline derivation without a device tree succeeds"
! grep -Fq 'arm64.nomte' "$limine" || fail "a missing device tree gets no arm64.nomte"
printf 'apple,j815\0apple,t8142\0apple,arm-platform\0' >"$test_tmp/compatible"
printf 'GRUB_CMDLINE_LINUX_DEFAULT="quiet -- rescue"\n' >"$grub"
run || fail "Limine cmdline derivation with init arguments succeeds"
grep -Eq ' arm64\.nomte ([^ ]+ )*-- rescue"$' "$limine" ||
  fail "Limine passes arm64.nomte to the kernel before the init arguments" "$(cat "$limine")"

# Offline and chroot rebuilds never probe the host device tree, yet keep an
# arm64.nomte flag already recorded before -- in /etc/default/limine.
printf 'GRUB_CMDLINE_LINUX="zswap.enabled=0"\nGRUB_CMDLINE_LINUX_DEFAULT="quiet splash"\n' >"$grub"
cp "$grub" "$test_tmp/grub-before-offline"
printf 'ESP_PATH="/boot/efi"\nKERNEL_CMDLINE[default]=""\n' >"$limine"
printf 'apple,j813\0apple,t8142\0apple,arm-platform\0' >"$test_tmp/compatible"
TEST_CHROOT=0 run || fail "fresh image build in chroot on T8142 host succeeds"
! grep -Fq 'arm64.nomte' "$limine" || fail "a fresh image in chroot gets no arm64.nomte from host DT" "$(cat "$limine")"
run || fail "live T8142 rebuild before setup-boot succeeds"
grep -Fxq "KERNEL_CMDLINE[default]+=\"root=UUID=$root_uuid rw rootflags=subvol=@ zswap.enabled=0 quiet splash arm64.nomte\"" "$limine" ||
  fail "live T8142 rebuild records arm64.nomte in Limine" "$(cat "$limine")"
rm -f "$test_tmp/compatible"
run || fail "rebuild without a readable device tree succeeds"
grep -Fq ' arm64.nomte"' "$limine" || fail "unavailable device tree preserves the recorded guard"
TEST_CHROOT=0 run 2>"$test_tmp/err" || fail "chroot rebuild after live T8142 rebuild succeeds"
grep -Fxq "KERNEL_CMDLINE[default]+=\"root=UUID=$root_uuid rw rootflags=subvol=@ zswap.enabled=0 quiet splash arm64.nomte\"" "$limine" &&
  cmp -s "$grub" "$test_tmp/grub-before-offline" && [[ ! -s $test_tmp/err ]] ||
  fail "chroot rebuild preserves arm64.nomte without mutating GRUB or warning" "$(cat "$limine" "$test_tmp/err")"
OMARCHY_SYSTEMD_RUN="$test_tmp/no-systemd" run 2>"$test_tmp/err" || fail "unbooted-root rebuild after live T8142 rebuild succeeds"
grep -Fxq "KERNEL_CMDLINE[default]+=\"root=UUID=$root_uuid rw rootflags=subvol=@ zswap.enabled=0 quiet splash arm64.nomte\"" "$limine" &&
  cmp -s "$grub" "$test_tmp/grub-before-offline" && [[ ! -s $test_tmp/err ]] ||
  fail "unbooted-root rebuild preserves arm64.nomte without mutating GRUB or warning" "$(cat "$limine" "$test_tmp/err")"

# Offline preservation keeps arm64.nomte ahead of -- and avoids duplicates.
printf 'GRUB_CMDLINE_LINUX="zswap.enabled=0"\nGRUB_CMDLINE_LINUX_DEFAULT="quiet -- rescue"\n' >"$grub"
TEST_CHROOT=0 run 2>"$test_tmp/err" || fail "chroot rebuild with init arguments succeeds"
grep -Eq ' arm64\.nomte ([^ ]+ )*-- rescue"$' "$limine" && [[ ! -s $test_tmp/err ]] ||
  fail "chroot rebuild places preserved arm64.nomte ahead of --" "$(cat "$limine" "$test_tmp/err")"
OMARCHY_SYSTEMD_RUN="$test_tmp/no-systemd" run 2>"$test_tmp/err" || fail "unbooted-root rebuild with init arguments succeeds"
grep -Eq ' arm64\.nomte ([^ ]+ )*-- rescue"$' "$limine" && [[ ! -s $test_tmp/err ]] ||
  fail "unbooted-root rebuild keeps preserved arm64.nomte ahead of --" "$(cat "$limine" "$test_tmp/err")"
printf 'GRUB_CMDLINE_LINUX="zswap.enabled=0 arm64.nomte"\nGRUB_CMDLINE_LINUX_DEFAULT="quiet splash"\n' >"$grub"
TEST_CHROOT=0 run 2>"$test_tmp/err" || fail "chroot rebuild with arm64.nomte in both files succeeds"
(( $(grep -o 'arm64\.nomte' "$limine" | wc -l) == 1 )) && [[ ! -s $test_tmp/err ]] ||
  fail "chroot preservation never duplicates arm64.nomte from GRUB" "$(cat "$limine" "$test_tmp/err")"

# Tokens after --, substrings, quoted values, and separate owner lines do not
# synthesize arm64.nomte on the Mac line in a chroot.
printf 'GRUB_CMDLINE_LINUX="zswap.enabled=0"\nGRUB_CMDLINE_LINUX_DEFAULT="quiet splash"\n' >"$grub"
for non_flag in \
  "root=UUID=$root_uuid rw quiet -- arm64.nomte" \
  "root=UUID=$root_uuid rw quiet foo=arm64.nomte arm64.nomte=1" \
  "root=UUID=$root_uuid rw quiet note=\\\"a arm64.nomte b\\\""; do
  printf 'ESP_PATH="/boot/efi"\nKERNEL_CMDLINE[default]+="%s"\n' "$non_flag" >"$limine"
  TEST_CHROOT=0 run || fail "chroot rebuild over non-flag Limine line succeeds"
  ! grep -Fq 'arm64.nomte' "$limine" || fail "non-flag token ($non_flag) must not trigger arm64.nomte preservation" "$(cat "$limine")"
done
rm -rf "$dropins"
printf 'ESP_PATH="/boot/efi"\nKERNEL_CMDLINE[default]+="root=UUID=%s rw quiet"\nKERNEL_CMDLINE[default]+=" arm64.nomte"\n' "$root_uuid" >"$limine"
TEST_CHROOT=0 run 2>/dev/null || fail "chroot rebuild with separate owner arm64.nomte line succeeds"
! grep -Fq 'arm64.nomte' "$limine" && grep -Fxq 'KERNEL_CMDLINE[default]+=" arm64.nomte"' "$dropins/90-owner-cmdline.conf" ||
  fail "a separate owner arm64.nomte line moves to the drop-in without duplicating into the Mac line" "$(cat "$limine" "$dropins/90-owner-cmdline.conf" 2>&1)"
rm -rf "$dropins"

# Booted live on non-T8142 hardware, stale arm64.nomte in Limine is dropped.
printf 'ESP_PATH="/boot/efi"\nKERNEL_CMDLINE[default]+="root=UUID=%s rw quiet arm64.nomte"\n' "$root_uuid" >"$limine"
printf 'apple,j716s\0apple,t6050\0apple,arm-platform\0' >"$test_tmp/compatible"
run || fail "live non-T8142 rebuild over stale Limine arm64.nomte succeeds"
! grep -Fq 'arm64.nomte' "$limine" || fail "live non-T8142 host does not keep stale Limine arm64.nomte" "$(cat "$limine")"
rm -f "$test_tmp/compatible"
pass "offline and chroot rebuilds preserve recorded arm64.nomte ahead of -- without affecting fresh images or live non-T8142 hosts"

printf 'apple,j815\0apple,t8142\0' >"$test_tmp/compatible"
cat >"$grub" <<'CONF'
GRUB_CMDLINE_LINUX=quiet # arm64.nomte here
GRUB_CMDLINE_LINUX_DEFAULT="splash loglevel=3" # -- rescue
CONF
run || fail "Limine reads commented GRUB defaults"
grep -Fxq "KERNEL_CMDLINE[default]+=\"root=UUID=$root_uuid rw rootflags=subvol=@ quiet splash loglevel=3 arm64.nomte\"" "$limine" ||
  fail "Limine takes neither flags nor init arguments from GRUB comments" "$(cat "$limine")"
pass "Limine ignores GRUB comments when adding the M5 guard"

#!/bin/bash
# omarchy-mac-esp-space and 00-omarchy-mac-esp-space.hook: before a transaction stages firmware or a
# boot image on the ESP, a failed run's leftovers go and a lack of room fails it with nothing changed.
# limine-esp-limit keeps snapshot kernels to what leaves that room.

set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/base-test.sh"

space=$ROOT/bin/omarchy-mac-esp-space
limit=$ROOT/files/usr/lib/omarchy/mac-boot/limine-esp-limit
hook=$ROOT/files/usr/share/libalpm/hooks/00-omarchy-mac-esp-space.hook
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
esp=$tmp/esp
mkdir -p "$tmp/bin"

# df reports the ESP as TEST_ESP_SIZE KiB with TEST_ESP_FREE KiB available.
cat >"$tmp/bin/df" <<'SH'
#!/bin/bash
printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/nvme0n1p4 %s 0 %s 0%% %s\n' "$TEST_ESP_SIZE" "$TEST_ESP_FREE" "${@: -1}"
SH
printf '#!/bin/bash\necho "$TEST_ESP_FOUND"\n[[ -n $TEST_ESP_FOUND ]]\n' >"$tmp/bin/omarchy-mac-esp"
cat >"$tmp/bin/omarchy-mac-limine-active" <<'SH'
#!/bin/bash
[[ -n ${TEST_LIMINE:-} ]]
SH
printf '#!/bin/bash\necho linux-aurora\n' >"$tmp/bin/omarchy-mac-kernel"
chmod +x "$tmp/bin"/*
export PATH="$tmp/bin:$PATH" TEST_ESP_SIZE=$((499 << 10)) TEST_ESP_FREE=$((400 << 10)) TEST_ESP_FOUND=$esp

mib() { head -c "$(( $2 << 20 ))" /dev/zero >"$1"; }
fresh_esp() {
  rm -rf "$esp"
  mkdir -p "$esp/asahi" "$esp/vendorfw" "$esp/EFI/Linux" "$esp/EFI/BOOT" "$esp/m1n1"
  : >"$esp/asahi/all_firmware.tar.gz"
  mib "$esp/vendorfw/firmware.cpio" 40
  mib "$esp/EFI/Linux/omarchy_linux-aurora.efi" 20
  mib "$esp/EFI/BOOT/BOOTAA64.EFI" 1
}
run() {
  set +e
  bash "$space" "$@" >"$tmp/out" 2>"$tmp/err"
  status=$?
  set -e
}

grep -Fxq 'When = PreTransaction' "$hook" && grep -Fxq 'AbortOnFail' "$hook" && grep -Fxq 'NeedsTargets' "$hook" &&
  grep -Fxq 'Exec = /usr/bin/omarchy-mac-esp-space --pacman' "$hook" || fail "the hook checks before the transaction and aborts it"
for target in aurora-fwextract asahi-fwextract usr/lib/modules/*/vmlinuz usr/lib/initcpio/* etc/initcpio/* etc/mkinitcpio.conf.d/* usr/lib/omarchy/initcpio/* usr/lib/udev/rules.d/90-omarchy-mac-kbd-backlight.rules usr/share/limine/BOOTAA64.EFI; do
  grep -Fxq "Target = $target" "$hook" || fail "the hook runs for $target"
done
bash "$ROOT/install" "$tmp/stage"
[[ -x $tmp/stage/usr/bin/omarchy-mac-esp-space && -f $tmp/stage/usr/share/libalpm/hooks/00-omarchy-mac-esp-space.hook &&
  -x $tmp/stage/usr/lib/omarchy/mac-boot/limine-esp-limit ]] || fail "the package ships the command, the hook and the limit helper"
pass "the hook checks the ESP before a firmware, kernel, initramfs or Limine transaction and can abort it"

# Room for a whole new vendorfw beside the live one plus 4 MiB, or the largest boot image plus 10% and 8 MiB.
fresh_esp
fw=$(du -sk "$esp/vendorfw" | cut -f1)
uki=$(du -sk "$esp/EFI/Linux/omarchy_linux-aurora.efi" | cut -f1)
[[ $(bash "$space" --esp "$esp" --firmware --print-need) == $(( fw + 4096 )) ]] || fail "the firmware needs its own size plus 4 MiB"
[[ $(bash "$space" --esp "$esp" --boot-image --print-need) == $(( uki + uki / 10 + 8192 )) ]] || fail "a boot image needs the largest one's size, a tenth and 8 MiB"
[[ $(bash "$space" --esp "$esp" --firmware --boot-image --print-need) == $(( fw + 4096 )) ]] || fail "steps that free their room in turn need the largest"
mv "$esp/vendorfw" "$esp/elsewhere"
mkdir "$esp/vendorfw"
[[ $(bash "$space" --esp "$esp" --firmware --print-need) == $(( 131072 + 4096 )) ]] || fail "missing firmware counts 128 MiB plus 4 MiB"
[[ $(bash "$space" --esp "$esp" --firmware --boot-image --print-need) == $(( 131072 + uki + uki / 10 + 8192 )) ]] || fail "missing firmware stays on the ESP while the boot image is staged"
rmdir "$esp/vendorfw"
mv "$esp/elsewhere" "$esp/vendorfw"
rm "$esp/asahi/all_firmware.tar.gz"
[[ $(bash "$space" --esp "$esp" --firmware --print-need) == 0 ]] || fail "a Mac without the firmware tarball stages no firmware"
# Missing option values fail argument validation instead of falling back to the host ESP.
mkdir "$esp/vendorfw.new"
for bad_args in "--esp" "--esp ''" "--esp --firmware" "--firmware-pending" "--firmware-pending ''"; do
  set +e
  eval "bash \"\$space\" $bad_args" >"$tmp/out" 2>"$tmp/err"
  status=$?
  set -e
  (( status == 2 )) || fail "bad args ($bad_args) fail argument validation" "status $status"
done
[[ -d $esp/vendorfw.new ]] || fail "failed argument validation never cleans the ESP"
rm -rf "$esp/vendorfw.new"
pass "the room needed is the largest staged copy with a tight margin"

fresh_esp
run --pacman <<<'aurora-fwextract'
(( status == 0 )) || fail "a firmware update with room passes" "$(<"$tmp/err")"
TEST_ESP_FREE=$((40 << 10))
run --pacman <<<'aurora-fwextract'
(( status == 1 )) || fail "a firmware update without room fails"
grep -Fq "has 40 MiB free, and this update needs $(( (fw + 4096) >> 10 )) MiB there to stage the new vendor firmware" "$tmp/err" &&
  grep -Fq "No package was changed" "$tmp/err" &&
  grep -Fq "keeping the newest entry so you can still roll back" "$tmp/err" || fail "the lack of room and safe cleanup hint are explained" "$(<"$tmp/err")"
run --pacman <<<'usr/lib/modules/7.3.0-0testedgeC-1-ARCH/vmlinuz'
(( status == 0 )) || fail "a kernel update that fits passes though the firmware would not" "$(<"$tmp/err")"
TEST_ESP_FREE=$((25 << 10))
run --pacman <<<'usr/lib/modules/7.3.0-0testedgeC-1-ARCH/vmlinuz'
(( status == 1 )) && grep -Fq "to stage a new boot image beside the 20 MiB one" "$tmp/err" || fail "a kernel update without room for the UKI fails" "$(<"$tmp/err")"
[[ -s $esp/EFI/Linux/omarchy_linux-aurora.efi && -d $esp/vendorfw ]] || fail "a refused update changes nothing"
pass "a transaction without room for what it stages fails before anything changes"

# A failed run's staging is removed before measuring, so its room counts as free.
fresh_esp
TEST_ESP_FREE=$((400 << 10))
mkdir "$esp/vendorfw.new"
mib "$esp/vendorfw.new/firmware.cpio" 30
: >"$esp/EFI/BOOT/BOOTAA64.EFI.new"
: >"$esp/EFI/Linux/omarchy_linux-aurora.efi.new"
run --pacman --firmware-pending "$tmp/state/firmware-pending" <<<'aurora-fwextract'
(( status == 0 )) || fail "a Mac with leftovers passes" "$(<"$tmp/err")"
[[ -e $tmp/state/firmware-pending ]] || fail "a removed vendorfw.new records the unfinished firmware update"
[[ ! -e $esp/vendorfw.new && ! -e $esp/EFI/BOOT/BOOTAA64.EFI.new && ! -e $esp/EFI/Linux/omarchy_linux-aurora.efi.new ]] ||
  fail "leftover staging stays on the ESP"
grep -Fq "removed $esp/vendorfw.new, left by an update that did not finish" "$tmp/err" || fail "the removal is reported" "$(<"$tmp/err")"
[[ -s $esp/vendorfw/firmware.cpio && -s $esp/EFI/Linux/omarchy_linux-aurora.efi && -s $esp/EFI/BOOT/BOOTAA64.EFI ]] || fail "the live files are kept"
mkdir "$esp/vendorfw.new"
bash "$space" --esp "$esp" --firmware --print-need >/dev/null
[[ -d $esp/vendorfw.new ]] || fail "--print-need removes nothing"
rm -rf "$tmp/state" "$esp/vendorfw.new"
: >"$esp/EFI/Linux/omarchy_linux-aurora.efi.new"
run --boot-image --firmware-pending "$tmp/state/firmware-pending"
[[ ! -e $tmp/state ]] || fail "a removed UKI staging records no firmware update"
pass "a failed run's vendorfw.new, Limine and UKI staging is removed first, and an unfinished firmware update recorded"

# asahi-fwupdate died after removing the live firmware: vendorfw.new is the only copy.
for live in gone emptied; do
  fresh_esp
  rm -rf "$esp/vendorfw" "$tmp/state"
  [[ $live == gone ]] || mkdir "$esp/vendorfw"
  mkdir "$esp/vendorfw.new"
  mib "$esp/vendorfw.new/firmware.cpio" 30
  bash "$space" --esp "$esp" --firmware --print-need >/dev/null
  [[ -s $esp/vendorfw.new/firmware.cpio ]] || fail "--print-need moves nothing"
  run --pacman --firmware-pending "$tmp/state/firmware-pending" <<<'aurora-fwextract'
  (( status == 0 )) && [[ $(stat -c %s "$esp/vendorfw/firmware.cpio") == $(( 30 << 20 )) && ! -e $esp/vendorfw.new && -e $tmp/state/firmware-pending ]] ||
    fail "the only firmware copy takes the place of a live one that is $live, and stays pending" "$(<"$tmp/err")"
done
fresh_esp
rm -rf "$esp/vendorfw"/* "$tmp/state"
mkdir "$esp/vendorfw.new"
: >"$esp/vendorfw.new/firmware.cpio"
run --pacman --firmware-pending "$tmp/state/firmware-pending" <<<'aurora-fwextract'
[[ -d $esp/vendorfw && ! -e $esp/vendorfw.new ]] || fail "an empty staging copy is not firmware"
fresh_esp
rm -rf "$esp/vendorfw"
mkdir "$esp/vendorfw.new"
mib "$esp/vendorfw.new/firmware.cpio" 30
run --pacman --firmware-pending /dev/null/firmware-pending <<<'aurora-fwextract'
(( status == 1 )) && [[ -s $esp/vendorfw.new/firmware.cpio ]] || fail "firmware whose unfinished update cannot be recorded is not touched" "$(<"$tmp/err")"
pass "a vendorfw.new that is the only firmware copy is kept and put in place"

# A missing UKI is sized by its kernel and initramfs, not by the loader left on the ESP.
export OMARCHY_MAC_BOOT_DIR=$tmp/boot
fresh_esp
mkdir "$tmp/boot"
mib "$tmp/boot/vmlinuz-linux-aurora" 33
mib "$tmp/boot/initramfs-linux-aurora.img" 25
rm "$esp/EFI/Linux/omarchy_linux-aurora.efi"
loader=$(du -sk "$esp/EFI/BOOT/BOOTAA64.EFI" | cut -f1)
parts=$(( $(du -sk "$tmp/boot/vmlinuz-linux-aurora" | cut -f1) + $(du -sk "$tmp/boot/initramfs-linux-aurora.img" | cut -f1) ))
[[ $(TEST_LIMINE=1 bash "$space" --esp "$esp" --boot-image --print-need) == $(( parts + parts / 10 + 8192 )) ]] || fail "a missing UKI needs its kernel's and initramfs's size"
rm "$tmp/boot/initramfs-linux-aurora.img"
[[ $(TEST_LIMINE=1 bash "$space" --esp "$esp" --boot-image --print-need) == $(( 65536 + 65536 / 10 + 8192 )) ]] || fail "a missing UKI that cannot be measured counts 64 MiB"
[[ $(bash "$space" --esp "$esp" --boot-image --print-need) == $(( loader + loader / 10 + 8192 )) ]] || fail "a GRUB Mac has no UKI to size"
TEST_ESP_FREE=$((50 << 10)) TEST_LIMINE=1 run --boot-image
(( status == 1 )) && grep -Fq "in place of the missing EFI/Linux/omarchy_linux-aurora.efi" "$tmp/err" && ! grep -Fq "No package was changed" "$tmp/err" ||
  fail "a missing UKI without room is refused" "$(<"$tmp/err")"
pass "a missing UKI is sized by what it is built from"

# A Mac from before limine-esp-limit, its snapshots filling a 499 MiB ESP to the old 85%: its first
# update with the hook sets the limit, has limine-snapper-sync drop the oldest entries, and goes on.
cat >"$tmp/bin/df" <<'SH'
#!/bin/bash
free=$TEST_ESP_FREE
[[ -z ${TEST_ESP_USED_FILE:-} ]] || free=$(( TEST_ESP_SIZE - $(<"$TEST_ESP_USED_FILE") ))
printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/nvme0n1p4 %s 0 %s 0%% %s\n' "$TEST_ESP_SIZE" "$free" "${@: -1}"
SH
# limine-snapper-sync's auto-prune: drops oldest snapshotEntries[0] from snapshots.json first
# while (used + 1 byte) exceeds LIMIT_USAGE_PERCENT, deleting images no remaining entry uses.
cat >"$tmp/bin/limine-snapper-sync" <<'SH'
#!/bin/bash
echo sync >>"$TEST_SYNCS"
[[ -z ${TEST_SYNC_FAILS:-} ]] || exit 1
grep -Fxq MAX_SNAPSHOT_ENTRIES=auto "$OMARCHY_LIMINE_DEFAULT" || exit 0
percent=$(sed -n 's/^LIMIT_USAGE_PERCENT=//p' "$OMARCHY_LIMINE_DEFAULT")
python3 - "$TEST_HISTORY" "$TEST_ESP_USED_FILE" "$TEST_ESP_SIZE" "$percent" <<'PY'
import json, os, subprocess, sys

history, used_file, size_kib, percent = sys.argv[1], sys.argv[2], int(sys.argv[3]), float(sys.argv[4])
manifest_path = os.path.join(history, "snapshots.json")
entries = []
if os.path.isfile(manifest_path):
    with open(manifest_path, "r", encoding="utf-8") as fh:
        data = json.load(fh)
    entries = data.get("snapshotEntries") or []
else:
    data = {"snapshotEntries": entries}

def entry_files(entry):
    out = set()
    def walk(kernels):
        for k in kernels or []:
            for img in k.get("imageDetails") or []:
                name = img.get("fileHashName")
                if name:
                    out.add(name)
            walk(k.get("subKernels"))
    walk(entry.get("kernelEntries"))
    return out

def kib(path):
    return int(subprocess.check_output(["du", "-sk", path]).split()[0])

used = int(open(used_file).read().strip())
while entries and (used * 1024 + 1) * 100 > percent * size_kib * 1024:
    dropped = entry_files(entries.pop(0))
    kept = set()
    for e in entries:
        kept |= entry_files(e)
    for name in dropped - kept:
        p = os.path.join(history, name)
        if os.path.isfile(p):
            used -= kib(p)
            os.remove(p)

open(used_file, "w").write(f"{max(used, 0)}\n")
if os.path.isfile(manifest_path):
    data["snapshotEntries"] = entries
    with open(manifest_path, "w", encoding="utf-8") as fh:
        json.dump(data, fh)
PY
SH
chmod +x "$tmp/bin"/*
echo 0123456789abcdef >"$tmp/machine-id"
history=$esp/0123456789abcdef/limine_history
export TEST_SYNCS=$tmp/syncs TEST_HISTORY=$history OMARCHY_LIMINE_DEFAULT=$tmp/limine OMARCHY_LIMINE_ESP_LIMIT=$limit OMARCHY_MACHINE_ID=$tmp/machine-id
write_manifest() {
  python3 - "$history/snapshots.json" "$@" <<'PY'
import json, sys

path = sys.argv[1]
entries = []
for idx, spec in enumerate(sys.argv[2:], start=1):
    images = [{"fileHashName": name} for name in spec.split(",") if name]
    entries.append({
        "snapperID": {"snapshotID": idx},
        "kernelEntries": [{"kernelVersion": "linux-aurora", "imageDetails": images}],
    })
with open(path, "w", encoding="utf-8") as fh:
    json.dump({"snapshotEntries": entries}, fh)
PY
}
near_limit() {
  local snapshot files=()
  fresh_esp
  mib "$esp/EFI/Linux/omarchy_linux-aurora.efi" 64
  mkdir -p "$history"
  for (( snapshot = 1; snapshot <= ${1:-3}; snapshot++ )); do
    mib "$history/omarchy_linux-aurora.efi_sha256_$snapshot" 64
    files+=("omarchy_linux-aurora.efi_sha256_$snapshot")
  done
  write_manifest "${files[@]}"
  printf 'ESP_PATH="/boot/efi"\n' >"$tmp/limine"
  echo $(( TEST_ESP_SIZE * 85 / 100 )) >"$tmp/used"
  : >"$tmp/syncs"
}
snapshots() {
  local f
  for f in "$history"/*.efi*; do
    [[ -f $f ]] || continue
    printf 'uki_%s ' "${f##*_}"
  done
}
kernel_update() { PATH="$tmp/bin:$ROOT/bin:$PATH" TEST_LIMINE=1 TEST_ESP_USED_FILE=$tmp/used run --pacman <<<'usr/lib/modules/7.3.0-1-1-ARCH/vmlinuz'; }
near_limit
kernel_update
(( status == 0 )) || fail "the first kernel update on a Mac at the old 85% limit goes on" "$(<"$tmp/err")"
[[ $(snapshots) == "uki_2 uki_3 " && $(wc -l <"$tmp/syncs") == 1 ]] || fail "only the oldest snapshot entries go" "$(snapshots)"
grep -Fxq MAX_SNAPSHOT_ENTRIES=auto "$tmp/limine" || fail "the limit is set" "$(<"$tmp/limine")"
: >"$tmp/syncs"
kernel_update
(( status == 0 )) && [[ ! -s $tmp/syncs && $(snapshots) == "uki_2 uki_3 " ]] || fail "an update with room trims nothing"
near_limit
echo 'LIMIT_USAGE_PERCENT=85' >>"$tmp/limine"
kernel_update
(( status == 1 )) && [[ $(snapshots) == "uki_1 uki_2 uki_3 " && ! -s $tmp/syncs ]] && ! grep -Fq MAX_SNAPSHOT_ENTRIES "$tmp/limine" ||
  fail "an owner's own limit is kept, and the update refused" "$(<"$tmp/err")"
near_limit
PATH="$tmp/bin:$ROOT/bin:$PATH" bash "$limit" "$tmp/limine" "$esp"
echo 'LIMIT_USAGE_PERCENT=40' >>"$tmp/limine"
kernel_update
(( status == 1 )) && [[ ! -s $tmp/syncs ]] || fail "an owner's limit added after the block trims nothing" "$(<"$tmp/err")"
# An owner comment splitting the managed block + custom LIMIT_USAGE_PERCENT must NOT authorize pruning.
near_limit
cat >"$tmp/limine" <<'EOF'
ESP_PATH="/boot/efi"
# omarchy-mac-boot: snapshot boot entries leave room on the EFI system partition for firmware and boot image updates.
MAX_SNAPSHOT_ENTRIES=auto
# owner override below
LIMIT_USAGE_PERCENT=10
EOF
cp "$tmp/limine" "$tmp/limine.before"
kernel_update
(( status == 1 )) && [[ ! -s $tmp/syncs ]] && cmp -s "$tmp/limine" "$tmp/limine.before" ||
  fail "a split managed block with an owner LIMIT_USAGE_PERCENT is left alone and never triggers pruning" "$(<"$tmp/err")"
# An owner changing MAX_SNAPSHOT_ENTRIES=auto in place under the marker is also left alone.
near_limit
cat >"$tmp/limine" <<'EOF'
ESP_PATH="/boot/efi"
# omarchy-mac-boot: snapshot boot entries leave room on the EFI system partition for firmware and boot image updates.
MAX_SNAPSHOT_ENTRIES=5
LIMIT_USAGE_PERCENT=80
EOF
cp "$tmp/limine" "$tmp/limine.before"
kernel_update
(( status == 1 )) && [[ ! -s $tmp/syncs ]] && cmp -s "$tmp/limine" "$tmp/limine.before" ||
  fail "an owner edit to MAX_SNAPSHOT_ENTRIES under the marker is left alone" "$(<"$tmp/err")"
# Other files fill the ESP: trimming to the limit would take the newest entry, this update's way back.
near_limit 1
kernel_update
(( status == 1 )) && [[ ! -s $tmp/syncs && $(snapshots) == "uki_1 " ]] || fail "the newest snapshot entry is never trimmed" "$(snapshots)"
# An interrupted sync can leave an image that no snapshot entry owns.
near_limit 2
write_manifest "omarchy_linux-aurora.efi_sha256_2"
kernel_update
(( status == 1 )) && [[ ! -s $tmp/syncs && $(snapshots) == "uki_1 uki_2 " ]] ||
  fail "an unreferenced image never triggers pruning of the only rollback entry" "$(snapshots)"
# Two snapshot entries sharing the exact same UKI file: dropping the older entry frees 0 bytes, so never trim.
near_limit 1
write_manifest "omarchy_linux-aurora.efi_sha256_1" "omarchy_linux-aurora.efi_sha256_1"
kernel_update
(( status == 1 )) && [[ ! -s $tmp/syncs && $(snapshots) == "uki_1 " ]] || fail "snapshots sharing the newest UKI never trigger pruning" "$(snapshots)"
near_limit 2
echo $(( 490 << 10 )) >"$tmp/used"
kernel_update
(( status == 1 )) && [[ ! -s $tmp/syncs && $(snapshots) == "uki_1 uki_2 " ]] ||
  fail "keep older entries when freeing them cannot make the update fit" "$(snapshots)"
# Missing snapshots.json: never trim blindly without knowing which entry is newest.
near_limit 2
rm "$history/snapshots.json"
kernel_update
(( status == 1 )) && [[ ! -s $tmp/syncs ]] || fail "missing snapshots.json refuses to trim" "$(<"$tmp/err")"
near_limit
TEST_SYNC_FAILS=1 kernel_update
(( status == 1 )) && grep -Fq "could not be trimmed" "$tmp/err" && grep -Fq "No package was changed" "$tmp/err" || fail "a failed trim refuses the update" "$(<"$tmp/err")"
near_limit
TEST_LIMINE="" TEST_ESP_USED_FILE=$tmp/used run --pacman <<<'usr/lib/modules/7.3.0-1-1-ARCH/vmlinuz'
(( status == 1 )) && [[ ! -s $tmp/syncs ]] || fail "a GRUB Mac trims nothing"
unset OMARCHY_LIMINE_DEFAULT OMARCHY_LIMINE_ESP_LIMIT OMARCHY_MACHINE_ID
pass "the first update on a Mac near the old 85% limit trims the oldest snapshot entries instead of aborting"

TEST_ESP_FOUND="" run --firmware --boot-image
(( status == 0 )) || fail "a root without a mounted system ESP (an image build) passes"
pass "without a system ESP there is nothing to check"

# limine-esp-limit: the ESP less the firmware's room, as a percentage; at most limine-snapper-sync's 85.
fresh_esp
export TEST_ESP_SIZE=$((200 << 10))
printf 'TARGET_OS_NAME="Omarchy"\nESP_PATH="/boot/efi"\n' >"$tmp/limine"
reserve=$(bash "$space" --esp "$esp" --firmware --boot-image --print-need)
percent=$(( ((200 << 10) - reserve) * 100 / (200 << 10) ))
PATH="$ROOT/bin:$PATH" bash "$limit" "$tmp/limine" "$esp" || fail "limine-esp-limit succeeds"
[[ $(tail -n 2 "$tmp/limine") == "$(printf 'MAX_SNAPSHOT_ENTRIES=auto\nLIMIT_USAGE_PERCENT=%s' "$percent")" ]] || fail "the limit leaves the firmware's room" "$(cat "$tmp/limine")"
grep -Fxq 'ESP_PATH="/boot/efi"' "$tmp/limine" || fail "the rest of the defaults stay"
cp "$tmp/limine" "$tmp/limine.before"
PATH="$ROOT/bin:$PATH" bash "$limit" "$tmp/limine" "$esp"
cmp -s "$tmp/limine" "$tmp/limine.before" || fail "a second run changes nothing" "$(cat "$tmp/limine")"
mib "$esp/vendorfw/more.cpio" 60
PATH="$ROOT/bin:$PATH" bash "$limit" "$tmp/limine" "$esp"
reserve=$(bash "$space" --esp "$esp" --firmware --boot-image --print-need)
[[ $(grep -c '^LIMIT_USAGE_PERCENT=' "$tmp/limine") == 1 && $(tail -n 1 "$tmp/limine") == "LIMIT_USAGE_PERCENT=$(( ((200 << 10) - reserve) * 100 / (200 << 10) ))" ]] ||
  fail "a larger firmware moves the limit, once" "$(cat "$tmp/limine")"
TEST_ESP_SIZE=$((4 << 20)) TEST_ESP_FREE=$((3 << 20)) PATH="$ROOT/bin:$PATH" bash "$limit" "$tmp/limine" "$esp"
[[ $(tail -n 1 "$tmp/limine") == LIMIT_USAGE_PERCENT=85 ]] || fail "a large ESP keeps limine-snapper-sync's 85%" "$(cat "$tmp/limine")"
# An incomplete managed block followed by another setting must preserve that unrelated setting.
cat >"$tmp/limine" <<'EOF'
TARGET_OS_NAME="Omarchy"
# omarchy-mac-boot: snapshot boot entries leave room on the EFI system partition for firmware and boot image updates.
MAX_SNAPSHOT_ENTRIES=auto
ESP_PATH="/boot/efi"
EOF
TEST_ESP_SIZE=$((4 << 20)) TEST_ESP_FREE=$((3 << 20)) PATH="$ROOT/bin:$PATH" bash "$limit" "$tmp/limine" "$esp" ||
  fail "limine-esp-limit repairs an incomplete managed block"
grep -Fxq 'ESP_PATH="/boot/efi"' "$tmp/limine" && grep -Fxq 'LIMIT_USAGE_PERCENT=85' "$tmp/limine" ||
  fail "rewriting an incomplete managed block preserves unrelated settings" "$(cat "$tmp/limine")"
pass "snapshot kernels are limited to what leaves room for the next firmware and boot image"

for owner in 'LIMIT_USAGE_PERCENT=90' 'MAX_SNAPSHOT_ENTRIES=3' '  LIMIT_USAGE_PERCENT = 70'; do
  printf 'ESP_PATH="/boot/efi"\n%s\n' "$owner" >"$tmp/limine"
  cp "$tmp/limine" "$tmp/limine.before"
  PATH="$ROOT/bin:$PATH" bash "$limit" "$tmp/limine" "$esp"
  cmp -s "$tmp/limine" "$tmp/limine.before" || fail "an owner's $owner is kept" "$(cat "$tmp/limine")"
done
rm "$tmp/limine"
PATH="$ROOT/bin:$PATH" bash "$limit" "$tmp/limine" "$esp" && [[ ! -e $tmp/limine ]] || fail "a Mac without Limine defaults gets none"
pass "an owner's own snapshot limits, or a Mac without Limine, are left alone"

# M4 Pro (scottjones's real numbers): 499 MiB ESP, 64% bare (~317-319 MiB), 117 MiB vendorfw,
# 60 MiB live UKI + 60 MiB newest snapshot = 76% used (~377-379 MiB, ~120-122 MiB free).
# 1) limine-esp-limit (including from a repin scriptlet) must keep room for at least that one
#    newest snapshot entry plus 1 MiB headroom (76-77%, not 70%) so limine-snapper-sync never wipes it.
# 2) Both firmware and kernel updates fit alongside that single rollback entry.
# 3) With two snapshot entries (88% used), even when the manifest-newest entry has an OLDER mtime,
#    the hook trims only the manifest-oldest entry and keeps the manifest-newest entry.
# 4) Pre-snapshot (0 snapshots) on 64%-bare M4 Pro reserves room for 1 live UKI + 1 MiB headroom.
# 5) On an ESP whose bare usage + 1 snapshot exceeds 85% (e.g. 74% bare + 12% = 86.2%),
#    limine-esp-limit raises the floor above 85% (to 87%) so routine limine-snapper-sync keeps it.
export OMARCHY_LIMINE_DEFAULT=$tmp/limine OMARCHY_LIMINE_ESP_LIMIT=$limit OMARCHY_MACHINE_ID=$tmp/machine-id
export TEST_ESP_SIZE=$((499 << 10))
fresh_esp
mib "$esp/vendorfw/firmware.cpio" 117
mib "$esp/EFI/Linux/omarchy_linux-aurora.efi" 60
mkdir -p "$history"
mib "$history/omarchy_linux-aurora.efi_sha256_1" 60
write_manifest "omarchy_linux-aurora.efi_sha256_1"
printf 'ESP_PATH="/boot/efi"\n' >"$tmp/limine"
echo $(( 377 << 10 )) >"$tmp/used" # 122 MiB free (~75.6% used; bare 317 MiB + 60 MiB snapshot)
: >"$tmp/syncs"
PATH="$tmp/bin:$ROOT/bin:$PATH" TEST_ESP_USED_FILE=$tmp/used bash "$limit" "$tmp/limine" "$esp" || fail "limine-esp-limit runs on M4 Pro"
m4_percent=$(sed -n 's/^LIMIT_USAGE_PERCENT=//p' "$tmp/limine")
(( m4_percent >= 76 && m4_percent <= 85 )) || fail "M4 Pro limit leaves room for the newest snapshot entry" "got $m4_percent%"
PATH="$tmp/bin:$ROOT/bin:$PATH" TEST_LIMINE=1 TEST_ESP_USED_FILE=$tmp/used run --pacman <<<$'aurora-fwextract\nusr/lib/modules/7.3.0-6-1-ARCH/vmlinuz'
(( status == 0 )) && [[ ! -s $tmp/syncs && $(snapshots) == "uki_1 " ]] || fail "M4 Pro firmware+kernel update succeeds with 1 snapshot entry kept" "$(<"$tmp/err")"

# With 2 snapshot entries on M4 Pro (437 MiB used = 87.6%, 62 MiB free), where the manifest-newest
# entry (uki_a) has an OLDER mtime and alphabetically sorts BEFORE the older entry (uki_z):
# manifest order still wins, trimming uki_z and keeping uki_a.
rm -rf "$history"
mkdir -p "$history"
mib "$history/omarchy_linux-aurora.efi_sha256_z" 60
mib "$history/omarchy_linux-aurora.efi_sha256_a" 60
touch -t 202612020000 "$history/omarchy_linux-aurora.efi_sha256_z"
touch -t 202612010000 "$history/omarchy_linux-aurora.efi_sha256_a"
write_manifest "omarchy_linux-aurora.efi_sha256_z" "omarchy_linux-aurora.efi_sha256_a"
echo $(( 437 << 10 )) >"$tmp/used"
printf 'ESP_PATH="/boot/efi"\n' >"$tmp/limine"
: >"$tmp/syncs"
PATH="$tmp/bin:$ROOT/bin:$PATH" TEST_LIMINE=1 TEST_ESP_USED_FILE=$tmp/used run --pacman <<<$'aurora-fwextract\nusr/lib/modules/7.3.0-6-1-ARCH/vmlinuz'
(( status == 0 )) && [[ $(wc -l <"$tmp/syncs") == 1 && $(snapshots) == "uki_a " ]] || fail "M4 Pro trims by manifest order and keeps the manifest-newest rollback entry" "$(snapshots) / $(<"$tmp/err")"

# Even before any snapshot exists (fresh install / repin on a 64%-bare M4 Pro), limine-esp-limit reserves room for 1 UKI + 1 MiB.
rm -rf "$history"
echo $(( 319 << 10 )) >"$tmp/used"
printf 'ESP_PATH="/boot/efi"\n' >"$tmp/limine"
PATH="$tmp/bin:$ROOT/bin:$PATH" TEST_ESP_USED_FILE=$tmp/used bash "$limit" "$tmp/limine" "$esp" || fail "limine-esp-limit runs before snapshots exist"
m4_pre_percent=$(sed -n 's/^LIMIT_USAGE_PERCENT=//p' "$tmp/limine")
(( m4_pre_percent == 77 )) || fail "pre-snapshot limit leaves room for 1 snapshot UKI + 1 MiB on M4 Pro" "got $m4_pre_percent%"

# Tighter ESP (70% bare = 350 MiB + 1 snapshot 60 MiB = 410 MiB = 82.2%, 89 MiB free):
# limine-esp-limit keeps room for that 1 snapshot + 1 MiB (83%), kernel update (74 MiB) passes, firmware (121 MiB) refuses cleanly without trimming it.
mkdir -p "$history"
mib "$history/omarchy_linux-aurora.efi_sha256_1" 60
write_manifest "omarchy_linux-aurora.efi_sha256_1"
echo $(( 410 << 10 )) >"$tmp/used"
printf 'ESP_PATH="/boot/efi"\n' >"$tmp/limine"
: >"$tmp/syncs"
PATH="$tmp/bin:$ROOT/bin:$PATH" TEST_ESP_USED_FILE=$tmp/used bash "$limit" "$tmp/limine" "$esp"
tight_percent=$(sed -n 's/^LIMIT_USAGE_PERCENT=//p' "$tmp/limine")
(( tight_percent == 83 )) || fail "tight ESP limit keeps the sole snapshot entry at 83%" "got $tight_percent%"
PATH="$tmp/bin:$ROOT/bin:$PATH" TEST_LIMINE=1 TEST_ESP_USED_FILE=$tmp/used run --pacman <<<'usr/lib/modules/7.3.0-6-1-ARCH/vmlinuz'
(( status == 0 )) && [[ ! -s $tmp/syncs && $(snapshots) == "uki_1 " ]] || fail "kernel update still fits on an 82%-full ESP" "$(<"$tmp/err")"
PATH="$tmp/bin:$ROOT/bin:$PATH" TEST_LIMINE=1 TEST_ESP_USED_FILE=$tmp/used run --pacman <<<'aurora-fwextract'
(( status == 1 )) && [[ ! -s $tmp/syncs && $(snapshots) == "uki_1 " ]] || fail "firmware update refuses cleanly without deleting the sole rollback entry" "$(snapshots) / $(<"$tmp/err")"

# Over-85% ESP (74% bare = 370 MiB + 1 snapshot 60 MiB = 430 MiB = 86.2%):
# limine-esp-limit raises LIMIT_USAGE_PERCENT to 87% (>85%) so routine limine-snapper-sync never wipes the sole rollback entry.
echo $(( 430 << 10 )) >"$tmp/used"
printf 'ESP_PATH="/boot/efi"\n' >"$tmp/limine"
PATH="$tmp/bin:$ROOT/bin:$PATH" TEST_ESP_USED_FILE=$tmp/used bash "$limit" "$tmp/limine" "$esp"
over85_percent=$(sed -n 's/^LIMIT_USAGE_PERCENT=//p' "$tmp/limine")
(( over85_percent == 87 )) || fail "over-85% ESP floor protects the sole rollback entry at 87%" "got $over85_percent%"
PATH="$tmp/bin:$ROOT/bin:$PATH" TEST_ESP_USED_FILE=$tmp/used "$tmp/bin/limine-snapper-sync"
[[ $(snapshots) == "uki_1 " ]] || fail "routine limine-snapper-sync keeps the sole rollback entry above 85%" "$(snapshots)"
unset OMARCHY_LIMINE_DEFAULT OMARCHY_LIMINE_ESP_LIMIT OMARCHY_MACHINE_ID
pass "M4 Pro reserve sizing and newest-entry floor keep at least one rollback entry"

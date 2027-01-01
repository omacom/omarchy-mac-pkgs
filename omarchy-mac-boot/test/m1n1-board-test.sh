#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"

# setup/m1n1-board.sh rebuilds both stage 2 images on a T8132 image's first boot, and nowhere else.
# omarchy-mac-stage2-retry.service runs it again at each start until one rebuild finishes.
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin" "$work/run" "$work/boot" "$work/esp/m1n1"
images=$work/esp/m1n1
pending=$work/boot/stage2-pending

# Every step that touches the disk goes through sudo: log it, and fail the ones FAILS matches.
# A live image must be whole at each step, and replaced only after a flush.
cat >"$work/bin/sudo" <<SH
#!/bin/bash
for image in "$images/boot.bin" "$images/boot-ctxr.bin"; do
  [[ ! -e \$image || \$(<"\$image") == @(old|new) ]] || echo "TORN before \$*" >>"$work/ran"
done
if [[ \$1 == "mv" && \$4 == *.bin ]] && ! grep -Fxq "sync \$3" "$work/ran"; then echo "UNFLUSHED \$*" >>"$work/ran"; fi
echo "\$*" >>"$work/ran"
[[ -z \${FAILS:-} || "\$*" != \$FAILS ]] || exit 1
if [[ \$1 == "cp" && \$2 == "--preserve=timestamps" && \${SPACE:-} == "partial" ]]; then
  echo partial >"\${!#}"
  exit 1
fi
if [[ \$1 == "cp" && \$2 == "-f" && \${SPACE:-} == "tight" && -e "$images/boot.bin.old" ]]; then
  echo "No space left on device" >&2
  exit 1
fi
# A tight ESP has room for one replacement copy at a time.
if [[ \$1 == cp && \${!#} == "$images/.stage2-rebuild.boot.bin" && -e "$images/.stage2-rebuild.boot-ctxr.bin" ]]; then
  echo "No space left on device" >&2
  exit 1
fi
exec "\$@"
SH
cat >"$work/bin/omarchy-hw-apple-silicon" <<'SH'
#!/bin/bash
[[ -z ${NOT_APPLE:-} ]]
SH
cat >"$work/bin/systemd-detect-virt" <<'SH'
#!/bin/bash
[[ $* == "--quiet --chroot" && -n ${IN_CHROOT:-} ]]
SH
cat >"$work/bin/omarchy-mac-esp" <<SH
#!/bin/bash
echo "$work/esp"
SH
cat >"$work/bin/sync" <<'SH'
#!/bin/bash
SH
# As the stock command: a staged file, then a rename onto the path it is given.
stock_update_m1n1() {
  cat >"$work/bin/update-m1n1" <<'SH'
#!/bin/bash
case ${BUILD:-new} in
  none) exit 0 ;;
  empty) : >"$1.new" ;;
  large) truncate -s $((16 * 1024 * 1024 + 1)) "$1.new" ;;
  *) echo "${BUILD:-new}" >"$1.new" ;;
esac
mv -f "$1.new" "$1"
SH
  chmod +x "$work/bin/update-m1n1"
}
stock_update_m1n1
chmod +x "$work/bin/"*
compatible() { printf '%s\0' "$@" >"$work/compatible"; }
old_images() {
  echo old >"$images/boot.bin"
  echo old >"$images/boot-ctxr.bin"
}
run() {
  : >"$work/ran"
  env PATH="$work/bin:$PATH" OMARCHY_SYSTEMD_RUN="$work/run" OMARCHY_DEVICE_TREE_COMPATIBLE="$work/compatible" \
    OMARCHY_MAC_STAGE2_PENDING="$pending" OMARCHY_MAC_UPDATE_M1N1_CONFIG="$work/config" "$@" >"$work/out" 2>&1
}
leaf() {
  run OMARCHY_IMAGE_BOOT_REBUILD="$work/rebuild" "$@" \
    bash -euo pipefail -c 'source "$1" || exit 1; echo finished' _ "$ROOT/setup/m1n1-board.sh" ||
    fail 'the leaf never fails setup-boot' "$(cat "$work/out")"
  grep -Fxq finished "$work/out" || fail 'the leaf returns to setup-boot' "$(cat "$work/out")"
  if grep -E 'TORN|UNFLUSHED' "$work/ran"; then fail 'a live image is only ever replaced by a flushed, whole one'; fi
}
retry() { leaf OMARCHY_IMAGE_BOOT_REBUILD= OMARCHY_MAC_STAGE2_RETRY=1 "$@"; }
rebuilt() { [[ $(<"$images/boot.bin") == new && $(<"$images/boot-ctxr.bin") == new ]]; }
untouched() { [[ ! -s $work/ran && ! -e $pending && $(<"$images/boot.bin") == old && $(<"$images/boot-ctxr.bin") == old ]]; }

compatible apple,j604 apple,t8132 apple,arm-platform
old_images
leaf
rebuilt || fail 'a T8132 first boot rebuilds both images' "$(cat "$work/out")"
awk -v images="$images" '
  $1 == "cp" && $NF == images "/.stage2-rebuild.backup" { copy = NR }
  $1 == "sync" { flushed[$2] = NR }
  $1 == "mv" && $4 ~ /\.old$/ {
    if (flushed[$3] <= copy) exit 1
    renamed[$4] = NR
  }
  $1 == "mv" && $4 ~ /\.bin$/ {
    if (!renamed[$4 ".old"] || flushed[images] <= renamed[$4 ".old"]) exit 1
    checked++
  }
  END { if (checked != 2) exit 1 }
' "$work/ran" || fail 'each backup and its directory entry are flushed before the live image changes' "$(cat "$work/ran")"
[[ $(head -n 2 "$work/ran") == "touch $pending"$'\n'"sync $pending $work/boot" ]] || fail 'the marker is on disk before anything else' "$(cat "$work/ran")"
[[ $(tail -n 3 "$work/ran" | head -n 1) == "sync $images" ]] || fail 'the last replacement is flushed before the marker goes' "$(cat "$work/ran")"
[[ ! -e $pending ]] || fail 'a finished rebuild leaves nothing to retry'
[[ $(<"$images/boot-ctxr.bin.old") == old && $(find "$images" -name '.stage2*') == "" ]] || fail 'the previous image is kept and the staged one is not'
grep -Fq 'rebuilt m1n1 stage 2' "$work/out" || fail 'the log says it was rebuilt' "$(cat "$work/out")"
pass 'a T8132 rebuilds both stage 2 images on an image first boot'

old_images
for skip in OMARCHY_IMAGE_BOOT_REBUILD= OMARCHY_MAC_IMAGE_BUILD=1 NOT_APPLE=1 IN_CHROOT=1 "OMARCHY_SYSTEMD_RUN=$work/none" "OMARCHY_DEVICE_TREE_COMPATIBLE=$work/none"; do
  leaf "$skip"
  untouched || fail "nothing is rebuilt or marked with $skip" "$(cat "$work/ran")"
done
for soc in t8103 t8122 t8140 t6040 t81321; do
  compatible apple,jtest "apple,$soc" apple,arm-platform
  leaf
  untouched || fail "nothing is rebuilt on $soc" "$(cat "$work/ran")"
  retry
  untouched || fail "a retry does nothing on $soc" "$(cat "$work/ran")"
done
pass 'later setups, image builds, chroots and every other chip are left alone'

# Each failure is reported, leaves whole images and the marker; the retry that finishes removes it.
compatible apple,j604 apple,t8132
for failure in 'omarchy-mac-esp' 'update-m1n1 *' 'stat *' 'cp -f *boot.bin' 'sync *.stage2-rebuild.boot.bin' 'sync *.stage2-rebuild' 'sync -f *' "sync $images" 'mv *boot.bin' 'mv *boot-ctxr.bin'; do
  old_images
  leaf FAILS="$failure"
  [[ -e $pending ]] || fail "a first boot that fails at '$failure' is retried"
  grep -Fq 'The next start tries again' "$work/out" || fail "a failure at '$failure' is reported" "$(cat "$work/out")"
  retry FAILS="$failure"
  [[ -e $pending ]] || fail "a retry that fails at '$failure' is retried again"
  retry
  rebuilt && [[ ! -e $pending ]] || fail "the retry after '$failure' finishes and stops" "$(cat "$work/out")"
  [[ $(<"$images/boot.bin.old") == old && $(<"$images/boot-ctxr.bin.old") == old ]] || fail "the retry after '$failure' keeps the image that last booted"
done
pass 'a failed rebuild is retried until one finishes'

retry
if grep -q '^mv ' "$work/ran"; then fail 'matching images are not replaced again'; fi
for name in boot.bin boot-ctxr.bin; do
  grep -Fxq "sync $images/$name" "$work/ran" || fail "a retry flushes a matching $name"
done
old_images
leaf SPACE=partial
rebuilt && [[ ! -e $pending && -z $(find "$images" -name '.stage2*') ]] || fail 'partial backups are discarded'
[[ $(<"$images/boot.bin.old") == "old" && $(<"$images/boot-ctxr.bin.old") == "old" ]] || fail 'partial backups never replace good ones'
old_images
rm -f "$images/boot.bin.old" "$images/boot-ctxr.bin.old"
touch "$images/.stage2-rebuild.boot-ctxr.bin"
leaf SPACE=tight
rebuilt && [[ ! -e $pending && -s $images/boot.bin.old ]] || fail 'a completed backup cannot crowd out either replacement' "$(cat "$work/out")"
pass 'backups cannot block the rebuild on a tight ESP'

for name in boot.bin boot-ctxr.bin; do
  old_images
  rm -f "$images/$name.old"
  leaf FAILS="mv *$name.old"
  [[ -e $pending && $(<"$images/$name") == "old" ]] || fail "a failed backup rename leaves $name in place"
  retry
  rebuilt && [[ ! -e $pending && $(<"$images/$name.old") == "old" ]] || fail "the retry preserves $name.old"
done
pass 'the backup is in place before the live image is replaced'

for build in none empty large; do
  old_images
  leaf BUILD="$build"
  [[ -e $pending && $(<"$images/boot.bin") == old && $(<"$images/boot-ctxr.bin") == old ]] || fail "a build that is $build replaces nothing" "$(cat "$work/out")"
done
echo 'TARGET=/boot/efi/m1n1/boot.bin' >"$work/fragment"
for setting in 'TARGET=/boot/efi/m1n1/boot.bin' ": \${TARGET:=/boot/efi/m1n1/boot.bin}" ". $work/fragment" 'M1N1_UPDATE_DISABLED=1' \
  'if [ "${OMARCHY_DTB_MACHINE:-1}" != 0 ]; then TARGET=/boot/efi/m1n1/boot-ctxr.bin; fi'; do
  echo "$setting" >"$work/config"
  old_images
  leaf
  if grep -q '^update-m1n1' "$work/ran"; then fail "nothing is built with $setting" "$(cat "$work/ran")"; fi
  [[ -e $pending ]] && grep -Eq 'sets (TARGET|M1N1_UPDATE_DISABLED)' "$work/out" || fail "$setting is reported and retried" "$(cat "$work/out")"
  grep -Fq '/etc/omarchy-mac-boot/owner-boot-chain' "$work/out" || fail "$setting names the owner-managed option"
done
echo 'exit 0' >"$work/config"
leaf
[[ -e $pending ]] && ! grep -q '^update-m1n1' "$work/ran" || fail 'an incomplete configuration probe stops the rebuild'
grep -Fq "could not read $work/config" "$work/out" || fail 'the log identifies the unreadable configuration' "$(cat "$work/out")"
printf 'TARGET=""\nM1N1_UPDATE_DISABLED=\n# TARGET=/x\n' >"$work/config"
leaf
rebuilt && [[ ! -e $pending ]] || fail 'empty settings do not stop the rebuild' "$(cat "$work/out")"
rm -f "$work/config"
pass 'an image that is missing, empty or over 16 MiB replaces nothing'

rm -f "$pending"
leaf FAILS='touch *'
rebuilt && grep -Fq 'may not be retried' "$work/out" || fail 'a rebuild goes on without its marker' "$(cat "$work/out")"
for failure in 'touch *' "sync $pending $work/boot"; do
  leaf FAILS="$failure" BUILD=none
  if grep -Fq 'The next start tries again' "$work/out"; then fail "a failed $failure cannot promise a retry" "$(cat "$work/out")"; fi
  grep -Fq 'sudo update-m1n1' "$work/out" && grep -Fq 'sudo /usr/share/libalpm/scripts/omarchy-mac-boot-ctxr' "$work/out" ||
    fail 'a failed rebuild without a saved marker gives both recovery commands' "$(cat "$work/out")"
done
[[ -e $pending ]] || fail 'a failed flush leaves the marker available for retry'
old_images
rm -f "$images/boot-ctxr.bin"
leaf
[[ $(<"$images/boot.bin") == new && ! -e $images/boot-ctxr.bin ]] || fail 'a Mac without boot-ctxr.bin gets none'
rm -f "$images/boot.bin"
leaf
[[ $(<"$images/boot.bin") == new ]] || fail 'a missing boot.bin is written, as update-m1n1 does'
pass 'a marker that cannot be saved does not stop the rebuild'

printf '#!/bin/bash\n# AURORA_BOOTCHAIN\n[[ $# == 0 ]]\n' >"$work/bin/update-m1n1"
leaf
[[ ! -e $pending ]] && ! grep -q '^mv' "$work/ran" || fail "Aurora's update-m1n1 replaces the images itself" "$(cat "$work/ran")"
echo 'M1N1_UPDATE_DISABLED=1' >"$work/config"
leaf
[[ -e $pending ]] || fail "Aurora's update-m1n1, turned off, does not count as a rebuild"
rm -f "$work/config"
stock_update_m1n1
pass "Aurora's update-m1n1 keeps its own replacement"

stage=$work/stage
bash "$ROOT/install" "$stage"
units=$stage/usr/lib/systemd
service=$units/system/omarchy-mac-stage2-retry.service
notice=$units/user/omarchy-mac-stage2-notice.service
install -Dm755 /dev/null "$stage/bin/bash"
printf '[Unit]\nDescription=Fixture system initialization\nDefaultDependencies=no\n' >"$units/system/sysinit.target"
# systemd-analyze does not support --user with --root. Load both directories from the staged package.
SYSTEMD_UNIT_PATH=/usr/lib/systemd/system:/usr/lib/systemd/user \
  systemd-analyze verify --root="$stage" --recursive-errors=yes "${service##*/}" "${notice##*/}"
pass 'systemd accepts the installed retry and notice units'

unit_command() { sed -n "s/^$1=.* -c '\\(.*\\)'$/\\1/p" "$2"; }
for unit in "$service" "$notice"; do
  for condition in /boot/.omarchy-mac-stage2-pending '!/boot/.omarchy-mac-rolled-back' '!/etc/omarchy-mac-boot/owner-boot-chain'; do
    grep -Fxq "ConditionPathExists=$condition" "$unit" || fail "${unit##*/} starts only with $condition"
  done
  check=$(unit_command ExecCondition "$unit")
  check=${check//\/proc\/device-tree\/compatible/$work/compatible}
  check=${check//\/proc\/cmdline/$work/cmdline}
  [[ -n $check ]] || fail "${unit##*/} has a check"
  echo 'root=UUID=1 rootflags=subvol=@ quiet' >"$work/cmdline"
  compatible apple,j604 apple,t8132
  bash -c "$check" || fail "${unit##*/} runs on a T8132"
  echo 'root=UUID=1 rootflags=subvol=/@/.snapshots/12/snapshot quiet' >"$work/cmdline"
  if bash -c "$check"; then fail "${unit##*/} skips a booted snapshot"; fi
  echo 'root=UUID=1 rootflags=subvol=@ quiet' >"$work/cmdline"
  compatible apple,j614s apple,t6040
  if bash -c "$check"; then fail "${unit##*/} skips every other chip"; fi
done
grep -Fq ':-/boot/.omarchy-mac-stage2-pending}' "$ROOT/setup/m1n1-board.sh" || fail 'the leaf and the units name the same marker'
grep -Fxq 'Before=systemd-user-sessions.service omarchy-provision-hardware.service' "$service" || fail 'the retry finishes before anyone can log in and update'
[[ $(readlink "$units/system/multi-user.target.wants/${service##*/}") == "../${service##*/}" ]] || fail 'each start pulls the retry in'
[[ $(readlink "$units/user/graphical-session.target.wants/${notice##*/}") == "../${notice##*/}" ]] || fail 'each login pulls the notice in'
pass 'the retry and the notice run only on a T8132 with an unfinished rebuild'

# The unit's own command, with its two paths pointed at the fixture.
compatible apple,j604 apple,t8132
command=$(unit_command ExecStart "$service")
[[ -n $command ]] || fail 'the retry unit has a command'
command=${command//\/usr\/lib\/omarchy-mac\/boot/$ROOT}
command=${command//\/boot\/.omarchy-mac-stage2-pending/$pending}
read -ra settings < <(sed -n 's/^Environment=//p' "$service")
old_images
touch "$pending"
if run "${settings[@]}" FAILS='update-m1n1 *' bash -euo pipefail -c "$command"; then fail 'a retry that did not finish fails its unit'; fi
run "${settings[@]}" bash -euo pipefail -c "$command" && rebuilt && [[ ! -e $pending ]] || fail 'a retry that finishes passes' "$(cat "$work/out")"
pass 'the retry unit runs the rebuild and reports whether it finished'

cat >"$work/bin/omarchy-notification-wait" <<'SH'
#!/bin/bash
[[ -z ${NO_SERVER:-} ]]
SH
cat >"$work/bin/omarchy-notification-send" <<SH
#!/bin/bash
printf '%s\n' "\$@" >>"$work/sent"
SH
chmod +x "$work/bin/"*
run NO_SERVER=1 bash "$ROOT/files/usr/lib/omarchy/mac-boot/stage2-notice" && [[ ! -e $work/sent ]] || fail 'without a notification server nothing is sent and nothing fails'
run bash "$ROOT/files/usr/lib/omarchy/mac-boot/stage2-notice" && grep -Fq 'tries again each time the Mac starts' "$work/sent" || fail 'the owner is told that it tries again'
pass 'the owner is told at login while the rebuild is unfinished'

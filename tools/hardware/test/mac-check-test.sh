#!/bin/bash

set -euo pipefail

source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/base-test.sh"

require_command jq
if (( $(bash -c 'echo "${BASH_VERSINFO[0]}"') < 5 )); then
  pass "mac-check runs on the Mac's bash 5; skipping under an older bash"
  exit 0
fi

test_tmp=$(mktemp -d)
trap 'rm -rf "$test_tmp"' EXIT

stub_bin="$test_tmp/bin"
fixture="$test_tmp/fixture"
kver=7.1.12-2-7-ARCH
uid=$(id -u)
mkdir -p "$stub_bin"

# A healthy M2 Max: Aurora kernel, Limine, a logged-in session.
make_fixture() {
  rm -rf "$fixture"
  local root=$fixture
  mkdir -p "$root/proc/device-tree" "$root/proc/asound" "$root/usr/lib/modules/$kver" "$root/var/lib/omarchy" \
    "$root/run/user/$uid/hypr/instance1" "$root/boot/efi/EFI/Linux" "$root/boot/efi/m1n1" "$root/.snapshots"
  printf 'apple,j416c\0apple,t6021\0apple,arm-platform\0' >"$root/proc/device-tree/compatible"
  printf 'Apple MacBook Pro (16-inch, M2 Max, 2023)\0' >"$root/proc/device-tree/model"
  printf ' 0 [AppleJ416HPAI  ]: aop_audio - MacBook Pro J416 HPAI\n                      MacBook Pro J416 High-Power Audio Interface\n 1 [AppleJ416      ]: macaudio - MacBook Pro J416\n                      MacBook Pro J416\n' >"$root/proc/asound/cards"
  printf 'cpu 1 2 3\nbtime 1790289337\n' >"$root/proc/stat"
  printf 'linux-aurora\n' >"$root/usr/lib/modules/$kver/pkgbase"
  printf 'kernel\n' >"$root/usr/lib/modules/$kver/vmlinuz"
  printf 'format=1\nsequence=56\ntag=asahi-quattro-59ee15f6\n' >"$root/var/lib/omarchy/asahi-quattro-release"
  printf 'format=1\nlane=rc\n' >"$root/var/lib/omarchy/apple-silicon-aurora-lane"
  : >"$root/run/user/$uid/hypr/instance1/.socket.sock"
  : >"$root/run/user/$uid/pipewire-0"
  : >"$root/run/user/$uid/bus"
  printf 'uki\n' >"$root/boot/efi/EFI/Linux/omarchy_linux-aurora.efi"
  printf 'limine config\n' >"$root/boot/efi/limine.conf"
  printf 'm1n1 stage 2\n' >"$root/boot/efi/m1n1/boot.bin"
}

stub() {
  cat >"$stub_bin/$1"
  chmod +x "$stub_bin/$1"
}

stub uname <<'SH'
#!/bin/bash
case ${1:-} in
  -m) echo "${TEST_ARCH:-aarch64}" ;;
  -r) echo "${TEST_KVER:-7.1.12-2-7-ARCH}" ;;
  *) exec /usr/bin/uname "$@" ;;
esac
SH
stub pacman <<'SH'
#!/bin/bash
case $1 in
  -Qqo) [[ $2 == */usr/lib/modules/7.1.12-2-7-ARCH/vmlinuz && -e $2 ]] && echo linux-aurora || exit 1 ;;
  -Qq) printf '%s\n' linux-aurora linux-aurora-headers m1n1-aurora uboot-asahi limine omarchy-mac omarchy-mac-boot ;;
  -Q)
    case $2 in
      linux-aurora) echo "linux-aurora 7.1.12.aurora2-7" ;;
      *) echo "$2 1.0-1" ;;
    esac
    ;;
  -Si) [[ ${TEST_KERNEL_REPO:-omarchy} != none ]] && printf 'Repository      : %s\nName            : %s\n' "${TEST_KERNEL_REPO:-omarchy}" "$2" || exit 1 ;;
  *) exit 1 ;;
esac
SH
stub pacman-conf <<'SH'
#!/bin/bash
printf '%s\n' ${TEST_REPOS:-omarchy core extra alarm}
SH
stub sudo <<'SH'
#!/bin/bash
[[ $1 == "-n" ]] && shift
(( ${TEST_SUDO:-1} )) || exit 1
exec "$@"
SH
stub omarchy-apple-silicon-boot-check <<'SH'
#!/bin/bash
echo boot-check >>"$TEST_LOG"
echo "boot-check locale: LC_ALL=${LC_ALL-unset} LANG=${LANG-unset}" >>"$TEST_LOG"
if (( ${TEST_BOOT_CHECK_STATUS:-0} )); then
  echo "Apple Silicon boot check: m1n1/boot.bin on the system ESP is not m1n1 as installed" >&2
  exit 1
fi
echo "Apple Silicon boot check: running linux-aurora 7.1.12-2-7-ARCH from aurora-packages-3caea46 (lane=rc)"
SH
stub omarchy-mac-limine-active <<'SH'
#!/bin/bash
exit 0
SH
stub findmnt <<'SH'
#!/bin/bash
[[ ${*: -1} == */boot/efi ]] && echo vfat
SH
stub systemctl <<'SH'
#!/bin/bash
[[ $* == *--failed* ]] && (( ${TEST_SYSTEMCTL_DOWN:-0} )) && exit 1
[[ $* == *--user* ]] && (( ${TEST_USER_MANAGER_DOWN:-0} )) && exit 1
case "$*" in
  "--failed --no-legend --plain") printf '%s' "${TEST_FAILED_UNITS:-}" ;;
  "--user --failed --no-legend --plain") printf '%s' "${TEST_FAILED_USER_UNITS:-}" ;;
  "show -p LoadState --value omarchy-vendor-firmware.service") echo "${TEST_VENDOR_FIRMWARE_LOAD:-loaded}" ;;
  "show -p ActiveState --value omarchy-vendor-firmware.service") echo "${TEST_VENDOR_FIRMWARE_STATE:-active}" ;;
  "show -p Result --value omarchy-vendor-firmware.service") echo "${TEST_VENDOR_FIRMWARE_RESULT:-success}" ;;
  "show -p LoadState --value aurora-peripherals.service") echo "${TEST_AURORA_FIRMWARE_LOAD:-not-found}" ;;
  "show -p ActiveState --value aurora-peripherals.service") echo "${TEST_AURORA_FIRMWARE_STATE:-inactive}" ;;
  "show -p Result --value aurora-peripherals.service") echo "${TEST_AURORA_FIRMWARE_RESULT:-success}" ;;
  "is-active speakersafetyd.service") echo "${TEST_SPEAKER_STATE:-active}" ;;
  "is-active speakerguardd-v2.service") echo "${TEST_GUARD_V2_STATE:-inactive}" ;;
  "show -p StatusText --value speakerguardd-v2.service") echo "${TEST_GUARD_V2_STATUS:-}" ;;
  "is-active speakerguardd.service") echo "${TEST_GUARD_STATE:-inactive}" ;;
  "show -p LoadState --value speakersafetyd.service") echo "${TEST_SPEAKER_LOAD:-loaded}" ;;
  "show -p Result --value speakersafetyd.service") echo "${TEST_SPEAKER_RESULT:-success}" ;;
  *) exit 1 ;;
esac
SH
stub hyprctl <<'SH'
#!/bin/bash
[[ $HYPRLAND_INSTANCE_SIGNATURE == instance1 ]] || exit 1
if [[ -n ${TEST_MONITORS:-} ]]; then
  echo "$TEST_MONITORS"
else
  echo '[{"name":"eDP-1","width":3456,"height":2160,"refreshRate":120.0},{"name":"USB-1","width":3440,"height":1440,"refreshRate":59.973}]'
fi
SH
stub wpctl <<'SH'
#!/bin/bash
if (( ${TEST_DUMMY_SINK:-0} )); then
  printf '  * node.description = "Dummy Output"\n  * node.name = "auto_null"\n'
else
  printf '  * node.description = "MacBook Pro J416 Speakers"\n  * node.name = "audio_effect.j416-convolver"\n'
fi
SH
stub nmcli <<'SH'
#!/bin/bash
printf 'wlan0:wifi:%s\nlo:loopback:connected (externally)\n' "${TEST_WIFI_STATE:-connected}"
SH
stub NetworkManager <<'SH'
#!/bin/bash
printf '[device]\nwifi.backend=iwd\n'
SH
stub bluetoothctl <<'SH'
#!/bin/bash
printf 'Controller 00:00:00:00:00:00 (public)\n\tPowered: yes\n'
SH
stub timeout <<'SH'
#!/bin/bash
shift
exec "$@"
SH
stub btrfs <<'SH'
#!/bin/bash
[[ -d ${*: -1} ]]
SH
stub snapper <<'SH'
#!/bin/bash
printf 'number\n0\n'
(( ${TEST_SNAPPER_FAILED:-0} )) && exit 1
(( ${TEST_NO_SNAPSHOTS:-0} )) && exit 0
printf '1\n2\n'
SH
stub omarchy-migrate <<'SH'
#!/bin/bash
exit 1
SH
stub coredumpctl <<'SH'
#!/bin/bash
(( ${TEST_COREDUMPS:-0} )) || exit 1
echo '[{"exe":"/usr/bin/Hyprland","uid":958}]'
SH

run_check() {
  TEST_LOG="$test_tmp/calls.log" OMARCHY_HARDWARE_ROOT="$fixture" PATH="$stub_bin:$PATH" \
    bash "$TOOLS/mac-check" >"$test_tmp/out" 2>"$test_tmp/err"
}

fixture_state() {
  find "$fixture" -type f | sort | while IFS= read -r file; do
    printf '%s %s\n' "$(file_sha256 "$file")" "$file"
  done
}

make_fixture
before=$(fixture_state)
: >"$test_tmp/calls.log"
run_check || fail "a healthy Mac passes" "$(cat "$test_tmp/out" "$test_tmp/err")"
for line in \
  "PASS  kernel           running $kver from linux-aurora 7.1.12.aurora2-7" \
  "PASS  kernel-repo      linux-aurora updates from [omarchy]" \
  "PASS  boot-check       running linux-aurora 7.1.12-2-7-ARCH from aurora-packages-3caea46 (lane=rc)" \
  "PASS  displays         2 active: eDP-1 3456x2160@120, USB-1 3440x1440@60" \
  "PASS  sound-cards      AppleJ416HPAI, AppleJ416" \
  "PASS  default-sink     MacBook Pro J416 Speakers (audio_effect.j416-convolver)" \
  "PASS  snapshots        /.snapshots is a btrfs subvolume holding 2 snapshots" \
  "INFO  release          asahi-quattro-59ee15f6, Aurora lane rc" \
  "INFO  boot-file        $(file_sha256 "$fixture/boot/efi/EFI/Linux/omarchy_linux-aurora.efi")  /boot/efi/EFI/Linux/omarchy_linux-aurora.efi" \
  "INFO  boot-file        $(file_sha256 "$fixture/boot/efi/m1n1/boot.bin")  /boot/efi/m1n1/boot.bin" \
  "15 passed, 0 failed, 0 warnings, 0 skipped"; do
  grep -Fxq -- "$line" "$test_tmp/out" || fail "healthy report has: $line" "$(cat "$test_tmp/out")"
done
pass "a healthy Mac passes every check and prints its boot-file hashes"
[[ $(fixture_state) == "$before" ]] || fail "the check changes nothing on the Mac"
pass "the check changes nothing on the Mac"

TEST_SNAPPER_FAILED=1 run_check && fail "a failed snapshot listing fails the check"
grep -Fq "FAIL  snapshots" "$test_tmp/out" || fail "the failed snapshot check is named" "$(cat "$test_tmp/out")"
TEST_NO_SNAPSHOTS=1 run_check || fail "an empty snapshot list is valid" "$(cat "$test_tmp/out")"
grep -Fq "holding 0 snapshots" "$test_tmp/out" || fail "the current system does not count as a snapshot"
pass "a failed snapshot listing is distinct from an empty one"

: >"$test_tmp/calls.log"
if TEST_FAILED_UNITS=$'foo.service loaded failed failed Foo\n' TEST_FAILED_USER_UNITS=$'bar.service loaded failed failed Bar\n' \
  TEST_WIFI_STATE=disconnected TEST_BOOT_CHECK_STATUS=1 TEST_KERNEL_REPO=none run_check; then
  fail "failures make the check exit non-zero" "$(cat "$test_tmp/out")"
fi
for line in \
  "FAIL  units            failed: foo.service, user:bar.service" \
  "FAIL  wifi             wlan0 is disconnected" \
  "FAIL  boot-check       m1n1/boot.bin on the system ESP is not m1n1 as installed" \
  "FAIL  kernel-repo      no configured repository carries linux-aurora"; do
  grep -Fxq -- "$line" "$test_tmp/out" || fail "failing report has: $line" "$(cat "$test_tmp/out")"
done
pass "failed units, Wi-Fi, boot check and kernel repository are reported as failures"

TEST_REPOS="omarchy asahi-alarm core extra alarm" run_check || fail "a pending [asahi-alarm] cleanup is not a failure" "$(cat "$test_tmp/out")"
grep -Fxq "WARN  repos            [asahi-alarm] cleanup pending: journalctl -u omarchy-mac-drop-asahi-alarm says why" "$test_tmp/out" ||
  fail "the pending cleanup is a warning" "$(cat "$test_tmp/out")"
mkdir -p "$fixture/var/lib/omarchy/mac-drop-asahi-alarm"
: >"$fixture/var/lib/omarchy/mac-drop-asahi-alarm/done"
TEST_REPOS="omarchy asahi-alarm core extra alarm" run_check || fail "[asahi-alarm] back after its cleanup is not a failure" "$(cat "$test_tmp/out")"
grep -Fq "WARN  repos            [asahi-alarm] is back in pacman.conf after its cleanup" "$test_tmp/out" || fail "the returned repository is a warning" "$(cat "$test_tmp/out")"
rm -r "$fixture/var/lib/omarchy/mac-drop-asahi-alarm"
pass "[asahi-alarm] warns while its cleanup is pending and once it came back after it"

rm "$fixture/boot/efi/EFI/Linux/omarchy_linux-aurora.efi" "$fixture/boot/efi/limine.conf"
run_check && fail "a Limine Mac without its boot files fails"
grep -Fxq "FAIL  boot-file        no unified kernel image under /boot/efi/EFI/Linux" "$test_tmp/out" || fail "a missing UKI is named" "$(cat "$test_tmp/out")"
grep -Fxq "FAIL  boot-file        /boot/efi/limine.conf is missing on a limine Mac" "$test_tmp/out" || fail "a missing limine.conf is named" "$(cat "$test_tmp/out")"
pass "a Limine Mac without its unified kernel image or limine.conf fails"
make_fixture

# An M4 on aura boots m1n1/boot-ctxr.bin, alone or beside a boot.bin. The
# fixture is an M2 Max: the check picks the files by presence, not by Mac.
ctxr_only="INFO  boot-file        no m1n1/boot.bin; only m1n1/boot-ctxr.bin is present"
printf 'aura stage 2\n' >"$fixture/boot/efi/m1n1/boot-ctxr.bin"
run_check || fail "an ESP with both Stage 2 files passes" "$(cat "$test_tmp/out")"
for name in boot.bin boot-ctxr.bin; do
  grep -Fxq "INFO  boot-file        $(file_sha256 "$fixture/boot/efi/m1n1/$name")  /boot/efi/m1n1/$name" "$test_tmp/out" ||
    fail "each Stage 2 file present is hashed: $name" "$(cat "$test_tmp/out")"
done
grep -Fxq "$ctxr_only" "$test_tmp/out" && fail "both files present do not report a missing boot.bin" "$(cat "$test_tmp/out")"
rm "$fixture/boot/efi/m1n1/boot.bin"
run_check || fail "an ESP with only boot-ctxr.bin passes" "$(cat "$test_tmp/out")"
grep -Fxq "INFO  boot-file        $(file_sha256 "$fixture/boot/efi/m1n1/boot-ctxr.bin")  /boot/efi/m1n1/boot-ctxr.bin" "$test_tmp/out" &&
  ! grep -q 'boot\.bin is missing' "$test_tmp/out" || fail "an ESP with only boot-ctxr.bin hashes it" "$(cat "$test_tmp/out")"
grep -Fxq "$ctxr_only" "$test_tmp/out" || fail "an ESP with only boot-ctxr.bin still reports the absent boot.bin" "$(cat "$test_tmp/out")"
rm "$fixture/boot/efi/m1n1/boot-ctxr.bin"
run_check && fail "an ESP with no Stage 2 fails"
grep -Fxq "FAIL  boot-file        /boot/efi/m1n1/boot.bin is missing on a limine Mac" "$test_tmp/out" || fail "a missing Stage 2 is named" "$(cat "$test_tmp/out")"
grep -Fxq "$ctxr_only" "$test_tmp/out" && fail "an ESP with no Stage 2 does not claim boot-ctxr.bin is present" "$(cat "$test_tmp/out")"
pass "each Stage 2 file present is hashed, a lone boot-ctxr.bin still reports the absent boot.bin, and neither fails"
make_fixture

if TEST_SYSTEMCTL_DOWN=1 TEST_DUMMY_SINK=1 run_check; then
  fail "an unanswered systemctl and a dummy sink fail"
fi
grep -Fxq "FAIL  units            systemctl cannot list failed units" "$test_tmp/out" || fail "an unanswered systemctl is not a pass" "$(cat "$test_tmp/out")"
grep -Fxq "FAIL  default-sink     the default sink is PipeWire's dummy output" "$test_tmp/out" || fail "a dummy sink is not a pass" "$(cat "$test_tmp/out")"
pass "an unanswered systemctl and PipeWire's dummy sink fail"

TEST_SPEAKER_STATE=inactive TEST_SPEAKER_RESULT=exec-condition run_check ||
  fail "a speakersafetyd skipped for want of a profile is not a failure" "$(cat "$test_tmp/out")"
grep -Fxq "SKIP  speakersafetyd   speakersafetyd was skipped: it has no usable profile for this Mac" "$test_tmp/out" ||
  fail "a skipped speakersafetyd is reported as skipped" "$(cat "$test_tmp/out")"
TEST_SPEAKER_STATE=inactive run_check && fail "a speakersafetyd that met its condition but is not running fails"
grep -Fxq "FAIL  speakersafetyd   speakersafetyd is inactive" "$test_tmp/out" || fail "a stopped speakersafetyd is named" "$(cat "$test_tmp/out")"
for load in masked not-found; do
  TEST_SPEAKER_STATE=inactive TEST_SPEAKER_LOAD=$load TEST_SPEAKER_RESULT=exec-condition run_check &&
    fail "a $load speakersafetyd fails"
  grep -Fxq "FAIL  speakersafetyd   speakersafetyd is inactive" "$test_tmp/out" || fail "a $load speakersafetyd is named" "$(cat "$test_tmp/out")"
done
TEST_SPEAKER_STATE=failed TEST_SPEAKER_RESULT=exit-code run_check && fail "a failed speakersafetyd fails"
grep -Fxq "FAIL  speakersafetyd   speakersafetyd is failed" "$test_tmp/out" || fail "a failed speakersafetyd is named" "$(cat "$test_tmp/out")"
pass "a speakersafetyd skipped for want of a profile is skipped, and a stopped, masked, missing or failed one fails"

TEST_SPEAKER_STATE=inactive TEST_SPEAKER_RESULT=exec-condition TEST_GUARD_V2_STATE=active TEST_GUARD_V2_STATUS=supervising run_check ||
  fail "a supervising speakerguardd-v2 passes" "$(cat "$test_tmp/out")"
grep -Fxq "PASS  speakersafetyd   speakerguardd-v2 is active (in-graph speaker protection)" "$test_tmp/out" ||
  fail "a supervising speakerguardd-v2 is reported" "$(cat "$test_tmp/out")"
TEST_SPEAKER_STATE=inactive TEST_SPEAKER_RESULT=exec-condition TEST_GUARD_V2_STATE=active TEST_GUARD_V2_STATUS=degraded run_check &&
  fail "a non-supervising speakerguardd-v2 fails"
grep -Fxq "FAIL  speakersafetyd   speakerguardd-v2 is active but status is degraded (expected supervising)" "$test_tmp/out" ||
  fail "a non-supervising speakerguardd-v2 status is named" "$(cat "$test_tmp/out")"
TEST_SPEAKER_STATE=inactive TEST_SPEAKER_RESULT=exec-condition TEST_GUARD_V2_STATE=failed run_check &&
  fail "a failed speakerguardd-v2 fails even when speakersafetyd was skipped"
grep -Fxq "FAIL  speakersafetyd   speakerguardd-v2 is failed" "$test_tmp/out" ||
  fail "a failed speakerguardd-v2 is named" "$(cat "$test_tmp/out")"
TEST_SPEAKER_STATE=inactive TEST_SPEAKER_RESULT=exec-condition TEST_GUARD_STATE=active run_check ||
  fail "an active speakerguardd passes" "$(cat "$test_tmp/out")"
grep -Fxq "PASS  speakersafetyd   speakerguardd is active (feed-forward speaker protection)" "$test_tmp/out" ||
  fail "an active speakerguardd is reported" "$(cat "$test_tmp/out")"
TEST_SPEAKER_STATE=inactive TEST_SPEAKER_RESULT=exec-condition TEST_GUARD_STATE=failed run_check &&
  fail "a failed speakerguardd fails even when speakersafetyd was skipped"
grep -Fxq "FAIL  speakersafetyd   speakerguardd is failed" "$test_tmp/out" ||
  fail "a failed speakerguardd is named" "$(cat "$test_tmp/out")"
pass "speakerguardd-v2 (supervising) and speakerguardd pass, while degraded or failed ones fail"

mkdir -p "$fixture/run/aurora-firmware/vendorfw"
printf 'apple/firmware.bin\n' >"$fixture/run/aurora-firmware/vendorfw/.vendorfw.manifest"
TEST_AURORA_FIRMWARE_LOAD=loaded TEST_AURORA_FIRMWARE_STATE=active TEST_AURORA_FIRMWARE_RESULT=success run_check ||
  fail "omarchy-vendor-firmware.service passes when loaded" "$(cat "$test_tmp/out")"
grep -Fxq "PASS  vendor-firmware  omarchy-vendor-firmware.service finished in this boot" "$test_tmp/out" ||
  fail "omarchy-vendor-firmware.service takes precedence when loaded" "$(cat "$test_tmp/out")"
TEST_VENDOR_FIRMWARE_STATE=failed TEST_VENDOR_FIRMWARE_RESULT=exit-code \
  TEST_AURORA_FIRMWARE_LOAD=loaded TEST_AURORA_FIRMWARE_STATE=active TEST_AURORA_FIRMWARE_RESULT=success run_check &&
  fail "a failing omarchy-vendor-firmware.service is not hidden by aurora-peripherals.service"
grep -Fxq "FAIL  vendor-firmware  omarchy-vendor-firmware.service is failed/exit-code" "$test_tmp/out" ||
  fail "a failing omarchy-vendor-firmware.service is named" "$(cat "$test_tmp/out")"
TEST_VENDOR_FIRMWARE_LOAD=not-found TEST_AURORA_FIRMWARE_LOAD=loaded \
  TEST_AURORA_FIRMWARE_STATE=active TEST_AURORA_FIRMWARE_RESULT=success run_check ||
  fail "aurora-peripherals.service with a manifest passes when omarchy-vendor-firmware.service is absent" "$(cat "$test_tmp/out")"
grep -Fxq "PASS  vendor-firmware  aurora-peripherals.service finished in this boot" "$test_tmp/out" ||
  fail "aurora-peripherals.service pass is named" "$(cat "$test_tmp/out")"
TEST_VENDOR_FIRMWARE_LOAD=not-found TEST_AURORA_FIRMWARE_LOAD=loaded \
  TEST_AURORA_FIRMWARE_STATE=failed TEST_AURORA_FIRMWARE_RESULT=exit-code run_check &&
  fail "a failed aurora-peripherals.service fails"
grep -Fxq "FAIL  vendor-firmware  aurora-peripherals.service is failed/exit-code" "$test_tmp/out" ||
  fail "a failed aurora-peripherals.service is named" "$(cat "$test_tmp/out")"
: >"$fixture/run/aurora-firmware/vendorfw/.vendorfw.manifest"
TEST_VENDOR_FIRMWARE_LOAD=not-found TEST_AURORA_FIRMWARE_LOAD=loaded \
  TEST_AURORA_FIRMWARE_STATE=active TEST_AURORA_FIRMWARE_RESULT=success run_check &&
  fail "aurora-peripherals.service with an empty manifest fails"
grep -Fxq "FAIL  vendor-firmware  aurora-peripherals.service ran but vendor firmware manifest is missing" "$test_tmp/out" ||
  fail "an empty aurora vendor firmware manifest is named" "$(cat "$test_tmp/out")"
rm "$fixture/run/aurora-firmware/vendorfw/.vendorfw.manifest"
TEST_VENDOR_FIRMWARE_LOAD=not-found TEST_AURORA_FIRMWARE_LOAD=loaded \
  TEST_AURORA_FIRMWARE_STATE=active TEST_AURORA_FIRMWARE_RESULT=success run_check &&
  fail "aurora-peripherals.service without a manifest fails"
grep -Fxq "FAIL  vendor-firmware  aurora-peripherals.service ran but vendor firmware manifest is missing" "$test_tmp/out" ||
  fail "a missing aurora vendor firmware manifest is named" "$(cat "$test_tmp/out")"
TEST_VENDOR_FIRMWARE_LOAD=not-found run_check && fail "missing both vendor firmware units fails"
grep -Fxq "FAIL  vendor-firmware  omarchy-vendor-firmware.service is not installed" "$test_tmp/out" ||
  fail "neither vendor firmware unit installed keeps the legacy failure message" "$(cat "$test_tmp/out")"
pass "vendor-firmware checks omarchy-vendor-firmware.service first, falls back to aurora-peripherals.service with a manifest, and fails when missing"
make_fixture

TEST_USER_MANAGER_DOWN=1 run_check && fail "a user manager that does not answer fails"
grep -Fxq "FAIL  units            failed: user manager did not answer" "$test_tmp/out" || fail "an unanswered user manager is named" "$(cat "$test_tmp/out")"
pass "a user manager that does not answer fails the units check"

rm "$fixture/run/user/$uid/bus"
run_check || fail "no user manager is not a failure" "$(cat "$test_tmp/out")"
grep -Fxq "PASS  units            no failed system units; no user manager to ask about user units" "$test_tmp/out" || fail "the units check says it could not ask the user manager" "$(cat "$test_tmp/out")"
pass "the units check says when it could not ask the user manager"
make_fixture

if TEST_KVER=7.1.13-1-ARCH run_check; then
  fail "a pending reboot fails the kernel check"
fi
grep -Fq "FAIL  kernel           running 7.1.13-1-ARCH does not belong to an installed kernel package" "$test_tmp/out" ||
  fail "the kernel check names the running kernel" "$(cat "$test_tmp/out")"
pass "a kernel that is not the installed package fails"

printf 'format=1\nlane=edge\nreboot_pending=abc:7.1.13-1-ARCH\n' >"$fixture/var/lib/omarchy/apple-silicon-aurora-lane"
: >"$test_tmp/calls.log"
run_check || fail "an open switch journal is not a failure" "$(cat "$test_tmp/out")"
grep -Fq "SKIP  boot-check       a kernel switch journal is open" "$test_tmp/out" || fail "an open journal skips the boot check"
! grep -q boot-check "$test_tmp/calls.log" || fail "the boot check does not run while a switch journal is open"
pass "an open kernel switch journal keeps the boot check from running"
make_fixture

: >"$test_tmp/calls.log"
TEST_SUDO=0 run_check || fail "no sudo is not a failure" "$(cat "$test_tmp/out")"
for id in boot-check boot-file snapshots; do
  grep -Eq "^SKIP  $id " "$test_tmp/out" || fail "without sudo $id is skipped" "$(cat "$test_tmp/out")"
done
! grep -q boot-check "$test_tmp/calls.log" || fail "the boot check does not run without sudo"
pass "root checks are skipped without passwordless sudo"

if TEST_MONITORS='[{"name":"FALLBACK","width":1920,"height":1080,"refreshRate":60}]' run_check; then
  fail "the fallback output alone is not an active display" "$(cat "$test_tmp/out")"
fi
grep -Fxq "FAIL  displays         Hyprland reports no active display" "$test_tmp/out" ||
  fail "the display check fails with only a fallback output" "$(cat "$test_tmp/out")"
pass "the display check ignores Hyprland's fallback output"

rm -rf "$fixture/run/user/$uid"
run_check || fail "no session is not a failure" "$(cat "$test_tmp/out")"
grep -Fxq "SKIP  displays         no Hyprland session; log in at the greeter first" "$test_tmp/out" || fail "no session skips displays"
grep -Fxq "SKIP  default-sink     no PipeWire session; log in at the greeter first" "$test_tmp/out" || fail "no session skips the default sink"
pass "session checks are skipped until someone logs in"
make_fixture

# update-m1n1 globs device trees in the locale of the transaction, so the
# boot check must see the caller's locale, not the C locale mac-check parses in.
: >"$test_tmp/calls.log"
(unset LC_ALL; LANG=en_US.UTF-8 run_check) || fail "the boot check runs under the caller's LANG" "$(cat "$test_tmp/out")"
grep -Fxq "boot-check locale: LC_ALL=unset LANG=en_US.UTF-8" "$test_tmp/calls.log" ||
  fail "the boot check sees the caller's LANG without a forced LC_ALL" "$(cat "$test_tmp/calls.log")"
: >"$test_tmp/calls.log"
LC_ALL=de_DE.UTF-8 run_check || fail "the boot check runs under the caller's LC_ALL" "$(cat "$test_tmp/out")"
grep -Fq "boot-check locale: LC_ALL=de_DE.UTF-8 " "$test_tmp/calls.log" ||
  fail "the boot check sees the caller's LC_ALL" "$(cat "$test_tmp/calls.log")"
pass "the boot check runs in the caller's locale, not the C locale"

TEST_COREDUMPS=1 run_check || fail "coredumps are not a failure" "$(cat "$test_tmp/out")"
grep -Fq "INFO  coredumps        this boot: Hyprland (uid 958)" "$test_tmp/out" || fail "coredumps are listed" "$(cat "$test_tmp/out")"
pass "this boot's coredumps are listed for comparison"

# Aurora Macs ship aurora-boot's update-verify and Omarchy's Limine gate files
# instead of omarchy-mac-boot's commands. Use a test-only PATH (no host PATH)
# so installed host omarchy-mac-boot helpers can never leak into the fallback.
aurora_bin="$test_tmp/bin-aurora"
mkdir -p "$aurora_bin"
for tool in awk basename bash cat env find grep head id jq sed sha256sum sort stat tail tr true; do
  target=$(type -P "$tool") || fail "missing utility $tool"
  ln -sf "$target" "$aurora_bin/$tool"
done
for cmd in "$stub_bin"/*; do
  name=${cmd##*/}
  [[ $name == omarchy-apple-silicon-boot-check || $name == omarchy-mac-limine-active ]] && continue
  ln -sf "$cmd" "$aurora_bin/$name"
done
run_aurora_check() {
  TEST_LOG="$test_tmp/calls.log" OMARCHY_HARDWARE_ROOT="$fixture" PATH="$aurora_bin" \
    bash "$TOOLS/mac-check" >"$test_tmp/out" 2>"$test_tmp/err"
}
mkdir -p "$fixture/boot/grub"
printf 'vmlinuz\n' >"$fixture/boot/vmlinuz-linux-aurora"
printf 'grub\n' >"$fixture/boot/grub/grub.cfg"
run_aurora_check && fail "missing both boot checks fails"
grep -Fxq "FAIL  boot-check       omarchy-apple-silicon-boot-check is not installed" "$test_tmp/out" ||
  fail "missing both boot checks reports missing boot-check" "$(cat "$test_tmp/out")"
grep -Fxq "INFO  boot-loader      GRUB, ESP $fixture/boot/efi" "$test_tmp/out" ||
  fail "without limine gate files Aurora defaults to GRUB" "$(cat "$test_tmp/out")"

mkdir -p "$fixture/usr/lib/omarchy/aurora-boot" "$fixture/etc/default"
cat >"$fixture/usr/lib/omarchy/aurora-boot/update-verify" <<'SH'
#!/bin/bash
echo aurora-update-verify >>"$TEST_LOG"
if (( ${TEST_AURORA_VERIFY_STATUS:-0} )); then
  if [[ -n ${TEST_AURORA_VERIFY_MSG:-} ]]; then
    echo "$TEST_AURORA_VERIFY_MSG" >&2
  fi
  exit 1
fi
if [[ -n ${TEST_AURORA_VERIFY_MSG:-} ]]; then
  echo "$TEST_AURORA_VERIFY_MSG"
fi
exit 0
SH
chmod +x "$fixture/usr/lib/omarchy/aurora-boot/update-verify"
: >"$fixture/var/lib/omarchy/limine.enabled"
printf 'KERNEL_CMDLINE[default]="root=UUID=test rw rootflags=subvol=root"\n' >"$fixture/etc/default/limine"
: >"$test_tmp/calls.log"
run_aurora_check || fail "aurora-boot update-verify pass succeeds" "$(cat "$test_tmp/out")"
grep -Fxq "PASS  boot-check       aurora-boot update-verify passed" "$test_tmp/out" ||
  fail "silent aurora-boot update-verify reports pass" "$(cat "$test_tmp/out")"
grep -Fxq "INFO  boot-loader      Limine, ESP $fixture/boot/efi" "$test_tmp/out" ||
  fail "Aurora Limine gate files select Limine" "$(cat "$test_tmp/out")"
grep -Fxq "aurora-update-verify" "$test_tmp/calls.log" || fail "aurora-boot update-verify was invoked"

: >"$test_tmp/calls.log"
TEST_SUDO=0 run_aurora_check || fail "aurora-boot update-verify skips without sudo" "$(cat "$test_tmp/out")"
grep -Fxq "SKIP  boot-check       needs passwordless sudo" "$test_tmp/out" ||
  fail "aurora-boot update-verify skips without passwordless sudo" "$(cat "$test_tmp/out")"
! grep -q "aurora-update-verify" "$test_tmp/calls.log" || fail "aurora-boot update-verify does not run without sudo"

TEST_AURORA_VERIFY_STATUS=1 TEST_AURORA_VERIFY_MSG="missing boot-ctxr.bin" run_aurora_check &&
  fail "failing aurora-boot update-verify fails"
grep -Fxq "FAIL  boot-check       missing boot-ctxr.bin" "$test_tmp/out" ||
  fail "failing aurora-boot update-verify surfaces its last line" "$(cat "$test_tmp/out")"
TEST_AURORA_VERIFY_STATUS=1 run_aurora_check && fail "silent failing aurora-boot update-verify fails"
grep -Fxq "FAIL  boot-check       aurora-boot update-verify failed" "$test_tmp/out" ||
  fail "silent failing aurora-boot update-verify has fallback message" "$(cat "$test_tmp/out")"

# Installed omarchy-mac-boot helpers take precedence over Aurora fallbacks.
prio_bin="$test_tmp/bin-prio"
mkdir -p "$prio_bin"
ln -sf "$aurora_bin"/* "$prio_bin/"
ln -sf "$stub_bin/omarchy-apple-silicon-boot-check" "$prio_bin/omarchy-apple-silicon-boot-check"
cat >"$prio_bin/omarchy-mac-limine-active" <<'SH'
#!/bin/bash
exit 1
SH
chmod +x "$prio_bin/omarchy-mac-limine-active"
: >"$test_tmp/calls.log"
TEST_LOG="$test_tmp/calls.log" OMARCHY_HARDWARE_ROOT="$fixture" PATH="$prio_bin" \
  bash "$TOOLS/mac-check" >"$test_tmp/out" 2>"$test_tmp/err" ||
  fail "installed helpers take precedence over Aurora fallbacks" "$(cat "$test_tmp/out" "$test_tmp/err")"
grep -Fxq "PASS  boot-check       running linux-aurora 7.1.12-2-7-ARCH from aurora-packages-3caea46 (lane=rc)" "$test_tmp/out" ||
  fail "omarchy-apple-silicon-boot-check takes precedence over aurora-boot" "$(cat "$test_tmp/out")"
! grep -q "aurora-update-verify" "$test_tmp/calls.log" ||
  fail "aurora-boot update-verify does not run when omarchy-apple-silicon-boot-check is installed"
grep -Fxq "INFO  boot-loader      GRUB, ESP $fixture/boot/efi" "$test_tmp/out" ||
  fail "omarchy-mac-limine-active nonzero overrides Limine gate files" "$(cat "$test_tmp/out")"
pass "aurora-boot update-verify and Aurora Limine gate files work when omarchy-mac-boot is absent, while installed helpers take precedence"
make_fixture

printf 'qcom,x1e80100\0' >"$fixture/proc/device-tree/compatible"
status=0
run_check || status=$?
(( status == 2 )) || fail "a non-Apple machine exits 2" "status $status"
grep -Fq "not an Apple Silicon Mac" "$test_tmp/err" || fail "a non-Apple machine says why"
pass "a non-Apple machine is refused"

#!/bin/bash

set -euo pipefail

source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/base-test.sh"

harness="$ROOT/tools/acceptance/mac-image/run"
test_tmp=$(mktemp -d)
trap 'rm -rf "$test_tmp"' EXIT
unset "${!OMARCHY_VM_@}"

# A host that is not an aarch64 KVM host: a run that gets past its arguments
# stops at the first host check.
mkdir -p "$test_tmp/bin"
printf '#!/bin/bash\necho x86_64\n' >"$test_tmp/bin/uname"
chmod +x "$test_tmp/bin/uname"

run_harness() {
  PATH="$test_tmp/bin:$PATH" HOME="$test_tmp/home" bash "$harness" "$@" >"$test_tmp/out" 2>&1
}

scenarios=(first-boot conversion second-boot password-change update snapshot-restore factory-reset)

run_harness --list || fail "--list succeeds" "$(cat "$test_tmp/out")"
for name in "${scenarios[@]}" fresh-install all; do
  grep -Eq "^$name +[^ ]" "$test_tmp/out" || fail "--list names $name" "$(cat "$test_tmp/out")"
done
[[ ! -e $test_tmp/home ]] || fail "--list touches no state"
pass "--list names every scenario and the fresh-install and all sets without touching state"

for name in "${scenarios[@]}"; do
  grep -Eq "^scenario_${name//-/_}\(\) \{" "$harness" || fail "$name has a scenario function"
done
pass "every listed scenario has its own function"

expect_refusal() {
  local message=$1
  shift
  ! run_harness "$@" || fail "refuses: $*"
  grep -Fq -- "$message" "$test_tmp/out" || fail "refuses $* with: $message" "$(cat "$test_tmp/out")"
}

expect_refusal "Unknown scenario: reboot" --image "$test_tmp" --scenario first-boot,reboot
expect_refusal "give --image DIR or --payload ZIP" --scenario first-boot
expect_refusal "--image and --payload are exclusive" --image "$test_tmp" --payload "$test_tmp/p.zip"
expect_refusal "--lane is read from IMAGE with --image" --image "$test_tmp" --lane rc
expect_refusal "--scenario needs a name" --image "$test_tmp" --scenario
expect_refusal "Unknown option: --release" --release mac-image-10-rc
OMARCHY_VM_RUN_ID="../x" expect_refusal "OMARCHY_VM_RUN_ID must be" --image "$test_tmp"
pass "bad scenarios, inputs and run IDs are refused before the host is checked"

for selection in fresh-install all "update,snapshot-restore" second-boot; do
  expect_refusal "this harness boots aarch64 guests" --image "$test_tmp" --scenario "$selection"
done
[[ ! -e $test_tmp/home ]] || fail "a refused host keeps no state"
pass "valid selections reach the host checks, and a refused host keeps no state"

# The cases that wait for an entrypoint probe the paths their skip reasons name.
for path in /usr/lib/omarchy/mac-boot/update-verify /etc/boot/hooks/pre.d/04-omarchy-mac-snapshot-check /usr/lib/omarchy/mac-boot/reset-prepare; do
  [[ $(grep -Fc -- "$path" "$harness") -ge 2 ]] || fail "$path is both probed and named in its skip reason"
done
pass "each entrypoint case probes the path its skip reason names"

# Exercise directory creation without the KVM host checks or guest setup.
sed -n '/^state_real=/,/^serial_sock=/p' "$harness" >"$test_tmp/directories.sh"
prepare_run() (
  state="$test_tmp/state" evidence_root="$test_tmp/evidence" run_id=$1
  source "$test_tmp/directories.sh"
)
prepare_run fresh
[[ -f $test_tmp/evidence/mac-image-fresh/run.txt && -d $test_tmp/state/runs/fresh ]] || fail "a fresh run gets both directories"
mkdir "$test_tmp/state/runs/kept" "$test_tmp/evidence/mac-image-done"
echo previous >"$test_tmp/evidence/mac-image-done/run.txt"
! prepare_run done 2>/dev/null || fail "a completed run's evidence directory cannot be reused"
[[ ! -e $test_tmp/state/runs/done ]] || fail "an evidence collision leaves no run directory"
[[ $(<"$test_tmp/evidence/mac-image-done/run.txt") == "previous" ]] || fail "the earlier report stays intact"
! prepare_run kept 2>/dev/null || fail "a retained run directory cannot be reused"
pass "a run ID cannot reuse earlier evidence or a retained disk"

# The run directory leaves room for every socket a run opens, gpg-agent's in
# the keyring homes too: a deeper one failed the image's keyring import.
awk '/^sockets_fit\(\) \{/,/^}/' "$harness" >"$test_tmp/sockets.sh"
# shellcheck source=/dev/null
source "$test_tmp/sockets.sh"
sockets_fit /var/tmp/omarchy-mac-acceptance/44986971818-1/state/runs/44986971818-1 || fail "CI's run directory fits"
sockets_fit /home/runner/vm-mac-image/runs/20261123T174147Z-1028 || fail "a default run directory fits"
deep=/var/tmp/omarchy-mac-acceptance/j614c-20261123-214005/state/runs/20261123T174147Z-1028
((${#deep} + 12 < 100)) || fail "the deep fixture's serial socket alone fits"
! sockets_fit "$deep" || fail "a run directory too deep for gpg-agent's sockets is refused"
work_for() { printf '/tmp/%*s' "$(($1 - 37))" '' | tr ' ' x; } # gpg-agent's longest socket path, in bytes
sockets_fit "$(work_for 106)" || fail "a 106-byte gpg-agent socket path fits"
! sockets_fit "$(work_for 107)" || fail "a 107-byte gpg-agent socket path is refused"
wide=/tmp/$(printf '%*s' 40 '' | sed 's/ /é/g')
[[ $(LC_ALL=C.UTF-8 bash -c 'x=é; echo ${#x}') == 1 ]] || fail "the C.UTF-8 locale counts é as one character"
! LC_ALL=C.UTF-8 sockets_fit "$wide" || fail "a path that fits in characters but not in bytes is refused"
pass "a run directory leaves room for gpg-agent's sockets as well as the serial socket, counted in bytes"

# Owner setup over a recorded console: the harness's own serial functions read
# a log written in advance, and the guest has already exited, so a prompt that
# never comes fails at once instead of after its timeout.
awk '/^(serial_find|serial_expect|owner_setup)\(\) \{/,/^}/' "$harness" >"$test_tmp/owner-setup.sh"
run_owner_setup() {
  (
    fail() { printf 'FAIL: %s\n' "$*"; exit 1; }
    boot_writable() { :; }
    serial_send() { printf '%s|%s\n' "${1//$'\r'/\\r}" "$serial_match" >>"$test_tmp/sent"; }
    serial_type() { serial_send "$1"$'\r'; }
    # shellcheck disable=SC2034 # read by the sourced harness functions
    owner_user=owner owner_password=secret boot_timeout=1 serial_log=$1 serial_pos=0 serial_match=
    sleep 0 & qemu_pid=$!; wait "$qemu_pid"
    source "$test_tmp/owner-setup.sh"
    owner_setup test
  ) >"$test_tmp/out" 2>&1
}
console_log() {
  printf 'Press Return to Start Setup\n%sSelect keyboard layout\n%sUsername> \nPassword> \nConfirm> \n' "${language_step-}" "${timezone_step-}"
  local prompt
  for prompt in "$@"; do printf '%s\n' "$prompt"; done
}

console_log 'Hostname> ' 'Timezone' 'Does this look right?' 'omarchy login: ' >"$test_tmp/new.log"
: >"$test_tmp/sent"
run_owner_setup "$test_tmp/new.log" || fail "owner setup without the git identity prompts finishes" "$(cat "$test_tmp/out")"
grep -q 'Full name\|Email address' "$test_tmp/sent" && fail "owner setup without the git identity prompts answers none" "$(cat "$test_tmp/sent")"
[[ $(grep -Fxc '\r|Hostname> ' "$test_tmp/sent") == 1 ]] || fail "owner setup keeps the default hostname" "$(cat "$test_tmp/sent")"
pass "owner setup without the git identity prompts keeps every default"

console_log 'Full name> ' 'Email address> ' 'Hostname> ' 'Timezone' 'Does this look right?' 'omarchy login: ' >"$test_tmp/old.log"
: >"$test_tmp/sent"
run_owner_setup "$test_tmp/old.log" || fail "owner setup with the git identity prompts finishes" "$(cat "$test_tmp/out")"
for prompt in 'Full name> ' 'Email address> ' 'Hostname> '; do
  [[ $(grep -Fxc "\\r|$prompt" "$test_tmp/sent") == 1 ]] || fail "owner setup skips $prompt once" "$(cat "$test_tmp/sent")"
done
pass "owner setup with the git identity prompts skips name and email and keeps the default hostname"

language_step=$'Language\n' console_log 'Hostname> ' 'Timezone' 'Does this look right?' 'omarchy login: ' >"$test_tmp/language.log"
: >"$test_tmp/sent"
run_owner_setup "$test_tmp/language.log" || fail "owner setup that asks for the language first finishes" "$(cat "$test_tmp/out")"
[[ $(grep -Fxc '\r|Language' "$test_tmp/sent") == 1 ]] || fail "owner setup keeps the default language once" "$(cat "$test_tmp/sent")"
[[ $(grep -Fxc '\r|Select keyboard layout' "$test_tmp/sent") == 1 ]] || fail "owner setup then keeps the default keyboard" "$(cat "$test_tmp/sent")"
pass "owner setup that asks for the language first keeps the default language and keyboard"

language_step=$'Language\n' timezone_step=$'Timezone\n' console_log 'Does this look right?' 'omarchy login: ' >"$test_tmp/account.log"
: >"$test_tmp/sent"
run_owner_setup "$test_tmp/account.log" || fail "owner setup that asks for the timezone first and no hostname finishes" "$(cat "$test_tmp/out")"
for prompt in Language 'Select keyboard layout' Timezone 'Does this look right?'; do
  [[ $(grep -Fxc "\\r|$prompt" "$test_tmp/sent") == 1 ]] || fail "owner setup keeps the default at $prompt once" "$(cat "$test_tmp/sent")"
done
grep -q 'Hostname\|Full name' "$test_tmp/sent" && fail "owner setup without a hostname prompt answers none" "$(cat "$test_tmp/sent")"
pass "owner setup that asks for the timezone first and generates the hostname keeps every default"

console_log 'Full name> ' 'Hostname> ' 'Timezone' 'Does this look right?' 'omarchy login: ' >"$test_tmp/broken.log"
: >"$test_tmp/sent"
! run_owner_setup "$test_tmp/broken.log" || fail "owner setup with a full name but no email fails"
grep -Fq 'Email address> ' "$test_tmp/out" || fail "owner setup names the missing Email address> prompt" "$(cat "$test_tmp/out")"
pass "owner setup that asks for a full name but no email fails on the missing prompt"

# A wrong disk password, on a clock that serial_find moves: the time is
# recorded, a slow refusal warns, and the harness gives up after its limit.
{
  grep -E '^wrong_password_(slow_after|timeout)=' "$harness"
  awk '/^(serial_expect|refuse_wrong_password)\(\) \{/,/^}/' "$harness"
} >"$test_tmp/wrong-password.sh"
refuse_after() {
  (
    record() { printf '%s\n' "$*"; }
    ok() { record "ok - $*"; }
    fail() { record "not ok - $*"; exit 1; }
    serial_type() { printf 'typed %s\n' "$1"; }
    serial_find() { (($2 >= answer)) || return 1; SECONDS=$((SECONDS + answer)); }
    # shellcheck disable=SC2034 # read by the sourced harness functions
    answer=$1 boot_timeout=900 serial_log=serial.log
    # shellcheck source=/dev/null
    source "$test_tmp/wrong-password.sh"
    refuse_wrong_password second-boot 2
  ) >"$test_tmp/out" 2>&1
}
refuse_after 90 || fail "a wrong password refused after 90 s passes" "$(cat "$test_tmp/out")"
grep -Fxq 'typed not-the-password-2' "$test_tmp/out" || fail "the wrong password is typed" "$(cat "$test_tmp/out")"
grep -Eq '^ok - second-boot: wrong password #2 refused, prompt back after 9[01]s$' "$test_tmp/out" || fail "the refusal's time is recorded" "$(cat "$test_tmp/out")"
! grep -q '^warning' "$test_tmp/out" || fail "a refusal within 120 s has no warning" "$(cat "$test_tmp/out")"
refuse_after 200 || fail "a wrong password refused after 200 s passes" "$(cat "$test_tmp/out")"
grep -Eq '^warning - second-boot: the prompt took 20[01]s ' "$test_tmp/out" || fail "a refusal over 120 s warns" "$(cat "$test_tmp/out")"
! refuse_after 302 || fail "a wrong password not refused within 300 s fails" "$(cat "$test_tmp/out")"
grep -Fq 'not ok - second-boot: the prompt again after wrong password #2: not seen within 300s' "$test_tmp/out" || fail "the failure names the attempt and the limit" "$(cat "$test_tmp/out")"
pass "a wrong password's refusal is timed, warns over 120 s and fails over 300 s"

# Headless serial drop-in: matches kmscon.sh's omarchy_keymap_xkb for "us" so
# omarchy-provision-owner runs directly on /dev/ttyAMA0 without launching or
# relaunching kmscon.
awk '/^(kmscon_us_xkb|provision_dropin_text|vm_append_cmdline)\(\) \{/,/^}/' "$harness" >"$test_tmp/kmscon-dropin.sh"
# shellcheck source=/dev/null
source "$test_tmp/kmscon-dropin.sh"
got_xkb=$(kmscon_us_xkb <<'MAP'
# comment
uk			gb	pc105	-		terminate:ctrl_alt_bksp
us			us	pc105+inet	-		terminate:ctrl_alt_bksp				en-US,en
MAP
) || fail "kmscon_us_xkb parses the us row from kbd-model-map"
[[ $got_xkb == "us pc105+inet - terminate:ctrl_alt_bksp" ]] || fail "kmscon_us_xkb parses us row" "$got_xkb"
fallback_xkb=$(kmscon_us_xkb </dev/null) || fail "kmscon_us_xkb falls back when no us row is present"
[[ $fallback_xkb == "us - - -" ]] || fail "kmscon_us_xkb fallback tuple" "$fallback_xkb"
! kmscon_us_xkb <<<'us us "bad" - -' >/dev/null || fail "kmscon_us_xkb refuses unquotable characters"
dropin=$(provision_dropin_text "$got_xkb")
for expected in \
  '[Service]' \
  'TTYPath=/dev/ttyAMA0' \
  'TTYRows=40' \
  'TTYColumns=120' \
  'Environment=OMARCHY_KMSCON=1' \
  'Environment="OMARCHY_KMSCON_XKB=us pc105+inet - terminate:ctrl_alt_bksp"' \
  'Environment="OMARCHY_KMSCON_FACE=Noto Sans Mono CJK SC"'; do
  grep -Fxq -- "$expected" <<<"$dropin" || fail "provision_dropin_text includes $expected" "$dropin"
done
# Verify encoded kernel command-line credentials decode to exact bytes with one trailing newline.
base64_bin=base64
! base64 -w0 </dev/null >/dev/null 2>&1 && command -v gbase64 >/dev/null 2>&1 && base64_bin=gbase64
append_line=$(
  # shellcheck disable=SC2329 # invoked indirectly by vm_append_cmdline
  base64() { command "$base64_bin" "$@"; }
  # shellcheck disable=SC2034 # read by vm_append_cmdline
  kmscon_xkb=$got_xkb
  vm_append_cmdline
)
[[ $append_line != *$'\n'* ]] || fail "vm_append_cmdline emits a single kernel command line" "$append_line"
python3 - "$append_line" "$got_xkb" <<'PY' || fail "vm_append_cmdline encodes exact systemd unit-dropin credentials" "$append_line"
import base64, sys

append_line, xkb = sys.argv[1], sys.argv[2]
prefix = "systemd.set_credential_binary=systemd.unit-dropin."
creds = {}
for token in append_line.split():
    if token.startswith(prefix):
        unit, payload = token[len(prefix):].split(":", 1)
        if unit in creds:
            raise SystemExit(f"duplicate credential: {unit}")
        creds[unit] = base64.b64decode(payload, validate=True).decode()

expected_provision = (
    "[Service]\n"
    "TTYPath=/dev/ttyAMA0\n"
    "TTYRows=40\n"
    "TTYColumns=120\n"
    "Environment=OMARCHY_KMSCON=1\n"
    f'Environment="OMARCHY_KMSCON_XKB={xkb}"\n'
    'Environment="OMARCHY_KMSCON_FACE=Noto Sans Mono CJK SC"\n'
)
expected_getty = "[Unit]\nAfter=omarchy-provision-owner.service\n"
expected = {
    "omarchy-provision-owner.service": expected_provision,
    "serial-getty@ttyAMA0.service": expected_getty,
}
if creds != expected:
    raise SystemExit(f"unexpected credentials: {creds!r}")
PY
pass "headless serial drop-in derives OMARCHY_KMSCON_XKB from kbd-model-map and encodes exact systemd credentials"

# Verify effective root tries=0 parsing rejects non-zero, other-volume and superseded values.
awk '/^cmdline_root_tries_zero\(\) \{/,/^}/' "$harness" >"$test_tmp/tries-zero.sh"
# shellcheck source=/dev/null
source "$test_tmp/tries-zero.sh"
u=1111aaaa-2222-bbbb-3333-cccc4444dddd
other=2222bbbb-3333-cccc-4444-dddd5555eeee
cmdline_root_tries_zero "rd.luks.name=$u=root rd.luks.options=$u=tries=0" || fail "accepts root tries=0"
cmdline_root_tries_zero "rd.luks.name=$u=root rd.luks.options=$u=discard,tries=5,tries=0" || fail "accepts last-wins tries=0"
cmdline_root_tries_zero "rd.luks.name=$u=root rd.luks.options=$u=tries=0,tries=08" || fail "ignores invalid trailing tries=08"
cmdline_root_tries_zero "rd.luks.name=$u=root rd.luks.options=$u=tries=-0" || fail "accepts systemd -0 as 0"
cmdline_root_tries_zero "rd.luks.name=$u=root rd.luks.options=$u=tries=0b0" || fail "accepts systemd 0b0 as 0"
! cmdline_root_tries_zero "rd.luks.name=$u=root rd.luks.options=$u=tries=01" || fail "rejects tries=01"
! cmdline_root_tries_zero "rd.luks.name=$u=root rd.luks.options=$u=tries=0,tries=0b1" || fail "rejects tries=0 overridden by 0b1"
! cmdline_root_tries_zero "rd.luks.name=$u=root rd.luks.options=$u=tries=0,tries=0b+101" || fail "rejects tries=0 overridden by 0b+101"
! cmdline_root_tries_zero "rd.luks.name=$u=root rd.luks.options=$u=tries=0,tries=0o5" || fail "rejects tries=0 overridden by 0o5"
! cmdline_root_tries_zero "rd.luks.name=$u=root rd.luks.options=$other=tries=0" || fail "rejects another volume's tries=0"
! cmdline_root_tries_zero "rd.luks.name=$u=root rd.luks.options=$u=tries=0 rd.luks.options=$u=discard" || fail "rejects superseded root tries=0"
! cmdline_root_tries_zero "rd.luks.name=$u=root rd.luks.options=tries=0 rd.luks.options=$u=discard" || fail "rejects global tries=0 overridden by scoped option"
! cmdline_root_tries_zero "rd.luks.name=$u=root rd.luks.options=$u=tries=0,tries=5" || fail "rejects tries=0 overridden by tries=5"
pass "cmdline_root_tries_zero verifies effective root tries=0 without substring false positives"

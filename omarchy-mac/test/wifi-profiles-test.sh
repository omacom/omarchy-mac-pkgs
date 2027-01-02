#!/bin/bash

# NetworkManager on iwd asks a secret agent, which Omarchy does not run, for a
# new key for every network it saved before, so setup gives iwd the profile
# NetworkManager writes for a new connection.
set -euo pipefail
source "$(dirname "$0")/base-test.sh"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
helper="$ROOT/lib/wifi-iwd-profiles"
state="$work/iwd"
mkdir -p "$work/bin" "$work/nm"
cat >"$work/bin/omarchy-hw-platform" <<'STUB'
#!/bin/bash
echo aarch64-apple
STUB
stub_apple_predicate "$work/bin"
cat >"$work/bin/NetworkManager" <<'STUB'
#!/bin/bash
[[ $* == "--print-config" ]] && printf '[device]\nwifi.backend=%s\n' "${BACKEND:-iwd}"
STUB
# nmcli lists $NM/connections as TIMESTAMP:UUID:TYPE and prints fields from
# $NM/<uuid> in multiline format (with a blank line between profiles unless
# NM_NO_BLANK_SEPARATORS=1). Keys print as <hidden> without --show-secrets;
# : and \ escape unless --escape no.
cat >"$work/bin/nmcli" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >>"$NM/calls"
show_secrets=0
escape_values=1
fields=()
uuids=()
in_show=0
while (( $# > 0 )); do
  case $1 in
    --show-secrets) show_secrets=1; shift ;;
    --escape) [[ ${2:-} == "no" ]] && escape_values=0; shift 2 ;;
    --fields | --get-values)
      IFS=, read -r -a fields <<<"${2:-}"
      shift 2
      ;;
    --mode) shift 2 ;;
    --terse | -t) shift ;;
    connection) shift ;;
    show) in_show=1; shift ;;
    uuid)
      if (( in_show )); then
        uuids+=("${2:-}")
        shift 2
      else
        shift
      fi
      ;;
    *) shift ;;
  esac
done

if (( ${#uuids[@]} == 0 )); then
  [[ -f $NM/connections ]] && cat "$NM/connections"
  exit 0
fi

if [[ -n ${NM_SHOW_RC:-} ]]; then
  exit "$NM_SHOW_RC"
fi

first=1
for uuid in "${uuids[@]}"; do
  if [[ ! -f $NM/$uuid && ! -f $NM/$uuid.raw ]]; then
    printf 'Error: %s - no such connection profile.\n' "$uuid" >&2
    exit 10
  fi
  if (( first )); then
    first=0
  elif [[ ${NM_NO_BLANK_SEPARATORS:-0} != "1" ]]; then
    printf '\n'
  fi
  if [[ -f $NM/$uuid.raw ]]; then
    cat "$NM/$uuid.raw"
    continue
  fi
  index=0
  if [[ ${fields[index]:-} == "connection.uuid" ]]; then
    printf 'connection.uuid:%s\n' "$uuid"
    index=$(( index + 1 ))
  fi
  while IFS= read -r value; do
    field=${fields[index]:-}
    if [[ $field == "802-11-wireless-security.psk" ]] && (( ! show_secrets )); then
      value='<hidden>'
    fi
    if (( escape_values )); then
      value=${value//\\/\\\\}
      value=${value//:/\\:}
    fi
    printf '%s:%s\n' "$field" "$value"
    index=$(( index + 1 ))
  done <"$NM/$uuid"
done
STUB
chmod +x "$work/bin/"*
export PATH="$work/bin:$PATH" NM="$work/nm" OMARCHY_MAC_IWD_STATE="$state"

# A saved connection: UUID, last use, then id, SSID, mode, hidden, autoconnect,
# permissions and, unless the network is open, key management, flags and key.
connection() {
  echo "$2:$1:802-11-wireless" >>"$NM/connections"
  printf '%s\n' "${@:3}" >"$NM/$1"
}
hex=$(printf '0123456789abcdef%.0s' 1 2 3 4)
connection home 300 Home 'Home Net' infrastructure no yes '' wpa-psk 0 'correct horse'
connection cafe 290 Cafe "Joe's Café" infrastructure no yes '' sae 0 sesame
connection office 280 Office Office '' no yes '' wpa-psk 0 "$hex"
connection attic 270 Attic Attic infrastructure yes no '' wpa-psk 0 'up the ladder'
connection escapes 260 Escapes Escapes infrastructure no yes '' wpa-psk 0 ' back\slash:1'
# The older connection for a network is listed first.
connection shared-old 900 'Shared old' Shared infrastructure no yes '' wpa-psk 0 old-password
connection shared-new 1000 Shared Shared infrastructure no yes '' wpa-psk 0 new-password
# None of these is NetworkManager's to hand to iwd: agent-owned, unsaved and
# missing keys, a connection limited to one user, enterprise and open networks,
# an access point the Mac runs itself, and a wired Ethernet connection.
connection agent 250 Agent Agent infrastructure no yes '' wpa-psk 1 agent-password
connection unsaved 240 Unsaved Unsaved infrastructure no yes '' wpa-psk 2 unsaved-password
connection nokey 235 Nokey Nokey infrastructure no yes '' sae 0 ''
connection alice 1100 Alice Alice infrastructure no yes user:alice: wpa-psk 0 alice-password
connection campus 220 Campus Campus infrastructure no yes '' wpa-eap 0 campus-password
connection open 210 Open Open infrastructure no yes ''
connection hotspot 200 Hotspot Hotspot ap no yes '' wpa-psk 0 hotspot-password
echo '150:wired:802-3-ethernet' >>"$NM/connections"
profile() { grep -v '^#' "$state/$1.psk"; }
mode_of() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }

: >"$NM/calls"
out=$(BACKEND=wpa_supplicant "$helper") || fail 'another backend is not an error' "$out"
[[ -z $out && ! -e $state ]] || fail 'NetworkManager on wpa_supplicant gives iwd nothing' "$out"
(( $(wc -l <"$NM/calls") == 0 )) || fail 'another backend does not query nmcli' "$(<"$NM/calls")"
pass 'nothing is written unless NetworkManager is configured for iwd'

: >"$NM/calls"
out=$("$helper") || fail 'the saved networks are carried over' "$out"
(( $(wc -l <"$NM/calls") == 2 )) || fail 'all Wi-Fi profiles are fetched in one batched nmcli call' "$(<"$NM/calls")"
! grep -q 'uuid wired' "$NM/calls" || fail 'non-Wi-Fi connections are not queried for secrets' "$(<"$NM/calls")"
pass 'all Wi-Fi profiles are fetched in a single batched nmcli invocation'

[[ $(profile 'Home Net') == $'[Security]\nPassphrase=correct horse' ]] || fail 'a passphrase is carried over' "$(profile 'Home Net')"
[[ $(mode_of "$state") == 700 ]] || fail 'the iwd state directory is private to root'
for file in "$state"/*.psk; do
  [[ $(mode_of "$file") == 600 ]] || fail 'every carried-over profile is private to root' "$file"
done
[[ $(profile '=4a6f65277320436166c3a9') == $'[Security]\nPassphrase=sesame' ]] ||
  fail 'an SSID beyond letters, digits, space, - and _ is named by its bytes, and SAE takes any passphrase'
[[ $(profile Office) == $'[Security]\nPreSharedKey='"$hex" ]] || fail 'a 64-digit hex key is a pre-shared key'
[[ $(profile Attic) == $'[Settings]\nAutoConnect=false\nHidden=true\n\n[Security]\nPassphrase=up the ladder' ]] ||
  fail 'a hidden network kept from autoconnecting stays so' "$(profile Attic)"
[[ $(profile Escapes) == '[Security]'$'\n''Passphrase=\sback\\slash:1' ]] ||
  fail 'a backslash and a leading space are escaped' "$(profile Escapes)"
grep -Fxq 'Gave iwd the saved Wi-Fi network Home Net' <<<"$out" || fail 'each carried-over network is reported' "$out"
pass 'saved WPA-PSK and SAE networks get the profile NetworkManager writes for a new connection'

[[ $(LC_ALL=C ls -A "$state") == $'=4a6f65277320436166c3a9.psk\nAttic.psk\nEscapes.psk\nHome Net.psk\nOffice.psk\nShared.psk' ]] ||
  fail 'no other connection gets a profile' "$(ls -A "$state")"
[[ $(profile Shared) == $'[Security]\nPassphrase=new-password' ]] || fail 'the most recently used connection for a network wins'
pass 'agent-owned, unsaved, missing and single-user keys, enterprise, open and access point connections get none, and the newest connection wins'

printf '[Security]\nPassphrase=changed in iwd\n' >"$state/Home Net.psk"
out=$("$helper") || fail 'setup runs again' "$out"
[[ $(<"$state/Home Net.psk") == $'[Security]\nPassphrase=changed in iwd' && -z $out ]] || fail 'a profile iwd already has stays' "$out"
pass 'a profile iwd already has stays when setup runs again'

empty_nm="$work/nm-empty"
empty_state="$work/iwd-empty"
mkdir -p "$empty_nm"
echo '150:wired:802-3-ethernet' >"$empty_nm/connections"
: >"$empty_nm/calls"
out=$(NM="$empty_nm" OMARCHY_MAC_IWD_STATE="$empty_state" "$helper") || fail 'no Wi-Fi connections is not an error' "$out"
[[ -z $out && ! -e $empty_state && $(wc -l <"$empty_nm/calls") -eq 1 ]] ||
  fail 'no Wi-Fi connections skips the secret query' "$(<"$empty_nm/calls")"
pass 'no Wi-Fi connections skips the batched secret query'

vanished_nm="$work/nm-vanished"
vanished_state="$work/iwd-vanished"
mkdir -p "$vanished_nm"
echo '999:gone:802-11-wireless' >"$vanished_nm/connections"
echo '300:home:802-11-wireless' >>"$vanished_nm/connections"
echo '290:cafe:802-11-wireless' >>"$vanished_nm/connections"
cp "$NM/home" "$NM/cafe" "$vanished_nm/"
: >"$vanished_nm/calls"
out=$(NM="$vanished_nm" OMARCHY_MAC_IWD_STATE="$vanished_state" "$helper" 2>/dev/null) ||
  fail 'a vanished profile does not abort migration of remaining networks' "$out"
[[ $(LC_ALL=C ls -A "$vanished_state") == $'=4a6f65277320436166c3a9.psk\nHome Net.psk' ]] ||
  fail 'remaining Wi-Fi profiles are migrated after a vanished UUID' "$(ls -A "$vanished_state")"
[[ $(grep -v '^#' "$vanished_state/Home Net.psk") == $'[Security]\nPassphrase=correct horse' ]] ||
  fail 'fallback preserves profile contents after a vanished UUID'
[[ $(wc -l <"$vanished_nm/calls") -eq 5 ]] ||
  fail 'vanished batch falls back to per-UUID queries' "$(<"$vanished_nm/calls")"
pass 'a disappeared UUID falls back to per-UUID queries and migrates remaining networks'

noblank_state="$work/iwd-noblank"
out=$(NM_NO_BLANK_SEPARATORS=1 OMARCHY_MAC_IWD_STATE="$noblank_state" "$helper") ||
  fail 'terse multiline output without blank separators is supported' "$out"
[[ $(LC_ALL=C ls -A "$noblank_state") == $'=4a6f65277320436166c3a9.psk\nAttic.psk\nEscapes.psk\nHome Net.psk\nOffice.psk\nShared.psk' ]] ||
  fail 'all profiles migrate without blank line separators' "$(ls -A "$noblank_state")"
pass 'terse multiline output works with and without blank lines between profiles'

spoof_nm="$work/nm-spoof"
spoof_state="$work/iwd-spoof"
mkdir -p "$spoof_nm"
echo '400:spoof:802-11-wireless' >"$spoof_nm/connections"
echo '300:real-home:802-11-wireless' >>"$spoof_nm/connections"
cat >"$spoof_nm/spoof.raw" <<'RAW'
connection.uuid:spoof
connection.id:x
802-11-wireless.ssid:Home
802-11-wireless.ssid:x
802-11-wireless.ssid:Home
802-11-wireless.mode:infrastructure
802-11-wireless.hidden:no
connection.autoconnect:yes
connection.permissions:
802-11-wireless-security.key-mgmt:wpa-psk
802-11-wireless-security.psk-flags:0
802-11-wireless-security.psk:spoof-password
RAW
printf '%s\n' Home Home infrastructure no yes '' wpa-psk 0 real-password >"$spoof_nm/real-home"
out=$(NM="$spoof_nm" OMARCHY_MAC_IWD_STATE="$spoof_state" "$helper") ||
  fail 'embedded newline in a profile name does not abort migration' "$out"
[[ $(LC_ALL=C ls -A "$spoof_state") == 'Home.psk' ]] ||
  fail 'only the real Home profile is written' "$(ls -A "$spoof_state")"
[[ $(grep -v '^#' "$spoof_state/Home.psk") == $'[Security]\nPassphrase=real-password' ]] ||
  fail 'embedded newline cannot spoof another network password' "$(<"$spoof_state/Home.psk")"

spoof_noblank_state="$work/iwd-spoof-noblank"
out=$(NM="$spoof_nm" NM_NO_BLANK_SEPARATORS=1 OMARCHY_MAC_IWD_STATE="$spoof_noblank_state" "$helper") ||
  fail 'embedded newline without blank separators does not abort migration' "$out"
[[ $(LC_ALL=C ls -A "$spoof_noblank_state") == 'Home.psk' && $(grep -v '^#' "$spoof_noblank_state/Home.psk") == $'[Security]\nPassphrase=real-password' ]] ||
  fail 'embedded newline cannot spoof another network password without blank separators' "$(ls -A "$spoof_noblank_state")"
pass 'an embedded newline in a profile value skips that profile without spoofing another network'

multi_spoof_nm="$work/nm-multi-spoof"
multi_spoof_state="$work/iwd-multi-spoof"
mkdir -p "$multi_spoof_nm"
echo '500:spoof-multi:802-11-wireless' >"$multi_spoof_nm/connections"
echo '400:real-home:802-11-wireless' >>"$multi_spoof_nm/connections"
echo '300:real-work:802-11-wireless' >>"$multi_spoof_nm/connections"
cat >"$multi_spoof_nm/spoof-multi.raw" <<'RAW'
connection.uuid:spoof-multi
connection.id:Decoy
802-11-wireless.ssid:Decoy
802-11-wireless.mode:infrastructure
802-11-wireless.hidden:no
connection.autoconnect:yes
connection.permissions:
802-11-wireless-security.key-mgmt:wpa-psk
802-11-wireless-security.psk-flags:0
802-11-wireless-security.psk:decoy-password
connection.uuid:real-home
connection.id:Home
802-11-wireless.ssid:Home
802-11-wireless.mode:infrastructure
802-11-wireless.hidden:no
connection.autoconnect:yes
connection.permissions:
802-11-wireless-security.key-mgmt:wpa-psk
802-11-wireless-security.psk-flags:0
802-11-wireless-security.psk:spoofed-home
connection.uuid:real-work
connection.id:Work
802-11-wireless.ssid:Work
802-11-wireless.mode:infrastructure
802-11-wireless.hidden:no
connection.autoconnect:yes
connection.permissions:
802-11-wireless-security.key-mgmt:wpa-psk
802-11-wireless-security.psk-flags:0
802-11-wireless-security.psk:spoofed-work
RAW
printf '%s\n' Home Home infrastructure no yes '' wpa-psk 0 real-home-password >"$multi_spoof_nm/real-home"
printf '%s\n' Work Work infrastructure no yes '' wpa-psk 0 real-work-password >"$multi_spoof_nm/real-work"
: >"$multi_spoof_nm/calls"
out=$(NM="$multi_spoof_nm" OMARCHY_MAC_IWD_STATE="$multi_spoof_state" "$helper") ||
  fail 'full-record UUID spoofing falls back to per-UUID queries' "$out"
[[ $(LC_ALL=C ls -A "$multi_spoof_state") == $'Home.psk\nWork.psk' ]] ||
  fail 'full-record UUID spoofing skips the poisoned profile and writes both real profiles' "$(ls -A "$multi_spoof_state")"
[[ $(grep -v '^#' "$multi_spoof_state/Home.psk") == $'[Security]\nPassphrase=real-home-password' ]] ||
  fail 'full-record UUID spoofing preserves the first real profile password' "$(<"$multi_spoof_state/Home.psk")"
[[ $(grep -v '^#' "$multi_spoof_state/Work.psk") == $'[Security]\nPassphrase=real-work-password' ]] ||
  fail 'full-record UUID spoofing preserves the second real profile password' "$(<"$multi_spoof_state/Work.psk")"
(( $(wc -l <"$multi_spoof_nm/calls") == 5 )) ||
  fail 'full-record UUID spoofing falls back to per-UUID queries' "$(<"$multi_spoof_nm/calls")"
pass 'forged connection.uuid records inside a batch fall back to per-UUID queries without poisoning neighbors'

trunc_nm="$work/nm-trunc-spoof"
trunc_state="$work/iwd-trunc-spoof"
mkdir -p "$trunc_nm"
echo '400:spoof-trunc:802-11-wireless' >"$trunc_nm/connections"
echo '300:real-home:802-11-wireless' >>"$trunc_nm/connections"
cat >"$trunc_nm/spoof-trunc.raw" <<'RAW'
connection.uuid:spoof-trunc
connection.id:Other
802-11-wireless.ssid:Other
802-11-wireless.mode:infrastructure
802-11-wireless.hidden:no
connection.autoconnect:yes
connection.permissions:
802-11-wireless-security.key-mgmt:wpa-psk
802-11-wireless-security.psk-flags:0
802-11-wireless-security.psk:truncated-psk
connection.uuid:real-home
RAW
printf '%s\n' Home Home infrastructure no yes '' wpa-psk 0 real-home-password >"$trunc_nm/real-home"
out=$(NM="$trunc_nm" OMARCHY_MAC_IWD_STATE="$trunc_state" "$helper") ||
  fail 'forged next-UUID line in psk falls back cleanly' "$out"
[[ $(LC_ALL=C ls -A "$trunc_state") == 'Home.psk' ]] ||
  fail 'forged next-UUID line in psk does not write a truncated profile' "$(ls -A "$trunc_state")"
[[ $(grep -v '^#' "$trunc_state/Home.psk") == $'[Security]\nPassphrase=real-home-password' ]] ||
  fail 'real Home profile still migrates after a forged next-UUID psk' "$(<"$trunc_state/Home.psk")"
pass 'a forged next-UUID line inside a psk does not write a truncated profile'

blank_nm="$work/nm-embedded-blank"
blank_state="$work/iwd-embedded-blank"
mkdir -p "$blank_nm"
echo '500:blank-id:802-11-wireless' >"$blank_nm/connections"
echo '400:blank-psk:802-11-wireless' >>"$blank_nm/connections"
echo '300:real-home:802-11-wireless' >>"$blank_nm/connections"
cat >"$blank_nm/blank-id.raw" <<'RAW'
connection.uuid:blank-id
connection.id:x

y
802-11-wireless.ssid:BlankId
802-11-wireless.mode:infrastructure
802-11-wireless.hidden:no
connection.autoconnect:yes
connection.permissions:
802-11-wireless-security.key-mgmt:wpa-psk
802-11-wireless-security.psk-flags:0
802-11-wireless-security.psk:blank-id-password
RAW
cat >"$blank_nm/blank-psk.raw" <<'RAW'
connection.uuid:blank-psk
connection.id:BlankPsk
802-11-wireless.ssid:BlankPsk
802-11-wireless.mode:infrastructure
802-11-wireless.hidden:no
connection.autoconnect:yes
connection.permissions:
802-11-wireless-security.key-mgmt:wpa-psk
802-11-wireless-security.psk-flags:0
802-11-wireless-security.psk:x

y
RAW
printf '%s\n' Home Home infrastructure no yes '' wpa-psk 0 real-home-password >"$blank_nm/real-home"
out=$(NM="$blank_nm" OMARCHY_MAC_IWD_STATE="$blank_state" "$helper") ||
  fail 'embedded blank lines in profile fields do not abort migration' "$out"
[[ $(LC_ALL=C ls -A "$blank_state") == 'Home.psk' ]] ||
  fail 'profiles with embedded blank lines are skipped' "$(ls -A "$blank_state")"
[[ $(grep -v '^#' "$blank_state/Home.psk") == $'[Security]\nPassphrase=real-home-password' ]] ||
  fail 'valid profiles still migrate alongside embedded blank lines' "$(<"$blank_state/Home.psk")"
pass 'embedded blank lines in connection.id or psk are skipped cleanly'

trailing_nm="$work/nm-trailing-nl"
trailing_state="$work/iwd-trailing-nl"
mkdir -p "$trailing_nm"
echo '400:trailing-new:802-11-wireless' >"$trailing_nm/connections"
echo '300:older-valid:802-11-wireless' >>"$trailing_nm/connections"
echo '200:trailing-last:802-11-wireless' >>"$trailing_nm/connections"
printf '%s\n' \
  'connection.uuid:trailing-new' \
  'connection.id:Home New' \
  '802-11-wireless.ssid:Home' \
  '802-11-wireless.mode:infrastructure' \
  '802-11-wireless.hidden:no' \
  'connection.autoconnect:yes' \
  'connection.permissions:' \
  '802-11-wireless-security.key-mgmt:wpa-psk' \
  '802-11-wireless-security.psk-flags:0' \
  '802-11-wireless-security.psk:wrong-truncated' \
  '' >"$trailing_nm/trailing-new.raw"
printf '%s\n' 'Home Old' Home infrastructure no yes '' wpa-psk 0 older-valid-password >"$trailing_nm/older-valid"
printf '%s\n' \
  'connection.uuid:trailing-last' \
  'connection.id:Trailing Last' \
  '802-11-wireless.ssid:Trailing' \
  '802-11-wireless.mode:infrastructure' \
  '802-11-wireless.hidden:no' \
  'connection.autoconnect:yes' \
  'connection.permissions:' \
  '802-11-wireless-security.key-mgmt:wpa-psk' \
  '802-11-wireless-security.psk-flags:0' \
  '802-11-wireless-security.psk:wrong-truncated' \
  '' >"$trailing_nm/trailing-last.raw"
out=$(NM="$trailing_nm" OMARCHY_MAC_IWD_STATE="$trailing_state" "$helper") ||
  fail 'trailing newline in psk does not abort migration' "$out"
[[ $(LC_ALL=C ls -A "$trailing_state") == 'Home.psk' ]] ||
  fail 'trailing newline profiles are skipped while valid ones still migrate' "$(ls -A "$trailing_state")"
[[ $(grep -v '^#' "$trailing_state/Home.psk") == $'[Security]\nPassphrase=older-valid-password' ]] ||
  fail 'skipping a newer profile with a trailing newline lets the older valid connection win' "$(<"$trailing_state/Home.psk")"
pass 'a trailing newline in psk is skipped rather than written truncated'

rc=0
err_file="$work/nm-err.stderr"
out=$(NM="$vanished_nm" NM_SHOW_RC=8 OMARCHY_MAC_IWD_STATE="$work/iwd-err" "$helper" 2>"$err_file") || rc=$?
[[ $rc -eq 0 && ! -e $work/iwd-err && -s $err_file ]] ||
  fail 'nmcli details error warns and exits 0 without writing profiles' "rc=$rc out=$out err=$(<"$err_file")"
grep -qi 'warning' "$err_file" || fail 'nmcli details error prints a warning' "$(<"$err_file")"
pass 'nmcli details errors warn on stderr and exit 0 so setup carries on'

fail_mv_bin="$work/bin-fail-mv"
mkdir -p "$fail_mv_bin"
cat >"$fail_mv_bin/mv" <<'STUB'
#!/bin/bash
exit 1
STUB
chmod +x "$fail_mv_bin/mv"

fail_mktemp_bin="$work/bin-fail-mktemp"
mkdir -p "$fail_mktemp_bin"
cat >"$fail_mktemp_bin/mktemp" <<'STUB'
#!/bin/bash
exit 1
STUB
chmod +x "$fail_mktemp_bin/mktemp"

fail_batch_state="$work/iwd-fail-batch-mv"
rc=0
out=$(PATH="$fail_mv_bin:$PATH" OMARCHY_MAC_IWD_STATE="$fail_batch_state" "$helper" 2>/dev/null) || rc=$?
(( rc != 0 )) && [[ -z $(LC_ALL=C ls -A "$fail_batch_state") ]] ||
  fail 'batch write failure exits non-zero and leaves no profile or temp file' "rc=$rc files=$(ls -A "$fail_batch_state")"

fail_batch_mktemp_state="$work/iwd-fail-batch-mktemp"
rc=0
out=$(PATH="$fail_mktemp_bin:$PATH" OMARCHY_MAC_IWD_STATE="$fail_batch_mktemp_state" "$helper" 2>/dev/null) || rc=$?
(( rc != 0 )) && [[ -z $(LC_ALL=C ls -A "$fail_batch_mktemp_state") ]] ||
  fail 'batch mktemp failure exits non-zero and leaves no profile' "rc=$rc files=$(ls -A "$fail_batch_mktemp_state")"

fail_fallback_state="$work/iwd-fail-fallback-mv"
rc=0
out=$(PATH="$fail_mv_bin:$PATH" NM="$vanished_nm" OMARCHY_MAC_IWD_STATE="$fail_fallback_state" "$helper" 2>/dev/null) || rc=$?
(( rc != 0 )) && [[ -z $(LC_ALL=C ls -A "$fail_fallback_state") ]] ||
  fail 'per-UUID fallback write failure exits non-zero and leaves no profile or temp file' "rc=$rc files=$(ls -A "$fail_fallback_state")"

fail_fallback_mktemp_state="$work/iwd-fail-fallback-mktemp"
rc=0
out=$(PATH="$fail_mktemp_bin:$PATH" NM="$vanished_nm" OMARCHY_MAC_IWD_STATE="$fail_fallback_mktemp_state" "$helper" 2>/dev/null) || rc=$?
(( rc != 0 )) && [[ -z $(LC_ALL=C ls -A "$fail_fallback_mktemp_state") ]] ||
  fail 'per-UUID fallback mktemp failure exits non-zero and leaves no profile' "rc=$rc files=$(ls -A "$fail_fallback_mktemp_state")"

pass 'write failures exit non-zero and leave no partial profiles on batch and fallback paths'

grep -Fxq '  "$root/usr/lib/omarchy-mac/wifi-iwd-profiles"' \
  < <(sed -n '/^if \[\[ -z \$root \]\]; then$/,/^fi$/p' "$ROOT/bin/omarchy-mac-setup-system") ||
  fail 'system setup runs the helper on the live machine only'
pass 'system setup gives iwd the saved networks on the live machine only'

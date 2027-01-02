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
# $NM/<uuid> in multiline format (without blank separators in terse mode).
# Keys print as <hidden> without --show-secrets; : and \ escape unless --escape no.
cat >"$work/bin/nmcli" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >>"$NM/calls"
show_secrets=0
escape_values=1
terse=0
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
    --terse | -t) terse=1; shift ;;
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
  if [[ ! -f $NM/$uuid ]]; then
    printf 'Error: %s - no such connection profile.\n' "$uuid" >&2
    exit 10
  fi
  if (( first )); then
    first=0
  elif (( ! terse )); then
    printf '\n'
  fi
  index=0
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

rc=0
out=$(NM="$vanished_nm" NM_SHOW_RC=8 OMARCHY_MAC_IWD_STATE="$work/iwd-err" "$helper" 2>/dev/null) || rc=$?
[[ $rc -eq 8 && ! -e $work/iwd-err ]] || fail 'fatal nmcli errors are propagated' "rc=$rc out=$out"
pass 'fatal nmcli errors propagate their exit status'

grep -Fxq '  "$root/usr/lib/omarchy-mac/wifi-iwd-profiles"' \
  < <(sed -n '/^if \[\[ -z \$root \]\]; then$/,/^fi$/p' "$ROOT/bin/omarchy-mac-setup-system") ||
  fail 'system setup runs the helper on the live machine only'
pass 'system setup gives iwd the saved networks on the live machine only'

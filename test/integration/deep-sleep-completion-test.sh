#!/bin/bash
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/runtime-test.sh"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
"$MAC/install" "$work"
cp "$ROOT/bin/omarchy" "$work/usr/bin/"
export PATH="$work/usr/bin:$PATH" OMARCHY_SYSTEM_BIN_DIR="" OMARCHY_PACKAGED_BIN_DIR="$work/usr/bin"
export OMARCHY_MAC_SEP_ROOT="$work/root" OMARCHY_MAC_SEP_HELPER="$work/helper"
printf '#!/bin/bash\nexit 0\n' >"$work/usr/bin/omarchy-hw-apple-silicon"
printf '#!/bin/bash\nexit 0\n' >"$work/usr/bin/journalctl"
printf '#!/bin/bash\nprintf "on\\talready-running\\tno\\ttest fixture\\n"\n' >"$work/helper"
chmod +x "$work/usr/bin/omarchy-hw-apple-silicon" "$work/usr/bin/journalctl" "$work/helper"

complete_sleep() {
  bash -c '
    source "$ROOT/default/bash/completions"
    COMP_WORDS=(omarchy mac deep sleep "$@")
    COMP_CWORD=$(( ${#COMP_WORDS[@]} - 1 ))
    _omarchy_complete
    printf "%s\n" "${COMPREPLY[@]}"
  ' bash "$@"
}

commands=$(complete_sleep "")
for command in on off status last; do
  grep -qx "$command" <<<"$commands" || fail "deep sleep completes $command" "$commands"
done
[[ -z $(complete_sleep status l) && -z $(complete_sleep status --json "") ]] || fail 'last is not an argument to status'
[[ -z $(complete_sleep last -) ]] || fail 'last takes no flags'
pass 'deep sleep completes last alongside status'

[[ $(omarchy mac deep sleep last) == "No suspend attempt"* ]] || fail 'last reads the empty journal'
status=$(omarchy mac deep sleep status)
[[ $status == "Deep sleep is on: test fixture." && $(omarchy mac deep sleep) == "$status" ]] || fail 'status remains the default'
[[ $(omarchy mac deep sleep --help) == *"status [--json]"* ]] || fail 'help explains the status flag'
omarchy mac deep sleep status --json | jq -e '.state == "on"' >/dev/null || fail 'status still accepts --json'
pass 'deep sleep routes last, defaults to status and documents its JSON form'

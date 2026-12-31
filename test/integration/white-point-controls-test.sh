#!/bin/bash
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/runtime-test.sh"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
"$MAC/install" "$work"
cp "$ROOT/bin/omarchy" "$work/usr/bin/"
export PATH="$work/usr/bin:$PATH" OMARCHY_SYSTEM_BIN_DIR="" OMARCHY_PACKAGED_BIN_DIR="$work/usr/bin"
export HOME="$work/home" XDG_RUNTIME_DIR="$work/run" OMARCHY_IIO_DEVICES_DIR="$work/devices"
mkdir -p "$HOME" "$XDG_RUNTIME_DIR" "$OMARCHY_IIO_DEVICES_DIR"
printf '#!/bin/bash\nexit 0\n' >"$work/usr/bin/omarchy-hw-apple-silicon"
cat >"$work/usr/bin/systemctl" <<'SH'
#!/bin/bash
[[ $* == "--user show --property=ActiveState --value omarchy-display-white-point-auto.service" ]] || exit 1
echo inactive
SH
chmod +x "$work/usr/bin/omarchy-hw-apple-silicon" "$work/usr/bin/systemctl"

# With no sensor the loop exits quietly. The router must still allow it to run.
omarchy display white point auto || fail 'the white point loop takes no mandatory arguments'
[[ $(omarchy display white point auto status) == $'Automatic white point is off.\nThe user service is inactive.\nNo colour sensor is available.' ]] || fail 'route to status'
[[ $(omarchy display white point auto --map-cct 6500) == 6500 ]] || fail 'route to colour mapping'
pass 'white point controls preserve the loop and colour mapping commands'

complete_white_point() {
  bash -c '
    source "$ROOT/default/bash/completions"
    COMP_WORDS=(omarchy display white point auto "$@")
    COMP_CWORD=$(( ${#COMP_WORDS[@]} - 1 ))
    _omarchy_complete
    printf "%s\n" "${COMPREPLY[@]}"
  ' bash "$@"
}

choices=$(complete_white_point "")
for action in on off status; do
  grep -qx "$action" <<<"$choices" || fail "white point completes $action" "$choices"
  [[ -z $(complete_white_point "$action" "") ]] || fail "$action takes no colour temperature"
done
pass 'white point completes on, off and status without a kelvin argument'

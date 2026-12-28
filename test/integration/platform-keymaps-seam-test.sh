#!/bin/bash
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/runtime-test.sh"

# omarchy-mac names the Mac's keymaps in the platform root (keymaps). Omarchy's
# setup must turn each layout it offers into that keymap, and give the disk
# prompt, the desktop and kmscon the XKB layout beside it.

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

"$MAC/install" "$tmp/pkg" >/dev/null
ln -s "$tmp/pkg/usr/share/omarchy-platform" "$tmp/platform"
platform_root_copy "$ROOT/install/provisioning/setup-form.sh" "$tmp/setup-form.sh" "$tmp/platform"

cat >"$tmp/setup" <<'SETUP'
#!/bin/bash
set -euo pipefail
source "${BASH_SOURCE[0]%/*}/setup-form.sh"
source "$OMARCHY_PATH/install/provisioning/kmscon.sh"
layouts() { printf '%s\n' "$OMARCHY_KEYBOARD_LAYOUTS"; }
picked() {
  label=$1
  gum() { printf '%s\n' "$label"; }
  omarchy_prompt_keyboard
  printf '%s\n' "$keyboard"
}
"$@"
SETUP
setup() { OMARCHY_PATH="$ROOT" OMARCHY_FORM_DEFAULTS="$tmp/none" bash "$tmp/setup" "$@"; }

offered=$(setup layouts)
rows=0
while read -r pc mac layout variant; do
  label=$(awk -F'|' -v keymap="$pc" '$2 == keymap { print $1; exit }' <<<"$offered")
  [[ -n $label ]] || fail "setup offers the $pc keymap omarchy-mac replaces"
  [[ $(setup picked "$label") == "$mac" ]] || fail "picking $label on a Mac gives $mac" "$(setup picked "$label")"
  settings=$(setup omarchy_keymap_xkb_settings "$mac")
  grep -qx "XKBLAYOUT=$layout" <<<"$settings" && grep -qx "XKBVARIANT=$variant" <<<"$settings" ||
    fail "vconsole.conf gives $mac the XKB layout $layout($variant)" "$settings"
  [[ $(setup omarchy_keymap_xkb "$mac") == "$layout - $variant -" ]] ||
    fail "kmscon types $mac as $layout($variant)" "$(setup omarchy_keymap_xkb "$mac")"
  rows=$((rows + 1))
done < <(grep -Ev '^[[:space:]]*(#|$)' "$tmp/platform/keymaps")
((rows > 0)) || fail "omarchy-mac names keymaps"
[[ $(setup picked "English (US)") == "us" ]] || fail "English (US) stays us on a Mac"
pass "setup gives a Mac its own keymap and XKB layout for each of the $rows layouts omarchy-mac names"

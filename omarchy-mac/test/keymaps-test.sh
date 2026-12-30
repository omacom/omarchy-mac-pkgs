#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
stage=$work/stage keymaps=$work/stage/usr/share/kbd/keymaps
mkdir -p "$stage/usr/share/kbd"
cp -R /usr/share/kbd/keymaps "$keymaps"
rm -f "$keymaps"/i386/*/apple-*
"$ROOT/install" "$stage"

# The keymap files a name matches in mkinitcpio's sd-vconsole hook, which then
# follows the include lines of each. The regex is the hook's own, typo included.
lookup() { LC_ALL=C.UTF-8 find "$keymaps" -type f -regex ".*/$1\(\.map\|\.inc\)?\(\.gz\|\.bz2|\.zst\)?"; }
bundle() {
  local file command rest found
  found=$(lookup "$1")
  [[ -n $found ]] || fail "the boot image finds $1, which $2 needs"
  while IFS= read -r file; do
    while read -r command rest; do
      [[ $command != "include" ]] || bundle "${rest//\"/}" "${file##*/}"
    done < <(zcat -f "$file")
  done <<<"$found"
}

rows=$work/rows
grep -Ev '^[[:space:]]*(#|$)' "$stage/usr/share/omarchy-platform/keymaps" >"$rows"
# The layouts the Mac manual says are the Mac versions.
[[ $(awk '{print $1}' "$rows" | LC_ALL=C sort | xargs) == "de-latin1 de_CH-latin1 dk-latin1 fr-latin1 fr_CH-latin1 is-latin1 nl pt-latin1 uk" ]] ||
  fail "the platform file names the layouts the manual lists, and no others" "$(<"$rows")"
while read -r pc mac _ variant extra; do
  [[ -n $variant && -z $extra && $mac == "apple-$pc" ]] || fail "each line names a keymap, its apple- keymap, an XKB layout and a variant" "$pc"
  pc_file=$(find "$keymaps/i386" -name "$pc.map.gz")
  [[ -f $pc_file ]] || fail "kbd has the $pc keymap setup offers"
  [[ -f ${pc_file%/*}/$mac.map ]] || fail "$mac is beside $pc"
  bundle "$mac" "$mac"
  # Setup stops on an encrypted Mac when omarchy-mac-boot cannot load the keymap
  # from the boot image, which it tries without --unicode.
  loadkeys -q -b "${pc_file%/*}/$mac.map" >/dev/null </dev/null || fail "omarchy-mac-boot can load $mac"
done <"$rows"
[[ $(cd "$ROOT/share/kbd/keymaps/i386" && printf '%s\n' */* | sed 's|.*/||; s|\.map$||' | sort) == "$(awk '{print $2}' "$rows" | sort)" ]] ||
  fail "every keymap the package ships has a line in the platform file"
pass "each Mac keymap stands beside the PC one it replaces, and loads from the boot image"

python3 "$ROOT/test/keymaps.py" check || fail "each Mac keymap types what its XKB layout types"
pass "each Mac keymap types the Latin-1 characters, euro and dead keys its XKB layout types, with Shift and Right Option"

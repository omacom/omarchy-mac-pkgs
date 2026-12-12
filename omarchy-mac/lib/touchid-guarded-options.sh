#!/bin/bash
# Sourced by touchid-options with the setup lock held. Only a checked
# insertion may enable writes. Autoload must never inherit that permission.
# Offline upgrades may see the builder's device tree. Identify old
# guarded options by the header and line the package wrote together.
if [[ $mode == "--migrate" ]]; then
  [[ -f $options && ! -L $options ]] || exit 0
  if [[ -r $tree/compatible ]] && ! systemd-detect-virt --quiet --chroot; then
    guarded_m1 || exit 0
  else
    awk -v header="$managed_header" '
      previous == header && /^options apple_sep xart_writes=1 provision_keybag=1 (xart_guard=1 )?xart_guard_pins=1([[:space:]]|$)/ { found = 1 }
      { previous = $0 }
      END { exit !found }
    ' "$options" || exit 0
  fi
fi

# Package upgrades must not adopt a manual setup, including the pin-only
# configuration used on Aurora 11. Leave an administrator's mask in place.
if [[ -L $options ]]; then
  if [[ $mode == "--write" ]]; then
    echo "Touch ID cannot install read-only defaults over a symlink at $options." >&2
    exit 1
  fi
  exit 0
fi
if [[ -f $options && $mode != "--write" ]] && ! grep -Fxq "$managed_header" "$options" &&
  ! grep -Eq '(^|[[:space:]])(xart[-_]writes|provision[-_]keybag)=' "$options"; then
  exit 0
fi

saved_comment="# Read-only defaults for retained Apple SEP driver settings."
passive='options apple_sep xart_writes=0 provision_keybag=0'
settings=$(printf '%s\n' 'blacklist apple_sep' "$passive")

if [[ ! -e $agreed || $mode == "--remove" ]]; then
  mode=--remove
  [[ -e $options || -L $options ]] || exit 0
fi

custom_settings() {
  [[ -e $options || -L $options ]] || return 0
  [[ -f $options ]] || return 1
  # Remove our old options, preserving custom UUIDs, stricter settings and
  # unrelated directives. An ambiguous write setting becomes an explicit deny.
  awk -v header="$managed_header" -v saved="$saved_comment" -v passive="$passive" '
    {
      while (sub(/\\$/, "")) {
        if ((getline suffix) != 1) exit 1
        $0 = $0 suffix
      }
    }
    $0 == header { managed = 1; next }
    $0 == saved { managed = 3; next }
    $0 == "blacklist apple_sep" && managed == 1 { managed = 2; next }
    $0 == passive && managed == 2 { managed = 0; next }
    managed == 3 && /^options apple_sep (xart_writes=0( provision_keybag=0)?|provision_keybag=0)$/ { managed = 0; next }
    { managed = 0 }
    $1 == "options" && ($2 == "apple_sep" || $2 == "apple-sep") {
      opts = ""
      for (i = 3; i <= NF; i++) {
        field = $i
        split(field, parts, "=")
        key = parts[1]
        gsub(/-/, "_", key)
        if (key == "xart_writes" || key == "provision_keybag") {
          if (field == parts[1] "=1") continue
          if (denied[key]++) continue
          field = key "=0"
        } else if ((key == "xart_guard" || key == "xart_guard_pins") && field == parts[1] "=1") continue
        opts = opts " " field
      }
      if (opts) print "options apple_sep" opts
      next
    }
    { print }
  ' "$options"
}
custom=$(custom_settings) || exit 1
if [[ $mode == "--remove" ]]; then
  if [[ -z ${custom//[[:space:]]/} ]]; then
    rm -f "$options"
    exit $?
  else
    defaults=()
    for option in xart_writes=0 provision_keybag=0; do
      grep -Eq "^options apple_sep (.*[[:space:]])?$option([[:space:]]|$)" <<<"$custom" || defaults+=("$option")
    done
    content=$custom
    if (( ${#defaults[@]} )); then
      content=$(printf '%s\n' "$saved_comment" "options apple_sep ${defaults[*]}" "$custom")
    fi
  fi
else
  content=$(printf '%s\n' "$managed_header" "$settings")
  [[ -z $custom ]] || content+=$'\n'"$custom"
fi

cmp -s "$options" <(printf '%s\n' "$content") && exit 0
mkdir -p -m 0755 "${options%/*}" || exit 1
temporary=$(mktemp "${options%/*}/.omarchy-mac-touchid.XXXXXX") || exit 1
trap 'rm -f "$temporary"' EXIT
printf '%s\n' "$content" >"$temporary"
chmod 0644 "$temporary"
mv -fT "$temporary" "$options"

#!/bin/bash
# Sourced by touchid-options. Only a checked insertion may enable writes.
# Autoload must never inherit that permission.
saved_comment="# Read-only defaults for retained Apple SEP driver settings."
passive='options apple_sep xart_writes=0 provision_keybag=0'

# Recognize only whole package-written blocks. An owner can retain the
# comment while replacing the settings, or add directives after the block.
managed_lines=0
if [[ -f $options && ! -L $options ]]; then
  mapfile -t -n 3 lines <"$options"
  if [[ ${lines[0]:-} == "$managed_header" ]]; then
    if [[ ${lines[1]:-} == "blacklist apple_sep" && ${lines[2]:-} == "$passive" ]]; then
      managed_lines=3
    elif [[ ${lines[1]:-} =~ ^options\ apple_sep\ xart_writes=1\ provision_keybag=1\ (xart_guard=1\ )?xart_guard_pins=1$ ]]; then
      managed_lines=2
    fi
  fi
fi

if [[ $mode == "--is-managed" ]]; then
  # Only this block lets the loader discount one matching read-only line
  # in modprobe's merged configuration.
  (( managed_lines == 3 )) || exit 1
  exit 0
fi

if [[ -L $options ]]; then
  if [[ $mode == "--write" ]]; then
    echo "Touch ID cannot install read-only defaults over a symlink at $options." >&2
    exit 1
  fi
  exit 0
fi
if [[ $mode == "--migrate" ]]; then
  [[ -f $options ]] || exit 0
  if [[ -r $tree/compatible ]] && ! systemd-detect-virt --quiet --chroot; then
    guarded_m1 || exit 0
  else
    # An offline target may see the builder's device tree.
    (( managed_lines )) || exit 0
  fi
fi

# A manual marker may belong to settings in a different drop-in. Never
# create defaults for an unsupported kernel or infer support from the host
# while preparing another root.
if [[ ! -e $options && ( $mode == "--sync" || $mode == "--ensure" ) ]]; then
  [[ -z $root && -e $agreed ]] && "$helpers/touchid-kernel-ready" image apple_sep || exit 0
fi

if [[ -e $options ]] && (( ! managed_lines )); then
  [[ -f $options ]] || exit 1
  if is_managed; then
    managed_lines=2
  elif [[ $mode != "--write" ]]; then
    # Never adopt a manual configuration during upgrade, boot or revisit.
    exit 0
  elif [[ ${lines[0]:-} == "$saved_comment" &&
    ${lines[1]:-} =~ ^options\ apple_sep\ (xart_writes=0(\ provision_keybag=0)?|provision_keybag=0)$ ]]; then
    managed_lines=2
  fi
fi

if [[ ! -e $agreed || $mode == "--remove" ]]; then
  mode=--remove
  [[ -e $options ]] || exit 0
elif (( managed_lines == 3 )); then
  exit 0
fi

# Keep the owner's lines verbatim, including stricter settings and OS UUIDs.
# When opting out, retain a read-only default for each missing control.
custom() {
  if [[ -f $options ]]; then
    tail -n "+$((managed_lines + 1))" -- "$options"
  fi
}
mkdir -p -m 0755 "${options%/*}"
temporary=$(mktemp "${options%/*}/.omarchy-mac-touchid.XXXXXX")
trap 'rm -f "$temporary"' EXIT
if [[ $mode == "--remove" ]]; then
  retained=$(custom)
  if [[ -z ${retained//[[:space:]]/} ]]; then
    rm -f -- "$options"
    exit 0
  fi
  defaults=()
  for option in xart_writes=0 provision_keybag=0; do
    grep -Eq "^options apple_sep (.*[[:space:]])?$option([[:space:]]|$)" <<<"$retained" || defaults+=("$option")
  done
  if (( ${#defaults[@]} )); then
    printf '%s\n' "$saved_comment" "options apple_sep ${defaults[*]}" >"$temporary"
  fi
else
  printf '%s\n' "$managed_header" 'blacklist apple_sep' "$passive" >"$temporary"
fi
custom >>"$temporary"
chmod 0644 "$temporary"
mv -fT "$temporary" "$options"

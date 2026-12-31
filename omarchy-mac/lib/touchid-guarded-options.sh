#!/bin/bash
# Sourced by touchid-options. Only a checked insertion may enable writes.
# Autoload must never inherit that permission.

# shellcheck disable=SC2154
# Inputs from touchid-options: options, managed_header, mode, passive_style,
# passive_args, tree, root, agreed, helpers.
saved_comment="# Read-only defaults for retained Apple SEP driver settings."
saved_retained_comment="# Retained Apple SEP driver settings; read-only defaults managed by omarchy-mac."
passive_v72='options apple_sep xart_writes=0 provision_keybag=0'
passive_v73='options apple_sep keystore_only=1'
passive_both='options apple_sep keystore_only=1 xart_writes=0 provision_keybag=0'
passive="options apple_sep ${passive_args:-keystore_only=1 xart_writes=0 provision_keybag=0}"

# Match kmod's alias_normalize(): map - to _ outside [...] character ranges.
normalize_mod_pattern() {
  local raw=$1 output="" character index in_bracket=0
  if [[ $raw != *-* ]]; then
    normalized=$raw
    return 0
  fi
  for ((index = 0; index < ${#raw}; index++)); do
    character=${raw:index:1}
    if [[ $character == "[" ]] && (( ! in_bracket )); then
      in_bracket=1
    elif [[ $character == "]" ]] && (( in_bracket )); then
      in_bracket=0
    elif [[ $character == "-" ]] && (( ! in_bracket )); then
      character="_"
    fi
    output+=$character
  done
  normalized=$output
}

# Parse retained owner lines with kmod freadline_wrapped(), libkmod-config
# concatenation, Linux lib/cmdline.c next_arg(), and kernel/params.c "--".
scan_retained_options() {
  local raw_output line kind first second pattern target normalized=""
  local -a parsed=()
  raw_output=$(
    awk '
      function process_line(line,    rest, directive, first, second, normalized_name) {
        sub(/^[[:space:]]+/, "", line)
        if (line == "" || substr(line, 1, 1) == "#") return
        if (!match(line, /^[^[:space:]]+/)) return
        directive = substr(line, 1, RLENGTH)
        rest = substr(line, RLENGTH + 1)
        sub(/^[[:space:]]+/, "", rest)
        if (!match(rest, /^[^[:space:]]+/)) return
        first = substr(rest, 1, RLENGTH)
        rest = substr(rest, RLENGTH + 1)
        sub(/^[[:space:]]+/, "", rest)
        if (directive == "options" || directive == "install" || directive == "remove" ||
            directive == "blacklist" || directive == "mask" || directive == "softdep" ||
            directive == "weakdep") {
          candidates[++candidate_count] = "p\t" first
        } else if (directive == "alias") {
          second = ""
          if (match(rest, /^[^[:space:]]+/)) {
            second = substr(rest, 1, RLENGTH)
          }
          candidates[++candidate_count] = "a\t" first "\t" second
        }
        if (directive != "options") return
        normalized_name = first
        gsub(/-/, "_", normalized_name)
        if (normalized_name != "apple_sep") return
        targets_sep = 1
        if (rest != "") {
          all_args = (all_args == "" ? rest : all_args " " rest)
        }
      }
      {
        n = length($0)
        for (i = 1; i <= n; i++) {
          c = substr($0, i, 1)
          if (esc) {
            buf = buf c
            esc = 0
          } else if (c == "\\") {
            esc = 1
          } else {
            buf = buf c
          }
        }
        if (esc) {
          esc = 0
        } else {
          process_line(buf)
          buf = ""
        }
      }
      END {
        if (buf != "") process_line(buf)
        override = 0; has_ko = 0; has_xw = 0; has_pk = 0; no_append = 0
        in_quote = 0
        pos = 1
        alen = length(all_args)
        while (pos <= alen) {
          while (pos <= alen && substr(all_args, pos, 1) ~ /[[:space:]]/) pos++
          if (pos > alen) break
          quoted = 0; in_quote = 0
          if (substr(all_args, pos, 1) == "\"") {
            pos++; quoted = 1; in_quote = 1
          }
          start = pos; eq = 0
          while (pos <= alen) {
            c = substr(all_args, pos, 1)
            if (!in_quote && c ~ /[[:space:]]/) break
            if (eq == 0 && pos > start && c == "=") eq = pos
            if (c == "\"") in_quote = !in_quote
            pos++
          }
          end = pos - 1
          if (eq == 0) {
            key = substr(all_args, start, end - start + 1)
            if (quoted && end >= start && substr(all_args, end, 1) == "\"") {
              key = substr(key, 1, length(key) - 1)
            }
            has_val = 0; val = ""
          } else {
            key = substr(all_args, start, eq - start)
            vstart = eq + 1; vend = end
            if (vstart <= vend && substr(all_args, vstart, 1) == "\"") {
              vstart++
              if (vend >= vstart && substr(all_args, vend, 1) == "\"") vend--
            } else if (quoted && vend >= start && substr(all_args, vend, 1) == "\"") {
              vend--
            }
            val = (vstart <= vend) ? substr(all_args, vstart, vend - vstart + 1) : ""
            has_val = 1
          }
          if (!has_val && key == "--") {
            no_append = 1
            break
          }
          gsub(/-/, "_", key)
          if (!has_val) {
            if (key == "keystore_only" || key == "xart_writes" || key == "provision_keybag") override = 1
          } else if (key == "keystore_only") {
            if (val == "1") has_ko = 1
            else override = 1
          } else if (key == "xart_writes") {
            if (val == "0") has_xw = 1
            else override = 1
          } else if (key == "provision_keybag") {
            if (val == "0") has_pk = 1
            else override = 1
          }
        }
        if (in_quote) no_append = 1
        printf "%d %d %d %d %d %d\n", override, has_ko, has_xw, has_pk, no_append, targets_sep + 0
        for (i = 1; i <= candidate_count; i++) {
          print candidates[i]
        }
      }
    ' <<<"$1"
  ) || return 1
  mapfile -t parsed <<<"$raw_output"
  [[ ${parsed[0]:-} =~ ^[01]\ [01]\ [01]\ [01]\ [01]\ [01]$ ]] || return 1
  read -r trailing_override retained_has_keystore_only retained_has_xart_writes \
    retained_has_provision_keybag blocks_append retained_targets_sep <<<"${parsed[0]}"
  if (( ! retained_targets_sep )); then
    for line in "${parsed[@]:1}"; do
      IFS=$'\t' read -r kind first second <<<"$line"
      normalize_mod_pattern "$first"
      pattern=$normalized
      # shellcheck disable=SC2053
      if [[ apple_sep == $pattern ]]; then
        retained_targets_sep=1
        break
      fi
      if [[ $kind == "a" && -n $second ]]; then
        normalize_mod_pattern "$second"
        target=$normalized
        if [[ $target == "apple_sep" ]]; then
          retained_targets_sep=1
          break
        fi
      fi
    done
  fi
}

retained_has_option() {
  case $1 in
    keystore_only=1) (( retained_has_keystore_only )) ;;
    xart_writes=0) (( retained_has_xart_writes )) ;;
    provision_keybag=0) (( retained_has_provision_keybag )) ;;
    *) return 1 ;;
  esac
}

# Exact-match the three complete passive sets emitted for managed, blacklisted,
# and appended opt-out blocks.
is_complete_passive_line() {
  [[ $1 == "$passive_v72" || $1 == "$passive_v73" || $1 == "$passive_both" ]]
}

required_defaults_for() {
  case $1 in
    both) printf '%s\n' keystore_only=1 xart_writes=0 provision_keybag=0 ;;
    73) printf '%s\n' keystore_only=1 ;;
    72) printf '%s\n' xart_writes=0 provision_keybag=0 ;;
  esac
}

# True iff a leading 2-line saved-defaults header could have been generated by
# this package for at least one kernel style (73, 72, both) given retained lines.
is_valid_leading_saved_line() {
  local line=$1 style opt list
  scan_retained_options "$2" || exit 1
  (( retained_targets_sep && ! trailing_override )) || return 1
  for style in 73 72 both; do
    list=""
    while IFS= read -r opt; do
      if ! retained_has_option "$opt"; then
        list="${list:+$list }$opt"
      fi
    done < <(required_defaults_for "$style")
    if [[ -n $list && $line == "options apple_sep $list" ]]; then
      return 0
    fi
  done
  return 1
}

# Never create /etc/modprobe.d/omarchy-mac-touchid.conf if a same-basename
# drop-in already exists in a lower-priority directory (kmod would shadow it).
same_name_shadowed() {
  local base=${options##*/} dir dirs
  dirs=${OMARCHY_MAC_TOUCHID_MODPROBE_DIRS:-$root/run/modprobe.d:$root/usr/local/lib/modprobe.d:$root/usr/lib/modprobe.d}
  local IFS=:
  for dir in $dirs; do
    [[ -n $dir && $dir != "${options%/*}" && ( -e $dir/$base || -L $dir/$base ) ]] && return 0
  done
  return 1
}

# Recognize only whole package-written blocks (leading or appended opt-out).
managed_lines=0
saved_lines=0
saved_tail=0
current_passive=""
if [[ -f $options && ! -L $options ]]; then
  mapfile -t -n 3 lines <"$options"
  if [[ ${lines[0]:-} == "$managed_header" ]]; then
    if [[ ${lines[1]:-} == "blacklist apple_sep" ]] && is_complete_passive_line "${lines[2]:-}"; then
      managed_lines=3
      current_passive=${lines[2]}
    elif [[ ${lines[1]:-} =~ ^options\ apple_sep\ (xart_writes=1\ provision_keybag=1\ )?(xart_guard=1\ )?xart_guard_pins=1$ ]]; then
      managed_lines=2
    fi
  elif [[ ${lines[0]:-} == "$saved_comment" ]] && [[ ${lines[1]:-} == "blacklist apple_sep" ]] &&
    is_complete_passive_line "${lines[2]:-}"; then
    if [[ -n $(tail -n +4 -- "$options" | tr -d '[:space:]') ]]; then
      saved_lines=3
      current_passive=${lines[2]}
    fi
  elif [[ ${lines[0]:-} == "$saved_comment" ]]; then
    # Opt-out removes the file when empty, so a package header always has trailing lines.
    saved_rest=$(tail -n +3 -- "$options")
    if [[ -n ${saved_rest//[[:space:]]/} ]] && is_valid_leading_saved_line "${lines[1]:-}" "$saved_rest"; then
      saved_lines=2
      current_passive=${lines[1]}
    fi
  elif [[ ${lines[0]:-} == "$saved_retained_comment" ]]; then
    if [[ -n $(tail -n +2 -- "$options" | tr -d '[:space:]') ]]; then
      saved_lines=1
    fi
  else
    mapfile -t tail_lines < <(tail -n 2 -- "$options")
    if (( ${#tail_lines[@]} == 2 )) && [[ ${tail_lines[0]} == "$saved_comment" ]] &&
      is_complete_passive_line "${tail_lines[1]}" &&
      [[ -n $(head -n -2 -- "$options" | tr -d '[:space:]') ]]; then
      saved_tail=2
      current_passive=${tail_lines[1]}
    fi
  fi
fi

if [[ $mode == "--is-managed" ]]; then
  # Only this block (without trailing writable overrides) lets the loader
  # discount one matching read-only line in modprobe's merged configuration.
  (( managed_lines == 3 )) || exit 1
  scan_retained_options "$(tail -n +4 -- "$options")" || exit 1
  (( ! trailing_override )) || exit 1
  exit 0
fi

if [[ -L $options ]]; then
  if [[ $mode == "--write" ]]; then
    echo "Touch ID cannot install read-only defaults over a symlink at $options." >&2
    exit 1
  fi
  [[ $mode != "--ensure" ]] || exit 4
  exit 0
fi
if [[ $mode == "--migrate" ]]; then
  [[ -f $options ]] || exit 0
  if [[ -r $tree/compatible ]] && ! systemd-detect-virt --quiet --chroot; then
    if ! guarded_m1; then
      # A retained consent marker cannot keep package-generated writable
      # defaults on a board that this running system does not support.
      if [[ -z $root ]] && ! other_touchid_board && is_managed; then
        rm -f -- "$options"
      fi
      exit 0
    fi
  else
    # An offline target may see the builder's device tree.
    (( managed_lines || saved_lines || saved_tail )) || exit 0
  fi
fi

# A manual marker may belong to settings in a different drop-in. Never
# create defaults for an unsupported kernel or infer support from the host.
if [[ ! -e $options && ( $mode == "--sync" || $mode == "--ensure" ) ]]; then
  [[ -z $root && -e $agreed ]] && "$helpers/touchid-kernel-ready" image apple_sep || exit 0
fi

if [[ ! -e $options ]] && same_name_shadowed; then
  if [[ $mode == "--write" ]]; then
    echo "Touch ID cannot create $options because another modprobe.d directory already defines ${options##*/}." >&2
    exit 1
  fi
  exit 0
fi

if [[ -e $options ]] && (( ! managed_lines && ! saved_lines && ! saved_tail )); then
  [[ -f $options ]] || exit 1
  if is_managed; then
    managed_lines=2
  elif [[ $mode != "--write" ]]; then
    # Never adopt a manual configuration during upgrade, boot or revisit.
    [[ $mode != "--ensure" ]] || exit 4
    exit 0
  fi
fi

# Keep the owner's lines verbatim, including stricter settings and OS UUIDs.
custom() {
  if [[ -f $options ]]; then
    if (( saved_tail )); then
      head -n -2 -- "$options"
    else
      tail -n "+$((managed_lines + saved_lines + 1))" -- "$options"
    fi
  fi
}

required_defaults() {
  required_defaults_for "$passive_style"
}

retained=$(custom)
scan_retained_options "$retained" || exit 1

defaults=()
if [[ ! -e $agreed || $mode == "--remove" ]]; then
  mode=--remove
  [[ -e $options ]] || exit 0
  if [[ -z ${retained//[[:space:]]/} ]]; then
    rm -f -- "$options"
    exit 0
  fi
  if (( ! retained_targets_sep )); then
    # Harmless retained content needs no apple_sep defaults, which would block
    # read-only SEP startup on the next boot.
    if (( ! managed_lines && ! saved_lines && ! saved_tail )); then
      exit 0
    fi
  else
    while IFS= read -r option; do
      if (( trailing_override )) || ! retained_has_option "$option"; then
        defaults+=("$option")
      fi
    done < <(required_defaults)
    if (( ! trailing_override )); then
      if (( ${#defaults[@]} == 0 && saved_lines == 1 )); then
        exit 0
      elif (( ${#defaults[@]} > 0 && saved_lines == 2 )) && [[ $current_passive == "options apple_sep ${defaults[*]}" ]]; then
        exit 0
      fi
    elif (( blocks_append )); then
      if (( saved_lines == 3 && ${#defaults[@]} > 0 )) && [[ $current_passive == "options apple_sep ${defaults[*]}" ]]; then
        exit 0
      fi
    elif (( saved_tail == 2 && ${#defaults[@]} > 0 )) && [[ $current_passive == "options apple_sep ${defaults[*]}" ]]; then
      exit 0
    fi
  fi
else
  if (( trailing_override )); then
    if [[ $mode == "--write" ]]; then
      echo "Touch ID cannot install read-only defaults before conflicting apple_sep options in $options." >&2
      exit 1
    fi
    # Replace a legacy writable prefix even when owner options prevent activation.
    (( managed_lines == 2 )) || exit 0
  fi
  if (( managed_lines == 3 )) && [[ $current_passive == "$passive" ]]; then
    exit 0
  fi
fi

# shellcheck disable=SC2174
mkdir -p -m 0755 "${options%/*}"
temporary=$(mktemp "${options%/*}/.omarchy-mac-touchid.XXXXXX")
trap 'rm -f "$temporary"' EXIT
if [[ $mode == "--remove" ]]; then
  if (( ! retained_targets_sep )); then
    custom >"$temporary"
  elif (( trailing_override && blocks_append )); then
    # "--" or an unclosed quote blocks appended args; blacklist modalias autoload
    # and place read-only defaults before the owner lines instead.
    printf '%s\n' "$saved_comment" 'blacklist apple_sep' "options apple_sep ${defaults[*]}" >"$temporary"
    custom >>"$temporary"
  elif (( trailing_override )); then
    # Append read-only defaults after conflicting lines (overrides on 7.3+, fails closed on 7.2).
    custom >"$temporary"
    if [[ -s $temporary && -n $(tail -c 1 -- "$temporary" | tr '\0' 'x') ]]; then
      printf '\n' >>"$temporary"
    fi
    if (( ${#defaults[@]} )); then
      printf '%s\n' "$saved_comment" "options apple_sep ${defaults[*]}" >>"$temporary"
    fi
  else
    if (( ${#defaults[@]} )); then
      printf '%s\n' "$saved_comment" "options apple_sep ${defaults[*]}" >"$temporary"
    else
      printf '%s\n' "$saved_retained_comment" >"$temporary"
    fi
    custom >>"$temporary"
  fi
else
  printf '%s\n' "$managed_header" 'blacklist apple_sep' "$passive" >"$temporary"
  custom >>"$temporary"
fi
if [[ -f $options ]]; then
  chmod --reference="$options" "$temporary"
else
  chmod 0644 "$temporary"
fi
mv -fT "$temporary" "$options"

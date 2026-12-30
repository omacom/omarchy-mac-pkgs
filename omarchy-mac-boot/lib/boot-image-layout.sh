# shellcheck shell=bash
# Sourced by omarchy-apple-silicon-boot-check and provision.sh; do not run
# independently. Whether an extracted boot image types the disk passphrase with
# the keyboard layout /etc/vconsole.conf sets now.
#
# The file alone loads nothing: on a systemd image the console prompt needs
# systemd-vconsole-setup, loadkeys and the KEYMAP file (sd-vconsole), on a
# busybox image the keymap.bin the keymap hook compiles, and Plymouth, which
# reads keys through evdev, needs the XKB symbols of each XKBLAYOUT (the
# plymouth hook). Those files must be there too; that proves they were
# bundled, not that every file they include is.

# Unquote a single vconsole.conf value into _vconsole_val without spawning a shell.
_vconsole_unquote() {
  local val=$1 out="" i ch next
  val=${val#"${val%%[![:space:]]*}"}
  if [[ $val == \'* ]]; then
    val=${val#\'}
    if [[ $val == *\'* ]]; then
      _vconsole_val=${val%%\'*}
    else
      _vconsole_val=$val
    fi
    return 0
  elif [[ $val == \"* ]]; then
    for (( i = 1; i < ${#val}; i++ )); do
      ch=${val:i:1}
      if [[ $ch == '"' ]]; then
        break
      elif [[ $ch == "\\" && $(( i + 1 )) -lt ${#val} ]]; then
        next=${val:i+1:1}
        case $next in
          \" | \\ | \$ | \`) out+=$next; i=$(( i + 1 )) ;;
          *) out+=$ch ;;
        esac
      else
        out+=$ch
      fi
    done
    _vconsole_val=$out
    return 0
  fi
  if [[ $val == \#* ]]; then
    val=""
  else
    for (( i = 1; i < ${#val}; i++ )); do
      if [[ ${val:i:1} == "#" && ${val:i-1:1} == [[:space:]] ]]; then
        val=${val:0:i}
        break
      fi
    done
  fi
  val=${val%"${val##*[![:space:]]}"}
  _vconsole_val=$val
}

# Parse KEY=VALUE settings from a vconsole.conf into an associative array.
_vconsole_read() {
  local file=$1 line key raw _vconsole_val=""
  local -n _out=$2
  [[ -r $file ]] || return 0
  while IFS= read -r line || [[ -n $line ]]; do
    line=${line%$'\r'}
    line=${line#"${line%%[![:space:]]*}"}
    [[ -n $line && $line != \#* && $line != \;* ]] || continue
    if [[ $line =~ ^export[[:space:]]+(.*)$ ]]; then
      line=${BASH_REMATCH[1]}
    fi
    [[ $line =~ ^([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]] || continue
    key=${BASH_REMATCH[1]}
    raw=${BASH_REMATCH[2]}
    _vconsole_unquote "$raw"
    _out["$key"]=$_vconsole_val
  done <"$file"
}

# One setting of a vconsole.conf, parsed without spawning a shell.
vconsole_value() {
  local -A values=()
  _vconsole_read "$2" values
  printf '%s' "${values[$1]:-}"
}

# The keyboard settings of a vconsole.conf; comments and fonts do not count.
vconsole_keyboard() {
  local key
  local -A values=()
  _vconsole_read "$1" values
  for key in KEYMAP KEYMAP_TOGGLE XKBLAYOUT XKBMODEL XKBVARIANT XKBOPTIONS; do
    printf '%s=%s\n' "$key" "${values[$key]:-}"
  done
}

# Succeeds when the boot image must carry this vconsole.conf: a layout other
# than US that types Latin letters. The others are left out of the image on
# purpose (94-omarchy-mac-vconsole.conf), so the prompt uses the kernel's map.
vconsole_layout_carried() {
  local keymap layout
  local -A values=()
  [[ -f $1 ]] || return 1
  _vconsole_read "$1" values
  keymap=${values[KEYMAP]:-}
  layout=${values[XKBLAYOUT]:-}
  case ${layout%%,*} in
    af | am | ara | bd | bg | by | et | ge | gr | il | in | iq | ir | kg | kh | kz | la | lk | mk | mm | mn | mv | np | rs | ru | sy | th | tj | ua) return 1 ;;
  esac
  [[ ${keymap:-us} != us || ${layout:-us} != us ]]
}

# boot_image_carries_vconsole <extracted image> <vconsole.conf>
boot_image_carries_vconsole() {
  [[ -f $1/etc/vconsole.conf && $(vconsole_keyboard "$1/etc/vconsole.conf") == "$(vconsole_keyboard "$2")" ]]
}

# boot_image_layout_missing <extracted image> <vconsole.conf> <busybox 0|1>
# Prints, one per line, what the image lacks to load that layout at the prompt.
boot_image_layout_missing() {
  local dir=$1 keymap layout tool found suffix compression file xkb_layout
  local -a xkb_layouts=()
  local -A values=()
  _vconsole_read "$2" values
  keymap=${values[KEYMAP]:-}
  layout=${values[XKBLAYOUT]:-}

  if (( $3 )); then
    # The keymap hook compiles KEYMAP into keymap.bin when the image is built.
    case ${keymap:-us} in
      us | @kernel) ;;
      *) [[ -f $dir/keymap.bin ]] || echo "the keymap hook's keymap.bin" ;;
    esac
  else
    for tool in usr/lib/systemd/systemd-vconsole-setup usr/bin/loadkeys; do
      [[ -e $dir/$tool || -L $dir/$tool ]] || echo "/$tool"
    done
    # The lookup sd-vconsole makes when it builds the image: the name, which
    # may carry directories, under /usr/share/kbd/keymaps, then an optional
    # .map or .inc and an optional compression suffix. An absolute KEYMAP is
    # taken as it is. Only the file itself is checked, not the files it
    # includes.
    case ${keymap:-us} in
      us | @kernel) ;;
      /*) [[ -e $dir$keymap ]] || echo "$keymap" ;;
      *)
        found=0
        while IFS= read -r -d '' file; do
          for suffix in "" .map .inc; do
            for compression in "" .gz .bz2 .zst; do
              [[ $file == */"$keymap$suffix$compression" ]] && found=1
            done
          done
        done < <(find "$dir/usr/share/kbd/keymaps" -type f -print0 2>/dev/null)
        (( found )) || echo "the $keymap keymap"
        ;;
    esac
  fi

  if [[ -e $dir/usr/bin/plymouthd && -n $layout ]]; then
    IFS=, read -r -a xkb_layouts <<<"$layout"
    for xkb_layout in "${xkb_layouts[@]}"; do
      [[ -z $xkb_layout || -e $dir/usr/share/X11/xkb/symbols/$xkb_layout ]] ||
        echo "the XKB symbols for $xkb_layout"
    done
  fi
  return 0
}

_boot_image_list_has() {
  awk -v target="$2" '{ sub(/^(\.\/|\/)+/, "") } $0 == target { found = 1; exit } END { exit !found }' "$1"
}

# boot_image_layout_missing_from_list <lsinitcpio -l output> <vconsole.conf> <busybox 0|1>
# Same checks as boot_image_layout_missing, using a cached lsinitcpio -l
# listing instead of an extracted tree.
boot_image_layout_missing_from_list() {
  local list=$1 busybox=$3 keymap layout tool xkb_layout
  local -a xkb_layouts=()
  local -A values=()
  _vconsole_read "$2" values
  keymap=${values[KEYMAP]:-}
  layout=${values[XKBLAYOUT]:-}

  if (( busybox )); then
    case ${keymap:-us} in
      us | @kernel) ;;
      *) _boot_image_list_has "$list" keymap.bin || echo "the keymap hook's keymap.bin" ;;
    esac
  else
    for tool in usr/lib/systemd/systemd-vconsole-setup usr/bin/loadkeys; do
      _boot_image_list_has "$list" "$tool" || echo "/$tool"
    done
    case ${keymap:-us} in
      us | @kernel) ;;
      /*) _boot_image_list_has "$list" "${keymap#/}" || echo "$keymap" ;;
      *)
        if ! awk -v keymap="$keymap" '
          BEGIN {
            suffixes[1] = ""; suffixes[2] = ".map"; suffixes[3] = ".inc"
            comps[1] = ""; comps[2] = ".gz"; comps[3] = ".bz2"; comps[4] = ".zst"
            n = 0
            for (i = 1; i <= 3; i++) {
              for (j = 1; j <= 4; j++) {
                wants[++n] = "/" keymap suffixes[i] comps[j]
              }
            }
          }
          {
            sub(/^(\.\/|\/)+/, "")
            if (index($0, "usr/share/kbd/keymaps/") != 1 || substr($0, length($0), 1) == "/") next
            for (k = 1; k <= n; k++) {
              w = wants[k]
              if (length($0) >= length(w) && substr($0, length($0) - length(w) + 1) == w) {
                found = 1
                exit
              }
            }
          }
          END { exit !found }
        ' "$list"; then
          echo "the $keymap keymap"
        fi
        ;;
    esac
  fi

  if _boot_image_list_has "$list" usr/bin/plymouthd && [[ -n $layout ]]; then
    IFS=, read -r -a xkb_layouts <<<"$layout"
    for xkb_layout in "${xkb_layouts[@]}"; do
      [[ -z $xkb_layout ]] || _boot_image_list_has "$list" "usr/share/X11/xkb/symbols/$xkb_layout" ||
        echo "the XKB symbols for $xkb_layout"
    done
  fi
  return 0
}

# boot_image_layout_loads <extracted image> <vconsole.conf>
# The console keymaps load with the image's own loadkeys and keymap files, and
# the XKB layout Plymouth compiles builds from the image's own XKB data. Prints
# what does not and fails. Runs as root (chroot); xkbcli comes with
# libxkbcommon, which Plymouth depends on.
boot_image_layout_loads() {
  local dir=$1 keymap setting value names=""
  local -a xkb=(--test --include "$dir/usr/share/X11/xkb" --rules evdev)
  local -A values=()
  _vconsole_read "$2" values
  for keymap in "${values[KEYMAP]:-}" "${values[KEYMAP_TOGGLE]:-}"; do
    [[ -n $keymap && $keymap != @kernel ]] || continue
    chroot "$dir" /usr/bin/loadkeys -q -b "$keymap" >/dev/null 2>&1 || {
      echo "the console keymap $keymap"
      return 1
    }
  done
  [[ -e $dir/usr/bin/plymouthd && -n ${values[XKBLAYOUT]:-} ]] || return 0
  for setting in XKBMODEL:--model XKBLAYOUT:--layout XKBVARIANT:--variant XKBOPTIONS:--options; do
    value=${values[${setting%%:*}]:-}
    [[ -z $value ]] || xkb+=("${setting#*:}" "$value") names+=" ${setting%%:*}=$value"
  done
  xkbcli compile-keymap "${xkb[@]}" >/dev/null 2>&1 || {
    echo "the XKB layout${names}"
    return 1
  }
}

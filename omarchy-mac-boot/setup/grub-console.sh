# Apple GRUB compatibility from Marcelo's #208/#209 (979ed031191ee7388d1536cb3ec1a6e583909254),
# with omarchy-mx-mac #248 (80a4c43e4f19859333b6d1233d054590a8af064f).
# Keep the GOP backend the arm64 GRUB ships and wait for an encrypted root
# without systemd's device timeout. Font, theme and splash changes are separate.
omarchy-hw-apple-silicon || return 0
[[ ${OMARCHY_MAC_IMAGE_BUILD:-} != "1" ]] || return 0

(
  grub_default=${OMARCHY_GRUB_DEFAULT:-/etc/default/grub}
  [[ -f $grub_default ]] || exit 0
  crypttab_initramfs=${OMARCHY_CRYPTTAB_INITRAMFS:-/etc/crypttab.initramfs}
  crypttab=${OMARCHY_CRYPTTAB:-/etc/crypttab}
  pending=${OMARCHY_GRUB_CONSOLE_PENDING:-/var/lib/omarchy/grub-console.pending}
  device_wait='rootflags=x-systemd.device-timeout=0'
  changed=0
  [[ ! -e $pending ]] || changed=1

  # Preserve the last active assignment and collapse duplicates, as upstream.
  grub_console_get() {
    sed -n "s/^$1=//p" "$grub_default" | tail -n 1 | sed -E "s/^\"(.*)\"$/\1/; s/^'(.*)'$/\1/"
  }

  grub_console_mark_pending() {
    sudo mkdir -p "$(dirname "$pending")" && sudo touch "$pending"
  }

  grub_console_set() {
    local key=$1 value=$2 staged
    if [[ $(grub_console_get "$key") == "$value" && $(grep -Ec "^$key=" "$grub_default") == "1" ]]; then
      return 0
    fi
    staged=$(mktemp) || return 1
    if ! KEY=$key VAL=$value awk '
      function quote_for(raw, val) {
        if (length(raw) >= 2 && substr(raw, 1, 1) == "\047" && substr(raw, length(raw), 1) == "\047" && index(val, "\047") == 0)
          return "\047"
        return "\""
      }
      FNR == NR {
        if (index($0, ENVIRON["KEY"] "=") == 1) raw = substr($0, length(ENVIRON["KEY"]) + 2)
        next
      }
      $0 ~ "^#?" ENVIRON["KEY"] "=" {
        if (!done) { q = quote_for(raw, ENVIRON["VAL"]); print ENVIRON["KEY"] "=" q ENVIRON["VAL"] q; done = 1 }
        next
      }
      { print }
      END {
        if (!done) { q = quote_for(raw, ENVIRON["VAL"]); print ENVIRON["KEY"] "=" q ENVIRON["VAL"] q }
      }
    ' "$grub_default" "$grub_default" >"$staged"; then
      rm -f "$staged"
      return 1
    fi
    # Journal before changing the defaults: a failed regeneration is retried
    # even if the next run finds the desired values already on disk.
    if ! grub_console_mark_pending || ! sudo cp "$staged" "$grub_default"; then
      rm -f "$staged"
      return 1
    fi
    rm -f "$staged"
    changed=1
  }

  # omarchy-mac-kernel fails on an unreadable package database or unless exactly one of
  # linux-asahi and linux-aurora is installed. kernel-cmdline's caller takes exit 0 as done,
  # so that mode fails before changing anything; the whole setup-boot's leaf carries on.
  kernel=$(omarchy-mac-kernel 2>/dev/null) || kernel=""
  if [[ -z $kernel && ${OMARCHY_SETUP_BOOT_KERNEL_CMDLINE:-} == "1" ]]; then
    echo "setup-boot kernel-cmdline: cannot tell the installed Apple Silicon kernel (omarchy-mac-kernel found an unreadable package database, or not exactly one of linux-asahi and linux-aurora); $grub_default is left as it was" >&2
    exit 1
  fi

  # Unnamed backends also load efi_uga, absent from the arm64 GRUB package.
  grub_console_set GRUB_VIDEO_BACKEND efi_gop || exit 1

  # The root-device wait is a systemd fstab option: a systemd initramfs merges
  # every rootflags= on the line, so it rides along with 10_linux's
  # rootflags=subvol=@. The busybox init (the encrypt hook's cryptdevice= Macs
  # installed before Omarchy's images) keeps only the last rootflags=, and a
  # second one drops subvol=@ and the root with it: there the wait goes. The
  # HOOKS are the ones mkinitcpio builds with (preset, mkinitcpio.conf and its
  # drop-ins); a configuration that cannot be read keeps the wait, as every
  # image boots systemd.
  grub_console_device_wait() {
    local hooks=$1 wait=${device_wait#rootflags=} word flags last=-1 i
    local -a words kept=()
    read -ra words <<<"$2"
    if [[ -z $hooks || " $hooks " == *" systemd "* ]]; then
      for i in "${!words[@]}"; do
        if [[ ${words[i]} == rootflags=* ]]; then
          last=$i
        fi
      done
      if (( last < 0 )); then
        words+=("$device_wait")
      elif [[ ,${words[last]#rootflags=}, != *",$wait,"* ]]; then
        # A rootflags= of the Mac's own: the wait joins it instead of adding one.
        words[last]+=",$wait"
      fi
      kept=("${words[@]}")
    else
      for word in "${words[@]}"; do
        if [[ $word == rootflags=* ]]; then
          flags=",${word#rootflags=},"
          flags=${flags//,$wait,/,}
          flags=${flags#,}
          flags=${flags%,}
          [[ -n $flags ]] || continue
          word="rootflags=$flags"
        fi
        kept+=("$word")
      done
    fi
    printf '%s' "${kept[*]}"
  }

  # The M4 Macs' native display and GPU: Aurora's kernel admits the internal
  # display only with both switches on. Only a booted Mac whose running kernel
  # has them gets them; an owner's value for either one, =0 too, keeps both.
  grub_console_t8132_display() {
    local compatible=${OMARCHY_DEVICE_TREE_COMPATIBLE:-/proc/device-tree/compatible}
    local parameters=${OMARCHY_APPLE_DART_PARAMETERS:-/sys/module/apple_dart/parameters}
    local word name
    local -a line
    [[ -d ${OMARCHY_SYSTEMD_RUN:-/run/systemd/system} ]] || return 0
    ! systemd-detect-virt --quiet --chroot 2>/dev/null || return 0
    [[ -r $compatible ]] && tr '\0' '\n' <"$compatible" | grep -Fxq 'apple,t8132' || return 0
    [[ -e $parameters/j713_dcp && -e $parameters/j713_display ]] || return 0
    read -ra line <<<"$1"
    for word in "${line[@]}"; do
      # The kernel reads - and _ alike in parameter names.
      name=${word%%=*}
      name=${name//-/_}
      [[ $name != "apple_dart.j713_dcp" && $name != "apple_dart.j713_display" ]] || return 0
    done
    printf '%s' 'apple_dart.j713_dcp=1 apple_dart.j713_display=1'
  }

  # Match systemd-cryptsetup's safe_atou() (base-0 uint32: 0b/0o, -0/-0x0, or optional +).
  grub_console_has_valid_tries() {
    local item val digits
    local -a items=()
    IFS=, read -r -a items <<<"$1"
    for item in "${items[@]+"${items[@]}"}"; do
      [[ $item == tries=* ]] || continue
      val=${item#tries=}
      if [[ $val =~ ^0[bB]-0+$ || $val =~ ^0[oO]-0+$ || $val =~ ^-0([0]*|[xX]0+)$ ]]; then
        return 0
      elif [[ $val =~ ^0[bB]\+?([01]+)$ ]]; then
        digits=${BASH_REMATCH[1]}
        digits=${digits#"${digits%%[!0]*}"}
        (( ${#digits} <= 32 )) && return 0
        continue
      elif [[ $val =~ ^0[oO]\+?([0-7]+)$ ]]; then
        digits=${BASH_REMATCH[1]}
        digits=${digits#"${digits%%[!0]*}"}
        if [[ -z $digits ]] || (( ${#digits} <= 11 && 8#$digits <= 4294967295 )); then
          return 0
        fi
        continue
      fi
      val=${val#+}
      if [[ $val =~ ^0[xX]([0-9a-fA-F]+)$ ]]; then
        digits=${BASH_REMATCH[1]}
        digits=${digits#"${digits%%[!0]*}"}
        (( ${#digits} <= 8 )) && return 0
      elif [[ $val =~ ^0([0-7]*)$ ]]; then
        digits=${BASH_REMATCH[1]}
        digits=${digits#"${digits%%[!0]*}"}
        if [[ -z $digits ]] || (( ${#digits} <= 11 && 8#$digits <= 4294967295 )); then
          return 0
        fi
      elif [[ $val =~ ^[1-9][0-9]*$ ]]; then
        (( ${#val} <= 10 && 10#$val <= 4294967295 )) && return 0
      fi
    done
    return 1
  }

  grub_console_crypttab_owns_root() {
    local initramfs_file=$1 crypttab_file=$2 uuid=$3 name dev _key opts _rest
    if [[ -e $initramfs_file ]]; then
      [[ -r $initramfs_file ]] || return 1
      while read -r name dev _rest || [[ -n $name ]]; do
        [[ -z $name || $name == \#* ]] && continue
        if [[ $dev == "UUID=$uuid" || $dev == "/dev/disk/by-uuid/$uuid" ]]; then
          return 0
        fi
      done <"$initramfs_file"
    elif [[ -r $crypttab_file ]]; then
      while read -r name dev _key opts _rest || [[ -n $name ]]; do
        [[ -z $name || $name == \#* ]] && continue
        if [[ ($dev == "UUID=$uuid" || $dev == "/dev/disk/by-uuid/$uuid") && ,$opts, == *,x-initrd.attach,* ]]; then
          return 0
        fi
      done <"$crypttab_file"
    fi
    return 1
  }

  # sd-encrypt defaults to tries=3; with root=UUID= and x-systemd.device-timeout=0,
  # exhausting tries waits forever. Match cryptsetup-generator's exact UUID lookup
  # and hex-prefix rule, updating GRUB_CMDLINE_LINUX and _DEFAULT as needed.
  grub_console_luks_tries() {
    local hooks=$1 root_uuid="" word val prefix opts effective linux_effective i
    local last_uuid_idx=-1 last_uuid_key="" last_uuid_opts=""
    local linux_global_opts="" last_global_opts="" default_has_global=0
    local default_uuid_idx=-1 default_uuid_key="" default_uuid_opts=""
    local -a words=() default_words=()
    read -ra words <<<"$3"
    read -ra default_words <<<"$2"
    wanted_cmdline="${words[*]}"
    wanted_default="$2"
    if [[ -n $hooks && " $hooks " != *" systemd "* ]]; then
      return 0
    fi
    for word in "${words[@]+"${words[@]}"}" "${default_words[@]+"${default_words[@]}"}"; do
      case $word in
        rd.luks.name=*=root | luks.name=*=root)
          val=${word#*=}
          root_uuid=${val%=root}
          ;;
      esac
    done
    if [[ -z $root_uuid ]]; then
      return 0
    fi
    for i in "${!words[@]}"; do
      word=${words[i]}
      case $word in
        rd.luks.options=* | luks.options=*)
          val=${word#*=}
          prefix=${val%%=*}
          if [[ $val == *=?* && $prefix =~ ^[0-9a-fA-F-]+$ ]]; then
            if [[ $prefix == "$root_uuid" ]]; then
              last_uuid_idx=$i
              last_uuid_key=${word%%=*}
              last_uuid_opts=${val#*=}
            fi
          else
            linux_global_opts=$val
            last_global_opts=$val
          fi
          ;;
      esac
    done
    for i in "${!default_words[@]}"; do
      word=${default_words[i]}
      case $word in
        rd.luks.options=* | luks.options=*)
          val=${word#*=}
          prefix=${val%%=*}
          if [[ $val == *=?* && $prefix =~ ^[0-9a-fA-F-]+$ ]]; then
            if [[ $prefix == "$root_uuid" ]]; then
              default_uuid_idx=$i
              default_uuid_key=${word%%=*}
              default_uuid_opts=${val#*=}
            fi
          else
            last_global_opts=$val
            default_has_global=1
          fi
          ;;
      esac
    done
    if (( default_uuid_idx >= 0 )); then
      effective=$default_uuid_opts
    elif (( last_uuid_idx >= 0 )); then
      effective=$last_uuid_opts
    else
      if grub_console_crypttab_owns_root "$crypttab_initramfs" "$crypttab" "$root_uuid"; then
        return 0
      fi
      effective=$last_global_opts
    fi
    if grub_console_has_valid_tries "$effective"; then
      return 0
    fi
    if (( default_uuid_idx >= 0 )); then
      opts=${default_uuid_opts%,}
      default_words[default_uuid_idx]="$default_uuid_key=$root_uuid=${opts:+$opts,}tries=0"
      wanted_default="${default_words[*]}"
      # GRUB recovery entries omit _DEFAULT; keep tries=0 on GRUB_CMDLINE_LINUX too.
      if (( last_uuid_idx >= 0 )); then
        linux_effective=$last_uuid_opts
      else
        linux_effective=$linux_global_opts
      fi
      if ! grub_console_has_valid_tries "$linux_effective"; then
        if (( last_uuid_idx >= 0 )); then
          opts=${last_uuid_opts%,}
          words[last_uuid_idx]="$last_uuid_key=$root_uuid=${opts:+$opts,}tries=0"
          wanted_cmdline="${words[*]}"
        elif ! grub_console_crypttab_owns_root "$crypttab_initramfs" "$crypttab" "$root_uuid"; then
          opts=${linux_global_opts%,}
          words+=("rd.luks.options=$root_uuid=${opts:+$opts,}tries=0")
          wanted_cmdline="${words[*]}"
        fi
      fi
    elif (( last_uuid_idx >= 0 )); then
      opts=${last_uuid_opts%,}
      words[last_uuid_idx]="$last_uuid_key=$root_uuid=${opts:+$opts,}tries=0"
      wanted_cmdline="${words[*]}"
    elif (( default_has_global )); then
      # Global options came from _DEFAULT: keep normal-only options out of recovery.
      opts=${last_global_opts%,}
      default_words+=("rd.luks.options=$root_uuid=${opts:+$opts,}tries=0")
      wanted_default="${default_words[*]}"
      if ! grub_console_has_valid_tries "$linux_global_opts"; then
        opts=${linux_global_opts%,}
        words+=("rd.luks.options=$root_uuid=${opts:+$opts,}tries=0")
        wanted_cmdline="${words[*]}"
      fi
    elif [[ -n $last_global_opts ]]; then
      opts=${last_global_opts%,}
      words+=("rd.luks.options=$root_uuid=${opts:+$opts,}tries=0")
      wanted_cmdline="${words[*]}"
    else
      words+=("rd.luks.options=$root_uuid=tries=0")
      wanted_cmdline="${words[*]}"
    fi
  }

  cmdline=$(grub_console_get GRUB_CMDLINE_LINUX)
  default_cmdline=$(grub_console_get GRUB_CMDLINE_LINUX_DEFAULT)
  hooks=$(omarchy-mac-initramfs-hooks 2>/dev/null || true)
  read -ra words <<<"$cmdline"
  wanted_cmdline=$(grub_console_device_wait "$hooks" "$cmdline")
  wanted_default=$default_cmdline
  grub_console_luks_tries "$hooks" "$default_cmdline" "$wanted_cmdline"
  # Aurora's kernel keeps 4K user pages off until user4k=on, which its native
  # Steam needs. GRUB defaults feed Limine too. Any user4k= of the owner's,
  # in either variable, wins, user4k=off included.
  if [[ $kernel == "linux-aurora" ]]; then
    read -ra default_words <<<"$wanted_default"
    has_user4k=0
    has_sme_policy=0
    for word in "${words[@]}" "${default_words[@]}"; do
      [[ $word != user4k=* ]] || has_user4k=1
      # Like module parameters, arm64's early ID-register parser (pi/idreg-override.c) reads - as _.
      name=${word%%=*}
      name=${name//-/_}
      [[ $name != "arm64.nosme" && $name != "id_aa64pfr1.sme" ]] || has_sme_policy=1
    done
    if (( ! has_user4k )); then
      wanted_cmdline="${wanted_cmdline:+$wanted_cmdline }user4k=on"
    fi
    # Prebuilt Chromium/Electron apps on Clang 21-23 emit cntd before smstart
    # on SME-without-SVE Macs (M4/M5). Any owner arm64.nosme or
    # id_aa64pfr1.sme= in either variable wins.
    if (( ! has_sme_policy )); then
      wanted_cmdline="${wanted_cmdline:+$wanted_cmdline }arm64.nosme"
    fi
  fi
  display=$(grub_console_t8132_display "$cmdline $wanted_default")
  wanted_cmdline="$wanted_cmdline${wanted_cmdline:+${display:+ }}$display"
  # Words unchanged: the line stays as the Mac wrote it, spacing and all.
  [[ $wanted_cmdline == "${words[*]}" ]] && wanted_cmdline=$cmdline
  if [[ $wanted_default != "$default_cmdline" ]]; then
    grub_console_set GRUB_CMDLINE_LINUX_DEFAULT "$wanted_default" || exit 1
  fi
  grub_console_set GRUB_CMDLINE_LINUX "$wanted_cmdline" || exit 1

  # With a masked hook the Limine defaults and the entry can both be stale.
  # A skipped UKI build can also leave only the entry behind.
  grub_console_limine_entry_built() {
    local limine_default=${OMARCHY_LIMINE_DEFAULT:-/etc/default/limine} esp derived expected entry word
    local -a derived_words=() missing=()
    derived=$(sed -n -E 's/^[[:space:]]*KERNEL_CMDLINE\[default\][[:space:]]*\+?="(.*)"[[:space:]]*$/\1/p' "$limine_default" 2>/dev/null | tail -n 1)
    esp=$(sed -n -E 's/^[[:space:]]*ESP_PATH=("([^"]*)"|'\''([^'\'']*)'\''|([^[:space:]#"'\'']*)).*/\2\3\4/p' "$limine_default" 2>/dev/null | tail -n 1)
    expected=$(sudo omarchy-mac-limine-cmdline --print) || expected=""
    if [[ -z $expected || -z $derived || $esp != /* || -z $kernel ]]; then
      echo "setup-boot kernel-cmdline: cannot read the kernel, the derived command line or ESP_PATH from $limine_default to check the rebuilt Limine entry; the change stays pending for the next setup-boot" >&2
      return 1
    fi
    if [[ $derived != "$expected" ]]; then
      echo "setup-boot kernel-cmdline: $limine_default is out of sync with $grub_default. The change stays pending." >&2
      return 1
    fi
    entry=$(sudo awk -v entry="//$kernel" '
      { line = $0; sub(/^[[:space:]]+/, "", line) }
      inside && line ~ /^\// { exit }
      line == entry { inside = 1; next }
      inside && line ~ /^cmdline:/ { sub(/^cmdline:[[:space:]]*/, "", line); print line; exit }
    ' "$esp/limine.conf" 2>/dev/null) || entry=""
    if [[ -z $entry ]]; then
      echo "setup-boot kernel-cmdline: the boot update finished, but $esp/limine.conf has no cmdline for the $kernel entry; the change stays pending for the next setup-boot" >&2
      return 1
    fi
    read -ra derived_words <<<"$derived"
    for word in "${derived_words[@]}"; do
      [[ " $entry " == *" $word "* ]] || missing+=("$word")
    done
    if (( ${#missing[@]} > 0 )); then
      echo "setup-boot kernel-cmdline: the boot update finished, but the $kernel entry in $esp/limine.conf lacks ${missing[*]}; the change stays pending for the next setup-boot" >&2
      return 1
    fi
  }

  # A full setup can leave a stale entry after a skipped UKI build, even with no pending journal.
  if (( ! changed )) && [[ ${OMARCHY_SETUP_BOOT_KERNEL_CMDLINE:-} == "1" ]] &&
    omarchy-mac-limine-active && ! grub_console_limine_entry_built 2>/dev/null; then
    grub_console_mark_pending || exit 1
    changed=1
  fi

  if (( changed )); then
    if omarchy-mac-limine-active; then
      # /etc/default/grub remains the shared command-line source on Limine.
      sudo omarchy-mac-boot-update || exit 1
      # setup-boot kernel-cmdline has no later leaf to rebuild after a silent skip.
      if [[ ${OMARCHY_SETUP_BOOT_KERNEL_CMDLINE:-} == "1" ]]; then
        grub_console_limine_entry_built || exit 1
      fi
    elif command -v "${OMARCHY_GRUB_PROBE:-grub-probe}" >/dev/null 2>&1 &&
      command -v "${OMARCHY_GRUB_MKCONFIG:-grub-mkconfig}" >/dev/null 2>&1; then
      sudo "${OMARCHY_UPDATE_GRUB:-update-grub}" >/dev/null || exit 1
    elif [[ ${OMARCHY_SETUP_BOOT_KERNEL_CMDLINE:-} == "1" ]]; then
      # setup-boot kernel-cmdline runs no leaf after this one to build them.
      echo "setup-boot kernel-cmdline: $grub_default changed, but this Mac has neither an active Limine nor GRUB's tools (grub-probe, grub-mkconfig) to rebuild the boot files with; the change stays pending for the next setup-boot" >&2
      exit 1
    fi
    # Fresh images without GRUB get their first UKI from the following leaf.
    sudo rm -f "$pending" || exit 1
  fi
)

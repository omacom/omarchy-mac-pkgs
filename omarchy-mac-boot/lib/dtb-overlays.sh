# shellcheck shell=dash
# Package-owned device tree overlays for m1n1 stage 2 (sh with local).
#
# A package that adds hardware support the kernel's device trees lack ships a
# compiled overlay as /usr/lib/omarchy-mac-boot/dtb-overlays/PREFIX/NAME.dtbo.
# It applies to every device tree whose file name is PREFIX.dtb or starts with
# PREFIX- ("t8103" covers every M1 board, "t6001-j316c" one board). A device
# tree takes its overlays in C order of PREFIX/NAME. An overlay whose root node
# has the string list "omarchy,skip-if-compatible" is left out of a device tree
# that already has an available node with one of those compatibles (Linux's
# of_device_is_available(): no status, "okay" or "ok"), so a kernel that gains
# the node wins. An overlay whose root node has the string "omarchy,opt-in"
# applies only when that string is a line of
# /etc/omarchy-mac-boot/dtb-overlays.opt-in: the owner's choice for hardware
# whose driver must not start by default. When an overlay does not apply, or
# dtc cannot read the result, that device tree stays as the kernel shipped it.
# With no overlays, nothing changes.
#
# The boot check prepares the same files under its private working directory.
# OMARCHY_DTB_OVERLAYS=0 leaves DTBS alone. OMARCHY_DTB_OVERLAYS_ROOT prefixes
# input paths when testing against a staged root.

dtb_overlays_root() {
  local root="${OMARCHY_DTB_OVERLAYS_ROOT:-}"
  while [ "${root%/}" != "$root" ]; do
    root=${root%/}
  done
  printf '%s\n' "$root"
}

dtb_overlays_dir() {
  printf '%s/usr/lib/omarchy-mac-boot/dtb-overlays\n' "$(dtb_overlays_root)"
}

# The overlays, one path per line, in the order they apply.
dtb_overlays_list() {
  (
    export LC_ALL=C
    set +f
    for overlay in "$(dtb_overlays_dir)"/*/*.dtbo; do
      if [ -f "$overlay" ]; then
        printf '%s\n' "$overlay"
      fi
    done
  )
}

# dtc, fdtoverlay and fdtget, from dtc 1.7.1 or newer: older fdtoverlay gives
# an existing node a new phandle when an overlay labels it, and every
# reference to the old one then points nowhere.
dtb_overlays_tools() {
  local version
  command -v dtc >/dev/null 2>&1 && command -v fdtoverlay >/dev/null 2>&1 &&
    command -v fdtget >/dev/null 2>&1 || return 1
  # "Version: DTC v1.8.1" on Arch, "Version: DTC 1.6.1" on Debian.
  version=$(dtc --version 2>/dev/null | sed -n 's/^Version: DTC v\{0,1\}\([0-9]*\)\.\([0-9]*\)\.\([0-9]*\).*/\1 \2 \3/p')
  # shellcheck disable=SC2086 # split into major minor patch
  set -- $version
  [ $# = 3 ] || return 1
  [ "$1" -gt 1 ] || { [ "$1" = 1 ] && { [ "$2" -gt 7 ] || { [ "$2" = 7 ] && [ "$3" -ge 1 ]; }; }; }
}

# True when UPDATE_M1N1 is Aurora's bootchain.py wrapper, which validates
# custom DTBS byte-for-byte against installed kernel trees and does not accept
# generated copies in /run/omarchy-dtb-overlays.
dtb_overlays_aurora() {
  grep -Fq 'AURORA_BOOTCHAIN' "$1" 2>/dev/null
}

# True when UPDATE_M1N1 concatenates $DTBS into m1n1/boot.bin the way
# asahi-scripts does.
dtb_overlays_uses_dtbs() {
  # shellcheck disable=SC2016 # literal assembly line in asahi-scripts
  grep -Fq -- 'cat "$M1N1" $DTBS >"${TARGET}.new"' "$1" 2>/dev/null
}

# True when UPDATE_M1N1 has the DTBS default dtb_overlays_update_m1n1
# reproduces: asahi-scripts with the default Arch Linux ARM adds.
dtb_overlays_supported() {
  # shellcheck disable=SC2016 # the literal default line
  grep -Fqx -- ': ${DTBS:=$(/bin/ls -d /lib/modules/*-ARCH | sort -rV | head -1)/dtbs/*.dtb}' "$1"
}

# True when DTB has an available node whose compatible list holds COMPATIBLE.
# Available is Linux's of_device_is_available(): the node has no status, or
# its status is "okay" or "ok". A disabled node does not count.
dtb_overlays_has_compatible() {
  dtc -q -I dtb -O dts -o - "$1" 2>/dev/null | awk -v compatible="\"$2\"" '
    {
      if ($0 ~ /^[[:space:]]*\}[;]?[[:space:]]*$/) {
        if (matched[depth] && (status[depth] == "" || status[depth] == "okay" ||
          status[depth] == "ok")) {
          found = 1
          # Read on to the end: a caller under pipefail (the boot check) would
          # otherwise see dtc die of SIGPIPE and take the match for a miss.
          # This skips the depth-- below, so depth is off by one from here on;
          # found is never cleared and nothing reads depth after a match.
          next
        }
        delete matched[depth]
        delete status[depth]
        depth--
      } else if ($0 ~ /\{[[:space:]]*$/) {
        depth++
      } else if ($0 ~ /^[[:space:]]*compatible[[:space:]]*=/ && index($0, compatible)) {
        matched[depth] = 1
      } else if ($0 ~ /^[[:space:]]*status[[:space:]]*=/ && match($0, /"[^"]*"/)) {
        status[depth] = substr($0, RSTART + 1, RLENGTH - 2)
      }
    }
    END { exit found ? 0 : 1 }
  '
}

# Writes OUT: DTB with every overlay in OVERLAYS (newline-separated) that
# applies to it. Return 1 for no applicable or invalid overlay, 2 for a
# staging failure that prevents the boot check from reproducing the image.
dtb_overlays_build() {
  local dtb="$1" out="$2" overlays="$3" name="${1##*/}" applied=0 overlay prefix skip compatible key opt_in
  opt_in="$(dtb_overlays_root)/etc/omarchy-mac-boot/dtb-overlays.opt-in"
  cp -- "$dtb" "$out.base" || return 2
  for overlay in $overlays; do
    prefix=${overlay%/*}
    prefix=${prefix##*/}
    case "$name" in
      "$prefix.dtb" | "$prefix"-*) ;;
      *) continue ;;
    esac
    skip=0
    for key in $(fdtget -t s "$overlay" / omarchy,opt-in 2>/dev/null); do
      grep -Fqx -- "$key" "$opt_in" 2>/dev/null || skip=1
    done
    for compatible in $(fdtget -t s "$overlay" / omarchy,skip-if-compatible 2>/dev/null); do
      if dtb_overlays_has_compatible "$out.base" "$compatible"; then
        skip=1
      fi
    done
    [ "$skip" = 0 ] || continue
    if fdtoverlay -i "$out.base" -o "$out.next" "$overlay" 2>/dev/null &&
      dtc -q -I dtb -O dtb -o /dev/null "$out.next" 2>/dev/null; then
      mv -f -- "$out.next" "$out.base" || return 2
      applied=1
    else
      echo "dtb-overlays: $overlay does not apply to $name; $name stays as the kernel shipped it" >&2
      rm -f -- "$out.next" "$out.base"
      return 1
    fi
  done
  if [ "$applied" = 0 ]; then
    rm -f -- "$out.base"
    return 1
  fi
  mv -f -- "$out.base" "$out" || return 2
}

# Prints each DTB, or its overlaid copy in OUTDIR, one per line in order.
# Regular files already inside PRESERVE_DIR are copied into OUTDIR as-is rather
# than re-overlayed.
dtb_overlays_apply_with_preserve() {
  local outdir="$1" preserve_dir="$2" overlays dtb base out n nl seen
  shift 2
  overlays=$(dtb_overlays_list)
  if [ -z "$overlays" ] || ! dtb_overlays_tools; then
    overlays=""
  fi
  nl='
'
  seen="$nl"
  for dtb in "$@"; do
    base=${dtb##*/}
    case "$seen" in
      *"$nl$base$nl"*)
        n=2
        while :; do
          case "$seen" in
            *"$nl$n-$base$nl"*) n=$((n + 1)) ;;
            *) break ;;
          esac
        done
        base="$n-$base"
        ;;
    esac
    out=$outdir/$base
    if [ -n "$preserve_dir" ] && [ -f "$dtb" ]; then
      case "$dtb" in
        "$preserve_dir"/*)
          cp -f -- "$dtb" "$out" || return 2
          seen="${seen}${base}${nl}"
          printf '%s\n' "$out"
          continue
          ;;
      esac
    fi
    if [ -n "$overlays" ] && [ -f "$dtb" ] && dtb_overlays_build "$dtb" "$out" "$overlays"; then
      seen="${seen}${base}${nl}"
      printf '%s\n' "$out"
    else
      [ "$?" != 2 ] || return 2
      printf '%s\n' "$dtb"
    fi
  done
}

# Prints each DTB, or the copy of it in OUTDIR that carries its overlays, one
# per line and in the same order.
dtb_overlays_apply() {
  local outdir="$1"
  shift
  dtb_overlays_apply_with_preserve "$outdir" "" "$@"
}

# Sets DTBS for update-m1n1 when an overlay applies to one of the configured
# or newest kernel's device trees; otherwise leaves DTBS as it was.
if ! command -v dtb_overlays_update_m1n1 >/dev/null 2>&1; then
  dtb_overlays_update_m1n1() {
    dtb_overlays_prepare "$(dtb_overlays_root)/run" || :
  }
fi

# The boot check supplies its own wrapper and asks for the corresponding
# input paths so it can check kernel ownership even after a filter or reorder.
dtb_overlays_prepare() {
  local root outdir stage prepared list="" path raw_dtbs="" noglob=0 built=0
  root=$(dtb_overlays_root)
  outdir=$1/omarchy-dtb-overlays
  [ "${OMARCHY_DTB_OVERLAYS:-1}" != 0 ] || return 0
  [ -n "$(dtb_overlays_list)" ] || return 0
  if dtb_overlays_aurora "$root/usr/bin/update-m1n1"; then
    return 0
  fi
  if [ -n "${DTBS:-}" ]; then
    if ! dtb_overlays_uses_dtbs "$root/usr/bin/update-m1n1"; then
      echo "dtb-overlays: /usr/bin/update-m1n1 does not build m1n1/boot.bin from DTBS the way this expects; device tree overlays are not applied" >&2
      return 0
    fi
  elif ! dtb_overlays_supported "$root/usr/bin/update-m1n1"; then
    echo "dtb-overlays: /usr/bin/update-m1n1 has a DTBS default this does not reproduce; device tree overlays are not applied" >&2
    return 0
  fi
  if ! dtb_overlays_tools; then
    echo "dtb-overlays: device tree overlays need dtc 1.7.1 or newer (dtc, fdtoverlay and fdtget); install or update dtc" >&2
    return 0
  fi
  if [ -n "${DTBS:-}" ]; then
    # Expand globs under LC_ALL=C like update-m1n1; preserve unmatched literals.
    raw_dtbs=$(
      export LC_ALL=C
      set -f
      # shellcheck disable=SC2086 # match update-m1n1's unquoted $DTBS split
      set -- $DTBS
      set +f
      for word in "$@"; do
        case "$word" in
          "$outdir"/* | "$root" | "$root"/*) pattern=$word ;;
          /*) pattern=$root$word ;;
          *) pattern=$word ;;
        esac
        matched=0
        # shellcheck disable=SC2086 # match update-m1n1's glob expansion
        for entry in $pattern; do
          if [ -e "$entry" ] || [ -L "$entry" ]; then
            printf '%s\n' "$entry"
            matched=1
          fi
        done
        if [ "$matched" = 0 ]; then
          printf '%s\n' "$word"
        fi
      done
    )
  else
    # Pick the newest *-ARCH dir with a regular dtbs/*.dtb, then expand its
    # full dtbs/*.dtb glob so update-m1n1 and the boot check see the same entries.
    raw_dtbs=$(
      export LC_ALL=C
      set +f
      modules=$(
        for dir in "$root"/lib/modules/*-ARCH; do
          if [ -d "$dir" ]; then
            printf '%s\n' "${dir##*/}"
          fi
        done | sort -rV | {
          found=""
          while IFS= read -r entry; do
            if [ -n "$found" ]; then
              continue
            fi
            for dtb in "$root/lib/modules/$entry/dtbs"/*.dtb; do
              if [ -f "$dtb" ]; then
                found=$root/lib/modules/$entry
                break
              fi
            done
          done
          printf '%s\n' "$found"
        }
      )
      [ -n "$modules" ] || exit 0
      for dtb in "$modules"/dtbs/*.dtb; do
        if [ -e "$dtb" ] || [ -L "$dtb" ]; then
          printf '%s\n' "$dtb"
        fi
      done
    )
  fi
  [ -n "$raw_dtbs" ] || return 0
  mkdir -p -- "${outdir%/*}" || return 1
  stage=$(mktemp -d "${outdir}.tmp.XXXXXX") || return 1
  case $- in
    *f*) noglob=1 ;;
  esac
  set -f
  # shellcheck disable=SC2086 # raw_dtbs is newline-separated paths
  if ! prepared=$(dtb_overlays_apply_with_preserve "$stage" "$outdir" $raw_dtbs); then
    [ "$noglob" = 1 ] || set +f
    rm -rf -- "$stage"
    return 1
  fi
  # shellcheck disable=SC2086 # one path per line, globbing still disabled
  for path in $prepared; do
    case "$path" in
      "$stage"/*)
        built=1
        list="$list $outdir/${path#"$stage"/}"
        ;;
      *)
        list="$list $path"
        ;;
    esac
  done
  [ "$noglob" = 1 ] || set +f
  if [ "$built" = 1 ]; then
    if rm -rf -- "$outdir" && mv -- "$stage" "$outdir"; then
      DTBS=${list# }
      if [ "$#" -gt 1 ]; then
        printf '%s\n' "$raw_dtbs" >"$2" || return 1
      fi
    else
      rm -rf -- "$stage"
      return 1
    fi
  else
    rm -rf -- "$stage"
  fi
}

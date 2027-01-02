#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

apply_tmpfiles() {
  systemd-tmpfiles --create --root="$1" ||
    fail "systemd-tmpfiles applies the package rules in $1"
}

seed_thp_sysfs() {
  local root=$1
  local initial=${2:-}
  local thp=$root/sys/kernel/mm/transparent_hugepage
  mkdir -p "$thp/hugepages-32768kB" "$thp/hugepages-2048kB" "$thp/hugepages-64kB" "$thp/khugepaged"
  printf 'madvise\n' >"$thp/enabled"
  printf 'inherit\n' >"$thp/hugepages-64kB/enabled"
  if [[ -n $initial ]]; then
    printf '%s\n' "$initial" >"$thp/hugepages-32768kB/enabled"
    printf '%s\n' "$initial" >"$thp/hugepages-2048kB/enabled"
    printf '%s\n' "$initial" >"$thp/khugepaged/max_ptes_none"
  else
    # systemd-tmpfiles w- writes without O_TRUNC (sysfs semantics), so empty files capture exact writes.
    : >"$thp/hugepages-32768kB/enabled"
    : >"$thp/hugepages-2048kB/enabled"
    : >"$thp/khugepaged/max_ptes_none"
  fi
}

"$ROOT/install" "$work/stage"
conf=$work/stage/usr/lib/tmpfiles.d/99-omarchy-mac-mthp.conf
[[ -f $conf && ! -L $conf ]] || fail 'missing /usr/lib/tmpfiles.d/99-omarchy-mac-mthp.conf'
mode=$(stat -c %a "$conf" 2>/dev/null || stat -f %Lp "$conf")
[[ $mode == "644" ]] || fail "99-omarchy-mac-mthp.conf has mode 644 (got $mode)"
if grep -Eq 'transparent_hugepage/(enabled|hugepages-64kB)' "$conf"; then
  fail 'must leave global transparent_hugepage/enabled and hugepages-64kB untouched'
fi
pass '99-omarchy-mac-mthp.conf stages with mode 644 and leaves global THP and 64 KiB mTHP untouched'

# On a 16 KiB Apple Silicon kernel, all three sysfs knobs are updated.
"$ROOT/install" "$work/apple16k"
seed_thp_sysfs "$work/apple16k"
apply_tmpfiles "$work/apple16k"
thp=$work/apple16k/sys/kernel/mm/transparent_hugepage
[[ $(<"$thp/hugepages-32768kB/enabled") == "madvise" ]] || fail 'did not set 32 MiB PMD THP to madvise'
[[ $(<"$thp/hugepages-2048kB/enabled") == "always" ]] || fail 'did not enable 2 MiB contpte mTHP'
[[ $(<"$thp/khugepaged/max_ptes_none") == "256" ]] || fail 'did not cap khugepaged/max_ptes_none at 256'
[[ $(<"$thp/enabled") == "madvise" ]] || fail 'changed global transparent_hugepage/enabled'
[[ $(<"$thp/hugepages-64kB/enabled") == "inherit" ]] || fail 'changed hugepages-64kB/enabled'
pass 'systemd-tmpfiles applies 2 MiB mTHP, 32 MiB madvise, and max_ptes_none=256 on 16 KiB sysfs'

# Missing sysfs paths (unbooted chroot or kernel without a node) skip cleanly without creating files.
"$ROOT/install" "$work/nosys"
apply_tmpfiles "$work/nosys"
[[ ! -e $work/nosys/sys ]] || fail 'w- entries must not create /sys files when sysfs is absent'

"$ROOT/install" "$work/partial"
mkdir -p "$work/partial/sys/kernel/mm/transparent_hugepage/hugepages-2048kB"
: >"$work/partial/sys/kernel/mm/transparent_hugepage/hugepages-2048kB/enabled"
apply_tmpfiles "$work/partial"
[[ $(<"$work/partial/sys/kernel/mm/transparent_hugepage/hugepages-2048kB/enabled") == "always" ]] ||
  fail 'did not update present node when sibling nodes are absent'
[[ ! -e $work/partial/sys/kernel/mm/transparent_hugepage/hugepages-32768kB ]] ||
  fail 'w- created missing hugepages-32768kB directory'
pass 'missing sysfs nodes are skipped cleanly with exit 0'

# Administrator mask (/dev/null) and override in /etc/tmpfiles.d take precedence.
"$ROOT/install" "$work/masked"
seed_thp_sysfs "$work/masked" untouched
mkdir -p "$work/masked/etc/tmpfiles.d"
ln -s /dev/null "$work/masked/etc/tmpfiles.d/99-omarchy-mac-mthp.conf"
apply_tmpfiles "$work/masked"
thp=$work/masked/sys/kernel/mm/transparent_hugepage
[[ $(<"$thp/hugepages-32768kB/enabled") == "untouched" ]] || fail 'mask failed for hugepages-32768kB'
[[ $(<"$thp/hugepages-2048kB/enabled") == "untouched" ]] || fail 'mask failed for hugepages-2048kB'
[[ $(<"$thp/khugepaged/max_ptes_none") == "untouched" ]] || fail 'mask failed for max_ptes_none'

"$ROOT/install" "$work/override"
seed_thp_sysfs "$work/override"
mkdir -p "$work/override/etc/tmpfiles.d"
printf 'w- /sys/kernel/mm/transparent_hugepage/hugepages-2048kB/enabled - - - - madvise\n' \
  >"$work/override/etc/tmpfiles.d/99-omarchy-mac-mthp.conf"
apply_tmpfiles "$work/override"
thp=$work/override/sys/kernel/mm/transparent_hugepage
[[ $(<"$thp/hugepages-2048kB/enabled") == "madvise" ]] || fail 'administrator override did not win'
[[ -z $(<"$thp/hugepages-32768kB/enabled") ]] || fail 'vendor rule still ran despite same-name /etc override'
pass 'administrator masks and same-name /etc/tmpfiles.d overrides win over vendor mTHP defaults'

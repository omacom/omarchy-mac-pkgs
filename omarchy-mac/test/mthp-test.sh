#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

"$ROOT/install" "$work/stage"
units=$work/stage/usr/lib/systemd/system
unit=omarchy-mac-mthp.service
helper=$work/stage/usr/lib/omarchy-mac/mthp-apply
hook=$work/stage/usr/share/libalpm/hooks/90-omarchy-mac-mthp.hook

[[ -x $helper && $(stat -c %a "$helper" 2>/dev/null || stat -f %Lp "$helper") == "755" ]] ||
  fail 'mthp-apply is not installed executable 755'
[[ -f $units/$unit && ! -L $units/$unit ]] || fail "missing $unit"
[[ $(readlink "$units/multi-user.target.wants/$unit") == "../$unit" ]] ||
  fail "$unit is not enabled in multi-user.target.wants"
[[ -f $hook && ! -L $hook ]] || fail 'missing 90-omarchy-mac-mthp.hook'
[[ ! -e $work/stage/usr/lib/tmpfiles.d/99-omarchy-mac-mthp.conf ]] ||
  fail 'legacy unconditional tmpfiles drop-in must not be shipped'

for line in \
  'ConditionPathExists=/sys/kernel/mm/transparent_hugepage/hugepages-32768kB/enabled' \
  'ConditionPathExists=!/sys/kernel/mm/transparent_hugepage/hugepages-65536kB/enabled' \
  'After=local-fs.target systemd-tmpfiles-setup.service' \
  'Type=oneshot' \
  'ExecCondition=/usr/bin/omarchy-hw-apple-silicon' \
  'ExecStart=/usr/lib/omarchy-mac/mthp-apply' \
  'TimeoutStartSec=30s'; do
  grep -Fxq "$line" "$units/$unit" || fail "missing unit directive: $line"
done

if command -v systemd-analyze >/dev/null; then
  stub_systemd_boot_targets "$work/stage"
  printf '#!/bin/sh\nexit 0\n' >"$work/stage/usr/bin/omarchy-hw-apple-silicon"
  chmod +x "$work/stage/usr/bin/omarchy-hw-apple-silicon"
  systemd-analyze --root="$work/stage" verify --man=no "/usr/lib/systemd/system/$unit"
fi
pass 'omarchy-mac-mthp.service stages, verifies with systemd-analyze, and gates on 16 KiB Apple Silicon'

grep -Fxq 'Target = usr/lib/omarchy-mac/mthp-apply' "$hook" ||
  fail 'hook does not target mthp-apply'
grep -Fxq 'When = PostTransaction' "$hook" ||
  fail 'hook does not run on PostTransaction'
grep -Fq "systemd-detect-virt --quiet --chroot || ! systemd-notify --booted || systemctl --quiet start $unit; true'" "$hook" ||
  fail 'hook missing chroot/unbooted-root guards or systemctl start'

exec_line=$(sed -n 's/^Exec = //p' "$hook")
hook_cmd=${exec_line#/usr/bin/sh -c \'}
hook_cmd=${hook_cmd%\'}
[[ $hook_cmd != "$exec_line" ]] || fail 'hook Exec must use /usr/bin/sh -c single-quoted command'
hook_bin=$work/hook-bin
mkdir -p "$hook_bin"
cat >"$hook_bin/systemd-detect-virt" <<'STUB'
#!/bin/bash
exit "${SYSTEMD_DETECT_VIRT:-1}"
STUB
cat >"$hook_bin/systemd-notify" <<'STUB'
#!/bin/bash
exit "${SYSTEMD_NOTIFY:-1}"
STUB
cat >"$hook_bin/systemctl" <<'STUB'
#!/bin/bash
echo "systemctl $*" >>"$HOOK_CALLS"
exit "${SYSTEMCTL_STATUS:-0}"
STUB
chmod +x "$hook_bin/"*
hook_run() {
  : >"$work/hook-calls"
  env PATH="$hook_bin:/usr/bin:/bin" HOOK_CALLS="$work/hook-calls" "$@" sh -c "$hook_cmd" ||
    fail 'hook must never fail the pacman transaction' "$*"
}
hook_run SYSTEMD_DETECT_VIRT=0
[[ ! -s $work/hook-calls ]] || fail 'hook ran inside a chroot' "$(<"$work/hook-calls")"
hook_run SYSTEMD_DETECT_VIRT=1 SYSTEMD_NOTIFY=1
[[ ! -s $work/hook-calls ]] || fail 'hook ran on an unbooted root' "$(<"$work/hook-calls")"
hook_run SYSTEMD_DETECT_VIRT=1 SYSTEMD_NOTIFY=0
[[ $(<"$work/hook-calls") == "systemctl --quiet start $unit" ]] ||
  fail 'hook did not start unit on booted system' "$(<"$work/hook-calls")"
hook_run SYSTEMD_DETECT_VIRT=1 SYSTEMD_NOTIFY=0 SYSTEMCTL_STATUS=1
pass '90-omarchy-mac-mthp.hook applies on booted systems, skips chroot/unbooted roots, and never fails pacman'

mock_bin=$work/bin
mkdir -p "$mock_bin"
stub_apple_predicate "$mock_bin"
cat >"$mock_bin/omarchy-hw-platform" <<'STUB'
#!/bin/bash
echo "${PLATFORM:-aarch64-apple}"
STUB
chmod +x "$mock_bin/"*

run_helper() {
  local sys_root=$1 platform=${2:-aarch64-apple} helper_run=$helper
  if (( EUID == 0 )); then
    helper_run=$work/mthp-apply-root
    sed "s|^sys_root=/sys$|sys_root=$sys_root|" "$helper" >"$helper_run"
    chmod +x "$helper_run"
  fi
  PATH="$mock_bin:$PATH" PLATFORM=$platform OMARCHY_SYS_ROOT=$sys_root "$helper_run"
}

# 16 KiB Apple Silicon kernel: 2 MiB -> inherit, max_ptes_none -> 0; 32 MiB, 64 KiB, and global THP stay untouched.
sys16=$work/sys-16k
thp16=$sys16/kernel/mm/transparent_hugepage
mkdir -p "$thp16/hugepages-32768kB" "$thp16/hugepages-2048kB" "$thp16/hugepages-64kB" "$thp16/khugepaged"
printf 'always [madvise] never\n' >"$thp16/enabled"
printf 'always inherit madvise [never]\n' >"$thp16/hugepages-32768kB/enabled"
printf 'always inherit madvise [never]\n' >"$thp16/hugepages-2048kB/enabled"
printf 'always [inherit] madvise never\n' >"$thp16/hugepages-64kB/enabled"
printf '2047\n' >"$thp16/khugepaged/max_ptes_none"

run_helper "$sys16"
[[ $(<"$thp16/hugepages-32768kB/enabled") == "always inherit madvise [never]" ]] || fail 'modified 32 MiB PMD THP'
[[ $(<"$thp16/hugepages-2048kB/enabled") == "inherit" ]] || fail 'did not set 2 MiB contpte mTHP to inherit'
[[ $(<"$thp16/khugepaged/max_ptes_none") == "0" ]] || fail 'did not set khugepaged/max_ptes_none to 0'
[[ $(<"$thp16/enabled") == "always [madvise] never" ]] || fail 'modified global transparent_hugepage/enabled'
[[ $(<"$thp16/hugepages-64kB/enabled") == "always [inherit] madvise never" ]] || fail 'modified hugepages-64kB/enabled'
pass '16 KiB Apple Silicon kernel sets 2 MiB=inherit, max_ptes_none=0 and preserves 32 MiB, 64 KiB, and global THP'

# 4 KiB kernel (no hugepages-32768kB): must leave 2 MiB PMD THP and max_ptes_none untouched.
sys4=$work/sys-4k
thp4=$sys4/kernel/mm/transparent_hugepage
mkdir -p "$thp4/hugepages-2048kB" "$thp4/hugepages-64kB" "$thp4/khugepaged"
printf 'always [inherit] madvise never\n' >"$thp4/hugepages-2048kB/enabled"
printf '511\n' >"$thp4/khugepaged/max_ptes_none"

run_helper "$sys4"
[[ $(<"$thp4/hugepages-2048kB/enabled") == "always [inherit] madvise never" ]] || fail 'touched 4 KiB hugepages-2048kB'
[[ $(<"$thp4/khugepaged/max_ptes_none") == "511" ]] || fail 'touched 4 KiB khugepaged/max_ptes_none'
pass '4 KiB kernel is skipped without touching 2 MiB PMD THP or max_ptes_none'

# 64 KiB kernel (hugepages-65536kB present alongside hugepages-32768kB): must leave untouched.
sys64=$work/sys-64k
thp64=$sys64/kernel/mm/transparent_hugepage
mkdir -p "$thp64/hugepages-65536kB" "$thp64/hugepages-32768kB" "$thp64/hugepages-2048kB" "$thp64/khugepaged"
printf 'always inherit madvise [never]\n' >"$thp64/hugepages-65536kB/enabled"
printf 'always inherit madvise [never]\n' >"$thp64/hugepages-32768kB/enabled"
printf 'always inherit madvise [never]\n' >"$thp64/hugepages-2048kB/enabled"
printf '8191\n' >"$thp64/khugepaged/max_ptes_none"

run_helper "$sys64"
[[ $(<"$thp64/hugepages-32768kB/enabled") == "always inherit madvise [never]" ]] || fail 'touched 64 KiB hugepages-32768kB'
[[ $(<"$thp64/hugepages-2048kB/enabled") == "always inherit madvise [never]" ]] || fail 'touched 64 KiB hugepages-2048kB'
[[ $(<"$thp64/khugepaged/max_ptes_none") == "8191" ]] || fail 'touched 64 KiB khugepaged/max_ptes_none'
pass '64 KiB kernel is skipped without touching THP knobs'

# Missing sysfs and non-Apple platforms exit 0 without touching anything.
run_helper "$work/nosys"
[[ ! -e $work/nosys ]] || fail 'created files when sysfs was absent'

sys_x86=$work/sys-x86
thp_x86=$sys_x86/kernel/mm/transparent_hugepage
mkdir -p "$thp_x86/hugepages-32768kB" "$thp_x86/hugepages-2048kB" "$thp_x86/khugepaged"
printf 'untouched\n' >"$thp_x86/hugepages-32768kB/enabled"
printf 'untouched\n' >"$thp_x86/hugepages-2048kB/enabled"
printf 'untouched\n' >"$thp_x86/khugepaged/max_ptes_none"
run_helper "$sys_x86" x86
[[ $(<"$thp_x86/hugepages-32768kB/enabled") == "untouched" ]] || fail 'modified 32 MiB node off Apple Silicon'
[[ $(<"$thp_x86/hugepages-2048kB/enabled") == "untouched" ]] || fail 'modified 2 MiB node off Apple Silicon'
[[ $(<"$thp_x86/khugepaged/max_ptes_none") == "untouched" ]] || fail 'modified max_ptes_none off Apple Silicon'
pass 'missing sysfs and non-Apple platforms exit cleanly without changes'

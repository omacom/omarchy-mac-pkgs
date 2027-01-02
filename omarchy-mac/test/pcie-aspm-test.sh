#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

"$ROOT/install" "$work/stage"
units=$work/stage/usr/lib/systemd/system
unit=omarchy-mac-pcie-aspm.service
helper=$work/stage/usr/lib/omarchy-mac/pcie-aspm-apply
hook=$work/stage/usr/share/libalpm/hooks/90-omarchy-mac-pcie-aspm.hook

# 1. Staged layout, boot-only design (no pacman hook), unit directives, and systemd-analyze verify.
[[ -x $helper && $(readlink "$units/multi-user.target.wants/$unit") == "../$unit" ]] ||
  fail 'the package installs pcie-aspm-apply and links the boot service'
[[ ! -e $hook ]] ||
  fail 'PCIe ASPM policy must apply at boot only, not via a pacman hook mid-session'
for line in \
  'ConditionFirmware=device-tree-compatible(apple,arm-platform)' \
  'ConditionFirmware=!device-tree-compatible(apple,t8140)' \
  'ConditionPathExists=/sys/module/pcie_aspm/parameters/policy' \
  'ConditionKernelCommandLine=!pcie_aspm=off' \
  'ConditionKernelCommandLine=!pcie-aspm=off' \
  'ConditionKernelCommandLine=!pcie_aspm.policy' \
  'ConditionKernelCommandLine=!pcie-aspm.policy' \
  'After=local-fs.target' \
  'Type=oneshot' \
  'ExecCondition=/usr/bin/omarchy-hw-apple-silicon' \
  'ExecStart=/usr/lib/omarchy-mac/pcie-aspm-apply' \
  'TimeoutStartSec=30s'; do
  grep -Fxq "$line" "$units/$unit" || fail "missing unit directive: $line"
done
if command -v systemd-analyze >/dev/null; then
  stub_systemd_boot_targets "$work/stage"
  printf '#!/bin/sh\nexit 0\n' >"$work/stage/usr/bin/omarchy-hw-apple-silicon"
  chmod +x "$work/stage/usr/bin/omarchy-hw-apple-silicon"
  systemd-analyze --root="$work/stage" verify --man=no "/usr/lib/systemd/system/$unit"
fi
pass 'boot-only unit directives, MacBook Neo exclusion, and staging pass verification'

# 2. Behavioral checks for lib/pcie-aspm-apply.
mkdir -p "$work/bin" "$work/globdir"
stub_apple_predicate "$work/bin"
cat >"$work/bin/omarchy-hw-platform" <<'STUB'
#!/bin/bash
echo "${PLATFORM:-aarch64-apple}"
STUB
chmod +x "$work/bin/"*
# Populate single-letter files matching characters inside "[powersupersave]" to catch globbing bugs.
touch "$work/globdir/"{a,d,e,o,p,r,s,u,v,w}

sys=$work/sys
policy=$sys/module/pcie_aspm/parameters/policy
compat=$sys/firmware/devicetree/base/compatible
cmdline=$work/cmdline

reset_fixture() {
  local policy_val=${1:-[default] performance powersave powersupersave}
  local cmdline_val=${2:-root=UUID=1 rw quiet}
  local compat_items=${3:-apple,j413 apple,t8112 apple,arm-platform}
  rm -rf "$sys" "$cmdline"
  mkdir -p "$(dirname "$policy")" "$(dirname "$compat")"
  printf '%s\n' "$policy_val" >"$policy"
  printf '%s\n' "$cmdline_val" >"$cmdline"
  : >"$compat"
  local item
  for item in $compat_items; do
    printf '%s\0' "$item" >>"$compat"
  done
}

helper_run=$helper
if (( EUID == 0 )); then
  helper_run=$work/pcie-aspm-apply-root
  sed -e "s|^sys_root=/sys$|sys_root=$sys|" \
    -e "s|^cmdline_path=/proc/cmdline$|cmdline_path=$cmdline|" \
    "$helper" >"$helper_run"
  chmod +x "$helper_run"
fi

run_helper() {
  (
    cd "$work/globdir"
    env PATH="$work/bin:$PATH" OMARCHY_SYS_ROOT="$sys" OMARCHY_PROC_CMDLINE="$cmdline" "$@" "$helper_run"
  )
}

# Happy path on Apple Silicon switches [default] to powersupersave with no stderr warnings on NUL-separated compatible.
reset_fixture
stderr_file=$work/stderr
run_helper 2>"$stderr_file"
[[ $(<"$policy") == "powersupersave" ]] || fail 'expected powersupersave write' "$(cat "$policy")"
[[ ! -s $stderr_file ]] || fail 'NUL-separated device-tree compatible leaked stderr warnings' "$(cat "$stderr_file")"
pass 'applies powersupersave on Apple Silicon when policy is default'

# MacBook Neo (apple,t8140) leaves the policy file untouched.
reset_fixture '[default] performance powersave powersupersave' 'root=UUID=1 rw quiet' 'apple,j700 apple,t8140 apple,arm-platform'
chmod 0444 "$policy"
run_helper
chmod 0644 "$policy"
[[ $(<"$policy") == "[default] performance powersave powersupersave" ]] ||
  fail 'MacBook Neo (apple,t8140) must not modify policy' "$(cat "$policy")"
pass 'skips MacBook Neo (apple,t8140)'

# Non-Apple platform leaves the policy file untouched.
reset_fixture
run_helper PLATFORM=x86_64
[[ $(<"$policy") == "[default] performance powersave powersupersave" ]] ||
  fail 'non-Apple platform must not modify policy' "$(cat "$policy")"
pass 'skips non-Apple platforms'

# Missing sysfs policy node exits cleanly.
rm -rf "$sys"
run_helper
[[ ! -e $policy ]] || fail 'missing sysfs policy node must not be created'
pass 'skips cleanly when CONFIG_PCIEASPM sysfs node is absent'

# Already-active [powersupersave] performs no write (proven with a read-only fixture).
reset_fixture 'default performance powersave [powersupersave]'
chmod 0444 "$policy"
run_helper
chmod 0644 "$policy"
[[ $(<"$policy") == 'default performance powersave [powersupersave]' ]] ||
  fail 'already-active powersupersave should not be rewritten' "$(cat "$policy")"
pass 'idempotent and glob-safe when powersupersave is already active'

# Kernel without powersupersave in the policy list is left untouched.
reset_fixture '[default] performance powersave'
chmod 0444 "$policy"
run_helper
chmod 0644 "$policy"
[[ $(<"$policy") == '[default] performance powersave' ]] ||
  fail 'must not write powersupersave when kernel does not advertise it' "$(cat "$policy")"
pass 'skips cleanly when kernel does not offer powersupersave'

# Explicit kernel command-line overrides leave the policy untouched.
for arg in \
  'pcie_aspm=off' \
  'pcie-aspm=off' \
  'pcie_aspm.policy=default' \
  'pcie_aspm.policy=performance' \
  'pcie_aspm.policy=powersave' \
  'pcie-aspm.policy=default'; do
  reset_fixture '[default] performance powersave powersupersave' "root=UUID=1 $arg quiet"
  chmod 0444 "$policy"
  run_helper
  chmod 0644 "$policy"
  [[ $(<"$policy") == '[default] performance powersave powersupersave' ]] ||
    fail "cmdline $arg must leave policy untouched" "$(cat "$policy")"
done
pass 'respects pcie_aspm=off and pcie_aspm.policy=* kernel command-line choices'

# pcie_aspm=force (no policy choice) and args after -- still apply powersupersave.
reset_fixture '[default] performance powersave powersupersave' 'root=UUID=1 pcie_aspm=force quiet'
run_helper
[[ $(<"$policy") == "powersupersave" ]] || fail 'pcie_aspm=force should still apply powersupersave' "$(cat "$policy")"

reset_fixture '[default] performance powersave powersupersave' 'root=UUID=1 quiet -- pcie_aspm=off pcie_aspm.policy=default'
run_helper
[[ $(<"$policy") == "powersupersave" ]] || fail 'tokens after -- are init args, not kernel params' "$(cat "$policy")"
pass 'handles pcie_aspm=force and ignores tokens after --'

# Unwritable and unreadable policy files fail non-zero with error output (non-root DAC check).
if (( EUID != 0 )); then
  reset_fixture '[default] performance powersave powersupersave'
  chmod 0444 "$policy"
  rc=0
  err=$(run_helper 2>&1) || rc=$?
  chmod 0644 "$policy"
  (( rc != 0 )) && [[ -n $err ]] || fail 'permission denied on write must fail loudly' "rc=$rc err=$err"

  reset_fixture '[default] performance powersave powersupersave'
  chmod 0000 "$policy"
  rc=0
  err=$(run_helper 2>&1) || rc=$?
  chmod 0644 "$policy"
  (( rc != 0 )) && [[ -n $err ]] || fail 'unreadable policy file must fail loudly' "rc=$rc err=$err"
fi
pass 'surfaces unexpected read and permission failures instead of swallowing them'

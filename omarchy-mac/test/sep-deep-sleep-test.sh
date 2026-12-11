#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# Stage the package and verify the read-only SEP loader unit, its wants link,
# its ordering, and that touchid-wait is gated on Touch ID agreement.
"$ROOT/install" "$work/root"
units=$work/root/usr/lib/systemd/system
unit=$units/omarchy-mac-sep-deep-sleep.service
link=$units/multi-user.target.wants/omarchy-mac-sep-deep-sleep.service
helper=$work/root/usr/lib/omarchy-mac/sep-deep-sleep
wait_unit=$units/omarchy-mac-touchid-wait.service
[[ -f $unit && -L $link && $(readlink "$link") == "../omarchy-mac-sep-deep-sleep.service" && -x $helper ]] ||
  fail 'the read-only SEP deep-sleep unit, wants link and helper are staged'
grep -Fxq 'ConditionPathExists=!/etc/omarchy-mac/touchid-on' "$unit" &&
  grep -Fxq 'After=local-fs.target omarchy-mac-touchid-status.service' "$unit" &&
  grep -Fxq 'Before=display-manager.service fprintd.service sleep.target' "$unit" &&
  grep -Fxq 'ExecCondition=/usr/bin/omarchy-hw-apple-silicon' "$unit" &&
  grep -Fxq 'ExecCondition=/usr/lib/omarchy-mac/sep-deep-sleep --needed' "$unit" &&
  grep -Fxq 'ExecStartPre=/usr/bin/udevadm wait --timeout=20 /dev/disk/by-partlabel/iBootSystemContainer' "$unit" &&
  grep -Fxq 'ExecStart=/usr/lib/omarchy-mac/sep-deep-sleep' "$unit" ||
  fail 'the unit is gated on Touch ID being off, runs after touchid-status, and waits for the iBoot System Container'
! grep -Eq '^(Wants|Requires|BindsTo|After)=.*\.device' "$unit" ||
  fail 'the unit never uses a .device dependency that would hold up non-Neo boots'
grep -Fxq 'ConditionPathExists=/etc/omarchy-mac/touchid-on' "$wait_unit" ||
  fail 'touchid-wait runs only when Touch ID is enabled so a read-only SEP never stalls fprintd'
pass 'the read-only SEP deep-sleep unit and helper are staged with the expected conditions and ordering'

if command -v systemd-analyze >/dev/null && systemd-analyze condition --help >/dev/null 2>&1; then
  mkdir -p "$work/condition"
  agreed=$work/condition/touchid-on
  condition=$(grep '^ConditionPathExists=' "$unit")
  check_condition() {
    systemd-analyze condition "${condition//\/etc\/omarchy-mac\/touchid-on/$agreed}" >/dev/null 2>&1
  }
  check_condition || fail 'the unit runs when Touch ID is off'
  touch "$agreed"
  ! check_condition || fail 'the unit is skipped once Touch ID is on'
  pass 'the unit condition skips when Touch ID is enabled and runs otherwise'
fi

# Stub external commands and test --needed and loading against fixture trees.
fixture=$work/fixture
tree=$fixture/tree
mkdir -p "$fixture/bin"
printf '#!/bin/bash\necho "${PLATFORM:-aarch64-apple}"\n' >"$fixture/bin/omarchy-hw-platform"
stub_apple_predicate "$fixture/bin"
cat >"$fixture/bin/modinfo" <<'STUB'
#!/bin/bash
printf '%s\n' "${MODINFO_PARMS:-}"
STUB
cat >"$fixture/bin/modprobe" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >>"$MODPROBE_LOG"
STUB
chmod +x "$fixture/bin/"*

setup_tree() {
  rm -rf "$tree" "$fixture/module"
  mkdir -p "$tree/chosen" "$tree/soc/sep@282600000"
  printf '%s\0' "$@" >"$tree/compatible"
  printf '12345678' >"$tree/chosen/aurora,s2r-mailbox"
  printf 'apple,sep\0' >"$tree/soc/sep@282600000/compatible"
  printf 'okay\0' >"$tree/soc/sep@282600000/status"
}

run_helper() {
  PATH="$fixture/bin:$PATH" OMARCHY_MAC_SEP_TREE=$tree OMARCHY_MAC_SEP_MODULE=$fixture/module \
    MODPROBE_LOG=$fixture/modprobe.log "$helper" "$@"
}

# Positive cases: Neo with s2r-mailbox, enabled SEP (explicit okay or no status),
# and a kernel declaring keystore_only.
setup_tree apple,j700 apple,t8140 apple,arm-platform
MODINFO_PARMS=$'keystore_only:desc\nxart_guard:desc' run_helper --needed ||
  fail 'a Neo with s2r-mailbox, enabled SEP and keystore_only needs the read-only load'
rm "$tree/soc/sep@282600000/status"
MODINFO_PARMS=$'keystore_only:desc\nxart_guard:desc' run_helper --needed ||
  fail 'a SEP node without a status property counts as enabled'

# Negative cases: raw Stage 1 (no mailbox), disabled/missing SEP, other Macs,
# non-Apple platform, already-loaded module, or kernel lacking keystore_only.
setup_tree apple,j700 apple,t8140 apple,arm-platform
rm "$tree/chosen/aurora,s2r-mailbox"
! MODINFO_PARMS=$'keystore_only:desc\nxart_guard:desc' run_helper --needed ||
  fail 'a Neo without aurora,s2r-mailbox skips the load'

setup_tree apple,j700 apple,t8140 apple,arm-platform
printf 'disabled\0' >"$tree/soc/sep@282600000/status"
! MODINFO_PARMS=$'keystore_only:desc\nxart_guard:desc' run_helper --needed ||
  fail 'a disabled SEP node skips the load'

setup_tree apple,j700 apple,t8140 apple,arm-platform
rm -rf "$tree/soc/sep@282600000"
! MODINFO_PARMS=$'keystore_only:desc\nxart_guard:desc' run_helper --needed ||
  fail 'a tree without a SEP node skips the load'

for board in "apple,j313 apple,t8103" "apple,j416c apple,t6021" "apple,j613 apple,t8122" "apple,j616c apple,t6041"; do
  read -r -a compatibles <<<"$board apple,arm-platform"
  setup_tree "${compatibles[@]}"
  ! MODINFO_PARMS=$'keystore_only:desc\nxart_guard:desc' run_helper --needed ||
    fail "non-Neo board ($board) skips the Neo deep-sleep loader"
done

setup_tree apple,j700 apple,t8140 apple,arm-platform
! PLATFORM=x86_64 MODINFO_PARMS=$'keystore_only:desc\nxart_guard:desc' run_helper --needed ||
  fail 'non-Apple hardware skips the load'

mkdir -p "$fixture/module"
! MODINFO_PARMS=$'keystore_only:desc\nxart_guard:desc' run_helper --needed ||
  fail 'an already-loaded apple_sep skips the load'
rmdir "$fixture/module"

! MODINFO_PARMS=$'xart_writes:desc\nprovision_keybag:desc' run_helper --needed ||
  fail 'a kernel without keystore_only skips the load rather than loading writable'
pass 'sep-deep-sleep --needed matches only an unloaded Neo with s2r-mailbox, enabled SEP and keystore_only'

# Load path: passes keystore_only=1 xart_guard=2 when both exist, keystore_only=1
# when xart_guard is absent, and refuses if keystore_only is absent.
: >"$fixture/modprobe.log"
MODINFO_PARMS=$'keystore_only:desc\nxart_guard:desc' run_helper ||
  fail 'loading with keystore_only and xart_guard succeeds'
[[ $(<"$fixture/modprobe.log") == "apple-sep keystore_only=1 xart_guard=2" ]] ||
  fail 'modprobe receives keystore_only=1 xart_guard=2' "$(<"$fixture/modprobe.log")"

: >"$fixture/modprobe.log"
MODINFO_PARMS=$'keystore_only:desc' run_helper ||
  fail 'loading with keystore_only alone succeeds when xart_guard is absent'
[[ $(<"$fixture/modprobe.log") == "apple-sep keystore_only=1" ]] ||
  fail 'modprobe receives keystore_only=1' "$(<"$fixture/modprobe.log")"

: >"$fixture/modprobe.log"
! MODINFO_PARMS=$'xart_guard:desc' run_helper 2>/dev/null ||
  fail 'loading refuses when keystore_only is absent'
[[ ! -s $fixture/modprobe.log ]] || fail 'refusal never calls modprobe'

mkdir -p "$fixture/module"
MODINFO_PARMS=$'xart_guard:desc' run_helper ||
  fail 'load path exits 0 when apple_sep is already loaded'
[[ ! -s $fixture/modprobe.log ]] || fail 'already-loaded module never calls modprobe'
pass 'sep-deep-sleep loads read-only with keystore_only=1 and xart_guard=2 and refuses unsafe kernels'

if command -v systemd-analyze >/dev/null; then
  stub_systemd_boot_targets "$work/root"
  mkdir -p "$work/root/usr/bin"
  for command in omarchy-hw-apple-silicon udevadm; do
    printf '#!/bin/sh\nexit 0\n' >"$work/root/usr/bin/$command"
    chmod +x "$work/root/usr/bin/$command"
  done
  systemd-analyze --root="$work/root" verify --man=no /usr/lib/systemd/system/omarchy-mac-sep-deep-sleep.service 2>"$work/verify" ||
    fail 'systemd accepts omarchy-mac-sep-deep-sleep.service' "$(cat "$work/verify")"
  pass 'systemd accepts omarchy-mac-sep-deep-sleep.service'
fi

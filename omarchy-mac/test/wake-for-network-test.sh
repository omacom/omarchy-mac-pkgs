#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
"$ROOT/install" "$work/stage"

rule=$work/stage/usr/lib/udev/rules.d/63-omarchy-mac-wake-for-network.rules
hook=$work/stage/usr/share/libalpm/hooks/90-omarchy-mac-wake-for-network.hook
helper=$work/stage/usr/lib/omarchy-mac/wake-for-network-apply

[[ -f $rule && ! -L $rule ]] || fail 'missing 63-omarchy-mac-wake-for-network.rules'
[[ -f $hook && ! -L $hook ]] || fail 'missing 90-omarchy-mac-wake-for-network.hook'
[[ -x $helper && $(stat -c %a "$helper" 2>/dev/null || stat -f %Lp "$helper") == "755" ]] ||
  fail 'wake-for-network-apply is not executable 755'
[[ $(stat -c %a "$rule" 2>/dev/null || stat -f %Lp "$rule") == "644" ]] ||
  fail '63-omarchy-mac-wake-for-network.rules does not have mode 644'

grep -Fq 'SUBSYSTEM=="power_supply", ACTION=="change", ATTR{type}=="Mains", RUN+="/usr/lib/omarchy-mac/wake-for-network-apply"' "$rule" ||
  fail 'rule missing Mains power_supply trigger'
grep -Fq 'SUBSYSTEM=="net", ACTION=="add", ENV{DEVTYPE}!="wlan", RUN+="/usr/lib/omarchy-mac/wake-for-network-apply"' "$rule" ||
  fail 'rule missing wired net trigger'
grep -Fq 'SUBSYSTEM=="ieee80211", ACTION=="add", RUN+="/usr/lib/omarchy-mac/wake-for-network-apply"' "$rule" ||
  fail 'rule missing ieee80211 trigger'
if command -v udevadm >/dev/null && udevadm verify --help >/dev/null 2>&1; then
  udevadm verify --resolve-names=never --no-style "$rule" >/dev/null ||
    fail 'udevadm verify rejected 63-omarchy-mac-wake-for-network.rules'
fi
pass '63-omarchy-mac-wake-for-network.rules stages with mode 644 and passes udevadm verify'

grep -Fxq 'Target = usr/lib/udev/rules.d/63-omarchy-mac-wake-for-network.rules' "$hook" ||
  fail 'hook does not target 63-omarchy-mac-wake-for-network.rules'
grep -Fxq 'Target = usr/lib/omarchy-mac/wake-for-network-apply' "$hook" ||
  fail 'hook does not target wake-for-network-apply'
grep -Fxq 'When = PostTransaction' "$hook" || fail 'hook does not run PostTransaction'
grep -Fq 'systemd-detect-virt --quiet --chroot' "$hook" || fail 'hook missing chroot guard'
grep -Fq '! systemd-notify --booted' "$hook" || fail 'hook missing unbooted-root guard'
grep -Fq '/usr/lib/omarchy-mac/wake-for-network-apply --all' "$hook" || fail 'hook does not call wake-for-network-apply --all'

exec_line=$(sed -n 's/^Exec = //p' "$hook")
hook_cmd=${exec_line#/usr/bin/sh -c \'}
hook_cmd=${hook_cmd%\'}
hook_cmd=${hook_cmd//\/usr\/lib\/omarchy-mac\/wake-for-network-apply/wake-for-network-apply}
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
cat >"$hook_bin/wake-for-network-apply" <<'STUB'
#!/bin/bash
echo "wake-for-network-apply $*" >>"$HOOK_CALLS"
exit "${APPLY_STATUS:-0}"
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
[[ $(<"$work/hook-calls") == "wake-for-network-apply --all" ]] ||
  fail 'hook did not run wake-for-network-apply --all on booted system' "$(<"$work/hook-calls")"
hook_run SYSTEMD_DETECT_VIRT=1 SYSTEMD_NOTIFY=0 APPLY_STATUS=1
pass '90-omarchy-mac-wake-for-network.hook skips chroot/unbooted roots, runs on booted systems, and never fails pacman'

mock_sys=$work/mock-sys
mock_etc=$work/mock-etc
mock_run=$work/mock-run
mock_bin=$work/mock-bin
call_log=$work/calls.log
mkdir -p "$mock_bin"

cat >"$mock_bin/udevadm" <<'STUB'
#!/bin/bash
printf 'udevadm %s\n' "$*" >>"$CALL_LOG"
exit "${UDEV_RC:-0}"
STUB
cat >"$mock_bin/ethtool" <<'STUB'
#!/bin/bash
if [[ $1 == "-s" ]]; then
  printf 'ethtool %s\n' "$*" >>"$CALL_LOG"
  exit 0
fi
case $1 in
  enp1s0|enp2s0u1)
    printf 'Settings for %s:\n\tSupports Wake-on: pumbg\n\tWake-on: d\n' "$1"
    ;;
  enp3s0)
    printf 'Settings for %s:\n\tSupports Wake-on: d\n\tWake-on: d\n' "$1"
    ;;
esac
STUB
cat >"$mock_bin/iw" <<'STUB'
#!/bin/bash
if [[ $1 == "phy" && $3 == "info" ]]; then
  case $2 in
    phy0)
      printf 'Wiphy phy0\n\tWoWLAN support:\n\t\t * wake up on anything\n\t\t * wake up on magic packet\n\tsoftware interface modes:\n'
      ;;
    phy1)
      printf 'Wiphy phy1\n\tWoWLAN support:\n\t\t * wake up on anything\n\tsoftware interface modes:\n'
      ;;
  esac
  exit 0
fi
if [[ $1 == "phy" && $3 == "wowlan" && $4 == "show" ]]; then
  if [[ $2 == "phy1" && ${PHY1_STALE_ANY:-0} == "1" ]]; then
    printf 'WoWLAN is enabled:\n * wake up on special any trigger\n'
  else
    printf 'WoWLAN is disabled.\n'
  fi
  exit 0
fi
printf 'iw %s\n' "$*" >>"$CALL_LOG"
STUB
cat >"$mock_bin/omarchy-hw-platform" <<'STUB'
#!/bin/bash
echo "${PLATFORM:-aarch64-apple}"
STUB
stub_apple_predicate "$mock_bin"
chmod +x "$mock_bin/"*

seed_sysfs() {
  local mode=${1:-ac}
  rm -rf "$mock_sys" "$mock_etc" "$mock_run"
  mkdir -p "$mock_sys/class/power_supply" "$mock_sys/class/net" "$mock_sys/class/ieee80211"

  if [[ $mode == "ac" || $mode == "battery" ]]; then
    mkdir -p "$mock_sys/class/power_supply/macsmc-ac" "$mock_sys/class/power_supply/macsmc-battery"
    printf 'Mains\n' >"$mock_sys/class/power_supply/macsmc-ac/type"
    if [[ $mode == "ac" ]]; then
      printf '1\n' >"$mock_sys/class/power_supply/macsmc-ac/online"
    else
      printf '0\n' >"$mock_sys/class/power_supply/macsmc-ac/online"
    fi
    printf 'Battery\n' >"$mock_sys/class/power_supply/macsmc-battery/type"
  fi

  # PCI wired Ethernet supporting WoL g.
  mkdir -p "$mock_sys/devices/pci0/enp1s0/power" "$mock_sys/class/net/enp1s0"
  printf 'disabled\n' >"$mock_sys/devices/pci0/enp1s0/power/wakeup"
  ln -s "$mock_sys/devices/pci0/enp1s0" "$mock_sys/class/net/enp1s0/device"

  # USB wired Ethernet adapter (wakeup lives on both interface and parent usb_device).
  mkdir -p "$mock_sys/devices/usb1/1-1/power" "$mock_sys/devices/usb1/1-1/1-1:1.0/power" "$mock_sys/class/net/enp2s0u1"
  printf '0bda\n' >"$mock_sys/devices/usb1/1-1/idVendor"
  printf 'disabled\n' >"$mock_sys/devices/usb1/1-1/power/wakeup"
  printf 'disabled\n' >"$mock_sys/devices/usb1/1-1/1-1:1.0/power/wakeup"
  ln -s "$mock_sys/devices/usb1/1-1/1-1:1.0" "$mock_sys/class/net/enp2s0u1/device"

  # Wired Ethernet without WoL g support, plus wireless netdev and loopback (must be skipped).
  mkdir -p "$mock_sys/devices/pci0/enp3s0/power" "$mock_sys/class/net/enp3s0"
  printf 'disabled\n' >"$mock_sys/devices/pci0/enp3s0/power/wakeup"
  ln -s "$mock_sys/devices/pci0/enp3s0" "$mock_sys/class/net/enp3s0/device"
  mkdir -p "$mock_sys/class/net/wlan0/wireless" "$mock_sys/class/net/lo"
  ln -s "$mock_sys/devices/pci0/enp3s0" "$mock_sys/class/net/wlan0/device"

  # phy0 supports magic-packet WoWLAN; phy1 only supports wake-on-anything.
  mkdir -p "$mock_sys/devices/pci0/wifi0/power" "$mock_sys/class/ieee80211/phy0"
  printf 'disabled\n' >"$mock_sys/devices/pci0/wifi0/power/wakeup"
  ln -s "$mock_sys/devices/pci0/wifi0" "$mock_sys/class/ieee80211/phy0/device"
  mkdir -p "$mock_sys/devices/pci0/wifi1/power" "$mock_sys/class/ieee80211/phy1"
  printf 'disabled\n' >"$mock_sys/devices/pci0/wifi1/power/wakeup"
  ln -s "$mock_sys/devices/pci0/wifi1" "$mock_sys/class/ieee80211/phy1/device"
}

run_apply() {
  PATH="$mock_bin:$PATH" OMARCHY_SYS_ROOT=$mock_sys OMARCHY_ETC_ROOT=$mock_etc OMARCHY_RUN_ROOT=$mock_run CALL_LOG=$call_log "$helper" "$@"
}

# 1. Off Apple Silicon, helper exits 0 without touching tools or sysfs.
seed_sysfs ac
: >"$call_log"
PLATFORM=x86 run_apply --all
[[ ! -s $call_log ]] || fail 'ran commands off Apple Silicon' "$(<"$call_log")"
[[ $(<"$mock_sys/devices/pci0/enp1s0/power/wakeup") == "disabled" ]] || fail 'modified wakeup off Apple Silicon'
pass 'wake-for-network-apply is a no-op off Apple Silicon'

# 2. On AC power, arms WoL g on supported wired NICs, parent USB wakeup, and magic-packet WoWLAN; never arms any-only phy1 and disarms stale any.
seed_sysfs ac
: >"$call_log"
PHY1_STALE_ANY=1 run_apply
grep -Fxq 'ethtool -s enp1s0 wol g' "$call_log" || fail 'missed PCI wired WoL on AC' "$(<"$call_log")"
grep -Fxq 'ethtool -s enp2s0u1 wol g' "$call_log" || fail 'missed USB wired WoL on AC' "$(<"$call_log")"
! grep -Fq 'enp3s0' "$call_log" || fail 'touched wired NIC without WoL g support' "$(<"$call_log")"
! grep -Fq 'wlan0' "$call_log" || fail 'ran ethtool on wireless interface' "$(<"$call_log")"
grep -Fxq 'iw phy phy0 wowlan enable magic-packet' "$call_log" || fail 'missed magic-packet WoWLAN on AC' "$(<"$call_log")"
grep -Fxq 'iw phy phy1 wowlan disable' "$call_log" || fail 'failed to disarm stale any trigger on phy1' "$(<"$call_log")"
[[ $(<"$mock_sys/devices/pci0/enp1s0/power/wakeup") == "enabled" ]] || fail 'did not enable PCI NIC power/wakeup'
[[ $(<"$mock_sys/devices/usb1/1-1/power/wakeup") == "enabled" ]] || fail 'did not enable parent USB device power/wakeup'
[[ $(<"$mock_sys/devices/pci0/wifi0/power/wakeup") == "enabled" ]] || fail 'did not enable phy0 power/wakeup'
[[ $(<"$mock_sys/devices/pci0/wifi1/power/wakeup") == "disabled" ]] || fail 'enabled power/wakeup on any-only phy1'
pass 'AC power arms WoL g, USB parent wakeup, and magic-packet WoWLAN while disarming stale any triggers'

# 3. On battery, disarms WoL and WoWLAN without enabling power/wakeup.
seed_sysfs battery
: >"$call_log"
run_apply
grep -Fxq 'ethtool -s enp1s0 wol d' "$call_log" || fail 'did not disarm PCI WoL on battery' "$(<"$call_log")"
grep -Fxq 'ethtool -s enp2s0u1 wol d' "$call_log" || fail 'did not disarm USB WoL on battery' "$(<"$call_log")"
grep -Fxq 'iw phy phy0 wowlan disable' "$call_log" || fail 'did not disarm WoWLAN on battery' "$(<"$call_log")"
[[ $(<"$mock_sys/devices/pci0/enp1s0/power/wakeup") == "disabled" ]] || fail 'enabled wakeup on battery'
pass 'battery power disarms WoL and WoWLAN'

# 4. Desktop Mac (no Mains power supply) arms WoL and WoWLAN by default.
seed_sysfs desktop
: >"$call_log"
run_apply
grep -Fxq 'ethtool -s enp1s0 wol g' "$call_log" || fail 'desktop Mac did not arm wired WoL' "$(<"$call_log")"
grep -Fxq 'iw phy phy0 wowlan enable magic-packet' "$call_log" || fail 'desktop Mac did not arm WoWLAN' "$(<"$call_log")"
pass 'desktop Macs with no Mains power supply arm WoL and WoWLAN'

# 5. /etc/omarchy-mac/wake-for-network overrides policy (always on battery, never on AC without trailing newline).
seed_sysfs battery
mkdir -p "$mock_etc/omarchy-mac"
printf 'always' >"$mock_etc/omarchy-mac/wake-for-network"
: >"$call_log"
run_apply
grep -Fxq 'iw phy phy0 wowlan enable magic-packet' "$call_log" || fail 'policy always did not arm on battery' "$(<"$call_log")"

seed_sysfs ac
mkdir -p "$mock_etc/omarchy-mac"
printf 'never' >"$mock_etc/omarchy-mac/wake-for-network"
: >"$call_log"
run_apply
grep -Fxq 'ethtool -s enp1s0 wol d' "$call_log" || fail 'policy never did not disarm WoL on AC' "$(<"$call_log")"
grep -Fxq 'iw phy phy0 wowlan disable' "$call_log" || fail 'policy never did not disarm WoWLAN on AC' "$(<"$call_log")"
pass '/etc/omarchy-mac/wake-for-network policy always and never override adapter state'

# 6. Vanishing sysfs entries do not abort, and missing ethtool or iw still configures the other interface type hermetically.
seed_sysfs ac
mkdir -p "$mock_sys/class/power_supply/00-vanishing"
ln -s /nonexistent "$mock_sys/class/power_supply/00-vanishing/type"
link_base_tools() {
  local dir=$1 tool path
  mkdir -p "$dir"
  for tool in awk grep; do
    path=$(command -v "$tool")
    ln -s "$path" "$dir/$tool"
  done
}

no_ethtool_bin=$work/no-ethtool-bin
link_base_tools "$no_ethtool_bin"
cp "$mock_bin/iw" "$mock_bin/udevadm" "$mock_bin/omarchy-hw-platform" "$mock_bin/omarchy-hw-apple-silicon" "$no_ethtool_bin/"
: >"$call_log"
stderr_out=$(PATH="$no_ethtool_bin" OMARCHY_SYS_ROOT=$mock_sys OMARCHY_ETC_ROOT=$mock_etc OMARCHY_RUN_ROOT=$mock_run CALL_LOG=$call_log "$helper" 2>&1 >/dev/null)
[[ -z $stderr_out ]] || fail 'vanishing power_supply leaked stderr' "$stderr_out"
! grep -Fq 'ethtool' "$call_log" || fail 'called ethtool when absent from PATH' "$(<"$call_log")"
grep -Fxq 'iw phy phy0 wowlan enable magic-packet' "$call_log" || fail 'missing ethtool broke Wi-Fi WoWLAN path' "$(<"$call_log")"

seed_sysfs ac
no_iw_bin=$work/no-iw-bin
link_base_tools "$no_iw_bin"
cp "$mock_bin/ethtool" "$mock_bin/udevadm" "$mock_bin/omarchy-hw-platform" "$mock_bin/omarchy-hw-apple-silicon" "$no_iw_bin/"
: >"$call_log"
PATH="$no_iw_bin" OMARCHY_SYS_ROOT=$mock_sys OMARCHY_ETC_ROOT=$mock_etc OMARCHY_RUN_ROOT=$mock_run CALL_LOG=$call_log "$helper"
! grep -Fq 'iw ' "$call_log" || fail 'called iw when absent from PATH' "$(<"$call_log")"
grep -Fxq 'ethtool -s enp1s0 wol g' "$call_log" || fail 'missing iw broke wired WoL path' "$(<"$call_log")"
pass 'vanishing sysfs entries fail safely and missing ethtool or iw leaves the other path working'

# 7. --all reloads udev and respects both /etc/udev/rules.d and /run/udev/rules.d masks.
seed_sysfs ac
: >"$call_log"
UDEV_RC=1 run_apply --all
grep -Fxq 'udevadm control --reload' "$call_log" || fail '--all did not reload udev' "$(<"$call_log")"
grep -Fxq 'iw phy phy0 wowlan enable magic-packet' "$call_log" || fail '--all did not apply policy' "$(<"$call_log")"

seed_sysfs ac
mkdir -p "$mock_etc/udev/rules.d"
ln -s /dev/null "$mock_etc/udev/rules.d/63-omarchy-mac-wake-for-network.rules"
: >"$call_log"
run_apply --all
[[ $(<"$call_log") == "udevadm control --reload" ]] || fail '/etc mask did not suppress --all' "$(<"$call_log")"

seed_sysfs ac
mkdir -p "$mock_run/udev/rules.d"
ln -s /dev/null "$mock_run/udev/rules.d/63-omarchy-mac-wake-for-network.rules"
: >"$call_log"
run_apply --all
[[ $(<"$call_log") == "udevadm control --reload" ]] || fail '/run mask did not suppress --all' "$(<"$call_log")"
pass '--all reloads udev and honors persistent (/etc) and runtime (/run) udev masks'

#!/bin/bash
ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
export ROOT
pass() { printf 'ok - %s\n' "$1"; }
fail() { printf 'not ok - %s %s\n' "$1" "${2:-}" >&2; exit 1; }
# The runtime's Apple predicate over the stubbed detector, which names a Mac
# aarch64-apple, or apple-silicon on a runtime from before the platform rename.
stub_apple_predicate() {
  cat >"$1/omarchy-hw-apple-silicon" <<'STUB'
#!/bin/bash
case $(omarchy-hw-platform) in
  aarch64-apple | apple-silicon) exit 0 ;;
  *) exit 1 ;;
esac
STUB
  chmod +x "$1/omarchy-hw-apple-silicon"
}

# Services with default dependencies require this target even during verification.
# Stage it explicitly so the test never depends on the host's boot units.
stub_systemd_boot_targets() {
  local units=$1/usr/lib/systemd/system
  mkdir -p "$units"
  printf '[Unit]\nDescription=Fixture system initialization\nDefaultDependencies=no\n' >"$units/sysinit.target"
}

# verify_staged_unit <stage> <user unit> <helper> <command>...: runs systemd-analyze
# on a staged session unit, as a system unit because --user refuses --root, with
# its /usr/bin commands stubbed. A container may not verify even the plain probe.
verify_staged_unit() {
  local stage=$1 unit=$2 helper=$3 root command output probe
  shift 3
  if ! command -v systemd-analyze >/dev/null 2>&1; then
    pass "$unit not verified: systemd-analyze is missing"
    return
  fi
  root=$stage-verify
  stub_systemd_boot_targets "$root"
  mkdir -p "$root/usr/bin" "$root${helper%/*}"
  cp "$stage/usr/lib/systemd/user/$unit" "$root/usr/lib/systemd/system/$unit"
  cp "$stage$helper" "$root$helper"
  printf '[Unit]\nDescription=Graphical Session\nDefaultDependencies=no\n' >"$root/usr/lib/systemd/system/graphical-session.target"
  printf '[Service]\nExecStart=/usr/bin/%s\n' "$1" >"$root/usr/lib/systemd/system/probe.service"
  for command in "$@"; do
    printf '#!/bin/bash\nexit 0\n' >"$root/usr/bin/$command"
    chmod +x "$root/usr/bin/$command"
  done
  if output=$(systemd-analyze --root="$root" verify --man=no "/usr/lib/systemd/system/$unit" 2>&1) && [[ -z $output ]]; then
    pass "systemd-analyze verified the staged $unit"
  elif probe=$(systemd-analyze --root="$root" verify --man=no /usr/lib/systemd/system/probe.service 2>&1) && [[ -z $probe ]]; then
    fail "systemd-analyze verifies the staged $unit" "$output"
  else
    pass "$unit not verified: systemd-analyze cannot verify units here"
  fi
}

# The USB-C port has a connector node. The power-only MagSafe port has none.
magsafe_node() {
  local chip=$1 where=$2 device_tree=$root/proc/device-tree bus mag usbc compat
  if [[ $chip == "t8142" ]]; then
    bus=$device_tree/soc/spmi@388908000 mag=usb-pd@8 usbc=usb-pd@c compat='apple,sn201202x'
  else
    bus=$device_tree/soc/i2c@235010000 mag=usb-pd@3a usbc=usb-pd@38 compat='apple,cd321x'
  fi
  rm -rf "$bus"
  mkdir -p "$bus/$mag" "$bus/$usbc/connector"
  printf '%s\0' "$compat" >"$bus/$mag/compatible"
  printf '%s\0' "$compat" >"$bus/$usbc/compatible"
  printf 'usb-c-connector\0' >"$bus/$usbc/connector/compatible"
  case $where in
    magsafe) : >"$bus/$mag/apple,charger-lost-in-deep-sleep" ;;
    usbc-only) : >"$bus/$usbc/apple,charger-lost-in-deep-sleep" ;;
    no-magsafe) rm -rf "$bus" ;;
    disabled-magsafe)
      : >"$bus/$mag/apple,charger-lost-in-deep-sleep"
      printf 'disabled\0' >"$bus/$mag/status"
      ;;
    none) ;;
    *) fail "unknown magsafe_node mode: $where" ;;
  esac
}

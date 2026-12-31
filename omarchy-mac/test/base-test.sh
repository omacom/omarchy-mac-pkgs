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

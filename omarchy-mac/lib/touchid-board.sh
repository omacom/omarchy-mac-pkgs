#!/bin/bash
# Board predicates shared by the Touch ID helpers.
: "${tree:=${OMARCHY_MAC_TOUCHID_TREE:-/proc/device-tree}}"
: "${modules_dir:=${OMARCHY_MAC_TOUCHID_MODULES_DIR:-/usr/lib/modules}}"

compatible() {
  [[ -r $tree/compatible ]] && tr '\0' '\n' <"$tree/compatible" | grep -Fx "$1" >/dev/null
}

sensor_compatible() {
  [[ -n $1 && -r $1/compatible ]] && tr '\0' '\n' <"$1/compatible" | grep -Fx "$2" >/dev/null
}

running_dtb_has() {
  local release dtb
  release=$(uname -r 2>/dev/null) || return 1
  [[ -n $release ]] || return 1
  dtb=$modules_dir/$release/dtbs/$1
  [[ -r $dtb ]] || return 1
  LC_ALL=C tr '\0' '\n' <"$dtb" | LC_ALL=C grep -aE "$2$" >/dev/null
}

touchid_sensor() {
  local node
  for node in "$tree"/soc/*/fingerprint@* "$tree"/*/fingerprint@*; do
    if [[ -r $node/compatible ]] && tr '\0' '\n' <"$node/compatible" | grep -Fx apple,mesa-fingerprint >/dev/null &&
      [[ ! -r $node/status || $(tr -d '\0' <"$node/status") == "okay" ]]; then
      printf '%s\n' "$node"
      return 0
    fi
  done
  return 1
}

# The 14-inch M4 MacBook Pro uses an R3 sensor; require apple,mesa-r3-fingerprint
# in both the booted device tree and the running kernel's t8132-j604.dtb.
r3_t8132_board() {
  local node=${1:-$(touchid_sensor)}
  compatible apple,t8132 && compatible apple,j604 &&
    sensor_compatible "$node" apple,mesa-r3-fingerprint &&
    running_dtb_has t8132-j604.dtb apple,mesa-r3-fingerprint
}

# The kernel limits first-setup writes by board. Match each to its own chip.
guarded_m1() {
  { compatible apple,t8103 && compatible apple,j313; } ||
    { compatible apple,t6000 && { compatible apple,j314s || compatible apple,j316s; }; } ||
    { compatible apple,t6001 && { compatible apple,j314c || compatible apple,j316c; }; }
}

m1_family() {
  compatible apple,t8103 || compatible apple,t6000 || compatible apple,t6001
}

# The 14- and 16-inch M4 Pro, the 16-inch M4 Max and the 13-inch M4 MacBook Air (J713): on each,
# Touch ID has enrolled, matched, and matched again after a restart. Their sensor loads a
# calibration and a root key that are both rebuilt from sealed factory records.
sealed_board() {
  { compatible apple,t6040 && { compatible apple,j616s || compatible apple,j614s; }; } ||
    { compatible apple,t6041 && compatible apple,j616c; } ||
    { compatible apple,t8132 && compatible apple,j713; }
}

other_touchid_board() {
  compatible apple,t8112 || compatible apple,t6020 || compatible apple,t6021 || compatible apple,t8140 ||
    { compatible apple,t8122 && { compatible apple,j613 || compatible apple,j615; }; } ||
    r3_t8132_board || sealed_board
}

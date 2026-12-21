#!/bin/bash
# Board predicates shared by the Touch ID helpers.
tree=${OMARCHY_MAC_TOUCHID_TREE:-/proc/device-tree}

compatible() {
  [[ -r $tree/compatible ]] && tr '\0' '\n' <"$tree/compatible" | grep -Fxq "$1"
}

touchid_sensor() {
  local node
  for node in "$tree"/soc/*/fingerprint@* "$tree"/*/fingerprint@*; do
    if [[ -r $node/compatible ]] && tr '\0' '\n' <"$node/compatible" | grep -Fxq apple,mesa-fingerprint &&
      [[ ! -r $node/status || $(tr -d '\0' <"$node/status") == "okay" ]]; then
      printf '%s\n' "$node"
      return 0
    fi
  done
  return 1
}

guarded_m1() {
  { compatible apple,t8103 && { compatible apple,j313 || compatible apple,j293; }; } || guarded_m1_max
}

# The 14-inch and 16-inch M1 Max share the T6000 sensor profile.
guarded_m1_max() {
  compatible apple,t6001 && { compatible apple,j314c || compatible apple,j316c; }
}

m1_family() {
  compatible apple,t8103 || compatible apple,t6000 || compatible apple,t6001
}

# The 16-inch M4 Pro and M4 Max and the 13-inch M4 MacBook Air (J713): on each,
# Touch ID has enrolled, matched, and matched again after a restart. Their sensor
# loads a calibration and a root key that are both rebuilt from sealed factory records.
sealed_board() {
  { compatible apple,t6040 && compatible apple,j616s; } ||
    { compatible apple,t6041 && compatible apple,j616c; } ||
    { compatible apple,t8132 && compatible apple,j713; }
}

other_touchid_board() {
  compatible apple,t8112 || compatible apple,t6020 || compatible apple,t6021 || compatible apple,t8140 ||
    { compatible apple,t8122 && { compatible apple,j613 || compatible apple,j615; }; } || sealed_board
}

#!/bin/bash
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/runtime-test.sh"

# Integration contract between omarchy-mac's CPU frequency floor unit/setup and
# the pinned Omarchy runtime's omarchy-powerprofiles-floor command.

runtime=${OMARCHY_TEST_RUNTIME:-$ROOT}
floor_cmd="$runtime/bin/omarchy-powerprofiles-floor"
[[ -x $floor_cmd ]] || fail "pinned runtime ships executable bin/omarchy-powerprofiles-floor"

tmpdir=$(mktemp -d)
trap 'rm -rf "$tmpdir"' EXIT

mkdir -p "$tmpdir/bin"
printf '#!/bin/bash\necho aarch64-apple\n' >"$tmpdir/bin/omarchy-hw-platform"
printf '#!/bin/bash\nexit 0\n' >"$tmpdir/bin/omarchy-hw-apple-silicon"
printf '#!/bin/bash\necho 14e4:4433\n' >"$tmpdir/bin/lspci"
chmod +x "$tmpdir/bin/"*

stage_with_floor() {
  local dest=$1 src=$2
  "$MAC/install" "$dest" >/dev/null
  mkdir -p "$dest/usr/lib/systemd/system-preset"
  echo 'disable *' >"$dest/usr/lib/systemd/system-preset/99-default.preset"
  install -Dm755 "$src" "$dest/usr/bin/omarchy-powerprofiles-floor"
}

unit=omarchy-mac-powerprofiles-floor.service

# 1. Verify the pinned runtime's real command against omarchy-mac-setup-system and ExecCondition=.
live="$tmpdir/live"
stage_with_floor "$live" "$floor_cmd"
wants="$live/etc/systemd/system/graphical.target.wants/$unit"
marker="$live/var/lib/omarchy-mac/powerprofiles-floor-configured"

if "$floor_cmd" supports smallest-core >/dev/null 2>&1; then
  # Runtime includes omacom/omarchy#19590: setup must enable the unit, and the real
  # command must honour OMARCHY_POWERPROFILES_FLOOR_BALANCED=smallest-core and release.
  PATH="$tmpdir/bin:$PATH" "$live/usr/bin/omarchy-mac-setup-system" "$live" >/dev/null 2>&1
  [[ $(readlink "$wants") == "/usr/lib/systemd/system/$unit" && -f $marker ]] ||
    fail "setup enables the floor unit against a runtime supporting smallest-core"

  mkdir -p "$tmpdir/fake-bin" "$tmpdir/cpu/cpu0" "$tmpdir/cpu/cpu4"
  echo 531 >"$tmpdir/cpu/cpu0/cpu_capacity"
  echo 1024 >"$tmpdir/cpu/cpu4/cpu_capacity"
  cat >"$tmpdir/fake-bin/powerprofilesctl" <<'SH'
#!/bin/bash
echo balanced
SH
  cat >"$tmpdir/fake-bin/loginctl" <<'SH'
#!/bin/bash
echo "1000 tester"
SH
  cat >"$tmpdir/fake-bin/pgrep" <<'SH'
#!/bin/bash
echo 4242
SH
  cat >"$tmpdir/fake-bin/uclampset" <<SH
#!/bin/bash
echo "\$*" >>"$tmpdir/uclamp.log"
SH
  chmod +x "$tmpdir/fake-bin/"*

  : >"$tmpdir/uclamp.log"
  PATH="$tmpdir/fake-bin:$PATH" OMARCHY_CPU_SYSFS_DIR="$tmpdir/cpu" \
    OMARCHY_POWERPROFILES_FLOOR_BALANCED=smallest-core "$floor_cmd" apply
  [[ $(<"$tmpdir/uclamp.log") == "-m 531 -a -p 4242" ]] ||
    fail "real omarchy-powerprofiles-floor honours smallest-core balanced floor" "$(cat "$tmpdir/uclamp.log")"

  : >"$tmpdir/uclamp.log"
  PATH="$tmpdir/fake-bin:$PATH" "$floor_cmd" release
  [[ $(<"$tmpdir/uclamp.log") == "-m 0 -a -p 4242" ]] ||
    fail "real omarchy-powerprofiles-floor release clears the clamp" "$(cat "$tmpdir/uclamp.log")"
  pass "setup and real omarchy-powerprofiles-floor enforce smallest-core balanced floor and release"

  # Also check that downgrading an already-enabled root (marker present) skips via the unit's ExecCondition=.
  cat >"$tmpdir/old-floor" <<'SH'
#!/bin/bash
echo "Usage: omarchy-powerprofiles-floor [monitor|apply|release]" >&2
exit 1
SH
  cond_line=$(sed -n 's/^ExecCondition=\(\/usr\/bin\/omarchy-powerprofiles-floor .*\)/\1/p' "$live/usr/lib/systemd/system/$unit")
  [[ -n $cond_line ]] || fail "floor unit declares omarchy-powerprofiles-floor ExecCondition="
  install -Dm755 "$tmpdir/old-floor" "$live/usr/bin/omarchy-powerprofiles-floor"
  rc=0
  /usr/bin/sh -c "${cond_line/\/usr\/bin\/omarchy-powerprofiles-floor/$live/usr/bin/omarchy-powerprofiles-floor}" >/dev/null 2>&1 || rc=$?
  (( rc >= 1 && rc <= 254 )) || fail "downgraded runtime fails unit ExecCondition= cleanly on enabled root" "rc=$rc"

  # And a fresh older-runtime root still defers cleanly during setup.
  older="$tmpdir/older"
  stage_with_floor "$older" "$tmpdir/old-floor"
  old_out=$(PATH="$tmpdir/bin:$PATH" "$older/usr/bin/omarchy-mac-setup-system" "$older" 2>&1)
  [[ ! -e $older/etc/systemd/system/graphical.target.wants/$unit && ! -e $older/var/lib/omarchy-mac/powerprofiles-floor-configured ]] ||
    fail "setup defers against an older runtime without smallest-core support" "$old_out"
  pass "setup defers and enabled-root ExecCondition= skips against an older runtime without smallest-core support"
else
  # Pinned runtime predates omacom/omarchy#19590: setup must defer and ExecCondition= must skip.
  rc=0
  "$floor_cmd" supports smallest-core >/dev/null 2>&1 || rc=$?
  (( rc >= 1 && rc <= 254 )) || fail "older runtime exits 1..254 on supports smallest-core" "rc=$rc"
  out=$(PATH="$tmpdir/bin:$PATH" "$live/usr/bin/omarchy-mac-setup-system" "$live" 2>&1)
  [[ ! -e $wants && ! -e $marker ]] || fail "setup defers on the pinned pre-#19590 runtime" "$out"
  [[ $out == *"cannot follow the efficiency cores"* ]] || fail "setup explains why it deferred on the pre-#19590 runtime" "$out"

  # Also verify the pinned runtime still exposes release (called by ExecStopPost= after a start).
  mkdir -p "$tmpdir/fake-bin"
  printf '#!/bin/bash\necho "1000 tester"\n' >"$tmpdir/fake-bin/loginctl"
  printf '#!/bin/bash\necho 4242\n' >"$tmpdir/fake-bin/pgrep"
  printf '#!/bin/bash\necho "$*" >>"%s"\n' "$tmpdir/uclamp.log" >"$tmpdir/fake-bin/uclampset"
  chmod +x "$tmpdir/fake-bin/"*
  : >"$tmpdir/uclamp.log"
  PATH="$tmpdir/fake-bin:$PATH" "$floor_cmd" release
  [[ $(<"$tmpdir/uclamp.log") == "-m 0 -a -p 4242" ]] ||
    fail "pinned runtime omarchy-powerprofiles-floor release clears the clamp" "$(cat "$tmpdir/uclamp.log")"
  pass "setup defers and ExecCondition= skips against the pinned pre-#19590 runtime"
fi

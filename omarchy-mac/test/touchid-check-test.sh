#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"
unset PLATFORM
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

"$ROOT/install" "$work/stage"
tool=$work/stage/usr/bin/omarchy-mac-touchid-check
[[ -x $tool ]] || fail 'the package installs the Touch ID check'

export OMARCHY_MAC_TOUCHID_TREE=$work/tree
export OMARCHY_MAC_TOUCHID_DRIVER=$work/apple_sep
export OMARCHY_MAC_TOUCHID_STATUS=$work/run/touchid
tree=$OMARCHY_MAC_TOUCHID_TREE
status=$OMARCHY_MAC_TOUCHID_STATUS
diag=$OMARCHY_MAC_TOUCHID_DRIVER/396400000.sep/diag
mkdir -p "$work/bin" "$tree/chosen" "$work/run"
printf 'apple,j314s\0apple,t6000\0apple,arm-platform\0' >"$tree/compatible"
printf '13.5\0' >"$tree/chosen/asahi,os-fw-version"
printf '27.2\0' >"$tree/chosen/asahi,system-fw-version"
stub_apple_predicate "$work/bin"
printf '#!/bin/bash\necho "${PLATFORM:-aarch64-apple}"\n' >"$work/bin/omarchy-hw-platform"
printf '#!/bin/bash\necho 7.3.0-24-1-ARCH\n' >"$work/bin/uname"
cat >"$work/bin/pacman" <<'STUB'
#!/bin/bash
[[ $1 == "-Q" ]] || exit 2
echo 'omarchy-mac 0.2.14-8'
echo 'linux-aurora 7.3.0.aurora24-1'
echo 'unrelated private'
exit 1  # Optional packages are absent.
STUB
cat >"$work/bin/modinfo" <<'STUB'
#!/bin/bash
case $* in
  "-F xart_guard_pins_abi apple_sep") echo 1 ;;
  "-F parm apple_sep")
    echo 'xart_guard:private'
    echo 'xart_guard_pins:private'
    echo 'keystore_only_extra:private' ;;
  *) exit 1 ;;
esac
STUB
for command in sudo modprobe systemctl fprintd-enroll fprintd-verify omarchy-lifecycle-dispatch; do
  printf '#!/bin/bash\necho "$0" >>"%s/unexpected"\nexit 1\n' "$work" >"$work/bin/$command"
done
chmod +x "$work/bin/"*
check() { PATH="$work/bin" "$tool" "$@"; }

# Reproduce a recorded M1 Pro refusal even when the module file has the marker.
# The diagnostic must never decide eligibility or activate the sensor itself.
echo unsupported:m1-family >"$status"
report=$(check)
[[ $report == *"unsupported:m1-family"* && $report == *"guarded"* && $report != *"private"* ]] ||
  fail 'the report explains why setup is unavailable without showing raw module data' "$report"
check --json >"$work/report"
python3 - "$work/report" <<'PY'
import json, sys
report = json.load(open(sys.argv[1]))
assert report["status"] == "unsupported:m1-family"
assert (report["board"], report["soc"]) == ("apple,j314s", "apple,t6000")
assert (report["os_firmware"], report["system_firmware"]) == ("13.5", "27.2")
assert report["kernel"] == "7.3.0-24-1-ARCH"
assert report["packages"]["omarchy-mac"] == "0.2.14-8"
assert report["packages"]["fprintd"] is None
assert report["module"]["xart_guard_pins_abi"] == "1"
assert report["module"]["xart_guard"] and report["module"]["xart_guard_pins"]
assert report["module"]["keystore_only"] is False
assert report["driver"] is None
assert "private" not in json.dumps(report)
PY
pass 'an M1 Pro with the module marker still reports the package decision and the missing live driver'

echo unsupported:kernel >"$status"
check --json >"$work/report"
python3 - "$work/report" <<'PY'
import json, sys
report = json.load(open(sys.argv[1]))
assert report["status"] == "unsupported:kernel"
assert "kernel" in report["explanation"] and "guarded" in report["explanation"]
assert report["module"]["xart_guard_pins_abi"] == "1"
PY
pass 'a kernel refusal stands even when the module file declares guard support'

python3 - "$tool" "$status" "$work/bin" <<'PY'
import json, os, subprocess, sys
from pathlib import Path

tool, status, stubs = sys.argv[1:]
for raw, expected, explanation in (
    (b"available\n", "available", "recorded Touch ID setup as available this boot"),
    (b"failed\n", "failed", "activation failed this boot"),
    (b"not-ready\n", "not-ready", "could not confirm that the reader was ready"),
    (b"unproven\n", "unproven", "could not confirm the stored fingerprints were restored"),
    (b"unsupported:restart\n", "unsupported:restart", "a restart was needed"),
    (b"unsupported:recovery\n", "unsupported:recovery", "could not confirm that it was safe to retry"),
    (b"unsupported:kernel-private\n", None, "No recognised Touch ID status"),
    (b"unsupported:restart-private\n", None, "No recognised Touch ID status"),
    (b"unsupported:recovery\nprivate\n", None, "No recognised Touch ID status"),
    (b"ready\nprivate\n", None, "No recognised Touch ID status"),
    (b"available\x00private\n", None, "No recognised Touch ID status"),
):
    Path(status).write_bytes(raw)
    output = subprocess.check_output([tool, "--json"], env={**os.environ, "PATH": stubs})
    report = json.loads(output)
    assert report["status"] == expected and explanation in report["explanation"], raw
    assert b"private" not in output
PY
pass 'the report explains recorded setup and activation results and omits unknown or malformed values'

cat >"$work/bin/modinfo" <<'STUB'
#!/bin/bash
if [[ $* == "-F parm apple_sep" ]]; then
  echo 'xart_guard:private'
  echo 'xart_guard_pins_extra:private'
fi
STUB
check --json >"$work/report"
python3 - "$work/report" <<'PY'
import json, sys
report = json.load(open(sys.argv[1]))
assert report["module"]["xart_guard_pins_abi"] == "absent"
assert report["module"]["xart_guard_pins"] is False
assert report["module"]["xart_guard"] is True
PY
pass 'a module without guard pins is distinct from unreadable module metadata'

mkdir -p "$diag"
echo ready >"$status"
echo ready >"$diag/touchid"
echo attached >"$diag/sensor_attach"
echo restored >"$diag/restore"
echo blocked >"$diag/matching"
echo 1 >"$diag/xart_guard_refusals"
echo private >"$diag/policy"
echo private >"$diag/os_identity"
echo private >"$diag/xart_guard_list"
printf 'apple,j316c\0apple,t6001\0private\0' >"$tree/compatible"
mv "$work/bin/modinfo" "$work/modinfo"
before=$(find "$work" -printf '%p %T@ %s\n' | sort)
report=$(check --json)
[[ $(find "$work" -printf '%p %T@ %s\n' | sort) == "$before" ]] || fail 'the check changed the fixture'
python3 - "$report" <<'PY'
import json, sys
report = json.loads(sys.argv[1])
assert report["board"] == "apple,j316c" and report["status"] == "ready"
assert report["module"]["xart_guard_pins"] is None
assert report["driver"]["matching"] == "blocked"
assert "cannot save" in report["explanation"]
assert report["driver"]["xart_guard_refusals"] == "1"
assert report["driver"]["xart_guard_list"] is None
assert "private" not in sys.argv[1]
PY
pass 'a missing module file does not hide a blocked live driver or change the recorded status'

echo blocked >"$status"
check | grep -F 'a match cannot save its state' >/dev/null || fail 'live matching explains the block'
echo 1 >"$diag/xart_guard"
echo 0 >"$diag/xart_guard_pins"
for matching in unverified unknown; do
  echo "$matching" >"$diag/matching"
  report=$(check)
  [[ $report == *"Omarchy blocked Touch ID this boot."* && $report != *"a match"* ]] ||
    fail 'a block before matching must not be described as a failed match' "$report"
done
pass 'a block only names a matching failure when the live driver confirms it'

mkdir -p "$OMARCHY_MAC_TOUCHID_DRIVER/other.sep/diag"
echo ready >"$status"
report=$(check --json)
python3 - "$report" <<'PY'
import json, sys
report = json.loads(sys.argv[1])
assert report["status"] == "ready" and report["driver"] is None
assert "private" not in sys.argv[1]
PY
pass 'ambiguous driver attributes are never published'

rm "$status"
check --json | python3 -c 'import json, sys; assert json.load(sys.stdin)["status"] is None'
PLATFORM=x86 check >"$work/output" 2>&1 && fail 'the diagnostic ran on another platform'
! grep -q 'j316c' "$work/output" || fail 'a non-Mac exposed device details'
check --help >/dev/null || fail 'help works without a status'
check --enable >/dev/null 2>&1 && fail 'the diagnostic accepted an unknown option'
[[ ! -e $work/unexpected ]] || fail 'a diagnostic attempted to activate or configure the reader' "$(<"$work/unexpected")"
pass 'missing status remains unknown and the command accepts no setup action'

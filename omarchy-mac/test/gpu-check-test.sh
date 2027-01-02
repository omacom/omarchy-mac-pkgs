#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

"$ROOT/install" "$work/stage"
tool="$work/stage/usr/bin/omarchy-mac-gpu-check"
unit="$work/stage/usr/lib/systemd/user/omarchy-mac-gpu-check.service"
wants="$work/stage/usr/lib/systemd/user/graphical-session.target.wants/omarchy-mac-gpu-check.service"

[[ -x $tool ]] || fail 'omarchy-mac-gpu-check is installed executable'
grep -qx 'ExecCondition=/usr/bin/omarchy-hw-apple-silicon' "$unit" || fail 'user unit gates on omarchy-hw-apple-silicon'
grep -qx 'ExecStart=/usr/bin/omarchy-mac-gpu-check --notify' "$unit" || fail 'user unit runs --notify'
grep -qx 'After=graphical-session.target' "$unit" || fail 'user unit orders after graphical-session.target'
grep -qx 'PartOf=graphical-session.target' "$unit" || fail 'user unit is part of graphical-session.target'
[[ -L $wants && $(readlink "$wants") == "../omarchy-mac-gpu-check.service" ]] || fail 'vendor wants link enables the user unit'

if command -v systemd-analyze >/dev/null 2>&1; then
  # Verify systemd parses the staged user unit at its real vendor path.
  systemd-analyze --root="$work/stage" cat-config systemd/user/omarchy-mac-gpu-check.service 2>/dev/null |
    grep -qx 'ExecStart=/usr/bin/omarchy-mac-gpu-check --notify' ||
    fail 'systemd cat-config reads staged omarchy-mac-gpu-check.service'

  # systemd-analyze forbids --user with a non-root --root, so verify the staged
  # unit and wants graph under --root in a self-contained staging tree. Match
  # battery-test.sh: any verify warning fails unless a trivial probe unit also
  # fails (as in emulated containers where RESOLVE_IN_ROOT returns EINVAL).
  verify_root="$work/verify-root"
  stub_systemd_boot_targets "$verify_root"
  mkdir -p "$verify_root/usr/lib/systemd/system/graphical-session.target.wants" "$verify_root/usr/bin"
  cp "$unit" "$verify_root/usr/lib/systemd/system/omarchy-mac-gpu-check.service"
  ln -sfn ../omarchy-mac-gpu-check.service \
    "$verify_root/usr/lib/systemd/system/graphical-session.target.wants/omarchy-mac-gpu-check.service"
  printf '[Unit]\nDescription=Graphical Session\nDefaultDependencies=no\n' >"$verify_root/usr/lib/systemd/system/graphical-session.target"
  printf '[Service]\nExecStart=/usr/bin/omarchy-hw-apple-silicon\n' >"$verify_root/usr/lib/systemd/system/probe.service"
  cp "$tool" "$verify_root/usr/bin/omarchy-mac-gpu-check"
  printf '#!/bin/bash\nexit 0\n' >"$verify_root/usr/bin/omarchy-hw-apple-silicon"
  chmod +x "$verify_root/usr/bin/omarchy-hw-apple-silicon" "$verify_root/usr/bin/omarchy-mac-gpu-check"
  if verify_out=$(systemd-analyze --root="$verify_root" verify --man=no /usr/lib/systemd/system/omarchy-mac-gpu-check.service 2>&1) && [[ -z $verify_out ]]; then
    pass 'staging installs the diagnostic CLI and systemd-analyze verified the staged unit'
  elif probe_out=$(systemd-analyze --root="$verify_root" verify --man=no /usr/lib/systemd/system/probe.service 2>&1) && [[ -z $probe_out ]]; then
    fail 'systemd-analyze verifies staged omarchy-mac-gpu-check.service' "$verify_out"
  else
    pass 'staging installs the diagnostic CLI and systemd cat-config reads the unit (systemd-analyze verify unsupported in this container)'
  fi
else
  pass 'staging installs the diagnostic CLI and graphical-session user unit (systemd-analyze unavailable here)'
fi

mkdir -p "$work/bin" "$work/empty-bin"
cat >"$work/bin/omarchy-hw-apple-silicon" <<'STUB'
#!/bin/bash
[[ ${APPLE:-1} == "1" ]]
STUB
cat >"$work/bin/omarchy-hw-software-rendering" <<'STUB'
#!/bin/bash
printf 'sig=%s\n' "${HYPRLAND_INSTANCE_SIGNATURE:-}" >>"$PROBE_LOG"
if [[ -n ${PROBE_SEQ_FILE:-} && -s $PROBE_SEQ_FILE ]]; then
  line=$(head -n1 "$PROBE_SEQ_FILE")
  tail -n +2 "$PROBE_SEQ_FILE" >"$PROBE_SEQ_FILE.next"
  mv "$PROBE_SEQ_FILE.next" "$PROBE_SEQ_FILE"
  rc=${line%%:*}
  rend=${line#*:}
  if [[ -n $rend ]]; then
    printf '%s\n' "$rend"
  fi
  exit "$rc"
fi
if [[ -n ${PROBE_RENDERER:-} ]]; then
  printf '%s\n' "$PROBE_RENDERER"
fi
exit "${PROBE_RC:-2}"
STUB
cat >"$work/bin/systemctl" <<'STUB'
#!/bin/bash
if [[ ${1:-} == "--user" && ${2:-} == "show-environment" ]]; then
  if [[ -n ${SYSCTL_SEQ_FILE:-} && -s $SYSCTL_SEQ_FILE ]]; then
    line=$(head -n1 "$SYSCTL_SEQ_FILE")
    tail -n +2 "$SYSCTL_SEQ_FILE" >"$SYSCTL_SEQ_FILE.next"
    mv "$SYSCTL_SEQ_FILE.next" "$SYSCTL_SEQ_FILE"
    if [[ -n $line ]]; then
      printf '%s\n' "$line"
    fi
    exit 0
  fi
  if [[ -n ${SYSCTL_HYPR_SIG:-} ]]; then
    printf 'HYPRLAND_INSTANCE_SIGNATURE=%s\n' "$SYSCTL_HYPR_SIG"
  fi
  exit 0
fi
exit 1
STUB
cat >"$work/bin/journalctl" <<'STUB'
#!/bin/bash
if (( ${JOURNAL_RC:-0} != 0 )); then
  exit "$JOURNAL_RC"
fi
if [[ -n ${JOURNAL_FILE:-} && -f $JOURNAL_FILE ]]; then
  cat "$JOURNAL_FILE"
fi
STUB
cat >"$work/bin/dmesg" <<'STUB'
#!/bin/bash
exit "${DMESG_RC:-1}"
STUB
cat >"$work/bin/omarchy-notification-wait" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >>"$WAIT_LOG"
exit "${WAIT_RC:-0}"
STUB
cat >"$work/bin/omarchy-notification-send" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >>"$NOTIFY_LOG"
exit "${NOTIFY_RC:-0}"
STUB
chmod +x "$work/bin/"*

python3 - "$tool" "$work" <<'PY'
import json
import os
from pathlib import Path
import shutil
import struct
import subprocess
import sys

tool = sys.argv[1]
work = Path(sys.argv[2])
stub_bin = str(work / "bin")
empty_bin = str(work / "empty-bin")
base_path = f"{stub_bin}:{os.environ.get('PATH', '/usr/bin:/bin')}"

SCRUB_VARS = (
    "APPLE",
    "PROBE_RC",
    "PROBE_RENDERER",
    "PROBE_SEQ_FILE",
    "SYSCTL_SEQ_FILE",
    "SYSCTL_HYPR_SIG",
    "JOURNAL_RC",
    "JOURNAL_FILE",
    "DMESG_RC",
    "WAIT_RC",
    "NOTIFY_RC",
    "HYPRLAND_INSTANCE_SIGNATURE",
    "XDG_RUNTIME_DIR",
    "LIBGL_ALWAYS_SOFTWARE",
    "GALLIUM_DRIVER",
    "MESA_LOADER_DRIVER_OVERRIDE",
    "AQ_DRM_DEVICES",
)


def check(cond, detail=""):
    if not cond:
        raise AssertionError(f"check failed: {detail}")


def make_fixture(name, *, model="Apple MacBook Pro (14-inch, M3 Max, Nov 2023)",
                 compatible=("apple,j514c", "apple,t6031", "apple,arm-platform"),
                 kernel="7.3.0-7-1-ARCH", cmdline="quiet splash",
                 os_fw="14.7.1", sys_fw="10151.140.19", m1n1="v1.0.0b18",
                 gpu_alias="/soc/gpu@40a400000", gpu_status="okay",
                 cards=(("card0", "apple-drm", True),),
                 renders=(("renderD128", "aurora-g15", True),),
                 m1n1_conf=None, chosen_props=None, modules=(), builtin_modules=(),
                 boot_id="11111111-2222-3333-4444-555555555555"):
    root = work / "fixtures" / name
    if root.exists():
        shutil.rmtree(root)
    dt = root / "proc/device-tree"
    (dt / "chosen").mkdir(parents=True)
    (dt / "aliases").mkdir(parents=True)
    (root / "proc/sys/kernel/random").mkdir(parents=True)
    (root / "sys/class/drm").mkdir(parents=True)
    (root / "sys/module").mkdir(parents=True)
    (root / "dev/dri").mkdir(parents=True)
    (root / "etc").mkdir(parents=True)

    (dt / "model").write_bytes(model.encode() + b"\x00")
    (dt / "compatible").write_bytes(b"\x00".join(c.encode() for c in compatible) + b"\x00")
    (root / "proc/sys/kernel/osrelease").write_text(kernel + "\n")
    if boot_id is not None:
        (root / "proc/sys/kernel/random/boot_id").write_text(boot_id + "\n")
    (root / "proc/cmdline").write_text(cmdline + "\n")
    if os_fw:
        (dt / "chosen/asahi,os-fw-version").write_bytes(os_fw.encode() + b"\x00")
    if sys_fw:
        (dt / "chosen/asahi,system-fw-version").write_bytes(sys_fw.encode() + b"\x00")
    if m1n1:
        (dt / "chosen/asahi,m1n1-stage2-version").write_bytes(m1n1.encode() + b"\x00")
    if chosen_props:
        for prop_name, raw_bytes in chosen_props.items():
            (dt / "chosen" / prop_name).write_bytes(raw_bytes)

    if gpu_alias is not None:
        (dt / "aliases/gpu").write_bytes(gpu_alias.encode() + b"\x00")
    if gpu_status is not None:
        gpu_dir = dt / "soc/gpu@40a400000"
        gpu_dir.mkdir(parents=True, exist_ok=True)
        if gpu_status != "OMIT_FILE":
            (gpu_dir / "status").write_bytes(gpu_status.encode() + b"\x00")

    for node, driver, dev_exists in (*cards, *renders):
        dev_dir = root / "sys/class/drm" / node / "device"
        dev_dir.mkdir(parents=True, exist_ok=True)
        if driver:
            drv_dir = root / "sys/bus/platform/drivers" / driver
            drv_dir.mkdir(parents=True, exist_ok=True)
            os.symlink(drv_dir, dev_dir / "driver")
        if dev_exists:
            (root / "dev/dri" / node).touch()

    for mod in modules:
        (root / "sys/module" / mod).mkdir(parents=True, exist_ok=True)

    if builtin_modules:
        mod_dir = root / "usr/lib/modules" / kernel
        mod_dir.mkdir(parents=True, exist_ok=True)
        (mod_dir / "modules.builtin").write_text("\n".join(builtin_modules) + "\n")

    if m1n1_conf is not None:
        (root / "etc/m1n1.conf").write_text(m1n1_conf)

    return root


def run_tool(args, extra_env=None, *, path_override=None, invoke_via_python=False):
    env = dict(os.environ)
    for var in SCRUB_VARS:
        env.pop(var, None)
    env["PATH"] = path_override if path_override is not None else base_path
    env["WAIT_LOG"] = str(work / "wait.log")
    env["NOTIFY_LOG"] = str(work / "notify.log")
    env["PROBE_LOG"] = str(work / "probe.log")
    if extra_env:
        env.update(extra_env)
    cmd = [sys.executable, tool, *args] if invoke_via_python else [tool, *args]
    return subprocess.run(cmd, capture_output=True, text=True, env=env)


def reset_logs():
    for name in ("wait.log", "notify.log", "probe.log"):
        p = work / name
        if p.exists():
            p.unlink()


empty_dmesg = work / "empty.log"
empty_dmesg.write_text("")
healthy = make_fixture("healthy", cmdline="nomodeset")

# 1. Non-Apple platform gate.
reset_logs()
res = run_tool(["--json", "--root", str(healthy), "--dmesg", str(empty_dmesg)], {"APPLE": "0"})
check(res.returncode == 0 and json.loads(res.stdout)["status"] == "not_apple_silicon", res)
res = run_tool(["--notify", "--no-wait", "--root", str(healthy), "--dmesg", str(empty_dmesg)], {"APPLE": "0"})
check(res.returncode == 0 and not (work / "notify.log").exists(), res)

# Isolated missing-detector test: empty PATH, staged root and dmesg, never hits host /usr/bin.
res = run_tool(["--json", "--root", str(healthy), "--dmesg", str(empty_dmesg)],
               path_override=empty_bin, invoke_via_python=True)
check(res.returncode == 2, res)
res = run_tool(["--notify", "--no-wait", "--root", str(healthy), "--dmesg", str(empty_dmesg)],
               path_override=empty_bin, invoke_via_python=True)
check(res.returncode == 0, res)

# 2. Healthy hardware GPU (inverse test): exit 0, zero notifications.
reset_logs()
res = run_tool(["--json", "--root", str(healthy), "--dmesg", str(empty_dmesg), "--renderer", "Apple M3 Max (G15C B2)"])
check(res.returncode == 0, res)
data = json.loads(res.stdout)
check(data["status"] == "ok" and data["cause"] == "hardware_gpu", data)
res = run_tool(["--notify", "--no-wait", "--root", str(healthy), "--dmesg", str(empty_dmesg),
                "--renderer", "Apple M3 Max (G15C B2)", "--state-dir", str(work / "state-ok")])
check(res.returncode == 0 and not (work / "notify.log").exists(), res)

# Unprobed renderer with Apple render node (including aurora-g18/asahi-g18) -> OK; non-Apple render node alone -> exit 1 fallback!
res = run_tool(["--json", "--root", str(healthy), "--dmesg", str(empty_dmesg)], {"PROBE_RC": "2"})
data = json.loads(res.stdout)
check(res.returncode == 0 and data["cause"] == "hardware_gpu_present", data)

for drv in ("aurora-g18", "asahi-g18"):
    g18_render = make_fixture(f"render-{drv}", renders=(("renderD128", drv, True),))
    res = run_tool(["--json", "--root", str(g18_render), "--dmesg", str(empty_dmesg)], {"PROBE_RC": "2"})
    data = json.loads(res.stdout)
    check(res.returncode == 0 and data["cause"] == "hardware_gpu_present", data)

non_apple_render = make_fixture("non-apple-render", renders=(("renderD128", "vgem", True),))
res = run_tool(["--json", "--root", str(non_apple_render), "--dmesg", str(empty_dmesg)], {"PROBE_RC": "2"})
data = json.loads(res.stdout)
check(res.returncode == 1 and data["status"] == "fallback" and data["cause"] == "driver_failed", data)

# Unprobed renderer with no render node -> human output says NO APPLE GPU ACTIVE, not SOFTWARE RENDERING.
no_render = make_fixture("no-render", renders=())
res = run_tool(["--root", str(no_render), "--dmesg", str(empty_dmesg)], {"PROBE_RC": "2"})
check(res.returncode == 1 and "NO APPLE GPU ACTIVE" in res.stdout and "SOFTWARE RENDERING" not in res.stdout, res.stdout)

# A missing M1 Pro render node can mean the GPU is still waiting to probe.
waiting = make_fixture("gpu-pending", model="Apple MacBook Pro (M1 Pro)",
                       compatible=("apple,j316s", "apple,t6000", "apple,arm-platform"),
                       gpu_alias="/soc/gpu@406400000", renders=())
soc = waiting / "proc/device-tree/soc"
(soc / "gpu@40a400000").rename(soc / "gpu@406400000")
devices = waiting / "sys/bus/platform/devices"
devices.mkdir(parents=True)
gpu = waiting / "sys/devices/platform/soc/406400000.gpu"
gpu.mkdir(parents=True)
(devices / gpu.name).symlink_to(gpu)
(gpu / "of_node").symlink_to(soc / "gpu@406400000")
pending = gpu / "waiting_for_supplier"
pending.write_text("1\n")
args = ["--json", "--root", str(waiting), "--dmesg", str(empty_dmesg), "--renderer", "llvmpipe"]
res = run_tool(args)
data = json.loads(res.stdout)
check(res.returncode == 1 and data["cause"] == "gpu_waiting_for_supplier", data)
check("cause: gpu_waiting_for_supplier" in data["report_snippet"], data)
check(data["notify_body"] == "Run omarchy-mac-gpu-check before rebooting.", data)

res = run_tool(["--json", "--root", str(waiting), "--renderer", "llvmpipe"], {"JOURNAL_RC": "1", "DMESG_RC": "1"})
data = json.loads(res.stdout)
check(not data["kernel_log_available"] and data["cause"] == "gpu_waiting_for_supplier", data)
check(any("sudo journalctl -b -k" in step for step in data["steps"]), data)

(waiting / "proc/cmdline").write_text("nomodeset\n")
check(json.loads(run_tool(args).stdout)["cause"] == "cmdline_disabled")
(waiting / "proc/cmdline").write_text("quiet splash\n")

# A wait on a different device must not mask a genuine GPU failure.
other = devices / "other"
other.mkdir()
(other / "of_node").symlink_to(soc)
(other / "waiting_for_supplier").write_text("1\n")
pending.write_text("0\n")
check(json.loads(run_tool(args).stdout)["cause"] == "driver_failed")
pending.unlink()
check(json.loads(run_tool(args).stdout)["cause"] == "driver_failed")

# Informational capacity refusals and module taint lines are not GPU errors; a real error still surfaces beside them.
cap_refusal_log = work / "capacity-refusal.log"
informational_lines = (
    "aurora: G17 capacity refusal LowerVa count=1 at g17/object.rs:570\n"
    "aurora: module verification failed: signature and/or required key missing - tainting kernel\n"
)
probe_error = "aurora 28a600000.gpu: probe with driver aurora failed with error -22"
for log_text, expected in (
    (informational_lines, None),
    (informational_lines + probe_error + "\n", probe_error),
    (probe_error + "\n" + informational_lines, probe_error),
):
    cap_refusal_log.write_text(log_text)
    res = run_tool(["--json", "--root", str(healthy), "--dmesg", str(cap_refusal_log), "--renderer", "Apple M3 Max (G15C B2)"])
    data = json.loads(res.stdout)
    check(res.returncode == 0 and data["status"] == "ok", data)
    check(data["kernel_findings"]["gpu_error"] == expected, data)
    check(("kernel_gpu_error" in data["report_snippet"]) == (expected is not None), data)

# 3. cmdline_disabled edge cases.
cmd_nomodeset0 = make_fixture("cmd-nomodeset0", cmdline="quiet nomodeset=0 splash", renders=())
res = run_tool(["--json", "--root", str(cmd_nomodeset0), "--dmesg", str(empty_dmesg), "--renderer", "llvmpipe"])
check(res.returncode == 1 and json.loads(res.stdout)["cause"] == "cmdline_disabled", res.stdout)

cmd_off = make_fixture("cmd-off", cmdline='quiet apple-t6031-display.enable="0" splash', renders=())
res = run_tool(["--json", "--root", str(cmd_off), "--dmesg", str(empty_dmesg), "--renderer", "llvmpipe"])
data = json.loads(res.stdout)
check(res.returncode == 1 and data["cause"] == "cmdline_disabled" and "apple-t6031-display.enable=0" in data["cmdline_disabled"], data)

# Unrelated SoC display switch AND unrelated SoC display blacklist on T6031 are ignored.
cmd_other_soc = make_fixture("cmd-other-soc", cmdline="apple_t8122_display.enable=0 module_blacklist=apple_t8122_display modprobe.blacklist=apple_t8122_display", renders=())
res = run_tool(["--json", "--root", str(cmd_other_soc), "--dmesg", str(empty_dmesg), "--renderer", "llvmpipe"])
check(res.returncode == 1 and json.loads(res.stdout)["cause"] == "driver_failed", res.stdout)

cmd_same_soc_bl = make_fixture("cmd-same-soc-bl", cmdline="module_blacklist=apple_t6031_display", renders=())
res = run_tool(["--json", "--root", str(cmd_same_soc_bl), "--dmesg", str(empty_dmesg), "--renderer", "llvmpipe"])
data = json.loads(res.stdout)
check(res.returncode == 1 and data["cause"] == "cmdline_disabled" and "module_blacklist=apple_t6031_display" in data["cmdline_disabled"], data)

cmd_re_enabled = make_fixture("cmd-re-enabled", cmdline="aurora.enable=0 aurora.enable=1 -- nomodeset", renders=())
res = run_tool(["--json", "--root", str(cmd_re_enabled), "--dmesg", str(empty_dmesg), "--renderer", "llvmpipe"])
check(res.returncode == 1 and json.loads(res.stdout)["cause"] == "driver_failed", res.stdout)

# The last module_blacklist wins. The packaged kernel builds aurora.ko, so a DRM driver name alone has no effect.
cmd_bl_replaced = make_fixture("cmd-bl-replaced", cmdline="module_blacklist=asahi module_blacklist=drm_aurora", renders=())
res = run_tool(["--json", "--root", str(cmd_bl_replaced), "--dmesg", str(empty_dmesg), "--renderer", "llvmpipe"])
check(res.returncode == 1 and json.loads(res.stdout)["cause"] == "driver_failed", res.stdout)

# modprobe.blacklist accumulates and preserves option name when module is loadable/absent.
cmd_bl = make_fixture("cmd-bl", cmdline="modprobe.blacklist=foo,asahi modprobe.blacklist=bar", renders=())
res = run_tool(["--json", "--root", str(cmd_bl), "--dmesg", str(empty_dmesg), "--renderer", "softpipe"])
data = json.loads(res.stdout)
check(res.returncode == 1 and data["cause"] == "cmdline_disabled" and "modprobe.blacklist=asahi" in data["cmdline_disabled"], data)

# Built-in driver via modules.builtin is unaffected by module_blacklist even without /sys/module/asahi.
cmd_bl_builtin = make_fixture(
    "cmd-bl-builtin", cmdline="module_blacklist=asahi", renders=(),
    builtin_modules=("kernel/drivers/gpu/drm/asahi/asahi.ko",),
)
res = run_tool(["--json", "--root", str(cmd_bl_builtin), "--dmesg", str(empty_dmesg), "--renderer", "llvmpipe"])
check(res.returncode == 1 and json.loads(res.stdout)["cause"] == "driver_failed", res.stdout)

cmd_m4 = make_fixture("cmd-m4", compatible=("apple,j604", "apple,t8132", "apple,arm-platform"),
                      cmdline="apple_dart.j713_dcp=0", renders=())
res = run_tool(["--json", "--root", str(cmd_m4), "--dmesg", str(empty_dmesg), "--renderer", "llvmpipe"])
check(res.returncode == 1 and json.loads(res.stdout)["cause"] == "cmdline_disabled", res.stdout)

# 4. firmware_refused: strict same-device adjacent pairing; vgem render node must not mask firmware_refused.
fw_root = make_fixture("fw-refused", renders=(("renderD128", "vgem", True),))
fw_log = work / "fw-refused.log"
fw_log.write_text(
    "Kernel command line: quiet aurora.g15_accept_text_prefix=0xdeadbeef00000001\n"
    "aurora-g15 40a400000.gpu: unsupported GPU firmware build: TEXT 0x5c000 DATA 0x8000 GKTS 0x1234 "
    "sha256 669913fb0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c; to have it supported, report this line\n"
    "aurora-g15 40a400000.gpu: to try this unpinned build for one boot, at your own risk: "
    "aurora.g15_accept_text_prefix=0x669913fb01020304\n"
    "aurora-g15 40a400000.gpu: loaded GFX TEXT identity mismatch: EINVAL\n"
)
res = run_tool(["--json", "--root", str(fw_root), "--dmesg", str(fw_log), "--renderer", "llvmpipe"])
data = json.loads(res.stdout)
check(res.returncode == 1 and data["cause"] == "firmware_refused", data)
check(data["kernel_findings"]["fw_accept_prefix"] == "aurora.g15_accept_text_prefix=0x669913fb01020304", data)

# A new build on the same device must not inherit the previous build's one-boot flag.
fw_retry = work / "fw-retry.log"
fw_retry.write_text(fw_log.read_text() + "aurora-g15 40a400000.gpu: unsupported GPU firmware build: TEXT 0x60000 sha256 1234\n")
res = run_tool(["--json", "--root", str(fw_root), "--dmesg", str(fw_retry), "--renderer", "llvmpipe"])
data = json.loads(res.stdout)
check(res.returncode == 1 and data["cause"] == "firmware_refused" and data["kernel_findings"]["fw_accept_prefix"] is None, data)

# Distant hint (>10 lines later) or different device prefix is NOT paired.
fw_distant = work / "fw-distant.log"
fw_distant.write_text(
    "aurora-g15 40a400000.gpu: unsupported GPU firmware build: TEXT 0x5c000 DATA 0x8000 GKTS 0x1234 sha256 00\n"
    + ("unrelated log line\n" * 12)
    + "aurora-g15 40a400000.gpu: to try this unpinned build for one boot, at your own risk: aurora.g15_accept_text_prefix=0x1111111111111111\n"
)
res = run_tool(["--json", "--root", str(fw_root), "--dmesg", str(fw_distant), "--renderer", "llvmpipe"])
data = json.loads(res.stdout)
check(res.returncode == 1 and data["cause"] == "firmware_refused" and data["kernel_findings"]["fw_accept_prefix"] is None, data)

fw_other_dev = work / "fw-other-dev.log"
fw_other_dev.write_text(
    "aurora-g15 40a400000.gpu: unsupported GPU firmware build: TEXT 0x5c000 DATA 0x8000 GKTS 0x1234 sha256 00\n"
    "aurora-g15 999900000.gpu: to try this unpinned build for one boot, at your own risk: aurora.g15_accept_text_prefix=0x2222222222222222\n"
)
res = run_tool(["--json", "--root", str(fw_root), "--dmesg", str(fw_other_dev), "--renderer", "llvmpipe"])
data = json.loads(res.stdout)
check(res.returncode == 1 and data["cause"] == "firmware_refused" and data["kernel_findings"]["fw_accept_prefix"] is None, data)

# 5. Booted /chosen vs on-disk /etc/m1n1.conf hint (m1n1 != "1" semantics).
booted_opt = make_fixture(
    "booted-opt", gpu_status="disabled", renders=(),
    chosen_props={"asahi,t6031-gpu": struct.pack(">I", 0)},
)
res = run_tool(["--json", "--root", str(booted_opt), "--dmesg", str(empty_dmesg), "--renderer", "llvmpipe"])
data = json.loads(res.stdout)
check(res.returncode == 1 and data["cause"] == "bootloader_opt_out" and "chosen.asahi,t6031-gpu=0" in data["booted_opt_outs"], data)

# On-disk /etc/m1n1.conf alone stays bootloader_gpu_disabled with on-disk hint (including value != "1").
disk_hint = make_fixture(
    "disk-hint", gpu_status="disabled", renders=(),
    m1n1_conf="# whole-line comment\nchosen.asahi,m3-defaults=0 # trailing text still != 1\n",
)
res = run_tool(["--json", "--root", str(disk_hint), "--dmesg", str(empty_dmesg), "--renderer", "llvmpipe"])
data = json.loads(res.stdout)
check(res.returncode == 1 and data["cause"] == "bootloader_gpu_disabled", data)
check(any("chosen.asahi,m3-defaults=0 # trailing text" in x for x in data["m1n1_opt_outs"]), data)
check("hint only" in data["summary"], data)

# M4+ / boot-ctxr install recommends omarchy-mac-boot-ctxr unless update-m1n1 is
# Aurora's (AURORA_BOOTCHAIN); M1-M3 and aurora-boot roots use update-m1n1.
m3_with_helper = make_fixture("m3-with-helper", gpu_status="disabled", renders=())
(m3_with_helper / "usr/share/libalpm/scripts").mkdir(parents=True, exist_ok=True)
(m3_with_helper / "usr/share/libalpm/scripts/omarchy-mac-boot-ctxr").touch()
res = run_tool(["--json", "--root", str(m3_with_helper), "--dmesg", str(empty_dmesg), "--renderer", "llvmpipe"])
data = json.loads(res.stdout)
check(res.returncode == 1 and any("sudo update-m1n1" in step for step in data["steps"]), data)

m4_boot_off = make_fixture(
    "m4-boot-off", compatible=("apple,j604", "apple,t8132", "apple,arm-platform"),
    gpu_status="disabled", renders=(),
)
res = run_tool(["--json", "--root", str(m4_boot_off), "--dmesg", str(empty_dmesg), "--renderer", "llvmpipe"])
data = json.loads(res.stdout)
check(res.returncode == 1 and data["cause"] == "bootloader_gpu_disabled", data)
check(any("sudo /usr/share/libalpm/scripts/omarchy-mac-boot-ctxr" in step for step in data["steps"]), data)
check(all("sudo update-m1n1" not in step for step in data["steps"]), data)

# M5 / boot-ctxr.bin with stock update-m1n1 (no AURORA_BOOTCHAIN) must never fall back to
# stock sudo update-m1n1 even if omarchy-mac-boot-ctxr is missing or non-executable.
m5_stock_ctxr = make_fixture(
    "m5-stock-ctxr", compatible=("apple,j704", "apple,t8142", "apple,arm-platform"),
    gpu_status="disabled", renders=(),
)
(m5_stock_ctxr / "boot/efi/m1n1").mkdir(parents=True, exist_ok=True)
(m5_stock_ctxr / "boot/efi/m1n1/boot-ctxr.bin").touch()
(m5_stock_ctxr / "usr/bin").mkdir(parents=True, exist_ok=True)
(m5_stock_ctxr / "usr/bin/update-m1n1").write_text("#!/bin/sh\necho stock update-m1n1\n")
res = run_tool(["--json", "--root", str(m5_stock_ctxr), "--dmesg", str(empty_dmesg), "--renderer", "llvmpipe"])
data = json.loads(res.stdout)
check(res.returncode == 1 and data["cause"] == "bootloader_gpu_disabled", data)
check(any("sudo /usr/share/libalpm/scripts/omarchy-mac-boot-ctxr" in step for step in data["steps"]), data)
check(all("sudo update-m1n1" not in step for step in data["steps"]), data)

# M5 aurora-boot root with Aurora's update-m1n1 (AURORA_BOOTCHAIN) -> recommends sudo update-m1n1,
# both without and alongside omarchy-mac-boot-ctxr.
m5_aurora_boot = make_fixture(
    "m5-aurora-boot", compatible=("apple,j704", "apple,t8142", "apple,arm-platform"),
    gpu_status="disabled", renders=(),
)
(m5_aurora_boot / "boot/efi/m1n1").mkdir(parents=True, exist_ok=True)
(m5_aurora_boot / "boot/efi/m1n1/boot-ctxr.bin").touch()
(m5_aurora_boot / "usr/bin").mkdir(parents=True, exist_ok=True)
(m5_aurora_boot / "usr/bin/update-m1n1").write_text("#!/bin/bash\nAURORA_BOOTCHAIN=/usr/lib/aurora-boot/bootchain.py\n")
res = run_tool(["--json", "--root", str(m5_aurora_boot), "--dmesg", str(empty_dmesg), "--renderer", "llvmpipe"])
data = json.loads(res.stdout)
check(res.returncode == 1 and data["cause"] == "bootloader_gpu_disabled", data)
check(any("sudo update-m1n1" in step for step in data["steps"]), data)
check(all("omarchy-mac-boot-ctxr" not in step for step in data["steps"]), data)

(m5_aurora_boot / "usr/share/libalpm/scripts").mkdir(parents=True, exist_ok=True)
m5_ctxr = m5_aurora_boot / "usr/share/libalpm/scripts/omarchy-mac-boot-ctxr"
m5_ctxr.touch()
m5_ctxr.chmod(0o755)
res = run_tool(["--json", "--root", str(m5_aurora_boot), "--dmesg", str(empty_dmesg), "--renderer", "llvmpipe"])
data = json.loads(res.stdout)
check(res.returncode == 1 and data["cause"] == "bootloader_gpu_disabled", data)
check(any("sudo update-m1n1" in step for step in data["steps"]), data)
check(all("omarchy-mac-boot-ctxr" not in step for step in data["steps"]), data)

# M5 linux-aurora 7.3.0.aurora1-84 binds the GPU as drm_aurora (card0/renderD128).
m5_drm_aurora = make_fixture(
    "m5-drm-aurora",
    compatible=("apple,j704", "apple,t8142", "apple,arm-platform"),
    cards=(("card0", "drm_aurora", True), ("card1", "apple-drm", True)),
    renders=(("renderD128", "drm_aurora", True),),
)
res = run_tool(["--json", "--root", str(m5_drm_aurora), "--dmesg", str(empty_dmesg), "--renderer", "Apple M5 (G17G C0)"])
data = json.loads(res.stdout)
check(res.returncode == 0 and data["cause"] == "hardware_gpu", data)
res = run_tool(["--json", "--root", str(m5_drm_aurora), "--dmesg", str(empty_dmesg), "--renderer", "llvmpipe"])
data = json.loads(res.stdout)
check(res.returncode == 1 and data["cause"] == "mesa_software_override", data)
check(any("drm_aurora" in line for line in [data["summary"], *data.get("steps", [])]), data)

# 6. display_handoff_missing: simple-framebuffer driver + recovered PMP must not trigger.
disp_simplefb = make_fixture("disp-simplefb", cards=(("card0", "simple-framebuffer", True),), renders=())
res = run_tool(["--json", "--root", str(disp_simplefb), "--dmesg", str(empty_dmesg), "--renderer", "llvmpipe"])
check(res.returncode == 1 and json.loads(res.stdout)["cause"] == "display_handoff_missing", res.stdout)

pmp_recovered = work / "pmp-recovered.log"
pmp_recovered.write_text(
    "aurora-g15: PMP supplier not ready: EPROBE_DEFER\n"
    "apple_pmp 290700000.pmp: PMP firmware and endpoint ready\n"
)
res = run_tool(["--json", "--root", str(no_render), "--dmesg", str(pmp_recovered), "--renderer", "llvmpipe"])
check(res.returncode == 1 and json.loads(res.stdout)["cause"] == "driver_failed", res.stdout)

disp_log = work / "disp.log"
disp_log.write_text("aurora-g15 40a400000.gpu: native display not admitted: ENODEV\n")
disp_m4 = make_fixture("disp-m4", compatible=("apple,j604", "apple,t8132", "apple,arm-platform"),
                       cards=(("card0", "simple-framebuffer", True),), renders=())
res = run_tool(["--json", "--root", str(disp_m4), "--dmesg", str(disp_log), "--renderer", "llvmpipe"])
data = json.loads(res.stdout)
check(res.returncode == 1 and data["cause"] == "display_handoff_missing", data)
check(any("apple_dart.j713_dcp=1" in step for step in data["steps"]), data)

# 7. mesa_software_override (only on Apple GPU render node).
mesa_sw = make_fixture("mesa-sw")
res = run_tool(["--json", "--root", str(mesa_sw), "--dmesg", str(empty_dmesg), "--renderer", "llvmpipe"],
               {"LIBGL_ALWAYS_SOFTWARE": "1"})
data = json.loads(res.stdout)
check(res.returncode == 1 and data["cause"] == "mesa_software_override" and "LIBGL_ALWAYS_SOFTWARE" in data["summary"], data)
# M5 two-card DCP AQ_DRM_DEVICES and Zink override must not be blamed as software-rendering overrides.
res = run_tool(["--json", "--root", str(mesa_sw), "--dmesg", str(empty_dmesg), "--renderer", "llvmpipe"],
               {"AQ_DRM_DEVICES": "/dev/dri/by-path/platform-display-subsystem-card", "MESA_LOADER_DRIVER_OVERRIDE": "zink"})
data = json.loads(res.stdout)
check(res.returncode == 1 and data["cause"] == "mesa_software_override" and data["mesa_env"] == {}, data)
check(all("AQ_DRM_DEVICES" not in step for step in data["steps"]), data)
# Other AQ_DRM_DEVICES overrides are still reported.
res = run_tool(["--json", "--root", str(mesa_sw), "--dmesg", str(empty_dmesg), "--renderer", "llvmpipe"],
               {"AQ_DRM_DEVICES": "/dev/dri/card0"})
data = json.loads(res.stdout)
check(res.returncode == 1 and data["cause"] == "mesa_software_override" and data["mesa_env"].get("AQ_DRM_DEVICES") == "/dev/dri/card0", data)
res = run_tool(["--json", "--root", str(mesa_sw), "--dmesg", str(empty_dmesg), "--renderer", "llvmpipe"])
data = json.loads(res.stdout)
check(res.returncode == 1 and data["cause"] == "mesa_software_override", data)
check(any("vulkan-aurora" in step for step in data["steps"]), data)
check(all("vulkan-asahi" not in step for step in data["steps"]), data)

# 8. unsupported_board (missing DT node or hardware logs) vs firmware_refused.
no_gpu = make_fixture("no-gpu", gpu_alias=None, gpu_status=None, renders=())
res = run_tool(["--json", "--root", str(no_gpu), "--dmesg", str(empty_dmesg), "--renderer", "llvmpipe"])
check(res.returncode == 1 and json.loads(res.stdout)["cause"] == "unsupported_board", res.stdout)

for idx, (log_line, expected_fragment) in enumerate(
    (
        ("aurora 582600000.gpu: G16: unsupported boot-loader handoff (version 3)", "G16: unsupported boot-loader handoff"),
        ("aurora 582600000.gpu: G16: unsupported coherent, IOMMU or custom DMA path", "G16: unsupported coherent"),
        ("G17: unsupported test layout", "G17: unsupported test layout"),
        ("G18: unsupported test layout", "G18: unsupported test layout"),
        ("aurora 582600000.gpu: Unsupported GPU core layout: 10 clusters", "Unsupported GPU core layout"),
        ("aurora 582600000.gpu: unsupported GPU hardware: version 18.0", "unsupported GPU hardware: version 18.0"),
    )
):
    unsup_log = work / f"unsupported-{idx}.log"
    unsup_log.write_text(log_line + "\n")
    res = run_tool(["--json", "--root", str(no_render), "--dmesg", str(unsup_log), "--renderer", "llvmpipe"])
    data = json.loads(res.stdout)
    check(res.returncode == 1 and data["cause"] == "unsupported_board", data)
    check(expected_fragment in (data["kernel_findings"]["unsupported_board"] or ""), data)

# GPU firmware refusal lines must classify as firmware_refused (never unsupported_board).
for idx, (log_text, expected_fragment) in enumerate(
    (
        (
            "aurora 582600000.gpu: unsupported GPU firmware build: TEXT 0x60000 sha256 1234\n"
            "aurora 582600000.gpu: Unsupported GPU firmware image (reported macOS version 26.1)\n",
            "unsupported GPU firmware build: TEXT 0x60000 sha256 1234",
        ),
        (
            "aurora 582600000.gpu: Unsupported GPU firmware image (reported macOS version 26.1)\n",
            "Unsupported GPU firmware image",
        ),
        (
            "asahi 206400000.gpu: Unsupported GPU/firmware combination (G13G, 13.5)\n",
            "Unsupported GPU/firmware combination",
        ),
    )
):
    fw_log = work / f"fw-refused-{idx}.log"
    fw_log.write_text(log_text)
    res = run_tool(["--json", "--root", str(no_render), "--dmesg", str(fw_log), "--renderer", "llvmpipe"])
    data = json.loads(res.stdout)
    check(res.returncode == 1 and data["cause"] == "firmware_refused", data)
    check(expected_fragment in (data["kernel_findings"]["fw_unsupported"] or ""), data)
    check(expected_fragment in data["report_snippet"], data)
    check(data["kernel_findings"]["unsupported_board"] is None, data)

# 9. driver_failed with unreadable journalctl/dmesg, plus G17:/G18: error log matching and non-error inverse.
res = run_tool(["--json", "--root", str(no_render), "--renderer", "llvmpipe"], {"JOURNAL_RC": "1", "DMESG_RC": "1"})
data = json.loads(res.stdout)
check(res.returncode == 1 and data["cause"] == "driver_failed" and data["kernel_log_available"] is False, data)
check(any("sudo omarchy-mac-gpu-check" in step for step in data["steps"]), data)
check(any("g15|g16|g17|g18|drm" in step for step in data["steps"]), data)

for tag, line in (
    ("g17", "G17: firmware channel error on queue 0"),
    ("g18", "G18: probe failed (-19)"),
):
    err_log = work / f"err-{tag}.log"
    err_log.write_text(line + "\n")
    res = run_tool(["--json", "--root", str(no_render), "--dmesg", str(err_log), "--renderer", "llvmpipe"])
    data = json.loads(res.stdout)
    check(res.returncode == 1 and data["cause"] == "driver_failed", data)
    check(line in (data["kernel_findings"]["gpu_error"] or ""), data)

benign_log = work / "benign-g17-g18.log"
benign_log.write_text(
    "aurora 582600000.gpu: G17: crash logs from the firmware data segment\n"
    "aurora 582600000.gpu: G18: no CLPC GPU input: -2\n"
)
res = run_tool(["--json", "--root", str(no_render), "--dmesg", str(benign_log), "--renderer", "llvmpipe"])
data = json.loads(res.stdout)
check(res.returncode == 1 and data["cause"] == "driver_failed", data)
check(data["kernel_findings"]["gpu_error"] is None and data["kernel_findings"]["unsupported_board"] is None, data)

# 10. DT containment (alias, fallback, symlink loop, escaping status symlink, Linux /proc/device-tree symlink).
traversal = make_fixture("traversal", gpu_alias="/../../etc", gpu_status="disabled", renders=())
res = run_tool(["--json", "--root", str(traversal), "--dmesg", str(empty_dmesg), "--renderer", "llvmpipe"])
data = json.loads(res.stdout)
check(res.returncode == 1 and data["cause"] == "bootloader_gpu_disabled" and data["gpu_dt_node"] == "/soc/gpu@40a400000", data)

escape_fb = make_fixture("escape-fallback", gpu_alias=None, gpu_status=None, renders=())
outside = work / "outside-gpu"
outside.mkdir(parents=True, exist_ok=True)
(outside / "status").write_bytes(b"disabled\x00")
(escape_fb / "proc/device-tree/soc").mkdir(parents=True, exist_ok=True)
os.symlink(outside, escape_fb / "proc/device-tree/soc/gpu@40a400000")
res = run_tool(["--json", "--root", str(escape_fb), "--dmesg", str(empty_dmesg), "--renderer", "llvmpipe"])
data = json.loads(res.stdout)
check(res.returncode == 1 and data["cause"] == "unsupported_board" and data["gpu_dt_node"] is None, data)

# Symlink loop in DT fallback does not raise RuntimeError.
loop_dt = make_fixture("loop-dt", gpu_alias=None, gpu_status=None, renders=())
(loop_dt / "proc/device-tree/soc").mkdir(parents=True, exist_ok=True)
os.symlink("gpu@40a400000", loop_dt / "proc/device-tree/soc/gpu@40a400000")
res = run_tool(["--json", "--root", str(loop_dt), "--dmesg", str(empty_dmesg), "--renderer", "llvmpipe"])
data = json.loads(res.stdout)
check(res.returncode == 1 and data["cause"] == "unsupported_board" and data["gpu_dt_node"] is None, data)

# Escaping status symlink becomes status="unknown" (not defaulted to "okay" or over-claimed as bootloader disabled).
escape_status = make_fixture("escape-status", gpu_status="OMIT_FILE", renders=())
os.symlink(outside / "status", escape_status / "proc/device-tree/soc/gpu@40a400000/status")
res = run_tool(["--json", "--root", str(escape_status), "--dmesg", str(empty_dmesg), "--renderer", "llvmpipe"])
data = json.loads(res.stdout)
check(res.returncode == 1 and data["gpu_dt_status"] == "unknown" and data["cause"] == "driver_failed", data)

sym_root = make_fixture("symlink-dt", gpu_status="okay")
real_dt = sym_root / "sys/firmware/devicetree/base"
real_dt.parent.mkdir(parents=True, exist_ok=True)
shutil.move(str(sym_root / "proc/device-tree"), str(real_dt))
os.symlink(real_dt, sym_root / "proc/device-tree")
res = run_tool(["--json", "--root", str(sym_root), "--dmesg", str(empty_dmesg), "--renderer", "Apple M3 Max (G15C B2)"])
data = json.loads(res.stdout)
check(res.returncode == 0 and data["status"] == "ok" and data["gpu_dt_node"] == "/soc/gpu@40a400000", data)

# 11. --notify gating: headless/non-Hyprland stays silent without invoking renderer probe.
runtime_dir = work / "runtime"
runtime_dir.mkdir(parents=True, exist_ok=True)
reset_logs()
res = run_tool(["--notify", "--no-wait", "--root", str(fw_root), "--dmesg", str(fw_log),
                "--state-dir", str(work / "state-headless")],
               {"PROBE_RC": "0", "PROBE_RENDERER": "llvmpipe"})
check(res.returncode == 0 and not (work / "probe.log").exists() and not (work / "notify.log").exists(), res)

reset_logs()
res = run_tool(["--notify", "--no-wait", "--root", str(fw_root), "--dmesg", str(fw_log),
                "--state-dir", str(work / "state-nonhypr")],
               {"XDG_RUNTIME_DIR": str(runtime_dir), "PROBE_RC": "0", "PROBE_RENDERER": "llvmpipe"})
check(res.returncode == 0 and not (work / "probe.log").exists() and not (work / "notify.log").exists(), res)

# Live systemd --user signature overrides stale inherited env; unknown(2)->software(0)->recheck(0) sends 1 notice.
reset_logs()
sysctl_seq = work / "sysctl.seq"
sysctl_seq.write_text("\nHYPRLAND_INSTANCE_SIGNATURE=live-sig-1\nHYPRLAND_INSTANCE_SIGNATURE=live-sig-1\nHYPRLAND_INSTANCE_SIGNATURE=live-sig-1\n")
probe_seq = work / "probe.seq"
probe_seq.write_text("2:\n0:llvmpipe\n0:llvmpipe\n")
state_dir = work / "notify-state"
res = run_tool(["--notify", "--root", str(fw_root), "--dmesg", str(fw_log), "--state-dir", str(state_dir)],
               {"XDG_RUNTIME_DIR": str(runtime_dir), "HYPRLAND_INSTANCE_SIGNATURE": "stale-sig",
                "SYSCTL_SEQ_FILE": str(sysctl_seq), "PROBE_SEQ_FILE": str(probe_seq), "WAIT_RC": "0"})
check(res.returncode == 0, res)
check("sig=live-sig-1" in (work / "probe.log").read_text(), (work / "probe.log").read_text())
notices = (work / "notify.log").read_text().splitlines()
check(len(notices) == 1 and "Apple Silicon GPU" in notices[0] and "GPU firmware build not recognized" in notices[0], notices)

# Same boot_id -> deduplicated.
res = run_tool(["--notify", "--no-wait", "--root", str(fw_root), "--dmesg", str(fw_log), "--state-dir", str(state_dir)],
               {"XDG_RUNTIME_DIR": str(runtime_dir), "HYPRLAND_INSTANCE_SIGNATURE": "live-sig-1",
                "PROBE_RC": "0", "PROBE_RENDERER": "llvmpipe"})
check(res.returncode == 0 and len((work / "notify.log").read_text().splitlines()) == 1, res)

# New boot_id -> notifies once again.
(fw_root / "proc/sys/kernel/random/boot_id").write_text("99999999-8888-7777-6666-555555555555\n")
res = run_tool(["--notify", "--no-wait", "--root", str(fw_root), "--dmesg", str(fw_log), "--state-dir", str(state_dir)],
               {"XDG_RUNTIME_DIR": str(runtime_dir), "HYPRLAND_INSTANCE_SIGNATURE": "live-sig-1",
                "PROBE_RC": "0", "PROBE_RENDERER": "llvmpipe"})
check(res.returncode == 0 and len((work / "notify.log").read_text().splitlines()) == 2, res)

# Recheck after notification wait switches to hardware GPU -> notice suppressed.
reset_logs()
probe_seq.write_text("0:llvmpipe\n1:Apple M3 Max (G15C B2)\n")
res = run_tool(["--notify", "--root", str(fw_root), "--dmesg", str(fw_log), "--state-dir", str(work / "state-recheck")],
               {"XDG_RUNTIME_DIR": str(runtime_dir), "HYPRLAND_INSTANCE_SIGNATURE": "sig-rc",
                "PROBE_SEQ_FILE": str(probe_seq), "WAIT_RC": "0"})
check(res.returncode == 0 and not (work / "notify.log").exists(), res)

# Missing omarchy-notification-wait does NOT fall through to sending.
reset_logs()
no_wait_bin = work / "no-wait-bin"
no_wait_bin.mkdir(parents=True, exist_ok=True)
for helper in ("omarchy-hw-apple-silicon", "omarchy-hw-software-rendering", "omarchy-notification-send"):
    shutil.copy2(work / "bin" / helper, no_wait_bin / helper)
res = run_tool(["--notify", "--root", str(fw_root), "--dmesg", str(fw_log), "--state-dir", str(work / "state-nowaitbin")],
               {"XDG_RUNTIME_DIR": str(runtime_dir), "HYPRLAND_INSTANCE_SIGNATURE": "sig-nw",
                "PROBE_RC": "0", "PROBE_RENDERER": "llvmpipe"},
               path_override=str(no_wait_bin), invoke_via_python=True)
check(res.returncode == 0 and not (work / "notify.log").exists(), res)

# Contended primary boot lock stops instead of falling back to the runtime lock.
import fcntl
reset_logs()
contended_state = work / "state-contended"
contended_state.mkdir(parents=True, exist_ok=True)
contended_rt = work / "runtime-contended"
contended_rt.mkdir(parents=True, exist_ok=True)
lock_handle = open(contended_state / "mac-gpu-check.lock", "a+")
fcntl.flock(lock_handle.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
try:
    res = run_tool(["--notify", "--no-wait", "--root", str(fw_root), "--dmesg", str(fw_log), "--state-dir", str(contended_state)],
                   {"XDG_RUNTIME_DIR": str(contended_rt), "HYPRLAND_INSTANCE_SIGNATURE": "sig-contend",
                    "PROBE_RC": "0", "PROBE_RENDERER": "llvmpipe"})
finally:
    fcntl.flock(lock_handle.fileno(), fcntl.LOCK_UN)
    lock_handle.close()
check(res.returncode == 0 and not (work / "notify.log").exists(), "contended primary lock must not fall back to runtime lock")
check(not (contended_rt / "omarchy-mac-gpu-check-notified").exists(), "runtime marker must remain untouched on contention")

# Unwritable state dir falls back to runtime lock/marker; if BOTH unwritable, skips sending cleanly (exits 0).
reset_logs()
blocked_state = work / "blocked-state-file"
blocked_state.write_text("not a directory")
rt_fallback = work / "runtime-fallback"
rt_fallback.mkdir(parents=True, exist_ok=True)
res = run_tool(["--notify", "--no-wait", "--root", str(fw_root), "--dmesg", str(fw_log), "--state-dir", str(blocked_state)],
               {"XDG_RUNTIME_DIR": str(rt_fallback), "HYPRLAND_INSTANCE_SIGNATURE": "sig-fb",
                "PROBE_RC": "0", "PROBE_RENDERER": "llvmpipe"})
check(res.returncode == 0 and len((work / "notify.log").read_text().splitlines()) == 1, res)
check((rt_fallback / "omarchy-mac-gpu-check-notified").read_text().strip() == "sig-fb", "fallback runtime marker")

reset_logs()
blocked_rt = work / "blocked-runtime-file"
blocked_rt.write_text("not a directory")
res = run_tool(["--notify", "--no-wait", "--root", str(fw_root), "--dmesg", str(fw_log), "--state-dir", str(blocked_state)],
               {"XDG_RUNTIME_DIR": str(blocked_rt), "HYPRLAND_INSTANCE_SIGNATURE": "sig-nolock",
                "PROBE_RC": "0", "PROBE_RENDERER": "llvmpipe"})
check(res.returncode == 0 and not (work / "notify.log").exists(), "fail closed when no lock can be acquired")

# Missing boot_id with systemctl-imported signature records per-session sig: same sig dedups, new sig notifies!
reset_logs()
no_bootid = make_fixture("no-bootid", renders=(), boot_id=None)
rt_noboot = work / "runtime-noboot"
rt_noboot.mkdir(parents=True, exist_ok=True)
st_noboot = work / "state-noboot"
res = run_tool(["--notify", "--no-wait", "--root", str(no_bootid), "--dmesg", str(fw_log), "--state-dir", str(st_noboot)],
               {"XDG_RUNTIME_DIR": str(rt_noboot), "SYSCTL_HYPR_SIG": "imported-s1",
                "PROBE_RC": "0", "PROBE_RENDERER": "llvmpipe"})
check(res.returncode == 0 and len((work / "notify.log").read_text().splitlines()) == 1, res)
check(not (st_noboot / "mac-gpu-check-boot-id").exists(), "must not persist unknown-boot marker")
check((rt_noboot / "omarchy-mac-gpu-check-notified").read_text().strip() == "imported-s1", "records imported sig")
# Repeat same session -> deduplicated.
res = run_tool(["--notify", "--no-wait", "--root", str(no_bootid), "--dmesg", str(fw_log), "--state-dir", str(st_noboot)],
               {"XDG_RUNTIME_DIR": str(rt_noboot), "SYSCTL_HYPR_SIG": "imported-s1",
                "PROBE_RC": "0", "PROBE_RENDERER": "llvmpipe"})
check(res.returncode == 0 and len((work / "notify.log").read_text().splitlines()) == 1, res)
# New Hyprland session in same runtime dir -> notifies once for new session!
res = run_tool(["--notify", "--no-wait", "--root", str(no_bootid), "--dmesg", str(fw_log), "--state-dir", str(st_noboot)],
               {"XDG_RUNTIME_DIR": str(rt_noboot), "SYSCTL_HYPR_SIG": "imported-s2",
                "PROBE_RC": "0", "PROBE_RENDERER": "llvmpipe"})
check(res.returncode == 0 and len((work / "notify.log").read_text().splitlines()) == 2, res)
PY

pass 'omarchy-mac-gpu-check classifies every fallback cause, stays quiet on hardware/non-Hyprland sessions, and deduplicates notices per boot'

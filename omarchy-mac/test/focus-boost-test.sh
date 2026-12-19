#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
stage="$work/stage"
"$ROOT/install" "$stage"
unit="$stage/usr/lib/systemd/system/omarchy-mac-focus-boost.service"
[[ -x $stage/usr/bin/omarchy-mac-focus-boost && -f $unit ]] || fail 'stages the command and unit'
grep -Fxq 'ConditionFirmware=device-tree-compatible(apple,j616c)' "$unit" || fail 'the unit runs on the J616C only'
grep -Fxq 'ExecCondition=/usr/bin/omarchy-hw-apple-silicon' "$unit" || fail 'the unit stays behind the platform detector'
[[ -L ${unit%/*}/multi-user.target.wants/omarchy-mac-focus-boost.service ]] || fail 'the vendor wants link enables the unit'
pass 'stages a focus boost service gated to the J616C'

fixture="$work/omarchy_mac_focus_boost.py"
sed -e "s|/run/user/\*/hypr|$work/run/user/*/hypr|" -e "s|/sys/fs/cgroup|$work/cgroup|" \
  -e "s|/proc/bus/input/devices|$work/input-devices|" -e "s|\"/dev/input\"|\"$work/input\"|" \
  -e "s|\"/proc\"|\"$work/proc\"|" \
  -e "s|/sys/class/power_supply/\*|$work/power-supply/*|" \
  -e "s|/sys/class/platform-profile/\*/profile|$work/platform-profile/*/profile|" \
  -e "s|/sys/firmware/acpi/platform_profile|$work/acpi-platform-profile|" \
  -e "s|/sys/bus/platform/devices/\*.gpu/idle_off_delay_ms|$work/gpu/*.gpu/idle_off_delay_ms|" \
  -e "s|/run/omarchy-mac-focus-boost-gpu-idle|$work/gpu-idle-state|" \
  -e "s|/sys/kernel/debug/aurora-g17/power|$work/g17-power|" \
  "$ROOT/bin/omarchy-mac-focus-boost" >"$fixture"
uid=$(id -u)
mkdir -p "$work/run/user/$uid/hypr/old" "$work/run/user/$uid/hypr/new" "$work/run/user/$uid/hypr/dead" "$work/run/user/99999/hypr/wrong" "$work/target"
python3 - "$work" "$uid" <<'PY'
import os, socket, sys
work, uid = sys.argv[1], sys.argv[2]
for rel in (f"run/user/{uid}/hypr/dead/.socket2.sock",
            "run/user/99999/hypr/wrong/.socket2.sock",
            "target/.socket2.sock"):
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.bind(f"{work}/{rel}")
    s.close()
PY
ln -s "$work/target" "$work/run/user/$uid/hypr/symlinked"
touch -d '2050-01-01' "$work/run/user/$uid/hypr/dead/.socket2.sock"
touch -d '2099-01-01' "$work/target/.socket2.sock" "$work/run/user/99999/hypr/wrong/.socket2.sock"
apps="$work/cgroup/user.slice/app.slice"
mkdir -p "$apps/app-flatpak-browser-11.scope" "$apps/app-flatpak-browser-2a.scope" "$apps/app-other-1.scope" "$apps/plain.service"
printf '10\n11\n' >"$apps/app-flatpak-browser-11.scope/cgroup.procs"
printf '12\n' >"$apps/app-flatpak-browser-2a.scope/cgroup.procs"
printf '20\n' >"$apps/app-other-1.scope/cgroup.procs"
printf '13\n' >>"$apps/app-flatpak-browser-2a.scope/cgroup.procs"
printf 'usage_usec 1500\nuser_usec 1000\n' >"$apps/app-flatpak-browser-11.scope/cpu.stat"
printf 'usage_usec 500\nuser_usec 100\n' >"$apps/app-flatpak-browser-2a.scope/cpu.stat"
# Processes 10 to 12, 14 and 20 are the session owner's; 13 shares the browser's scope but belongs to someone else, as does 30.
for pid in 10 11 12 13 14 20 30; do
  mkdir -p "$work/proc/$pid"
  owner=$(id -u)
  [[ $pid == 13 || $pid == 30 ]] && owner=$((owner + 1))
  printf 'Name:\tapp\nUid:\t%s\t%s\t%s\t%s\n' "$owner" "$owner" "$owner" "$owner" >"$work/proc/$pid/status"
done
printf 'Uid:\t%s\t0\t0\t0\n' "$(id -u)" >"$work/proc/12/status.setuid"
printf '0::/user.slice/app.slice/app-flatpak-browser-11.scope\n' >"$work/proc/10/cgroup"
printf '0::/user.slice/app.slice/app-other-1.scope\n' >"$work/proc/20/cgroup"
printf '0::/user.slice/app.slice/app-other-1.scope\n' >"$work/proc/30/cgroup"
cat >"$work/input-devices" <<'DEVICES'
I: Bus=0003
N: Name="Apple Internal Keyboard / Trackpad"
H: Handlers=sysrq kbd leds event3

I: Bus=0019
N: Name="Lid Switch"
H: Handlers=event1

I: Bus=0019
N: Name="Headphone Jack"
H: Handlers=event2

I: Bus=0003
N: Name="USB Mouse"
H: Handlers=mouse0 event7
DEVICES
python3 -I - "$work" <<'PY'
import importlib.util
import os
import socket
import sys
work = sys.argv[1]
spec = importlib.util.spec_from_file_location("focus", f"{work}/omarchy_mac_focus_boost.py")
focus = importlib.util.module_from_spec(spec)
spec.loader.exec_module(focus)

uid = os.getuid()
old_sock = f"{work}/run/user/{uid}/hypr/old/.socket2.sock"
new_sock = f"{work}/run/user/{uid}/hypr/new/.socket2.sock"
old_srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
old_srv.bind(old_sock)
old_srv.listen()
os.utime(old_sock, (946684800, 946684800))
new_srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
new_srv.bind(new_sock)
new_srv.listen()
try:
    assert focus.session() == (uid, f"{work}/run/user/{uid}/hypr/new"), "takes the newest live verified session, skipping dead sockets, symlinks, and mismatched uid dirs"
    ordered = focus.sessions()
    assert ordered == [
        (uid, f"{work}/run/user/{uid}/hypr/dead"),
        (uid, f"{work}/run/user/{uid}/hypr/new"),
        (uid, f"{work}/run/user/{uid}/hypr/old"),
    ], ordered
    assert not focus.run(*ordered[0]), "run() returns False on a dead socket so main() falls back to the next candidate"
    new_srv.close()
    assert focus.session() == (uid, f"{work}/run/user/{uid}/hypr/old"), "falls back to an older live session when the newer socket has no listener"
finally:
    old_srv.close()
    new_srv.close()
assert focus.session() is None, "returns None when only dead or invalid sockets remain"
assert focus.input_devices() == {f"{work}/input/event3", f"{work}/input/event7"}, "keyboards and mice only"
parent = "/user.slice/app.slice"
siblings = focus.app_cgroups(f"{parent}/app-flatpak-browser-11.scope")
assert siblings == [f"{parent}/app-flatpak-browser-11.scope", f"{parent}/app-flatpak-browser-2a.scope"], siblings
assert focus.app_cgroups(f"{parent}/plain.service") == [f"{parent}/plain.service"], "a plain unit stands alone"
assert focus.app_cgroups(None) == [], "no cgroup means no app"
assert focus.app_pids(siblings) == {10, 11, 12, 13}, "every process of the app"
assert focus.owned(10, os.getuid()) and not focus.owned(13, os.getuid()), "another user's process is not the owner's"
assert not focus.owned(99, os.getuid()), "a process that is gone is nobody's"
os.rename(f"{work}/proc/12/status", f"{work}/proc/12/status.real")
os.rename(f"{work}/proc/12/status.setuid", f"{work}/proc/12/status")
assert not focus.owned(12, os.getuid()), "a setuid process runs as someone else"
os.rename(f"{work}/proc/12/status", f"{work}/proc/12/status.setuid")
os.rename(f"{work}/proc/12/status.real", f"{work}/proc/12/status")
assert focus.split_events(b"activewindow", b"v2>>a\nfullscr") == ([b"activewindowv2>>a"], b"fullscr"), "joins split lines"
lines, rest = focus.split_events(b"", b"x" * (focus.EVENT_LINE_BYTES + 1))
assert (lines, rest) == ([], None), "an endless line is not kept"
assert focus.split_events(None, b"x" * 100) == ([], None), "and is skipped to its end"
assert focus.split_events(None, b"xx\nclosewindow>>a\n") == ([b"closewindow>>a"], b""), "the next line counts again"
assert focus.app_pids([f"{parent}/gone.scope"]) == set(), "a closed app has no processes"
assert focus.app_cpu_usec(siblings) == 2000, "CPU time of the whole app"
PY
pass 'follows the newest session, the input devices and every cgroup of the app'

python3 -I - "$work" <<'PY'
import importlib.util
import os
import socket
import sys
import threading
import time
work = sys.argv[1]
spec = importlib.util.spec_from_file_location("focus", f"{work}/omarchy_mac_focus_boost.py")
focus = importlib.util.module_from_spec(spec)
spec.loader.exec_module(focus)
focus.REPLY_SECONDS = 0.5


def listen(path):
    server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    server.bind(path)
    server.listen()
    return server


def serve(server, reply):
    def loop():
        while True:
            connection, _ = server.accept()
            connection.recv(64)
            reply(connection)
    threading.Thread(target=loop, daemon=True).start()


def endless(connection):
    try:
        while True:
            connection.sendall(b"x" * 65536)
    except OSError:
        connection.close()


for name, reply in (("endless", endless), ("silent", lambda connection: None)):
    os.makedirs(f"{work}/{name}")
    serve(listen(f"{work}/{name}/.socket.sock"), reply)
    started = time.monotonic()
    assert focus.focused(f"{work}/{name}", os.getuid()) == (None, False, ""), f"a {name} reply names no window"
    assert time.monotonic() - started < 2, f"a {name} reply is cut off in time"
assert focus.focused(f"{work}/endless", os.getuid() + 1) == (None, False, ""), "wrong owner uid is rejected"
assert focus.focused(f"{work}/missing", os.getuid()) == (None, False, ""), "no socket names no window"
PY
pass 'bounds what it reads from the session sockets'

python3 -I - "$work" <<'PY'
import importlib.util
import json
import os
import signal
import socket
import sys
import threading
import time
work = sys.argv[1]
spec = importlib.util.spec_from_file_location("focus", f"{work}/omarchy_mac_focus_boost.py")
focus = importlib.util.module_from_spec(spec)
spec.loader.exec_module(focus)
focus.HOLD_SECONDS = 0.25
# With no rescan due for a minute, only a fresh scan on the switch boosts the next app.
focus.RESCAN_SECONDS = 60.0
boost = focus.BOOST
directory = f"{work}/session"
os.makedirs(directory)
focused = {"pid": 10}
calls = []
changed = threading.Condition()


def record(pid, value):
    with changed:
        calls.append((pid, value))
        changed.notify_all()


def wait_for(expected):
    deadline = time.monotonic() + 1.5
    with changed:
        while not all(calls.count(call) >= count for call, count in expected.items()):
            if not changed.wait(deadline - time.monotonic()) and time.monotonic() >= deadline:
                return False
    return True


focus.uclampset = record
focus.user_pids = lambda uid: set()
requests = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
requests.bind(f"{directory}/.socket.sock")
requests.listen()
events = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
events.bind(f"{directory}/.socket2.sock")
events.listen()


def answer():
    while True:
        connection, _ = requests.accept()
        with connection:
            connection.recv(64)
            connection.sendall(json.dumps({"pid": focused["pid"], "fullscreen": 0}).encode())


steps = {}


def drive():
    stream, _ = events.accept()
    try:
        steps["first app"] = wait_for({(10, boost): 1, (11, boost): 1, (12, boost): 1})
        # Spawn a late child in the browser cgroup after the scan; hold expiry must still reset it.
        with open(f"{work}/cgroup/user.slice/app.slice/app-flatpak-browser-11.scope/cgroup.procs", "a") as f:
            f.write("14\n")
        steps["hold resets late child"] = wait_for({(10, 0): 1, (11, 0): 1, (12, 0): 1, (14, 0): 1})
        focused["pid"] = 20
        stream.sendall(b"activewindowv2>>a\n")
        steps["switch"] = wait_for({(20, boost): 1})
        focused["pid"] = 30
        stream.sendall(b"activewindowv2>>b\n")
        steps["someone else's window"] = wait_for({(20, 0): 1})
        focused["pid"] = 20
        stream.sendall(b"activewindowv2>>a\n")
        steps["switch back"] = wait_for({(20, boost): 2})
    finally:
        os.kill(os.getpid(), signal.SIGTERM)


threading.Thread(target=answer, daemon=True).start()
threading.Thread(target=drive, daemon=True).start()
focus.stop_on_signals()
try:
    assert focus.run(os.getuid(), directory)
except SystemExit:
    pass
for step, done in steps.items():
    assert done, f"{step}: {calls}"
assert len(steps) == 5, steps
assert calls.count((20, 0)) == 2, f"stopping resets the boosted app: {calls}"
assert not any(pid in (13, 30) for pid, value in calls), f"another user's processes stay untouched: {calls}"
PY
pass 'moves the boost between apps at once, never to another user, and takes it back on stop'

mkdir -p "$work/platform-profile/apple" "$work/gpu/test.gpu" "$work/power-supply/ac"
printf 'Mains\n' >"$work/power-supply/ac/type"
printf '0\n' >"$work/power-supply/ac/online"
printf 'balanced\n' >"$work/platform-profile/apple/profile"
printf '2\n' >"$work/gpu/test.gpu/idle_off_delay_ms"
printf 'effort_full=false cores_powered=false host_hold=false\n' >"$work/g17-power"

python3 -I - "$work" <<'PY'
import importlib.util
import json
import os
import signal
import socket
import sys
import threading
import time
work = sys.argv[1]
spec = importlib.util.spec_from_file_location("focus", f"{work}/omarchy_mac_focus_boost.py")
focus = importlib.util.module_from_spec(spec)
spec.loader.exec_module(focus)

profile_path = f"{work}/platform-profile/apple/profile"
idle_path = f"{work}/gpu/test.gpu/idle_off_delay_ms"
power_path = f"{work}/g17-power"
cpu_path = f"{work}/cgroup/user.slice/app.slice/app-other-1.scope/cpu.stat"

# Unit checks for GpuIdleHold + crash recovery + low-power + external sysfs override preservation.
hold = focus.GpuIdleHold()
hold.set(True, low_power=False)
assert open(idle_path).read().strip() == "16", "raises 2 ms -> 16 ms in Balanced"
# Simulate SIGKILL/OOM leaving state file behind; startup recover_stale() must restore 2 ms.
focus.GpuIdleHold.recover_stale()
assert open(idle_path).read().strip() == "2", "recover_stale() restores GPU idle hold after unclean exit"
assert not os.path.exists(f"{work}/gpu-idle-state"), "recover_stale() clears state file"
hold.saved = None
hold.set(True, low_power=False)
assert open(idle_path).read().strip() == "16"
# External write to 50 ms must not be clobbered by restore().
with open(idle_path, "w") as f:
    f.write("50\n")
hold.restore()
assert open(idle_path).read().strip() == "50", "preserves external sysfs override on restore"
with open(idle_path, "w") as f:
    f.write("2\n")
with open(profile_path, "w") as f:
    f.write("low-power\n")
assert focus.is_low_power_profile()
hold.set(True, low_power=True)
assert open(idle_path).read().strip() == "2", "never raises GPU idle hold in low-power"
with open(profile_path, "w") as f:
    f.write("balanced\n")
assert not focus.is_low_power_profile()

# gpu_effort_full() requires active GPU cores or host_hold, not bare effort_full during idle video.
with open(power_path, "w") as f:
    f.write("effort_full=true cores_powered=false host_hold=false\n")
assert not focus.gpu_effort_full(), "bare effort_full without powered cores must not count as active 3D work"
with open(power_path, "w") as f:
    f.write("effort_full=true cores_powered=true host_hold=false\n")
assert focus.gpu_effort_full(), "effort_full + cores_powered counts as active 3D work"
with open(power_path, "w") as f:
    f.write("effort_full=false cores_powered=false host_hold=true\n")
assert focus.gpu_effort_full(), "host_hold counts as active 3D work"
with open(power_path, "w") as f:
    f.write("effort_full=false cores_powered=false host_hold=false\n")
assert not focus.ac_online(), "battery fixture reports AC offline"

# Live loop: preserve the production HOLD_SECONDS:RESCAN_SECONDS timing ratio so a sustained
# windowed workload latches before the input hold expires without a drop, a pending candidate
# whose hold expires after one sample keeps polling at RESCAN_SECONDS instead of DEVICE_RESCAN_SECONDS,
# a browser on battery never latches game boost, low-power drops both immediately, and SIGTERM restores.
scale = 0.2
focus.HOLD_SECONDS *= scale
focus.RESCAN_SECONDS *= scale
focus.PROFILE_RESCAN_SECONDS *= scale
focus.DEVICE_RESCAN_SECONDS = 10.0
prod_hold = focus.HOLD_SECONDS
boost = focus.BOOST
directory = f"{work}/session-windowed"
os.makedirs(directory)
calls = []
changed = threading.Condition()


def record(pid, value):
    with changed:
        calls.append((pid, value))
        changed.notify_all()


def wait_cond(pred, timeout=2.5):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if pred():
            return True
        time.sleep(0.02)
    return pred()


focus.uclampset = record
focus.user_pids = lambda uid: set()
requests = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
requests.bind(f"{directory}/.socket.sock")
requests.listen()
events = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
events.bind(f"{directory}/.socket2.sock")
events.listen()

state = {"pid": 20, "fullscreen": 0, "class": "steam_app_1091500", "cpu": 0, "rate": 1.2, "stop_tick": False}
with open(cpu_path, "w") as f:
    f.write("usage_usec 0\n")


def cpu_ticker():
    last = time.monotonic()
    while not state["stop_tick"]:
        time.sleep(0.02)
        now = time.monotonic()
        dt = now - last
        last = now
        state["cpu"] += int(state["rate"] * 1_000_000 * dt)
        tmp = f"{cpu_path}.tmp"
        with open(tmp, "w") as f:
            f.write(f"usage_usec {state['cpu']}\n")
        os.replace(tmp, cpu_path)


def answer():
    while True:
        connection, _ = requests.accept()
        with connection:
            connection.recv(64)
            connection.sendall(json.dumps({"pid": state["pid"], "fullscreen": state["fullscreen"], "class": state["class"]}).encode())


steps = {}


def drive():
    stream, _ = events.accept()
    try:
        steps["initial focus"] = wait_cond(lambda: (20, boost) in calls)
        # 1. Windowed CPU-only heavy app (~1.2 cores, effort_full=false) under the production timing ratio:
        #    two consecutive RESCAN_SECONDS samples complete before HOLD_SECONDS expires, so boost never drops.
        time.sleep(prod_hold + focus.RESCAN_SECONDS * 1.5)
        steps["windowed heavy cpu held"] = (20, 0) not in calls
        steps["cpu-only keeps gpu 2ms"] = open(idle_path).read().strip() == "2"

        # 2. Windowed 3D game (effort_full=true + cores_powered=true, ~0.55 cores): keeps boost AND raises GPU hold to 16 ms.
        with open(power_path, "w") as f:
            f.write("effort_full=true cores_powered=true host_hold=false\n")
        state["rate"] = 0.55
        steps["windowed 3d raises gpu hold"] = wait_cond(lambda: open(idle_path).read().strip() == "16")
        steps["windowed 3d stays boosted"] = (20, 0) not in calls

        # 3. Switching to low-power profile drops both CPU boost and GPU idle hold immediately.
        with open(profile_path, "w") as f:
            f.write("low-power\n")
        steps["low-power drops boost and gpu hold"] = wait_cond(
            lambda: (20, 0) in calls and open(idle_path).read().strip() == "2"
        )

        # 4. Switching to a focused browser on battery Balanced must NOT latch game boost or raise GPU idle hold.
        with open(profile_path, "w") as f:
            f.write("balanced\n")
        time.sleep(focus.PROFILE_RESCAN_SECONDS + 0.05)
        state["pid"] = 10
        state["class"] = "helium"
        stream.sendall(b"activewindowv2>>browser\n")
        steps["browser gets input boost"] = wait_cond(lambda: (10, boost) in calls)
        steps["browser drops after hold on battery"] = wait_cond(lambda: (10, 0) in calls)
        steps["browser keeps gpu 2ms on battery"] = open(idle_path).read().strip() == "2"

        # 5. Pending candidate (heavy_hits == 1) whose hold expires before the second sample must
        #    keep polling at RESCAN_SECONDS (0.2s), not fall back to DEVICE_RESCAN_SECONDS (10s).
        focus.HOLD_SECONDS = focus.RESCAN_SECONDS * 1.5
        state["pid"] = 20
        state["class"] = "steam_app_1091500"
        state["rate"] = 1.2
        with open(power_path, "w") as f:
            f.write("effort_full=false cores_powered=false host_hold=false\n")
        before_drop = calls.count((20, 0))
        before_boost = calls.count((20, boost))
        stream.sendall(b"activewindowv2>>pending-game\n")
        steps["pending candidate expires hold"] = wait_cond(lambda: calls.count((20, 0)) > before_drop, timeout=1.5)
        t_expired = time.monotonic()
        steps["pending candidate reboosts at short interval"] = wait_cond(
            lambda: calls.count((20, boost)) > before_boost + 1,
            timeout=1.5,
        ) and (time.monotonic() - t_expired) < 1.5
        focus.HOLD_SECONDS = prod_hold

        # 6. Active 3D game re-engages GPU idle hold so SIGTERM exercises finally: restore().
        with open(power_path, "w") as f:
            f.write("effort_full=true cores_powered=true host_hold=false\n")
        steps["balanced re-engages gpu hold"] = wait_cond(lambda: open(idle_path).read().strip() == "16")
    finally:
        state["stop_tick"] = True
        os.kill(os.getpid(), signal.SIGTERM)


threading.Thread(target=cpu_ticker, daemon=True).start()
threading.Thread(target=answer, daemon=True).start()
threading.Thread(target=drive, daemon=True).start()
focus.stop_on_signals()
try:
    assert focus.run(os.getuid(), directory)
except SystemExit:
    pass
for step, done in steps.items():
    assert done, f"{step}: calls={calls} idle={open(idle_path).read().strip()}"
assert len(steps) == 12, steps
assert open(idle_path).read().strip() == "2", "GPU idle hold restored on stop"
assert not os.path.exists(f"{work}/gpu-idle-state"), "state file cleaned up on stop"
PY
pass 'boosts windowed and fullscreen workloads, adapts GPU idle hold for 3D work, and respects low-power mode'

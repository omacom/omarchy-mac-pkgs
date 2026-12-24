#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

stage="$work/stage"
"$ROOT/install" "$stage"
unit="$stage/usr/lib/systemd/system/omarchy-mac-focus-boost.service"
[[ -x $stage/usr/bin/omarchy-mac-focus-boost && -f $unit ]] || fail 'stages the command and unit'
! grep -q '^ConditionFirmware=' "$unit" || fail 'the unit is generic across Apple Silicon Macs, not board-gated'
! grep -q '^Conflicts=' "$unit" || fail 'the unit does not declare stale service conflicts'
grep -Fxq 'ExecCondition=/usr/bin/omarchy-hw-apple-silicon' "$unit" || fail 'the unit stays behind the platform detector'
grep -Fxq 'ExecStopPost=-/usr/bin/omarchy-mac-focus-boost --recover' "$unit" || fail 'the unit runs crash recovery on stop'
grep -Fxq 'ProtectHome=read-only' "$unit" || fail 'the unit hardens home access'
grep -Fxq 'ProtectSystem=strict' "$unit" || fail 'the unit hardens filesystem access'
grep -Fxq 'ReadWritePaths=/sys /proc /run' "$unit" || fail 'the unit scopes writable paths'
grep -Fxq 'PrivateTmp=yes' "$unit" || fail 'the unit enables PrivateTmp'
grep -Fxq 'ProtectKernelModules=yes' "$unit" || fail 'the unit protects kernel modules'
grep -Fxq 'ProtectKernelLogs=yes' "$unit" || fail 'the unit protects kernel logs'
grep -Fxq 'LockPersonality=yes' "$unit" || fail 'the unit locks personality'
[[ -L ${unit%/*}/multi-user.target.wants/omarchy-mac-focus-boost.service ]] || fail 'the vendor wants link enables the unit'
if command -v systemd-analyze >/dev/null; then
  stub_systemd_boot_targets "$stage"
  printf '#!/bin/sh\nexit 0\n' >"$stage/usr/bin/omarchy-hw-apple-silicon"
  chmod +x "$stage/usr/bin/omarchy-hw-apple-silicon"
  if verify_out=$(systemd-analyze --root="$stage" verify --man=no /usr/lib/systemd/system/omarchy-mac-focus-boost.service 2>&1) && [[ -z $verify_out ]]; then
    pass 'stages hardened generic Apple Silicon QoS unit and systemd-analyze verifies it cleanly'
  else
    fail 'systemd-analyze verifies staged omarchy-mac-focus-boost.service' "$verify_out"
  fi
else
  pass 'stages hardened generic Apple Silicon QoS unit behind platform detector'
fi

python3 -B -I - "$ROOT/bin/omarchy-mac-focus-boost" "$work" <<'PY'
import ctypes
import errno
import importlib.machinery
import importlib.util
import os
import sys

bin_path, work = sys.argv[1], sys.argv[2]
loader = importlib.machinery.SourceFileLoader("focus", bin_path)
spec = importlib.util.spec_from_loader(loader.name, loader)
focus = importlib.util.module_from_spec(spec)
sys.modules["focus"] = focus
loader.exec_module(focus)

# ---------------------------------------------------------------------------
# 1. ctypes ABI struct layout, syscall wrapper (mocked libc; zero live syscalls),
#    and dynamic M1-M5 topology auto-discovery
# ---------------------------------------------------------------------------
assert ctypes.sizeof(focus.SchedAttr) == 56, ctypes.sizeof(focus.SchedAttr)
expected_offsets = {
    "size": 0,
    "sched_policy": 4,
    "sched_flags": 8,
    "sched_nice": 16,
    "sched_priority": 20,
    "sched_runtime": 24,
    "sched_deadline": 32,
    "sched_period": 40,
    "sched_util_min": 48,
    "sched_util_max": 52,
}
for fname, off in expected_offsets.items():
    actual = getattr(focus.SchedAttr, fname).offset
    assert actual == off, f"SchedAttr.{fname} offset {actual} != {off}"
assert ctypes.sizeof(focus.RLimit64) == 16, ctypes.sizeof(focus.RLimit64)
assert focus.UCLAMP_RESET == 0xFFFFFFFF
assert focus.SYSCALL_NUMBERS["aarch64"] == {
    "sched_setattr": 274,
    "sched_getattr": 275,
    "ioprio_set": 30,
    "ioprio_get": 31,
    "prlimit64": 261,
}
assert focus.SYSCALL_NUMBERS["x86_64"] == {
    "sched_setattr": 314,
    "sched_getattr": 315,
    "ioprio_set": 251,
    "ioprio_get": 252,
    "prlimit64": 302,
}
assert focus.ioprio_value(focus.IOPRIO_CLASS_IDLE, 0) == (3 << 13)
assert focus.ioprio_class(focus.ioprio_value(focus.IOPRIO_CLASS_BE, 7)) == focus.IOPRIO_CLASS_BE
assert focus.ioprio_data(focus.ioprio_value(focus.IOPRIO_CLASS_BE, 7)) == 7
assert not hasattr(focus.AffinityManager, "reset_cgroups_uclamp")

# Offline LinuxSyscallOps test with stubbed libc (zero live kernel syscalls).
class StubLibc:
    def __init__(self):
        self.calls = []
        self.fail_first_uclamp = False

    def syscall(self, nr, *args):
        nr_val = nr.value
        self.calls.append((nr_val, len(args)))
        if nr_val == 275:  # aarch64 sched_getattr
            attr_ptr = ctypes.cast(args[1], ctypes.POINTER(focus.SchedAttr))
            attr_ptr.contents.size = 56
            attr_ptr.contents.sched_policy = focus.SCHED_NORMAL
            attr_ptr.contents.sched_nice = -5
            attr_ptr.contents.sched_util_max = 1024
            return 0
        if nr_val == 274:  # aarch64 sched_setattr
            attr_ptr = ctypes.cast(args[1], ctypes.POINTER(focus.SchedAttr))
            if self.fail_first_uclamp and (attr_ptr.contents.sched_flags & focus.SCHED_FLAG_UTIL_CLAMP):
                self.fail_first_uclamp = False
                ctypes.set_errno(errno.EOPNOTSUPP)
                return -1
            return 0
        if nr_val == 31:  # aarch64 ioprio_get
            return focus.ioprio_value(focus.IOPRIO_CLASS_BE, 4)
        if nr_val == 30:  # aarch64 ioprio_set
            return 0
        ctypes.set_errno(errno.ENOSYS)
        return -1

stub_ops = focus.LinuxSyscallOps.__new__(focus.LinuxSyscallOps)
stub_ops.arch = "aarch64"
stub_ops.nrs = focus.SYSCALL_NUMBERS["aarch64"]
stub_ops._libc = StubLibc()

got = stub_ops.sched_getattr(1234)
assert got.size == 56 and got.sched_nice == -5 and got.sched_util_max == 1024
assert stub_ops.ioprio_get(1234) == focus.ioprio_value(focus.IOPRIO_CLASS_BE, 4)
stub_ops._libc.fail_first_uclamp = True
stub_ops.sched_setattr(
    1234,
    focus.SCHED_BATCH,
    10,
    0,
    focus.SCHED_FLAG_UTIL_CLAMP_MIN | focus.SCHED_FLAG_UTIL_CLAMP_MAX,
    focus.UCLAMP_RESET,
    352,
)
assert stub_ops._libc.calls.count((274, 3)) == 2, "EOPNOTSUPP uclamp must retry without uclamp flags"

# Dynamic M1-M5 topology auto-discovery (M4 Max, Air, Symmetric)
def make_topo_fixture(name, policies):
    base = f"{work}/topo-{name}"
    cf = f"{base}/cpufreq"
    cr = f"{base}/cpu"
    for pnum, cpus, cap in policies:
        pdir = f"{cf}/policy{pnum}"
        os.makedirs(pdir, exist_ok=True)
        with open(f"{pdir}/related_cpus", "w") as f:
            f.write(" ".join(str(c) for c in cpus) + "\n")
        for c in cpus:
            cdir = f"{cr}/cpu{c}"
            os.makedirs(cdir, exist_ok=True)
            with open(f"{cdir}/cpu_capacity", "w") as f:
                f.write(f"{cap}\n")
    return focus.discover_topology(cpufreq_root=cf, cpu_root=cr)

t_max = make_topo_fixture("m4max", [
    (0, [0, 1, 2, 3], 383),
    (4, [4, 5, 6, 7, 8], 1024),
    (10, [10, 11, 12, 13, 14], 1024),
])
assert t_max.asymmetric is True
assert t_max.e_cpus == {0, 1, 2, 3}
assert t_max.e_cap == 383
assert t_max.tier3_uclamp_max == 352
assert t_max.tier3_uclamp_max_pct == "34.38"
assert t_max.solo_cluster == {10, 11, 12, 13, 14}
assert t_max.solo_cpu == 10
assert t_max.other_p_cpus == {4, 5, 6, 7, 8}
assert t_max.all_p_cpus == {4, 5, 6, 7, 8, 10, 11, 12, 13, 14}
assert t_max.default_boost == 819
assert t_max.stage1_min_boost == 512
assert focus.compositor_active_uclamp_min(t_max) == 384, focus.compositor_active_uclamp_min(t_max)

t_air = make_topo_fixture("air", [
    (0, [0, 1, 2, 3], 290),
    (4, [4, 5, 6, 7], 1024),
])
assert t_air.asymmetric is True
assert t_air.e_cpus == {0, 1, 2, 3}
assert t_air.e_cap == 290
assert t_air.tier3_uclamp_max == 266
assert t_air.tier3_uclamp_max_pct == "25.98"
assert t_air.solo_cpu is None
assert t_air.solo_cluster == set()
assert t_air.all_p_cpus == {4, 5, 6, 7}
assert focus.compositor_active_uclamp_min(t_air) == 291, focus.compositor_active_uclamp_min(t_air)

t_m1 = make_topo_fixture("m1", [
    (0, [0, 1, 2, 3], 460),
    (4, [4, 5, 6, 7], 1024),
])
assert t_m1.asymmetric is True and t_m1.e_cap == 460
assert focus.compositor_active_uclamp_min(t_m1) == 461, focus.compositor_active_uclamp_min(t_m1)

t_m2 = make_topo_fixture("m2", [
    (0, [0, 1, 2, 3], 523),
    (4, [4, 5, 6, 7], 1024),
])
assert t_m2.asymmetric is True and t_m2.e_cap == 523
assert focus.compositor_active_uclamp_min(t_m2) == 524, focus.compositor_active_uclamp_min(t_m2)

t_sym = make_topo_fixture("sym", [
    (0, [0, 1, 2, 3], 1024),
    (4, [4, 5, 6, 7], 1024),
])
assert t_sym.asymmetric is False
assert t_sym.e_cpus == set()
assert t_sym.solo_cpu is None
assert t_sym.tier3_uclamp_max == 1024
assert t_sym.tier3_uclamp_max_pct == "max"
assert focus.compositor_active_uclamp_min(t_sym) == 512, focus.compositor_active_uclamp_min(t_sym)
PY
pass 'verifies ctypes ABI layout, mocked LinuxSyscallOps, and M4 Max / Air / symmetric topology discovery'

python3 -B -I - "$ROOT/bin/omarchy-mac-focus-boost" "$work" <<'PY'
import errno
import importlib.machinery
import importlib.util
import json
import os
import shutil
import sys
import time

bin_path, work = sys.argv[1], sys.argv[2]
loader = importlib.machinery.SourceFileLoader("focus", bin_path)
spec = importlib.util.spec_from_loader(loader.name, loader)
focus = importlib.util.module_from_spec(spec)
sys.modules["focus"] = focus
loader.exec_module(focus)


def isolate_paths(root):
    os.makedirs(root, exist_ok=True)
    focus.SESSION_SOCKETS = f"{root}/run/user/*/hypr/*/.socket2.sock"
    focus.CGROUP_ROOT = f"{root}/cg"
    focus.PROC_ROOT = f"{root}/proc"
    focus.CPUFREQ_ROOT = f"{root}/cpufreq"
    focus.CPU_ROOT = f"{root}/cpu"
    focus.INPUT_LIST = f"{root}/input-devices"
    focus.INPUT_ROOT = f"{root}/input"
    focus.POWER_SUPPLY_GLOB = f"{root}/power_supply/*"
    focus.PLATFORM_PROFILE_GLOB = f"{root}/platform-profile/*/profile"
    focus.ACPI_PLATFORM_PROFILE = f"{root}/acpi-profile"
    focus.GPU_IDLE_GLOB = f"{root}/gpu/*.gpu/idle_off_delay_ms"
    focus.GPU_POWER_DEBUG = f"{root}/g17-power"
    focus.SCHED_BORE_PATH = f"{root}/sched_bore"
    focus.STATE_FILE = f"{root}/state.json"
    focus.WQ_CPUMASK = f"{root}/wq-cpumask"
    focus.PW_DUMP_BIN = "/nonexistent-pw-dump"


class FakeSyscallOps(focus.SyscallOps):
    def __init__(self, all_cpus, ioprio_idle_eperm=False):
        self.all_cpus = set(all_cpus)
        self.ioprio_idle_eperm = ioprio_idle_eperm
        self.attrs = {}
        self.user_defined = {}
        self.ioprios = {}
        self.affinities = {}
        self.rlimits = {}
        self.calls = []

    def seed_tid(self, tid, policy=focus.SCHED_NORMAL, nice=0, priority=0, umin=0, umax=1024, ioprio=0, affinity=None):
        a = focus.SchedAttr()
        a.size = 56
        a.sched_policy = policy
        a.sched_nice = nice
        a.sched_priority = priority
        a.sched_util_min = umin
        a.sched_util_max = umax
        self.attrs[tid] = a
        self.user_defined[tid] = [False, False]
        self.ioprios[tid] = ioprio
        self.affinities[tid] = set(self.all_cpus if affinity is None else affinity)

    def sched_getattr(self, tid):
        if tid not in self.attrs:
            self.seed_tid(tid)
        a = self.attrs[tid]
        copy = focus.SchedAttr()
        copy.size = 56
        copy.sched_policy = a.sched_policy
        copy.sched_flags = a.sched_flags
        copy.sched_nice = a.sched_nice
        copy.sched_priority = a.sched_priority
        copy.sched_util_min = a.sched_util_min
        copy.sched_util_max = a.sched_util_max
        return copy

    def sched_setattr(self, tid, policy, nice, priority, flags, util_min, util_max):
        if tid not in self.attrs:
            self.seed_tid(tid)
        a = self.attrs[tid]
        if not (flags & focus.SCHED_FLAG_KEEP_POLICY):
            a.sched_policy = policy
        if not (flags & focus.SCHED_FLAG_KEEP_PARAMS):
            a.sched_nice = nice
            a.sched_priority = priority
        a.sched_flags = flags
        if flags & focus.SCHED_FLAG_UTIL_CLAMP_MIN:
            if util_min == focus.UCLAMP_RESET:
                a.sched_util_min = 0
                self.user_defined[tid][0] = False
            else:
                a.sched_util_min = util_min
                self.user_defined[tid][0] = True
        if flags & focus.SCHED_FLAG_UTIL_CLAMP_MAX:
            if util_max == focus.UCLAMP_RESET:
                a.sched_util_max = 1024
                self.user_defined[tid][1] = False
            else:
                a.sched_util_max = util_max
                self.user_defined[tid][1] = True
        self.calls.append(("sched_setattr", tid, a.sched_policy, a.sched_nice, a.sched_priority, flags, util_min, util_max))

    def ioprio_get(self, tid):
        return self.ioprios.get(tid, 0)

    def ioprio_set(self, tid, ioprio):
        if self.ioprio_idle_eperm and focus.ioprio_class(ioprio) == focus.IOPRIO_CLASS_IDLE:
            raise OSError(errno.EPERM, "Operation not permitted")
        self.ioprios[tid] = ioprio
        self.calls.append(("ioprio_set", tid, focus.ioprio_class(ioprio), focus.ioprio_data(ioprio)))

    def prlimit64(self, pid, resource, new_limit=None):
        old = self.rlimits.get((pid, resource), (focus.RLIM_INFINITY, focus.RLIM_INFINITY))
        if new_limit is not None:
            self.rlimits[(pid, resource)] = (int(new_limit[0]), int(new_limit[1]))
        return old

    def sched_getaffinity(self, tid):
        return set(self.affinities.get(tid, self.all_cpus))

    def sched_setaffinity(self, tid, cpus):
        self.affinities[tid] = set(cpus)
        self.calls.append(("sched_setaffinity", tid, sorted(cpus)))


iso = f"{work}/sec2"
isolate_paths(iso)
uid = os.getuid()
cg_root = focus.CGROUP_ROOT
proc_root = focus.PROC_ROOT

user_base = f"/user.slice/user-{uid}.slice/user@{uid}.service"
app_slice = f"{user_base}/app.slice"
sess_slice = f"{user_base}/session.slice"

def mk_scope(rel_path, pids=(), uclamp_max="max", cpu_weight="100", io_weight="100", mem_low="0", cpu_usec=0, cpuset_eff=None):
    full = f"{cg_root}{rel_path}"
    os.makedirs(full, exist_ok=True)
    with open(f"{full}/cgroup.procs", "w") as f:
        f.write("\n".join(str(p) for p in pids) + ("\n" if pids else ""))
    with open(f"{full}/cpu.uclamp.max", "w") as f:
        f.write(f"{uclamp_max}\n")
    with open(f"{full}/cpu.weight", "w") as f:
        f.write(f"{cpu_weight}\n")
    with open(f"{full}/io.weight", "w") as f:
        f.write(f"{io_weight}\n")
    with open(f"{full}/memory.low", "w") as f:
        f.write(f"{mem_low}\n")
    with open(f"{full}/cpu.stat", "w") as f:
        f.write(f"usage_usec {cpu_usec}\n")
    if cpuset_eff is not None:
        with open(f"{full}/cpuset.cpus.effective", "w") as f:
            f.write(f"{cpuset_eff}\n")

def mk_proc(pid, ppid, comm, cg_rel, owner_uid=None, tids=None, starttime=100, ticks=0):
    owner = uid if owner_uid is None else owner_uid
    pdir = f"{proc_root}/{pid}"
    os.makedirs(f"{pdir}/task", exist_ok=True)
    with open(f"{pdir}/status", "w") as f:
        f.write(f"Name:\t{comm}\nTgid:\t{pid}\nPPid:\t{ppid}\nUid:\t{owner}\t{owner}\t{owner}\t{owner}\n")
    with open(f"{pdir}/comm", "w") as f:
        f.write(f"{comm}\n")
    with open(f"{pdir}/cgroup", "w") as f:
        f.write(f"0::{cg_rel}\n")
    stat_fields = ["S", str(ppid), "1", "1", "0", "0", "0", "0", "0", "0", "0", str(ticks), "0", "0", "0", "20", "0", "1", "0", str(starttime)]
    with open(f"{pdir}/stat", "w") as f:
        f.write(f"{pid} ({comm}) " + " ".join(stat_fields) + "\n")
    for tid in (tids or [pid]):
        tdir = f"{pdir}/task/{tid}"
        os.makedirs(tdir, exist_ok=True)
        with open(f"{tdir}/stat", "w") as f:
            f.write(f"{tid} ({comm}) " + " ".join(stat_fields) + "\n")

mk_scope("/user.slice", mem_low="805306368", cpuset_eff="0-13")
mk_scope(f"/user.slice/user-{uid}.slice", mem_low="805306368")
mk_scope(user_base, mem_low="805306368")
mk_scope(sess_slice, pids=(100, 101, 102, 103, 104, 500, 501), mem_low="805306368")
mk_scope(app_slice, mem_low="0")

sc_browser = f"{app_slice}/app-helium-a1b2.scope"
sc_spotify = f"{app_slice}/app-flatpak-com.spotify.Client-1234.scope"
sc_build = f"{app_slice}/app-kitty-9999.scope"
sc_idle_bg = f"{app_slice}/app-notes-8888.scope"

mk_scope(sc_browser, pids=(200, 201), mem_low="134217728")
mk_scope(sc_spotify, pids=(300,))
mk_scope(sc_build, pids=(400, 401), cpu_usec=0)
mk_scope(sc_idle_bg, pids=(600,), cpu_usec=0)

mk_proc(100, 1, "Hyprland", sess_slice)
mk_proc(101, 1, "pipewire", sess_slice)
mk_proc(102, 1, "wireplumber", sess_slice)
mk_proc(103, 1, "speakerguardd", sess_slice)
mk_proc(104, 1, "dbus-broker", sess_slice)
mk_proc(105, 1, "FEXServer", f"{user_base}/background.slice/fex.service")
mk_proc(500, 100, "shared-app", sess_slice)
mk_proc(501, 500, "shared-worker", sess_slice)
mk_proc(200, 1, "helium", sc_browser, tids=[200, 202])
mk_proc(201, 200, "helium-gpu", sc_browser, tids=[201])
mk_proc(300, 1, "spotify", sc_spotify, tids=[300, 302, 303, 304, 305])
mk_proc(400, 1, "kitty", sc_build, tids=[400])
mk_proc(401, 400, "cc1", sc_build, tids=[401, 402])
mk_proc(600, 1, "notes", sc_idle_bg, tids=[600])

topo = focus.Topology(
    all_cpus=set(range(14)),
    p_policies=[],
    e_policies=[],
    solo_cpu=9,
    solo_cluster={9, 10, 11, 12, 13},
    other_cpus=set(range(9)),
    other_p_cpus={4, 5, 6, 7, 8},
    all_p_cpus={4, 5, 6, 7, 8, 9, 10, 11, 12, 13},
    e_cpus={0, 1, 2, 3},
    e_cap=383,
    max_cap=1024,
    asymmetric=True,
    tier3_uclamp_max=352,
    tier3_uclamp_max_pct="34.38",
    default_boost=819,
    stage1_min_boost=512,
)

ops = FakeSyscallOps(topo.all_cpus, ioprio_idle_eperm=True)
ops.seed_tid(300, policy=focus.SCHED_NORMAL, nice=0)
ops.seed_tid(302, policy=focus.SCHED_RR, nice=0, priority=20, umin=1024, umax=1024)
ops.seed_tid(303, policy=focus.SCHED_FIFO, nice=0, priority=30, umin=1024, umax=1024)
ops.seed_tid(304, policy=focus.SCHED_DEADLINE, nice=0, priority=0, umin=1024, umax=1024)
ops.seed_tid(305, policy=focus.SCHED_IDLE, nice=0, priority=0, umin=0, umax=1024)
ops.seed_tid(101, policy=focus.SCHED_FIFO, nice=0, priority=88, umin=1024, umax=1024)
ops.seed_tid(200, policy=focus.SCHED_NORMAL, nice=0, umin=500, umax=1024)

# Startup _reset_user_uclamp: skips RT/DEADLINE/IDLE (PipeWire 101, Spotify 302..305), resets CFS via UCLAMP_RESET
ops.calls.clear()
focus._reset_user_uclamp(uid, ops)
touched_reset = {c[1] for c in ops.calls if c[0] == "sched_setattr"}
for rt_tid in (101, 302, 303, 304, 305):
    assert rt_tid not in touched_reset, f"non-CFS tid {rt_tid} must never be touched by _reset_user_uclamp"
assert ops.attrs[101].sched_util_min == 1024
assert ops.attrs[302].sched_util_min == 1024
assert ops.attrs[200].sched_util_min == 0 and ops.user_defined[200] == [False, False]
reset_200 = [c for c in ops.calls if c[0] == "sched_setattr" and c[1] == 200]
assert reset_200 and reset_200[-1][6] == focus.UCLAMP_RESET and reset_200[-1][7] == focus.UCLAMP_RESET

# PipeWire monitor: Flatpak client uses pipewire.sec.pid=300 while application.process.id=2 (inner NS)
pw = focus.PipeWireMonitor(uid)
pw_payload = json.dumps([
    {
        "id": 10,
        "type": "PipeWire:Interface:Client",
        "info": {"props": {"pipewire.sec.pid": 300, "application.process.id": 2}},
    },
    {
        "id": 20,
        "type": "PipeWire:Interface:Node",
        "info": {
            "state": "running",
            "props": {
                "media.class": "Stream/Output/Audio",
                "client.id": 10,
                "node.name": "spotify-out",
                "application.process.id": 2,
            },
        },
    },
    {
        "id": 21,
        "type": "PipeWire:Interface:Node",
        "info": {
            "state": "running",
            "props": {
                "media.class": "Stream/Output/Audio",
                "client.id": 10,
                "node.name": "effect_output.j616-convolver",
            },
        },
    },
]).encode()
assert pw.feed(pw_payload) is True
assert 21 not in pw.streams, "internal DSP node must be ignored"
active_audio = pw.active_audio_pids(10.0, focus.owned)
assert active_audio == {300}, f"pipewire.sec.pid must resolve Flatpak host PID: {active_audio}"

monitors = [{"id": 0, "activeWorkspace": {"id": 1}, "specialWorkspace": {"id": 0}}]
clients = [
    {"address": "0x1001", "mapped": True, "hidden": False, "pinned": False, "pid": 200, "workspace": {"id": 1}, "fullscreen": 0, "class": "helium"},
    {"address": "0x1002", "mapped": True, "hidden": False, "pinned": False, "pid": 200, "workspace": {"id": 4}, "fullscreen": 0, "class": "helium"},
    {"address": "0x2001", "mapped": True, "hidden": False, "pinned": False, "pid": 300, "workspace": {"id": 3}, "fullscreen": 0, "class": "spotify"},
    {"address": "0x3001", "mapped": True, "hidden": False, "pinned": False, "pid": 400, "workspace": {"id": 4}, "fullscreen": 0, "class": "kitty"},
    {"address": "0x4001", "mapped": True, "hidden": False, "pinned": False, "pid": 500, "workspace": {"id": 5}, "fullscreen": 0, "class": "shared"},
    {"address": "0x5001", "mapped": True, "hidden": False, "pinned": False, "pid": 600, "workspace": {"id": 6}, "fullscreen": 0, "class": "notes"},
]
active_win = {"address": "0x1001", "pid": 200, "fullscreen": 0, "class": "helium"}

snap = focus.scan_user_procs(uid)
groups, wcache, tier0 = focus.classify_apps(
    monitors, clients, active_win, snap, active_audio, uid, self_pid=os.getpid()
)

for p in (100, 101, 102, 103, 104, 105):
    assert p in tier0, f"Tier-0 pid {p} missing from shield"
g_browser = wcache["1001"]
assert g_browser is wcache["1002"] and g_browser.tier == 1
g_spotify = wcache["2001"]
assert g_spotify.tier == 2 and g_spotify.has_audio is True
g_shared = wcache["4001"]
assert g_shared.tier == 3 and g_shared.dedicated_scopes == () and g_shared.writable_scopes == () and g_shared.member_pids == set()
g_build = wcache["3001"]
assert g_build.tier == 3 and g_build.writable_scopes == (sc_build,)
assert {400, 401}.issubset(g_build.member_pids)

store = focus.StateStore()
aff_mgr = focus.AffinityManager(ops, topo, state_store=store)
mem_ctrl = focus.MemoryLowController(uid, state_store=store)
enf = focus.QosEnforcer(uid, ops, topo, aff_mgr, mem_ctrl, state_store=store)

# Stock Omarchy: app.slice memory.low == 0 -> must NOT touch sc_browser/memory.low
t0 = 100.0
t3_now = enf.reconcile(groups, wcache, tier0, t0, tier1_boost=819)
assert t3_now == [], "Tier-3 demotion must wait for 1.5 s grace timer"
assert open(f"{cg_root}{sc_browser}/cpu.weight").read().strip() == "200"
assert open(f"{cg_root}{sc_browser}/io.weight").read().strip() == "200"
assert open(f"{cg_root}{sc_browser}/memory.low").read().strip() == "134217728"
assert open(f"{cg_root}{sc_build}/cpu.uclamp.max").read().strip() == "max"
assert ops.attrs[200].sched_util_min == 819

# Finding #5: simulate rtkit promoting TID 402 from SCHED_NORMAL to SCHED_RR BEFORE Tier-3 demotion engages!
ops.seed_tid(402, policy=focus.SCHED_NORMAL, nice=0)
enf._capture_tid(402, tgid=401)
ops.attrs[402].sched_policy = focus.SCHED_RR
ops.attrs[402].sched_priority = 25
ops.attrs[402].sched_util_min = 1024

# After 1.6 s: Tier 3 engages for sc_build (hidden kitty terminal) and sc_idle_bg (hidden GUI notes);
# TID 401 demotes to SCHED_NORMAL/nice 10, rtkit-promoted TID 402 stays SCHED_RR!
# On AC, hidden terminal sc_build stays work-conserving (uclamp_max="max" / 1024) so background builds
# keep using idle P-cores, while hidden GUI app sc_idle_bg caps to 34.38% when foreground_busy=True.
t1 = 101.6
t3_now = enf.reconcile(groups, wcache, tier0, t1, tier1_boost=819, foreground_busy=True, on_ac=True)
assert any(g.key == g_build.key for g in t3_now)
assert open(f"{cg_root}{sc_build}/cpu.uclamp.max").read().strip() == "max", "hidden terminal on AC skips cpu.uclamp.max"
assert open(f"{cg_root}{sc_build}/cpu.weight").read().strip() == "20"
assert open(f"{cg_root}{sc_build}/io.weight").read().strip() == "20"
assert ops.attrs[401].sched_policy == focus.SCHED_NORMAL and ops.attrs[401].sched_nice == 10
assert ops.attrs[401].sched_util_max == 1024
assert ops.attrs[402].sched_policy == focus.SCHED_RR and ops.attrs[402].sched_priority == 25 and ops.attrs[402].sched_util_min == 1024
assert focus.ioprio_class(ops.ioprios[401]) == focus.IOPRIO_CLASS_BE and focus.ioprio_data(ops.ioprios[401]) == 7

# sc_idle_bg (hidden GUI app, pure CFS) gets scope cpu.uclamp.max="34.38" when foreground is busy,
# and releases back to "max" when foreground is idle on AC!
assert open(f"{cg_root}{sc_idle_bg}/cpu.uclamp.max").read().strip() == "34.38"
enf.reconcile(groups, wcache, tier0, 101.65, tier1_boost=819, foreground_busy=False, on_ac=True)
assert open(f"{cg_root}{sc_idle_bg}/cpu.uclamp.max").read().strip() == "max", "idle foreground on AC keeps Tier-3 GUI uncapped"

# On battery, sc_build with RT member 402 STILL skips scope cpu.uclamp.max (Finding #6),
# while CFS TID 401 gets 352; once 402 demotes back to CFS, sc_build gets cpu.uclamp.max="34.38"!
enf.reconcile(groups, wcache, tier0, 101.68, tier1_boost=819, foreground_busy=False, on_ac=False)
assert open(f"{cg_root}{sc_build}/cpu.uclamp.max").read().strip() == "max", "scope with RT member skips cpu.uclamp.max"
assert ops.attrs[401].sched_util_max == 352
ops.seed_tid(402, policy=focus.SCHED_NORMAL, nice=0)
enf.reconcile(groups, wcache, tier0, 101.7, tier1_boost=819, foreground_busy=False, on_ac=False)
assert open(f"{cg_root}{sc_build}/cpu.uclamp.max").read().strip() == "34.38"
assert ops.attrs[402].sched_policy == focus.SCHED_NORMAL and ops.attrs[402].sched_nice == 10
# Restore sc_idle_bg to busy foreground on AC for subsequent checks
enf.reconcile(groups, wcache, tier0, 101.75, tier1_boost=819, foreground_busy=True, on_ac=True)

# Spotify transitions from audio -> idle -> Tier 3 after grace:
# Finding #6: sc_spotify has RT/DEADLINE threads (302, 303, 304) so sc_spotify/cpu.uclamp.max MUST stay "max"!
# Finding #4: RT/DEADLINE/IDLE threads 302..305 are NEVER touched!
pw.feed(json.dumps([
    {
        "id": 20,
        "type": "PipeWire:Interface:Node",
        "info": {"state": "idle", "props": {"media.class": "Stream/Output/Audio", "client.id": 10, "node.name": "spotify-out"}},
    }
]).encode())
assert pw.active_audio_pids(t1, focus.owned) == set()
groups2, wcache2, tier0_2 = focus.classify_apps(monitors, clients, active_win, snap, set(), uid, self_pid=os.getpid())
assert wcache2["2001"].tier == 3
enf.reconcile(groups2, wcache2, tier0_2, 102.0, tier1_boost=819)
assert open(f"{cg_root}{sc_spotify}/cpu.uclamp.max").read().strip() == "max"
ops.calls.clear()
enf.reconcile(groups2, wcache2, tier0_2, 103.6, tier1_boost=819)
assert open(f"{cg_root}{sc_spotify}/cpu.uclamp.max").read().strip() == "max", "RT/DEADLINE members skip scope cpu.uclamp.max"
assert open(f"{cg_root}{sc_spotify}/cpu.weight").read().strip() == "20"
assert open(f"{cg_root}{sc_spotify}/io.weight").read().strip() == "20"
assert ops.attrs[300].sched_policy == focus.SCHED_NORMAL and ops.attrs[300].sched_nice == 10 and ops.attrs[300].sched_util_max == 352
assert ops.attrs[302].sched_policy == focus.SCHED_RR and ops.attrs[302].sched_priority == 20 and ops.attrs[302].sched_util_min == 1024
assert ops.attrs[303].sched_policy == focus.SCHED_FIFO and ops.attrs[303].sched_priority == 30 and ops.attrs[303].sched_util_min == 1024
assert ops.attrs[304].sched_policy == focus.SCHED_DEADLINE and ops.attrs[304].sched_util_min == 1024
assert ops.attrs[305].sched_policy == focus.SCHED_IDLE
assert not any(c[1] in (302, 303, 304, 305) for c in ops.calls), "RT/DEADLINE/IDLE threads must never receive syscalls"

# Tier-1 boost on Spotify MUST ALSO skip RT/DEADLINE/IDLE threads 302..305!
ops.calls.clear()
enf._apply_tid_tier1(302, 819, tgid=300)
enf._apply_tid_tier1(303, 819, tgid=300)
enf._apply_tid_tier1(304, 819, tgid=300)
enf._apply_tid_tier1(305, 819, tgid=300)
assert ops.calls == [], f"Tier-1 boost must skip non-CFS threads: {ops.calls}"

# Finding #7: overlapping PID-keyed groups (hidden launcher pid 710 -> focused child pid 711)
other_cg = f"{user_base}/other.slice"
mk_scope(other_cg, pids=(710, 711))
mk_proc(710, 1, "launcher", other_cg, tids=[710])
mk_proc(711, 710, "focused-child", other_cg, tids=[711])
ops.seed_tid(710, policy=focus.SCHED_NORMAL)
ops.seed_tid(711, policy=focus.SCHED_NORMAL)
snap_ov = focus.scan_user_procs(uid)
ov_clients = [
    {"address": "0x7100", "mapped": True, "hidden": False, "pinned": False, "pid": 710, "workspace": {"id": 4}, "fullscreen": 0, "class": "launcher"},
    {"address": "0x7110", "mapped": True, "hidden": False, "pinned": False, "pid": 711, "workspace": {"id": 1}, "fullscreen": 0, "class": "child"},
]
ov_active = {"address": "0x7110", "pid": 711, "fullscreen": 0, "class": "child"}
ov_groups, ov_wcache, ov_t0 = focus.classify_apps(monitors, ov_clients, ov_active, snap_ov, set(), uid, self_pid=os.getpid())
assert ov_wcache["7110"].tier == 1 and 711 in ov_wcache["7110"].member_pids
assert ov_wcache["7100"].tier == 3 and 711 not in ov_wcache["7100"].member_pids, "focused child must not belong to hidden launcher's Tier-3 group"
enf_ov = focus.QosEnforcer(uid, ops, topo, focus.AffinityManager(ops, topo), focus.MemoryLowController(uid))
enf_ov.reconcile(ov_groups, ov_wcache, ov_t0, 10.0, tier1_boost=819)
enf_ov.reconcile(ov_groups, ov_wcache, ov_t0, 12.0, tier1_boost=819)
assert ops.attrs[711].sched_policy == focus.SCHED_NORMAL and ops.attrs[711].sched_util_min == 819
assert ops.attrs[710].sched_policy == focus.SCHED_NORMAL and ops.attrs[710].sched_nice == 10
enf_ov.restore_all()

# ---------------------------------------------------------------------------
# 3. memory.low ancestor guard + restores original non-zero value + rejects non-user_base
# ---------------------------------------------------------------------------
assert mem_ctrl.compute_budget("/user.slice/app.slice/app-fake-1.scope") == 0, "non-user_base hierarchy must be rejected"
with open(f"{cg_root}{app_slice}/memory.low", "w") as f:
    f.write("2147483648\n")
assert mem_ctrl.compute_budget(sc_browser) == 0, "equal ancestor and session.slice must yield 0 surplus"

for p in ("/user.slice", f"/user.slice/user-{uid}.slice", user_base):
    with open(f"{cg_root}{p}/memory.low", "w") as f:
        f.write(f"{805306368 + 2147483648}\n")
assert mem_ctrl.compute_budget(sc_browser) == 2147483648

write_log = []
orig_write_low = mem_ctrl._write_low
def spy_write_low(scope, value):
    write_log.append((scope, str(value)))
    return orig_write_low(scope, value)
mem_ctrl._write_low = spy_write_low

mem_ctrl.set_focused_scope(sc_browser, low_power=False)
mem_ctrl.set_focused_scope(sc_build, low_power=False)
assert open(f"{cg_root}{sc_browser}/memory.low").read().strip() == "134217728", "must restore original non-zero memory.low"
assert open(f"{cg_root}{sc_build}/memory.low").read().strip() == "2147483648"
mem_ctrl.restore()
assert open(f"{cg_root}{sc_build}/memory.low").read().strip() == "0"
mem_ctrl._write_low = orig_write_low

# ---------------------------------------------------------------------------
# 4. Contention-aware E-core guard + AffinityManager precedence + Finding #2 inheritance fix
# ---------------------------------------------------------------------------
t3_groups = [g_build, wcache2["5001"]]
enf.update_contention_guard(t3_groups, snap, 200.0, tier1_busy_or_input_hold=True, p_gov_perf=False)
assert enf.contention_active is False
with open(f"{cg_root}{sc_build}/cpu.stat", "w") as f:
    f.write("usage_usec 3500000\n")
enf.update_contention_guard(t3_groups, snap, 201.0, tier1_busy_or_input_hold=True, p_gov_perf=False)
assert enf.contention_active is False and enf.contention_enter_hits == 1
with open(f"{cg_root}{sc_build}/cpu.stat", "w") as f:
    f.write("usage_usec 7000000\n")
enf.update_contention_guard(t3_groups, snap, 202.0, tier1_busy_or_input_hold=True, p_gov_perf=False)
assert enf.contention_active is True
assert ops.affinities[401] == {0, 1, 2, 3}
assert ops.affinities[600] == topo.all_cpus

aff_mgr.set_layer(focus.AFF_GAMEBOOST_SOLO, {401: {0, 1}})
assert ops.affinities[401] == {0, 1}
aff_mgr.clear_layer(focus.AFF_GAMEBOOST_SOLO)
assert ops.affinities[401] == {0, 1, 2, 3}

# Finding #2: Affinity mask inheritance leak tests (solo mode + Tier-3 E-core guard)
mk_proc(810, 1, "game-main", sc_browser, tids=[810, 811])
ops.seed_tid(810, affinity=topo.all_cpus)
aff_mgr.set_layer(focus.AFF_GAMEBOOST_SOLO, {810: {topo.solo_cpu}}, tid_tgids={810: 810})
assert ops.affinities[810] == {topo.solo_cpu}
# Thread 811 spawns while 810 is pinned to solo_cpu and inherits {solo_cpu} from Linux clone()!
ops.seed_tid(811, affinity={topo.solo_cpu})
aff_mgr.set_layer(focus.AFF_GAMEBOOST_SOLO, {810: {topo.solo_cpu}, 811: topo.other_p_cpus}, tid_tgids={810: 810, 811: 810})
assert ops.affinities[811] == topo.other_p_cpus
aff_mgr.clear_layer(focus.AFF_GAMEBOOST_SOLO)
assert ops.affinities[810] == topo.all_cpus
assert ops.affinities[811] == topo.all_cpus, f"new thread spawned in solo mode leaked solo mask: {ops.affinities[811]}"

# Tier-3 E-core guard inheritance: child process 821 (ppid=401) + orphan child 822 (ppid=1, cgroup cpuset) inherit e_cpus
mk_proc(821, 401, "cc1-child", sc_build, tids=[821])
mk_proc(822, 1, "orphan-build", sc_build, tids=[822])
ops.seed_tid(821, affinity=topo.e_cpus)
ops.seed_tid(822, affinity=topo.e_cpus)
aff_mgr.set_layer(focus.AFF_TIER3_GUARD, {401: topo.e_cpus, 821: topo.e_cpus, 822: topo.e_cpus}, tid_tgids={401: 401, 821: 821, 822: 822})
assert ops.affinities[821] == topo.e_cpus and ops.affinities[822] == topo.e_cpus
aff_mgr.clear_tids_in_layer(focus.AFF_TIER3_GUARD, {821, 822})
assert ops.affinities[821] == topo.all_cpus, f"child spawned under Tier-3 guard leaked e_cpus: {ops.affinities[821]}"
assert ops.affinities[822] == topo.all_cpus, f"orphan spawned under Tier-3 guard leaked e_cpus: {ops.affinities[822]}"

# 3-tick exit hysteresis when Tier 1 goes idle
for idx, ts in enumerate((203.0, 204.0, 205.0), start=1):
    with open(f"{cg_root}{sc_build}/cpu.stat", "w") as f:
        f.write(f"usage_usec {7000000 + idx * 3500000}\n")
    enf.update_contention_guard(t3_groups, snap, ts, tier1_busy_or_input_hold=False, p_gov_perf=False)
    if idx < 3:
        assert enf.contention_active is True
    else:
        assert enf.contention_active is False
        assert ops.affinities[401] == topo.all_cpus

# Instant fast-path promotion (< 5 ms)
with open(f"{cg_root}{sc_build}/cpu.stat", "w") as f:
    f.write("usage_usec 21000000\n")
enf.update_contention_guard(t3_groups, snap, 206.0, tier1_busy_or_input_hold=True, p_gov_perf=False)
with open(f"{cg_root}{sc_build}/cpu.stat", "w") as f:
    f.write("usage_usec 24500000\n")
enf.update_contention_guard(t3_groups, snap, 207.0, tier1_busy_or_input_hold=True, p_gov_perf=False)
assert ops.affinities[401] == {0, 1, 2, 3}
t_start = time.monotonic()
ok = enf.promote_fast("0x3001", 819, low_power=False)
elapsed_ms = (time.monotonic() - t_start) * 1000.0
assert ok is True and elapsed_ms < 5.0
assert ops.affinities[401] == topo.all_cpus
assert ops.attrs[401].sched_policy == focus.SCHED_NORMAL and ops.attrs[401].sched_nice == 0
assert ops.attrs[401].sched_util_min == 819 and ops.attrs[401].sched_util_max == 1024
assert open(f"{cg_root}{sc_build}/cpu.uclamp.max").read().strip() == "max"
assert open(f"{cg_root}{sc_build}/cpu.weight").read().strip() == "200"

# Orphan TID with reused starttime must NOT be touched on reconcile
mk_proc(600, 1, "reused-proc", sc_idle_bg, tids=[600], starttime=99999)
ops.calls.clear()
groups_no600 = {k: v for k, v in groups2.items() if 600 not in v.member_pids}
enf.reconcile(groups_no600, wcache2, tier0_2, 210.0, tier1_boost=819)
assert not any(c[1] == 600 for c in ops.calls), f"reused orphan TID 600 must not be touched: {ops.calls}"
mk_proc(600, 1, "notes", sc_idle_bg, tids=[600], starttime=100)

# Clean restore_all puts every modified TID and scope back and empties StateStore
enf.restore_all()
aff_mgr.restore_all()
assert ops.attrs[300].sched_policy == focus.SCHED_NORMAL and ops.attrs[300].sched_nice == 0
assert ops.attrs[300].sched_util_max == 1024 and ops.user_defined[300] == [False, False]
assert open(f"{cg_root}{sc_spotify}/cpu.uclamp.max").read().strip() == "max"
assert open(f"{cg_root}{sc_spotify}/cpu.weight").read().strip() == "100"
assert open(f"{cg_root}{sc_browser}/cpu.weight").read().strip() == "100"
assert open(f"{cg_root}{sc_build}/cpu.weight").read().strip() == "100"
assert not os.path.exists(focus.STATE_FILE), "clean restore_all must remove empty state file"

# Symmetric topology still demotes with SCHED_NORMAL / nice +10 / weight 20
t_sym = focus.Topology(
    all_cpus={0, 1, 2, 3}, p_policies=[], e_policies=[], solo_cpu=None, solo_cluster=set(),
    other_cpus=set(), other_p_cpus=set(), all_p_cpus={0, 1, 2, 3}, e_cpus=set(),
    e_cap=0, max_cap=1024, asymmetric=False, tier3_uclamp_max=1024,
    tier3_uclamp_max_pct="max", default_boost=819, stage1_min_boost=512,
)
ops_sym = FakeSyscallOps(t_sym.all_cpus)
enf_sym = focus.QosEnforcer(uid, ops_sym, t_sym, focus.AffinityManager(ops_sym, t_sym), focus.MemoryLowController(uid))
enf_sym.reconcile(groups, wcache, tier0, 300.0, tier1_boost=819)
enf_sym.reconcile(groups, wcache, tier0, 302.0, tier1_boost=819)
assert ops_sym.attrs[401].sched_policy == focus.SCHED_NORMAL
assert ops_sym.attrs[401].sched_nice == 10
assert ops_sym.attrs[401].sched_util_max == 1024
assert open(f"{cg_root}{sc_build}/cpu.uclamp.max").read().strip() == "max"
assert open(f"{cg_root}{sc_build}/cpu.weight").read().strip() == "20"
enf_sym.restore_all()
PY
pass 'verifies 4-tier classification, UCLAMP_RESET, RT skip, rtkit recheck, scope RT skip, PID overlap, affinity inheritance, memory.low restore, and <5ms promotion'

# ---------------------------------------------------------------------------
# 5. Live event loop, hardened pw-dump parser + EOF 5s grace + reconnect,
#    security hardening, and full SIGTERM restore (100% isolated from host)
# ---------------------------------------------------------------------------
uid=$(id -u)
mkdir -p "$work/run/user/$uid/hypr/old" "$work/run/user/$uid/hypr/new" "$work/run/user/$uid/hypr/dead" "$work/run/user/99999/hypr/wrong" "$work/target"
python3 - "$work" "$uid" <<'PY'
import socket, sys
work, uid = sys.argv[1], sys.argv[2]
for rel in (
    f"run/user/{uid}/hypr/dead/.socket2.sock",
    "run/user/99999/hypr/wrong/.socket2.sock",
    "target/.socket2.sock",
):
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.bind(f"{work}/{rel}")
    s.close()
PY
ln -s "$work/target" "$work/run/user/$uid/hypr/symlinked"
touch -d '2050-01-01' "$work/run/user/$uid/hypr/dead/.socket2.sock"
touch -d '2099-01-01' "$work/target/.socket2.sock" "$work/run/user/99999/hypr/wrong/.socket2.sock"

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

cat >"$work/mock-pw-dump" <<'MOCKPW'
#!/usr/bin/env python3
import json, os, sys, time
if "LEAKED_SECRET" in os.environ:
    sys.exit(42)
rt = os.environ["XDG_RUNTIME_DIR"]
cfg = json.loads(open(f"{rt}/mock-pw.json").read())
counter_file = cfg["counter"]
audio_pid = int(cfg["audio_pid"])
run_num = 1
try:
    run_num = int(open(counter_file).read().strip()) + 1
except OSError:
    run_num = 1
with open(counter_file, "w") as f:
    f.write(str(run_num))
if run_num == 2 and cfg.get("emit_garbage_on_2"):
    sys.stdout.write("GARBAGE_PREFIX_NOT_JSON\n")
    sys.stdout.flush()
    while True:
        time.sleep(1.0)
payload = [
    {"id": 10, "type": "PipeWire:Interface:Client", "info": {"props": {"pipewire.sec.pid": audio_pid}}},
    {"id": 20, "type": "PipeWire:Interface:Node", "info": {"state": "running", "props": {"media.class": "Stream/Output/Audio", "client.id": 10, "node.name": "player-\U0001f3b5"}}},
]
raw = (json.dumps(payload, ensure_ascii=False) + "\n").encode("utf-8")
# Split right across the 4-byte UTF-8 musical note character to verify incremental decoding!
split_at = raw.index(b"\xf0\x9f") + 2
sys.stdout.buffer.write(raw[:split_at])
sys.stdout.buffer.flush()
time.sleep(0.02)
sys.stdout.buffer.write(raw[split_at:])
sys.stdout.buffer.flush()
if run_num == 1:
    time.sleep(0.15)
    sys.exit(0)
while True:
    time.sleep(1.0)
MOCKPW
chmod +x "$work/mock-pw-dump"

python3 -B -I - "$ROOT/bin/omarchy-mac-focus-boost" "$work" <<'PY'
import importlib.machinery
import importlib.util
import json
import os
import signal
import socket
import sys
import threading
import time

bin_path, work = sys.argv[1], sys.argv[2]
loader = importlib.machinery.SourceFileLoader("focus", bin_path)
spec = importlib.util.spec_from_loader(loader.name, loader)
focus = importlib.util.module_from_spec(spec)
sys.modules["focus"] = focus
loader.exec_module(focus)

uid = os.getuid()
focus.SESSION_SOCKETS = f"{work}/run/user/*/hypr/*/.socket2.sock"
focus.INPUT_LIST = f"{work}/input-devices"
focus.INPUT_ROOT = f"{work}/input"
focus.PROC_ROOT = f"{work}/sec-proc"
focus.CGROUP_ROOT = f"{work}/sec-cg"
focus.CPUFREQ_ROOT = f"{work}/sec-cpufreq"
focus.CPU_ROOT = f"{work}/sec-cpu"
focus.POWER_SUPPLY_GLOB = f"{work}/sec-ps/*"
focus.PLATFORM_PROFILE_GLOB = f"{work}/sec-pp/*/profile"
focus.ACPI_PLATFORM_PROFILE = f"{work}/sec-acpi-pp"
focus.GPU_IDLE_GLOB = f"{work}/sec-gpu/*.gpu/idle_off_delay_ms"
focus.GPU_POWER_DEBUG = f"{work}/sec-g17-power"
focus.SCHED_BORE_PATH = f"{work}/sec-sched-bore"
focus.WQ_CPUMASK = f"{work}/sec-wq-cpumask"
focus.STATE_FILE = f"{work}/sec-state.json"
focus.SCHED_RT_RUNTIME_PATH = f"{work}/sec-rt-runtime"
focus.SCHED_RT_PERIOD_PATH = f"{work}/sec-rt-period"
focus.FAIR_SERVER_RUNTIME_PATH = f"{work}/sec-fair-server"
focus.DRM_RENDER_GLOB = f"{work}/sec-dri/renderD*"
focus.DRM_SYSFS_ROOT = f"{work}/sec-drm-sysfs"
sec_hypr_bin = f"{work}/sec-bin/Hyprland"
os.makedirs(f"{work}/sec-bin", exist_ok=True)
with open(sec_hypr_bin, "w") as f:
    f.write("#!/bin/sh\n")
os.chmod(sec_hypr_bin, 0o755)
focus.HYPRLAND_EXE_PATH = sec_hypr_bin
focus.HYPRLAND_EXE_UID = uid
os.makedirs(f"{work}/sec-proc/{os.getpid()}", exist_ok=True)
if not os.path.lexists(f"{work}/sec-proc/{os.getpid()}/exe"):
    os.symlink(sec_hypr_bin, f"{work}/sec-proc/{os.getpid()}/exe")
focus.REPLY_SECONDS = 0.4

# Security: session discovery skips dead sockets, symlinks, and wrong-uid dirs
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
    assert focus.session() == (uid, f"{work}/run/user/{uid}/hypr/new")
    ordered = focus.sessions()
    assert ordered == [
        (uid, f"{work}/run/user/{uid}/hypr/dead"),
        (uid, f"{work}/run/user/{uid}/hypr/new"),
        (uid, f"{work}/run/user/{uid}/hypr/old"),
    ]
    assert not focus.run(*ordered[0])
    new_srv.close()
    assert focus.session() == (uid, f"{work}/run/user/{uid}/hypr/old")
finally:
    old_srv.close()
    new_srv.close()
assert focus.session() is None
assert focus.input_devices() == {f"{work}/input/event3", f"{work}/input/event7"}

# Security: bounded socket reply & oversized event line
def listen(path):
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.bind(path)
    s.listen()
    return s

def serve(server, reply):
    def loop():
        while True:
            try:
                conn, _ = server.accept()
            except OSError:
                return
            conn.recv(64)
            reply(conn)
    threading.Thread(target=loop, daemon=True).start()

def endless(conn):
    try:
        while True:
            conn.sendall(b"x" * 65536)
    except OSError:
        conn.close()

for name, reply in (("endless", endless), ("silent", lambda c: None)):
    os.makedirs(f"{work}/sec-{name}", exist_ok=True)
    serve(listen(f"{work}/sec-{name}/.socket.sock"), reply)
    t0 = time.monotonic()
    assert focus.focused(f"{work}/sec-{name}", uid) == (None, False, "")
    assert time.monotonic() - t0 < 2.0
assert focus.focused(f"{work}/sec-endless", uid + 1) == (None, False, "")
assert focus.focused(f"{work}/sec-missing", uid) == (None, False, "")
assert focus.split_events(b"activewindow", b"v2>>a\nfullscr") == ([b"activewindowv2>>a"], b"fullscr")
assert focus.split_events(b"", b"x" * (focus.EVENT_LINE_BYTES + 1)) == ([], None)
assert focus.split_events(None, b"xx\nclosewindow>>a\n") == ([b"closewindow>>a"], b"")

# Security: setuid / foreign PID rejected by owned()
os.makedirs(f"{work}/sec-proc/12", exist_ok=True)
with open(f"{work}/sec-proc/12/status", "w") as f:
    f.write(f"Uid:\t{uid}\t0\t0\t0\n")
assert not focus.owned(12, uid)
with open(f"{work}/sec-proc/12/status", "w") as f:
    f.write(f"Uid:\t{uid + 1}\t{uid + 1}\t{uid + 1}\t{uid + 1}\n")
assert not focus.owned(12, uid)
with open(f"{work}/sec-proc/12/status", "w") as f:
    f.write(f"Uid:\t{uid}\t{uid}\t{uid}\t{uid}\n")
assert focus.owned(12, uid)

# Finding #8: pw-dump incremental UTF-8, overflow restart, garbage prefix restart, EOF 5s grace + reconnect
pw_ov = focus.PipeWireMonitor(uid)
pw_ov.feed(b"[" + b" " * (focus.PW_MAX_BUFFER_BYTES + 16))
assert pw_ov._parse_error is True, "4 MiB overflow must flag parser restart"
pw_gb = focus.PipeWireMonitor(uid)
pw_gb.feed(b"not-json-garbage\n")
assert pw_gb._parse_error is True, "non-JSON garbage prefix must flag parser restart"

focus.PW_DUMP_BIN = f"{work}/mock-pw-dump"
focus.PW_BACKOFF_SCHEDULE = (0.15, 0.15)
focus.PW_EOF_GRACE_SECONDS = 2.0
os.environ["LEAKED_SECRET"] = "must-not-pass-to-child"
with open(f"{work}/mock-pw.json", "w") as f:
    json.dump({"counter": f"{work}/pw-counter", "audio_pid": 12, "emit_garbage_on_2": True}, f)
pw = focus.PipeWireMonitor(uid, runtime_dir=work)
pw.start(time.monotonic())
deadline = time.monotonic() + 2.0
while time.monotonic() < deadline and not pw.active_audio_pids(time.monotonic(), focus.owned):
    pw.read_ready(time.monotonic(), focus.owned)
    time.sleep(0.02)
assert pw.active_audio_pids(time.monotonic(), focus.owned) == {12}
assert pw.streams[20][2] == "player-\U0001f3b5", f"split UTF-8 must decode cleanly: {pw.streams[20][2]!r}"

# Wait for run #1 EOF -> 5s grace holds audio pid
deadline = time.monotonic() + 2.0
while time.monotonic() < deadline and pw.proc is not None:
    pw.read_ready(time.monotonic(), focus.owned)
    time.sleep(0.02)
assert pw.proc is None
assert pw.active_audio_pids(time.monotonic(), focus.owned) == {12}

# Run #2 emits garbage prefix -> read_ready treats as EOF and kills/restarts -> run #3 succeeds cleanly!
time.sleep(0.20)
pw.start(time.monotonic())
deadline = time.monotonic() + 2.0
while time.monotonic() < deadline and pw.proc is not None:
    pw.read_ready(time.monotonic(), focus.owned)
    time.sleep(0.02)
assert pw.proc is None, "garbage prefix must terminate and restart pw-dump"
time.sleep(0.20)
pw.start(time.monotonic())
deadline = time.monotonic() + 2.0
while time.monotonic() < deadline and not pw.streams:
    pw.read_ready(time.monotonic(), focus.owned)
    time.sleep(0.02)
assert int(open(f"{work}/pw-counter").read().strip()) >= 3, "pw-dump must reconnect cleanly after garbage restart"
assert pw.active_audio_pids(time.monotonic(), focus.owned) == {12}
pw.close()

# Hardening: pre-loaded cached prctl before fork(), uid > 0 from root, bounded read_ready() & state tables
prctl1 = focus._load_prctl()
prctl2 = focus._load_prctl()
assert prctl1 is prctl2, "_load_prctl must cache prctl handle"
setup_fn = focus._make_pw_child_setup(uid, os.getppid())
orig_cdll = focus.ctypes.CDLL
try:
    def _fail_cdll(*_a, **_kw):
        raise AssertionError("CDLL must not be called inside preexec_fn after fork()")
    focus.ctypes.CDLL = _fail_cdll
    if os.geteuid() != 0:
        setup_fn()
finally:
    focus.ctypes.CDLL = orig_cdll

orig_geteuid = os.geteuid
try:
    os.geteuid = lambda: 0
    for bad_uid in (0, -1):
        try:
            focus._make_pw_child_setup(bad_uid, os.getpid())
            raise AssertionError(f"must reject bad uid {bad_uid} from root")
        except ValueError:
            pass
finally:
    os.geteuid = orig_geteuid

pw_cap = focus.PipeWireMonitor(uid, max_read_bytes=256, max_read_iters=3, max_state_entries=12)
pw_cap._apply_objects([
    {"id": i, "type": "PipeWire:Interface:Client", "info": {"props": {"pipewire.sec.pid": 1000 + i}}}
    for i in range(1, 40)
])
pw_cap._apply_objects([
    {
        "id": 100 + i,
        "type": "PipeWire:Interface:Node",
        "info": {"state": "running", "props": {"media.class": "Stream/Output/Audio", "client.id": i, "node.name": f"app{i}"}},
    }
    for i in range(1, 40)
])
assert len(pw_cap.clients) <= 12 and len(pw_cap.streams) <= 12, "PipeWireMonitor tables must be bounded"
assert pw_cap.clients.get(39) == 1039 and (100 + 39) in pw_cap.streams

pw_cap.fd = 999999
read_calls = [0]
orig_os_read = focus.os.read
try:
    def _endless_pw_read(_fd, size):
        read_calls[0] += 1
        return b"[]\n" * min(10, max(1, size // 3))
    focus.os.read = _endless_pw_read
    pw_cap.read_ready(time.monotonic(), focus.owned)
finally:
    focus.os.read = orig_os_read
    pw_cap.fd = None
assert read_calls[0] <= 3, f"read_ready must enforce per-call iteration/byte cap: {read_calls[0]}"

# Live loop end-to-end (100% isolated): fast-path <5ms promotion, foreign pid skipped, SIGTERM restores all
class RecordingOps(focus.SyscallOps):
    def __init__(self):
        self.lock = threading.Lock()
        self.attrs = {}
        self.ioprios = {}
        self.affs = {}
        self.events = []

    def _get(self, tid):
        if tid not in self.attrs:
            a = focus.SchedAttr()
            a.size = 56
            a.sched_policy = focus.SCHED_NORMAL
            a.sched_nice = 0
            a.sched_util_min = 0
            a.sched_util_max = 1024
            self.attrs[tid] = a
        return self.attrs[tid]

    def sched_getattr(self, tid):
        with self.lock:
            a = self._get(tid)
            c = focus.SchedAttr()
            c.size = 56
            c.sched_policy = a.sched_policy
            c.sched_nice = a.sched_nice
            c.sched_priority = a.sched_priority
            c.sched_util_min = a.sched_util_min
            c.sched_util_max = a.sched_util_max
            return c

    def sched_setattr(self, tid, policy, nice, priority, flags, util_min, util_max):
        with self.lock:
            a = self._get(tid)
            if not (flags & focus.SCHED_FLAG_KEEP_POLICY):
                a.sched_policy = policy
            if not (flags & focus.SCHED_FLAG_KEEP_PARAMS):
                a.sched_nice = nice
                a.sched_priority = priority
            if flags & focus.SCHED_FLAG_UTIL_CLAMP_MIN:
                a.sched_util_min = 0 if util_min == focus.UCLAMP_RESET else util_min
            if flags & focus.SCHED_FLAG_UTIL_CLAMP_MAX:
                a.sched_util_max = 1024 if util_max == focus.UCLAMP_RESET else util_max
            self.events.append((time.monotonic(), tid, a.sched_policy, a.sched_nice, a.sched_util_min, a.sched_util_max))

    def ioprio_get(self, tid):
        return self.ioprios.get(tid, 0)

    def ioprio_set(self, tid, ioprio):
        self.ioprios[tid] = ioprio

    def prlimit64(self, pid, resource, new_limit=None):
        return (focus.RLIM_INFINITY, focus.RLIM_INFINITY)

    def sched_getaffinity(self, tid):
        return set(self.affs.get(tid, set(range(14))))

    def sched_setaffinity(self, tid, cpus):
        self.affs[tid] = set(cpus)

apps_dir = f"/user.slice/user-{uid}.slice/user@{uid}.service/app.slice"
sc_a = f"{apps_dir}/app-a-11.scope"
sc_b = f"{apps_dir}/app-b-22.scope"
for sc, pids in ((sc_a, [210]), (sc_b, [220])):
    os.makedirs(f"{work}/sec-cg{sc}", exist_ok=True)
    with open(f"{work}/sec-cg{sc}/cgroup.procs", "w") as f:
        f.write("\n".join(str(p) for p in pids) + "\n")
    with open(f"{work}/sec-cg{sc}/cpu.uclamp.max", "w") as f:
        f.write("max\n")
    with open(f"{work}/sec-cg{sc}/cpu.weight", "w") as f:
        f.write("100\n")
    with open(f"{work}/sec-cg{sc}/io.weight", "w") as f:
        f.write("100\n")
    with open(f"{work}/sec-cg{sc}/cpu.stat", "w") as f:
        f.write("usage_usec 0\n")

for pid, comm, sc, owner in ((210, "appa", sc_a, uid), (220, "appb", sc_b, uid), (230, "foreign", sc_b, uid + 1)):
    os.makedirs(f"{work}/sec-proc/{pid}/task/{pid}", exist_ok=True)
    with open(f"{work}/sec-proc/{pid}/status", "w") as f:
        f.write(f"Tgid:\t{pid}\nPPid:\t1\nUid:\t{owner}\t{owner}\t{owner}\t{owner}\n")
    with open(f"{work}/sec-proc/{pid}/comm", "w") as f:
        f.write(f"{comm}\n")
    with open(f"{work}/sec-proc/{pid}/cgroup", "w") as f:
        f.write(f"0::{sc}\n")
    fields = "S 1 1 1 0 0 0 0 0 0 0 0 0 0 0 20 0 1 0 100"
    with open(f"{work}/sec-proc/{pid}/stat", "w") as f:
        f.write(f"{pid} ({comm}) {fields}\n")
    with open(f"{work}/sec-proc/{pid}/task/{pid}/stat", "w") as f:
        f.write(f"{pid} ({comm}) {fields}\n")

sess_dir = f"{work}/live-session"
os.makedirs(sess_dir, exist_ok=True)
req_srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
req_srv.bind(f"{sess_dir}/.socket.sock")
req_srv.listen()
ev_srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
ev_srv.bind(f"{sess_dir}/.socket2.sock")
ev_srv.listen()

live_state = {"active_addr": "0xaa", "active_pid": 210, "active_ws": 1}

def answer_hypr():
    while True:
        try:
            conn, _ = req_srv.accept()
        except OSError:
            return
        with conn:
            cmd = conn.recv(64)
            if cmd == b"j/activewindow":
                resp = {"address": live_state["active_addr"], "pid": live_state["active_pid"], "fullscreen": 0, "class": "appa"}
            elif cmd == b"j/monitors":
                resp = [{"id": 0, "activeWorkspace": {"id": live_state["active_ws"]}, "specialWorkspace": {"id": 0}}]
            else:
                resp = [
                    {"address": "0xaa", "mapped": True, "hidden": False, "pinned": False, "pid": 210, "workspace": {"id": 1}, "fullscreen": 0, "class": "appa"},
                    {"address": "0xbb", "mapped": True, "hidden": False, "pinned": False, "pid": 220, "workspace": {"id": 2}, "fullscreen": 0, "class": "appb"},
                    {"address": "0xcc", "mapped": True, "hidden": False, "pinned": False, "pid": 230, "workspace": {"id": 2}, "fullscreen": 0, "class": "foreign"},
                ]
            conn.sendall(json.dumps(resp).encode())

rec_ops = RecordingOps()
topo = focus.Topology(
    all_cpus=set(range(14)), p_policies=[], e_policies=[], solo_cpu=9,
    solo_cluster={9, 10, 11, 12, 13}, other_cpus=set(range(9)), other_p_cpus={4, 5, 6, 7, 8},
    all_p_cpus=set(range(4, 14)), e_cpus={0, 1, 2, 3}, e_cap=383, max_cap=1024,
    asymmetric=True, tier3_uclamp_max=352, tier3_uclamp_max_pct="34.38",
    default_boost=819, stage1_min_boost=512,
)
focus.DEMOTE_GRACE_SECONDS = 0.25
focus.HOLD_SECONDS = 0.4
focus.RESCAN_SECONDS = 0.2
focus.PW_DUMP_BIN = "/nonexistent-pw-dump"

# Pre-seed stale crash state file to prove run() automatically recovers on startup!
stale_gov = f"{work}/sec-stale-gov"
with open(stale_gov, "w") as f:
    f.write("performance\n")
stale_store = focus.StateStore()
stale_store.set_governor(stale_gov, "schedutil", flush=True)

results = {}

def wait_pred(pred, timeout=2.0):
    dl = time.monotonic() + timeout
    while time.monotonic() < dl:
        if pred():
            return True
        time.sleep(0.01)
    return pred()

def drive_live():
    stream, _ = ev_srv.accept()
    try:
        results["demoted"] = wait_pred(
            lambda: (
                rec_ops.attrs.get(220) is not None
                and rec_ops.attrs[220].sched_policy == focus.SCHED_NORMAL
                and rec_ops.attrs[220].sched_nice == focus.TIER3_NICE_FLOOR
            )
        )
        live_state["active_addr"] = "0xbb"
        live_state["active_pid"] = 220
        live_state["active_ws"] = 2
        ev_idx_before = len(rec_ops.events)
        t_send = time.monotonic()
        stream.sendall(b"activewindowv2>>bb\n")
        results["promoted"] = wait_pred(
            lambda: rec_ops.attrs[220].sched_policy == focus.SCHED_NORMAL and rec_ops.attrs[220].sched_util_min == 819
        )
        promo_times = [
            ts for ts, tid, pol, _nice, umin, umax in rec_ops.events[ev_idx_before:]
            if tid == 220 and pol == focus.SCHED_NORMAL and umin == 819 and umax == 1024
        ]
        results["latency_ms"] = (promo_times[0] - t_send) * 1000.0 if promo_times else 9999.0
    finally:
        os.kill(os.getpid(), signal.SIGTERM)

threading.Thread(target=answer_hypr, daemon=True).start()
threading.Thread(target=drive_live, daemon=True).start()
focus.stop_on_signals()
try:
    assert focus.run(uid, sess_dir, ops=rec_ops, topology=topo, boost=819, hold=0.4, qos_enabled=True, rt_compositor=False)
except SystemExit:
    pass
req_srv.close()
ev_srv.close()

assert open(stale_gov).read().strip() == "schedutil", "run() startup recovery must restore stale state"
assert results.get("demoted"), f"app-b should have demoted to Tier 3: {results}"
assert results.get("promoted"), f"app-b should have promoted on activewindowv2: {results}"
assert results["latency_ms"] < 5.0, f"activewindowv2 promotion latency {results['latency_ms']:.2f} ms >= 5 ms"
assert 230 not in rec_ops.attrs, "foreign-UID process must never be touched"
assert rec_ops.attrs[210].sched_util_min == 0 and rec_ops.attrs[210].sched_util_max == 1024
assert rec_ops.attrs[220].sched_policy == focus.SCHED_NORMAL and rec_ops.attrs[220].sched_util_min == 0
assert open(f"{work}/sec-cg{sc_a}/cpu.weight").read().strip() == "100"
assert open(f"{work}/sec-cg{sc_b}/cpu.uclamp.max").read().strip() == "max"
assert not os.path.exists(focus.STATE_FILE)
PY
pass 'verifies security checks, hardened pw-dump parser + reconnect, startup recovery, <5ms live activewindowv2 promotion, and SIGTERM restore'

# ---------------------------------------------------------------------------
# 6. Regression tests + Unified crash recovery (--recover, 0600, fail-safe retention)
# ---------------------------------------------------------------------------
python3 -B -I - "$ROOT/bin/omarchy-mac-focus-boost" "$work" <<'PY'
import importlib.machinery
import importlib.util
import json
import os
import stat
import sys

bin_path, work = sys.argv[1], sys.argv[2]
loader = importlib.machinery.SourceFileLoader("focus", bin_path)
spec = importlib.util.spec_from_loader(loader.name, loader)
focus = importlib.util.module_from_spec(spec)
sys.modules["focus"] = focus
loader.exec_module(focus)

# Isolate all system paths strictly
reg = f"{work}/reg"
os.makedirs(reg, exist_ok=True)
focus.CGROUP_ROOT = f"{reg}/cg"
focus.PROC_ROOT = f"{reg}/proc"
focus.CPUFREQ_ROOT = f"{reg}/cpufreq"
focus.CPU_ROOT = f"{reg}/cpu"
focus.INPUT_LIST = f"{reg}/input-devices"
focus.INPUT_ROOT = f"{reg}/input"
focus.POWER_SUPPLY_GLOB = f"{reg}/ps/*"
focus.PLATFORM_PROFILE_GLOB = f"{reg}/pp/*/profile"
focus.ACPI_PLATFORM_PROFILE = f"{reg}/acpi-pp"
focus.GPU_IDLE_GLOB = f"{reg}/gpu/*.gpu/idle_off_delay_ms"
focus.GPU_POWER_DEBUG = f"{reg}/g17-power"
focus.SCHED_BORE_PATH = f"{reg}/sched-bore"
focus.WQ_CPUMASK = f"{reg}/wq-cpumask"
focus.STATE_FILE = f"{reg}/omarchy-mac-focus-boost-state.json"

os.makedirs(f"{reg}/ps/ac", exist_ok=True)
with open(f"{reg}/ps/ac/type", "w") as f:
    f.write("Mains\n")
with open(f"{reg}/ps/ac/online", "w") as f:
    f.write("1\n")

# Battery NON_GAME_CLASSES interactive burst (0.65) vs hands-off (1.50) vs game (1.00, 2-hit)
hf, hh, im, ga = focus.evaluate_heavy_focus(False, 0, 0, 0.70, 0.0, False, False, False, is_non_game=True, on_ac=False, recent_input=True)
assert hf is True and ga is False
hf, hh, im, ga = focus.evaluate_heavy_focus(False, 0, 0, 1.10, 0.0, False, False, False, is_non_game=True, on_ac=False, recent_input=False)
assert hf is False
hf, hh, im, ga = focus.evaluate_heavy_focus(False, 0, 0, 1.60, 0.0, False, False, False, is_non_game=True, on_ac=False, recent_input=False)
assert hf is True

# AC Stage-1 active-app hold
assert focus.evaluate_active_app(False, 0.30, low_power=False, boost=819, on_ac=True) is True
assert focus.evaluate_active_app(True, 0.15, low_power=False, boost=819, on_ac=True) is True
assert focus.evaluate_active_app(True, 0.10, low_power=False, boost=819, on_ac=True) is False
assert focus.evaluate_active_app(False, 0.50, low_power=False, boost=819, on_ac=False) is False
assert focus.evaluate_active_app(False, 0.50, low_power=True, boost=819, on_ac=True) is False

# DRM fdinfo GPU-bound tracker + latch
p_root = f"{reg}/fdinfo-proc"
os.makedirs(f"{p_root}/700/fd", exist_ok=True)
os.makedirs(f"{p_root}/700/fdinfo", exist_ok=True)
os.symlink("/dev/dri/renderD128", f"{p_root}/700/fd/5")
with open(f"{p_root}/700/fdinfo/5", "w") as f:
    f.write("drm-driver:\tasahi\ndrm-client-id:\t42\ndrm-engine-render:\t1000000000 ns\n")
tracker = focus.AppGpuTracker(proc_root=p_root)
frac, has_ren, saw_eng = tracker.sample({700}, 10.0)
assert has_ren is True and saw_eng is True and frac == 0.0
with open(f"{p_root}/700/fdinfo/5", "w") as f:
    f.write("drm-driver:\tasahi\ndrm-client-id:\t42\ndrm-engine-render:\t1400000000 ns\n")
frac, has_ren, saw_eng = tracker.sample({700}, 11.0)
assert abs(frac - 0.40) < 0.01
hf, hh, im, ga = focus.evaluate_heavy_focus(False, 0, 0, 0.10, frac, has_ren, saw_eng, False, is_non_game=False, on_ac=True)
assert hf is False and hh == 1
hf, hh, im, ga = focus.evaluate_heavy_focus(hf, hh, im, 0.10, frac, has_ren, saw_eng, False, is_non_game=False, on_ac=True)
assert hf is True and ga is True

# G17 power monitor
g17_path = f"{reg}/g17-power"
mon = focus.GpuPowerMonitor(power_path=g17_path)
with open(g17_path, "w") as f:
    f.write("effort_full=true cores_powered=false host_hold=false direct_submissions=10 sampled_ns=1000000000 last_submission_ns=100000000\n")
assert mon.sample() is False
with open(g17_path, "w") as f:
    f.write("effort_full=false cores_powered=false host_hold=false direct_submissions=15 sampled_ns=2000000000 last_submission_ns=1800000000\n")
assert mon.sample() is True
with open(g17_path, "w") as f:
    f.write("effort_full=true cores_powered=true host_hold=false\n")
assert mon.sample() is True

# GameBoost placement hysteresis (solo <-> all_p) + 1-P-cluster Air always all_p
assert focus.decide_game_placement(None, 1.5, True, False, 0, 0, 0)[0] == "all_p"
assert focus.decide_game_placement(None, 1.5, True, True, 0, 0, 0)[0] == "solo"
m, mth, seh, sm = focus.decide_game_placement("solo", 3.5, True, True, 0, 0, 0)
assert m == "solo" and mth == 1
m, mth, seh, sm = focus.decide_game_placement("solo", 3.5, True, True, mth, 0, 0)
assert m == "all_p"
m, mth, seh, sm = focus.decide_game_placement("all_p", 1.2, True, True, 0, 0, 0)
assert m == "all_p" and seh == 1
m, mth, seh, sm = focus.decide_game_placement("all_p", 1.2, True, True, 0, seh, 0)
assert m == "solo"

# Unified Crash Recovery Simulation (Finding #3):
# Simulate a hard crash mid-session with ALL mutable system & app state modified!
class CrashFakeOps(focus.SyscallOps):
    def __init__(self, all_cpus):
        self.all_cpus = set(all_cpus)
        self.attrs = {}
        self.ioprios = {}
        self.affs = {}

    def seed(self, tid, policy=focus.SCHED_NORMAL, nice=0, umin=0, umax=1024, ioprio=0):
        a = focus.SchedAttr()
        a.size = 56
        a.sched_policy = policy
        a.sched_nice = nice
        a.sched_util_min = umin
        a.sched_util_max = umax
        self.attrs[tid] = a
        self.ioprios[tid] = ioprio
        self.affs[tid] = set(self.all_cpus)

    def sched_getattr(self, tid):
        if tid not in self.attrs:
            self.seed(tid, nice=0)
        a = self.attrs[tid]
        c = focus.SchedAttr()
        c.size = 56
        c.sched_policy = a.sched_policy
        c.sched_nice = a.sched_nice
        c.sched_priority = a.sched_priority
        c.sched_util_min = a.sched_util_min
        c.sched_util_max = a.sched_util_max
        return c

    def sched_setattr(self, tid, policy, nice, priority, flags, util_min, util_max):
        a = self.attrs[tid]
        if not (flags & focus.SCHED_FLAG_KEEP_POLICY):
            a.sched_policy = policy
        if not (flags & focus.SCHED_FLAG_KEEP_PARAMS):
            a.sched_nice = nice
            a.sched_priority = priority
        if flags & focus.SCHED_FLAG_UTIL_CLAMP_MIN:
            a.sched_util_min = 0 if util_min == focus.UCLAMP_RESET else util_min
        if flags & focus.SCHED_FLAG_UTIL_CLAMP_MAX:
            a.sched_util_max = 1024 if util_max == focus.UCLAMP_RESET else util_max

    def ioprio_get(self, tid):
        return self.ioprios.get(tid, 0)

    def ioprio_set(self, tid, ioprio):
        self.ioprios[tid] = ioprio

    def sched_getaffinity(self, tid):
        return set(self.affs.get(tid, self.all_cpus))

    def sched_setaffinity(self, tid, cpus):
        self.affs[tid] = set(cpus)

uid = os.getuid()
p0_dir = f"{reg}/cpufreq/policy0/schedutil"
p4_dir = f"{reg}/cpufreq/policy4/schedutil"
os.makedirs(p0_dir, exist_ok=True)
os.makedirs(p4_dir, exist_ok=True)
gov_p = f"{reg}/cpufreq/policy4/scaling_governor"
with open(gov_p, "w") as f:
    f.write("schedutil\n")
with open(f"{p0_dir}/rate_limit_us", "w") as f:
    f.write("500\n")
with open(f"{p4_dir}/busy_boost_us", "w") as f:
    f.write("0\n")
with open(focus.WQ_CPUMASK, "w") as f:
    f.write("3fff\n")
os.makedirs(f"{reg}/gpu/test.gpu", exist_ok=True)
idle_p = f"{reg}/gpu/test.gpu/idle_off_delay_ms"
with open(idle_p, "w") as f:
    f.write("2\n")
with open(focus.SCHED_BORE_PATH, "w") as f:
    f.write("1\n")

user_base = f"/user.slice/user-{uid}.slice/user@{uid}.service"
app_slice = f"{user_base}/app.slice"
sc_crash = f"{app_slice}/app-build-777.scope"
for rel, mlow in (
    ("/user.slice", str(805306368 + 2147483648)),
    (f"/user.slice/user-{uid}.slice", str(805306368 + 2147483648)),
    (user_base, str(805306368 + 2147483648)),
    (f"{user_base}/session.slice", "805306368"),
    (app_slice, "2147483648"),
    (sc_crash, "67108864"),
):
    os.makedirs(f"{focus.CGROUP_ROOT}{rel}", exist_ok=True)
    with open(f"{focus.CGROUP_ROOT}{rel}/memory.low", "w") as f:
        f.write(f"{mlow}\n")
with open(f"{focus.CGROUP_ROOT}{sc_crash}/cpu.uclamp.max", "w") as f:
    f.write("max\n")
with open(f"{focus.CGROUP_ROOT}{sc_crash}/cpu.weight", "w") as f:
    f.write("100\n")
with open(f"{focus.CGROUP_ROOT}{sc_crash}/io.weight", "w") as f:
    f.write("100\n")
with open(f"{focus.CGROUP_ROOT}{sc_crash}/cgroup.procs", "w") as f:
    f.write("950\n")

os.makedirs(f"{focus.PROC_ROOT}/950/task/950", exist_ok=True)
with open(f"{focus.PROC_ROOT}/950/status", "w") as f:
    f.write(f"Tgid:\t950\nPPid:\t1\nUid:\t{uid}\t{uid}\t{uid}\t{uid}\n")
with open(f"{focus.PROC_ROOT}/950/cgroup", "w") as f:
    f.write(f"0::{sc_crash}\n")
with open(f"{focus.PROC_ROOT}/950/stat", "w") as f:
    f.write("950 (cc1) S 1 1 1 0 0 0 0 0 0 0 0 0 0 0 20 0 1 0 5555\n")
with open(f"{focus.PROC_ROOT}/950/task/950/stat", "w") as f:
    f.write("950 (cc1) S 1 1 1 0 0 0 0 0 0 0 0 0 0 0 20 0 1 0 5555\n")

topo = focus.Topology(
    all_cpus=set(range(14)), p_policies=[f"{reg}/cpufreq/policy4"], e_policies=[f"{reg}/cpufreq/policy0"],
    solo_cpu=9, solo_cluster={9, 10, 11, 12, 13}, other_cpus=set(range(9)), other_p_cpus={4, 5, 6, 7, 8},
    all_p_cpus=set(range(4, 14)), e_cpus={0, 1, 2, 3}, e_cap=383, max_cap=1024,
    asymmetric=True, tier3_uclamp_max=352, tier3_uclamp_max_pct="34.38",
    default_boost=819, stage1_min_boost=512,
)
c_ops = CrashFakeOps(topo.all_cpus)
c_ops.seed(950, policy=focus.SCHED_NORMAL, nice=0, umin=0, umax=1024, ioprio=focus.ioprio_value(focus.IOPRIO_CLASS_BE, 4))

store = focus.StateStore()
aff = focus.AffinityManager(c_ops, topo, state_store=store)
mem = focus.MemoryLowController(uid, state_store=store)
enf = focus.QosEnforcer(uid, c_ops, topo, aff, mem, state_store=store)
su = focus.SchedutilTuner(topo, state_store=store)
gh = focus.GpuIdleHold(state_store=store)
gb = focus.GameBoost(uid, topo, aff, gpu_hold=gh, state_store=store)

# Apply every mutable setting, then simulate sudden SIGKILL (do NOT call restore!)
su.update(low_power=False)
gh.set(True, low_power=False)
gb._set_ac_perf(True)
gb._set_sched_bore(True)
gb._evacuate_wq_for_solo()
mem.set_focused_scope(sc_crash, low_power=False)
enf._apply_scope(sc_crash, "34.38", 20, 20)
enf._apply_tid_tier3(950, tgid=950, flush_state=True)
aff.set_layer(focus.AFF_TIER3_GUARD, {950: topo.e_cpus}, tid_tgids={950: 950})

assert open(gov_p).read().strip() == "performance"
assert open(focus.WQ_CPUMASK).read().strip() == "1ff"
assert open(f"{p4_dir}/busy_boost_us").read().strip() == str(focus.P_BUSY_BOOST_US)
assert open(f"{p0_dir}/rate_limit_us").read().strip() == str(focus.E_RATE_LIMIT_US)
assert open(idle_p).read().strip() == "16"
assert open(focus.SCHED_BORE_PATH).read().strip() == "0"
assert open(f"{focus.CGROUP_ROOT}{sc_crash}/cpu.weight").read().strip() == "20"
assert open(f"{focus.CGROUP_ROOT}{sc_crash}/memory.low").read().strip() == "2147483648"
assert c_ops.attrs[950].sched_policy == focus.SCHED_NORMAL and c_ops.attrs[950].sched_nice == 10
assert c_ops.affs[950] == {0, 1, 2, 3}
assert os.path.exists(focus.STATE_FILE)
assert stat.S_IMODE(os.lstat(focus.STATE_FILE).st_mode) == 0o600, "state file must be 0600"

# Failed restore must NOT unlink the state file and must retain only the failed entry!
os.chmod(gov_p, 0o444)
assert focus.recover_state(c_ops) is False, "unwritable governor must return False"
assert os.path.exists(focus.STATE_FILE), "failed restore must NOT unlink state file"
rem = json.loads(open(focus.STATE_FILE).read())
assert gov_p in rem["governors"] and not rem["scopes"] and not rem["tids"] and rem["wq_cpumask"] is None

# Every other item was already restored!
assert open(focus.WQ_CPUMASK).read().strip() == "3fff"
assert open(f"{p4_dir}/busy_boost_us").read().strip() == "0"
assert open(f"{p0_dir}/rate_limit_us").read().strip() == "500"
assert open(idle_p).read().strip() == "2"
assert open(focus.SCHED_BORE_PATH).read().strip() == "1"
assert open(f"{focus.CGROUP_ROOT}{sc_crash}/cpu.weight").read().strip() == "100"
assert open(f"{focus.CGROUP_ROOT}{sc_crash}/io.weight").read().strip() == "100"
assert open(f"{focus.CGROUP_ROOT}{sc_crash}/cpu.uclamp.max").read().strip() == "max"
assert open(f"{focus.CGROUP_ROOT}{sc_crash}/memory.low").read().strip() == "67108864"
assert c_ops.attrs[950].sched_policy == focus.SCHED_NORMAL and c_ops.attrs[950].sched_nice == 0
assert c_ops.attrs[950].sched_util_min == 0 and c_ops.attrs[950].sched_util_max == 1024
assert c_ops.ioprios[950] == focus.ioprio_value(focus.IOPRIO_CLASS_BE, 4)
assert c_ops.affs[950] == topo.all_cpus

# Fix permission and test --recover CLI entrypoint via main(["--recover"])!
os.chmod(gov_p, 0o644)
orig_linux_ops = focus.LinuxSyscallOps
focus.LinuxSyscallOps = lambda: c_ops
try:
    assert focus.main(["--recover"]) == 0
finally:
    focus.LinuxSyscallOps = orig_linux_ops
assert open(gov_p).read().strip() == "schedutil"
assert not os.path.exists(focus.STATE_FILE), "state file unlinked only after ALL restores succeed"

# GpuIdleHold preserves external override
gh2 = focus.GpuIdleHold(state_store=focus.StateStore())
gh2.set(True, low_power=True)
assert open(idle_p).read().strip() == "2"
gh2.set(True, low_power=False)
assert open(idle_p).read().strip() == "16"
with open(idle_p, "w") as f:
    f.write("50\n")
gh2.restore()
assert open(idle_p).read().strip() == "50"
assert not os.path.exists(focus.STATE_FILE)

# Proton wineserver discovery via STEAM_COMPAT_DATA_PATH & cwd server-<dev>-<ino>
w_root = f"{reg}/wine-proc"
pfx = f"{reg}/compat/pfx"
os.makedirs(pfx, exist_ok=True)
st = os.stat(pfx)
for pid, comm, env_bytes in (
    (800, "demo.exe", f"STEAM_COMPAT_DATA_PATH={reg}/compat\x00".encode()),
    (801, "wineserver", f"WINEPREFIX={pfx}\x00".encode()),
    (802, "wineserver", b"HOME=/nowhere\x00"),
):
    os.makedirs(f"{w_root}/{pid}", exist_ok=True)
    with open(f"{w_root}/{pid}/comm", "w") as f:
        f.write(f"{comm}\n")
    with open(f"{w_root}/{pid}/status", "w") as f:
        f.write(f"Uid:\t{uid}\t{uid}\t{uid}\t{uid}\n")
    with open(f"{w_root}/{pid}/environ", "wb") as f:
        f.write(env_bytes)
cwd_dir = f"{reg}/tmp-ws/server-{st.st_dev:x}-{st.st_ino:x}"
os.makedirs(cwd_dir, exist_ok=True)
os.symlink(cwd_dir, f"{w_root}/802/cwd")
found_ws = focus.proton_wineserver_pids({800}, uid, proc_root=w_root)
assert found_ws == {801, 802}, f"expected both matching wineservers: {found_ws}"

# Work-conserving Tier-3 E-core cap gating: hidden terminals stay uncapped on AC,
# and hidden GUI apps only cap uclamp_max when foreground is busy or on battery.
term_grp = focus.AppGroup(
    key=("scope", (sc_crash,)),
    tier=3,
    dedicated_scopes=(sc_crash,),
    writable_scopes=(sc_crash,),
    member_pids={950},
    win_classes={"com.mitchellh.ghostty"},
)
gui_grp = focus.AppGroup(
    key=("scope", (sc_crash,)),
    tier=3,
    dedicated_scopes=(sc_crash,),
    writable_scopes=(sc_crash,),
    member_pids={950},
    win_classes={"chromium"},
)
assert not focus.should_cap_tier3_ecores(term_grp, foreground_busy=False, on_ac=True)
assert not focus.should_cap_tier3_ecores(term_grp, foreground_busy=True, on_ac=True)
assert focus.should_cap_tier3_ecores(term_grp, foreground_busy=False, on_ac=False)
assert not focus.should_cap_tier3_ecores(gui_grp, foreground_busy=False, on_ac=True)
assert focus.should_cap_tier3_ecores(gui_grp, foreground_busy=True, on_ac=True)
assert focus.should_cap_tier3_ecores(gui_grp, foreground_busy=False, on_ac=False)

# Low-CPU hot-path checks: PF_KTHREAD skip, starttime==0 cache hit, targeted sample_pid_ticks,
# Inputs.drain_all(), and lightweight refresh_tier1_group() without re-scanning Tier 3.
opt_proc = f"{reg}/opt-proc"
os.makedirs(f"{opt_proc}/1", exist_ok=True)
os.makedirs(f"{opt_proc}/2", exist_ok=True)
os.makedirs(f"{opt_proc}/300/task/300", exist_ok=True)
os.makedirs(f"{opt_proc}/300/task/301", exist_ok=True)
# PID 1: starttime=0, non-kthread root process (must be cached on 2nd scan)
with open(f"{opt_proc}/1/stat", "w") as f:
    f.write("1 (systemd) S 0 1 1 0 -1 4194560 0 0 0 0 10 5 0 0 20 0 1 0 0 0 0\n")
with open(f"{opt_proc}/1/status", "w") as f:
    f.write("Uid:\t0\t0\t0\t0\n")
with open(f"{opt_proc}/1/cgroup", "w") as f:
    f.write("0::/init.scope\n")
# PID 2: PF_KTHREAD (0x200000 = 2097152) -> must be skipped without reading status/cgroup
with open(f"{opt_proc}/2/stat", "w") as f:
    f.write("2 (kthreadd) S 0 0 0 0 -1 2097152 0 0 0 0 0 0 0 0 20 0 1 0 0 0 0\n")
# PID 300: session owner process
with open(f"{opt_proc}/300/stat", "w") as f:
    f.write("300 (demoapp) S 1 300 300 0 -1 4194304 0 0 0 0 25 15 0 0 20 0 2 0 1234 0 0\n")
with open(f"{opt_proc}/300/status", "w") as f:
    f.write(f"Uid:\t{uid}\t{uid}\t{uid}\t{uid}\n")
with open(f"{opt_proc}/300/cgroup", "w") as f:
    f.write(f"0::{sc_crash}\n")
with open(f"{opt_proc}/300/task/300/stat", "w") as f:
    f.write("300 (demoapp) S 1 300 300 0 -1 4194304 0 0 0 0 25 15 0 0 20 0 2 0 1234 0 0\n")
with open(f"{opt_proc}/300/task/301/stat", "w") as f:
    f.write("301 (worker) S 1 300 300 0 -1 4194304 0 0 0 0 5 5 0 0 20 0 2 0 1235 0 0\n")

owned_calls = []
orig_owned_fn = focus.owned
def counting_owned(p, u, proc_root=None):
    owned_calls.append(p)
    return orig_owned_fn(p, u, proc_root=proc_root)
focus.owned = counting_owned
try:
    oc = {}
    s1 = focus.scan_user_procs(uid, owned_cache=oc, proc_root=opt_proc)
    assert 300 in s1.procs and 1 not in s1.procs and 2 not in s1.procs
    assert 2 not in owned_calls, f"PF_KTHREAD must skip owned(): {owned_calls}"
    assert (1, 0) in oc and oc[(1, 0)] is False, "starttime==0 process must be cached"
    owned_calls.clear()
    s2 = focus.scan_user_procs(uid, owned_cache=oc, proc_root=opt_proc)
    assert owned_calls == [], f"second scan must hit owned_cache even for starttime==0: {owned_calls}"
finally:
    focus.owned = orig_owned_fn

ticks = focus.sample_pid_ticks({300}, proc_root=opt_proc)
assert ticks == {300: 40}, f"unexpected targeted ticks: {ticks}"

# refresh_tier1_group picks up newly spawned TID 301 without touching Tier 3
opt_ops = CrashFakeOps(topo.all_cpus)
opt_ops.seed(300, policy=focus.SCHED_NORMAL, nice=0, umin=0, umax=1024, ioprio=focus.ioprio_value(focus.IOPRIO_CLASS_BE, 4))
opt_ops.seed(301, policy=focus.SCHED_NORMAL, nice=0, umin=0, umax=1024, ioprio=focus.ioprio_value(focus.IOPRIO_CLASS_BE, 4))
opt_enf = focus.QosEnforcer(
    uid, opt_ops, topo, focus.AffinityManager(opt_ops, topo, proc_root=opt_proc),
    focus.MemoryLowController(uid), proc_root=opt_proc
)
opt_enf.applied_tids[300] = (1, 819, 1024)
t1_grp = focus.AppGroup(key=("pid", 300), tier=1, dedicated_scopes=(), writable_scopes=(), member_pids={300})
opt_enf.refresh_tier1_group(t1_grp, tier1_boost=819, low_power=False)
assert opt_ops.attrs[301].sched_util_min == 819, "late-spawned Tier-1 TID must be boosted"

# Inputs.drain_all detects pending events on pipe FDs
r_fd, w_fd = os.pipe()
os.set_blocking(r_fd, False)
inp = focus.Inputs()
inp.descriptors["/dev/input/fake0"] = r_fd
try:
    assert inp.drain_all() is False
    os.write(w_fd, b"evt")
    assert inp.drain_all() is True
    assert inp.drain_all() is False
finally:
    inp.close()
    os.close(w_fd)
PY
pass 'verifies battery/AC hysteresis, DRM fdinfo, G17 power, unified crash recovery (--recover + fail-safe retention), Proton wineserver, work-conserving Tier-3 E-core gating, and low-CPU hot-path optimizations'

# ---------------------------------------------------------------------------
# 7. Safe RT Compositor main-thread scheduling (fair_server, legacy throttling,
#    unthrottled reject, hardware DRM render node gate, /proc/<pid>/exe verify,
#    schedstat runaway watchdog, zero RLIMIT_RTTIME, unified crash recovery)
# ---------------------------------------------------------------------------
python3 -B -I - "$ROOT/bin/omarchy-mac-focus-boost" "$work" <<'PY'
import errno
import importlib.machinery
import importlib.util
import json
import os
import signal
import socket
import sys
import threading
import time

bin_path, work = sys.argv[1], sys.argv[2]
loader = importlib.machinery.SourceFileLoader("focus", bin_path)
spec = importlib.util.spec_from_loader(loader.name, loader)
focus = importlib.util.module_from_spec(spec)
sys.modules["focus"] = focus
loader.exec_module(focus)


class RtFakeOps(focus.SyscallOps):
    def __init__(self):
        self.attrs = {}
        self.user_defined = {}
        self.calls = []
        self.fail_setattr_errno = None

    def seed(self, tid, policy=focus.SCHED_NORMAL, nice=-10, prio=0, umin=0, umax=1024):
        a = focus.SchedAttr()
        a.size = 56
        a.sched_policy = policy
        a.sched_nice = nice
        a.sched_priority = prio
        a.sched_util_min = umin
        a.sched_util_max = umax
        self.attrs[tid] = a
        self.user_defined[tid] = [False, False]

    def sched_getattr(self, tid):
        if tid not in self.attrs:
            self.seed(tid, nice=0)
        a = self.attrs[tid]
        c = focus.SchedAttr()
        c.size = 56
        c.sched_policy = a.sched_policy
        c.sched_flags = a.sched_flags
        c.sched_nice = a.sched_nice
        c.sched_priority = a.sched_priority
        c.sched_util_min = a.sched_util_min
        c.sched_util_max = a.sched_util_max
        return c

    def sched_setattr(self, tid, policy, nice, priority, flags, util_min, util_max):
        if self.fail_setattr_errno is not None:
            raise OSError(self.fail_setattr_errno, "injected failure")
        if tid not in self.attrs:
            self.seed(tid, nice=0)
        a = self.attrs[tid]
        if not (flags & focus.SCHED_FLAG_KEEP_POLICY):
            a.sched_policy = policy
        if not (flags & focus.SCHED_FLAG_KEEP_PARAMS):
            a.sched_nice = nice
            a.sched_priority = priority
        a.sched_flags = flags
        if flags & focus.SCHED_FLAG_UTIL_CLAMP_MIN:
            if util_min == focus.UCLAMP_RESET:
                a.sched_util_min = 0
                self.user_defined[tid][0] = False
            else:
                a.sched_util_min = util_min
                self.user_defined[tid][0] = True
        if flags & focus.SCHED_FLAG_UTIL_CLAMP_MAX:
            if util_max == focus.UCLAMP_RESET:
                a.sched_util_max = 1024
                self.user_defined[tid][1] = False
            else:
                a.sched_util_max = util_max
                self.user_defined[tid][1] = True
        self.calls.append(("sched_setattr", tid, a.sched_policy, a.sched_nice, a.sched_priority, flags, util_min, util_max))

    def ioprio_get(self, tid):
        return 0

    def ioprio_set(self, tid, ioprio):
        pass

    def prlimit64(self, pid, resource, new_limit=None):
        self.calls.append(("prlimit64", pid, resource, new_limit))
        raise AssertionError("RLIMIT_RTTIME / prlimit64 must NEVER be called!")

    def sched_getaffinity(self, tid):
        return {0, 1, 2, 3}

    def sched_setaffinity(self, tid, cpus):
        pass


uid = os.getuid()
rt = f"{work}/rt"
os.makedirs(rt, exist_ok=True)
focus.CGROUP_ROOT = f"{rt}/cg"
focus.PROC_ROOT = f"{rt}/proc"
focus.CPUFREQ_ROOT = f"{rt}/cpufreq"
focus.CPU_ROOT = f"{rt}/cpu"
focus.INPUT_LIST = f"{rt}/input-devices"
focus.INPUT_ROOT = f"{rt}/input"
focus.POWER_SUPPLY_GLOB = f"{rt}/ps/*"
focus.PLATFORM_PROFILE_GLOB = f"{rt}/pp/*/profile"
focus.ACPI_PLATFORM_PROFILE = f"{rt}/acpi-pp"
focus.GPU_IDLE_GLOB = f"{rt}/gpu/*.gpu/idle_off_delay_ms"
focus.GPU_POWER_DEBUG = f"{rt}/g17-power"
focus.SCHED_BORE_PATH = f"{rt}/sched-bore"
focus.WQ_CPUMASK = f"{rt}/wq-cpumask"
focus.STATE_FILE = f"{rt}/state.json"
focus.PW_DUMP_BIN = "/nonexistent-pw-dump"

rt_proc = focus.PROC_ROOT
rt_runtime = f"{rt}/sched_rt_runtime_us"
rt_period = f"{rt}/sched_rt_period_us"
debug_sched = f"{rt}/debug_sched"
fair_server = f"{rt}/fair_server_runtime"
dri_dir = f"{rt}/dri"
drm_sysfs = f"{rt}/drm-sysfs"
focus.SCHED_RT_RUNTIME_PATH = rt_runtime
focus.SCHED_RT_PERIOD_PATH = rt_period
focus.DEBUG_SCHED_ROOT = debug_sched
focus.FAIR_SERVER_RUNTIME_PATH = fair_server
focus.DRM_RENDER_GLOB = f"{dri_dir}/renderD*"
focus.DRM_SYSFS_ROOT = drm_sysfs

# Create fake verified Hyprland binary + spoofed binaries
fake_usr_bin = f"{rt}/usr-bin"
os.makedirs(fake_usr_bin, exist_ok=True)
hypr_bin = f"{fake_usr_bin}/Hyprland"
with open(hypr_bin, "w") as f:
    f.write("#!/bin/sh\n")
os.chmod(hypr_bin, 0o755)
spoof_bin = f"{fake_usr_bin}/fake-hypr"
with open(spoof_bin, "w") as f:
    f.write("#!/bin/sh\n")
os.chmod(spoof_bin, 0o755)

focus.HYPRLAND_EXE_PATH = hypr_bin
focus.HYPRLAND_EXE_UID = uid

def setup_drm(driver_name=None):
    for p in (dri_dir, drm_sysfs):
        if os.path.exists(p):
            for root_d, dirs, files in os.walk(p, topdown=False):
                for fn in files:
                    os.unlink(os.path.join(root_d, fn))
                for dn in dirs:
                    full = os.path.join(root_d, dn)
                    if os.path.islink(full):
                        os.unlink(full)
                    else:
                        os.rmdir(full)
    os.makedirs(dri_dir, exist_ok=True)
    os.makedirs(drm_sysfs, exist_ok=True)
    if driver_name is not None:
        with open(f"{dri_dir}/renderD128", "w") as f:
            f.write("")
        os.makedirs(f"{drm_sysfs}/renderD128/device", exist_ok=True)
        os.symlink(f"/sys/bus/platform/drivers/{driver_name}", f"{drm_sysfs}/renderD128/device/driver")

def write_schedstat(pid, tid, cpu_ns):
    with open(f"{rt_proc}/{pid}/task/{tid}/schedstat", "w") as f:
        f.write(f"{int(cpu_ns)} 0 10\n")

def make_hypr_proc(pid, comm, owner, starttime, exe_target=hypr_bin, sibling_tids=(), cpu_ns=1_000_000_000):
    pdir = f"{rt_proc}/{pid}"
    os.makedirs(f"{pdir}/task", exist_ok=True)
    with open(f"{pdir}/status", "w") as f:
        f.write(f"Name:\t{comm}\nTgid:\t{pid}\nPPid:\t1\nUid:\t{owner}\t{owner}\t{owner}\t{owner}\n")
    with open(f"{pdir}/comm", "w") as f:
        f.write(f"{comm}\n")
    with open(f"{pdir}/cgroup", "w") as f:
        f.write(f"0::/user.slice/user-{uid}.slice/user@{uid}.service/session.slice\n")
    exe_link = f"{pdir}/exe"
    if os.path.lexists(exe_link):
        os.unlink(exe_link)
    if exe_target is not None:
        os.symlink(exe_target, exe_link)
    fields = f"S 1 1 1 0 0 0 0 0 0 0 0 0 0 0 10 -10 {1 + len(sibling_tids)} 0 {starttime}"
    with open(f"{pdir}/stat", "w") as f:
        f.write(f"{pid} ({comm}) {fields}\n")
    for tid, tname in [(pid, comm)] + list(sibling_tids):
        os.makedirs(f"{pdir}/task/{tid}", exist_ok=True)
        with open(f"{pdir}/task/{tid}/comm", "w") as f:
            f.write(f"{tname}\n")
        with open(f"{pdir}/task/{tid}/stat", "w") as f:
            f.write(f"{tid} ({tname}) {fields}\n")
        write_schedstat(pid, tid, cpu_ns)

make_hypr_proc(900, "Hyprland", uid, starttime=4242, exe_target=hypr_bin, sibling_tids=[(901, "Hyprland:gdrv0"), (902, "Hyprland:cs0")])
make_hypr_proc(910, "start-hyprland", uid, starttime=4000, exe_target=hypr_bin)
make_hypr_proc(920, "Hyprland", uid + 1, starttime=4300, exe_target=hypr_bin)
make_hypr_proc(930, "Hyprland", uid, starttime=4400, exe_target=spoof_bin)

ops = RtFakeOps()
ops.seed(900, policy=focus.SCHED_NORMAL, nice=-10, prio=0, umin=0, umax=1024)
ops.seed(901, policy=focus.SCHED_NORMAL, nice=0, prio=0, umin=0, umax=1024)
ops.seed(902, policy=focus.SCHED_NORMAL, nice=0, prio=0, umin=0, umax=1024)

store = focus.StateStore()

# 1) Linux 7.3 fair_server (1000000/1000000 + fair_server/cpu0/runtime=50000000) -> ACCEPTED
with open(rt_runtime, "w") as f:
    f.write("1000000\n")
with open(rt_period, "w") as f:
    f.write("1000000\n")
with open(fair_server, "w") as f:
    f.write("50000000\n")
setup_drm("asahi")
mgr = focus.CompositorRtManager(uid, ops, state_store=store, kernel_release="7.3.0-asahi")
assert mgr._check_rt_bandwidth() is True, "Linux 7.3 fair_server (50ms) must be accepted"

# 2) Debugfs unmounted on Linux 7.3 with 1000000/1000000 -> ACCEPTED; on Linux 6.11 -> REJECTED
os.unlink(fair_server)
assert mgr._check_rt_bandwidth() is True, "Linux >= 6.12 with positive rt_runtime and unmounted debugfs accepted"
mgr_old = focus.CompositorRtManager(uid, ops, state_store=store, kernel_release="6.11.5")
assert mgr_old._check_rt_bandwidth() is False, "Linux < 6.12 with 1000000/1000000 must be rejected"

# 3) Legacy RT throttling (950000/1000000) -> ACCEPTED even on old kernel
with open(rt_runtime, "w") as f:
    f.write("950000\n")
assert mgr_old._check_rt_bandwidth() is True, "legacy 950000/1000000 RT throttling must be accepted"

# 4) Unthrottled (-1) without fair_server -> REJECTED (both _check_rt_bandwidth and attach)
with open(rt_runtime, "w") as f:
    f.write("-1\n")
assert mgr._check_rt_bandwidth() is False, "-1 without fair_server must be rejected"
assert mgr.attach(900, uclamp_min=512) is False, "attach must skip RT when unthrottled (-1)"
assert ops.attrs[900].sched_policy == focus.SCHED_NORMAL

# 4b) fair_server explicitly 0 -> REJECTED even on Linux 7.3 with positive rt_runtime
with open(rt_runtime, "w") as f:
    f.write("1000000\n")
with open(fair_server, "w") as f:
    f.write("0\n")
assert mgr._check_rt_bandwidth() is False, "fair_server/runtime=0 must be rejected"

# 4c) Multi-CPU fair_server hardening: NO_FAIR_SERVER checked first, ALL online CPUs required, no fallthrough!
os.makedirs(f"{focus.CPU_ROOT}", exist_ok=True)
with open(f"{focus.CPU_ROOT}/online", "w") as f:
    f.write("0-2\n")
os.makedirs(f"{debug_sched}/fair_server", exist_ok=True)
for c in range(4):
    cdir = f"{debug_sched}/fair_server/cpu{c}"
    os.makedirs(cdir, exist_ok=True)
    with open(f"{cdir}/runtime", "w") as f:
        f.write("50000000\n")
    with open(f"{cdir}/period", "w") as f:
        f.write("1000000000\n")
# Offline cpu3 with runtime=0 is fine when all online CPUs (0-2) have 0 < runtime < period.
with open(f"{debug_sched}/fair_server/cpu3/runtime", "w") as f:
    f.write("0\n")
with open(rt_runtime, "w") as f:
    f.write("-1\n")
assert mgr._check_rt_bandwidth() is True, "all online CPUs active in fair_server must pass"

# NO_FAIR_SERVER in sched/features MUST override active fair_server/cpu*!
with open(f"{debug_sched}/features", "w") as f:
    f.write("GENTLE_FAIR_SLEEPERS NO_FAIR_SERVER\n")
assert mgr._check_rt_bandwidth() is False, "NO_FAIR_SERVER must reject even when fair_server/cpu* > 0"

# Single online CPU runtime=0 MUST fail even with FAIR_SERVER in sched/features and Linux 7.3 positive rt_runtime!
with open(rt_runtime, "w") as f:
    f.write("1000000\n")
with open(f"{debug_sched}/features", "w") as f:
    f.write("GENTLE_FAIR_SLEEPERS FAIR_SERVER\n")
with open(f"{debug_sched}/fair_server/cpu2/runtime", "w") as f:
    f.write("0\n")
assert mgr._check_rt_bandwidth() is False, "single online CPU runtime=0 must fail without fallthrough"

# Missing online CPU entry in fair_server/ MUST fail!
with open(f"{debug_sched}/fair_server/cpu2/runtime", "w") as f:
    f.write("50000000\n")
with open(f"{focus.CPU_ROOT}/online", "w") as f:
    f.write("0-4\n")
assert mgr._check_rt_bandwidth() is False, "missing online CPU fair_server dir must fail"

# Restore valid all-online fair_server (0-2 active) + clean features
with open(f"{focus.CPU_ROOT}/online", "w") as f:
    f.write("0-2\n")
os.unlink(f"{debug_sched}/features")
with open(fair_server, "w") as f:
    f.write("50000000\n")

# 5) Hardware DRM render node safety (M3 softpipe/llvmpipe protection):
#    missing renderD*, vgem, and vkms must all skip RT promotion!
setup_drm(None)
assert focus.has_hardware_drm_render_node() is False
assert mgr.attach(900, uclamp_min=512) is False, "missing render node must skip RT"
setup_drm("vgem")
assert focus.has_hardware_drm_render_node() is False
assert mgr.attach(900, uclamp_min=512) is False, "vgem render node must skip RT"
setup_drm("vkms")
assert focus.has_hardware_drm_render_node() is False
assert mgr.attach(900, uclamp_min=512) is False, "vkms render node must skip RT"
setup_drm("asahi")
assert focus.has_hardware_drm_render_node() is True

# 6) /proc/<pid>/exe verification: rejects wrong exe, non-root owner, group-writable, symlink, start-hyprland, foreign UID
assert mgr.attach(910, uclamp_min=512) is False
assert mgr.attach(920, uclamp_min=512) is False
assert mgr.attach(930, uclamp_min=512) is False, "wrong /proc/<pid>/exe path must be rejected"
if uid != 0:
    focus.HYPRLAND_EXE_UID = 0
    assert focus.verify_hyprland_exe(900) is False, "non-root /proc/<pid>/exe spoof must be rejected"
    assert mgr.attach(900, uclamp_min=512) is False
    focus.HYPRLAND_EXE_UID = uid
os.chmod(hypr_bin, 0o775)
assert focus.verify_hyprland_exe(900) is False, "group-writable Hyprland binary must be rejected"
os.chmod(hypr_bin, 0o755)

# 7) Successful RT promotion: ONLY tid 900, SCHED_RR prio 5, RESET_ON_FORK, explicit uclamp_min, ZERO prlimit64 calls!
assert mgr.attach(900, uclamp_min=512, now=100.0) is True
assert ops.attrs[900].sched_policy == focus.SCHED_RR
assert ops.attrs[900].sched_priority == 5
assert ops.attrs[900].sched_flags == (
    focus.SCHED_FLAG_RESET_ON_FORK | focus.SCHED_FLAG_UTIL_CLAMP_MIN | focus.SCHED_FLAG_UTIL_CLAMP_MAX
)
assert ops.attrs[900].sched_util_min == 512
assert ops.attrs[900].sched_util_max == 1024
assert ops.attrs[901].sched_policy == focus.SCHED_NORMAL and ops.attrs[902].sched_policy == focus.SCHED_NORMAL
assert not any(c[1] in (901, 902) for c in ops.calls)
assert not any(c[0] == "prlimit64" for c in ops.calls), "ZERO prlimit64/RLIMIT_RTTIME calls allowed"
assert os.path.exists(focus.STATE_FILE)

# Explicit uclamp_min toggles cleanly between 0 (low-power / battery idle) and 512 (AC / active)
mgr.update(low_power=True, on_ac=True, active_input_or_workload=True, now=100.5)
assert ops.attrs[900].sched_util_min == 0
mgr.update(low_power=False, on_ac=False, active_input_or_workload=False, now=101.0)
assert ops.attrs[900].sched_util_min == 0
mgr.update(low_power=False, on_ac=False, active_input_or_workload=True, now=101.5)
assert ops.attrs[900].sched_util_min == 512
mgr.update(low_power=False, on_ac=True, active_input_or_workload=False, now=102.0)
assert ops.attrs[900].sched_util_min == 512

# 8) Daemon-side schedstat runaway watchdog:
#    Normal load (0.4s CPU in 1.0s) stays RT; spinning > 1.5s inside <= 2.0s auto-demotes to CFS for the session!
write_schedstat(900, 900, 1_400_000_000)
mgr.update(low_power=False, on_ac=True, active_input_or_workload=True, now=103.0)
assert mgr.active is True and ops.attrs[900].sched_policy == focus.SCHED_RR
write_schedstat(900, 900, 3_050_000_000)  # +1.65s CPU in 1.7s window (> 1.5s in <= 2.0s)
mgr.update(low_power=False, on_ac=True, active_input_or_workload=True, now=104.7)
assert mgr.active is False and mgr.demoted_for_session is True
assert ops.attrs[900].sched_policy == focus.SCHED_NORMAL and ops.attrs[900].sched_nice == -10
assert ops.attrs[900].sched_util_min == 0 and ops.user_defined[900] == [False, False]
assert not os.path.exists(focus.STATE_FILE)
assert mgr.attach(900, uclamp_min=512, now=105.0) is False, "must stay demoted for session after runaway"

# 8b) Watchdog survives > 2.0 s stalls without emptying window, ignores benign stall, and retains hypr_pid on restore failure!
mgr_stall = focus.CompositorRtManager(uid, ops, state_store=focus.StateStore(), kernel_release="7.3.0-asahi")
write_schedstat(900, 900, 1_000_000_000)
assert mgr_stall.attach(900, uclamp_min=512, now=150.0) is True
# Benign 4.0 s stall with 0.3 s CPU -> must NOT false-positive.
write_schedstat(900, 900, 1_300_000_000)
assert mgr_stall.check_watchdog(154.0) is False and mgr_stall.active is True
# Runaway 3.0 s stall (> 2.0 s window) burning 2.8 s CPU -> MUST trigger even with transient restore failure!
ops.fail_setattr_errno = errno.EAGAIN
write_schedstat(900, 900, 4_100_000_000)
assert mgr_stall.check_watchdog(157.0) is True
assert mgr_stall.demoted_for_session is True
assert mgr_stall.hypr_pid == 900 and mgr_stall.active is True, "transient restore failure must retain hypr_pid"
ops.fail_setattr_errno = None
# Next update() retries restore() and clears hypr_pid only once sched_setattr succeeds!
mgr_stall.update(low_power=False, on_ac=True, active_input_or_workload=True, now=157.5)
assert mgr_stall.hypr_pid is None and mgr_stall.active is False
assert ops.attrs[900].sched_policy == focus.SCHED_NORMAL and ops.attrs[900].sched_nice == -10

# 8c) Crash-restart adoption: retained state.json adopts live SCHED_RR compositor with original CFS baseline + watchdog!
ops.seed(900, policy=focus.SCHED_RR, nice=0, prio=5, umin=512, umax=1024)
write_schedstat(900, 900, 500_000_000)
pre_crash = focus.StateStore()
pre_crash.set_compositor_rt(900, 4242, focus.SCHED_NORMAL, -10, 0, 0, 1024, flush=True)
restarted_store = focus.StateStore()
assert restarted_store.load() is True
mgr_adopt = focus.CompositorRtManager(uid, ops, state_store=restarted_store, kernel_release="7.3.0-asahi")
assert mgr_adopt.adopt_from_state(peer_pid=900, now=180.0) is True
assert mgr_adopt.active is True and mgr_adopt.hypr_pid == 900
assert mgr_adopt.orig_sched == (focus.SCHED_NORMAL, -10, 0, 0, 1024)
write_schedstat(900, 900, 2_300_000_000)
assert mgr_adopt.check_watchdog(181.5) is True
assert ops.attrs[900].sched_policy == focus.SCHED_NORMAL and ops.attrs[900].sched_nice == -10
assert not os.path.exists(focus.STATE_FILE)

# Non-adopted already-RT Hyprland must NEVER be overwritten by attach()!
ops.seed(900, policy=focus.SCHED_FIFO, nice=0, prio=10, umin=0, umax=1024)
mgr_ext_rt = focus.CompositorRtManager(uid, ops, state_store=focus.StateStore(), kernel_release="7.3.0-asahi")
assert mgr_ext_rt.attach(900, uclamp_min=512, now=190.0) is False
assert ops.attrs[900].sched_policy == focus.SCHED_FIFO and ops.attrs[900].sched_priority == 10
ops.seed(900, policy=focus.SCHED_NORMAL, nice=-10, prio=0, umin=0, umax=1024)

# 9) Unified crash recovery + strict starttime + fail-safe retention
mgr_rec = focus.CompositorRtManager(uid, ops, state_store=focus.StateStore(), kernel_release="7.3.0-asahi")
assert mgr_rec.attach(900, uclamp_min=512, now=200.0) is True
assert ops.attrs[900].sched_policy == focus.SCHED_RR and os.path.exists(focus.STATE_FILE)
# Failed restore (EPERM) must NOT clear state file!
ops.fail_setattr_errno = errno.EPERM
assert focus.recover_state(ops) is False
assert os.path.exists(focus.STATE_FILE), "failed compositor restore must NOT unlink state file"
ops.fail_setattr_errno = None
# Successful recovery restores original CFS policy/nice/UCLAMP_RESET and unlinks state file!
assert focus.recover_state(ops) is True
assert ops.attrs[900].sched_policy == focus.SCHED_NORMAL and ops.attrs[900].sched_nice == -10
assert ops.user_defined[900] == [False, False]
assert not os.path.exists(focus.STATE_FILE)

# Mismatched starttime in state file must NOT touch reused PID, and cleans up state file
st_reuse = focus.StateStore()
st_reuse.set_compositor_rt(900, 999999, 0, 0, 0, 0, 1024, flush=True)
ops.seed(900, policy=focus.SCHED_RR, nice=0, prio=5, umin=512, umax=1024)
assert focus.recover_state(ops) is True
assert ops.attrs[900].sched_policy == focus.SCHED_RR, "mismatched starttime must not modify unrelated process"
assert not os.path.exists(focus.STATE_FILE)

# Strict restore(): if /proc/<pid>/stat disappears (cur_start is None), restore() must NOT touch pid!
ops.seed(900, policy=focus.SCHED_NORMAL, nice=-10, prio=0, umin=0, umax=1024)
mgr_strict = focus.CompositorRtManager(uid, ops, state_store=focus.StateStore(), kernel_release="7.3.0-asahi")
assert mgr_strict.attach(900, uclamp_min=512, now=300.0) is True
os.unlink(f"{rt_proc}/900/stat")
ops.calls.clear()
assert mgr_strict.restore() is True
assert ops.calls == [], f"restore() with cur_start is None must NOT call sched_setattr: {ops.calls}"
assert not os.path.exists(focus.STATE_FILE)

# 10) End-to-end isolated run() via real SO_PEERCRED on .socket2.sock (with explicit topology, zero host reads)
self_pid = os.getpid()
sibling_tid = self_pid + 50000
make_hypr_proc(self_pid, "Hyprland", uid, starttime=7777, exe_target=hypr_bin, sibling_tids=[(sibling_tid, "Hyprland:gdrv0")])
os.makedirs(f"{rt}/ps/ac", exist_ok=True)
with open(f"{rt}/ps/ac/type", "w") as f:
    f.write("Mains\n")
with open(f"{rt}/ps/ac/online", "w") as f:
    f.write("1\n")

topo = focus.Topology(
    all_cpus=set(range(14)), p_policies=[], e_policies=[], solo_cpu=9,
    solo_cluster={9, 10, 11, 12, 13}, other_cpus=set(range(9)), other_p_cpus={4, 5, 6, 7, 8},
    all_p_cpus=set(range(4, 14)), e_cpus={0, 1, 2, 3}, e_cap=383, max_cap=1024,
    asymmetric=True, tier3_uclamp_max=352, tier3_uclamp_max_pct="34.38",
    default_boost=819, stage1_min_boost=512,
)

# Verify run() rejects a session whose peer /proc/<pid>/exe fails verification!
if uid != 0:
    bad_dir = f"{rt}/rt-sess-bad"
    os.makedirs(bad_dir, exist_ok=True)
    bad_ev = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    bad_ev.bind(f"{bad_dir}/.socket2.sock")
    bad_ev.listen()
    focus.HYPRLAND_EXE_UID = 0
    try:
        assert focus.run(uid, bad_dir, ops=RtFakeOps(), topology=topo, rt_compositor=True, qos_enabled=False) is False
    finally:
        focus.HYPRLAND_EXE_UID = uid
        bad_ev.close()

for rt_flag in (True, False):
    sdir = f"{rt}/rt-sess-{rt_flag}"
    os.makedirs(sdir, exist_ok=True)
    req_s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    req_s.bind(f"{sdir}/.socket.sock")
    req_s.listen()
    ev_s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    ev_s.bind(f"{sdir}/.socket2.sock")
    ev_s.listen()

    def _ans(rs=req_s):
        while True:
            try:
                c, _ = rs.accept()
            except OSError:
                return
            with c:
                cmd = c.recv(64)
                c.sendall(b"{}" if cmd == b"j/activewindow" else b"[]")

    seen_rr = {"ok": False}
    live_ops = RtFakeOps()
    live_ops.seed(self_pid, policy=focus.SCHED_NORMAL, nice=-10, prio=0, umin=0, umax=1024)
    live_ops.seed(sibling_tid, policy=focus.SCHED_NORMAL, nice=0, prio=0, umin=0, umax=1024)

    def _drv(es=ev_s, lops=live_ops, flag=rt_flag, box=seen_rr):
        conn, _ = es.accept()
        try:
            time.sleep(0.15)
            if flag:
                box["ok"] = (
                    lops.attrs[self_pid].sched_policy == focus.SCHED_RR
                    and lops.attrs[self_pid].sched_util_min == 384
                )
            else:
                box["ok"] = lops.attrs[self_pid].sched_policy == focus.SCHED_NORMAL
        finally:
            conn.close()
            os.kill(os.getpid(), signal.SIGTERM)

    threading.Thread(target=_ans, daemon=True).start()
    threading.Thread(target=_drv, daemon=True).start()
    focus.stop_on_signals()
    try:
        assert focus.run(uid, sdir, ops=live_ops, topology=topo, rt_compositor=rt_flag, qos_enabled=False)
    except SystemExit:
        pass
    req_s.close()
    ev_s.close()

    assert seen_rr["ok"], f"rt_compositor={rt_flag} did not produce expected scheduling state"
    assert not any(c[0] == "prlimit64" for c in live_ops.calls), "ZERO prlimit64 calls in run()"
    if rt_flag:
        assert live_ops.attrs[self_pid].sched_policy == focus.SCHED_NORMAL
        assert live_ops.attrs[self_pid].sched_nice == -10
        assert live_ops.attrs[sibling_tid].sched_policy == focus.SCHED_NORMAL
        assert not os.path.exists(focus.STATE_FILE)

# 11) Topology-aware CompositorRtManager active uclamp_min: T6041 (e_cap=383) -> 384 (not 512)
make_hypr_proc(900, "Hyprland", uid, starttime=4242, exe_target=hypr_bin)
ops.seed(900, policy=focus.SCHED_NORMAL, nice=-10, prio=0, umin=0, umax=1024)
mgr_t6041 = focus.CompositorRtManager(uid, ops, topology=topo, state_store=focus.StateStore(), kernel_release="7.3.0-asahi")
assert mgr_t6041.active_uclamp_min == 384
assert mgr_t6041.attach(900, uclamp_min=mgr_t6041.active_uclamp_min, now=400.0) is True
assert ops.attrs[900].sched_util_min == 384, f"T6041 RT compositor must use 384, got {ops.attrs[900].sched_util_min}"
mgr_t6041.update(low_power=False, on_ac=False, active_input_or_workload=False, now=400.5)
assert ops.attrs[900].sched_util_min == 0
mgr_t6041.update(low_power=False, on_ac=False, active_input_or_workload=True, now=401.0)
assert ops.attrs[900].sched_util_min == 384
mgr_t6041.update(low_power=False, on_ac=True, active_input_or_workload=False, now=401.5)
assert ops.attrs[900].sched_util_min == 384
mgr_t6041.update(low_power=True, on_ac=True, active_input_or_workload=True, now=402.0)
assert ops.attrs[900].sched_util_min == 0
assert mgr_t6041.restore() is True
PY
pass 'verifies RT compositor fair_server/legacy/unthrottled checks, DRM render-node gate, /proc/<pid>/exe verify, schedstat runaway watchdog, zero RLIMIT_RTTIME, topology-aware uclamp_min (384 on T6041), and unified crash recovery'

# ---------------------------------------------------------------------------
# 8. Scroll/typing E-core efficiency, click-burst expiry, heavy JS burst,
#    fullscreen game preservation, and evdev event classification
# ---------------------------------------------------------------------------
python3 -B -I - "$ROOT/bin/omarchy-mac-focus-boost" "$work" <<'PY'
import ctypes
import importlib.machinery
import importlib.util
import json
import os
import signal
import socket
import struct
import sys
import threading
import time

bin_path, work = sys.argv[1], sys.argv[2]
loader = importlib.machinery.SourceFileLoader("focus", bin_path)
spec = importlib.util.spec_from_loader(loader.name, loader)
focus = importlib.util.module_from_spec(spec)
sys.modules["focus"] = focus
loader.exec_module(focus)

t_max = focus.Topology(
    all_cpus=set(range(14)), p_policies=[], e_policies=[], solo_cpu=9,
    solo_cluster={9, 10, 11, 12, 13}, other_cpus=set(range(9)), other_p_cpus={4, 5, 6, 7, 8},
    all_p_cpus=set(range(4, 14)), e_cpus={0, 1, 2, 3}, e_cap=383, max_cap=1024,
    asymmetric=True, tier3_uclamp_max=352, tier3_uclamp_max_pct="34.38",
    default_boost=819, stage1_min_boost=512,
)

def ev(ev_type, code, value, sec=0, usec=0):
    return struct.pack(focus.INPUT_EVENT_FMT, sec, usec, ev_type, code, value)

# 1) evdev classification: scroll, trackpad touch, typing -> saw_burst=False; click/Enter/tap -> saw_burst=True
scroll_wheel = ev(0x02, 8, -1) + ev(0x02, 11, -120) + ev(0x00, 0, 0)
mouse_motion = ev(0x02, 0, 5) + ev(0x02, 1, -3) + ev(0x00, 0, 0)
assert focus.classify_input_bytes(scroll_wheel) == (True, False)
assert focus.classify_input_bytes(mouse_motion) == (True, False)
trackpad_scroll = ev(0x01, 330, 1) + ev(0x01, 333, 1) + ev(0x03, 54, 400) + ev(0x00, 0, 0)
assert focus.classify_input_bytes(trackpad_scroll) == (True, False)
typing_keys = ev(0x01, 30, 1) + ev(0x01, 30, 2) + ev(0x01, 30, 0) + ev(0x01, 57, 1) + ev(0x01, 108, 1)
assert focus.classify_input_bytes(typing_keys) == (True, False)
click_press = ev(0x01, 272, 1) + ev(0x00, 0, 0)
assert focus.classify_input_bytes(click_press) == (True, True)
click_release = ev(0x01, 272, 0) + ev(0x00, 0, 0)
assert focus.classify_input_bytes(click_release) == (True, False)
enter_press = ev(0x01, 28, 1) + ev(0x00, 0, 0)
assert focus.classify_input_bytes(enter_press) == (True, True)
assert focus.classify_input_bytes(b"") == (False, False)

# 1b) S1: Touchpad tap-to-click detection (short 1-finger tap bursts; 2-finger scroll, long drag, big travel do NOT)
ts_tap = focus.TouchTapState()
assert focus.classify_input_bytes(ev(0x01, 330, 1, 10, 0) + ev(0x01, 325, 1, 10, 0) + ev(0x03, 53, 500, 10, 0), tap_state=ts_tap) == (True, False)
assert focus.classify_input_bytes(ev(0x03, 53, 510, 10, 50000) + ev(0x01, 330, 0, 10, 100000), tap_state=ts_tap) == (True, True), "short 1-finger tap must burst"

# 1-finger tap on EVIOCSMASK key fd (no EV_ABS)
ts_masked = focus.TouchTapState()
assert focus.classify_input_bytes(ev(0x01, 330, 1, 20, 0) + ev(0x01, 325, 1, 20, 0), tap_state=ts_masked) == (True, False)
assert focus.classify_input_bytes(ev(0x01, 330, 0, 20, 120000) + ev(0x01, 325, 0, 20, 120000), tap_state=ts_masked) == (True, True)

# 2-finger scroll (even short <= 250ms) must NEVER burst
ts_scroll = focus.TouchTapState()
assert focus.classify_input_bytes(ev(0x01, 330, 1, 30, 0) + ev(0x01, 333, 1, 30, 0), tap_state=ts_scroll) == (True, False)
assert focus.classify_input_bytes(ev(0x01, 330, 0, 30, 100000) + ev(0x01, 333, 0, 30, 100000), tap_state=ts_scroll) == (True, False), "2-finger scroll must not tap-burst"
# 2-finger tool arriving before BTN_TOUCH must also suppress tap
ts_scroll2 = focus.TouchTapState()
assert focus.classify_input_bytes(ev(0x01, 333, 1, 31, 0) + ev(0x01, 330, 1, 31, 0) + ev(0x01, 330, 0, 31, 80000) + ev(0x01, 333, 0, 31, 80000), tap_state=ts_scroll2) == (True, False)

# Long 1-finger drag (> 250ms) must NOT burst
ts_drag = focus.TouchTapState()
assert focus.classify_input_bytes(ev(0x01, 330, 1, 40, 0) + ev(0x01, 330, 0, 40, 400000), tap_state=ts_drag) == (True, False)

# Short 1-finger flick with large ABS_MT_POSITION travel must NOT burst
ts_flick = focus.TouchTapState()
assert focus.classify_input_bytes(
    ev(0x01, 330, 1, 50, 0) + ev(0x03, 53, 100, 50, 0) + ev(0x03, 53, 400, 50, 80000) + ev(0x01, 330, 0, 50, 100000),
    tap_state=ts_flick,
) == (True, False)

# Physical click during touch already bursts on press, must NOT double-burst on touch release
ts_phys = focus.TouchTapState()
assert focus.classify_input_bytes(ev(0x01, 330, 1, 60, 0) + ev(0x01, 272, 1, 60, 20000), tap_state=ts_phys) == (True, True)
assert focus.classify_input_bytes(ev(0x01, 272, 0, 60, 60000) + ev(0x01, 330, 0, 60, 80000), tap_state=ts_phys) == (True, False)

# 1c) S6: EVIOCSMASK ioctl construction & bitmap layout (EV_SYN allows only EV_KEY; EV_KEY filters typing/motion)
ioctl_records = []
def _fake_ioctl(fd, req, mask):
    raw = ctypes.string_at(mask.codes_ptr, mask.codes_size)
    ioctl_records.append((fd, req, mask.type, mask.codes_size, raw))
    return 0

assert focus.apply_evdev_key_mask(99, ioctl_fn=_fake_ioctl) is True
assert len(ioctl_records) == 2
word_sz = ctypes.sizeof(ctypes.c_ulong)
syn_rec, key_rec = ioctl_records
assert syn_rec[1] == focus.EVIOCSMASK and syn_rec[2] == focus.EV_SYN and (syn_rec[3] % word_sz == 0)
assert (syn_rec[4][0] & (1 << focus.EV_KEY)) != 0
assert (syn_rec[4][0] & (1 << focus.EV_REL)) == 0 and (syn_rec[4][0] & (1 << focus.EV_ABS)) == 0
assert key_rec[1] == focus.EVIOCSMASK and key_rec[2] == focus.EV_KEY and (key_rec[3] % word_sz == 0)
def _bit_set(buf, code):
    return bool(buf[code // 8] & (1 << (code % 8)))
assert _bit_set(key_rec[4], 272) and _bit_set(key_rec[4], 28) and _bit_set(key_rec[4], 330) and _bit_set(key_rec[4], 333)
assert not _bit_set(key_rec[4], 30) and not _bit_set(key_rec[4], 57), "ordinary typing keys must be filtered out of key fd"

# 1c2) Inputs.refresh() pairs act_fd + EVIOCSMASK key_fd, keeps key_fd watched when activity_muted=True, and falls back on ENOTTY
ev_fake_dir = f"{work}/ev-refresh"
os.makedirs(ev_fake_dir, exist_ok=True)
ev_node_ok = f"{ev_fake_dir}/event0"
ev_node_fb = f"{ev_fake_dir}/event1"
open(ev_node_ok, "wb").close()
open(ev_node_fb, "wb").close()
orig_input_devices = focus.input_devices
try:
    focus.input_devices = lambda: {ev_node_ok}
    inp_ok = focus.Inputs(ioctl_fn=lambda fd, req, mask: 0)
    inp_ok.refresh()
    assert ev_node_ok in inp_ok.descriptors and ev_node_ok in inp_ok.key_descriptors
    kfd = inp_ok.key_descriptors[ev_node_ok]
    afd = inp_ok.descriptors[ev_node_ok]
    assert set(inp_ok.watch_fds(activity_muted=False)) == {afd, kfd}
    assert set(inp_ok.watch_fds(activity_muted=True)) == {kfd}, "key_fd must remain watched while activity_fd is muted"
    focus.input_devices = lambda: set()
    inp_ok.checked = 0.0
    inp_ok.refresh()
    assert not inp_ok.descriptors and not inp_ok.key_descriptors
    inp_ok.close()

    focus.input_devices = lambda: {ev_node_fb}
    def _enotty(fd, req, mask):
        raise OSError(25, "Inappropriate ioctl for device")
    inp_fb = focus.Inputs(ioctl_fn=_enotty)
    inp_fb.refresh()
    assert ev_node_fb in inp_fb.descriptors and ev_node_fb not in inp_fb.key_descriptors
    assert set(inp_fb.watch_fds(activity_muted=True, fallback_muted=False)) == {inp_fb.descriptors[ev_node_fb]}
    inp_fb.close()
finally:
    focus.input_devices = orig_input_devices

# 1d) M1: Broadened NON_GAME_CLASSES covers common browsers, web apps (any profile), chat, and file managers
for cls_ok in (
    "brave-browser", "vivaldi-stable", "org.mozilla.firefox",
    "org.telegram.desktop", "org.gnome.Nautilus",
    "chrome-agimnkijcaahngcdmfeangaknmldooml-Default",
    "chrome-agimnkijcaahngcdmfeangaknmldooml-Profile_1",
    "chrome-mail.google.com__-Work",
    "chrome-foo-Default",
):
    assert focus.NON_GAME_CLASSES.match(cls_ok), f"NON_GAME_CLASSES must match {cls_ok}"
for cls_game in ("demo-3d", "steam_app_1234", "custom-editor"):
    assert not focus.NON_GAME_CLASSES.match(cls_game), f"NON_GAME_CLASSES must not match {cls_game}"

# 1e) N2: Masked key_fd reads ABS_X/ABS_Y via EVIOCGABS on BTN_TOUCH press/release (0 motion wakeups)
abs_mock = {"x": 200, "y": 300, "calls": 0}
def _mock_abs_ioctl(fd, req, buf):
    if req == focus.EVIOCGABS_BASE + focus.ABS_X:
        abs_mock["calls"] += 1
        struct.pack_into(focus.INPUT_ABSINFO_FMT, buf, 0, abs_mock["x"], 0, 1000, 0, 0, 0)
        return 0
    if req == focus.EVIOCGABS_BASE + focus.ABS_Y:
        abs_mock["calls"] += 1
        struct.pack_into(focus.INPUT_ABSINFO_FMT, buf, 0, abs_mock["y"], 0, 1000, 0, 0, 0)
        return 0
    return 0

r_n2, w_n2 = os.pipe()
os.set_blocking(r_n2, False)
inp_n2 = focus.Inputs(ioctl_fn=_mock_abs_ioctl)
inp_n2.key_descriptors["/dev/input/fake-tp"] = r_n2
try:
    # Short (<250ms) 1-finger swipe on masked key_fd (NO EV_ABS events!): X moves 200 -> 500 (> 150) => NO burst!
    abs_mock["x"], abs_mock["y"], abs_mock["calls"] = 200, 300, 0
    os.write(w_n2, ev(0x01, 330, 1, 70, 0) + ev(0x01, 325, 1, 70, 0))
    assert inp_n2.drain_events(r_n2) == (True, False)
    abs_mock["x"] = 500
    os.write(w_n2, ev(0x01, 330, 0, 70, 100000) + ev(0x01, 325, 0, 70, 100000))
    assert inp_n2.drain_events(r_n2) == (True, False), "N2: short 1-finger swipe on masked key_fd must NOT tap-burst"
    assert abs_mock["calls"] == 4, f"expected 2 EVIOCGABS pairs (down+up), got {abs_mock['calls']}"

    # Short (<250ms) stationary 1-finger tap on masked key_fd: X moves 200 -> 210 (<= 150) => bursts!
    abs_mock["x"], abs_mock["y"], abs_mock["calls"] = 200, 300, 0
    os.write(w_n2, ev(0x01, 330, 1, 71, 0) + ev(0x01, 325, 1, 71, 0))
    assert inp_n2.drain_events(r_n2) == (True, False)
    abs_mock["x"], abs_mock["y"] = 210, 305
    os.write(w_n2, ev(0x01, 330, 0, 71, 100000) + ev(0x01, 325, 0, 71, 100000))
    assert inp_n2.drain_events(r_n2) == (True, True), "N2: stationary 1-finger tap on masked key_fd must tap-burst"
    assert abs_mock["calls"] == 4
finally:
    inp_n2.close()
    os.close(w_n2)

# 2) Browser scrolling (helium, 0.25 cores, scroll events) -> eff_boost == 0 on BOTH AC and battery
for on_ac in (True, False):
    active_app = focus.evaluate_active_app(False, 0.25, low_power=False, boost=819, on_ac=on_ac)
    hf, hh, im, ga = focus.evaluate_heavy_focus(
        False, 0, 0, 0.25, 0.07, True, True, False, is_non_game=True, on_ac=on_ac, recent_input=True
    )
    assert hf is False and ga is False
    saw_any, saw_burst = focus.classify_input_bytes(scroll_wheel + trackpad_scroll)
    eff = focus.compute_eff_boost(
        t_max, 819, low_power=False, heavy_focus=hf, active_app=active_app,
        is_non_game=bool(focus.NON_GAME_CLASSES.match("helium")),
        fullscreen=False, click_burst_active=saw_burst, input_hold_active=saw_any,
    )
    assert eff == 0, f"browser scroll (on_ac={on_ac}) must stay at uclamp_min=0, got {eff}"

# 2b) B2 + M5: AC long hands-off browser/terminal runs (> 60s, recent_input=False) stay boosted at 0.8 cores!
hf, hh, im, ga = focus.evaluate_heavy_focus(
    False, 0, 0, 0.80, 0.0, True, False, False, is_non_game=True, on_ac=True, recent_input=False
)
assert hf is True, "AC hands-off run at 0.8 cores must latch heavy_focus even with recent_input=False"
hf2, hh2, im2, ga2 = focus.evaluate_heavy_focus(
    hf, hh, im, 0.40, 0.0, True, False, False, is_non_game=True, on_ac=True, recent_input=False
)
assert hf2 is True, "AC hands-off run must keep 0.35 exit threshold regardless of input age"
# Battery hands-off at 0.80 cores still requires 1.50 cores
hf_bat, _, _, _ = focus.evaluate_heavy_focus(
    False, 0, 0, 0.80, 0.0, True, False, False, is_non_game=True, on_ac=False, recent_input=False
)
assert hf_bat is False, "battery hands-off run at 0.80 cores must stay unboosted"

# 2c) B3 + N1: AC WebGL/GPU non-games enter at >=25% GPU and stay boosted down to >=12% GPU;
#     battery non-games NEVER use GPU signals; CPU-triggered bursts MUST exit at 0.25 cores + 15% GPU on BOTH AC and battery!
hf_gl, hh_gl, im_gl, ga_gl = focus.evaluate_heavy_focus(
    False, 0, 0, 0.40, 0.90, True, True, False, is_non_game=True, on_ac=True, recent_input=True, gpu_latched=False
)
assert hf_gl is True and ga_gl is True, "AC WebGL/GPU non-game must enter heavy_focus + gpu_active"
# GPU-triggered heavy_focus on AC stays boosted down to >= 12% GPU (15% holds!)
hf_gl2, hh_gl2, im_gl2, ga_gl2 = focus.evaluate_heavy_focus(
    hf_gl, hh_gl, im_gl, 0.25, 0.15, True, True, False, is_non_game=True, on_ac=True, recent_input=True, gpu_latched=ga_gl
)
assert hf_gl2 is True and ga_gl2 is True, "AC GPU-latched non-game must stay boosted at 15% GPU"
# Drops after 2 misses at 5% GPU + 0.10 cores
hf_gl3, hh_gl3, im_gl3, ga_gl3 = focus.evaluate_heavy_focus(
    hf_gl2, hh_gl2, im_gl2, 0.10, 0.05, True, True, False, is_non_game=True, on_ac=True, recent_input=True, gpu_latched=ga_gl2
)
assert hf_gl3 is True and im_gl3 == 1
hf_gl4, hh_gl4, im_gl4, ga_gl4 = focus.evaluate_heavy_focus(
    hf_gl3, hh_gl3, im_gl3, 0.10, 0.05, True, True, False, is_non_game=True, on_ac=True, recent_input=True, gpu_latched=ga_gl3
)
assert hf_gl4 is False and ga_gl4 is False
# AC fallback without fdinfo when gpu_full=True and cores >= 0.50
hf_fb, _, _, ga_fb = focus.evaluate_heavy_focus(
    False, 0, 0, 0.55, 0.0, True, False, True, is_non_game=True, on_ac=True, recent_input=False, gpu_latched=False
)
assert hf_fb is True and ga_fb is True, "AC non-game gpu_full fallback must get heavy_focus + gpu_active"
# N1: On battery, GPU signals NEVER trigger heavy_focus for NON_GAME_CLASSES (even at 90% GPU)
hf_bat_gpu, _, _, ga_bat_gpu = focus.evaluate_heavy_focus(
    False, 0, 0, 0.40, 0.90, True, True, True, is_non_game=True, on_ac=False, recent_input=True, gpu_latched=False
)
assert hf_bat_gpu is False and ga_bat_gpu is False, "N1: battery non-game must ignore GPU signals"
# N1: CPU entry (>=0.65 cores) followed by 0.25 cores + 15% GPU MUST exit after 2 misses on BOTH AC and battery!
for on_ac in (True, False):
    hf_c, hh_c, im_c, ga_c = focus.evaluate_heavy_focus(
        False, 0, 0, 0.70, 0.15, True, True, False, is_non_game=True, on_ac=on_ac, recent_input=True, gpu_latched=False
    )
    assert hf_c is True and ga_c is False, f"CPU-only entry (on_ac={on_ac}) must not set gpu_latched"
    hf_c, hh_c, im_c, ga_c = focus.evaluate_heavy_focus(
        hf_c, hh_c, im_c, 0.25, 0.15, True, True, False, is_non_game=True, on_ac=on_ac, recent_input=True, gpu_latched=ga_c
    )
    assert hf_c is True and im_c == 1, f"1st miss at 0.25 cores + 15% GPU (on_ac={on_ac}) should increment idle_misses"
    hf_c, hh_c, im_c, ga_c = focus.evaluate_heavy_focus(
        hf_c, hh_c, im_c, 0.25, 0.15, True, True, False, is_non_game=True, on_ac=on_ac, recent_input=True, gpu_latched=ga_c
    )
    assert hf_c is False and ga_c is False, f"N1: CPU entry followed by 0.25 cores + 15% GPU must exit after 2 misses (on_ac={on_ac})"

# 3) Windowed Electron / editor typing (0.24 cores, AC, even with latched active_app) -> eff_boost == 0
for wcls in ("electron", "custom-editor"):
    active_fresh = focus.evaluate_active_app(False, 0.24, low_power=False, boost=819, on_ac=True)
    assert active_fresh is False
    active_latched = focus.evaluate_active_app(True, 0.24, low_power=False, boost=819, on_ac=True)
    assert active_latched is True
    saw_any, saw_burst = focus.classify_input_bytes(typing_keys)
    for act in (active_fresh, active_latched):
        eff = focus.compute_eff_boost(
            t_max, 819, low_power=False, heavy_focus=False, active_app=act,
            is_non_game=bool(focus.NON_GAME_CLASSES.match(wcls)),
            fullscreen=False, click_burst_active=saw_burst, input_hold_active=saw_any,
        )
        assert eff == 0, f"typing in {wcls} (active_app={act}) at 0.24 cores AC must stay at 0, got {eff}"

# 3b) S3: Lighter windowed games with GPU activity (0.8 cores / 20% GPU) keep Stage-1 floor (512), NOT 0!
assert focus.is_windowed_gpu_active(0.20, True, True, False, cores=0.80) is True
assert focus.is_windowed_gpu_active(0.02, True, True, False, cores=0.24) is False
assert focus.is_windowed_gpu_active(0.0, True, False, False, cores=0.80) is True
assert focus.is_windowed_gpu_active(0.0, True, False, False, cores=0.24) is False
assert focus.compute_eff_boost(
    t_max, 819, low_power=False, heavy_focus=False, active_app=True,
    is_non_game=False, fullscreen=False, click_burst_active=False,
    input_hold_active=False, windowed_gpu_active=True,
) == 512, "windowed GPU-active game must keep bounded Stage-1 floor 512 on AC"
assert focus.compute_eff_boost(
    t_max, 819, low_power=False, heavy_focus=False, active_app=True,
    is_non_game=True, fullscreen=False, click_burst_active=False,
    input_hold_active=False, windowed_gpu_active=True,
) == 0, "NON_GAME_CLASSES must not get windowed Stage-1 floor"

# 3c) S4: Fullscreen browser/video must NEVER trigger AC fullscreen game isolation
assert focus.is_fullscreen_game_isolation(True, True, False, is_non_game=True) is False
assert focus.is_fullscreen_game_isolation(True, True, False, is_non_game=False) is True
assert focus.is_fullscreen_game_isolation(True, True, True, is_non_game=False) is False

# 4) Heavy browser benchmark (helium, 1.2 cores, active, AC & battery) -> immediate heavy_focus & eff_boost == 819
for on_ac in (True, False):
    hf, hh, im, ga = focus.evaluate_heavy_focus(
        False, 0, 0, 1.2, 0.0, True, False, False, is_non_game=True, on_ac=on_ac, recent_input=True
    )
    assert hf is True, f"heavy browser benchmark must latch heavy_focus immediately (on_ac={on_ac})"
    eff = focus.compute_eff_boost(
        t_max, 819, low_power=False, heavy_focus=hf, active_app=True,
        is_non_game=True, fullscreen=False, click_burst_active=False, input_hold_active=True,
    )
    assert eff == 819, f"heavy browser benchmark must get full 819 boost, got {eff}"
assert focus.P_BUSY_BOOST_US == 10000, "P-cluster busy_boost_us must stay 10000 us"

# 5) Click burst: brief responsive window (819 while active), drops to 0 after CLICK_BURST_HOLD_SECONDS even during scroll
assert 0.15 <= focus.CLICK_BURST_HOLD_SECONDS <= 0.30
assert focus.compute_eff_boost(
    t_max, 819, low_power=False, heavy_focus=False, active_app=True,
    is_non_game=True, fullscreen=False, click_burst_active=True, input_hold_active=True,
) == 819
assert focus.compute_eff_boost(
    t_max, 819, low_power=False, heavy_focus=False, active_app=True,
    is_non_game=True, fullscreen=False, click_burst_active=False, input_hold_active=True,
) == 0

# 5b) N4: Expired click/input burst forces immediate 0.0s timeout instead of up to 1s overrun
assert abs(focus.compute_boost_expiry_timeout(
    now=10.10, boost_active=True, applied_boost_val=819, desired_boost_val=819,
    heavy_focus=False, fullscreen=False, is_non_game=True,
    last_input=10.0, hold_seconds=3.0, last_burst_input=10.0, click_burst_hold=0.25,
) - 0.15) < 1e-6
assert focus.compute_boost_expiry_timeout(
    now=10.30, boost_active=True, applied_boost_val=819, desired_boost_val=0,
    heavy_focus=False, fullscreen=False, is_non_game=True,
    last_input=10.0, hold_seconds=3.0, last_burst_input=10.0, click_burst_hold=0.25,
) == 0.0, "N4: expired burst with boost still applied must force immediate 0.0s timeout"
assert focus.compute_boost_expiry_timeout(
    now=10.30, boost_active=False, applied_boost_val=0, desired_boost_val=0,
    heavy_focus=False, fullscreen=False, is_non_game=True,
    last_input=10.0, hold_seconds=3.0, last_burst_input=10.0, click_burst_hold=0.25,
) is None, "N4: once boost is dropped, timeout must return None (no busy spin)"
assert focus.compute_boost_expiry_timeout(
    now=13.10, boost_active=True, applied_boost_val=819, desired_boost_val=512,
    heavy_focus=False, fullscreen=True, is_non_game=False,
    last_input=10.0, hold_seconds=3.0, last_burst_input=10.0, click_burst_hold=0.25,
) == 0.0, "N4: expired fullscreen hold (819 -> 512) must force immediate 0.0s timeout"
assert focus.compute_boost_expiry_timeout(
    now=13.10, boost_active=True, applied_boost_val=512, desired_boost_val=512,
    heavy_focus=False, fullscreen=True, is_non_game=False,
    last_input=10.0, hold_seconds=3.0, last_burst_input=10.0, click_burst_hold=0.25,
) is None

# 6) Fullscreen game (non-NON_GAME_CLASSES): unchanged full 819 boost on input/heavy, bounded 512 on hands-off active_app
assert not focus.NON_GAME_CLASSES.match("demo-3d")
assert focus.compute_eff_boost(
    t_max, 819, low_power=False, heavy_focus=True, active_app=True,
    is_non_game=False, fullscreen=True, click_burst_active=False, input_hold_active=False,
) == 819
assert focus.compute_eff_boost(
    t_max, 819, low_power=False, heavy_focus=False, active_app=False,
    is_non_game=False, fullscreen=True, click_burst_active=False, input_hold_active=True,
) == 819
assert focus.compute_eff_boost(
    t_max, 819, low_power=False, heavy_focus=False, active_app=True,
    is_non_game=False, fullscreen=True, click_burst_active=False, input_hold_active=False,
) == 512, "active_app floor must use min(base_boost, stage1_min_boost) = 512, not dead-code max = 819"
assert focus.compute_eff_boost(
    t_max, 400, low_power=False, heavy_focus=False, active_app=True,
    is_non_game=False, fullscreen=True, click_burst_active=False, input_hold_active=False,
) == 400

# 6b) B4: Inherited uclamp_min on forked renderer threads must record orig=0 (NOT 819) across unfocus, exit, and --recover!
uid = os.getuid()
b4_dir = f"{work}/b4-uclamp"
b4_proc = f"{b4_dir}/proc"
os.makedirs(b4_proc, exist_ok=True)
focus.PROC_ROOT = b4_proc
focus.STATE_FILE = f"{b4_dir}/state.json"

def _mk_proc_tid(tgid, tid, ppid, st_time):
    os.makedirs(f"{b4_proc}/{tgid}/task/{tid}", exist_ok=True)
    with open(f"{b4_proc}/{tgid}/status", "w") as f:
        f.write(f"Tgid:\t{tgid}\nPPid:\t{ppid}\nUid:\t{uid}\t{uid}\t{uid}\t{uid}\n")
    with open(f"{b4_proc}/{tgid}/task/{tid}/status", "w") as f:
        f.write(f"Tgid:\t{tgid}\nPPid:\t{ppid}\nUid:\t{uid}\t{uid}\t{uid}\t{uid}\n")
    sline = f"{tid} (renderer) S {ppid} 1 1 0 0 0 0 0 0 0 0 0 0 0 20 0 1 0 {st_time}\n"
    if tgid == tid:
        with open(f"{b4_proc}/{tgid}/stat", "w") as f:
            f.write(sline)
    with open(f"{b4_proc}/{tgid}/task/{tid}/stat", "w") as f:
        f.write(sline)

_mk_proc_tid(600, 600, 1, 1001)
_mk_proc_tid(600, 601, 1, 1002)    # thread forked from 600 during 819 burst
_mk_proc_tid(602, 602, 600, 1003)  # child process forked from 600 during 819 burst
_mk_proc_tid(603, 603, 999, 1004)  # orphan child born at 819 whose parent is untracked
_mk_proc_tid(610, 610, 1, 1005)    # user process with genuine custom uclamp_min=200
_mk_proc_tid(610, 611, 1, 1006)    # thread forked from 610 during 819 burst

class E2EOps(focus.SyscallOps):
    def __init__(self):
        self.lock = threading.Lock()
        self.attrs = {}
        self.ioprios = {}
        self.affs = {}
        self.history = []

    def _get(self, tid):
        if tid not in self.attrs:
            a = focus.SchedAttr()
            a.size = 56
            a.sched_policy = focus.SCHED_NORMAL
            a.sched_util_min = 0
            a.sched_util_max = 1024
            self.attrs[tid] = a
        return self.attrs[tid]

    def seed(self, tid, umin=0, umax=1024):
        with self.lock:
            a = self._get(tid)
            a.sched_util_min = umin
            a.sched_util_max = umax

    def sched_getattr(self, tid):
        with self.lock:
            a = self._get(tid)
            c = focus.SchedAttr()
            c.size = 56
            c.sched_policy = a.sched_policy
            c.sched_nice = a.sched_nice
            c.sched_priority = a.sched_priority
            c.sched_util_min = a.sched_util_min
            c.sched_util_max = a.sched_util_max
            return c

    def sched_setattr(self, tid, policy, nice, priority, flags, util_min, util_max):
        with self.lock:
            a = self._get(tid)
            if not (flags & focus.SCHED_FLAG_KEEP_POLICY):
                a.sched_policy = policy
            if not (flags & focus.SCHED_FLAG_KEEP_PARAMS):
                a.sched_nice = nice
                a.sched_priority = priority
            if flags & focus.SCHED_FLAG_UTIL_CLAMP_MIN:
                a.sched_util_min = 0 if util_min == focus.UCLAMP_RESET else util_min
            if flags & focus.SCHED_FLAG_UTIL_CLAMP_MAX:
                a.sched_util_max = 1024 if util_max == focus.UCLAMP_RESET else util_max
            self.history.append((time.monotonic(), tid, a.sched_util_min, a.sched_util_max))

    def ioprio_get(self, tid):
        return self.ioprios.get(tid, 0)

    def ioprio_set(self, tid, ioprio):
        self.ioprios[tid] = ioprio

    def sched_getaffinity(self, tid):
        return set(self.affs.get(tid, set(range(14))))

    def sched_setaffinity(self, tid, cpus):
        self.affs[tid] = set(cpus)

b4_ops = E2EOps()
b4_ops.seed(600, umin=0)
b4_ops.seed(601, umin=819)  # inherited from 600 via uclamp_fork()
b4_ops.seed(602, umin=819)  # inherited child process
b4_ops.seed(603, umin=819)  # inherited orphan
b4_ops.seed(610, umin=200)  # genuine custom user uclamp_min
b4_ops.seed(611, umin=819)  # forked from 610 while boosted
b4_store = focus.StateStore()
b4_aff = focus.AffinityManager(b4_ops, t_max, proc_root=b4_proc, state_store=b4_store)
b4_enf = focus.QosEnforcer(uid, b4_ops, t_max, b4_aff, focus.MemoryLowController(uid), proc_root=b4_proc, state_store=b4_store)

b4_enf._apply_tid_tier1(600, 819, tgid=600, flush_state=True)
b4_enf._apply_tid_tier1(601, 819, tgid=600, flush_state=True)
b4_enf._apply_tid_tier1(602, 0, tgid=602, flush_state=True)  # captured on burst expiry
b4_enf._apply_tid_tier1(603, 819, tgid=603, flush_state=True)
b4_enf._apply_tid_tier1(610, 819, tgid=610, flush_state=True)
b4_enf._apply_tid_tier1(611, 819, tgid=610, flush_state=True)

assert b4_enf.saved_tids[601].util_min == 0, f"forked thread 601 saved orig {b4_enf.saved_tids[601].util_min} != 0"
assert b4_enf.saved_tids[602].util_min == 0, f"forked child 602 saved orig {b4_enf.saved_tids[602].util_min} != 0"
assert b4_enf.saved_tids[603].util_min == 0, f"inherited orphan 603 saved orig {b4_enf.saved_tids[603].util_min} != 0"
assert b4_enf.saved_tids[610].util_min == 200 and b4_enf.saved_tids[611].util_min == 200, "custom parent orig 200 must be preserved"
assert b4_ops.attrs[602].sched_util_min == 0, "602 captured at boost=0 must be reset to 0"

# Check persisted state.json before unfocus/restore, and verify --recover restores 603 to 0!
with open(focus.STATE_FILE) as f:
    st_json = json.load(f)
assert st_json["tids"]["601"]["orig_util_min"] == 0
assert st_json["tids"]["603"]["orig_util_min"] == 0

# Unfocus 601 -> must restore to 0, NOT 819!
assert b4_enf._apply_tid_tier2(601, flush_state=True) is True
assert b4_ops.attrs[601].sched_util_min == 0, f"unfocus left 601 stuck at {b4_ops.attrs[601].sched_util_min}"

# Simulate crash recovery (--recover) on 603 while it is still at 819!
assert b4_ops.attrs[603].sched_util_min == 819
assert focus.recover_state(b4_ops, state_path=focus.STATE_FILE, proc_root=b4_proc) is True
assert b4_ops.attrs[603].sched_util_min == 0, f"--recover left 603 stuck at {b4_ops.attrs[603].sched_util_min}"
assert b4_ops.attrs[610].sched_util_min == 200 and b4_ops.attrs[611].sched_util_min == 200

# Clean daemon exit restore_all() also restores newly boosted forked thread to 0
b4_ops.seed(600, umin=0)
b4_ops.seed(601, umin=819)
b4_enf2 = focus.QosEnforcer(uid, b4_ops, t_max, b4_aff, focus.MemoryLowController(uid), proc_root=b4_proc)
b4_enf2._apply_tid_tier1(600, 819, tgid=600, flush_state=False)
b4_enf2._apply_tid_tier1(601, 819, tgid=600, flush_state=False)
b4_enf2.restore_all()
assert b4_ops.attrs[600].sched_util_min == 0 and b4_ops.attrs[601].sched_util_min == 0

# 6c) N3: Threads/children spawned while hidden (inheriting SCHED_BATCH / nice>=10 / IDLE ioprio)
#     must resolve parent originals and promote cleanly to SCHED_NORMAL / nice 0 / BE ioprio on focus!
_mk_proc_tid(700, 700, 1, 2001)
_mk_proc_tid(700, 701, 1, 2002)    # thread spawned while 700 was demoted in Tier-3
_mk_proc_tid(702, 702, 700, 2003)  # child process spawned while 700 was demoted in Tier-3
_mk_proc_tid(710, 710, 1, 2004)    # unrelated app voluntarily running SCHED_BATCH + nice 15 + IDLE io
_mk_proc_tid(720, 720, 1, 2005)    # parent with genuine custom nice=4
_mk_proc_tid(720, 721, 1, 2006)    # thread spawned while 720 was demoted in Tier-3

n3_ops = E2EOps()
n3_ops.seed(700, umin=0, umax=1024)
n3_ops.attrs[700].sched_policy = focus.SCHED_NORMAL
n3_ops.attrs[700].sched_nice = 0
n3_ops.ioprios[700] = 0

n3_ops.seed(710, umin=0, umax=1024)
n3_ops.attrs[710].sched_policy = focus.SCHED_BATCH
n3_ops.attrs[710].sched_nice = 15
n3_ops.ioprios[710] = focus.ioprio_value(focus.IOPRIO_CLASS_IDLE, 0)

n3_ops.seed(720, umin=0, umax=1024)
n3_ops.attrs[720].sched_policy = focus.SCHED_NORMAL
n3_ops.attrs[720].sched_nice = 4
n3_ops.ioprios[720] = 0

n3_enf = focus.QosEnforcer(uid, n3_ops, t_max, b4_aff, focus.MemoryLowController(uid), proc_root=b4_proc)
# Demote 700 and 720 to Tier-3
n3_enf._apply_tid_tier3(700, tgid=700, flush_state=False)
n3_enf._apply_tid_tier3(720, tgid=720, flush_state=False)
assert n3_ops.attrs[700].sched_policy == focus.SCHED_NORMAL and n3_ops.attrs[700].sched_nice == 10

# Now 701, 702 inherit Tier-3 scheduling from 700; 721 inherits Tier-3 scheduling from 720
for tid_inh in (701, 702, 721):
    n3_ops.seed(tid_inh, umin=0, umax=t_max.tier3_uclamp_max)
    n3_ops.attrs[tid_inh].sched_policy = focus.SCHED_BATCH
    n3_ops.attrs[tid_inh].sched_nice = 10
    n3_ops.ioprios[tid_inh] = focus.ioprio_value(focus.IOPRIO_CLASS_IDLE, 0)

# Focus app 700: promote parent 700 first, then newly spawned 701 and child 702
n3_enf._apply_tid_tier1(700, 819, tgid=700, flush_state=False)
n3_enf._apply_tid_tier1(701, 819, tgid=700, flush_state=False)
n3_enf._apply_tid_tier1(702, 819, tgid=702, flush_state=False)
for tid_chk in (700, 701, 702):
    assert n3_enf.saved_tids[tid_chk].policy == focus.SCHED_NORMAL, f"N3: {tid_chk} saved policy wrong"
    assert n3_enf.saved_tids[tid_chk].nice == 0, f"N3: {tid_chk} saved nice wrong"
    assert n3_enf.saved_tids[tid_chk].ioprio == 0, f"N3: {tid_chk} saved ioprio wrong"
    assert n3_ops.attrs[tid_chk].sched_policy == focus.SCHED_NORMAL, f"N3: {tid_chk} stuck in SCHED_BATCH on focus"
    assert n3_ops.attrs[tid_chk].sched_nice == 0, f"N3: {tid_chk} stuck at nice {n3_ops.attrs[tid_chk].sched_nice}"
    assert n3_ops.ioprios[tid_chk] == focus.ioprio_value(focus.IOPRIO_CLASS_BE, 0), f"N3: {tid_chk} stuck in IDLE ioprio"

# Focus app 720: custom parent nice=4 preserved on spawned 721
n3_enf._apply_tid_tier1(720, 819, tgid=720, flush_state=False)
n3_enf._apply_tid_tier1(721, 819, tgid=720, flush_state=False)
assert n3_enf.saved_tids[721].policy == focus.SCHED_NORMAL and n3_enf.saved_tids[721].nice == 4
assert n3_ops.attrs[721].sched_policy == focus.SCHED_NORMAL and n3_ops.attrs[721].sched_nice == 4

# Unrelated app 710 voluntarily running SCHED_BATCH + nice 15 + IDLE io must NOT be altered!
n3_enf._apply_tid_tier1(710, 819, tgid=710, flush_state=False)
assert n3_ops.attrs[710].sched_policy == focus.SCHED_BATCH
assert n3_ops.attrs[710].sched_nice == 15
assert n3_ops.ioprios[710] == focus.ioprio_value(focus.IOPRIO_CLASS_IDLE, 0)
n3_enf.restore_all()

# N3 regression guard: app-owned SCHED_NORMAL nice-15 worker inside a demoted process
# must preserve its nice=15 across hide -> focus -> hide -> focus -> restore_all()
# AND a nice-15 worker spawned after refocus must also stay nice=15 (demoted_tgids cleared).
_mk_proc_tid(730, 730, 1, 2010)
_mk_proc_tid(730, 731, 1, 2011)
n3w_ops = E2EOps()
n3w_ops.seed(730, umin=0, umax=1024)
n3w_ops.attrs[730].sched_policy = focus.SCHED_NORMAL
n3w_ops.attrs[730].sched_nice = 0
n3w_ops.ioprios[730] = 0
n3w_ops.seed(731, umin=0, umax=1024)
n3w_ops.attrs[731].sched_policy = focus.SCHED_NORMAL
n3w_ops.attrs[731].sched_nice = 15
n3w_ops.ioprios[731] = 0
n3w_enf = focus.QosEnforcer(uid, n3w_ops, t_max, b4_aff, focus.MemoryLowController(uid), proc_root=b4_proc)
grp_hide = {("pid", 730): focus.AppGroup(key=("pid", 730), tier=3, dedicated_scopes=(), writable_scopes=(), member_pids={730})}
grp_focus = {("pid", 730): focus.AppGroup(key=("pid", 730), tier=1, dedicated_scopes=(), writable_scopes=(), member_pids={730})}
# Cycle 1: grace (Tier 2) -> hide (Tier 3) -> focus (Tier 1)
n3w_enf.reconcile(grp_hide, {}, set(), now=100.0, tier1_boost=819, qos_enabled=True, on_ac=False)
n3w_enf.reconcile(grp_hide, {}, set(), now=102.0, tier1_boost=819, qos_enabled=True, on_ac=False)
assert n3w_ops.attrs[731].sched_policy == focus.SCHED_NORMAL and n3w_ops.attrs[731].sched_nice == 15
n3w_enf.reconcile(grp_focus, {}, set(), now=103.0, tier1_boost=819, qos_enabled=True, on_ac=False)
assert n3w_ops.attrs[731].sched_policy == focus.SCHED_NORMAL and n3w_ops.attrs[731].sched_nice == 15, f"cycle 1 broke nice-15 worker: {n3w_ops.attrs[731].sched_nice}"
assert 730 not in n3w_enf.demoted_tgids, "promoted tgid must be removed from demoted_tgids"
# Cycle 2: grace -> hide -> focus again
n3w_enf.reconcile(grp_hide, {}, set(), now=104.0, tier1_boost=819, qos_enabled=True, on_ac=False)
n3w_enf.reconcile(grp_hide, {}, set(), now=106.0, tier1_boost=819, qos_enabled=True, on_ac=False)
n3w_enf.reconcile(grp_focus, {}, set(), now=107.0, tier1_boost=819, qos_enabled=True, on_ac=False)
assert n3w_ops.attrs[731].sched_policy == focus.SCHED_NORMAL and n3w_ops.attrs[731].sched_nice == 15, f"cycle 2 broke nice-15 worker: {n3w_ops.attrs[731].sched_nice}"
# Late worker spawned after refocus with nice=15 must stay nice=15
_mk_proc_tid(730, 732, 1, 2012)
n3w_ops.seed(732, umin=819, umax=1024)
n3w_ops.attrs[732].sched_policy = focus.SCHED_NORMAL
n3w_ops.attrs[732].sched_nice = 15
n3w_ops.ioprios[732] = 0
n3w_enf.reconcile(grp_focus, {}, set(), now=108.0, tier1_boost=819, qos_enabled=True, on_ac=False)
assert n3w_ops.attrs[732].sched_policy == focus.SCHED_NORMAL and n3w_ops.attrs[732].sched_nice == 15, f"post-refocus nice-15 worker broken: {n3w_ops.attrs[732].sched_nice}"
n3w_enf.restore_all()
assert n3w_ops.attrs[731].sched_policy == focus.SCHED_NORMAL and n3w_ops.attrs[731].sched_nice == 15, "restore_all broke nice-15 worker"
assert n3w_ops.attrs[732].sched_policy == focus.SCHED_NORMAL and n3w_ops.attrs[732].sched_nice == 15 and n3w_ops.attrs[732].sched_util_min == 0, "restore_all broke late nice-15 worker"

# 7) End-to-end follow() tests:
#    7a) B1 + S1 + S6 + M2: paired key_fd/act_fd & unmasked pipe motion->click latency < 30ms,
#        tap-to-click burst, scroll stays 0, and ZERO full reconcile() calls on isolated click!
e2e = f"{work}/e2e-scroll"
os.makedirs(e2e, exist_ok=True)
focus.CGROUP_ROOT = f"{e2e}/cg"
focus.PROC_ROOT = f"{e2e}/proc"
focus.POWER_SUPPLY_GLOB = f"{e2e}/ps/*"
focus.PLATFORM_PROFILE_GLOB = f"{e2e}/pp/*/profile"
focus.ACPI_PLATFORM_PROFILE = f"{e2e}/acpi-pp"
focus.GPU_IDLE_GLOB = f"{e2e}/gpu/*.gpu/idle_off_delay_ms"
focus.GPU_POWER_DEBUG = f"{e2e}/g17-power"
focus.SCHED_BORE_PATH = f"{e2e}/sched-bore"
focus.WQ_CPUMASK = f"{e2e}/wq-cpumask"
focus.STATE_FILE = f"{e2e}/state.json"
focus.INPUT_LIST = f"{e2e}/input-devices"
focus.INPUT_ROOT = f"{e2e}/input"
focus.PW_DUMP_BIN = "/nonexistent-pw-dump"

os.makedirs(f"{e2e}/ps/ac", exist_ok=True)
with open(f"{e2e}/ps/ac/type", "w") as f:
    f.write("Mains\n")
with open(f"{e2e}/ps/ac/online", "w") as f:
    f.write("1\n")

app_sc = f"/user.slice/user-{uid}.slice/user@{uid}.service/app.slice/app-helium-e2e.scope"
os.makedirs(f"{focus.CGROUP_ROOT}{app_sc}", exist_ok=True)
for fname, val in (("cgroup.procs", "550"), ("cpu.uclamp.max", "max"), ("cpu.weight", "100"), ("io.weight", "100"), ("cpu.stat", "usage_usec 0")):
    with open(f"{focus.CGROUP_ROOT}{app_sc}/{fname}", "w") as f:
        f.write(f"{val}\n")

os.makedirs(f"{focus.PROC_ROOT}/550/task/550", exist_ok=True)
with open(f"{focus.PROC_ROOT}/550/status", "w") as f:
    f.write(f"Tgid:\t550\nPPid:\t1\nUid:\t{uid}\t{uid}\t{uid}\t{uid}\n")
with open(f"{focus.PROC_ROOT}/550/comm", "w") as f:
    f.write("helium\n")
with open(f"{focus.PROC_ROOT}/550/cgroup", "w") as f:
    f.write(f"0::{app_sc}\n")
st_line = "550 (helium) S 1 1 1 0 0 0 0 0 0 0 0 0 0 0 20 0 1 0 100\n"
with open(f"{focus.PROC_ROOT}/550/stat", "w") as f:
    f.write(st_line)
with open(f"{focus.PROC_ROOT}/550/task/550/stat", "w") as f:
    f.write(st_line)

sdir = f"{e2e}/sess"
os.makedirs(sdir, exist_ok=True)
req_s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
req_s.bind(f"{sdir}/.socket.sock")
req_s.listen()
ev_s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
ev_s.bind(f"{sdir}/.socket2.sock")
ev_s.listen()

win_state = {"class": "helium", "fullscreen": 0}

def _ans_scroll():
    while True:
        try:
            c, _ = req_s.accept()
        except OSError:
            return
        with c:
            cmd = c.recv(64)
            wcls = win_state["class"]
            wfs = win_state["fullscreen"]
            if cmd == b"j/activewindow":
                resp = {"address": "0x55", "pid": 550, "fullscreen": wfs, "class": wcls}
            elif cmd == b"j/monitors":
                resp = [{"id": 0, "activeWorkspace": {"id": 1}, "specialWorkspace": {"id": 0}}]
            else:
                resp = [{"address": "0x55", "mapped": True, "hidden": False, "pinned": False, "pid": 550, "workspace": {"id": 1}, "fullscreen": wfs, "class": wcls}]
            c.sendall(json.dumps(resp).encode())

r_act, w_act = os.pipe()
r_key, w_key = os.pipe()
r_fb, w_fb = os.pipe()
for fd_r in (r_act, r_key, r_fb):
    os.set_blocking(fd_r, False)
e2e_abs = {"x": 200, "y": 300}
def _e2e_ioctl(fd, req, buf):
    if req == focus.EVIOCGABS_BASE + focus.ABS_X:
        struct.pack_into(focus.INPUT_ABSINFO_FMT, buf, 0, e2e_abs["x"], 0, 1000, 0, 0, 0)
        return 0
    if req == focus.EVIOCGABS_BASE + focus.ABS_Y:
        struct.pack_into(focus.INPUT_ABSINFO_FMT, buf, 0, e2e_abs["y"], 0, 1000, 0, 0, 0)
        return 0
    return 0
inp = focus.Inputs(ioctl_fn=_e2e_ioctl)
inp.descriptors["/dev/input/fake-paired"] = r_act
inp.key_descriptors["/dev/input/fake-paired"] = r_key
inp.descriptors["/dev/input/fake-fallback"] = r_fb
inp.checked = time.monotonic() + 3600.0

e2e_ops = E2EOps()
e2e_store = focus.StateStore()
e2e_aff = focus.AffinityManager(e2e_ops, t_max, state_store=e2e_store)
e2e_mem = focus.MemoryLowController(uid, state_store=e2e_store)
e2e_enf = focus.QosEnforcer(uid, e2e_ops, t_max, e2e_aff, e2e_mem, state_store=e2e_store)
reconcile_calls = {"n": 0}
_orig_reconcile = e2e_enf.reconcile
def _counting_reconcile(*args, **kwargs):
    reconcile_calls["n"] += 1
    return _orig_reconcile(*args, **kwargs)
e2e_enf.reconcile = _counting_reconcile

e2e_gb = focus.GameBoost(uid, t_max, e2e_aff, state_store=e2e_store)
e2e_su = focus.SchedutilTuner(t_max, state_store=e2e_store)
e2e_gt = focus.AppGpuTracker()
e2e_gp = focus.GpuPowerMonitor()

def wait_val(pred, timeout=1.5, step=0.002):
    dl = time.monotonic() + timeout
    while time.monotonic() < dl:
        if pred():
            return True
        time.sleep(step)
    return pred()

obs = {}

def _drive_scroll():
    conn, _ = ev_s.accept()
    try:
        # Wait for initial startup burst (0.25s) to expire cleanly to 0
        obs["initial_zero"] = wait_val(lambda: 550 in e2e_ops.attrs and e2e_ops.attrs[550].sched_util_min == 0, timeout=1.0)
        # Feed continuous scroll + high-rate motion on paired act_fd -> must STAY at uclamp_min == 0!
        for _ in range(5):
            os.write(w_act, scroll_wheel + mouse_motion * 10)
            time.sleep(0.03)
        obs["after_scroll"] = e2e_ops.attrs[550].sched_util_min

        # B1 + S6 + M2: Motion on paired act_fd immediately followed by click on key_fd -> latency < 30 ms, 0 full reconciles!
        rec_before = reconcile_calls["n"]
        os.write(w_act, mouse_motion * 20)
        t_click = time.monotonic()
        os.write(w_key, click_press)
        obs["click_burst"] = wait_val(lambda: e2e_ops.attrs[550].sched_util_min == 819, timeout=0.2, step=0.001)
        obs["click_latency_ms"] = (time.monotonic() - t_click) * 1000.0
        os.write(w_act, scroll_wheel)
        obs["burst_dropped"] = wait_val(lambda: e2e_ops.attrs[550].sched_util_min == 0, timeout=0.6, step=0.005)
        obs["drop_elapsed"] = time.monotonic() - t_click
        obs["reconcile_delta_click"] = reconcile_calls["n"] - rec_before

        # S1 + N2: Touchpad short 1-finger swipe on masked key_fd must NOT burst; stationary tap MUST burst < 30 ms!
        e2e_abs["x"], e2e_abs["y"] = 100, 200
        os.write(w_key, ev(0x01, 330, 1) + ev(0x01, 325, 1))
        time.sleep(0.04)
        e2e_abs["x"] = 450  # |dx|=350 > TAP_MAX_TRAVEL (150)
        os.write(w_key, ev(0x01, 330, 0) + ev(0x01, 325, 0))
        time.sleep(0.05)
        obs["swipe_stayed_zero"] = (e2e_ops.attrs[550].sched_util_min == 0)

        e2e_abs["x"], e2e_abs["y"] = 200, 300
        os.write(w_key, ev(0x01, 330, 1) + ev(0x01, 325, 1))
        time.sleep(0.04)
        e2e_abs["x"], e2e_abs["y"] = 205, 302
        t_tap = time.monotonic()
        os.write(w_key, ev(0x01, 330, 0) + ev(0x01, 325, 0))
        obs["tap_burst"] = wait_val(lambda: e2e_ops.attrs[550].sched_util_min == 819, timeout=0.2, step=0.001)
        obs["tap_latency_ms"] = (time.monotonic() - t_tap) * 1000.0
        obs["tap_dropped"] = wait_val(lambda: e2e_ops.attrs[550].sched_util_min == 0, timeout=0.6, step=0.005)

        # B1 fallback pipe: motion immediately followed by click on unmasked fd -> latency < 30 ms!
        os.write(w_fb, mouse_motion)
        time.sleep(0.01)
        t_fb = time.monotonic()
        os.write(w_fb, click_press)
        obs["fb_click_burst"] = wait_val(lambda: e2e_ops.attrs[550].sched_util_min == 819, timeout=0.2, step=0.001)
        obs["fb_click_latency_ms"] = (time.monotonic() - t_fb) * 1000.0
        obs["fb_dropped"] = wait_val(lambda: e2e_ops.attrs[550].sched_util_min == 0, timeout=0.6, step=0.005)

        # M3: Leaving fullscreen game without focus change clears stale mute immediately!
        win_state["class"] = "demo-3d"
        win_state["fullscreen"] = 1
        conn.sendall(b"fullscreen>>1\n")
        obs["fs_boost"] = wait_val(lambda: e2e_ops.attrs[550].sched_util_min == 819, timeout=0.4)
        # Arm fallback_mute_until (~1.5s) via motion on unmasked fallback pipe
        os.write(w_fb, mouse_motion)
        time.sleep(0.03)
        # Exit fullscreen WITHOUT focus change -> mute must clear immediately!
        win_state["fullscreen"] = 0
        win_state["class"] = "helium"
        conn.sendall(b"fullscreen>>0\n")
        obs["fs_exit_zero"] = wait_val(lambda: e2e_ops.attrs[550].sched_util_min == 0, timeout=0.6)
        t_m3 = time.monotonic()
        os.write(w_fb, click_press)
        obs["m3_click_burst"] = wait_val(lambda: e2e_ops.attrs[550].sched_util_min == 819, timeout=0.2, step=0.001)
        obs["m3_click_latency_ms"] = (time.monotonic() - t_m3) * 1000.0
        obs["m3_dropped"] = wait_val(lambda: e2e_ops.attrs[550].sched_util_min == 0, timeout=0.6, step=0.005)

        # S2: Seamless 0 ms gap handoff from 0.25s click burst -> heavy_focus at t=200ms!
        # Sit idle 0.25s first so pre-click idle time would dilute a naive 1s sample.
        time.sleep(0.25)
        hist_start = len(e2e_ops.history)
        t_s2 = time.monotonic()
        os.write(w_key, click_press)
        obs["s2_burst"] = wait_val(lambda: e2e_ops.attrs[550].sched_util_min == 819, timeout=0.2, step=0.001)
        # Burn 1.0 core continuously in cpu.stat across t=0..0.42s (past the 0.25s burst expiry!)
        usec = 0
        for _ in range(21):
            time.sleep(0.02)
            usec += 20000
            with open(f"{focus.CGROUP_ROOT}{app_sc}/cpu.stat", "w") as f:
                f.write(f"usage_usec {usec}\n")
        obs["s2_still_819"] = (e2e_ops.attrs[550].sched_util_min == 819)
        obs["s2_elapsed"] = time.monotonic() - t_s2
        s2_vals = [umin for _ts, tid, umin, _umax in e2e_ops.history[hist_start:] if tid == 550]
        obs["s2_vals"] = s2_vals
    finally:
        conn.close()
        os.kill(os.getpid(), signal.SIGTERM)

threading.Thread(target=_ans_scroll, daemon=True).start()
threading.Thread(target=_drive_scroll, daemon=True).start()
ev_cli = focus.connect_events(uid, sdir)
assert ev_cli is not None
focus.stop_on_signals()
try:
    focus.follow(
        uid=uid, directory=sdir, events=ev_cli, topology=t_max,
        enforcer=e2e_enf, gboost=e2e_gb, schedutil=e2e_su,
        gpu_tracker=e2e_gt, gpu_power=e2e_gp, inputs=inp, pw_monitor=None,
        base_boost=819, hold_seconds=3.0, qos_enabled=True, compositor_rt=None,
    )
except SystemExit:
    pass
finally:
    ev_cli.close()
    req_s.close()
    ev_s.close()
    inp.close()
    for fd_w in (w_act, w_key, w_fb):
        os.close(fd_w)
    e2e_enf.restore_all()
    e2e_aff.restore_all()

assert obs.get("initial_zero"), f"initial burst did not expire to 0: {obs}"
assert obs.get("after_scroll") == 0, f"scrolling boosted helium to {obs.get('after_scroll')}"
assert obs.get("click_burst"), f"click press did not trigger responsive burst: {obs}"
assert obs.get("click_latency_ms", 999) < 30.0, f"B1: paired click latency too high: {obs}"
assert obs.get("burst_dropped") and obs["drop_elapsed"] < 1.0, f"click burst held too long ({obs})"
assert obs.get("reconcile_delta_click") == 0, f"M2: isolated click must not trigger full reconcile(): {obs}"
assert obs.get("swipe_stayed_zero"), f"N2: short 1-finger swipe on masked key_fd boosted to 819: {obs}"
assert obs.get("tap_burst") and obs.get("tap_latency_ms", 999) < 30.0 and obs.get("tap_dropped"), f"S1: tap-to-click failed: {obs}"
assert obs.get("fb_click_burst") and obs.get("fb_click_latency_ms", 999) < 30.0 and obs.get("fb_dropped"), f"B1 fallback click latency failed: {obs}"
assert obs.get("fs_boost") and obs.get("fs_exit_zero"), f"M3 setup failed: {obs}"
assert obs.get("m3_click_burst") and obs.get("m3_click_latency_ms", 999) < 30.0, f"M3 fullscreen exit stale mute delayed click: {obs}"
assert obs.get("s2_burst") and obs.get("s2_still_819") and obs.get("s2_elapsed", 0) > 0.35, f"S2 handoff failed: {obs}"
assert obs.get("s2_vals") and all(v == 819 for v in obs["s2_vals"]), f"S2 had a drop/gap to 0 during handoff: {obs}"

# =====================================================================
# Wave 2: Per-TID decay-on-idle uclamp_min & idle polling elimination
# =====================================================================
w2 = f"{work}/wave2"
w2_proc = f"{w2}/proc"
os.makedirs(w2_proc, exist_ok=True)

def _w2_write_tid(pid, tid, ticks, stime=0):
    os.makedirs(f"{w2_proc}/{pid}/task/{tid}", exist_ok=True)
    with open(f"{w2_proc}/{pid}/status", "w") as f:
        f.write(f"Tgid:\t{pid}\nPPid:\t1\nUid:\t{uid}\t{uid}\t{uid}\t{uid}\n")
    with open(f"{w2_proc}/{pid}/task/{tid}/status", "w") as f:
        f.write(f"Tgid:\t{pid}\nPPid:\t1\nUid:\t{uid}\t{uid}\t{uid}\t{uid}\n")
    # fields[11]=utime, fields[12]=stime, fields[19]=starttime (after ") ")
    stat_txt = f"{tid} (app) S 1 1 1 0 0 0 0 0 0 0 {ticks} {stime} 0 0 20 0 1 0 500\n"
    if tid == pid:
        with open(f"{w2_proc}/{pid}/stat", "w") as f:
            f.write(stat_txt)
    with open(f"{w2_proc}/{pid}/task/{tid}/stat", "w") as f:
        f.write(stat_txt)

# 1. Per-TID decay-on-idle: main tid 800, busy worker 801, sleeping helpers 802 & 803
_w2_write_tid(800, 800, 100)
_w2_write_tid(800, 801, 100)
_w2_write_tid(800, 802, 100)
_w2_write_tid(800, 803, 100)

w2_ops = E2EOps()
for tid in (800, 801, 802, 803):
    w2_ops.seed(tid, umin=0, umax=1024)
w2_aff = focus.AffinityManager(w2_ops, t_max)
w2_mem = focus.MemoryLowController(uid)
w2_enf = focus.QosEnforcer(uid, w2_ops, t_max, w2_aff, w2_mem, proc_root=w2_proc)
w2_grp = focus.AppGroup(
    key=("pid", 800),
    tier=1,
    dedicated_scopes=(),
    writable_scopes=(),
    member_pids={800},
    focus_pid=800,
    is_fullscreen=False,
    win_class="chromium",
)

# Sample 0 (baseline): all threads start boosted
w2_enf.refresh_tier1_group(w2_grp, 819, low_power=False, now=100.0, sample_decay=True)
assert all(w2_ops.attrs[t].sched_util_min == 819 for t in (800, 801, 802, 803))

# Samples 1 & 2: main 800 idle (0 ticks), worker 801 busy (20% CPU), helpers 802/803 idle (0 ticks)
# Must NOT decay before 3 consecutive cold samples.
clk = focus.CLK_TCK
_w2_write_tid(800, 801, 100 + int(0.20 * clk * 3.0))
w2_enf.refresh_tier1_group(w2_grp, 819, low_power=False, now=103.0, sample_decay=True)
assert all(w2_ops.attrs[t].sched_util_min == 819 for t in (800, 801, 802, 803))

_w2_write_tid(800, 801, 100 + int(0.20 * clk * 6.0))
w2_enf.refresh_tier1_group(w2_grp, 819, low_power=False, now=106.0, sample_decay=True)
assert all(w2_ops.attrs[t].sched_util_min == 819 for t in (800, 801, 802, 803))

# Sample 3: helpers 802/803 reach 3 cold samples -> decay to uclamp_min=0!
# Main thread 800 (even at 0% CPU) and busy worker 801 stay at 819!
_w2_write_tid(800, 801, 100 + int(0.20 * clk * 9.0))
w2_enf.refresh_tier1_group(w2_grp, 819, low_power=False, now=109.0, sample_decay=True)
assert w2_ops.attrs[800].sched_util_min == 819, "main thread must never decay"
assert w2_ops.attrs[801].sched_util_min == 819, "busy worker must stay boosted"
assert w2_ops.attrs[802].sched_util_min == 0, "cold helper 802 must decay to 0"
assert w2_ops.attrs[803].sched_util_min == 0, "cold helper 803 must decay to 0"

# Hysteresis: 2% CPU on decayed helper 802 stays decayed (<5% wake threshold);
# 8% CPU on decayed helper 803 immediately re-boosts to 819!
_w2_write_tid(800, 801, 100 + int(0.20 * clk * 12.0))
_w2_write_tid(800, 802, 100 + int(0.02 * clk * 3.0))
_w2_write_tid(800, 803, 100 + int(0.08 * clk * 3.0))
w2_enf.refresh_tier1_group(w2_grp, 819, low_power=False, now=112.0, sample_decay=True)
assert w2_ops.attrs[802].sched_util_min == 0, "2% CPU helper should stay decayed (hysteresis)"
assert w2_ops.attrs[803].sched_util_min == 819, "8% CPU helper must immediately re-boost"

# Click/burst wake_all_decayed_tids() immediately re-boosts decayed helper 802!
assert w2_enf.wake_all_decayed_tids() is True
w2_enf.refresh_tier1_group(w2_grp, 819, low_power=False, now=112.1, sample_decay=False)
assert w2_ops.attrs[802].sched_util_min == 819, "click/burst must immediately wake decayed helpers"

# Newly spawned helper 804 starts boosted immediately
_w2_write_tid(800, 804, 0)
w2_ops.seed(804, umin=0, umax=1024)
w2_enf.refresh_tier1_group(w2_grp, 819, low_power=False, now=115.0, sample_decay=True)
assert w2_ops.attrs[804].sched_util_min == 819, "newly seen helper must start boosted"

# #5a: Samples with dt < 0.5s must be ignored (cannot decay helper 804 in 0.45s!)
for dt_step in (115.15, 115.30, 115.45):
    w2_enf.refresh_tier1_group(w2_grp, 819, low_power=False, now=dt_step, sample_decay=True)
assert w2_ops.attrs[804].sched_util_min == 819, "dt < 0.5s samples must not decay helper"
assert w2_enf.tid_cold_samples.get(804, 0) == 0, "dt < 0.5s must not increment cold samples"

# #5b: >= 3.0s cumulative cold time required (3 samples of 0.6s = 1.8s must NOT decay yet)
for ts in (115.6, 116.2, 116.8):
    w2_enf.refresh_tier1_group(w2_grp, 819, low_power=False, now=ts, sample_decay=True)
assert w2_enf.tid_cold_samples.get(804) == 3
assert w2_ops.attrs[804].sched_util_min == 819, "1.8s cold time (<3.0s) must not decay helper yet"
# Reaching >= 3.0s cumulative cold time (115.0 -> 118.0) decays helper 804
w2_enf.refresh_tier1_group(w2_grp, 819, low_power=False, now=117.4, sample_decay=True)
assert w2_ops.attrs[804].sched_util_min == 819, "2.4s cold time (<3.0s) must not decay yet"
w2_enf.refresh_tier1_group(w2_grp, 819, low_power=False, now=118.0, sample_decay=True)
assert w2_ops.attrs[804].sched_util_min == 0, "helper must decay once >=3 samples AND >=3.0s cold time"

# #5c: TID reuse (ticks < prev_ticks) immediately clears decayed state on reused TID 802
# First decay 802 with non-zero ticks, then simulate TID reuse with lower ticks=1
_w2_write_tid(800, 802, 500)
w2_enf.refresh_tier1_group(w2_grp, 819, low_power=False, now=120.0, sample_decay=True)
for ts in (121.0, 122.0, 123.0):
    w2_enf.refresh_tier1_group(w2_grp, 819, low_power=False, now=ts, sample_decay=True)
assert w2_ops.attrs[802].sched_util_min == 0, "setup: 802 must be decayed"
_w2_write_tid(800, 802, 1)  # new thread reusing TID 802 with ticks < prev_ticks (500)
w2_enf.refresh_tier1_group(w2_grp, 819, low_power=False, now=123.2, sample_decay=True)
assert 802 not in w2_enf.decayed_tids, "TID reuse must clear decayed state"
assert w2_ops.attrs[802].sched_util_min == 819, "reused TID must immediately re-boost"
w2_enf.restore_all()

# 2. Idle polling overhead elimination
# 2a. Compositor watchdog interval: 5s when idle (rt_active_now=False), 1s on AC active, 3s on steady battery
assert focus.compute_compositor_wd_poll_interval(False, 5.0) == focus.IDLE_TELEMETRY_SECONDS == 5.0
assert focus.compute_compositor_wd_poll_interval(False, 1.0) == focus.IDLE_TELEMETRY_SECONDS == 5.0
assert focus.compute_compositor_wd_poll_interval(True, 1.0) == focus.COMPOSITOR_WATCHDOG_POLL_S == 1.0
assert focus.compute_compositor_wd_poll_interval(True, 3.0) == 3.0

# 2b. Steady battery poll interval relaxation: (3.0s, 10.0s) vs AC (1.0s, 3.0s) vs idle (5.0s, 3.0s)
assert focus.compute_poll_intervals(
    short_poll=True, on_ac=False, low_power=False, heavy_focus=True,
    fullscreen=False, gboost_pinning_active=False, boost_stable=True, burst_pending=False,
) == (3.0, 10.0)
assert focus.compute_poll_intervals(
    short_poll=True, on_ac=False, low_power=False, heavy_focus=False,
    fullscreen=True, gboost_pinning_active=False, boost_stable=True, burst_pending=False,
) == (3.0, 10.0)
assert focus.compute_poll_intervals(
    short_poll=True, on_ac=True, low_power=False, heavy_focus=True,
    fullscreen=True, gboost_pinning_active=False, boost_stable=True, burst_pending=False,
) == (1.0, 3.0)
assert focus.compute_poll_intervals(
    short_poll=True, on_ac=False, low_power=False, heavy_focus=True,
    fullscreen=True, gboost_pinning_active=True, boost_stable=True, burst_pending=False,
) == (1.0, 3.0)
assert focus.compute_poll_intervals(
    short_poll=True, on_ac=False, low_power=False, heavy_focus=True,
    fullscreen=False, gboost_pinning_active=False, boost_stable=False, burst_pending=False,
) == (1.0, 3.0)
assert focus.compute_poll_intervals(
    short_poll=False, on_ac=False, low_power=False, heavy_focus=False,
    fullscreen=False, gboost_pinning_active=False, boost_stable=True, burst_pending=False,
) == (5.0, 3.0)
# #5d: While ANY thread is decayed, keep Tier-1 sampling at 1.0s (even on steady battery or AC)
assert focus.compute_poll_intervals(
    short_poll=True, on_ac=False, low_power=False, heavy_focus=True,
    fullscreen=False, gboost_pinning_active=False, boost_stable=True, burst_pending=False,
    has_decayed_tids=True, idle_misses=0,
) == (3.0, 1.0)
assert focus.compute_poll_intervals(
    short_poll=True, on_ac=True, low_power=False, heavy_focus=True,
    fullscreen=False, gboost_pinning_active=False, boost_stable=True, burst_pending=False,
    has_decayed_tids=True, idle_misses=0,
) == (1.0, 1.0)
# #5e: Battery polling drops to 1.0s when idle_misses > 0 so leaving heavy_focus stays ~2s
assert focus.compute_poll_intervals(
    short_poll=True, on_ac=False, low_power=False, heavy_focus=True,
    fullscreen=False, gboost_pinning_active=False, boost_stable=True, burst_pending=False,
    has_decayed_tids=False, idle_misses=1,
) == (1.0, 3.0)
assert focus.compute_poll_intervals(
    short_poll=True, on_ac=False, low_power=False, heavy_focus=True,
    fullscreen=False, gboost_pinning_active=False, boost_stable=True, burst_pending=False,
    has_decayed_tids=True, idle_misses=1,
) == (1.0, 1.0)

# 2c. GpuPowerMonitor caches ENOENT during 30s cooldown, retries after 30s, and retries immediately on reset()
missing_path = f"{w2}/no-such-g17-power"
gp_miss = focus.GpuPowerMonitor(power_path=missing_path)
exists_calls = {"n": 0}
_orig_exists = focus.os.path.exists
def _counting_exists(p):
    if p == missing_path:
        exists_calls["n"] += 1
    return _orig_exists(p)
focus.os.path.exists = _counting_exists
try:
    for i in range(10):
        assert gp_miss.sample(now=100.0 + i * 2.0) is False
    assert exists_calls["n"] == 1, f"GpuPowerMonitor spun during cooldown ({exists_calls['n']} checks)"
    # After 30s cooldown, must retry and pick up a newly appearing power file
    with open(missing_path, "w") as f:
        f.write("effort_full=true cores_powered=true direct_submissions=3\n")
    assert gp_miss.sample(now=129.0) is False, "must still respect 30s cooldown at +29s"
    assert gp_miss.sample(now=130.0) is True, "must retry missing path after 30s cooldown"
    assert exists_calls["n"] == 2
    # If path vanishes again, reset() must force immediate retry without waiting 30s
    os.unlink(missing_path)
    assert gp_miss.sample(now=131.0) is False
    with open(missing_path, "w") as f:
        f.write("effort_full=true cores_powered=true direct_submissions=4\n")
    assert gp_miss.sample(now=132.0) is False, "cached missing before reset"
    gp_miss.reset()
    assert gp_miss.sample(now=132.5) is True, "reset() must clear missing cache immediately"
finally:
    focus.os.path.exists = _orig_exists
    if os.path.exists(missing_path):
        os.unlink(missing_path)

# Fallback to GPU_POWER_DEBUG_FALLBACK when default path is missing
fb_power = f"{w2}/drm-aurora-power"
with open(fb_power, "w") as f:
    f.write("effort_full=true cores_powered=true direct_submissions=5\n")
orig_gpd = focus.GPU_POWER_DEBUG
orig_gpdf = focus.GPU_POWER_DEBUG_FALLBACK
focus.GPU_POWER_DEBUG = "/sys/kernel/debug/aurora-g17/power"
focus.GPU_POWER_DEBUG_FALLBACK = fb_power
try:
    if not os.path.exists("/sys/kernel/debug/aurora-g17/power"):
        gp_fb = focus.GpuPowerMonitor()
        assert gp_fb.sample() is True, "GpuPowerMonitor should fall back to drm-aurora power path"
finally:
    focus.GPU_POWER_DEBUG = orig_gpd
    focus.GPU_POWER_DEBUG_FALLBACK = orig_gpdf

# 2d. DRM_FD_RESCAN_SECONDS == 30.0 with early stale rescan intact
assert focus.DRM_FD_RESCAN_SECONDS == 30.0
drm_proc = f"{w2}/drm-proc"
os.makedirs(f"{drm_proc}/901/fd", exist_ok=True)
os.makedirs(f"{drm_proc}/901/fdinfo", exist_ok=True)
os.symlink("/dev/dri/renderD128", f"{drm_proc}/901/fd/7")
with open(f"{drm_proc}/901/fdinfo/7", "w") as f:
    f.write("drm-driver:\tapple\ndrm-client-id:\t42\ndrm-engine-render:\t1000000 ns\n")
gt = focus.AppGpuTracker(proc_root=drm_proc)
scan_calls = {"n": 0}
_orig_scan = gt._scan_pid_fds
def _count_scan(pid, now):
    scan_calls["n"] += 1
    return _orig_scan(pid, now)
gt._scan_pid_fds = _count_scan
gt.sample({901}, 10.0)
assert scan_calls["n"] == 1
gt.sample({901}, 25.0)
assert scan_calls["n"] == 1, "must not rescan DRM fds before 30s"
gt.sample({901}, 39.0)
assert scan_calls["n"] == 1, "must not rescan DRM fds at 29s"
gt.sample({901}, 40.0)
assert scan_calls["n"] == 2, "must rescan DRM fds at 30s"
# Stale fd triggers immediate early rescan before 30s
os.unlink(f"{drm_proc}/901/fdinfo/7")
os.unlink(f"{drm_proc}/901/fd/7")
os.symlink("/dev/dri/renderD128", f"{drm_proc}/901/fd/9")
with open(f"{drm_proc}/901/fdinfo/9", "w") as f:
    f.write("drm-driver:\tapple\ndrm-client-id:\t42\ndrm-engine-render:\t2000000 ns\n")
gt.sample({901}, 45.0)
assert scan_calls["n"] == 3, "stale DRM fd must trigger early rescan"

# #6b: Process with empty DRM fd list must be rescanned every 6s (not 30s), then 30s once fd appears
os.makedirs(f"{drm_proc}/902/fd", exist_ok=True)
os.makedirs(f"{drm_proc}/902/fdinfo", exist_ok=True)
empty_scans = {"n": 0}
gt_empty = focus.AppGpuTracker(proc_root=drm_proc)
_orig_scan2 = gt_empty._scan_pid_fds
def _count_scan2(pid, now):
    if pid == 902:
        empty_scans["n"] += 1
    return _orig_scan2(pid, now)
gt_empty._scan_pid_fds = _count_scan2
assert gt_empty.sample({902}, 10.0)[1] is False
assert empty_scans["n"] == 1
assert gt_empty.sample({902}, 15.0)[1] is False
assert empty_scans["n"] == 1, "empty fd list should not rescan before 6s"
# App opens DRM render node before t=16s
os.symlink("/dev/dri/renderD128", f"{drm_proc}/902/fd/5")
with open(f"{drm_proc}/902/fdinfo/5", "w") as f:
    f.write("drm-driver:\tapple\ndrm-client-id:\t99\ndrm-engine-render:\t500000 ns\n")
assert gt_empty.sample({902}, 16.0)[1] is True, "empty fd list must rescan at 6s and detect new DRM fd"
assert empty_scans["n"] == 2
# Now that a DRM fd was found, rescan interval switches to 30s
assert gt_empty.sample({902}, 30.0)[1] is True
assert empty_scans["n"] == 2, "once DRM fd found, must use 30s rescan (not 6s)"
assert gt_empty.sample({902}, 46.0)[1] is True
assert empty_scans["n"] == 3, "must rescan at +30s once DRM fd found"
PY
pass 'verifies EVIOCSMASK zero-latency clicks (<30ms), tap-to-click, zero-gap 200ms burst->heavy handoff, AC hands-off & WebGL GPU boost, inherited uclamp cleanup, windowed GPU Stage-1 floor, fullscreen non-game isolation exclusion, M1/M2/T6041 compositor RT uclamp_min, and Wave 2 per-TID decay + idle polling elimination'

# ---------------------------------------------------------------------------
# 8. Regression tests for Helium focus lag & background Flatpak 3D game fixes:
#    - Bug 1: Two-pass Tier-3->Tier-1/2 promotion, scope app_pids union in promote_fast,
#             demoted_scopes tracking for reparented/inherited-demoted children
#    - Bug 2: Zero SCHED_BATCH / IOPRIO_CLASS_IDLE in Tier-3 + gpu-process ioprio skip
#    - Bug 3: Non-game PipeWire audio exemption (games stay Tier-3 while RT audio untouched),
#             Flatpak XWayland PID resolution (.flatpak/pid, bwrapinfo, scope, NSpid),
#             and app-graphical.slice cpu.weight parity + restore + crash recovery
# ---------------------------------------------------------------------------
python3 -B -I - "$ROOT/bin/omarchy-mac-focus-boost" "$work" <<'PY'
import importlib.machinery
import importlib.util
import json
import os
import shutil
import sys

src_path, work = sys.argv[1], sys.argv[2]
loader = importlib.machinery.SourceFileLoader("focus_boost_bugfix", src_path)
spec = importlib.util.spec_from_loader(loader.name, loader)
focus = importlib.util.module_from_spec(spec)
loader.exec_module(focus)

uid = os.getuid()
root = f"{work}/bugfix-regress"
cg_root = f"{root}/cgroup"
proc_root = f"{root}/proc"
rt_root = f"{root}/run-user"
rt_dir = f"{rt_root}/{uid}"
state_file = f"{root}/state.json"
os.makedirs(cg_root, exist_ok=True)
os.makedirs(proc_root, exist_ok=True)
os.makedirs(rt_dir, exist_ok=True)

focus.CGROUP_ROOT = cg_root
focus.PROC_ROOT = proc_root
focus.RUNTIME_ROOT = rt_root
focus.STATE_FILE = state_file

user_base = f"/user.slice/user-{uid}.slice/user@{uid}.service"
app_slice = f"{user_base}/app.slice"
app_graphical = f"{app_slice}/app-graphical.slice"
session_slice = f"{user_base}/session.slice"

def mk_cg(rel, pids=(), weight=100, io_weight=100, uclamp_max="max", mem_low="0"):
    p = f"{cg_root}{rel}"
    os.makedirs(p, exist_ok=True)
    with open(f"{p}/cgroup.procs", "w") as f:
        f.write("\n".join(str(x) for x in pids) + ("\n" if pids else ""))
    with open(f"{p}/cpu.weight", "w") as f:
        f.write(f"{weight}\n")
    with open(f"{p}/io.weight", "w") as f:
        f.write(f"{io_weight}\n")
    with open(f"{p}/cpu.uclamp.max", "w") as f:
        f.write(f"{uclamp_max}\n")
    with open(f"{p}/memory.low", "w") as f:
        f.write(f"{mem_low}\n")
    with open(f"{p}/cpu.stat", "w") as f:
        f.write("usage_usec 1000\n")

def mk_proc(pid, ppid, comm, cg, tids=None, cmdline=None, nspids=None, starttime=500):
    tids = [pid] if tids is None else list(tids)
    pdir = f"{proc_root}/{pid}"
    os.makedirs(f"{pdir}/task", exist_ok=True)
    with open(f"{pdir}/comm", "w") as f:
        f.write(f"{comm}\n")
    with open(f"{pdir}/cmdline", "wb") as f:
        if cmdline is not None:
            f.write(b"\0".join(x.encode() for x in cmdline) + b"\0")
        else:
            f.write(comm.encode() + b"\0")
    with open(f"{pdir}/cgroup", "w") as f:
        f.write(f"0::{cg}\n")
    ns_line = f"NSpid:\t" + "\t".join(str(x) for x in nspids) + "\n" if nspids else f"NSpid:\t{pid}\n"
    with open(f"{pdir}/status", "w") as f:
        f.write(f"Name:\t{comm}\nTgid:\t{pid}\nPid:\t{pid}\nPPid:\t{ppid}\nUid:\t{uid}\t{uid}\t{uid}\t{uid}\n{ns_line}")
    stat_tail = " ".join(["0"] * 18) + f" {starttime} " + " ".join(["0"] * 10)
    with open(f"{pdir}/stat", "w") as f:
        f.write(f"{pid} ({comm}) S {ppid} {stat_tail}\n")
    for t in tids:
        tdir = f"{pdir}/task/{t}"
        os.makedirs(tdir, exist_ok=True)
        with open(f"{tdir}/status", "w") as f:
            f.write(f"Name:\t{comm}\nTgid:\t{pid}\nPid:\t{t}\nPPid:\t{ppid}\nUid:\t{uid}\t{uid}\t{uid}\t{uid}\n{ns_line}")
        with open(f"{tdir}/stat", "w") as f:
            f.write(f"{t} ({comm}) S {ppid} {stat_tail}\n")

class MockOps(focus.SyscallOps):
    def __init__(self, all_cpus):
        self.all_cpus = set(all_cpus)
        self.attrs = {}
        self.ioprios = {}
        self.affs = {}
        self.calls = []

    def seed(self, tid, policy=focus.SCHED_NORMAL, nice=0, prio=0, umin=0, umax=1024, ioprio=0):
        a = focus.SchedAttr()
        a.sched_policy = policy
        a.sched_nice = nice
        a.sched_priority = prio
        a.sched_util_min = umin
        a.sched_util_max = umax
        self.attrs[tid] = a
        self.ioprios[tid] = ioprio
        self.affs[tid] = set(self.all_cpus)

    def sched_getattr(self, tid):
        if tid not in self.attrs:
            self.seed(tid)
        src = self.attrs[tid]
        out = focus.SchedAttr()
        out.sched_policy = src.sched_policy
        out.sched_nice = src.sched_nice
        out.sched_priority = src.sched_priority
        out.sched_util_min = src.sched_util_min
        out.sched_util_max = src.sched_util_max
        return out

    def sched_setattr(self, tid, policy, nice, priority, flags, util_min, util_max):
        if tid not in self.attrs:
            self.seed(tid)
        cur = self.attrs[tid]
        if not (flags & focus.SCHED_FLAG_KEEP_POLICY):
            cur.sched_policy = policy
        if not (flags & focus.SCHED_FLAG_KEEP_PARAMS):
            cur.sched_nice = nice
            cur.sched_priority = priority
        if flags & focus.SCHED_FLAG_UTIL_CLAMP_MIN:
            cur.sched_util_min = 0 if util_min == focus.UCLAMP_RESET else util_min
        if flags & focus.SCHED_FLAG_UTIL_CLAMP_MAX:
            cur.sched_util_max = 1024 if util_max == focus.UCLAMP_RESET else util_max
        self.calls.append(("sched_setattr", tid, cur.sched_policy, cur.sched_nice, cur.sched_util_min, cur.sched_util_max))

    def ioprio_get(self, tid):
        return self.ioprios.get(tid, 0)

    def ioprio_set(self, tid, ioprio):
        self.ioprios[tid] = ioprio
        self.calls.append(("ioprio_set", tid, focus.ioprio_class(ioprio), focus.ioprio_data(ioprio)))

    def sched_getaffinity(self, tid):
        return set(self.affs.get(tid, self.all_cpus))

    def sched_setaffinity(self, tid, cpus):
        self.affs[tid] = set(cpus)
        self.calls.append(("sched_setaffinity", tid, sorted(cpus)))

topo = focus.Topology(
    all_cpus=set(range(14)), p_policies=[], e_policies=[], solo_cpu=9,
    solo_cluster={9, 10, 11, 12, 13}, other_cpus=set(range(9)), other_p_cpus={4, 5, 6, 7, 8},
    all_p_cpus=set(range(4, 14)), e_cpus={0, 1, 2, 3}, e_cap=383, max_cap=1024,
    asymmetric=True, tier3_uclamp_max=352, tier3_uclamp_max_pct="34.38",
    default_boost=819, stage1_min_boost=512,
)

for d in ("/user.slice", f"/user.slice/user-{uid}.slice", user_base, session_slice, app_slice, app_graphical):
    mk_cg(d)

# ---------------------------------------------------------------------------
# 8a. Bug 1 + Bug 2: Helium gpu-process never gets SCHED_BATCH/IOPRIO_CLASS_IDLE;
#     newly forked renderer + reparented helper in demoted scope promoted cleanly
#     by promote_fast() (with app_pids union + two-pass) AND by reconcile() Tier-2!
# ---------------------------------------------------------------------------
sc_helium = f"{app_slice}/app-helium-1001.scope"
sc_other = f"{app_slice}/app-kitty-1002.scope"
mk_cg(sc_helium, pids=(100, 101))
mk_cg(sc_other, pids=(200,))
mk_proc(100, 1, "helium", sc_helium, tids=[100])
mk_proc(101, 100, "helium", sc_helium, tids=[101, 102], cmdline=["/usr/bin/helium", "--type=gpu-process"])
mk_proc(200, 1, "kitty", sc_other, tids=[200])

ops = MockOps(topo.all_cpus)
for t in (100, 101, 102, 200):
    ops.seed(t, policy=focus.SCHED_NORMAL, nice=0, ioprio=0)
# Give gpu-process explicit default BE/4 ioprio so we can prove it stays untouched
ops.ioprios[101] = focus.ioprio_value(focus.IOPRIO_CLASS_BE, 4)
ops.ioprios[102] = focus.ioprio_value(focus.IOPRIO_CLASS_BE, 4)

store = focus.StateStore(path=state_file)
aff = focus.AffinityManager(ops, topo, proc_root=proc_root, cgroup_root=cg_root, state_store=store)
mem = focus.MemoryLowController(uid, cgroup_root=cg_root, state_store=store)
enf = focus.QosEnforcer(uid, ops, topo, aff, mem, cgroup_root=cg_root, proc_root=proc_root, state_store=store)

monitors = [{"id": 0, "activeWorkspace": {"id": 1}, "specialWorkspace": {"id": 0}}]
clients = [
    {"address": "0xaa01", "mapped": True, "hidden": False, "pinned": False, "pid": 200, "workspace": {"id": 1}, "fullscreen": 0, "class": "kitty"},
    {"address": "0xbb01", "mapped": True, "hidden": False, "pinned": False, "pid": 100, "workspace": {"id": 4}, "fullscreen": 0, "class": "helium"},
]
active_win = {"address": "0xaa01", "pid": 200, "fullscreen": 0, "class": "kitty"}
snap = focus.scan_user_procs(uid, proc_root=proc_root)
groups, wcache, tier0 = focus.classify_apps(monitors, clients, active_win, snap, set(), uid, os.getpid(), cgroup_root=cg_root, proc_root=proc_root, runtime_dir=rt_dir)

# Grace -> Tier-3 demotion (AC idle foreground: cap_ecores=False so inherited_umax is False!)
enf.reconcile(groups, wcache, tier0, 10.0, tier1_boost=819, foreground_busy=False, on_ac=True, known_owned_pids=snap.procs)
enf.reconcile(groups, wcache, tier0, 12.0, tier1_boost=819, foreground_busy=False, on_ac=True, known_owned_pids=snap.procs)

# Bug 2 assertions: NO SCHED_BATCH and NO IOPRIO_CLASS_IDLE anywhere!
assert ops.attrs[100].sched_policy == focus.SCHED_NORMAL and ops.attrs[100].sched_nice == 10
assert focus.ioprio_class(ops.ioprios[100]) == focus.IOPRIO_CLASS_BE and focus.ioprio_data(ops.ioprios[100]) == 7
assert ops.attrs[101].sched_policy == focus.SCHED_NORMAL and ops.attrs[101].sched_nice == 10
assert ops.attrs[102].sched_policy == focus.SCHED_NORMAL and ops.attrs[102].sched_nice == 10
assert ops.ioprios[101] == focus.ioprio_value(focus.IOPRIO_CLASS_BE, 4), "gpu-process must skip Tier-3 ioprio demotion"
assert ops.ioprios[102] == focus.ioprio_value(focus.IOPRIO_CLASS_BE, 4), "gpu-process threads must skip Tier-3 ioprio demotion"
assert sc_helium in enf.demoted_scopes

# Now while Helium is demoted, spawn TWO new processes inside sc_helium AFTER last reconcile
# (NOT present in cached group.member_pids!):
# - PID 103: forked from 100 (ppid=100), inheriting SCHED_NORMAL + nice=10 + BE/7
# - PID 104: reparented to init (ppid=1), carrying legacy SCHED_BATCH + nice=10 + IOPRIO_CLASS_IDLE
# - PID 105: gpu-process child (ppid=101), inheriting SCHED_NORMAL + nice=10 + default ioprio (BE/4)
mk_proc(103, 100, "helium", sc_helium, tids=[103])
mk_proc(104, 1, "helium-worker", sc_helium, tids=[104])
mk_proc(105, 101, "CrGpuMain", sc_helium, tids=[105])
mk_cg(sc_helium, pids=(100, 101, 103, 104, 105), weight=20, io_weight=20)
ops.seed(103, policy=focus.SCHED_NORMAL, nice=10, umax=1024, ioprio=focus.ioprio_value(focus.IOPRIO_CLASS_BE, 7))
ops.seed(104, policy=focus.SCHED_BATCH, nice=10, umax=1024, ioprio=focus.ioprio_value(focus.IOPRIO_CLASS_IDLE, 0))
ops.seed(105, policy=focus.SCHED_NORMAL, nice=10, umax=1024, ioprio=focus.ioprio_value(focus.IOPRIO_CLASS_BE, 4))

# Confirm cached member_pids does NOT know about 103/104/105 yet
assert 103 not in wcache["bb01"].member_pids
assert 104 not in wcache["bb01"].member_pids
assert 105 not in wcache["bb01"].member_pids

# Instant focus switch via promote_fast(): MUST union app_pids(dedicated_scopes) & run two-pass!
assert enf.promote_fast("0xbb01", 819, low_power=False) is True
for tid_chk in (100, 101, 102, 103, 104, 105):
    assert ops.attrs[tid_chk].sched_policy == focus.SCHED_NORMAL, f"TID {tid_chk} stuck in policy {ops.attrs[tid_chk].sched_policy}"
    assert ops.attrs[tid_chk].sched_nice == 0, f"TID {tid_chk} stuck at nice {ops.attrs[tid_chk].sched_nice}"
    assert ops.attrs[tid_chk].sched_util_min == 819, f"TID {tid_chk} missed Tier-1 boost"
    assert ops.attrs[tid_chk].sched_util_max == 1024
    assert ops.ioprios[tid_chk] == focus.ioprio_value(focus.IOPRIO_CLASS_BE, 0), f"TID {tid_chk} ioprio not promoted: {ops.ioprios[tid_chk]}"
    assert enf.saved_tids[tid_chk].policy == focus.SCHED_NORMAL
    assert enf.saved_tids[tid_chk].nice == 0
assert sc_helium not in enf.demoted_scopes
assert 100 not in enf.demoted_tgids

# Contrasting check: after refocus, a voluntary nice=10 worker spawned in sc_helium keeps nice=10
mk_proc(106, 100, "helium-bg-opt", sc_helium, tids=[106])
mk_cg(sc_helium, pids=(100, 101, 103, 104, 105, 106), weight=200, io_weight=200)
ops.seed(106, policy=focus.SCHED_NORMAL, nice=10, umax=1024, ioprio=0)
enf.refresh_tier1_group(wcache["bb01"], 819, low_power=False)
assert ops.attrs[106].sched_nice == 10, "voluntary post-focus nice=10 worker must keep nice=10"

# Also verify Tier-3 -> Tier-2 transition cleans up uncaptured inherited-demoted children via two-pass reconcile!
snap = focus.scan_user_procs(uid, proc_root=proc_root)
groups, wcache, tier0 = focus.classify_apps(monitors, clients, active_win, snap, set(), uid, os.getpid(), cgroup_root=cg_root, proc_root=proc_root, runtime_dir=rt_dir)
enf.reconcile(groups, wcache, tier0, 20.0, tier1_boost=819, foreground_busy=False, on_ac=True, known_owned_pids=snap.procs)
enf.reconcile(groups, wcache, tier0, 22.0, tier1_boost=819, foreground_busy=False, on_ac=True, known_owned_pids=snap.procs)
assert sc_helium in enf.demoted_scopes
mk_proc(107, 100, "helium-t2-child", sc_helium, tids=[107])
mk_cg(sc_helium, pids=(100, 101, 103, 104, 105, 106, 107), weight=20, io_weight=20)
ops.seed(107, policy=focus.SCHED_BATCH, nice=10, umax=1024, ioprio=focus.ioprio_value(focus.IOPRIO_CLASS_IDLE, 0))
# Move Helium to workspace 1 (visible unfocused -> Tier 2) without ever focusing it
clients_t2 = [
    {"address": "0xaa01", "mapped": True, "hidden": False, "pinned": False, "pid": 200, "workspace": {"id": 1}, "fullscreen": 0, "class": "kitty"},
    {"address": "0xbb01", "mapped": True, "hidden": False, "pinned": False, "pid": 100, "workspace": {"id": 1}, "fullscreen": 0, "class": "helium"},
]
snap_t2 = focus.scan_user_procs(uid, proc_root=proc_root)
groups_t2, wcache_t2, tier0_t2 = focus.classify_apps(monitors, clients_t2, active_win, snap_t2, set(), uid, os.getpid(), cgroup_root=cg_root, proc_root=proc_root, runtime_dir=rt_dir)
assert wcache_t2["bb01"].tier == 2
enf.reconcile(groups_t2, wcache_t2, tier0_t2, 23.0, tier1_boost=819, foreground_busy=False, on_ac=True, known_owned_pids=snap_t2.procs)
assert ops.attrs[107].sched_policy == focus.SCHED_NORMAL and ops.attrs[107].sched_nice == 0, f"Tier-3->Tier-2 leaked inherited state on 107: pol={ops.attrs[107].sched_policy} nice={ops.attrs[107].sched_nice}"
assert ops.ioprios[107] == focus.ioprio_value(focus.IOPRIO_CLASS_NONE, 0)
assert sc_helium not in enf.demoted_scopes
enf.restore_all()

# ---------------------------------------------------------------------------
# 8b. Bug 3A + 3B + 3C: Hidden Flatpak Roblox (cordial-run) with PipeWire audio,
#     delegated .scope/app sub-cgroup, namespaced XWayland PID=2, and app-graphical.slice
#     cpu.weight parity vs hidden Spotifast/Yapfast/Firefox audio exemption!
# ---------------------------------------------------------------------------
sc_cordial = f"{app_graphical}/app-flatpak-io.github.AxxzyWasTaken.CordialSilicon-4242.scope"
sc_cordial_app = f"{sc_cordial}/app"
sc_spotifast = f"{app_graphical}/app-flatpak-com.spotify.Client-5555.scope"
sc_yapfast = f"{app_slice}/app-yapfast-6666.scope"

mk_cg(sc_cordial, pids=(300,))
mk_cg(sc_cordial_app, pids=(301,))
mk_cg(sc_spotifast, pids=(400,))
mk_cg(sc_yapfast, pids=(500,))

# Host PIDs for Flatpak Cordial (300=bwrap monitor, 301=cordial-run with NSpid 2 + RT audio TID 302)
mk_proc(300, 1, "bwrap", sc_cordial, tids=[300], nspids=[300])
mk_proc(301, 300, "cordial-run", sc_cordial_app, tids=[301, 302], nspids=[301, 2])
# Host PID for Flatpak Spotify (400=spotify ALSO has NSpid 2 -> tests disambiguation!)
mk_proc(400, 1, "spotify", sc_spotifast, tids=[400], nspids=[400, 2])
# Host PID for native Yapfast voice app
mk_proc(500, 1, "yapfast", sc_yapfast, tids=[500])

# Create /run/user/<uid>/.flatpak/<instance>/{pid,info} for Cordial and bwrapinfo.json for Spotify
fp_cordial = f"{rt_dir}/.flatpak/inst-cordial"
fp_spotify = f"{rt_dir}/.flatpak/inst-spotify"
os.makedirs(fp_cordial, exist_ok=True)
os.makedirs(fp_spotify, exist_ok=True)
with open(f"{fp_cordial}/pid", "w") as f:
    f.write("300\n")
with open(f"{fp_cordial}/info", "w") as f:
    f.write("[Application]\nname=io.github.AxxzyWasTaken.CordialSilicon\ncommand=/app/bin/cordial-run\n")
with open(f"{fp_spotify}/bwrapinfo.json", "w") as f:
    f.write(json.dumps({"child-pid": 400}))
with open(f"{fp_spotify}/info", "w") as f:
    f.write("[Application]\nname=com.spotify.Client\n")

for t in (300, 301, 400, 500):
    ops.seed(t, policy=focus.SCHED_NORMAL, nice=0, ioprio=0)
# Cordial RT audio thread 302 must NEVER be demoted or pinned to E-cores!
ops.seed(302, policy=focus.SCHED_RR, nice=0, prio=20, umin=1024, umax=1024, ioprio=0)

# Hyprland reports XWayland namespaced pid=2 for BOTH hidden cordial-run and hidden com.spotify.Client,
# plus hidden yapfast, plus foreign dead pid=99999!
clients_fp = [
    {"address": "0xaa01", "mapped": True, "hidden": False, "pinned": False, "pid": 200, "workspace": {"id": 1}, "fullscreen": 0, "class": "kitty"},
    {"address": "0xcc01", "mapped": True, "hidden": False, "pinned": False, "pid": 2, "workspace": {"id": 5}, "fullscreen": 0, "class": "cordial-run", "xwayland": True},
    {"address": "0xdd01", "mapped": True, "hidden": False, "pinned": False, "pid": 2, "workspace": {"id": 6}, "fullscreen": 0, "class": "com.spotify.Client", "xwayland": True},
    {"address": "0xee01", "mapped": True, "hidden": False, "pinned": False, "pid": 500, "workspace": {"id": 7}, "fullscreen": 0, "class": "yapfast"},
    {"address": "0xff01", "mapped": True, "hidden": False, "pinned": False, "pid": 99999, "workspace": {"id": 8}, "fullscreen": 0, "class": "nonexistent"},
]
snap_fp = focus.scan_user_procs(uid, proc_root=proc_root)
# ALL THREE hidden apps have active PipeWire audio streams!
audio_pids = {301, 400, 500}
groups_fp, wcache_fp, tier0_fp = focus.classify_apps(
    monitors, clients_fp, active_win, snap_fp, audio_pids, uid, os.getpid(),
    cgroup_root=cg_root, proc_root=proc_root, runtime_dir=rt_dir,
)

# Bug 3B: Flatpak XWayland PID resolution resolved cordial-run -> 301 (with scope sc_cordial!)
# and disambiguated com.spotify.Client -> 400 even though BOTH had NSpid=2, while skipping dead 99999!
assert "cc01" in wcache_fp, "Flatpak XWayland cordial-run with namespaced PID 2 must resolve"
assert "dd01" in wcache_fp, "Flatpak com.spotify.Client with namespaced PID 2 must resolve"
assert "ff01" not in wcache_fp, "Unmatched dead PID must not resolve"
g_cordial = wcache_fp["cc01"]
g_spotify = wcache_fp["dd01"]
g_yapfast = wcache_fp["ee01"]
assert 300 in g_cordial.member_pids and 301 in g_cordial.member_pids
assert sc_cordial in g_cordial.writable_scopes, f"delegated .scope/app must map to writable parent scope: {g_cordial.writable_scopes}"
assert 400 in g_spotify.member_pids and sc_spotifast in g_spotify.writable_scopes

# Bug 3A: Hidden 3D game cordial-run stays Tier 3 despite active PipeWire audio;
# hidden com.spotify.Client & yapfast stay Tier 2!
assert g_cordial.has_audio is True and g_cordial.tier == 3, f"hidden game must NOT escape Tier 3 via PipeWire audio: tier={g_cordial.tier}"
assert g_spotify.has_audio is True and g_spotify.tier == 2, f"hidden Spotify playing audio must stay Tier 2: tier={g_spotify.tier}"
assert g_yapfast.has_audio is True and g_yapfast.tier == 2, f"hidden Yapfast playing audio must stay Tier 2: tier={g_yapfast.tier}"

# Also verify scope-only Flatpak resolution (no .flatpak dir, win_pid=-1) and unique NSpid resolution!
sc_sober = f"{app_slice}/app-flatpak-org.vinegarhq.Sober-7777.scope"
mk_cg(sc_sober, pids=(700,))
mk_proc(700, 1, "sober-bin", sc_sober, tids=[700], nspids=[700, 42])
snap_sober = focus.scan_user_procs(uid, proc_root=proc_root)
clients_sober = [
    {"address": "0xaa01", "mapped": True, "hidden": False, "pinned": False, "pid": 200, "workspace": {"id": 1}, "fullscreen": 0, "class": "kitty"},
    {"address": "0xab01", "mapped": True, "hidden": False, "pinned": False, "pid": -1, "workspace": {"id": 5}, "fullscreen": 0, "class": "org.vinegarhq.Sober"},
    {"address": "0xab02", "mapped": True, "hidden": False, "pinned": False, "pid": 42, "workspace": {"id": 5}, "fullscreen": 0, "class": "Roblox"},
]
_, wcache_sober, _ = focus.classify_apps(
    monitors, clients_sober, active_win, snap_sober, {700}, uid, os.getpid(),
    cgroup_root=cg_root, proc_root=proc_root, runtime_dir=f"{root}/empty-rt",
)
assert "ab01" in wcache_sober and 700 in wcache_sober["ab01"].member_pids and wcache_sober["ab01"].tier == 3
assert "ab02" in wcache_sober and 700 in wcache_sober["ab02"].member_pids and wcache_sober["ab02"].tier == 3

# Bug 3C: Sub-slice cpu.weight parity on app-graphical.slice!
# Step 1: While Spotify (Tier 2) ALSO lives in app-graphical.slice alongside Cordial (Tier 3),
# app-graphical.slice/cpu.weight MUST stay 100!
enf.reconcile(groups_fp, wcache_fp, tier0_fp, 100.0, tier1_boost=819, foreground_busy=True, on_ac=True, known_owned_pids=snap_fp.procs)
t3_fp = enf.reconcile(groups_fp, wcache_fp, tier0_fp, 102.0, tier1_boost=819, foreground_busy=True, on_ac=True, known_owned_pids=snap_fp.procs)
assert open(f"{cg_root}{sc_cordial}/cpu.weight").read().strip() == "20"
assert open(f"{cg_root}{sc_cordial}/cpu.uclamp.max").read().strip() == "max", "scope with RT audio thread 302 must skip scope uclamp.max"
assert ops.attrs[301].sched_policy == focus.SCHED_NORMAL and ops.attrs[301].sched_nice == 10 and ops.attrs[301].sched_util_max == 352
assert ops.attrs[302].sched_policy == focus.SCHED_RR and ops.attrs[302].sched_priority == 20 and ops.attrs[302].sched_util_min == 1024
assert ops.attrs[400].sched_nice == 0 and open(f"{cg_root}{sc_spotifast}/cpu.weight").read().strip() == "100"
assert open(f"{cg_root}{app_graphical}/cpu.weight").read().strip() == "100", "app-graphical.slice with Tier-2 Spotify sibling must keep weight 100"

# Contention guard on hidden Cordial must pin CFS TID 301 to e_cpus while leaving RT audio TID 302 unpinned!
with open(f"{cg_root}{sc_cordial}/cpu.stat", "w") as f:
    f.write("usage_usec 1000000\n")
enf.update_contention_guard(t3_fp, snap_fp, 103.0, tier1_busy_or_input_hold=True, p_gov_perf=False)
with open(f"{cg_root}{sc_cordial}/cpu.stat", "w") as f:
    f.write("usage_usec 5000000\n")
enf.update_contention_guard(t3_fp, snap_fp, 104.0, tier1_busy_or_input_hold=True, p_gov_perf=False)
with open(f"{cg_root}{sc_cordial}/cpu.stat", "w") as f:
    f.write("usage_usec 9000000\n")
enf.update_contention_guard(t3_fp, snap_fp, 105.0, tier1_busy_or_input_hold=True, p_gov_perf=False)
assert enf.contention_active is True
assert ops.affs[301] == topo.e_cpus, "CFS game render thread must be guarded on E-cores under contention"
assert ops.affs[302] == topo.all_cpus, "RT audio thread 302 must NOT be pinned to E-cores by contention guard"

# Step 2: Spotify audio pauses -> BOTH Cordial & Spotify in app-graphical.slice are now Tier 3!
# Wait out Spotify's grace -> app-graphical.slice/cpu.weight MUST mirror TIER3_CPU_WEIGHT (20)!
groups_fp2, wcache_fp2, tier0_fp2 = focus.classify_apps(
    monitors, clients_fp, active_win, snap_fp, {301, 500}, uid, os.getpid(),
    cgroup_root=cg_root, proc_root=proc_root, runtime_dir=rt_dir,
)
assert wcache_fp2["dd01"].tier == 3
enf.reconcile(groups_fp2, wcache_fp2, tier0_fp2, 110.0, tier1_boost=819, foreground_busy=True, on_ac=True, known_owned_pids=snap_fp.procs)
assert open(f"{cg_root}{app_graphical}/cpu.weight").read().strip() == "100", "Spotify still in grace (Tier 2) -> keep 100"
enf.reconcile(groups_fp2, wcache_fp2, tier0_fp2, 112.0, tier1_boost=819, foreground_busy=True, on_ac=True, known_owned_pids=snap_fp.procs)
assert open(f"{cg_root}{app_graphical}/cpu.weight").read().strip() == "20", "Tier-3-only app-graphical.slice must mirror cpu.weight=20"

# Verify app-graphical.slice cpu_weight is persisted in StateStore for crash recovery!
persisted = json.loads(open(state_file).read())
assert app_graphical in persisted["scopes"] and persisted["scopes"][app_graphical]["cpu_weight"] == "100"

# Step 3: Instant focus switch to Cordial via promote_fast() MUST immediately restore app-graphical.slice to 100!
assert enf.promote_fast("0xcc01", 819, low_power=False) is True
assert open(f"{cg_root}{app_graphical}/cpu.weight").read().strip() == "100", "promote_fast must immediately restore app-graphical.slice weight to 100"
assert ops.attrs[301].sched_nice == 0 and ops.attrs[301].sched_util_min == 819

# Step 4: Re-demote app-graphical.slice, then verify unclassified headless PID inside app-graphical.slice blocks demotion!
enf.reconcile(groups_fp2, wcache_fp2, tier0_fp2, 120.0, tier1_boost=819, foreground_busy=True, on_ac=True, known_owned_pids=snap_fp.procs)
enf.reconcile(groups_fp2, wcache_fp2, tier0_fp2, 122.0, tier1_boost=819, foreground_busy=True, on_ac=True, known_owned_pids=snap_fp.procs)
assert open(f"{cg_root}{app_graphical}/cpu.weight").read().strip() == "20"
sc_headless = f"{app_graphical}/app-headless-8888.scope"
mk_cg(sc_headless, pids=(888,))
mk_proc(888, 1, "bg-daemon", sc_headless, tids=[888])
snap_hl = focus.scan_user_procs(uid, proc_root=proc_root)
enf.reconcile(groups_fp2, wcache_fp2, tier0_fp2, 123.0, tier1_boost=819, foreground_busy=True, on_ac=True, known_owned_pids=snap_hl.procs)
assert open(f"{cg_root}{app_graphical}/cpu.weight").read().strip() == "100", "unclassified headless process in app-graphical.slice must restore weight to 100"

# Step 5: Remove headless PID, re-demote to 20, then verify crash recovery (--recover / recover_state) restores app-graphical.slice!
mk_cg(sc_headless, pids=())
shutil.rmtree(f"{proc_root}/888")
snap_hl2 = focus.scan_user_procs(uid, proc_root=proc_root)
enf.reconcile(groups_fp2, wcache_fp2, tier0_fp2, 124.0, tier1_boost=819, foreground_busy=True, on_ac=True, known_owned_pids=snap_hl2.procs)
assert open(f"{cg_root}{app_graphical}/cpu.weight").read().strip() == "20"
assert focus.recover_state(ops, state_path=state_file, proc_root=proc_root, cgroup_root=cg_root) is True
assert open(f"{cg_root}{app_graphical}/cpu.weight").read().strip() == "100", "crash recovery must restore app-graphical.slice cpu.weight"
assert not os.path.exists(state_file)

# ---------------------------------------------------------------------------
# 8c. Adversarial review regression tests (B1, B2, I1..I7):
#     1) Voluntary nice=10 and ionice -c3 workers survive hide->refocus->hide->refocus->restore_all & --recover
#     2) Hidden worker renicing to 19 or voluntary SCHED_BATCH is never raised back to nice 10 / SCHED_NORMAL
#     3) Late child in PID-only group (via task/*/children) + thread cloned during Pass 1 of promote_fast
#     4) .flatpak FIFO / symlink / Infinity / huge PID / deeply nested JSON never hang or crash
#     5) Two instances of same Flatpak resolve; stale reused PID rejected; unrelated pid=2 not attached to Spotify
#     6) Terminals (konsole), PWA browsers (brave-music-Default), and mixed-class browser groups keep audio Tier-2
#     7) Space-joined Chromium /proc/<pid>/cmdline detected by _is_gpu_process
#     8) Failed app-graphical.slice restore retains saved state and succeeds on retry
# ---------------------------------------------------------------------------
enf.restore_all()

# (1) & (2) & (7): Voluntary nice=10, ionice -c3, renice-to-19, space-joined gpu-process cmdline
sc_adv = f"{app_slice}/app-helium-9901.scope"
mk_cg(sc_adv, pids=(900, 901))
mk_proc(900, 1, "helium", sc_adv, tids=[900, 902, 903, 904])
mk_proc(901, 900, "helium", sc_adv, tids=[901])
# Space-joined Chromium cmdline (single NUL-terminated string with spaces!)
with open(f"{proc_root}/901/cmdline", "wb") as f:
    f.write(b"/usr/bin/helium --type=gpu-process --gpu-preferences=abc\0")
assert focus._is_gpu_process(901, proc_root=proc_root) is True, "space-joined Chromium cmdline must be detected"

adv_ops = MockOps(topo.all_cpus)
adv_ops.seed(900, policy=focus.SCHED_NORMAL, nice=0, ioprio=0)
adv_ops.seed(901, policy=focus.SCHED_NORMAL, nice=0, ioprio=focus.ioprio_value(focus.IOPRIO_CLASS_BE, 4))
adv_ops.seed(902, policy=focus.SCHED_NORMAL, nice=10, ioprio=0)  # voluntary nice=10 Chromium bg thread
adv_ops.seed(903, policy=focus.SCHED_NORMAL, nice=0, ioprio=focus.ioprio_value(focus.IOPRIO_CLASS_IDLE, 0))  # voluntary ionice -c3
adv_ops.seed(904, policy=focus.SCHED_NORMAL, nice=0, ioprio=0)  # will self-renice to 19 while hidden

adv_store = focus.StateStore(path=state_file)
adv_aff = focus.AffinityManager(adv_ops, topo, proc_root=proc_root, cgroup_root=cg_root, state_store=adv_store)
adv_mem = focus.MemoryLowController(uid, cgroup_root=cg_root, state_store=adv_store)
adv_enf = focus.QosEnforcer(uid, adv_ops, topo, adv_aff, adv_mem, cgroup_root=cg_root, proc_root=proc_root, state_store=adv_store)

grp_adv_t3 = {
    ("scope", (sc_adv,)): focus.AppGroup(
        key=("scope", (sc_adv,)), tier=3, dedicated_scopes=(sc_adv,), writable_scopes=(sc_adv,),
        member_pids={900, 901}, win_classes={"helium"},
    )
}
grp_adv_t1 = {
    ("scope", (sc_adv,)): focus.AppGroup(
        key=("scope", (sc_adv,)), tier=1, dedicated_scopes=(sc_adv,), writable_scopes=(sc_adv,),
        member_pids={900, 901}, win_classes={"helium"}, focus_pid=900,
    )
}

# Cycle 1: Grace (Tier 2) -> Hide (Tier 3)
adv_enf.reconcile(grp_adv_t3, {}, set(), 200.0, tier1_boost=819, foreground_busy=False, on_ac=True)
adv_enf.reconcile(grp_adv_t3, {}, set(), 202.0, tier1_boost=819, foreground_busy=False, on_ac=True)
# Voluntary nice=10 (902) captured as nice=10; voluntary ionice -c3 (903) NOT raised to BE/7;
# space-joined gpu-process (901) skips ioprio demotion!
assert adv_enf.saved_tids[902].nice == 10, f"B1: voluntary nice=10 erased to {adv_enf.saved_tids[902].nice}"
assert adv_enf.saved_tids[903].ioprio == focus.ioprio_value(focus.IOPRIO_CLASS_IDLE, 0), "B1: voluntary ionice -c3 erased"
assert adv_ops.ioprios[903] == focus.ioprio_value(focus.IOPRIO_CLASS_IDLE, 0), "I2: ionice -c3 must not be raised to BE/7"
assert adv_ops.ioprios[901] == focus.ioprio_value(focus.IOPRIO_CLASS_BE, 4), "I6: space-joined gpu-process must skip ioprio demotion"

# While hidden, 904 renices itself to 19 and switches to SCHED_BATCH -> next reconcile must NOT raise it!
adv_ops.attrs[904].sched_nice = 19
adv_ops.attrs[904].sched_policy = focus.SCHED_BATCH
adv_enf.reconcile(grp_adv_t3, {}, set(), 203.0, tier1_boost=819, foreground_busy=True, on_ac=True)
assert adv_ops.attrs[904].sched_nice == 19, f"I2: reniced nice=19 pulled back to {adv_ops.attrs[904].sched_nice}"
assert adv_ops.attrs[904].sched_policy == focus.SCHED_BATCH, "I2: voluntary SCHED_BATCH reverted"

# R1: Separate ionice -c3 process (like `ionice -c3 make`) hidden on AC with foreground_busy=False
# forks a child while hidden (inheriting SCHED_NORMAL + nice=10 + IDLE ioprio):
# on refocus, the child MUST restore to nice=0 while keeping IDLE ioprio!
mk_proc(905, 900, "make", sc_adv, tids=[905])
mk_cg(sc_adv, pids=(900, 901, 905), weight=20, io_weight=20)
adv_ops.seed(905, policy=focus.SCHED_NORMAL, nice=0, ioprio=focus.ioprio_value(focus.IOPRIO_CLASS_IDLE, 0))
grp_adv_t3[("scope", (sc_adv,))].member_pids.add(905)
grp_adv_t1[("scope", (sc_adv,))].member_pids.add(905)
# First focus -> hide so 905 is captured before demotion with orig nice=0, ioprio=IDLE
adv_enf.reconcile(grp_adv_t1, {}, set(), 203.2, tier1_boost=819, foreground_busy=False, on_ac=True)
# R3: verify 904 kept its self-lowered nice=19 and SCHED_BATCH on refocus!
assert adv_ops.attrs[904].sched_nice == 19 and adv_ops.attrs[904].sched_policy == focus.SCHED_BATCH, "R3: self-lowered 904 raised on refocus"
adv_enf.reconcile(grp_adv_t3, {}, set(), 203.4, tier1_boost=819, foreground_busy=False, on_ac=True)
adv_enf.reconcile(grp_adv_t3, {}, set(), 205.5, tier1_boost=819, foreground_busy=False, on_ac=True)
assert adv_ops.attrs[905].sched_nice == 10 and adv_ops.ioprios[905] == focus.ioprio_value(focus.IOPRIO_CLASS_IDLE, 0)
# Fork compiler child 906 from 905 while hidden (AC, foreground_busy=False -> uclamp_max=1024)
mk_proc(906, 905, "cc1", sc_adv, tids=[906])
mk_cg(sc_adv, pids=(900, 901, 905, 906), weight=20, io_weight=20)
adv_ops.seed(906, policy=focus.SCHED_NORMAL, nice=10, umax=1024, ioprio=focus.ioprio_value(focus.IOPRIO_CLASS_IDLE, 0))
grp_adv_t1[("scope", (sc_adv,))].member_pids.add(906)
grp_adv_t3[("scope", (sc_adv,))].member_pids.add(906)

# Refocus (Tier 1) -> Cycle 2 hide -> Refocus -> restore_all:
# 902 stays nice=10, 903 stays ionice -c3, 904 stays nice=19/SCHED_BATCH, 906 restores nice=0 + IDLE!
adv_enf.reconcile(grp_adv_t1, {}, set(), 206.0, tier1_boost=819, foreground_busy=False, on_ac=True)
assert adv_ops.attrs[902].sched_nice == 10, "B1: voluntary nice=10 lost on refocus"
assert adv_ops.ioprios[903] == focus.ioprio_value(focus.IOPRIO_CLASS_IDLE, 0), "B1: voluntary ionice -c3 lost on refocus"
assert adv_ops.attrs[904].sched_nice == 19 and adv_ops.attrs[904].sched_policy == focus.SCHED_BATCH, "R3: 904 raised"
assert adv_ops.attrs[906].sched_nice == 0, f"R1: child of ionice -c3 parent stuck at nice={adv_ops.attrs[906].sched_nice}"
assert adv_ops.ioprios[906] == focus.ioprio_value(focus.IOPRIO_CLASS_IDLE, 0), "R1: child of ionice -c3 parent lost IDLE ioprio"
adv_enf.reconcile(grp_adv_t3, {}, set(), 207.0, tier1_boost=819, foreground_busy=False, on_ac=True)
adv_enf.reconcile(grp_adv_t3, {}, set(), 209.0, tier1_boost=819, foreground_busy=False, on_ac=True)
adv_enf.reconcile(grp_adv_t1, {}, set(), 210.0, tier1_boost=819, foreground_busy=False, on_ac=True)
assert adv_ops.attrs[902].sched_nice == 10, "B1: voluntary nice=10 lost on cycle 2"
assert adv_ops.ioprios[903] == focus.ioprio_value(focus.IOPRIO_CLASS_IDLE, 0), "B1: voluntary ionice -c3 lost on cycle 2"
assert adv_ops.attrs[904].sched_nice == 19 and adv_ops.attrs[904].sched_policy == focus.SCHED_BATCH
adv_enf.restore_all()
assert adv_ops.attrs[902].sched_nice == 10 and adv_ops.ioprios[903] == focus.ioprio_value(focus.IOPRIO_CLASS_IDLE, 0)
assert adv_ops.attrs[904].sched_nice == 19 and adv_ops.attrs[904].sched_policy == focus.SCHED_BATCH
assert adv_ops.attrs[906].sched_nice == 0 and adv_ops.ioprios[906] == focus.ioprio_value(focus.IOPRIO_CLASS_IDLE, 0)

# (3) Late child in PID-only group (via /proc/<pid>/task/<tid>/children) + thread cloned during Pass 1 of promote_fast
mk_proc(920, 1, "pidonly-app", f"{user_base}/other.slice", tids=[920])
adv_ops.seed(920, policy=focus.SCHED_NORMAL, nice=0, ioprio=0)
grp_pidonly = focus.AppGroup(
    key=("pid", 920), tier=3, dedicated_scopes=(), writable_scopes=(),
    member_pids={920}, window_addrs={"9200"},
)
adv_enf.reconcile({("pid", 920): grp_pidonly}, {"9200": grp_pidonly}, set(), 300.0, tier1_boost=819, on_ac=True, foreground_busy=False)
adv_enf.reconcile({("pid", 920): grp_pidonly}, {"9200": grp_pidonly}, set(), 302.0, tier1_boost=819, on_ac=True, foreground_busy=False)
# Fork child 921 (linked via /proc/920/task/920/children, NOT in cached member_pids!)
mk_proc(921, 920, "pidonly-child", f"{user_base}/other.slice", tids=[921])
with open(f"{proc_root}/920/task/920/children", "w") as f:
    f.write("921\n")
adv_ops.seed(921, policy=focus.SCHED_NORMAL, nice=10, ioprio=focus.ioprio_value(focus.IOPRIO_CLASS_BE, 7))
# Also simulate thread 922 being cloned inside PID 920 DURING Pass 1 of promote_fast!
orig_apply_t1 = adv_enf._apply_tid_tier1
cloned_mid_pass = {"done": False}
def _apply_t1_with_mid_clone(tid, uclamp_min, tgid=None, flush_state=True):
    orig_apply_t1(tid, uclamp_min, tgid=tgid, flush_state=flush_state)
    if tid == 920 and not cloned_mid_pass["done"]:
        cloned_mid_pass["done"] = True
        os.makedirs(f"{proc_root}/920/task/922", exist_ok=True)
        with open(f"{proc_root}/920/task/922/status", "w") as f:
            f.write(f"Name:\tpidonly-app\nTgid:\t920\nPid:\t922\nPPid:\t1\nUid:\t{uid}\t{uid}\t{uid}\t{uid}\n")
        adv_ops.seed(922, policy=focus.SCHED_NORMAL, nice=10, ioprio=focus.ioprio_value(focus.IOPRIO_CLASS_BE, 7))
adv_enf._apply_tid_tier1 = _apply_t1_with_mid_clone
try:
    assert adv_enf.promote_fast("0x9200", 819, low_power=False) is True
finally:
    adv_enf._apply_tid_tier1 = orig_apply_t1
for t_chk in (920, 921, 922):
    assert adv_ops.attrs[t_chk].sched_nice == 0, f"I1: TID {t_chk} leaked nice={adv_ops.attrs[t_chk].sched_nice}"
    assert adv_ops.attrs[t_chk].sched_util_min == 819, f"I1: TID {t_chk} missed boost"
    assert adv_ops.ioprios[t_chk] == focus.ioprio_value(focus.IOPRIO_CLASS_BE, 0)
adv_enf.restore_all()

# (4) Security hardening in .flatpak: FIFO, symlink, Infinity, huge PID, deeply nested JSON
sec_rt = f"{root}/sec-rt"
sec_fp = f"{sec_rt}/.flatpak"
os.makedirs(f"{sec_fp}/fifo-inst", exist_ok=True)
os.mkfifo(f"{sec_fp}/fifo-inst/pid")
os.makedirs(f"{sec_fp}/inf-inst", exist_ok=True)
with open(f"{sec_fp}/inf-inst/bwrapinfo.json", "w") as f:
    f.write('{"child-pid": Infinity}')
os.makedirs(f"{sec_fp}/huge-inst", exist_ok=True)
with open(f"{sec_fp}/huge-inst/bwrapinfo.json", "w") as f:
    f.write('{"child-pid": 99999999999999999999999999}')
os.makedirs(f"{sec_fp}/nest-inst", exist_ok=True)
with open(f"{sec_fp}/nest-inst/bwrapinfo.json", "w") as f:
    f.write("[" * 5000 + "]" * 5000)
# R2: Non-ASCII Unicode digit (`²`.isdigit() == True, int("²") raises ValueError) must not crash!
os.makedirs(f"{sec_fp}/unicode-pid-inst", exist_ok=True)
with open(f"{sec_fp}/unicode-pid-inst/pid", "w", encoding="utf-8") as f:
    f.write("\u00b2\n")
os.makedirs(f"{root}/symlink-target", exist_ok=True)
os.symlink(f"{root}/symlink-target", f"{sec_fp}/sym-inst")
# Must return promptly without hanging or raising!
sec_insts = focus._collect_flatpak_instances(snap_fp, uid, runtime_dir=sec_rt, proc_root=proc_root)
assert isinstance(sec_insts, list)

# (5) Two instances of same Flatpak app-id resolve; stale reused PID rejected; unrelated pid=2 not attached to Spotify
sc_dup1 = f"{app_slice}/app-flatpak-org.example.MultiGame-1111.scope"
sc_dup2 = f"{app_slice}/app-flatpak-org.example.MultiGame-2222.scope"
sc_recycled = f"{app_slice}/app-kitty-9400.scope"
sc_recycled_chrom = f"{app_slice}/app-chromium-9401.scope"
mk_cg(sc_dup1, pids=(931,))
mk_cg(sc_dup2, pids=(932,))
mk_cg(sc_recycled, pids=(933,))
mk_cg(sc_recycled_chrom, pids=(934,))
mk_proc(931, 1, "multigame", sc_dup1, tids=[931], nspids=[931, 2])
mk_proc(932, 1, "multigame", sc_dup2, tids=[932], nspids=[932, 2])
mk_proc(933, 1, "bash", sc_recycled, tids=[933], nspids=[933])  # NOT in a Flatpak or nested PID ns!
mk_proc(934, 1, "chrome", sc_recycled_chrom, tids=[934], nspids=[934, 2])  # R5: nested NSpid in non-Flatpak scope!
stale_rt = f"{root}/stale-rt"
os.makedirs(f"{stale_rt}/.flatpak/old-stale", exist_ok=True)
with open(f"{stale_rt}/.flatpak/old-stale/pid", "w") as f:
    f.write("933\n")
with open(f"{stale_rt}/.flatpak/old-stale/info", "w") as f:
    f.write("[Application]\nname=org.stale.RecycledApp\n")
os.makedirs(f"{stale_rt}/.flatpak/old-stale-chrom", exist_ok=True)
with open(f"{stale_rt}/.flatpak/old-stale-chrom/pid", "w") as f:
    f.write("934\n")
with open(f"{stale_rt}/.flatpak/old-stale-chrom/info", "w") as f:
    f.write("[Application]\nname=org.stale.ChromRecycled\n")
snap_i5 = focus.scan_user_procs(uid, proc_root=proc_root)
clients_i5 = [
    {"address": "0xaa01", "mapped": True, "hidden": False, "pinned": False, "pid": 200, "workspace": {"id": 1}, "fullscreen": 0, "class": "kitty"},
    {"address": "0xd101", "mapped": True, "hidden": False, "pinned": False, "pid": 2, "workspace": {"id": 5}, "fullscreen": 0, "class": "org.example.MultiGame"},
    {"address": "0xd201", "mapped": True, "hidden": False, "pinned": False, "pid": 2, "workspace": {"id": 6}, "fullscreen": 0, "class": "org.stale.RecycledApp"},
    {"address": "0xd202", "mapped": True, "hidden": False, "pinned": False, "pid": 2, "workspace": {"id": 6}, "fullscreen": 0, "class": "org.stale.ChromRecycled"},
    {"address": "0xd301", "mapped": True, "hidden": False, "pinned": False, "pid": 2, "workspace": {"id": 7}, "fullscreen": 0, "class": "unrelated-sandbox"},
]
_, wcache_i5, _ = focus.classify_apps(
    monitors, clients_i5, active_win, snap_i5, set(), uid, os.getpid(),
    cgroup_root=cg_root, proc_root=proc_root, runtime_dir=stale_rt,
)
assert "d101" in wcache_i5 and 931 in wcache_i5["d101"].member_pids and 932 in wcache_i5["d101"].member_pids, "I5: duplicate Flatpak instances must collapse and resolve"
assert "d201" not in wcache_i5, "I7: stale .flatpak dir with recycled non-Flatpak PID must be rejected"
assert "d202" not in wcache_i5, "R5: stale .flatpak dir recycled by Chromium sandbox in non-Flatpak scope must be rejected"
assert "d301" not in wcache_i5, "I4: unrelated pid=2 window must NOT attach to another Flatpak"

# (6) Terminals (konsole), PWA web apps (brave-music-Default), and mixed-class browser groups keep audio Tier-2
for cls_set, want_exempt in (
    ({"konsole"}, True),
    ({"brave-music-Default"}, True),
    ({"org.kde.elisa"}, True),
    ({"helium", "popup-dialog"}, True),
    ({"cordial-run"}, False),
    ({"org.vinegarhq.Sober"}, False),
    (set(), False),
):
    g_tmp = focus.AppGroup(key=("pid", 1), tier=3, dedicated_scopes=(), writable_scopes=(), member_pids={1}, win_classes=cls_set)
    assert focus.should_exempt_audio_group(g_tmp) is want_exempt, f"I3: {cls_set} expected {want_exempt}"

# (8) Failed app-graphical.slice restore retains saved state and retries cleanly when writable
sub_enf = focus.QosEnforcer(uid, adv_ops, topo, adv_aff, adv_mem, cgroup_root=cg_root, proc_root=proc_root, state_store=adv_store)
sub_enf._set_subslice_cpu_weight(app_graphical, focus.TIER3_CPU_WEIGHT)
assert open(f"{cg_root}{app_graphical}/cpu.weight").read().strip() == "20"
os.chmod(f"{cg_root}{app_graphical}/cpu.weight", 0o444)
assert sub_enf._restore_subslice_cpu_weight(app_graphical, flush_state=True) is False
assert app_graphical in sub_enf.saved_subslice_weights, "failed restore must retain saved subslice weight"
os.chmod(f"{cg_root}{app_graphical}/cpu.weight", 0o644)
assert sub_enf._restore_subslice_cpu_weight(app_graphical, flush_state=True) is True
assert open(f"{cg_root}{app_graphical}/cpu.weight").read().strip() == "100"
assert app_graphical not in sub_enf.saved_subslice_weights

# (9) Window switches via promote_fast must honor --no-qos (even with non-zero memory.low budget)
sc_noqos = f"{app_graphical}/app-noqos-9500.scope"
mk_cg(sc_noqos, pids=(950,), weight=100, io_weight=100, uclamp_max="max", mem_low="0")
with open(f"{cg_root}{sc_noqos}/memory.current", "w") as f:
    f.write(str(512 * 1024 * 1024) + "\n")
# Give app.slice and ancestors a real non-zero memory.low budget so memory.low WOULD be written if qos_enabled=True!
for anc_rel in (f"/user.slice", f"/user.slice/user-{uid}.slice", f"/user.slice/user-{uid}.slice/user@{uid}.service", app_slice, app_graphical):
    os.makedirs(f"{cg_root}{anc_rel}", exist_ok=True)
    with open(f"{cg_root}{anc_rel}/memory.low", "w") as f:
        f.write(str(4 * 1024 * 1024 * 1024) + "\n")
mk_proc(950, 1, "noqos-app", sc_noqos, tids=[950])
noqos_ops = MockOps(topo.all_cpus)
noqos_ops.seed(950, policy=focus.SCHED_NORMAL, nice=0, ioprio=0)
noqos_store = focus.StateStore(path=f"{root}/noqos-state.json")
noqos_aff = focus.AffinityManager(noqos_ops, topo, proc_root=proc_root, cgroup_root=cg_root, state_store=noqos_store)
noqos_mem = focus.MemoryLowController(uid, cgroup_root=cg_root, state_store=noqos_store)
assert noqos_mem.compute_budget(sc_noqos) > 0, "test setup: memory.low budget must be non-zero"
noqos_enf = focus.QosEnforcer(uid, noqos_ops, topo, noqos_aff, noqos_mem, cgroup_root=cg_root, proc_root=proc_root, state_store=noqos_store)
grp_noqos = focus.AppGroup(
    key=("scope", (sc_noqos,)), tier=1, dedicated_scopes=(sc_noqos,), writable_scopes=(sc_noqos,),
    member_pids={950}, window_addrs={"9500"}, focus_pid=950,
)
noqos_enf.reconcile(
    {grp_noqos.key: grp_noqos}, {"9500": grp_noqos}, set(), 400.0,
    tier1_boost=819, qos_enabled=False, on_ac=True,
)
assert noqos_enf.promote_fast("0x9500", 819, low_power=False, qos_enabled=False) is True
assert noqos_ops.attrs[950].sched_util_min == 819, "P1-1: promote_fast with --no-qos must still apply Tier-1 uclamp_min boost"
assert open(f"{cg_root}{sc_noqos}/cpu.weight").read().strip() == "100", "P1-1: --no-qos promote_fast must not write cpu.weight"
assert open(f"{cg_root}{sc_noqos}/io.weight").read().strip() == "100", "P1-1: --no-qos promote_fast must not write io.weight"
assert open(f"{cg_root}{sc_noqos}/cpu.uclamp.max").read().strip() == "max", "P1-1: --no-qos promote_fast must not write cpu.uclamp.max"
assert open(f"{cg_root}{sc_noqos}/memory.low").read().strip() == "0", "P1-1: --no-qos promote_fast must not write memory.low"
assert not noqos_enf.saved_scopes and noqos_mem.current_scope is None, "P1-1: --no-qos must leave cgroup QoS untouched"
noqos_enf.reconcile(
    {grp_noqos.key: grp_noqos}, {"9500": grp_noqos}, set(), 401.0,
    tier1_boost=819, qos_enabled=False, on_ac=True,
)
assert open(f"{cg_root}{sc_noqos}/cpu.weight").read().strip() == "100"
assert open(f"{cg_root}{sc_noqos}/io.weight").read().strip() == "100"
assert open(f"{cg_root}{sc_noqos}/memory.low").read().strip() == "0"
# Verify follow() wires qos_enabled=qos_enabled into promote_fast on activewindowv2
import inspect as _inspect
_follow_src = _inspect.getsource(focus.follow)
assert "promote_fast(raw_addr, eff, low_power=low_power, qos_enabled=qos_enabled)" in _follow_src, "P1-1: follow() must pass qos_enabled to promote_fast()"
noqos_enf.restore_all()

# (10) Promoted children forked after last contention guard tick must not remain stuck on E-cores
guard_ops = MockOps(topo.all_cpus)
guard_store = focus.StateStore(path=f"{root}/guard-state.json")
guard_aff = focus.AffinityManager(guard_ops, topo, proc_root=proc_root, cgroup_root=cg_root, state_store=guard_store)
guard_mem = focus.MemoryLowController(uid, cgroup_root=cg_root, state_store=guard_store)
guard_enf = focus.QosEnforcer(uid, guard_ops, topo, guard_aff, guard_mem, cgroup_root=cg_root, proc_root=proc_root, state_store=guard_store)

# 10a: Custom-masked parent 963 ({2,3,4,5}) guarded via real update_contention_guard() -> {2,3};
# late child 964 + grandchild 969 inherit {2,3} without AffinityManager entries.
sc_guard2 = f"{app_graphical}/app-guard-9610.scope"
mk_cg(sc_guard2, pids=(963,), weight=100, io_weight=100, uclamp_max="max")
mk_proc(963, 1, "guard-parent2", sc_guard2, tids=[963])
custom_mask = {2, 3, 4, 5}
guard_ops.seed(963, policy=focus.SCHED_NORMAL, nice=0, ioprio=0)
guard_ops.affs[963] = set(custom_mask)
grp_guard2_t3 = focus.AppGroup(
    key=("scope", (sc_guard2,)), tier=3, dedicated_scopes=(sc_guard2,), writable_scopes=(sc_guard2,),
    member_pids={963}, window_addrs={"9630"},
)
t3_list = guard_enf.reconcile({grp_guard2_t3.key: grp_guard2_t3}, {"9630": grp_guard2_t3}, set(), 503.0, tier1_boost=819, on_ac=True, foreground_busy=True)
t3_list = guard_enf.reconcile({grp_guard2_t3.key: grp_guard2_t3}, {"9630": grp_guard2_t3}, set(), 505.0, tier1_boost=819, on_ac=True, foreground_busy=True)
# Drive real update_contention_guard() across baseline + 2 heavy ticks (4.0 cores >= 0.75 * 4 E-cores)
with open(f"{cg_root}{sc_guard2}/cpu.stat", "w") as f:
    f.write("usage_usec 1000000\n")
assert guard_enf.update_contention_guard(t3_list, None, 505.0, True, False, qos_enabled=True) is False
with open(f"{cg_root}{sc_guard2}/cpu.stat", "w") as f:
    f.write("usage_usec 5000000\n")
assert guard_enf.update_contention_guard(t3_list, None, 506.0, True, False, qos_enabled=True) is False
with open(f"{cg_root}{sc_guard2}/cpu.stat", "w") as f:
    f.write("usage_usec 9000000\n")
assert guard_enf.update_contention_guard(t3_list, None, 507.0, True, False, qos_enabled=True) is True
assert guard_ops.affs[963] == {2, 3}, f"expected custom_mask & e_cpus == {{2,3}}, got {guard_ops.affs[963]}"

# Fork child 964 and grandchild 969 AFTER update_contention_guard() last ran: inherit {2,3} without AffinityManager entry!
mk_proc(964, 963, "guard-child", sc_guard2, tids=[964])
mk_proc(969, 964, "guard-grandchild", sc_guard2, tids=[969])
mk_cg(sc_guard2, pids=(963, 964, 969), weight=20, io_weight=20, uclamp_max="max")
for cpid in (964, 969):
    guard_ops.seed(cpid, policy=focus.SCHED_NORMAL, nice=10, ioprio=focus.ioprio_value(focus.IOPRIO_CLASS_BE, 7))
    guard_ops.affs[cpid] = {2, 3}
    assert cpid not in guard_aff.layers[focus.AFF_TIER3_GUARD] and cpid not in guard_aff.saved_orig

# Promote via promote_fast: parent 963, child 964, AND grandchild 969 must all restore to exact custom_mask {2,3,4,5}!
assert guard_enf.promote_fast("0x9630", 819, low_power=False, qos_enabled=True) is True
assert guard_ops.affs[963] == custom_mask, f"P1-2: parent 963 got {guard_ops.affs[963]}"
assert guard_ops.affs[964] == custom_mask, f"P1-2: promoted child 964 stuck on {guard_ops.affs[964]}"
assert guard_ops.affs[969] == custom_mask, f"P1-2: promoted grandchild 969 got {guard_ops.affs[969]}"

# 10b: Late child 965 discovered only in follow-up Tier-1 reconcile (after promote_fast popped saved_orig[963]):
mk_proc(965, 963, "guard-late-child", sc_guard2, tids=[965])
mk_cg(sc_guard2, pids=(963, 964, 965, 969), weight=200, io_weight=200, uclamp_max="max")
guard_ops.seed(965, policy=focus.SCHED_NORMAL, nice=10, ioprio=focus.ioprio_value(focus.IOPRIO_CLASS_BE, 7))
guard_ops.affs[965] = {2, 3}
grp_guard2_t1 = focus.AppGroup(
    key=("scope", (sc_guard2,)), tier=1, dedicated_scopes=(sc_guard2,), writable_scopes=(sc_guard2,),
    member_pids={963, 964, 965, 969}, window_addrs={"9630"}, focus_pid=963,
)
guard_enf.reconcile({grp_guard2_t1.key: grp_guard2_t1}, {"9630": grp_guard2_t1}, set(), 508.0, tier1_boost=819, on_ac=True, foreground_busy=True)
assert guard_ops.affs[965] == custom_mask, f"P1-2: follow-up reconcile child 965 got {guard_ops.affs[965]}"

# 10c: Tier-3 -> Tier-2 transition (direct reconcile, no promote_fast) after real guard + guard exit:
sc_guard_t2 = f"{app_graphical}/app-guard-9660.scope"
mk_cg(sc_guard_t2, pids=(966,), weight=100, io_weight=100, uclamp_max="max")
mk_proc(966, 1, "guard-t2-parent", sc_guard_t2, tids=[966])
guard_ops.seed(966, policy=focus.SCHED_NORMAL, nice=0, ioprio=0)
grp_t2_demote = focus.AppGroup(
    key=("scope", (sc_guard_t2,)), tier=3, dedicated_scopes=(sc_guard_t2,), writable_scopes=(sc_guard_t2,),
    member_pids={966}, window_addrs={"9660"},
)
t3_t2 = guard_enf.reconcile({grp_t2_demote.key: grp_t2_demote}, {"9660": grp_t2_demote}, set(), 510.0, tier1_boost=819, on_ac=True, foreground_busy=True)
t3_t2 = guard_enf.reconcile({grp_t2_demote.key: grp_t2_demote}, {"9660": grp_t2_demote}, set(), 512.0, tier1_boost=819, on_ac=True, foreground_busy=True)
with open(f"{cg_root}{sc_guard_t2}/cpu.stat", "w") as f:
    f.write("usage_usec 1000000\n")
guard_enf.update_contention_guard(t3_t2, None, 512.0, True, False, qos_enabled=True)
with open(f"{cg_root}{sc_guard_t2}/cpu.stat", "w") as f:
    f.write("usage_usec 5000000\n")
guard_enf.update_contention_guard(t3_t2, None, 513.0, True, False, qos_enabled=True)
with open(f"{cg_root}{sc_guard_t2}/cpu.stat", "w") as f:
    f.write("usage_usec 9000000\n")
assert guard_enf.update_contention_guard(t3_t2, None, 514.0, True, False, qos_enabled=True) is True
assert guard_ops.affs[966] == set(topo.e_cpus)
mk_proc(967, 966, "guard-t2-child", sc_guard_t2, tids=[967])
mk_cg(sc_guard_t2, pids=(966, 967), weight=20, io_weight=20, uclamp_max="max")
guard_ops.seed(967, policy=focus.SCHED_NORMAL, nice=10, ioprio=focus.ioprio_value(focus.IOPRIO_CLASS_BE, 7))
guard_ops.affs[967] = set(topo.e_cpus)
grp_t2_visible = focus.AppGroup(
    key=("scope", (sc_guard_t2,)), tier=2, dedicated_scopes=(sc_guard_t2,), writable_scopes=(sc_guard_t2,),
    member_pids={966, 967}, window_addrs={"9660"},
)
guard_enf.reconcile({grp_t2_visible.key: grp_t2_visible}, {"9660": grp_t2_visible}, set(), 515.0, tier1_boost=819, on_ac=True, foreground_busy=True)
assert guard_ops.affs[966] == set(topo.all_cpus)
assert guard_ops.affs[967] == set(topo.all_cpus), f"P1-2: Tier-2 restored child 967 stuck on E-cores {guard_ops.affs[967]}"

# 10d: Negative check — deliberately E-core-pinned app (taskset -c 0-3) hidden past grace into Tier 3,
# NEVER guarded by update_contention_guard(), then refocused via promote_fast + reconcile MUST keep e_cpus!
sc_vol = f"{app_graphical}/app-vol-9680.scope"
mk_cg(sc_vol, pids=(968,), weight=100, io_weight=100, uclamp_max="max")
mk_proc(968, 1, "voluntary-ecore", sc_vol, tids=[968])
guard_ops.seed(968, policy=focus.SCHED_NORMAL, nice=0, ioprio=0)
guard_ops.affs[968] = set(topo.e_cpus)
grp_vol_t3 = focus.AppGroup(
    key=("scope", (sc_vol,)), tier=3, dedicated_scopes=(sc_vol,), writable_scopes=(sc_vol,),
    member_pids={968}, window_addrs={"9680"},
)
grp_vol_t1 = focus.AppGroup(
    key=("scope", (sc_vol,)), tier=1, dedicated_scopes=(sc_vol,), writable_scopes=(sc_vol,),
    member_pids={968}, window_addrs={"9680"}, focus_pid=968,
)
guard_enf.reconcile({grp_vol_t3.key: grp_vol_t3}, {"9680": grp_vol_t3}, set(), 520.0, tier1_boost=819, on_ac=True, foreground_busy=True)
guard_enf.reconcile({grp_vol_t3.key: grp_vol_t3}, {"9680": grp_vol_t3}, set(), 522.0, tier1_boost=819, on_ac=True, foreground_busy=True)
assert guard_enf.promote_fast("0x9680", 819, low_power=False, qos_enabled=True) is True
assert guard_ops.affs[968] == set(topo.e_cpus), "deliberate E-core pin on hidden never-guarded app must NOT be erased by promote_fast"
guard_enf.reconcile({grp_vol_t1.key: grp_vol_t1}, {"9680": grp_vol_t1}, set(), 523.0, tier1_boost=819, on_ac=True, foreground_busy=True)
assert guard_ops.affs[968] == set(topo.e_cpus), "deliberate E-core pin on hidden never-guarded app must NOT be erased by reconcile"

# 10e: Pinned worker thread {2} inside a guarded multi-thread process survives promote_fast AND follow-up reconcile
sc_mt = f"{app_graphical}/app-guard-9700.scope"
mk_cg(sc_mt, pids=(970,), weight=100, io_weight=100, uclamp_max="max")
mk_proc(970, 1, "mt-app", sc_mt, tids=[970, 971, 972])
guard_ops.seed(970, policy=focus.SCHED_NORMAL, nice=0, ioprio=0)
guard_ops.seed(971, policy=focus.SCHED_NORMAL, nice=0, ioprio=0)
guard_ops.seed(972, policy=focus.SCHED_NORMAL, nice=0, ioprio=0)
guard_ops.affs[971] = {2}           # deliberate per-CPU pinned worker
guard_ops.affs[972] = {2, 4, 5}     # narrowed to {2} by guard -> {2} enters target_masks!
grp_mt_t3 = focus.AppGroup(
    key=("scope", (sc_mt,)), tier=3, dedicated_scopes=(sc_mt,), writable_scopes=(sc_mt,),
    member_pids={970}, window_addrs={"9700"},
)
t3_mt = guard_enf.reconcile({grp_mt_t3.key: grp_mt_t3}, {"9700": grp_mt_t3}, set(), 530.0, tier1_boost=819, on_ac=True, foreground_busy=True)
t3_mt = guard_enf.reconcile({grp_mt_t3.key: grp_mt_t3}, {"9700": grp_mt_t3}, set(), 532.0, tier1_boost=819, on_ac=True, foreground_busy=True)
with open(f"{cg_root}{sc_mt}/cpu.stat", "w") as f:
    f.write("usage_usec 1000000\n")
guard_enf.update_contention_guard(t3_mt, None, 532.0, True, False, qos_enabled=True)
with open(f"{cg_root}{sc_mt}/cpu.stat", "w") as f:
    f.write("usage_usec 5000000\n")
guard_enf.update_contention_guard(t3_mt, None, 533.0, True, False, qos_enabled=True)
with open(f"{cg_root}{sc_mt}/cpu.stat", "w") as f:
    f.write("usage_usec 9000000\n")
assert guard_enf.update_contention_guard(t3_mt, None, 534.0, True, False, qos_enabled=True) is True
assert guard_ops.affs[971] == {2} and guard_ops.affs[972] == {2}
assert guard_enf.promote_fast("0x9700", 819, low_power=False, qos_enabled=True) is True
assert guard_ops.affs[970] == set(topo.all_cpus)
assert guard_ops.affs[971] == {2}, f"pinned worker 971 unpinned in promote_fast: {guard_ops.affs[971]}"
assert guard_ops.affs[972] == {2, 4, 5}, f"thread 972 got {guard_ops.affs[972]}"
grp_mt_t1 = focus.AppGroup(
    key=("scope", (sc_mt,)), tier=1, dedicated_scopes=(sc_mt,), writable_scopes=(sc_mt,),
    member_pids={970}, window_addrs={"9700"}, focus_pid=970,
)
guard_enf.reconcile({grp_mt_t1.key: grp_mt_t1}, {"9700": grp_mt_t1}, set(), 535.0, tier1_boost=819, on_ac=True, foreground_busy=True)
assert guard_ops.affs[971] == {2}, f"pinned worker 971 unpinned in follow-up reconcile: {guard_ops.affs[971]}"
assert guard_ops.affs[972] == {2, 4, 5}

# 10f: Real guard exit (CONTENTION_EXIT_MISSES quiet ticks) -> refocus preserves deliberate {2,3} pin
# AND restores a late child of a {2,3,4,5} parent to exact {2,3,4,5} (not widened to all_cpus)!
sc_exit = f"{app_graphical}/app-guard-9750.scope"
mk_cg(sc_exit, pids=(975, 976), weight=100, io_weight=100, uclamp_max="max")
mk_proc(975, 1, "exit-parent", sc_exit, tids=[975])
mk_proc(976, 1, "exit-pinned", sc_exit, tids=[976])
guard_ops.seed(975, policy=focus.SCHED_NORMAL, nice=0, ioprio=0)
guard_ops.seed(976, policy=focus.SCHED_NORMAL, nice=0, ioprio=0)
guard_ops.affs[975] = {2, 3, 4, 5}
guard_ops.affs[976] = {2, 3}  # deliberate E-core subset pin
grp_exit_t3 = focus.AppGroup(
    key=("scope", (sc_exit,)), tier=3, dedicated_scopes=(sc_exit,), writable_scopes=(sc_exit,),
    member_pids={975, 976}, window_addrs={"9750"},
)
t3_ex = guard_enf.reconcile({grp_exit_t3.key: grp_exit_t3}, {"9750": grp_exit_t3}, set(), 540.0, tier1_boost=819, on_ac=True, foreground_busy=True)
t3_ex = guard_enf.reconcile({grp_exit_t3.key: grp_exit_t3}, {"9750": grp_exit_t3}, set(), 542.0, tier1_boost=819, on_ac=True, foreground_busy=True)
with open(f"{cg_root}{sc_exit}/cpu.stat", "w") as f:
    f.write("usage_usec 1000000\n")
guard_enf.update_contention_guard(t3_ex, None, 542.0, True, False, qos_enabled=True)
with open(f"{cg_root}{sc_exit}/cpu.stat", "w") as f:
    f.write("usage_usec 5000000\n")
guard_enf.update_contention_guard(t3_ex, None, 543.0, True, False, qos_enabled=True)
with open(f"{cg_root}{sc_exit}/cpu.stat", "w") as f:
    f.write("usage_usec 9000000\n")
assert guard_enf.update_contention_guard(t3_ex, None, 544.0, True, False, qos_enabled=True) is True
assert guard_ops.affs[975] == {2, 3} and guard_ops.affs[976] == {2, 3}
# Fork late child 977 from 975 while guarded (inherits {2,3}), BEFORE guard exits!
mk_proc(977, 975, "exit-late-child", sc_exit, tids=[977])
mk_cg(sc_exit, pids=(975, 976, 977), weight=20, io_weight=20, uclamp_max="max")
guard_ops.seed(977, policy=focus.SCHED_NORMAL, nice=10, ioprio=focus.ioprio_value(focus.IOPRIO_CLASS_BE, 7))
guard_ops.affs[977] = {2, 3}
# Drive CONTENTION_EXIT_MISSES quiet ticks so update_contention_guard() exits and clears AFF_TIER3_GUARD!
for q_t in (545.0, 546.0, 547.0):
    guard_enf.update_contention_guard(t3_ex, None, q_t, False, False, qos_enabled=True)
assert guard_enf.contention_active is False and not guard_aff.layers[focus.AFF_TIER3_GUARD]
assert guard_ops.affs[975] == {2, 3, 4, 5} and guard_ops.affs[976] == {2, 3}
# Now refocus via promote_fast + follow-up reconcile: 976 MUST keep {2,3}, and late child 977 MUST get {2,3,4,5}!
assert guard_enf.promote_fast("0x9750", 819, low_power=False, qos_enabled=True) is True
assert guard_ops.affs[976] == {2, 3}, f"deliberate {{2,3}} pin erased after guard exit: {guard_ops.affs[976]}"
assert guard_ops.affs[977] == {2, 3, 4, 5}, f"late child 977 after guard exit got {guard_ops.affs[977]}"
grp_exit_t1 = focus.AppGroup(
    key=("scope", (sc_exit,)), tier=1, dedicated_scopes=(sc_exit,), writable_scopes=(sc_exit,),
    member_pids={975, 976, 977}, window_addrs={"9750"}, focus_pid=975,
)
guard_enf.reconcile({grp_exit_t1.key: grp_exit_t1}, {"9750": grp_exit_t1}, set(), 548.0, tier1_boost=819, on_ac=True, foreground_busy=True)
assert guard_ops.affs[976] == {2, 3}, f"deliberate {{2,3}} pin erased in follow-up reconcile: {guard_ops.affs[976]}"
assert guard_ops.affs[977] == {2, 3, 4, 5}
guard_enf.restore_all()
PY
pass 'verifies Bug 1 (two-pass Tier-3->1/2 & scope union inheritance cleanup), Bug 2 (no SCHED_BATCH/IDLE + gpu-process ioprio skip), Bug 3 (non-game PipeWire audio exemption, Flatpak XWayland PID resolution, and app-graphical.slice cpu.weight parity), --no-qos promote_fast guard, and inherited E-core affinity restoration'

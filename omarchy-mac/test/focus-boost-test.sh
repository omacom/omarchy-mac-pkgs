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

t_sym = make_topo_fixture("sym", [
    (0, [0, 1, 2, 3], 1024),
    (4, [4, 5, 6, 7], 1024),
])
assert t_sym.asymmetric is False
assert t_sym.e_cpus == set()
assert t_sym.solo_cpu is None
assert t_sym.tier3_uclamp_max == 1024
assert t_sym.tier3_uclamp_max_pct == "max"
PY
pass 'verifies ctypes ABI layout, mocked LinuxSyscallOps, and M4 Max / Air / symmetric topology discovery'

python3 -B -I - "$ROOT/bin/omarchy-mac-focus-boost" "$work" <<'PY'
import errno
import importlib.machinery
import importlib.util
import json
import os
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

# Startup must NOT strip existing uclamp.min floors (e.g. omarchy-mac-powerprofiles-floor #143)
assert not hasattr(focus, "_reset_user_uclamp"), "_reset_user_uclamp must be removed to preserve #143 uclamp.min floor"
assert ops.attrs[101].sched_util_min == 1024
assert ops.attrs[302].sched_util_min == 1024
assert ops.attrs[200].sched_util_min == 500
# Reset 200 to 0 for the baseline 4-tier assertions below (dedicated floor tests follow).
ops.seed_tid(200, policy=focus.SCHED_NORMAL, nice=0, umin=0, umax=1024)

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
# TID 401 demotes to SCHED_BATCH/nice 10, rtkit-promoted TID 402 stays SCHED_RR!
# On AC, hidden terminal sc_build stays work-conserving (uclamp_max="max" / 1024) so background builds
# keep using idle P-cores, while hidden GUI app sc_idle_bg caps to 34.38% when foreground_busy=True.
t1 = 101.6
t3_now = enf.reconcile(groups, wcache, tier0, t1, tier1_boost=819, foreground_busy=True, on_ac=True)
assert any(g.key == g_build.key for g in t3_now)
assert open(f"{cg_root}{sc_build}/cpu.uclamp.max").read().strip() == "max", "hidden terminal on AC skips cpu.uclamp.max"
assert open(f"{cg_root}{sc_build}/cpu.weight").read().strip() == "20"
assert open(f"{cg_root}{sc_build}/io.weight").read().strip() == "20"
assert ops.attrs[401].sched_policy == focus.SCHED_BATCH and ops.attrs[401].sched_nice == 10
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
assert ops.attrs[402].sched_policy == focus.SCHED_BATCH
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
assert ops.attrs[300].sched_policy == focus.SCHED_BATCH and ops.attrs[300].sched_nice == 10 and ops.attrs[300].sched_util_max == 352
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
assert ops.attrs[710].sched_policy == focus.SCHED_BATCH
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

# Symmetric topology still demotes with SCHED_BATCH / nice +10 / weight 20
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
assert ops_sym.attrs[401].sched_policy == focus.SCHED_BATCH
assert ops_sym.attrs[401].sched_nice == 10
assert ops_sym.attrs[401].sched_util_max == 1024
assert open(f"{cg_root}{sc_build}/cpu.uclamp.max").read().strip() == "max"
assert open(f"{cg_root}{sc_build}/cpu.weight").read().strip() == "20"
enf_sym.restore_all()

# #143 uclamp.min floor preservation: balanced (488), performance (1024), live profile switches,
# departed focus cgroups, --no-qos promote_fast, and unclaimed scope restore.
ops_fl = FakeSyscallOps(topo.all_cpus)
ops_fl.seed_tid(100, policy=focus.SCHED_NORMAL, nice=0, umin=488, umax=1024)
ops_fl.seed_tid(200, policy=focus.SCHED_NORMAL, nice=0, umin=488, umax=1024)
ops_fl.seed_tid(300, policy=focus.SCHED_NORMAL, nice=0, umin=488, umax=1024)
ops_fl.seed_tid(400, policy=focus.SCHED_NORMAL, nice=0, umin=488, umax=1024)
ops_fl.seed_tid(401, policy=focus.SCHED_NORMAL, nice=0, umin=488, umax=1024)
ops_fl.seed_tid(500, policy=focus.SCHED_NORMAL, nice=0, umin=1024, umax=1024)
ops_fl.seed_tid(600, policy=focus.SCHED_NORMAL, nice=0, umin=488, umax=1024)
# Simulate a late-spawned worker in sc_browser (pid 200) later via tid 201
mk_proc(200, 1, "chromium", sc_browser, tids=[200, 201], starttime=100)
ops_fl.seed_tid(201, policy=focus.SCHED_NORMAL, nice=0, umin=488, umax=1024)
enf_fl = focus.QosEnforcer(uid, ops_fl, topo, focus.AffinityManager(ops_fl, topo), focus.MemoryLowController(uid))

# 1. Balanced floor (488): boost raises to max(488, 819)=819, boost end restores 488 (never 0)
enf_fl._apply_tid_tier1(200, 819, tgid=200)
assert ops_fl.attrs[200].sched_util_min == 819
enf_fl._apply_tid_tier1(200, 0, tgid=200)
assert ops_fl.attrs[200].sched_util_min == 488, f"expected 488 after boost end, got {ops_fl.attrs[200].sched_util_min}"

# 2. Performance floor (1024): boost 819 must NEVER lower it below 1024; boost end keeps 1024
enf_fl._apply_tid_tier1(500, 819, tgid=500)
assert ops_fl.attrs[500].sched_util_min == 1024, f"boost must not lower 1024 floor: {ops_fl.attrs[500].sched_util_min}"
enf_fl._apply_tid_tier1(500, 0, tgid=500)
assert ops_fl.attrs[500].sched_util_min == 1024

# 3. Live profile switch while boosted: balanced (488) -> boosted (819) -> performance (1024)
enf_fl._apply_tid_tier1(200, 819, tgid=200)
assert ops_fl.attrs[200].sched_util_min == 819
ops_fl.attrs[200].sched_util_min = 1024  # external omarchy-powerprofiles-floor write
enf_fl._apply_tid_tier1(200, 0, tgid=200)
assert ops_fl.attrs[200].sched_util_min == 1024, f"must adopt external 1024 floor, got {ops_fl.attrs[200].sched_util_min}"

# 4. Live profile switch while boosted: 1024 -> power-saver (0)
ops_fl.attrs[200].sched_util_min = 0  # external omarchy-powerprofiles-floor write
enf_fl._apply_tid_tier1(200, 0, tgid=200)
assert ops_fl.attrs[200].sched_util_min == 0 and ops_fl.user_defined[200][0] is False

# 5. Live profile switch for Tier-3 demoted thread via sync_external_uclamp_floors()
ops_fl.seed_tid(100, policy=focus.SCHED_NORMAL, nice=0, umin=488, umax=1024)
enf_fl.sync_external_uclamp_floors(reference_pids={100})
enf_fl._apply_tid_tier3(600, tgid=600, cap_ecores=True)
assert ops_fl.attrs[600].sched_util_min == 0
ops_fl.attrs[100].sched_util_min = 1024  # simulate power-profile switch balanced -> performance
enf_fl.sync_external_uclamp_floors(reference_pids={100})
enf_fl._apply_tid_tier2(600)
assert ops_fl.attrs[600].sched_util_min == 1024, f"Tier-3 exit must restore updated 1024 floor: {ops_fl.attrs[600].sched_util_min}"

# 6. Departed focus cgroup (reset_cgroups_uclamp): restores boosted TID 200 and child 201 to 488,
#    and leaves untracked thread at 488 untouched (never wiped to 0).
enf_fl.restore_all()
ops_fl.seed_tid(200, policy=focus.SCHED_NORMAL, nice=0, umin=488, umax=1024)
ops_fl.seed_tid(201, policy=focus.SCHED_NORMAL, nice=0, umin=819, umax=1024)  # inherited boost from 200
enf_fl._apply_tid_tier1(200, 819, tgid=200)
enf_fl.reset_cgroups_uclamp([sc_browser])
assert ops_fl.attrs[200].sched_util_min == 488, f"tracked tid 200 must return to 488: {ops_fl.attrs[200].sched_util_min}"
assert ops_fl.attrs[201].sched_util_min == 488, f"inherited child 201 must return to 488: {ops_fl.attrs[201].sched_util_min}"
# Untracked thread sitting at 488 when no boost happened stays 488
enf_fl.reset_cgroups_uclamp([sc_browser])
assert ops_fl.attrs[200].sched_util_min == 488 and ops_fl.attrs[201].sched_util_min == 488
mk_proc(200, 1, "chromium", sc_browser, tids=[200], starttime=100)

# 7. Full restore_all keeps 488/1024 floors intact on stop
enf_fl._apply_tid_tier1(200, 819, tgid=200)
enf_fl._apply_tid_tier1(500, 819, tgid=500)
enf_fl.restore_all()
assert ops_fl.attrs[200].sched_util_min == 488
assert ops_fl.attrs[500].sched_util_min == 1024

# 8. promote_fast with qos_enabled=False must not modify cgroup weights, and reconcile restores unclaimed scopes
mk_scope(sc_idle_bg, pids=[600], uclamp_max="max", cpu_weight="100", io_weight="100")
enf_fl.reconcile(groups, wcache, tier0, 400.0, tier1_boost=819, qos_enabled=True)
enf_fl.reconcile(groups, wcache, tier0, 402.0, tier1_boost=819, qos_enabled=True)
assert open(f"{cg_root}{sc_idle_bg}/cpu.weight").read().strip() == "20"
groups_headless = {k: v for k, v in groups.items() if 600 not in v.member_pids}
enf_fl.reconcile(groups_headless, wcache, tier0, 403.0, tier1_boost=819, qos_enabled=True)
assert open(f"{cg_root}{sc_idle_bg}/cpu.weight").read().strip() == "100", "unclaimed scope must restore on reconcile"
assert open(f"{cg_root}{sc_idle_bg}/cpu.uclamp.max").read().strip() == "max"
enf_fl.restore_all()
enf_fl.window_cache = dict(wcache)
mk_scope(sc_build, pids=[400, 401], uclamp_max="max", cpu_weight="100", io_weight="100")
assert enf_fl.promote_fast("0x3001", 819, low_power=False, qos_enabled=False) is True
assert open(f"{cg_root}{sc_build}/cpu.weight").read().strip() == "100", "promote_fast(qos_enabled=False) must not touch scope weight"
enf_fl.restore_all()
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
            lambda: rec_ops.attrs.get(220) is not None and rec_ops.attrs[220].sched_policy == focus.SCHED_BATCH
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
assert c_ops.attrs[950].sched_policy == focus.SCHED_BATCH and c_ops.attrs[950].sched_nice == 10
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

# 6b) Upgraded binary (/proc/<pid>/exe -> '<expected> (deleted)') via real kernel procfs magic symlink:
#     must pass verify_hyprland_exe() when owner/mode are valid, and still reject wrong owner / group-writable!
import shutil
import subprocess
del_hypr = f"{fake_usr_bin}/Hyprland-upgraded"
shutil.copy2("/bin/sleep", del_hypr)
os.chmod(del_hypr, 0o755)
del_proc = subprocess.Popen([del_hypr, "30"])
try:
    for _ in range(200):
        try:
            if os.readlink(f"/proc/{del_proc.pid}/exe") == del_hypr:
                break
        except OSError:
            pass
        time.sleep(0.01)
    os.unlink(del_hypr)
    assert os.readlink(f"/proc/{del_proc.pid}/exe") == f"{del_hypr} (deleted)"
    assert focus.verify_hyprland_exe(
        del_proc.pid, proc_root="/proc", expected_exe=del_hypr, expected_uid=uid
    ) is True, "deleted upgraded Hyprland binary must pass verify_hyprland_exe via stat(/proc/<pid>/exe)"
    if uid != 0:
        assert focus.verify_hyprland_exe(
            del_proc.pid, proc_root="/proc", expected_exe=del_hypr, expected_uid=0
        ) is False, "deleted binary with wrong owner must still be rejected"
finally:
    del_proc.terminate()
    del_proc.wait()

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

# Verify run() still follows the session (focus boost stays active on CFS) even when
# peer /proc/<pid>/exe fails RT verification (e.g. /usr/local/bin/Hyprland or custom build),
# both with rt_compositor=True and rt_compositor=False!
for custom_rt_flag in (True, False):
    custom_dir = f"{rt}/rt-sess-custom-{custom_rt_flag}"
    os.makedirs(custom_dir, exist_ok=True)
    c_req = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    c_req.bind(f"{custom_dir}/.socket.sock")
    c_req.listen()
    c_ev = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    c_ev.bind(f"{custom_dir}/.socket2.sock")
    c_ev.listen()

    def _c_ans(rs=c_req):
        while True:
            try:
                c, _ = rs.accept()
            except OSError:
                return
            with c:
                cmd = c.recv(64)
                c.sendall(b"{}" if cmd == b"j/activewindow" else b"[]")

    c_ops = RtFakeOps()
    c_ops.seed(self_pid, policy=focus.SCHED_NORMAL, nice=-10, prio=0, umin=488, umax=1024)
    c_seen = {"attached": False, "stayed_cfs": False}

    def _c_drv(es=c_ev, lops=c_ops, box=c_seen):
        conn, _ = es.accept()
        try:
            time.sleep(0.15)
            box["attached"] = True
            box["stayed_cfs"] = (lops.attrs[self_pid].sched_policy == focus.SCHED_NORMAL)
        finally:
            conn.close()
            os.kill(os.getpid(), signal.SIGTERM)

    make_hypr_proc(self_pid, "Hyprland", uid, starttime=7777, exe_target=spoof_bin, sibling_tids=[(sibling_tid, "Hyprland:gdrv0")])
    threading.Thread(target=_c_ans, daemon=True).start()
    threading.Thread(target=_c_drv, daemon=True).start()
    focus.stop_on_signals()
    try:
        assert focus.run(uid, custom_dir, ops=c_ops, topology=topo, rt_compositor=custom_rt_flag, qos_enabled=False)
    except SystemExit:
        pass
    c_req.close()
    c_ev.close()
    assert c_seen["attached"] and c_seen["stayed_cfs"], (
        f"run(rt_compositor={custom_rt_flag}) must keep following session on CFS when exe verification skips RT"
    )
    assert c_ops.attrs[self_pid].sched_util_min == 488, "startup must preserve #143 uclamp.min floor"

make_hypr_proc(self_pid, "Hyprland", uid, starttime=7777, exe_target=hypr_bin, sibling_tids=[(sibling_tid, "Hyprland:gdrv0")])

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
            box["ok"] = (lops.attrs[self_pid].sched_policy == focus.SCHED_RR) if flag else (lops.attrs[self_pid].sched_policy == focus.SCHED_NORMAL)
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
PY
pass 'verifies RT compositor fair_server/legacy/unthrottled checks, DRM render-node gate, /proc/<pid>/exe verify, schedstat runaway watchdog, zero RLIMIT_RTTIME, and unified crash recovery'

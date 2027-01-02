#!/bin/bash
set -euo pipefail
# shellcheck disable=SC1091
source "$(dirname "$0")/base-test.sh"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

"$ROOT/install" "$work/stage"
tool="$work/stage/usr/bin/omarchy-mac-elf-page-check"

[[ -x $tool ]] || fail 'omarchy-mac-elf-page-check is installed executable'

python3 - "$tool" "$work" <<'PY'
import importlib.machinery
import importlib.util
import io
import json
import os
from pathlib import Path
import struct
import subprocess
import sys

tool = Path(sys.argv[1])
work = Path(sys.argv[2])

ELF_MAGIC = b"\x7fELF"
ELFCLASS64 = 2
ELFDATA2LSB = 1
ET_EXEC = 2
ET_DYN = 3
ET_REL = 1
EM_AARCH64 = 183
EM_X86_64 = 62
PT_LOAD = 1
PT_NOTE = 4
PF_X = 1
PF_W = 2
PF_R = 4

EHDR_STRUCT = struct.Struct("<HHIQQQIHHHHHH")
PHDR_STRUCT = struct.Struct("<IIQQQQQQ")


def make_stub(directory, name, body):
    directory.mkdir(parents=True, exist_ok=True)
    path = directory / name
    path.write_text("#!/bin/bash\n" + body + "\n", encoding="utf-8")
    path.chmod(0o755)
    return path


# Default Apple Silicon stub directory prepended to PATH for normal tests.
apple_bin = work / "bin-apple"
make_stub(apple_bin, "omarchy-hw-apple-silicon", "exit 0")

non_apple_bin = work / "bin-non-apple"
make_stub(non_apple_bin, "omarchy-hw-apple-silicon", "exit 1")


def make_elf64(
    *,
    e_type=ET_DYN,
    e_machine=EM_AARCH64,
    segments=None,
    ei_class=ELFCLASS64,
    ei_data=ELFDATA2LSB,
    e_phoff=64,
    e_phentsize=56,
    e_phnum=None,
):
    if segments is None:
        segments = [(PT_LOAD, 0x4000, 0x4000, 0x4000)]
    e_ident = bytearray(16)
    e_ident[0:4] = ELF_MAGIC
    e_ident[4] = ei_class
    e_ident[5] = ei_data
    e_ident[6] = 1
    phnum_val = len(segments) if e_phnum is None else e_phnum
    ehdr = bytes(e_ident) + EHDR_STRUCT.pack(
        e_type,
        e_machine,
        1,
        0,
        e_phoff,
        0,
        0,
        64,
        e_phentsize,
        phnum_val,
        0,
        0,
        0,
    )
    phdrs = bytearray()
    for seg in segments:
        if len(seg) == 4:
            p_type, p_offset, p_vaddr, p_align = seg
            p_flags = PF_R | PF_X
            p_filesz = 0x100
            p_memsz = 0x100
        else:
            p_type, p_flags, p_offset, p_vaddr, p_filesz, p_memsz, p_align = seg
        entry = PHDR_STRUCT.pack(
            p_type,
            p_flags,
            p_offset,
            p_vaddr,
            p_vaddr,
            p_filesz,
            p_memsz,
            p_align,
        )
        if e_phentsize > 56:
            entry += b"\x00" * (e_phentsize - 56)
        phdrs.extend(entry)
    return ehdr + bytes(phdrs)


def run_tool(args, pagesize="16384", env_extra=None, stub_bin=apple_bin, cwd=None):
    env = os.environ.copy()
    if stub_bin is not None:
        env["PATH"] = f"{stub_bin}:{env.get('PATH', '')}"
    if pagesize is None:
        env.pop("OMARCHY_MAC_PAGESIZE", None)
    else:
        env["OMARCHY_MAC_PAGESIZE"] = str(pagesize)
    if env_extra:
        env.update(env_extra)
    return subprocess.run(
        [str(tool), *args],
        cwd=str(cwd) if cwd is not None else None,
        capture_output=True,
        text=True,
        env=env,
        timeout=10,
        check=False,
    )


def check(cond, msg=""):
    if not cond:
        raise AssertionError(msg)


fixtures = work / "fixtures"
fixtures.mkdir()

# Valid 16 KiB, 64 KiB, p_align=1 (aligned vaddr-offset), and single-segment 4 KiB p_align binaries.
good_16k = fixtures / "good-16k.elf"
good_16k.write_bytes(
    make_elf64(
        e_type=ET_EXEC,
        segments=[
            (PT_LOAD, 0x0, 0x400000, 0x4000),
            (PT_LOAD, 0x4000, 0x404000, 0x4000),
        ],
    )
)

good_64k = fixtures / "good-64k.so"
good_64k.write_bytes(
    make_elf64(
        e_type=ET_DYN,
        segments=[
            (PT_LOAD, 0x0, 0x0, 0x10000),
            (PT_LOAD, 0x1000, 0x11000, 0x10000),
        ],
    )
)

good_align_one = fixtures / "good-align-one.elf"
good_align_one.write_bytes(
    make_elf64(
        e_type=ET_DYN,
        segments=[(PT_LOAD, 0x0, 0x4000, 1)],
    )
)

# Linux fs/binfmt_elf.c loads a single-segment ET_EXEC/ET_DYN with p_align=0x1000 cleanly
# when (p_vaddr - p_offset) % page_size == 0.
good_single_4k_exec = fixtures / "good-single-4k-exec.elf"
good_single_4k_exec.write_bytes(
    make_elf64(
        e_type=ET_EXEC,
        segments=[(PT_LOAD, PF_R | PF_X, 0x0, 0x400000, 0x800, 0x800, 0x1000)],
    )
)

good_single_4k_dyn = fixtures / "good-single-4k-dyn.so"
good_single_4k_dyn.write_bytes(
    make_elf64(
        e_type=ET_DYN,
        segments=[(PT_LOAD, PF_R | PF_X, 0x0, 0x0, 0x800, 0x800, 0x1000)],
    )
)

# Zero-memsz PT_LOAD segment maps no virtual pages and must not trigger an overlap.
good_zero_memsz = fixtures / "good-zero-memsz.elf"
good_zero_memsz.write_bytes(
    make_elf64(
        e_type=ET_EXEC,
        segments=[
            (PT_LOAD, PF_R | PF_X, 0x0, 0x400000, 0x800, 0x800, 0x1000),
            (PT_LOAD, PF_R | PF_W, 0x1000, 0x401000, 0x0, 0x0, 0x1000),
        ],
    )
)

# Valid binary with a non-PT_LOAD segment having small alignment (must be ignored).
good_note = fixtures / "good-note.elf"
good_note.write_bytes(
    make_elf64(
        e_type=ET_DYN,
        segments=[
            (PT_LOAD, 0x0, 0x0, 0x4000),
            (PT_NOTE, 0x100, 0x100, 0x4),
        ],
    )
)

# Incompatible: 2-segment 4 KiB-packed RX+RW binary whose PT_LOAD segments overlap
# on virtual page 0x400000..0x404000 even though (p_vaddr - p_offset) % 0x4000 == 0.
bad_4k_overlap = fixtures / "bad-4k-overlap.elf"
bad_4k_overlap.write_bytes(
    make_elf64(
        e_type=ET_EXEC,
        segments=[
            (PT_LOAD, PF_R | PF_X, 0x0, 0x400000, 0x800, 0x800, 0x1000),
            (PT_LOAD, PF_R | PF_W, 0x1000, 0x401000, 0x200, 0x200, 0x1000),
        ],
    )
)

# Incompatible: p_align is 16 KiB, but (p_vaddr - p_offset) % 0x4000 != 0.
bad_vaddr_offset = fixtures / "bad-vaddr-offset.so"
bad_vaddr_offset.write_bytes(
    make_elf64(
        e_type=ET_DYN,
        segments=[(PT_LOAD, 0x2000, 0x401000, 0x4000)],
    )
)

# Incompatible: non-power-of-two p_align (0x5000).
bad_non_pow2 = fixtures / "bad-non-pow2.elf"
bad_non_pow2.write_bytes(
    make_elf64(
        e_type=ET_DYN,
        segments=[(PT_LOAD, 0x0, 0x0, 0x5000)],
    )
)

# Incompatible: p_align == 0x10000 with (p_vaddr - p_offset) misaligned mod 0x10000.
bad_64k_congruence = fixtures / "bad-64k-congruence.so"
bad_64k_congruence.write_bytes(
    make_elf64(
        e_type=ET_DYN,
        segments=[(PT_LOAD, 0x4000, 0x8000, 0x10000)],
    )
)

# Incompatible: p_align == 1 with (p_vaddr - p_offset) misaligned mod 16 KiB.
bad_align_one = fixtures / "bad-align-one.elf"
bad_align_one.write_bytes(
    make_elf64(
        e_type=ET_DYN,
        segments=[(PT_LOAD, 0x1000, 0x2000, 1)],
    )
)

# Malformed headers: e_phoff == 0, e_phnum == 0, bogus e_phentsize == 64.
malformed_phoff = fixtures / "malformed-phoff.elf"
malformed_phoff.write_bytes(make_elf64(e_phoff=0, segments=[]))

malformed_phnum = fixtures / "malformed-phnum.elf"
malformed_phnum.write_bytes(make_elf64(e_phnum=0, segments=[]))

malformed_phentsize = fixtures / "malformed-phentsize.elf"
malformed_phentsize.write_bytes(
    make_elf64(e_phentsize=64, segments=[(PT_LOAD, 0x0, 0x0, 0x1000)])
)

# Ignored files: x86_64 ELF with 4 KiB overlap, ET_REL object, script, truncated ELF.
ignored_x86 = fixtures / "ignored-x86_64.elf"
ignored_x86.write_bytes(
    make_elf64(
        e_type=ET_EXEC,
        e_machine=EM_X86_64,
        segments=[
            (PT_LOAD, PF_R | PF_X, 0x0, 0x400000, 0x800, 0x800, 0x1000),
            (PT_LOAD, PF_R | PF_W, 0x1000, 0x401000, 0x200, 0x200, 0x1000),
        ],
    )
)

ignored_rel = fixtures / "ignored-rel.o"
ignored_rel.write_bytes(
    make_elf64(
        e_type=ET_REL,
        e_machine=EM_AARCH64,
        segments=[(PT_LOAD, 0x0, 0x0, 0x5000)],
    )
)

ignored_script = fixtures / "helper.sh"
ignored_script.write_text("#!/bin/bash\necho hello\n", encoding="utf-8")

truncated_ehdr = fixtures / "truncated-ehdr.elf"
truncated_ehdr.write_bytes(b"\x7fELF\x02\x01\x01" + b"\x00" * 10)

truncated_phdr = fixtures / "truncated-phdr.elf"
full_bad = make_elf64(e_type=ET_DYN, segments=[(PT_LOAD, 0x0, 0x0, 0x5000)])
truncated_phdr.write_bytes(full_bad[:-8])

# 0. Platform gate: non-Apple Silicon exits 0 cleanly BEFORE detect_page_size() (even on 64K
# or invalid OMARCHY_MAC_PAGESIZE), and missing omarchy-hw-apple-silicon exits 2.
res = run_tool([str(bad_4k_overlap)], pagesize="65536", stub_bin=non_apple_bin)
check(res.returncode == 0, f"expected 0 off Apple Silicon, got {res.returncode}: {res.stderr}")
check("Not an Apple Silicon Mac" in res.stdout, res.stdout)

res = run_tool(["--json", str(bad_4k_overlap)], pagesize="65536", stub_bin=non_apple_bin)
check(res.returncode == 0, res.stderr)
data = json.loads(res.stdout)
check(data["status"] == "not_apple_silicon" and data["apple_silicon"] is False, data)

res = run_tool([str(bad_4k_overlap)], pagesize="not-a-number", stub_bin=non_apple_bin)
check(res.returncode == 0, f"platform check must precede detect_page_size(): {res.returncode} {res.stderr}")

empty_bin = work / "bin-empty"
empty_bin.mkdir()
res = run_tool(
    [str(good_16k)],
    pagesize="16384",
    stub_bin=None,
    env_extra={"PATH": str(empty_bin)},
)
check(res.returncode == 2, f"expected 2 when omarchy-hw-apple-silicon is missing, got {res.returncode}")
check("omarchy-hw-apple-silicon" in res.stderr, res.stderr)

# 1. Clean 4 KiB page-size exit (skips scanning even if bad binary is passed).
res = run_tool([str(bad_4k_overlap)], pagesize="4096")
check(res.returncode == 0, f"expected 0 on 4K pages, got {res.returncode}: {res.stderr}")
check("skipping 16 KiB ELF alignment check" in res.stdout, res.stdout)

res = run_tool(["--json", str(bad_4k_overlap)], pagesize="4096")
check(res.returncode == 0, res.stderr)
data = json.loads(res.stdout)
check(data["status"] == "skipped" and data["page_size"] == 4096 and data["apple_silicon"] is True, data)

# 2. Clean 16 KiB pass on aligned binaries (including single-segment p_align=0x1000 ET_EXEC/ET_DYN
# and zero-memsz segments), malformed/x86/scripts/truncated/FIFO/symlinks.
clean_dir = work / "clean-tree"
clean_dir.mkdir()
for src in (
    good_16k,
    good_64k,
    good_align_one,
    good_single_4k_exec,
    good_single_4k_dyn,
    good_zero_memsz,
    good_note,
    malformed_phoff,
    malformed_phnum,
    malformed_phentsize,
    ignored_x86,
    ignored_rel,
    ignored_script,
    truncated_ehdr,
    truncated_phdr,
):
    (clean_dir / src.name).write_bytes(src.read_bytes())

# Add a FIFO, a symlink loop, a dangling symlink, and an in-tree symlink to a bad file.
fifo_path = clean_dir / "named-pipe"
os.mkfifo(str(fifo_path))
os.symlink(str(clean_dir), str(clean_dir / "loop"))
os.symlink(str(work / "does-not-exist"), str(clean_dir / "broken"))
os.symlink(str(bad_4k_overlap), str(clean_dir / "link-to-bad"))

res = run_tool(["--json", str(clean_dir)], pagesize="16384")
check(res.returncode == 0, f"expected 0 on clean tree, got {res.returncode}: {res.stdout} {res.stderr}")
data = json.loads(res.stdout)
check(data["status"] == "ok", data)
check(data["elf_aarch64_files"] == 7, data)
check(data["incompatible_count"] == 0, data)

# Explicit FIFO operand must not block.
res = run_tool(["--json", str(fifo_path)], pagesize="16384")
check(res.returncode == 0, res.stderr)
data = json.loads(res.stdout)
check(data["status"] == "ok" and data["elf_aarch64_files"] == 0, data)

# 3. Detects 4 KiB page-overlap, misaligned vaddr-offset, non-pow2, 64 KiB congruence, p_align=1 misalignment,
# while passing single-segment 4 KiB p_align and aligned 16 KiB binaries.
bad_all = [
    str(bad_4k_overlap),
    str(bad_vaddr_offset),
    str(bad_non_pow2),
    str(bad_64k_congruence),
    str(bad_align_one),
    str(good_16k),
    str(good_single_4k_exec),
    str(good_single_4k_dyn),
]
res = run_tool(bad_all, pagesize="16384")
check(res.returncode == 1, f"expected 1 on bad binaries, got {res.returncode}")
for expected in (
    "bad-4k-overlap.elf",
    "overlaps PT_LOAD[0]",
    "bad-vaddr-offset.so",
    "bad-non-pow2.elf",
    "bad-64k-congruence.so",
    "bad-align-one.elf",
    "EINVAL",
    "jemalloc",
    "-Wl,-z,max-page-size=16384",
):
    check(expected in res.stdout, f"missing {expected!r} in:\n{res.stdout}")
for clean_name in ("good-16k.elf", "good-single-4k-exec.elf", "good-single-4k-dyn.so"):
    check(clean_name not in res.stdout, f"unexpected false positive for {clean_name} in:\n{res.stdout}")

res = run_tool(["--json", *bad_all], pagesize="16384")
check(res.returncode == 1, res.stderr)
data = json.loads(res.stdout)
check(data["status"] == "incompatible", data)
check(data["incompatible_count"] == 5, data)

# 4. 64 KiB page size rejects 2-segment 16 KiB binary (virtual page overlap) and accepts 64 KiB-aligned binary.
res = run_tool([str(good_16k), str(good_64k)], pagesize="65536")
check(res.returncode == 1, res.stdout)
check("65536-byte (64 KiB)" in res.stdout, res.stdout)
check("-Wl,-z,max-page-size=65536" in res.stdout, res.stdout)
check("good-16k.elf" in res.stdout and "good-64k.so" not in res.stdout, res.stdout)

# 5. Explicit symlink operand to a regular file and top-level symlinked directory target.
explicit_link = work / "explicit-bad-link"
os.symlink(str(bad_4k_overlap), str(explicit_link))
res = run_tool(["--json", str(explicit_link)], pagesize="16384")
check(res.returncode == 1, res.stdout)
data = json.loads(res.stdout)
check(data["incompatible_count"] == 1, data)

real_dir = work / "real-target-dir"
real_dir.mkdir()
(real_dir / "nested-bad.elf").write_bytes(bad_4k_overlap.read_bytes())
os.symlink(str(bad_vaddr_offset), str(real_dir / "in-tree-symlink"))
top_dir_link = work / "symlinked-top-dir"
os.symlink(str(real_dir), str(top_dir_link))
res = run_tool(["--json", str(top_dir_link)], pagesize="16384")
check(res.returncode == 1, res.stdout)
data = json.loads(res.stdout)
check(data["incompatible_count"] == 1, data)
check(Path(data["incompatible"][0]["path"]).name == "nested-bad.elf", data)

# 6. "--" separator supports hyphen-prefixed operand after another path.
dash_dir = work / "dash-operands"
dash_dir.mkdir()
dash_file = dash_dir / "-leading-dash.elf"
dash_file.write_bytes(bad_4k_overlap.read_bytes())
res = run_tool(
    ["--json", str(good_16k), "--", "-leading-dash.elf"],
    pagesize="16384",
    cwd=dash_dir,
)
check(res.returncode == 1, f"expected 1 for -- operand, got {res.returncode}: {res.stderr}")
data = json.loads(res.stdout)
check(data["elf_aarch64_files"] == 2 and data["incompatible_count"] == 1, data)

# 7. Default / --scan-user invocation scans ~/.local/bin, ~/.cargo/bin, and <root>/opt.
fake_home = work / "home"
fake_root = work / "root"
real_local_bin = work / "real-local-bin"
real_local_bin.mkdir()
(fake_home / ".local").mkdir(parents=True)
os.symlink(str(real_local_bin), str(fake_home / ".local" / "bin"))
(fake_home / ".cargo" / "bin").mkdir(parents=True)
(fake_root / "opt" / "vendor" / "bin").mkdir(parents=True)
(real_local_bin / "ok-tool").write_bytes(good_16k.read_bytes())
(fake_home / ".cargo" / "bin" / "bad-cargo").write_bytes(bad_4k_overlap.read_bytes())
(fake_root / "opt" / "vendor" / "bin" / "bad-opt").write_bytes(bad_vaddr_offset.read_bytes())

res = run_tool(
    ["--json", "--root", str(fake_root)],
    pagesize="16384",
    env_extra={"HOME": str(fake_home)},
)
check(res.returncode == 1, res.stdout)
data = json.loads(res.stdout)
check(data["elf_aarch64_files"] == 3, data)
check(data["incompatible_count"] == 2, data)
found_names = {Path(item["path"]).name for item in data["incompatible"]}
check(found_names == {"bad-cargo", "bad-opt"}, found_names)

# 8. Direct detect_page_size() coverage WITHOUT OMARCHY_MAC_PAGESIZE:
#    (a) getconf PAGESIZE -> 16384
getconf_16k_bin = work / "bin-getconf-16k"
make_stub(getconf_16k_bin, "omarchy-hw-apple-silicon", "exit 0")
make_stub(getconf_16k_bin, "getconf", '[[ ${1:-} == "PAGESIZE" ]] && echo 16384 || exit 1')
res = run_tool(["--json", str(bad_4k_overlap)], pagesize=None, stub_bin=getconf_16k_bin)
check(res.returncode == 1, f"expected 1 with getconf=16384, got {res.returncode}: {res.stderr}")
data = json.loads(res.stdout)
check(data["page_size"] == 16384 and data["incompatible_count"] == 1, data)

#    (b) getconf PAGESIZE -> 4096
getconf_4k_bin = work / "bin-getconf-4k"
make_stub(getconf_4k_bin, "omarchy-hw-apple-silicon", "exit 0")
make_stub(getconf_4k_bin, "getconf", '[[ ${1:-} == "PAGESIZE" ]] && echo 4096 || exit 1')
res = run_tool(["--json", str(bad_4k_overlap)], pagesize=None, stub_bin=getconf_4k_bin)
check(res.returncode == 0, f"expected 0 with getconf=4096, got {res.returncode}: {res.stderr}")
data = json.loads(res.stdout)
check(data["status"] == "skipped" and data["page_size"] == 4096, data)

#    (c) getconf fails -> os.sysconf("SC_PAGE_SIZE") fallback
#        Use good_single_4k_exec (single PT_LOAD at 0x0 -> 0x400000) so this
#        passes cleanly on 4 KiB, 16 KiB, 32 KiB, and 64 KiB hosts alike.
getconf_fail_bin = work / "bin-getconf-fail"
make_stub(getconf_fail_bin, "omarchy-hw-apple-silicon", "exit 0")
make_stub(getconf_fail_bin, "getconf", "exit 1")
host_ps = os.sysconf("SC_PAGE_SIZE")
res = run_tool(["--json", str(good_single_4k_exec)], pagesize=None, stub_bin=getconf_fail_bin)
check(res.returncode == 0, f"expected 0 via sysconf fallback, got {res.returncode}: {res.stderr}")
data = json.loads(res.stdout)
expected_status = "skipped" if host_ps < 16384 else "ok"
check(data["page_size"] == host_ps and data["status"] == expected_status, data)

#    (d) both getconf and os.sysconf fail -> main() exits 2
loader = importlib.machinery.SourceFileLoader("elf_page_check_mod", str(tool))
spec = importlib.util.spec_from_loader(loader.name, loader)
mod = importlib.util.module_from_spec(spec)
loader.exec_module(mod)

orig_path = os.environ.get("PATH")
orig_override = os.environ.pop("OMARCHY_MAC_PAGESIZE", None)
orig_sysconf = os.sysconf
err_buf = io.StringIO()
orig_stderr = sys.stderr
try:
    os.environ["PATH"] = f"{getconf_fail_bin}:{orig_path or ''}"

    def _boom(_name):
        raise OSError("sysconf unavailable")

    os.sysconf = _boom
    sys.stderr = err_buf
    rc = mod.main(["--json", str(good_16k)])
finally:
    os.sysconf = orig_sysconf
    sys.stderr = orig_stderr
    if orig_path is not None:
        os.environ["PATH"] = orig_path
    if orig_override is not None:
        os.environ["OMARCHY_MAC_PAGESIZE"] = orig_override
check(rc == 2, f"expected exit 2 when getconf and sysconf both fail, got {rc}")
check("Unable to determine active page size" in err_buf.getvalue(), err_buf.getvalue())

# 9. Invalid OMARCHY_MAC_PAGESIZE (non-numeric, non-pow2), missing/broken/unreadable explicit paths exit 2.
for bad_ps in ("not-a-number", "0", "12288"):
    res = run_tool([str(good_16k)], pagesize=bad_ps)
    check(res.returncode == 2, f"expected 2 for pagesize={bad_ps}, got {res.returncode}")

res = run_tool([str(work / "nonexistent-path")], pagesize="16384")
check(res.returncode == 2, res.returncode)

broken_explicit = work / "broken-explicit-link"
os.symlink(str(work / "missing-target"), str(broken_explicit))
res = run_tool([str(broken_explicit)], pagesize="16384")
check(res.returncode == 2, f"expected 2 for broken explicit symlink, got {res.returncode}")

if os.geteuid() != 0:
    unreadable = work / "unreadable.elf"
    unreadable.write_bytes(good_16k.read_bytes())
    unreadable.chmod(0)
    try:
        res = run_tool([str(unreadable)], pagesize="16384")
        check(res.returncode == 2, f"expected 2 for unreadable file, got {res.returncode}")
    finally:
        unreadable.chmod(0o644)
PY

pass 'omarchy-mac-elf-page-check enforces platform gate, validates ELF64 PT_LOAD congruence/overlaps, covers detect_page_size(), and skips cleanly below 16 KiB'

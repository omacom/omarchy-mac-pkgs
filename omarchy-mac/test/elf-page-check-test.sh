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

EHDR_STRUCT = struct.Struct("<HHIQQQIHHHHHH")
PHDR_STRUCT = struct.Struct("<IIQQQQQQ")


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
    for p_type, p_offset, p_vaddr, p_align in segments:
        entry = PHDR_STRUCT.pack(
            p_type,
            5,
            p_offset,
            p_vaddr,
            p_vaddr,
            0x100,
            0x100,
            p_align,
        )
        if e_phentsize > 56:
            entry += b"\x00" * (e_phentsize - 56)
        phdrs.extend(entry)
    return ehdr + bytes(phdrs)


def run_tool(args, pagesize="16384", env_extra=None):
    env = os.environ.copy()
    if pagesize is None:
        env.pop("OMARCHY_MAC_PAGESIZE", None)
    else:
        env["OMARCHY_MAC_PAGESIZE"] = str(pagesize)
    if env_extra:
        env.update(env_extra)
    return subprocess.run(
        [str(tool), *args],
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

# Valid 16 KiB, 64 KiB, and p_align=1 (aligned vaddr-offset) aarch64 binaries.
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

# Incompatible: 4 KiB p_align (0x1000).
bad_4k_align = fixtures / "bad-4k-align.elf"
bad_4k_align.write_bytes(
    make_elf64(
        e_type=ET_EXEC,
        segments=[(PT_LOAD, 0x0, 0x400000, 0x1000)],
    )
)

# Incompatible: p_align is 16 KiB, but (p_vaddr - p_offset) & 0x3fff != 0.
bad_vaddr_offset = fixtures / "bad-vaddr-offset.so"
bad_vaddr_offset.write_bytes(
    make_elf64(
        e_type=ET_DYN,
        segments=[(PT_LOAD, 0x1000, 0x2000, 0x4000)],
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

# Ignored files: x86_64 ELF with 4 KiB alignment, ET_REL object, script, truncated ELF.
ignored_x86 = fixtures / "ignored-x86_64.elf"
ignored_x86.write_bytes(
    make_elf64(
        e_type=ET_EXEC,
        e_machine=EM_X86_64,
        segments=[(PT_LOAD, 0x0, 0x400000, 0x1000)],
    )
)

ignored_rel = fixtures / "ignored-rel.o"
ignored_rel.write_bytes(
    make_elf64(
        e_type=ET_REL,
        e_machine=EM_AARCH64,
        segments=[(PT_LOAD, 0x0, 0x0, 0x1000)],
    )
)

ignored_script = fixtures / "helper.sh"
ignored_script.write_text("#!/bin/bash\necho hello\n", encoding="utf-8")

truncated_ehdr = fixtures / "truncated-ehdr.elf"
truncated_ehdr.write_bytes(b"\x7fELF\x02\x01\x01" + b"\x00" * 10)

truncated_phdr = fixtures / "truncated-phdr.elf"
full_bad = make_elf64(e_type=ET_DYN, segments=[(PT_LOAD, 0x0, 0x0, 0x1000)])
truncated_phdr.write_bytes(full_bad[:-8])

# 1. Clean 4 KiB page-size exit (skips scanning even if bad binary is passed).
res = run_tool([str(bad_4k_align)], pagesize="4096")
check(res.returncode == 0, f"expected 0 on 4K pages, got {res.returncode}: {res.stderr}")
check("skipping 16 KiB ELF alignment check" in res.stdout, res.stdout)

res = run_tool(["--json", str(bad_4k_align)], pagesize="4096")
check(res.returncode == 0, res.stderr)
data = json.loads(res.stdout)
check(data["status"] == "skipped" and data["page_size"] == 4096, data)

# 2. Clean 16 KiB pass on aligned binaries, malformed/x86/scripts/truncated/FIFO/symlinks.
clean_dir = work / "clean-tree"
clean_dir.mkdir()
for src in (
    good_16k,
    good_64k,
    good_align_one,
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
os.symlink(str(bad_4k_align), str(clean_dir / "link-to-bad"))

res = run_tool(["--json", str(clean_dir)], pagesize="16384")
check(res.returncode == 0, f"expected 0 on clean tree, got {res.returncode}: {res.stdout} {res.stderr}")
data = json.loads(res.stdout)
check(data["status"] == "ok", data)
check(data["elf_aarch64_files"] == 4, data)
check(data["incompatible_count"] == 0, data)

# Explicit FIFO operand must not block.
res = run_tool(["--json", str(fifo_path)], pagesize="16384")
check(res.returncode == 0, res.stderr)
data = json.loads(res.stdout)
check(data["status"] == "ok" and data["elf_aarch64_files"] == 0, data)

# 3. Detects 4 KiB p_align, misaligned vaddr-offset, non-pow2, 64 KiB congruence, p_align=1 misalignment.
bad_all = [
    str(bad_4k_align),
    str(bad_vaddr_offset),
    str(bad_non_pow2),
    str(bad_64k_congruence),
    str(bad_align_one),
    str(good_16k),
]
res = run_tool(bad_all, pagesize="16384")
check(res.returncode == 1, f"expected 1 on bad binaries, got {res.returncode}")
for expected in (
    "bad-4k-align.elf",
    "bad-vaddr-offset.so",
    "bad-non-pow2.elf",
    "bad-64k-congruence.so",
    "bad-align-one.elf",
    "EINVAL",
    "jemalloc",
    "-Wl,-z,max-page-size=16384",
):
    check(expected in res.stdout, f"missing {expected!r} in:\n{res.stdout}")
check("good-16k.elf" not in res.stdout, res.stdout)

res = run_tool(["--json", *bad_all], pagesize="16384")
check(res.returncode == 1, res.stderr)
data = json.loads(res.stdout)
check(data["status"] == "incompatible", data)
check(data["incompatible_count"] == 5, data)

# 4. 64 KiB page size rejects 16 KiB-aligned binary and accepts 64 KiB-aligned binary.
res = run_tool([str(good_16k), str(good_64k)], pagesize="65536")
check(res.returncode == 1, res.stdout)
check("65536-byte (64 KiB)" in res.stdout, res.stdout)
check("-Wl,-z,max-page-size=65536" in res.stdout, res.stdout)
check("good-16k.elf" in res.stdout and "good-64k.so" not in res.stdout, res.stdout)

# 5. Explicit symlink operand to a regular file and top-level symlinked directory target.
explicit_link = work / "explicit-bad-link"
os.symlink(str(bad_4k_align), str(explicit_link))
res = run_tool(["--json", str(explicit_link)], pagesize="16384")
check(res.returncode == 1, res.stdout)
data = json.loads(res.stdout)
check(data["incompatible_count"] == 1, data)

real_dir = work / "real-target-dir"
real_dir.mkdir()
(real_dir / "nested-bad.elf").write_bytes(bad_4k_align.read_bytes())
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
dash_file.write_bytes(bad_4k_align.read_bytes())
res = subprocess.run(
    [str(tool), "--json", str(good_16k), "--", "-leading-dash.elf"],
    cwd=str(dash_dir),
    capture_output=True,
    text=True,
    env={**os.environ, "OMARCHY_MAC_PAGESIZE": "16384"},
    timeout=10,
    check=False,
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
(fake_home / ".cargo" / "bin" / "bad-cargo").write_bytes(bad_4k_align.read_bytes())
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

# 8. Invalid OMARCHY_MAC_PAGESIZE (non-numeric, non-pow2), missing/broken/unreadable explicit paths exit 2.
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

pass 'omarchy-mac-elf-page-check validates ELF64 PT_LOAD power-of-two/congruence rules, handles symlinks/FIFOs/--, and skips cleanly below 16 KiB'

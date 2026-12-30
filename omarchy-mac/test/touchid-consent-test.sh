#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# Nothing loads the Secure Enclave driver until the owner agrees. Before that,
# the boot-time status says whether Touch ID can be set up; the fingerprint
# setup's enable-fingerprint asks, then touchid-enable turns it on.
"$ROOT/install" "$work/root"
units=$work/root/usr/lib/systemd/system
for name in status load; do
  [[ -f $units/omarchy-mac-touchid-$name.service && -L $units/multi-user.target.wants/omarchy-mac-touchid-$name.service &&
    $(readlink "$units/multi-user.target.wants/omarchy-mac-touchid-$name.service") == "../omarchy-mac-touchid-$name.service" ]] ||
    fail "the $name unit is staged and pulled in at boot without enabling"
done
grep -Fxq 'ExecStart=/usr/lib/omarchy-mac/touchid-status' "$units/omarchy-mac-touchid-status.service" &&
  grep -Fxq 'Before=display-manager.service fprintd.service' "$units/omarchy-mac-touchid-status.service" ||
  fail 'the status is recorded before the greeter or fprintd look for a reader'
load=$units/omarchy-mac-touchid-load.service
grep -Fxq 'ConditionPathExists=/etc/omarchy-mac/touchid-on' "$load" && grep -Fxq 'ExecStart=/usr/bin/flock -w 20 /run/omarchy-mac/touchid.lock /usr/lib/omarchy-mac/touchid-load --boot' "$load" &&
  grep -Fxq 'ExecStartPre=/usr/bin/udevadm wait --timeout=20 /dev/disk/by-partlabel/iBootSystemContainer' "$load" ||
  fail "the driver loads at boot only on the owner's record, after the iBoot System Container's link it opens"
! grep -Eq '^(Wants|Requires|BindsTo|After)=.*\.device' "$load" ||
  fail "the load waits for the link only once its condition holds: a device dependency holds up every boot"
for name in enable-fingerprint disable-fingerprint; do
  [[ -x $work/root/usr/lib/omarchy/mac/$name ]] || fail "the $name entrypoint is staged for omarchy-lifecycle-dispatch"
done
[[ ! -e $work/root/etc/omarchy-mac/touchid-on ]] && ! grep -rqs 'apple-sep' "$work/root/etc" "$work/root/usr/lib/modules-load.d" ||
  fail 'the package itself never turns Touch ID on'
pass 'the status and load units and the enable and disable entrypoints are staged, and nothing turns Touch ID on'

fixture=$work/fixture
tree=$fixture/tree
mkdir -p "$fixture/bin" "$fixture/extractors"
printf '#!/bin/sh\nexit "${TEST_CHROOT:-1}"\n' >"$fixture/bin/systemd-detect-virt"
printf '#!/bin/sh\nexit 0\n' >"$fixture/bin/omarchy-hw-apple-silicon"
# The stub keeps the driver options it was loaded with, as modprobe reads them.
# With no-node or no-keybag, the driver loads but that never appears.
cat >"$fixture/bin/modprobe" <<'SH'
#!/bin/bash
fixture=${OMARCHY_MAC_TOUCHID_TREE%/*}
case $1 in
  --showconfig)
    if [[ -f $OMARCHY_MAC_TOUCHID_OPTIONS ]]; then cat "$OMARCHY_MAC_TOUCHID_OPTIONS"; fi
    cat "$fixture/admin-options"
    exit $? ;;
  -a)
    echo "modprobe $*" >>"$fixture/calls"
    [[ ! -f $fixture/replace-image ]] || echo old >"$fixture/apple-sep.ko.zst"
    exit 0 ;;
esac
echo "modprobe $*" >>"$fixture/calls"
cp "$OMARCHY_MAC_TOUCHID_OPTIONS" "$fixture/etc-options-at-load" 2>/dev/null || rm -f "$fixture/etc-options-at-load"
options=$OMARCHY_MAC_TOUCHID_OPTIONS
if [[ $1 == "-C" && -f $2/modprobe.conf ]]; then options=$2/modprobe.conf; fi
if [[ -s $options ]]; then
  cp "$options" "$fixture/options-at-load"
else
  rm -f "$fixture/options-at-load"
fi
if [[ -e $fixture/owner-edit-at-load ]]; then
  echo 'options apple_sep xart_writes=0' >"$OMARCHY_MAC_TOUCHID_OPTIONS"
fi
[[ ! -e $fixture/modprobe-fails ]] || exit 1
mkdir -p "$fixture/module"
[[ -e $fixture/no-node ]] || touch "$fixture/sep-bio"
[[ -e $fixture/no-keybag ]] || touch "$fixture/keybag"
SH
cat >"$fixture/bin/systemctl" <<'SH'
#!/bin/bash
fixture=${OMARCHY_MAC_TOUCHID_TREE%/*}
echo "systemctl $*" >>"$fixture/calls"
if [[ $1 == "show" ]]; then
  [[ ! -e $fixture/fprintd-query-fails ]] || exit 1
  cat "$fixture/fprintd-state" 2>/dev/null || echo inactive
fi
if [[ $1 == "start" ]]; then
  if [[ -f $fixture/real-activation ]]; then
    "$OMARCHY_MAC_TOUCHID_HELPERS/touchid-kernel-ready" activate &&
      "$OMARCHY_MAC_TOUCHID_HELPERS/touchid-activate"
  else
    cat "$fixture/activation" >"$fixture/run/touchid"
  fi
fi
SH
printf '#!/bin/sh\n[ -e "%s" ] || echo /usr/lib/omarchy/mac/enable-fingerprint\n' "$fixture/no-hook" >"$fixture/bin/omarchy-lifecycle-dispatch"
printf '#!/bin/sh\necho sleep >>"%s"\n' "$fixture/calls" >"$fixture/bin/sleep"
# The module in the fixture carries its own metadata. A replacement between
# the capability check and insertion changes only the installed copy.
cat >"$fixture/bin/modinfo" <<'SH'
#!/bin/bash
fixture=${OMARCHY_MAC_TOUCHID_TREE%/*}
image=${!#}
[[ $image != "apple_sep" ]] || image="$fixture/apple-sep.ko.zst"
case $1 in
  -n) [[ -f $image ]] && printf '%s\n' "$image" ;;
  -p) sed -n 's/^param=//p' "$image" ;;
  -F)
    if [[ $2 == "parm" && -r ${SEP_PARMS_FILE:-} ]]; then
      cat "$SEP_PARMS_FILE"
    elif [[ $2 == "parm" ]]; then
      sed -n 's/^param=//p' "$image"
    else
      sed -n "s/^$2=//p" "$image"
    fi ;;
  *) exit 1 ;;
esac
SH
cat >"$fixture/bin/insmod" <<'SH'
#!/bin/bash
fixture=${OMARCHY_MAC_TOUCHID_TREE%/*}
image=$1
shift
echo "insmod $*" >>"$fixture/calls"
[[ ! -d $fixture/module && ! -e $fixture/raced-load ]] || exit 1
cmp -s "$image" "$fixture/expected-image" || exit 1
mkdir -p "$fixture/module/notes" "$fixture/driver/test.sep/diag"
[[ -e $fixture/no-build-id ]] || echo guarded-build >"$fixture/module/notes/.note.gnu.build-id"
echo enabled >"$fixture/driver/test.sep/diag/xart"
echo 1 >"$fixture/driver/test.sep/diag/xart_guard"
echo 1 >"$fixture/driver/test.sep/diag/xart_guard_pins"
for attribute in touchid:ready sensor_attach:attached restore:empty matching:unverified; do
  echo "${attribute#*:}" >"$fixture/driver/test.sep/diag/${attribute%:*}"
done
touch "$fixture/sep-bio"
[[ -e $fixture/keybag ]] || touch "$fixture/keybag"
SH
printf '#!/bin/sh\necho calibration >>"%s"\nprintf calibration >"$2"\n' "$fixture/calls" >"$fixture/extractors/extract-mesa-calibration"
chmod +x "$fixture/bin/"* "$fixture/extractors/"*

# A Neo's factory records as asahi-installer leaves them on the ESP, an iBoot
# System Container holding them (and one that doesn't), and the key they make,
# built here independently of touchid-root-key.
mkdir -p "$work/factory"
cat >"$work/factory.py" <<'PY'
import hashlib, io, os, sys, tarfile
def der(tag, value):
    n = len(value)
    head = bytes([n]) if n < 0x80 else (lambda size: bytes([0x80 | len(size)]) + size)(n.to_bytes((n.bit_length() + 7) // 8, "big"))
    return bytes([tag]) + head + value
out = sys.argv[1]
im4p = der(0x30, der(0x16, b"IM4P") + der(0x16, b"MSRk") + der(0x16, b"1") + der(0x04, b"k" * 1500))
msrk = der(0x30, der(0x16, b"IMG4") + im4p + der(0xA0, der(0x30, der(0x16, b"IM4M") + der(0x02, b"\x01") + b"\x31\x00")))
seal = der(0x30, der(0x16, b"IM4M") + der(0x02, b"\x00") + der(0x04, b"s" * 900))
other_seal = der(0x30, der(0x16, b"IM4M") + der(0x02, b"\x00") + der(0x04, b"o" * 900))
trust = b"T" * 3191
named = "trustobject-" + hashlib.sha256(trust).hexdigest().upper()
def archive(name, records, extra=()):
    """records go in com.apple.factorydata; extra are (path, data, None) for
    a file or (path, None, (TarInfo type, link target)) anywhere."""
    with tarfile.open(os.path.join(out, name), "w:gz") as tar:
        entries = [("firmware/other.bin", b"abcd", None)] + [("com.apple.factorydata/" + n, d, None) for n, d in records]
        for member, data, target in entries + list(extra):
            info = tarfile.TarInfo(member)
            if data is None:
                info.type, info.linkname = target
                tar.addfile(info)
            else:
                info.size = len(data)
                tar.addfile(info, io.BytesIO(data))
records = [("MSRk-00003356-AA", msrk), ("seal-00008140-001E", seal), (named, trust), ("trustobject-current", trust)]
archive("all_firmware.tar.gz", records)
archive("two-seals.tar.gz", records + [("seal-00008140-002F", other_seal)])
archive("other-chip.tar.gz", [("MSRk-00003356-AA", msrk), ("seal-00008122-001E", seal), (named, trust), ("trustobject-current", trust)])
# The trust bundle: a trustobject-current whose named bundle holds other bytes,
# and, without trustobject-current, one bundle whose bytes don't match its name.
archive("current-differs.tar.gz", records[:2] + [(named, b"U" * 3191), ("trustobject-current", trust)])
archive("misnamed-trust.tar.gz", records[:2] + [("trustobject-" + hashlib.sha256(b"U").hexdigest().upper(), trust)])
# An MSRk record whose payload isn't an MSRk.
other_im4p = der(0x30, der(0x16, b"IM4P") + der(0x16, b"FSC2") + der(0x16, b"1") + der(0x04, b"k" * 1500))
other_msrk = der(0x30, der(0x16, b"IMG4") + other_im4p + der(0xA0, der(0x30, der(0x16, b"IM4M") + der(0x02, b"\x01") + b"\x31\x00")))
archive("wrong-payload.tar.gz", [("MSRk-00003356-AA", other_msrk)] + records[1:])
archive("duplicate.tar.gz", records + [("seal-00008140-001E", seal)])
archive("linked-seal.tar.gz", [records[0], records[2], records[3]],
        [("com.apple.factorydata/seal-00008140-001E", None, (tarfile.SYMTYPE, "/etc/passwd"))])
archive("oversized.tar.gz", records + [("trustobject-" + "0" * 64, b"\0" * ((16 << 20) + 1))])
# The archive's bounds: 16384 entries in all, and 32 MiB of records kept.
filler_entries = lambda n: [("firmware/filler-%d" % i, b"", None) for i in range(n)]
archive("at-entry-limit.tar.gz", records, filler_entries((1 << 14) - 1 - len(records)))
archive("many-entries.tar.gz", records, filler_entries((1 << 14) - len(records)))
archive("retained.tar.gz", records + [("trustobject-" + c * 64, b"\0" * (12 << 20)) for c in "ABC"])
# A seal outside com.apple.factorydata is no record, and a later macOS's
# subdirectory or link in the cache is skipped.
archive("decoy.tar.gz", records, [("firmware/com.apple.factorydata.old/seal-00008140-DECOY", other_seal, None),
                                  ("seal-00008140-DECOY", other_seal, None),
                                  ("elsewhere/com.apple.factorydata/seal-00008140-DECOY", other_seal, None)])
archive("unrelated.tar.gz", records, [("com.apple.factorydata/subdir", None, (tarfile.DIRTYPE, "")),
                                      ("com.apple.factorydata/subdir/seal-00008140-NESTED", other_seal, None),
                                      ("com.apple.factorydata/latest", None, (tarfile.SYMTYPE, "MSRk-00003356-AA")),
                                      ("com.apple.factorydata/Info.plist", b"<plist/>", None)])
filler = lambda n: bytes((i * 7) & 0xFF for i in range(n))
with open(os.path.join(out, "isc.img"), "wb") as fd:
    fd.write(filler(1 << 20) + msrk + filler(9 << 20) + seal + filler(4096) + trust + filler(1 << 20))
with open(os.path.join(out, "other-isc.img"), "wb") as fd:
    fd.write(filler(1 << 20) + msrk + trust + filler(1 << 20))
with open(os.path.join(out, "wrong-payload-isc.img"), "wb") as fd:
    fd.write(filler(1 << 20) + other_msrk + seal + trust + filler(1 << 20))
with open(os.path.join(out, "no-trust-isc.img"), "wb") as fd:
    fd.write(filler(1 << 20) + msrk + seal + filler(1 << 20))
with open(os.path.join(out, "no-msrk-isc.img"), "wb") as fd:
    fd.write(filler(1 << 20) + seal + trust + filler(1 << 20))
# The seal straddles the scan's first 8 MiB read.
with open(os.path.join(out, "boundary-isc.img"), "wb") as fd:
    fd.write(filler((8 << 20) - 400) + seal + filler(4096) + msrk + trust + filler(1 << 20))
image = der(0x30, der(0x16, b"IMG4") + im4p + der(0xA0, seal))
with open(os.path.join(out, "key.bin"), "wb") as fd:
    fd.write(der(0x30, der(0x16, b"comb") + der(0x30, der(0x16, b"fdrd") + der(0x04, image))
                       + der(0x30, der(0x16, b"secb") + der(0x04, trust))))
# A 16-inch M4 Pro's: the same MSRk, an FSC2 calibration, and a seal naming
# its SoC; the key and the calibration they make.
fsc2_im4p = der(0x30, der(0x16, b"IM4P") + der(0x16, b"FSC2") + der(0x16, b"1") + der(0x04, b"c" * 2500))
fsc2 = der(0x30, der(0x16, b"IMG4") + fsc2_im4p + der(0xA0, der(0x30, der(0x16, b"IM4M") + der(0x02, b"\x01") + b"\x31\x00")))
j616s_seal = der(0x30, der(0x16, b"IM4M") + der(0x02, b"\x00") + der(0x04, b"m" * 900))
archive("j616s.tar.gz", [("MSRk-00003356-AA", msrk), ("FSC2-00003356-AA", fsc2), ("seal-00006040-001E", j616s_seal),
                         (named, trust), ("trustobject-current", trust)])
archive("j616s-other-chip.tar.gz", [("MSRk-00003356-AA", msrk), ("FSC2-00003356-AA", fsc2), ("seal-00008140-001E", j616s_seal),
                                    (named, trust), ("trustobject-current", trust)])
with open(os.path.join(out, "j616s-isc.img"), "wb") as fd:
    fd.write(filler(1 << 20) + msrk + filler(4096) + fsc2 + j616s_seal + trust + filler(1 << 20))
# One holding all but the MSRk record: the calibration rebuilds, the key can't.
with open(os.path.join(out, "j616s-no-key-isc.img"), "wb") as fd:
    fd.write(filler(1 << 20) + fsc2 + j616s_seal + trust + filler(1 << 20))
for name, payload in (("j616s-key.bin", im4p), ("j616s-cal.bin", fsc2_im4p)):
    image = der(0x30, der(0x16, b"IMG4") + payload + der(0xA0, j616s_seal))
    with open(os.path.join(out, name), "wb") as fd:
        fd.write(der(0x30, der(0x16, b"comb") + der(0x30, der(0x16, b"fdrd") + der(0x04, image))
                           + der(0x30, der(0x16, b"secb") + der(0x04, trust))))
# A 16-inch M4 Max's: the same records, sealed for its own SoC (T6041). Its
# M4 Pro sibling's seal must not pass for it.
j616c_seal = der(0x30, der(0x16, b"IM4M") + der(0x02, b"\x00") + der(0x04, b"x" * 900))
archive("j616c.tar.gz", [("MSRk-00003356-AA", msrk), ("FSC2-00003356-AA", fsc2), ("seal-00006041-001E", j616c_seal),
                         (named, trust), ("trustobject-current", trust)])
archive("j616c-other-chip.tar.gz", [("MSRk-00003356-AA", msrk), ("FSC2-00003356-AA", fsc2), ("seal-00006040-001E", j616c_seal),
                                    (named, trust), ("trustobject-current", trust)])
with open(os.path.join(out, "j616c-isc.img"), "wb") as fd:
    fd.write(filler(1 << 20) + msrk + filler(4096) + fsc2 + j616c_seal + trust + filler(1 << 20))
for name, payload in (("j616c-key.bin", im4p), ("j616c-cal.bin", fsc2_im4p)):
    image = der(0x30, der(0x16, b"IMG4") + payload + der(0xA0, j616c_seal))
    with open(os.path.join(out, name), "wb") as fd:
        fd.write(der(0x30, der(0x16, b"comb") + der(0x30, der(0x16, b"fdrd") + der(0x04, image))
                           + der(0x30, der(0x16, b"secb") + der(0x04, trust))))
# A 13-inch M4 MacBook Air's: the same records, sealed for its own SoC (T8132).
j713_seal = der(0x30, der(0x16, b"IM4M") + der(0x02, b"\x00") + der(0x04, b"a" * 900))
archive("j713.tar.gz", [("MSRk-00003356-AA", msrk), ("FSC2-00003356-AA", fsc2), ("seal-00008132-001E", j713_seal),
                        (named, trust), ("trustobject-current", trust)])
archive("j713-other-chip.tar.gz", [("MSRk-00003356-AA", msrk), ("FSC2-00003356-AA", fsc2), ("seal-00008140-001E", j713_seal),
                                   (named, trust), ("trustobject-current", trust)])
with open(os.path.join(out, "j713-isc.img"), "wb") as fd:
    fd.write(filler(1 << 20) + msrk + filler(4096) + fsc2 + j713_seal + trust + filler(1 << 20))
for name, payload in (("j713-key.bin", im4p), ("j713-cal.bin", fsc2_im4p)):
    image = der(0x30, der(0x16, b"IMG4") + payload + der(0xA0, j713_seal))
    with open(os.path.join(out, name), "wb") as fd:
        fd.write(der(0x30, der(0x16, b"comb") + der(0x30, der(0x16, b"fdrd") + der(0x04, image))
                           + der(0x30, der(0x16, b"secb") + der(0x04, trust))))
PY
python3 -I "$work/factory.py" "$work/factory"
# Any copy of the sensor key under the fixture other than the one named.
key_copies() {
  find "$fixture" -name 'msrk-j700.bin*' ! -path "${1:-/nonexistent}"
}

# A device tree: the machine's compatible list, a sensor node, and the identity.
machine() {
  rm -rf "$tree" "$fixture/firmware" "$fixture/run" "${fixture:?}/etc" "$fixture/sep-bio" "$fixture/keybag" "$fixture/calls" "$fixture/no-hook" "$fixture/no-node" "$fixture/no-keybag" "$fixture/options-at-load" "$fixture/module" \
    "$fixture/esp" "$fixture/modinfo-params" "$fixture/guard-list" "$fixture/list-at-load" "$fixture/mv-fails" "$fixture"/aurora-sep-touchid-retry-*
  rm -rf "$fixture/driver" "$fixture/raced-load" "$fixture/no-build-id" "$fixture/replace-image" "$fixture/eligibility" "$fixture/real-activation"
  rm -f "$fixture/etc-options-at-load" "$fixture/owner-edit-at-load"
  : >"$fixture/admin-options"
  printf '%s\n' xart_guard_pins_abi=1 xart_guard_pins_j314c=1 t6000_registration=1 depends=macsmc,ecdh_generic \
    param=xart_guard: param=xart_guard_pins: param=xart_writes: param=provision_keybag: >"$fixture/apple-sep.ko.zst"
  cp "$fixture/apple-sep.ko.zst" "$fixture/expected-image"
  mkdir -p "$tree/soc/spi@39b108000/fingerprint@0" "$tree/chosen" "$fixture/firmware" "$fixture/run"
  printf '%s\0' "$@" >"$tree/compatible"
  printf 'apple,mesa-fingerprint\0' >"$tree/soc/spi@39b108000/fingerprint@0/compatible"
  printf 'okay\0' >"$tree/soc/spi@39b108000/fingerprint@0/status"
  printf 'uuid' >"$tree/chosen/apfs-preboot-uuid"
  touch "$fixture/calls"
}
neo() {
  machine apple,j700 apple,t8140 apple,arm-platform
  printf 'apple/mesacal-j700.bin\0' >"$tree/soc/spi@39b108000/fingerprint@0/firmware-name"
  mkdir -p "$fixture/firmware/vendor/apple" "$fixture/esp/asahi"
  printf sealed >"$fixture/firmware/vendor/apple/mesacal-j700.bin"
  cp "$work/factory/all_firmware.tar.gz" "$fixture/esp/asahi/"
}
run() {
  local executable=$ROOT/lib/$1
  [[ $1 != /* ]] || executable=$1
  PATH="$fixture/bin:$PATH" OMARCHY_MAC_TOUCHID_TREE=$tree OMARCHY_MAC_TOUCHID_FIRMWARE=$fixture/firmware \
    OMARCHY_MAC_TOUCHID_EXTRACTORS=$fixture/extractors OMARCHY_MAC_TOUCHID_AGREED=$fixture/etc/touchid-on \
    OMARCHY_MAC_TOUCHID_OPTIONS=$fixture/etc/modprobe.conf OMARCHY_MAC_TOUCHID_MODULE=$fixture/module OMARCHY_MAC_TOUCHID_DRIVER=$fixture/driver \
    OMARCHY_MAC_TOUCHID_MODULES_DIR=${OMARCHY_MAC_TOUCHID_MODULES_DIR:-$fixture/modules} OMARCHY_MAC_TOUCHID_PACMAN_DB=$fixture/pacman-local \
    OMARCHY_MAC_TOUCHID_MODPROBE_DIRS=${OMARCHY_MAC_TOUCHID_MODPROBE_DIRS:-$fixture/empty-modprobe.d} \
    OMARCHY_MAC_TOUCHID_STATUS=$fixture/run/touchid OMARCHY_MAC_TOUCHID_HELPERS=$ROOT/lib \
    OMARCHY_MAC_TOUCHID_NODE=$fixture/sep-bio OMARCHY_MAC_TOUCHID_KEYBAG=$fixture/keybag \
    OMARCHY_MAC_TOUCHID_GUARD_LIST=$fixture/guard-list \
    OMARCHY_MAC_TOUCHID_ESP=$fixture/esp OMARCHY_MAC_TOUCHID_CONTAINER=${container:-$work/factory/isc.img} \
    OMARCHY_MAC_TOUCHID_PYTHON=${python:-python3} OMARCHY_MAC_PAMD=$fixture/pam.d \
    OMARCHY_MAC_TOUCHID_PAM_LOCK=$fixture/run/touchid-pam.lock OMARCHY_MAC_TOUCHID_PAM_MODULE=$fixture/pam_aurora_touchid.so \
    "$executable" "${@:2}"
}
eligibility() {
  run touchid-eligibility
}

machine apple,j414c apple,t6021 apple,arm-platform
[[ $(eligibility) == "available" ]] || fail 'an M2 Max with a sensor, an identity and an extractor is available' "$(eligibility)"
python=no-such-python
[[ $(eligibility) == "unsupported:no-calibration" ]] || fail 'without Python the extractor cannot run, so nothing is offered'
unset python
rm -rf "$tree/soc"
[[ $(eligibility) == "none" ]] || fail 'a Mac with no sensor node has no Touch ID'
machine apple,j414c apple,t6021 apple,arm-platform
printf 'disabled\0' >"$tree/soc/spi@39b108000/fingerprint@0/status"
[[ $(eligibility) == "none" ]] || fail 'a disabled sensor node is no Touch ID'
machine apple,j314s apple,t6000 apple,arm-platform
[[ $(eligibility) == "unsupported:m1-family" ]] || fail 'M1-family Macs wait for their xART guard path'
passive_options=$'blacklist apple_sep\noptions apple_sep xart_writes=0 provision_keybag=0'
for board in "apple,j313 apple,t8103" "apple,j314c apple,t6001" "apple,j316c apple,t6001"; do
  read -r model chip <<<"$board"
  machine "$model" "$chip" apple,arm-platform
  mkdir -p "$fixture/etc"
  touch "$fixture/etc/touchid-on"
  [[ $(eligibility) == "available" ]] && run touchid-options --sync &&
    [[ $(tail -n +2 "$fixture/etc/modprobe.conf") == "$passive_options" ]] ||
    fail "$model requires guarded setup and keeps automatic loads read-only"
  rm "$fixture/etc/touchid-on" "$fixture/etc/modprobe.conf"
  for capability in param=xart_guard: param=xart_guard_pins: param=xart_writes: param=provision_keybag: xart_guard_pins_abi=1; do
    grep -Fxv "$capability" "$fixture/expected-image" >"$fixture/apple-sep.ko.zst"
    [[ $(eligibility) == "unsupported:kernel" ]] || fail "$model requires $capability"
  done
  grep -Fxv xart_guard_pins_j314c=1 "$fixture/expected-image" >"$fixture/apple-sep.ko.zst"
  if [[ $model == "apple,j314c" ]]; then
    [[ $(eligibility) == "unsupported:kernel" ]] || fail 'J314c needs its board rule before offering setup'
  else
    [[ $(eligibility) == "available" ]] || fail "$model still accepts the original board table"
  fi
  grep -Fxv t6000_registration=1 "$fixture/expected-image" >"$fixture/apple-sep.ko.zst"
  if [[ $chip == "apple,t6001" ]]; then
    [[ $(eligibility) == "unsupported:kernel" ]] || fail "$model requires both sensor registration recoveries"
  else
    [[ $(eligibility) == "available" ]] || fail 'J313 has no T6000 registration dependency'
  fi
  cp "$fixture/expected-image" "$fixture/apple-sep.ko.zst"
  diag=$fixture/driver/test.sep/diag
  mkdir -p "$fixture/module/notes" "$diag"
  [[ $(eligibility) == "available" ]] && ! run touchid-kernel-ready activate || fail 'binding may finish after the invitation'
  echo disabled >"$diag/xart"
  [[ $(eligibility) == "available" ]] && ! run touchid-kernel-ready activate || fail 'a read-only load can record consent only'
  echo enabled >"$diag/xart"
  echo running >"$fixture/module/notes/.note.gnu.build-id"
  cp "$fixture/module/notes/.note.gnu.build-id" "$fixture/run/touchid-guarded-build-id"
  echo 1 >"$diag/xart_guard_pins"
  echo 0 >"$diag/xart_guard"
  [[ $(eligibility) == "unsupported:restart" ]] || fail "$model rejects writable, unguarded preloads"
  echo 1 >"$diag/xart_guard"
  echo 0 >"$diag/xart_guard_pins"
  [[ $(eligibility) == "unsupported:restart" ]] || fail "$model rejects writable preloads without pins"
  echo 1 >"$diag/xart_guard_pins"
  echo previous >"$fixture/run/touchid-guarded-build-id"
  [[ $(eligibility) == "unsupported:restart" ]] && ! run touchid-kernel-ready activate || fail 'another running module cannot inherit authorization'
  cp "$fixture/module/notes/.note.gnu.build-id" "$fixture/run/touchid-guarded-build-id"
  [[ $(eligibility) == "available" ]] && run touchid-kernel-ready activate || fail 'activation verifies the running module and its effective policy'
  mkdir -p "$fixture/etc"
  for attribute in touchid:ready sensor_attach:attached restore:empty matching:legacy; do
    echo "${attribute#*:}" >"$diag/${attribute%:*}"
  done
  ! run touchid-kernel-ready reader || fail 'writable enumeration awaits consent even with valid live evidence'
  touch "$fixture/etc/touchid-on"
  run touchid-kernel-ready reader || fail 'a ready historical reader with consent can enroll'
  echo restored >"$diag/restore"
  run touchid-kernel-ready reader || fail 'a restored historical reader with consent can verify'
  for attribute in restore:unproven matching:blocked touchid:failed sensor_attach:not-ready; do
    saved=$(cat "$diag/${attribute%:*}")
    echo "${attribute#*:}" >"$diag/${attribute%:*}"
    ! run touchid-kernel-ready reader || fail "a current $attribute stops fprintd even after an earlier ready"
    echo "$saved" >"$diag/${attribute%:*}"
  done
done
machine apple,j293 apple,t8103 apple,arm-platform
[[ $(eligibility) == "unsupported:m1-family" ]] || fail 'other M1 machines remain out of scope'
machine apple,j414c apple,t6021 apple,arm-platform
: >"$fixture/modinfo-params"
run touchid-kernel-ready || fail "the boot-time load never checks the pins on a Mac other than the M1 Air"
machine apple,j504 apple,t8122 apple,arm-platform
[[ $(eligibility) == "unsupported:board" ]] || fail 'a T8122 board whose wiring the driver has not read is unsupported'
machine apple,j613 apple,t8122 apple,arm-platform
[[ $(eligibility) == "available" ]] || fail 'the M3 Air J613 is available'
run touchid-eligibility kernel-ready || fail 'kernel-ready passes on non-J604 Apple Silicon boards without a J604 DTB'
# Compiles a real DTB when dtc is present (CI installs it); otherwise writes the bare string list.
write_j604_dtb() {
  local out=$1; shift
  mkdir -p "$(dirname "$out")"
  if command -v dtc >/dev/null 2>&1; then
    local compat_dts="" item
    for item in "$@"; do
      compat_dts+="${compat_dts:+, }\"$item\""
    done
    dtc -q -I dts -O dtb -o "$out" - <<DTS
/dts-v1/;
/ {
  model = "Apple MacBook Pro (14-inch, M4, 2024)";
  compatible = "apple,j604", "apple,t8132", "apple,arm-platform";
  soc {
    spi@39b108000 {
      fingerprint@0 {
        firmware-name = "apple/mesacal-j604.bin";
        compatible = $compat_dts;
        status = "okay";
      };
    };
  };
};
DTS
  else
    printf '%s\0' "$@" >"$out"
  fi
}
krel=$(uname -r)
j604_dtb="$fixture/modules/$krel/dtbs/t8132-j604.dtb"
write_j604_dtb "$j604_dtb" apple,mesa-r3-fingerprint apple,mesa-fingerprint
machine apple,j999 apple,t8132 apple,arm-platform
printf 'apple,mesa-r3-fingerprint\0apple,mesa-fingerprint\0' >"$tree/soc/spi@39b108000/fingerprint@0/compatible"
[[ $(eligibility) == "unsupported:board" ]] || fail 'an unlisted T8132 board is unsupported even with an R3 sensor compatible'
machine apple,j604 apple,t8122 apple,arm-platform
printf 'apple,mesa-r3-fingerprint\0apple,mesa-fingerprint\0' >"$tree/soc/spi@39b108000/fingerprint@0/compatible"
[[ $(eligibility) == "unsupported:board" ]] || fail 'J604 is admitted only on T8132'
kernel_ready_rc() {
  local rc=0
  run touchid-eligibility kernel-ready || rc=$?
  echo "$rc"
}
machine apple,j604 apple,t8132 apple,arm-platform
printf 'apple/mesacal-j604.bin\0apple/msrk-j604.bin\0' >"$tree/soc/spi@39b108000/fingerprint@0/firmware-name"
[[ $(eligibility) == "unsupported:board" ]] || fail 'J604 on an older booted DT without apple,mesa-r3-fingerprint is not offered'
[[ $(kernel_ready_rc) == "1" ]] || fail 'kernel-ready exits 1 on J604 with an R3 running DTB and an older booted node'
printf 'apple,mesa-r3-fingerprint\0apple,mesa-fingerprint\0' >"$tree/soc/spi@39b108000/fingerprint@0/compatible"
printf 'apple/mesacal-j604.bin\0' >"$tree/soc/spi@39b108000/fingerprint@0/firmware-name"
printf 'disabled\0' >"$tree/soc/spi@39b108000/fingerprint@0/status"
[[ $(kernel_ready_rc) == "1" ]] || fail 'kernel-ready exits 1 on J604 when the booted sensor node is disabled'
machine apple,j604 apple,t8132 apple,arm-platform
printf 'apple,mesa-r3-fingerprint\0apple,mesa-fingerprint\0' >"$tree/soc/spi@39b108000/fingerprint@0/compatible"
printf 'apple/mesacal-j604.bin\0' >"$tree/soc/spi@39b108000/fingerprint@0/firmware-name"
rm -f "$j604_dtb"
[[ $(eligibility) == "unsupported:board" ]] || fail 'J604 fails closed when the running kernel t8132-j604.dtb is missing'
[[ $(kernel_ready_rc) == "1" ]] || fail 'kernel-ready exits 1 on J604 when t8132-j604.dtb is missing'
write_j604_dtb "$j604_dtb" apple,mesa-fingerprint
[[ $(eligibility) == "unsupported:board" ]] || fail 'J604 fails closed when the running kernel t8132-j604.dtb lacks apple,mesa-r3-fingerprint'
[[ $(kernel_ready_rc) == "1" ]] || fail 'kernel-ready exits 1 on J604 when t8132-j604.dtb lacks apple,mesa-r3-fingerprint'
write_j604_dtb "$j604_dtb" apple,mesa-r3-fingerprint apple,mesa-fingerprint
[[ $(eligibility) == "available" ]] || fail 'the 14-inch M4 MacBook Pro J604 with apple,mesa-r3-fingerprint in booted DT and running kernel DTB is available without a root key'
run touchid-eligibility kernel-ready || fail 'kernel-ready passes J604 units when t8132-j604.dtb carries apple,mesa-r3-fingerprint'
mkdir -p "$fixture/etc"
touch "$fixture/etc/touchid-on"
run touchid-load --boot && grep -Fxq 'modprobe apple-sep' "$fixture/calls" &&
  run touchid-kernel-ready activate && run touchid-options --ensure ||
  fail 'J604 with R3 DT and running DTB loads, activates, and ensures options cleanly'
# Large DTB (>256 KiB trailing data) must not trigger SIGPIPE under pipefail in touchid-options.
dd if=/dev/zero bs=1024 count=320 status=none >>"$j604_dtb"
run touchid-eligibility kernel-ready && run touchid-options --ensure && run touchid-options --write ||
  fail 'large valid J604 DTB passes touchid-options under pipefail without SIGPIPE'
: >"$fixture/calls"
write_j604_dtb "$j604_dtb" apple,mesa-fingerprint
dd if=/dev/zero bs=1024 count=320 status=none >>"$j604_dtb"
run touchid-load --boot && [[ ! -s $fixture/calls ]] && ! run touchid-kernel-ready activate &&
  ! run touchid-options --ensure && ! run touchid-options --write ||
  fail 'J604 without R3 in running DTB skips boot load, refuses activation, and declines option writes'
rm -rf "$fixture/etc/touchid-on" "$fixture/etc/modprobe.conf" "$fixture/module" "$fixture/sep-bio" "$fixture/keybag"
write_j604_dtb "$j604_dtb" apple,mesa-r3-fingerprint apple,mesa-fingerprint
grep -Fxq 'ExecCondition=/usr/lib/omarchy-mac/touchid-eligibility kernel-ready' "$load" ||
  fail 'omarchy-mac-touchid-load.service must gate on touchid-eligibility kernel-ready'
grep -Fxq 'ExecCondition=/usr/lib/omarchy-mac/touchid-eligibility kernel-ready' "$units/omarchy-mac-touchid-activate.service" ||
  fail 'omarchy-mac-touchid-activate.service must gate on touchid-eligibility kernel-ready'
python=no-such-python
[[ $(eligibility) == "unsupported:no-calibration" ]] || fail 'J604 without Python or installed calibration cannot extract mesacal-j604.bin'
mkdir -p "$fixture/firmware/vendor/apple"
printf cal >"$fixture/firmware/vendor/apple/mesacal-j604.bin"
[[ $(eligibility) == "available" ]] || fail 'J604 with installed mesacal-j604.bin needs no root key or Python'
unset python
rm "$tree/chosen/apfs-preboot-uuid"
[[ $(eligibility) == "unsupported:no-os-identity" ]] || fail 'without the forwarded identity there is no lane for Linux'
rm -rf "$fixture/modules"
neo
rm "$fixture/firmware/vendor/apple/mesacal-j700.bin"
[[ $(eligibility) == "unsupported:no-calibration" ]] ||
  fail "the Neo's calibration must be the sealed one its installer wrote, never a fresh carve"
neo
[[ $(eligibility) == "available" ]] || fail "a Neo with its installer's calibration and its factory records on the ESP is available"
python=no-such-python
[[ $(eligibility) == "unsupported:no-root-key" ]] || fail "a Neo without Python can't rebuild its sensor key"
unset python
rm "$fixture/esp/asahi/all_firmware.tar.gz"
[[ $(eligibility) == "unsupported:no-root-key" ]] || fail "a Neo without its factory records on the ESP can't rebuild its sensor key"
mkdir -p "$fixture/firmware/updates/apple"
cp "$work/factory/key.bin" "$fixture/firmware/updates/apple/msrk-j700.bin"
[[ $(eligibility) == "available" ]] || fail "a Neo whose sensor key is installed needs nothing else"
pass 'only a Mac whose setup can finish is available'

# At boot the status says so for the detector, and never loads the driver.
machine apple,j414c apple,t6021 apple,arm-platform
run touchid-status
[[ $(<"$fixture/run/touchid") == "available" && $(stat -c %a "$fixture/run/touchid") == 644 ]] ||
  fail 'an available Mac records available, readable by the session user'
[[ ! -s $fixture/calls ]] || fail 'recording the status loads and carves nothing' "$(<"$fixture/calls")"
touch "$fixture/keybag"
run touchid-status
[[ $(<"$fixture/run/touchid") == "available" && ! -s $fixture/calls && ! -e $fixture/etc/touchid-on ]] ||
  fail 'a keybag from an earlier load is not agreement: the owner is asked like anyone else'
touch "$fixture/no-hook"
run touchid-status
[[ $(<"$fixture/run/touchid") == "unsupported:runtime" ]] ||
  fail "an Omarchy that can't ask first is offered nothing, so the one invitation is not spent"
machine apple,j314s apple,t6000 apple,arm-platform
run touchid-status
[[ $(<"$fixture/run/touchid") == "unsupported:m1-family" ]] || fail 'an unsupported Mac records why'
machine apple,j414c apple,t6021 apple,arm-platform
rm -rf "$tree/soc"
run touchid-status
[[ ! -e $fixture/run/touchid ]] || fail 'a Mac with no sensor records nothing'
machine apple,j414c apple,t6021 apple,arm-platform
mkdir -p "$fixture/etc"
touch "$fixture/etc/touchid-on"
run touchid-status
[[ ! -e $fixture/run/touchid && ! -s $fixture/calls ]] || fail 'once Touch ID is on, the activation records the status'
# Nothing reads a Neo's sensor key before its owner agrees, at boot or after.
for agreed in no yes; do
  neo
  mkdir -p "$fixture/etc"
  [[ $agreed == no ]] || touch "$fixture/etc/touchid-on"
  run touchid-status
  [[ $agreed == yes || $(<"$fixture/run/touchid") == "available" ]] || fail 'a Neo with its factory records on the ESP is available'
  [[ -z $(key_copies) && ! -s $fixture/calls ]] && cmp -s "$fixture/esp/asahi/all_firmware.tar.gz" "$work/factory/all_firmware.tar.gz" ||
    fail "the boot status rebuilds, keeps and loads nothing, and leaves the ESP alone (agreed: $agreed)" "$(key_copies)"
done
pass 'the boot status records available or why not, and never turns Touch ID on'

# Turning it on: carve what is missing, record the agreement, load now, and
# succeed only once the activation says Touch ID can enrol and match.
machine apple,j414c apple,t6021 apple,arm-platform
echo ready >"$fixture/activation"
mkdir -p "$fixture/pam.d"
touch "$fixture/pam_aurora_touchid.so"
printf 'auth include system-auth\naccount include system-auth\n' >"$fixture/pam.d/sudo"
out=$(run touchid-enable 2>&1) || fail 'an available Mac whose activation reads ready turns on' "$out"
grep -Fxq -- '-auth      optional                    pam_aurora_touchid.so' "$fixture/pam.d/sudo" ||
  fail "a password in sudo re-arms Touch ID once it is on" "$(<"$fixture/pam.d/sudo")"
[[ $(<"$fixture/firmware/updates/apple/mesa_calibration.bin") == "calibration" ]] ||
  fail 'the calibration is carved into the updates firmware directory under the default name'
[[ -f $fixture/etc/touchid-on && $(stat -c %a "$fixture/etc/touchid-on") == 644 ]] || fail "the owner's agreement is recorded"
grep -Fxq 'options apple_sep xart_writes=1 provision_keybag=1' "$fixture/options-at-load" &&
  [[ $(stat -c %a "$fixture/etc/modprobe.conf") == 644 ]] ||
  fail "the driver is loaded with the options that let it write, which a read-only default needs"
[[ $(<"$fixture/calls") == $'calibration\nmodprobe apple-sep\nsystemctl start omarchy-mac-touchid-activate.service\nsystemctl try-restart fprintd.service' ]] ||
  fail 'it carves, loads the driver, waits for the activation, then restarts a running fprintd' "$(<"$fixture/calls")"
[[ $out == *"Touch ID is on."* ]] || fail 'it says so' "$out"
! grep -q xart_guard "$fixture/etc/modprobe.conf" || fail 'a Mac other than the M1 Air gets no xART guard option'
# Build the two fixed records from the driver's little-endian formats. Its
# refused keybag proves that no bag was created. An intent never proves that.
recovery_records() {
  python3 - "$fixture" "${1:-cold setup spent}" <<'PYTHON'
import binascii, pathlib, struct, sys, zlib
root = pathlib.Path(sys.argv[1])
crc = binascii.crc_hqx(struct.pack("<4I", 2, 2, 0, 0) + bytes(16), 0xffff)
(root / "keybag").write_bytes(b"APPLE-SEP-KBAG01" + struct.pack("<4I", 2, 2, 0, crc) + bytes(20))
entry = b"AXGO" + bytes(4) + sys.argv[2].encode("ascii")
(root / "guard-list").write_bytes(entry + struct.pack("<II", zlib.crc32(entry), 0))
PYTHON
}
for board in "apple,j313 apple,t8103" "apple,j314c apple,t6001" "apple,j316c apple,t6001"; do
  read -r model chip <<<"$board"
  machine "$model" "$chip"
  printf 'apple/mesacal-m1.bin\0' >"$tree/soc/spi@39b108000/fingerprint@0/firmware-name"
  echo ready >"$fixture/activation"
  echo 'options apple_sep xart_guard=1 os-uuid-hi="0x1234" os_uuid_lo=+0o777' >"$fixture/admin-options"
  if [[ $model == "apple,j313" ]]; then recovery_records 'first setup used'; else recovery_records; fi
  cp "$fixture/guard-list" "$work/spent"
  cp "$fixture/keybag" "$work/refused"
  touch "$fixture/replace-image"
  out=$(run touchid-enable 2>&1) || fail "$model turns on after a confirmed refusal" "$out"
  aside=("$fixture"/aurora-sep-touchid-retry-*)
  cmp -s "${aside[0]}/guard-list" "$work/spent" && cmp -s "$fixture/keybag" "$work/refused" &&
    [[ ! -e $fixture/guard-list && $(<"$fixture/firmware/updates/apple/mesacal-m1.bin") == "calibration" ]] ||
    fail 'only the unused guard list was archived before loading the driver'
  grep -Fxq 'modprobe -a -- macsmc ecdh_generic' "$fixture/calls" &&
    grep '^insmod xart_writes=1 provision_keybag=1 xart_guard=1 xart_guard_pins=1 ' "$fixture/calls" | grep -qw os_uuid_hi=0x1234 &&
    grep '^insmod ' "$fixture/calls" | grep -Fqw os_uuid_lo=+0o777 &&
    ! grep -Eq '(xart_writes|provision_keybag)=1' "$fixture/etc/modprobe.conf" &&
    [[ $(<"$fixture/apple-sep.ko.zst") == "old" ]] ||
    fail 'insertion uses the checked module bytes and one value for each parameter, including the existing identity' "$(<"$fixture/calls")"

  for result in intent corrupt refused-with-pins unknown-record missing-with-list; do
    machine "$model" "$chip"
    recovery_records
    case $result in
      intent) printf '\0' | dd of="$fixture/keybag" bs=1 seek=20 conv=notrunc status=none ;;
      corrupt) printf 'damaged' >>"$fixture/keybag" ;;
      refused-with-pins) printf 'earlier pin' >>"$fixture/guard-list" ;;
      unknown-record) dd if=/dev/zero of="$fixture/guard-list" bs=32 count=1 status=none ;;
      missing-with-list) rm "$fixture/keybag" ;;
    esac
    cp "$fixture/guard-list" "$work/original-list"
    [[ $(eligibility) == "unsupported:recovery" ]] && ! run touchid-enable >/dev/null 2>&1 &&
      ! compgen -G "$fixture/aurora-sep-touchid-retry-*" >/dev/null && cmp -s "$fixture/guard-list" "$work/original-list" ||
      fail "$model preserves indeterminate state ($result)"
  done
  for state in 1 3; do
    machine "$model" "$chip"
    recovery_records
    printf "\\$(printf %o "$state")" | dd of="$fixture/keybag" bs=1 seek=20 conv=notrunc status=none
    run touchid-retry-aside --recover && [[ -e $fixture/guard-list ]] || fail "committed state $state keeps its guard list"
  done
done
machine apple,j313 apple,t8103
recovery_records
mkdir -p "$fixture/etc"
touch "$fixture/etc/touchid-on"
rm "$tree/chosen/apfs-preboot-uuid"
! run touchid-load --boot 2>/dev/null && [[ -s $fixture/guard-list ]] && ! grep -q insmod "$fixture/calls" ||
  fail 'a missing boot identity prevents both recovery and writable insertion'
machine apple,j316c apple,t6001
recovery_records
mkdir -p "$fixture/module"
out=$(run touchid-enable 2>&1) && fail 'a binding module must wait for restart'
[[ $out == *'Restart this Mac'* && -s $fixture/guard-list && -e $fixture/etc/touchid-on ]] &&
  ! grep -Eq 'insmod|systemctl start' "$fixture/calls" || fail 'a preload defers activation and recovery without losing consent' "$out"
machine apple,j316c apple,t6001
mkdir -p "$fixture/etc"
touch "$fixture/etc/touchid-on"
sed -i '/^xart_guard_pins_abi=/d' "$fixture/apple-sep.ko.zst"
echo 'alias=of:N*T*Capple,sep' >>"$fixture/apple-sep.ko.zst"
cp "$fixture/apple-sep.ko.zst" "$fixture/expected-image"
recovery_records
out=$(run touchid-load --boot 2>&1) && [[ $out == *'Loading the Secure Enclave driver read-only'* ]] &&
  grep -Fxq 'insmod xart_writes=0 provision_keybag=0' "$fixture/calls" &&
  [[ -s $fixture/guard-list && ! -e $fixture/run/touchid-guarded-build-id ]] && ! run touchid-kernel-ready activate ||
  fail 'an autoloading kernel without guarded setup can still boot SEP for the M1 microphones read-only'
for control in xart_writes provision_keybag; do
  machine apple,j316c apple,t6001
  mkdir -p "$fixture/etc"
  touch "$fixture/etc/touchid-on"
  sed -i "/^param=$control:/d" "$fixture/apple-sep.ko.zst"
  echo 'alias=of:N*T*Capple,sep' >>"$fixture/apple-sep.ko.zst"
  cp "$fixture/apple-sep.ko.zst" "$fixture/expected-image"
  run touchid-load --boot 2>/dev/null && ! run touchid-load && ! grep -q insmod "$fixture/calls" ||
    fail "boot skips an unsafe passive load and setup still refuses a missing $control switch"
done
machine apple,j316c apple,t6001
touch "$fixture/no-build-id"
! out=$(run touchid-enable 2>&1) && [[ $out == *'driver loaded, but its build ID could not be recorded'* &&
  -d $fixture/module && -e $fixture/etc/touchid-on && ! -e $fixture/run/touchid-guarded-build-id ]] &&
  ! run touchid-kernel-ready activate && ! run touchid-kernel-ready reader &&
  ! grep -q 'systemctl start' "$fixture/calls" || fail 'an unidentified writable load keeps consent and blocks activation' "$out"
machine apple,j313 apple,t8103
echo 'options apple_sep xart_writes=0' >"$fixture/admin-options"
! out=$(run touchid-enable 2>&1) && [[ $out == *'cannot override'* ]] && ! grep -q insmod "$fixture/calls" ||
  fail 'an explicit read-only setting cannot be overridden' "$out"
for variant in guarded readonly; do
  for policy in 'install apple_* /bin/false' 'softdep apple_?ep pre: dependency'; do
    machine apple,j316c apple,t6001
    mkdir -p "$fixture/etc"
    touch "$fixture/etc/touchid-on"
    if [[ $variant == "readonly" ]]; then
      sed -i '/^xart_guard_pins_abi=/d' "$fixture/apple-sep.ko.zst"
      echo 'alias=of:N*T*Capple,sep' >>"$fixture/apple-sep.ko.zst"
      cp "$fixture/apple-sep.ko.zst" "$fixture/expected-image"
    fi
    echo "$policy" >"$fixture/admin-options"
    ! out=$(run touchid-load --boot 2>&1) && [[ $out == *'cannot bypass'* ]] && ! grep -q insmod "$fixture/calls" ||
      fail "$variant insertion respects kmod policy $policy" "$out"
  done
done
# A first-enable failure must never erase a denial, or the next attempt would
# select another OS identity and silently become writable.
machine apple,j316c apple,t6001
mkdir -p "$fixture/etc"
printf '%s\n' 'options apple_sep os_uuid_hi=0x1234 xart_writes=0' >"$fixture/etc/modprobe.conf"
for attempt in 1 2; do
  ! out=$(run touchid-enable 2>&1) && [[ $out == *'cannot override'* && ! -e $fixture/etc/touchid-on ]] &&
    grep -Fxq 'options apple_sep os_uuid_hi=0x1234 xart_writes=0' "$fixture/etc/modprobe.conf" &&
    [[ $(grep -o 'xart_writes=0' "$fixture/etc/modprobe.conf" | wc -l) == "1" ]] &&
    ! grep -q '^blacklist apple_sep$' "$fixture/etc/modprobe.conf" && ! grep -q insmod "$fixture/calls" ||
    fail "a failed setup keeps explicit denial and OS identity on attempt $attempt" "$out"
done
machine apple,j316c apple,t6001
mkdir -p "$fixture/etc"
legacy_header="# The owner turned on Touch ID; omarchy-mac's disable-fingerprint removes this."
printf '%s\n' "$legacy_header" 'options apple_sep xart_writes=1 provision_keybag=1 xart_guard=1 xart_guard_pins=1' >"$fixture/etc/modprobe.conf"
echo 'options apple_sep os_uuid_hi=0x1234 os_uuid_lo=0xabcd' >>"$fixture/etc/modprobe.conf"
touch "$fixture/etc/touchid-on"
# A build chroot may bind the host's device tree into the target.
printf '%s\0' apple,j314s apple,t6000 >"$tree/compatible"
cp "$fixture/etc/modprobe.conf" "$fixture/legacy-options"
run touchid-options --migrate && cmp -s "$fixture/legacy-options" "$fixture/etc/modprobe.conf" ||
  fail 'a live non-target board wins over a legacy-looking options block'
TEST_CHROOT=0 run touchid-options --migrate && ! grep -q 'writes=1' "$fixture/etc/modprobe.conf" &&
  grep -Fxq 'blacklist apple_sep' "$fixture/etc/modprobe.conf" &&
  grep -Fxq 'options apple_sep os_uuid_hi=0x1234 os_uuid_lo=0xabcd' "$fixture/etc/modprobe.conf" ||
  fail 'upgrading an offline guarded installation withdraws persistent writes and preserves its identity'
# Full owner entrypoint with real packaged helpers and activation. Fixed
# production paths are mapped into this root. Only hardware and services are simulated.
sed -e "s|/usr/lib/omarchy-mac/|$ROOT/lib/|g" -e "s|/run/omarchy-mac/|$fixture/run/|g" \
  -e "s|/etc/omarchy-mac/touchid-on|$fixture/etc/touchid-on|g" "$ROOT/entrypoints/enable-fingerprint" >"$work/owner-setup"
chmod +x "$work/owner-setup"
for model in apple,j314c apple,j316c; do
  machine "$model" apple,t6001
  touch "$fixture/real-activation"
  run touchid-status
  out=$(run "$work/owner-setup" <<<yes 2>&1) && [[ $(<"$fixture/run/touchid") == "ready" && -e $fixture/etc/touchid-on ]] ||
    fail "the $model owner can accept, load the checked driver and activate through the packaged entrypoint" "$out"
done
rm -rf "$fixture/module" "$fixture/driver" "$fixture/run"
mkdir "$fixture/run"
sed -i '/^xart_guard_pins_abi=/d' "$fixture/apple-sep.ko.zst"
: >"$fixture/calls"
! run touchid-load && ! run touchid-kernel-ready activate && ! grep -qE 'insmod|modprobe [^ -]' "$fixture/calls" &&
  ! grep -q 'writes=1' "$fixture/etc/modprobe.conf" || fail 'an agreed M1 on an older kernel grants no automatic or explicit writes'
machine apple,j316c apple,t6001
touch "$fixture/raced-load"
! run touchid-enable >/dev/null 2>&1 && [[ ! -e $fixture/run/touchid-guarded-build-id && ! -e $fixture/etc/touchid-on ]] &&
  ! grep -q 'systemctl start' "$fixture/calls" || fail 'a concurrent external insertion never acquires activation permission'
machine apple,j316c apple,t6001
printf '#!/bin/sh\nexit 1\n' >"$fixture/bin/omarchy-hw-apple-silicon"
! run touchid-options --write && [[ ! -e $fixture/etc/modprobe.conf ]] || fail 'off Apple Silicon no empty options file can be installed'
printf '#!/bin/sh\nexit 0\n' >"$fixture/bin/omarchy-hw-apple-silicon"
# A Mac other than the M1 Air never moves its list.
machine apple,j414c apple,t6021 apple,arm-platform
printf 'kept' >"$fixture/guard-list"
echo ready >"$fixture/activation"
out=$(run touchid-enable 2>&1) || fail 'an M2 Max turns on' "$out"
[[ $(<"$fixture/guard-list") == "kept" ]] || fail "an M2 Max's guard list is never set aside" "$out"
# A Neo's sensor key is rebuilt only now, from its factory records on the ESP,
# byte for byte, root-only, and nowhere else.
neo
installed_key=$fixture/firmware/updates/apple/msrk-j700.bin
out=$(run touchid-enable 2>&1) || fail 'a Neo turns on' "$out"
cmp -s "$installed_key" "$work/factory/key.bin" && [[ $(stat -c %a "$installed_key") == 600 && -z $(key_copies "$installed_key") ]] ||
  fail "the Neo's sensor key is rebuilt from its factory records, root-only, with no other copy" "$(key_copies)"
! grep -Fxq calibration "$fixture/calls" || fail "the Neo's sealed calibration is kept, never carved again"
neo
cp "$work/factory/key.bin" "$fixture/firmware/vendor/apple/msrk-j700.bin"
rm "$fixture/esp/asahi/all_firmware.tar.gz"
run touchid-enable >/dev/null 2>&1 && [[ -z $(key_copies "$fixture/firmware/vendor/apple/msrk-j700.bin") ]] ||
  fail 'a Neo with an installed sensor key turns on without rebuilding it'
# Records another Mac's, or swapped on the ESP, or that can't be told apart,
# give no key, and nothing turns on.
for case in other-container two-seals other-chip truncated; do
  neo
  case $case in
    two-seals | other-chip) cp "$work/factory/$case.tar.gz" "$fixture/esp/asahi/all_firmware.tar.gz" ;;
    truncated) head -c "$(($(stat -c %s "$work/factory/all_firmware.tar.gz") / 2))" "$work/factory/all_firmware.tar.gz" >"$fixture/esp/asahi/all_firmware.tar.gz" ;;
  esac
  [[ $case == other-container ]] && container=$work/factory/other-isc.img
  ! out=$(run touchid-enable 2>&1) && [[ $out == *"sensor key could not be read"* && -z $(key_copies) && ! -e $fixture/etc/touchid-on ]] &&
    ! grep -q modprobe "$fixture/calls" || fail "a Neo whose factory records are $case gets no key, and nothing turns on" "$out; $(key_copies)"
  unset container
done
grep -q "not all in this Mac's iBoot System Container" <<<"$(container=$work/factory/other-isc.img; neo; run touchid-enable 2>&1)" ||
  fail "records not all in this Mac's iBoot System Container are said to be another Mac's"
for refusal in "current-differs:differs from the named trust bundle" "misnamed-trust:does not match its name" \
  "wrong-payload:not a whole sensor root key" "duplicate:twice" "linked-seal:not a regular file" "oversized:too large" \
  "no-trust:not all in this Mac's" "no-msrk:not all in this Mac's" "many-entries:more than 16384 entries" \
  "retained:too large together"; do
  case=${refusal%%:*}
  neo
  if [[ $case == no-trust || $case == no-msrk ]]; then
    container=$work/factory/$case-isc.img
  else
    cp "$work/factory/$case.tar.gz" "$fixture/esp/asahi/all_firmware.tar.gz"
  fi
  [[ $case == wrong-payload ]] && container=$work/factory/wrong-payload-isc.img
  ! out=$(run touchid-enable 2>&1) && [[ $out == *"sensor key could not be read"* && $out == *"${refusal#*:}"* && -z $(key_copies) ]] ||
    fail "a Neo whose factory records are $case gets no key, and is told why" "$out; $(key_copies)"
  unset container
done
# Only the cache's own MSRk, seal and trust bundle records count; a record
# straddling the scan's 8 MiB reads is still found.
for case in decoy unrelated boundary at-entry-limit; do
  neo
  if [[ $case == boundary ]]; then
    container=$work/factory/boundary-isc.img
  else
    cp "$work/factory/$case.tar.gz" "$fixture/esp/asahi/all_firmware.tar.gz"
  fi
  out=$(run touchid-enable 2>&1) && cmp -s "$installed_key" "$work/factory/key.bin" ||
    fail "a Neo whose factory records are $case still gets its key" "$out"
  unset container
done
# A temporary copy an interrupted run left, readable by anyone, is replaced,
# never written into.
neo
mkdir -p "${installed_key%/*}"
printf stale >"$installed_key.new"
chmod 0644 "$installed_key.new"
# A second name for the stale file shows whether the key was written into it.
ln "$installed_key.new" "$fixture/stale-link"
run touchid-enable >/dev/null 2>&1 && cmp -s "$installed_key" "$work/factory/key.bin" &&
  [[ $(stat -c %a "$installed_key") == 600 && -z $(key_copies "$installed_key") &&
    $(<"$fixture/stale-link") == stale && $(stat -c %a "$fixture/stale-link") == 644 ]] ||
  fail "a stale temporary copy is replaced by a root-only key, never written into" "$(key_copies)"
rm -f "$fixture/stale-link"
# A key that can't take its name leaves no temporary copy.
neo
mkdir -p "$installed_key/in-the-way"
! run touchid-enable >/dev/null 2>&1 && [[ -z $(key_copies "$installed_key") && -d $installed_key/in-the-way ]] ||
  fail "a key that can't be installed leaves nothing behind" "$(key_copies)"
# A yes that fails later takes back the key it rebuilt, with the agreement.
neo
touch "$fixture/modprobe-fails"
! run touchid-enable >/dev/null 2>&1 && [[ -z $(key_copies) && ! -e $fixture/etc/touchid-on ]] ||
  fail "a Touch ID that fails to turn on keeps no sensor key it rebuilt" "$(key_copies)"
rm "$fixture/modprobe-fails"
neo
mkdir -p "${installed_key%/*}"
cp "$work/factory/key.bin" "$installed_key"
touch "$fixture/modprobe-fails"
! run touchid-enable >/dev/null 2>&1 && cmp -s "$installed_key" "$work/factory/key.bin" ||
  fail "a failure leaves a sensor key this run didn't rebuild"
rm "$fixture/modprobe-fails"
# An extractor that fails after its rename (a directory sync, say) leaves no key.
neo
printf '#!/bin/sh\nwhile [ "$1" != -o ]; do shift; done\nprintf key >"$2"\nexit 1\n' >"$fixture/bin/late-failing-python"
chmod +x "$fixture/bin/late-failing-python"
! python=$fixture/bin/late-failing-python run touchid-enable >/dev/null 2>&1 && [[ -z $(key_copies) && ! -e $fixture/etc/touchid-on ]] ||
  fail "a key the extractor installed before failing is taken back" "$(key_copies)"
# A sensor key counts only once it is whole: a broken one in the updates
# directory is rebuilt, and one elsewhere, or one that can't be checked, stops.
neo
mkdir -p "${installed_key%/*}"
printf 'not a key' >"$installed_key"
out=$(run touchid-enable 2>&1) && cmp -s "$installed_key" "$work/factory/key.bin" && [[ $(stat -c %a "$installed_key") == 600 ]] ||
  fail "a broken sensor key in the updates directory is rebuilt, not trusted" "$out"
neo
printf 'not a key' >"$fixture/firmware/vendor/apple/msrk-j700.bin"
! out=$(run touchid-enable 2>&1) && [[ $out == *"msrk-j700.bin is not whole; remove it"* && ! -e $fixture/etc/touchid-on ]] &&
  [[ $(<"$fixture/firmware/vendor/apple/msrk-j700.bin") == "not a key" && -z $(key_copies "$fixture/firmware/vendor/apple/msrk-j700.bin") ]] &&
  ! grep -q modprobe "$fixture/calls" || fail "a broken sensor key outside the updates directory stops the setup and is left alone" "$out"
neo
cp "$work/factory/key.bin" "$fixture/firmware/vendor/apple/msrk-j700.bin"
! out=$(python=no-such-python run touchid-enable 2>&1) && [[ $out == *"can't be checked without Python"* && ! -e $fixture/etc/touchid-on ]] ||
  fail "a sensor key that can't be checked is not trusted" "$out"
# A check that fails to run is no verdict: the key stays, and nothing turns on.
neo
mkdir -p "${installed_key%/*}"
cp "$work/factory/key.bin" "$installed_key"
printf '#!/bin/sh\nexit 1\n' >"$fixture/bin/broken-python"
chmod +x "$fixture/bin/broken-python"
! out=$(python=$fixture/bin/broken-python run touchid-enable 2>&1) && [[ $out == *"could not be checked"* && ! -e $fixture/etc/touchid-on ]] &&
  cmp -s "$installed_key" "$work/factory/key.bin" || fail "a sensor key whose check fails to run is neither trusted nor removed" "$out"
# A broken key in the updates directory that can't be rebuilt goes.
neo
mkdir -p "${installed_key%/*}"
printf 'not a key' >"$installed_key"
rm "$fixture/esp/asahi/all_firmware.tar.gz"
! out=$(run touchid-enable 2>&1) && [[ $out == *"sensor key could not be read"* && -z $(key_copies) && ! -e $fixture/etc/touchid-on ]] ||
  fail "a broken sensor key that can't be rebuilt is removed, and nothing turns on" "$out; $(key_copies)"
# One setup or removal at a time: a run that can't take the lock does nothing,
# and one that waits for it goes on once it is free.
neo
exec {held}>>"$fixture/run/touchid.lock"
flock "$held"
! out=$(OMARCHY_MAC_TOUCHID_LOCK_WAIT=0 run touchid-enable 2>&1) && [[ $out == *"another Touch ID setup or removal is still running"* ]] &&
  [[ -z $(key_copies) && ! -e $fixture/etc/touchid-on ]] && ! grep -q modprobe "$fixture/calls" ||
  fail "a setup that can't take the lock touches nothing" "$out; $(key_copies)"
exec {held}>&-
# The lock is released only once the setup is seen waiting for it.
neo
exec {held}>>"$fixture/run/touchid.lock"
flock "$held"
# The setup gets no copy of the held descriptor, which would keep the lock.
OMARCHY_MAC_TOUCHID_LOCK_WAIT=30 run touchid-enable >"$fixture/out" 2>&1 {held}>&- &
waiter=$!
for ((attempt = 0; attempt < 200; attempt++)); do
  waiting=$(pgrep -f '^flock -w 30 [0-9]+$' || true)
  [[ -n $waiting ]] && break
  sleep 0.05
done
exec {held}>&-
wait "$waiter" && cmp -s "$installed_key" "$work/factory/key.bin" && [[ -n $waiting ]] ||
  fail "a setup that waits for the lock goes on once it is free" "$(<"$fixture/out")"
# A driver whose node never appears: the activation never ran, so the status
# says it failed and the owner is pointed at the kernel log.
machine apple,j414c apple,t6021 apple,arm-platform
touch "$fixture/no-node"
# The activation never runs without the node, so the status stays the boot's.
echo available >"$fixture/activation"
! out=$(run touchid-enable 2>&1) && [[ $out == *"never appeared"* && $out == *"journalctl -k"* && $out != *"omarchy-mac-touchid-activate"* ]] &&
  [[ $(<"$fixture/run/touchid") == failed && $(stat -c %a "$fixture/run/touchid") == 644 && ! -e $fixture/etc/touchid-on ]] ||
  fail "a node that never appears records failed, takes the agreement back and points at the kernel log" "$out; $(cat "$fixture/run/touchid" 2>&1)"
# An update in the same boot runs the status again: the failure stands until a
# restart, whose fresh /run offers Touch ID again.
run touchid-status
[[ $(<"$fixture/run/touchid") == failed ]] || fail "an update in the same boot keeps the failure" "$(<"$fixture/run/touchid")"
rm -f "$fixture/run/touchid-loaded"
run touchid-status
[[ $(<"$fixture/run/touchid") == available ]] || fail "the next boot offers Touch ID again" "$(<"$fixture/run/touchid")"
# Only a reason a failed bring-up recorded stands: the status's own results, and
# a ready that Touch ID being turned off this boot left, are worked out again.
touch "$fixture/run/touchid-loaded"
for kept in ready unsupported:runtime; do
  echo "$kept" >"$fixture/run/touchid"
  run touchid-status
  [[ $(<"$fixture/run/touchid") == available ]] || fail "a status of $kept from earlier this boot is worked out again" "$(<"$fixture/run/touchid")"
done
rm -f "$fixture/run/touchid-loaded"
rm "$fixture/no-node"
machine apple,j414c apple,t6021 apple,arm-platform
touch "$fixture/no-keybag"
! out=$(run touchid-enable 2>&1) && [[ $out == *"$fixture/keybag never appeared"* && $out == *"journalctl -k"* ]] &&
  [[ $(<"$fixture/run/touchid") == failed ]] ||
  fail "a keybag that never appears records failed and points at the kernel log" "$out"
rm "$fixture/no-keybag"
# The node and keybag appeared but the activation recorded nothing.
machine apple,j414c apple,t6021 apple,arm-platform
echo available >"$fixture/activation"
! out=$(run touchid-enable 2>&1) && [[ $out == *"the activation recorded nothing"* && $(<"$fixture/run/touchid") == failed ]] ||
  fail "an activation that recorded nothing leaves failed and says so" "$out; $(cat "$fixture/run/touchid" 2>&1)"
machine apple,j414c apple,t6021 apple,arm-platform
echo not-ready >"$fixture/activation"
! out=$(run touchid-enable 2>&1) && [[ $out == *"did not become ready (not-ready)"* && $(<"$fixture/run/touchid") == not-ready ]] &&
  ! grep -q try-restart "$fixture/calls" ||
  fail 'an activation that does not reach ready fails, says what it read, and leaves fprintd alone' "$out"
[[ ! -e $fixture/etc/touchid-on && ! -e $fixture/etc/modprobe.conf && $out == *"restart before trying again"* ]] ||
  fail 'a Touch ID that never became ready takes the agreement back, so it does not load at every boot' "$out"
# A retry in the same boot after an ordinary failure: the driver this script
# loaded is not one loaded without the options.
! out=$(run touchid-enable 2>&1) && [[ -d $fixture/module && ! -e $fixture/etc/touchid-on && ! -e $fixture/etc/modprobe.conf ]] ||
  fail 'a retry after a failure in the same boot takes the agreement back again' "$out; $(ls -a "$fixture/etc" "$fixture/run" "$fixture/module" 2>&1 | tr '\n' ' ')"
echo ready >"$fixture/activation"
machine apple,j414c apple,t6021 apple,arm-platform
printf '#!/bin/sh\nexit 1\n' >"$fixture/extractors/extract-mesa-calibration"
! run touchid-enable >/dev/null 2>&1 && [[ ! -e $fixture/etc/touchid-on ]] && ! grep -q modprobe "$fixture/calls" ||
  fail 'a calibration that cannot be read turns nothing on'
mkdir -p "$fixture/etc"
touch "$fixture/etc/touchid-on"
! run touchid-enable >/dev/null 2>&1 && [[ -e $fixture/etc/touchid-on ]] ||
  fail "a failure keeps the record of an owner who agreed earlier"
machine apple,j414c apple,t6021 apple,arm-platform
printf '#!/bin/sh\nprintf partial >"$2"\nexit 1\n' >"$fixture/extractors/extract-mesa-calibration"
! run touchid-enable >/dev/null 2>&1 && [[ ! -e $fixture/firmware/updates/apple/mesa_calibration.bin &&
  ! -e $fixture/firmware/updates/apple/mesa_calibration.bin.new ]] ||
  fail 'a calibration read only partly is never installed under its name'
printf '#!/bin/sh\necho calibration >>"%s"\nprintf calibration >"$2"\n' "$fixture/calls" >"$fixture/extractors/extract-mesa-calibration"
run touchid-enable >/dev/null 2>&1 && [[ $(<"$fixture/firmware/updates/apple/mesa_calibration.bin") == "calibration" ]] ||
  fail 'a retry after a partial read carves the calibration again'
# A record or options that can't be written is a Touch ID that isn't on.
machine apple,j414c apple,t6021 apple,arm-platform
mkdir -p "$fixture/etc/touchid-on/in-the-way"
! out=$(run touchid-enable 2>&1) && [[ $out == *"agreement could not be recorded"* ]] && ! grep -q modprobe "$fixture/calls" ||
  fail "an agreement that can't be recorded fails before anything loads" "$out"
machine apple,j414c apple,t6021 apple,arm-platform
mkdir -p "$fixture/etc/modprobe.conf/in-the-way"
! out=$(run touchid-enable 2>&1) && [[ $out == *"options could not be written"* && ! -e $fixture/etc/touchid-on ]] &&
  ! grep -q modprobe "$fixture/calls" ||
  fail "options that can't be written fail, take the agreement back and load nothing" "$out"
machine apple,j414c apple,t6021 apple,arm-platform
mkdir -p "$fixture/etc"
touch "$fixture/etc/touchid-on"
printf '%s\n%s\n' \
  "# The owner turned on Touch ID; omarchy-mac's disable-fingerprint removes this." \
  "options apple_sep xart_writes=1 provision_keybag=1" >"$fixture/etc/modprobe.conf"
printf '#!/bin/sh\nexit 1\n' >"$fixture/bin/mktemp"
chmod +x "$fixture/bin/mktemp"
! run touchid-enable >/dev/null 2>&1 && grep -Fxq 'options apple_sep xart_writes=1 provision_keybag=1' "$fixture/etc/modprobe.conf" &&
  [[ -e $fixture/etc/touchid-on ]] ||
  fail "a write that fails leaves an earlier agreement's options whole" "$(cat "$fixture/etc/modprobe.conf" 2>&1)"
rm -f "$fixture/bin/mktemp"
machine apple,j414c apple,t6021 apple,arm-platform
mkdir -p "$fixture/etc"
touch "$fixture/etc/touchid-on"
echo not-ready >"$fixture/activation"
! run touchid-enable >/dev/null 2>&1 && [[ -e $fixture/etc/touchid-on ]] ||
  fail "a Touch ID that doesn't come up keeps the record of an owner who agreed earlier"
echo ready >"$fixture/activation"
machine apple,j414c apple,t6021 apple,arm-platform
touch "$fixture/modprobe-fails"
! out=$(run touchid-enable 2>&1) && [[ ! -e $fixture/etc/touchid-on && $out == *"driver did not load"* ]] &&
  ! grep -q 'systemctl start' "$fixture/calls" ||
  fail 'a driver that does not load takes the agreement back and starts nothing' "$out"
rm "$fixture/modprobe-fails"
# A driver already running, as a kernel that loads it read-only on every Mac
# leaves it, can't be told to write until it loads again: the agreement stands.
machine apple,j414c apple,t6021 apple,arm-platform
mkdir -p "$fixture/module"
echo not-ready >"$fixture/activation"
! out=$(run touchid-enable 2>&1) && [[ -e $fixture/etc/touchid-on && -e $fixture/etc/modprobe.conf && $out == *"turns on when this Mac restarts"* ]] ||
  fail 'a driver loaded before it could write keeps the agreement for the next boot' "$out"
machine apple,j414c apple,t6021 apple,arm-platform
mkdir -p "$fixture/module/parameters"
echo 1 >"$fixture/module/parameters/keystore_only"
! out=$(run touchid-enable 2>&1) && [[ $out == *"turns on when this Mac restarts"* && -e $fixture/etc/touchid-on ]] &&
  grep -Fxq 'options apple_sep xart_writes=1 provision_keybag=1' "$fixture/etc/modprobe.conf" &&
  ! grep -Eq '^(sleep|systemctl|modprobe)' "$fixture/calls" ||
  fail 'a keystore-only attach still saves the write options an older kernel needs at restart' "$out"
machine apple,j414c apple,t6021 apple,arm-platform
mkdir -p "$fixture/module/parameters"
echo 0 >"$fixture/module/parameters/keystore_only"
echo ready >"$fixture/activation"
run touchid-enable >/dev/null 2>&1 || fail 'a driver already running that writes by default turns on now'
machine apple,j414c apple,t6021 apple,arm-platform
mkdir -p "$fixture/module" "$fixture/etc"
touch "$fixture/etc/modprobe.conf"
echo not-ready >"$fixture/activation"
! out=$(run touchid-enable 2>&1) && [[ $out == *"did not become ready (not-ready)"* && $out != *"turns on when this Mac restarts"* ]] ||
  fail 'a driver loaded with the options already in place that still fails says so, not that a restart will fix it' "$out"
echo ready >"$fixture/activation"
machine apple,j314s apple,t6000 apple,arm-platform
! run touchid-enable >/dev/null 2>&1 && [[ ! -e $fixture/etc/touchid-on ]] || fail 'an unsupported Mac is never turned on'
pass 'turning Touch ID on carves what is missing, records the agreement, and succeeds only when it is ready'

# The entrypoints use fixed paths; rewritten copies point them at the fixture.
entry=$work/entry
mkdir -p "$entry"
for name in enable-fingerprint disable-fingerprint; do
  sed -e "s|/run/omarchy-mac/touchid|$fixture/run/touchid|g" -e "s|/var/lib/aurora-sep-keybag.bin|$fixture/keybag|g" \
    -e "s|/usr/lib/omarchy-mac/touchid-enable|$fixture/bin/enable-stub|g" -e "s|/etc/omarchy-mac/touchid-on|$fixture/etc/touchid-on|g" \
    -e "s|/usr/lib/omarchy-mac/touchid-eligibility|$fixture/bin/eligibility-stub|g" \
    -e "s|/usr/lib/omarchy-mac/touchid-options|$fixture/bin/options-wrapper|g" \
    -e "s|/usr/lib/omarchy-mac/touchid-pam|$fixture/bin/pam-stub|g" \
    -e "s|/usr/lib/omarchy-mac/touchid-status|OMARCHY_MAC_TOUCHID_TREE=$tree OMARCHY_MAC_TOUCHID_HELPERS=$ROOT/lib OMARCHY_MAC_TOUCHID_MODULE=$fixture/module OMARCHY_MAC_TOUCHID_NODE=$fixture/sep-bio OMARCHY_MAC_TOUCHID_DRIVER=$fixture/driver OMARCHY_MAC_TOUCHID_AGREED=$fixture/etc/touchid-on OMARCHY_MAC_TOUCHID_STATUS=$fixture/run/touchid $ROOT/lib/touchid-status|g" \
    -e "s|/usr/lib/omarchy-mac/touchid-kernel-ready|OMARCHY_MAC_TOUCHID_TREE=$tree OMARCHY_MAC_TOUCHID_HELPERS=$ROOT/lib OMARCHY_MAC_TOUCHID_MODULE=$fixture/module OMARCHY_MAC_TOUCHID_NODE=$fixture/sep-bio OMARCHY_MAC_TOUCHID_DRIVER=$fixture/driver OMARCHY_MAC_TOUCHID_AGREED=$fixture/etc/touchid-on OMARCHY_MAC_TOUCHID_STATUS=$fixture/run/touchid $ROOT/lib/touchid-kernel-ready|g" \
    -e "s|/etc/modprobe.d/omarchy-mac-touchid.conf|$fixture/etc/modprobe.conf|g" -e "s|/usr/lib/firmware/updates/|$fixture/firmware/updates/|g" \
    -e "s|/proc/device-tree/compatible|$tree/compatible|g" -e "s|flock -w 300|flock -w 0|" "$ROOT/entrypoints/$name" >"$entry/$name"
  chmod +x "$entry/$name"
done
printf '#!/bin/sh\necho enable >>"%s"\nexit 0\n' "$fixture/calls" >"$fixture/bin/enable-stub"
printf '#!/bin/sh\nif [ "${1:-}" = kernel-ready ]; then [ ! -e "%s" ]; exit $?; fi\ncat "%s" 2>/dev/null || echo available\n' \
  "$fixture/kernel-unready" "$fixture/eligibility" >"$fixture/bin/eligibility-stub"
printf '#!/bin/sh\nif [ -e "%s" ]; then echo add >>"%s"; else echo remove >>"%s"; fi\n' \
  "$fixture/etc/touchid-on" "$fixture/pam-calls" "$fixture/pam-calls" >"$fixture/bin/pam-stub"
cat >"$fixture/bin/options-wrapper" <<WRAP
#!/bin/sh
exec env PATH="$fixture/bin:\$PATH" \\
  OMARCHY_MAC_TOUCHID_HELPERS="$ROOT/lib" \\
  OMARCHY_MAC_TOUCHID_TREE="$tree" \\
  OMARCHY_MAC_TOUCHID_AGREED="$fixture/etc/touchid-on" \\
  OMARCHY_MAC_TOUCHID_OPTIONS="$fixture/etc/modprobe.conf" \\
  OMARCHY_MAC_TOUCHID_MODULE="$fixture/module" \\
  OMARCHY_MAC_TOUCHID_MODULES_DIR="$fixture/modules" \\
  OMARCHY_MAC_TOUCHID_PACMAN_DB="$fixture/pacman-local" \\
  OMARCHY_MAC_TOUCHID_MODPROBE_DIRS="$fixture/empty-modprobe.d" \\
  OMARCHY_MAC_TOUCHID_STATUS="$fixture/run/touchid" \\
  "$ROOT/lib/touchid-options" "\$@"
WRAP
chmod +x "$fixture/bin/enable-stub" "$fixture/bin/eligibility-stub" "$fixture/bin/pam-stub" "$fixture/bin/options-wrapper"
ask() {
  : >"$fixture/calls"
  printf '%s\n' "$2" >"$fixture/answer"
  echo "$1" >"$fixture/run/touchid"
  PATH="$fixture/bin:$PATH" "$entry/enable-fingerprint" <"$fixture/answer" >"$fixture/out" 2>&1
}
machine apple,j414c apple,t6021 apple,arm-platform
! ask available n && grep -q 'Touch ID stays off' "$fixture/out" && [[ ! -s $fixture/calls ]] ||
  fail 'an owner who says no turns nothing on' "$(<"$fixture/out")"
! ask available '' && [[ ! -s $fixture/calls ]] || fail 'no answer is no'
! PATH="$fixture/bin:$PATH" "$entry/enable-fingerprint" </dev/null >"$fixture/out" 2>&1 && [[ ! -s $fixture/calls ]] ||
  fail 'a closed terminal is no'
grep -q 'experimental and can be unstable' "$fixture/out" && grep -q 'Secure Enclave with macOS' "$fixture/out" &&
  grep -q 'back up any data on your macOS partition' "$fixture/out" && grep -q "The Mac manual's" "$fixture/out" ||
  fail 'the owner is told Touch ID is experimental, to back up macOS and where the details are' "$(<"$fixture/out")"
(( $(grep -c . "$fixture/out") <= 4 )) || fail 'the prompt stays at three lines' "$(<"$fixture/out")"
ask available y && grep -Fxq enable "$fixture/calls" || fail 'an owner who says yes turns Touch ID on'
neo
! ask available n && [[ -z $(key_copies) ]] || fail "a Neo whose owner says no has no copy of its sensor key" "$(key_copies)"
awk 'length > 80 { exit 1 }' "$fixture/out" || fail 'the prompt fits in 80 columns' "$(<"$fixture/out")"
machine apple,j414c apple,t6021 apple,arm-platform
mkdir -p "$fixture/etc"
touch "$fixture/etc/touchid-on"
rm -f "$fixture/pam-calls"
ask ready '' && [[ ! -s $fixture/calls && ! -s $fixture/out ]] || fail 'a Touch ID the owner already turned on asks nothing'
[[ $(cat "$fixture/pam-calls" 2>/dev/null) == "add" ]] || fail 'a Touch ID turned on before the re-arm existed gets its PAM lines'
grep -Fxq 'options apple_sep xart_writes=1 provision_keybag=1' "$fixture/etc/modprobe.conf" ||
  fail 'a Touch ID turned on before the driver options existed gets them'
echo 'options apple_sep os_uuid_hi=99' >>"$fixture/etc/modprobe.conf"
ask ready '' && grep -Fxq 'options apple_sep os_uuid_hi=99' "$fixture/etc/modprobe.conf" ||
  fail 'revisiting an agreed M2 preserves its existing driver settings'
machine apple,j313 apple,t8103 apple,arm-platform
mkdir -p "$fixture/etc"
touch "$fixture/etc/touchid-on"
ask ready '' && grep -Fxq 'options apple_sep xart_writes=0 provision_keybag=0' "$fixture/etc/modprobe.conf" ||
  fail 'an M1 Air turned on before the driver options existed gets passive boot options' "$(<"$fixture/out")"
for owner_file in regular symlink; do
  machine apple,j313 apple,t8103 apple,arm-platform
  mkdir -p "$fixture/etc"
  touch "$fixture/etc/touchid-on"
  manual='options apple_sep xart_writes=0 provision_keybag=0'
  if [[ $owner_file == "symlink" ]]; then
    ln -s "$fixture/custom-options" "$fixture/etc/modprobe.conf"
  fi
  printf '%s\n' "$manual" >"$fixture/etc/modprobe.conf"
  ask not-ready '' && grep -Fq 'manually managed' "$fixture/out" &&
    grep -Fq 'journalctl -b -u omarchy-mac-touchid-load' "$fixture/out" &&
    ! grep -Fq 'Restart this Mac' "$fixture/out" &&
    [[ $(<"$fixture/etc/modprobe.conf") == "$manual" ]] ||
    fail "revisiting Touch ID with a manual $owner_file file explains the boot-time skip" "$(<"$fixture/out")"
done
machine apple,j414c apple,t6021 apple,arm-platform
mkdir -p "$fixture/etc"
touch "$fixture/etc/touchid-on"
[[ ! -e $fixture/etc/modprobe.conf ]] || fail "the M1 Air's options are gone before the M2 Max runs"
ask ready '' && grep -Fxq 'options apple_sep xart_writes=1 provision_keybag=1' "$fixture/etc/modprobe.conf" ||
  fail 'an agreed M2 Max gets its options again, with no pin' "$(<"$fixture/etc/modprobe.conf")"
# No options yet, and none can be written.
rm "$fixture/etc/modprobe.conf"
printf '#!/bin/sh\nexit 1\n' >"$fixture/bin/mktemp"
chmod +x "$fixture/bin/mktemp"
! ask ready '' && grep -q 'options could not be written' "$fixture/out" && [[ ! -e $fixture/etc/modprobe.conf ]] ||
  fail "options that can't be written for an earlier agreement fail" "$(<"$fixture/out")"
rm -f "$fixture/bin/mktemp"
machine apple,j616c apple,t6041 apple,arm-platform
mkdir -p "$fixture/etc" && touch "$fixture/etc/touchid-on"
ask ready '' && grep -Fxq 'options apple_sep xart_writes=1 provision_keybag=1 xart_guard=1' "$fixture/etc/modprobe.conf" ||
  fail 'an M4 Max turned on before the driver options existed gets them with the xART guard on' "$(<"$fixture/out")"
machine apple,j414c apple,t6021 apple,arm-platform
mkdir -p "$fixture/etc" && touch "$fixture/etc/touchid-on"
rm "$fixture/etc/touchid-on"
! ask ready n && grep -q 'experimental' "$fixture/out" && [[ ! -s $fixture/calls ]] ||
  fail 'a Touch ID turned off earlier this boot asks again before turning back on'
# Where Touch ID can't be set up, the setup goes on, so a USB reader enrols.
ask failed '' && grep -q 'Restart this Mac' "$fixture/out" && [[ ! -s $fixture/calls ]] ||
  fail 'a Touch ID that failed this boot lets setup go on and says to restart' "$(<"$fixture/out")"
ask unsupported:board '' && grep -q 'unsupported:board' "$fixture/out" && grep -q 'any other fingerprint reader' "$fixture/out" &&
  ! grep -q 'Restart this Mac' "$fixture/out" &&
  [[ ! -s $fixture/calls ]] || fail 'an unsupported Mac is told why, turns nothing on, and lets the setup go on' "$(<"$fixture/out")"
without_status() {
  : >"$fixture/calls"
  rm -f "$fixture/run/touchid"
  printf '%s\n' "$1" >"$fixture/eligibility"
  printf '%s\n' "$2" | PATH="$fixture/bin:$PATH" "$entry/enable-fingerprint" >"$fixture/out" 2>&1
}
without_status none '' && [[ ! -s $fixture/out && ! -s $fixture/calls ]] ||
  fail 'a Mac with no sensor, which records no status, lets the setup go on and says nothing' "$(<"$fixture/out")"
! without_status available n && grep -q 'experimental' "$fixture/out" && grep -q 'Touch ID stays off' "$fixture/out" &&
  [[ ! -s $fixture/calls ]] ||
  fail 'a status service that failed is worked out again, and an available Mac still asks' "$(<"$fixture/out")"
without_status unsupported:m1-family '' && grep -q 'unsupported:m1-family' "$fixture/out" && [[ ! -s $fixture/calls ]] ||
  fail 'an M1 Mac with no status lets the setup go on' "$(<"$fixture/out")"
# An agreed Mac gets its options whatever its status: a driver loaded read-only
# without them reads blocked, and reaches ready only once they exist.
touch "$fixture/etc/touchid-on"
rm -f "$fixture/etc/modprobe.conf"
ask blocked '' && grep -Fxq 'options apple_sep xart_writes=1 provision_keybag=1' "$fixture/etc/modprobe.conf" &&
  grep -q 'Restart this Mac' "$fixture/out" && [[ ! -s $fixture/calls ]] ||
  fail 'an agreed Mac that reads blocked gets its options and is told to restart' "$(<"$fixture/out")"
# The setup hook cannot move the driver's open files, even when an old status
# says activation failed or systemd has not started the new activation yet.
machine apple,j316c apple,t6001
mkdir -p "$fixture/etc"
touch "$fixture/etc/touchid-on"
recovery_records
echo available >"$fixture/eligibility"
for status in available unsupported:board not-ready failed unproven blocked; do
  ask "$status" '' && [[ -s $fixture/guard-list && -s $fixture/keybag ]] ||
    fail "an agreed owner hook keeps the open state files for $status"
done
echo unsupported:kernel >"$fixture/eligibility"
ask blocked '' && grep -q "this kernel can't set it up" "$fixture/out" && ! grep -q 'Restart this Mac' "$fixture/out" ||
  fail 'a kernel missing capabilities gets kernel upgrade guidance'
echo unsupported:restart >"$fixture/eligibility"
ask blocked '' && grep -q 'Restart this Mac' "$fixture/out" && ! grep -q 'Boot a kernel' "$fixture/out" ||
  fail 'an unsafe preload on a compatible kernel gets reboot guidance'
machine apple,j316c apple,t6001
mkdir -p "$fixture/etc"
touch "$fixture/etc/touchid-on"
printf '%s\n' "$legacy_header" 'options apple_sep xart_writes=1 provision_keybag=1 xart_guard=1 xart_guard_pins=1' \
  'options apple_sep os_uuid_lo=0xabc' >"$fixture/etc/modprobe.conf"
run touchid-options --ensure && PATH="$fixture/bin:$PATH" "$entry/disable-fingerprint" >"$fixture/out" 2>&1 &&
  [[ ! -e $fixture/etc/touchid-on ]] && grep -Fxq 'options apple_sep os_uuid_lo=0xabc' "$fixture/etc/modprobe.conf" &&
  ! grep -Eq '^blacklist |xart_writes=1|provision_keybag=1' "$fixture/etc/modprobe.conf" ||
  fail 'opting out keeps OS identity and removes consent to write and the auto-load blacklist'
echo ready >"$fixture/activation"
run touchid-enable >/dev/null && grep -Fxq 'insmod xart_writes=1 provision_keybag=1 xart_guard=1 xart_guard_pins=1 os_uuid_lo=0xabc' "$fixture/calls" ||
  fail 'opting back in loads exactly the original OS identity'
touch "$fixture/fprintd-query-fails"
! PATH="$fixture/bin:$PATH" "$entry/disable-fingerprint" >"$fixture/out" 2>&1 &&
  grep -q 'whether fprintd still has access' "$fixture/out" || fail 'opt-out reports an unconfirmed withdrawal'
rm "$fixture/fprintd-query-fails"
echo deactivating >"$fixture/fprintd-state"
PATH="$fixture/bin:$PATH" "$entry/disable-fingerprint" >/dev/null &&
  grep -Fxq 'systemctl stop fprintd.service' "$fixture/calls" && ! run touchid-kernel-ready reader ||
  fail 'opting out synchronously withdraws access from an already active fingerprint daemon'
rm "$fixture/fprintd-state"
# The dispatcher's success permits GetDefaultDevice and fprintd-enroll. Both
# the owner hook and the fprintd ExecCondition must withhold that permission
# for a writable/unproven device, with or without agreement or cached status.
for consent in yes no; do
  machine apple,j316c apple,t6001
  mkdir -p "$fixture/etc" "$fixture/module"
  [[ $consent == "no" ]] || touch "$fixture/etc/touchid-on"
  touch "$fixture/sep-bio"
  for status in available ready unsupported:kernel unsupported:restart; do
    ! ask "$status" yes && ! grep -Fxq enable "$fixture/calls" &&
      ! run touchid-kernel-ready reader || fail "an unknown driver blocks reader enumeration ($consent, $status)"
  done
  diag=$fixture/driver/test.sep/diag
  mkdir -p "$diag"
  echo enabled >"$diag/xart"
  echo 0 >"$diag/xart_guard"
  ! ask ready yes && ! run touchid-kernel-ready reader || fail 'a writable unsafe reader stops enrollment and D-Bus activation'
  : >"$fixture/calls"
  echo active >"$fixture/fprintd-state"
  run touchid-status && grep -Fxq 'systemctl --no-block stop fprintd.service' "$fixture/calls" ||
    fail 'a previously running fprintd is stopped on an unsafe device addition or update'
  rm "$fixture/fprintd-state"
  : >"$fixture/calls"
  run touchid-status && ! grep -Fq 'stop fprintd' "$fixture/calls" || fail 'status can still run before fprintd is installed'
  echo disabled >"$diag/xart"
  ! run touchid-kernel-ready reader || fail 'disabled xART alone cannot prove provisioning is off'
  echo 'xart_writes=0 provision_keybag=0' >"$diag/policy"
  run touchid-kernel-ready reader || fail 'positive read-only storage lets fprintd serve other readers'
  rm -rf "$fixture/module" "$fixture/sep-bio"
  run touchid-kernel-ready reader || fail 'a USB reader remains available when SEP is absent'
done
# The upgrade hooks must not infer ownership from driver parameter names.
machine apple,j314c apple,t6001
mkdir -p "$fixture/etc"
manual='options apple_sep xart_writes=1 provision_keybag=1 xart_guard_pins=1'
echo "$manual" >"$fixture/etc/modprobe.conf"
for consent in no yes; do
  if [[ $consent == "yes" ]]; then touch "$fixture/etc/touchid-on"; fi
  run touchid-options --migrate && run touchid-options --sync &&
    [[ $(<"$fixture/etc/modprobe.conf") == "$manual" ]] ||
    fail "automatic sync keeps unmarked administrator options with consent $consent"
done
echo unsupported:kernel >"$fixture/eligibility"
for retained in no yes; do
  manual='options apple_sep xart_writes=0 xart_guard=1 xart_guard_pins=1'
  if [[ $retained == "yes" ]]; then manual=$legacy_header$'\n'"$manual"; fi
  echo "$manual" >"$fixture/etc/modprobe.conf"
  run touchid-options --migrate && run touchid-options --sync && ask unsupported:kernel '' &&
    [[ $(<"$fixture/etc/modprobe.conf") == "$manual" ]] ||
    fail "a setup revisit preserves custom read-only pins with retained header $retained"
done
# A line identical to the package's passive defaults still denies writes
# when an administrator supplied it, in this file or another drop-in.
manual='options apple_sep xart_writes=0 provision_keybag=0'
echo "$manual" >"$fixture/etc/modprobe.conf"
run touchid-load --boot 2>/dev/null && ! grep -q insmod "$fixture/calls" ||
  fail 'an unmarked two-control denial cannot be mistaken for managed defaults'
printf '%s\n' "$legacy_header" "$passive_options" 'options apple_sep xart_guard=1 xart_guard_pins=1' >"$fixture/etc/modprobe.conf"
cp "$fixture/etc/modprobe.conf" "$work/with-custom-pins"
echo "$manual" >"$fixture/admin-options"
run touchid-options --sync && ! run touchid-load --boot 2>/dev/null &&
  cmp -s "$work/with-custom-pins" "$fixture/etc/modprobe.conf" && ! grep -q insmod "$fixture/calls" ||
  fail 'boot keeps appended manual pins and respects a second read-only directive'
machine apple,j314c apple,t6001
mkdir -p "$fixture/etc"
touch "$fixture/etc/touchid-on"
rm "$fixture/apple-sep.ko.zst"
run touchid-load --boot 2>/dev/null && ! run touchid-load &&
  [[ ! -e $fixture/etc/modprobe.conf && ! -s $fixture/calls ]] ||
  fail 'a retained agreement with no installed driver skips boot and still refuses setup'
# A pin-only J314c installation on Aurora 11 predates the supported
# package path. The marker alone must not convert or load that setup.
machine apple,j314c apple,t6001
mkdir -p "$fixture/etc"
touch "$fixture/etc/touchid-on"
manual='options apple_sep xart_guard=1 xart_guard_pins=1'
echo "$manual" >"$fixture/etc/modprobe.conf"
printf '%s\n' param=xart_guard: param=xart_guard_pins: >"$fixture/apple-sep.ko.zst"
run touchid-options --migrate && run touchid-options --sync && run touchid-load --boot 2>/dev/null &&
  ! run touchid-load && ! grep -Eq '^(modprobe|insmod) ' "$fixture/calls" &&
  [[ $(<"$fixture/etc/modprobe.conf") == "$manual" && $(eligibility) == "unsupported:kernel" ]] ||
  fail 'an unsupported J314c kernel keeps manual pins and skips the boot load without enabling Touch ID'
mv "$fixture/etc/modprobe.conf" "$fixture/admin-options"
echo unsupported:kernel >"$fixture/eligibility"
run touchid-options --sync && ask unsupported:kernel '' && [[ ! -e $fixture/etc/modprobe.conf ]] ||
  fail 'a marker with pins in a separate drop-in never creates options for an incompatible kernel'
mkdir -p "$fixture/module" "$fixture/driver/test.sep/diag"
touch "$fixture/sep-bio"
echo enabled >"$fixture/driver/test.sep/diag/xart"
out=$(run touchid-load --boot 2>&1) && [[ $out == *'Leaving the already loaded Secure Enclave driver in place'* ]] &&
  ! run touchid-kernel-ready reader ||
  fail 'a manual J314c preload leaves the service healthy and the unverified reader blocked'
# The original combined guard and registration build had both read-only
# controls but no J314c rule. Its microphone fallback must not adopt the
# manual pin file, archive a refusal or attempt a writable insertion.
machine apple,j314c apple,t6001
mkdir -p "$fixture/etc"
touch "$fixture/etc/touchid-on"
echo "$manual" >"$fixture/etc/modprobe.conf"
sed -i '/^xart_guard_pins_j314c=/d' "$fixture/apple-sep.ko.zst"
echo 'alias=of:N*T*Capple,sep' >>"$fixture/apple-sep.ko.zst"
cp "$fixture/apple-sep.ko.zst" "$fixture/expected-image"
recovery_records
! run touchid-load && run touchid-load --boot &&
  grep -Fxq 'insmod xart_writes=0 provision_keybag=0' "$fixture/calls" &&
  [[ $(<"$fixture/etc/modprobe.conf") == "$manual" && -s $fixture/guard-list &&
    ! -e $fixture/run/touchid-guarded-build-id ]] ||
  fail 'a pre-J314c guard permits only passive boot and preserves the manual setup'
# A manual opt-in on the 14-inch M1 Pro is not a package-managed board.
machine apple,j314s apple,t6000
mkdir -p "$fixture/etc"
touch "$fixture/etc/touchid-on"
manual='options apple_sep xart_guard=1 xart_guard_pins=1'
echo "$manual" >"$fixture/etc/modprobe.conf"
run touchid-load --boot && ! run touchid-load && ! grep -Eq '^(modprobe|insmod) ' "$fixture/calls" ||
  fail 'a manual marker on an unmanaged board skips the boot load without authorizing a setup load'
run touchid-options --migrate && TEST_CHROOT=0 run touchid-options --migrate && run touchid-options --sync &&
  ask unsupported:m1-family '' && [[ $(<"$fixture/etc/modprobe.conf") == "$manual" ]] ||
  fail 'an upgrade preserves manual pins and a retained marker allows USB when SEP is absent'
printf '%s\n%s\n' "$legacy_header" 'options apple_sep xart_writes=1 provision_keybag=1' >"$fixture/etc/modprobe.conf"
run touchid-options --sync && [[ ! -e $fixture/etc/modprobe.conf && -e $fixture/etc/touchid-on ]] ||
  fail 'boot sync retires package-owned writable options on an unsupported board despite retained consent'
printf '%s\n%s\n' "$legacy_header" 'options apple_sep xart_writes=1 provision_keybag=1' >"$fixture/etc/modprobe.conf"
TEST_CHROOT=1 run touchid-options --migrate && [[ ! -e $fixture/etc/modprobe.conf && -e $fixture/etc/touchid-on ]] ||
  fail 'live migration retires package-owned writable options on an unsupported board despite retained consent'
echo "$manual" >"$fixture/etc/modprobe.conf"
mkdir -p "$fixture/module" "$fixture/driver/test.sep/diag"
touch "$fixture/sep-bio"
echo enabled >"$fixture/driver/test.sep/diag/xart"
! ask unsupported:m1-family '' || fail 'manual consent does not authorize a writable J314s reader'
echo disabled >"$fixture/driver/test.sep/diag/xart"
echo 'xart_writes=0 provision_keybag=0' >"$fixture/driver/test.sep/diag/policy"
ask unsupported:m1-family '' && run touchid-options --remove &&
  [[ $(<"$fixture/etc/modprobe.conf") == "$manual" ]] ||
  fail 'read-only SEP allows USB and package opt-out preserves unmanaged pins'
printf '%s\n' "$legacy_header" 'options apple_sep xart_writes=1 provision_keybag=1' >"$fixture/etc/modprobe.conf"
PATH="$fixture/bin:$PATH" "$entry/disable-fingerprint" >"$fixture/out" 2>&1 &&
  [[ ! -e $fixture/etc/modprobe.conf && ! -e $fixture/etc/touchid-on ]] ||
  fail 'opt-out on an unlisted board clears package-owned writable options before removing consent'
machine apple,j293 apple,t8103
mkdir -p "$fixture/module" "$fixture/driver/test.sep/diag"
touch "$fixture/sep-bio"
! ask unsupported:m1-family '' && ! run touchid-kernel-ready reader || fail 'the unsupported M1 cannot expose a driver that is still binding'
echo enabled >"$fixture/driver/test.sep/diag/xart"
! ask unsupported:m1-family '' && ! run touchid-kernel-ready reader || fail 'the unsupported M1 cannot delegate enrollment to a writable driver'
echo disabled >"$fixture/driver/test.sep/diag/xart"
echo 'xart_writes=0 provision_keybag=0' >"$fixture/driver/test.sep/diag/policy"
ask unsupported:m1-family '' && run touchid-kernel-ready reader || fail 'the read-only M1 can delegate safe enumeration'
rm "$tree/compatible"
! run touchid-kernel-ready reader || fail 'an unidentified board with a SEP node cannot authorize reader enumeration'
for board in "apple,j504 apple,t8122" "apple,j274 apple,t8103"; do
  read -r model chip <<<"$board"
  machine "$model" "$chip"
  mkdir -p "$fixture/module"
  rm -rf "$tree/soc"
  ask unsupported:board '' && run touchid-kernel-ready reader || fail 'a Mac with a sensorless SEP autoload can use USB'
  mkdir -p "$fixture/driver/test.sep/diag"
  touch "$fixture/sep-bio"
  diag=$fixture/driver/test.sep/diag
  echo disabled >"$diag/xart"
  ! run touchid-kernel-ready reader || fail "$model must prove provisioning is off before enumeration"
  echo 'xart_writes=0 provision_keybag=1' >"$diag/policy"
  ! run touchid-kernel-ready reader || fail "$model cannot treat a provisioning driver as read-only"
  echo 'xart_writes=0 provision_keybag=0' >"$diag/policy"
  run touchid-kernel-ready reader || fail "$model permits a confirmed passive reader"
  echo enabled >"$diag/xart"
  ! run touchid-kernel-ready reader || fail "$model cannot enumerate a writable SEP"
done
machine apple,j414c apple,t6021 apple,arm-platform
mkdir -p "$fixture/etc"
touch "$fixture/etc/touchid-on" "$fixture/etc/modprobe.conf"
# An agreed Mac whose activation hasn't answered is never asked again, so a no
# can't claim to leave on a Touch ID that is on.
without_status available n && ! grep -qE 'experimental|stays off' "$fixture/out" && grep -q "isn't ready yet (no status)" "$fixture/out" &&
  [[ -e $fixture/etc/touchid-on && ! -s $fixture/calls ]] ||
  fail 'an agreed Mac with no status is told to restart, not asked again' "$(<"$fixture/out")"
# When the running kernel or device tree cannot serve an agreed Mac, say so instead of a bare restart hint.
touch "$fixture/kernel-unready"
without_status unsupported:board n && ! grep -qE 'experimental|stays off' "$fixture/out" &&
  grep -q 'running kernel or device tree does not' "$fixture/out" &&
  grep -q 'Run omarchy update and restart this Mac.' "$fixture/out" &&
  grep -q 'sudo update-m1n1' "$fixture/out" &&
  ! grep -q "isn't ready yet" "$fixture/out" && [[ -e $fixture/etc/touchid-on && ! -s $fixture/calls ]] ||
  fail 'an agreed Mac whose kernel or device tree lacks support is told so' "$(<"$fixture/out")"
# Same guidance on J604 when touchid-options --ensure itself declines (exit 2) for an unready kernel/DT.
machine apple,j604 apple,t8132 apple,arm-platform
mkdir -p "$fixture/etc"
touch "$fixture/etc/touchid-on"
without_status unsupported:board n &&
  grep -q 'running kernel or device tree does not' "$fixture/out" &&
  ! grep -q 'built-in reader is unsupported' "$fixture/out" &&
  [[ -e $fixture/etc/touchid-on && ! -e $fixture/etc/modprobe.conf && ! -s $fixture/calls ]] ||
  fail 'an agreed J604 on an unready kernel gets kernel/DT update guidance without writing options' "$(<"$fixture/out")"
# With an existing writable reader node, unready J604 still shows update guidance before refusing enumeration.
mkdir -p "$fixture/module" "$fixture/driver/test.sep/diag"
touch "$fixture/sep-bio"
echo enabled >"$fixture/driver/test.sep/diag/xart"
! without_status unsupported:board n &&
  grep -q 'running kernel or device tree does not' "$fixture/out" &&
  grep -q 'Fingerprint setup paused' "$fixture/out" ||
  fail 'unready J604 with existing writable reader shows update guidance before enforcing reader refusal' "$(<"$fixture/out")"
rm -rf "$fixture/module" "$fixture/driver" "$fixture/sep-bio" "$fixture/kernel-unready"
machine apple,j414c apple,t6021 apple,arm-platform
mkdir -p "$fixture/etc"
rm -f "$fixture/etc/touchid-on" "$fixture/etc/modprobe.conf"
touch "$fixture/etc/touchid-on"
printf '%s\n%s\n' \
  "# The owner turned on Touch ID; omarchy-mac's disable-fingerprint removes this." \
  "options apple_sep xart_writes=1 provision_keybag=1" >"$fixture/etc/modprobe.conf"
rm -f "$fixture/pam-calls"
PATH="$fixture/bin:$PATH" "$entry/disable-fingerprint" >"$fixture/out" 2>&1 && [[ ! -e $fixture/etc/touchid-on && ! -e $fixture/etc/modprobe.conf ]] &&
  grep -q 'key store for Linux stays' "$fixture/out" || fail "turning it off removes the owner's agreement and says the key store stays"
[[ $(cat "$fixture/pam-calls" 2>/dev/null) == "remove" ]] || fail 'turning it off takes the re-arm out of the PAM stacks, after the record'
PATH="$fixture/bin:$PATH" "$entry/disable-fingerprint" >/dev/null 2>&1 || fail 'turning it off twice is fine'
# A Neo's sensor key goes too, since turning Touch ID on again rebuilds it.
mkdir -p "$fixture/firmware/updates/apple" "$fixture/etc"
cp "$work/factory/key.bin" "$fixture/firmware/updates/apple/msrk-j700.bin"
touch "$fixture/etc/touchid-on"
PATH="$fixture/bin:$PATH" "$entry/disable-fingerprint" >/dev/null 2>&1 && [[ -z $(key_copies) && ! -e $fixture/etc/touchid-on ]] ||
  fail "turning it off deletes a Neo's sensor key" "$(key_copies)"
cp "$work/factory/key.bin" "$fixture/firmware/updates/apple/msrk-j700.bin"
PATH="$fixture/bin:$PATH" "$entry/disable-fingerprint" >/dev/null 2>&1 && [[ -z $(key_copies) ]] ||
  fail "turning it off deletes a sensor key left by an earlier one" "$(key_copies)"
printf partial >"$fixture/firmware/updates/apple/msrk-j700.bin.new"
PATH="$fixture/bin:$PATH" "$entry/disable-fingerprint" >/dev/null 2>&1 && [[ -z $(key_copies) ]] ||
  fail "turning it off deletes an interrupted rebuild's temporary copy" "$(key_copies)"
# An agreed Mac's options are written under the lock too, so a removal running
# now can't be undone.
mkdir -p "$fixture/etc"
touch "$fixture/etc/touchid-on"
rm -f "$fixture/etc/modprobe.conf"
exec {held}>>"$fixture/run/touchid.lock"
flock "$held"
! ask ready '' && grep -q 'another Touch ID setup or removal is still running' "$fixture/out" && [[ ! -e $fixture/etc/modprobe.conf ]] ||
  fail "an agreed Mac's options wait for the lock" "$(<"$fixture/out")"
exec {held}>&-
# A lock that can't be opened is said to be so, not taken for a setup running.
rm -f "$fixture/run/touchid.lock"
mkdir "$fixture/run/touchid.lock"
! ask ready '' && grep -q 'could not be opened' "$fixture/out" && [[ ! -e $fixture/etc/modprobe.conf ]] ||
  fail "an agreed Mac whose lock can't be opened says so" "$(<"$fixture/out")"
rm "$fixture/etc/touchid-on"
! PATH="$fixture/bin:$PATH" "$entry/disable-fingerprint" >"$fixture/out" 2>&1 && grep -q 'could not be opened' "$fixture/out" ||
  fail "a removal whose lock can't be opened says so" "$(<"$fixture/out")"
rmdir "$fixture/run/touchid.lock"
# A removal waits for a setup still running, which could install its key after.
touch "$fixture/etc/touchid-on"
cp "$work/factory/key.bin" "$fixture/firmware/updates/apple/msrk-j700.bin"
exec {held}>>"$fixture/run/touchid.lock"
flock "$held"
! PATH="$fixture/bin:$PATH" "$entry/disable-fingerprint" >"$fixture/out" 2>&1 && grep -q 'another Touch ID setup is still running' "$fixture/out" &&
  [[ -e $fixture/etc/touchid-on && -n $(key_copies) ]] || fail "a removal that can't take the lock removes nothing" "$(<"$fixture/out")"
exec {held}>&-
PATH="$fixture/bin:$PATH" "$entry/disable-fingerprint" >/dev/null 2>&1 && [[ -z $(key_copies) && ! -e $fixture/etc/touchid-on ]] ||
  fail "a removal goes on once the lock is free" "$(key_copies)"
mkdir -p "$fixture/etc/touchid-on/in-the-way"
# The key beside it is removed, so the error names only the record.
cp "$work/factory/key.bin" "$fixture/firmware/updates/apple/msrk-j700.bin"
! PATH="$fixture/bin:$PATH" "$entry/disable-fingerprint" >"$fixture/out" 2>&1 && grep -q 'could not be turned off' "$fixture/out" &&
  ! grep -q 'stops loading' "$fixture/out" && grep -Fq "remove $fixture/etc/touchid-on" "$fixture/out" && ! grep -q 'msrk' "$fixture/out" ||
  fail "a record that can't be removed fails and never says Touch ID stops loading" "$(<"$fixture/out")"
rm -rf "$fixture/etc/touchid-on"
touch "$fixture/keybag"
run touchid-status
[[ $(<"$fixture/run/touchid") == "available" && ! -s $fixture/calls ]] ||
  fail 'after turning it off, the next boot leaves it off and only offers it again'
pass 'enable-fingerprint asks before anything turns on, and turning it off lasts'

# The 16-inch M4 Pro: its sensor sits on an SPI controller at the root of the
# tree, and its node names a sealed calibration and a sensor root key, both
# rebuilt from its factory records once the owner agrees.
j616s() {
  machine apple,j616s apple,t6040 apple,arm-platform
  rm -rf "$tree/soc"
  mkdir -p "$tree/spi@429108000/fingerprint@0" "$fixture/esp/asahi"
  printf 'apple,mesa-fingerprint\0' >"$tree/spi@429108000/fingerprint@0/compatible"
  printf 'okay\0' >"$tree/spi@429108000/fingerprint@0/status"
  printf 'apple/mesacal-j616s.bin\0apple/msrk-j616s.bin\0' >"$tree/spi@429108000/fingerprint@0/firmware-name"
  cp "$work/factory/j616s.tar.gz" "$fixture/esp/asahi/all_firmware.tar.gz"
}
j616s
[[ $(eligibility) == "available" ]] || fail 'an M4 Pro with its factory records on the ESP is available' "$(eligibility)"
[[ $(run touchid-eligibility sensor) == "$tree/spi@429108000/fingerprint@0" ]] || fail 'its sensor is found at the root of the tree'
rm "$fixture/esp/asahi/all_firmware.tar.gz"
[[ $(eligibility) == "unsupported:no-calibration" ]] || fail "an M4 Pro without its factory records can't rebuild its calibration"
mkdir -p "$fixture/firmware/updates/apple"
cp "$work/factory/j616s-cal.bin" "$fixture/firmware/updates/apple/mesacal-j616s.bin"
[[ $(eligibility) == "unsupported:no-root-key" ]] || fail "an M4 Pro with a calibration but no records can't rebuild its sensor key"
cp "$work/factory/j616s-key.bin" "$fixture/firmware/updates/apple/msrk-j616s.bin"
[[ $(eligibility) == "available" ]] || fail 'an M4 Pro whose calibration and key are installed needs nothing else'
machine apple,j773s apple,t6040 apple,arm-platform
[[ $(eligibility) == "unsupported:board" ]] || fail 'a T6040 board the driver has not been tried on is unsupported'
j616s
printf '%s\0' apple,j773s apple,t6040 apple,arm-platform >"$tree/compatible"
[[ $(eligibility) == "unsupported:board" ]] || fail 'an unlisted board whose sensor sits at the root is unsupported too' "$(eligibility)"
j616s
echo ready >"$fixture/activation"
container=$work/factory/j616s-isc.img
out=$(run touchid-enable 2>&1) || fail 'an M4 Pro turns on' "$out"
for file in cal:mesacal-j616s.bin key:msrk-j616s.bin; do
  installed=$fixture/firmware/updates/apple/${file#*:}
  cmp -s "$installed" "$work/factory/j616s-${file%%:*}.bin" && [[ $(stat -c %a "$installed") == 600 && ! -e $installed.new ]] ||
    fail "the M4 Pro's ${file#*:} is rebuilt from its factory records, root-only" "$out"
done
! grep -Fxq calibration "$fixture/calls" || fail "the M4 Pro's calibration is resealed, never carved"
j616s
cp "$work/factory/j616s-other-chip.tar.gz" "$fixture/esp/asahi/all_firmware.tar.gz"
container=$work/factory/j616s-isc.img
! out=$(run touchid-enable 2>&1) && [[ $out == *"is not an M4 Pro MacBook Pro's"* && ! -e $fixture/etc/touchid-on ]] &&
  [[ -z $(find "$fixture/firmware" -name '*j616s*') ]] ||
  fail "records sealed for another SoC give an M4 Pro nothing, and it says why" "$out"
# A calibration rebuilt by a run whose key then can't be read goes with it.
j616s
container=$work/factory/j616s-no-key-isc.img
! out=$(run touchid-enable 2>&1) && [[ $out == *"sensor key could not be read"* && ! -e $fixture/etc/touchid-on ]] &&
  [[ -z $(find "$fixture/firmware" -name '*j616s*') ]] ||
  fail "an M4 Pro whose key can't be read keeps no calibration rebuilt for it" "$out$(find "$fixture/firmware" -name '*j616s*')"
unset container
printf 'apple/mesacal-j616s.bin\0../../etc/shadow\0' >"$tree/spi@429108000/fingerprint@0/firmware-name"
! out=$(run touchid-enable 2>&1) && [[ $out == *"unexpected firmware file"* ]] || fail 'a firmware name outside apple/ is refused' "$out"
mkdir -p "$fixture/firmware/updates/apple" "$fixture/etc"
cp "$work/factory/j616s-key.bin" "$fixture/firmware/updates/apple/msrk-j616s.bin"
cp "$work/factory/j616s-cal.bin" "$fixture/firmware/updates/apple/mesacal-j616s.bin"
printf partial >"$fixture/firmware/updates/apple/mesacal-j616s.bin.new"
touch "$fixture/etc/touchid-on"
PATH="$fixture/bin:$PATH" "$entry/disable-fingerprint" >/dev/null 2>&1 &&
  [[ -z $(find "$fixture/firmware" -name '*j616s*') && ! -e $fixture/etc/touchid-on ]] ||
  fail "turning it off deletes an M4 Pro's sensor key and the calibration rebuilt with it"
pass 'the 16-inch M4 Pro rebuilds its calibration and sensor key from its own factory records'

# The 14-inch M4 Pro: the 16-inch's sensor, wiring and SoC (T6040), with its
# own board's file names.
j614s() {
  j616s
  printf '%s\0' apple,j614s apple,t6040 apple,arm-platform >"$tree/compatible"
  printf 'apple/mesacal-j614s.bin\0apple/msrk-j614s.bin\0' >"$tree/spi@429108000/fingerprint@0/firmware-name"
}
j614s
touch "$fixture/sep-bio"
run touchid-kernel-ready activate && run touchid-kernel-ready reader ||
  fail 'the 14-inch M4 Pro can activate Touch ID and start fprintd with the reader present'
[[ $(eligibility) == "available" ]] || fail 'a 14-inch M4 Pro with its factory records on the ESP is available' "$(eligibility)"
rm "$fixture/esp/asahi/all_firmware.tar.gz"
[[ $(eligibility) == "unsupported:no-calibration" ]] || fail "a 14-inch M4 Pro without its factory records can't rebuild its calibration"
mkdir -p "$fixture/firmware/updates/apple"
cp "$work/factory/j616s-cal.bin" "$fixture/firmware/updates/apple/mesacal-j614s.bin"
[[ $(eligibility) == "unsupported:no-root-key" ]] || fail "a 14-inch M4 Pro with a calibration but no records can't rebuild its sensor key"
j614s
printf '%s\0' apple,j614s apple,t6041 apple,arm-platform >"$tree/compatible"
[[ $(eligibility) == "unsupported:board" ]] || fail 'a J614s on any SoC but the T6040 is unsupported' "$(eligibility)"
j614s
echo ready >"$fixture/activation"
container=$work/factory/j616s-isc.img
out=$(run touchid-enable 2>&1) || fail 'a 14-inch M4 Pro turns on' "$out"
for file in cal:mesacal-j614s.bin key:msrk-j614s.bin; do
  installed=$fixture/firmware/updates/apple/${file#*:}
  cmp -s "$installed" "$work/factory/j616s-${file%%:*}.bin" && [[ $(stat -c %a "$installed") == 600 ]] ||
    fail "the 14-inch M4 Pro's ${file#*:} is rebuilt from its factory records, root-only" "$out"
done
unset container
mkdir -p "$fixture/etc" && touch "$fixture/etc/touchid-on"
PATH="$fixture/bin:$PATH" "$entry/disable-fingerprint" >/dev/null 2>&1 &&
  [[ -z $(find "$fixture/firmware" -name '*j614s*') && ! -e $fixture/etc/touchid-on ]] ||
  fail "turning it off deletes a 14-inch M4 Pro's sensor key and calibration"
pass 'the 14-inch M4 Pro rebuilds its calibration and sensor key from its own factory records'

# The 16-inch M4 Max: the M4 Pro's sensor, wiring and enclave profile on its
# own SoC (T6041), so its records are sealed for 00006041.
j616c() {
  machine apple,j616c apple,t6041 apple,arm-platform
  rm -rf "$tree/soc" "$fixture/firmware/updates" "$fixture/etc/touchid-on"
  mkdir -p "$tree/spi@429108000/fingerprint@0" "$fixture/esp/asahi"
  printf 'apple,mesa-fingerprint\0' >"$tree/spi@429108000/fingerprint@0/compatible"
  printf 'okay\0' >"$tree/spi@429108000/fingerprint@0/status"
  printf 'apple/mesacal-j616c.bin\0apple/msrk-j616c.bin\0' >"$tree/spi@429108000/fingerprint@0/firmware-name"
  cp "$work/factory/j616c.tar.gz" "$fixture/esp/asahi/all_firmware.tar.gz"
}
j616c
[[ $(eligibility) == "available" ]] || fail 'an M4 Max with its factory records on the ESP is available' "$(eligibility)"
rm "$fixture/esp/asahi/all_firmware.tar.gz"
[[ $(eligibility) == "unsupported:no-calibration" ]] || fail "an M4 Max without its factory records can't rebuild its calibration"
mkdir -p "$fixture/firmware/updates/apple"
cp "$work/factory/j616c-cal.bin" "$fixture/firmware/updates/apple/mesacal-j616c.bin"
[[ $(eligibility) == "unsupported:no-root-key" ]] || fail "an M4 Max with a calibration but no records can't rebuild its sensor key"
machine apple,j614c apple,t6041 apple,arm-platform
[[ $(eligibility) == "unsupported:board" ]] || fail 'the 14-inch M4 Max, not yet tried, is unsupported'
machine apple,j616s apple,t6041 apple,arm-platform
[[ $(eligibility) == "unsupported:board" ]] || fail 'a board admitted on another SoC is not admitted on T6041'
j616c
echo ready >"$fixture/activation"
container=$work/factory/j616c-isc.img
out=$(run touchid-enable 2>&1) || fail 'an M4 Max turns on' "$out"
for file in cal:mesacal-j616c.bin key:msrk-j616c.bin; do
  installed=$fixture/firmware/updates/apple/${file#*:}
  cmp -s "$installed" "$work/factory/j616c-${file%%:*}.bin" && [[ $(stat -c %a "$installed") == 600 && ! -e $installed.new ]] ||
    fail "the M4 Max's ${file#*:} is rebuilt from its factory records, root-only" "$out"
done
! grep -Fxq calibration "$fixture/calls" || fail "the M4 Max's calibration is resealed, never carved"
grep -Fxq 'options apple_sep xart_writes=1 provision_keybag=1 xart_guard=1' "$fixture/options-at-load" ||
  fail "the M4 Max's driver loads with the xART guard on, as Touch ID was tried there"
j616c
cp "$work/factory/j616c-other-chip.tar.gz" "$fixture/esp/asahi/all_firmware.tar.gz"
container=$work/factory/j616c-isc.img
! out=$(run touchid-enable 2>&1) && [[ $out == *"is not an M4 Max MacBook Pro's"* && ! -e $fixture/etc/touchid-on ]] &&
  [[ -z $(find "$fixture/firmware" -name '*j616c*') ]] ||
  fail "records sealed for the M4 Pro give an M4 Max nothing, and it says why" "$out"
unset container
mkdir -p "$fixture/firmware/updates/apple" "$fixture/etc"
cp "$work/factory/j616c-key.bin" "$fixture/firmware/updates/apple/msrk-j616c.bin"
cp "$work/factory/j616c-cal.bin" "$fixture/firmware/updates/apple/mesacal-j616c.bin"
touch "$fixture/etc/touchid-on"
PATH="$fixture/bin:$PATH" "$entry/disable-fingerprint" >/dev/null 2>&1 &&
  [[ ! -e $fixture/firmware/updates/apple/msrk-j616c.bin && ! -e $fixture/firmware/updates/apple/mesacal-j616c.bin &&
    ! -e $fixture/etc/touchid-on ]] ||
  fail "turning it off deletes an M4 Max's sensor key and calibration"
pass 'the 16-inch M4 Max rebuilds its calibration and sensor key from its own factory records'

# Post-aurora-silicon/linux#2591 kernels (Linux 7.3+): apple_sep removed
# xart_writes and provision_keybag and writes by default; only xart_guard stays.
printf 'xart_guard:Guard xART records (i8)\nkeystore_only:Initrd attach (byte)\n' >"$work/sep-parms-73"
export SEP_PARMS_FILE="$work/sep-parms-73"

# A driver loaded for sleep or initrd unlock has no reader, even on a kernel
# that needs no options for a full attach. A stale status must not activate.
for keystore_mode in 1 2; do
  neo
  mkdir -p "$fixture/module/parameters"
  echo "$keystore_mode" >"$fixture/module/parameters/keystore_only"
  touch "$fixture/no-node" "$fixture/no-keybag"
  echo ready >"$fixture/run/touchid"
  ! out=$(run touchid-enable 2>&1) && [[ $out == *"turns on when this Mac restarts"* &&
    -e $fixture/etc/touchid-on && ! -e $fixture/etc/modprobe.conf && ! -e $fixture/run/touchid-loaded ]] &&
    ! grep -Eq '^(sleep|systemctl|modprobe)' "$fixture/calls" ||
    fail "a keystore-only ($keystore_mode) attach keeps consent and asks for a restart without waiting or activating" "$out"
done

# Once a full attach has published the reader, the initial module parameter
# alone must not suppress activation.
touch "$fixture/sep-bio" "$fixture/keybag"
echo ready >"$fixture/activation"
run touchid-enable >/dev/null 2>&1 && grep -q '^systemctl start omarchy-mac-touchid-activate.service' "$fixture/calls" ||
  fail 'an existing reader can activate after a keystore-only start'
pass 'a keystore-only start defers Touch ID setup only while the reader is absent'

# Non-J616c Mac on 7.3+: touchid-enable writes no modprobe options file.
machine apple,j414c apple,t6021 apple,arm-platform
echo ready >"$fixture/activation"
out=$(run touchid-enable 2>&1) || fail 'an M2 Max turns on on a 7.3+ kernel without xart_writes' "$out"
[[ ! -e $fixture/etc/modprobe.conf ]] ||
  fail 'a non-J616c Mac on a 7.3+ kernel writes no stale apple_sep modprobe file' "$(cat "$fixture/etc/modprobe.conf")"

# J616c on 7.3+: touchid-enable writes only xart_guard=1 (no xart_writes/provision_keybag).
j616c
echo ready >"$fixture/activation"
container=$work/factory/j616c-isc.img
out=$(run touchid-enable 2>&1) || fail 'an M4 Max turns on on a 7.3+ kernel without xart_writes' "$out"
grep -Fxq 'options apple_sep xart_guard=1' "$fixture/options-at-load" &&
  ! grep -Eq 'xart_writes|provision_keybag' "$fixture/etc/modprobe.conf" ||
  fail 'an M4 Max on a 7.3+ kernel sets only xart_guard=1' "$(cat "$fixture/etc/modprobe.conf")"
unset container

# Upgrading an already-agreed Mac reconciles stale managed options without
# touching owner-edited files or symlinks.
j616c
mkdir -p "$fixture/etc"
touch "$fixture/etc/touchid-on"
printf '%s\n%s\n' \
  "# The owner turned on Touch ID; omarchy-mac's disable-fingerprint removes this." \
  "options apple_sep xart_writes=1 provision_keybag=1 xart_guard=1" >"$fixture/etc/modprobe.conf"
ask ready '' && grep -Fxq 'options apple_sep xart_guard=1' "$fixture/etc/modprobe.conf" &&
  ! grep -Eq 'xart_writes|provision_keybag' "$fixture/etc/modprobe.conf" ||
  fail 'syncing a stale M4 Max managed file drops xart_writes and provision_keybag while keeping xart_guard=1' "$(cat "$fixture/etc/modprobe.conf")"

machine apple,j414c apple,t6021 apple,arm-platform
mkdir -p "$fixture/etc"
touch "$fixture/etc/touchid-on"
printf '%s\n%s\n' \
  "# The owner turned on Touch ID; omarchy-mac's disable-fingerprint removes this." \
  "options apple_sep xart_writes=1 provision_keybag=1" >"$fixture/etc/modprobe.conf"
ask ready '' && [[ ! -e $fixture/etc/modprobe.conf ]] ||
  fail 'syncing a stale non-J616c managed file removes it on a 7.3+ kernel' "$(cat "$fixture/etc/modprobe.conf" 2>&1)"

printf 'options apple_sep xart_guard=2\n' >"$fixture/etc/modprobe.conf"
ask ready '' && [[ $(<"$fixture/etc/modprobe.conf") == "options apple_sep xart_guard=2" ]] ||
  fail 'syncing never overwrites an owner-edited omarchy-mac-touchid.conf' "$(cat "$fixture/etc/modprobe.conf")"

rm -f "$fixture/etc/modprobe.conf"
ln -s /dev/null "$fixture/etc/modprobe.conf"
ask ready '' && [[ -L $fixture/etc/modprobe.conf && $(readlink "$fixture/etc/modprobe.conf") == "/dev/null" ]] ||
  fail 'syncing never replaces an owner symlink at omarchy-mac-touchid.conf'
unset SEP_PARMS_FILE
pass 'post-#2591 Linux 7.3+ kernels emit only supported apple_sep parameters and reconcile stale managed files'

# Live-root touchid-options --sync inspects installed package-owned kernel
# modules under /usr/lib/modules rather than the running kernel (uname -r),
# excludes unowned kernel-modules-hook saved trees, and serializes under touchid.lock.
cp "$fixture/bin/modinfo" "$work/modinfo.orig"
cat >"$fixture/bin/modinfo" <<'STUB'
#!/bin/sh
mod=""
for arg in "$@"; do
  mod="$arg"
done
case "$mod" in
  *6.19.0-pre2591*)
    printf 'xart_writes:Allow shared xART writes (u8)\nprovision_keybag:Create keybag (u8)\nxart_guard:Guard xART records (i8)\n'
    ;;
  *7.3.0-post2591*)
    printf 'xart_guard:Guard xART records (i8)\nkeystore_only:Initrd attach (byte)\n'
    ;;
  apple_sep)
    if [ -n "${RUNNING_PARMS_FILE:-}" ] && [ -r "$RUNNING_PARMS_FILE" ]; then
      cat "$RUNNING_PARMS_FILE"
    else
      exit 1
    fi
    ;;
  *)
    exit 1
    ;;
esac
STUB
cat >"$fixture/bin/pacman" <<'STUB'
#!/bin/sh
mod=""
for arg in "$@"; do
  mod="$arg"
done
case "$mod" in
  *"$PACMAN_OWNED"*) [ -n "${PACMAN_OWNED:-}" ] ;;
  *) exit 1 ;;
esac
STUB
chmod +x "$fixture/bin/modinfo" "$fixture/bin/pacman"

old_sep="$fixture/modules/6.19.0-pre2591/kernel/drivers/soc/apple/apple_sep.ko.zst"
new_sep="$fixture/modules/7.3.0-post2591/kernel/drivers/soc/apple/apple_sep.ko.zst"
mkdir -p "${old_sep%/*}" "${new_sep%/*}" "$fixture/pacman-local" "$fixture/etc" "$fixture/run"
touch "$old_sep" "$new_sep"

# Upgrade across #2591: running kernel still has xart_writes/provision_keybag
# and kernel-modules-hook saved 6.19.0-pre2591 (unowned), while 7.3.0-post2591 is owned.
printf 'xart_writes:u8\nprovision_keybag:u8\nxart_guard:i8\n' >"$work/running-old"
j616c
mkdir -p "$fixture/etc" "$fixture/run"
touch "$fixture/etc/touchid-on"
printf '%s\n%s\n' \
  "# The owner turned on Touch ID; omarchy-mac's disable-fingerprint removes this." \
  "options apple_sep xart_writes=1 provision_keybag=1 xart_guard=1" >"$fixture/etc/modprobe.conf"
RUNNING_PARMS_FILE="$work/running-old" PACMAN_OWNED="7.3.0-post2591" run touchid-options --sync
grep -Fxq 'options apple_sep xart_guard=1' "$fixture/etc/modprobe.conf" &&
  ! grep -Eq 'xart_writes|provision_keybag' "$fixture/etc/modprobe.conf" &&
  [[ ! -e $fixture/etc/modprobe.conf.new ]] ||
  fail 'upgrade sync inspects the installed package-owned kernel and drops stale options' "$(cat "$fixture/etc/modprobe.conf")"

# Downgrade to pre-#2591: running kernel is 7.3+ (no xart_writes/provision_keybag),
# installed package-owned kernel is 6.19.0-pre2591 -> restores required options.
printf 'xart_guard:i8\n' >"$work/running-new"
RUNNING_PARMS_FILE="$work/running-new" PACMAN_OWNED="6.19.0-pre2591" run touchid-options --sync
grep -Fxq 'options apple_sep xart_writes=1 provision_keybag=1 xart_guard=1' "$fixture/etc/modprobe.conf" ||
  fail 'downgrade sync inspects the installed package-owned kernel and restores pre-#2591 options' "$(cat "$fixture/etc/modprobe.conf")"

# Unlocked sync serializes under touchid.lock: while another process holds the
# lock, a zero-wait sync fails rather than racing; if the lock holder disables
# Touch ID and removes touchid-on, a waiting sync does not recreate the options.
exec {held_fd}>>"$fixture/run/touchid.lock"
flock -x "$held_fd"
! OMARCHY_MAC_TOUCHID_LOCK_WAIT=0 PACMAN_OWNED="6.19.0-pre2591" run touchid-options --sync 2>/dev/null ||
  fail 'unlocked touchid-options --sync respects touchid.lock'

# Release the lock only after removing agreement and options; a waiting sync
# must re-check touchid-on under the lock and leave modprobe.conf absent.
(
  exec {held_fd}>&-
  PACMAN_OWNED="6.19.0-pre2591" run touchid-options --sync
) &
sync_pid=$!
rm -f "$fixture/etc/touchid-on" "$fixture/etc/modprobe.conf"
exec {held_fd}>&-
wait "$sync_pid"
[[ ! -e $fixture/etc/modprobe.conf ]] ||
  fail 'a sync queued behind disable-fingerprint does not recreate omarchy-mac-touchid.conf'

# After upgrading across #2591, touchid-enable writes the installed kernel's
# options for reboot and loads the running kernel via a temporary -C modprobe.d
# directory (never modprobe argv, so /proc/cmdline overrides still win).
machine apple,j414c apple,t6021 apple,arm-platform
echo ready >"$fixture/activation"
out=$(RUNNING_PARMS_FILE="$work/running-old" PACMAN_OWNED="7.3.0-post2591" run touchid-enable 2>&1) ||
  fail 'touchid-enable activates on an older running kernel after upgrading to 7.3+' "$out"
[[ ! -e $fixture/etc/modprobe.conf ]] &&
  grep -Fxq 'options apple_sep xart_writes=1 provision_keybag=1' "$fixture/options-at-load" &&
  grep -Eq '^modprobe -C .+ -C /etc/modprobe\.d -C /run/modprobe\.d -C /usr/local/lib/modprobe\.d -C /usr/lib/modprobe\.d apple-sep$' "$fixture/calls" &&
  ! grep -Fq 'xart_writes=1' "$fixture/calls" &&
  [[ -z $(find "$fixture/run" -name '.touchid-modprobe.*') ]] ||
  fail 'touchid-enable keeps modprobe.conf clean for installed 7.3+ and passes running-kernel options via repeated -C rather than argv' "$(cat "$fixture/calls"; cat "$fixture/options-at-load" 2>&1)"

machine apple,j414c apple,t6021 apple,arm-platform
mkdir -p "$fixture/module"
echo not-ready >"$fixture/activation"
! out=$(RUNNING_PARMS_FILE="$work/running-old" PACMAN_OWNED="7.3.0-post2591" run touchid-enable 2>&1) &&
  [[ -e $fixture/etc/touchid-on && ! -e $fixture/etc/modprobe.conf && $out == *"turns on when this Mac restarts"* ]] ||
  fail 'a read-only preloaded driver on an older running kernel preserves the agreement for restart even after upgrading to 7.3+' "$out"
echo ready >"$fixture/activation"

# Administrator-edited Touch ID options (including trailing text without newline)
# survive --sync, first enrollment (disk + modprobe), rollback, and disable.
machine apple,j414c apple,t6021 apple,arm-platform
mkdir -p "$fixture/etc"
printf '%s\n%s\n%s' \
  "# The owner turned on Touch ID; omarchy-mac's disable-fingerprint removes this." \
  "options apple_sep xart_writes=1 provision_keybag=1" \
  "options apple_sep xart_guard=0" >"$fixture/etc/modprobe.conf"
touch "$fixture/etc/touchid-on"
RUNNING_PARMS_FILE="$work/running-new" PACMAN_OWNED="7.3.0-post2591" run touchid-options --sync
grep -Fq 'xart_guard=0' "$fixture/etc/modprobe.conf" ||
  fail 'touchid-options --sync preserves an extra line without trailing newline'
rm -f "$fixture/etc/touchid-on"
echo ready >"$fixture/activation"
RUNNING_PARMS_FILE="$work/running-old" PACMAN_OWNED="7.3.0-post2591" run touchid-enable >/dev/null 2>&1 ||
  fail 'first enrollment succeeds while respecting administrator modprobe.conf'
grep -Fxq 'modprobe apple-sep' "$fixture/calls" &&
  ! grep -Fq 'xart_writes=1' "$fixture/calls" ||
  fail 'first enrollment does not override administrator modprobe.conf on modprobe' "$(cat "$fixture/calls")"
PATH="$fixture/bin:$PATH" "$entry/disable-fingerprint" >"$fixture/out" 2>&1
[[ ! -e $fixture/etc/touchid-on && -f $fixture/etc/modprobe.conf ]] &&
  grep -Fq 'xart_guard=0' "$fixture/etc/modprobe.conf" &&
  grep -Fq "$fixture/etc/modprobe.conf" "$fixture/out" ||
  fail 'disable-fingerprint preserves an administrator-edited modprobe.conf and names it in its output' "$(cat "$fixture/out")"
echo failed >"$fixture/activation"
! RUNNING_PARMS_FILE="$work/running-old" PACMAN_OWNED="6.19.0-pre2591" run touchid-enable 2>/dev/null &&
  [[ ! -e $fixture/etc/touchid-on && -f $fixture/etc/modprobe.conf ]] &&
  grep -Fq 'xart_guard=0' "$fixture/etc/modprobe.conf" ||
  fail 'first enrollment preserves and never unlinks an administrator modprobe.conf on rollback'
rm -f "$fixture/etc/modprobe.conf"
ln -s /dev/null "$fixture/etc/modprobe.conf"
echo ready >"$fixture/activation"
: >"$fixture/calls"
RUNNING_PARMS_FILE="$work/running-old" PACMAN_OWNED="7.3.0-post2591" run touchid-enable >/dev/null 2>&1
grep -Fxq 'modprobe apple-sep' "$fixture/calls" &&
  ! grep -Fq 'xart_writes=1' "$fixture/calls" ||
  fail 'first enrollment respects a /dev/null modprobe.conf mask' "$(cat "$fixture/calls")"
PATH="$fixture/bin:$PATH" "$entry/disable-fingerprint" >"$fixture/out" 2>&1
[[ ! -e $fixture/etc/touchid-on && -L $fixture/etc/modprobe.conf && $fixture/etc/modprobe.conf -ef /dev/null ]] &&
  ! grep -Fq "$fixture/etc/modprobe.conf" "$fixture/out" ||
  fail 'enable-disable cycle preserves an administrator /dev/null modprobe.conf mask without warning' "$(cat "$fixture/out")"
# Relative /dev/null symlinks are also treated as masks and produce no warning.
rm -f "$fixture/etc/modprobe.conf"
rel_null=$(python3 -c 'import os, sys; print(os.path.relpath("/dev/null", sys.argv[1]))' "$fixture/etc")
ln -s "$rel_null" "$fixture/etc/modprobe.conf"
touch "$fixture/etc/touchid-on"
PATH="$fixture/bin:$PATH" "$entry/disable-fingerprint" >"$fixture/out" 2>&1
[[ ! -e $fixture/etc/touchid-on && -L $fixture/etc/modprobe.conf && $fixture/etc/modprobe.conf -ef /dev/null ]] &&
  ! grep -Fq "$fixture/etc/modprobe.conf" "$fixture/out" ||
  fail 'disable-fingerprint stays quiet for a relative /dev/null mask' "$(cat "$fixture/out")"
rm -f "$fixture/etc/modprobe.conf"
echo ready >"$fixture/activation"

# Orphaned package-managed options without /etc/omarchy-mac/touchid-on are cleaned
# up by touchid-options --sync (even if module probing fails) and by touchid-enable
# on both early and late failures, while owner-edited files remain untouched.
machine apple,j414c apple,t6021 apple,arm-platform
mkdir -p "$fixture/etc"
printf '%s\n%s\n' \
  "# The owner turned on Touch ID; omarchy-mac's disable-fingerprint removes this." \
  "options apple_sep xart_writes=1 provision_keybag=1" >"$fixture/etc/modprobe.conf"
RUNNING_PARMS_FILE="$work/running-old" PACMAN_OWNED="6.19.0-pre2591" run touchid-options --sync
[[ ! -e $fixture/etc/modprobe.conf ]] ||
  fail 'touchid-options --sync removes an orphaned managed options file when touchid-on is missing' "$(cat "$fixture/etc/modprobe.conf")"

printf '%s\n%s\n' \
  "# The owner turned on Touch ID; omarchy-mac's disable-fingerprint removes this." \
  "options apple_sep xart_writes=1 provision_keybag=1" >"$fixture/etc/modprobe.conf"
! OMARCHY_MAC_TOUCHID_MODULES_DIR="$fixture/no-such-modules" RUNNING_PARMS_FILE="$work/no-such-running" run touchid-options --print >/dev/null 2>&1 ||
  fail 'the unprobed fixture genuinely cannot probe apple_sep parameters'
OMARCHY_MAC_TOUCHID_MODULES_DIR="$fixture/no-such-modules" RUNNING_PARMS_FILE="$work/no-such-running" run touchid-options --sync
[[ ! -e $fixture/etc/modprobe.conf ]] ||
  fail 'touchid-options --sync removes an orphaned managed options file even when modules cannot be probed'

printf 'options apple_sep xart_writes=1\n' >"$fixture/etc/modprobe.conf"
RUNNING_PARMS_FILE="$work/running-old" PACMAN_OWNED="6.19.0-pre2591" run touchid-options --sync
[[ $(<"$fixture/etc/modprobe.conf") == "options apple_sep xart_writes=1" ]] ||
  fail 'touchid-options --sync preserves an owner-edited options file when touchid-on is missing'

# Early failure before agreement creation (unsupported board) still cleans up
# an orphaned managed file under the lock while preserving owner-edited files.
machine apple,j314s apple,t6000 apple,arm-platform
mkdir -p "$fixture/etc"
printf '%s\n%s\n' \
  "# The owner turned on Touch ID; omarchy-mac's disable-fingerprint removes this." \
  "options apple_sep xart_writes=1 provision_keybag=1" >"$fixture/etc/modprobe.conf"
! RUNNING_PARMS_FILE="$work/running-old" PACMAN_OWNED="6.19.0-pre2591" run touchid-enable 2>/dev/null &&
  [[ ! -e $fixture/etc/touchid-on && ! -e $fixture/etc/modprobe.conf ]] ||
  fail 'touchid-enable fail() before agreement creation cleans up an orphaned managed options file'
printf 'options apple_sep xart_writes=1\n' >"$fixture/etc/modprobe.conf"
! RUNNING_PARMS_FILE="$work/running-old" PACMAN_OWNED="6.19.0-pre2591" run touchid-enable 2>/dev/null &&
  [[ ! -e $fixture/etc/touchid-on && $(<"$fixture/etc/modprobe.conf") == "options apple_sep xart_writes=1" ]] ||
  fail 'touchid-enable fail() before agreement creation preserves an owner-edited options file'

machine apple,j414c apple,t6021 apple,arm-platform
mkdir -p "$fixture/etc"
printf '%s\n%s\n' \
  "# The owner turned on Touch ID; omarchy-mac's disable-fingerprint removes this." \
  "options apple_sep xart_writes=1 provision_keybag=1" >"$fixture/etc/modprobe.conf"
echo not-ready >"$fixture/activation"
! RUNNING_PARMS_FILE="$work/running-old" PACMAN_OWNED="6.19.0-pre2591" run touchid-enable 2>/dev/null &&
  [[ ! -e $fixture/etc/touchid-on && ! -e $fixture/etc/modprobe.conf ]] ||
  fail 'touchid-enable fail() after activation failure cleans up a pre-existing orphaned managed options file'

# Downgrade across #2591 without rebooting (running 7.3+ kernel, installed pre-#2591
# kernel): modprobe reads a -C override dir shadowing omarchy-mac-touchid.conf
# BEFORE future-boot options are written to /etc/modprobe.d, so neither our load
# nor a concurrent ordinary modprobe sees unsupported xart_writes/provision_keybag.
machine apple,j414c apple,t6021 apple,arm-platform
echo ready >"$fixture/activation"
out=$(RUNNING_PARMS_FILE="$work/running-new" PACMAN_OWNED="6.19.0-pre2591" run touchid-enable 2>&1) ||
  fail 'touchid-enable activates on a running 7.3+ kernel after downgrading to pre-#2591' "$out"
[[ ! -e $fixture/options-at-load && ! -e $fixture/etc-options-at-load ]] &&
  grep -Eq '^modprobe -C .+ -C /etc/modprobe\.d -C /run/modprobe\.d -C /usr/local/lib/modprobe\.d -C /usr/lib/modprobe\.d apple-sep$' "$fixture/calls" &&
  ! grep -Fq 'xart_writes=1' "$fixture/calls" &&
  grep -Fxq 'options apple_sep xart_writes=1 provision_keybag=1' "$fixture/etc/modprobe.conf" &&
  [[ -z $(find "$fixture/run" -name '.touchid-modprobe.*') ]] ||
  fail 'downgrade activation keeps unsupported options out of both private and global modprobe.d during load while writing them for next boot' "$(cat "$fixture/calls"; cat "$fixture/options-at-load" "$fixture/etc-options-at-load" 2>&1)"

j616c
echo ready >"$fixture/activation"
container=$work/factory/j616c-isc.img
out=$(RUNNING_PARMS_FILE="$work/running-new" PACMAN_OWNED="6.19.0-pre2591" run touchid-enable 2>&1) ||
  fail 'M4 Max touchid-enable activates on a running 7.3+ kernel after downgrading to pre-#2591' "$out"
grep -Fxq 'options apple_sep xart_guard=1' "$fixture/options-at-load" &&
  [[ ! -e $fixture/etc-options-at-load ]] &&
  ! grep -Eq 'xart_writes|provision_keybag' "$fixture/options-at-load" &&
  grep -Eq '^modprobe -C .+ -C /etc/modprobe\.d -C /run/modprobe\.d -C /usr/local/lib/modprobe\.d -C /usr/lib/modprobe\.d apple-sep$' "$fixture/calls" &&
  ! grep -Fq 'xart_guard=1' "$fixture/calls" &&
  grep -Fxq 'options apple_sep xart_writes=1 provision_keybag=1 xart_guard=1' "$fixture/etc/modprobe.conf" ||
  fail 'M4 Max downgrade activation loads only xart_guard=1 via -C before writing full options for next boot' "$(cat "$fixture/calls"; cat "$fixture/options-at-load" 2>&1)"
unset container

machine apple,j414c apple,t6021 apple,arm-platform
echo not-ready >"$fixture/activation"
! RUNNING_PARMS_FILE="$work/running-new" PACMAN_OWNED="6.19.0-pre2591" run touchid-enable 2>/dev/null &&
  [[ ! -e $fixture/etc/touchid-on && ! -e $fixture/etc/modprobe.conf ]] ||
  fail 'downgrade activation failure cleans up both agreement and future-boot options'

# Independent probe handling:
# 1. Unreadable installed .ko with a loaded newer driver exposing running sysfs
#    parameters must NOT fall back to running sysfs and delete valid next-boot options.
broken_sep="$fixture/broken-modules/8.0.0-broken/kernel/drivers/soc/apple/apple_sep.ko.zst"
mkdir -p "${broken_sep%/*}"
touch "$broken_sep"
machine apple,j414c apple,t6021 apple,arm-platform
mkdir -p "$fixture/etc" "$fixture/module/parameters"
touch "$fixture/etc/touchid-on" "$fixture/module/parameters/keystore_only"
printf '%s\n%s\n' \
  "# The owner turned on Touch ID; omarchy-mac's disable-fingerprint removes this." \
  "options apple_sep xart_writes=1 provision_keybag=1" >"$fixture/etc/modprobe.conf"
! OMARCHY_MAC_TOUCHID_MODULES_DIR="$fixture/broken-modules" RUNNING_PARMS_FILE="$work/running-new" run touchid-options --print >/dev/null 2>&1 ||
  fail 'unreadable installed .ko does not fall back to running sysfs parameters'
OMARCHY_MAC_TOUCHID_MODULES_DIR="$fixture/broken-modules" RUNNING_PARMS_FILE="$work/running-new" run touchid-options --write
grep -Fxq 'options apple_sep xart_writes=1 provision_keybag=1' "$fixture/etc/modprobe.conf" ||
  fail 'failed installed probe preserves existing managed next-boot options even when running sysfs exists'

# 2. Running kernel probed, installed kernel module unreadable -> still loads running options via -C.
machine apple,j414c apple,t6021 apple,arm-platform
echo ready >"$fixture/activation"
out=$(OMARCHY_MAC_TOUCHID_MODULES_DIR="$fixture/broken-modules" RUNNING_PARMS_FILE="$work/running-old" run touchid-enable 2>&1) ||
  fail 'touchid-enable activates with known running options when installed modules cannot be probed' "$out"
[[ ! -e $fixture/etc/modprobe.conf ]] &&
  grep -Fxq 'options apple_sep xart_writes=1 provision_keybag=1' "$fixture/options-at-load" &&
  grep -Eq '^modprobe -C .+ -C /etc/modprobe\.d ' "$fixture/calls" ||
  fail 'known running options are still loaded via -C when installed module probe fails' "$(cat "$fixture/calls"; cat "$fixture/options-at-load" 2>&1)"

# 3. Running kernel unprobed, installed kernel probed -> writes future-boot options after load,
#    and shadows managed options during load rather than feeding unverified options to running kernel.
machine apple,j414c apple,t6021 apple,arm-platform
echo ready >"$fixture/activation"
out=$(RUNNING_PARMS_FILE="$work/no-such-running" PACMAN_OWNED="6.19.0-pre2591" run touchid-enable 2>&1) ||
  fail 'touchid-enable activates cleanly when running module cannot be probed' "$out"
[[ ! -e $fixture/options-at-load && ! -e $fixture/etc-options-at-load ]] &&
  grep -Eq '^modprobe -C .+ -C /etc/modprobe\.d ' "$fixture/calls" &&
  grep -Fxq 'options apple_sep xart_writes=1 provision_keybag=1' "$fixture/etc/modprobe.conf" ||
  fail 'unknown running kernel does not receive unverified installed options while future-boot options are saved' "$(cat "$fixture/calls"; cat "$fixture/options-at-load" 2>&1)"

# 4. Both probes fail while an earlier managed file exists -> shadows the unverified
#    managed file during modprobe and keeps the existing file intact on disk.
machine apple,j414c apple,t6021 apple,arm-platform
mkdir -p "$fixture/etc"
touch "$fixture/etc/touchid-on"
printf '%s\n%s\n' \
  "# The owner turned on Touch ID; omarchy-mac's disable-fingerprint removes this." \
  "options apple_sep xart_writes=1 provision_keybag=1" >"$fixture/etc/modprobe.conf"
echo ready >"$fixture/activation"
out=$(OMARCHY_MAC_TOUCHID_MODULES_DIR="$fixture/broken-modules" RUNNING_PARMS_FILE="$work/no-such-running" run touchid-enable 2>&1) ||
  fail 'touchid-enable succeeds when both probes fail with an existing managed file' "$out"
[[ ! -e $fixture/options-at-load ]] &&
  grep -Eq '^modprobe -C .+ -C /etc/modprobe\.d ' "$fixture/calls" &&
  grep -Fxq 'options apple_sep xart_writes=1 provision_keybag=1' "$fixture/etc/modprobe.conf" ||
  fail 'when both probes fail, an existing managed file is shadowed during load and preserved on disk' "$(cat "$fixture/calls"; cat "$fixture/options-at-load" 2>&1)"
rm -rf "$fixture/broken-modules"

# Rollback rechecks managed ownership even after this run created modprobe.conf,
# so a concurrent owner replacement at the load boundary is never deleted.
machine apple,j414c apple,t6021 apple,arm-platform
touch "$fixture/owner-edit-at-load" "$fixture/modprobe-fails"
! RUNNING_PARMS_FILE="$work/running-old" PACMAN_OWNED="6.19.0-pre2591" run touchid-enable 2>/dev/null &&
  [[ ! -e $fixture/etc/touchid-on && $(<"$fixture/etc/modprobe.conf") == "options apple_sep xart_writes=0" ]] ||
  fail 'rollback preserves a concurrent administrator edit made after options creation'
rm -f "$fixture/owner-edit-at-load" "$fixture/modprobe-fails"

# A failed options write before modprobe must not leave touchid-loaded behind;
# otherwise a retry with a preloaded read-only driver loses consent on restart.
machine apple,j414c apple,t6021 apple,arm-platform
mkdir -p "$fixture/module"
echo not-ready >"$fixture/activation"
printf '#!/bin/sh\nexit 1\n' >"$fixture/bin/mktemp"
chmod +x "$fixture/bin/mktemp"
! RUNNING_PARMS_FILE="$work/running-old" PACMAN_OWNED="6.19.0-pre2591" run touchid-enable 2>/dev/null &&
  [[ ! -e $fixture/run/touchid-loaded && ! -e $fixture/etc/touchid-on ]] &&
  ! grep -q modprobe "$fixture/calls" ||
  fail 'a failed options write loads nothing and does not create touchid-loaded' "$(cat "$fixture/calls")"
rm -f "$fixture/bin/mktemp"
! out=$(RUNNING_PARMS_FILE="$work/running-old" PACMAN_OWNED="6.19.0-pre2591" run touchid-enable 2>&1) &&
  [[ -e $fixture/etc/touchid-on && -e $fixture/etc/modprobe.conf && $out == *"turns on when this Mac restarts"* ]] ||
  fail 'retry after a failed options write still detects a preloaded read-only driver and keeps consent for restart' "$out"

# Cross-kernel (deferred write) retry with a preloaded read-only driver:
# if the deferred options write fails after modprobe, touchid-loaded stays absent
# so the next retry still detects the preloaded driver and preserves consent.
j616c
mkdir -p "$fixture/module"
echo not-ready >"$fixture/activation"
container=$work/factory/j616c-isc.img
printf '#!/bin/sh\nif [ "$1" = -d ]; then exec /usr/bin/mktemp "$@"; fi\nexit 1\n' >"$fixture/bin/mktemp"
chmod +x "$fixture/bin/mktemp"
! RUNNING_PARMS_FILE="$work/running-old" PACMAN_OWNED="7.3.0-post2591" run touchid-enable 2>/dev/null &&
  grep -Eq '^modprobe -C .+ -C /etc/modprobe\.d ' "$fixture/calls" &&
  [[ ! -e $fixture/run/touchid-loaded && ! -e $fixture/etc/touchid-on ]] ||
  fail 'deferred options write failure with preloaded driver leaves touchid-loaded absent'
rm -f "$fixture/bin/mktemp"
! out=$(RUNNING_PARMS_FILE="$work/running-old" PACMAN_OWNED="7.3.0-post2591" run touchid-enable 2>&1) &&
  [[ -e $fixture/etc/touchid-on && $out == *"turns on when this Mac restarts"* ]] &&
  grep -Fxq 'options apple_sep xart_guard=1' "$fixture/etc/modprobe.conf" ||
  fail 'cross-kernel retry after a failed deferred write still preserves consent for restart' "$out"
unset container
echo ready >"$fixture/activation"

# An already-agreed Mac whose modprobe fails during a cross-kernel load never
# unlinks or loses its existing installed-kernel options file.
machine apple,j414c apple,t6021 apple,arm-platform
mkdir -p "$fixture/etc"
touch "$fixture/etc/touchid-on"
printf '%s\n%s\n' \
  "# The owner turned on Touch ID; omarchy-mac's disable-fingerprint removes this." \
  "options apple_sep xart_writes=1 provision_keybag=1" >"$fixture/etc/modprobe.conf"
touch "$fixture/modprobe-fails"
! RUNNING_PARMS_FILE="$work/running-new" PACMAN_OWNED="6.19.0-pre2591" run touchid-enable 2>/dev/null &&
  [[ -e $fixture/etc/touchid-on && -z $(find "$fixture/run" -name '.touchid-modprobe.*') ]] &&
  grep -Fxq 'options apple_sep xart_writes=1 provision_keybag=1' "$fixture/etc/modprobe.conf" ||
  fail 'failed cross-kernel modprobe preserves an earlier agreement options file and cleans temp dir'
rm -f "$fixture/modprobe-fails"
echo ready >"$fixture/activation"

mv "$work/modinfo.orig" "$fixture/bin/modinfo"
rm -rf "$fixture/modules" "$fixture/pacman-local" "$fixture/bin/pacman"
pass 'touchid-options inspects installed package-owned modules and serializes under touchid.lock'

# The 13-inch M4 MacBook Air: the same generation of sensor under /soc, its
# records sealed for 00008132.
j713() {
  machine apple,j713 apple,t8132 apple,arm-platform
  rm -rf "$tree/soc" "$tree/spi@429108000" "$fixture/firmware/updates" "$fixture/etc/touchid-on"
  mkdir -p "$tree/soc/spi@3ad108000/fingerprint@0" "$fixture/esp/asahi"
  printf 'apple,mesa-fingerprint\0' >"$tree/soc/spi@3ad108000/fingerprint@0/compatible"
  printf 'okay\0' >"$tree/soc/spi@3ad108000/fingerprint@0/status"
  printf 'apple/mesacal-j713.bin\0apple/msrk-j713.bin\0' >"$tree/soc/spi@3ad108000/fingerprint@0/firmware-name"
  cp "$work/factory/j713.tar.gz" "$fixture/esp/asahi/all_firmware.tar.gz"
}
j713
[[ $(eligibility) == "available" ]] || fail 'an M4 Air with its factory records on the ESP is available' "$(eligibility)"
rm "$fixture/esp/asahi/all_firmware.tar.gz"
[[ $(eligibility) == "unsupported:no-calibration" ]] || fail "an M4 Air without its factory records can't rebuild its calibration"
mkdir -p "$fixture/firmware/updates/apple"
cp "$work/factory/j713-cal.bin" "$fixture/firmware/updates/apple/mesacal-j713.bin"
[[ $(eligibility) == "unsupported:no-root-key" ]] || fail "an M4 Air with a calibration but no records can't rebuild its sensor key"
for board in j604 j715; do
  machine "apple,$board" apple,t8132 apple,arm-platform
  [[ $(eligibility) == "unsupported:board" ]] || fail 'a T8132 board not yet tried is unsupported' "$board"
done
machine apple,j713 apple,t8122 apple,arm-platform
[[ $(eligibility) == "unsupported:board" ]] || fail 'the M4 Air is admitted on its own SoC only'
j713
echo ready >"$fixture/activation"
container=$work/factory/j713-isc.img
out=$(run touchid-enable 2>&1) || fail 'an M4 Air turns on' "$out"
for file in cal:mesacal-j713.bin key:msrk-j713.bin; do
  installed=$fixture/firmware/updates/apple/${file#*:}
  cmp -s "$installed" "$work/factory/j713-${file%%:*}.bin" && [[ $(stat -c %a "$installed") == 600 && ! -e $installed.new ]] ||
    fail "the M4 Air's ${file#*:} is rebuilt from its factory records, root-only" "$out"
done
! grep -Fxq calibration "$fixture/calls" || fail "the M4 Air's calibration is resealed, never carved"
j713
cp "$work/factory/j713-other-chip.tar.gz" "$fixture/esp/asahi/all_firmware.tar.gz"
container=$work/factory/j713-isc.img
! out=$(run touchid-enable 2>&1) && [[ $out == *"is not an M4 MacBook Air's"* && ! -e $fixture/etc/touchid-on ]] &&
  [[ -z $(find "$fixture/firmware" -name '*j713*') ]] ||
  fail "records sealed for another SoC give an M4 Air nothing, and it says why" "$out"
unset container
mkdir -p "$fixture/firmware/updates/apple" "$fixture/etc"
cp "$work/factory/j713-key.bin" "$fixture/firmware/updates/apple/msrk-j713.bin"
cp "$work/factory/j713-cal.bin" "$fixture/firmware/updates/apple/mesacal-j713.bin"
touch "$fixture/etc/touchid-on"
PATH="$fixture/bin:$PATH" "$entry/disable-fingerprint" >/dev/null 2>&1 &&
  [[ -z $(find "$fixture/firmware" -name '*j713*') && ! -e $fixture/etc/touchid-on ]] ||
  fail "turning it off deletes an M4 Air's sensor key and calibration"
pass 'the 13-inch M4 MacBook Air rebuilds its calibration and sensor key from its own factory records'

# Guarded M1 boards on Linux 7.3+ (post-aurora-silicon/linux#2591):
# xart_writes, provision_keybag, and t6000_registration are gone; keystore_only=1
# is the read-only control and diag/policy always reports provision_keybag=1.
sep_v73() {
  printf '%s\n' xart_guard_pins_abi=1 xart_guard_pins_j314c=1 depends=macsmc,ecdh_generic \
    param=xart_guard: param=xart_guard_pins: param=keystore_only: >"$fixture/apple-sep.ko.zst"
  cp "$fixture/apple-sep.ko.zst" "$fixture/expected-image"
}
passive_v73=$'blacklist apple_sep\noptions apple_sep keystore_only=1'
machine apple,j313 apple,t8103
sep_v73
mkdir -p "$fixture/etc"
touch "$fixture/etc/touchid-on"
for mode in --migrate --sync; do
  printf '%s\n' "$legacy_header" 'options apple_sep xart_writes=1 provision_keybag=1 xart_guard=1 xart_guard_pins=1' \
    'options apple_sep keystore_only=0' >"$fixture/etc/modprobe.conf"
  run touchid-options "$mode" && [[ $(tail -n +2 "$fixture/etc/modprobe.conf") == "$passive_v73"$'\noptions apple_sep keystore_only=0' ]] &&
    ! run touchid-options --is-managed || fail "$mode replaces legacy writable defaults but preserves a conflicting owner line"
done
for board in "apple,j313 apple,t8103" "apple,j314c apple,t6001" "apple,j316c apple,t6001"; do
  read -r model chip <<<"$board"
  machine "$model" "$chip" apple,arm-platform
  sep_v73
  [[ $(eligibility) == "available" ]] || fail "7.3 $model is available without legacy 7.2 switches" "$(eligibility)"
  [[ $(run touchid-options --print) == "keystore_only=1" ]] || fail "7.3 $model prints keystore_only=1 passive option"
  for missing in xart_guard_pins_abi=1 param=xart_guard: param=xart_guard_pins: param=keystore_only:; do
    grep -Fxv "$missing" "$fixture/expected-image" >"$fixture/apple-sep.ko.zst"
    [[ $(eligibility) == "unsupported:kernel" ]] || fail "7.3 $model requires $missing"
  done
  if [[ $model == "apple,j314c" ]]; then
    grep -Fxv xart_guard_pins_j314c=1 "$fixture/expected-image" >"$fixture/apple-sep.ko.zst"
    [[ $(eligibility) == "unsupported:kernel" ]] || fail '7.3 J314c requires xart_guard_pins_j314c=1'
  fi
  sep_v73
  printf 'apple/mesacal-m1.bin\0' >"$tree/soc/spi@39b108000/fingerprint@0/firmware-name"
  echo ready >"$fixture/activation"
  echo 'options apple_sep xart_guard=1 os_uuid_hi=0x1234' >"$fixture/admin-options"
  out=$(run touchid-enable 2>&1) || fail "7.3 $model turns on cleanly" "$out"
  [[ $(tail -n +2 "$fixture/etc/modprobe.conf") == "$passive_v73" ]] &&
    grep -Fxq 'insmod xart_guard=1 xart_guard_pins=1 os_uuid_hi=0x1234' "$fixture/calls" &&
    ! grep -qE 'xart_writes|provision_keybag' "$fixture/calls" "$fixture/etc/modprobe.conf" ||
    fail "7.3 $model writes keystore_only=1 and inserts only 7.3 guard parameters" "$(cat "$fixture/calls"; cat "$fixture/etc/modprobe.conf")"
  # Admin read-only denials (either 7.3 keystore_only=1 or legacy xart_writes=0) cannot be overridden.
  for denial in 'options apple_sep keystore_only=1' 'options apple_sep xart_writes=0'; do
    machine "$model" "$chip" apple,arm-platform
    sep_v73
    echo "$denial" >"$fixture/admin-options"
    ! out=$(run touchid-enable 2>&1) && [[ $out == *'cannot override'* ]] && ! grep -q insmod "$fixture/calls" ||
      fail "7.3 $model honors admin denial ($denial)" "$out"
  done
done
# Only the J313 microphone opt-in can request a passive boot without an
# autoload alias. It does not turn on Touch ID or authorize a setup load.
microphone=$fixture/etc/m1-microphone
mkdir -p "${microphone%/*}"
for version in 72 73; do
  for reason in no-guard administrator manual; do
    machine apple,j313 apple,t8103
    mkdir -p "$fixture/etc"
    touch "$fixture/etc/touchid-on" "$microphone"
    expected='xart_writes=0 provision_keybag=0'
    denial='xart_writes=0'
    if [[ $version == "73" ]]; then
      sed -i '/^param=\(xart_writes\|provision_keybag\):/d' "$fixture/apple-sep.ko.zst"
      echo 'param=keystore_only:' >>"$fixture/apple-sep.ko.zst"
      expected='keystore_only=1'
      denial=$expected
    fi
    case $reason in
      no-guard) sed -i '/^xart_guard_pins_abi=/d' "$fixture/apple-sep.ko.zst" ;;
      administrator) echo "options apple_sep $denial" >"$fixture/admin-options" ;;
      manual) echo "options apple_sep $denial" >"$fixture/etc/modprobe.conf" ;;
    esac
    cp "$fixture/apple-sep.ko.zst" "$fixture/expected-image"
    echo 'options apple_sep os_uuid_hi=0x1234' >>"$fixture/admin-options"
    run touchid-load --boot && grep -Fxq "insmod $expected os_uuid_hi=0x1234" "$fixture/calls" &&
      [[ $(grep -c '^insmod ' "$fixture/calls") == "1" && ! -e $fixture/run/touchid-guarded-build-id ]] &&
      [[ -f $fixture/etc/touchid-on && -f $microphone ]] && ! run touchid-kernel-ready activate ||
      fail "J313 microphone uses the read-only $version controls at boot ($reason)" "$(cat "$fixture/calls")"
    if [[ $reason == "manual" ]]; then
      [[ $(<"$fixture/etc/modprobe.conf") == "options apple_sep $denial" ]] ||
        fail "the $version microphone fallback preserves manual options"
    fi
  done
done
for refusal in no-request different-board incomplete install interactive; do
  if [[ $refusal == "different-board" ]]; then
    machine apple,j316c apple,t6001
  else
    machine apple,j313 apple,t8103
  fi
  mkdir -p "$fixture/etc"
  touch "$fixture/etc/touchid-on" "$microphone"
  sed -i '/^xart_guard_pins_abi=/d' "$fixture/apple-sep.ko.zst"
  case $refusal in
    no-request) rm -f "$microphone" ;;
    incomplete) sed -i '/^param=provision_keybag:/d' "$fixture/apple-sep.ko.zst" ;;
    install) echo 'install apple_* /bin/false' >"$fixture/admin-options" ;;
  esac
  cp "$fixture/apple-sep.ko.zst" "$fixture/expected-image"
  if [[ $refusal == "interactive" ]]; then
    ! run touchid-load || fail 'a microphone opt-in cannot qualify the driver for setup'
  elif [[ $refusal == "install" ]]; then
    ! run touchid-load --boot || fail 'the microphone still respects the configured loader'
  else
    run touchid-load --boot || fail "skip the J313 microphone fallback ($refusal)"
  fi
  ! grep -q '^insmod ' "$fixture/calls" || fail "unexpected microphone load ($refusal)"
done
# A capable driver still follows the existing guarded path when the owner
# asked for both features and no read-only rule conflicts with Touch ID.
machine apple,j313 apple,t8103
mkdir -p "$fixture/etc"
touch "$fixture/etc/touchid-on" "$microphone"
run touchid-load --boot && [[ -s $fixture/run/touchid-guarded-build-id ]] &&
  [[ $(grep -c '^insmod ' "$fixture/calls") == "1" ]] ||
  fail 'a microphone request leaves the normal guarded startup in place' "$(cat "$fixture/calls")"
rm -f "$microphone"
pass 'a J313 owner can keep the microphone when guarded Touch ID cannot start'

# 7.3 incompatible kernel with SEP modalias falls back to passive keystore_only=1 at boot.
machine apple,j316c apple,t6001 apple,arm-platform
sep_v73
sed -i '/^xart_guard_pins_abi=/d' "$fixture/apple-sep.ko.zst"
echo 'alias=of:N*T*Capple,sep' >>"$fixture/apple-sep.ko.zst"
cp "$fixture/apple-sep.ko.zst" "$fixture/expected-image"
mkdir -p "$fixture/etc"
touch "$fixture/etc/touchid-on"
run touchid-load --boot && grep -Fxq 'insmod keystore_only=1' "$fixture/calls" &&
  [[ ! -e $fixture/run/touchid-guarded-build-id ]] && ! run touchid-kernel-ready activate ||
  fail '7.3 incompatible autoloading kernel falls back to passive keystore_only=1' "$(cat "$fixture/calls")"
# Upgrading from 7.2 to 7.3 rewrites the managed passive line while keeping owner custom lines
# (and preserving custom file mode), opt-out retains keystore_only=1, and both directions
# (7.2 <-> 7.3) keep opted-out retained-default files synced across kernel transitions.
machine apple,j316c apple,t6001 apple,arm-platform
sep_v73
mkdir -p "$fixture/etc"
touch "$fixture/etc/touchid-on"
printf '%s\n' "# The owner turned on Touch ID; omarchy-mac's disable-fingerprint removes this." \
  'blacklist apple_sep' 'options apple_sep xart_writes=0 provision_keybag=0' \
  'options apple_sep os_uuid_hi=0xabcd' >"$fixture/etc/modprobe.conf"
chmod 0600 "$fixture/etc/modprobe.conf"
run touchid-options --sync &&
  [[ $(stat -c %a "$fixture/etc/modprobe.conf") == "600" ]] &&
  [[ $(<"$fixture/etc/modprobe.conf") == $'# The owner turned on Touch ID; omarchy-mac\'s disable-fingerprint removes this.\nblacklist apple_sep\noptions apple_sep keystore_only=1\noptions apple_sep os_uuid_hi=0xabcd' ]] ||
  fail '7.2 -> 7.3 sync updates the managed passive line while preserving owner lines and mode' "$(cat "$fixture/etc/modprobe.conf")"
run touchid-options --remove &&
  [[ $(stat -c %a "$fixture/etc/modprobe.conf") == "600" ]] &&
  [[ $(<"$fixture/etc/modprobe.conf") == $'# Read-only defaults for retained Apple SEP driver settings.\noptions apple_sep keystore_only=1\noptions apple_sep os_uuid_hi=0xabcd' ]] ||
  fail '7.3 opt-out retains keystore_only=1 beside custom owner lines' "$(cat "$fixture/etc/modprobe.conf")"
# Inverse downgrade (7.3 -> 7.2) while opted out rewrites retained keystore_only=1 back to 7.2 controls.
rm -f "$fixture/etc/touchid-on"
printf '%s\n' xart_guard_pins_abi=1 xart_guard_pins_j314c=1 t6000_registration=1 depends=macsmc,ecdh_generic \
  param=xart_guard: param=xart_guard_pins: param=xart_writes: param=provision_keybag: >"$fixture/apple-sep.ko.zst"
run touchid-options --sync &&
  [[ $(<"$fixture/etc/modprobe.conf") == $'# Read-only defaults for retained Apple SEP driver settings.\noptions apple_sep xart_writes=0 provision_keybag=0\noptions apple_sep os_uuid_hi=0xabcd' ]] ||
  fail '7.3 -> 7.2 downgrade syncs opted-out retained defaults back to 7.2 read-only switches' "$(cat "$fixture/etc/modprobe.conf")"
# Upgrading back from opted-out 7.2 -> 7.3 upgrades retained defaults to keystore_only=1.
sep_v73
run touchid-options --sync &&
  [[ $(<"$fixture/etc/modprobe.conf") == $'# Read-only defaults for retained Apple SEP driver settings.\noptions apple_sep keystore_only=1\noptions apple_sep os_uuid_hi=0xabcd' ]] ||
  fail '7.2 -> 7.3 upgrade syncs opted-out retained defaults to keystore_only=1' "$(cat "$fixture/etc/modprobe.conf")"
touch "$fixture/etc/touchid-on"
run touchid-options --write &&
  [[ $(<"$fixture/etc/modprobe.conf") == $'# The owner turned on Touch ID; omarchy-mac\'s disable-fingerprint removes this.\nblacklist apple_sep\noptions apple_sep keystore_only=1\noptions apple_sep os_uuid_hi=0xabcd' ]] ||
  fail '7.3 re-enable replaces retained keystore_only=1 default cleanly' "$(cat "$fixture/etc/modprobe.conf")"
# A 2-line manual file starting with the saved comment and no retained lines is NOT stripped.
printf '%s\n' '# Read-only defaults for retained Apple SEP driver settings.' \
  'options apple_sep keystore_only=1' >"$fixture/etc/modprobe.conf"
run touchid-options --write &&
  [[ $(grep -c 'keystore_only=1' "$fixture/etc/modprobe.conf") == "2" ]] ||
  fail 'a standalone 2-line denial using the saved comment is kept intact' "$(cat "$fixture/etc/modprobe.conf")"
# Non-canonical saved-defaults lines (duplicates or reordered params) are NOT package-owned
# and must never be stripped on --write or discounted by touchid-load.
for fake_saved in \
  'options apple_sep keystore_only=1 keystore_only=1' \
  'options apple_sep provision_keybag=0 xart_writes=0'; do
  printf '%s\n%s\n%s\n' '# Read-only defaults for retained Apple SEP driver settings.' \
    "$fake_saved" 'options apple_sep os_uuid_hi=0xabcd' >"$fixture/etc/modprobe.conf"
  run touchid-options --write && grep -Fxq "$fake_saved" "$fixture/etc/modprobe.conf" ||
    fail "non-canonical saved-defaults line ($fake_saved) is preserved on --write" "$(cat "$fixture/etc/modprobe.conf")"
  printf '%s\n%s\n%s\n' 'options apple_sep os_uuid_hi=0xabcd' \
    '# Read-only defaults for retained Apple SEP driver settings.' "$fake_saved" >"$fixture/etc/modprobe.conf"
  run touchid-options --write && grep -Fxq "$fake_saved" "$fixture/etc/modprobe.conf" ||
    fail "non-canonical saved-defaults footer ($fake_saved) is preserved on --write" "$(cat "$fixture/etc/modprobe.conf")"
done
# Opt-out when retained owner lines already supply every required read-only control keeps
# a retained-defaults marker so both 7.3 -> 7.2 and 7.2 -> 7.3 (including offline --migrate)
# keep syncing without duplicating legacy Rust parameters or stripping the owner's denial.
printf '%s\n' "# The owner turned on Touch ID; omarchy-mac's disable-fingerprint removes this." \
  'blacklist apple_sep' 'options apple_sep keystore_only=1' \
  'options apple_sep os_uuid_hi=0xabcd' 'options apple_sep keystore_only=1' >"$fixture/etc/modprobe.conf"
run touchid-options --remove &&
  [[ $(<"$fixture/etc/modprobe.conf") == $'# Retained Apple SEP driver settings; read-only defaults managed by omarchy-mac.\noptions apple_sep os_uuid_hi=0xabcd\noptions apple_sep keystore_only=1' ]] ||
  fail '7.3 opt-out with owner-supplied keystore_only=1 writes retained-defaults marker' "$(cat "$fixture/etc/modprobe.conf")"
rm -f "$fixture/etc/touchid-on"
printf '%s\n' xart_guard_pins_abi=1 xart_guard_pins_j314c=1 t6000_registration=1 depends=macsmc,ecdh_generic \
  param=xart_guard: param=xart_guard_pins: param=xart_writes: param=provision_keybag: >"$fixture/apple-sep.ko.zst"
TEST_CHROOT=0 run touchid-options --migrate &&
  [[ $(<"$fixture/etc/modprobe.conf") == $'# Read-only defaults for retained Apple SEP driver settings.\noptions apple_sep xart_writes=0 provision_keybag=0\noptions apple_sep os_uuid_hi=0xabcd\noptions apple_sep keystore_only=1' ]] ||
  fail 'offline 7.3 -> 7.2 --migrate adds 7.2 read-only switches from retained-defaults marker' "$(cat "$fixture/etc/modprobe.conf")"
sep_v73
TEST_CHROOT=0 run touchid-options --migrate &&
  [[ $(<"$fixture/etc/modprobe.conf") == $'# Retained Apple SEP driver settings; read-only defaults managed by omarchy-mac.\noptions apple_sep os_uuid_hi=0xabcd\noptions apple_sep keystore_only=1' ]] ||
  fail 'offline 7.2 -> 7.3 --migrate restores retained-defaults marker when owner already sets keystore_only=1' "$(cat "$fixture/etc/modprobe.conf")"
touch "$fixture/etc/touchid-on"
! run touchid-load >/dev/null 2>&1 && grep -cFx 'options apple_sep keystore_only=1' "$fixture/etc/modprobe.conf" | grep -Fxq 2 ||
  fail 're-enabling from retained-defaults marker preserves the owner denial and blocks writable load' "$(cat "$fixture/etc/modprobe.conf")"
# Symmetric direction: 7.2 opt-out with owner-supplied read-only controls (canonical, hyphenated,
# or backslash-continued) avoids EEXIST duplication and keeps migration tracking across 7.2 -> 7.3.
for owner_ro in \
  'options apple_sep xart_writes=0 provision_keybag=0' \
  'options apple-sep xart_writes=0 provision_keybag=0' \
  $'options apple_sep \\\n  xart_writes=0 provision_keybag=0'; do
  printf '%s\n' xart_guard_pins_abi=1 xart_guard_pins_j314c=1 t6000_registration=1 depends=macsmc,ecdh_generic \
    param=xart_guard: param=xart_guard_pins: param=xart_writes: param=provision_keybag: >"$fixture/apple-sep.ko.zst"
  touch "$fixture/etc/touchid-on"
  printf '%s\n' "# The owner turned on Touch ID; omarchy-mac's disable-fingerprint removes this." \
    'blacklist apple_sep' 'options apple_sep xart_writes=0 provision_keybag=0' \
    'options apple_sep os_uuid_hi=0xabcd' "$owner_ro" >"$fixture/etc/modprobe.conf"
  run touchid-options --remove &&
    [[ $(<"$fixture/etc/modprobe.conf") == $'# Retained Apple SEP driver settings; read-only defaults managed by omarchy-mac.\noptions apple_sep os_uuid_hi=0xabcd\n'"$owner_ro" ]] ||
    fail "7.2 opt-out with owner-supplied 7.2 controls ($owner_ro) avoids EEXIST duplication and keeps marker" "$(cat "$fixture/etc/modprobe.conf")"
  rm -f "$fixture/etc/touchid-on"
  sep_v73
  TEST_CHROOT=0 run touchid-options --migrate &&
    [[ $(<"$fixture/etc/modprobe.conf") == $'# Read-only defaults for retained Apple SEP driver settings.\noptions apple_sep keystore_only=1\noptions apple_sep os_uuid_hi=0xabcd\n'"$owner_ro" ]] ||
    fail "offline 7.2 -> 7.3 --migrate adds keystore_only=1 from retained-defaults marker ($owner_ro)" "$(cat "$fixture/etc/modprobe.conf")"
done
# A commented-out continuation swallowing options apple_sep keystore_only=1 is NOT an effective
# read-only control, so --remove must still emit read-only defaults beside retained SEP settings.
touch "$fixture/etc/touchid-on"
printf '%s\n' "# The owner turned on Touch ID; omarchy-mac's disable-fingerprint removes this." \
  'blacklist apple_sep' 'options apple_sep keystore_only=1' \
  'options apple_sep os_uuid_hi=0xabcd' \
  $'# Owner comment \\\noptions apple_sep keystore_only=1' >"$fixture/etc/modprobe.conf"
run touchid-options --remove &&
  [[ $(<"$fixture/etc/modprobe.conf") == $'# Read-only defaults for retained Apple SEP driver settings.\noptions apple_sep keystore_only=1\noptions apple_sep os_uuid_hi=0xabcd\n# Owner comment \\\noptions apple_sep keystore_only=1' ]] ||
  fail '--remove does not treat a comment-continued keystore_only=1 line as active' "$(cat "$fixture/etc/modprobe.conf")"
# Ineffective quoted or post-"--" parameters must NOT suppress read-only defaults on --remove.
for ineffective in \
  'options apple_sep "keystore_only"=1' \
  'options apple_sep "note keystore_only=1"' \
  'options apple_sep foo="bar keystore_only=1"' \
  'options apple_sep -- keystore_only=1' \
  'options apple_sep "--" keystore_only=1' \
  $'options apple_sep --\noptions apple_sep keystore_only=1'; do
  touch "$fixture/etc/touchid-on"
  printf '%s\n' "# The owner turned on Touch ID; omarchy-mac's disable-fingerprint removes this." \
    'blacklist apple_sep' 'options apple_sep keystore_only=1' "$ineffective" >"$fixture/etc/modprobe.conf"
  run touchid-options --remove &&
    [[ $(<"$fixture/etc/modprobe.conf") == $'# Read-only defaults for retained Apple SEP driver settings.\noptions apple_sep keystore_only=1\n'"$ineffective" ]] ||
    fail "--remove emits read-only defaults when retained line ($ineffective) is ineffective" "$(cat "$fixture/etc/modprobe.conf")"
done
# Effective kernel-quoted read-only parameters DO keep the retained-defaults marker on --remove.
for effective_q in \
  'options apple_sep "keystore_only=1"' \
  'options apple_sep keystore_only="1"'; do
  touch "$fixture/etc/touchid-on"
  printf '%s\n' "# The owner turned on Touch ID; omarchy-mac's disable-fingerprint removes this." \
    'blacklist apple_sep' 'options apple_sep keystore_only=1' "$effective_q" >"$fixture/etc/modprobe.conf"
  run touchid-options --remove &&
    [[ $(<"$fixture/etc/modprobe.conf") == $'# Retained Apple SEP driver settings; read-only defaults managed by omarchy-mac.\n'"$effective_q" ]] ||
    fail "--remove recognizes effective quoted read-only option ($effective_q)" "$(cat "$fixture/etc/modprobe.conf")"
done
# A writable override followed by "--" or an unclosed quote cannot rely on appending;
# --remove prepends blacklist + read-only defaults and stays tracked across transitions.
for blocked_override in \
  'options apple_sep keystore_only=0 --' \
  'options apple_sep keystore_only=0 note="unfinished'; do
  touch "$fixture/etc/touchid-on"
  printf '%s\n' "# The owner turned on Touch ID; omarchy-mac's disable-fingerprint removes this." \
    'blacklist apple_sep' 'options apple_sep keystore_only=1' \
    "$blocked_override" >"$fixture/etc/modprobe.conf"
  ! run touchid-options --is-managed && ! run touchid-options --write >/dev/null 2>&1 ||
    fail "writable override ($blocked_override) is rejected by --is-managed and --write"
  run touchid-options --remove &&
    [[ $(<"$fixture/etc/modprobe.conf") == $'# Read-only defaults for retained Apple SEP driver settings.\nblacklist apple_sep\noptions apple_sep keystore_only=1\n'"$blocked_override" ]] ||
    fail "--remove prepends blacklisted block before ($blocked_override)" "$(cat "$fixture/etc/modprobe.conf")"
  rm -f "$fixture/etc/touchid-on"
  printf '%s\n' xart_guard_pins_abi=1 xart_guard_pins_j314c=1 t6000_registration=1 depends=macsmc,ecdh_generic \
    param=xart_guard: param=xart_guard_pins: param=xart_writes: param=provision_keybag: >"$fixture/apple-sep.ko.zst"
  TEST_CHROOT=0 run touchid-options --migrate &&
    [[ $(<"$fixture/etc/modprobe.conf") == $'# Read-only defaults for retained Apple SEP driver settings.\nblacklist apple_sep\noptions apple_sep xart_writes=0 provision_keybag=0\n'"$blocked_override" ]] ||
    fail "offline 7.3 -> 7.2 --migrate updates blacklisted saved block before ($blocked_override)" "$(cat "$fixture/etc/modprobe.conf")"
  sep_v73
  run touchid-options --sync &&
    [[ $(<"$fixture/etc/modprobe.conf") == $'# Read-only defaults for retained Apple SEP driver settings.\nblacklist apple_sep\noptions apple_sep keystore_only=1\n'"$blocked_override" ]] ||
    fail "7.2 -> 7.3 --sync updates blacklisted saved block back to keystore_only=1 ($blocked_override)" "$(cat "$fixture/etc/modprobe.conf")"
done
# Partial parameter sets in a 2-line leading block (without complementary retained controls),
# a 3-line blacklisted block, or a 2-line footer are NOT package-owned.
touch "$fixture/etc/touchid-on"
for partial in \
  'options apple_sep xart_writes=0' \
  'options apple_sep provision_keybag=0' \
  'options apple_sep keystore_only=1 xart_writes=0' \
  'options apple_sep keystore_only=1 provision_keybag=0'; do
  for op in --write --sync; do
    printf '%s\n' '# Read-only defaults for retained Apple SEP driver settings.' \
      "$partial" 'options apple_sep os_uuid_hi=0xabcd' >"$fixture/etc/modprobe.conf"
    run touchid-options "$op" && grep -Fxq "$partial" "$fixture/etc/modprobe.conf" ||
      fail "partial 2-line leading saved block ($partial) is preserved on $op" "$(cat "$fixture/etc/modprobe.conf")"
  done
  printf '%s\n' '# Read-only defaults for retained Apple SEP driver settings.' \
    'blacklist apple_sep' "$partial" 'options apple_sep os_uuid_hi=0xabcd' >"$fixture/etc/modprobe.conf"
  run touchid-options --write && grep -Fxq "$partial" "$fixture/etc/modprobe.conf" ||
    fail "partial 3-line saved block ($partial) is preserved on --write" "$(cat "$fixture/etc/modprobe.conf")"
  printf '%s\n' 'options apple_sep os_uuid_hi=0xabcd' \
    '# Read-only defaults for retained Apple SEP driver settings.' "$partial" >"$fixture/etc/modprobe.conf"
  run touchid-options --write && grep -Fxq "$partial" "$fixture/etc/modprobe.conf" ||
    fail "partial 2-line footer ($partial) is preserved on --write" "$(cat "$fixture/etc/modprobe.conf")"
done
# Legitimate partial 2-line saved block (complementary control in retained lines) still migrates
# cleanly while preserving the retained owner denial against writable insertion.
rm -f "$fixture/etc/touchid-on"
printf '%s\n' '# Read-only defaults for retained Apple SEP driver settings.' \
  'options apple_sep xart_writes=0' 'options apple_sep os_uuid_hi=0xabcd' \
  'options apple_sep provision_keybag=0' >"$fixture/etc/modprobe.conf"
sep_v73
TEST_CHROOT=0 run touchid-options --migrate &&
  [[ $(<"$fixture/etc/modprobe.conf") == $'# Read-only defaults for retained Apple SEP driver settings.\noptions apple_sep keystore_only=1\noptions apple_sep os_uuid_hi=0xabcd\noptions apple_sep provision_keybag=0' ]] ||
  fail 'genuine partial 2-line saved block migrates 7.2 -> 7.3 while keeping retained provision_keybag=0' "$(cat "$fixture/etc/modprobe.conf")"
touch "$fixture/etc/touchid-on"
! run touchid-load >/dev/null 2>&1 && grep -Fxq 'options apple_sep provision_keybag=0' "$fixture/etc/modprobe.conf" ||
  fail 're-enabling a genuine partial 2-line saved block still preserves the retained denial' "$(cat "$fixture/etc/modprobe.conf")"
# Once an owner removes the conflict from a 3-line saved block, --write/--sync re-enable cleanly.
for mode_case in 73 72; do
  if [[ $mode_case == "73" ]]; then
    sep_v73
    p_line='options apple_sep keystore_only=1'
  else
    printf '%s\n' xart_guard_pins_abi=1 xart_guard_pins_j314c=1 t6000_registration=1 depends=macsmc,ecdh_generic \
      param=xart_guard: param=xart_guard_pins: param=xart_writes: param=provision_keybag: >"$fixture/apple-sep.ko.zst"
    p_line='options apple_sep xart_writes=0 provision_keybag=0'
  fi
  for op in --write --sync; do
    printf '%s\n' '# Read-only defaults for retained Apple SEP driver settings.' \
      'blacklist apple_sep' "$p_line" 'options apple_sep os_uuid_hi=0xabcd' >"$fixture/etc/modprobe.conf"
    run touchid-options "$op" && run touchid-options --is-managed &&
      [[ $(<"$fixture/etc/modprobe.conf") == $'# The owner turned on Touch ID; omarchy-mac\'s disable-fingerprint removes this.\nblacklist apple_sep\n'"$p_line"$'\noptions apple_sep os_uuid_hi=0xabcd' ]] ||
      fail "re-enabling with $op from a 3-line saved block ($mode_case) restores the managed header" "$(cat "$fixture/etc/modprobe.conf")"
  done
done
sep_v73
# Offline --migrate leaves a non-M1 managed file untouched while 89-hook triggers on kernel changes.
non_m1=$'# The owner turned on Touch ID; omarchy-mac\'s disable-fingerprint removes this.\noptions apple_sep xart_writes=1 provision_keybag=1'
printf '%s\n' "$non_m1" >"$fixture/etc/modprobe.conf"
TEST_CHROOT=0 run touchid-options --migrate && [[ $(<"$fixture/etc/modprobe.conf") == "$non_m1" ]] ||
  fail 'offline --migrate leaves non-M1 managed options untouched' "$(cat "$fixture/etc/modprobe.conf")"
# Explicit ROOT argument preserves target modules_dir across touchid-board.sh
# for both offline guarded migration and target-root J604 DTB gating.
explicit_root=$work/explicit-root
rm -rf "$explicit_root"
mkdir -p "$explicit_root/etc/omarchy-mac" "$explicit_root/etc/modprobe.d" \
  "$explicit_root/usr/lib/modules/7.2.0-1-ARCH/kernel/drivers/soc/apple" \
  "$explicit_root/proc/device-tree/soc/spi@39b108000/fingerprint@0"
printf 'apple,j316c\0apple,t6001\0apple,arm-platform\0' >"$explicit_root/proc/device-tree/compatible"
printf '%s\n' param=xart_writes: param=provision_keybag: param=xart_guard: param=xart_guard_pins: \
  >"$explicit_root/usr/lib/modules/7.2.0-1-ARCH/kernel/drivers/soc/apple/apple_sep.ko.zst"
touch "$explicit_root/etc/omarchy-mac/touchid-on"
printf '%s\n' "# The owner turned on Touch ID; omarchy-mac's disable-fingerprint removes this." \
  'blacklist apple_sep' 'options apple_sep keystore_only=1' >"$explicit_root/etc/modprobe.d/omarchy-mac-touchid.conf"
mkdir -p "$fixture/modules/7.3.0-1-ARCH/kernel/drivers/soc/apple"
printf '%s\n' param=keystore_only: param=xart_guard: param=xart_guard_pins: \
  >"$fixture/modules/7.3.0-1-ARCH/kernel/drivers/soc/apple/apple_sep.ko.zst"
TEST_CHROOT=0 run touchid-options --migrate "$explicit_root" &&
  grep -Fxq 'options apple_sep xart_writes=0 provision_keybag=0' "$explicit_root/etc/modprobe.d/omarchy-mac-touchid.conf" ||
  fail 'explicit ROOT --migrate probes target 7.2 modules rather than host 7.3 modules' "$(cat "$explicit_root/etc/modprobe.d/omarchy-mac-touchid.conf")"
printf 'apple,j604\0apple,t8132\0apple,arm-platform\0' >"$explicit_root/proc/device-tree/compatible"
printf 'apple,mesa-r3-fingerprint\0apple,mesa-fingerprint\0' >"$explicit_root/proc/device-tree/soc/spi@39b108000/fingerprint@0/compatible"
write_j604_dtb "$fixture/modules/$krel/dtbs/t8132-j604.dtb" apple,mesa-r3-fingerprint apple,mesa-fingerprint
write_j604_dtb "$explicit_root/usr/lib/modules/$krel/dtbs/t8132-j604.dtb" apple,mesa-fingerprint
! run touchid-options --ensure "$explicit_root" ||
  fail 'explicit ROOT J604 check uses target DTB (non-R3) rather than host DTB (R3)'
write_j604_dtb "$fixture/modules/$krel/dtbs/t8132-j604.dtb" apple,mesa-fingerprint
write_j604_dtb "$explicit_root/usr/lib/modules/$krel/dtbs/t8132-j604.dtb" apple,mesa-r3-fingerprint apple,mesa-fingerprint
run touchid-options --ensure "$explicit_root" ||
  fail 'explicit ROOT J604 check accepts target R3 DTB even when host DTB lacks R3'
rm -rf "$fixture/modules" "$explicit_root"
grep -Fxq 'Target = usr/lib/modules/*/kernel/drivers/soc/apple/apple*sep.ko*' "$work/root/usr/share/libalpm/hooks/89-omarchy-mac-touchid-options.hook" &&
  grep -Fxq 'Operation = Remove' "$work/root/usr/share/libalpm/hooks/89-omarchy-mac-touchid-options.hook" ||
  fail '89-omarchy-mac-touchid-options.hook covers offline kernel installs, upgrades, and removals'
touch "$fixture/etc/touchid-on"
# Conflicting writable overrides (apple-sep, kmod escapes/continuations,
# double-backslash comments, quoted/bare params) fail --write and --is-managed.
for override in \
  'options apple_sep keystore_only=0' \
  'options apple-sep keystore_only=0' \
  'options apple_sep "keystore_only=0"' \
  'options apple_sep \keystore\_only=\0' \
  'options apple\_sep keystore_only=0' \
  'options apple_sep os_uuid_hi=0x1234 # keystore_only=0' \
  'options apple_sep xart_writes' \
  $'# comment \\\\\noptions apple_sep keystore_only=0' \
  $'options apple_sep \\\n  keystore_only=0'; do
  printf '%s\n' "$override" >"$fixture/etc/modprobe.conf"
  ! run touchid-options --write >/dev/null 2>&1 &&
    [[ $(<"$fixture/etc/modprobe.conf") == "$override" ]] ||
    fail "touchid-options --write refuses conflicting override ($override)"
  printf '%s\n' "# The owner turned on Touch ID; omarchy-mac's disable-fingerprint removes this." \
    'blacklist apple_sep' 'options apple_sep keystore_only=1' "$override" >"$fixture/etc/modprobe.conf"
  ! run touchid-options --is-managed || fail "--is-managed rejects managed block followed by ($override)"
done
# Inverse: a single trailing backslash on a comment swallows the next line, so it is not an override.
printf '%s\n' "# The owner turned on Touch ID; omarchy-mac's disable-fingerprint removes this." \
  'blacklist apple_sep' 'options apple_sep keystore_only=1' \
  $'# comment \\\noptions apple_sep keystore_only=0' >"$fixture/etc/modprobe.conf"
run touchid-options --is-managed && run touchid-options --write ||
  fail 'a comment-continued keystore_only=0 line is treated as a comment, not a writable override'
# An unterminated trailing owner line still receives a newline before appended opt-out defaults.
printf '%s\n%s\n%s\n%s' "# The owner turned on Touch ID; omarchy-mac's disable-fingerprint removes this." \
  'blacklist apple_sep' 'options apple_sep keystore_only=1' 'options apple-sep keystore_only=0' >"$fixture/etc/modprobe.conf"
run touchid-options --remove &&
  [[ $(<"$fixture/etc/modprobe.conf") == $'options apple-sep keystore_only=0\n# Read-only defaults for retained Apple SEP driver settings.\noptions apple_sep keystore_only=1' ]] ||
  fail '--remove inserts a missing newline before appending read-only defaults' "$(cat "$fixture/etc/modprobe.conf")"
printf '%s\n' "# The owner turned on Touch ID; omarchy-mac's disable-fingerprint removes this." \
  'blacklist apple_sep' 'options apple_sep keystore_only=1' \
  'options apple-sep keystore_only=0' >"$fixture/etc/modprobe.conf"
! run touchid-options --write >/dev/null 2>&1 || fail '--write rejects an unchanged managed header followed by a writable override'
run touchid-options --remove &&
  [[ $(<"$fixture/etc/modprobe.conf") == $'options apple-sep keystore_only=0\n# Read-only defaults for retained Apple SEP driver settings.\noptions apple_sep keystore_only=1' ]] ||
  fail '--remove puts read-only defaults after a trailing writable override so read-only wins' "$(cat "$fixture/etc/modprobe.conf")"
# Appended opt-out blocks stay managed across 7.3 -> 7.2 downgrades and 7.2 -> 7.3 upgrades.
rm -f "$fixture/etc/touchid-on"
printf '%s\n' xart_guard_pins_abi=1 xart_guard_pins_j314c=1 t6000_registration=1 depends=macsmc,ecdh_generic \
  param=xart_guard: param=xart_guard_pins: param=xart_writes: param=provision_keybag: >"$fixture/apple-sep.ko.zst"
run touchid-options --migrate &&
  [[ $(<"$fixture/etc/modprobe.conf") == $'options apple-sep keystore_only=0\n# Read-only defaults for retained Apple SEP driver settings.\noptions apple_sep xart_writes=0 provision_keybag=0' ]] ||
  fail '7.3 -> 7.2 --migrate updates an appended opt-out block to 7.2 read-only switches' "$(cat "$fixture/etc/modprobe.conf")"
sep_v73
run touchid-options --sync &&
  [[ $(<"$fixture/etc/modprobe.conf") == $'options apple-sep keystore_only=0\n# Read-only defaults for retained Apple SEP driver settings.\noptions apple_sep keystore_only=1' ]] ||
  fail '7.2 -> 7.3 --sync updates an appended opt-out block back to keystore_only=1' "$(cat "$fixture/etc/modprobe.conf")"
touch "$fixture/etc/touchid-on"
# Mixed, incomplete, or unprobed kernel states cover BOTH generations consistently across --print and --write.
mkdir -p "$fixture/modules/7.2/kernel/drivers/soc/apple" "$fixture/modules/7.3/kernel/drivers/soc/apple"
printf '%s\n' param=xart_writes: param=provision_keybag: param=xart_guard: param=xart_guard_pins: \
  >"$fixture/modules/7.2/kernel/drivers/soc/apple/apple_sep.ko.zst"
printf '%s\n' param=keystore_only: param=xart_guard: param=xart_guard_pins: \
  >"$fixture/modules/7.3/kernel/drivers/soc/apple/apple_sep.ko.zst"
[[ $(run touchid-options --print) == "keystore_only=1 xart_writes=0 provision_keybag=0" ]] ||
  fail 'mixed 7.2 + 7.3 kernel installation emits read-only controls for both generations'
rm -f "$fixture/etc/modprobe.conf"
run touchid-options --write && run touchid-options --is-managed &&
  [[ $(tail -n +2 "$fixture/etc/modprobe.conf") == $'blacklist apple_sep\noptions apple_sep keystore_only=1 xart_writes=0 provision_keybag=0' ]] ||
  fail 'mixed 7.2 + 7.3 managed block covers both generations and is recognized by --is-managed'
# Incomplete probe (one readable 7.3 module + one unreadable module) falls back to both generations.
rm -f "$fixture/modules/7.2/kernel/drivers/soc/apple/apple_sep.ko.zst"
ln -s /nonexistent "$fixture/modules/7.2/kernel/drivers/soc/apple/apple_sep.ko.zst"
printf '%s\n' "# The owner turned on Touch ID; omarchy-mac's disable-fingerprint removes this." \
  'blacklist apple_sep' 'options apple_sep keystore_only=1' >"$fixture/etc/modprobe.conf"
[[ $(run touchid-options --print) == "keystore_only=1 xart_writes=0 provision_keybag=0" ]] &&
  run touchid-options --sync &&
  [[ $(tail -n +2 "$fixture/etc/modprobe.conf") == $'blacklist apple_sep\noptions apple_sep keystore_only=1 xart_writes=0 provision_keybag=0' ]] ||
  fail 'incomplete module probe falls back to covering both generations on --print and --sync' "$(cat "$fixture/etc/modprobe.conf")"
rm -rf "$fixture/modules"
# Unprobed fallback (no installed module at all) also matches --print and covers both generations.
rm -f "$fixture/apple-sep.ko.zst"
printf '%s\n' "# The owner turned on Touch ID; omarchy-mac's disable-fingerprint removes this." \
  'blacklist apple_sep' 'options apple_sep keystore_only=1' >"$fixture/etc/modprobe.conf"
[[ $(run touchid-options --print) == "keystore_only=1 xart_writes=0 provision_keybag=0" ]] &&
  run touchid-options --write &&
  [[ $(tail -n +2 "$fixture/etc/modprobe.conf") == $'blacklist apple_sep\noptions apple_sep keystore_only=1 xart_writes=0 provision_keybag=0' ]] ||
  fail 'unprobed fallback matches --print and writes controls for both generations' "$(cat "$fixture/etc/modprobe.conf")"
# Same-basename administrator drop-in in /run/modprobe.d cannot be shadowed on ANY create path.
machine apple,j316c apple,t6001 apple,arm-platform
sep_v73
mkdir -p "$fixture/etc" "$fixture/run-modprobe.d"
touch "$fixture/etc/touchid-on"
printf 'options apple_sep keystore_only=1\n' >"$fixture/run-modprobe.d/modprobe.conf"
for opt_mode in --sync --ensure; do
  OMARCHY_MAC_TOUCHID_MODPROBE_DIRS="$fixture/run-modprobe.d" run touchid-options "$opt_mode" &&
    [[ ! -e $fixture/etc/modprobe.conf ]] ||
    fail "touchid-options $opt_mode refuses to shadow a same-name drop-in in /run/modprobe.d"
done
! OMARCHY_MAC_TOUCHID_MODPROBE_DIRS="$fixture/run-modprobe.d" run touchid-options --write >/dev/null 2>&1 &&
  [[ ! -e $fixture/etc/modprobe.conf ]] ||
  fail 'touchid-options --write refuses to shadow a same-name drop-in in /run/modprobe.d'
mkdir -p "$fixture/module"
! OMARCHY_MAC_TOUCHID_MODPROBE_DIRS="$fixture/run-modprobe.d" run touchid-load >/dev/null 2>&1 &&
  [[ ! -e $fixture/etc/modprobe.conf ]] ||
  fail 'preloaded touchid-load refuses to shadow a same-name drop-in in /run/modprobe.d'
rm -rf "$fixture/module" "$fixture/run-modprobe.d"
# Pre-existing denial in merged config (e.g. /run/modprobe.d) blocks touchid-load before
# /etc/modprobe.d/omarchy-mac-touchid.conf is even created.
machine apple,j316c apple,t6001 apple,arm-platform
sep_v73
mkdir -p "$fixture/etc"
touch "$fixture/etc/touchid-on"
echo 'options apple_sep keystore_only=1' >"$fixture/admin-options"
! run touchid-load >/dev/null 2>&1 && [[ ! -e $fixture/etc/modprobe.conf ]] && ! grep -q insmod "$fixture/calls" ||
  fail 'pre-existing denial in merged config blocks load before creating /etc/modprobe.d/omarchy-mac-touchid.conf'
# Sysfs fallback under set -e does not abort when keystore_only is absent.
machine apple,j414c apple,t6021 apple,arm-platform
rm -f "$fixture/apple-sep.ko.zst"
mkdir -p "$fixture/module/parameters"
touch "$fixture/module/parameters/xart_writes" "$fixture/module/parameters/provision_keybag"
[[ $(run touchid-options --running --print) == "xart_writes=1 provision_keybag=1" ]] ||
  fail 'touchid-options --running --print survives missing keystore_only parameter in sysfs'
# Non-M1 7.3 Mac with keystore_only=1 preloaded (e.g. sep-readonly) keeps consent and asks for restart.
neo
sep_v73
mkdir -p "$fixture/module/parameters"
echo 1 >"$fixture/module/parameters/keystore_only"
! out=$(run touchid-enable 2>&1) && [[ $out == *'already running in keystore-only mode'* && -e $fixture/etc/touchid-on ]] &&
  ! grep -q 'modprobe apple-sep' "$fixture/calls" ||
  fail 'non-M1 7.3 keystore_only=1 preload preserves consent and requests restart' "$out"
# Guarded M1 (J313) on 7.3 with keystore_only=1 preloaded (e.g. sep-readonly)
# keeps consent, writes passive options for next boot, and asks for a restart.
machine apple,j313 apple,t8103 apple,arm-platform
sep_v73
mkdir -p "$fixture/module/parameters" "$fixture/driver/test.sep/diag"
echo 1 >"$fixture/module/parameters/keystore_only"
echo disabled >"$fixture/driver/test.sep/diag/xart"
echo 'xart_writes=0 trusted_keys=0 filevault_api=0 xart_guard=0' >"$fixture/driver/test.sep/diag/policy"
! out=$(run touchid-enable 2>&1) && [[ $out == *'Restart this Mac'* && -e $fixture/etc/touchid-on ]] &&
  grep -Fxq 'blacklist apple_sep' "$fixture/etc/modprobe.conf" &&
  grep -Fxq 'options apple_sep keystore_only=1' "$fixture/etc/modprobe.conf" &&
  ! grep -Eq '^(insmod|sleep|systemctl start|modprobe)' "$fixture/calls" ||
  fail 'guarded M1 7.3 keystore_only=1 preload preserves consent, writes passive options, and requests restart' "$out"

# J313 read-only SEP -> Touch ID enable -> disable -> read-only SEP round-trip:
# harmless retained content restores verbatim so sep-readonly resumes cleanly,
# while genuine SEP directives keep read-only defaults and stay refused.
j313_sep_roundtrip() {
  local mode_case=$1 initial_content=$2 expect_readonly=$3
  local sep_root=$work/sep-roundtrip-$mode_case sep_bin=$work/sep-roundtrip-bin-$mode_case
  rm -rf "$sep_root" "$sep_bin"
  mkdir -p "$sep_root/proc/device-tree/soc/sep@242400000" "$sep_root/proc/device-tree/chosen" \
    "$sep_root/proc/sys/kernel" "$sep_root/etc/omarchy-mac" "$sep_root/etc/modprobe.d" \
    "$sep_root/sys/power" "$sep_root/usr/lib/modules/7.3.0-15-1-ARCH" "$sep_root/dev/disk/by-partlabel" \
    "$sep_bin"
  printf 'apple,j313\0apple,t8103\0apple,arm-platform\0' >"$sep_root/proc/device-tree/compatible"
  printf 'apple,sep\0' >"$sep_root/proc/device-tree/soc/sep@242400000/compatible"
  printf '13.5\0' >"$sep_root/proc/device-tree/chosen/asahi,os-fw-version"
  touch "$sep_root/proc/device-tree/chosen/aurora,s2r-mailbox" \
    "$sep_root/etc/omarchy-mac/sep-deep-sleep" "$sep_root/dev/disk/by-partlabel/iBootSystemContainer"
  printf 's2idle [deep]\n' >"$sep_root/sys/power/mem_sleep"
  printf '7.3.0-15-1-ARCH\n' >"$sep_root/proc/sys/kernel/osrelease"
  printf 'linux-aurora\n' >"$sep_root/usr/lib/modules/7.3.0-15-1-ARCH/pkgbase"
  printf 'quiet\n' >"$sep_root/proc/cmdline"
  cat >"$sep_bin/omarchy-hw-apple-silicon" <<'SH'
#!/bin/sh
exit 0
SH
  cat >"$sep_bin/udevadm" <<'SH'
#!/bin/sh
exit 0
SH
  cat >"$sep_bin/modinfo" <<'SH'
#!/bin/sh
printf 'keystore_only:byte\nxart_guard:i8\ntrusted_keys:u8\nfilevault_api:u8\n'
SH
  cat >"$sep_bin/modprobe" <<SH
#!/bin/bash
if [[ \$1 == "-c" ]]; then
  if [[ -f "$sep_root/etc/modprobe.d/omarchy-mac-touchid.conf" ]]; then
    awk '{
      if (sub(/\\\\\$/, "")) { buf = buf \$0; next }
      \$0 = buf \$0; buf = ""
      if (\$1 == "alias") gsub(/-/, "_", \$3)
      if (\$0 !~ /^[[:space:]]*(#|\$)/) print
    } END { if (buf != "" && buf !~ /^[[:space:]]*(#|\$)/) print buf }' "$sep_root/etc/modprobe.d/omarchy-mac-touchid.conf"
  fi
  exit 0
fi
mkdir -p "$sep_root/sys/module/apple_sep/parameters" "$sep_root/sys/bus/platform/drivers/apple_sep/242400000.sep/diag"
echo 1 >"$sep_root/sys/module/apple_sep/parameters/keystore_only"
echo open >"$sep_root/sys/bus/platform/drivers/apple_sep/242400000.sep/diag/keystore"
echo disabled >"$sep_root/sys/bus/platform/drivers/apple_sep/242400000.sep/diag/xart"
echo 0 >"$sep_root/sys/bus/platform/drivers/apple_sep/242400000.sep/diag/xart_guard"
echo awake >"$sep_root/sys/bus/platform/drivers/apple_sep/242400000.sep/diag/sleep"
echo 'xart_writes=0 trusted_keys=0 filevault_api=0 xart_guard=0' >"$sep_root/sys/bus/platform/drivers/apple_sep/242400000.sep/diag/policy"
SH
  chmod +x "$sep_bin"/*

  run_sep_touchid() {
    PATH="$fixture/bin:$PATH" OMARCHY_MAC_TOUCHID_TREE=$tree OMARCHY_MAC_TOUCHID_FIRMWARE=$fixture/firmware \
      OMARCHY_MAC_TOUCHID_EXTRACTORS=$fixture/extractors OMARCHY_MAC_TOUCHID_AGREED=$sep_root/etc/omarchy-mac/touchid-on \
      OMARCHY_MAC_TOUCHID_OPTIONS=$sep_root/etc/modprobe.d/omarchy-mac-touchid.conf \
      OMARCHY_MAC_TOUCHID_MODULE=$sep_root/sys/module/apple_sep OMARCHY_MAC_TOUCHID_DRIVER=$sep_root/sys/bus/platform/drivers/apple_sep \
      OMARCHY_MAC_TOUCHID_MODULES_DIR=$fixture/modules OMARCHY_MAC_TOUCHID_PACMAN_DB=$fixture/pacman-local \
      OMARCHY_MAC_TOUCHID_MODPROBE_DIRS=$fixture/empty-modprobe.d \
      OMARCHY_MAC_TOUCHID_STATUS=$sep_root/run/omarchy-mac/touchid OMARCHY_MAC_TOUCHID_HELPERS=$ROOT/lib \
      OMARCHY_MAC_TOUCHID_NODE=$fixture/sep-bio OMARCHY_MAC_TOUCHID_KEYBAG=$fixture/keybag \
      OMARCHY_MAC_TOUCHID_GUARD_LIST=$fixture/guard-list \
      OMARCHY_MAC_TOUCHID_ESP=$fixture/esp OMARCHY_MAC_TOUCHID_CONTAINER=$work/factory/isc.img \
      OMARCHY_MAC_TOUCHID_PYTHON=python3 OMARCHY_MAC_PAMD=$fixture/pam.d \
      OMARCHY_MAC_TOUCHID_PAM_LOCK=$sep_root/run/omarchy-mac/touchid-pam.lock OMARCHY_MAC_TOUCHID_PAM_MODULE=$fixture/pam_aurora_touchid.so \
      "$ROOT/lib/$1" "${@:2}"
  }

  machine apple,j313 apple,t8103 apple,arm-platform
  sep_v73
  rm -rf "$fixture/etc/modprobe.conf"
  if [[ -n $initial_content ]]; then
    printf '%s\n' "$initial_content" >"$sep_root/etc/modprobe.d/omarchy-mac-touchid.conf"
  fi
  if [[ $expect_readonly == "pass" ]]; then
    OMARCHY_MAC_SEP_ROOT=$sep_root PATH="$sep_bin:$PATH" "$work/root/usr/lib/omarchy-mac/sep-readonly" >/dev/null 2>&1 ||
      fail "J313 initial sep-readonly must pass before Touch ID ($mode_case)"
    [[ $(<"$sep_root/sys/power/mem_sleep") == "deep" ]] ||
      fail "J313 initial sep-readonly must restore deep ($mode_case)"
    ! run_sep_touchid touchid-enable >/dev/null 2>&1 ||
      fail "J313 touchid-enable with preloaded sep-readonly must defer to restart ($mode_case)"
    [[ -e $sep_root/etc/omarchy-mac/touchid-on ]] ||
      fail "J313 touchid-enable keeps consent ($mode_case)"
  else
    ! OMARCHY_MAC_SEP_ROOT=$sep_root PATH="$sep_bin:$PATH" "$work/root/usr/lib/omarchy-mac/sep-readonly" >/dev/null 2>&1 ||
      fail "J313 initial sep-readonly must reject administrator SEP config ($mode_case)"
    touch "$sep_root/etc/omarchy-mac/touchid-on"
    run_sep_touchid touchid-options --write ||
      fail "J313 touchid-options --write preserves retained SEP config ($mode_case)"
  fi

  rm -f "$sep_root/etc/omarchy-mac/touchid-on"
  run_sep_touchid touchid-options --remove ||
    fail "J313 touchid-options --remove succeeds ($mode_case)"

  # Simulate next boot (driver unloaded, stamp cleared, mem_sleep reset to deep).
  rm -rf "$sep_root/sys/module" "$sep_root/sys/bus" "$sep_root/run/omarchy-mac/sep-readonly"
  printf 's2idle [deep]\n' >"$sep_root/sys/power/mem_sleep"
  if [[ $expect_readonly == "pass" ]]; then
    if [[ -n $initial_content ]]; then
      [[ $(<"$sep_root/etc/modprobe.d/omarchy-mac-touchid.conf") == "$initial_content" ]] ||
        fail "J313 opt-out restores harmless retained content verbatim ($mode_case)" "$(cat "$sep_root/etc/modprobe.d/omarchy-mac-touchid.conf")"
    else
      [[ ! -e $sep_root/etc/modprobe.d/omarchy-mac-touchid.conf ]] ||
        fail "J313 opt-out removes empty modprobe.conf ($mode_case)"
    fi
    OMARCHY_MAC_SEP_ROOT=$sep_root PATH="$sep_bin:$PATH" "$work/root/usr/lib/omarchy-mac/sep-readonly" >/dev/null 2>&1 ||
      fail "J313 sep-readonly resumes cleanly after Touch ID opt-out ($mode_case)"
    [[ $(<"$sep_root/sys/power/mem_sleep") == "deep" ]] ||
      fail "J313 sep-readonly restores deep after Touch ID opt-out ($mode_case)"
  else
    grep -Fxq 'options apple_sep keystore_only=1' "$sep_root/etc/modprobe.d/omarchy-mac-touchid.conf" ||
      fail "J313 opt-out keeps read-only defaults beside genuine SEP settings ($mode_case)" "$(cat "$sep_root/etc/modprobe.d/omarchy-mac-touchid.conf")"
    ! OMARCHY_MAC_SEP_ROOT=$sep_root PATH="$sep_bin:$PATH" "$work/root/usr/lib/omarchy-mac/sep-readonly" >/dev/null 2>&1 ||
      fail "J313 sep-readonly still refuses genuine administrator SEP settings after opt-out ($mode_case)"
  fi
}

j313_sep_roundtrip empty '' pass
j313_sep_roundtrip comment '# Owner note' pass
j313_sep_roundtrip comment-cont $'# Owner comment \\\noptions apple_sep keystore_only=1' pass
j313_sep_roundtrip other-mod 'options another_module value=3' pass
j313_sep_roundtrip sep-uuid 'options apple_sep os_uuid_hi=0xabcd' fail
j313_sep_roundtrip sep-glob 'options apple_* debug=1' fail
j313_sep_roundtrip sep-alias 'alias custom_sep apple-sep' fail

# Inverse: a saved-header denial followed only by a comment is never stripped
# as package-owned on --write, --sync, or --remove.
machine apple,j313 apple,t8103 apple,arm-platform
sep_v73
mkdir -p "$fixture/etc"
touch "$fixture/etc/touchid-on"
manual_denial=$'# Read-only defaults for retained Apple SEP driver settings.\noptions apple_sep keystore_only=1\n# Owner rationale'
printf '%s\n' "$manual_denial" >"$fixture/etc/modprobe.conf"
run touchid-options --sync && [[ $(<"$fixture/etc/modprobe.conf") == "$manual_denial" ]] ||
  fail 'saved-header denial followed only by a comment is untouched on --sync' "$(cat "$fixture/etc/modprobe.conf")"
run touchid-options --write && (( $(grep -cFx 'options apple_sep keystore_only=1' "$fixture/etc/modprobe.conf") == 2 )) &&
  grep -Fxq '# Owner rationale' "$fixture/etc/modprobe.conf" ||
  fail 'saved-header denial followed only by a comment is preserved on --write' "$(cat "$fixture/etc/modprobe.conf")"
printf '%s\n' "$manual_denial" >"$fixture/etc/modprobe.conf"
rm -f "$fixture/etc/touchid-on"
run touchid-options --remove && [[ $(<"$fixture/etc/modprobe.conf") == "$manual_denial" ]] ||
  fail 'saved-header denial followed only by a comment is untouched on --remove' "$(cat "$fixture/etc/modprobe.conf")"

# Parser failure (persistent or transient awk error) must fail closed without
# modifying modprobe.conf or reporting --is-managed success.
fail_awk_bin=$work/fail-awk-bin
mkdir -p "$fail_awk_bin"
printf '#!/bin/sh\nexit 2\n' >"$fail_awk_bin/awk"
chmod +x "$fail_awk_bin/awk"
touch "$fixture/etc/touchid-on"
printf '%s\n' "# The owner turned on Touch ID; omarchy-mac's disable-fingerprint removes this." \
  'blacklist apple_sep' 'options apple_sep keystore_only=1' \
  'options apple_sep os_uuid_hi=0xabcd' >"$work/expected-modprobe.conf"
cp "$work/expected-modprobe.conf" "$fixture/etc/modprobe.conf"
for operation in --is-managed --remove --write --sync; do
  ! PATH="$fail_awk_bin:$PATH" run touchid-options "$operation" >/dev/null 2>&1 &&
    cmp -s "$work/expected-modprobe.conf" "$fixture/etc/modprobe.conf" ||
    fail "awk failure on active header ($operation) must fail closed byte-identically"
done
printf '%s\n' '# Read-only defaults for retained Apple SEP driver settings.' \
  'options apple_sep keystore_only=1' 'options apple_sep os_uuid_hi=0xabcd' >"$work/expected-modprobe.conf"
cp "$work/expected-modprobe.conf" "$fixture/etc/modprobe.conf"
for operation in --remove --write --sync --migrate; do
  ! PATH="$fail_awk_bin:$PATH" run touchid-options "$operation" >/dev/null 2>&1 &&
    cmp -s "$work/expected-modprobe.conf" "$fixture/etc/modprobe.conf" ||
    fail "awk failure on saved header ($operation) must fail closed byte-identically"
done
real_awk=$(command -v awk)
cat >"$fail_awk_bin/awk" <<SH
#!/bin/sh
if [ ! -e "$work/awk-failed-once" ]; then
  : >"$work/awk-failed-once"
  exit 2
fi
exec "$real_awk" "\$@"
SH
chmod +x "$fail_awk_bin/awk"
rm -f "$work/awk-failed-once"
! PATH="$fail_awk_bin:$PATH" run touchid-options --write >/dev/null 2>&1 &&
  cmp -s "$work/expected-modprobe.conf" "$fixture/etc/modprobe.conf" ||
  fail 'transient first-call awk failure on saved header (--write) must fail closed byte-identically'
# 7.3 read-only SEP (e.g. sep-readonly with keystore_only=1) reports provision_keybag=1 in diag/policy
# with xart_writes=0 and no /dev/sep-bio (and Rust module params have no sysfs files; only C keystore_only does).
machine apple,j316c apple,t6001 apple,arm-platform
sep_v73
mkdir -p "$fixture/module/parameters" "$fixture/driver/test.sep/diag"
echo disabled >"$fixture/driver/test.sep/diag/xart"
for policy_text in 'xart_writes=0 provision_keybag=1 xart_guard=2' 'xart_writes=0 provision_keybag=0' ''; do
  if [[ -n $policy_text ]]; then
    echo "$policy_text" >"$fixture/driver/test.sep/diag/policy"
  else
    rm -f "$fixture/driver/test.sep/diag/policy"
  fi
  rm -f "$fixture/sep-bio"
  echo 1 >"$fixture/module/parameters/keystore_only"
  run touchid-kernel-ready reader || fail "7.3 keystore_only=1 without sep-bio passes reader check (policy=$policy_text)"
  touch "$fixture/sep-bio"
  ! run touchid-kernel-ready reader || fail "7.3 keystore_only=1 with sep-bio present fails reader check (policy=$policy_text)"
  rm -f "$fixture/sep-bio"
  for mode_val in 0 2; do
    echo "$mode_val" >"$fixture/module/parameters/keystore_only"
    ! run touchid-kernel-ready reader || fail "7.3 keystore_only=$mode_val fails reader check (policy=$policy_text)"
  done
done
pass 'guarded M1 boards work cleanly with Linux 7.3+ apple_sep parameters and read-only SEP'

if command -v systemd-analyze >/dev/null; then
  stub_systemd_boot_targets "$work/root"
  mkdir -p "$work/root/usr/bin"
  for command in omarchy-hw-apple-silicon flock install udevadm; do
    printf '#!/bin/sh\nexit 0\n' >"$work/root/usr/bin/$command"
    chmod +x "$work/root/usr/bin/$command"
  done
  for name in status load; do
    systemd-analyze --root="$work/root" verify --man=no "/usr/lib/systemd/system/omarchy-mac-touchid-$name.service" 2>"$work/verify" ||
      fail "systemd accepts the $name unit" "$(cat "$work/verify")"
  done
  pass 'systemd accepts the Touch ID status and load units'
fi

#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"

# setup/m1n1-board.sh rebuilds both stage 2 images on a T8132 image's first boot, and nowhere else.
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin" "$work/run"
cat >"$work/bin/sudo" <<'SH'
#!/bin/bash
exec "$@"
SH
cat >"$work/bin/omarchy-hw-apple-silicon" <<'SH'
#!/bin/bash
[[ -z ${NOT_APPLE:-} ]]
SH
cat >"$work/bin/systemd-detect-virt" <<'SH'
#!/bin/bash
[[ $* == "--quiet --chroot" && -n ${IN_CHROOT:-} ]]
SH
cat >"$work/bin/omarchy-mac-esp" <<SH
#!/bin/bash
[[ \${FAILS:-} != "esp" ]] || exit 1
echo "$work/esp"
SH
for name in update-m1n1 boot-ctxr sync; do
  cat >"$work/bin/$name" <<SH
#!/bin/bash
printf '%s\n' "$name" "\$@" >>"$work/ran"
[[ \${FAILS:-} != $name ]]
SH
done
chmod +x "$work/bin/"*
compatible() { printf '%s\0' "$@" >"$work/compatible"; }
leaf() {
  rm -f "$work/ran"
  env PATH="$work/bin:$PATH" OMARCHY_SYSTEMD_RUN="$work/run" OMARCHY_DEVICE_TREE_COMPATIBLE="$work/compatible" \
    OMARCHY_MAC_BOOT_CTXR="$work/bin/boot-ctxr" OMARCHY_IMAGE_BOOT_REBUILD="$work/rebuild" "$@" \
    bash -euo pipefail -c 'source "$1" || exit 1; echo finished' _ "$ROOT/setup/m1n1-board.sh" >"$work/out" 2>&1 ||
    fail 'the leaf never fails setup-boot' "$(cat "$work/out")"
  grep -Fxq finished "$work/out" || fail 'the leaf returns to setup-boot' "$(cat "$work/out")"
}
ran() { [[ ! -e $work/ran ]] || tr '\n' ' ' <"$work/ran"; }

compatible apple,j604 apple,t8132 apple,arm-platform
leaf
[[ $(ran) == "update-m1n1 boot-ctxr sync -f $work/esp " ]] || fail 'a T8132 first boot rebuilds both images and flushes the system ESP' "$(ran)"
grep -Fq 'ran update-m1n1 and the boot-ctxr.bin rebuild' "$work/out" || fail 'the log identifies both commands' "$(cat "$work/out")"
pass 'a T8132 rebuilds both stage 2 images on an image first boot'

for skip in OMARCHY_IMAGE_BOOT_REBUILD= OMARCHY_MAC_IMAGE_BUILD=1 NOT_APPLE=1 IN_CHROOT=1 "OMARCHY_SYSTEMD_RUN=$work/none" "OMARCHY_DEVICE_TREE_COMPATIBLE=$work/none"; do
  leaf "$skip"
  [[ -z $(ran) ]] || fail "nothing is rebuilt with $skip" "$(ran)"
done
for soc in t8103 t8122 t8140 t6040 t81321; do
  compatible apple,jtest "apple,$soc" apple,arm-platform
  leaf
  [[ -z $(ran) ]] || fail "nothing is rebuilt on $soc" "$(ran)"
done
pass 'later setups, image builds, chroots and every other chip are left alone'

compatible apple,j604 apple,t8132
leaf FAILS=esp
[[ -z $(ran) ]] || fail 'no images are written without a mounted ESP' "$(ran)"
grep -Fq 'mount the system ESP' "$work/out" || fail 'a missing ESP is reported' "$(cat "$work/out")"
leaf FAILS=update-m1n1
[[ $(ran) == "update-m1n1 sync -f $work/esp " ]] || fail 'a failed update-m1n1 skips the confined rebuild and still syncs' "$(ran)"
grep -Fq 'could not rebuild and sync' "$work/out" || fail 'a failed rebuild is reported' "$(cat "$work/out")"
for failure in boot-ctxr sync; do
  leaf FAILS="$failure"
  [[ $(ran) == "update-m1n1 boot-ctxr sync -f $work/esp " ]] || fail "sync runs even on a $failure failure" "$(ran)"
  grep -Fq 'could not rebuild and sync' "$work/out" || fail "a $failure failure is reported" "$(cat "$work/out")"
done
pass 'a failed rebuild is reported and first boot goes on'

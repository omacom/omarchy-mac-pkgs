#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# pacman's systemd hook runs this after installing or upgrading the package.
tmpfiles() { systemd-tmpfiles --create --root="$1" || fail "systemd-tmpfiles applies the package rules in $1"; }
flags_lines() { grep -Ev '^[[:space:]]*(#|$)' "$1"; }

"$ROOT"/install "$work/fresh"
vendor="$work/fresh/usr/share/omarchy-mac/helium/helium-browser-flags.conf"
rule="$work/fresh/usr/lib/tmpfiles.d/omarchy-mac-helium.conf"
helper="$work/fresh/usr/lib/omarchy-mac/helium-default-sync"
hook="$work/fresh/usr/share/libalpm/hooks/92-omarchy-mac-helium-default.hook"
remove_hook="$work/fresh/usr/share/libalpm/hooks/92-omarchy-mac-helium-default-remove.hook"
[[ -f $vendor && ! -L $vendor && $(stat -c %a "$vendor") == "644" ]] ||
  fail 'stages the vendor Helium flags file with mode 644'
[[ -f $rule && ! -L $rule && $(stat -c %a "$rule") == "644" ]] ||
  fail 'stages the Helium tmpfiles rule with mode 644'
[[ -x $helper && $(stat -c %a "$helper") == "755" ]] ||
  fail 'stages helium-default-sync executable with mode 755'
[[ -f $hook && ! -L $hook && $(stat -c %a "$hook") == "644" ]] ||
  fail 'stages the Helium default sync pacman hook with mode 644'
[[ -f $remove_hook && ! -L $remove_hook && $(stat -c %a "$remove_hook") == "644" ]] ||
  fail 'stages the Helium default remove pacman hook with mode 644'

tmpfiles "$work/fresh"
target="$work/fresh/etc/helium-browser-flags.conf"
cmp -s "$target" "$vendor" || fail 'a fresh install gets the vendor Helium flags default'

expected_disable='--disable-features=WaylandWpColorManagerV1'
grep -Fxq -- "$expected_disable" "$target" || fail 'disables WaylandWpColorManagerV1 to avoid forced FP16 HDR on SDR'
! grep -Eq '^--enable-features=' "$target" || fail 'drops inert --enable-features entries'
! grep -Eq '^--enable-hardware-overlays=' "$target" || fail 'drops unsafe --enable-hardware-overlays flag'
(( $(flags_lines "$target" | grep -c -- '^--disable-features=') == 1 )) || fail 'ships exactly one --disable-features line'
(( $(flags_lines "$target" | wc -l) == 1 )) || fail 'ships only the single expected Helium flag line'
! grep -Eq '\$\(|`' "$target" || fail 'avoids shell substitution tokens that helium-wrapper rejects'
pass 'a fresh install stages and copies the Apple Silicon Helium SDR default flag'

# Parse with helium-wrapper's append_flags_file logic (SYS_CONF before USR_CONF).
FLAGS=()
append_flags_file() {
  local file=$1 line safe_line token
  [[ -r $file ]] || return 0
  while IFS= read -r line; do
    [[ $line =~ ^[[:space:]]*(#|$) ]] && continue
    case $line in
      *\$\(*|*\`*) fail "unsafe token in $file: $line" ;;
    esac
    set -f
    safe_line=${line//$/\\$}
    safe_line=${safe_line//~/\\~}
    eval "set -- $safe_line"
    set +f
    for token in "$@"; do
      FLAGS+=("$token")
    done
  done <"$file"
}
printf '%s\n' '--disable-features=' '--ozone-platform=wayland' >"$work/user-flags.conf"
append_flags_file "$target"
append_flags_file "$work/user-flags.conf"
(( ${#FLAGS[@]} == 3 )) || fail 'helium-wrapper yields the system flag plus user flags' "${FLAGS[*]}"
[[ ${FLAGS[0]} == "$expected_disable" && ${FLAGS[1]} == "--disable-features=" && ${FLAGS[2]} == "--ozone-platform=wayland" ]] ||
  fail 'helium-wrapper preserves exact flag order with user overrides last' "${FLAGS[*]}"
pass 'helium-wrapper parses the vendor flag cleanly ahead of user overrides'

# Administrator configs, empty opt-outs, symlinks and later edits stay untouched.
"$ROOT"/install "$work/admin"
mkdir -p "$work/admin/etc"
printf '# local opt-out\n' >"$work/admin/etc/helium-browser-flags.conf"
tmpfiles "$work/admin"
[[ $(<"$work/admin/etc/helium-browser-flags.conf") == "# local opt-out" ]] ||
  fail 'an administrator helium-browser-flags.conf stays'

"$ROOT"/install "$work/empty"
mkdir -p "$work/empty/etc"
: >"$work/empty/etc/helium-browser-flags.conf"
tmpfiles "$work/empty"
[[ ! -s $work/empty/etc/helium-browser-flags.conf ]] || fail 'an empty opt-out file stays empty'

"$ROOT"/install "$work/link"
mkdir -p "$work/link/etc"
printf '%s\n' '--disable-gpu' >"$work/link-target"
ln -s "$work/link-target" "$work/link/etc/helium-browser-flags.conf"
tmpfiles "$work/link"
[[ -L $work/link/etc/helium-browser-flags.conf && $(<"$work/link-target") == "--disable-gpu" ]] ||
  fail 'a symlinked helium-browser-flags.conf and its target stay'

printf '%s\n' '--disable-features=' >"$target"
tmpfiles "$work/fresh"
[[ $(<"$target") == "--disable-features=" ]] ||
  fail 'a later edit survives the next upgrade'
pass 'an administrator helium-browser-flags.conf, empty opt-out, symlink or later edit is never overwritten by tmpfiles'

# Sync helper and pacman hooks: update or withdraw untouched released copies on
# Apple Silicon only, leaving edits, empty opt-outs, symlinks and non-Macs alone.
grep -Fxq 'Target = omarchy-mac' "$hook" || fail 'sync hook triggers on omarchy-mac'
grep -Fxq 'Operation = Install' "$hook" || fail 'sync hook runs on install'
grep -Fxq 'Operation = Upgrade' "$hook" || fail 'sync hook runs on upgrade'
grep -Fxq 'When = PostTransaction' "$hook" || fail 'sync hook runs PostTransaction'
grep -Fq 'systemd-detect-virt --quiet --chroot' "$hook" || fail 'sync hook skips chroots'
grep -Fq '! systemd-notify --booted' "$hook" || fail 'sync hook skips unbooted roots'
grep -Fq '/usr/lib/omarchy-mac/helium-default-sync' "$hook" || fail 'sync hook invokes helium-default-sync'

grep -Fxq 'Target = omarchy-mac' "$remove_hook" || fail 'remove hook triggers on omarchy-mac'
grep -Fxq 'Operation = Remove' "$remove_hook" || fail 'remove hook runs on remove'
grep -Fxq 'When = PreTransaction' "$remove_hook" || fail 'remove hook runs PreTransaction'
grep -Fq 'systemd-detect-virt --quiet --chroot' "$remove_hook" || fail 'remove hook skips chroots'
grep -Fq '! systemd-notify --booted' "$remove_hook" || fail 'remove hook skips unbooted roots'
grep -Fq '/usr/lib/omarchy-mac/helium-default-sync --remove' "$remove_hook" || fail 'remove hook invokes helium-default-sync --remove'

mkdir -p "$work/bin"
cat >"$work/bin/omarchy-hw-platform" <<'STUB'
#!/bin/bash
echo "${PLATFORM:-aarch64-apple}"
STUB
stub_apple_predicate "$work/bin"
printf '#!/bin/bash\necho "Broadcom [14e4:4433]"\n' >"$work/bin/lspci"
printf '#!/bin/bash\nexit 0\n' >"$work/bin/systemctl"
chmod +x "$work/bin/"*
export PATH="$work/bin:$PATH"

# Upgrade case: an untouched copy of this release's default is replaced when a
# later release ships a new vendor default, preserving mode and idempotency.
"$ROOT"/install "$work/upgrade"
tmpfiles "$work/upgrade"
cp "$work/upgrade/etc/helium-browser-flags.conf" "$work/prior-default.conf"
chmod 640 "$work/upgrade/etc/helium-browser-flags.conf"
printf '# Simulated later omarchy-mac default\n--disable-features=LaterTestFeature\n' \
  >"$work/upgrade/usr/share/omarchy-mac/helium/helium-browser-flags.conf"

PLATFORM=x86 "$work/upgrade/usr/lib/omarchy-mac/helium-default-sync" "$work/upgrade"
cmp -s "$work/upgrade/etc/helium-browser-flags.conf" "$work/prior-default.conf" ||
  fail 'helium-default-sync does nothing off Apple Silicon'

"$work/upgrade/usr/lib/omarchy-mac/helium-default-sync" "$work/upgrade" >"$work/sync-out"
cmp -s "$work/upgrade/etc/helium-browser-flags.conf" "$work/upgrade/usr/share/omarchy-mac/helium/helium-browser-flags.conf" ||
  fail 'helium-default-sync replaces an untouched copy of a prior default with the new default'
[[ $(stat -c %a "$work/upgrade/etc/helium-browser-flags.conf") == "640" ]] ||
  fail 'helium-default-sync preserves file mode on replacement'
[[ -z $(find "$work/upgrade/etc" -name '.helium-browser-flags.conf.*') ]] ||
  fail 'helium-default-sync leaves no temporary file behind'
grep -q "Updated $work/upgrade/etc/helium-browser-flags.conf" "$work/sync-out" ||
  fail 'helium-default-sync reports the replacement'
"$work/upgrade/usr/lib/omarchy-mac/helium-default-sync" "$work/upgrade" >"$work/sync-out2"
[[ ! -s $work/sync-out2 ]] || fail 'a second sync run is a no-op' "$(<"$work/sync-out2")"

# omarchy-mac-setup-system also invokes helium-default-sync.
"$ROOT"/install "$work/setup-upgrade"
tmpfiles "$work/setup-upgrade"
printf '# Simulated later default via setup\n' \
  >"$work/setup-upgrade/usr/share/omarchy-mac/helium/helium-browser-flags.conf"
"$work/setup-upgrade/usr/bin/omarchy-mac-setup-system" "$work/setup-upgrade" >"$work/setup-out"
cmp -s "$work/setup-upgrade/etc/helium-browser-flags.conf" "$work/setup-upgrade/usr/share/omarchy-mac/helium/helium-browser-flags.conf" ||
  fail 'omarchy-mac-setup-system replaces an untouched prior default'
grep -q "Updated $work/setup-upgrade/etc/helium-browser-flags.conf" "$work/setup-out" ||
  fail 'omarchy-mac-setup-system reports the replacement'

# Edited copies, empty opt-outs, symlinks and missing files stay untouched on sync.
"$ROOT"/install "$work/sync-edited"
tmpfiles "$work/sync-edited"
printf '\n' >>"$work/sync-edited/etc/helium-browser-flags.conf"
cp "$work/sync-edited/etc/helium-browser-flags.conf" "$work/edited-expected"
printf '# Newer default\n' >"$work/sync-edited/usr/share/omarchy-mac/helium/helium-browser-flags.conf"
"$work/sync-edited/usr/lib/omarchy-mac/helium-default-sync" "$work/sync-edited"
cmp -s "$work/sync-edited/etc/helium-browser-flags.conf" "$work/edited-expected" ||
  fail 'helium-default-sync leaves a one-byte-edited copy alone'

"$ROOT"/install "$work/sync-empty"
mkdir -p "$work/sync-empty/etc"
: >"$work/sync-empty/etc/helium-browser-flags.conf"
printf '# Newer default\n' >"$work/sync-empty/usr/share/omarchy-mac/helium/helium-browser-flags.conf"
"$work/sync-empty/usr/lib/omarchy-mac/helium-default-sync" "$work/sync-empty"
[[ -f $work/sync-empty/etc/helium-browser-flags.conf && ! -s $work/sync-empty/etc/helium-browser-flags.conf ]] ||
  fail 'helium-default-sync leaves an empty opt-out file alone'

"$ROOT"/install "$work/sync-link"
mkdir -p "$work/sync-link/etc"
cp "$work/prior-default.conf" "$work/sync-link-target"
ln -s "$work/sync-link-target" "$work/sync-link/etc/helium-browser-flags.conf"
printf '# Newer default\n' >"$work/sync-link/usr/share/omarchy-mac/helium/helium-browser-flags.conf"
"$work/sync-link/usr/lib/omarchy-mac/helium-default-sync" "$work/sync-link"
[[ -L $work/sync-link/etc/helium-browser-flags.conf ]] && cmp -s "$work/sync-link-target" "$work/prior-default.conf" ||
  fail 'helium-default-sync leaves a symlink and its target alone'

"$ROOT"/install "$work/sync-missing"
"$work/sync-missing/usr/lib/omarchy-mac/helium-default-sync" "$work/sync-missing"
[[ ! -e $work/sync-missing/etc/helium-browser-flags.conf ]] ||
  fail 'helium-default-sync creates no file when missing'
pass 'helium-default-sync and setup replace untouched prior defaults on Apple Silicon and preserve edits, empty opt-outs and symlinks'

# Withdrawal cases: --remove (uninstall hook) and missing vendor file (future
# withdrawal) remove untouched released copies while keeping edits/empty/links.
"$ROOT"/install "$work/withdraw-rm"
tmpfiles "$work/withdraw-rm"
PLATFORM=x86 "$work/withdraw-rm/usr/lib/omarchy-mac/helium-default-sync" --remove "$work/withdraw-rm"
[[ -f $work/withdraw-rm/etc/helium-browser-flags.conf ]] ||
  fail 'helium-default-sync --remove does nothing off Apple Silicon'
"$work/withdraw-rm/usr/lib/omarchy-mac/helium-default-sync" --remove "$work/withdraw-rm" >/dev/null
[[ ! -e $work/withdraw-rm/etc/helium-browser-flags.conf ]] ||
  fail 'helium-default-sync --remove removes an untouched released copy'

"$ROOT"/install "$work/withdraw-vendor"
tmpfiles "$work/withdraw-vendor"
rm -f "$work/withdraw-vendor/usr/share/omarchy-mac/helium/helium-browser-flags.conf"
"$work/withdraw-vendor/usr/lib/omarchy-mac/helium-default-sync" "$work/withdraw-vendor" >/dev/null
[[ ! -e $work/withdraw-vendor/etc/helium-browser-flags.conf ]] ||
  fail 'helium-default-sync withdraws an untouched released copy when the vendor default is retired'

"$work/sync-edited/usr/lib/omarchy-mac/helium-default-sync" --remove "$work/sync-edited"
cmp -s "$work/sync-edited/etc/helium-browser-flags.conf" "$work/edited-expected" ||
  fail 'helium-default-sync --remove preserves an edited copy'
"$work/sync-empty/usr/lib/omarchy-mac/helium-default-sync" --remove "$work/sync-empty"
[[ -f $work/sync-empty/etc/helium-browser-flags.conf && ! -s $work/sync-empty/etc/helium-browser-flags.conf ]] ||
  fail 'helium-default-sync --remove preserves an empty opt-out file'
"$work/sync-link/usr/lib/omarchy-mac/helium-default-sync" --remove "$work/sync-link"
[[ -L $work/sync-link/etc/helium-browser-flags.conf ]] && cmp -s "$work/sync-link-target" "$work/prior-default.conf" ||
  fail 'helium-default-sync --remove preserves a symlink and its target'
pass 'helium-default-sync withdraws untouched copies cleanly on removal or retirement while preserving user files'

# omarchy-mac-setup-user keeps disabling AcceleratedVideoDecoder on Chromium/Brave,
# while leaving Helium's flags untouched.
mkdir -p "$work/home/.config"
printf '%s\n' '--ozone-platform=wayland' >"$work/home/.config/helium-browser-flags.conf"
printf '%s\n' '--ozone-platform=wayland' >"$work/home/.config/chromium-flags.conf"
HOME="$work/home" XDG_CONFIG_HOME="$work/home/.config" \
  XDG_STATE_HOME="$work/home/.local/state" XDG_RUNTIME_DIR="$work/no-session" \
  "$work/fresh/usr/bin/omarchy-mac-setup-user" "$work/fresh" >/dev/null
[[ $(<"$work/home/.config/helium-browser-flags.conf") == "--ozone-platform=wayland" ]] ||
  fail 'omarchy-mac-setup-user leaves helium-browser-flags.conf alone'
grep -Fxq -- '--disable-features=AcceleratedVideoDecoder' "$work/home/.config/chromium-flags.conf" ||
  fail 'omarchy-mac-setup-user still patches chromium-flags.conf'
pass 'omarchy-mac-setup-user leaves Helium flags untouched while keeping existing Chromium handling'

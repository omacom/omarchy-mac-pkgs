#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# While the owner has Touch ID on, sudo's and polkit's stacks carry
# pam_aurora_touchid after their system-auth include, so a password there
# re-arms a locked Touch ID; turning Touch ID off takes it out again.
"$ROOT/install" "$work/root"
units=$work/root/usr/lib/systemd/system
unit=omarchy-mac-touchid-pam.service
[[ -f $units/$unit && $(readlink "$units/multi-user.target.wants/$unit") == "../$unit" ]] &&
  grep -Fxq 'ExecStart=/usr/lib/omarchy-mac/touchid-pam' "$units/$unit" && [[ -x $work/root/usr/lib/omarchy-mac/touchid-pam ]] ||
  fail 'the sync runs at every boot without enabling'
[[ ! -e $units/omarchy-mac-touchid-pam.path ]] || fail "nothing rewrites the stacks while Omarchy's own setup edits them"
hook=$work/root/usr/share/libalpm/hooks/91-omarchy-mac-touchid-pam.hook
grep -Fxq 'Target = usr/lib/security/pam_aurora_touchid.so' "$hook" && grep -Fq 'systemd-detect-virt --quiet --chroot ||' "$hook" ||
  fail 'an update that brings the module syncs at once, and never in a chroot'
removal=$work/root/usr/share/libalpm/hooks/91-omarchy-mac-touchid-pam-remove.hook
grep -Fxq 'Operation = Remove' "$removal" && grep -Fxq 'When = PreTransaction' "$removal" && grep -Fxq 'AbortOnFail' "$removal" &&
  grep -Fxq 'Exec = /usr/lib/omarchy-mac/touchid-pam --remove' "$removal" ||
  fail 'removing the package or the module takes the lines out first, and stops if that fails'
grep -Fxq 'Before=systemd-user-sessions.service' "$units/$unit" || fail "the boot sync finishes before anyone can log in and run Omarchy's setup"
consent=$units/aurora-touchid-rearm@.service.d/50-omarchy-mac-touchid.conf
grep -Fxq 'ConditionPathExists=/etc/omarchy-mac/touchid-on' "$consent" && grep -Fxq 'ConditionPathExists=/dev/sep-bio-rearm' "$consent" ||
  fail "the helper answers only on the owner's record and a kernel with the re-arm node"
pass 'the sync, its boot unit, its pacman hooks and the helper condition are staged'

mkdir -p "$work/bin" "$work/pam.d" "$work/etc"
printf '#!/bin/sh\n[ ! -e "%s" ]\n' "$work/not-a-mac" >"$work/bin/omarchy-hw-apple-silicon"
chmod +x "$work/bin/omarchy-hw-apple-silicon"
touch "$work/pam_aurora_touchid.so"
sync() {
  OMARCHY_MAC_TOUCHID_AGREED=$work/etc/touchid-on OMARCHY_MAC_PAMD=$work/pam.d \
    OMARCHY_MAC_TOUCHID_PAM_MODULE=$work/pam_aurora_touchid.so \
    OMARCHY_MAC_TOUCHID_PAM_LOCK=$work/run/touchid-pam.lock PATH="$work/bin:$PATH" \
    "$ROOT/lib/touchid-pam" "$@" >"$work/out" 2>&1
}
module='-auth      optional                    pam_aurora_touchid.so'
marker='# omarchy-mac: a password here re-arms Touch ID; turning Touch ID off removes this'

# Arch's sudo, and polkit as Omarchy's fingerprint setup writes it.
cat >"$work/sudo" <<'EOF'
#%PAM-1.0
auth      [success=1 default=ignore] pam_exec.so quiet /usr/bin/omarchy-hw-laptop-closed
auth      sufficient pam_fprintd.so
auth		include		system-auth
account		include		system-auth
session		include		system-auth
EOF
cat >"$work/polkit-1" <<'EOF'
auth      [success=1 default=ignore] pam_exec.so quiet /usr/bin/omarchy-hw-laptop-closed
auth      sufficient pam_fprintd.so
auth      include system-auth

account   include system-auth
password  include system-auth
session   include system-auth
EOF
cp "$work/sudo" "$work/polkit-1" "$work/pam.d/"
chmod 0640 "$work/pam.d/sudo"

sync || fail 'nothing to do on a Mac whose owner has not turned Touch ID on' "$(cat "$work/out")"
cmp -s "$work/sudo" "$work/pam.d/sudo" && cmp -s "$work/polkit-1" "$work/pam.d/polkit-1" ||
  fail 'stacks stay as they are without the owner'\''s record'
pass 'without the record nothing changes'

touch "$work/etc/touchid-on"
sync || fail 'the lines are added' "$(cat "$work/out")"
for service in sudo polkit-1; do
  file=$work/pam.d/$service
  [[ $(grep -Fxc -- "$module" "$file") == 1 ]] || fail "$service carries the module once"
  after=$(grep -A2 -E '^auth[[:space:]]+include[[:space:]]+system-auth' "$file" | tail -2)
  [[ $after == "$marker"$'\n'"$module" ]] || fail "$service has the module straight after its system-auth include" "$after"
  diff <(grep -Fxv -e "$module" -e "$marker" "$file") "$work/$service" >/dev/null ||
    fail "$service keeps every other line, in order"
done
[[ $(stat -c %a "$work/pam.d/sudo") == 640 ]] || fail 'the stack keeps its mode'
cp "$work/pam.d/sudo" "$work/sudo.once"
sync && cmp -s "$work/sudo.once" "$work/pam.d/sudo" || fail 'a second run changes nothing'
pass 'with the record the module follows the system-auth include of sudo and polkit, once, and the rest stays'

rm "$work/etc/touchid-on"
sync || fail 'the lines are removed' "$(cat "$work/out")"
cmp -s "$work/sudo" "$work/pam.d/sudo" && cmp -s "$work/polkit-1" "$work/pam.d/polkit-1" ||
  fail 'turning Touch ID off gives back the stacks as they were'
touch "$work/etc/touchid-on"
sync && sync --remove && cmp -s "$work/sudo" "$work/pam.d/sudo" && cmp -s "$work/polkit-1" "$work/pam.d/polkit-1" ||
  fail '--remove takes them out whatever the record says'
sync && mv "$work/pam_aurora_touchid.so" "$work/gone.so" && sync && cmp -s "$work/sudo" "$work/pam.d/sudo" ||
  fail 'without the module the lines go'
mv "$work/gone.so" "$work/pam_aurora_touchid.so"
rm "$work/etc/touchid-on"
pass 'without the record or the module, or with --remove, the module and its comment go, and nothing else'

# Only the managed block is ours: an administrator's own line stays, and the
# block goes even when the include it followed has changed.
printf 'auth include system-auth\n%s\naccount include system-auth\n' "$module" >"$work/own"
cp "$work/own" "$work/pam.d/sudo"
sync && cmp -s "$work/own" "$work/pam.d/sudo" || fail "an administrator's own module line is never removed"
printf 'auth substack system-auth\n%s\n%s\naccount include system-auth\n' "$marker" "$module" >"$work/pam.d/sudo"
sync && [[ $(<"$work/pam.d/sudo") == $'auth substack system-auth\naccount include system-auth' ]] ||
  fail 'the managed block goes even after its include changed' "$(<"$work/pam.d/sudo")"
cp "$work/sudo" "$work/pam.d/sudo"
pass 'only the managed block is ever removed'

# A block that auth lines now follow (an added factor, say) is withdrawn;
# lines Linux-PAM reads in any case or indented count as auth lines.
touch "$work/etc/touchid-on"
for extra in 'auth required pam_u2f.so' '  AUTH required pam_u2f.so'; do
  printf 'auth include system-auth\n%s\n%s\n%s\naccount include system-auth\n' "$marker" "$module" "$extra" >"$work/pam.d/sudo"
  sync && [[ $(<"$work/pam.d/sudo") == "auth include system-auth"$'\n'"$extra"$'\n'"account include system-auth" ]] &&
    grep -Fq 'taken out' "$work/out" || fail 'a re-arm with an auth line after it is withdrawn' "$extra"
done
printf '  Auth   Include   system-auth\naccount include system-auth\n' >"$work/pam.d/sudo"
sync && [[ $(grep -Fxc -- "$module" "$work/pam.d/sudo") == 1 ]] || fail 'an indented, capitalised include counts'
rm "$work/etc/touchid-on"
cp "$work/sudo" "$work/pam.d/sudo"
pass 'every sync checks the placement, as Linux-PAM reads the stack'

touch "$work/etc/touchid-on"
rm "$work/pam.d/polkit-1"
for stack in 'auth include system-auth\nauth include system-auth' 'auth include system-auth\nauth required pam_u2f.so' \
  'auth [success=1 default=ignore] pam_exec.so quiet /bin/true\nauth required pam_deny.so'; do
  printf "$stack\naccount include system-auth\n" >"$work/odd"
  cp "$work/odd" "$work/pam.d/sudo"
  sync || fail 'a stack it cannot place the line in is not an error' "$(cat "$work/out")"
  cmp -s "$work/odd" "$work/pam.d/sudo" && grep -Fq "isn't its only 'auth include system-auth'" "$work/out" ||
    fail 'a stack whose last auth line is not its only system-auth include stays as it is and says why' "$stack"
done
[[ ! -e $work/pam.d/polkit-1 ]] || fail 'a missing polkit stack is not created'
ln -sfn "$work/sudo" "$work/pam.d/polkit-1"
sync && [[ -L $work/pam.d/polkit-1 ]] && cmp -s "$work/sudo" "$work/pam.d/polkit-1" || fail 'a symlinked stack is left alone'
pass 'a stack where the include is not the single last auth line, a missing one and a symlink are left alone'

cp "$work/sudo" "$work/pam.d/sudo"
rm "$work/pam.d/polkit-1"
printf '#!/bin/sh\nexit 2\n' >"$work/bin/awk"
chmod +x "$work/bin/awk"
! sync && cmp -s "$work/sudo" "$work/pam.d/sudo" || fail 'an edit that fails never writes the stack, and says so'
rm "$work/bin/awk"
pass 'a failed edit leaves sudo as it was'

touch "$work/not-a-mac"
sync && cmp -s "$work/sudo" "$work/pam.d/sudo" || fail 'off a Mac it changes nothing'
pass 'off a Mac nothing changes'
rm -f "$work/not-a-mac"

# Local root login stacks (greetd, serving omarchy-login, and console login) get
# the managed block after their single trailing system-local-login include, while
# system-auth and sshd stay untouched.
cat >"$work/greetd" <<'EOF'
#%PAM-1.0

auth       required     pam_securetty.so
auth       requisite    pam_nologin.so
auth       include      system-local-login
account    include      system-local-login
session    include      system-local-login
EOF
cat >"$work/login" <<'EOF'
#%PAM-1.0

auth       requisite    pam_nologin.so
auth       include      system-local-login
account    include      system-local-login
session    include      system-local-login
password   include      system-local-login
EOF
cat >"$work/omarchy-login" <<'EOF'
#%PAM-1.0
auth      include   greetd
account   include   greetd
session   include   greetd
EOF
cat >"$work/greetd-greeter" <<'EOF'
#%PAM-1.0
auth      include   greetd
account   include   greetd
session   include   greetd
EOF
cat >"$work/sshd" <<'EOF'
#%PAM-1.0
auth      include   system-remote-login
account   include   system-remote-login
EOF
cat >"$work/system-auth" <<'EOF'
#%PAM-1.0
auth       [success=1 default=bad]     pam_unix.so try_first_pass nullok
auth       [default=die]               pam_faillock.so authfail deny=10 unlock_time=120
auth       optional                    pam_permit.so
auth       required                    pam_faillock.so authsucc
EOF
rm -f "$work/pam.d/"*
cp "$work/sudo" "$work/polkit-1" "$work/greetd" "$work/login" "$work/omarchy-login" "$work/greetd-greeter" "$work/sshd" "$work/system-auth" "$work/pam.d/"
touch "$work/etc/touchid-on"
sync || fail 'local login stacks get the re-arm block alongside sudo and polkit' "$(cat "$work/out")"
for service in greetd login; do
  file=$work/pam.d/$service
  [[ $(grep -Fxc -- "$module" "$file") == 1 ]] || fail "$service carries the module once"
  after=$(grep -A2 -E '^auth[[:space:]]+include[[:space:]]+system-local-login' "$file" | tail -2)
  [[ $after == "$marker"$'\n'"$module" ]] || fail "$service has the module straight after its system-local-login include" "$after"
  diff <(grep -Fxv -e "$module" -e "$marker" "$file") "$work/$service" >/dev/null ||
    fail "$service keeps every other line, in order"
done
cmp -s "$work/sshd" "$work/pam.d/sshd" && cmp -s "$work/system-auth" "$work/pam.d/system-auth" ||
  fail 'sshd and system-auth are never modified'
cp "$work/pam.d/greetd" "$work/greetd.once"
cp "$work/pam.d/login" "$work/login.once"
sync && cmp -s "$work/greetd.once" "$work/pam.d/greetd" && cmp -s "$work/login.once" "$work/pam.d/login" ||
  fail 'local login stacks are idempotent on a second sync'
pass 'with the record greetd and login carry the module after system-local-login, leaving sshd and system-auth untouched'

# A trailing auth line in greetd's wrapper (omarchy-login or greetd-greeter) or a
# symlinked wrapper withdraws the block from greetd while keeping login intact,
# while Omarchy's shipped guarded pam_gnome_keyring unlock in omarchy-login is accepted.
cat >"$work/pam.d/omarchy-login" <<'EOF'
#%PAM-1.0
auth      include                     greetd
auth      [success=ignore ignore=ignore default=1]  pam_exec.so quiet quiet_log /bin/sh -c [PATH=/usr/bin; test -n "$PAM_USER" && home=$(getent passwd "$PAM_USER" | cut -d: -f6) && test -n "$home" && test -f "$home/.local/share/keyrings/login.keyring"]
-auth     optional                    pam_gnome_keyring.so
account   include                     greetd
session   required                    pam_env.so conffile=/usr/share/omarchy/default/splash/login-session.env readenv=0
session   include                     greetd
-session  optional                    pam_gnome_keyring.so auto_start
EOF
sync && [[ $(grep -Fxc -- "$module" "$work/pam.d/greetd") == 1 ]] ||
  fail 'shipped omarchy-login with guarded pam_gnome_keyring keeps the block in greetd' "$(cat "$work/out")"
printf 'auth include greetd\n-auth optional pam_gnome_keyring.so\naccount include greetd\n' >"$work/pam.d/omarchy-login"
sync && [[ $(grep -Fxc -- "$module" "$work/pam.d/greetd") == 1 ]] ||
  fail 'omarchy-login with bare optional pam_gnome_keyring keeps the block in greetd' "$(cat "$work/out")"
# omacom/omarchy#22516's fingerprint block before the include keeps the block in greetd:
# a fingerprint conversation ends before greetd's stack, a password one jumps to the include.
gate='auth      [success=ignore ignore=ignore default=3]  pam_exec.so quiet quiet_log /usr/bin/omarchy-login-fingerprint'
reader='-auth     [success=1 default=ignore]                pam_fprintd.so max-tries=3 timeout=3'
deny='auth      [cred_err=ignore default=die]             pam_deny.so'
done_line='auth      [success=done ignore=ignore default=die]  pam_exec.so quiet quiet_log /usr/bin/true'
fingerprint=$gate$'\n'$reader$'\n'$deny$'\n'$done_line
cat >"$work/fingerprint-login" <<'EOF'
#%PAM-1.0
# Fingerprint, when the login screen asks for it (omarchy-login-fingerprint).
auth      [success=ignore ignore=ignore default=3]  pam_exec.so quiet quiet_log /usr/bin/omarchy-login-fingerprint
-auth     [success=1 default=ignore]                pam_fprintd.so max-tries=3 timeout=3
auth      [cred_err=ignore default=die]             pam_deny.so
auth      [success=done ignore=ignore default=die]  pam_exec.so quiet quiet_log /usr/bin/true
auth      include                     greetd
auth      [success=ignore ignore=ignore default=1]  pam_exec.so quiet quiet_log /bin/sh -c [PATH=/usr/bin; test -n "$PAM_USER" && home=$(getent passwd "$PAM_USER" | cut -d: -f6) && test -n "$home" && test -f "$home/.local/share/keyrings/login.keyring"]
-auth     optional                    pam_gnome_keyring.so
account   include                     greetd
session   required                    pam_env.so conffile=/usr/share/omarchy/default/splash/login-session.env readenv=0
session   include                     greetd
-session  optional                    pam_gnome_keyring.so auto_start
EOF
[[ $(grep -E '^-?auth' "$work/fingerprint-login" | head -4) == "$fingerprint" ]] ||
  fail 'the fixture carries the same four lines as the cases below'
for safe_wrapper in \
  "$(<"$work/fingerprint-login")" \
  $'\tAUTH [default=3   success=ignore ignore=ignore]\tpam_exec.so  quiet quiet_log /usr/bin/omarchy-login-fingerprint  \n-Auth [ default=ignore success=1 ] pam_fprintd.so max-tries=3 timeout=3\nauth [default=die cred_err=ignore] pam_deny.so\naccount include greetd\nauth [ignore=ignore default=die success=done] pam_exec.so quiet quiet_log /usr/bin/true\nauth include greetd'; do
  printf '%s\n' "$safe_wrapper" >"$work/pam.d/omarchy-login"
  sync && [[ $(grep -Fxc -- "$module" "$work/pam.d/greetd") == 1 ]] ||
    fail "omarchy-login with the login screen's fingerprint block keeps the block in greetd" "$safe_wrapper"$'\n'"$(cat "$work/out")"
done
for unsafe_fingerprint in \
  "${fingerprint/default=3/default=2}" \
  "${fingerprint/success=done/success=ok}" \
  "${fingerprint/cred_err=ignore/cred_err=ok}" \
  "${fingerprint/'[success=1 default=ignore]'/'[success=1 default=ignore default=ignore]'}" \
  "${fingerprint/'[success=1 default=ignore]'/'[success=1 default=ignore new_authtok_reqd=ok]'}" \
  "${fingerprint/'[success=ignore ignore=ignore default=3]'/'[SUCCESS=ignore ignore=ignore default=3]'}" \
  "${fingerprint/\/usr\/bin\/omarchy-login-fingerprint//tmp/omarchy-login-fingerprint}" \
  "${fingerprint/\/usr\/bin\/omarchy-login-fingerprint/\/usr\/bin\/true}" \
  "${fingerprint/quiet_log \/usr\/bin\/omarchy-login-fingerprint/quiet_log expose_authtok /usr/bin/omarchy-login-fingerprint}" \
  "${fingerprint/\/usr\/bin\/true/\/usr\/bin\/omarchy-login-fingerprint}" \
  "${fingerprint/-auth /auth }" \
  "${fingerprint/pam_fprintd.so/pam_u2f.so}" \
  "${fingerprint/pam_deny.so/pam_permit.so}" \
  "${fingerprint/timeout=3/timeout=3 debug}" \
  "$gate"$'\n'"$reader"$'\n'"$done_line" \
  "$fingerprint"$'\nauth required pam_u2f.so' \
  $'auth required pam_u2f.so\n'"$fingerprint"; do
  wrapper_text=$unsafe_fingerprint$'\nauth include greetd\naccount include greetd'
  printf '%s\n' "$wrapper_text" >"$work/pam.d/omarchy-login"
  sync && cmp -s "$work/greetd" "$work/pam.d/greetd" && grep -Fq 'omarchy-login has auth lines outside' "$work/out" ||
    fail 'a changed fingerprint block before the include withdraws the block from greetd' "$wrapper_text"$'\n'"$(cat "$work/out")"
done
printf 'auth include greetd\n%s\naccount include greetd\n' "$fingerprint" >"$work/pam.d/omarchy-login"
sync && cmp -s "$work/greetd" "$work/pam.d/greetd" && grep -Fq 'omarchy-login has auth lines outside' "$work/out" ||
  fail 'the fingerprint block after the include withdraws the block from greetd' "$(cat "$work/out")"
cp "$work/fingerprint-login" "$work/pam.d/greetd-greeter"
cp "$work/omarchy-login" "$work/pam.d/omarchy-login"
sync && [[ $(grep -Fxc -- "$module" "$work/pam.d/greetd") == 1 ]] ||
  fail 'the fingerprint block is accepted in greetd-greeter too' "$(cat "$work/out")"
cp "$work/greetd-greeter" "$work/pam.d/greetd-greeter"
pass "greetd keeps the block beside the login screen's fingerprint block, exactly as omacom/omarchy#22516 writes it, and nothing else"
for unsafe_wrapper in \
  $'auth include greetd\nauth required pam_u2f.so\naccount include greetd' \
  $'auth include greetd\nauth [success=ignore ignore=ignore default=1] pam_exec.so quiet /bin/true\nauth required pam_u2f.so\naccount include greetd' \
  $'auth include greetd\nauth [success=ignore ignore=ignore default=2] pam_exec.so quiet /bin/true\n-auth optional pam_gnome_keyring.so\naccount include greetd' \
  $'auth include greetd\nauth [success=ok ignore=ignore default=1] pam_exec.so quiet /bin/true\n-auth optional pam_gnome_keyring.so\naccount include greetd' \
  $'auth include greetd\nauth [success=ignore ignore=ignore default=1] pam_exec.so expose_authtok /bin/true\n-auth optional pam_gnome_keyring.so\naccount include greetd' \
  $'auth include greetd\nauth [success=ignore ignore=ignore default=1] pam_exec.so quiet /bin/true\naccount include greetd' \
  $'auth include greetd\n-auth required pam_gnome_keyring.so\naccount include greetd' \
  $'auth include greetd\n-auth optional pam_gnome_keyring.so\nauth required pam_u2f.so\naccount include greetd' \
  $'auth include greetd\n-auth optional pam_gnome_keyring.so \\\naccount include greetd' \
  $'auth include greetd\n-auth optional pam_gnome_keyring.so \\  \naccount include greetd' \
  $'auth include greetd\nauth [success=ignore ignore=ignore default=1] pam_exec.so [expose_authtok] /bin/true\n-auth optional pam_gnome_keyring.so\naccount include greetd' \
  $'auth include greetd\nauth [SUCCESS=ignore ignore=ignore default=1] pam_exec.so quiet /bin/true\n-auth optional pam_gnome_keyring.so\naccount include greetd' \
  $'auth include greetd\nauth [success=ignore default=1] pam_exec.so quiet /bin/true\n-auth optional pam_gnome_keyring.so\naccount include greetd' \
  $'auth include greetd\nauth [success=ignore ignore=ignore default=1 default=1] pam_exec.so quiet /bin/true\n-auth optional pam_gnome_keyring.so\naccount include greetd' \
  $'auth include greetd\n[auth] required pam_u2f.so\naccount include greetd' \
  $'auth include greetd\nbogus required pam_deny.so\naccount include greetd' \
  $'auth include GREETD\naccount include greetd' \
  $'auth include greetd\r\naccount include greetd' \
  $'auth include greetd\n\vsession required pam_u2f.so\naccount include greetd' \
  $'auth required pam_u2f.so\nauth include greetd\naccount include greetd'; do
  printf '%s\n' "$unsafe_wrapper" >"$work/pam.d/omarchy-login"
  sync && cmp -s "$work/greetd" "$work/pam.d/greetd" && grep -Fq 'omarchy-login has auth lines outside' "$work/out" &&
    [[ $(grep -Fxc -- "$module" "$work/pam.d/login") == 1 ]] ||
    fail 'unsafe trailing auth lines in omarchy-login withdraw the block from greetd while keeping login' "$unsafe_wrapper"$'\n'"$(cat "$work/out")"
  cp "$work/omarchy-login" "$work/pam.d/omarchy-login"
  sync && [[ $(grep -Fxc -- "$module" "$work/pam.d/greetd") == 1 ]] ||
    fail 'restoring a clean omarchy-login restores the block in greetd'
done
printf 'auth include greetd\0\naccount include greetd\n' >"$work/pam.d/omarchy-login"
sync && cmp -s "$work/greetd" "$work/pam.d/greetd" && grep -Fq 'omarchy-login has auth lines outside' "$work/out" ||
  fail 'embedded NUL byte in omarchy-login withdraws the block from greetd' "$(cat "$work/out")"
cp "$work/omarchy-login" "$work/pam.d/omarchy-login"
sync && [[ $(grep -Fxc -- "$module" "$work/pam.d/greetd") == 1 ]] ||
  fail 'restoring a clean omarchy-login after NUL test restores the block in greetd'
printf '#!/bin/sh\nexit 2\n' >"$work/bin/tr"
chmod +x "$work/bin/tr"
sync && cmp -s "$work/greetd" "$work/pam.d/greetd" && grep -Fq 'omarchy-login has auth lines outside' "$work/out" ||
  fail 'a failing byte scan in wrapper_safe withdraws the block from greetd' "$(cat "$work/out")"
rm -f "$work/bin/tr"
sync && [[ $(grep -Fxc -- "$module" "$work/pam.d/greetd") == 1 ]] ||
  fail 'restoring tr restores the block in greetd'
ln -sfn "$work/omarchy-login" "$work/pam.d/greetd-greeter"
sync && cmp -s "$work/greetd" "$work/pam.d/greetd" && grep -Fq 'greetd-greeter has auth lines outside' "$work/out" ||
  fail 'a symlinked greetd-greeter wrapper withdraws the block from greetd'
rm -f "$work/pam.d/greetd-greeter"
cp "$work/greetd-greeter" "$work/pam.d/greetd-greeter"
sync && [[ $(grep -Fxc -- "$module" "$work/pam.d/greetd") == 1 ]] ||
  fail 'restoring a regular greetd-greeter restores the block in greetd'
pass 'greetd checks its omarchy-login and greetd-greeter wrappers before keeping the block'

# Turning Touch ID off or passing --remove cleans greetd and login back to pristine.
sync --remove && cmp -s "$work/greetd" "$work/pam.d/greetd" && cmp -s "$work/login" "$work/pam.d/login" ||
  fail '--remove takes the block out of greetd and login'
sync && [[ $(grep -Fxc -- "$module" "$work/pam.d/greetd") == 1 ]] || fail 'sync restores greetd after --remove'
printf 'auth include system-local-login\nauth required pam_u2f.so\naccount include system-local-login\n' >"$work/pam.d/login"
sync && ! grep -Fq -- "$module" "$work/pam.d/login" && grep -Fq "isn't its only 'auth include system-local-login'" "$work/out" ||
  fail 'login with a trailing auth line is skipped with a clear reason' "$(cat "$work/out")"
rm -f "$work/etc/touchid-on"
sync && cmp -s "$work/greetd" "$work/pam.d/greetd" || fail 'turning Touch ID off cleans greetd'
pass 'greetd and login clean up cleanly on --remove, disable and trailing auth lines'

#!/bin/bash
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/runtime-test.sh"

# omarchy-mac-boot's Plymouth handoff writes the file the runtime reads after
# its own boot splash: the adopt file that turns on AQ_SPLASH_ADOPT for the
# login screen and the desktop.

handoff=$BOOT/files/usr/lib/omarchy/mac-boot/plymouth-handoff
constant() {
  python3 -I -B -c 'import importlib.machinery as m, importlib.util as u, sys
loader = m.SourceFileLoader("handoff", sys.argv[1])
module = u.module_from_spec(u.spec_from_loader(loader.name, loader))
loader.exec_module(module)
print(getattr(module, sys.argv[2]))' "$handoff" "$1"
}
adopt=$(constant ADOPT)

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

env_d=$OMARCHY_TEST_RUNTIME/default/uwsm/env.d/10-omarchy
greeter=$OMARCHY_TEST_RUNTIME/default/splash/greeter
[[ -f $env_d && -f $greeter ]] || fail "the runtime ships the desktop session's environment and the login screen"
# The login screen, with the adopt file at a fixture path and Hyprland stubbed.
mkdir -p "$tmp/bin"
printf '#!/bin/bash\necho "${AQ_SPLASH_ADOPT:-}"\n' >"$tmp/bin/systemd-cat"
chmod +x "$tmp/bin/systemd-cat"
sed -e "s|$adopt|$tmp/adopt|g" -e "s|/usr/share/omarchy/default/splash/layouts /etc/vconsole.conf|true|" "$greeter" >"$tmp/greeter"
greeter_adopts() { env -u AQ_SPLASH_ADOPT PATH="$tmp/bin:$PATH" XDG_RUNTIME_DIR="$tmp" bash "$tmp/greeter" nobody 2>/dev/null; }
# The desktop session's environment, with the adopt file at a fixture path.
sed -e "s|$adopt|$tmp/adopt|g" -e "s|/run/omarchy-provision-owner|$tmp/no-provisioning|g" "$env_d" >"$tmp/env"
session_adopts() { HOME=$tmp/home sh -c '. "$1" >/dev/null 2>&1; echo "${AQ_SPLASH_ADOPT:-}"' sh "$tmp/env"; }
[[ -z $(session_adopts) && -z $(greeter_adopts) ]] || fail "without the adopt file the login screen and the desktop session set a mode as usual"
: >"$tmp/adopt"
[[ $(session_adopts) == 1 ]] || fail "with the handoff's adopt file the desktop session adopts the frame"
[[ $(greeter_adopts) == 1 ]] || fail "with the handoff's adopt file the login screen adopts the frame"
pass "the login screen and the desktop adopt Plymouth's frame while the handoff's adopt file exists"

#!/bin/bash
# Recipe checks for the macOS VM stack: the kernel builds with any LLVM from 18
# on, omvm's version moves forward past its squashed history, and every
# qemu-vmapple omvm pin comes with a new version.

set -euo pipefail

package=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
recipes=$package/pkgbuilds
test_tmp=$(mktemp -d)
trap 'rm -rf "$test_tmp"' EXIT
failures=0

pass() { echo "ok - $1"; }
fail() {
  echo "not ok - $1${2:+: $2}"
  failures=$((failures + 1))
}

for recipe in "$recipes"/*/PKGBUILD; do
  if bash -n "$recipe"; then
    pass "${recipe#"$recipes"/} parses"
  else
    fail "${recipe#"$recipes"/} parses"
  fi
done

# linux-aurora: no pinned LLVM 18 package or prefix, and LLVM=1 by default.
kernel=$recipes/linux-aurora/PKGBUILD
if grep -Eq 'clang18|llvm18|lld18|clang version 18' "$kernel"; then
  fail "linux-aurora names no LLVM 18 package or path" "$(grep -En 'clang18|llvm18|lld18|clang version 18' "$kernel")"
else
  pass "linux-aurora names no LLVM 18 package or path"
fi
makedepends=$(bash -c 'source "$1" >/dev/null 2>&1; printf "%s\n" "${makedepends[@]}"' _ "$kernel")
if grep -qx 'clang>=18' <<<"$makedepends" && grep -qx 'llvm>=18' <<<"$makedepends" && grep -qx 'lld>=18' <<<"$makedepends"; then
  pass "linux-aurora makedepends clang, llvm and lld 18 or newer"
else
  fail "linux-aurora makedepends clang, llvm and lld 18 or newer" "$makedepends"
fi
if [[ $(grep -c 'AURORA_LLVM:-1}' "$kernel") -eq 3 ]]; then
  pass "linux-aurora builds with LLVM=1 unless AURORA_LLVM says otherwise"
else
  fail "linux-aurora builds with LLVM=1 unless AURORA_LLVM says otherwise" "$(grep -n 'LLVM=' "$kernel")"
fi

# The compiler gate from prepare(), run against stub compilers.
gate=$(sed -n '/^  export LLVM="\${AURORA_LLVM:-1}"$/,/clang 18 or newer/{p}' "$kernel")
[[ -n $gate ]] || fail "linux-aurora prepare() has the compiler gate"
mkdir -p "$test_tmp/bin" "$test_tmp/prefix"
stub_clang() {
  printf '#!/bin/bash\necho "clang version %s (test)"\n' "$2" >"$1"
  chmod +x "$1"
}
check_gate() {
  local expected=$1 llvm=$2 label=$3 status=0
  PATH="$test_tmp/bin:/usr/bin:/bin" AURORA_LLVM=$llvm bash -c "set -e; f() {
$gate
  }
  return 0
}; f" >/dev/null 2>&1 || status=$?
  if [[ $expected == accept && $status -eq 0 ]] || [[ $expected == refuse && $status -ne 0 ]]; then
    pass "compiler gate: $label"
  else
    fail "compiler gate: $label" "status $status"
  fi
}
for version in 18.1.8 22.1.8 23.0.0; do
  stub_clang "$test_tmp/bin/clang" "$version"
  check_gate accept "" "LLVM=1 accepts clang $version"
done
for version in 17.0.6 9.0.0; do
  stub_clang "$test_tmp/bin/clang" "$version"
  check_gate refuse "" "LLVM=1 refuses clang $version"
done
stub_clang "$test_tmp/bin/clang" 17.0.6
stub_clang "$test_tmp/prefix/clang" 22.1.8
check_gate accept "$test_tmp/prefix/" "a prefix picks that clang"
stub_clang "$test_tmp/bin/clang-22" 22.1.8
check_gate accept "-22" "a suffix picks that clang"
check_gate refuse "-99" "a missing clang is refused"

# omvm: epoch 1 (the squashed history counts fewer commits), and the hook.
omvm=$recipes/omvm/PKGBUILD
epoch=$(bash -c 'source "$1" >/dev/null 2>&1; echo "${epoch:-0}"' _ "$omvm")
if [[ $epoch == 1 ]]; then
  pass "omvm has epoch 1"
else
  fail "omvm has epoch 1" "epoch=$epoch"
fi
if grep -Fq 'install -Dm644 packaging/pacman/omvm-apple-helpers.hook "$pkgdir/usr/share/libalpm/hooks/omvm-apple-helpers.hook"' "$omvm"; then
  pass "omvm installs its Apple helpers pacman hook"
else
  fail "omvm installs its Apple helpers pacman hook"
fi

# qemu-vmapple: the last _omvm_pins entry is this recipe, and no version repeats.
qemu=$recipes/qemu-vmapple/PKGBUILD
pins=$(bash -c 'source "$1" >/dev/null 2>&1; printf "%s\n" "${_omvm_pins[@]}"; echo "now $pkgver-$pkgrel $_omvm_commit"' _ "$qemu")
last=$(grep -v '^now ' <<<"$pins" | tail -1)
now=$(grep '^now ' <<<"$pins")
if [[ "now $last" == "$now" ]]; then
  pass "qemu-vmapple records its version for its omvm pin"
else
  fail "qemu-vmapple records its version for its omvm pin (bump pkgrel with _omvm_commit, then add the pair)" "last: $last; recipe: ${now#now }"
fi
versions=$(grep -v '^now ' <<<"$pins" | cut -d' ' -f1)
commits=$(grep -v '^now ' <<<"$pins" | cut -d' ' -f2)
if [[ -z $(sort <<<"$versions" | uniq -d) && -z $(sort <<<"$commits" | uniq -d) ]]; then
  pass "qemu-vmapple gives every omvm pin its own version"
else
  fail "qemu-vmapple gives every omvm pin its own version" "$pins"
fi

((failures == 0)) || exit 1

#!/usr/bin/env bash
set -euo pipefail

# Table-driven OS/arch detection tests. `gos doctor --json` reports the
# detected platform without touching the network or the filesystem, so it is
# used as the probe for each fake `uname` pair.

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/lib.bash
. "${repo_root}/tests/lib.bash"
script="${repo_root}/gos.sh"
test_root="$(mktemp -d)"
fake_bin="${test_root}/bin"
original_path="$PATH"

cleanup() {
  rm -rf "$test_root"
}
trap cleanup EXIT

mkdir -p "$fake_bin" "${test_root}/install"

cat >"${fake_bin}/uname" <<'FAKE_UNAME'
#!/usr/bin/env bash
set -euo pipefail

case "${1:-}" in
  -m) printf '%s\n' "$GOS_TEST_UNAME_M" ;;
  *) printf '%s\n' "$GOS_TEST_UNAME_S" ;;
esac
FAKE_UNAME
chmod +x "${fake_bin}/uname"

cat >"${fake_bin}/sw_vers" <<'FAKE_SW_VERS'
#!/usr/bin/env bash
set -euo pipefail

if [ -n "${GOS_TEST_SW_VERS_LOG:-}" ]; then
  printf 'compat=%s %s\n' "${SYSTEM_VERSION_COMPAT:-unset}" "$*" >>"$GOS_TEST_SW_VERS_LOG"
fi
if [ -z "${GOS_TEST_MACOS_VERSION:-}" ]; then
  exit 1
fi
if [ "${SYSTEM_VERSION_COMPAT:-0}" = "1" ]; then
  printf '10.16\n'
  exit 0
fi
printf '%s\n' "$GOS_TEST_MACOS_VERSION"
FAKE_SW_VERS
chmod +x "${fake_bin}/sw_vers"

# doctor exits non-zero when any check reports a problem, and its `go` check
# runs `command -v go`. Shadow a fake `go` so the platform-detection probe is
# deterministic regardless of whether the CI runner ships Go on PATH.
cat >"${fake_bin}/go" <<'FAKE_GO'
#!/usr/bin/env bash
set -euo pipefail

printf 'go version go1.99.0 test/amd64\n'
FAKE_GO
chmod +x "${fake_bin}/go"

doctor_for() {
  local uname_s="$1" uname_m="$2" macos_ver="${3:-}"
  status=0
  set +e
  output="$(
    PATH="${fake_bin}:${original_path}" \
      GOS_TEST_UNAME_S="$uname_s" \
      GOS_TEST_UNAME_M="$uname_m" \
      GOS_TEST_MACOS_VERSION="$macos_ver" \
      GOS_INSTALL_DIR="${test_root}/install/go" \
      bash "$script" doctor --json 2>&1
  )"
  status=$?
  set -e
}

# uname -s | uname -m | expected os/arch
detection_table() {
  cat <<'TABLE'
Darwin|arm64|darwin/arm64
Darwin|x86_64|darwin/amd64
Linux|x86_64|linux/amd64
Linux|amd64|linux/amd64
Linux|aarch64|linux/arm64
Linux|armv6l|linux/armv6l
Linux|armv7l|linux/armv6l
Linux|armv8l|linux/armv6l
Linux|i686|linux/386
Linux|i586|linux/386
Linux|riscv64|linux/riscv64
Linux|loongarch64|linux/loong64
Linux|ppc64le|linux/ppc64le
Linux|ppc64|linux/ppc64
Linux|s390x|linux/s390x
FreeBSD|amd64|freebsd/amd64
FreeBSD|arm64|freebsd/arm64
FreeBSD|riscv64|freebsd/riscv64
OpenBSD|amd64|openbsd/amd64
NetBSD|amd64|netbsd/amd64
DragonFly|x86_64|dragonfly/amd64
MINGW64_NT-10.0|x86_64|windows/amd64
MSYS_NT-10.0|x86_64|windows/amd64
CYGWIN_NT-10.0|x86_64|windows/amd64
TABLE
}

while IFS='|' read -r uname_s uname_m expected; do
  [ -n "$uname_s" ] || continue
  doctor_for "$uname_s" "$uname_m"
  [ "$status" -eq 0 ] || fail "doctor --json failed for ${uname_s}/${uname_m}: ${output}"
  assert_json "$output" "detection ${uname_s}/${uname_m}"
  assert_contains "$output" "\"message\":\"detected ${expected} from ${uname_s}/${uname_m}\"" \
    "detection ${uname_s}/${uname_m}"
done < <(detection_table)
pass "supported uname pairs map to the expected Go os/arch targets"

doctor_for "Darwin" "arm64" "15.3"
[ "$status" -eq 0 ] || fail "doctor --json with macOS version failed: ${output}"
assert_json "$output" "detection Darwin/arm64 macOS 15.3"
assert_contains "$output" '"message":"detected darwin/arm64 (macOS 15.3) from Darwin/arm64"' "darwin platform includes macOS version"
doctor_for "Linux" "x86_64" "15.3"
[ "$status" -eq 0 ] || fail "doctor --json on Linux with sw_vers failed: ${output}"
assert_contains "$output" '"message":"detected linux/amd64 from Linux/x86_64"' "non-darwin platform omits macOS version"
pass "doctor reports detected macOS version only on darwin"

doctor_for "Plan9" "mystery"
assert_json "$output" "unsupported platform"
assert_contains "$output" '"name":"platform","status":"problem"' "unsupported platform status"
assert_contains "$output" "unsupported platform detected: Plan9/mystery" "unsupported platform message"
pass "unsupported uname pairs are reported as a doctor problem"

# OS detection is lazy at source time, and once warmed in the parent shell
# repeated command substitutions inherit the cached result without re-running uname.
sed '$d' "$script" >"$test_root/functions.bash"
cat >"$fake_bin/uname" <<'UNAME'
#!/usr/bin/env bash
[ -z "${GOS_TEST_UNAME_LOG:-}" ] || printf '%s\n' "$*" >>"$GOS_TEST_UNAME_LOG"
printf 'Darwin\n'
UNAME
: >"$test_root/uname.log"
GOS_TEST_UNAME_LOG="$test_root/uname.log" PATH="$fake_bin:$original_path" \
  bash -c '. "$1"' _ "$test_root/functions.bash"
[ "$(wc -l <"$test_root/uname.log" | tr -d ' ')" -eq 0 ] || fail "sourcing gos should not run uname eagerly"
: >"$test_root/uname.log"
GOS_TEST_UNAME_LOG="$test_root/uname.log" PATH="$fake_bin:$original_path" \
  bash -c '. "$1"; _gos_init_os; for i in 1 2 3 4; do value=$(_gos_os); [ "$value" = darwin ] || exit 1; done' _ "$test_root/functions.bash"
[ "$(wc -l <"$test_root/uname.log" | tr -d ' ')" -eq 1 ] || fail "OS cache does not survive command substitutions"
pass "OS detection is lazy and calls uname once across repeated command substitutions"

: >"$test_root/sw_vers.log"
GOS_TEST_SW_VERS_LOG="$test_root/sw_vers.log" GOS_TEST_MACOS_VERSION="15.3" \
  PATH="$fake_bin:$original_path" \
  bash -c '. "$1"' _ "$test_root/functions.bash"
[ "$(wc -l <"$test_root/sw_vers.log" | tr -d ' ')" -eq 0 ] || fail "sourcing gos should not run sw_vers eagerly"

: >"$test_root/sw_vers.log"
GOS_TEST_SW_VERS_LOG="$test_root/sw_vers.log" GOS_TEST_MACOS_VERSION="15.3" \
  PATH="$fake_bin:$original_path" \
  bash -c '. "$1"; _gos_init_macos_version; for i in 1 2 3 4; do value=$(_gos_macos_version); [ "$value" = 15.3 ] || exit 1; done' _ "$test_root/functions.bash"
[ "$(wc -l <"$test_root/sw_vers.log" | tr -d ' ')" -eq 1 ] || fail "macOS version cache does not survive command substitutions"

: >"$test_root/sw_vers.log"
GOS_TEST_SW_VERS_LOG="$test_root/sw_vers.log" GOS_TEST_MACOS_VERSION="" \
  PATH="$fake_bin:$original_path" \
  bash -c '. "$1"; _gos_init_macos_version; for i in 1 2 3 4; do value=$(_gos_macos_version); [ -z "$value" ] || exit 1; done' _ "$test_root/functions.bash"
[ "$(wc -l <"$test_root/sw_vers.log" | tr -d ' ')" -eq 1 ] || fail "failing sw_vers should be memoized and not re-run"

: >"$test_root/sw_vers.log"
SYSTEM_VERSION_COMPAT=1 GOS_TEST_SW_VERS_LOG="$test_root/sw_vers.log" GOS_TEST_MACOS_VERSION=$'12.7\r' \
  PATH="$fake_bin:$original_path" \
  bash -c '. "$1"; value=$(_gos_detect_macos_version); [ "$value" = "12.7" ]' _ "$test_root/functions.bash"
assert_file_contains "$test_root/sw_vers.log" "compat=0 -productVersion"
pass "macOS version detection passes SYSTEM_VERSION_COMPAT=0 and strips trailing CR"

cat >"$fake_bin/uname" <<'LINUX_UNAME'
#!/usr/bin/env bash
printf 'Linux\n'
LINUX_UNAME
chmod +x "$fake_bin/uname"
: >"$test_root/sw_vers.log"
GOS_TEST_SW_VERS_LOG="$test_root/sw_vers.log" GOS_TEST_MACOS_VERSION="15.3" \
  PATH="$fake_bin:$original_path" \
  bash -c '. "$1"; _gos_init_macos_version; value=$(_gos_macos_version); [ -z "$value" ]' _ "$test_root/functions.bash"
[ "$(wc -l <"$test_root/sw_vers.log" | tr -d ' ')" -eq 0 ] || fail "non-darwin should never run sw_vers"
pass "macOS version detection is lazy, memoized across success/failure, and skipped off darwin"

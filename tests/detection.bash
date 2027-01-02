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

unset GOS_ARCH
mkdir -p "$fake_bin" "${test_root}/install"

cat >"${fake_bin}/uname" <<'FAKE_UNAME'
#!/usr/bin/env bash
set -euo pipefail

if [ -n "${GOS_TEST_UNAME_LOG:-}" ]; then
  printf '%s\n' "$*" >>"$GOS_TEST_UNAME_LOG"
fi

case "${1:-}" in
  -m) printf '%s\n' "$GOS_TEST_UNAME_M" ;;
  *) printf '%s\n' "$GOS_TEST_UNAME_S" ;;
esac
FAKE_UNAME
chmod +x "${fake_bin}/uname"

cat >"${fake_bin}/sysctl" <<'FAKE_SYSCTL'
#!/usr/bin/env bash
set -euo pipefail

if [ -n "${GOS_TEST_SYSCTL_LOG:-}" ]; then
  printf '%s\n' "$*" >>"$GOS_TEST_SYSCTL_LOG"
fi

if [ "${1:-}" = "-n" ]; then
  shift
fi

case "${1:-}" in
  sysctl.proc_translated)
    case "${GOS_TEST_PROC_TRANSLATED:-0}" in
      fail) exit 1 ;;
      *) printf '%s\n' "${GOS_TEST_PROC_TRANSLATED:-0}" ;;
    esac
    ;;
  hw.optional.arm64)
    case "${GOS_TEST_HW_ARM64:-0}" in
      fail) exit 1 ;;
      *) printf '%s\n' "${GOS_TEST_HW_ARM64:-0}" ;;
    esac
    ;;
  *)
    exit 1
    ;;
esac
FAKE_SYSCTL
chmod +x "${fake_bin}/sysctl"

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
      GOS_TEST_PROC_TRANSLATED="${GOS_TEST_PROC_TRANSLATED:-0}" \
      GOS_TEST_HW_ARM64="${GOS_TEST_HW_ARM64:-0}" \
      GOS_ARCH="${GOS_TEST_ARCH:-}" \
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

# macOS Rosetta 2 detection: Darwin/x86_64 with sysctl.proc_translated=1 selects arm64;
# 0 or a failing sysctl stays on amd64.
GOS_TEST_PROC_TRANSLATED=1 doctor_for "Darwin" "x86_64"
[ "$status" -eq 0 ] || fail "doctor --json failed under Rosetta: ${output}"
assert_json "$output" "rosetta detection"
assert_contains "$output" '"message":"detected darwin/arm64 from Darwin/x86_64 (running under Rosetta 2)"' "rosetta selects arm64"

GOS_TEST_PROC_TRANSLATED=0 doctor_for "Darwin" "x86_64"
[ "$status" -eq 0 ] || fail "doctor --json failed with proc_translated=0: ${output}"
assert_contains "$output" '"message":"detected darwin/amd64 from Darwin/x86_64"' "proc_translated=0 keeps amd64"

GOS_TEST_PROC_TRANSLATED=fail doctor_for "Darwin" "x86_64"
[ "$status" -eq 0 ] || fail "doctor --json failed when sysctl errors: ${output}"
assert_contains "$output" '"message":"detected darwin/amd64 from Darwin/x86_64"' "sysctl error keeps amd64"

pass "macOS Rosetta 2 selects arm64 when translated and falls back to amd64 otherwise"

# GOS_ARCH overrides Rosetta and host detection.
GOS_TEST_PROC_TRANSLATED=1 GOS_TEST_ARCH=amd64 doctor_for "Darwin" "x86_64"
[ "$status" -eq 0 ] || fail "GOS_ARCH=amd64 under Rosetta failed: ${output}"
assert_json "$output" "GOS_ARCH override under Rosetta"
assert_contains "$output" '"message":"detected darwin/amd64 from Darwin/x86_64 (overridden by GOS_ARCH=amd64; running under Rosetta 2)"' "GOS_ARCH overrides Rosetta"

GOS_TEST_ARCH=riscv64 doctor_for "Linux" "x86_64"
[ "$status" -eq 0 ] || fail "GOS_ARCH=riscv64 failed: ${output}"
assert_contains "$output" '"message":"detected linux/riscv64 from Linux/x86_64 (overridden by GOS_ARCH=riscv64)"' "GOS_ARCH on Linux"
pass "GOS_ARCH overrides Rosetta and host detection"

# Invalid GOS_ARCH fails with exit 2 on commands that select an architecture,
# and is reported as a platform problem by doctor.
set +e
bad_arch_out=$(
  PATH="${fake_bin}:${original_path}" \
    GOS_ARCH=mips \
    GOS_INSTALL_DIR="${test_root}/install/go" \
    GOS_CACHE_DIR="${test_root}/cache" \
    bash "$script" install 1.21.6 2>&1
)
bad_arch_status=$?
set -e
assert_status 2 "$bad_arch_status" "invalid GOS_ARCH on install" "$bad_arch_out"
assert_contains "$bad_arch_out" "GOS_ARCH='mips' is not a supported Go architecture" "invalid GOS_ARCH error"
assert_contains "$bad_arch_out" "amd64, arm64, 386, armv6l, ppc64le, ppc64, s390x, riscv64, loong64" "invalid GOS_ARCH lists supported values"

set +e
bad_arch_json=$(
  PATH="${fake_bin}:${original_path}" \
    GOS_ARCH=mips \
    GOS_INSTALL_DIR="${test_root}/install/go" \
    GOS_CACHE_DIR="${test_root}/cache" \
    bash "$script" verify --json 2>/dev/null
)
bad_arch_json_status=$?
set -e
assert_status 2 "$bad_arch_json_status" "invalid GOS_ARCH on verify --json" "$bad_arch_json"
assert_json "$bad_arch_json" "invalid GOS_ARCH JSON error"
assert_contains "$bad_arch_json" '"code":"usage"' "invalid GOS_ARCH JSON error code"

GOS_TEST_ARCH="amd64 arm64" doctor_for "Darwin" "arm64"
[ "$status" -eq 1 ] || fail "doctor should exit 1 on whitespace GOS_ARCH, got ${status}: ${output}"
assert_contains "$output" '"name":"platform","status":"problem"' "doctor whitespace GOS_ARCH platform problem"

GOS_TEST_ARCH=mips doctor_for "Darwin" "arm64"
[ "$status" -eq 1 ] || fail "doctor should exit 1 on invalid GOS_ARCH, got ${status}: ${output}"
assert_json "$output" "doctor invalid GOS_ARCH"
assert_contains "$output" '"name":"platform","status":"problem"' "doctor invalid GOS_ARCH platform problem"
assert_contains "$output" "GOS_ARCH='mips' is not a supported Go architecture" "doctor invalid GOS_ARCH message"
pass "invalid GOS_ARCH is rejected with exit 2 and reported by doctor"

# OS and arch detection are lazy at source time, and once warmed in the parent
# shell repeated command substitutions inherit the cached results without
# re-running uname or sysctl.
sed '$d' "$script" >"$test_root/functions.bash"
: >"$test_root/uname.log"
: >"$test_root/sysctl.log"
GOS_TEST_UNAME_S="Darwin" GOS_TEST_UNAME_M="x86_64" GOS_TEST_PROC_TRANSLATED=1 \
  GOS_TEST_UNAME_LOG="$test_root/uname.log" GOS_TEST_SYSCTL_LOG="$test_root/sysctl.log" \
  PATH="$fake_bin:$original_path" \
  bash -c '. "$1"' _ "$test_root/functions.bash"
[ "$(wc -l <"$test_root/uname.log" | tr -d ' ')" -eq 0 ] || fail "sourcing gos should not run uname eagerly"
[ "$(wc -l <"$test_root/sysctl.log" | tr -d ' ')" -eq 0 ] || fail "sourcing gos should not run sysctl eagerly"

: >"$test_root/uname.log"
: >"$test_root/sysctl.log"
GOS_TEST_UNAME_S="Darwin" GOS_TEST_UNAME_M="x86_64" GOS_TEST_PROC_TRANSLATED=1 \
  GOS_TEST_UNAME_LOG="$test_root/uname.log" GOS_TEST_SYSCTL_LOG="$test_root/sysctl.log" \
  PATH="$fake_bin:$original_path" \
  bash -c '
    . "$1"
    _gos_init_os
    _gos_init_arch
    for i in 1 2 3 4; do
      [ "$(_gos_os)" = darwin ] || exit 1
      [ "$(_gos_arch)" = arm64 ] || exit 1
    done
    [ "$(GOS_ARCH=amd64 _gos_arch)" = amd64 ] || exit 1
    [ "$(_gos_arch)" = arm64 ] || exit 1
  ' _ "$test_root/functions.bash"
[ "$(wc -l <"$test_root/uname.log" | tr -d ' ')" -eq 2 ] || fail "OS+arch cache should call uname twice total (-s and -m), got $(cat "$test_root/uname.log")"
[ "$(wc -l <"$test_root/sysctl.log" | tr -d ' ')" -eq 1 ] || fail "arch cache should call sysctl once under Rosetta, got $(cat "$test_root/sysctl.log")"
pass "OS and arch detection are lazy and memoized across command substitutions"

# cron/launchd PATHs lack /usr/sbin, so Rosetta detection falls back to it.
no_sbin_bin="${test_root}/no-sbin-bin"
mkdir -p "$no_sbin_bin"
ln -s "${fake_bin}/uname" "${no_sbin_bin}/uname"
# A wrapper, not a link: Git Bash's ln -s copies bash.exe away from its DLLs.
cat >"${no_sbin_bin}/bash" <<NO_SBIN_BASH
#!/bin/sh
exec "$(command -v bash)" "\$@"
NO_SBIN_BASH
chmod +x "${no_sbin_bin}/bash"
GOS_TEST_UNAME_S="Darwin" GOS_TEST_UNAME_M="x86_64" GOS_TEST_PROC_TRANSLATED=1 \
  PATH="$no_sbin_bin" \
  bash -c '
    . "$1"
    _GOS_SYSCTL_FALLBACK="$2"
    [ "$(_gos_arch)" = arm64 ]
  ' _ "$test_root/functions.bash" "${fake_bin}/sysctl" || fail "Rosetta detection should fall back to /usr/sbin/sysctl when sysctl is not on PATH"
pass "Rosetta detection works without /usr/sbin on PATH"

export GOS_TEST_UNAME_S="Darwin" GOS_TEST_UNAME_M="arm64"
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

: >"$test_root/sw_vers.log"
GOS_TEST_UNAME_S="Linux" GOS_TEST_SW_VERS_LOG="$test_root/sw_vers.log" GOS_TEST_MACOS_VERSION="15.3" \
  PATH="$fake_bin:$original_path" \
  bash -c '. "$1"; _gos_init_macos_version; value=$(_gos_macos_version); [ -z "$value" ]' _ "$test_root/functions.bash"
[ "$(wc -l <"$test_root/sw_vers.log" | tr -d ' ')" -eq 0 ] || fail "non-darwin should never run sw_vers"
pass "macOS version detection is lazy, memoized across success/failure, and skipped off darwin"

# 32-bit ARM maps to armv6l in Linux archive names and arm in non-Linux archive
# names (FreeBSD, OpenBSD, NetBSD, etc.), while Go's runtime GOARCH is always
# arm. Other architectures pass through unchanged.
arm_mapping_table() {
  cat <<'TABLE'
linux|armv6l|armv6l|arm
freebsd|armv6l|arm|arm
openbsd|armv6l|arm|arm
netbsd|armv6l|arm|arm
windows|armv6l|arm|arm
darwin|armv6l|arm|arm
linux|amd64|amd64|amd64
freebsd|amd64|amd64|amd64
freebsd|arm64|arm64|arm64
openbsd|arm64|arm64|arm64
netbsd|386|386|386
freebsd|riscv64|riscv64|riscv64
TABLE
}

bash -c '
  set -euo pipefail
  . "$1"
  while IFS="|" read -r os arch expected_archive expected_goarch; do
    [ -n "$os" ] || continue
    got_archive=$(_gos_archive_arch "$os" "$arch")
    [ "$got_archive" = "$expected_archive" ] || {
      printf "archive arch for %s/%s: expected %s, got %s\n" "$os" "$arch" "$expected_archive" "$got_archive" >&2
      exit 1
    }
    got_goarch=$(_gos_goarch "$arch")
    [ "$got_goarch" = "$expected_goarch" ] || {
      printf "goarch for %s: expected %s, got %s\n" "$arch" "$expected_goarch" "$got_goarch" >&2
      exit 1
    }
  done
' _ "$test_root/functions.bash" < <(arm_mapping_table) || fail "_gos_archive_arch / _gos_goarch mapping mismatch"
pass "_gos_archive_arch and _gos_goarch map armv6l to arm off Linux and in GOARCH"

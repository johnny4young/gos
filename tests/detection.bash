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
  local uname_s="$1" uname_m="$2"
  status=0
  set +e
  output="$(
    PATH="${fake_bin}:${original_path}" \
      GOS_TEST_UNAME_S="$uname_s" \
      GOS_TEST_UNAME_M="$uname_m" \
      GOS_TEST_PROC_TRANSLATED="${GOS_TEST_PROC_TRANSLATED:-0}" \
      GOS_TEST_HW_ARM64="${GOS_TEST_HW_ARM64:-0}" \
      GOS_ARCH="${GOS_TEST_ARCH:-}" \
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

doctor_for "Plan9" "mystery"
assert_json "$output" "unsupported platform"
assert_contains "$output" '"name":"platform","status":"problem"' "unsupported platform status"
assert_contains "$output" "unsupported platform detected: Plan9/mystery" "unsupported platform message"
pass "unsupported uname pairs are reported as a doctor problem"

# macOS Rosetta 2 detection: Darwin/x86_64 with sysctl.proc_translated=1 selects arm64;
# 0 or failing/missing sysctl stays on amd64.
GOS_TEST_PROC_TRANSLATED=1 doctor_for "Darwin" "x86_64"
[ "$status" -eq 0 ] || fail "doctor --json failed under Rosetta: ${output}"
assert_json "$output" "rosetta detection"
assert_contains "$output" '"message":"detected darwin/arm64 from Darwin/x86_64 (running under Rosetta 2; selected native arm64)"' "rosetta selects arm64"

GOS_TEST_PROC_TRANSLATED=0 doctor_for "Darwin" "x86_64"
[ "$status" -eq 0 ] || fail "doctor --json failed with proc_translated=0: ${output}"
assert_contains "$output" '"message":"detected darwin/amd64 from Darwin/x86_64"' "proc_translated=0 keeps amd64"

GOS_TEST_PROC_TRANSLATED=fail doctor_for "Darwin" "x86_64"
[ "$status" -eq 0 ] || fail "doctor --json failed when sysctl errors: ${output}"
assert_contains "$output" '"message":"detected darwin/amd64 from Darwin/x86_64"' "sysctl error keeps amd64"

# Missing sysctl on PATH must fall back cleanly without breaking (and when
# /usr/sbin/sysctl is absent or unavailable, stay on amd64). Invoke bash by
# its host path so MSYS2/Git Bash keeps bash.exe next to msys-2.0.dll.
no_sysctl_bin="${test_root}/no-sysctl-bin"
mkdir -p "$no_sysctl_bin"
cat >"${no_sysctl_bin}/uname" <<'NO_SYSCTL_UNAME'
#!/bin/sh
case "${1:-}" in
  -m) printf '%s\n' "$GOS_TEST_UNAME_M" ;;
  *) printf '%s\n' "$GOS_TEST_UNAME_S" ;;
esac
NO_SYSCTL_UNAME
chmod +x "${no_sysctl_bin}/uname"
real_bash="$(command -v bash)"
sed '$d' "$script" >"$test_root/functions.bash"
expected_no_sysctl_arch="amd64"
if [ -x /usr/sbin/sysctl ] && [ "$(/usr/sbin/sysctl -n sysctl.proc_translated 2>/dev/null || true)" = "1" ]; then
  expected_no_sysctl_arch="arm64"
fi
arch_without_sysctl=$(
  # shellcheck disable=SC2016
  PATH="$no_sysctl_bin" \
    GOS_TEST_UNAME_S="Darwin" \
    GOS_TEST_UNAME_M="x86_64" \
    "$real_bash" -c '. "$1"; _gos_arch' _ "$test_root/functions.bash"
)
[ "$arch_without_sysctl" = "$expected_no_sysctl_arch" ] \
  || fail "missing sysctl on PATH should resolve '${expected_no_sysctl_arch}', got '${arch_without_sysctl}'"
arch_without_any_sysctl=$(
  # shellcheck disable=SC2016
  PATH="$no_sysctl_bin" \
    GOS_TEST_UNAME_S="Darwin" \
    GOS_TEST_UNAME_M="x86_64" \
    "$real_bash" -c '. "$1"; _gos_sysctl() { return 127; }; _gos_arch' _ "$test_root/functions.bash"
)
[ "$arch_without_any_sysctl" = "amd64" ] \
  || fail "missing sysctl everywhere should keep amd64, got '${arch_without_any_sysctl}'"
pass "macOS Rosetta 2 selects arm64 when translated and falls back to amd64 otherwise"

# GOS_ARCH overrides Rosetta and host detection for every supported architecture.
GOS_TEST_PROC_TRANSLATED=1 GOS_TEST_ARCH=amd64 doctor_for "Darwin" "x86_64"
[ "$status" -eq 0 ] || fail "GOS_ARCH=amd64 under Rosetta failed: ${output}"
assert_json "$output" "GOS_ARCH override under Rosetta"
assert_contains "$output" '"message":"detected darwin/amd64 from Darwin/x86_64 (overridden by GOS_ARCH=amd64; running under Rosetta 2)"' "GOS_ARCH overrides Rosetta"

for supported_arch in amd64 arm64 386 armv6l ppc64le ppc64 s390x riscv64 loong64; do
  GOS_TEST_ARCH="$supported_arch" doctor_for "Linux" "x86_64"
  [ "$status" -eq 0 ] || fail "GOS_ARCH=${supported_arch} failed: ${output}"
  assert_json "$output" "GOS_ARCH=${supported_arch}"
  assert_contains "$output" "\"message\":\"detected linux/${supported_arch} from Linux/x86_64 (overridden by GOS_ARCH=${supported_arch})\"" \
    "GOS_ARCH=${supported_arch}"
done
pass "GOS_ARCH overrides Rosetta and accepts every supported Go architecture"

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

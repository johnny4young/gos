#!/usr/bin/env bash
set -euo pipefail
# gos-suite: skip-os=windows
# macOS minimum version guard: version table, install enforcement and override,
# compatible latest/check resolution, missing sw_vers fallback, Linux pass-through,
# and doctor diagnostics.

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/lib.bash
. "${repo_root}/tests/lib.bash"
script="${repo_root}/gos.sh"
# shellcheck source=tests/lib-features.bash
. "${repo_root}/tests/lib-features.bash"

# 1. Unit tests for the Go -> minimum macOS table and version comparison helper.
table_output="$(
  PATH="${fake_bin}:${original_path}" \
    GOS_INSTALL_DIR="${test_root}/unit/go" \
    GOS_CACHE_DIR="${test_root}/unit/cache" \
    bash -c '
      set -euo pipefail
      . "$1"
      for ver in 1.14.9 1.15.0 1.16.15 1.17.0 1.20.14 1.21.0 1.21rc1 1.22.12 1.23.0 1.24.5 1.25.0 1.26.12 1.27 1.27rc1 1.27.5 1.28.0 2.0.0 go1.27.5 01.025.0; do
        _gos_min_macos_for_go "$ver"
        printf "%s=%s\n" "$ver" "$_GOS_MIN_MACOS_RESULT"
      done
    ' bash "$sourceable_script"
)"
expected_table="$(
  cat <<'TABLE'
1.14.9=
1.15.0=10.12
1.16.15=10.12
1.17.0=10.13
1.20.14=10.13
1.21.0=10.15
1.21rc1=10.15
1.22.12=10.15
1.23.0=11
1.24.5=11
1.25.0=12
1.26.12=12
1.27=13
1.27rc1=13
1.27.5=13
1.28.0=13
2.0.0=13
go1.27.5=13
01.025.0=12
TABLE
)"
[ "$table_output" = "$expected_table" ] || fail "Go minimum macOS table mismatch:\n${table_output}"

cmp_output="$(
  PATH="${fake_bin}:${original_path}" \
    GOS_INSTALL_DIR="${test_root}/unit/go" \
    GOS_CACHE_DIR="${test_root}/unit/cache" \
    bash -c '
      set -euo pipefail
      . "$1"
      check_cmp() {
        local actual="$1" req="$2" expect="$3"
        if _gos_macos_version_at_least "$actual" "$req"; then
          actual_res="ok"
        else
          actual_res="no"
        fi
        [ "$actual_res" = "$expect" ] || { printf "mismatch %s >= %s: got %s want %s\n" "$actual" "$req" "$actual_res" "$expect" >&2; exit 1; }
      }
      check_cmp 12.7 13 no
      check_cmp 12.7.6 13 no
      check_cmp 13 13 ok
      check_cmp 13.0 13 ok
      check_cmp 13.6.9 13 ok
      check_cmp 15.4.1 13 ok
      check_cmp 26.0 13 ok
      check_cmp 10.14.6 10.15 no
      check_cmp 10.15 10.15 ok
      check_cmp 10.15.7 10.15 ok
      check_cmp 10.15.7 11 no
      check_cmp 11.0.1 10.15 ok
      check_cmp 9.9 10.12 no
      printf "all-ok\n"
    ' bash "$sourceable_script"
)"
[ "$cmp_output" = "all-ok" ] || fail "macOS version comparison helper failed: ${cmp_output}"
pass "minimum macOS version table and numeric comparison cover documented Go minors"

# Prepare custom feeds containing Go 1.27.5, 1.26.12, and 1.28beta1.
feed_default="${test_root}/feed-default.json"
feed_all="${test_root}/feed-all.json"
cat >"$feed_default" <<'JSON'
[
  {
    "version": "go1.27.5",
    "files": [
      {"filename": "go1.27.5.darwin-arm64.tar.gz", "os": "darwin", "arch": "arm64", "kind": "archive", "sha256": "expectedsha"},
      {"filename": "go1.27.5.linux-amd64.tar.gz", "os": "linux", "arch": "amd64", "kind": "archive", "sha256": "expectedsha"}
    ]
  },
  {
    "version": "go1.26.12",
    "files": [
      {"filename": "go1.26.12.darwin-arm64.tar.gz", "os": "darwin", "arch": "arm64", "kind": "archive", "sha256": "expectedsha"},
      {"filename": "go1.26.12.linux-amd64.tar.gz", "os": "linux", "arch": "amd64", "kind": "archive", "sha256": "expectedsha"}
    ]
  }
]
JSON
cat >"$feed_all" <<'JSON'
[
  {
    "version": "go1.28beta1",
    "files": [
      {"filename": "go1.28beta1.darwin-arm64.tar.gz", "os": "darwin", "arch": "arm64", "kind": "archive", "sha256": "expectedsha"}
    ]
  },
  {
    "version": "go1.27.5",
    "files": [
      {"filename": "go1.27.5.darwin-arm64.tar.gz", "os": "darwin", "arch": "arm64", "kind": "archive", "sha256": "expectedsha"},
      {"filename": "go1.27.5.linux-amd64.tar.gz", "os": "linux", "arch": "amd64", "kind": "archive", "sha256": "expectedsha"}
    ]
  },
  {
    "version": "go1.26.12",
    "files": [
      {"filename": "go1.26.12.darwin-arm64.tar.gz", "os": "darwin", "arch": "arm64", "kind": "archive", "sha256": "expectedsha"},
      {"filename": "go1.26.12.linux-amd64.tar.gz", "os": "linux", "arch": "amd64", "kind": "archive", "sha256": "expectedsha"}
    ]
  }
]
JSON

# 2. macOS 12.7 + install 1.27.5 fails before downloading; override warns and proceeds.
case_dir="${test_root}/install-macos12-block"
GOS_TEST_MACOS_VERSION="12.7" \
  GOS_TEST_FEED_DEFAULT_FILE="$feed_default" \
  GOS_TEST_FEED_ALL_FILE="$feed_all" \
  run_gos "$case_dir" bash "$script" install 1.27.5
assert_status 2 "$status" "macOS 12.7 install 1.27.5 exit code" "$output"
assert_contains "$output" "go1.27.5 requires macOS 13 or later; this machine runs macOS 12.7." "macOS 12.7 install error"
assert_contains "$output" "GOS_ALLOW_UNSUPPORTED_OS=1" "macOS 12.7 override hint"
[ ! -s "${case_dir}/urls.log" ] || fail "blocked install must not download anything: $(cat "${case_dir}/urls.log")"

# Bare minor 1.27 resolves through the feed, then fails before downloading.
GOS_TEST_MACOS_VERSION="12.7" \
  GOS_TEST_FEED_DEFAULT_FILE="$feed_default" \
  GOS_TEST_FEED_ALL_FILE="$feed_all" \
  run_gos "$case_dir" bash "$script" install 1.27
assert_status 2 "$status" "macOS 12.7 install 1.27 bare minor exit code" "$output"
assert_contains "$output" "go1.27.5 requires macOS 13 or later; this machine runs macOS 12.7." "macOS 12.7 bare minor error"
assert_not_contains "$(cat "${case_dir}/urls.log")" ".tar.gz" "blocked bare-minor install must not download an archive"

# Explicit GOS_ALLOW_UNSUPPORTED_OS=0 still enforces the check.
GOS_TEST_MACOS_VERSION="12.7" \
  GOS_TEST_ALLOW_UNSUPPORTED_OS="0" \
  GOS_TEST_FEED_DEFAULT_FILE="$feed_default" \
  GOS_TEST_FEED_ALL_FILE="$feed_all" \
  run_gos "$case_dir" bash "$script" install 1.27.5
assert_status 2 "$status" "GOS_ALLOW_UNSUPPORTED_OS=0 enforces macOS guard" "$output"

# Explicit GOS_ALLOW_UNSUPPORTED_OS=1 warns on stderr and proceeds.
case_dir="${test_root}/install-macos12-override"
GOS_TEST_MACOS_VERSION="12.7" \
  GOS_TEST_ALLOW_UNSUPPORTED_OS="1" \
  GOS_TEST_FEED_DEFAULT_FILE="$feed_default" \
  GOS_TEST_FEED_ALL_FILE="$feed_all" \
  GOS_TEST_STDERR_FILE="${case_dir}/stderr" \
  run_gos "$case_dir" bash "$script" install 1.27.5
[ "$status" -eq 0 ] || fail "override install failed: ${output} $(cat "${case_dir}/stderr")"
[ "$(<"${case_dir}/go/VERSION_MARKER")" = "new-1.27.5" ] || fail "override install did not install 1.27.5"
override_stderr=$(<"${case_dir}/stderr")
assert_contains "$override_stderr" "Warning: go1.27.5 requires macOS 13 or later; this machine runs macOS 12.7" "override stderr warning"
assert_contains "$override_stderr" "GOS_ALLOW_UNSUPPORTED_OS=1" "override stderr mentions env var"
pass "macOS 12.7 blocks Go 1.27.5 before network access and honors GOS_ALLOW_UNSUPPORTED_OS=1"

# A toolchain installed earlier with the override stays usable offline: the
# guard only protects downloads, never the already-active or side-by-side paths.
case_dir="${test_root}/installed-macos12"
versions_dir="${case_dir}/go-versions"
for step in "1:install 1.27.5" ":install 1.27.5" ":install 1.26.12" ":use 1.27.5"; do
  # shellcheck disable=SC2086 # word-split the command on purpose
  GOS_TEST_MACOS_VERSION="12.7" \
    GOS_TEST_ALLOW_UNSUPPORTED_OS="${step%%:*}" \
    GOS_TEST_VERSIONS_DIR="$versions_dir" \
    GOS_TEST_FEED_DEFAULT_FILE="$feed_default" \
    GOS_TEST_FEED_ALL_FILE="$feed_all" \
    run_gos "$case_dir" bash "$script" ${step#*:}
  [ "$status" -eq 0 ] || fail "macOS 12.7 '${step#*:}' with installed go1.27.5 failed: ${output}"
done
assert_not_contains "$(cat "${case_dir}/urls.log")" "go1.27.5" "switching back to installed go1.27.5 must not download"
pass "macOS 12.7 keeps switching to an already-installed go1.27.5 without the override"

# 3. macOS 13.0 + install 1.27.5 succeeds without warnings.
case_dir="${test_root}/install-macos13-ok"
GOS_TEST_MACOS_VERSION="13.0" \
  GOS_TEST_FEED_DEFAULT_FILE="$feed_default" \
  GOS_TEST_FEED_ALL_FILE="$feed_all" \
  GOS_TEST_STDERR_FILE="${case_dir}/stderr" \
  run_gos "$case_dir" bash "$script" install 1.27.5
[ "$status" -eq 0 ] || fail "macOS 13.0 install 1.27.5 failed: ${output} $(cat "${case_dir}/stderr")"
[ "$(<"${case_dir}/go/VERSION_MARKER")" = "new-1.27.5" ] || fail "macOS 13.0 did not install 1.27.5"
assert_not_contains "$(cat "${case_dir}/stderr")" "requires macOS" "macOS 13.0 emits no macOS warning"
pass "macOS 13.0 installs Go 1.27.5 cleanly"

# 4. macOS 12.7 + latest / install latest / latest --pre / check / check --json.
case_dir="${test_root}/latest-macos12"
GOS_TEST_MACOS_VERSION="12.7" \
  GOS_TEST_FEED_DEFAULT_FILE="$feed_default" \
  GOS_TEST_FEED_ALL_FILE="$feed_all" \
  GOS_TEST_STDERR_FILE="${case_dir}/stderr" \
  run_gos "$case_dir" bash "$script" latest
[ "$status" -eq 0 ] || fail "macOS 12.7 latest failed: ${output} $(cat "${case_dir}/stderr")"
assert_contains "$output" "Latest: go1.26.12" "macOS 12.7 latest resolves to 1.26.12"
[ "$(<"${case_dir}/go/VERSION_MARKER")" = "new-1.26.12" ] || fail "macOS 12.7 latest did not install 1.26.12"
latest_stderr=$(<"${case_dir}/stderr")
assert_contains "$latest_stderr" "skipping go1.27.5 (requires macOS 13 or later; this machine runs macOS 12.7)" "latest explains skipped release"
assert_contains "$latest_stderr" "using latest compatible go1.26.12" "latest names chosen compatible release"
feed_fetches=$(grep -c 'mode=json' "${case_dir}/urls.log")
[ "$feed_fetches" -eq 1 ] || fail "macOS 12.7 latest should fetch the feed once, got ${feed_fetches}"

case_dir="${test_root}/install-latest-macos12"
GOS_TEST_MACOS_VERSION="12.7" \
  GOS_TEST_FEED_DEFAULT_FILE="$feed_default" \
  GOS_TEST_FEED_ALL_FILE="$feed_all" \
  run_gos "$case_dir" bash "$script" install latest
[ "$status" -eq 0 ] || fail "macOS 12.7 install latest failed: ${output}"
assert_contains "$output" "Latest: go1.26.12" "macOS 12.7 install latest resolves to 1.26.12"
[ "$(<"${case_dir}/go/VERSION_MARKER")" = "new-1.26.12" ] || fail "macOS 12.7 install latest did not install 1.26.12"

case_dir="${test_root}/latest-pre-macos12"
GOS_TEST_MACOS_VERSION="12.7" \
  GOS_TEST_FEED_DEFAULT_FILE="$feed_default" \
  GOS_TEST_FEED_ALL_FILE="$feed_all" \
  GOS_TEST_STDERR_FILE="${case_dir}/stderr" \
  run_gos "$case_dir" bash "$script" latest --pre
[ "$status" -eq 0 ] || fail "macOS 12.7 latest --pre failed: ${output} $(cat "${case_dir}/stderr")"
assert_contains "$output" "Latest: go1.26.12" "macOS 12.7 latest --pre skips 1.28beta1 and 1.27.5"
assert_contains "$(cat "${case_dir}/stderr")" "skipping go1.28beta1" "latest --pre explains skipped pre-release"

case_dir="${test_root}/check-json-macos12"
GOS_TEST_MACOS_VERSION="12.7" \
  GOS_TEST_GO_VERSION="1.26.12" \
  GOS_TEST_FEED_DEFAULT_FILE="$feed_default" \
  GOS_TEST_FEED_ALL_FILE="$feed_all" \
  GOS_TEST_STDERR_FILE="${case_dir}/stderr" \
  run_gos "$case_dir" bash "$script" check --json
[ "$status" -eq 0 ] || fail "macOS 12.7 check --json failed: ${output} $(cat "${case_dir}/stderr")"
assert_json "$output" "macOS 12.7 check --json stdout stays valid JSON"
assert_contains "$output" '"latest":"go1.26.12"' "check --json resolves compatible latest"
assert_contains "$output" '"up_to_date":true' "check --json sees 1.26.12 as up to date on macOS 12.7"
assert_contains "$(cat "${case_dir}/stderr")" "skipping go1.27.5" "check --json sends skip diagnostic to stderr"

# When the default feed has no compatible stable release, latest and check fall
# back to include=all and select the newest compatible stable version.
feed_all_with_legacy="${test_root}/feed-all-legacy.json"
cat >"$feed_all_with_legacy" <<'JSON'
[
  {
    "version": "go1.28beta1",
    "files": [
      {"filename": "go1.28beta1.darwin-arm64.tar.gz", "os": "darwin", "arch": "arm64", "kind": "archive", "sha256": "expectedsha"}
    ]
  },
  {
    "version": "go1.27.5",
    "files": [
      {"filename": "go1.27.5.darwin-arm64.tar.gz", "os": "darwin", "arch": "arm64", "kind": "archive", "sha256": "expectedsha"}
    ]
  },
  {
    "version": "go1.26.12",
    "files": [
      {"filename": "go1.26.12.darwin-arm64.tar.gz", "os": "darwin", "arch": "arm64", "kind": "archive", "sha256": "expectedsha"}
    ]
  },
  {
    "version": "go1.24.9",
    "files": [
      {"filename": "go1.24.9.darwin-arm64.tar.gz", "os": "darwin", "arch": "arm64", "kind": "archive", "sha256": "expectedsha"}
    ]
  }
]
JSON

case_dir="${test_root}/latest-macos11-fallback"
GOS_TEST_MACOS_VERSION="11.7" \
  GOS_TEST_FEED_DEFAULT_FILE="$feed_default" \
  GOS_TEST_FEED_ALL_FILE="$feed_all_with_legacy" \
  GOS_TEST_STDERR_FILE="${case_dir}/stderr" \
  run_gos "$case_dir" bash "$script" latest
[ "$status" -eq 0 ] || fail "macOS 11.7 latest include=all fallback failed: ${output} $(cat "${case_dir}/stderr")"
assert_contains "$output" "Latest: go1.24.9" "macOS 11.7 latest falls back to include=all 1.24.9"
[ "$(<"${case_dir}/go/VERSION_MARKER")" = "new-1.24.9" ] || fail "macOS 11.7 latest did not install 1.24.9"
fallback_stderr=$(<"${case_dir}/stderr")
assert_contains "$fallback_stderr" "skipping go1.27.5 (requires macOS 13 or later; this machine runs macOS 11.7)" "fallback latest explains skipped newest release"
assert_contains "$fallback_stderr" "using latest compatible go1.24.9" "fallback latest names compatible release"
assert_file_contains "${case_dir}/urls.log" "include=all"

case_dir="${test_root}/check-json-macos11-fallback"
GOS_TEST_MACOS_VERSION="11.7" \
  GOS_TEST_GO_VERSION="1.24.9" \
  GOS_TEST_FEED_DEFAULT_FILE="$feed_default" \
  GOS_TEST_FEED_ALL_FILE="$feed_all_with_legacy" \
  GOS_TEST_STDERR_FILE="${case_dir}/stderr" \
  run_gos "$case_dir" bash "$script" check --json
[ "$status" -eq 0 ] || fail "macOS 11.7 check --json include=all fallback failed: ${output} $(cat "${case_dir}/stderr")"
assert_json "$output" "macOS 11.7 check --json fallback stays valid JSON"
assert_contains "$output" '"latest":"go1.24.9"' "check --json falls back to include=all 1.24.9"
assert_contains "$output" '"up_to_date":true' "check --json sees 1.24.9 as up to date on macOS 11.7"
assert_contains "$(cat "${case_dir}/stderr")" "skipping go1.27.5" "check --json fallback explains skipped release on stderr"

# Inherited SYSTEM_VERSION_COMPAT=1 and CRLF sw_vers output must still detect 12.7.
case_dir="${test_root}/compat-crlf-macos12"
SYSTEM_VERSION_COMPAT=1 \
  GOS_TEST_MACOS_VERSION=$'12.7\r' \
  GOS_TEST_FEED_DEFAULT_FILE="$feed_default" \
  GOS_TEST_FEED_ALL_FILE="$feed_all" \
  run_gos "$case_dir" bash "$script" install 1.27.5
assert_status 2 "$status" "SYSTEM_VERSION_COMPAT=1 + CRLF install exit code" "$output"
assert_contains "$output" "go1.27.5 requires macOS 13 or later; this machine runs macOS 12.7." "SYSTEM_VERSION_COMPAT=1 + CRLF detects real 12.7"

# When no version in the feed is compatible, latest and check --json fail clearly with exit 2.
case_dir="${test_root}/latest-no-compatible"
GOS_TEST_MACOS_VERSION="11.7" \
  GOS_TEST_FEED_DEFAULT_FILE="$feed_default" \
  GOS_TEST_FEED_ALL_FILE="$feed_all" \
  run_gos "$case_dir" bash "$script" latest
assert_status 2 "$status" "no compatible release in feed exit code" "$output"
assert_contains "$output" "no Go release in the downloads feed supports macOS 11.7" "no compatible release message"
assert_contains "$output" "GOS_ALLOW_UNSUPPORTED_OS=1" "no compatible release override hint"

GOS_TEST_MACOS_VERSION="11.7" \
  GOS_TEST_FEED_DEFAULT_FILE="$feed_default" \
  GOS_TEST_FEED_ALL_FILE="$feed_all" \
  GOS_TEST_STDERR_FILE="${case_dir}/check-stderr" \
  run_gos "$case_dir" bash "$script" check --json
assert_status 2 "$status" "check --json no compatible release exit code" "$output"
assert_json "$output" "check --json no compatible release error document"
assert_contains "$output" '"code":"usage"' "check --json no compatible release error class"
pass "latest, latest --pre, install latest, and check select compatible Go versions on macOS 12"

# 5. Missing/failing sw_vers applies no restriction.
case_dir="${test_root}/sw-vers-fail"
GOS_TEST_MACOS_VERSION="fail" \
  GOS_TEST_FEED_DEFAULT_FILE="$feed_default" \
  GOS_TEST_FEED_ALL_FILE="$feed_all" \
  run_gos "$case_dir" bash "$script" latest
[ "$status" -eq 0 ] || fail "latest with failing sw_vers failed: ${output}"
assert_contains "$output" "Latest: go1.27.5" "failing sw_vers imposes no macOS restriction"
[ "$(<"${case_dir}/go/VERSION_MARKER")" = "new-1.27.5" ] || fail "failing sw_vers did not install 1.27.5"
GOS_TEST_MACOS_VERSION="fail" \
  GOS_TEST_GO_VERSION="1.27.5" \
  run_gos "${test_root}/sw-vers-fail-doctor" bash "$script" doctor --json
[ "$status" -eq 0 ] || fail "doctor with failing sw_vers failed: ${output}"
assert_contains "$output" '"message":"detected darwin/arm64 from Darwin/arm64"' "doctor omits macOS version when sw_vers fails"
assert_not_contains "$output" '"name":"macos-version"' "doctor emits no macOS warning when sw_vers fails"
pass "missing or failing sw_vers applies no restriction"

# 6. Linux host is completely unaffected.
case_dir="${test_root}/linux-unaffected"
GOS_TEST_UNAME_S="Linux" \
  GOS_TEST_UNAME_M="x86_64" \
  GOS_TEST_MACOS_VERSION="12.7" \
  GOS_TEST_FEED_DEFAULT_FILE="$feed_default" \
  GOS_TEST_FEED_ALL_FILE="$feed_all" \
  run_gos "$case_dir" bash "$script" latest
[ "$status" -eq 0 ] || fail "Linux latest failed: ${output}"
assert_contains "$output" "Latest: go1.27.5" "Linux ignores macOS version guard"
[ "$(<"${case_dir}/go/VERSION_MARKER")" = "new-1.27.5" ] || fail "Linux did not install 1.27.5"
pass "non-darwin platforms are unaffected by macOS version checks"

# 7. doctor diagnostics on macOS 12.7 vs 13.0 and platform-policy checks.
case_dir="${test_root}/doctor-macos12"
GOS_TEST_MACOS_VERSION="12.7" \
  GOS_TEST_GO_VERSION="1.27.5" \
  run_gos "$case_dir" bash "$script" doctor --json
[ "$status" -eq 0 ] || fail "doctor with macOS 12.7 warning should exit 0: ${output}"
assert_json "$output" "doctor macOS 12.7 JSON"
assert_contains "$output" '"message":"detected darwin/arm64 (macOS 12.7) from Darwin/arm64"' "doctor json platform includes macOS 12.7"
assert_contains "$output" '"name":"macos-version","status":"warn"' "doctor json emits macos-version warn"
assert_contains "$output" 'active go1.27.5 requires macOS 13 or later; this machine runs macOS 12.7' "doctor json macos-version message"

GOS_TEST_MACOS_VERSION="12.7" \
  GOS_TEST_GO_VERSION="1.27.5" \
  run_gos "$case_dir" bash "$script" doctor
[ "$status" -eq 0 ] || fail "doctor human with macOS 12.7 warning failed: ${output}"
assert_contains "$output" "ok - platform: detected darwin/arm64 (macOS 12.7) from Darwin/arm64" "doctor human platform line"
assert_contains "$output" "warn - macos-version: active go1.27.5 requires macOS 13 or later; this machine runs macOS 12.7" "doctor human macos-version warning"

GOS_TEST_MACOS_VERSION="13.0" \
  GOS_TEST_GO_VERSION="1.27.5" \
  run_gos "$case_dir" bash "$script" doctor --json
[ "$status" -eq 0 ] || fail "doctor macOS 13.0 failed: ${output}"
assert_not_contains "$output" '"name":"macos-version"' "doctor macOS 13.0 emits no macos-version warning for go1.27.5"

GOS_TEST_MACOS_VERSION="12.7" \
  GOS_TEST_ALLOW_UNSUPPORTED_OS="1" \
  GOS_TEST_GO_VERSION="1.26.12" \
  run_gos "$case_dir" bash "$script" doctor --json
[ "$status" -eq 0 ] || fail "doctor with GOS_ALLOW_UNSUPPORTED_OS=1 failed: ${output}"
assert_contains "$output" '"name":"platform-policy","status":"warn"' "doctor warns when GOS_ALLOW_UNSUPPORTED_OS=1"

GOS_TEST_MACOS_VERSION="12.7" \
  GOS_TEST_ALLOW_UNSUPPORTED_OS="yes" \
  GOS_TEST_GO_VERSION="1.26.12" \
  run_gos "$case_dir" bash "$script" doctor --json
assert_status 1 "$status" "doctor with invalid GOS_ALLOW_UNSUPPORTED_OS exits 1" "$output"
assert_json "$output" "doctor invalid platform-policy JSON"
assert_contains "$output" '"name":"platform-policy","status":"problem"' "doctor reports invalid GOS_ALLOW_UNSUPPORTED_OS as problem"
pass "doctor shows macOS version, warns on incompatible active Go, and validates GOS_ALLOW_UNSUPPORTED_OS"

# 8. Invalid GOS_ALLOW_UNSUPPORTED_OS exits 2 before network access.
case_dir="${test_root}/invalid-env"
GOS_TEST_ALLOW_UNSUPPORTED_OS="yes" \
  GOS_TEST_FEED_DEFAULT_FILE="$feed_default" \
  run_gos "$case_dir" bash "$script" install 1.26.12
assert_status 2 "$status" "invalid GOS_ALLOW_UNSUPPORTED_OS install exit code" "$output"
assert_contains "$output" "GOS_ALLOW_UNSUPPORTED_OS='yes' must be unset, '0', or '1'." "invalid GOS_ALLOW_UNSUPPORTED_OS message"
[ ! -s "${case_dir}/urls.log" ] || fail "invalid GOS_ALLOW_UNSUPPORTED_OS must not reach network"

GOS_TEST_ALLOW_UNSUPPORTED_OS="yes" \
  GOS_TEST_FEED_DEFAULT_FILE="$feed_default" \
  run_gos "$case_dir" bash "$script" latest
assert_status 2 "$status" "invalid GOS_ALLOW_UNSUPPORTED_OS latest exit code" "$output"

GOS_TEST_ALLOW_UNSUPPORTED_OS="yes" \
  GOS_TEST_FEED_DEFAULT_FILE="$feed_default" \
  GOS_TEST_STDERR_FILE="${case_dir}/stderr" \
  run_gos "$case_dir" bash "$script" check --json
assert_status 2 "$status" "invalid GOS_ALLOW_UNSUPPORTED_OS check --json exit code" "$output"
assert_json "$output" "invalid GOS_ALLOW_UNSUPPORTED_OS check --json error doc"
assert_contains "$output" '"code":"usage"' "invalid GOS_ALLOW_UNSUPPORTED_OS error class"
pass "invalid GOS_ALLOW_UNSUPPORTED_OS values exit 2 before network access"

#!/usr/bin/env bash
set -euo pipefail
# gos-suite: skip-os=windows

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/lib.bash
. "${repo_root}/tests/lib.bash"

tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT

fixture_dir="${tmp_dir}/repo"
stub_bin="${tmp_dir}/bin"
mkdir -p "${fixture_dir}/packaging/aur" "$stub_bin"

write_fixture() {
  local gos_ver="$1" pkg_ver="$2"
  cat >"${fixture_dir}/gos.sh" <<EOF
#!/usr/bin/env bash
GOS_VERSION="${gos_ver}"
EOF
  cat >"${fixture_dir}/packaging/aur/PKGBUILD" <<EOF
pkgname=gos
pkgver=${pkg_ver}
pkgrel=1
EOF
}

cat >"${stub_bin}/gh" <<'STUB_GH'
#!/usr/bin/env bash
set -euo pipefail

printf '%s\n' "$*" >"${GOS_TEST_GH_CALL_LOG:?}"
if [ -n "${GOS_TEST_GH_STDOUT_FILE:-}" ] && [ -f "$GOS_TEST_GH_STDOUT_FILE" ]; then
  cat "$GOS_TEST_GH_STDOUT_FILE"
fi
if [ -n "${GOS_TEST_GH_STDERR_FILE:-}" ] && [ -f "$GOS_TEST_GH_STDERR_FILE" ]; then
  cat "$GOS_TEST_GH_STDERR_FILE" >&2
fi
exit "${GOS_TEST_GH_EXIT:-0}"
STUB_GH
chmod +x "${stub_bin}/gh"

run_check() {
  local stdout_file="${tmp_dir}/gh.stdout"
  local stderr_file="${tmp_dir}/gh.stderr"
  local call_log="${tmp_dir}/gh.calls"
  local gh_exit="$1" gh_stdout="$2" gh_stderr="$3"
  shift 3

  rm -f "$call_log" "$stdout_file" "$stderr_file"
  printf '%b' "$gh_stdout" >"$stdout_file"
  printf '%b' "$gh_stderr" >"$stderr_file"

  set +e
  check_output="$(
    PATH="${stub_bin}:${PATH}" \
      GITHUB_REPOSITORY="example/gos" \
      GOS_TEST_GH_CALL_LOG="$call_log" \
      GOS_TEST_GH_STDOUT_FILE="$stdout_file" \
      GOS_TEST_GH_STDERR_FILE="$stderr_file" \
      GOS_TEST_GH_EXIT="$gh_exit" \
      bash "${repo_root}/scripts/check-aur-sync.bash" --dir "$fixture_dir" "$@" 2>&1
  )"
  check_status=$?
  set -e
}

# Usage and invalid arguments.
set +e
help_output="$(bash "${repo_root}/scripts/check-aur-sync.bash" --help 2>&1)"
help_status=$?
set -e
assert_status 0 "$help_status" "check-aur-sync --help" "$help_output"
assert_contains "$help_output" "Usage: scripts/check-aur-sync.bash" "check-aur-sync --help usage"

set +e
bad_output="$(bash "${repo_root}/scripts/check-aur-sync.bash" --bogus 2>&1)"
bad_status=$?
set -e
assert_status 2 "$bad_status" "check-aur-sync invalid flag" "$bad_output"
assert_contains "$bad_output" "Usage: scripts/check-aur-sync.bash" "check-aur-sync invalid flag usage"

# 1. pkgver == GOS_VERSION exits 0 without calling gh.
write_fixture "1.14.0" "1.14.0"
run_check 0 "" ""
assert_status 0 "$check_status" "matching versions" "$check_output"
[ ! -e "${tmp_dir}/gh.calls" ] || fail "matching versions must not invoke gh"

# 2. Pre-release GOS_VERSION exits 0 without calling gh.
write_fixture "1.14.0-rc1" "1.13.0"
run_check 0 "" ""
assert_status 0 "$check_status" "pre-release version" "$check_output"
[ ! -e "${tmp_dir}/gh.calls" ] || fail "pre-release version must not invoke gh"

# 3. HTTP 404 (gh exits 1) exits 0 with notice.
write_fixture "1.14.0" "1.13.0"
run_check 1 "HTTP/2.0 404 Not Found\r\nContent-Type: application/json\r\n\r\n{\"message\":\"Not Found\"}\n" "gh: Not Found (HTTP 404)\n"
assert_status 0 "$check_status" "HTTP 404 unpublished release" "$check_output"
assert_contains "$check_output" "No published GitHub release for v1.14.0 yet; AUR sync not due." "HTTP 404 notice"
assert_file_contains "${tmp_dir}/gh.calls" "api -i repos/example/gos/releases/tags/v1.14.0"

# --repo overrides GITHUB_REPOSITORY.
run_check 1 "HTTP/2.0 404 Not Found\r\n\r\n{\"message\":\"Not Found\"}\n" "" --repo "custom/repo"
assert_status 0 "$check_status" "custom --repo override" "$check_output"
assert_file_contains "${tmp_dir}/gh.calls" "api -i repos/custom/repo/releases/tags/v1.14.0"

# 4. HTTP 200 published stable release (with deceptive status text inside body) exits 1 with ::error::.
run_check 0 "HTTP/2.0 200 OK\r\nContent-Type: application/json\r\n\r\n{\"draft\":false,\"prerelease\":false,\"body\":\"Notes:\\\\nHTTP/1.1 500 Simulated\\\\nHTTP/2.0 404 Fake\"}\n" ""
assert_status 1 "$check_status" "published stable release drift" "$check_output"
assert_contains "$check_output" "::error::Published GitHub release v1.14.0 exists, but packaging/aur/PKGBUILD is still at 1.13.0; merge chore/aur-v1.14.0 or run scripts/update-aur.bash 1.14.0" "published stable release error"

# 5. HTTP 200 draft release exits 0.
run_check 0 "HTTP/2.0 200 OK\r\nContent-Type: application/json\r\n\r\n{\"draft\":true,\"prerelease\":false}\n" ""
assert_status 0 "$check_status" "draft release" "$check_output"

# 6. HTTP 200 prerelease exits 0.
run_check 0 "HTTP/2.0 200 OK\r\nContent-Type: application/json\r\n\r\n{\"draft\":false,\"prerelease\":true}\n" ""
assert_status 0 "$check_status" "prerelease GitHub release" "$check_output"

# 7. HTTP 200 with empty body exits 1 with ::error::.
run_check 0 "HTTP/2.0 200 OK\r\nContent-Type: application/json\r\n\r\n" ""
assert_status 1 "$check_status" "empty 200 body" "$check_output"
assert_contains "$check_output" "::error::Invalid GitHub release payload for v1.14.0" "empty 200 body error"

# 8. HTTP 200 with malformed JSON exits 1 with ::error::.
run_check 0 "HTTP/2.0 200 OK\r\nContent-Type: application/json\r\n\r\n{bad\n" ""
assert_status 1 "$check_status" "malformed JSON 200 body" "$check_output"
assert_contains "$check_output" "::error::Invalid GitHub release payload for v1.14.0" "malformed JSON error"

# 9. HTTP 200 missing boolean .draft/.prerelease fields exits 1 with ::error::.
run_check 0 "HTTP/2.0 200 OK\r\nContent-Type: application/json\r\n\r\n{}\n" ""
assert_status 1 "$check_status" "missing draft/prerelease fields" "$check_output"
assert_contains "$check_output" "::error::Invalid GitHub release payload for v1.14.0" "missing fields error"

# 10. HTTP 403 Forbidden exits 1 with stderr surfaced.
run_check 1 "HTTP/2.0 403 Forbidden\r\n\r\n{\"message\":\"API rate limit exceeded\"}\n" "gh: API rate limit exceeded (HTTP 403)\n"
assert_status 1 "$check_status" "HTTP 403 error" "$check_output"
assert_contains "$check_output" "::error::Failed to query GitHub release for v1.14.0 (HTTP 403)" "HTTP 403 error line"
assert_contains "$check_output" "API rate limit exceeded" "HTTP 403 stderr surfaced"

# 11. HTTP 500 Internal Server Error exits 1 with stderr surfaced.
run_check 1 "HTTP/2.0 500 Internal Server Error\r\n\r\n{\"message\":\"Server Error\"}\n" "gh: Server Error (HTTP 500)\n"
assert_status 1 "$check_status" "HTTP 500 error" "$check_output"
assert_contains "$check_output" "::error::Failed to query GitHub release for v1.14.0 (HTTP 500)" "HTTP 500 error line"
assert_contains "$check_output" "Server Error" "HTTP 500 stderr surfaced"

# 12. Transport error (empty stdout, non-zero exit) exits 1 with stderr surfaced.
run_check 1 "" "Post \"https://api.github.com\": dial tcp: i/o timeout\n"
assert_status 1 "$check_status" "transport error" "$check_output"
assert_contains "$check_output" "::error::Failed to query GitHub release for v1.14.0 (HTTP none)" "transport error line"
assert_contains "$check_output" "dial tcp: i/o timeout" "transport stderr surfaced"

pass "AUR sync release check handles published, unpublished, malformed, and error responses"

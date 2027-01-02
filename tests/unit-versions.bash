#!/usr/bin/env bash
set -euo pipefail
# gos-suite: skip-os=windows
# Pure-function checks on the sourced script: version sorting and comparison,
# byte formatting, feed-order independence, progress routing, and the PTY harness.

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/lib.bash
. "${repo_root}/tests/lib.bash"
script="${repo_root}/gos.sh"
# shellcheck source=tests/lib-features.bash
. "${repo_root}/tests/lib-features.bash"

# Force the fallback even when python3 is installed so CI covers both the
# util-linux and BSD script command lines, including child-status propagation.
if command -v script >/dev/null 2>&1; then
  runner="${test_root}/script-pty-runner.sh"
  cat >"$runner" <<'SCRIPT_PTY_RUNNER'
#!/usr/bin/env bash
printf 'script-pty-ok\n'
exit 23
SCRIPT_PTY_RUNNER
  chmod +x "$runner"
  set +e
  GOS_TEST_PTY_BACKEND=script run_with_pty "$runner" "${test_root}/script-pty.out"
  script_pty_status=$?
  set -e
  [ "$script_pty_status" -eq 23 ] \
    || fail "script PTY backend did not propagate status 23 (got ${script_pty_status}): $(cat "${test_root}/script-pty.out")"
  assert_contains "$(cat "${test_root}/script-pty.out")" "script-pty-ok" "script PTY backend output"
  pass "script PTY fallback runs commands and propagates their status"
else
  skip_assertion "script PTY fallback skipped: script not installed on this host"
fi

sort_output="$(
  PATH="${fake_bin}:${original_path}" \
    GOS_INSTALL_DIR="${test_root}/sort/go" \
    GOS_CACHE_DIR="${test_root}/sort/cache" \
    GOS_TEST_REAL_MV="$real_mv" \
    bash -c '
      set -euo pipefail
      . "$1"
      printf "%s\n" 1.24.0 1.24rc2 1.23.9 1.24beta1 1.24rc1 1.24.1 | _gos_sort_versions
    ' bash "$sourceable_script"
)"
expected_sort_output="$(
  cat <<'SORT_OUTPUT'
1.23.9
1.24beta1
1.24rc1
1.24rc2
1.24.0
1.24.1
SORT_OUTPUT
)"
[ "$sort_output" = "$expected_sort_output" ] || fail "_gos_sort_versions ordering changed. Output: ${sort_output}"
pass "version sorter orders beta, rc, releases, and patches"

format_bytes_output="$(
  PATH="${fake_bin}:${original_path}" \
    GOS_INSTALL_DIR="${test_root}/format-bytes/go" \
    GOS_CACHE_DIR="${test_root}/format-bytes/cache" \
    GOS_TEST_REAL_MV="$real_mv" \
    bash -c '
      set -euo pipefail
      . "$1"
      for bytes in 0 1023 1024 1536 129448695 1073741824; do
        _gos_format_bytes "$bytes"
        printf "\n"
      done
    ' bash "$sourceable_script"
)"
expected_format_bytes_output="$(
  cat <<'FORMAT_BYTES_OUTPUT'
0 B
1023 B
1.0 KiB
1.5 KiB
123.4 MiB
1.0 GiB
FORMAT_BYTES_OUTPUT
)"
[ "$format_bytes_output" = "$expected_format_bytes_output" ] || fail "_gos_format_bytes output changed. Output: ${format_bytes_output}"
pass "byte formatter renders binary units with one decimal"

large_sort_output="$(
  PATH="${fake_bin}:${original_path}" \
    GOS_INSTALL_DIR="${test_root}/large-sort/go" \
    GOS_CACHE_DIR="${test_root}/large-sort/cache" \
    GOS_TEST_REAL_MV="$real_mv" \
    bash -c '
      set -euo pipefail
      . "$1"
      printf "%s\n" \
        100000000000000000000.0.0 \
        99999999999999999999.0.0 \
        1.100000000000000000000.0 \
        1.99999999999999999999.0 \
        1.2rc100000000000000000000 \
        1.2rc99999999999999999999 \
        malformed \
        1.2.3evil \
        | _gos_sort_versions
    ' bash "$sourceable_script"
)"
expected_large_sort_output="$(
  cat <<'LARGE_SORT_OUTPUT'
1.2rc99999999999999999999
1.2rc100000000000000000000
1.99999999999999999999.0
1.100000000000000000000.0
99999999999999999999.0.0
100000000000000000000.0.0
LARGE_SORT_OUTPUT
)"
[ "$large_sort_output" = "$expected_large_sort_output" ] \
  || fail "arbitrary-precision Go version ordering failed. Output: ${large_sort_output}"
pass "version sorter preserves arbitrary precision and ignores malformed metadata"

feed_selection_output="$(
  PATH="${fake_bin}:${original_path}" \
    GOS_INSTALL_DIR="${test_root}/feed-selection/go" \
    GOS_CACHE_DIR="${test_root}/feed-selection/cache" \
    GOS_TEST_REAL_MV="$real_mv" \
    bash -c '
      set -euo pipefail
      . "$1"
      _gos_feed_json() {
        cat <<"JSON"
[
  {"version":"malformed"},
  {"version":"go1.21.4"},
  {"version":"go1.20.0"},
  {"version":"go1.21.6"},
  {"version":"go1.22rc1"}
]
JSON
      }
      printf "latest=%s\\n" "$(_gos_fetch_latest)"
      printf "minor=%s\\n" "$(_gos_resolve_bare_minor 1.21)"
    ' bash "$sourceable_script"
)"
expected_feed_selection_output="$(
  cat <<'FEED_SELECTION_OUTPUT'
latest=1.21.6
minor=1.21.6
FEED_SELECTION_OUTPUT
)"
[ "$feed_selection_output" = "$expected_feed_selection_output" ] \
  || fail "unordered feed selection failed. Output: ${feed_selection_output}"
pass "latest and bare-minor resolution are independent of feed ordering"

newest_in_minor_output="$(
  PATH="${fake_bin}:${original_path}" \
    GOS_INSTALL_DIR="${test_root}/newest-in-minor/go" \
    GOS_CACHE_DIR="${test_root}/newest-in-minor/cache" \
    GOS_TEST_REAL_MV="$real_mv" \
    bash -c '
      set -euo pipefail
      . "$1"
      json=$(cat <<"JSON"
[
  {"version":"go1.20.14"},
  {"version":"go1.2.1"},
  {"version":"go1.2"},
  {"version":"go1.2.2"},
  {"version":"go1.21.4"},
  {"version":"go1.21.10"},
  {"version":"go1.21.6"},
  {"version":"go1.22rc1"}
]
JSON
)
      printf "m1.2=%s\n" "$(_gos_newest_in_minor "$json" 1.2)"
      printf "m1.20=%s\n" "$(_gos_newest_in_minor "$json" 1.20)"
      printf "m1.21=%s\n" "$(_gos_newest_in_minor "$json" 1.21)"
      if _gos_newest_in_minor "$json" 1.22 >/dev/null 2>&1; then
        printf "m1.22=unexpected\n"
      else
        printf "m1.22=none\n"
      fi
      printf "m1.22pre=%s\n" "$(_gos_newest_in_minor "$json" 1.22 true)"
      if _gos_newest_in_minor "$json" 1.99 >/dev/null 2>&1; then
        printf "m1.99=unexpected\n"
      else
        printf "m1.99=none\n"
      fi
      if _gos_newest_in_minor "$json" "1.2.0" >/dev/null 2>&1; then
        printf "bad=unexpected\n"
      else
        printf "bad=rejected\n"
      fi
    ' bash "$sourceable_script"
)"
expected_newest_in_minor="$(
  cat <<'NEWEST_IN_MINOR_OUTPUT'
m1.2=1.2.2
m1.20=1.20.14
m1.21=1.21.10
m1.22=none
m1.22pre=1.22rc1
m1.99=none
bad=rejected
NEWEST_IN_MINOR_OUTPUT
)"
[ "$newest_in_minor_output" = "$expected_newest_in_minor" ] \
  || fail "_gos_newest_in_minor failed. Output: ${newest_in_minor_output}"
pass "_gos_newest_in_minor handles unordered feeds, 1.2 vs 1.20, pre-releases, and misses"

# Native Windows jq/python3 emit CRLF; _gos_feed_versions / _gos_newest_in_minor must strip CR.
mkdir -p "${test_root}/crlf-jq-bin"
cat >"${test_root}/crlf-jq-bin/jq" <<'CRLF_FEED_JQ'
#!/usr/bin/env bash
printf 'go1.26.0\r\ngo1.26.12\r\ngo1.26.2\r\n'
CRLF_FEED_JQ
chmod +x "${test_root}/crlf-jq-bin/jq"
crlf_newest_output="$(
  PATH="${test_root}/crlf-jq-bin:${fake_bin}:${original_path}" \
    GOS_INSTALL_DIR="${test_root}/newest-in-minor-crlf/go" \
    GOS_CACHE_DIR="${test_root}/newest-in-minor-crlf/cache" \
    GOS_TEST_REAL_MV="$real_mv" \
    bash -c '
      set -euo pipefail
      . "$1"
      _gos_newest_in_minor "[{\"version\":\"go1.26.12\"}]" 1.26 || true
    ' bash "$sourceable_script"
)"
[ "$crlf_newest_output" = "1.26.12" ] \
  || fail "_gos_newest_in_minor failed with CRLF jq output: $(printf '%q' "$crlf_newest_output")"
pass "_gos_newest_in_minor strips CR from CRLF feed parser output"

# The helper must honor the same output routing as all install progress,
# including when it is called from a recovery path.
case_dir="${test_root}/restore-progress"
mkdir -p "${case_dir}/backup/bin"
printf 'preserved\n' >"${case_dir}/backup/bin/go"
GOS_INSTALL_DIR="${case_dir}/go" bash -c '
  set -euo pipefail
  source "$1"
  GOS_PROGRESS_FD=2
  _gos_restore_backup "$2"
' bash "$sourceable_script" "${case_dir}/backup" >"${case_dir}/out" 2>"${case_dir}/err"
[ ! -s "${case_dir}/out" ] || fail "restore progress leaked to stdout"
assert_file_contains "${case_dir}/err" "Rolling back Go installation..."
assert_file_contains "${case_dir}/go/bin/go" "preserved"
pass "restore progress honors stderr routing"

semver_comparison_output="$(
  PATH="${fake_bin}:${original_path}" \
    GOS_INSTALL_DIR="${test_root}/semver/go" \
    GOS_CACHE_DIR="${test_root}/semver/cache" \
    GOS_TEST_REAL_MV="$real_mv" \
    bash -c '
      set -euo pipefail
      . "$1"
      _gos_semver_is_newer 999999999999999999999.0.0 2.0.0
      ! _gos_semver_is_newer 2.0.0 999999999999999999999.0.0
      _gos_semver_is_newer 1.999999999999999999999.0 1.2.0
      ! _gos_semver_is_newer 1.2.0 1.999999999999999999999.0
      _gos_semver_is_newer 1.2.999999999999999999999 1.2.3
      ! _gos_semver_is_newer 1.2.3 1.2.999999999999999999999
      printf "arbitrary-precision-semver-ok\\n"
    ' bash "$sourceable_script"
)"
[ "$semver_comparison_output" = "arbitrary-precision-semver-ok" ] \
  || fail "arbitrary-precision SemVer comparison failed: ${semver_comparison_output}"
pass "gos SemVer comparison supports arbitrary-length numeric identifiers"

go_comparison_output="$(
  PATH="${fake_bin}:${original_path}" \
    GOS_INSTALL_DIR="${test_root}/go-comparison/go" \
    GOS_CACHE_DIR="${test_root}/go-comparison/cache" \
    GOS_TEST_REAL_MV="$real_mv" \
    bash -c '
      set -euo pipefail
      . "$1"
      _gos_go_version_is_newer 1.22.0 1.21.6
      _gos_go_version_is_newer 1.22rc1 1.21.6
      _gos_go_version_is_newer 1.22rc2 1.22rc1
      _gos_go_version_is_newer 1.22.0 1.22rc9
      ! _gos_go_version_is_newer 1.22beta9 1.22rc1
      ! _gos_go_version_is_newer 1.22 1.22.0
      ! _gos_go_version_is_newer 1.21.6 1.22.0
      printf "go-version-comparison-ok\\n"
    ' bash "$sourceable_script"
)"
[ "$go_comparison_output" = "go-version-comparison-ok" ] \
  || fail "Go version comparison failed: ${go_comparison_output}"
pass "Go version comparison orders beta, rc, release, and patch versions"

# _gos_sudo_for_target captures a command's stdout/stderr with command
# substitution, which strips trailing newlines. Replaying them must restore
# the line ending, or the next progress/error line is glued onto the
# command's last line (as seen in "...gos-backup.1234Activating go from ...").
sudo_case="${test_root}/sudo-replay"
mkdir -p "${sudo_case}/bin" "${sudo_case}/target"
cat >"${sudo_case}/bin/sudo" <<'FAKE_REPLAY_SUDO'
#!/usr/bin/env bash
GOS_FAKE_UNDER_SUDO=1 exec "$@"
FAKE_REPLAY_SUDO
cat >"${sudo_case}/bin/denied-then-ok" <<'FAKE_DENIED_THEN_OK'
#!/usr/bin/env bash
if [ "${GOS_FAKE_UNDER_SUDO:-}" != 1 ]; then
  echo "denied-then-ok: Permission denied" >&2
  exit 1
fi
echo "moved"
echo "sudo-warning" >&2
FAKE_DENIED_THEN_OK
cat >"${sudo_case}/bin/direct-ok" <<'FAKE_DIRECT_OK'
#!/usr/bin/env bash
echo "direct-output"
echo "direct-warning" >&2
FAKE_DIRECT_OK
cat >"${sudo_case}/bin/always-denied" <<'FAKE_ALWAYS_DENIED'
#!/usr/bin/env bash
echo "always-denied: Permission denied" >&2
exit 4
FAKE_ALWAYS_DENIED
cat >"${sudo_case}/bin/plain-fail" <<'FAKE_PLAIN_FAIL'
#!/usr/bin/env bash
echo "partial-output"
echo "plain-fail: boom" >&2
exit 3
FAKE_PLAIN_FAIL
chmod +x "${sudo_case}/bin/"*
PATH="${sudo_case}/bin:${fake_bin}:${original_path}" \
  GOS_INSTALL_DIR="${sudo_case}/go" \
  GOS_CACHE_DIR="${sudo_case}/cache" \
  GOS_TEST_REAL_MV="$real_mv" \
  bash -c '
    set -euo pipefail
    . "$1"
    GOS_SUDO_TARGET="$2" _gos_sudo_for_target direct-ok
    printf "after-direct\n"
    printf "after-direct-err\n" >&2
    GOS_SUDO_TARGET="$2" _gos_sudo_for_target denied-then-ok
    printf "after-retry\n"
    printf "after-retry-err\n" >&2
    GOS_SUDO_TARGET="$2" _gos_sudo_for_target always-denied || printf "status=%s\n" "$?"
    printf "after-denied-err\n" >&2
    GOS_SUDO_TARGET="$2" _gos_sudo_for_target plain-fail || printf "status=%s\n" "$?"
    printf "after-fail-err\n" >&2
  ' bash "$sourceable_script" "${sudo_case}/target" \
  >"${sudo_case}/stdout" 2>"${sudo_case}/stderr" || fail "sudo replay harness failed: $(cat "${sudo_case}/stderr")"
expected_sudo_stdout="$(printf '%s\n' direct-output after-direct moved after-retry status=4 partial-output status=3)"
expected_sudo_stderr="$(printf '%s\n' direct-warning after-direct-err sudo-warning after-retry-err 'always-denied: Permission denied' 'always-denied: Permission denied' after-denied-err 'plain-fail: boom' after-fail-err)"
[ "$(cat "${sudo_case}/stdout")" = "$expected_sudo_stdout" ] || fail "sudo replay stdout lost line endings: $(cat "${sudo_case}/stdout")"
[ "$(cat "${sudo_case}/stderr")" = "$expected_sudo_stderr" ] || fail "sudo replay stderr lost line endings: $(cat "${sudo_case}/stderr")"
pass "sudo wrapper replays captured output with its line endings on every path"

PATH="${fake_bin}:${original_path}" \
  GOS_INSTALL_DIR="${test_root}/normalize/go" \
  GOS_CACHE_DIR="${test_root}/normalize/cache" \
  GOS_TEST_REAL_MV="$real_mv" \
  bash -c '
    set -euo pipefail
    . "$1"

    for pair in \
      "1.28.0-rc.1=1.28rc1" \
      "go1.28.0-rc.1=1.28rc1" \
      "1.28.0-rc1=1.28rc1" \
      "1.28-rc.1=1.28rc1" \
      "1.28-rc1=1.28rc1" \
      "1.28.0-beta.2=1.28beta2" \
      "1.28rc1=1.28rc1" \
      "1.27.5=1.27.5" \
      "1.27=1.27" \
      "latest=latest" \
      "1.9.2rc2=1.9.2rc2"; do
      input="${pair%%=*}"
      expected="${pair#*=}"
      _gos_normalize_version version "$input"
      if [ "$version" != "$expected" ]; then
        printf "normalize %s: got %s, want %s\n" "$input" "$version" "$expected" >&2
        exit 1
      fi
      if [ "$expected" != "latest" ] && ! _gos_version_syntax_is_valid "$version"; then
        printf "normalized %s -> %s was not valid\n" "$input" "$version" >&2
        exit 1
      fi
    done

    for bad in \
      "1.28.1-rc.1" \
      "1.28.0-alpha.1" \
      "1.28.0-RC.1" \
      "1.28.0-rc." \
      "1.28.0-rc" \
      "1.28.0-rc.1+x" \
      "../1.28.0-rc.1"; do
      _gos_normalize_version line "$bad"
      if _gos_version_syntax_is_valid "$line"; then
        printf "invalid %s normalized to valid %s\n" "$bad" "$line" >&2
        exit 1
      fi
    done

    nl_input=$'\''1.28.0-rc.1\n'\''
    _gos_normalize_version out "$nl_input"
    if _gos_version_syntax_is_valid "$out"; then
      printf "trailing-newline input normalized to valid %s\n" "$out" >&2
      exit 1
    fi
  ' bash "$sourceable_script" || fail "_gos_normalize_version unit checks failed"
pass "_gos_normalize_version rewrites SemVer pre-releases and rejects unsupported forms"

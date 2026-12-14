#!/usr/bin/env bash
set -euo pipefail
# gos-suite: skip-os=windows
# Hermetic regression coverage for Go pre-release (go1.28rc1) discovery,
# version sorting, parser agreement, installation, doctor, verify, and each.

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/lib.bash
. "${repo_root}/tests/lib.bash"
script="${repo_root}/gos.sh"
# shellcheck source=tests/lib-features.bash
. "${repo_root}/tests/lib-features.bash"

# Pure-function version sorting, comparison, and validation for the Go 1.26-1.28 cycle.
sort_output="$(
  PATH="${fake_bin}:${original_path}" \
    GOS_INSTALL_DIR="${test_root}/sort/go" \
    GOS_CACHE_DIR="${test_root}/sort/cache" \
    GOS_TEST_REAL_MV="$real_mv" \
    bash -c '
      set -euo pipefail
      . "$1"
      printf "%s\n" 1.28.0 1.27.5 1.28rc2 1.26.12 1.28rc1 1.27rc3 1.28beta1 1.27.0 | _gos_sort_versions
      _gos_go_version_is_newer 1.28rc1 1.27.5
      _gos_go_version_is_newer 1.28rc2 1.28rc1
      _gos_go_version_is_newer 1.28.0 1.28rc1
      _gos_go_version_is_newer 1.28rc1 1.28beta1
      if _gos_go_version_is_newer 1.27.5 1.28rc1; then exit 1; fi
      if _gos_go_version_is_newer 1.28rc1 1.28.0; then exit 1; fi
      _gos_version_syntax_is_valid 1.28rc1
      _gos_go_version_output_is_valid "go version go1.28rc1 darwin/arm64"
      _gos_go_version_output_is_valid "go version go1.28rc1 linux/amd64"
      _gos_go_version_output_is_valid "go version go1.28rc1 windows/amd64"
    ' bash "$sourceable_script"
)"
expected_sort_output="$(
  cat <<'SORT_OUTPUT'
1.26.12
1.27rc3
1.27.0
1.27.5
1.28beta1
1.28rc1
1.28rc2
1.28.0
SORT_OUTPUT
)"
[ "$sort_output" = "$expected_sort_output" ] \
  || fail "go1.28rc1 version ordering changed. Output: ${sort_output}"
pass "version helpers sort, compare, and validate go1.28rc1 cleanly"

# Realistic go.dev feed fixtures: default feed carries stable releases only;
# include=all adds pre-releases (with per-file version fields as live go.dev emits).
feeds_dir="${test_root}/feeds"
mkdir -p "$feeds_dir"

feed_default="${feeds_dir}/default.json"
cat >"$feed_default" <<'JSON'
[
  {
    "version": "go1.27.5",
    "stable": true,
    "files": [
      {"filename": "go1.27.5.src.tar.gz", "os": "", "arch": "", "version": "go1.27.5", "kind": "source", "sha256": "srcsha"},
      {"filename": "go1.27.5.darwin-arm64.tar.gz", "os": "darwin", "arch": "arm64", "version": "go1.27.5", "kind": "archive", "sha256": "expectedsha"},
      {"filename": "go1.27.5.linux-amd64.tar.gz", "os": "linux", "arch": "amd64", "version": "go1.27.5", "kind": "archive", "sha256": "linuxsha"},
      {"filename": "go1.27.5.windows-amd64.zip", "os": "windows", "arch": "amd64", "version": "go1.27.5", "kind": "archive", "sha256": "winsha"}
    ]
  },
  {
    "version": "go1.26.12",
    "stable": true,
    "files": [
      {"filename": "go1.26.12.darwin-arm64.tar.gz", "os": "darwin", "arch": "arm64", "version": "go1.26.12", "kind": "archive", "sha256": "expectedsha"}
    ]
  }
]
JSON

feed_all_rc1="${feeds_dir}/all-rc1.json"
cat >"$feed_all_rc1" <<'JSON'
[
  {
    "version": "go1.28rc1",
    "stable": false,
    "files": [
      {"filename": "go1.28rc1.src.tar.gz", "os": "", "arch": "", "version": "go1.28rc1", "kind": "source", "sha256": "srcsha"},
      {"filename": "go1.28rc1.darwin-arm64.tar.gz", "os": "darwin", "arch": "arm64", "version": "go1.28rc1", "kind": "archive", "sha256": "expectedsha"},
      {"filename": "go1.28rc1.linux-amd64.tar.gz", "os": "linux", "arch": "amd64", "version": "go1.28rc1", "kind": "archive", "sha256": "linuxsha"},
      {"filename": "go1.28rc1.windows-amd64.zip", "os": "windows", "arch": "amd64", "version": "go1.28rc1", "kind": "archive", "sha256": "winsha"}
    ]
  },
  {
    "version": "go1.27.5",
    "stable": true,
    "files": [
      {"filename": "go1.27.5.darwin-arm64.tar.gz", "os": "darwin", "arch": "arm64", "version": "go1.27.5", "kind": "archive", "sha256": "expectedsha"},
      {"filename": "go1.27.5.linux-amd64.tar.gz", "os": "linux", "arch": "amd64", "version": "go1.27.5", "kind": "archive", "sha256": "linuxsha"}
    ]
  },
  {
    "version": "go1.27.0",
    "stable": true,
    "files": [
      {"filename": "go1.27.0.darwin-arm64.tar.gz", "os": "darwin", "arch": "arm64", "version": "go1.27.0", "kind": "archive", "sha256": "expectedsha"}
    ]
  },
  {
    "version": "go1.27rc3",
    "stable": false,
    "files": [
      {"filename": "go1.27rc3.darwin-arm64.tar.gz", "os": "darwin", "arch": "arm64", "version": "go1.27rc3", "kind": "archive", "sha256": "expectedsha"}
    ]
  },
  {
    "version": "go1.26.12",
    "stable": true,
    "files": [
      {"filename": "go1.26.12.darwin-arm64.tar.gz", "os": "darwin", "arch": "arm64", "version": "go1.26.12", "kind": "archive", "sha256": "expectedsha"}
    ]
  }
]
JSON

feed_all_with_final="${feeds_dir}/all-with-final.json"
cat >"$feed_all_with_final" <<'JSON'
[
  {
    "version": "go1.28.0",
    "stable": true,
    "files": [
      {"filename": "go1.28.0.darwin-arm64.tar.gz", "os": "darwin", "arch": "arm64", "version": "go1.28.0", "kind": "archive", "sha256": "expectedsha"}
    ]
  },
  {
    "version": "go1.28rc1",
    "stable": false,
    "files": [
      {"filename": "go1.28rc1.darwin-arm64.tar.gz", "os": "darwin", "arch": "arm64", "version": "go1.28rc1", "kind": "archive", "sha256": "expectedsha"}
    ]
  },
  {
    "version": "go1.27.5",
    "stable": true,
    "files": [
      {"filename": "go1.27.5.darwin-arm64.tar.gz", "os": "darwin", "arch": "arm64", "version": "go1.27.5", "kind": "archive", "sha256": "expectedsha"}
    ]
  },
  {
    "version": "go1.26.12",
    "stable": true,
    "files": [
      {"filename": "go1.26.12.darwin-arm64.tar.gz", "os": "darwin", "arch": "arm64", "version": "go1.26.12", "kind": "archive", "sha256": "expectedsha"}
    ]
  }
]
JSON

feed_all_pre_freeze="${feeds_dir}/all-pre-freeze.json"
cat >"$feed_all_pre_freeze" <<'JSON'
[
  {
    "version": "go1.27.5",
    "stable": true,
    "files": [
      {"filename": "go1.27.5.darwin-arm64.tar.gz", "os": "darwin", "arch": "arm64", "version": "go1.27.5", "kind": "archive", "sha256": "expectedsha"}
    ]
  },
  {
    "version": "go1.27.0",
    "stable": true,
    "files": [
      {"filename": "go1.27.0.darwin-arm64.tar.gz", "os": "darwin", "arch": "arm64", "version": "go1.27.0", "kind": "archive", "sha256": "expectedsha"}
    ]
  },
  {
    "version": "go1.27rc3",
    "stable": false,
    "files": [
      {"filename": "go1.27rc3.darwin-arm64.tar.gz", "os": "darwin", "arch": "arm64", "version": "go1.27rc3", "kind": "archive", "sha256": "expectedsha"}
    ]
  },
  {
    "version": "go1.26.12",
    "stable": true,
    "files": [
      {"filename": "go1.26.12.darwin-arm64.tar.gz", "os": "darwin", "arch": "arm64", "version": "go1.26.12", "kind": "archive", "sha256": "expectedsha"}
    ]
  }
]
JSON

# Verify discovery, sorting, platforms, latest, and latest --pre across all 3 parser paths.
parser_cases_run=0
parser_cases_skipped=0
for parsers in jq python3 none; do
  case "$parsers" in
    jq | python3)
      if [ ! -x "${test_root}/parser-${parsers}/${parsers}" ]; then
        if [ "${CI:-}" = "true" ]; then
          fail "feed parser ${parsers} is required in CI so every parser branch runs"
        fi
        skip_assertion "go1.28rc1 parser ${parsers} cases skipped: ${parsers} not installed on this host"
        parser_cases_skipped=$((parser_cases_skipped + 1))
        continue
      fi
      ;;
  esac

  case_dir="${test_root}/parsers-${parsers}"
  GOS_TEST_PARSERS="$parsers" \
    GOS_TEST_FEED_DEFAULT_FILE="$feed_default" \
    GOS_TEST_FEED_ALL_FILE="$feed_all_rc1" \
    run_gos "$case_dir" bash "$script" list --json
  assert_status 0 "$status" "list --json with go1.28rc1 (parsers=${parsers})" "$output"
  assert_json "$output" "list --json with go1.28rc1 (parsers=${parsers})"
  assert_contains "$output" '"versions":["go1.26.12","go1.27rc3","go1.27.0","go1.27.5","go1.28rc1"]' \
    "list discovers and sorts go1.28rc1 (parsers=${parsers})"

  GOS_TEST_PARSERS="$parsers" \
    GOS_TEST_FEED_DEFAULT_FILE="$feed_default" \
    GOS_TEST_FEED_ALL_FILE="$feed_all_rc1" \
    run_gos "$case_dir" bash "$script" list --minor --json
  assert_status 0 "$status" "list --minor --json with go1.28rc1 (parsers=${parsers})" "$output"
  assert_contains "$output" '"versions":["go1.26.12","go1.27.5","go1.28rc1"]' \
    "list --minor surfaces go1.28rc1 for minor 1.28 (parsers=${parsers})"

  GOS_TEST_PARSERS="$parsers" \
    GOS_TEST_FEED_DEFAULT_FILE="$feed_default" \
    GOS_TEST_FEED_ALL_FILE="$feed_all_rc1" \
    run_gos "$case_dir" bash "$script" platforms 1.28rc1 --json
  assert_status 0 "$status" "platforms 1.28rc1 --json (parsers=${parsers})" "$output"
  assert_contains "$output" '"platforms":["darwin/arm64","linux/amd64","windows/amd64"]' \
    "platforms resolves go1.28rc1 archives without source tarball (parsers=${parsers})"

  # Ordering once go1.28.0 publishes: 1.27.5 < 1.28rc1 < 1.28.0.
  final_dir="${test_root}/parsers-final-${parsers}"
  GOS_TEST_PARSERS="$parsers" \
    GOS_TEST_FEED_DEFAULT_FILE="$feed_default" \
    GOS_TEST_FEED_ALL_FILE="$feed_all_with_final" \
    run_gos "$final_dir" bash "$script" list --json
  assert_status 0 "$status" "list --json with go1.28.0 (parsers=${parsers})" "$output"
  assert_contains "$output" '"versions":["go1.26.12","go1.27.5","go1.28rc1","go1.28.0"]' \
    "list orders 1.27.5 < 1.28rc1 < 1.28.0 (parsers=${parsers})"

  # latest (without --pre) still selects stable 1.27.5; latest --pre selects 1.28rc1.
  stable_dir="${test_root}/latest-stable-${parsers}"
  pre_dir="${test_root}/latest-pre-${parsers}"
  if [ "$parsers" = "none" ]; then
    GOS_TEST_PARSERS="$parsers" \
      GOS_TEST_ALLOW_UNVERIFIED=1 \
      GOS_TEST_FEED_DEFAULT_FILE="$feed_default" \
      GOS_TEST_FEED_ALL_FILE="$feed_all_rc1" \
      run_gos "$stable_dir" bash "$script" latest
    assert_status 0 "$status" "latest stable (parsers=none)" "$output"
    assert_contains "$output" "Latest: go1.27.5" "latest selects stable 1.27.5 (parsers=none)"
    [ "$(<"${stable_dir}/go/VERSION_MARKER")" = "new-1.27.5" ] || fail "latest did not install 1.27.5 (parsers=none)"

    GOS_TEST_PARSERS="$parsers" \
      GOS_TEST_ALLOW_UNVERIFIED=1 \
      GOS_TEST_FEED_DEFAULT_FILE="$feed_default" \
      GOS_TEST_FEED_ALL_FILE="$feed_all_rc1" \
      run_gos "$pre_dir" bash "$script" latest --pre
    assert_status 0 "$status" "latest --pre (parsers=none)" "$output"
    assert_contains "$output" "Latest: go1.28rc1" "latest --pre selects 1.28rc1 (parsers=none)"
    [ "$(<"${pre_dir}/go/VERSION_MARKER")" = "new-1.28rc1" ] || fail "latest --pre did not install 1.28rc1 (parsers=none)"
  else
    GOS_TEST_PARSERS="$parsers" \
      GOS_TEST_REQUIRE_CHECKSUM=feed \
      GOS_TEST_FEED_DEFAULT_FILE="$feed_default" \
      GOS_TEST_FEED_ALL_FILE="$feed_all_rc1" \
      run_gos "$stable_dir" bash "$script" latest
    assert_status 0 "$status" "latest stable (parsers=${parsers})" "$output"
    assert_contains "$output" "Latest: go1.27.5" "latest selects stable 1.27.5 (parsers=${parsers})"
    assert_contains "$output" "Checksum verified." "latest verifies feed checksum (parsers=${parsers})"
    [ "$(<"${stable_dir}/go/VERSION_MARKER")" = "new-1.27.5" ] || fail "latest did not install 1.27.5 (parsers=${parsers})"

    GOS_TEST_PARSERS="$parsers" \
      GOS_TEST_REQUIRE_CHECKSUM=feed \
      GOS_TEST_FEED_DEFAULT_FILE="$feed_default" \
      GOS_TEST_FEED_ALL_FILE="$feed_all_rc1" \
      run_gos "$pre_dir" bash "$script" latest --pre
    assert_status 0 "$status" "latest --pre (parsers=${parsers})" "$output"
    assert_contains "$output" "Latest: go1.28rc1" "latest --pre selects 1.28rc1 (parsers=${parsers})"
    assert_contains "$output" "Checksum verified." "latest --pre verifies feed checksum (parsers=${parsers})"
    [ "$(<"${pre_dir}/go/VERSION_MARKER")" = "new-1.28rc1" ] || fail "latest --pre did not install 1.28rc1 (parsers=${parsers})"
    probe_out="$("${pre_dir}/go/bin/go" version)"
    assert_contains "$probe_out" "go version go1.28rc1" "activated go version probe (parsers=${parsers})"
  fi

  parser_cases_run=$((parser_cases_run + 1))
done
if [ "$parser_cases_skipped" -eq 0 ]; then
  pass "go1.28rc1 discovery, sorting, platforms, and latest --pre agree across jq, python3, and grep"
else
  pass "go1.28rc1 discovery, sorting, platforms, and latest --pre agree across ${parser_cases_run}/3 available parsers"
fi

# Direct install of 1.28rc1 with mandatory feed checksum, followed by current, doctor, and verify.
case_dir="${test_root}/install-rc1"
GOS_TEST_REQUIRE_CHECKSUM=feed \
  GOS_TEST_FEED_DEFAULT_FILE="$feed_default" \
  GOS_TEST_FEED_ALL_FILE="$feed_all_rc1" \
  run_gos "$case_dir" bash "$script" install 1.28rc1
assert_status 0 "$status" "gos install 1.28rc1" "$output"
assert_contains "$output" "Checksum verified." "install 1.28rc1 verifies feed checksum"
[ "$(<"${case_dir}/go/VERSION_MARKER")" = "new-1.28rc1" ] || fail "install 1.28rc1 did not activate go1.28rc1"
probe_out="$("${case_dir}/go/bin/go" version)"
assert_contains "$probe_out" "go version go1.28rc1 darwin/arm64" "install 1.28rc1 go version probe"

run_gos "$case_dir" env PATH="${case_dir}/go/bin:${fake_bin}:${original_path}" bash "$script" current
assert_status 0 "$status" "current with go1.28rc1" "$output"
[ "$output" = "go1.28rc1" ] || fail "expected plain current go1.28rc1, got: ${output}"

GOS_TEST_FEED_DEFAULT_FILE="$feed_default" \
  GOS_TEST_FEED_ALL_FILE="$feed_all_rc1" \
  run_gos "$case_dir" bash "$script" list
assert_status 0 "$status" "list with go1.28rc1" "$output"
printf '%s\n' "$output" | grep -Fx "go1.28rc1" >/dev/null \
  || fail "plain list missing exact go1.28rc1 line: ${output}"

run_gos "$case_dir" env PATH="${case_dir}/go/bin:${fake_bin}:${original_path}" bash "$script" current --json
assert_status 0 "$status" "current --json with go1.28rc1" "$output"
assert_json "$output" "current --json with go1.28rc1"
assert_contains "$output" '"version":"1.28rc1","current":"go1.28rc1"' "current reports 1.28rc1"

run_gos "$case_dir" env PATH="${case_dir}/go/bin:${fake_bin}:${original_path}" bash "$script" doctor --json
assert_status 0 "$status" "doctor --json with go1.28rc1" "$output"
assert_json "$output" "doctor --json with go1.28rc1"
assert_contains "$output" '"status":"ok"' "doctor passes on go1.28rc1"
assert_contains "$output" 'go version go1.28rc1 darwin/arm64' "doctor reports go1.28rc1 runtime"

GOS_TEST_STDERR_FILE="${case_dir}/verify.stderr" \
  GOS_TEST_REQUIRE_CHECKSUM=feed \
  GOS_TEST_FEED_DEFAULT_FILE="$feed_default" \
  GOS_TEST_FEED_ALL_FILE="$feed_all_rc1" \
  run_gos "$case_dir" bash "$script" verify --json
assert_status 0 "$status" "verify --json on go1.28rc1" "$output"
assert_json "$output" "verify --json on go1.28rc1"
assert_contains "$output" '"version":"go1.28rc1"' "verify reports go1.28rc1"
assert_contains "$output" '"ok":true' "verify confirms pristine go1.28rc1 install"
pass "gos install 1.28rc1, current, doctor, and verify handle go1.28rc1 cleanly"

# Pre-freeze window (no active pre-release newer than stable): latest --pre
# resolves cleanly to 1.27.5, and installing the newest published RC succeeds.
case_dir="${test_root}/pre-freeze-window"
GOS_TEST_REQUIRE_CHECKSUM=feed \
  GOS_TEST_FEED_DEFAULT_FILE="$feed_default" \
  GOS_TEST_FEED_ALL_FILE="$feed_all_pre_freeze" \
  run_gos "$case_dir" bash "$script" latest --pre
assert_status 0 "$status" "latest --pre before rc1 publishes" "$output"
assert_contains "$output" "Latest: go1.27.5" "latest --pre falls back to newest stable when no newer rc exists"
[ "$(<"${case_dir}/go/VERSION_MARKER")" = "new-1.27.5" ] || fail "latest --pre did not install 1.27.5"

GOS_TEST_REQUIRE_CHECKSUM=feed \
  GOS_TEST_FEED_DEFAULT_FILE="$feed_default" \
  GOS_TEST_FEED_ALL_FILE="$feed_all_pre_freeze" \
  run_gos "$case_dir" bash "$script" install go1.27rc3
assert_status 0 "$status" "install historical rc before next rc1" "$output"
assert_contains "$output" "Checksum verified." "historical rc verifies feed checksum"
[ "$(<"${case_dir}/go/VERSION_MARKER")" = "new-1.27rc3" ] || fail "install go1.27rc3 did not activate"

run_gos "$case_dir" env PATH="${case_dir}/go/bin:${fake_bin}:${original_path}" bash "$script" current
assert_status 0 "$status" "current with go1.27rc3" "$output"
[ "$output" = "go1.27rc3" ] || fail "expected plain current go1.27rc3, got: ${output}"

run_gos "$case_dir" env PATH="${case_dir}/go/bin:${fake_bin}:${original_path}" bash "$script" current --json
assert_status 0 "$status" "current --json with go1.27rc3" "$output"
assert_json "$output" "current --json with go1.27rc3"
assert_contains "$output" '"version":"1.27rc3","current":"go1.27rc3"' "current --json reports 1.27rc3"

run_gos "$case_dir" env PATH="${case_dir}/go/bin:${fake_bin}:${original_path}" bash "$script" doctor --json
assert_status 0 "$status" "doctor --json with go1.27rc3" "$output"
assert_json "$output" "doctor --json with go1.27rc3"
assert_contains "$output" '"status":"ok"' "doctor passes on go1.27rc3"
assert_contains "$output" 'go version go1.27rc3 darwin/arm64' "doctor reports go1.27rc3 runtime"

GOS_TEST_STDERR_FILE="${case_dir}/verify.stderr" \
  GOS_TEST_REQUIRE_CHECKSUM=feed \
  GOS_TEST_FEED_DEFAULT_FILE="$feed_default" \
  GOS_TEST_FEED_ALL_FILE="$feed_all_pre_freeze" \
  run_gos "$case_dir" bash "$script" verify --json
assert_status 0 "$status" "verify --json on go1.27rc3" "$output"
assert_json "$output" "verify --json on go1.27rc3"
assert_contains "$output" '"version":"go1.27rc3"' "verify reports go1.27rc3"
assert_contains "$output" '"ok":true' "verify confirms pristine go1.27rc3 install"
pass "pre-freeze window handles latest --pre, explicit rc install, current, doctor, and verify"

# Side-by-side matrix execution across stable 1.27.5 and pre-release 1.28rc1.
case_dir="${test_root}/each-rc1"
GOS_TEST_VERSIONS_DIR="${case_dir}/versions" \
  GOS_TEST_REQUIRE_CHECKSUM=feed \
  GOS_TEST_FEED_DEFAULT_FILE="$feed_default" \
  GOS_TEST_FEED_ALL_FILE="$feed_all_rc1" \
  run_gos "$case_dir" bash "$script" each 1.27.5,1.28rc1 -- go version
assert_status 0 "$status" "gos each 1.27.5,1.28rc1 -- go version" "$output"
assert_contains "$output" "=== go1.27.5 ===" "each header for 1.27.5"
assert_contains "$output" "go version go1.27.5 darwin/arm64" "each runs 1.27.5 binary"
assert_contains "$output" "=== go1.28rc1 ===" "each header for 1.28rc1"
assert_contains "$output" "go version go1.28rc1 darwin/arm64" "each runs 1.28rc1 binary"
assert_contains "$output" "all 2 version(s) passed." "each summary reports both passed"

GOS_TEST_VERSIONS_DIR="${case_dir}/versions" \
  run_gos "$case_dir" bash "$script" list --installed
assert_status 0 "$status" "list --installed with 1.27.5 and 1.28rc1" "$output"
expected_installed="$(printf '%s\n' go1.27.5 go1.28rc1)"
[ "$output" = "$expected_installed" ] \
  || fail "list --installed ordering mismatch for pre-release: ${output}"
pass "gos each and side-by-side listing handle 1.27.5 alongside 1.28rc1"

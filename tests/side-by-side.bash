#!/usr/bin/env bash
set -euo pipefail
# gos-suite: skip-os=windows
# Side-by-side (GOS_VERSIONS_DIR) mode: install, switch, run, each, uninstall.

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/lib.bash
. "${repo_root}/tests/lib.bash"
script="${repo_root}/gos.sh"
# shellcheck source=tests/lib-features.bash
. "${repo_root}/tests/lib-features.bash"

# Side-by-side mode needs real symlinks; Git Bash's ln -s copies, so probe
# the filesystem capability instead of sniffing the OS. Probe with a file
# target: a directory target would make Git Bash deep-copy it.
symlink_probe="${test_root}/symlink-probe"
if ln -s "$script" "$symlink_probe" 2>/dev/null && [ -L "$symlink_probe" ]; then
  rm -f "$symlink_probe"

  case_dir="${test_root}/versions-mode"
  versions_dir="${case_dir}/versions"
  GOS_TEST_VERSIONS_DIR="$versions_dir" run_gos "$case_dir" bash "$script" install 1.21.6
  [ "$status" -eq 0 ] || fail "versions-mode install failed: ${output}"
  [ -x "${versions_dir}/go1.21.6/bin/go" ] || fail "versions-mode did not install under GOS_VERSIONS_DIR"
  [ -L "${case_dir}/go" ] || fail "versions-mode did not create an install-dir symlink"
  [ "$(readlink "${case_dir}/go")" = "${versions_dir}/go1.21.6" ] || fail "install-dir symlink points at the wrong version"
  [ "$(<"${case_dir}/go/VERSION_MARKER")" = "new-1.21.6" ] || fail "active symlink does not serve the new version"

  GOS_TEST_VERSIONS_DIR="$versions_dir" run_gos "$case_dir" bash "$script" install 1.20.0
  [ "$status" -eq 0 ] || fail "versions-mode second install failed: ${output}"
  [ -x "${versions_dir}/go1.21.6/bin/go" ] || fail "previous version was removed by a new install"
  [ "$(readlink "${case_dir}/go")" = "${versions_dir}/go1.20.0" ] || fail "symlink did not switch to the new version"

  : >"${case_dir}/urls.log"
  GOS_TEST_VERSIONS_DIR="$versions_dir" run_gos "$case_dir" bash "$script" install 1.21.6
  [ "$status" -eq 0 ] || fail "versions-mode switch back failed: ${output}"
  assert_contains "$output" "Using installed go1.21.6" "versions-mode fast path"
  [ "$(readlink "${case_dir}/go")" = "${versions_dir}/go1.21.6" ] || fail "fast path did not repoint the symlink"
  if grep -q 'dl/go1' "${case_dir}/urls.log"; then
    fail "switching to an installed version must not download anything"
  fi

  GOS_TEST_VERSIONS_DIR="$versions_dir" run_gos "$case_dir" bash "$script" list --installed
  [ "$status" -eq 0 ] || fail "list --installed failed: ${output}"
  assert_contains "$output" "go1.20.0" "list installed old"
  assert_contains "$output" "go1.21.6" "list installed new"
  assert_not_contains "$output" "(active)" "list installed piped output has no active marker"
  case "$output" in
    *$'\033['*) fail "list --installed non-tty output must not contain ANSI: ${output}" ;;
  esac
  GOS_TEST_VERSIONS_DIR="$versions_dir" GOS_TEST_GO_VERSION="1.21.6" run_gos "$case_dir" bash "$script" list --installed --json
  [ "$status" -eq 0 ] || fail "list --installed --json failed: ${output}"
  assert_json "$output" "list --installed --json"
  assert_contains "$output" '"installed":["go1.20.0","go1.21.6"]' "list installed json"
  assert_contains "$output" '"active":"go1.21.6"' "list installed json active"

  mkdir -p "${versions_dir}/go1.21.5/bin"
  printf '#!/usr/bin/env bash\necho "go version go1.21.5 darwin/arm64"\n' >"${versions_dir}/go1.21.5/bin/go"
  chmod +x "${versions_dir}/go1.21.5/bin/go"
  GOS_TEST_VERSIONS_DIR="$versions_dir" run_gos "$case_dir" bash "$script" list --installed --minor
  [ "$status" -eq 0 ] || fail "list --installed --minor failed: ${output}"
  assert_contains "$output" "go1.21.6" "installed minor keeps newest patch"
  assert_not_contains "$output" "go1.21.5" "installed minor drops older patch"
  rm -rf "${versions_dir}/go1.21.5"

  : >"${case_dir}/urls.log"
  active_before=$(readlink "${case_dir}/go")
  GOS_TEST_VERSIONS_DIR="$versions_dir" run_gos "$case_dir" bash "$script" run 1.20.0 go version
  [ "$status" -eq 0 ] || fail "run installed exact version failed: ${output}"
  assert_contains "$output" "go version go1.20.0 darwin/arm64" "run exact version output"
  [ "$(readlink "${case_dir}/go")" = "$active_before" ] || fail "run exact version changed the active symlink"
  if [ -s "${case_dir}/urls.log" ]; then
    fail "run with an installed exact version must not reach the network"
  fi

  # An on-demand install inside gos run must keep the command's stdout clean:
  # every progress line goes to stderr there.
  rm -rf "${versions_dir}/go1.20.0"
  GOS_TEST_STDERR_FILE="${case_dir}/run-install.err" GOS_TEST_VERSIONS_DIR="$versions_dir" run_gos "$case_dir" bash "$script" run 1.20.0 go version
  [ "$status" -eq 0 ] || fail "run with an on-demand install failed: ${output}"
  [ "$output" = "go version go1.20.0 darwin/arm64" ] || fail "run must keep stdout for the command only, got: ${output}"
  assert_contains "$(<"${case_dir}/run-install.err")" "Extracting..." "run install progress goes to stderr"
  assert_contains "$(<"${case_dir}/run-install.err")" "Installed go1.20.0 at" "run install completion goes to stderr"

  : >"${case_dir}/urls.log"
  GOS_TEST_VERSIONS_DIR="$versions_dir" run_gos "$case_dir" bash "$script" run 1.20 go version
  [ "$status" -eq 0 ] || fail "run installed bare minor failed: ${output}"
  assert_contains "$output" "go version go1.20.0 darwin/arm64" "run bare minor output"
  [ "$(readlink "${case_dir}/go")" = "$active_before" ] || fail "run bare minor changed the active symlink"
  if [ -s "${case_dir}/urls.log" ]; then
    fail "run with an installed bare minor must not reach the network"
  fi

  GOS_TEST_VERSIONS_DIR="$versions_dir" run_gos "$case_dir" bash "$script" run 1.20.0 bash -c 'exit 7'
  [ "$status" -eq 7 ] || fail "run should propagate command exit status 7, got ${status}. Output: ${output}"
  for child_status in 0 1 2 3 4 5 7 130 143; do
    # shellcheck disable=SC2016 # Positional parameters belong to the child shell.
    GOS_TEST_STDERR_FILE="${case_dir}/child.err" GOS_TEST_VERSIONS_DIR="$versions_dir" run_gos "$case_dir" bash "$script" run 1.20.0 -- bash -c 'printf "%s\n" "$1"; exit "$2"' _ --json "$child_status"
    assert_status "$child_status" "$status" "run child exit ${child_status}" "$output"
    [ "$output" = '--json' ] || fail "run consumed the child JSON flag or changed stdout: ${output}"
  done
  # shellcheck disable=SC2016 # Positional parameters belong to the child shell.
  GOS_TEST_VERSIONS_DIR="$versions_dir" run_gos "$case_dir" bash "$script" each 1.20.0,1.21.6 -- bash -c 'printf "%s\n" "$1"; exit 4' _ --json
  assert_status 1 "$status" "each child verification-like status" "$output"
  assert_contains "$output" '--json' "each forwards child JSON argument"
  assert_contains "$output" '2/2 version(s) failed.' "each runs all children after a failure"
  assert_not_contains "$output" '"error":{' "each never appends JSON to child stdout"
  GOS_TEST_VERSIONS_DIR="$versions_dir" GOS_TEST_DOWNLOAD_MODE=fail-all run_gos "$case_dir" bash "$script" each 1.19.8,1.18.9 -- go version
  assert_status 1 "$status" "each failed installs keep aggregate status" "$output"
  assert_contains "$output" '2/2 version(s) failed.' "each continues after failed installations"
  pass "run uses installed side-by-side versions without switching and propagates exit codes"

  # Capture the launcher's pid before exec so a helper that adds a wrapper
  # process cannot silently change run's process-replacement contract.
  launch="${case_dir}/launch.bash"
  child="${case_dir}/inspect-command.bash"
  cat >"$launch" <<'LAUNCH'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$$" >"$GOS_TEST_COMMAND_PID"
exec bash "$@"
LAUNCH
  cat >"$child" <<'CHILD'
#!/usr/bin/env bash
set -euo pipefail
[ -z "${GOROOT+x}" ] || exit 90
[ "${GOTOOLCHAIN:-}" = go1.30.0+path ] || exit 91
[ "$PATH" = "${GOS_TEST_EXPECTED_BIN}:${GOS_TEST_ORIGINAL_COMMAND_PATH}" ] || exit 92
[ "$#" -eq 4 ] || exit 93
[ "$1" = 'two words' ] && [ "$2" = '' ] && [ "$3" = '--json' ] && [ "$4" = '*' ] || exit 94
[ ! -e "${GOS_INSTALL_DIR}.gos-lock" ] || exit 95
[ "${version_dir-}" = caller-version-dir ] || exit 96
printf '%s\n' "$$"
CHILD
  # Remove the version so run installs it under the mutation lock, which must
  # be gone before exec; install progress goes to stderr, so stdout is the pid.
  rm -rf "${versions_dir}/go1.20.0"
  GOROOT="${case_dir}/caller-root" GOTOOLCHAIN=go1.30.0+path \
    version_dir=caller-version-dir \
    GOS_TEST_STDERR_FILE="${case_dir}/run-exec.err" \
    GOS_TEST_COMMAND_PID="${case_dir}/command.pid" \
    GOS_TEST_EXPECTED_BIN="${versions_dir}/go1.20.0/bin" \
    GOS_TEST_ORIGINAL_COMMAND_PATH="${fake_bin}:${original_path}" \
    GOS_TEST_VERSIONS_DIR="$versions_dir" \
    run_gos "$case_dir" bash "$launch" "$script" run 1.20.0 -- bash "$child" 'two words' '' --json '*'
  assert_status 0 "$status" "run command environment and exact arguments" "$output"
  [ "$output" = "$(cat "${case_dir}/command.pid")" ] || fail "run added a wrapper process: ${output}"
  pass "run replaces its process with the exact child arguments and isolated Go environment"

  cat >"$child" <<'CHILD'
#!/usr/bin/env bash
set -euo pipefail
[ -z "${GOROOT+x}" ] || exit 90
[ "${GOTOOLCHAIN:-}" = go1.30.0+path ] || exit 91
version_bin="${PATH%%:*}"
[ "${PATH#*:}" = "$GOS_TEST_ORIGINAL_COMMAND_PATH" ] || exit 92
printf 'child=%s\n' "$version_bin" >>"$GOS_TEST_COMMAND_LOG"
case "$version_bin" in
  */go1.20.0/bin) exit 23 ;;
  */go1.21.6/bin) exit 0 ;;
  *) exit 93 ;;
esac
CHILD
  GOROOT="${case_dir}/caller-root" GOTOOLCHAIN=go1.30.0+path \
    GOS_TEST_COMMAND_LOG="${case_dir}/command.log" \
    GOS_TEST_ORIGINAL_COMMAND_PATH="${fake_bin}:${original_path}" \
    GOS_TEST_VERSIONS_DIR="$versions_dir" \
    run_gos "$case_dir" bash "$script" each 1.20.0,1.21.6 -- bash "$child"
  assert_status 1 "$status" "each command environment isolation" "$output"
  expected_log="$(printf 'child=%s/bin\n' "${versions_dir}/go1.20.0" "${versions_dir}/go1.21.6")"
  [ "$(cat "${case_dir}/command.log")" = "$expected_log" ] || fail "each did not run both isolated children"
  assert_contains "$output" 'go1.20.0 (exit 23)' "each records the first child status"
  assert_contains "$output" '✓ go1.21.6' "each continues with the second child"
  assert_contains "$output" '1/2 version(s) failed.' "each retains its aggregate status"
  pass "each isolates PATH and GOROOT per child and continues after a real failure"

  # A signaled child must remain a child result, rather than acquiring gos's
  # own error classification or aborting the remaining each iteration.
  # shellcheck disable=SC2016 # The child shell sends the signal to itself.
  GOS_TEST_VERSIONS_DIR="$versions_dir" run_gos "$case_dir" bash "$script" run 1.20.0 -- bash -c 'kill -TERM "$$"'
  assert_status 143 "$status" "run signal-derived child status" "$output"
  # shellcheck disable=SC2016 # Positional parameters belong to the child shell.
  GOS_TEST_VERSIONS_DIR="$versions_dir" run_gos "$case_dir" bash "$script" each 1.20.0,1.21.6 -- bash -c 'printf "%s\n" "$1"; kill -TERM "$$"' _ signal-child
  assert_status 1 "$status" "each signal-derived child status" "$output"
  [ "$(printf '%s\n' "$output" | grep -c '^signal-child$')" -eq 2 ] || fail "each aborted after a signaled child"
  assert_contains "$output" '(exit 143)' "each records signal-derived status"
  assert_contains "$output" '2/2 version(s) failed.' "each summarizes signaled children"
  pass "run preserves signal-derived status and each collects it without stopping"

  GOS_TEST_VERSIONS_DIR="$versions_dir" run_gos "$case_dir" bash "$script" uninstall 1.21.6
  [ "$status" -ne 0 ] || fail "uninstalling the active version should fail"
  assert_contains "$output" "is the active version" "uninstall active guard"
  GOS_TEST_VERSIONS_DIR="$versions_dir" run_gos "$case_dir" bash "$script" uninstall 1.20.0
  [ "$status" -eq 0 ] || fail "uninstall failed: ${output}"
  [ ! -d "${versions_dir}/go1.20.0" ] || fail "uninstall left the version directory"
  [ -L "${case_dir}/go.gos-rollback" ] || fail "rollback link should remain as a dangling symlink after uninstalling its target"
  GOS_TEST_VERSIONS_DIR="$versions_dir" run_gos "$case_dir" bash "$script" install 1.20.0
  [ "$status" -eq 0 ] || fail "install after dangling rollback failed: ${output}"
  assert_not_contains "$output" "rollback was not saved" "dangling rollback symlink should be replaced before saving a new rollback"
  [ -L "${case_dir}/go.gos-rollback" ] || fail "install after dangling rollback did not save a rollback link"
  [ "$(readlink "${case_dir}/go.gos-rollback")" = "${versions_dir}/go1.21.6" ] || fail "rollback link was not refreshed after replacing a dangling symlink"
  GOS_TEST_VERSIONS_DIR="$versions_dir" run_gos "$case_dir" bash "$script" install 1.21.6
  [ "$status" -eq 0 ] || fail "switch back after dangling rollback test failed: ${output}"
  GOS_TEST_VERSIONS_DIR="$versions_dir" run_gos "$case_dir" bash "$script" uninstall 1.19.0
  [ "$status" -ne 0 ] || fail "uninstalling a missing version should fail"
  assert_contains "$output" "is not installed" "uninstall missing version"
  # uninstall rejects trailing arguments, symmetric with install (the guard runs
  # before the active-version check, so this fails on the extra arg).
  GOS_TEST_VERSIONS_DIR="$versions_dir" run_gos "$case_dir" bash "$script" uninstall 1.21.6 extra
  [ "$status" -ne 0 ] || fail "uninstall should reject trailing arguments"
  assert_contains "$output" "unexpected argument for gos uninstall" "uninstall trailing args"
  # a bare X.Y resolves to the matching installed patch release, like install.
  GOS_TEST_VERSIONS_DIR="$versions_dir" run_gos "$case_dir" bash "$script" install 1.20.0
  [ "$status" -eq 0 ] || fail "reinstall 1.20.0 failed: ${output}"
  GOS_TEST_VERSIONS_DIR="$versions_dir" run_gos "$case_dir" bash "$script" install 1.21.6
  [ "$status" -eq 0 ] || fail "switch back to 1.21.6 failed: ${output}"
  GOS_TEST_VERSIONS_DIR="$versions_dir" run_gos "$case_dir" bash "$script" uninstall 1.20
  [ "$status" -eq 0 ] || fail "uninstall of a bare minor failed: ${output}"
  [ ! -d "${versions_dir}/go1.20.0" ] || fail "bare-minor uninstall did not remove go1.20.0"
  assert_contains "$output" "Uninstalled go1.20.0" "uninstall resolves bare X.Y to installed patch"

  active_before=$(readlink "${case_dir}/go")
  GOS_TEST_VERSIONS_DIR="$versions_dir" run_gos "$case_dir" bash "$script" run 1.20.0 go version
  [ "$status" -eq 0 ] || fail "run missing version install failed: ${output}"
  assert_contains "$output" "Installed go1.20.0 at ${versions_dir}/go1.20.0" "run missing version install"
  assert_contains "$output" "go version go1.20.0 darwin/arm64" "run missing version command output"
  [ -x "${versions_dir}/go1.20.0/bin/go" ] || fail "run missing version did not install into GOS_VERSIONS_DIR"
  [ "$(readlink "${case_dir}/go")" = "$active_before" ] || fail "run missing version changed the active symlink"
  [ ! -e "${case_dir}/go.gos-lock" ] || fail "run missing version left the gos lock behind"

  mkdir -p "${case_dir}/run-project"
  printf '1.21.6\n' >"${case_dir}/run-project/.go-version"
  pushd "${case_dir}/run-project" >/dev/null
  GOS_TEST_VERSIONS_DIR="$versions_dir" run_gos "$case_dir" bash "$script" run -- go version
  popd >/dev/null
  [ "$status" -eq 0 ] || fail "run with the project version failed: ${output}"
  assert_contains "$output" "Using Go 1.21.6 from ${case_dir}/run-project/.go-version" "run project version notice"
  assert_contains "$output" "go version go1.21.6 darwin/arm64" "run project version output"
  pushd "${case_dir}/run-project" >/dev/null
  GOS_TEST_VERSIONS_DIR="$versions_dir" run_gos "$case_dir" bash "$script" run --
  popd >/dev/null
  [ "$status" -ne 0 ] || fail "run -- without a command should fail"
  assert_contains "$output" "Usage: gos run [version] [--] <command>" "run project mode requires a command"
  mkdir -p "${case_dir}/run-empty"
  pushd "${case_dir}/run-empty" >/dev/null
  GOS_TEST_VERSIONS_DIR="$versions_dir" run_gos "$case_dir" bash "$script" run -- go version
  popd >/dev/null
  [ "$status" -ne 0 ] || fail "run -- without a project manifest should fail"
  assert_contains "$output" "no version given and no .go-version, .tool-versions, go.work, or go.mod found" "run project mode without manifest"

  GOS_TEST_VERSIONS_DIR="$versions_dir" run_gos "$case_dir" bash "$script" each 1.20.0,1.21.6 -- go version
  [ "$status" -eq 0 ] || fail "each across installed versions failed: ${output}"
  assert_contains "$output" "=== go1.20.0 ===" "each runs the first version"
  assert_contains "$output" "=== go1.21.6 ===" "each runs the second version"
  assert_contains "$output" "go version go1.20.0 darwin/arm64" "each uses the first version's go"
  assert_contains "$output" "go version go1.21.6 darwin/arm64" "each uses the second version's go"
  assert_contains "$output" "all 2 version(s) passed." "each reports an all-pass summary"
  GOS_TEST_VERSIONS_DIR="$versions_dir" run_gos "$case_dir" bash "$script" each 1.20.0,1.21.6 -- false
  [ "$status" -ne 0 ] || fail "each must fail when a command fails"
  assert_contains "$output" "2/2 version(s) failed." "each reports failures and exits non-zero"
  GOS_TEST_VERSIONS_DIR="$versions_dir" run_gos "$case_dir" bash "$script" each
  [ "$status" -ne 0 ] || fail "each without arguments should fail"
  assert_contains "$output" "Usage: gos each [--toolchain <local/inherit>] <v1,v2,...>" "each without a version list prints usage"
  GOS_TEST_VERSIONS_DIR="$versions_dir" run_gos "$case_dir" bash "$script" each 1.21.6
  [ "$status" -ne 0 ] || fail "each without a command should fail"
  assert_contains "$output" "Usage: gos each [--toolchain <local/inherit>] <v1,v2,...>" "each without a command prints usage"
  GOS_TEST_VERSIONS_DIR="$versions_dir" run_gos "$case_dir" bash "$script" each --json -- go version
  [ "$status" -ne 0 ] || fail "each --json should fail"
  assert_contains "$output" "gos each does not support --json" "each rejects --json"

  GOS_TEST_VERSIONS_DIR="$versions_dir" run_gos "$case_dir" bash "$script" uninstall --inactive --dry-run
  [ "$status" -eq 0 ] || fail "uninstall --inactive --dry-run failed: ${output}"
  assert_contains "$output" "Keeping go1.20.0" "inactive dry-run protects the rollback target"
  assert_contains "$output" "No inactive Go versions to remove" "inactive dry-run with only protected versions"
  mkdir -p "${versions_dir}/go1.19.9/bin"
  printf '#!/usr/bin/env bash\necho "go version go1.19.9 darwin/arm64"\n' >"${versions_dir}/go1.19.9/bin/go"
  chmod +x "${versions_dir}/go1.19.9/bin/go"
  GOS_TEST_VERSIONS_DIR="$versions_dir" run_gos "$case_dir" bash "$script" uninstall --inactive --dry-run
  [ "$status" -eq 0 ] || fail "uninstall --inactive --dry-run with candidates failed: ${output}"
  assert_contains "$output" "Would uninstall go1.19.9" "inactive dry-run previews removals"
  [ -d "${versions_dir}/go1.19.9" ] || fail "dry-run must not remove versions"
  GOS_TEST_VERSIONS_DIR="$versions_dir" run_gos "$case_dir" bash "$script" uninstall --inactive
  [ "$status" -eq 0 ] || fail "uninstall --inactive failed: ${output}"
  assert_contains "$output" "Uninstalled go1.19.9" "inactive removes unprotected versions"
  [ ! -d "${versions_dir}/go1.19.9" ] || fail "--inactive did not remove go1.19.9"
  [ -d "${versions_dir}/go1.20.0" ] || fail "--inactive must keep the rollback target"
  [ -d "${versions_dir}/go1.21.6" ] || fail "--inactive must keep the active version"
  [ "$(readlink "${case_dir}/go")" = "${versions_dir}/go1.21.6" ] || fail "--inactive changed the active symlink"
  GOS_TEST_VERSIONS_DIR="$versions_dir" run_gos "$case_dir" bash "$script" uninstall --inactive 1.20.0
  [ "$status" -ne 0 ] || fail "--inactive with a version should fail"
  assert_contains "$output" "cannot be combined" "inactive rejects a version argument"
  GOS_TEST_VERSIONS_DIR="$versions_dir" run_gos "$case_dir" bash "$script" uninstall --dry-run 1.20.0
  [ "$status" -eq 0 ] || fail "single-version uninstall --dry-run failed: ${output}"
  assert_contains "$output" "Would uninstall go1.20.0" "single uninstall dry-run previews"
  [ -d "${versions_dir}/go1.20.0" ] || fail "single uninstall dry-run must not delete the version"
  pass "side-by-side mode installs, switches instantly, lists, and uninstalls versions"

  # Every version-taking command treats SemVer pre-releases identically to Go's
  # native spelling (same output, same exit status, never "invalid version format").
  semver_case="${test_root}/semver-prerelease"
  semver_versions="${semver_case}/versions"
  run_semver_cmd() {
    local subcmd="$1" ver="$2"
    rm -rf "$semver_case"
    mkdir -p "$semver_case"
    case "$subcmd" in
      install)
        GOS_TEST_VERSIONS_DIR="$semver_versions" run_gos "$semver_case" bash "$script" install "$ver"
        ;;
      use)
        GOS_TEST_VERSIONS_DIR="$semver_versions" run_gos "$semver_case" bash "$script" use "$ver"
        ;;
      pin)
        mkdir -p "${semver_case}/work"
        pushd "${semver_case}/work" >/dev/null
        GOS_TEST_VERSIONS_DIR="$semver_versions" run_gos "$semver_case" bash "$script" pin "$ver"
        popd >/dev/null
        ;;
      run)
        GOS_TEST_VERSIONS_DIR="$semver_versions" run_gos "$semver_case" bash "$script" run "$ver" -- go version
        ;;
      each)
        GOS_TEST_VERSIONS_DIR="$semver_versions" run_gos "$semver_case" bash "$script" each "1.20.0,${ver}" -- go version
        ;;
      bisect)
        local bv
        for bv in 1.20.0 1.21rc1 1.21.6 1.22rc1; do
          mkdir -p "${semver_versions}/go${bv}/bin"
          printf '#!/usr/bin/env bash\necho "go version go%s darwin/arm64"\n' "$bv" >"${semver_versions}/go${bv}/bin/go"
          chmod +x "${semver_versions}/go${bv}/bin/go"
        done
        cat >"${semver_case}/probe.sh" <<'SEMVER_PROBE'
#!/usr/bin/env bash
case "$(go version)" in
  *go1.20.0* | *go1.21rc1*) exit 0 ;;
  *) exit 1 ;;
esac
SEMVER_PROBE
        chmod +x "${semver_case}/probe.sh"
        GOS_TEST_VERSIONS_DIR="$semver_versions" run_gos "$semver_case" bash "$script" bisect --good 1.20.0 --bad "$ver" --pre -- "${semver_case}/probe.sh"
        ;;
      platforms)
        GOS_TEST_VERSIONS_DIR="$semver_versions" run_gos "$semver_case" bash "$script" platforms "$ver"
        ;;
      which | verify | uninstall)
        GOS_TEST_VERSIONS_DIR="$semver_versions" run_gos "$semver_case" bash "$script" run 1.22rc1 true
        assert_status 0 "$status" "seed 1.22rc1 before ${subcmd}" "$output"
        GOS_TEST_VERSIONS_DIR="$semver_versions" run_gos "$semver_case" bash "$script" "$subcmd" "$ver"
        ;;
    esac
  }
  for subcmd in install use pin run each bisect platforms which verify uninstall; do
    run_semver_cmd "$subcmd" "1.22rc1"
    native_status="$status"
    native_output="$output"
    assert_status 0 "$native_status" "native 1.22rc1 for ${subcmd}" "$native_output"
    run_semver_cmd "$subcmd" "1.22.0-rc.1"
    semver_status="$status"
    semver_output="$output"
    assert_status "$native_status" "$semver_status" "SemVer 1.22.0-rc.1 status matches native for ${subcmd}" "$semver_output"
    [ "$semver_output" = "$native_output" ] \
      || fail "SemVer 1.22.0-rc.1 output differed from native for ${subcmd}.
Native:
${native_output}
SemVer:
${semver_output}"
    case "$semver_output" in
      *'invalid version format'*) fail "SemVer 1.22.0-rc.1 reported invalid version format for ${subcmd}" ;;
    esac
  done

  # With multiple pre-releases installed, 1.22.0-rc.1 selects go1.22rc1 rather
  # than drifting into bare-minor selection.
  rm -rf "$semver_case"
  for bv in 1.22rc1 1.22rc2; do
    mkdir -p "${semver_versions}/go${bv}/bin"
    printf '#!/usr/bin/env bash\necho "go version go%s darwin/arm64"\n' "$bv" >"${semver_versions}/go${bv}/bin/go"
    chmod +x "${semver_versions}/go${bv}/bin/go"
  done
  GOS_TEST_VERSIONS_DIR="$semver_versions" run_gos "$semver_case" bash "$script" run 1.22.0-rc.1 -- go version
  assert_status 0 "$status" "run 1.22.0-rc.1 with both rc1 and rc2 installed" "$output"
  assert_contains "$output" "go version go1.22rc1 darwin/arm64" "run 1.22.0-rc.1 picks go1.22rc1"
  pass "all version-taking commands accept SemVer pre-releases identically to native Go spelling"

else
  rm -f "$symlink_probe"
  skip_assertion "side-by-side mode tests skipped (filesystem lacks symlink support)"
fi

# A flat-mode gos (GOS_VERSIONS_DIR unset, e.g. a cron job or sudo shell that
# did not source the rc file) must warn before turning a side-by-side symlink
# into a flat install, and then do so.
orphan_probe="${test_root}/orphan-link-probe"
if ln -s "$script" "$orphan_probe" 2>/dev/null && [ -L "$orphan_probe" ]; then
  rm -f "$orphan_probe"
  case_dir="${test_root}/orphaned-versions-link"
  mkdir -p "${case_dir}/versions/go1.21.6/bin"
  printf '#!/usr/bin/env bash\necho "go version go1.21.6 darwin/arm64"\n' >"${case_dir}/versions/go1.21.6/bin/go"
  chmod +x "${case_dir}/versions/go1.21.6/bin/go"
  ln -s "${case_dir}/versions/go1.21.6" "${case_dir}/go"
  run_gos "$case_dir" bash "$script" install 1.20.0
  [ "$status" -eq 0 ] || fail "flat install over a side-by-side symlink failed: ${output}"
  assert_contains "$output" "Warning: ${case_dir}/go is a side-by-side symlink (-> ${case_dir}/versions/go1.21.6) but GOS_VERSIONS_DIR is not set in this shell." "orphaned versions link warning"
  assert_contains "$output" "export GOS_VERSIONS_DIR to keep managing versions side by side" "orphaned versions link hint"
  [ -d "${case_dir}/go" ] && [ ! -L "${case_dir}/go" ] || fail "the install must have become a flat directory"
  [ -x "${case_dir}/versions/go1.21.6/bin/go" ] || fail "the previous side-by-side version must survive as the rollback target"
  pass "flat-mode installs warn before converting a side-by-side symlink"
else
  rm -f "$orphan_probe"
  skip_assertion "orphaned versions link test skipped (filesystem lacks symlink support)"
fi

# Coverage the audit found missing: migrating a flat install into side-by-side
# mode (a real directory is backed up before the first symlink), an ambiguous
# bare-minor uninstall, and the two argument errors run/each reserve for their
# own parsers.
coverage_probe="${test_root}/coverage-probe"
if ln -s "$script" "$coverage_probe" 2>/dev/null && [ -L "$coverage_probe" ]; then
  rm -f "$coverage_probe"
  case_dir="${test_root}/flat-to-side-by-side"
  versions_dir="${case_dir}/versions"
  create_old_install "${case_dir}/go"
  GOS_TEST_VERSIONS_DIR="$versions_dir" run_gos "$case_dir" bash "$script" install 1.21.6
  [ "$status" -eq 0 ] || fail "migrating a flat install into side-by-side mode failed: ${output}"
  assert_contains "$output" "Backing up existing Go installation..." "flat install is backed up before the first link"
  [ -L "${case_dir}/go" ] || fail "the install slot must become a symlink"
  [ "$(readlink "${case_dir}/go")" = "${versions_dir}/go1.21.6" ] || fail "the symlink must point at the new version"
  [ -d "${case_dir}/go.gos-rollback" ] && [ ! -L "${case_dir}/go.gos-rollback" ] || fail "the flat install must become the rollback directory"
  [ "$(cat "${case_dir}/go.gos-rollback/VERSION_MARKER")" = "old" ] || fail "the rollback must be the previous flat install"
  pass "a flat install migrates into side-by-side mode with the old Go as rollback"

  case_dir="${test_root}/uninstall-ambiguous"
  versions_dir="${case_dir}/versions"
  for fixture_version in 1.20.0 1.20.5 1.21.6; do
    mkdir -p "${versions_dir}/go${fixture_version}/bin"
    printf '#!/usr/bin/env bash\necho "go version go%s darwin/arm64"\n' "$fixture_version" >"${versions_dir}/go${fixture_version}/bin/go"
    chmod +x "${versions_dir}/go${fixture_version}/bin/go"
  done
  ln -s "${versions_dir}/go1.21.6" "${case_dir}/go"
  GOS_TEST_VERSIONS_DIR="$versions_dir" run_gos "$case_dir" bash "$script" uninstall 1.20
  [ "$status" -ne 0 ] || fail "an ambiguous bare-minor uninstall must fail"
  assert_contains "$output" "'1.20' matches multiple installed Go versions; re-run with an exact version:" "ambiguous uninstall error"
  assert_contains "$output" "  go1.20.0" "ambiguous uninstall lists the first candidate"
  assert_contains "$output" "  go1.20.5" "ambiguous uninstall lists the second candidate"
  [ -d "${versions_dir}/go1.20.0" ] && [ -d "${versions_dir}/go1.20.5" ] || fail "an ambiguous uninstall must remove nothing"
  GOS_TEST_VERSIONS_DIR="$versions_dir" run_gos "$case_dir" bash "$script" run --json 1.21.6 go version
  assert_status 2 "$status" "run --json is a usage error" "$output"
  assert_contains "$output" "gos run does not support --json" "run rejects --json"
  GOS_TEST_VERSIONS_DIR="$versions_dir" run_gos "$case_dir" bash "$script" each -- go version
  assert_status 2 "$status" "each without a version list is a usage error" "$output"
  assert_contains "$output" "gos each needs a comma-separated version list before --." "each requires the version list"
  pass "ambiguous uninstalls remove nothing and run/each keep their own argument errors"

  # A bare X.Y selects the newest installed patch, offline.
  minor_case() {
    case_dir="${test_root}/minor-$1"
    versions_dir="${case_dir}/versions"
    shift
    mkdir -p "${case_dir}/project"
    for fixture_version in "$@"; do
      mkdir -p "${versions_dir}/go${fixture_version}/bin"
      printf '#!/usr/bin/env bash\necho "go version go%s darwin/arm64"\n' "$fixture_version" >"${versions_dir}/go${fixture_version}/bin/go"
      chmod +x "${versions_dir}/go${fixture_version}/bin/go"
    done
    ln -s "${versions_dir}/go${fixture_version}" "${case_dir}/go"
  }
  minor_gos() {
    # shellcheck disable=SC2016 # Expanded by the inner Bash.
    GOS_TEST_VERSIONS_DIR="$versions_dir" run_gos "$case_dir" \
      bash -c 'PATH="${GOS_INSTALL_DIR}/bin:$PATH"; cd "$1" && shift && exec bash "$@"' _ "${case_dir}/project" "$script" "$@"
  }

  minor_case two-patches 1.26.9 1.26.10 1.27.0
  printf 'module example.com/minor\n\ngo 1.26\n' >"${case_dir}/project/go.mod"
  for minor_check in \
    "__project-version|1.26.10" \
    "run 1.26 go version|go version go1.26.10 " \
    "run -- go version|go version go1.26.10 " \
    "each 1.26 -- go version|go version go1.26.10 " \
    "which 1.26|${versions_dir}/go1.26.10/bin/go" \
    "which --json 1.26|\"version\":\"go1.26.10\"" \
    "status --json|\"resolved\":\"go1.26.10\",\"matches_active\":false" \
    "doctor|project requests go1.26 (from ${case_dir}/project/go.mod), resolves to installed go1.26.10" \
    "use 1.26|go1.26.10"; do
    read -r -a minor_args <<<"${minor_check%%|*}"
    minor_gos "${minor_args[@]}"
    assert_status 0 "$status" "${minor_check%%|*} with two patches" "$output"
    assert_contains "$output" "${minor_check#*|}" "${minor_check%%|*} picks the newest patch"
    [ ! -s "${case_dir}/urls.log" ] || fail "${minor_check%%|*} used the network: $(cat "${case_dir}/urls.log")"
  done
  [ "$(readlink "${case_dir}/go")" = "${versions_dir}/go1.26.10" ] || fail "use 1.26 must activate go1.26.10"
  minor_gos status --json
  assert_contains "$output" '"resolved":"go1.26.10","matches_active":true' "status matches the newest patch"
  minor_gos use 1.26.9
  minor_gos status --json
  assert_contains "$output" '"resolved":"go1.26.10","matches_active":false' "status flags an older active patch"
  for minor_check in "run 1.26 go version" "each 1.26 -- go version"; do
    read -r -a minor_args <<<"$minor_check"
    GOS_TEST_STDERR_FILE="${case_dir}/stderr" minor_gos "${minor_args[@]}"
    assert_contains "$(cat "${case_dir}/stderr")" "Using installed go1.26.10 for Go 1.26." "${minor_check} names its choice"
    assert_not_contains "$output" "Using installed" "${minor_check} keeps stdout clean"
  done
  minor_gos uninstall 1.26
  assert_nonzero_status "$status" "uninstall of a minor with two patches" "$output"
  assert_contains "$output" "  go1.26.9" "uninstall lists the older patch"
  assert_contains "$output" "  go1.26.10" "uninstall lists the newer patch"
  [ -d "${versions_dir}/go1.26.9" ] && [ -d "${versions_dir}/go1.26.10" ] || fail "uninstall 1.26 must remove nothing"
  pass "a bare minor selects its newest installed patch everywhere but uninstall"

  # Offline lookups prefer a stable patch over any pre-release.
  minor_case offline-pre 1.26rc1 1.26rc2 1.27.0
  minor_gos __project-version
  [ -z "$output" ] || fail "a project without a pin must print nothing, got: ${output}"
  printf '1.26\n' >"${case_dir}/project/.go-version"
  minor_gos __project-version
  [ "$output" = "1.26rc2" ] || fail "only pre-releases installed should give the newest one, got: ${output}"
  minor_case offline-stable 1.26.0 1.26rc2 1.9.1 1.9.2rc2 1.27.0
  for minor_check in "1.26 1.26.0" "1.9 1.9.1" "1.25 1.25"; do
    printf '%s\n' "${minor_check% *}" >"${case_dir}/project/.go-version"
    minor_gos __project-version
    [ "$output" = "${minor_check#* }" ] || fail "${minor_check% *} should give ${minor_check#* }, got: ${output}"
  done
  # An unvalidated pin must never act as a pattern.
  for bad_pin in '1.2[0-9]' '1.26('; do
    printf '%s\n' "$bad_pin" >"${case_dir}/project/.go-version"
    GOS_TEST_STDERR_FILE="${case_dir}/stderr" minor_gos status --json
    assert_contains "$output" '"project":null' "status with the pin ${bad_pin}"
    assert_not_contains "$(cat "${case_dir}/stderr")" "grep" "status with the pin ${bad_pin} reports no grep error"
  done
  pass "offline lookups prefer stable patches and ignore malformed pins"

  # The fake feed offers stable 1.21.6 but only a pre-release of 1.22.
  minor_case run-feed-stable 1.21rc1
  minor_gos run 1.21 go version
  assert_status 0 "$status" "run with a leftover rc" "$output"
  assert_contains "$output" "go version go1.21.6 " "run prefers the published stable over an installed rc"
  minor_case use-feed-stable 1.21rc1
  minor_gos use 1.21
  assert_status 0 "$status" "use with a leftover rc" "$output"
  [ "$(readlink "${case_dir}/go")" = "${versions_dir}/go1.21.6" ] || fail "use 1.21 must not stay on the rc"
  for minor_feed in ok fail-all; do
    minor_case "rc-feed-${minor_feed}" 1.22rc1
    GOS_TEST_DOWNLOAD_MODE="$minor_feed" minor_gos run 1.22 go version
    assert_status 0 "$status" "run 1.22 with feed ${minor_feed}" "$output"
    assert_contains "$output" "go version go1.22rc1 " "run falls back to the installed rc with feed ${minor_feed}"
    [ -s "${case_dir}/urls.log" ] || fail "run 1.22 must ask the feed for a stable release first"
  done
  pass "run and use prefer a published stable release over an installed pre-release"

  minor_case each-go-mod 1.22rc1 1.27.0
  printf 'module example.com/minor\n\ngo 1.27\n' >"${case_dir}/project/go.mod"
  minor_gos each 1.22 -- true
  assert_contains "$output" "skipped: go.mod requires go1.27" "each skips a minor below go.mod"
  [ ! -s "${case_dir}/urls.log" ] || fail "a minor go.mod skips must not read the feed"

  minor_case each-arch 1.22rc1 1.27.0
  for fixture_version in 1.22rc1:arm64 1.27.0:amd64; do
    printf '#!/usr/bin/env bash\necho "go version go%s darwin/%s"\n' "${fixture_version%:*}" "${fixture_version#*:}" >"${versions_dir}/go${fixture_version%:*}/bin/go"
  done
  GOS_TEST_ARCH=amd64 GOS_TEST_DOWNLOAD_MODE=fail-all minor_gos each 1.27.0,1.22 -- touch "${case_dir}/ran"
  assert_status 2 "$status" "each with an rc of another arch" "$output"
  [ ! -e "${case_dir}/ran" ] || fail "each ran a command before checking every install"
  pass "each resolves minors before its go.mod and architecture checks"

  # Go 1.20 and older published a bare X.Y release.
  minor_case bare-release 1.20.5 1.20
  printf '1.20\n' >"${case_dir}/project/.go-version"
  for minor_check in \
    "__project-version|1.20" \
    "which 1.20|${versions_dir}/go1.20/bin/go" \
    "run 1.20 go version|go version go1.20 " \
    "run -- go version|go version go1.20 " \
    "each 1.20 -- go version|go version go1.20 " \
    "status|, matches active)" \
    "status --json|\"resolved\":null,\"matches_active\":true"; do
    read -r -a minor_args <<<"${minor_check%%|*}"
    minor_gos "${minor_args[@]}"
    assert_status 0 "$status" "${minor_check%%|*} with an exact bare release" "$output"
    assert_contains "$output" "${minor_check#*|}" "${minor_check%%|*} selects the exact bare release"
    assert_not_contains "$output" "1.20.5" "${minor_check%%|*} ignores the newer patch"
    [ ! -s "${case_dir}/urls.log" ] || fail "${minor_check%%|*} must stay offline"
  done
  minor_case bare-release-use 1.20 1.20.5
  minor_gos use 1.20
  assert_status 0 "$status" "use with an exact bare release" "$output"
  [ ! -s "${case_dir}/urls.log" ] || fail "use 1.20 must not look for a newer patch"
  [ "$(readlink "${case_dir}/go")" = "${versions_dir}/go1.20" ] || fail "use 1.20 must activate the exact bare release"
  pass "every selecting command keeps an exact bare release over a newer patch"

  # GOS_HOME derives install, versions, and cache directories in one knob.
  case_dir="${test_root}/gos-home"
  home_root="${case_dir}/gos-home"
  status=0
  output=$(env -u GOS_INSTALL_DIR -u GOS_VERSIONS_DIR -u GOS_CACHE_DIR \
    GOS_HOME="$home_root" PATH="${fake_bin}:${original_path}" \
    bash "$script" status --json 2>&1) || status=$?
  assert_status 0 "$status" "GOS_HOME status --json" "$output"
  assert_json "$output" "GOS_HOME status --json"
  assert_contains "$output" "\"install_dir\":\"${home_root}/go\"" "GOS_HOME derives GOS_INSTALL_DIR"
  assert_contains "$output" "\"dir\":\"${home_root}/cache\"" "GOS_HOME derives GOS_CACHE_DIR"
  assert_contains "$output" "\"layout\":\"side-by-side\"" "GOS_HOME enables side-by-side layout on Unix"
  status=0
  output=$(env -u GOS_INSTALL_DIR -u GOS_CACHE_DIR \
    GOS_HOME="$home_root" GOS_VERSIONS_DIR="" PATH="${fake_bin}:${original_path}" \
    bash "$script" status --json 2>&1) || status=$?
  assert_status 0 "$status" "GOS_HOME respects explicit empty GOS_VERSIONS_DIR" "$output"
  assert_contains "$output" "\"layout\":\"flat\"" "explicit empty GOS_VERSIONS_DIR keeps flat layout"
  pass "GOS_HOME provides single-knob side-by-side configuration while honoring explicit overrides"

  # gos bisect binary-searches ordered Go versions (supporting exit 125 skips).
  case_dir="${test_root}/bisect-range"
  bisect_versions="${case_dir}/versions"
  for v in 1.20.0 1.21rc1 1.21.6 1.22rc1; do
    mkdir -p "${bisect_versions}/go${v}/bin"
    printf '#!/usr/bin/env bash\necho "go version go%s darwin/arm64"\n' "$v" >"${bisect_versions}/go${v}/bin/go"
    chmod +x "${bisect_versions}/go${v}/bin/go"
  done
  cat >"${case_dir}/probe.sh" <<'PROBE'
#!/usr/bin/env bash
v=$(go version)
case "$v" in
  *go1.20.0* | *go1.21rc1*) exit 0 ;;
  *) exit 1 ;;
esac
PROBE
  chmod +x "${case_dir}/probe.sh"
  GOS_TEST_VERSIONS_DIR="$bisect_versions" run_gos "$case_dir" bash "$script" bisect --good 1.20.0 --bad 1.22rc1 --pre -- "${case_dir}/probe.sh"
  assert_status 0 "$status" "gos bisect finds first bad version" "$output"
  assert_contains "$output" "First bad Go version: go1.21.6 (last good: go1.21rc1)" "bisect pinpoints regression"
  GOS_TEST_VERSIONS_DIR="$bisect_versions" run_gos "$case_dir" bash "$script" bisect --good 1.21.6 --bad 1.20.0 -- "${case_dir}/probe.sh"
  assert_status 2 "$status" "bisect rejects inverted good/bad range" "$output"
  assert_contains "$output" "must be older than --bad" "bisect inverted range error"
  # When every candidate between --good and --bad exits 125, bisect must fail
  # rather than claiming a definitive first-bad version.
  cat >"${case_dir}/probe-all-skip.sh" <<'PROBE_SKIP'
#!/usr/bin/env bash
v=$(go version)
case "$v" in
  *go1.20.0*) exit 0 ;;
  *go1.22rc1*) exit 1 ;;
  *) exit 125 ;;
esac
PROBE_SKIP
  chmod +x "${case_dir}/probe-all-skip.sh"
  GOS_TEST_VERSIONS_DIR="$bisect_versions" run_gos "$case_dir" bash "$script" bisect --good 1.20.0 --bad 1.22rc1 --pre -- "${case_dir}/probe-all-skip.sh"
  assert_status 1 "$status" "bisect fails when all remaining candidates are skipped" "$output"
  assert_contains "$output" "[bisect] go1.21rc1 -> skip (exit 125)" "bisect skips exit 125"
  assert_contains "$output" "Could not isolate a single first bad version; remaining candidates were skipped:" "bisect all-skipped summary"
  assert_contains "$output" "go1.21.6" "bisect all-skipped lists remaining candidate"
  pass "gos bisect pinpoints the first failing Go release and supports exit 125 skips"

  # An explicit GOS_ARCH never lets run, each or bisect replace a version dir of
  # another arch; they refuse before any user command and name the fix.
  case_dir="${test_root}/arch-refusal"
  arch_versions="${case_dir}/versions"
  arch_go="${arch_versions}/go1.21.6/bin/go"
  arch_calls="${case_dir}/calls.log"
  write_arch_go() {
    mkdir -p "${arch_versions}/go$1/bin"
    case "$2" in
      broken) printf '#!/usr/bin/env bash\nexit 126\n' ;;
      *) printf '#!/usr/bin/env bash\necho "go version go%s darwin/%s"\n' "$1" "$2" ;;
    esac >"${arch_versions}/go$1/bin/go"
    chmod +x "${arch_versions}/go$1/bin/go"
  }
  run_arch_gos() {
    GOS_TEST_ARCH=arm64 GOS_TEST_VERSIONS_DIR="$arch_versions" run_gos "$case_dir" bash "$script" "$@"
  }
  mkdir -p "$case_dir"
  cat >"${case_dir}/probe.sh" <<'ARCH_PROBE'
#!/usr/bin/env bash
go version >>"${0%/*}/calls.log"
case "$(go version)" in *"go1.20.0 "*) exit 0 ;; esac
[ "${1:-}" != "bisect" ]
ARCH_PROBE
  chmod +x "${case_dir}/probe.sh"
  write_arch_go 1.20.0 arm64
  write_arch_go 1.22rc1 arm64
  for installed_arch in amd64 broken; do
    write_arch_go 1.21.6 "$installed_arch"
    cp "$arch_go" "${case_dir}/go.before"
    for arch_cmd in "run 1.21.6 ${case_dir}/probe.sh" \
      "each 1.20.0,1.21.6 -- ${case_dir}/probe.sh" \
      "each 1.20.0,1.21 -- ${case_dir}/probe.sh" \
      "bisect --good 1.20.0 --bad 1.22rc1 --pre -- ${case_dir}/probe.sh bisect"; do
      : >"$arch_calls"
      read -r -a arch_args <<<"$arch_cmd"
      run_arch_gos "${arch_args[@]}"
      assert_status 2 "$status" "${arch_cmd} over ${installed_arch}" "$output"
      case "$installed_arch" in
        amd64) assert_contains "$output" "go1.21.6 under ${arch_versions} is amd64, but GOS_ARCH=arm64" "${arch_cmd} names the installed arch" ;;
        *) assert_contains "$output" "go1.21.6 under ${arch_versions} does not report its architecture, but GOS_ARCH=arm64" "${arch_cmd} claims no arch" ;;
      esac
      assert_contains "$output" "run 'GOS_ARCH=arm64 gos install 1.21.6' to replace it." "${arch_cmd} names the fix"
      [ ! -s "$arch_calls" ] || fail "${arch_cmd} ran a user command before refusing"
      cmp -s "$arch_go" "${case_dir}/go.before" || fail "${arch_cmd} replaced the ${installed_arch} version dir"
      assert_not_contains "$(cat "${case_dir}/urls.log")" ".tar.gz" "${arch_cmd} downloads no archive"
    done

    # The suggested install, plus use and latest, still replace it.
    for arch_cmd in "install 1.21.6" "use 1.21.6" "latest"; do
      rm -rf "${case_dir}/go"
      write_arch_go 1.21.6 "$installed_arch"
      read -r -a arch_args <<<"$arch_cmd"
      run_arch_gos "${arch_args[@]}"
      assert_status 0 "$status" "${arch_cmd} over ${installed_arch}" "$output"
      assert_contains "$("$arch_go" version)" "go1.21.6 darwin/arm64" "${arch_cmd} replaced the ${installed_arch} version dir"
      run_arch_gos run 1.21.6 "${case_dir}/probe.sh"
      assert_status 0 "$status" "run after ${arch_cmd}" "$output"
    done

    # The suggestion also works when a matching flat install is the active go.
    rm -rf "${case_dir}/go"
    write_arch_go 1.21.6 arm64
    cp -R "${arch_versions}/go1.21.6" "${case_dir}/go"
    write_arch_go 1.21.6 "$installed_arch"
    GOS_TEST_ARCH=arm64 GOS_TEST_VERSIONS_DIR="$arch_versions" \
      run_gos "$case_dir" env PATH="${case_dir}/go/bin:${fake_bin}:${original_path}" bash "$script" install 1.21.6
    assert_status 0 "$status" "install with a matching flat go over ${installed_arch}" "$output"
    assert_contains "$output" "Go 1.21.6 is installed at ${arch_versions}/go1.21.6, but not for arm64; reinstalling." "install names the wrong-arch version dir"
    assert_contains "$("$arch_go" version)" "go1.21.6 darwin/arm64" "install replaced the ${installed_arch} copy behind a flat install"
  done
  pass "run, each and bisect refuse a version dir of another arch that install, use and latest replace"

  # A matching arch runs as is, and a missing version is still installed.
  for arch_state in matching missing; do
    for arch_cmd in "run 1.21.6 ${case_dir}/probe.sh" \
      "each 1.20.0,1.21.6 -- ${case_dir}/probe.sh" \
      "bisect --good 1.20.0 --bad 1.21.6 -- ${case_dir}/probe.sh bisect"; do
      rm -rf "${case_dir}/go" "${arch_versions}/go1.21.6"
      [ "$arch_state" = "missing" ] || write_arch_go 1.21.6 arm64
      : >"$arch_calls"
      read -r -a arch_args <<<"$arch_cmd"
      run_arch_gos "${arch_args[@]}"
      assert_status 0 "$status" "${arch_cmd} with a ${arch_state} version" "$output"
      assert_contains "$(cat "$arch_calls")" "go1.21.6 darwin/arm64" "${arch_cmd} ran go1.21.6 when ${arch_state}"
    done
  done

  # Without GOS_ARCH an install of another arch stays usable.
  write_arch_go 1.21.6 amd64
  : >"$arch_calls"
  GOS_TEST_VERSIONS_DIR="$arch_versions" run_gos "$case_dir" bash "$script" each 1.21.6 -- "${case_dir}/probe.sh"
  assert_status 0 "$status" "each over amd64 without GOS_ARCH" "$output"
  assert_contains "$(cat "$arch_calls")" "go1.21.6 darwin/amd64" "each without GOS_ARCH runs the installed amd64 go"
  pass "run, each and bisect keep working with a matching, missing or unconstrained arch"

  # A version below the project's minimum never runs, so its arch cannot refuse.
  printf 'module example.com/arch\n\ngo 1.22\n' >"${case_dir}/go.mod"
  : >"$arch_calls"
  pushd "$case_dir" >/dev/null
  run_arch_gos bisect --good 1.20.0 --bad 1.22rc1 --pre -- "${case_dir}/probe.sh" bisect
  popd >/dev/null
  assert_status 1 "$status" "bisect over a skipped amd64 version" "$output"
  assert_contains "$output" "[bisect] go1.21.6 -> skip (go.mod requires go1.22)" "bisect skips the amd64 version"
  assert_not_contains "$output" "is amd64" "bisect must not refuse a version it never runs"
  assert_contains "$(cat "$arch_calls")" "go1.22rc1 darwin/arm64" "bisect runs the endpoints"
  pass "bisect ignores the arch of versions below the project minimum"
else
  rm -f "$coverage_probe"
  skip_assertion "side-by-side coverage cases skipped (filesystem lacks symlink support)"
fi

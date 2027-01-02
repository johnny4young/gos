#!/usr/bin/env bash
set -euo pipefail
# gos-suite: skip-os=windows
# doctor, status, and list output, including colour and TTY-only styling.

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/lib.bash
. "${repo_root}/tests/lib.bash"
script="${repo_root}/gos.sh"
# shellcheck source=tests/lib-features.bash
. "${repo_root}/tests/lib-features.bash"

unset HTTPS_PROXY https_proxy HTTP_PROXY http_proxy ALL_PROXY all_proxy NO_PROXY no_proxy
case_dir="${test_root}/doctor"
run_gos "$case_dir" bash "$script" doctor --json
[ "$status" -eq 0 ] || fail "doctor --json failed: ${output}"
assert_json "$output" "doctor --json"
assert_contains "$output" '"status":"ok"' "doctor json"
assert_contains "$output" '"name":"checksum-hash","status":"ok"' "doctor json checks"
assert_contains "$output" '"name":"residue","status":"ok"' "doctor json residue check"
assert_contains "$output" '"name":"lock","status":"ok"' "doctor json lock check"
assert_contains "$output" '"name":"gotoolchain","status":"ok"' "doctor gotoolchain ok without override"
assert_not_contains "$output" '"name":"proxy"' "doctor omits the proxy check without proxy variables"
mkdir -p "${case_dir}/no-mktemp"
printf '#!/bin/sh\nexit 1\n' >"${case_dir}/no-mktemp/mktemp"
chmod +x "${case_dir}/no-mktemp/mktemp"
run_gos "$case_dir" env PATH="${case_dir}/no-mktemp:${fake_bin}:${original_path}" bash "$script" doctor --json
assert_contains "$output" '"name":"checksum-hash","status":"ok"' "doctor checks the SHA256 tool without a temporary file"
GOS_TEST_SHA256_FAIL=1 run_gos "$case_dir" bash "$script" doctor --json
assert_contains "$output" '"name":"checksum-hash","status":"problem"' "doctor reports a SHA256 tool that fails"
HTTPS_PROXY="http://proxy.corp.test:3128" run_gos "$case_dir" bash "$script" doctor --json
[ "$status" -eq 0 ] || fail "doctor with HTTPS_PROXY set must not fail: ${output}"
assert_contains "$output" '"name":"proxy","status":"ok"' "doctor proxy check"
assert_contains "$output" 'HTTPS proxy configured via HTTPS_PROXY' "doctor proxy variable"
assert_not_contains "$output" 'proxy.corp.test' "doctor hides proxy value"
https_proxy="http://lower.corp.test:3128" run_gos "$case_dir" bash "$script" doctor
assert_contains "$output" 'HTTPS proxy configured via https_proxy' "doctor lowercase proxy variable"
GOTOOLCHAIN="auto" run_gos "$case_dir" bash "$script" doctor
[ "$status" -eq 0 ] || fail "doctor with GOTOOLCHAIN set must not fail: ${output}"
assert_contains "$output" "warn - gotoolchain: GOTOOLCHAIN=auto may run a per-module toolchain" "doctor warns on GOTOOLCHAIN override"
GOTOOLCHAIN="local" run_gos "$case_dir" bash "$script" doctor
[ "$status" -eq 0 ] || fail "doctor with GOTOOLCHAIN=local failed: ${output}"
assert_contains "$output" "ok - gotoolchain: GOTOOLCHAIN does not override" "doctor treats GOTOOLCHAIN=local as ok"
run_gos "$case_dir" bash "$script" doctor
[ "$status" -eq 0 ] || fail "doctor human failed: ${output}"
case "$output" in
  *$'\033['*) fail "doctor non-tty output must not contain ANSI: ${output}" ;;
esac
pass "doctor emits machine-readable diagnostics"

case_dir="${test_root}/doctor-residue-lock"
mkdir -p "${case_dir}/go.gos-backup.4242"
mkdir -p "${case_dir}/go.gos-lock"
printf '99999999\n' >"${case_dir}/go.gos-lock/pid"
run_gos "$case_dir" bash "$script" doctor
[ "$status" -eq 0 ] || fail "doctor must not fail on warnings: ${output}"
assert_contains "$output" "warn - residue: 1 orphaned backup(s)" "doctor residue warning"
assert_contains "$output" "fix - Remove them with: gos prune --rollback" "doctor residue fix hint"
assert_contains "$output" "warn - lock: a stale lock at ${case_dir}/go.gos-lock" "doctor stale lock warning"
run_gos "$case_dir" bash "$script" doctor --json
[ "$status" -eq 0 ] || fail "doctor --json with residue failed: ${output}"
assert_json "$output" "doctor --json with residue"
assert_contains "$output" '"name":"residue","status":"warn"' "doctor json residue warn"
assert_contains "$output" '"name":"lock","status":"warn"' "doctor json lock warn"
[ -d "${case_dir}/go.gos-lock" ] || fail "doctor must not remove the lock"
[ -d "${case_dir}/go.gos-backup.4242" ] || fail "doctor must not remove residue"
rm -rf "${case_dir}/go.gos-backup.4242" "${case_dir}/go.gos-lock"
pass "doctor reports crash residue and a stale lock without touching them"

# Only the lock that covers a staging directory tells an install in progress
# from residue; a lock gos cannot attribute covers it too.
for holder in self no-pid other-host other-pid stale; do
  case_dir="${test_root}/staging-lock-${holder}"
  mkdir -p "${case_dir}/go.gos-staging.$$/go" "${case_dir}/go.gos-lock" \
    "${case_dir}/versions/go1.21.6.gos-staging.$$/go" "${case_dir}/versions/.gos-lock"
  for lock_dir in "${case_dir}/go.gos-lock" "${case_dir}/versions/.gos-lock"; do
    case "$holder" in
      self) printf '%s\n' "$$" >"${lock_dir}/pid" ;;
      other-host) printf '%s\n' "$$" >"${lock_dir}/pid" && echo elsewhere.example >"${lock_dir}/host" ;;
      other-pid) printf '%s\n' "$PPID" >"${lock_dir}/pid" ;;
      stale) echo 99999999 >"${lock_dir}/pid" ;;
    esac
  done
  GOS_TEST_VERSIONS_DIR="${case_dir}/versions" run_gos "$case_dir" bash "$script" status
  status_text="$output"
  GOS_TEST_VERSIONS_DIR="${case_dir}/versions" run_gos "$case_dir" bash "$script" status --json
  status_json="$output"
  GOS_TEST_VERSIONS_DIR="${case_dir}/versions" run_gos "$case_dir" bash "$script" doctor
  doctor_text="$output"
  GOS_TEST_VERSIONS_DIR="${case_dir}/versions" run_gos "$case_dir" bash "$script" prune --rollback --dry-run
  dry_run_text="$output"
  GOS_TEST_VERSIONS_DIR="${case_dir}/versions" run_gos "$case_dir" bash "$script" prune --rollback
  assert_status 5 "$status" "prune --rollback under a ${holder} lock" "$output"
  [ -d "${case_dir}/go.gos-staging.$$/go" ] && [ -d "${case_dir}/versions/go1.21.6.gos-staging.$$/go" ] \
    || fail "prune --rollback removed staging under a ${holder} lock"
  case "$holder" in
    self | no-pid | other-host)
      assert_contains "$status_text" "Staging:      2 dir(s) kept by a gos lock (in use, or left by a killed install)" "${holder} lock: status"
      assert_not_contains "$status_text" "Residue:" "${holder} lock: status"
      assert_contains "$status_json" '"orphaned_staging":0' "${holder} lock: status --json"
      assert_contains "$doctor_text" "ok - residue: no orphaned backups; 2 staging dir(s) kept by a gos lock" "${holder} lock: doctor"
      assert_contains "$dry_run_text" "Keeping staging directory at ${case_dir}/go.gos-staging.$$: a gos lock covers it." "${holder} lock: dry run"
      assert_not_contains "$dry_run_text" "Would remove orphaned staging" "${holder} lock: dry run"
      ;;
    *)
      assert_not_contains "$status_text" "Staging:" "${holder} lock: status"
      assert_contains "$status_json" '"orphaned_staging":2' "${holder} lock: status --json"
      assert_contains "$doctor_text" "warn - residue: 2 orphaned staging dir(s) from interrupted installs are using disk space" "${holder} lock: doctor"
      assert_contains "$doctor_text" "fix - Remove them with: gos prune --rollback, which also removes the rollback copy." "${holder} lock: doctor fix"
      assert_contains "$dry_run_text" "Would remove orphaned staging directory at ${case_dir}/go.gos-staging.$$." "${holder} lock: dry run"
      ;;
  esac
done
pass "a staging directory its lock may still own is reported as in use, never as residue"

# One gos's install slot can be a version directory of another gos, so each
# must see the lock of the other kind while the creator is alive.
for creator in install-slot versions-tree; do
  case_dir="${test_root}/staging-shared-path-${creator}"
  versions_dir="${case_dir}/versions"
  container="${versions_dir}/go1.26.0.gos-staging.$$"
  if [ "$creator" = install-slot ]; then
    lock_dir="${versions_dir}/go1.26.0.gos-lock"
    scanner_install="${case_dir}/go" scanner_versions="$versions_dir"
  else
    lock_dir="${versions_dir}/.gos-lock"
    scanner_install="${versions_dir}/go1.26.0" scanner_versions=""
  fi
  mkdir -p "${container}/go" "$lock_dir"
  printf '%s\n' "$$" >"${lock_dir}/pid"
  for scan_args in "status --json" "prune --rollback" "self-uninstall --all"; do
    # A copy, because self-uninstall removes the script it runs from.
    mkdir -p "${case_dir}/bin" && cp "$script" "${case_dir}/bin/gos"
    # shellcheck disable=SC2086 # Split the command on purpose.
    XDG_DATA_HOME="${case_dir}/xdg" XDG_CONFIG_HOME="${case_dir}/xdg" \
      GOS_TEST_INSTALL_DIR="$scanner_install" GOS_TEST_VERSIONS_DIR="$scanner_versions" \
      run_gos "$case_dir" bash "${case_dir}/bin/gos" $scan_args
    assert_status 0 "$status" "${scan_args} beside a live ${creator} install" "$output"
    [ -d "${container}/go" ] || fail "${scan_args} removed the staging of a live ${creator} install"
    case "$scan_args" in
      status*) assert_contains "$output" '"orphaned_staging":0' "${scan_args} beside a live ${creator} install" ;;
      *) assert_contains "$output" "Keeping staging directory at ${container}: a gos lock covers it." "${scan_args} beside a live ${creator} install" ;;
    esac
  done
  rm -rf "$lock_dir"
  GOS_TEST_INSTALL_DIR="$scanner_install" GOS_TEST_VERSIONS_DIR="$scanner_versions" \
    run_gos "$case_dir" bash "$script" prune --rollback
  assert_status 0 "$status" "prune --rollback once the ${creator} lock is gone" "$output"
  [ ! -e "$container" ] || fail "prune --rollback retained staging once the ${creator} lock was gone"
done
pass "gos never takes another gos's live staging for residue when their paths overlap"

# An install that finishes during the probe takes its container and then its
# lock away, so the container listed a moment earlier is not residue.
case_dir="${test_root}/staging-probe-race"
mkdir -p "${case_dir}/go.gos-staging.4242"
run_gos "$case_dir" bash -c '
  . "$1"
  _gos_lock_state() {
    rmdir "${GOS_INSTALL_DIR}.gos-staging.4242" 2>/dev/null
    printf "none||\n"
  }
  _gos_staging_dirs | tr "\0" "\n"
' bash "$sourceable_script"
assert_status 0 "$status" "staging probe race" "$output"
[ ! -e "${case_dir}/go.gos-staging.4242" ] || fail "staging probe race: the lock was never probed"
[ -z "$output" ] || fail "a finished install was listed as staging residue: ${output}"
pass "an install finishing during the scan is not residue"

# Another account may have written the lock, and GOWORK or GOTOOLCHAIN may come
# from a project's environment file.
case_dir="${test_root}/hostile-text"
mkdir -p "${case_dir}/go.gos-lock"
printf '1\n' >"${case_dir}/go.gos-lock/pid"
# gos removes `|` from the host, so a run of them is the slow case there.
for payload in "$long_payload" "$(printf '%6000s' '' | tr ' ' '|')"; do
  printf '%s\n' "$payload" >"${case_dir}/go.gos-lock/host"
  for args in status doctor 'install 1.21.6'; do
    SECONDS=0
    # shellcheck disable=SC2086 # each entry is a list of arguments
    run_gos "$case_dir" bash "$script" $args
    assert_fast "$SECONDS" "gos ${args} with a long lock host"
    assert_terminal_safe "$output" "gos ${args} with a long lock host"
  done
done
printf 'h\033[31m\302\2332J|x\nFORGED\n' >"${case_dir}/go.gos-lock/host"
for args in status doctor 'install 1.21.6'; do
  # shellcheck disable=SC2086 # each entry is a list of arguments
  run_gos "$case_dir" bash "$script" $args
  assert_terminal_safe "$output" "gos ${args} with a hostile lock host"
  assert_contains "$output" 'h?[31m?2Jx' "gos ${args} shows the lock host masked"
done
assert_status 5 "$status" 'install with a foreign lock' "$output"
assert_contains "$output" 'Verify no gos operation is running on h?[31m?2Jx before' 'lock advice masks the host'
run_gos "$case_dir" bash "$script" doctor --json
assert_json "$output" 'doctor --json with a hostile lock host'
assert_contains "$output" 'owned by host h\u001b[31m' 'doctor --json keeps the exact lock host'
rm -rf "${case_dir}/go.gos-lock"
hostile=$'x\033[31m\302\2332J\nFORGED|x'

# These paths can come from a project's environment file too. A newline is
# rejected before they are used, so it is not part of this payload.
hostile_path="${case_dir}/p"$'\033[31m\302\2332J'
shown_path="${case_dir}/p?[31m?2J"
mkdir -p "${hostile_path}/go.gos-lock" "${hostile_path}/target"
ln -s "${hostile_path}/target" "${hostile_path}/go"
for lock in stale held unknown; do
  case "$lock" in
    stale) printf '99999999\n' >"${hostile_path}/go.gos-lock/pid" ;;
    held) rm "${hostile_path}/go.gos-lock/pid" ;;
    unknown) printf 'elsewhere\n' >"${hostile_path}/go.gos-lock/host" ;;
  esac
  for args in status 'install 1.21.6'; do
    # shellcheck disable=SC2086 # each entry is a list of arguments
    GOS_LOCK_WAIT=1 GOS_TEST_INSTALL_DIR="${hostile_path}/go" GOS_TEST_CACHE_DIR="${hostile_path}/cache" \
      run_gos "$case_dir" bash "$script" $args
    assert_terminal_safe "$output" "gos ${args} with a ${lock} lock in a hostile path"
    case "$args" in
      status)
        assert_contains "$output" "Install dir:  ${shown_path}/go" 'status masks the install directory'
        assert_contains "$output" "-> ${shown_path}/target" 'status masks the layout target'
        assert_contains "$output" " in ${shown_path}/cache" 'status masks the cache directory'
        ;;
      *)
        assert_status 5 "$status" "install with a ${lock} lock" "$output"
        assert_contains "$output" "${shown_path}/go.gos-lock" "install shows the ${lock} lock masked"
        ;;
    esac
  done
done
GOWORK="$hostile" GOTOOLCHAIN="$hostile" run_gos "$case_dir" bash "$script" doctor
assert_terminal_safe "$output" 'doctor with hostile GOWORK and GOTOOLCHAIN'
assert_contains "$output" 'GOWORK=x?[31m?2J?FORGED|x' 'doctor masks GOWORK'
assert_contains "$output" 'GOTOOLCHAIN=x?[31m?2J?FORGED|x' 'doctor masks GOTOOLCHAIN'
pass "a lock host, GOWORK, and GOTOOLCHAIN cannot drive the terminal"

case_dir="${test_root}/doctor-unreadable-lock"
mkdir -p "${case_dir}/go.gos-lock" "${case_dir}/versions/.gos-lock" "${case_dir}/bin"
if ! readonly_bit_enforced "${case_dir}/go.gos-lock"; then
  skip_assertion "doctor unreadable lock case skipped: this filesystem does not enforce the read-only bit"
else
  printf '#!/usr/bin/env bash\n: >"%s/sudo-called"\nexit 1\n' "$case_dir" >"${case_dir}/bin/sudo"
  chmod +x "${case_dir}/bin/sudo"
  mkdir -p "${case_dir}/go.gos-staging.123" "${case_dir}/versions/go1.21.6.gos-staging.123"
  chmod 000 "${case_dir}/go.gos-lock" "${case_dir}/versions/.gos-lock"
  GOS_TEST_VERSIONS_DIR="${case_dir}/versions" run_gos "$case_dir" \
    env PATH="${case_dir}/bin:${fake_bin}:${original_path}" bash "$script" doctor
  chmod 755 "${case_dir}/go.gos-lock" "${case_dir}/versions/.gos-lock"
  assert_status 0 "$status" "doctor with unreadable locks" "$output"
  assert_contains "$output" "warn - lock: ${case_dir}/go.gos-lock cannot be read" "doctor unreadable lock"
  assert_contains "$output" "warn - versions-lock: ${case_dir}/versions/.gos-lock cannot be read" "doctor unreadable versions lock"
  assert_not_contains "$output" "rm -rf" "doctor with unreadable locks"
  assert_contains "$output" "ok - residue: no orphaned backups; 2 staging dir(s) kept by a gos lock" "an unreadable lock covers staging"
  [ ! -e "${case_dir}/sudo-called" ] || fail "doctor called sudo for an unreadable lock"
  pass "doctor warns about unreadable locks without sudo or rm -rf advice"
fi

case_dir="${test_root}/doctor-color"
mkdir -p "$case_dir"
runner="${case_dir}/doctor-tty.sh"
cat >"$runner" <<TTY_DOCTOR
#!/usr/bin/env bash
set -euo pipefail
unset NO_COLOR GOS_NO_COLOR
PATH="${fake_bin}:${original_path}" \
TERM="xterm-256color" \
GOS_INSTALL_DIR="${case_dir}/go" \
GOS_CACHE_DIR="${case_dir}/cache" \
  bash "$script" doctor
TTY_DOCTOR
chmod +x "$runner"
if run_tty_ok "$runner" "${case_dir}/doctor-tty.out" "doctor color"; then
  doctor_tty=$(<"${case_dir}/doctor-tty.out")
  assert_contains "$doctor_tty" $'\033[32m✓\033[0m' "doctor tty ok symbol"
  assert_contains "$doctor_tty" $'\033[32mok\033[0m' "doctor tty ok label"
fi
runner="${case_dir}/doctor-no-color.sh"
cat >"$runner" <<TTY_DOCTOR_NO_COLOR
#!/usr/bin/env bash
set -euo pipefail
PATH="${fake_bin}:${original_path}" \
TERM="xterm-256color" \
NO_COLOR="1" \
GOS_INSTALL_DIR="${case_dir}/plain-go" \
GOS_CACHE_DIR="${case_dir}/plain-cache" \
  bash "$script" doctor
TTY_DOCTOR_NO_COLOR
chmod +x "$runner"
if run_tty_ok "$runner" "${case_dir}/doctor-no-color.out" "doctor NO_COLOR"; then
  doctor_plain=$(<"${case_dir}/doctor-no-color.out")
  case "$doctor_plain" in
    *$'\033['*) fail "NO_COLOR doctor output must not contain ANSI: ${doctor_plain}" ;;
  esac
  case "$doctor_plain" in
    *"✓"*) fail "NO_COLOR doctor output must not contain symbols: ${doctor_plain}" ;;
  esac
fi
pass "doctor color is limited to interactive output and honors NO_COLOR"

case_dir="${test_root}/status-color"
mkdir -p "$case_dir"
runner="${case_dir}/status-tty.sh"
cat >"$runner" <<TTY_STATUS
#!/usr/bin/env bash
set -euo pipefail
unset NO_COLOR GOS_NO_COLOR
PATH="${fake_bin}:${original_path}" \
TERM="xterm-256color" \
GOS_INSTALL_DIR="${case_dir}/go" \
GOS_CACHE_DIR="${case_dir}/cache" \
  bash "$script" status
TTY_STATUS
chmod +x "$runner"
if run_tty_ok "$runner" "${case_dir}/status-tty.out" "status color"; then
  status_tty=$(<"${case_dir}/status-tty.out")
  assert_contains "$status_tty" $'\033[32mgo' "status tty active version is green"
fi
pass "status color is limited to interactive output"

# Masking applies to the project's text, never to the color gos adds around it.
printf '1.24\033[31mINJ\n' >"${case_dir}/.go-version"
runner="${case_dir}/invalid-pin-tty.sh"
cat >"$runner" <<TTY_INVALID_PIN
#!/usr/bin/env bash
unset NO_COLOR GOS_NO_COLOR
export PATH="${fake_bin}:${original_path}" TERM="xterm-256color"
export GOS_INSTALL_DIR="${case_dir}/go" GOS_CACHE_DIR="${case_dir}/cache"
cd "${case_dir}" || exit 1
bash "$script" status
bash "$script" doctor
bash "$script" use --print
exit 0
TTY_INVALID_PIN
chmod +x "$runner"
if run_tty_ok "$runner" "${case_dir}/invalid-pin-tty.out" "invalid pin color"; then
  pin_tty=$(<"${case_dir}/invalid-pin-tty.out")
  assert_not_contains "$pin_tty" $'\033[31mINJ' "tty invalid pin payload"
  assert_contains "$pin_tty" $'\033[33minvalid\033[0m (\'1.24?[31mINJ\'' "tty invalid pin status"
  assert_contains "$pin_tty" $'\033[33mwarn\033[0m - project: ' "tty invalid pin doctor"
  assert_contains "$pin_tty" $'\033[31mError: invalid version format \'1.24?[31mINJ\'' "tty invalid pin error"
fi
pass "color survives masking on a terminal"

case_dir="${test_root}/list-installed-color"
mkdir -p "$case_dir/versions/go1.20rc1/bin" "$case_dir/versions/go1.19.9/bin"
for fixture_version in 1.20rc1 1.19.9; do
  printf '#!/usr/bin/env bash\necho "go version go%s darwin/arm64"\n' "$fixture_version" \
    >"${case_dir}/versions/go${fixture_version}/bin/go"
  chmod +x "${case_dir}/versions/go${fixture_version}/bin/go"
done
runner="${case_dir}/list-tty.sh"
cat >"$runner" <<TTY_LIST
#!/usr/bin/env bash
set -euo pipefail
unset NO_COLOR GOS_NO_COLOR
PATH="${fake_bin}:${original_path}" \
TERM="xterm-256color" \
GOS_INSTALL_DIR="${case_dir}/go" \
GOS_VERSIONS_DIR="${case_dir}/versions" \
GOS_CACHE_DIR="${case_dir}/cache" \
  bash "$script" list --installed
TTY_LIST
chmod +x "$runner"
if run_tty_ok "$runner" "${case_dir}/list-tty.out" "list installed color"; then
  list_tty=$(<"${case_dir}/list-tty.out")
  assert_contains "$list_tty" $'\033[32mgo1.20rc1\033[0m (active)' "list installed tty marks active in green"
  assert_not_contains "$list_tty" "go1.19.9 (active)" "list installed tty leaves inactive unmarked"
fi
pass "list --installed marks the active version only interactively"

case_dir="${test_root}/stderr-style"
mkdir -p "$case_dir"
run_gos "$case_dir" bash "$script" install bad-version
[ "$status" -ne 0 ] || fail "bad install version should fail"
case "$output" in
  *$'\033['*) fail "non-tty error output must not contain ANSI: ${output}" ;;
esac
assert_contains "$output" "Error: invalid version format 'bad-version'." "non-tty error text"
runner="${case_dir}/error-tty.sh"
cat >"$runner" <<TTY_ERROR
#!/usr/bin/env bash
set -euo pipefail
unset NO_COLOR GOS_NO_COLOR
PATH="${fake_bin}:${original_path}" \
TERM="xterm-256color" \
GOS_INSTALL_DIR="${case_dir}/go" \
GOS_CACHE_DIR="${case_dir}/cache" \
  bash "$script" install bad-version
TTY_ERROR
chmod +x "$runner"
if run_with_pty "$runner" "${case_dir}/error-tty.out"; then
  fail "bad install version under TTY should fail"
elif [ "$pty_ran" -eq 0 ]; then
  skip_assertion "stderr style error TTY branch skipped: no usable pseudo-terminal harness"
else
  error_tty=$(<"${case_dir}/error-tty.out")
  assert_contains "$error_tty" $'\033[31m✗\033[0m' "tty error symbol"
  assert_contains "$error_tty" $'\033[31mError: invalid version format' "tty error label"
fi

versions_target="${case_dir}/versions/go1.21.6"
mkdir -p "${versions_target}/bin"
cat >"${versions_target}/bin/go" <<'WARN_GO'
#!/usr/bin/env bash
echo "go version go1.21.6 darwin/arm64"
WARN_GO
chmod +x "${versions_target}/bin/go"
ln -s "$versions_target" "${case_dir}/active-go"
runner="${case_dir}/warning-tty.sh"
cat >"$runner" <<TTY_WARNING
#!/usr/bin/env bash
set -euo pipefail
unset NO_COLOR GOS_NO_COLOR
PATH="${fake_bin}:${original_path}" \
TERM="xterm-256color" \
GOS_INSTALL_DIR="${case_dir}/active-go" \
GOS_CACHE_DIR="${case_dir}/cache" \
GOS_TEST_REAL_MV="${real_mv}" \
GOS_TEST_REAL_CP="${real_cp}" \
GOS_TEST_URL_LOG="${case_dir}/warning-urls.log" \
GOS_TEST_CURL_ARGS_LOG="${case_dir}/warning-curl-args.log" \
GOS_TEST_DOWNLOAD_MODE="ok" \
GOS_TEST_UNSUPPORTED_PLATFORM="0" \
GOS_TEST_GO_VERSION="" \
GOS_TEST_GO_BROKEN="0" \
GOS_TEST_SELFUPDATE_SCRIPT="" \
GOS_REQUIRE_CHECKSUM="" \
GOS_FEED_TTL="" \
  bash "$script" install 1.21.6
TTY_WARNING
chmod +x "$runner"
: >"${case_dir}/warning-urls.log"
: >"${case_dir}/warning-curl-args.log"
if run_tty_ok "$runner" "${case_dir}/warning-tty.out" "stderr style warning"; then
  warning_tty=$(<"${case_dir}/warning-tty.out")
  assert_contains "$warning_tty" $'\033[33m!\033[0m' "tty warning symbol"
  assert_contains "$warning_tty" $'\033[33mWarning:' "tty warning label"
fi
runner="${case_dir}/error-no-color.sh"
cat >"$runner" <<TTY_ERROR_NO_COLOR
#!/usr/bin/env bash
set -euo pipefail
PATH="${fake_bin}:${original_path}" \
TERM="xterm-256color" \
NO_COLOR="1" \
GOS_INSTALL_DIR="${case_dir}/plain-go" \
GOS_CACHE_DIR="${case_dir}/plain-cache" \
  bash "$script" install bad-version
TTY_ERROR_NO_COLOR
chmod +x "$runner"
if run_with_pty "$runner" "${case_dir}/error-no-color.out"; then
  fail "bad install version with NO_COLOR should fail"
elif [ "$pty_ran" -eq 0 ]; then
  skip_assertion "NO_COLOR error TTY branch skipped: no usable pseudo-terminal harness"
else
  error_plain=$(<"${case_dir}/error-no-color.out")
  case "$error_plain" in
    *$'\033['*) fail "NO_COLOR error output must not contain ANSI: ${error_plain}" ;;
  esac
  case "$error_plain" in
    *"✗"*) fail "NO_COLOR error output must not contain symbols: ${error_plain}" ;;
  esac
fi
pass "stderr Error and Warning styling is TTY-only and honors NO_COLOR"

case_dir="${test_root}/doctor-fix"
GOS_TEST_INSTALL_DIR="${case_dir}/nested/go" run_gos "$case_dir" bash "$script" doctor --fix --json
[ "$status" -eq 0 ] || fail "doctor --fix --json failed: ${output}"
assert_json "$output" "doctor --fix --json"
assert_contains "$output" '"fixed":["created install parent:' "doctor fix json fixed install parent"
assert_contains "$output" "created cache dir: ${case_dir}/cache" "doctor fix json fixed cache"
assert_contains "$output" "\"path_setup\":\"export PATH='${case_dir}/nested/go/bin':\\\"\$PATH\\\"\"" "doctor fix json path setup"
[ -d "${case_dir}/nested" ] || fail "doctor --fix did not create the install parent"
[ -d "${case_dir}/cache" ] || fail "doctor --fix did not create the cache dir"
GOS_TEST_INSTALL_DIR="${case_dir}/nested/go" run_gos "$case_dir" bash "$script" doctor --fix
[ "$status" -eq 0 ] || fail "idempotent doctor --fix failed: ${output}"
assert_contains "$output" "fix - no safe automatic fixes needed" "doctor fix idempotent"
assert_contains "$output" "fix - shell setup: export PATH='${case_dir}/nested/go/bin':\"\$PATH\"" "doctor fix shell setup"
pass "doctor --fix applies only safe idempotent setup fixes"

case_dir="${test_root}/doctor-path-order"
create_old_install "${case_dir}/go" 1.21.6
run_gos "$case_dir" bash "$script" doctor
assert_contains "$output" "problem - path-order: PATH resolves go from ${fake_bin}/go, not ${case_dir}/go/bin" "doctor path-order shadowed"
create_old_install "${case_dir}/pinned" 1.20.0
GOS_TEST_AUTO_BIN="${case_dir}/pinned/bin" run_gos "$case_dir" \
  env PATH="${case_dir}/pinned/bin:${case_dir}/go/bin:${fake_bin}:${original_path}" bash "$script" doctor
assert_contains "$output" "ok - path-order: PATH resolves go from ${case_dir}/pinned/bin (set by gos env --auto)" "doctor path-order auto-switch"
GOS_TEST_AUTO_BIN="${case_dir}/pinned/bin" run_gos "$case_dir" \
  env PATH="${case_dir}/pinned/bin:${fake_bin}:${case_dir}/go/bin:${original_path}" bash "$script" doctor
assert_contains "$output" "problem - path-order: outside the pinned project, PATH resolves go from ${fake_bin}/go, not ${case_dir}/go/bin" "doctor path-order auto-switch hides another go"
GOS_TEST_DIRENV_BIN="${case_dir}/pinned/bin" run_gos "$case_dir" \
  env PATH="${case_dir}/pinned/bin:${case_dir}/go/bin:${fake_bin}:${original_path}" bash "$script" doctor
assert_contains "$output" "ok - path-order: PATH resolves go from ${case_dir}/pinned/bin (set by direnv)" "doctor path-order direnv"
GOS_TEST_AUTO_BIN="${case_dir}/pinned/bin" GOS_TEST_DIRENV_BIN="${case_dir}/pinned/bin" run_gos "$case_dir" \
  env PATH="${case_dir}/pinned/bin:${case_dir}/pinned/bin:${fake_bin}:${case_dir}/go/bin:${original_path}" bash "$script" doctor
assert_contains "$output" "problem - path-order: outside the pinned project, PATH resolves go from ${fake_bin}/go, not ${case_dir}/go/bin" "doctor path-order direnv and hook hide another go"
GOS_TEST_DIRENV_BIN="${case_dir}/pinned/bin" run_gos "$case_dir" \
  env PATH="${fake_bin}:${case_dir}/go/bin:${original_path}" bash "$script" doctor
assert_contains "$output" "problem - path-order: PATH resolves go from ${fake_bin}/go, not ${case_dir}/go/bin" "doctor path-order ignores a stale direnv entry"
mkdir -p "${case_dir}/bin"
if ln -s "${case_dir}/go/bin/go" "${case_dir}/bin/go" 2>/dev/null && [ -L "${case_dir}/bin/go" ]; then
  run_gos "$case_dir" env PATH="${case_dir}/bin:${fake_bin}:${original_path}" bash "$script" doctor
  assert_contains "$output" "ok - path-order: PATH resolves go from ${case_dir}/bin" "doctor path-order link"
else
  skip_assertion "doctor path-order link skipped: no symlink support"
fi
mv "${fake_bin}/go" "${test_root}/go.aside"
GOS_TEST_PARSERS=none run_gos "$case_dir" bash "$script" doctor
assert_contains "$output" "problem - path-order: ${case_dir}/go/bin exists but go is not on PATH" "doctor path-order without go"
assert_contains "$output" "- gotoolchain: " "doctor continues without go in PATH"
GOS_TEST_PARSERS=none GOS_TEST_AUTO_BIN="${case_dir}/pinned/bin" run_gos "$case_dir" \
  env PATH="${case_dir}/pinned/bin:${fake_bin}:${tools_bin}" bash "$script" doctor
mv "${test_root}/go.aside" "${fake_bin}/go"
assert_contains "$output" "problem - path-order: ${case_dir}/go/bin exists but go is not on PATH outside the pinned project" "doctor path-order auto-switch hides a missing go"
pass "doctor path-order accepts a link to the managed Go, the auto-switch hook, and direnv"

for mode in text json; do
  args=()
  [ "$mode" != json ] || args=(--json)
  HTTPS_PROXY='http://user:dummy-secret@proxy.invalid:3128/token?key=secret' \
    run_gos "$case_dir" bash "$script" doctor ${args[@]+"${args[@]}"}
  assert_not_contains "$output" dummy-secret "${mode} proxy credentials hidden"
  assert_not_contains "$output" proxy.invalid "${mode} proxy URL hidden"
  assert_contains "$output" 'configured via HTTPS_PROXY' "${mode} HTTPS proxy selected"
done
HTTP_PROXY=http://http-only.invalid http_proxy=http://http-only.invalid run_gos "$case_dir" bash "$script" doctor --json
assert_not_contains "$output" '"name":"proxy"' "HTTP-only variables do not affect HTTPS"
HTTPS_PROXY=http://upper.invalid https_proxy=http://lower.invalid run_gos "$case_dir" bash "$script" doctor --json
assert_contains "$output" 'configured via https_proxy' "lowercase HTTPS proxy precedence"
ALL_PROXY=http://all.invalid run_gos "$case_dir" bash "$script" doctor --json
assert_contains "$output" 'configured via ALL_PROXY' "curl ALL_PROXY fallback"
GOS_TEST_DOWNLOADER=wget HTTPS_PROXY=http://upper.invalid ALL_PROXY=http://all.invalid run_gos "$case_dir" bash "$script" doctor --json
assert_not_contains "$output" '"name":"proxy"' "wget ignores curl-only proxy variables"
GOS_TEST_DOWNLOADER=wget https_proxy=http://lower.invalid run_gos "$case_dir" bash "$script" doctor --json
assert_contains "$output" 'configured via https_proxy' "wget lowercase HTTPS proxy"
pass "doctor hides proxy secrets and reports downloader-specific HTTPS configuration"

for mode in text json; do
  args=()
  [ "$mode" != json ] || args=(--json)
  GOS_TEST_MIRROR='https://ci-user:s3cr3t@mirror.corp.invalid/secret-path/dl' \
    run_gos "$case_dir" bash "$script" doctor ${args[@]+"${args[@]}"}
  for hidden in s3cr3t ci-user mirror.corp.invalid secret-path; do
    assert_not_contains "$output" "$hidden" "${mode} valid mirror hides ${hidden}"
  done
  assert_contains "$output" 'custom HTTPS mirror configured via GOS_DOWNLOAD_MIRROR (value hidden)' "${mode} valid mirror message"
  if [ "$mode" = json ]; then
    assert_contains "$output" '"name":"mirror","status":"ok"' "json valid mirror status"
  fi
  for bad_mirror in \
    'https://ci-user:s3cr3t@mirror.corp.invalid/dl?token=s3cr3t' \
    $'https://mirror.corp.invalid/dl\033[31m'; do
    GOS_TEST_MIRROR="$bad_mirror" \
      run_gos "$case_dir" bash "$script" doctor ${args[@]+"${args[@]}"}
    assert_status 1 "$status" "${mode} invalid mirror reports doctor problem" "$output"
    for hidden in s3cr3t ci-user mirror.corp.invalid; do
      assert_not_contains "$output" "$hidden" "${mode} invalid mirror hides ${hidden}"
    done
    assert_contains "$output" 'Set GOS_DOWNLOAD_MIRROR to an https:// base URL without a query or fragment, or unset it.' "${mode} invalid mirror fix hint"
    if [ "$mode" = json ]; then
      assert_contains "$output" '"name":"mirror","status":"problem"' "json invalid mirror status"
    fi
  done
done
pass "doctor hides valid and invalid GOS_DOWNLOAD_MIRROR values in text and JSON"

case_dir="${test_root}/doctor-rosetta"
mkdir -p "${case_dir}/go/bin" "${case_dir}/go/pkg/tool/darwin_amd64"
cat >"${case_dir}/go/bin/go" <<'ROSETTA_AMD64_GO'
#!/usr/bin/env bash
echo "go version go1.21.6 darwin/amd64"
ROSETTA_AMD64_GO
chmod +x "${case_dir}/go/bin/go"

# Under Rosetta (Darwin/x86_64, proc_translated=1) with an active managed
# darwin/amd64 Go on Apple Silicon (hw.optional.arm64=1): platform explains
# Rosetta native arm64 selection, and go-arch warns with a reinstall fix hint.
GOS_TEST_UNAME_M=x86_64 GOS_TEST_PROC_TRANSLATED=1 GOS_TEST_HW_ARM64=1 \
  run_gos "$case_dir" env PATH="${case_dir}/go/bin:${fake_bin}:${original_path}" bash "$script" doctor
[ "$status" -eq 0 ] || fail "doctor with Rosetta go-arch warning must not fail: ${output}"
assert_contains "$output" "ok - platform: detected darwin/arm64 (macOS 15.0) from Darwin/x86_64 (running under Rosetta 2)" "doctor human rosetta platform"
assert_contains "$output" "warn - go-arch: active managed go is darwin/amd64 on Apple Silicon" "doctor human go-arch warning"
assert_contains "$output" "GOS_ARCH=arm64" "doctor human go-arch fix hint"

GOS_TEST_UNAME_M=x86_64 GOS_TEST_PROC_TRANSLATED=1 GOS_TEST_HW_ARM64=1 \
  run_gos "$case_dir" env PATH="${case_dir}/go/bin:${fake_bin}:${original_path}" bash "$script" doctor --json
[ "$status" -eq 0 ] || fail "doctor --json with Rosetta go-arch warning failed: ${output}"
assert_json "$output" "doctor --json rosetta go-arch"
assert_contains "$output" '"name":"platform","status":"ok","message":"detected darwin/arm64 (macOS 15.0) from Darwin/x86_64 (running under Rosetta 2)"' "doctor json rosetta platform"
assert_contains "$output" '"name":"go-arch","status":"warn"' "doctor json go-arch warn"
assert_contains "$output" 'GOS_ARCH=arm64' "doctor json go-arch fix"

# On Intel macOS (hw.optional.arm64=0), a darwin/amd64 Go is native — no warning.
GOS_TEST_UNAME_M=x86_64 GOS_TEST_PROC_TRANSLATED=0 GOS_TEST_HW_ARM64=0 \
  run_gos "$case_dir" env PATH="${case_dir}/go/bin:${fake_bin}:${original_path}" bash "$script" doctor --json
[ "$status" -eq 0 ] || fail "doctor --json on Intel macOS failed: ${output}"
assert_not_contains "$output" '"name":"go-arch"' "Intel macOS does not warn on darwin/amd64"

# Explicit GOS_ARCH=amd64 opts into amd64 deliberately — no go-arch warning.
GOS_TEST_ARCH=amd64 GOS_TEST_UNAME_M=x86_64 GOS_TEST_PROC_TRANSLATED=1 GOS_TEST_HW_ARM64=1 \
  run_gos "$case_dir" env PATH="${case_dir}/go/bin:${fake_bin}:${original_path}" bash "$script" doctor --json
[ "$status" -eq 0 ] || fail "doctor --json with explicit GOS_ARCH=amd64 failed: ${output}"
assert_not_contains "$output" '"name":"go-arch"' "explicit GOS_ARCH=amd64 suppresses go-arch warning"

# macOS 11 Big Sur lacks hw.optional.arm64, yet Rosetta or native arm64 still warns.
GOS_TEST_UNAME_M=x86_64 GOS_TEST_PROC_TRANSLATED=1 GOS_TEST_HW_ARM64=fail \
  run_gos "$case_dir" env PATH="${case_dir}/go/bin:${fake_bin}:${original_path}" bash "$script" doctor --json
[ "$status" -eq 0 ] || fail "doctor --json under Rosetta without hw.optional.arm64 failed: ${output}"
assert_contains "$output" '"name":"go-arch","status":"warn"' "Rosetta without hw.optional.arm64 still warns"

GOS_TEST_UNAME_M=arm64 GOS_TEST_PROC_TRANSLATED=0 GOS_TEST_HW_ARM64=fail \
  run_gos "$case_dir" env PATH="${case_dir}/go/bin:${fake_bin}:${original_path}" bash "$script" doctor --json
[ "$status" -eq 0 ] || fail "doctor --json on native arm64 without hw.optional.arm64 failed: ${output}"
assert_contains "$output" '"name":"go-arch","status":"warn"' "native arm64 without hw.optional.arm64 still warns"
assert_contains "$output" '"message":"active managed go is darwin/amd64 on Apple Silicon","fix"' "native arm64 go-arch warning does not claim Rosetta"

# On Apple Silicon (hw.optional.arm64=1) with an active managed darwin/arm64 Go,
# no go-arch warning is emitted even if the terminal is under Rosetta.
cat >"${case_dir}/go/bin/go" <<'ROSETTA_ARM64_GO'
#!/usr/bin/env bash
echo "go version go1.21.6 darwin/arm64"
ROSETTA_ARM64_GO
chmod +x "${case_dir}/go/bin/go"
GOS_TEST_UNAME_M=x86_64 GOS_TEST_PROC_TRANSLATED=1 GOS_TEST_HW_ARM64=1 \
  run_gos "$case_dir" env PATH="${case_dir}/go/bin:${fake_bin}:${original_path}" bash "$script" doctor --json
[ "$status" -eq 0 ] || fail "doctor --json with native arm64 Go under Rosetta failed: ${output}"
assert_not_contains "$output" '"name":"go-arch"' "native arm64 Go produces no go-arch warning"

# gos verify checks an amd64 install kept under Rosetta against the amd64
# archive, and only an explicit GOS_ARCH replaces a same-version install.
cat >"${case_dir}/go/bin/go" <<'ROSETTA_AMD64_VERIFY'
#!/usr/bin/env bash
echo "go version go1.21.6 darwin/amd64"
ROSETTA_AMD64_VERIFY
chmod +x "${case_dir}/go/bin/go"
printf 'new-1.21.6\n' >"${case_dir}/go/VERSION_MARKER"
GOS_TEST_UNAME_M=x86_64 GOS_TEST_PROC_TRANSLATED=1 \
  run_gos "$case_dir" env PATH="${case_dir}/go/bin:${fake_bin}:${original_path}" bash "$script" verify
assert_contains "$(cat "${case_dir}/urls.log")" "go1.21.6.darwin-amd64.tar.gz" "verify uses the installed arch under Rosetta"
assert_not_contains "$(cat "${case_dir}/urls.log")" "darwin-arm64" "verify ignores the host arch under Rosetta"

GOS_TEST_ARCH=arm64 GOS_TEST_UNAME_M=x86_64 GOS_TEST_PROC_TRANSLATED=1 \
  run_gos "$case_dir" env PATH="${case_dir}/go/bin:${fake_bin}:${original_path}" bash "$script" install 1.21.6
[ "$status" -eq 0 ] || fail "GOS_ARCH=arm64 reinstall over amd64 failed: ${output}"
assert_contains "$output" "but not for arm64; reinstalling." "GOS_ARCH=arm64 reinstall prints arch-mismatch message"
assert_contains "$(cat "${case_dir}/urls.log")" "go1.21.6.darwin-arm64.tar.gz" "GOS_ARCH=arm64 fetches arm64 archive"
assert_contains "$("$case_dir/go/bin/go" version)" "darwin/arm64" "reinstalled go is now darwin/arm64"

# Without GOS_ARCH, an installed amd64 Go stays put in Rosetta and native shells.
for uname_m in x86_64 arm64; do
  cat >"${case_dir}/go/bin/go" <<'KEEP_AMD64'
#!/usr/bin/env bash
echo "go version go1.21.6 darwin/amd64"
KEEP_AMD64
  chmod +x "${case_dir}/go/bin/go"
  GOS_TEST_UNAME_M="$uname_m" GOS_TEST_PROC_TRANSLATED=1 \
    run_gos "$case_dir" env PATH="${case_dir}/go/bin:${fake_bin}:${original_path}" bash "$script" install 1.21.6
  [ "$status" -eq 0 ] || fail "${uname_m} install over amd64 failed: ${output}"
  assert_contains "$output" "nothing to do" "${uname_m} shell keeps an installed amd64 Go"
  assert_contains "$("$case_dir/go/bin/go" version)" "darwin/amd64" "${uname_m} shell did not replace amd64"
done

# Side-by-side (GOS_VERSIONS_DIR) replaces an existing wrong-arch version dir
# safely without nesting go/ inside go<version> or leaking backup directories.
sbs_case_dir="${test_root}/doctor-rosetta-versions"
sbs_versions_dir="${sbs_case_dir}/versions"
mkdir -p "${sbs_versions_dir}/go1.21.6/bin"
cat >"${sbs_versions_dir}/go1.21.6/bin/go" <<'SBS_AMD64_GO'
#!/usr/bin/env bash
echo "go version go1.21.6 darwin/amd64"
SBS_AMD64_GO
chmod +x "${sbs_versions_dir}/go1.21.6/bin/go"
ln -s "${sbs_versions_dir}/go1.21.6" "${sbs_case_dir}/go"
GOS_TEST_ARCH=arm64 GOS_TEST_VERSIONS_DIR="$sbs_versions_dir" GOS_TEST_UNAME_M=x86_64 GOS_TEST_PROC_TRANSLATED=1 \
  run_gos "$sbs_case_dir" env PATH="${sbs_case_dir}/go/bin:${fake_bin}:${original_path}" bash "$script" install 1.21.6
[ "$status" -eq 0 ] || fail "side-by-side arch replacement failed: ${output}"
assert_contains "$output" "but not for arm64; reinstalling." "side-by-side prints arch-mismatch message"
assert_contains "$("${sbs_case_dir}/go/bin/go" version)" "darwin/arm64" "side-by-side replaced amd64 with arm64"
[ ! -d "${sbs_versions_dir}/go1.21.6/go" ] || fail "side-by-side replacement nested go/ inside version dir"
for leftover in "${sbs_versions_dir}/go1.21.6.gos-backup."*; do
  [ ! -e "$leftover" ] || fail "side-by-side replacement leaked backup dir: ${leftover}"
done

# gos run refuses a version dir of another arch instead of replacing it.
cat >"${sbs_versions_dir}/go1.21.6/bin/go" <<'SBS_RUN_AMD64_GO'
#!/usr/bin/env bash
echo "go version go1.21.6 darwin/amd64"
SBS_RUN_AMD64_GO
GOS_TEST_ARCH=arm64 GOS_TEST_VERSIONS_DIR="$sbs_versions_dir" GOS_TEST_UNAME_M=x86_64 GOS_TEST_PROC_TRANSLATED=1 \
  run_gos "$sbs_case_dir" env PATH="${fake_bin}:${original_path}" bash "$script" run 1.21.6 go version
assert_status 2 "$status" "GOS_ARCH=arm64 run over an amd64 version dir" "$output"
assert_contains "$output" "go1.21.6 under ${sbs_versions_dir} is amd64, but GOS_ARCH=arm64; run 'GOS_ARCH=arm64 gos install 1.21.6' to replace it." "GOS_ARCH=arm64 run names the installed arch and the fix"
assert_contains "$("${sbs_versions_dir}/go1.21.6/bin/go" version)" "darwin/amd64" "GOS_ARCH=arm64 run kept the amd64 version dir"

# A version dir whose go cannot report its arch is repaired, not reused.
cat >"${sbs_versions_dir}/go1.21.6/bin/go" <<'SBS_BROKEN_GO'
#!/usr/bin/env bash
echo "Bad CPU type in executable" >&2
exit 126
SBS_BROKEN_GO
GOS_TEST_ARCH=arm64 GOS_TEST_VERSIONS_DIR="$sbs_versions_dir" GOS_TEST_UNAME_M=x86_64 GOS_TEST_PROC_TRANSLATED=1 \
  run_gos "$sbs_case_dir" env PATH="${fake_bin}:${original_path}" bash "$script" use 1.21.6
[ "$status" -eq 0 ] || fail "GOS_ARCH=arm64 use over a broken version dir failed: ${output}"
assert_contains "$("${sbs_versions_dir}/go1.21.6/bin/go" version)" "darwin/arm64" "GOS_ARCH=arm64 use repaired the broken version dir"

# doctor go-arch warns for an active darwin/amd64 go under a valid GOS_VERSIONS_DIR,
# and ignores external darwin/amd64 go when GOS_VERSIONS_DIR is invalid (e.g. /).
mkdir -p "${sbs_versions_dir}/go1.20.14/bin"
cat >"${sbs_versions_dir}/go1.20.14/bin/go" <<'SBS_DOCTOR_AMD64'
#!/usr/bin/env bash
echo "go version go1.20.14 darwin/amd64"
SBS_DOCTOR_AMD64
chmod +x "${sbs_versions_dir}/go1.20.14/bin/go"
GOS_TEST_VERSIONS_DIR="$sbs_versions_dir" GOS_TEST_AUTO_BIN="${sbs_versions_dir}/go1.20.14/bin" \
  GOS_TEST_UNAME_M=arm64 GOS_TEST_HW_ARM64=1 \
  run_gos "$sbs_case_dir" env PATH="${sbs_versions_dir}/go1.20.14/bin:${sbs_case_dir}/go/bin:${fake_bin}:${original_path}" \
  bash "$script" doctor --json
[ "$status" -eq 0 ] || fail "doctor --json with amd64 versions dir go failed: ${output}"
assert_json "$output" "doctor --json amd64 versions dir"
assert_contains "$output" '"name":"go-arch","status":"warn"' "doctor warns on active amd64 go under GOS_VERSIONS_DIR"

ext_amd64_bin="${sbs_case_dir}/ext-amd64-bin"
mkdir -p "$ext_amd64_bin"
cat >"${ext_amd64_bin}/go" <<'EXT_DOCTOR_AMD64'
#!/usr/bin/env bash
echo "go version go1.21.6 darwin/amd64"
EXT_DOCTOR_AMD64
chmod +x "${ext_amd64_bin}/go"
GOS_TEST_VERSIONS_DIR="/" GOS_TEST_UNAME_M=arm64 GOS_TEST_HW_ARM64=1 \
  run_gos "$sbs_case_dir" env PATH="${ext_amd64_bin}:${sbs_case_dir}/go/bin:${fake_bin}:${original_path}" \
  bash "$script" doctor --json
assert_status 1 "$status" "doctor --json with invalid GOS_VERSIONS_DIR=/ reports problem" "$output"
assert_json "$output" "doctor --json invalid versions dir"
assert_not_contains "$output" '"name":"go-arch"' "invalid GOS_VERSIONS_DIR=/ does not treat external amd64 go as managed"

invalid_install_dir="${sbs_case_dir}/ext"
mkdir -p "${invalid_install_dir}/bin"
cp "${ext_amd64_bin}/go" "${invalid_install_dir}/bin/go"
GOS_TEST_INSTALL_DIR="$invalid_install_dir" GOS_TEST_UNAME_M=arm64 GOS_TEST_HW_ARM64=1 \
  run_gos "$sbs_case_dir" env PATH="${invalid_install_dir}/bin:${fake_bin}:${original_path}" \
  bash "$script" doctor --json
assert_status 1 "$status" "doctor --json with invalid GOS_INSTALL_DIR reports problem" "$output"
assert_json "$output" "doctor --json invalid install dir"
assert_not_contains "$output" '"name":"go-arch"' "invalid GOS_INSTALL_DIR does not probe ${invalid_install_dir}/bin/go for go-arch"
pass "doctor reports Rosetta translation and warns on amd64 Go on Apple Silicon"
# Support-window evaluation: Go supports the two newest stable major.minor
# release lines (1.27 and 1.26 here; 1.28rc1 is a pre-release and does not
# displace 1.26). Offline commands must use only cached metadata and return
# unknown/null without touching the network when no cache is present.
case_dir="${test_root}/eol-support"
mkdir -p "${case_dir}/cache" "${case_dir}/project"
eol_feed='[{"version":"go1.25.9"},{"version":"go1.26.12"},{"version":"go1.27.5"},{"version":"go1.28rc1"}]'

# Without any cached feed, status/current/doctor stay offline and report unknown.
GOS_TEST_GO_VERSION="1.25.9" run_gos "$case_dir" bash "$script" current --json
assert_status 0 "$status" "current --json without feed cache" "$output"
assert_json "$output" "current --json without feed cache"
assert_contains "$output" '"supported":null' "current json unknown without cache"
[ ! -s "${case_dir}/urls.log" ] || fail "current --json must stay offline"

GOS_TEST_GO_VERSION="1.25.9" run_gos "$case_dir" bash "$script" status --json
assert_status 0 "$status" "status --json without feed cache" "$output"
assert_json "$output" "status --json without feed cache"
assert_contains "$output" '"supported":null' "status json unknown without cache"
[ ! -s "${case_dir}/urls.log" ] || fail "status --json must stay offline"

GOS_TEST_GO_VERSION="1.25.9" run_gos "$case_dir" bash "$script" doctor --json
assert_status 0 "$status" "doctor --json without feed cache" "$output"
assert_contains "$output" '"name":"support","status":"ok"' "doctor support ok without cache"
assert_contains "$output" "support status unknown (no fresh feed metadata" "doctor support unknown message"
[ ! -s "${case_dir}/urls.log" ] || fail "doctor must stay offline"

# Populate the discovery feed cache and exercise all versions + parsers.
printf '%s\n' "$eol_feed" >"${case_dir}/cache/feed-default.json"

unit_support_results=$(
  GOS_CACHE_DIR="${case_dir}/cache" GOS_FEED_TTL=600 bash -c '
    set -euo pipefail
    . "$1"
    for v in 1.25.9 1.26.12 1.27.5 1.28rc1 none ""; do
      printf "%s=%s\n" "$v" "$(_gos_version_support "$v")"
    done
    printf "explicit-empty=%s\n" "$(_gos_version_support "1.25.0" "")"
    unset GOS_FEED_JSON_DEFAULT GOS_FEED_JSON_ALL
    printf "unset-vars=%s\n" "$(_gos_version_support "1.25.9")"
  ' _ "$sourceable_script"
)
assert_contains "$unit_support_results" "1.25.9=unsupported" "unit _gos_version_support 1.25.9"
assert_contains "$unit_support_results" "1.26.12=supported" "unit _gos_version_support 1.26.12"
assert_contains "$unit_support_results" "1.27.5=supported" "unit _gos_version_support 1.27.5"
assert_contains "$unit_support_results" "1.28rc1=supported" "unit _gos_version_support 1.28rc1"
assert_contains "$unit_support_results" "none=unknown" "unit _gos_version_support none"
assert_contains "$unit_support_results" "explicit-empty=unknown" "unit _gos_version_support explicit empty minors"
assert_contains "$unit_support_results" "unset-vars=unsupported" "unit _gos_version_support set -u safe with unset feed vars"

for parsers in jq python3 none; do
  if [ "$parsers" != none ] && [ ! -x "${test_root}/parser-${parsers}/${parsers}" ]; then
    continue
  fi
  GOS_TEST_PARSERS="$parsers" GOS_TEST_GO_VERSION="1.25.9" run_gos "$case_dir" bash "$script" current --json
  assert_status 0 "$status" "current --json 1.25.9 (${parsers})" "$output"
  assert_contains "$output" '"supported":false' "1.25.9 unsupported under ${parsers}"
  [ ! -s "${case_dir}/urls.log" ] || fail "current --json (${parsers}) must stay offline"

  GOS_TEST_PARSERS="$parsers" GOS_TEST_GO_VERSION="1.26.12" run_gos "$case_dir" bash "$script" current --json
  assert_status 0 "$status" "current --json 1.26.12 (${parsers})" "$output"
  assert_contains "$output" '"supported":true' "1.26.12 supported under ${parsers}"
done

# GOS_FEED_TTL=0 disables reading the disk cache.
GOS_TEST_FEED_TTL=0 GOS_TEST_GO_VERSION="1.25.9" run_gos "$case_dir" bash "$script" current --json
assert_status 0 "$status" "current --json with GOS_FEED_TTL=0" "$output"
assert_contains "$output" '"supported":null' "GOS_FEED_TTL=0 ignores disk feed cache"

# A feed older than GOS_FEED_TTL may predate newer minors: it can still prove
# a minor unsupported, never supported.
touch -t 202001010000 "${case_dir}/cache/feed-default.json"
GOS_TEST_GO_VERSION="1.26.12" run_gos "$case_dir" bash "$script" current --json
assert_contains "$output" '"supported":null' "stale feed cache cannot prove support"
GOS_TEST_GO_VERSION="1.25.9" run_gos "$case_dir" bash "$script" current --json
assert_contains "$output" '"supported":false' "stale feed cache still proves end of life"
GOS_TEST_GO_VERSION="1.25.9" run_gos "$case_dir" bash "$script" doctor
assert_contains "$output" "security patches (supported: 1.27, 1.26)" "stale marker stays out of doctor copy"
GOS_TEST_GO_VERSION="1.25.9" run_gos "$case_dir" bash "$script" status
assert_contains "$output" "security patches; supported: 1.27, 1.26)" "stale marker stays out of status copy"
# Stale feed-default.json must not shadow a fresh feed-all.json.
printf '[{"version":"go1.25.9"},{"version":"go1.24.11"}]\n' >"${case_dir}/cache/feed-default.json"
touch -t 202001010000 "${case_dir}/cache/feed-default.json"
printf '%s\n' "$eol_feed" >"${case_dir}/cache/feed-all.json"
GOS_TEST_GO_VERSION="1.26.12" run_gos "$case_dir" bash "$script" current --json
assert_contains "$output" '"supported":true' "fresh feed-all beats stale feed-default"
GOS_TEST_GO_VERSION="1.25.9" run_gos "$case_dir" bash "$script" current --json
assert_contains "$output" '"supported":false' "fresh feed-all flags older minor as unsupported"
[ ! -s "${case_dir}/urls.log" ] || fail "fresh feed-all lookup must stay offline"
# Of two fresh caches, the one fetched last wins.
GOS_TEST_FEED_TTL=999999999 GOS_TEST_GO_VERSION="1.25.9" run_gos "$case_dir" bash "$script" current --json
assert_contains "$output" '"supported":false' "later feed-all beats an earlier fresh feed-default"
rm -f "${case_dir}/cache/feed-all.json"
printf '%s\n' "$eol_feed" >"${case_dir}/cache/feed-default.json"

# doctor warns on EOL active Go and stays ok on supported Go.
GOS_TEST_GO_VERSION="1.25.9" run_gos "$case_dir" bash "$script" doctor
assert_status 0 "$status" "doctor with EOL Go warns without failing" "$output"
assert_contains "$output" "warn - support: Go 1.25 (active: go1.25.9) no longer receives security patches (supported: 1.27, 1.26)" "doctor EOL warning"
assert_contains "$output" "fix - Upgrade with: gos latest (or gos install 1.26)" "doctor EOL fix hint"
[ ! -s "${case_dir}/urls.log" ] || fail "doctor with cached feed must stay offline"

GOS_TEST_GO_VERSION="1.25.9" run_gos "$case_dir" bash "$script" doctor --json
assert_status 0 "$status" "doctor --json with EOL Go" "$output"
assert_json "$output" "doctor --json with EOL Go"
assert_contains "$output" '"name":"support","status":"warn"' "doctor json support warn"

GOS_TEST_GO_VERSION="1.26.12" run_gos "$case_dir" bash "$script" doctor --json
assert_status 0 "$status" "doctor --json with supported Go" "$output"
assert_contains "$output" '"name":"support","status":"ok","message":"go1.26.12 receives security patches (supported: 1.27, 1.26)"' "doctor json support ok"

# status warns on EOL active Go and on an EOL project pin while staying offline.
GOS_TEST_GO_VERSION="1.25.9" run_gos "$case_dir" bash "$script" status
assert_status 0 "$status" "status with EOL active Go" "$output"
assert_contains "$output" "Support:      unsupported (Go 1.25 no longer receives security patches; supported: 1.27, 1.26)" "status EOL active line"
[ ! -s "${case_dir}/urls.log" ] || fail "status must stay offline"

GOS_TEST_GO_VERSION="1.25.9" run_gos "$case_dir" bash "$script" status --json
assert_status 0 "$status" "status --json with EOL active Go" "$output"
assert_contains "$output" '"supported":false' "status json EOL active"

printf '1.25\n' >"${case_dir}/project/.go-version"
pushd "${case_dir}/project" >/dev/null
GOS_TEST_GO_VERSION="1.27.5" run_gos "$case_dir" bash "$script" status
popd >/dev/null
assert_status 0 "$status" "status with supported active and EOL project" "$output"
assert_contains "$output" "Support:      project unsupported (project Go 1.25 no longer receives security patches; supported: 1.27, 1.26)" "status EOL project line"

pushd "${case_dir}/project" >/dev/null
GOS_TEST_GO_VERSION="1.25.9" run_gos "$case_dir" bash "$script"
popd >/dev/null
assert_status 0 "$status" "bare gos with cached feed" "$output"
[ "$(printf '%s\n' "$output" | wc -l | tr -d ' ')" -eq 3 ] || fail "bare gos must keep its three-line contract: ${output}"

# Corrupt or single-minor cache degrades cleanly to unknown.
printf '[{"version":"go1.27.5"}]\n' >"${case_dir}/cache/feed-default.json"
GOS_TEST_GO_VERSION="1.25.9" run_gos "$case_dir" bash "$script" current --json
assert_status 0 "$status" "current --json with single-minor feed" "$output"
assert_contains "$output" '"supported":null' "single-minor feed yields unknown"
printf 'not json\n' >"${case_dir}/cache/feed-default.json"
GOS_TEST_GO_VERSION="1.25.9" run_gos "$case_dir" bash "$script" current --json
assert_status 0 "$status" "current --json with corrupt feed" "$output"
assert_contains "$output" '"supported":null' "corrupt feed yields unknown"
assert_not_contains "$output" "inactive-support" "flat-mode current unaffected"
GOS_TEST_GO_VERSION="1.26.12" run_gos "$case_dir" bash "$script" doctor --json
assert_status 0 "$status" "flat-mode doctor omits inactive-support" "$output"
assert_not_contains "$output" '"name":"inactive-support"' "flat-mode doctor must omit inactive-support"
pass "offline support-window checks warn on EOL Go without network calls"

# Side-by-side doctor audit for inactive EOL toolchains (offline-only).
sbs_eol_dir="${test_root}/eol-inactive"
mkdir -p "${sbs_eol_dir}/cache" "${sbs_eol_dir}/versions"
sbs_eol_feed='[{"version":"go1.25.9"},{"version":"go1.26.12"},{"version":"go1.27.5"},{"version":"go1.28rc1"}]'

run_sbs_eol_doctor() {
  output=""
  status=0
  : >"${sbs_eol_dir}/urls.log"
  set +e
  output="$(
    PATH="${GOS_TEST_PATH:-${sbs_eol_dir}/go/bin:${fake_bin}:${original_path}}" \
      GOS_AUTO_BIN="${GOS_TEST_AUTO_BIN:-}" \
      GOS_INSTALL_DIR="${sbs_eol_dir}/go" \
      GOS_VERSIONS_DIR="${GOS_TEST_VERSIONS_DIR-${sbs_eol_dir}/versions}" \
      GOS_CACHE_DIR="${sbs_eol_dir}/cache" \
      GOS_FEED_TTL="${GOS_TEST_FEED_TTL:-}" \
      GOS_TEST_URL_LOG="${sbs_eol_dir}/urls.log" \
      GOS_TEST_UNAME_M="arm64" \
      GOS_TEST_PROC_TRANSLATED="0" \
      GOS_TEST_HW_ARM64="0" \
      bash "$script" doctor "$@" 2>&1
  )"
  status=$?
  set -e
}

create_old_install "${sbs_eol_dir}/versions/go1.26.12" "1.26.12"
ln -s "${sbs_eol_dir}/versions/go1.26.12" "${sbs_eol_dir}/go"
printf '%s\n' "$sbs_eol_feed" >"${sbs_eol_dir}/cache/feed-default.json"

# Invalid GOS_VERSIONS_DIR must not glob / or emit inactive-support.
GOS_TEST_VERSIONS_DIR="/" run_sbs_eol_doctor --json
assert_status 1 "$status" "doctor with invalid GOS_VERSIONS_DIR fails cleanly" "$output"
assert_json "$output" "doctor --json with invalid GOS_VERSIONS_DIR"
assert_not_contains "$output" '"name":"inactive-support"' "invalid GOS_VERSIONS_DIR omits inactive-support"

# Only the active version installed: omit inactive-support.
run_sbs_eol_doctor --json
assert_status 0 "$status" "doctor with only active version in GOS_VERSIONS_DIR" "$output"
assert_json "$output" "doctor --json with only active version"
assert_contains "$output" '"warnings":0' "doctor with only active version has zero warnings"
assert_not_contains "$output" '"name":"inactive-support"' "doctor omits inactive-support when no inactive versions exist"
[ ! -s "${sbs_eol_dir}/urls.log" ] || fail "doctor with only active version must stay offline"

# Supported active + single EOL inactive + fresh cache.
create_old_install "${sbs_eol_dir}/versions/go1.25.9" "1.25.9"
run_sbs_eol_doctor
assert_status 0 "$status" "doctor with single EOL inactive warns without failing" "$output"
assert_contains "$output" "warn - inactive-support: 1 inactive Go toolchain(s) no longer receive security patches: go1.25.9 (supported: 1.27, 1.26)" "doctor single EOL inactive warning"
assert_contains "$output" "fix - Remove with: gos uninstall 1.25.9" "doctor single EOL inactive targeted fix"
[ ! -s "${sbs_eol_dir}/urls.log" ] || fail "doctor single EOL inactive must stay offline"

run_sbs_eol_doctor --json
assert_status 0 "$status" "doctor --json with single EOL inactive" "$output"
assert_json "$output" "doctor --json with single EOL inactive"
assert_contains "$output" '"warnings":1' "doctor --json counts single EOL inactive warning"
assert_contains "$output" '"name":"inactive-support","status":"warn"' "doctor --json inactive-support warn"
assert_contains "$output" '"fix":"Remove with: gos uninstall 1.25.9"' "doctor --json single EOL inactive fix"
[ ! -s "${sbs_eol_dir}/urls.log" ] || fail "doctor --json single EOL inactive must stay offline"

# Several EOL versions: semantic order, and one explicit version to remove.
create_old_install "${sbs_eol_dir}/versions/go1.24.2" "1.24.2"
create_old_install "${sbs_eol_dir}/versions/go1.24.10" "1.24.10"
run_sbs_eol_doctor
assert_status 0 "$status" "doctor with multiple EOL inactive" "$output"
assert_contains "$output" "warn - inactive-support: 3 inactive Go toolchain(s) no longer receive security patches: go1.24.2, go1.24.10, go1.25.9 (supported: 1.27, 1.26)" "doctor multiple EOL inactive semantic order"
assert_contains "$output" "fix - Remove with: gos uninstall 1.24.2" "doctor names the first removable version"
assert_not_contains "$output" "gos uninstall --inactive" "doctor never suggests --inactive"

# The project pin (a bare minor here) and the rollback target are reported but
# never suggested for removal.
mkdir -p "${sbs_eol_dir}/project"
printf '1.24\n' >"${sbs_eol_dir}/project/.go-version"
ln -s "${sbs_eol_dir}/versions/go1.24.2" "${sbs_eol_dir}/go.gos-rollback"
previous_dir="$PWD"
cd "${sbs_eol_dir}/project" || exit 1
run_sbs_eol_doctor
assert_contains "$output" "go1.24.2 (rollback), go1.24.10 (pinned here), go1.25.9 (supported:" "doctor marks the rollback target and the pin"
assert_contains "$output" "fix - Remove with: gos uninstall 1.25.9" "doctor skips the pin and the rollback target"
assert_contains "$output" "resolves to installed go1.24.10" "project check reports the same pin"
rm -rf "${sbs_eol_dir}/versions/go1.25.9"
run_sbs_eol_doctor
assert_contains "$output" "warn - inactive-support: 2 inactive" "doctor still warns with nothing removable"
assert_not_contains "$output" "gos uninstall" "doctor gives no removal hint for the pin or rollback target"
cd "$previous_dir" || exit 1
rm -f "${sbs_eol_dir}/go.gos-rollback"
rm -rf "${sbs_eol_dir}/versions/go1.24.2" "${sbs_eol_dir}/versions/go1.24.10"
create_old_install "${sbs_eol_dir}/versions/go1.25.9" "1.25.9"
create_old_install "${sbs_eol_dir}/versions/go1.27.5" "1.27.5"

# Stale feed cache: EOL inactive still warns (monotonic, without |stale), while
# unknown inactive prevents --inactive and yields ok when alone.
touch -t 202001010000 "${sbs_eol_dir}/cache/feed-default.json"
create_old_install "${sbs_eol_dir}/versions/go1.24.0" "1.24.0"
run_sbs_eol_doctor
assert_status 0 "$status" "doctor stale cache with EOL and unknown inactive" "$output"
assert_contains "$output" "warn - inactive-support: 2 inactive Go toolchain(s) no longer receive security patches: go1.24.0, go1.25.9 (supported: 1.27, 1.26)" "stale cache proves EOL without |stale"
assert_not_contains "$output" "|stale" "stale marker never leaks into doctor copy"
assert_contains "$output" "fix - Remove with: gos uninstall 1.24.0" "stale cache names one version to remove"
[ ! -s "${sbs_eol_dir}/urls.log" ] || fail "doctor stale cache must stay offline"

rm -rf "${sbs_eol_dir}/versions/go1.24.0" "${sbs_eol_dir}/versions/go1.25.9"
run_sbs_eol_doctor --json
assert_status 0 "$status" "doctor stale cache with only in-window inactive" "$output"
assert_contains "$output" '"warnings":0' "stale cache in-window inactive emits zero warnings"
assert_contains "$output" "\"name\":\"inactive-support\",\"status\":\"ok\",\"message\":\"inactive support status unknown for 1 toolchain(s) (no fresh feed metadata; run 'gos check' or 'gos list' to refresh)\"" "stale cache cannot prove inactive supported"
[ ! -s "${sbs_eol_dir}/urls.log" ] || fail "doctor stale cache in-window must stay offline"

# A pre-release inside the window is not claimed as patched; a newer one counts
# as supported, like the active version.
printf '%s\n' "$sbs_eol_feed" >"${sbs_eol_dir}/cache/feed-default.json"
create_old_install "${sbs_eol_dir}/versions/go1.28rc1" "1.28rc1"
run_sbs_eol_doctor --json
assert_status 0 "$status" "doctor with all inactive supported" "$output"
assert_contains "$output" '"warnings":0' "all inactive supported has zero warnings"
assert_contains "$output" '"name":"inactive-support","status":"ok","message":"all 2 inactive Go toolchain(s) receive security patches (supported: 1.27, 1.26)"' "all inactive supported ok message"
create_old_install "${sbs_eol_dir}/versions/go1.26rc1" "1.26rc1"
run_sbs_eol_doctor --json
assert_contains "$output" '"warnings":0' "in-window pre-release does not warn"
assert_contains "$output" '"message":"inactive support status unknown for 1 toolchain(s) (pre-release)"' "only the pre-release is unknown"
[ ! -s "${sbs_eol_dir}/urls.log" ] || fail "doctor pre-release inactive must stay offline"
rm -rf "${sbs_eol_dir}/versions/go1.26rc1" "${sbs_eol_dir}/versions/go1.28rc1"

# GOS_FEED_TTL=0 and missing feed cache -> ok unknown, zero warnings, offline.
create_old_install "${sbs_eol_dir}/versions/go1.25.9" "1.25.9"
GOS_TEST_FEED_TTL=0 run_sbs_eol_doctor --json
assert_status 0 "$status" "doctor with GOS_FEED_TTL=0 and inactive toolchains" "$output"
assert_contains "$output" '"warnings":0' "GOS_FEED_TTL=0 emits zero warnings"
assert_contains "$output" '"name":"inactive-support","status":"ok","message":"inactive support status unknown for 2 toolchain(s)' "GOS_FEED_TTL=0 unknown inactive message"
[ ! -s "${sbs_eol_dir}/urls.log" ] || fail "doctor GOS_FEED_TTL=0 must stay offline"

rm -f "${sbs_eol_dir}/cache/feed-default.json"
run_sbs_eol_doctor --json
assert_status 0 "$status" "doctor without feed cache and inactive toolchains" "$output"
assert_contains "$output" '"warnings":0' "missing cache emits zero warnings"
assert_contains "$output" '"name":"inactive-support","status":"ok","message":"inactive support status unknown for 2 toolchain(s)' "missing cache unknown inactive message"
[ ! -s "${sbs_eol_dir}/urls.log" ] || fail "doctor missing cache must stay offline"

# Active EOL (1.25.9) + inactive EOL (1.24.0): no duplicate reporting.
printf '%s\n' "$sbs_eol_feed" >"${sbs_eol_dir}/cache/feed-default.json"
rm -rf "${sbs_eol_dir}/versions/go1.27.5" "${sbs_eol_dir}/versions/go1.26.12"
create_old_install "${sbs_eol_dir}/versions/go1.24.0" "1.24.0"
ln -sfn "${sbs_eol_dir}/versions/go1.25.9" "${sbs_eol_dir}/go"
run_sbs_eol_doctor
assert_status 0 "$status" "doctor with active EOL and inactive EOL" "$output"
assert_contains "$output" "warn - support: Go 1.25 (active: go1.25.9) no longer receives security patches (supported: 1.27, 1.26)" "active EOL reported by support"
assert_contains "$output" "warn - inactive-support: 1 inactive Go toolchain(s) no longer receive security patches: go1.24.0 (supported: 1.27, 1.26)" "inactive EOL excludes active version"
assert_contains "$output" "fix - Remove with: gos uninstall 1.24.0" "inactive EOL fix names only inactive version"

# go absent from PATH (active_go_ver="") while GOS_INSTALL_DIR links to go1.26.12
# and go1.25.9 is inactive: active target skipped via -ef, inactive reported.
rm -rf "${sbs_eol_dir}/versions/go1.24.0"
create_old_install "${sbs_eol_dir}/versions/go1.26.12" "1.26.12"
ln -sfn "${sbs_eol_dir}/versions/go1.26.12" "${sbs_eol_dir}/go"
no_go_bin="${sbs_eol_dir}/no-go-bin"
mkdir -p "$no_go_bin"
for fake in "${fake_bin}"/*; do
  [ "${fake##*/}" = "go" ] && continue
  ln -s "$fake" "${no_go_bin}/${fake##*/}"
done
GOS_TEST_PATH="${no_go_bin}:${tools_bin}" run_sbs_eol_doctor
assert_status 1 "$status" "doctor without go on PATH still exits 1 for missing go" "$output"
assert_contains "$output" "warn - inactive-support: 1 inactive Go toolchain(s) no longer receive security patches: go1.25.9 (supported: 1.27, 1.26)" "doctor without go on PATH still audits inactive EOL"
assert_not_contains "$output" "go1.26.12" "doctor without go on PATH skips GOS_INSTALL_DIR target via -ef"
[ ! -s "${sbs_eol_dir}/urls.log" ] || fail "doctor without go on PATH must stay offline"

# The go on PATH (e.g. under gos env --auto) is not inactive.
create_old_install "${sbs_eol_dir}/versions/go1.24.0" "1.24.0"
GOS_TEST_PATH="${sbs_eol_dir}/versions/go1.24.0/bin:${fake_bin}:${original_path}" \
  GOS_TEST_AUTO_BIN="${sbs_eol_dir}/versions/go1.24.0/bin" run_sbs_eol_doctor
assert_contains "$output" "warn - inactive-support: 1 inactive Go toolchain(s) no longer receive security patches: go1.25.9 (supported: 1.27, 1.26)" "doctor skips the go on PATH"
pass "doctor audits inactive side-by-side toolchains for EOL status offline"

# install-ownership: only a tree that other accounts can write inside a
# protected root-owned parent is a problem. The fake stat reports
# GOS_TEST_ROOT_OWNED paths as root's.
mkdir -p "${test_root}/doctor-ownership"
case_dir="$(cd "${test_root}/doctor-ownership" && pwd -P)"
ownership_bin="${case_dir}/bin"
mkdir -p "$ownership_bin" "${case_dir}/link" "${case_dir}/home/go1.21.6"
create_old_install "${case_dir}/root/go"
# Explicit modes: under a 002 umask the healthy tree would be group writable.
chmod 755 "${case_dir}/root/go" "${case_dir}/root/go/bin" "${case_dir}/root/go/bin/go"
cat >"${case_dir}/bin/stat" <<'FAKE_STAT'
#!/usr/bin/env bash
[ "${2:-}" = "%u" ] || exec "$GOS_TEST_REAL_STAT" "$@"
[ -e "${3%/.}" ] || [ -L "${3%/.}" ] || exit 1
case ":${GOS_TEST_ROOT_OWNED}:" in
  *":${3%/.}:"*) echo 0 ;;
  *) echo 1000 ;;
esac
FAKE_STAT
cat >"${case_dir}/bin/id" <<'FAKE_ID'
#!/usr/bin/env bash
echo "${GOS_TEST_UID:-1000}"
FAKE_ID
chmod +x "${case_dir}/bin/stat" "${case_dir}/bin/id"

# Usage: run_ownership_gos <install-dir> <root-owned paths> <gos arguments...>
run_ownership_gos() {
  run_ownership_gos_with : "$@"
}

# Same, after running <setup> in the shell that becomes gos.
run_ownership_gos_with() {
  local setup="$1" install_dir="$2" root_owned="$3"
  shift 3
  GOS_TEST_INSTALL_DIR="$install_dir" GOS_TEST_ROOT_OWNED="$root_owned" GOS_TEST_REAL_STAT="$(command -v stat)" \
    run_gos "$case_dir" env PATH="${ownership_bin}:${fake_bin}:${original_path}" bash -c "${setup}"' && exec bash "$@"' _ "$script" "$@"
}

run_ownership_doctor() {
  run_ownership_gos "$1" "$2" doctor
}

# The tree, bin and bin/go, in the GOS_TEST_ROOT_OWNED format.
tree_paths() {
  printf '%s:%s:%s' "$1" "$1/bin" "$1/bin/go"
}

# Usage: ownership_fix <tree> [sudo ]   (root needs no sudo)
ownership_fix() {
  printf '%s' "If another account may have changed this Go, remove '$1' and install it again. Otherwise run: ${2:-}chown -Rh 0:0 '$1' && ${2:-}find '$1' ! -type l -exec chmod a-s,u+rwX,go+rX,go-w {} +"
}

if ! ln -s "${case_dir}/home/go1.21.6" "${case_dir}/link/go" 2>/dev/null || [ ! -L "${case_dir}/link/go" ] \
  || ! readonly_bit_enforced "${case_dir}/root"; then
  skip_assertion "doctor install-ownership skipped: needs symlinks and an enforced read-only bit"
else
  run_ownership_doctor "${case_dir}/root/go" "${case_dir}/root"
  assert_not_contains "$output" "install-ownership" "doctor ownership with a user-writable parent"
  GOS_TEST_UID=0 run_ownership_doctor "${case_dir}/root/go" "${case_dir}/root"
  assert_contains "$output" "warn - install-ownership: ${case_dir}/root/go" "doctor ownership as root"
  chmod +t "${case_dir}/root"
  GOS_TEST_UID=0 run_ownership_doctor "${case_dir}/root/go" "${case_dir}/root"
  chmod -t "${case_dir}/root"
  assert_not_contains "$output" "install-ownership" "doctor ownership as root with a sticky parent"

  chmod u-w "${case_dir}/root" "${case_dir}/link"
  run_ownership_doctor "${case_dir}/root/go" "${case_dir}/root"
  user_tree_output="$output"
  run_ownership_doctor "${case_dir}/root/go" "${case_dir}/root:$(tree_paths "${case_dir}/root/go")"
  root_tree_output="$output"
  run_ownership_doctor "${case_dir}/link/go" "${case_dir}/link"
  link_output="$output"
  run_ownership_doctor "${case_dir}/root/go" ""
  user_parent_output="$output"
  writable_paths_output=""
  for path in "${case_dir}/root/go" "${case_dir}/root/go/bin" "${case_dir}/root/go/bin/go"; do
    for mode in 775 757; do
      chmod "$mode" "$path"
      run_ownership_doctor "${case_dir}/root/go" "${case_dir}/root:$(tree_paths "${case_dir}/root/go")"
      chmod 755 "$path"
      writable_paths_output="${writable_paths_output}${output}"$'\n'
    done
  done
  chmod u+w "${case_dir}/root" "${case_dir}/link"

  assert_contains "$user_tree_output" "warn - install-ownership: ${case_dir}/root/go is owned by uid 1000 inside root-owned parent ${case_dir}/root" "doctor ownership warning"
  assert_contains "$user_tree_output" "fix - $(ownership_fix "${case_dir}/root/go" "sudo ")" "doctor ownership fix"
  assert_not_contains "$root_tree_output" "install-ownership" "doctor ownership with a root-owned tree"
  assert_not_contains "$link_output" "install-ownership" "doctor ownership with a link into a user-owned versions dir"
  assert_not_contains "$user_parent_output" "install-ownership" "doctor ownership with a read-only parent the user owns"
  for path in "${case_dir}/root/go" "${case_dir}/root/go/bin" "${case_dir}/root/go/bin/go"; do
    for mode in 775 757; do
      assert_contains "$writable_paths_output" "warn - install-ownership: ${path} is writable by group or others (mode ${mode}) inside root-owned parent ${case_dir}/root" "doctor ownership with ${path} at ${mode}"
    done
  done
  pass "doctor warns about a Go other accounts can write only inside a protected root-owned parent"
fi

# As root, no case needs a read-only parent.
go_tree="${case_dir}/root/go"
root_tree="${case_dir}/root:$(tree_paths "$go_tree")"
GOS_TEST_UID=0 run_ownership_doctor "$go_tree" "$root_tree"
assert_contains "$output" "ok - install-dir" "doctor with a healthy root-owned tree"
assert_not_contains "$output" "install-ownership" "doctor ownership with a healthy root-owned tree"
GOS_TEST_UID=0 run_ownership_doctor "$go_tree" "${case_dir}/root:${go_tree}:${go_tree}/bin/go"
assert_contains "$output" "warn - install-ownership: ${go_tree}/bin is owned by uid 1000 inside root-owned parent ${case_dir}/root" "doctor ownership with another account's bin"
GOS_TEST_UID=0 run_ownership_doctor "$go_tree" "${case_dir}/root:${go_tree}:${go_tree}/bin"
assert_contains "$output" "warn - install-ownership: ${go_tree}/bin/go is owned by uid 1000 inside root-owned parent ${case_dir}/root" "doctor ownership with another account's bin/go"

chmod 777 "${go_tree}/bin/go"
GOS_TEST_UID=0 run_ownership_doctor "$go_tree" "${go_tree}"
assert_not_contains "$output" "install-ownership" "doctor ownership with a writable bin/go in a user-owned parent"
chmod +t "${case_dir}/root"
GOS_TEST_UID=0 run_ownership_doctor "$go_tree" "$root_tree"
chmod -t "${case_dir}/root"
assert_not_contains "$output" "install-ownership" "doctor ownership with a writable bin/go in a sticky parent"
GOS_TEST_UID=0 run_ownership_doctor "$go_tree" "$root_tree"
assert_contains "$output" "warn - install-ownership: ${go_tree}/bin/go is writable by group or others (mode 777) inside root-owned parent ${case_dir}/root" "doctor ownership with a writable bin/go"
assert_contains "$output" "fix - $(ownership_fix "$go_tree")" "doctor ownership fix for a writable bin/go"
# Run the mode half of the printed command; the owner half needs a real root.
repair="${output#*"&& find"}"
eval "find${repair%%$'\n'*}"
GOS_TEST_UID=0 run_ownership_doctor "$go_tree" "$root_tree"
assert_not_contains "$output" "install-ownership" "doctor ownership after the printed repair"

mkdir -p "${case_dir}/no-bin/go"
chmod 755 "${case_dir}/no-bin/go"
GOS_TEST_UID=0 run_ownership_doctor "${case_dir}/no-bin/go" "${case_dir}/no-bin:${case_dir}/no-bin/go"
assert_not_contains "$output" "install-ownership" "doctor ownership with a missing bin"
pass "doctor checks who can write the Go directory, bin and bin/go"

if ln -s "${case_dir}/home/go1.21.6" "${case_dir}/link/probe" 2>/dev/null && [ -L "${case_dir}/link/probe" ]; then
  links_supported=true
  mkdir -p "${case_dir}/linked/go/bin" "${case_dir}/linked/real"
  create_old_install "${case_dir}/linked/real"
  chmod 755 "${case_dir}/linked/go" "${case_dir}/linked/go/bin"
  chmod 777 "${case_dir}/linked/real/bin/go"
  ln -s "${case_dir}/linked/real/bin/go" "${case_dir}/linked/go/bin/go"
  GOS_TEST_UID=0 run_ownership_doctor "${case_dir}/linked/go" "${case_dir}/linked:$(tree_paths "${case_dir}/linked/go")"
  assert_not_contains "$output" "install-ownership" "doctor ownership with a root-owned bin/go link"
  pass "doctor does not judge a root-owned bin/go link by its mode or target"
else
  links_supported=false
  skip_assertion "doctor ownership with a bin/go link skipped: needs symlinks"
fi

# rollback and switches activate an existing tree, so they run the same check.
# Usage: prepare_activation <name> <flat|slot-link|versions>
# Sets case_dir, active_tree (the tree active afterwards) and active_parent.
ownership_root="$case_dir"
prepare_activation() {
  case_dir="${ownership_root}/$1"
  create_old_install "${case_dir}/go" 1.20.0
  if [ "$2" = "flat" ]; then
    active_parent="$case_dir"
    active_tree="${case_dir}/go"
    create_old_install "${case_dir}/go.gos-rollback" 1.21.6
    chmod 755 "${case_dir}/go.gos-rollback" "${case_dir}/go.gos-rollback/bin" "${case_dir}/go.gos-rollback/bin/go"
    return 0
  fi
  active_parent="${case_dir}/versions"
  active_tree="${active_parent}/go1.21.6"
  create_old_install "$active_tree" 1.21.6
  chmod 755 "$active_tree" "${active_tree}/bin" "${active_tree}/bin/go"
  if [ "$2" = "slot-link" ]; then
    ln -s "$active_tree" "${case_dir}/go.gos-rollback"
  fi
}

# Usage: run_activation <root-owned paths> <gos arguments...>
# Keeps stdout in $output and stderr in $activation_stderr.
run_activation() {
  local root_owned="$1" versions_dir=""
  shift
  [ "$active_parent" = "$case_dir" ] || versions_dir="$active_parent"
  GOS_TEST_UID=0 GOS_TEST_VERSIONS_DIR="$versions_dir" GOS_TEST_STDERR_FILE="${case_dir}/stderr" \
    run_ownership_gos "${case_dir}/go" "$root_owned" "$@"
  activation_stderr="$(cat "${case_dir}/stderr")"
}

assert_activated() {
  assert_status 0 "$status" "$1" "${output} ${activation_stderr}"
  assert_contains "$("${case_dir}/go/bin/go" version)" "go1.21.6" "$1 activates the existing tree"
}

# Usage: assert_activation_warns <problem> <name>
assert_activation_warns() {
  local problem="$1 inside root-owned parent ${active_parent}" fix
  fix="$(ownership_fix "$active_tree")"
  assert_activated "$2"
  assert_contains "$activation_stderr" "Warning: ${problem}." "$2 warns on stderr"
  assert_contains "$activation_stderr" "$fix" "$2 prints the repair command on stderr"
  assert_not_contains "$output" "root-owned parent" "$2 keeps the warning out of stdout"
  assert_not_contains "$output" "chown" "$2 keeps the repair command out of stdout"
}

assert_activation_quiet() {
  assert_activated "$1"
  assert_not_contains "$activation_stderr" "root-owned parent" "$1 stays quiet"
}

prepare_activation flat-rollback flat
run_activation "$active_parent" rollback
assert_activation_warns "${active_tree} is owned by uid 1000" "rollback to another account's tree"
user_tree_stdout="$output"
GOS_TEST_UID=0 run_ownership_doctor "${case_dir}/go" "$active_parent"
assert_contains "$output" "warn - install-ownership: ${active_tree} is owned by uid 1000 inside root-owned parent ${active_parent}" "doctor after rollback"
assert_contains "$output" "fix - $(ownership_fix "$active_tree")" "doctor fix after rollback"

prepare_activation $'flat-\033[31mhostile' flat
run_activation "$active_parent" rollback
assert_activated "rollback in a path with a terminal escape"
assert_contains "$activation_stderr" "$(ownership_fix "${active_tree//$'\033'/?}")" "the repair command shows a terminal escape as ?"
assert_not_contains "$activation_stderr" $'\033' "the ownership warning keeps terminal escapes out"

prepare_activation flat-writable flat
chmod 777 "${case_dir}/go.gos-rollback/bin/go"
run_activation "${active_parent}:$(tree_paths "$active_tree")" rollback
assert_activation_warns "${active_tree}/bin/go is writable by group or others (mode 777)" "rollback to a tree with a writable bin/go"

prepare_activation flat-preview flat
run_activation "$active_parent" rollback --dry-run
assert_status 0 "$status" "rollback preview" "${output} ${activation_stderr}"
assert_contains "$output" "Would roll back to go1.21.6" "rollback preview output"
assert_contains "$activation_stderr" "Warning: ${active_tree}.gos-rollback is owned by uid 1000 inside root-owned parent ${active_parent}." "rollback preview warns on stderr"
assert_contains "$activation_stderr" "$(ownership_fix "${active_tree}.gos-rollback")" "rollback preview names the tree where it is now"
assert_not_contains "$output" "root-owned parent" "rollback preview keeps the warning out of stdout"
run_activation "${active_parent}:$(tree_paths "${active_tree}.gos-rollback")" rollback --dry-run
assert_status 0 "$status" "rollback preview of a root-owned tree" "${output} ${activation_stderr}"
assert_not_contains "$activation_stderr" "root-owned parent" "rollback preview of a root-owned tree stays quiet"

# The new Go is already active, so a warning nobody can read must not fail it.
# "broken" opens a pipe for writing and then closes its only reader.
for stderr in 'closed: exec 2>&-' 'broken: mkfifo pipe && exec 3<>pipe 2>pipe 3>&-'; do
  prepare_activation "flat-stderr-${stderr%%:*}" flat
  GOS_TEST_UID=0 run_ownership_gos_with "cd '${case_dir}' && ${stderr#*: }" "${case_dir}/go" "$active_parent" rollback
  activation_stderr=""
  assert_activated "rollback with ${stderr%%:*} stderr"
  assert_contains "$output" "Rolled back!" "rollback with ${stderr%%:*} stderr reports success"
done

prepare_activation flat-healthy flat
run_activation "${active_parent}:$(tree_paths "$active_tree")" rollback
assert_activation_quiet "rollback to a root-owned tree"
[ "$output" = "$user_tree_stdout" ] || fail "the ownership warning must not change rollback's stdout: ${user_tree_stdout}"

prepare_activation flat-user-parent flat
run_activation "" rollback
assert_activation_quiet "rollback inside a user-owned parent"

prepare_activation flat-sticky flat
chmod +t "$case_dir"
run_activation "$active_parent" rollback
chmod -t "$case_dir"
assert_activation_quiet "rollback inside a sticky parent"

prepare_activation flat-broken flat
printf '#!/usr/bin/env bash\necho garbage\n' >"${case_dir}/go.gos-rollback/bin/go"
run_activation "$active_parent" rollback
assert_nonzero_status "$status" "rollback to a Go that fails validation" "$output"
assert_contains "$activation_stderr" "rollback Go failed validation" "failed rollback reason"
assert_not_contains "$activation_stderr" "root-owned parent" "failed rollback does not warn about a tree it did not activate"
pass "rollback warns when it activates a Go other accounts can write"

if [ "$links_supported" = "false" ]; then
  skip_assertion "side-by-side ownership warnings skipped: needs symlinks"
else
  for activation in rollback "install 1.21.6" "use 1.21.6" latest; do
    layout=versions
    [ "$activation" != "rollback" ] || layout=slot-link
    prepare_activation "side-by-side-${activation%% *}" "$layout"
    # shellcheck disable=SC2086 # the command and its version are two words
    run_activation "$active_parent" $activation
    assert_activation_warns "${active_tree} is owned by uid 1000" "side-by-side ${activation}"
    GOS_TEST_UID=0 GOS_TEST_VERSIONS_DIR="$active_parent" run_ownership_doctor "${case_dir}/go" "$active_parent"
    assert_contains "$output" "warn - install-ownership: ${active_tree} is owned by uid 1000 inside root-owned parent ${active_parent}" "doctor after side-by-side ${activation}"
    assert_contains "$output" "fix - $(ownership_fix "$active_tree")" "doctor fix after side-by-side ${activation}"
  done

  prepare_activation side-by-side-healthy versions
  run_activation "${active_parent}:$(tree_paths "$active_tree")" install 1.21.6
  assert_activation_quiet "side-by-side install of a root-owned tree"
  pass "switching to an installed version warns when other accounts can write it"
fi

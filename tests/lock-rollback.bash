#!/usr/bin/env bash
set -euo pipefail
# gos-suite: skip-os=windows
# The mutation lock, rollback and roll-forward, and prune.

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/lib.bash
. "${repo_root}/tests/lib.bash"
script="${repo_root}/gos.sh"
# shellcheck source=tests/lib-features.bash
. "${repo_root}/tests/lib-features.bash"
real_mkdir="$(command -v mkdir)"
real_chmod="$(command -v chmod)"

case_dir="${test_root}/lock-held"
mkdir -p "${case_dir}/go.gos-lock"
printf '%s\n' "$$" >"${case_dir}/go.gos-lock/pid"
run_gos "$case_dir" bash "$script" install 1.21.6
[ "$status" -ne 0 ] || fail "install should fail when another gos lock is held"
assert_status 5 "$status" "held lock exit code" "$output"
assert_contains "$output" "another gos operation is running" "held lock error"
assert_contains "$output" "${case_dir}/go.gos-lock" "held lock path"
mkdir -p "${case_dir}/app"
cp "$script" "${case_dir}/app/gos"
chmod +x "${case_dir}/app/gos"
self_update_path="$(cd "${case_dir}/app" && pwd -P)/gos"
mkdir -p "${self_update_path}.gos-lock"
printf '%s\n' "$$" >"${self_update_path}.gos-lock/pid"
run_gos "$case_dir" bash "${case_dir}/app/gos" self-update
[ "$status" -ne 0 ] || fail "self-update should fail when another gos lock is held"
assert_contains "$output" "another gos operation is running" "self-update held lock error"
assert_contains "$output" "${self_update_path}.gos-lock" "self-update path-scoped lock"
if [ -s "${case_dir}/urls.log" ]; then
  fail "self-update must take the lock before downloading"
fi
if [ -s "${case_dir}/urls.log" ]; then
  fail "lock acquisition failure must happen before network access"
fi
rm -rf "${self_update_path}.gos-lock"

# Hold one real updater in its download after lock acquisition, then invoke
# another updater of the same file with a completely different Go root.
case_dir="${test_root}/concurrent-self-update"
mkdir -p "${case_dir}/app"
cp "$script" "${case_dir}/app/gos"
sed 's/^GOS_VERSION=.*/GOS_VERSION="9.9.9"/' "$script" >"${case_dir}/release-gos.sh"
(
  GOS_TEST_PARSERS=none \
    GOS_TEST_SELFUPDATE_GATE="${case_dir}/gate" \
    GOS_TEST_SELFUPDATE_SCRIPT="${case_dir}/release-gos.sh" \
    run_gos "${case_dir}/first" bash "${case_dir}/app/gos" self-update
  printf '%s\n' "$output" >"${case_dir}/first.out"
  exit "$status"
) &
first_updater=$!
for ((attempt = 0; attempt < 200; attempt++)); do
  [ -f "${case_dir}/gate.ready" ] && break
  sleep 0.05
done
[ -f "${case_dir}/gate.ready" ] || fail "first updater never reached the locked download"
run_gos "${case_dir}/second" bash "${case_dir}/app/gos" self-update
[ "$status" -ne 0 ] || fail "concurrent self-update with another Go root must fail"
assert_contains "$output" "another gos operation is running" "concurrent self-update lock"
[ ! -s "${case_dir}/second/urls.log" ] || fail "blocked updater accessed the network"
: >"${case_dir}/gate.release"
wait "$first_updater" || fail "first updater failed: $(cat "${case_dir}/first.out")"
[ ! -e "${case_dir}/app/gos.gos-lock" ] || fail "successful updater left its lock"
grep -q '^GOS_VERSION="9.9.9"$' "${case_dir}/app/gos" || fail "first updater did not replace gos"
pass "self-update serializes one script across different Go roots"

case_dir="${test_root}/lock-stale"
mkdir -p "${case_dir}/go.gos-lock"
printf '99999999\n' >"${case_dir}/go.gos-lock/pid"
run_gos "$case_dir" bash "$script" rollback
[ "$status" -ne 0 ] || fail "rollback should fail on a stale gos lock"
assert_contains "$output" "stale gos lock found" "stale lock error"
assert_contains "$output" "rm -rf \"${case_dir}/go.gos-lock\"" "stale lock removal hint"
[ -d "${case_dir}/go.gos-lock" ] || fail "stale lock should not be auto-removed"
pass "mutating commands use a clear mkdir-based gos lock"

# A lock directory created by root - the sudo escalation gos takes under a
# protected parent such as /usr/local - is not writable from the user shell, so
# writing the pid inside it fails. The fallback has to record the pid through
# sudo without letting bash's own redirection error reach the terminal.
case_dir="${test_root}/lock-pid-root-owned"
mkdir -p "${case_dir}/probe"
if ! readonly_bit_enforced "${case_dir}/probe"; then
  skip_assertion "root-owned lock pid case skipped: this filesystem does not enforce the read-only bit"
else
  mkdir -p "${case_dir}/bin" "${case_dir}/go.gos-rollback"
  cat >"${case_dir}/bin/mkdir" <<'FAKE_MKDIR'
#!/usr/bin/env bash
# Leave every .gos-lock directory read-only, the way a lock that root created
# on the caller's behalf looks from the user shell that asked for it.
set -uo pipefail

"$GOS_TEST_REAL_MKDIR" "$@" || exit $?
for arg in "$@"; do
  case "$arg" in
    *.gos-lock) "$GOS_TEST_REAL_CHMOD" 555 "$arg" ;;
  esac
done
FAKE_MKDIR
  cat >"${case_dir}/bin/sudo" <<'FAKE_SUDO'
#!/usr/bin/env bash
# Stand in for root without ever invoking the real sudo: lift the write bit on
# whichever .gos-lock directory the command touches, run it, and restore the
# read-only mode if that directory is still there afterwards.
set -uo pipefail

printf '%s\n' "$*" >>"$GOS_TEST_SUDO_LOG"
lock=""
for arg in "$@"; do
  case "$arg" in
    *.gos-lock) lock="$arg" ;;
    *.gos-lock/*) lock="${arg%/*}" ;;
  esac
done
[ -z "$lock" ] || "$GOS_TEST_REAL_CHMOD" 755 "$lock"
set +e
"$@"
status=$?
set -e
if [ -n "$lock" ] && [ -d "$lock" ]; then
  "$GOS_TEST_REAL_CHMOD" 555 "$lock"
fi
exit "$status"
FAKE_SUDO
  chmod +x "${case_dir}/bin/mkdir" "${case_dir}/bin/sudo"
  GOS_TEST_STDERR_FILE="${case_dir}/stderr" run_gos "$case_dir" \
    env PATH="${case_dir}/bin:${fake_bin}:${original_path}" \
    GOS_TEST_REAL_MKDIR="$real_mkdir" \
    GOS_TEST_REAL_CHMOD="$real_chmod" \
    GOS_TEST_SUDO_LOG="${case_dir}/sudo.log" \
    bash "$script" prune --rollback
  [ "$status" -eq 0 ] || fail "prune --rollback failed on a root-owned lock: ${output}$(<"${case_dir}/stderr")"
  lock_stderr="$(<"${case_dir}/stderr")"
  assert_not_contains "$lock_stderr" "Permission denied" "root-owned lock pid stderr"
  assert_not_contains "$lock_stderr" "go.gos-lock/pid" "root-owned lock pid path in stderr"
  assert_not_contains "$output" "go.gos-lock/pid" "root-owned lock pid path in stdout"
  grep -q "tee ${case_dir}/go.gos-lock/pid" "${case_dir}/sudo.log" \
    || fail "the pid write did not fall back to sudo: $(<"${case_dir}/sudo.log")"
  [ ! -e "${case_dir}/go.gos-lock" ] || fail "the root-owned lock was not released"
  [ ! -d "${case_dir}/go.gos-rollback" ] || fail "prune --rollback kept the rollback installation"
  pass "a root-owned lock records its pid through sudo without leaking a redirection error"
fi

case_dir="${test_root}/rollback"
mkdir -p "$case_dir"
create_old_install "${case_dir}/go"
run_gos "$case_dir" bash "$script" install 1.21.6
[ "$status" -eq 0 ] || fail "install before rollback failed: ${output}"
[ -d "${case_dir}/go.gos-rollback" ] || fail "rollback snapshot was not saved"
run_gos "$case_dir" bash "$script" rollback --dry-run
[ "$status" -eq 0 ] || fail "rollback --dry-run failed: ${output}"
assert_contains "$output" "Would roll back to go1.20.0 from ${case_dir}/go.gos-rollback." "rollback dry-run target"
assert_contains "$output" "The active go1.21.6 would become the new rollback." "rollback dry-run swap"
[ "$(<"${case_dir}/go/VERSION_MARKER")" = "new-1.21.6" ] || fail "rollback --dry-run must not switch the install"
[ -d "${case_dir}/go.gos-rollback" ] || fail "rollback --dry-run must not consume the rollback"
mkdir -p "${case_dir}/go.gos-lock"
run_gos "$case_dir" bash "$script" rollback --dry-run
[ "$status" -eq 0 ] || fail "rollback --dry-run must not take or be blocked by the mutation lock: ${output}"
rmdir "${case_dir}/go.gos-lock"
run_gos "$case_dir" bash "$script" rollback --bogus
[ "$status" -ne 0 ] || fail "rollback should reject unknown flags"
assert_contains "$output" "unexpected argument for gos rollback: --bogus" "rollback unknown flag"
run_gos "$case_dir" bash "$script" rollback
[ "$status" -eq 0 ] || fail "rollback failed: ${output}"
[ "$(<"${case_dir}/go/VERSION_MARKER")" = "old" ] || fail "rollback did not restore previous install"
assert_contains "$output" "Rolled back! go version go1.20.0 darwin/arm64" "rollback output"
pass "rollback restores the previous Go installation"

case_dir="${test_root}/prune"
mkdir -p "$case_dir"
create_old_install "${case_dir}/go"
run_gos "$case_dir" bash "$script" install 1.21.6
[ "$status" -eq 0 ] || fail "prune setup install failed: ${output}"
[ -f "${case_dir}/cache/go1.21.6.darwin-arm64.tar.gz" ] || fail "prune setup did not cache archive"
[ -d "${case_dir}/go.gos-rollback" ] || fail "prune setup did not create rollback"
printf '{"fake":"feed"}\n' >"${case_dir}/cache/feed-all.json"
printf '{"fake":"feed"}\n' >"${case_dir}/cache/feed-default.json"
run_gos "$case_dir" bash "$script" prune --dry-run
[ "$status" -eq 0 ] || fail "prune --dry-run failed: ${output}"
assert_contains "$output" "Would remove 1 cached Go archive(s)" "dry-run previews archive removal"
assert_contains "$output" "Would remove 2 discovery feed cache file(s)" "dry-run previews feed cache removal"
[ -f "${case_dir}/cache/go1.21.6.darwin-arm64.tar.gz" ] || fail "dry-run must not delete cached archives"
[ -f "${case_dir}/cache/feed-all.json" ] || fail "dry-run must not delete the feed cache"
run_gos "$case_dir" bash "$script" prune --rollback --dry-run
[ "$status" -eq 0 ] || fail "prune --rollback --dry-run failed: ${output}"
assert_contains "$output" "Would remove rollback installation" "dry-run previews rollback removal"
[ -d "${case_dir}/go.gos-rollback" ] || fail "dry-run must not delete the rollback"
mkdir -p "${case_dir}/go.gos-lock"
run_gos "$case_dir" bash "$script" prune --rollback --dry-run
[ "$status" -eq 0 ] || fail "prune --dry-run must not take or be blocked by the mutation lock: ${output}"
rmdir "${case_dir}/go.gos-lock"
run_gos "$case_dir" bash "$script" prune
[ "$status" -eq 0 ] || fail "prune failed: ${output}"
assert_contains "$output" "Removed 1 cached Go archive(s)" "prune cache"
assert_contains "$output" "cached Go archive(s) (" "prune reports freed space"
assert_contains "$output" "Removed 2 discovery feed cache file(s)" "prune reclaims the feed cache"
[ ! -f "${case_dir}/cache/feed-all.json" ] || fail "prune left the all-versions feed cache behind"
[ ! -f "${case_dir}/cache/feed-default.json" ] || fail "prune left the default feed cache behind"
assert_contains "$output" "Rollback installation kept" "prune keeps rollback"
[ ! -f "${case_dir}/cache/go1.21.6.darwin-arm64.tar.gz" ] || fail "prune left cached archive"
[ -d "${case_dir}/go.gos-rollback" ] || fail "prune must not remove rollback by default"
run_gos "$case_dir" bash "$script" prune --rollback
[ "$status" -eq 0 ] || fail "prune --rollback failed: ${output}"
assert_contains "$output" "Removed rollback installation" "prune rollback"
[ ! -d "${case_dir}/go.gos-rollback" ] || fail "prune --rollback left rollback dir"
run_gos "$case_dir" bash "$script" prune --bogus
[ "$status" -ne 0 ] || fail "prune with unknown option should fail"
assert_contains "$output" "unknown option for gos prune" "prune unknown option"
pass "prune clears cached archives and removes the rollback only on request"

case_dir="${test_root}/prune-json"
mkdir -p "$case_dir"
create_old_install "${case_dir}/go"
run_gos "$case_dir" bash "$script" install 1.21.6
[ "$status" -eq 0 ] || fail "prune-json setup install failed: ${output}"
run_gos "$case_dir" bash "$script" prune --dry-run --json
[ "$status" -eq 0 ] || fail "prune --dry-run --json failed: ${output}"
assert_json "$output" "prune --dry-run --json"
assert_contains "$output" '"dry_run":true' "prune json dry-run flag"
assert_contains "$output" '"removed_archives":1' "prune json dry-run would-remove count"
assert_contains "$output" '"removed_feed_files":0' "prune json feed fields present"
run_gos "$case_dir" bash "$script" prune --json
[ "$status" -eq 0 ] || fail "prune --json failed: ${output}"
assert_json "$output" "prune --json"
assert_contains "$output" '"dry_run":false' "prune json real run flag"
assert_contains "$output" '"removed_archives":1' "prune json removed count"
assert_contains "$output" '"removed_bytes":' "prune json removed bytes"
assert_not_contains "$output" '"removed_bytes":0,' "prune json removed bytes counts freed space"
assert_contains "$output" '"rollback":"kept"' "prune json rollback kept"
run_gos "$case_dir" bash "$script" prune --rollback --json
[ "$status" -eq 0 ] || fail "prune --rollback --json failed: ${output}"
assert_json "$output" "prune --rollback --json"
assert_contains "$output" '"rollback":"removed"' "prune json rollback removed"
pass "prune supports machine-readable JSON output"

case_dir="${test_root}/rollback-missing"
run_gos "$case_dir" bash "$script" rollback
[ "$status" -ne 0 ] || fail "rollback without a snapshot should fail"
assert_contains "$output" "no rollback installation found" "rollback missing"
pass "rollback fails with a clear error when no snapshot exists"

# A rollback slot that is a dangling side-by-side link (its version was
# uninstalled) must read the same everywhere: status shows it as broken, not
# available, and rollback (and its dry run) explain it instead of "not found".
case_dir="${test_root}/rollback-dangling"
mkdir -p "$case_dir"
create_old_install "${case_dir}/go"
ln -s "${case_dir}/versions/go1.19.0" "${case_dir}/go.gos-rollback"
run_gos "$case_dir" bash "$script" status
[ "$status" -eq 0 ] || fail "status with a dangling rollback link failed: ${output}"
assert_contains "$output" "Rollback:     broken link -> ${case_dir}/versions/go1.19.0 (its version was uninstalled; clear with: gos prune --rollback)" "status human dangling rollback"
run_gos "$case_dir" bash "$script" status --json
assert_json "$output" "status --json dangling rollback"
assert_contains "$output" '"rollback_available":false,"rollback_version":null,"rollback_state":"broken"' "status json dangling rollback"
run_gos "$case_dir" bash "$script" rollback --dry-run
[ "$status" -ne 0 ] || fail "rollback --dry-run with a dangling link should fail"
assert_contains "$output" "points at ${case_dir}/versions/go1.19.0, which no longer exists" "rollback dry-run dangling link"
assert_contains "$output" "gos prune --rollback" "rollback dry-run dangling link hint"
run_gos "$case_dir" bash "$script" rollback
[ "$status" -ne 0 ] || fail "rollback with a dangling link should fail"
assert_contains "$output" "which no longer exists" "rollback dangling link"
[ "$(<"${case_dir}/go/VERSION_MARKER")" = "old" ] || fail "rollback with a dangling link must leave the active install alone"
[ -L "${case_dir}/go.gos-rollback" ] || fail "rollback with a dangling link must not remove the link itself"
run_gos "$case_dir" bash "$script" status --json
assert_contains "$output" '"rollback_state":"broken"' "status json dangling rollback after refusal"
pass "a dangling rollback link is reported consistently by status and rollback"

case_dir="${test_root}/roll-forward"
mkdir -p "$case_dir"
create_old_install "${case_dir}/go"
run_gos "$case_dir" bash "$script" install 1.21.6
[ "$status" -eq 0 ] || fail "roll-forward setup install failed: ${output}"
run_gos "$case_dir" bash "$script" rollback
[ "$status" -eq 0 ] || fail "first rollback failed: ${output}"
[ "$(<"${case_dir}/go/VERSION_MARKER")" = "old" ] || fail "first rollback did not restore previous install"
run_gos "$case_dir" bash "$script" rollback
[ "$status" -eq 0 ] || fail "second rollback failed: ${output}"
[ "$(<"${case_dir}/go/VERSION_MARKER")" = "new-1.21.6" ] || fail "second rollback did not roll forward"
pass "rollback twice rolls forward to the displaced installation"

case_dir="${test_root}/rollback-validation"
mkdir -p "$case_dir"
create_old_install "${case_dir}/go"
run_gos "$case_dir" bash "$script" install 1.21.6
[ "$status" -eq 0 ] || fail "rollback-validation setup install failed: ${output}"
cat >"${case_dir}/go.gos-rollback/bin/go" <<'BROKEN_GO'
#!/usr/bin/env bash
echo "go: exec format error" >&2
exit 1
BROKEN_GO
chmod +x "${case_dir}/go.gos-rollback/bin/go"
run_gos "$case_dir" bash "$script" rollback
[ "$status" -ne 0 ] || fail "rollback to a broken installation should fail"
assert_contains "$output" "rollback Go failed validation" "rollback validation error"
[ "$(<"${case_dir}/go/VERSION_MARKER")" = "new-1.21.6" ] || fail "failed rollback did not restore the current installation"
pass "a broken rollback snapshot fails validation and restores the current install"

# Shared GOS_VERSIONS_DIR locking across distinct GOS_INSTALL_DIR activation roots.
shared_symlink_probe="${test_root}/shared-symlink-probe"
if ln -s "$script" "$shared_symlink_probe" 2>/dev/null && [ -L "$shared_symlink_probe" ]; then
  rm -f "$shared_symlink_probe"

  # 1. Contention between two roots (go-a and go-b) sharing GOS_VERSIONS_DIR:
  # mutating commands from go-b fail fast with exit 5 without stranding go-b.gos-lock.
  case_dir="${test_root}/shared-versions-contention"
  versions_dir="${case_dir}/shared/versions"
  root_a="${case_dir}/roots/go-a"
  root_b="${case_dir}/roots/go-b"
  mkdir -p "$(dirname "$root_a")" "$(dirname "$root_b")" "$versions_dir"
  create_old_install "${versions_dir}/go1.20.0" 1.20.0
  create_old_install "${versions_dir}/go1.21.6" 1.21.6
  ln -s "${versions_dir}/go1.20.0" "$root_a"
  ln -s "${versions_dir}/go1.20.0" "$root_b"
  ln -s "${versions_dir}/go1.21.6" "${root_b}.gos-rollback"

  mkdir -p "${versions_dir}/.gos-lock"
  printf '%s\n' "$$" >"${versions_dir}/.gos-lock/pid"

  for cmd_args in "install 1.21.6" "use 1.21.6" "uninstall 1.21.6" "rollback" "prune --rollback"; do
    # shellcheck disable=SC2086 # Intentional word splitting for subcommand arguments.
    GOS_TEST_INSTALL_DIR="$root_b" GOS_TEST_VERSIONS_DIR="$versions_dir" \
      run_gos "$case_dir" bash "$script" $cmd_args
    assert_status 5 "$status" "shared versions lock blocks ${cmd_args}" "$output"
    assert_contains "$output" "another gos operation is running" "shared versions lock message (${cmd_args})"
    assert_contains "$output" "${versions_dir}/.gos-lock" "shared versions lock path (${cmd_args})"
    [ ! -e "${root_b}.gos-lock" ] || fail "blocked ${cmd_args} left ${root_b}.gos-lock orphaned"
  done

  GOS_TEST_INSTALL_DIR="$root_b" GOS_TEST_VERSIONS_DIR="$versions_dir" \
    GOS_TEST_STDERR_FILE="${case_dir}/json-lock-stderr" \
    run_gos "$case_dir" bash "$script" prune --rollback --json
  assert_status 5 "$status" "shared versions lock JSON exit code" "$output"
  assert_json "$output" "shared versions lock JSON error"
  assert_contains "$output" '"code":"lock"' "shared versions lock JSON code"
  [ ! -e "${root_b}.gos-lock" ] || fail "blocked JSON prune left ${root_b}.gos-lock orphaned"

  # Dry runs must stay unblocked even while the shared versions lock is held.
  GOS_TEST_INSTALL_DIR="$root_b" GOS_TEST_VERSIONS_DIR="$versions_dir" \
    run_gos "$case_dir" bash "$script" rollback --dry-run
  assert_status 0 "$status" "rollback --dry-run ignores shared versions lock" "$output"
  GOS_TEST_INSTALL_DIR="$root_b" GOS_TEST_VERSIONS_DIR="$versions_dir" \
    run_gos "$case_dir" bash "$script" prune --rollback --dry-run
  assert_status 0 "$status" "prune --rollback --dry-run ignores shared versions lock" "$output"

  # A symlinked path to the same tree shares its lock.
  linked_versions="${case_dir}/linked-versions"
  ln -s "$versions_dir" "$linked_versions"
  GOS_TEST_INSTALL_DIR="$root_a" GOS_TEST_VERSIONS_DIR="$linked_versions" \
    run_gos "$case_dir" bash "$script" install 1.21.6
  assert_status 5 "$status" "symlinked versions dir shares the versions lock" "$output"
  [ ! -e "${root_a}.gos-lock" ] || fail "blocked symlinked install left ${root_a}.gos-lock orphaned"

  # The in-tree lock is never listed as an installed version.
  GOS_TEST_INSTALL_DIR="$root_b" GOS_TEST_VERSIONS_DIR="$versions_dir" \
    run_gos "$case_dir" bash "$script" list --installed --json
  assert_status 0 "$status" "list --installed --json with versions lock held" "$output"
  assert_not_contains "$output" ".gos-lock" "list --installed ignores the versions lock"
  rm -rf "${versions_dir}/.gos-lock"
  pass "shared GOS_VERSIONS_DIR lock serializes mutating commands across distinct roots without stranding install locks"

  # 2. Stale shared versions lock: exit 5 naming the lock, separate lock and
  # versions_lock fields in status --json, both locks shown in status text,
  # and versions-lock warn check in doctor --json.
  mkdir -p "${versions_dir}/.gos-lock"
  printf '99999999\n' >"${versions_dir}/.gos-lock/pid"
  GOS_TEST_INSTALL_DIR="$root_b" GOS_TEST_VERSIONS_DIR="$versions_dir" \
    run_gos "$case_dir" bash "$script" install 1.21.6
  assert_status 5 "$status" "stale shared versions lock blocks install" "$output"
  assert_contains "$output" "stale gos lock found at ${versions_dir}/.gos-lock" "stale shared versions lock error"
  [ ! -e "${root_b}.gos-lock" ] || fail "stale shared versions lock left ${root_b}.gos-lock behind"

  mkdir -p "${root_b}.gos-lock"
  printf '%s\n' "$$" >"${root_b}.gos-lock/pid"

  GOS_TEST_INSTALL_DIR="$root_b" GOS_TEST_VERSIONS_DIR="$versions_dir" \
    GOS_TEST_STDERR_FILE="${case_dir}/status-stderr" \
    run_gos "$case_dir" bash "$script" status --json
  assert_status 0 "$status" "status --json with held install + stale versions lock" "$output"
  assert_json "$output" "status --json held install + stale versions lock"
  assert_contains "$output" "\"lock\":{\"state\":\"held\",\"pid\":$$}" "status --json lock is the install lock"
  assert_contains "$output" '"versions_lock":{"state":"stale","pid":99999999}' "status --json reports the versions lock separately"

  GOS_TEST_INSTALL_DIR="$root_b" GOS_TEST_VERSIONS_DIR="$versions_dir" \
    run_gos "$case_dir" bash "$script" status
  assert_status 0 "$status" "status text with both locks" "$output"
  assert_contains "$output" "Lock:         held by PID $$" "status text shows install lock"
  assert_contains "$output" "Versions lock: stale (remove with: rm -rf \"${versions_dir}/.gos-lock\")" "status text shows versions lock"

  GOS_TEST_INSTALL_DIR="$root_b" GOS_TEST_VERSIONS_DIR="$versions_dir" \
    GOS_TEST_STDERR_FILE="${case_dir}/doctor-stderr" \
    run_gos "$case_dir" bash "$script" doctor --json
  assert_json "$output" "doctor --json versions-lock warn"
  assert_contains "$output" '"name":"versions-lock","status":"warn"' "doctor --json emits versions-lock warn"
  assert_contains "$output" "${versions_dir}/.gos-lock" "doctor --json fix names versions lock"

  rm -rf "${root_b}.gos-lock" "${versions_dir}/.gos-lock"
  pass "stale shared versions lock blocks mutations and is surfaced by status and doctor with stale > held precedence"

  # A read-only, pre-populated shared tree with no usable sudo: switching to an
  # installed version skips the versions lock; installing into it still needs it.
  case_dir="${test_root}/shared-versions-readonly"
  versions_dir="${case_dir}/shared/versions"
  root_b="${case_dir}/roots/go-b"
  mkdir -p "$(dirname "$root_b")" "$versions_dir" "${case_dir}/bin"
  if readonly_bit_enforced "$versions_dir"; then
    create_old_install "${versions_dir}/go1.21.6" 1.21.6
    create_old_install "${versions_dir}/go1.21.6.gos-backup.123" 1.21.6
    # prune --rollback only removes a backup whose version tree looks complete.
    mkdir -p "${versions_dir}/go1.21.6/src" "${versions_dir}/go1.21.6/pkg"
    printf 'go1.21.6\n' >"${versions_dir}/go1.21.6/VERSION"
    printf '#!/usr/bin/env bash\necho "sudo: a password is required" >&2\nexit 1\n' >"${case_dir}/bin/sudo"
    chmod +x "${case_dir}/bin/sudo"
    chmod 555 "$versions_dir"
    GOS_TEST_INSTALL_DIR="$root_b" GOS_TEST_VERSIONS_DIR="$versions_dir" \
      run_gos "$case_dir" env PATH="${case_dir}/bin:${fake_bin}:${original_path}" bash "$script" use 1.21.6
    use_status="$status" use_output="$output"
    ln -s "${versions_dir}/go1.21.6" "${root_b}.gos-rollback"
    for cmd_args in "install 1.22.0" "uninstall 1.20.0" "prune --rollback"; do
      # shellcheck disable=SC2086 # Intentional word splitting for subcommand arguments.
      GOS_TEST_INSTALL_DIR="$root_b" GOS_TEST_VERSIONS_DIR="$versions_dir" \
        run_gos "$case_dir" env PATH="${case_dir}/bin:${fake_bin}:${original_path}" bash "$script" $cmd_args
      assert_nonzero_status "$status" "${cmd_args} in a read-only shared tree without sudo" "$output"
      assert_contains "$output" "could not create gos lock at ${versions_dir}/.gos-lock" "${cmd_args} still takes the versions lock"
      [ ! -e "${root_b}.gos-lock" ] || fail "failed read-only ${cmd_args} left ${root_b}.gos-lock behind"
    done
    chmod 755 "$versions_dir"
    assert_status 0 "$use_status" "use of an installed version in a read-only shared tree" "$use_output"
    [ "$(readlink "$root_b")" = "${versions_dir}/go1.21.6" ] || fail "use did not activate the read-only tree's go1.21.6"
    [ -L "${root_b}.gos-rollback" ] || fail "prune --rollback removed the rollback before failing on the versions lock"
    pass "a read-only shared tree allows switching without the versions lock; tree writers still take it"

    # A missing tree under a read-only parent: commands that write nothing into
    # the tree neither create it nor ask for sudo.
    missing_versions="${case_dir}/ro-parent/versions"
    mkdir -p "$(dirname "$missing_versions")"
    chmod 555 "$(dirname "$missing_versions")"
    GOS_TEST_INSTALL_DIR="$root_b" GOS_TEST_VERSIONS_DIR="$missing_versions" \
      run_gos "$case_dir" env PATH="${case_dir}/bin:${fake_bin}:${original_path}" bash "$script" prune --rollback
    prune_status="$status" prune_output="$output"
    GOS_TEST_INSTALL_DIR="$root_b" GOS_TEST_VERSIONS_DIR="$missing_versions" \
      run_gos "$case_dir" env PATH="${case_dir}/bin:${fake_bin}:${original_path}" bash "$script" uninstall 1.21.6
    chmod 755 "$(dirname "$missing_versions")"
    assert_status 0 "$prune_status" "prune --rollback with a missing versions tree" "$prune_output"
    assert_not_contains "$output" "gos lock" "uninstall with a missing versions tree skips the versions lock"
    [ ! -e "$missing_versions" ] || fail "a command that writes nothing created the missing versions tree"
    pass "a missing versions tree is left alone by commands that do not install"

    # Root A finishes go1.20.0 while root B waits for the tree lock (the sudo
    # stub installs it just before creating the lock): B must reuse it.
    create_old_install "${case_dir}/staged/go1.20.0" 1.20.0
    cat >"${case_dir}/bin/sudo" <<'RACE_SUDO'
#!/usr/bin/env bash
chmod u+w "$GOS_TEST_RO_TREE"
last_arg=""
for arg in "$@"; do
  last_arg="$arg"
done
if [ "${1:-}" = mkdir ] && [ "$last_arg" = "${GOS_TEST_RO_TREE}/.gos-lock" ] && [ ! -e "${GOS_TEST_RO_TREE}/go1.20.0" ]; then
  cp -R "$GOS_TEST_STAGED" "${GOS_TEST_RO_TREE}/go1.20.0"
fi
"$@"
status=$?
chmod u-w "$GOS_TEST_RO_TREE"
exit "$status"
RACE_SUDO
    chmod 555 "$versions_dir"
    GOS_TEST_INSTALL_DIR="$root_b" GOS_TEST_VERSIONS_DIR="$versions_dir" \
      run_gos "$case_dir" env PATH="${case_dir}/bin:${fake_bin}:${original_path}" \
      GOS_TEST_RO_TREE="$versions_dir" GOS_TEST_STAGED="${case_dir}/staged/go1.20.0" \
      bash "$script" install 1.20.0
    chmod 755 "$versions_dir"
    assert_status 0 "$status" "install after another root finished the same version" "$output"
    assert_contains "$output" "Using installed go1.20.0" "install rechecks the tree under the versions lock"
    assert_not_contains "$output" "Downloading" "install does not download a version installed meanwhile"
    [ ! -e "${versions_dir}/.gos-lock" ] || fail "recheck install left the versions lock behind"
    pass "an install rechecks the tree once it holds the versions lock"

    # Root A starts a replacement (lock + backup) after root B's prune decided
    # the tree needed no lock: B must leave that backup alone. The fake rm
    # stages A's work when prune deletes the cached archive.
    race_dir="${case_dir}/race"
    race_versions="${race_dir}/versions"
    mkdir -p "$race_versions" "${race_dir}/bin" "${race_dir}/cache"
    create_old_install "${race_versions}/go1.21.6" 1.21.6
    mkdir -p "${race_versions}/go1.21.6/src" "${race_versions}/go1.21.6/pkg"
    printf 'go1.21.6\n' >"${race_versions}/go1.21.6/VERSION"
    : >"${race_dir}/cache/go1.19.0.darwin-arm64.tar.gz"
    cat >"${race_dir}/bin/rm" <<'RACE_RM'
#!/usr/bin/env bash
case "${2:-}" in
  *.tar.gz)
    chmod u+w "$GOS_TEST_RO_TREE"
    mkdir "${GOS_TEST_RO_TREE}/.gos-lock" && printf '%s\n' "$GOS_TEST_HOLDER_PID" >"${GOS_TEST_RO_TREE}/.gos-lock/pid"
    cp -R "${GOS_TEST_RO_TREE}/go1.21.6" "${GOS_TEST_RO_TREE}/go1.21.6.gos-backup.999"
    chmod u-w "$GOS_TEST_RO_TREE"
    ;;
esac
exec /bin/rm "$@"
RACE_RM
    cat >"${race_dir}/bin/sudo" <<'LIFT_SUDO'
#!/usr/bin/env bash
chmod u+w "$GOS_TEST_RO_TREE"
"$@"
status=$?
chmod u-w "$GOS_TEST_RO_TREE"
exit "$status"
LIFT_SUDO
    chmod +x "${race_dir}/bin/rm" "${race_dir}/bin/sudo"
    chmod 555 "$race_versions"
    GOS_TEST_INSTALL_DIR="$root_b" GOS_TEST_VERSIONS_DIR="$race_versions" GOS_TEST_CACHE_DIR="${race_dir}/cache" \
      run_gos "$race_dir" env PATH="${race_dir}/bin:${fake_bin}:${original_path}" \
      GOS_TEST_RO_TREE="$race_versions" GOS_TEST_HOLDER_PID="$$" \
      bash "$script" prune --rollback
    chmod 755 "$race_versions"
    assert_status 0 "$status" "prune --rollback racing another root's replacement" "$output"
    [ -d "${race_versions}/go1.21.6.gos-backup.999" ] || fail "prune removed a backup another gos created under its versions lock"
    assert_contains "$output" "Keeping orphaned backup at ${race_versions}/go1.21.6.gos-backup.999" "prune explains the kept backup"
    rm -rf "${race_versions}/.gos-lock" "${race_versions}/go1.21.6.gos-backup.999"

    # Without residue or a usable sudo, the read-only tree still allows prune.
    printf '#!/usr/bin/env bash\nexit 1\n' >"${race_dir}/bin/sudo"
    chmod 555 "$race_versions"
    GOS_TEST_INSTALL_DIR="$root_b" GOS_TEST_VERSIONS_DIR="$race_versions" GOS_TEST_CACHE_DIR="${race_dir}/cache" \
      run_gos "$race_dir" env PATH="${race_dir}/bin:${fake_bin}:${original_path}" bash "$script" prune --rollback
    chmod 755 "$race_versions"
    assert_status 0 "$status" "prune --rollback in a clean read-only tree without sudo" "$output"
    pass "prune --rollback never removes tree residue it did not list under the versions lock"
  else
    skip_assertion "read-only shared tree case skipped: the read-only bit is not enforced here"
  fi

  # 3. gos run / gos each installing a missing version in shared GOS_VERSIONS_DIR
  # respect the versions lock and release both locks before exec/completion.
  case_dir="${test_root}/shared-versions-run-each"
  versions_dir="${case_dir}/shared/versions"
  root_b="${case_dir}/roots/go-b"
  mkdir -p "$(dirname "$root_b")" "$versions_dir"
  mkdir -p "${versions_dir}/.gos-lock"
  printf '%s\n' "$$" >"${versions_dir}/.gos-lock/pid"
  GOS_TEST_INSTALL_DIR="$root_b" GOS_TEST_VERSIONS_DIR="$versions_dir" \
    run_gos "$case_dir" bash "$script" run 1.21.6 -- true
  assert_status 5 "$status" "gos run blocked by shared versions lock" "$output"
  [ ! -e "${root_b}.gos-lock" ] || fail "blocked gos run left install lock behind"
  rm -rf "${versions_dir}/.gos-lock"

  GOS_TEST_INSTALL_DIR="$root_b" GOS_TEST_VERSIONS_DIR="$versions_dir" \
    run_gos "$case_dir" bash "$script" run 1.21.6 -- bash -c 'test ! -e "$1" && test ! -e "$2"' _ "${root_b}.gos-lock" "${versions_dir}/.gos-lock"
  assert_status 0 "$status" "gos run installs and releases both locks before exec" "$output"
  [ -x "${versions_dir}/go1.21.6/bin/go" ] || fail "gos run did not install go1.21.6"
  [ ! -e "${root_b}.gos-lock" ] || fail "gos run left install lock behind"
  [ ! -e "${versions_dir}/.gos-lock" ] || fail "gos run left versions lock behind"

  GOS_TEST_INSTALL_DIR="$root_b" GOS_TEST_VERSIONS_DIR="$versions_dir" \
    run_gos "$case_dir" bash "$script" each 1.21.6 -- true
  assert_status 0 "$status" "gos each succeeds with shared versions dir" "$output"
  [ ! -e "${root_b}.gos-lock" ] || fail "gos each left install lock behind"
  [ ! -e "${versions_dir}/.gos-lock" ] || fail "gos each left versions lock behind"
  pass "gos run and gos each acquire and release both locks around auto-installs"

  # 4. TERM during install in shared GOS_VERSIONS_DIR releases both locks.
  case_dir="${test_root}/shared-versions-term"
  versions_dir="${case_dir}/shared/versions"
  root_b="${case_dir}/roots/go-b"
  mkdir -p "$(dirname "$root_b")" "$versions_dir" "${case_dir}/bin"
  cat >"${case_dir}/bin/tar" <<'TERM_TAR'
#!/usr/bin/env bash
set -euo pipefail
case "${1:-}" in
  -t*) exec "$GOS_TEST_ORIG_TAR" "$@" ;;
esac
# Confirm both locks exist at extraction time, then terminate gos.
[ -d "${GOS_INSTALL_DIR}.gos-lock" ] || exit 91
[ -d "${GOS_VERSIONS_DIR}/.gos-lock" ] || exit 92
kill -TERM "$(cat "${GOS_VERSIONS_DIR}/.gos-lock/pid")"
sleep 1
exit 0
TERM_TAR
  chmod +x "${case_dir}/bin/tar"
  GOS_TEST_INSTALL_DIR="$root_b" GOS_TEST_VERSIONS_DIR="$versions_dir" \
    run_gos "$case_dir" env PATH="${case_dir}/bin:${fake_bin}:${original_path}" \
    GOS_TEST_ORIG_TAR="${fake_bin}/tar" \
    bash "$script" install 1.21.6
  assert_status 143 "$status" "TERM during shared versions install" "$output"
  [ ! -e "${root_b}.gos-lock" ] || fail "TERM left install lock behind"
  [ ! -e "${versions_dir}/.gos-lock" ] || fail "TERM left versions lock behind"
  pass "TERM during install in shared GOS_VERSIONS_DIR releases both locks"

  # 5. self-uninstall --all when GOS_INSTALL_DIR parent is absent still respects
  # GOS_VERSIONS_DIR/.gos-lock and never creates the missing install parent.
  case_dir="${test_root}/shared-versions-self-uninstall"
  versions_dir="${case_dir}/shared/versions"
  missing_parent="${case_dir}/missing-parent"
  root_missing="${missing_parent}/go"
  mkdir -p "$versions_dir" "${case_dir}/bin"
  create_old_install "${versions_dir}/go1.21.6" 1.21.6
  cp "$script" "${case_dir}/bin/gos"
  chmod +x "${case_dir}/bin/gos"

  mkdir -p "${versions_dir}/.gos-lock"
  printf '%s\n' "$$" >"${versions_dir}/.gos-lock/pid"
  GOS_TEST_INSTALL_DIR="$root_missing" GOS_TEST_VERSIONS_DIR="$versions_dir" \
    run_gos "$case_dir" bash "${case_dir}/bin/gos" self-uninstall --all
  assert_status 5 "$status" "self-uninstall --all blocked by shared versions lock" "$output"
  assert_contains "$output" "${versions_dir}/.gos-lock" "self-uninstall --all names versions lock"
  [ ! -e "$missing_parent" ] || fail "blocked self-uninstall --all created missing install parent"
  [ -d "${versions_dir}/go1.21.6" ] || fail "blocked self-uninstall --all deleted installed version"
  rm -rf "${versions_dir}/.gos-lock"

  GOS_TEST_INSTALL_DIR="$root_missing" GOS_TEST_VERSIONS_DIR="$versions_dir" \
    run_gos "$case_dir" bash "${case_dir}/bin/gos" self-uninstall --all
  assert_status 0 "$status" "self-uninstall --all removes shared versions without creating install parent" "$output"
  [ ! -e "$missing_parent" ] || fail "self-uninstall --all created missing install parent"
  [ ! -e "$versions_dir" ] || fail "self-uninstall --all did not remove empty versions dir"
  [ ! -e "${versions_dir}/.gos-lock" ] || fail "self-uninstall --all left versions lock behind"
  pass "self-uninstall --all locks shared GOS_VERSIONS_DIR without creating an absent install parent"

  # 6. GOS_LOCK_WAIT validation, bounded wait across parallel roots, timeout,
  # and immediate fail-fast on stale/foreign-host locks.
  case_dir="${test_root}/lock-wait"
  versions_dir="${case_dir}/shared/versions"
  root_b="${case_dir}/roots/go-b"
  mkdir -p "$(dirname "$root_b")" "$versions_dir"

  GOS_TEST_INSTALL_DIR="$root_b" GOS_TEST_VERSIONS_DIR="$versions_dir" \
    GOS_LOCK_WAIT=bogus run_gos "$case_dir" bash "$script" install 1.21.6
  assert_status 2 "$status" "invalid GOS_LOCK_WAIT rejected with exit 2" "$output"
  assert_contains "$output" "GOS_LOCK_WAIT='bogus' must be a non-negative integer number of seconds." "invalid GOS_LOCK_WAIT message"

  GOS_TEST_INSTALL_DIR="$root_b" GOS_TEST_VERSIONS_DIR="$versions_dir" \
    GOS_TEST_STDERR_FILE="${case_dir}/doctor-wait-bad-stderr" \
    GOS_LOCK_WAIT=-5 run_gos "$case_dir" bash "$script" doctor --json
  assert_contains "$output" '"name":"lock-wait","status":"problem"' "doctor flags invalid GOS_LOCK_WAIT"

  GOS_TEST_INSTALL_DIR="$root_b" GOS_TEST_VERSIONS_DIR="$versions_dir" \
    GOS_TEST_STDERR_FILE="${case_dir}/doctor-wait-ok-stderr" \
    GOS_LOCK_WAIT=5 run_gos "$case_dir" bash "$script" doctor --json
  assert_contains "$output" '"name":"lock-wait","status":"ok"' "doctor accepts valid GOS_LOCK_WAIT"

  # Held lock released while waiting succeeds instead of exit 5; a leading zero
  # must not be read as octal.
  mkdir -p "${versions_dir}/.gos-lock"
  printf '%s\n' "$$" >"${versions_dir}/.gos-lock/pid"
  (
    sleep 0.6
    rm -rf "${versions_dir}/.gos-lock"
  ) &
  wait_releaser=$!
  GOS_TEST_INSTALL_DIR="$root_b" GOS_TEST_VERSIONS_DIR="$versions_dir" \
    GOS_LOCK_WAIT=08 run_gos "$case_dir" bash "$script" install 1.21.6
  wait "$wait_releaser" || true
  assert_status 0 "$status" "GOS_LOCK_WAIT succeeds once held lock clears" "$output"
  assert_contains "$output" "Waiting up to 8s for gos lock at ${versions_dir}/.gos-lock" "wait progress on stderr"
  [ -x "${versions_dir}/go1.21.6/bin/go" ] || fail "waited install did not install go1.21.6"
  [ ! -e "${root_b}.gos-lock" ] || fail "waited install left install lock behind"
  [ ! -e "${versions_dir}/.gos-lock" ] || fail "waited install left versions lock behind"

  # Held lock that does not clear before GOS_LOCK_WAIT expires exits 5 cleanly.
  mkdir -p "${versions_dir}/.gos-lock"
  printf '%s\n' "$$" >"${versions_dir}/.gos-lock/pid"
  GOS_TEST_INSTALL_DIR="$root_b" GOS_TEST_VERSIONS_DIR="$versions_dir" \
    GOS_LOCK_WAIT=1 run_gos "$case_dir" bash "$script" install 1.21.6
  assert_status 5 "$status" "GOS_LOCK_WAIT times out with exit 5" "$output"
  [ ! -e "${root_b}.gos-lock" ] || fail "timed-out GOS_LOCK_WAIT left install lock behind"
  rm -rf "${versions_dir}/.gos-lock"

  # Stale and foreign-host locks always fail fast even with a large GOS_LOCK_WAIT.
  mkdir -p "${versions_dir}/.gos-lock"
  printf '99999999\n' >"${versions_dir}/.gos-lock/pid"
  GOS_TEST_INSTALL_DIR="$root_b" GOS_TEST_VERSIONS_DIR="$versions_dir" \
    GOS_LOCK_WAIT=30 run_gos "$case_dir" bash "$script" install 1.21.6
  assert_status 5 "$status" "stale lock fails fast under GOS_LOCK_WAIT" "$output"
  assert_not_contains "$output" "Waiting up to" "stale lock must not wait"
  assert_contains "$output" "stale gos lock found" "stale lock error"

  printf 'other-container.example\n' >"${versions_dir}/.gos-lock/host"
  GOS_TEST_INSTALL_DIR="$root_b" GOS_TEST_VERSIONS_DIR="$versions_dir" \
    GOS_LOCK_WAIT=30 run_gos "$case_dir" bash "$script" install 1.21.6
  assert_status 5 "$status" "foreign-host lock fails fast under GOS_LOCK_WAIT" "$output"
  assert_not_contains "$output" "Waiting up to" "foreign-host lock must not wait"
  assert_contains "$output" "other-container.example" "foreign-host lock names host"
  assert_not_contains "$output" "rm -rf" "foreign-host lock error must not suggest blind rm -rf"

  GOS_TEST_INSTALL_DIR="$root_b" GOS_TEST_VERSIONS_DIR="$versions_dir" \
    run_gos "$case_dir" bash "$script" status
  assert_status 0 "$status" "status text with foreign-host lock" "$output"
  assert_contains "$output" "Versions lock: unknown (host other-container.example, PID 99999999" "status text reports unknown host"
  assert_not_contains "$output" "rm -rf" "status text must not suggest rm -rf on foreign-host lock"

  GOS_TEST_INSTALL_DIR="$root_b" GOS_TEST_VERSIONS_DIR="$versions_dir" \
    GOS_TEST_STDERR_FILE="${case_dir}/doctor-unknown-stderr" \
    run_gos "$case_dir" bash "$script" doctor --json
  assert_contains "$output" '"name":"versions-lock","status":"warn"' "doctor warns on foreign-host versions lock"
  assert_contains "$output" "other-container.example" "doctor names foreign host"
  assert_not_contains "$output" "rm -rf" "doctor must not suggest rm -rf on foreign-host lock"
  rm -rf "${versions_dir}/.gos-lock"
  pass "GOS_LOCK_WAIT waits on locally held locks and fails fast on stale or foreign-host locks"

  # 7. Ownership check on release: _gos_release_lock must not delete a lock
  # whose pid/host now belongs to another process.
  case_dir="${test_root}/lock-release-ownership"
  versions_dir="${case_dir}/shared/versions"
  root_b="${case_dir}/roots/go-b"
  mkdir -p "$(dirname "$root_b")" "$versions_dir" "${case_dir}/bin"
  cat >"${case_dir}/bin/tar" <<'STEAL_TAR'
#!/usr/bin/env bash
set -euo pipefail
case "${1:-}" in
  -t*) exec "$GOS_TEST_ORIG_TAR" "$@" ;;
esac
# Simulate a manual lock deletion followed by another process acquiring both locks.
[ -f "${GOS_INSTALL_DIR}.gos-lock/host" ] || exit 93
[ -f "${GOS_VERSIONS_DIR}/.gos-lock/host" ] || exit 94
printf '99999\n' >"${GOS_INSTALL_DIR}.gos-lock/pid"
printf '99999\n' >"${GOS_VERSIONS_DIR}/.gos-lock/pid"
exit 1
STEAL_TAR
  chmod +x "${case_dir}/bin/tar"
  GOS_TEST_INSTALL_DIR="$root_b" GOS_TEST_VERSIONS_DIR="$versions_dir" \
    run_gos "$case_dir" env PATH="${case_dir}/bin:${fake_bin}:${original_path}" \
    GOS_TEST_ORIG_TAR="${fake_bin}/tar" \
    bash "$script" install 1.21.6
  assert_nonzero_status "$status" "ownership release check simulated failure" "$output"
  [ -d "${root_b}.gos-lock" ] && [ "$(cat "${root_b}.gos-lock/pid")" = "99999" ] \
    || fail "_gos_release_lock deleted another process's install lock"
  [ -d "${versions_dir}/.gos-lock" ] && [ "$(cat "${versions_dir}/.gos-lock/pid")" = "99999" ] \
    || fail "_gos_release_lock deleted another process's versions lock"
  rm -rf "${root_b}.gos-lock" "${versions_dir}/.gos-lock"
  pass "_gos_release_lock verifies lock ownership and never deletes another process's lock"

  # 8. Read-only switch race: if a concurrent privileged removal deletes the
  # target of an unlocked switch mid-activation, use and rollback exit 1 instead
  # of silently returning 0 with a dangling symlink.
  case_dir="${test_root}/readonly-switch-race"
  versions_dir="${case_dir}/shared/versions"
  root_b="${case_dir}/roots/go-b"
  mkdir -p "$(dirname "$root_b")" "$versions_dir" "${case_dir}/bin" "${case_dir}/probe"
  if ! readonly_bit_enforced "${case_dir}/probe"; then
    skip_assertion "read-only switch race case skipped: this filesystem does not enforce the read-only bit"
  else
    create_old_install "${versions_dir}/go1.20.0" 1.20.0
    create_old_install "${versions_dir}/go1.21.6" 1.21.6
    ln -s "${versions_dir}/go1.20.0" "$root_b"

    # After _gos_check_go_version passes, saving *.gos-rollback triggers this mv
    # shim, which removes the switched-to version tree as a privileged writer.
    cat >"${case_dir}/bin/mv" <<'RACE_MV'
#!/usr/bin/env bash
set -euo pipefail
target="${2:-}"
case "$target" in
  *.gos-rollback)
    if [ -n "${GOS_TEST_RACE_REMOVE_DIR:-}" ] && [ -d "$GOS_TEST_RACE_REMOVE_DIR" ]; then
      "$GOS_TEST_REAL_CHMOD" 755 "$GOS_TEST_RACE_VERSIONS_DIR"
      rm -rf "$GOS_TEST_RACE_REMOVE_DIR"
      "$GOS_TEST_REAL_CHMOD" 555 "$GOS_TEST_RACE_VERSIONS_DIR"
    fi
    ;;
esac
exec "$GOS_TEST_REAL_MV" "$@"
RACE_MV
    chmod +x "${case_dir}/bin/mv"
    chmod 555 "$versions_dir"

    GOS_TEST_INSTALL_DIR="$root_b" GOS_TEST_VERSIONS_DIR="$versions_dir" \
      run_gos "$case_dir" env PATH="${case_dir}/bin:${fake_bin}:${original_path}" \
      GOS_TEST_REAL_MV="$real_mv" \
      GOS_TEST_REAL_CHMOD="$real_chmod" \
      GOS_TEST_RACE_VERSIONS_DIR="$versions_dir" \
      GOS_TEST_RACE_REMOVE_DIR="${versions_dir}/go1.21.6" \
      bash "$script" use 1.21.6
    chmod 755 "$versions_dir"
    assert_status 1 "$status" "read-only use detects vanished target" "$output"
    assert_contains "$output" "disappeared or became incomplete during activation" "read-only use vanished target error"
    assert_contains "$output" "Restore the previous Go installation with: gos rollback" "read-only use rollback hint"

    # Same check for gos rollback against a read-only versions tree.
    create_old_install "${versions_dir}/go1.21.6" 1.21.6
    rm -f "$root_b" "${root_b}.gos-rollback"
    ln -s "${versions_dir}/go1.21.6" "$root_b"
    ln -s "${versions_dir}/go1.20.0" "${root_b}.gos-rollback"
    chmod 555 "$versions_dir"

    GOS_TEST_INSTALL_DIR="$root_b" GOS_TEST_VERSIONS_DIR="$versions_dir" \
      run_gos "$case_dir" env PATH="${case_dir}/bin:${fake_bin}:${original_path}" \
      GOS_TEST_REAL_MV="$real_mv" \
      GOS_TEST_REAL_CHMOD="$real_chmod" \
      GOS_TEST_RACE_VERSIONS_DIR="$versions_dir" \
      GOS_TEST_RACE_REMOVE_DIR="${versions_dir}/go1.20.0" \
      bash "$script" rollback
    chmod 755 "$versions_dir"
    assert_status 1 "$status" "read-only rollback detects vanished target" "$output"
    assert_contains "$output" "disappeared or became incomplete during activation" "read-only rollback vanished target error"
    pass "unlocked switches against read-only GOS_VERSIONS_DIR fail instead of exiting 0 on a vanished target"
  fi
else
  skip_assertion "shared GOS_VERSIONS_DIR lock cases skipped: this filesystem has no real symlinks"
fi

# 9. Lock helpers: release keeps a replacement lock that has no pid yet, a
# lock released mid-check is retried instead of reported, a crashed partial
# download stays reclaimable from another host, and an exported HOSTNAME does
# not change the recorded host.
case_dir="${test_root}/lock-helpers"
mkdir -p "$case_dir"
run_gos "$case_dir" bash -c '
  . "$1"
  lock="$2/replaced.gos-lock"
  _gos_acquire_lock_path "$lock" install true
  rm -rf "$lock"
  mkdir "$lock"
  _gos_release_lock
  [ -d "$lock" ]
' bash "$sourceable_script" "$case_dir"
assert_status 0 "$status" "release keeps a replacement lock without a pid" "$output"

run_gos "$case_dir" bash -c '
  . "$1"
  lock="$2/released.gos-lock"
  mkdir "$lock"
  printf "%s\n" "$$" >"$lock/pid"
  eval "$(declare -f _gos_lock_state | sed "1s/_gos_lock_state/_gos_real_lock_state/")"
  _gos_lock_state() {
    rm -rf "$1"
    _gos_real_lock_state "$@"
  }
  GOS_LOCK_WAIT=0 _gos_acquire_lock_path "$lock" install true
  [ "$GOS_LOCK_DIR" = "$lock" ] && [ -d "$lock" ]
' bash "$sourceable_script" "$case_dir"
assert_status 0 "$status" "acquire retries a lock released after mkdir failed" "$output"
assert_not_contains "$output" "stale gos lock" "released lock must not be reported stale"

run_gos "$case_dir" bash -c '
  . "$1"
  lock="$2/go.tar.gz.partial.lock"
  _gos_acquire_partial_lock "$lock"
  printf "99999999\n" >"$lock/pid"
  _GOS_PARTIAL_LOCK_DIR=""
  _gos_lock_host() { printf "other-container\n"; }
  _gos_reclaim_stale_partial_lock "$lock"
' bash "$sourceable_script" "$case_dir"
assert_status 0 "$status" "crashed partial lock is reclaimable from another host" "$output"

run_gos "$case_dir" bash -c '
  . "$1"
  lock="$2/host.gos-lock"
  mkdir "$lock"
  printf "%s\n" "$$" >"$lock/pid"
  uname -n >"$lock/host"
  HOSTNAME=exported-short-name
  state=$(_gos_lock_state "$lock")
  [ "${state%%|*}" = held ] || { echo "state=$state"; exit 1; }
' bash "$sourceable_script" "$case_dir"
assert_status 0 "$status" "exported HOSTNAME does not make a local lock foreign" "$output"
pass "lock helpers keep replacement locks, retry released locks, reclaim crashed partials, and ignore an exported HOSTNAME"

# 10. Mode-explicit sudo/root directory and lock creation, sudo ownership
# fallback, unreadable lock classification, and transient unreadable grace wait.

# Unit test: root execution (EUID=0) under umask 077 creates 0755 parents,
# 0755 lock dirs, and 0644 host/pid metadata.
case_dir="${test_root}/lock-root-umask"
mkdir -p "$case_dir"
run_gos "$case_dir" bash -c '
  set -euo pipefail
  . "$1"
  _gos_is_root() { return 0; }
  umask 077
  target_dir="$2/root-tree/nested/versions"
  _gos_ensure_dir "$target_dir"
  lock="$target_dir/.gos-lock"
  _gos_acquire_lock_path "$lock" versions true
  mode_of() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1" 2>/dev/null; }
  printf "root=%s nested=%s versions=%s lock=%s host=%s pid=%s\n" \
    "$(mode_of "$2/root-tree")" \
    "$(mode_of "$2/root-tree/nested")" \
    "$(mode_of "$target_dir")" \
    "$(mode_of "$lock")" \
    "$(mode_of "$lock/host")" \
    "$(mode_of "$lock/pid")"
  _gos_release_lock
  [ ! -e "$lock" ]
' bash "$sourceable_script" "$case_dir"
assert_status 0 "$status" "root-mode dir and lock creation under umask 077" "$output"
assert_contains "$output" "root=755 nested=755 versions=755 lock=755 host=644 pid=644" "root-mode explicit permissions under umask 077"
pass "root-mode directory and lock creation enforce 0755/0644 permissions under umask 077"

case_dir="${test_root}/lock-sudo-umask"
mkdir -p "${case_dir}/probe"
if ! readonly_bit_enforced "${case_dir}/probe"; then
  skip_assertion "sudo lock umask and unreadable cases skipped: this filesystem does not enforce the read-only bit"
else
  # 10a. Fake sudo under umask 077 with an existing protected parent and a
  # missing nested protected GOS_VERSIONS_DIR: creates 0755 parents, 0755 locks,
  # and 0644 host/pid metadata, releases locks, and allows a second mutation.
  ro_parent="${case_dir}/ro-parent"
  ro_versions="${ro_parent}/nested/versions"
  ro_install="${ro_parent}/go"
  mkdir -p "$ro_parent" "${case_dir}/bin"
  cat >"${case_dir}/bin/sudo" <<'UMASK_SUDO'
#!/usr/bin/env bash
set -uo pipefail
umask 077
printf '%s\n' "$*" >>"$GOS_TEST_SUDO_LOG"
# Lift u+w on any read-only dirs under GOS_TEST_RO_ROOT so the command can run.
while IFS= read -r dir; do
  [ -n "$dir" ] || continue
  if [ ! -w "$dir" ]; then
    "$GOS_TEST_REAL_CHMOD" u+w "$dir" 2>/dev/null || true
  fi
done < <(find "$GOS_TEST_RO_ROOT" -type d 2>/dev/null)
set +e
"$@"
status=$?
set -e
# Strip only u-w on directories under GOS_TEST_RO_ROOT so 0755 becomes 0555
# (preserving group/other readability bits to expose any 0700 regression).
while IFS= read -r dir; do
  [ -n "$dir" ] || continue
  "$GOS_TEST_REAL_CHMOD" u-w "$dir" 2>/dev/null || true
done < <(find "$GOS_TEST_RO_ROOT" -type d 2>/dev/null)
exit "$status"
UMASK_SUDO
  cat >"${case_dir}/bin/tar" <<'INSPECT_TAR'
#!/usr/bin/env bash
set -euo pipefail
case "${1:-}" in
  -t*) exec "$GOS_TEST_ORIG_TAR" "$@" ;;
esac
mode_of() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1" 2>/dev/null; }
printf 'nested=%s versions=%s ilock=%s ihost=%s ipid=%s vlock=%s vhost=%s vpid=%s\n' \
  "$(mode_of "${GOS_TEST_RO_ROOT}/nested")" \
  "$(mode_of "${GOS_VERSIONS_DIR}")" \
  "$(mode_of "${GOS_INSTALL_DIR}.gos-lock")" \
  "$(mode_of "${GOS_INSTALL_DIR}.gos-lock/host")" \
  "$(mode_of "${GOS_INSTALL_DIR}.gos-lock/pid")" \
  "$(mode_of "${GOS_VERSIONS_DIR}/.gos-lock")" \
  "$(mode_of "${GOS_VERSIONS_DIR}/.gos-lock/host")" \
  "$(mode_of "${GOS_VERSIONS_DIR}/.gos-lock/pid")" \
  >"$GOS_TEST_MODES_FILE"
exec "$GOS_TEST_ORIG_TAR" "$@"
INSPECT_TAR
  chmod +x "${case_dir}/bin/sudo" "${case_dir}/bin/tar"
  chmod 555 "$ro_parent"
  GOS_TEST_INSTALL_DIR="$ro_install" GOS_TEST_VERSIONS_DIR="$ro_versions" \
    run_gos "$case_dir" env PATH="${case_dir}/bin:${fake_bin}:${original_path}" \
    GOS_TEST_REAL_CHMOD="$real_chmod" \
    GOS_TEST_RO_ROOT="$ro_parent" \
    GOS_TEST_SUDO_LOG="${case_dir}/sudo.log" \
    GOS_TEST_MODES_FILE="${case_dir}/modes.txt" \
    GOS_TEST_ORIG_TAR="${fake_bin}/tar" \
    bash "$script" install 1.21.6
  install_status="$status" install_output="$output"
  if [ "$install_status" -eq 0 ]; then
    GOS_TEST_INSTALL_DIR="$ro_install" GOS_TEST_VERSIONS_DIR="$ro_versions" \
      run_gos "$case_dir" env PATH="${case_dir}/bin:${fake_bin}:${original_path}" \
      GOS_TEST_REAL_CHMOD="$real_chmod" \
      GOS_TEST_RO_ROOT="$ro_parent" \
      GOS_TEST_SUDO_LOG="${case_dir}/sudo.log" \
      GOS_TEST_MODES_FILE="${case_dir}/modes2.txt" \
      GOS_TEST_ORIG_TAR="${fake_bin}/tar" \
      bash "$script" install 1.20.0
    second_status="$status" second_output="$output"
  else
    second_status=1 second_output="skipped because first install failed"
  fi
  find "$ro_parent" -type d -exec "$real_chmod" u+w {} + 2>/dev/null || true
  assert_status 0 "$install_status" "sudo install under umask 077" "$install_output"
  assert_file "${case_dir}/modes.txt"
  recorded_modes="$(<"${case_dir}/modes.txt")"
  assert_contains "$recorded_modes" "nested=555 versions=555 ilock=555 ihost=644 ipid=644 vlock=555 vhost=644 vpid=644" "sudo umask 077 lock and parent modes"
  [ ! -e "${ro_install}.gos-lock" ] || fail "sudo umask 077 install left install lock behind"
  [ ! -e "${ro_versions}/.gos-lock" ] || fail "sudo umask 077 install left versions lock behind"
  assert_status 0 "$second_status" "second mutating command after sudo umask 077 install" "$second_output"
  pass "sudo under umask 077 creates readable 0755 parents/locks and 0644 metadata and releases locks cleanly"

  # 10b. _gos_lock_owned_by_self sudo cat fallback on 000 lock_dir and 000 pid,
  # plus keeping readable/unreadable locks owned by another PID or foreign host
  # and failing closed when sudo cat fails on host.
  fb_dir="${test_root}/lock-sudo-fallback"
  mkdir -p "${fb_dir}/bin"
  cat >"${fb_dir}/bin/sudo" <<'FALLBACK_SUDO'
#!/usr/bin/env bash
set -uo pipefail
printf '%s\n' "$*" >>"$GOS_TEST_SUDO_LOG"
if [ "${GOS_TEST_FAIL_HOST_CAT:-0}" = "1" ] && [ "${1:-}" = "cat" ]; then
  case "${2:-}" in
    */host) exit 1 ;;
  esac
fi
lock=""
for arg in "$@"; do
  case "$arg" in
    *.gos-lock) lock="$arg" ;;
    *.gos-lock/*) lock="${arg%/*}" ;;
  esac
done
saved_dir_mode=""
saved_pid_mode=""
saved_host_mode=""
mode_of() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1" 2>/dev/null; }
if [ -n "$lock" ] && [ -d "$lock" ]; then
  saved_dir_mode=$(mode_of "$lock")
  "$GOS_TEST_REAL_CHMOD" 755 "$lock" 2>/dev/null || true
  if [ -f "${lock}/pid" ]; then
    saved_pid_mode=$(mode_of "${lock}/pid")
    "$GOS_TEST_REAL_CHMOD" 644 "${lock}/pid" 2>/dev/null || true
  fi
  if [ -f "${lock}/host" ]; then
    saved_host_mode=$(mode_of "${lock}/host")
    "$GOS_TEST_REAL_CHMOD" 644 "${lock}/host" 2>/dev/null || true
  fi
fi
set +e
"$@"
status=$?
set -e
if [ -n "$lock" ] && [ -d "$lock" ]; then
  [ -z "$saved_pid_mode" ] || [ ! -f "${lock}/pid" ] || "$GOS_TEST_REAL_CHMOD" "$saved_pid_mode" "${lock}/pid" 2>/dev/null || true
  [ -z "$saved_host_mode" ] || [ ! -f "${lock}/host" ] || "$GOS_TEST_REAL_CHMOD" "$saved_host_mode" "${lock}/host" 2>/dev/null || true
  [ -z "$saved_dir_mode" ] || "$GOS_TEST_REAL_CHMOD" "$saved_dir_mode" "$lock" 2>/dev/null || true
fi
exit "$status"
FALLBACK_SUDO
  chmod +x "${fb_dir}/bin/sudo"

  # Own 000 lock_dir and own 000 pid are released via sudo cat fallback;
  # pid_written=false never deletes an unreadable lock.
  : >"${fb_dir}/sudo.log"
  run_gos "$fb_dir" env PATH="${fb_dir}/bin:${fake_bin}:${original_path}" \
    GOS_TEST_REAL_CHMOD="$real_chmod" GOS_TEST_SUDO_LOG="${fb_dir}/sudo.log" \
    bash -c '
      set -euo pipefail
      . "$1"
      host=$(_gos_lock_host)
      lock_dir_000="$2/own-dir.gos-lock"
      mkdir "$lock_dir_000"
      printf "%s\n" "$$" >"$lock_dir_000/pid"
      printf "%s\n" "$host" >"$lock_dir_000/host"
      chmod 000 "$lock_dir_000"
      # pid_written=false must refuse without invoking sudo.
      if _gos_lock_owned_by_self "$lock_dir_000" false; then
        chmod 755 "$lock_dir_000"
        echo "pid_written=false unexpectedly matched" >&2
        exit 1
      fi
      [ ! -s "$GOS_TEST_SUDO_LOG" ] || { chmod 755 "$lock_dir_000"; echo "sudo called when pid_written=false" >&2; exit 1; }
      _gos_release_lock_dir "$lock_dir_000" true
      [ ! -e "$lock_dir_000" ] || { chmod 755 "$lock_dir_000"; echo "own 000 lock dir not released" >&2; exit 1; }

      lock_pid_000="$2/own-pid.gos-lock"
      mkdir "$lock_pid_000"
      printf "%s\n" "$$" >"$lock_pid_000/pid"
      printf "%s\n" "$host" >"$lock_pid_000/host"
      chmod 000 "$lock_pid_000/pid"
      _gos_release_lock_dir "$lock_pid_000" true
      [ ! -e "$lock_pid_000" ] || { chmod 644 "$lock_pid_000/pid"; echo "own 000 pid lock not released" >&2; exit 1; }
    ' bash "$sourceable_script" "$fb_dir"
  assert_status 0 "$status" "sudo cat fallback releases own 000 lock_dir and 000 pid" "$output"
  assert_file_contains "${fb_dir}/sudo.log" "cat ${fb_dir}/own-dir.gos-lock/pid"
  assert_file_contains "${fb_dir}/sudo.log" "cat ${fb_dir}/own-pid.gos-lock/pid"

  # Readable and unreadable locks owned by another PID are kept.
  : >"${fb_dir}/sudo-other.log"
  run_gos "$fb_dir" env PATH="${fb_dir}/bin:${fake_bin}:${original_path}" \
    GOS_TEST_REAL_CHMOD="$real_chmod" GOS_TEST_SUDO_LOG="${fb_dir}/sudo-other.log" \
    bash -c '
      set -euo pipefail
      . "$1"
      other_readable="$2/other-readable.gos-lock"
      mkdir "$other_readable"
      printf "99999\n" >"$other_readable/pid"
      _gos_release_lock_dir "$other_readable" true
      [ -d "$other_readable" ] || { echo "readable foreign-pid lock deleted" >&2; exit 1; }

      other_dir_000="$2/other-dir.gos-lock"
      mkdir "$other_dir_000"
      printf "99999\n" >"$other_dir_000/pid"
      chmod 000 "$other_dir_000"
      _gos_release_lock_dir "$other_dir_000" true
      chmod 755 "$other_dir_000"
      [ -d "$other_dir_000" ] && [ "$(cat "$other_dir_000/pid")" = "99999" ] || { echo "000-dir foreign-pid lock deleted" >&2; exit 1; }

      other_pid_000="$2/other-pid.gos-lock"
      mkdir "$other_pid_000"
      printf "99999\n" >"$other_pid_000/pid"
      chmod 000 "$other_pid_000/pid"
      _gos_release_lock_dir "$other_pid_000" true
      chmod 644 "$other_pid_000/pid"
      [ -d "$other_pid_000" ] && [ "$(cat "$other_pid_000/pid")" = "99999" ] || { echo "000-pid foreign-pid lock deleted" >&2; exit 1; }
    ' bash "$sourceable_script" "$fb_dir"
  assert_status 0 "$status" "release preserves readable and unreadable locks of another PID" "$output"

  # 0755 lock with matching 0644 pid ($$) and mode-000 foreign host: fails
  # ownership check via sudo cat host and keeps the lock; also fails closed
  # when sudo cat on host errors.
  : >"${fb_dir}/sudo-host.log"
  run_gos "$fb_dir" env PATH="${fb_dir}/bin:${fake_bin}:${original_path}" \
    GOS_TEST_REAL_CHMOD="$real_chmod" GOS_TEST_SUDO_LOG="${fb_dir}/sudo-host.log" \
    bash -c '
      set -euo pipefail
      . "$1"
      foreign_host_lock="$2/foreign-host.gos-lock"
      mkdir "$foreign_host_lock"
      printf "%s\n" "$$" >"$foreign_host_lock/pid"
      printf "other-host.example\n" >"$foreign_host_lock/host"
      chmod 000 "$foreign_host_lock/host"
      if _gos_lock_owned_by_self "$foreign_host_lock" true; then
        chmod 644 "$foreign_host_lock/host"
        echo "foreign 000 host unexpectedly matched" >&2
        exit 1
      fi
      _gos_release_lock_dir "$foreign_host_lock" true
      chmod 644 "$foreign_host_lock/host"
      [ -d "$foreign_host_lock" ] || { echo "foreign 000 host lock deleted" >&2; exit 1; }

      # Fail-closed when sudo cat on unreadable host fails.
      same_host_fail="$2/host-cat-fail.gos-lock"
      mkdir "$same_host_fail"
      printf "%s\n" "$$" >"$same_host_fail/pid"
      printf "%s\n" "$(_gos_lock_host)" >"$same_host_fail/host"
      chmod 000 "$same_host_fail/host"
      if GOS_TEST_FAIL_HOST_CAT=1 _gos_lock_owned_by_self "$same_host_fail" true; then
        chmod 644 "$same_host_fail/host"
        echo "failed sudo cat host did not fail closed" >&2
        exit 1
      fi
      GOS_TEST_FAIL_HOST_CAT=1 _gos_release_lock_dir "$same_host_fail" true
      chmod 644 "$same_host_fail/host"
      [ -d "$same_host_fail" ] || { echo "lock deleted when sudo cat host failed" >&2; exit 1; }
    ' bash "$sourceable_script" "$fb_dir"
  assert_status 0 "$status" "sudo cat host check rejects foreign 000 host and fails closed on error" "$output"
  assert_file_contains "${fb_dir}/sudo-host.log" "cat ${fb_dir}/foreign-host.gos-lock/host"
  pass "_gos_lock_owned_by_self falls back to sudo cat safely for unreadable locks and fails closed on foreign or unreadable host"

  # 10c. Unreadable lock across status, status --json, doctor, install (GOS_LOCK_WAIT=30
  # fails in < 5s), and prune/self-uninstall partial locks — never invokes sudo.
  unread_dir="${test_root}/lock-unreadable"
  mkdir -p "${unread_dir}/bin" "${unread_dir}/cache" "${unread_dir}/go.gos-lock"
  printf '99999999\n' >"${unread_dir}/go.gos-lock/pid"
  printf 'other-host.example\n' >"${unread_dir}/go.gos-lock/host"
  cat >"${unread_dir}/bin/sudo" <<'FAIL_SUDO'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GOS_TEST_SUDO_LOG"
exit 99
FAIL_SUDO
  chmod +x "${unread_dir}/bin/sudo"
  : >"${unread_dir}/sudo.log"

  # First verify an unreadable host file alone is reported as unreadable (not stale).
  chmod 000 "${unread_dir}/go.gos-lock/host"
  run_gos "$unread_dir" env PATH="${unread_dir}/bin:${fake_bin}:${original_path}" \
    GOS_TEST_SUDO_LOG="${unread_dir}/sudo.log" bash "$script" status --json
  host_unread_status="$status" host_unread_output="$output"
  chmod 644 "${unread_dir}/go.gos-lock/host"
  assert_status 0 "$host_unread_status" "status --json with 000 host file" "$host_unread_output"
  assert_contains "$host_unread_output" '"lock":{"state":"unreadable","pid":null}' "000 host file reports unreadable, not stale"
  [ ! -s "${unread_dir}/sudo.log" ] || fail "status --json invoked sudo on 000 host file"

  # Now test 000 lock directory across status, doctor, and GOS_LOCK_WAIT=30 install.
  chmod 000 "${unread_dir}/go.gos-lock"
  run_gos "$unread_dir" env PATH="${unread_dir}/bin:${fake_bin}:${original_path}" \
    GOS_TEST_SUDO_LOG="${unread_dir}/sudo.log" bash "$script" status
  st_status="$status" st_output="$output"
  GOS_TEST_STDERR_FILE="${unread_dir}/status-json-stderr" \
    run_gos "$unread_dir" env PATH="${unread_dir}/bin:${fake_bin}:${original_path}" \
    GOS_TEST_SUDO_LOG="${unread_dir}/sudo.log" bash "$script" status --json
  stj_status="$status" stj_output="$output"
  GOS_TEST_STDERR_FILE="${unread_dir}/doctor-json-stderr" \
    run_gos "$unread_dir" env PATH="${unread_dir}/bin:${fake_bin}:${original_path}" \
    GOS_TEST_SUDO_LOG="${unread_dir}/sudo.log" bash "$script" doctor --json
  doc_status="$status" doc_output="$output"

  wait_start="$SECONDS"
  GOS_LOCK_WAIT=30 run_gos "$unread_dir" env PATH="${unread_dir}/bin:${fake_bin}:${original_path}" \
    GOS_TEST_SUDO_LOG="${unread_dir}/sudo.log" bash "$script" install 1.21.6
  wait_status="$status" wait_output="$output"
  wait_elapsed=$((SECONDS - wait_start))

  GOS_LOCK_WAIT=0 run_gos "$unread_dir" env PATH="${unread_dir}/bin:${fake_bin}:${original_path}" \
    GOS_TEST_SUDO_LOG="${unread_dir}/sudo.log" bash "$script" install 1.21.6
  nowait_status="$status" nowait_output="$output"

  # Also ensure prune skips a .partial whose .partial.lock is unreadable.
  : >"${unread_dir}/cache/go1.21.6.darwin-arm64.tar.gz.partial"
  mkdir -p "${unread_dir}/cache/go1.21.6.darwin-arm64.tar.gz.partial.lock"
  chmod 000 "${unread_dir}/cache/go1.21.6.darwin-arm64.tar.gz.partial.lock"
  run_gos "$unread_dir" env PATH="${unread_dir}/bin:${fake_bin}:${original_path}" \
    GOS_TEST_SUDO_LOG="${unread_dir}/sudo.log" bash "$script" prune
  prune_status="$status" prune_output="$output"
  partial_kept="false"
  [ -f "${unread_dir}/cache/go1.21.6.darwin-arm64.tar.gz.partial" ] && partial_kept="true"
  chmod 755 "${unread_dir}/cache/go1.21.6.darwin-arm64.tar.gz.partial.lock"
  chmod 755 "${unread_dir}/go.gos-lock"

  assert_status 0 "$st_status" "status on unreadable lock" "$st_output"
  assert_contains "$st_output" "Lock:         unreadable (cannot read ${unread_dir}/go.gos-lock; check permissions or inspect with sudo)" "status unreadable message"
  assert_not_contains "$st_output" "rm -rf" "status unreadable must not suggest rm -rf"
  assert_status 0 "$stj_status" "status --json on unreadable lock" "$stj_output"
  assert_contains "$stj_output" '"lock":{"state":"unreadable","pid":null}' "status --json unreadable lock object"
  assert_status 0 "$doc_status" "doctor --json on unreadable lock" "$doc_output"
  assert_contains "$doc_output" '"name":"lock","status":"warn"' "doctor --json unreadable lock warn"
  assert_contains "$doc_output" "unreadable" "doctor --json mentions unreadable"
  assert_not_contains "$doc_output" "rm -rf" "doctor --json unreadable must not suggest rm -rf"
  assert_status 5 "$wait_status" "install with GOS_LOCK_WAIT=30 fails on unreadable lock" "$wait_output"
  [ "$wait_elapsed" -lt 5 ] || fail "GOS_LOCK_WAIT=30 waited ${wait_elapsed}s on unreadable lock (expected < 5s)"
  assert_contains "$wait_output" "gos lock at ${unread_dir}/go.gos-lock cannot be read." "unreadable lock error message"
  assert_contains "$wait_output" "sudo ls -la \"${unread_dir}/go.gos-lock\"" "unreadable lock sudo inspection hint"
  assert_not_contains "$wait_output" "no pid recorded" "unreadable lock must not claim no pid recorded"
  assert_not_contains "$wait_output" "rm -rf" "unreadable lock must not suggest blind rm -rf"
  assert_status 5 "$nowait_status" "install with GOS_LOCK_WAIT=0 fails fast on unreadable lock" "$nowait_output"
  assert_status 0 "$prune_status" "prune with unreadable partial lock" "$prune_output"
  [ "$partial_kept" = "true" ] || fail "prune deleted a .partial file with an unreadable lock"
  [ ! -s "${unread_dir}/sudo.log" ] || fail "unreadable lock checks must never invoke sudo: $(<"${unread_dir}/sudo.log")"
  pass "unreadable locks report unreadable across status/doctor/install without sudo and respect the short grace cap"

  # 10d. Transient unreadable lock that clears within the 2s grace period while
  # GOS_LOCK_WAIT=5: gos waits and succeeds instead of aborting immediately.
  trans_dir="${test_root}/lock-unreadable-transient"
  mkdir -p "${trans_dir}/go.gos-lock"
  chmod 000 "${trans_dir}/go.gos-lock"
  (
    sleep 0.6
    "$real_chmod" 755 "${trans_dir}/go.gos-lock"
    rm -rf "${trans_dir}/go.gos-lock"
  ) &
  trans_releaser=$!
  GOS_LOCK_WAIT=5 run_gos "$trans_dir" bash "$script" install 1.21.6
  wait "$trans_releaser" || true
  if [ -d "${trans_dir}/go.gos-lock" ]; then
    chmod 755 "${trans_dir}/go.gos-lock" 2>/dev/null || true
  fi
  assert_status 0 "$status" "transient unreadable lock clears during GOS_LOCK_WAIT grace period" "$output"
  [ ! -e "${trans_dir}/go.gos-lock" ] || fail "transient unreadable install left lock behind"
  pass "GOS_LOCK_WAIT retries transient unreadable locks during the short grace period"
fi

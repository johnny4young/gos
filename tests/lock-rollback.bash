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
  grep -q "^sh -c .* ${case_dir}/go.gos-lock/pid " "${case_dir}/sudo.log" \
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

    # Taking the lock needs sudo, and sudo fails or is absent: class permission, exit 6.
    perm_case="${test_root}/lock-permission-class"
    ro_parent="${perm_case}/ro-parent"
    perm_bin="${perm_case}/bin"
    mkdir -p "$ro_parent" "$perm_bin" "${perm_case}/ro-app"
    cp "$script" "${perm_case}/ro-app/gos"
    chmod 555 "$ro_parent"
    fake_sudo() {
      printf '#!/usr/bin/env bash\n%s\n' "$1" >"${perm_bin}/sudo"
      chmod +x "${perm_bin}/sudo"
    }
    # Usage: run_perm <install-dir> <script> [args...]
    run_perm() {
      local install_dir="$1"
      shift
      GOS_TEST_INSTALL_DIR="$install_dir" GOS_TEST_STDERR_FILE="${perm_case}/stderr" \
        run_gos "$perm_case" env PATH="${perm_path:-${perm_bin}:${fake_bin}:${original_path}}" \
        GOS_TEST_REAL_CHMOD="$real_chmod" GOS_TEST_RO_PARENT="$ro_parent" GOS_TEST_LOCK_PID="$$" \
        GOS_TEST_SUDO_LOG="${perm_case}/sudo.log" SUDO_ASKPASS=/fake/askpass bash "$@"
      perm_err=$(<"${perm_case}/stderr")
    }
    assert_refused() {
      assert_status 6 "$status" "$1" "$perm_err"
      [ "$(grep -c '^Error:' <<<"$perm_err")" -eq 1 ] || fail "$1: expected exactly one Error: line, got: ${perm_err}"
      assert_contains "$perm_err" "$2" "$1 detail"
      assert_contains "$perm_err" "export GOS_HOME=\"\$HOME/.gos\"" "$1 names GOS_HOME way out"
      assert_contains "$perm_err" "terminal where sudo can ask for your password" "$1 names terminal way out"
    }

    # The last sudo line is the refusal. sudo never gets -n, which would stop askpass.
    # shellcheck disable=SC2016 # Expanded by the fake sudo.
    fake_sudo 'printf "%s askpass=%s\n" "$*" "${SUDO_ASKPASS:-}" >>"$GOS_TEST_SUDO_LOG"
echo "sudo: unable to resolve host box" >&2
echo "sudo: a password is required" >&2
exit 1'
    run_perm "${ro_parent}/go" "$script" install 1.21.6
    assert_refused "refused sudo" "(sudo: a password is required)"
    [ "$(<"${perm_case}/sudo.log")" = "mkdir -m 0755 ${ro_parent}/go.gos-lock askpass=/fake/askpass" ] \
      || fail "unexpected sudo call: $(<"${perm_case}/sudo.log")"
    run_perm "${ro_parent}/sub/go" "$script" install 1.21.6
    assert_refused "refused sudo for a missing parent" "(sudo: a password is required)"
    chmod 555 "${perm_case}/ro-app"
    run_perm "${perm_case}/go" "${perm_case}/ro-app/gos" self-update
    chmod 755 "${perm_case}/ro-app"
    assert_refused "refused sudo for self-update" "(sudo: a password is required)"
    run_perm "${ro_parent}/go" "$script" install 1.21.6 --json
    assert_status 6 "$status" "refused sudo --json" "$output"
    assert_json "$output" "refused sudo --json"
    assert_contains "$output" '"code":"permission"' "refused sudo --json code"

    perm_path="${fake_bin}:${tools_bin}" run_perm "${ro_parent}/go" "$script" install 1.21.6
    assert_refused "missing sudo" "(sudo is not installed)"

    # A parent that only looks writable: plain mkdir fails first, then sudo refuses.
    mkdir "${perm_case}/eperm-bin"
    cat >"${perm_case}/eperm-bin/mkdir" <<FAKE_MKDIR
#!/usr/bin/env bash
case "\$*" in
  *gos-lock*) echo "mkdir: gos-lock: Operation not permitted" >&2; exit 1 ;;
esac
exec "$(command -v mkdir)" "\$@"
FAKE_MKDIR
    chmod +x "${perm_case}/eperm-bin/mkdir"
    perm_path="${perm_case}/eperm-bin:${perm_bin}:${fake_bin}:${original_path}" \
      run_perm "${perm_case}/go" "$script" install 1.21.6
    assert_refused "refused sudo after a failed plain mkdir" "(sudo: a password is required)"

    # JSON must be UTF-8 whatever the encoding of sudo's message.
    fake_sudo "printf 'sudo: contrase\\361a requerida\\n' >&2; exit 1"
    run_perm "${ro_parent}/go" "$script" install 1.21.6 --json
    assert_contains "$output" "(sudo: contrase?a requerida)" "Latin-1 sudo message"
    fake_sudo "printf 'sudo: contrase\\303\\261a requerida\\n' >&2; exit 1"
    run_perm "${ro_parent}/go" "$script" install 1.21.6 --json
    assert_contains "$output" "$(printf '(sudo: contrase\303\261a requerida)')" "UTF-8 sudo message"

    # When mkdir itself ran, its own diagnostic is the cause, not sudo.
    fake_sudo 'echo "sudo: unable to resolve host box" >&2
echo "mkdir: cannot create directory: Read-only file system" >&2
exit 1'
    run_perm "${ro_parent}/go" "$script" install 1.21.6
    assert_status 1 "$status" "sudo ran mkdir on a read-only fs" "$perm_err"
    assert_contains "$perm_err" "go.gos-lock: mkdir: cannot create directory: Read-only file system." "quotes mkdir diagnostic"

    # Another gos takes the lock while sudo runs.
    # shellcheck disable=SC2016 # Expanded by the fake sudo.
    fake_sudo '"$GOS_TEST_REAL_CHMOD" u+w "$GOS_TEST_RO_PARENT"
mkdir "${GOS_TEST_RO_PARENT}/go.gos-lock"
printf "%s\n" "$GOS_TEST_LOCK_PID" >"${GOS_TEST_RO_PARENT}/go.gos-lock/pid"
exit 1'
    run_perm "${ro_parent}/go" "$script" install 1.21.6
    assert_status 5 "$status" "lock taken during escalated mkdir" "$perm_err"
    rm -rf "${ro_parent}/go.gos-lock"
    chmod 555 "$ro_parent"

    # shellcheck disable=SC2016 # Expanded by the fake sudo.
    fake_sudo '"$GOS_TEST_REAL_CHMOD" u+w "$GOS_TEST_RO_PARENT"
"$@"
rc=$?
"$GOS_TEST_REAL_CHMOD" u-w "$GOS_TEST_RO_PARENT"
exit "$rc"'
    printf '#!/usr/bin/env bash\nexit 0\n' >"${perm_bin}/chown"
    chmod +x "${perm_bin}/chown"
    run_perm "${ro_parent}/go" "$script" install 1.21.6
    chmod 755 "$ro_parent"
    assert_status 0 "$status" "passwordless sudo install" "$perm_err"
    [ "$(<"${ro_parent}/go/VERSION_MARKER")" = "new-1.21.6" ] || fail "passwordless sudo did not install Go"
    pass "a lock that needs sudo fails with exit 6 when sudo refuses or is absent, and keeps the real cause otherwise"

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
    mkdir "${GOS_TEST_RO_TREE}/go1.21.6.gos-staging.999" "${GOS_TEST_RO_TREE}/go1.21.6.gos-staging.${GOS_TEST_HOLDER_PID}"
    chmod u-w "$GOS_TEST_RO_TREE"
    ;;
  *.gos-rollback) [ -z "${GOS_TEST_STUCK_ROLLBACK:-}" ] || exit 1 ;;
esac
exec /bin/rm "$@"
RACE_RM
    # Only waiting for a lock sleeps.
    cat >"${race_dir}/bin/sleep" <<'LOG_SLEEP'
#!/usr/bin/env bash
echo "$*" >>"$GOS_TEST_SLEEP_LOG"
exec /bin/sleep "$@"
LOG_SLEEP
    cat >"${case_dir}/bin/lift-sudo" <<'LIFT_SUDO'
#!/usr/bin/env bash
chmod u+w "$GOS_TEST_RO_TREE"
"$@"
status=$?
chmod u-w "$GOS_TEST_RO_TREE"
exit "$status"
LIFT_SUDO
    cp "${case_dir}/bin/lift-sudo" "${race_dir}/bin/sudo"
    chmod +x "${race_dir}/bin/rm" "${race_dir}/bin/sleep" "${race_dir}/bin/sudo"
    chmod 555 "$race_versions"
    GOS_TEST_INSTALL_DIR="$root_b" GOS_TEST_VERSIONS_DIR="$race_versions" GOS_TEST_CACHE_DIR="${race_dir}/cache" \
      run_gos "$race_dir" env PATH="${race_dir}/bin:${fake_bin}:${original_path}" \
      GOS_TEST_RO_TREE="$race_versions" GOS_TEST_HOLDER_PID="$$" \
      bash "$script" prune --rollback
    chmod 755 "$race_versions"
    assert_status 0 "$status" "prune --rollback racing another root's replacement" "$output"
    [ -d "${race_versions}/go1.21.6.gos-backup.999" ] || fail "prune removed a backup another gos created under its versions lock"
    assert_contains "$output" "Keeping orphaned backup at ${race_versions}/go1.21.6.gos-backup.999" "prune explains the kept backup"
    assert_contains "$output" "Keeping orphaned staging directory at ${race_versions}/go1.21.6.gos-staging.999: gos holds no lock on ${race_versions}" "prune explains the unlocked staging"
    assert_contains "$output" "Keeping staging directory at ${race_versions}/go1.21.6.gos-staging.$$: a gos lock covers it." "prune explains the staging in use"
    [ -d "${race_versions}/go1.21.6.gos-staging.999" ] && [ -d "${race_versions}/go1.21.6.gos-staging.$$" ] \
      || fail "prune removed a staging directory without the versions lock"
    rm -rf "${race_versions}/go1.21.6.gos-backup.999"

    # Listed before the decision: prune tries the tree lock without waiting, so
    # it keeps them while a lock is there and removes them with sudo once free.
    mkdir -p "${root_b}.gos-rollback"
    for lock_owner in live-stuck-rollback live stale none; do
      stuck_rollback=""
      prune_flags=(--rollback)
      case "$lock_owner" in
        live-stuck-rollback) stuck_rollback=1 prune_flags+=(--json) ;;
        stale) printf '999999\n' >"${race_versions}/.gos-lock/pid" ;;
        none) rm -rf "${race_versions}/.gos-lock" ;;
      esac
      chmod 555 "$race_versions"
      GOS_TEST_INSTALL_DIR="$root_b" GOS_TEST_VERSIONS_DIR="$race_versions" GOS_TEST_CACHE_DIR="${race_dir}/cache" \
        run_gos "$race_dir" env PATH="${race_dir}/bin:${fake_bin}:${original_path}" GOS_LOCK_WAIT=5 \
        GOS_TEST_SLEEP_LOG="${race_dir}/sleep.log" GOS_TEST_STUCK_ROLLBACK="$stuck_rollback" \
        GOS_TEST_RO_TREE="$race_versions" bash "$script" prune "${prune_flags[@]}"
      chmod 755 "$race_versions"
      [ ! -e "${race_dir}/sleep.log" ] || fail "prune --rollback waited for the versions lock (${lock_owner})"
      if [ "$lock_owner" = none ]; then
        assert_status 0 "$status" "prune --rollback with staging in a read-only tree" "$output"
        [ -z "$(find "$race_versions" -name '*.gos-staging.*')" ] || fail "prune retained staging in a read-only tree"
        [ ! -e "${race_versions}/.gos-lock" ] || fail "prune left the versions lock behind"
        continue
      fi
      [ -d "${race_versions}/go1.21.6.gos-staging.999" ] && [ -d "${race_versions}/go1.21.6.gos-staging.$$" ] \
        || fail "prune removed a staging directory without the versions lock (${lock_owner})"
      if [ "$lock_owner" = live-stuck-rollback ]; then
        # A later failure must not inherit the lock's exit code, class or message.
        assert_status 1 "$status" "prune --rollback failing after a busy tree" "$output"
        assert_contains "$output" '{"error":{"code":"failure","message":"command failed with exit status 1."}}' "a later failure reports itself"
        continue
      fi
      assert_status 0 "$status" "prune --rollback with staging under a ${lock_owner} versions lock" "$output"
      assert_contains "$output" "Retry gos prune --rollback when gos doctor shows no versions lock." "prune says when to retry"
      if [ "$lock_owner" = live ]; then
        assert_contains "$output" "Warning: could not lock ${race_versions}; keeping its leftover staging directories." "prune explains the busy tree"
      else
        assert_contains "$output" "Warning: stale gos lock found at ${race_versions}/.gos-lock; keeping the leftover staging directories in ${race_versions}. gos doctor prints the command that removes the lock." "prune names the stale lock"
      fi
    done

    # Without a usable sudo, the read-only tree still allows prune: clean, or
    # with staging that only an admin can remove.
    printf '#!/usr/bin/env bash\nexit 1\n' >"${race_dir}/bin/sudo"
    rm -f "${race_dir}/bin/rm"
    for tree_case in clean staging staging-json; do
      prune_flags=(--rollback)
      [ "$tree_case" != staging-json ] || prune_flags+=(--json)
      [ "$tree_case" = clean ] || mkdir -p "${race_versions}/go1.21.6.gos-staging.999"
      : >"${race_dir}/cache/go1.19.0.darwin-arm64.tar.gz"
      mkdir -p "${root_b}.gos-rollback"
      chmod 555 "$race_versions"
      GOS_TEST_INSTALL_DIR="$root_b" GOS_TEST_VERSIONS_DIR="$race_versions" GOS_TEST_CACHE_DIR="${race_dir}/cache" \
        GOS_TEST_STDERR_FILE="${race_dir}/stderr" \
        run_gos "$race_dir" env PATH="${race_dir}/bin:${fake_bin}:${original_path}" \
        bash "$script" prune "${prune_flags[@]}"
      chmod 755 "$race_versions"
      assert_status 0 "$status" "prune --rollback in a read-only tree without sudo (${tree_case})" "$output"
      [ ! -e "${race_dir}/cache/go1.19.0.darwin-arm64.tar.gz" ] && [ ! -e "${root_b}.gos-rollback" ] \
        || fail "prune --rollback skipped the cache or the rollback copy (${tree_case})"
      [ ! -e "${root_b}.gos-lock" ] || fail "prune --rollback left its install lock behind (${tree_case})"
      if [ "$tree_case" = clean ]; then
        assert_file_not_contains "${race_dir}/stderr" "could not lock"
      else
        [ -d "${race_versions}/go1.21.6.gos-staging.999" ] || fail "prune --rollback removed staging without a lock"
        assert_file_contains "${race_dir}/stderr" "Warning: could not lock ${race_versions}"
        assert_file_not_contains "${race_dir}/stderr" "Error:"
      fi
    done
    assert_contains "$output" '"orphaned_staging_found":1,"orphaned_staging_removed":0' "prune --json counts the kept staging"
    pass "prune --rollback never removes tree residue it did not list under the versions lock"

    # A sudo that reads stdin must not swallow the list of paths left to remove.
    drain_dir="${test_root}/sudo-drains-stdin"
    mkdir -p "${drain_dir}/opt" "${drain_dir}/bin"
    create_old_install "${drain_dir}/opt/go"
    for suffix in backup.1 backup.2 backup.3 staging.1 staging.2 staging.3; do
      create_old_install "${drain_dir}/opt/go.gos-${suffix}"
    done
    { echo '#!/usr/bin/env bash' && echo 'cat >/dev/null' && sed 1d "${case_dir}/bin/lift-sudo"; } >"${drain_dir}/bin/sudo"
    chmod +x "${drain_dir}/bin/sudo"
    chmod 555 "${drain_dir}/opt"
    GOS_TEST_INSTALL_DIR="${drain_dir}/opt/go" \
      run_gos "$drain_dir" env PATH="${drain_dir}/bin:${fake_bin}:${original_path}" \
      GOS_TEST_RO_TREE="${drain_dir}/opt" bash "$script" prune --rollback --json </dev/null
    chmod 755 "${drain_dir}/opt"
    assert_status 0 "$status" "prune --rollback with a sudo that drains stdin" "$output"
    assert_contains "$output" '"orphaned_backups_found":3,"orphaned_backups_removed":3' "every backup is removed"
    assert_contains "$output" '"orphaned_staging_found":3,"orphaned_staging_removed":3' "every staging directory is removed"
    [ "$(ls -A "${drain_dir}/opt")" = go ] || fail "prune --rollback left residue: $(ls -A "${drain_dir}/opt")"
    pass "a sudo that reads stdin does not cut the prune --rollback listing short"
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

# Locks created through sudo under a strict root umask. The fake sudo leaves the
# user only the "other" permission bits, as for files owned by root.
case_dir="${test_root}/lock-sudo-umask"
root_tree="${case_dir}/root-owned"
mkdir -p "$root_tree" "${case_dir}/bin" "${case_dir}/no-sudo"
if ! readonly_bit_enforced "$root_tree"; then
  skip_assertion "strict sudo umask cases skipped: this filesystem does not enforce the read-only bit"
else
  cat >"${case_dir}/bin/sudo" <<'UMASK_SUDO'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GOS_TEST_SUDO_LOG"
interrupt=""
if [ -n "${GOS_TEST_INTERRUPT_AT:-}" ] && [ "$1" != mkdir ]; then
  printf 'x' >>"$GOS_TEST_CALLS"
  [ "$(wc -c <"$GOS_TEST_CALLS" | tr -d ' ')" != "${GOS_TEST_INTERRUPT_AT#*-}" ] || interrupt="${GOS_TEST_INTERRUPT_AT%-*}"
fi
if [ "$interrupt" = before ]; then
  kill -TERM "$PPID"
  exit 143
fi
umask 077
find "$GOS_TEST_ROOT_TREE" ! -type l -exec "$GOS_TEST_REAL_CHMOD" u+rwX {} \;
"$@"
status=$?
find "$GOS_TEST_ROOT_TREE" -depth ! -type l -exec "$GOS_TEST_REAL_CHMOD" u=o {} +
[ "$interrupt" != after ] || kill -TERM "$PPID"
exit "$status"
UMASK_SUDO
  cat >"${case_dir}/bin/chown" <<'FAKE_CHOWN'
#!/usr/bin/env bash
exit 0
FAKE_CHOWN
  cat >"${case_dir}/no-sudo/sudo" <<'NO_SUDO'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GOS_TEST_SUDO_LOG"
exit 1
NO_SUDO
  chmod +x "${case_dir}/bin/sudo" "${case_dir}/bin/chown" "${case_dir}/no-sudo/sudo"

  run_with_root_sudo() {
    run_gos "$case_dir" env PATH="${case_dir}/bin:${fake_bin}:${original_path}" \
      GOS_TEST_REAL_CHMOD="$real_chmod" GOS_TEST_ROOT_TREE="$root_tree" \
      GOS_TEST_SUDO_LOG="${case_dir}/root-sudo.log" "$@"
  }

  chmod 555 "$root_tree"
  for version in 1.21.6 1.20.0; do
    GOS_TEST_INSTALL_DIR="${root_tree}/go" GOS_TEST_VERSIONS_DIR="${root_tree}/nested/versions" \
      run_with_root_sudo bash "$script" install "$version"
    [ "$status" -eq 0 ] || break
  done
  install_status="$status" install_output="$output"

  run_with_root_sudo bash -c '
    . "$1"
    lock="$2/state.gos-lock"
    _gos_acquire_lock_path "$lock" install true
    _gos_lock_state "$lock"
  ' bash "$sourceable_script" "$root_tree"
  state_output="$output"

  # Each lock is made unreadable after acquisition; only the last one is ours.
  run_with_root_sudo bash -c '
    . "$1"
    try_release() {
      lock="$2/$1.gos-lock"
      _gos_acquire_lock_path "$lock" install true
      [ -z "$3" ] || printf "%s\n" "$4" | sudo tee "$lock/$3" >/dev/null
      sudo chmod 700 "$lock"
      _gos_release_lock_dir "$lock" "$5"
      if [ -d "$lock" ]; then echo "$1=kept"; else echo "$1=released"; fi
    }
    try_release other-pid "$2" pid 99999999 true
    try_release other-host "$2" host other-host.example true
    try_release unwritten "$2" "" "" false
    # A lock without a host cannot be proven ours once it is unreadable.
    (_gos_lock_host() { :; }; try_release no-host "$2" "" "" true)
    try_release own "$2" "" "" true
  ' bash "$sourceable_script" "$root_tree"
  release_output="$output"

  # Interrupt acquisition before and after each sudo call that fills the lock.
  interrupt_statuses="" interrupt_leaks=""
  for interrupt_at in before-1 after-1 before-2 after-2 before-3 after-3; do
    : >"${case_dir}/sudo-calls"
    GOS_TEST_INTERRUPT_AT="$interrupt_at" GOS_TEST_CALLS="${case_dir}/sudo-calls" run_with_root_sudo bash -c '
      . "$1"
      trap "GOS_TEST_INTERRUPT_AT=; _gos_release_lock" EXIT
      trap "exit 143" TERM
      _gos_acquire_lock_path "$2.gos-lock" install true
    ' bash "$sourceable_script" "${root_tree}/${interrupt_at}"
    interrupt_statuses="${interrupt_statuses} ${interrupt_at}=${status}"
    [ ! -d "${root_tree}/${interrupt_at}.gos-lock" ] || interrupt_leaks="${interrupt_leaks} ${interrupt_at}"
  done

  # Directories an earlier version left as 0700 root hide any lock below them.
  hidden_versions="${root_tree}/hidden/versions"
  run_with_root_sudo sudo mkdir -p "$hidden_versions"
  : >"${case_dir}/root-sudo.log"
  hidden_failures=""
  for args in "install 1.21.6" "install 1.21.6" "status --json" doctor; do
    # shellcheck disable=SC2086
    GOS_TEST_INSTALL_DIR="${case_dir}/hidden-go" GOS_TEST_VERSIONS_DIR="$hidden_versions" \
      run_with_root_sudo bash "$script" $args
    case "${args}:${status}:${output}" in
      install*:1:*"cannot enter ${root_tree}/hidden"*"ls -ld"*) ;;
      status*:0:*'"versions_lock":{"state":"unreadable","pid":null}'*) ;;
      doctor:0:*"warn - versions-lock: ${hidden_versions}/.gos-lock cannot be read"*) ;;
      *) hidden_failures="${hidden_failures}${args} (status ${status}): ${output}"$'\n' ;;
    esac
  done
  hidden_calls="$(<"${case_dir}/root-sudo.log")"
  find "$root_tree" ! -type l -exec "$real_chmod" u+rwX {} \;

  assert_status 0 "$install_status" "consecutive installs through sudo with umask 077" "$install_output"
  [ ! -e "${root_tree}/go.gos-lock" ] || fail "sudo umask 077 left the install lock behind"
  [ ! -e "${root_tree}/nested/versions/.gos-lock" ] || fail "sudo umask 077 left the versions lock behind"
  assert_contains "$state_output" "held|" "a lock created through sudo with umask 077 stays readable"
  for expected in other-pid=kept other-host=kept no-host=kept unwritten=kept own=released; do
    assert_contains "$release_output" "$expected" "release of an unreadable lock"
  done
  assert_contains "$interrupt_statuses" "before-1=143 after-1=143" "interrupted lock acquisition"
  [ -z "$interrupt_leaks" ] || fail "interrupted acquisition left the lock behind:${interrupt_leaks}"
  [ -z "$hidden_failures" ] || fail "versions tree under an unsearchable parent: ${hidden_failures}"
  [ -z "$hidden_calls" ] || fail "an unsearchable parent invoked sudo: ${hidden_calls}"
  [ ! -e "${case_dir}/hidden-go.gos-lock" ] || fail "an unsearchable versions tree left the install lock behind"
  pass "locks created through sudo with umask 077 are readable and only their owner releases them"

  run_with_root_sudo bash -c '
    . "$1"
    _gos_os() { printf "windows\n"; }
    lock="$2/windows.gos-lock"
    mkdir "$lock"
    chmod 000 "$lock"
    : >"$GOS_TEST_SUDO_LOG"
    _gos_release_lock_dir "$lock" true
    [ -d "$lock" ] && [ ! -s "$GOS_TEST_SUDO_LOG" ] || exit 1
    _gos_lock_is_unreadable() { rm -rf "$1"; }
    [ "$(_gos_lock_state "$lock")" = "none||" ]
  ' bash "$sourceable_script" "$case_dir"
  assert_status 0 "$status" "unreadable lock on Windows, then released while its state is read" "$output"

  # Create or remove the pid file right after each test of it.
  run_gos "$case_dir" bash -c '
    . "$1"
    [() {
      local result=0
      builtin [ "$@" || result=1
      case "$*" in
        *"$lock/pid ]")
          tests=$((tests + 1))
          if ((tests == change_at)); then
            if builtin [ "$change" = create ]; then echo "$$" >"$lock/pid"; else mv "$lock/pid" "$lock.moved"; fi
          fi
          ;;
      esac
      return "$result"
    }
    for change in create delete; do
      for change_at in 1 2 3; do
        lock="$2/$change-$change_at.gos-lock"
        tests=0
        mkdir "$lock"
        if builtin [ "$change" = delete ]; then echo "$$" >"$lock/pid"; fi
        echo "$change $change_at $(_gos_lock_state "$lock")"
      done
    done
  ' bash "$sourceable_script" "$case_dir"
  assert_contains "$output" "create 1 held|" "lock state while its pid file is created"
  assert_contains "$output" "delete 1 held|" "lock state while its pid file is removed"
  assert_not_contains "$output" "unreadable" "lock state while its pid file changes"

  unreadable_lock="${case_dir}/go.gos-lock"
  partial="${case_dir}/cache/go1.21.6.linux-amd64.tar.gz.partial"
  mkdir -p "$unreadable_lock" "${partial}.lock"
  : >"$partial"
  printf '99999999\n' >"${unreadable_lock}/pid"
  printf 'other-host.example\n' >"${unreadable_lock}/host"
  : >"${case_dir}/sudo.log"
  run_without_sudo() {
    run_gos "$case_dir" env PATH="${case_dir}/no-sudo:${fake_bin}:${original_path}" \
      GOS_TEST_SUDO_LOG="${case_dir}/sudo.log" bash "$script" "$@"
  }
  for unreadable_file in pid host; do
    chmod 000 "${unreadable_lock}/${unreadable_file}"
    run_without_sudo status
    chmod 644 "${unreadable_lock}/${unreadable_file}"
    assert_contains "$output" "Lock:         unreadable" "status with an unreadable ${unreadable_file} file"
  done
  chmod 000 "$unreadable_lock" "${partial}.lock"
  run_without_sudo status
  status_output="$output"
  run_without_sudo install 1.21.6
  install_status="$status" install_output="$output"
  run_without_sudo prune
  prune_status="$status" prune_output="$output"
  run_without_sudo self-uninstall --dry-run
  chmod 755 "${partial}.lock"
  assert_contains "$output" "Skipping active download: ${partial}" "self-uninstall with an unreadable partial lock"
  assert_contains "$output" "Skipping active download lock: ${partial}.lock" "self-uninstall with an unreadable partial lock"
  assert_contains "$status_output" "Lock:         unreadable" "status with an unreadable lock"
  assert_not_contains "$status_output" "rm -rf" "status with an unreadable lock"
  assert_status 5 "$install_status" "install with an unreadable lock" "$install_output"
  assert_contains "$install_output" "gos lock at ${unreadable_lock} cannot be read." "install with an unreadable lock"
  assert_not_contains "$install_output" "rm -rf" "install with an unreadable lock"
  assert_status 0 "$prune_status" "prune with an unreadable partial lock" "$prune_output"
  assert_file "$partial"
  [ ! -s "${case_dir}/sudo.log" ] || fail "an unreadable lock invoked sudo: $(<"${case_dir}/sudo.log")"

  (
    sleep 1
    "$real_chmod" 755 "$unreadable_lock"
    rm -rf "$unreadable_lock"
  ) &
  releaser=$!
  GOS_LOCK_WAIT=15 run_without_sudo install 1.21.6
  wait "$releaser"
  assert_status 0 "$status" "GOS_LOCK_WAIT waits for an unreadable lock" "$output"
  pass "unreadable locks are reported without sudo or rm -rf advice, and GOS_LOCK_WAIT waits for them"
fi

# A holder that releases or hands over the lock mid-probe must not leave a
# stale or pid-less reading behind.
case_dir="${test_root}/lock-confirm"
mkdir -p "$case_dir"

run_gos "$case_dir" bash -c '
  . "$1"
  lock="$2/released.gos-lock"
  mkdir "$lock"
  printf "99999991\n" >"$lock/pid"
  _gos_pid_is_running() {
    if [ "$1" = 99999991 ]; then
      printf "99999992\n" >"$lock/pid"
    else
      rm -rf "$lock"
    fi
    return 1
  }
  GOS_LOCK_WAIT=0 _gos_acquire_lock_path "$lock" install true
' bash "$sourceable_script" "$case_dir"
assert_status 0 "$status" "holders releasing mid-probe do not make the lock stale" "$output"

run_gos "$case_dir" bash -c '
  . "$1"
  lock="$2/replaced.gos-lock"
  mkdir "$lock"
  printf "99999991\n" >"$lock/pid"
  owner="$$"
  _gos_pid_is_running() {
    [ "$1" = 99999991 ] || return 0
    printf "%s\n" "$owner" >"$lock/pid"
    return 1
  }
  ! _gos_reclaim_stale_partial_lock "$lock" || { echo "reclaimed a live lock"; exit 0; }
  printf "99999991\n" >"$lock/pid"
  GOS_LOCK_WAIT=0 _gos_acquire_lock_path "$lock" install true
' bash "$sourceable_script" "$case_dir"
assert_nonzero_status "$status" "a live replacement holder blocks and is not reclaimed" "$output"
assert_contains "$output" "another gos operation is running (pid " "replacement holder is reported as held"

run_gos "$case_dir" bash -c '
  . "$1"
  lock="$2/unrecorded.gos-lock"
  mkdir "$lock"
  printf "%s\n" "$$" >"$lock/pid"
  _gos_lock_is_unreadable() {
    rm -rf "$1"
    return 1
  }
  GOS_LOCK_WAIT=0 _gos_acquire_lock_path "$lock" install true
' bash "$sourceable_script" "$case_dir"
assert_status 0 "$status" "a lock released before its pid is read is not reported without one" "$output"
pass "stale and pid-less locks are confirmed before being reported or reclaimed"

# Lock metadata is read with builtins, and the host is asked for once.
case_dir="${test_root}/helper-perf"
mkdir -p "${case_dir}/bin"
printf 'first-line\r\nsecond-line\n' >"${case_dir}/crlf.txt"
printf 'no-newline' >"${case_dir}/nonl.txt"
printf '12\00034\n' >"${case_dir}/nul.txt"
printf '%0300d\n' 0 >"${case_dir}/long.txt"
: >"${case_dir}/empty.txt"

run_gos "$case_dir" bash -c '
  . "$1"
  _gos_read_first_line "$2/crlf.txt"
  [ "$_GOS_FIRST_LINE" = "first-line" ] || { echo "crlf=$_GOS_FIRST_LINE"; exit 1; }
  _gos_read_first_line "$2/nonl.txt"
  [ "$_GOS_FIRST_LINE" = "no-newline" ] || { echo "nonl=$_GOS_FIRST_LINE"; exit 1; }
  _gos_read_first_line "$2/nul.txt"
  [ "$_GOS_FIRST_LINE" = "1234" ] || { echo "nul=$_GOS_FIRST_LINE"; exit 1; }
  _gos_read_first_line "$2/long.txt"
  [ "${#_GOS_FIRST_LINE}" -eq 256 ] || { echo "long=${#_GOS_FIRST_LINE}"; exit 1; }
  ! _gos_read_first_line "$2/empty.txt" || { echo "empty succeeded"; exit 1; }
  ! _gos_read_first_line "$2/missing.txt" || { echo "missing succeeded"; exit 1; }
' bash "$sourceable_script" "$case_dir"
assert_status 0 "$status" "builtin _gos_read_first_line handles CRLF, no-newline, NUL, oversized, empty, and missing files" "$output"

cat >"${case_dir}/bin/uname" <<'COUNT_UNAME'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GOS_TEST_UNAME_LOG"
case "${1:-}" in
  -n) printf 'memo-host\n' ;;
  -m) printf 'arm64\n' ;;
  *) printf 'Darwin\n' ;;
esac
COUNT_UNAME
cat >"${case_dir}/bin/sed" <<'COUNT_SED'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GOS_TEST_SED_LOG"
exit 1
COUNT_SED
chmod +x "${case_dir}/bin/uname" "${case_dir}/bin/sed"
: >"${case_dir}/uname.log"
: >"${case_dir}/sed.log"
run_gos "$case_dir" env PATH="${case_dir}/bin:${fake_bin}:${original_path}" \
  GOS_TEST_UNAME_LOG="${case_dir}/uname.log" GOS_TEST_SED_LOG="${case_dir}/sed.log" bash -c '
  . "$1"
  _gos_acquire_lock_path "$2/one.gos-lock" install true
  _gos_acquire_lock_path "$2/two.gos-lock" versions true
  case "$(_gos_lock_state "$2/one.gos-lock")" in "held|$$|"*) ;; *) exit 1 ;; esac
  _gos_release_lock
  _gos_acquire_partial_lock "$2/feed.partial.lock"
  _gos_release_partial_lock
  [ ! -e "$2/one.gos-lock" ] && [ ! -e "$2/two.gos-lock" ] && [ ! -e "$2/feed.partial.lock" ]
' bash "$sourceable_script" "$case_dir"
assert_status 0 "$status" "locks are taken, read, and released without sed" "$output"
[ ! -s "${case_dir}/sed.log" ] || fail "lock metadata was read with sed: $(cat "${case_dir}/sed.log")"
uname_n_count="$(grep -cx -- '-n' "${case_dir}/uname.log" || true)"
[ "$uname_n_count" -eq 1 ] || fail "expected uname -n once across dual-lock acquire, read, and release, got ${uname_n_count}"
pass "lock metadata is read without sed and the lock host is resolved once"

: >"${case_dir}/uname.log"
run_gos "$case_dir" env PATH="${case_dir}/bin:${fake_bin}:${original_path}" \
  GOS_TEST_UNAME_LOG="${case_dir}/uname.log" GOS_LOCK_WAIT=1 bash -c '
  . "$1"
  mkdir "$2/held.gos-lock"
  printf "%s\n" "$$" >"$2/held.gos-lock/pid"
  printf "memo-host\n" >"$2/held.gos-lock/host"
  _gos_acquire_lock_path "$2/held.gos-lock" install true
' bash "$sourceable_script" "$case_dir"
assert_status 5 "$status" "a held lock still fails after GOS_LOCK_WAIT" "$output"
uname_n_count="$(grep -cx -- '-n' "${case_dir}/uname.log" || true)"
[ "$uname_n_count" -eq 1 ] || fail "expected uname -n once while waiting for a held lock, got ${uname_n_count}"
pass "waiting for a held lock resolves the host once"

# uutils mkdir can report success to two callers racing for one directory. This
# mkdir always does, so only the pid file can decide who owns the lock.
case_dir="${test_root}/lock-mkdir-race"
mkdir -p "${case_dir}/bin" "${case_dir}/release-bin" "${case_dir}/cache" "${case_dir}/go.gos-lock"
cat >"${case_dir}/bin/mkdir" <<'RACY_MKDIR'
#!/usr/bin/env bash
case "${!#}" in
  *.gos-lock | *.partial.lock | *.partial.lock.reclaim) [ ! -d "${!#}" ] || exit 0 ;;
esac
exec "$GOS_TEST_REAL_MKDIR" "$@"
RACY_MKDIR
# Another process claims the lock just before its directory is removed.
cat >"${case_dir}/release-bin/rmdir" <<'RACY_RMDIR'
#!/usr/bin/env bash
printf '4242\n' >"${!#}/pid"
exec "$GOS_TEST_REAL_RMDIR" "$@"
RACY_RMDIR
chmod +x "${case_dir}/bin/mkdir" "${case_dir}/release-bin/rmdir"
run_racing() {
  local racing_bin="$1"
  shift
  run_gos "$case_dir" env PATH="${case_dir}/${racing_bin}:${fake_bin}:${original_path}" \
    GOS_TEST_REAL_MKDIR="$real_mkdir" GOS_TEST_REAL_RMDIR="$(command -v rmdir)" "$@"
}

printf '%s\n' "$$" >"${case_dir}/go.gos-lock/pid"
run_racing bin bash "$script" install 1.21.6
assert_status 5 "$status" "install that loses the mkdir race" "$output"
assert_contains "$output" "another gos operation is running (pid $$)" "the mkdir race loser names the holder"
[ "$(<"${case_dir}/go.gos-lock/pid")" = "$$" ] || fail "the mkdir race loser replaced the holder's pid"
[ ! -s "${case_dir}/urls.log" ] || fail "the mkdir race loser accessed the network"

run_racing bin bash -c '
  . "$1"
  holder="$3"
  check_lost() {
    local lock="$1"
    shift
    mkdir -p "$lock"
    printf "%s\n" "$holder" >"$lock/pid"
    if "$@" 2>/dev/null; then echo "$lock: claimed twice"; fi
    _gos_release_partial_lock
    _gos_release_lock
    [ "$(cat "$lock/pid")" = "$holder" ] || echo "$lock: holder lost its pid"
  }
  GOS_VERSIONS_DIR="$2/versions"
  check_lost "$2/versions/.gos-lock" _gos_acquire_versions_lock
  check_lost "$2/cache/go.tar.gz.partial.lock" _gos_acquire_partial_lock "$2/cache/go.tar.gz.partial.lock"
' bash "$sourceable_script" "$case_dir" "$$"
assert_status 0 "$status" "versions and partial locks that lose the mkdir race" "$output"
[ -z "$output" ] || fail "versions and partial locks that lose the mkdir race: ${output}"

run_racing release-bin bash -c '
  . "$1"
  for pid_written in true false; do
    lock="$2/release-${pid_written}.gos-lock"
    mkdir "$lock"
    [ "$pid_written" = false ] || printf "%s\n" "$$" >"$lock/pid"
    _gos_release_lock_dir "$lock" "$pid_written"
    [ "$(cat "$lock/pid" 2>/dev/null)" = 4242 ] || echo "pid_written=$pid_written deleted another claim"
  done
' bash "$sourceable_script" "$case_dir"
assert_status 0 "$status" "release during another claim" "$output"
[ -z "$output" ] || fail "release during another claim: ${output}"

# The holder may delete its pid right after our claim failed. That is a release
# in progress, not a directory nobody can write to.
run_racing bin bash -c '
  . "$1"
  eval "real$(declare -f _gos_claim_pid_file)"
  _gos_claim_pid_file() {
    local claim_status=0
    printf "4242\n" >"$1"
    real_gos_claim_pid_file "$1" || claim_status=$?
    rm -f "$1"
    return "$claim_status"
  }
  mkdir "$2/releasing.gos-lock"
  _gos_acquire_lock_path "$2/releasing.gos-lock" install true
' bash "$sourceable_script" "$case_dir"
assert_status 5 "$status" "claim lost to a holder that is releasing" "$output"

# A full disk leaves no pid, but the lock is still taken and released.
run_gos "$case_dir" bash -c '
  . "$1"
  _gos_claim_pid_file() { return 3; }
  _gos_acquire_lock_path "$2/full-disk.gos-lock" install true
  [ "$GOS_LOCK_DIR" = "$2/full-disk.gos-lock" ] && [ -d "$GOS_LOCK_DIR" ] || exit 1
  _gos_release_lock
  [ ! -e "$2/full-disk.gos-lock" ]
' bash "$sourceable_script" "$case_dir"
assert_status 0 "$status" "lock without room for a pid" "$output"

# The lock can come and go between both mkdir attempts and the check after them.
mkdir -p "${case_dir}/brief-bin"
cat >"${case_dir}/brief-bin/mkdir" <<'BRIEF_MKDIR'
#!/usr/bin/env bash
case "${!#}" in
  *.gos-lock)
    printf 'x' >>"$GOS_TEST_MKDIR_CALLS"
    if [ "$(wc -c <"$GOS_TEST_MKDIR_CALLS" | tr -d ' ')" -le 2 ]; then
      echo "mkdir: ${!#}: File exists" >&2
      exit 1
    fi
    ;;
esac
exec "$GOS_TEST_REAL_MKDIR" "$@"
BRIEF_MKDIR
chmod +x "${case_dir}/brief-bin/mkdir"
run_racing brief-bin env GOS_TEST_MKDIR_CALLS="${case_dir}/mkdir-calls" \
  bash -c '. "$1"; _gos_acquire_lock_path "$2" install true; [ -s "$2/pid" ]' \
  bash "$sourceable_script" "${case_dir}/brief.gos-lock"
assert_status 0 "$status" "lock released between two mkdir attempts" "$output"

# Two processes that find the same crashed download must not both reclaim it.
run_racing bin bash -c '
  . "$1"
  lock="$2/cache/go1.21.6.tar.gz.partial.lock"
  mkdir -p "$lock" "$lock.reclaim"
  printf "99999999\n" >"$lock/pid"
  printf "%s\n" "$3" >"$lock.reclaim/pid"
  if _gos_reclaim_stale_partial_lock "$lock"; then echo "reclaimed during another reclaim"; fi
  [ "$(cat "$lock/pid")" = 99999999 ] || echo "the crashed lock changed"
' bash "$sourceable_script" "$case_dir" "$$"
assert_status 0 "$status" "partial lock reclaimed by another process" "$output"
[ -z "$output" ] || fail "partial lock reclaimed by another process: ${output}"
reclaim_guard="${case_dir}/cache/go1.21.6.tar.gz.partial.lock.reclaim"
run_gos "$case_dir" bash "$script" prune
[ "$(<"${reclaim_guard}/pid")" = "$$" ] || fail "prune removed a live reclaim guard: ${output}"
printf '99999999\n' >"${reclaim_guard}/pid"
run_gos "$case_dir" bash "$script" prune
[ ! -e "$reclaim_guard" ] || fail "prune kept a crashed reclaim guard: ${output}"
# A crash can leave an empty pid, and a later process can reuse a recorded one.
mkdir "$reclaim_guard"
: >"${reclaim_guard}/pid"
run_gos "$case_dir" bash "$script" prune
[ -e "${reclaim_guard}/pid" ] || fail "prune removed a new reclaim guard with no pid yet: ${output}"
for guard_pid in "" "$$"; do
  mkdir -p "$reclaim_guard"
  printf '%s' "$guard_pid" >"${reclaim_guard}/pid"
  touch -t 202001010000 "${reclaim_guard}/pid" "$reclaim_guard"
  run_gos "$case_dir" bash "$script" prune
  [ ! -e "$reclaim_guard" ] || fail "prune kept an old reclaim guard with pid '${guard_pid}': ${output}"
done

# gos 1.14 and older hold the guard as an empty directory. While any guard is
# live, the .partial it protects stays, and the dry run says so.
partial="${case_dir}/cache/go1.21.6.tar.gz.partial"
for guard_pid in "" "$$"; do
  mkdir -p "$reclaim_guard" "${partial}.lock"
  printf '99999999\n' >"${partial}.lock/pid"
  printf 'part1-' >"$partial"
  [ -z "$guard_pid" ] || printf '%s\n' "$guard_pid" >"${reclaim_guard}/pid"
  for clean_command in prune "self-uninstall --dry-run" self-uninstall; do
    cp "$script" "${case_dir}/gos-copy"
    # shellcheck disable=SC2086 # The command and its flag are two words.
    run_gos "$case_dir" bash "${case_dir}/gos-copy" $clean_command
    assert_status 0 "$status" "${clean_command} with a live reclaim guard" "$output"
    [ -d "$reclaim_guard" ] && [ -f "$partial" ] && [ -f "${partial}.lock/pid" ] \
      || fail "${clean_command} removed a live reclaim guard (pid '${guard_pid}') or its download: ${output}"
    assert_not_contains "$output" "emove cache file" "${clean_command} with a live reclaim guard"
    [ "$clean_command" = prune ] \
      || assert_contains "$output" "Skipping active reclaim lock: ${reclaim_guard}" "${clean_command} reports a live reclaim guard"
  done
  rm -rf "$reclaim_guard"
done

# A crash while reclaiming does not stop the next install from resuming, and a
# single prune removes everything.
# shellcheck disable=SC2016 # The child shell expands them.
for clean_command in '_gos_acquire_partial_lock "$2.lock" && [ "$(cat "$2.lock/pid")" = "$$" ]' \
  'cmd_prune && [ ! -e "$2" ] && [ ! -e "$2.lock" ]'; do
  mkdir -p "$reclaim_guard" "${partial}.lock"
  printf '99999999\n' | tee "${partial}.lock/pid" "${reclaim_guard}/pid" >"${reclaim_guard}/old"
  printf 'part1-' >"$partial"
  run_gos "$case_dir" bash -c '. "$1"; eval "$3"' bash "$sourceable_script" "$partial" "$clean_command"
  assert_status 0 "$status" "crashed reclaim guard: ${clean_command}" "$output"
  [ ! -e "$reclaim_guard" ] || fail "crashed reclaim guard left behind: ${clean_command}"
done

# run_partial <commands>: run them with $lock, $guard, $partial and the pid of a
# live process in $live. after_check changes the files right after a lock or guard
# was seen to be left from a crash.
run_partial() {
  rm -rf "$reclaim_guard" "$partial" "${partial}.lock"
  # shellcheck disable=SC2016 # The child shell expands them.
  run_gos "$case_dir" env GOS_TEST_REAL_MKDIR="$real_mkdir" bash -c '
    . "$1"
    partial="$2" lock="$2.lock" guard="$2.lock.reclaim" live="$3"
    after_check() {
      checked="$1" change="$2"
      eval "real$(declare -f _gos_partial_lock_is_crashed)"
      _gos_partial_lock_is_crashed() {
        real_gos_partial_lock_is_crashed "$@" || return 1
        [ "$1" != "$checked" ] || eval "$change"
      }
    }
    put() { mkdir -p "$1"; printf "%s\n" "$2" >"$1/pid"; }
    has() { [ "$(cat "$1/pid")" = "$2" ]; }
    '"$1" bash "$sourceable_script" "$partial" "$$"
}

# shellcheck disable=SC2016
{
  # The guard is cleared and replaced while we reclaim, as after a long suspend.
  run_partial '
    put "$lock" 99999999
    after_check "$lock" "rm -rf \"\$guard\" \"\$lock\"; put \"\$guard\" \$live; put \"\$lock\" \$live"
    ! _gos_acquire_partial_lock "$lock" && has "$lock" "$live" && has "$guard" "$live"'
  assert_status 0 "$status" "a reclaimer that lost its guard leaves the new lock alone" "$output"

  run_partial '
    put "$lock" 99999999; : >"$partial"
    after_check "$lock" "[ ! . -ef \"\$guard\" ] || { rm -rf \"\$guard\" \"\$lock\"; put \"\$guard\" \$live; put \"\$lock\" \$live; }"
    ! _gos_clean_partial "$partial" false && [ -e "$partial" ] && has "$lock" "$live"'
  assert_status 0 "$status" "a cleaner that lost its guard keeps the .partial" "$output"

  # gos 1.14 takes the guard, which it keeps empty, right after our check.
  run_partial '
    put "$guard" 99999999
    after_check "$guard" "rm \"\$guard/pid\""
    ! _gos_clear_crashed_reclaim_guard "$guard" && [ -d "$guard" ]'
  assert_status 0 "$status" "a late cleaner leaves a new guard alone" "$output"

  # Only prune and self-uninstall clear an old guard whose process is alive.
  run_partial '
    put "$lock" 99999999; put "$guard" "$live"
    touch -t 202001010000 "$guard/pid" "$guard"
    ! _gos_acquire_partial_lock "$lock" && has "$guard" "$live" && cmd_prune && [ ! -e "$guard" ] && [ ! -e "$lock" ]'
  assert_status 0 "$status" "an install keeps an old guard whose process is alive" "$output"

  # The holder releases the lock right after prune failed to take it.
  for clean_command in cmd_prune cmd_self_uninstall; do
    run_partial '
      put "$lock" "$live"; : >"$partial"
      eval "real$(declare -f _gos_acquire_partial_lock)"
      _gos_acquire_partial_lock() {
        real_gos_acquire_partial_lock "$1" || { rm -rf "$lock"; return 1; }
      }
      _gos_self_path() { return 1; }
      '"$clean_command"' && [ -e "$partial" ]'
    assert_status 0 "$status" "${clean_command} deletes a .partial only under its lock" "$output"
    assert_contains "$output" "Skipping active download: ${partial}" "${clean_command} reports a .partial in use"
  done

  # A lock without a pid is in use at first and a crash after 60 seconds.
  run_partial '
    mkdir "$lock"
    ! _gos_acquire_partial_lock "$lock" || exit 1
    _GOS_PARTIAL_LOCK_DIR="$lock"
    _gos_release_partial_lock
    [ -d "$lock" ] || exit 1
    touch -t 203801010000 "$lock"
    ! _gos_acquire_partial_lock "$lock" && [ -d "$lock" ] || exit 1
    touch -t 202001010000 "$lock"
    _gos_acquire_partial_lock "$lock" && has "$lock" "$$"'
  assert_status 0 "$status" "partial lock without a pid" "$output"
  run_partial 'mkdir "$lock"; : >"$partial"; touch -t 202001010000 "$lock" "$partial"; cmd_prune; [ ! -e "$lock" ] && [ ! -e "$partial" ]'
  assert_status 0 "$status" "prune clears an old partial lock without a pid" "$output"
  # Ctrl-C reaches every process: the one that runs mkdir and gos itself.
  run_partial '
    mkdir() { "$GOS_TEST_REAL_MKDIR" "$@" && sh -c "kill -TERM \$PPID $$"; }
    _gos_acquire_partial_lock "$lock"
    sleep 5'
  assert_status 143 "$status" "interrupt while taking a partial lock" "$output"
  [ ! -e "${partial}.lock" ] || fail "an interrupt left a partial lock behind"
  run_partial '
    _gos_acquire_partial_lock "$lock"
    rm() { command rm "$@"; [ "${2:-}" != "$lock/pid" ] || sh -c "kill -TERM \$PPID $$"; }
    _gos_release_partial_lock
    sleep 5'
  assert_status 143 "$status" "interrupt while releasing a partial lock" "$output"
  [ ! -e "${partial}.lock" ] || fail "an interrupt while releasing left a partial lock behind"

  run_partial '
    put "$lock" 99999999; put "$partial.elsewhere" 99999999; ln -s "$partial.elsewhere" "$guard"
    ! _gos_acquire_partial_lock "$lock" && cmd_prune && [ -L "$guard" ] && has "$partial.elsewhere" 99999999'
  assert_status 0 "$status" "a symlinked reclaim guard is not followed" "$output"
  rm -rf "${partial}.elsewhere"

  # gos 1.14 may be downloading without a pid, or one may appear after our check.
  run_partial '
    mkdir "$lock"; : >"$partial"
    touch -t 202001010000 "$lock"
    ! _gos_acquire_partial_lock "$lock" && [ -d "$lock" ] || exit 1
    rm "$partial"
    after_check "$lock" "put \"\$lock\" \$live"
    ! _gos_acquire_partial_lock "$lock" && has "$lock" "$live"'
  assert_status 0 "$status" "a partial lock without a pid can still be in use" "$output"

  # Failed mkdirs can be releases, unless nothing else can be created either.
  run_partial '
    printf xxx >"$partial.tries"
    mkdir() {
      [ "$1" = "$lock" ] && [ -s "$partial.tries" ] || { "$GOS_TEST_REAL_MKDIR" "$@"; return; }
      tries=$(cat "$partial.tries")
      printf %s "${tries%x}" >"$partial.tries"
      return 1
    }
    _gos_acquire_partial_lock "$lock" && has "$lock" "$$"'
  assert_status 0 "$status" "a lock released after each mkdir is tried again" "$output"
  rm -f "${partial}.tries"
  [ -z "$(find "${case_dir}/cache" -name '*.partial.lock.*')" ] || fail "a probe directory was left behind"
  run_partial '_gos_claim_pid_file() { return 1; }; : >"$partial"; cmd_prune && [ ! -e "$partial" ] && [ ! -e "$lock" ]'
  assert_status 0 "$status" "prune without room for a pid file" "$output"
  for lock_pid in "" 99999999; do
    run_partial '
      : >"$partial"
      [ -z "'"$lock_pid"'" ] || put "$lock" 99999999
      mkdir() { return 1; }
      cmd_prune && [ ! -e "$partial" ]'
    assert_status 0 "$status" "prune without room for a lock (crashed lock: '${lock_pid}')" "$output"
  done

  # If the .partial cannot be moved into the guard, it is deleted under the guard.
  run_partial '
    put "$lock" 99999999; : >"$partial"
    mv() { [ "$2" != "$partial" ] || return 1; command mv "$@"; }
    rm() {
      [ "$2" != "$partial" ] || has "$guard" "$$" || echo "deleted without the guard"
      command rm "$@"
    }
    _gos_clean_partial "$partial" false && [ ! -e "$partial" ] && [ ! -e "$lock" ] && [ ! -e "$guard" ]'
  assert_status 0 "$status" "a .partial that cannot be moved" "$output"
  assert_not_contains "$output" "deleted without the guard" "a .partial that cannot be moved"
  run_partial '
    put "$lock" 99999999; : >"$partial"
    mv() { [ "$2" != "$partial" ] || return 1; command mv "$@"; }
    rm() { [ "$2" != "$partial" ] || { echo "rm: Permission denied" >&2; return 1; }; command rm "$@"; }
    ! _gos_clean_partial "$partial" false && [ -e "$partial" ] && has "$lock" 99999999 && [ ! -e "$guard" ]'
  assert_status 0 "$status" "a .partial that cannot be deleted" "$output"
  assert_contains "$output" "Permission denied" "a .partial that cannot be deleted"

  # Another gos clears the crashed guard or lock first.
  for cleared in guard lock; do
    run_partial '
      put "$'"$cleared"'" 99999999
      _gos_self_path() { return 1; }
      after_check "$'"$cleared"'" "rm -rf \"\$'"$cleared"'\""
      cmd_self_uninstall'
    assert_status 0 "$status" "self-uninstall when another gos clears the ${cleared} first" "$output"
  done

  # A stray file in a crashed guard does not block the lock for good.
  for clean_command in cmd_prune cmd_self_uninstall '_gos_acquire_partial_lock "$lock" && _gos_release_partial_lock && rm "$partial"'; do
    for guard_pid in "" 99999999; do
      run_partial '
        put "$lock" 99999999; put "$guard" 99999999; : >"$partial"
        : >"$guard/.DS_Store"; : >"$guard/stray file"
        [ -n "'"$guard_pid"'" ] || { rm "$guard/pid"; touch -t 202001010000 "$guard"; }
        _gos_self_path() { return 1; }
        { '"$clean_command"'; } && [ ! -e "$guard" ] && [ ! -e "$lock" ] && [ ! -e "$partial" ]'
      assert_status 0 "$status" "stray files in a crashed guard (pid '${guard_pid}'): ${clean_command}" "$output"
    done
  done
  # A late cleaner does not take the pid of a new owner.
  run_partial '
    mkdir "$guard"; : >"$guard/.DS_Store"; touch -t 202001010000 "$guard"
    after_check "$guard" "put \"\$guard\" \$live"
    ! _gos_clear_crashed_reclaim_guard "$guard" && has "$guard" "$live"'
  assert_status 0 "$status" "a late cleaner keeps the pid of a new guard" "$output"

  # A crashed lock that cannot be cleared does not keep its .partial.
  run_partial 'put "$lock" 99999999; : >"$lock/.DS_Store"; : >"$partial"; cmd_prune; [ ! -e "$partial" ] && has "$lock" 99999999'
  assert_status 0 "$status" "prune with a stray file in a crashed lock" "$output"
  assert_not_contains "$output" "Skipping active" "prune with a stray file in a crashed lock"
  if ! readonly_bit_enforced "${case_dir}/cache"; then
    skip_assertion "read-only partial lock cases skipped: this filesystem does not enforce the read-only bit"
  else
    run_partial 'put "$lock" 99999999; : >"$partial"; chmod 555 "$lock"; cmd_prune; [ ! -e "$partial" ] && has "$lock" 99999999'
    chmod 755 "${partial}.lock"
    assert_status 0 "$status" "prune with a crashed lock of another user" "$output"
    # As sudo gos 1.14 leaves it with umask 077. Only an empty one can go.
    run_partial '
      mkdir "$guard"; chmod 000 "$guard"
      cmd_prune; [ -d "$guard" ] || exit 1
      touch -t 202001010000 "$guard"
      cmd_prune; [ ! -e "$guard" ] || exit 1
      put "$guard" 99999999; touch -t 202001010000 "$guard"; chmod 000 "$guard"
      cmd_prune; chmod 755 "$guard"; has "$guard" 99999999'
    assert_status 0 "$status" "prune with an unreadable reclaim guard" "$output"
    for clean_command in prune self-uninstall; do
      cp "$script" "${case_dir}/gos-copy"
      run_partial ': >"$partial"; chmod 555 "${partial%/*}"'
      run_gos "$case_dir" bash "${case_dir}/gos-copy" "$clean_command"
      chmod 755 "${case_dir}/cache"
      assert_status 1 "$status" "${clean_command} with a read-only cache" "$output"
      assert_contains "$output" "ermission denied" "${clean_command} names the read-only cache error"
      [ -e "${case_dir}/gos-copy" ] || fail "self-uninstall removed the script although the cache stayed"
    done
  fi

  # Without room for a pid, cleaning must still free the space, as the dry run says.
  for clean_command in cmd_prune cmd_self_uninstall; do
    run_partial '
      _gos_claim_pid_file() { return 3; }
      _gos_self_path() { return 1; }
      put "$lock" 99999999; put "$guard" 99999999; : >"$partial"
      '"$clean_command"' --dry-run | sed "s/Would remove/Removed/" >"$1.dry"
      '"$clean_command"' >"$1.real" || exit 1
      [ ! -e "$partial" ] && [ ! -e "$lock" ] && [ ! -e "$guard" ] || exit 1
      ! diff "$1.dry" "$1.real" | grep "go1.21.6"'
    assert_status 0 "$status" "${clean_command} on a full disk" "$output"
  done
}
pass "partial locks survive late cleaners, lost guards, interrupts and full disks"

# The winner records its pid after our own write failed, right before sudo runs.
mkdir -p "${case_dir}/sudo-bin" "${case_dir}/sudo-probe"
if ! readonly_bit_enforced "${case_dir}/sudo-probe"; then
  skip_assertion "root-owned mkdir race skipped: this filesystem does not enforce the read-only bit"
else
  cat >"${case_dir}/sudo-bin/sudo" <<'RACY_SUDO'
#!/usr/bin/env bash
"$GOS_TEST_REAL_CHMOD" 755 "$GOS_TEST_RACED_LOCK"
printf '%s\n' "$GOS_TEST_HOLDER" >"${GOS_TEST_RACED_LOCK}/pid"
"$@"
status=$?
if [ -n "${GOS_TEST_HOLDER_RELEASES:-}" ]; then
  rm -f "${GOS_TEST_RACED_LOCK}/pid"
  "$GOS_TEST_REAL_CHMOD" 555 "$GOS_TEST_RACED_LOCK"
fi
exit "$status"
RACY_SUDO
  chmod +x "${case_dir}/sudo-bin/sudo"
  raced_lock="${case_dir}/sudo.gos-lock"
  mkdir "$raced_lock"
  chmod 555 "$raced_lock"
  run_racing sudo-bin env PATH="${case_dir}/sudo-bin:${case_dir}/bin:${fake_bin}:${original_path}" \
    GOS_TEST_REAL_CHMOD="$real_chmod" GOS_TEST_RACED_LOCK="$raced_lock" GOS_TEST_HOLDER="$$" \
    bash -c '. "$1"; _gos_acquire_lock_path "$2" install true' bash "$sourceable_script" "$raced_lock"
  [ "$status" -ne 0 ] || fail "a root-owned lock was claimed twice: ${output}"
  assert_contains "$output" "another gos operation is running (pid $$)" "root-owned mkdir race"
  [ "$(<"${raced_lock}/pid")" = "$$" ] || fail "sudo replaced the holder's pid"
  rm -f "${raced_lock}/pid"
  chmod 555 "$raced_lock"
  run_racing sudo-bin env PATH="${case_dir}/sudo-bin:${case_dir}/bin:${fake_bin}:${original_path}" \
    GOS_TEST_REAL_CHMOD="$real_chmod" GOS_TEST_RACED_LOCK="$raced_lock" GOS_TEST_HOLDER="$$" GOS_TEST_HOLDER_RELEASES=1 \
    bash -c '. "$1"; _gos_acquire_lock_path "$2" install true' bash "$sourceable_script" "$raced_lock"
  assert_status 5 "$status" "sudo claim lost to a holder that is releasing" "$output"
  chmod 755 "$raced_lock"
fi
pass "a lock has one owner even when mkdir succeeds for two callers"

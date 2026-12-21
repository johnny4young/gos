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

  schema_validator="${test_root}/validate-lock-schema.py"
  cat >"$schema_validator" <<'PY'
import json, re, sys

def kind_ok(value, kind):
    return {
        "null": value is None,
        "boolean": isinstance(value, bool),
        "integer": isinstance(value, int) and not isinstance(value, bool),
        "number": isinstance(value, (int, float)) and not isinstance(value, bool),
        "string": isinstance(value, str),
        "object": isinstance(value, dict),
        "array": isinstance(value, list),
    }[kind]

def check(value, schema, path, errors):
    kinds = schema.get("type")
    if kinds is not None:
        kinds = kinds if isinstance(kinds, list) else [kinds]
        if not any(kind_ok(value, k) for k in kinds):
            errors.append(f"{path}: expected {kinds}, got {json.dumps(value)[:80]}")
            return
    if "enum" in schema and value not in schema["enum"]:
        errors.append(f"{path}: {json.dumps(value)} not in {schema['enum']}")
    if "pattern" in schema and isinstance(value, str) and not re.search(schema["pattern"], value):
        errors.append(f"{path}: {json.dumps(value)} does not match {schema['pattern']}")
    if "minimum" in schema and isinstance(value, (int, float)) and not isinstance(value, bool) and value < schema["minimum"]:
        errors.append(f"{path}: {value} below minimum {schema['minimum']}")
    if isinstance(value, dict):
        props = schema.get("properties", {})
        for key, item in value.items():
            if key in props:
                check(item, props[key], f"{path}.{key}", errors)
            elif schema.get("additionalProperties") is False:
                errors.append(f"{path}: unexpected field {key}")
        for key in schema.get("required", []):
            if key not in value:
                errors.append(f"{path}: missing required field {key}")
    if isinstance(value, list) and "items" in schema:
        for index, item in enumerate(value):
            check(item, schema["items"], f"{path}[{index}]", errors)

schema = json.load(open(sys.argv[1]))
document = json.loads(sys.stdin.read())
errors = []
check(document, schema, "$", errors)
for error in errors:
    print(error)
sys.exit(1 if errors else 0)
PY

  validate_lock_schema() {
    local schema_name="$1" document="$2" label="$3"
    assert_json "$document" "$label"
    if ! command -v python3 >/dev/null 2>&1; then
      return 0
    fi
    local report
    if ! report=$(printf '%s\n' "$document" | python3 "$schema_validator" "${repo_root}/docs/schema/${schema_name}.schema.json" 2>&1); then
      fail "${label}: schema validation failed (${schema_name}): ${report}. Output: ${document}"
    fi
  }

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

  mkdir -p "${versions_dir}.gos-lock"
  printf '%s\n' "$$" >"${versions_dir}.gos-lock/pid"

  for cmd_args in "install 1.21.6" "use 1.21.6" "uninstall 1.21.6" "rollback" "prune --rollback"; do
    # shellcheck disable=SC2086 # Intentional word splitting for subcommand arguments.
    GOS_TEST_INSTALL_DIR="$root_b" GOS_TEST_VERSIONS_DIR="$versions_dir" \
      run_gos "$case_dir" bash "$script" $cmd_args
    assert_status 5 "$status" "shared versions lock blocks ${cmd_args}" "$output"
    assert_contains "$output" "another gos operation is running" "shared versions lock message (${cmd_args})"
    assert_contains "$output" "${versions_dir}.gos-lock" "shared versions lock path (${cmd_args})"
    [ ! -e "${root_b}.gos-lock" ] || fail "blocked ${cmd_args} left ${root_b}.gos-lock orphaned"
  done

  GOS_TEST_INSTALL_DIR="$root_b" GOS_TEST_VERSIONS_DIR="$versions_dir" \
    GOS_TEST_STDERR_FILE="${case_dir}/json-lock-stderr" \
    run_gos "$case_dir" bash "$script" prune --rollback --json
  assert_status 5 "$status" "shared versions lock JSON exit code" "$output"
  validate_lock_schema error "$output" "shared versions lock JSON error"
  assert_contains "$output" '"code":"lock"' "shared versions lock JSON code"
  [ ! -e "${root_b}.gos-lock" ] || fail "blocked JSON prune left ${root_b}.gos-lock orphaned"

  # Dry runs must stay unblocked even while the shared versions lock is held.
  GOS_TEST_INSTALL_DIR="$root_b" GOS_TEST_VERSIONS_DIR="$versions_dir" \
    run_gos "$case_dir" bash "$script" rollback --dry-run
  assert_status 0 "$status" "rollback --dry-run ignores shared versions lock" "$output"
  GOS_TEST_INSTALL_DIR="$root_b" GOS_TEST_VERSIONS_DIR="$versions_dir" \
    run_gos "$case_dir" bash "$script" prune --rollback --dry-run
  assert_status 0 "$status" "prune --rollback --dry-run ignores shared versions lock" "$output"
  rm -rf "${versions_dir}.gos-lock"
  pass "shared GOS_VERSIONS_DIR lock serializes mutating commands across distinct roots without stranding install locks"

  # 2. Stale shared versions lock: exit 5 naming the lock, stale > held
  # precedence in status --json, both locks shown in status text, and
  # versions-lock warn check in doctor --json (all schema-validated).
  mkdir -p "${versions_dir}.gos-lock"
  printf '99999999\n' >"${versions_dir}.gos-lock/pid"
  GOS_TEST_INSTALL_DIR="$root_b" GOS_TEST_VERSIONS_DIR="$versions_dir" \
    run_gos "$case_dir" bash "$script" install 1.21.6
  assert_status 5 "$status" "stale shared versions lock blocks install" "$output"
  assert_contains "$output" "stale gos lock found at ${versions_dir}.gos-lock" "stale shared versions lock error"
  [ ! -e "${root_b}.gos-lock" ] || fail "stale shared versions lock left ${root_b}.gos-lock behind"

  mkdir -p "${root_b}.gos-lock"
  printf '%s\n' "$$" >"${root_b}.gos-lock/pid"

  GOS_TEST_INSTALL_DIR="$root_b" GOS_TEST_VERSIONS_DIR="$versions_dir" \
    GOS_TEST_STDERR_FILE="${case_dir}/status-stderr" \
    run_gos "$case_dir" bash "$script" status --json
  assert_status 0 "$status" "status --json with held install + stale versions lock" "$output"
  validate_lock_schema status "$output" "status --json stale > held"
  assert_contains "$output" '"lock":{"state":"stale","pid":99999999}' "status --json stale beats held"

  GOS_TEST_INSTALL_DIR="$root_b" GOS_TEST_VERSIONS_DIR="$versions_dir" \
    run_gos "$case_dir" bash "$script" status
  assert_status 0 "$status" "status text with both locks" "$output"
  assert_contains "$output" "Lock:         held by PID $$" "status text shows install lock"
  assert_contains "$output" "Versions lock: stale (remove with: rm -rf \"${versions_dir}.gos-lock\")" "status text shows versions lock"

  GOS_TEST_INSTALL_DIR="$root_b" GOS_TEST_VERSIONS_DIR="$versions_dir" \
    GOS_TEST_STDERR_FILE="${case_dir}/doctor-stderr" \
    run_gos "$case_dir" bash "$script" doctor --json
  validate_lock_schema doctor "$output" "doctor --json versions-lock warn"
  assert_contains "$output" '"name":"versions-lock","status":"warn"' "doctor --json emits versions-lock warn"
  assert_contains "$output" "${versions_dir}.gos-lock" "doctor --json fix names versions lock"

  rm -rf "${root_b}.gos-lock" "${versions_dir}.gos-lock"
  pass "stale shared versions lock blocks mutations and is surfaced by status and doctor with stale > held precedence"

  # 3. gos run / gos each installing a missing version in shared GOS_VERSIONS_DIR
  # respect the versions lock and release both locks before exec/completion.
  case_dir="${test_root}/shared-versions-run-each"
  versions_dir="${case_dir}/shared/versions"
  root_b="${case_dir}/roots/go-b"
  mkdir -p "$(dirname "$root_b")" "$versions_dir"
  mkdir -p "${versions_dir}.gos-lock"
  printf '%s\n' "$$" >"${versions_dir}.gos-lock/pid"
  GOS_TEST_INSTALL_DIR="$root_b" GOS_TEST_VERSIONS_DIR="$versions_dir" \
    run_gos "$case_dir" bash "$script" run 1.21.6 -- true
  assert_status 5 "$status" "gos run blocked by shared versions lock" "$output"
  [ ! -e "${root_b}.gos-lock" ] || fail "blocked gos run left install lock behind"
  rm -rf "${versions_dir}.gos-lock"

  GOS_TEST_INSTALL_DIR="$root_b" GOS_TEST_VERSIONS_DIR="$versions_dir" \
    run_gos "$case_dir" bash "$script" run 1.21.6 -- bash -c 'test ! -e "$1" && test ! -e "$2"' _ "${root_b}.gos-lock" "${versions_dir}.gos-lock"
  assert_status 0 "$status" "gos run installs and releases both locks before exec" "$output"
  [ -x "${versions_dir}/go1.21.6/bin/go" ] || fail "gos run did not install go1.21.6"
  [ ! -e "${root_b}.gos-lock" ] || fail "gos run left install lock behind"
  [ ! -e "${versions_dir}.gos-lock" ] || fail "gos run left versions lock behind"

  GOS_TEST_INSTALL_DIR="$root_b" GOS_TEST_VERSIONS_DIR="$versions_dir" \
    run_gos "$case_dir" bash "$script" each 1.21.6 -- true
  assert_status 0 "$status" "gos each succeeds with shared versions dir" "$output"
  [ ! -e "${root_b}.gos-lock" ] || fail "gos each left install lock behind"
  [ ! -e "${versions_dir}.gos-lock" ] || fail "gos each left versions lock behind"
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
[ -d "${GOS_VERSIONS_DIR}.gos-lock" ] || exit 92
kill -TERM "$(cat "${GOS_VERSIONS_DIR}.gos-lock/pid")"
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
  [ ! -e "${versions_dir}.gos-lock" ] || fail "TERM left versions lock behind"
  pass "TERM during install in shared GOS_VERSIONS_DIR releases both locks"

  # 5. self-uninstall --all when GOS_INSTALL_DIR parent is absent still respects
  # GOS_VERSIONS_DIR.gos-lock and never creates the missing install parent.
  case_dir="${test_root}/shared-versions-self-uninstall"
  versions_dir="${case_dir}/shared/versions"
  missing_parent="${case_dir}/missing-parent"
  root_missing="${missing_parent}/go"
  mkdir -p "$versions_dir" "${case_dir}/bin"
  create_old_install "${versions_dir}/go1.21.6" 1.21.6
  cp "$script" "${case_dir}/bin/gos"
  chmod +x "${case_dir}/bin/gos"

  mkdir -p "${versions_dir}.gos-lock"
  printf '%s\n' "$$" >"${versions_dir}.gos-lock/pid"
  GOS_TEST_INSTALL_DIR="$root_missing" GOS_TEST_VERSIONS_DIR="$versions_dir" \
    run_gos "$case_dir" bash "${case_dir}/bin/gos" self-uninstall --all
  assert_status 5 "$status" "self-uninstall --all blocked by shared versions lock" "$output"
  assert_contains "$output" "${versions_dir}.gos-lock" "self-uninstall --all names versions lock"
  [ ! -e "$missing_parent" ] || fail "blocked self-uninstall --all created missing install parent"
  [ -d "${versions_dir}/go1.21.6" ] || fail "blocked self-uninstall --all deleted installed version"
  rm -rf "${versions_dir}.gos-lock"

  GOS_TEST_INSTALL_DIR="$root_missing" GOS_TEST_VERSIONS_DIR="$versions_dir" \
    run_gos "$case_dir" bash "${case_dir}/bin/gos" self-uninstall --all
  assert_status 0 "$status" "self-uninstall --all removes shared versions without creating install parent" "$output"
  [ ! -e "$missing_parent" ] || fail "self-uninstall --all created missing install parent"
  [ ! -e "$versions_dir" ] || fail "self-uninstall --all did not remove empty versions dir"
  [ ! -e "${versions_dir}.gos-lock" ] || fail "self-uninstall --all left versions lock behind"
  pass "self-uninstall --all locks shared GOS_VERSIONS_DIR without creating an absent install parent"

  # 6. Documented multi-root uninstall --inactive semantics: uninstall --inactive
  # from root A removes versions active only in root B, leaving a dangling link
  # detected by root B's status/doctor.
  case_dir="${test_root}/shared-versions-uninstall-inactive"
  versions_dir="${case_dir}/shared/versions"
  root_a="${case_dir}/roots/go-a"
  root_b="${case_dir}/roots/go-b"
  mkdir -p "$(dirname "$root_a")" "$(dirname "$root_b")" "$versions_dir"
  create_old_install "${versions_dir}/go1.21.6" 1.21.6
  create_old_install "${versions_dir}/go1.20.0" 1.20.0
  ln -s "${versions_dir}/go1.21.6" "$root_a"
  ln -s "${versions_dir}/go1.20.0" "$root_b"

  GOS_TEST_INSTALL_DIR="$root_a" GOS_TEST_VERSIONS_DIR="$versions_dir" \
    run_gos "$case_dir" bash "$script" uninstall --inactive
  assert_status 0 "$status" "uninstall --inactive from root A" "$output"
  [ -d "${versions_dir}/go1.21.6" ] || fail "uninstall --inactive removed root A's active version"
  [ ! -e "${versions_dir}/go1.20.0" ] || fail "uninstall --inactive did not remove version inactive for root A"
  [ -L "$root_b" ] && [ ! -e "$root_b" ] || fail "root B should now be a dangling symlink"

  GOS_TEST_INSTALL_DIR="$root_b" GOS_TEST_VERSIONS_DIR="$versions_dir" \
    GOS_TEST_STDERR_FILE="${case_dir}/status-b-stderr" \
    run_gos "$case_dir" bash "$script" status --json
  assert_status 0 "$status" "status --json on root B after root A uninstall --inactive" "$output"
  validate_lock_schema status "$output" "status --json on root B after root A uninstall --inactive"
  assert_contains "$output" "\"layout_target\":\"${versions_dir}/go1.20.0\"" "root B status keeps dangling target"
  assert_not_contains "$output" '"source":"managed"' "root B no longer has a working managed go"

  GOS_TEST_INSTALL_DIR="$root_b" GOS_TEST_VERSIONS_DIR="$versions_dir" \
    GOS_TEST_STDERR_FILE="${case_dir}/doctor-b-stderr" \
    run_gos "$case_dir" bash "$script" doctor --json
  validate_lock_schema doctor "$output" "doctor --json on root B after root A uninstall --inactive"
  assert_contains "$output" '"name":"path-order","status":"warn"' "root B doctor warns missing managed bin"
  assert_contains "$output" '"name":"versions-lock","status":"ok"' "root B doctor reports versions-lock ok"
  pass "uninstall --inactive removes versions not active/rollback in the invoking root (documented multi-root scope)"
else
  skip_assertion "shared GOS_VERSIONS_DIR lock cases skipped: this filesystem has no real symlinks"
fi

#!/usr/bin/env bash
set -euo pipefail
# Crash-recovery copies must survive while the active executable is broken.

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/lib.bash
. "${repo_root}/tests/lib.bash"
script="${repo_root}/gos.sh"
# shellcheck source=tests/lib-features.bash
. "${repo_root}/tests/lib-features.bash"

for mode in failed empty malformed healthy crlf; do
  healthy=false
  case "$mode" in healthy | crlf) healthy=true ;; esac
  case_dir="${test_root}/prune-${mode}"
  create_old_install "${case_dir}/go"
  create_old_install "${case_dir}/go.gos-backup.123"
  create_old_install "${case_dir}/go.gos-current.456"
  cat >"${case_dir}/go/bin/go" <<'GO_PROBE'
#!/usr/bin/env bash
[ "${GOTOOLCHAIN:-}" = local ] || exit 99
printf 'probe\n' >>"${GOS_TEST_PROBE_LOG}"
case "${GOS_TEST_PROBE_MODE}" in
  failed) echo 'go version go1.24.0 linux/amd64'; exit 7 ;;
  empty) exit 0 ;;
  malformed) echo 'garbage go version go1.24.0 linux/amd64' ;;
  healthy) echo 'go version go1.24.0 linux/amd64' ;;
  crlf) printf 'go version go1.24.0 windows/amd64\r\n' ;;
esac
GO_PROBE
  export GOS_TEST_PROBE_LOG="${case_dir}/probe.log" GOS_TEST_PROBE_MODE="$mode"
  : >"${case_dir}/probe.log"
  run_gos "$case_dir" bash "$script" prune --json
  assert_status 0 "$status" "plain prune ${mode}" "$output"
  [ ! -s "${case_dir}/probe.log" ] || fail "plain prune must not execute the active runtime"
  for dry_run in true false; do
    : >"${case_dir}/probe.log"
    if [ "$dry_run" = true ]; then
      run_gos "$case_dir" bash "$script" prune --rollback --dry-run --json
    else
      run_gos "$case_dir" bash "$script" prune --rollback --json
    fi
    assert_status 0 "$status" "prune ${mode} dry-run=${dry_run}" "$output"
    assert_json "$output" "prune recovery report"
    if [ "$healthy" = true ]; then
      assert_contains "$output" '"orphaned_backups_found":2,"orphaned_backups_removed":2' "healthy removal count"
    else
      assert_contains "$output" '"orphaned_backups_found":2,"orphaned_backups_removed":0' "broken runtime preserves recovery copies"
    fi
    if [ "$healthy" != true ] || [ "$dry_run" = true ]; then
      [ -d "${case_dir}/go.gos-backup.123" ] || fail "prune removed backup while ${mode} dry-run=${dry_run}"
      [ -d "${case_dir}/go.gos-current.456" ] || fail "prune removed displaced install while ${mode} dry-run=${dry_run}"
    else
      [ ! -e "${case_dir}/go.gos-backup.123" ] || fail "healthy prune retained backup"
      [ ! -e "${case_dir}/go.gos-current.456" ] || fail "healthy prune retained displaced install"
    fi
    [ "$(wc -l <"${case_dir}/probe.log" | tr -d '[:space:]')" = 1 ] || fail "prune must probe the active runtime once"
    [ ! -s "${case_dir}/urls.log" ] || fail "prune contacted the network"
  done
  pass "prune recovery policy for ${mode} runtime, including dry-run and JSON"
done

case_dir="${test_root}/prune-no-residue"
create_old_install "${case_dir}/go"
cat >"${case_dir}/go/bin/go" <<'UNEXPECTED_PROBE'
#!/usr/bin/env bash
printf 'probe\n' >>"${GOS_TEST_PROBE_LOG}"
exit 7
UNEXPECTED_PROBE
export GOS_TEST_PROBE_LOG="${case_dir}/probe.log"
run_gos "$case_dir" bash "$script" prune --rollback --json
assert_status 0 "$status" "prune without residue" "$output"
[ ! -e "${case_dir}/probe.log" ] || fail "prune without residue must not execute the active runtime"
pass "prune probes only when crash-recovery cleanup needs a health decision"

# A healthy runtime is judged by the install, not by the caller's environment:
# a stale exported GOROOT must not make it look broken, and a probe that reads
# stdin must not swallow the NUL-delimited residue list the prune loop reads.
case_dir="${test_root}/prune-probe-env"
create_old_install "${case_dir}/go"
create_old_install "${case_dir}/go.gos-backup.123"
create_old_install "${case_dir}/go.gos-current.456"
cat >"${case_dir}/go/bin/go" <<'ENV_PROBE'
#!/usr/bin/env bash
[ -z "${GOROOT:-}" ] || exit 2
cat >/dev/null
echo 'go version go1.24.0 linux/amd64'
ENV_PROBE
GOROOT="${case_dir}/missing-goroot" run_gos "$case_dir" bash "$script" prune --rollback --json
assert_status 0 "$status" "prune with stale GOROOT" "$output"
assert_contains "$output" '"orphaned_backups_found":2,"orphaned_backups_removed":2' "probe ignores stale GOROOT and stdin"
pass "prune probe ignores a stale GOROOT and cannot consume the residue list"

# Side-by-side: GOS_INSTALL_DIR is an activation symlink and residue slots are
# links too. Removing residue must drop only the links, never their targets,
# and a dangling activation link counts as a broken runtime. Git Bash's ln -s
# copies (and cannot link a missing target), so probe for real symlinks first.
symlink_probe="${test_root}/symlink-probe"
if ln -s "$script" "$symlink_probe" 2>/dev/null && [ -L "$symlink_probe" ]; then
  side_by_side_cases="healthy dangling"
else
  side_by_side_cases=""
  skip_assertion "side-by-side prune cases skipped: this filesystem has no real symlinks"
fi
rm -f "$symlink_probe"
for active in $side_by_side_cases; do
  case_dir="${test_root}/prune-side-by-side-${active}"
  versions_dir="${case_dir}/versions"
  create_old_install "${versions_dir}/go1.24.0" 1.24.0
  create_old_install "${versions_dir}/go1.23.0" 1.23.0
  if [ "$active" = healthy ]; then
    ln -s "${versions_dir}/go1.24.0" "${case_dir}/go"
  else
    ln -s "${versions_dir}/go1.22.0" "${case_dir}/go"
  fi
  ln -s "${versions_dir}/go1.23.0" "${case_dir}/go.gos-backup.123"
  ln -s "${versions_dir}/go1.21.0" "${case_dir}/go.gos-current.456"
  GOS_TEST_VERSIONS_DIR="$versions_dir" run_gos "$case_dir" bash "$script" prune --rollback
  assert_status 0 "$status" "side-by-side prune ${active}" "$output"
  if [ "$active" = healthy ]; then
    [ ! -L "${case_dir}/go.gos-backup.123" ] || fail "side-by-side prune retained backup link"
    [ ! -L "${case_dir}/go.gos-current.456" ] || fail "side-by-side prune retained dangling residue link"
    assert_contains "$output" "Removed orphaned backup at ${case_dir}/go.gos-backup.123." "side-by-side removal report"
  else
    [ -L "${case_dir}/go.gos-backup.123" ] || fail "dangling activation must keep backup link"
    [ -L "${case_dir}/go.gos-current.456" ] || fail "dangling activation must keep residue link"
    assert_contains "$output" "Keeping orphaned backup at ${case_dir}/go.gos-backup.123: the active Go could not report its local version." "side-by-side keep report"
  fi
  [ -x "${versions_dir}/go1.23.0/bin/go" ] || fail "side-by-side prune removed a residue link target"
  [ -x "${versions_dir}/go1.24.0/bin/go" ] || fail "side-by-side prune removed the active version"
  pass "side-by-side prune with ${active} activation link removes only residue links"
done

# Side-by-side version replacement residue and invalid directories under
# GOS_VERSIONS_DIR: discovery ignores them, status/doctor surface replacement
# residue, and prune --rollback probes each backup's own version tree.
if [ -n "$side_by_side_cases" ]; then
  schema_validator="${test_root}/validate-schema.py"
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

  validate_against_schema() {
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

  case_dir="${test_root}/version-residue"
  versions_dir="${case_dir}/versions"
  create_old_install "${versions_dir}/go1.24.0" 1.24.0
  create_old_install "${versions_dir}/go1.23.0" 1.23.0
  create_old_install "${versions_dir}/go1.23.0.gos-backup.123" 1.23.0
  create_old_install "${versions_dir}/go-invalid-dir" 1.22.0
  ln -s "${versions_dir}/go1.24.0" "${case_dir}/go"

  GOS_TEST_VERSIONS_DIR="$versions_dir" run_gos "$case_dir" bash "$script" list --installed
  assert_status 0 "$status" "list --installed with residue" "$output"
  assert_contains "$output" "go1.24.0" "list --installed active"
  assert_contains "$output" "go1.23.0" "list --installed inactive"
  assert_not_contains "$output" "gos-backup" "list --installed must ignore replacement backups"
  assert_not_contains "$output" "invalid-dir" "list --installed must ignore non-version dirs"

  GOS_TEST_VERSIONS_DIR="$versions_dir" GOS_TEST_STDERR_FILE="${case_dir}/list-stderr" \
    run_gos "$case_dir" bash "$script" list --installed --json
  assert_status 0 "$status" "list --installed --json with residue" "$output"
  validate_against_schema list-installed "$output" "list-installed with residue"
  assert_not_contains "$output" "gos-backup" "list --installed --json ignores backup"
  assert_not_contains "$output" "invalid-dir" "list --installed --json ignores non-version dir"

  GOS_TEST_VERSIONS_DIR="$versions_dir" run_gos "$case_dir" bash "$script" uninstall --inactive --dry-run
  assert_status 0 "$status" "uninstall --inactive --dry-run with residue" "$output"
  assert_contains "$output" "go1.23.0" "uninstall --inactive lists real inactive version"
  assert_not_contains "$output" "gos-backup" "uninstall --inactive ignores replacement backup"
  assert_not_contains "$output" "invalid-dir" "uninstall --inactive ignores non-version dir"
  pass "version discovery excludes replacement backups and invalid directories"

  GOS_TEST_VERSIONS_DIR="$versions_dir" GOS_TEST_STDERR_FILE="${case_dir}/status-stderr" \
    run_gos "$case_dir" bash "$script" status --json
  assert_status 0 "$status" "status --json with version residue" "$output"
  validate_against_schema status "$output" "status with version residue"
  assert_contains "$output" '"orphaned_backups":1' "status --json counts version residue"

  GOS_TEST_VERSIONS_DIR="$versions_dir" run_gos "$case_dir" bash "$script" status
  assert_status 0 "$status" "status text with version residue" "$output"
  assert_contains "$output" "1 orphaned backup(s)" "status text reports version residue"

  GOS_TEST_VERSIONS_DIR="$versions_dir" GOS_TEST_STDERR_FILE="${case_dir}/doctor-stderr" \
    run_gos "$case_dir" bash "$script" doctor --json
  validate_against_schema doctor "$output" "doctor with version residue"
  assert_contains "$output" '"name":"residue","status":"warn","message":"1 orphaned backup(s)' "doctor --json flags version residue"
  pass "status and doctor report version replacement residue and validate against schemas"

  # When go1.23.0 is broken, prune --rollback must keep go1.23.0.gos-backup.123
  # even though the active go1.24.0 is completely healthy.
  cat >"${versions_dir}/go1.23.0/bin/go" <<'BROKEN_123'
#!/usr/bin/env bash
exit 7
BROKEN_123
  chmod +x "${versions_dir}/go1.23.0/bin/go"

  GOS_TEST_VERSIONS_DIR="$versions_dir" run_gos "$case_dir" bash "$script" prune --rollback
  assert_status 0 "$status" "prune keeps version backup when target broken" "$output"
  assert_contains "$output" "Keeping orphaned backup at ${versions_dir}/go1.23.0.gos-backup.123: ${versions_dir}/go1.23.0 could not report its local version." "prune explains kept version backup"
  [ -d "${versions_dir}/go1.23.0.gos-backup.123" ] || fail "prune removed version backup while target version was broken"

  # A runnable bin/go in a tree missing VERSION, src or pkg (half-copied or
  # half-deleted) does not make the backup expendable.
  create_old_install "${versions_dir}/go1.23.0" 1.23.0
  for prune_args in "--rollback --dry-run" "--rollback"; do
    # shellcheck disable=SC2086 # Split the flag list on purpose.
    GOS_TEST_VERSIONS_DIR="$versions_dir" run_gos "$case_dir" bash "$script" prune $prune_args
    assert_status 0 "$status" "prune ${prune_args} with incomplete target" "$output"
    assert_contains "$output" "Keeping orphaned backup at ${versions_dir}/go1.23.0.gos-backup.123: ${versions_dir}/go1.23.0 is missing VERSION, src or pkg." "prune ${prune_args} keeps backup of incomplete target"
    [ -d "${versions_dir}/go1.23.0.gos-backup.123" ] || fail "prune ${prune_args} removed backup of incomplete target"
  done

  # Once go1.23.0 is complete and healthy again, prune --rollback removes the backup.
  mkdir -p "${versions_dir}/go1.23.0/src" "${versions_dir}/go1.23.0/pkg"
  printf 'go1.23.0\n' >"${versions_dir}/go1.23.0/VERSION"
  GOS_TEST_VERSIONS_DIR="$versions_dir" run_gos "$case_dir" bash "$script" prune --rollback
  assert_status 0 "$status" "prune removes version backup when target healthy" "$output"
  assert_contains "$output" "Removed orphaned backup at ${versions_dir}/go1.23.0.gos-backup.123." "prune removes healthy version backup"
  [ ! -e "${versions_dir}/go1.23.0.gos-backup.123" ] || fail "prune retained version backup after target recovered"
  [ -x "${versions_dir}/go1.23.0/bin/go" ] || fail "prune harmed target version directory"
  pass "prune --rollback probes each replacement backup against its own version tree"

  # Staging containers never hold recovery state: they go even while the active
  # Go is broken, but only as real directories with the exact name gos creates.
  case_dir="${test_root}/staging-residue"
  versions_dir="${case_dir}/versions"
  create_old_install "${versions_dir}/go1.24.0" 1.24.0
  printf '#!/usr/bin/env bash\nexit 7\n' >"${versions_dir}/go1.24.0/bin/go"
  ln -s "${versions_dir}/go1.24.0" "${case_dir}/go"
  create_old_install "${case_dir}/go.gos-backup.123"
  staging_dirs="${case_dir}/go.gos-staging.999999 ${versions_dir}/go1.27.5.gos-staging.999999"
  for dir in $staging_dirs; do create_old_install "${dir}/go" 1.27.5; done
  create_old_install "${case_dir}/unrelated"
  # The first container also holds a link: removing it must not follow it.
  ln -s "${case_dir}/unrelated" "${case_dir}/go.gos-staging.999999/link"
  ln -s "${case_dir}/unrelated" "${case_dir}/go.gos-staging.777"
  ln -s "${case_dir}/unrelated" "${versions_dir}/go1.27.5.gos-staging.777"
  : >"${case_dir}/go.gos-staging.778"
  foreign_dirs="${case_dir}/go.gos-staging. ${case_dir}/go.gos-staging.12a ${case_dir}/go.gos-staging.old.gos-staging.12 ${case_dir}/go.gos-staging.012
${case_dir}/go2.gos-staging.12 ${versions_dir}/go1.27.5.gos-staging.12-keep ${versions_dir}/go1-mine.gos-staging.12
${versions_dir}/go1.27.5.gos-staging.old.gos-staging.12 ${versions_dir}/golang.gos-staging.12 ${versions_dir}/.gos-staging.12"
  for dir in $foreign_dirs; do mkdir "$dir"; done

  GOS_TEST_VERSIONS_DIR="$versions_dir" GOS_TEST_STDERR_FILE="${case_dir}/status-stderr" \
    run_gos "$case_dir" bash "$script" status --json
  assert_status 0 "$status" "status --json with staging residue" "$output"
  validate_against_schema status "$output" "status with staging residue"
  assert_contains "$output" '"orphaned_backups":1' "staging does not change the backup count"
  assert_contains "$output" '"orphaned_staging":2' "status --json counts only gos staging directories"
  GOS_TEST_VERSIONS_DIR="$versions_dir" run_gos "$case_dir" bash "$script" status
  assert_contains "$output" "Residue:      2 orphaned staging dir(s) (clean with: gos prune --rollback, which also removes the rollback copy)" "status text with staging residue"
  GOS_TEST_VERSIONS_DIR="$versions_dir" GOS_TEST_STDERR_FILE="${case_dir}/doctor-stderr" \
    run_gos "$case_dir" bash "$script" doctor --json
  validate_against_schema doctor "$output" "doctor with staging residue"
  assert_contains "$output" '"name":"residue","status":"warn","message":"1 orphaned backup(s) and 2 orphaned staging dir(s) from interrupted installs' "doctor --json names both residues"

  for prune_args in "" "--rollback --dry-run" "--rollback"; do
    # shellcheck disable=SC2086 # Split the flag list on purpose.
    GOS_TEST_VERSIONS_DIR="$versions_dir" GOS_TEST_STDERR_FILE="${case_dir}/prune-stderr" \
      run_gos "$case_dir" bash "$script" prune $prune_args --json
    assert_status 0 "$status" "prune ${prune_args} --json with staging residue" "$output"
    validate_against_schema prune "$output" "prune ${prune_args} with staging residue"
    staging_removed=2
    [ -n "$prune_args" ] || staging_removed=0
    assert_contains "$output" "\"orphaned_backups_found\":1,\"orphaned_backups_removed\":0,\"orphaned_staging_found\":2,\"orphaned_staging_removed\":${staging_removed}" "prune ${prune_args} counts"
    for dir in $staging_dirs; do
      if [ "$prune_args" = "--rollback" ]; then
        [ ! -e "$dir" ] || fail "prune --rollback retained ${dir}"
      else
        [ -d "${dir}/go" ] || fail "prune ${prune_args} removed ${dir}"
      fi
    done
  done
  for dir in $foreign_dirs "${case_dir}/go.gos-backup.123"; do
    [ -d "$dir" ] || fail "prune --rollback removed ${dir}"
  done
  [ -L "${case_dir}/go.gos-staging.777" ] && [ -L "${versions_dir}/go1.27.5.gos-staging.777" ] \
    && [ -f "${case_dir}/go.gos-staging.778" ] || fail "prune --rollback removed a link or a file"
  [ -x "${case_dir}/unrelated/bin/go" ] || fail "prune --rollback followed a link out of a staging directory"
  pass "prune --rollback removes only gos staging directories, without probing the active Go or following links"
fi

# An install slot nested in GOS_VERSIONS_DIR keeps its residue tied to the
# active-install guard, and a go[0-9]* slot name is not listed twice.
case_dir="${test_root}/install-inside-versions"
sdk_dir="${case_dir}/sdk"
create_old_install "${sdk_dir}/go1"
printf '#!/usr/bin/env bash\nexit 7\n' >"${sdk_dir}/go1/bin/go"
create_old_install "${sdk_dir}/go1.gos-current.1"
create_old_install "${sdk_dir}/go1.gos-backup.2"
GOS_TEST_INSTALL_DIR="${sdk_dir}/go1" GOS_TEST_VERSIONS_DIR="$sdk_dir" \
  GOS_TEST_STDERR_FILE="${case_dir}/status-stderr" run_gos "$case_dir" bash "$script" status --json
assert_contains "$output" '"orphaned_backups":2' "nested install slot residue is counted once"
GOS_TEST_INSTALL_DIR="${sdk_dir}/go1" GOS_TEST_VERSIONS_DIR="$sdk_dir" \
  run_gos "$case_dir" bash "$script" prune --rollback --dry-run
assert_status 0 "$status" "prune with nested install slot" "$output"
assert_not_contains "$output" "Would remove orphaned backup" "nested install residue needs a healthy active Go"
assert_contains "$output" "Keeping orphaned backup at ${sdk_dir}/go1.gos-current.1: the active Go" "nested install residue uses the active-install guard"
pass "install slot nested in GOS_VERSIONS_DIR keeps residue under the active-install guard"

# Every transient slot gos.sh creates needs a scan that reports and removes it.
slot_kinds=$(grep -ohE '\.gos-[a-z]+\.\$\$' "$script" | sed 's/^\.gos-//; s/\..*//' | sort -u)
[ "$(printf '%s\n' "$slot_kinds" | wc -l)" -ge 3 ] || fail "expected at least three transient slots: ${slot_kinds}"
for kind in $slot_kinds; do
  case_dir="${test_root}/slot-${kind}"
  create_old_install "${case_dir}/go"
  create_old_install "${case_dir}/go.gos-${kind}.999999"
  run_gos "$case_dir" bash "$script" status
  assert_contains "$output" "Residue:      1 orphaned" "status reports a leftover ${kind} slot"
  run_gos "$case_dir" bash "$script" doctor
  assert_contains "$output" "warn - residue: 1 orphaned" "doctor reports a leftover ${kind} slot"
  run_gos "$case_dir" bash "$script" prune
  assert_contains "$output" "found at ${case_dir}/go.gos-${kind}.999999 (remove it with: gos prune --rollback" "prune names a leftover ${kind} slot"
  if [ "$kind" = staging ]; then
    assert_contains "$output" "which also removes the rollback copy; to keep that copy: sudo rm -rf '${case_dir}/go.gos-staging.999999')." "prune offers a way to keep the rollback copy"
  fi
  [ -d "${case_dir}/go.gos-${kind}.999999" ] || fail "plain prune removed the ${kind} slot"
  run_gos "$case_dir" bash "$script" prune --rollback
  assert_status 0 "$status" "prune --rollback with a leftover ${kind} slot" "$output"
  [ ! -e "${case_dir}/go.gos-${kind}.999999" ] || fail "prune --rollback retained the ${kind} slot"
done
pass "status, doctor and prune cover every transient slot gos creates"

# The printed sudo commands must survive a paste whatever the path holds.
case_dir="${test_root}/staging-quoting"
quoted_go="${case_dir}/a\"b'c \$HOME \`id\`/go"
create_old_install "$quoted_go"
mkdir -p "${quoted_go}.gos-staging.998/go" "${case_dir}/bin"
cat >"${case_dir}/bin/rm" <<'STUCK_RM'
#!/usr/bin/env bash
case "${2:-}" in *.gos-staging.*) exit 1 ;; esac
exec /bin/rm "$@"
STUCK_RM
cat >"${case_dir}/bin/sudo" <<'LOG_SUDO'
#!/usr/bin/env bash
printf '%s\n' "$@" >"$GOS_TEST_SUDO_LOG"
LOG_SUDO
chmod +x "${case_dir}/bin/rm" "${case_dir}/bin/sudo"
for command_args in "prune" "prune --rollback"; do
  # shellcheck disable=SC2086 # Split the command on purpose.
  GOS_TEST_INSTALL_DIR="$quoted_go" \
    run_gos "$case_dir" env PATH="${case_dir}/bin:${fake_bin}:${original_path}" bash "$script" $command_args
  assert_status 0 "$status" "${command_args} with shell characters in the path" "$output"
  printed=$(printf '%s\n' "$output" | sed -n 's/^.*: \(sudo rm -rf .*\)$/\1/p')
  printed="${printed%).}"
  : >"${case_dir}/sudo.log"
  PATH="${case_dir}/bin:${original_path}" GOS_TEST_SUDO_LOG="${case_dir}/sudo.log" bash -c "$printed" || true
  [ "$(cat "${case_dir}/sudo.log")" = "$(printf 'rm\n-rf\n%s' "${quoted_go}.gos-staging.998")" ] \
    || fail "${command_args} printed an unsafe command: ${printed}"
done
pass "the printed sudo rm commands quote the staging path"

# A project's environment file can set these paths. Git Bash rejects a versions
# directory, so gos prints no staging line for it there.
if [ -n "$side_by_side_cases" ]; then
  case_dir="${test_root}/staging-hostile"
  hostile_dir="${case_dir}/p"$'\033[31m\302\2332J'
  shown_dir="${case_dir}/p?[31m?2J"
  versions_dir="${hostile_dir}/versions"
  create_old_install "${hostile_dir}/go"
  mkdir -p "${hostile_dir}/go.gos-staging.999999" "${versions_dir}/go1.21.6.gos-staging.999999" \
    "${versions_dir}/go1.21.6.gos-staging.$$" "${versions_dir}/.gos-lock" "${case_dir}/bin"
  printf '%s\n' "$$" >"${versions_dir}/.gos-lock/pid"
  cp "$script" "${case_dir}/bin/gos"
  chmod 555 "$versions_dir"
  for command_args in "prune" "self-uninstall --all --dry-run" "prune --rollback"; do
    # shellcheck disable=SC2086 # Split the command on purpose.
    XDG_DATA_HOME="${case_dir}/xdg" XDG_CONFIG_HOME="${case_dir}/xdg" \
      GOS_TEST_INSTALL_DIR="${hostile_dir}/go" GOS_TEST_VERSIONS_DIR="$versions_dir" \
      run_gos "$case_dir" env PATH="${fake_bin}:${original_path}" bash "${case_dir}/bin/gos" $command_args
    staging_lines=$(printf '%s\n' "$output" | grep 'staging director')
    assert_terminal_safe "$staging_lines" "${command_args} with staging in a hostile path"
    case "$command_args" in
      prune)
        assert_contains "$staging_lines" "found at ${shown_dir}/go.gos-staging.999999 (" "prune masks the staging path"
        assert_contains "$staging_lines" "sudo rm -rf '${shown_dir}/go.gos-staging.999999')." "prune masks the command it prints"
        ;;
      self-uninstall*)
        assert_contains "$staging_lines" "Would remove orphaned staging directory: ${shown_dir}/go.gos-staging.999999" "${command_args} masks the staging path"
        assert_contains "$staging_lines" "Keeping staging directory at ${shown_dir}/versions/go1.21.6.gos-staging.$$:" "${command_args} masks the staging in use"
        ;;
      *)
        assert_contains "$staging_lines" "Removed orphaned staging directory at ${shown_dir}/go.gos-staging.999999." "${command_args} masks what it removed"
        assert_contains "$staging_lines" "Keeping staging directory at ${shown_dir}/versions/go1.21.6.gos-staging.$$:" "${command_args} masks the staging in use"
        [ -w "$versions_dir" ] \
          || assert_contains "$staging_lines" "go1.21.6.gos-staging.999999: gos holds no lock on ${shown_dir}/versions." "${command_args} masks the tree it cannot lock"
        ;;
    esac
  done
  chmod 755 "$versions_dir"
  pass "staging messages mask terminal controls in the path"
else
  skip_assertion "staging messages in a hostile path need side-by-side mode"
fi

# A staging directory that cannot be deleted is harmless: warn, keep it, leave
# it out of what was removed, finish everything else and exit 0.
for command_args in "prune --rollback" "prune --rollback --json" "self-uninstall --all"; do
  case_dir="${test_root}/staging-stuck-${command_args//[^a-z]/}"
  create_old_install "${case_dir}/go"
  create_old_install "${case_dir}/go.gos-rollback"
  mkdir -p "${case_dir}/go.gos-staging.998/go" "${case_dir}/go.gos-staging.999/go" "${case_dir}/bin"
  cp "$script" "${case_dir}/bin/gos"
  cat >"${case_dir}/bin/rm" <<'STUCK_RM'
#!/usr/bin/env bash
case "${2:-}" in
  *.gos-staging.998)
    echo "rm: ${2}: Directory not empty" >&2
    exit 1
    ;;
esac
exec /bin/rm "$@"
STUCK_RM
  chmod +x "${case_dir}/bin/rm"
  # shellcheck disable=SC2086 # Split the command on purpose.
  XDG_DATA_HOME="${case_dir}/xdg" XDG_CONFIG_HOME="${case_dir}/xdg" GOS_TEST_STDERR_FILE="${case_dir}/stderr" \
    run_gos "$case_dir" env PATH="${case_dir}/bin:${fake_bin}:${original_path}" bash "${case_dir}/bin/gos" $command_args
  assert_status 0 "$status" "${command_args} with a stuck staging directory" "$output"
  assert_file_contains "${case_dir}/stderr" "Warning: could not remove ${case_dir}/go.gos-staging.998; remove it with: sudo rm -rf '${case_dir}/go.gos-staging.998'"
  assert_not_contains "$output" "go.gos-staging.998" "${command_args} does not report the stuck directory as removed"
  [ -d "${case_dir}/go.gos-staging.998/go" ] || fail "${command_args} lost the stuck staging directory"
  [ ! -e "${case_dir}/go.gos-staging.999" ] || fail "${command_args} stopped at the stuck staging directory"
  [ ! -e "${case_dir}/go.gos-rollback" ] || fail "${command_args} kept the rollback copy"
  case "$command_args" in
    *--json) assert_contains "$output" '"orphaned_staging_found":2,"orphaned_staging_removed":1' "${command_args} counts" ;;
    self-uninstall*) [ ! -e "${case_dir}/bin/gos" ] || fail "${command_args} stopped before removing the gos script" ;;
  esac
done
pass "a staging directory that cannot be removed never fails prune or self-uninstall"

# GOS_VERSIONS_DIR validation: prune --rollback and rollback reject invalid
# GOS_VERSIONS_DIR with exit 2, while cache-only prune still succeeds.
for bad_kind in equal-install shallow; do
  case_dir="${test_root}/invalid-versions-${bad_kind}"
  create_old_install "${case_dir}/go"
  bad_versions_dir="${case_dir}/go"
  [ "$bad_kind" != shallow ] || bad_versions_dir="/versions"

  GOS_TEST_VERSIONS_DIR="$bad_versions_dir" run_gos "$case_dir" bash "$script" prune --rollback
  assert_status 2 "$status" "prune --rollback rejects ${bad_kind} GOS_VERSIONS_DIR" "$output"

  GOS_TEST_VERSIONS_DIR="$bad_versions_dir" run_gos "$case_dir" bash "$script" rollback
  assert_status 2 "$status" "rollback rejects ${bad_kind} GOS_VERSIONS_DIR" "$output"

  GOS_TEST_VERSIONS_DIR="$bad_versions_dir" run_gos "$case_dir" bash "$script" prune
  assert_status 0 "$status" "cache-only prune tolerates ${bad_kind} GOS_VERSIONS_DIR" "$output"
done
pass "rollback and prune --rollback validate GOS_VERSIONS_DIR without blocking cache-only prune"

# prune --rollback reads its residue listing to the end: leaving it early breaks
# the producer's pipe, and with SIGPIPE ignored (as on CI runners) bash 5 then
# prints a write error into the JSON output.
case_dir="${test_root}/prune-listing-drain"
mkdir -p "${case_dir}/go.gos-backup.1" "${case_dir}/go.gos-backup.2"
(
  trap '' PIPE
  GOS_TEST_STDERR_FILE="${case_dir}/stderr" run_gos "$case_dir" bash "$script" prune --rollback --json
  assert_status 0 "$status" "flat prune --rollback with install residue" "$output"
  assert_json "$output" "flat prune --rollback with install residue"
)
subshell_status=$?
[ "$subshell_status" -eq 0 ] || fail "residue listing subshell exited ${subshell_status}"
assert_file_not_contains "${case_dir}/stderr" "Broken pipe"
pass "prune --rollback drains its residue listing"

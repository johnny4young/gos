#!/usr/bin/env bash
set -euo pipefail
# gos-suite: skip-os=windows
# Every --json output validates against its schema in docs/schema, every JSON
# command has a schema, and the schema index lists every schema.

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/lib.bash
. "${repo_root}/tests/lib.bash"
script="${repo_root}/gos.sh"
# shellcheck source=tests/lib-features.bash
. "${repo_root}/tests/lib-features.bash"
schema_dir="${repo_root}/docs/schema"

# Every visible JSON command must map to at least one schema; hidden helpers
# and use --print have their own names.
json_commands=$(sed -n 's/^GOS_JSON_COMMANDS="\(.*\)"$/\1/p' "$script")
[ -n "$json_commands" ] || fail "could not read GOS_JSON_COMMANDS"
schema_for_command() {
  case "$1" in
    latest | install | rollback) echo "activation" ;;
    list) echo "list list-installed" ;;
    use) echo "use-print activation" ;;
    __commands) echo "commands" ;;
    __env) echo "env-reference" ;;
    *) echo "$1" ;;
  esac
}
for command_name in $json_commands; do
  for schema_name in $(schema_for_command "$command_name"); do
    [ -f "${schema_dir}/${schema_name}.schema.json" ] || fail "gos ${command_name} --json has no schema docs/schema/${schema_name}.schema.json"
  done
done
[ -f "${schema_dir}/error.schema.json" ] || fail "the error document schema is missing"
for schema_file in "${schema_dir}"/*.schema.json; do
  schema_name=$(basename "$schema_file")
  grep -Fq "](${schema_name})" "${schema_dir}/README.md" || fail "docs/schema/README.md does not list ${schema_name}"
done
pass "every JSON command has a schema and the index lists every schema"

if ! command -v python3 >/dev/null 2>&1; then
  skip_assertion "schema validation skipped (python3 unavailable)"
  exit 0
fi

validator="${test_root}/validate.py"
cat >"$validator" <<'PY'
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

validated=""
assert_schema() {
  local schema_name="$1" document="$2" label="$3" report
  [ "$(printf '%s\n' "$document" | grep -c .)" -eq 1 ] || fail "${label}: expected exactly one JSON line: ${document}"
  if ! report=$(printf '%s\n' "$document" | python3 "$validator" "${schema_dir}/${schema_name}.schema.json" 2>&1); then
    fail "${label}: does not validate against ${schema_name}.schema.json: ${report}. Document: ${document}"
  fi
  validated="${validated} ${schema_name}"
}
# JSON goes to stdout alone; stderr (progress, errors) is kept apart.
run_json() {
  GOS_TEST_STDERR_FILE="${case_dir}/stderr" run_gos "$case_dir" bash "$script" "$@"
}

case_dir="${test_root}/schemas"
run_gos "$case_dir" bash "$script" install 1.21.6
[ "$status" -eq 0 ] || fail "install before schema validation failed: ${output}"

run_json check --json
[ "$status" -eq 0 ] || fail "check --json failed: ${output} $(cat "${case_dir}/stderr")"
assert_schema check "$output" "check"
assert_contains "$output" '"latest_patch":"go1.20.0","patch_behind":true' "check schema patch fields (default 1.20rc1)"
GOS_TEST_GO_VERSION="1.21.6" run_json check --json
[ "$status" -eq 0 ] || fail "check --json current failed: ${output} $(cat "${case_dir}/stderr")"
assert_schema check "$output" "check (patch current)"
assert_contains "$output" '"latest_patch":"go1.21.6","patch_behind":false' "check schema patch fields (current)"
GOS_TEST_GO_VERSION="1.21.0" run_json check --json
[ "$status" -eq 0 ] || fail "check --json behind failed: ${output} $(cat "${case_dir}/stderr")"
assert_schema check "$output" "check (patch behind)"
assert_contains "$output" '"latest_patch":"go1.21.6","patch_behind":true' "check schema patch fields (behind)"
run_json current --json
assert_schema current "$output" "current (found)"
GOS_TEST_GO_BROKEN=1 run_json current --json
assert_schema current "$output" "current (not found)"
run_json list --json
assert_schema list "$output" "list"
run_json list --minor --json
assert_schema list "$output" "list --minor"
run_json list --supported --json
assert_schema list "$output" "list --supported"
run_json list --supported --minor --json
assert_schema list "$output" "list --supported --minor"
run_json list --installed --json
assert_schema list-installed "$output" "list --installed"
run_json list --installed --supported --json
assert_schema list-installed "$output" "list --installed --supported"
run_json list --installed --supported --minor --json
assert_schema list-installed "$output" "list --installed --supported --minor"
run_json platforms --json
assert_schema platforms "$output" "platforms"
run_json status --json
assert_schema status "$output" "status (flat)"
assert_contains "$output" '"auto_switch_paused":false' "status auto_switch_paused default"
GOS_TEST_AUTO_SWITCH=0 run_json status --json
assert_schema status "$output" "status (auto-switch paused)"
assert_contains "$output" '"auto_switch_paused":true' "status auto_switch_paused=0"
GOS_TEST_AUTO_SWITCH=1 run_json status --json
assert_schema status "$output" "status (auto-switch active)"
assert_contains "$output" '"auto_switch_paused":false' "status auto_switch_paused=1"
run_json which --json
assert_schema which "$output" "which"
run_json verify --json
[ "$status" -eq 0 ] || fail "verify --json failed: ${output} $(cat "${case_dir}/stderr")"
assert_schema verify "$output" "verify"
printf 'tampered\n' >"${case_dir}/go/VERSION_MARKER"
run_json verify --json
assert_status 4 "$status" "verify --json tampered" "$output"
assert_schema verify "$output" "verify (modified)"
GOS_TEST_PARSERS=jq run_json self-verify --json
[ "$status" -eq 0 ] || fail "self-verify --json failed: ${output} $(cat "${case_dir}/stderr")"
assert_schema self-verify "$output" "self-verify"
run_json env --json
assert_schema env "$output" "env"
run_json doctor --json
assert_schema doctor "$output" "doctor"
run_json doctor --fix --json
assert_schema doctor "$output" "doctor --fix"
HTTPS_PROXY="http://proxy.corp.test:3128" run_json doctor --json
assert_schema doctor "$output" "doctor (proxy)"
GOS_TEST_UNAME_M=x86_64 GOS_TEST_PROC_TRANSLATED=1 GOS_TEST_HW_ARM64=1 run_json doctor --json
assert_schema doctor "$output" "doctor (rosetta)"
GOS_TEST_GO_VERSION="1.19.9" run_json check --json
assert_schema check "$output" "check (unsupported)"
assert_contains "$output" '"supported":false' "check unsupported flag"
assert_contains "$output" '"latest_patch":null,"patch_behind":null' "check unsupported patch fields"
GOS_TEST_GO_VERSION="1.19.9" run_json current --json
assert_schema current "$output" "current (unsupported)"
assert_contains "$output" '"supported":false' "current unsupported flag"
GOS_TEST_GO_VERSION="1.19.9" run_json status --json
assert_schema status "$output" "status (unsupported)"
assert_contains "$output" '"supported":false' "status unsupported flag"
GOS_TEST_GO_VERSION="1.19.9" run_json doctor --json
assert_schema doctor "$output" "doctor (unsupported)"
assert_contains "$output" '"name":"support","status":"warn"' "doctor support warn"
GOS_TEST_FEED_TTL=0 run_json current --json
assert_schema current "$output" "current (unknown support)"
assert_contains "$output" '"supported":null' "current unknown support flag"
GOS_TEST_FEED_TTL=0 run_json status --json
assert_schema status "$output" "status (unknown support)"
assert_contains "$output" '"supported":null' "status unknown support flag"
run_json prune --dry-run --json
assert_schema prune "$output" "prune --dry-run"
run_json prune --rollback --json
assert_schema prune "$output" "prune --rollback"
run_json version --json
assert_schema version "$output" "version"
run_json __commands --json
assert_schema commands "$output" "__commands"
run_json __env --json
assert_schema env-reference "$output" "__env"
pass "flat-layout JSON outputs validate against their schemas"

# Side-by-side plus a project file exercise the nullable objects of status.
project_dir="${case_dir}/project"
mkdir -p "$project_dir"
printf '1.21\n' >"${project_dir}/.go-version"
versions_case="${test_root}/schemas-versions"
GOS_TEST_VERSIONS_DIR="${versions_case}/versions" run_gos "$versions_case" bash "$script" install 1.21.6
[ "$status" -eq 0 ] || fail "side-by-side install before schema validation failed: ${output}"
cd "$project_dir"
case_dir="$versions_case"
GOS_TEST_VERSIONS_DIR="${versions_case}/versions" run_json status --json
assert_schema status "$output" "status (side-by-side, project)"
assert_contains "$output" '"layout":"side-by-side"' "status side-by-side layout"
assert_contains "$output" '"project":{"version":"go1.21"' "status project object"
GOS_TEST_VERSIONS_DIR="${versions_case}/versions" run_json use --print --json
assert_schema use-print "$output" "use --print"
assert_contains "$output" '"directive":null' "use --print schema directive for .go-version"
printf '1.24\033[31mINJ\n' >"${project_dir}/.go-version"
GOS_TEST_VERSIONS_DIR="${versions_case}/versions" run_json status --json
assert_schema status "$output" "status (invalid pin)"
assert_contains "$output" '"project":null' "status project is null for an invalid pin"
printf '1.24|\033[31mINJ\n' >"${project_dir}/.go-version"
for args in 'doctor --json' 'use --print --json'; do
  # shellcheck disable=SC2086 # each entry is a list of arguments
  GOS_TEST_VERSIONS_DIR="${versions_case}/versions" run_json $args
  assert_json "$output" "${args} (invalid pin)"
  assert_contains "$output" "'1.24|\\u001b[31mINJ'" "${args} keeps the exact invalid version"
  assert_contains "$output" "${project_dir}/.go-version" "${args} names the manifest"
done
printf '1.21\n' >"${project_dir}/.go-version"
# Also validate use --print, status, and doctor against their schemas inside a go.work workspace.
ws_project="${case_dir}/ws-project"
mkdir -p "${ws_project}/child"
printf 'go 1.21\n\nuse ./child\n' >"${ws_project}/go.work"
printf 'module example.com/child\n\ngo 1.20\n' >"${ws_project}/child/go.mod"
cd "${ws_project}/child"
GOWORK="" GOS_TEST_VERSIONS_DIR="${versions_case}/versions" run_json use --print --json
assert_schema use-print "$output" "use --print (go.work)"
assert_contains "$output" '"source":"'"${ws_project}/go.work"'"' "use --print schema cites go.work"
assert_contains "$output" '"directive":"go"' "use --print schema directive for go.work"
tc_project="${case_dir}/tc-project"
mkdir -p "$tc_project"
printf 'module example.com/tc\n\ngo 1.21.0\ntoolchain go1.21.6\n' >"${tc_project}/go.mod"
cd "$tc_project"
GOWORK=off GOS_TEST_VERSIONS_DIR="${versions_case}/versions" run_json use --print --json
assert_schema use-print "$output" "use --print (go.mod toolchain)"
assert_contains "$output" '"directive":"toolchain"' "use --print schema directive for toolchain"
cd "${ws_project}/child"
GOWORK="" GOS_TEST_VERSIONS_DIR="${versions_case}/versions" run_json status --json
assert_schema status "$output" "status (go.work)"
assert_contains "$output" '"source":"'"${ws_project}/go.work"'"' "status schema cites go.work"
GOWORK="" GOS_TEST_VERSIONS_DIR="${versions_case}/versions" run_json doctor --json
assert_schema doctor "$output" "doctor (go.work)"
assert_contains "$output" '"name":"project","status":"ok"' "doctor schema includes project check"
cd "$project_dir"
GOS_TEST_VERSIONS_DIR="${versions_case}/versions" run_json which 1.21.6 --json
assert_schema which "$output" "which <version>"
GOS_TEST_VERSIONS_DIR="${versions_case}/versions" run_json list --installed --minor --json
assert_schema list-installed "$output" "list --installed --minor"
GOS_TEST_VERSIONS_DIR="${versions_case}/versions" run_json list --installed --supported --json
assert_schema list-installed "$output" "list --installed --supported (side-by-side)"
GOS_TEST_VERSIONS_DIR="${versions_case}/versions" run_json list --installed --supported --minor --json
assert_schema list-installed "$output" "list --installed --supported --minor (side-by-side)"
cd "$repo_root"
mkdir -p "${versions_case}/go.gos-lock"
printf '%s\n' "$$" >"${versions_case}/go.gos-lock/pid"
case_dir="$versions_case"
GOS_TEST_VERSIONS_DIR="${versions_case}/versions" run_json status --json
assert_schema status "$output" "status (lock held)"
assert_contains "$output" '"lock":{"state":"held"' "status lock object"
assert_contains "$output" '"versions_lock":null' "status versions_lock null"
mkdir -p "${versions_case}/versions/.gos-lock"
printf '99999999\n' >"${versions_case}/versions/.gos-lock/pid"
GOS_TEST_VERSIONS_DIR="${versions_case}/versions" run_json status --json
assert_schema status "$output" "status (versions lock stale)"
assert_contains "$output" '"versions_lock":{"state":"stale","pid":99999999}' "status versions_lock object"
printf 'other-host.example\n' >"${versions_case}/versions/.gos-lock/host"
GOS_TEST_VERSIONS_DIR="${versions_case}/versions" run_json status --json
assert_schema status "$output" "status (versions lock unknown)"
assert_contains "$output" '"versions_lock":{"state":"unknown","pid":99999999}' "status versions_lock unknown object"
mkdir -p "${versions_case}/probe"
if readonly_bit_enforced "${versions_case}/probe"; then
  chmod 000 "${versions_case}/go.gos-lock" "${versions_case}/versions/.gos-lock"
  GOS_TEST_VERSIONS_DIR="${versions_case}/versions" run_json status --json
  unreadable_status="$status" unreadable_output="$output"
  chmod 755 "${versions_case}/go.gos-lock" "${versions_case}/versions/.gos-lock"
  assert_status 0 "$unreadable_status" "status --json (locks unreadable)" "$unreadable_output"
  assert_schema status "$unreadable_output" "status (locks unreadable)"
  assert_contains "$unreadable_output" '"lock":{"state":"unreadable","pid":null}' "status unreadable lock object"
  assert_contains "$unreadable_output" '"versions_lock":{"state":"unreadable","pid":null}' "status unreadable versions_lock object"
else
  skip_assertion "status unreadable lock schema case skipped: this filesystem does not enforce the read-only bit"
fi
rm -rf "${versions_case}/go.gos-lock" "${versions_case}/versions/.gos-lock"
pass "side-by-side, project, and lock variants of status validate"

# Error documents, one per class.
case_dir="${test_root}/schemas"
run_json which --bogus --json
assert_status 2 "$status" "usage error document" "$output"
assert_schema error "$output" "error (usage)"
GOS_TEST_DOWNLOAD_MODE=fail-all run_json --json check
assert_status 3 "$status" "network error document" "$output"
assert_schema error "$output" "error (network)"
GOS_TEST_PARSERS=none run_json verify --json
assert_status 4 "$status" "verification error document" "$output"
assert_schema error "$output" "error (verification)"
mkdir -p "${case_dir}/go.gos-lock"
printf '%s\n' "$$" >"${case_dir}/go.gos-lock/pid"
run_json prune --rollback --json
assert_status 5 "$status" "lock error document" "$output"
assert_schema error "$output" "error (lock)"
assert_contains "$output" '"code":"lock"' "lock error code"
rm -rf "${case_dir}/go.gos-lock"
pass "error documents validate for the usage, network, verification, and lock classes"

# Activation commands (install, latest, use, rollback) under --json.
# Usage: assert_activation <label> <action> <previous-version> <version>
assert_activation() {
  local changed="true" previous="\"$3\"" version="\"$4\""
  [ "$2" != "unchanged" ] || changed="false"
  [ "$3" != "null" ] || previous="null"
  [ "$4" != "null" ] || version="null"
  assert_status 0 "$status" "$1" "$output"
  assert_schema activation "$output" "$1"
  [ "$output" = "{\"action\":\"$2\",\"changed\":${changed},\"previous_version\":${previous},\"version\":${version},\"install_dir\":\"${case_dir}/go\"}" ] \
    || fail "$1: unexpected JSON: ${output}"
}

act_case="${test_root}/activation-flat"
case_dir="$act_case"
GOS_TEST_GO_BROKEN=1 run_json install 1.21.6 --json
assert_activation "install 1.21.6 --json" installed null go1.21.6

GOS_TEST_GO_VERSION=1.21.6 run_json install 1.21.6 --json
assert_activation "repeat install 1.21.6 --json" unchanged go1.21.6 go1.21.6

GOS_TEST_GO_VERSION=1.21.6 run_json --json install 1.20.0
assert_activation "leading --json install 1.20.0" installed go1.21.6 go1.20.0

run_json rollback --json
assert_activation "rollback --json" rolled_back go1.20.0 go1.21.6

run_json --json rollback
assert_activation "leading --json rollback" rolled_back go1.21.6 go1.20.0

latest_case="${test_root}/activation-latest"
case_dir="$latest_case"
GOS_TEST_GO_BROKEN=1 run_json latest --json
assert_activation "latest --json" installed null go1.21.6

inst_latest_case="${test_root}/activation-install-latest"
case_dir="$inst_latest_case"
GOS_TEST_GO_BROKEN=1 run_json install latest --json
assert_activation "install latest --json" installed null go1.21.6

GOS_TEST_GO_VERSION=1.21.6 run_json use 1.20.0 --json
assert_activation "use 1.20.0 --json" installed go1.21.6 go1.20.0

use_proj="${inst_latest_case}/proj"
mkdir -p "$use_proj"
printf '1.21.6\n' >"${use_proj}/.go-version"
GOS_TEST_GO_VERSION=1.20.0 run_json use "$use_proj" --json
assert_activation "use project --json" installed go1.20.0 go1.21.6

# latest with an empty slot and a newer Go already on PATH: both versions null.
newer_case="${test_root}/activation-newer-on-path"
case_dir="$newer_case"
GOS_TEST_GO_VERSION=1.99.0 run_json latest --json
assert_activation "latest --json with newer go on PATH" unchanged null null

# Side-by-side activation, relink, offline bare-minor, dangling link, and fd-9 leak.
sxs_case="${test_root}/activation-sxs"
case_dir="$sxs_case"
GOS_TEST_VERSIONS_DIR="${sxs_case}/versions" GOS_TEST_GO_BROKEN=1 run_json install 1.20.0 --json
assert_activation "sxs install 1.20.0 --json" installed null go1.20.0

GOS_TEST_VERSIONS_DIR="${sxs_case}/versions" GOS_TEST_GO_VERSION=1.20.0 run_json install 1.21.6 --json
assert_activation "sxs install 1.21.6 --json" installed go1.20.0 go1.21.6

GOS_TEST_VERSIONS_DIR="${sxs_case}/versions" GOS_TEST_GO_VERSION=1.21.6 run_json use 1.20.0 --json
assert_activation "sxs activate 1.20.0 --json" activated go1.21.6 go1.20.0

# Force a relink of the already-active version by hiding it from PATH.
GOS_TEST_VERSIONS_DIR="${sxs_case}/versions" GOS_TEST_GO_BROKEN=1 run_json use 1.20.0 --json
assert_activation "sxs relink same version --json" unchanged go1.20.0 go1.20.0

# Offline bare-minor branch in cmd_use: activated, then unchanged.
GOS_TEST_VERSIONS_DIR="${sxs_case}/versions" GOS_TEST_DOWNLOAD_MODE=fail-all GOS_TEST_GO_VERSION=1.20.0 \
  run_json use 1.21 --json
assert_activation "sxs offline bare-minor activate --json" activated go1.20.0 go1.21.6

GOS_TEST_VERSIONS_DIR="${sxs_case}/versions" GOS_TEST_DOWNLOAD_MODE=fail-all GOS_TEST_GO_VERSION=1.21.6 \
  run_json use 1.21 --json
assert_activation "sxs offline bare-minor unchanged --json" unchanged go1.21.6 go1.21.6

# Install over a dangling slot symlink pointing to that same version.
rm -rf "${sxs_case}/go" "${sxs_case}/versions/go1.20.0"
ln -s "${sxs_case}/versions/go1.20.0" "${sxs_case}/go"
GOS_TEST_VERSIONS_DIR="${sxs_case}/versions" GOS_TEST_GO_BROKEN=1 run_json install 1.20.0 --json
assert_activation "install over dangling link --json" installed null go1.20.0

# A process left behind by `go version` must not keep the JSON stdout open: then
# the capture below would end only after the sidecar.
leak_pids="${sxs_case}/sidecar.pids"
cat >"${sxs_case}/versions/go1.20.0/bin/go" <<LEAK_GO
#!/usr/bin/env bash
sleep 30 </dev/null >/dev/null 2>&1 &
printf '%s\n' "\$!" >>"${leak_pids}"
echo "go version go1.20.0 darwin/arm64"
LEAK_GO
GOS_TEST_VERSIONS_DIR="${sxs_case}/versions" GOS_TEST_GO_VERSION=1.21.6 run_json use 1.20.0 --json
# shellcheck disable=SC2046 # One pid per line.
kill $(cat "$leak_pids") 2>/dev/null || fail "a child of go version kept the JSON stdout open"
assert_status 0 "$status" "use 1.20.0 --json with a go sidecar" "$output"

# Activation error documents (network, held lock, bad argument, activation
# failure, rollback --dry-run --json, and an errexit abort inside the command).
err_case="${test_root}/activation-errors"
case_dir="$err_case"
GOS_TEST_DOWNLOAD_MODE=fail-all run_json install 1.20.0 --json
assert_status 3 "$status" "install --json network error" "$output"
assert_schema error "$output" "install --json error (network)"
assert_contains "$output" '"code":"network"' "install --json network code"

mkdir -p "${err_case}/go.gos-lock"
printf '%s\n' "$$" >"${err_case}/go.gos-lock/pid"
run_json install 1.20.0 --json
assert_status 5 "$status" "install --json held lock error" "$output"
assert_schema error "$output" "install --json error (lock)"
assert_contains "$output" '"code":"lock"' "install --json lock code"

# use --print --json must keep working even while the mutation lock is held.
mkdir -p "${err_case}/locked-proj"
printf '1.21.6\n' >"${err_case}/locked-proj/.go-version"
run_json use --print --json "${err_case}/locked-proj"
assert_status 0 "$status" "use --print --json while locked" "$output"
assert_schema use-print "$output" "use --print --json while locked"
assert_contains "$output" '"version":"go1.21.6"' "use --print --json locked version"
rm -rf "${err_case}/go.gos-lock"

run_json install 1.21.6 --bogus --json
assert_status 2 "$status" "install --json bad argument" "$output"
assert_schema error "$output" "install --json error (usage)"
assert_contains "$output" '"code":"usage"' "install --json usage code"

GOS_TEST_EXTRACT_MODE=bad-go run_json install 1.20.0 --json
assert_status 1 "$status" "install --json activation failure" "$output"
assert_schema error "$output" "install --json error (failure)"
assert_contains "$output" '"code":"failure"' "install --json failure code"

for rb_args in "rollback --dry-run --json" "--json rollback --dry-run"; do
  # shellcheck disable=SC2086 # Intentional word splitting for subcommand arguments.
  run_json $rb_args
  assert_status 2 "$status" "${rb_args}" "$output"
  assert_schema error "$output" "${rb_args}"
  assert_contains "$output" '"code":"usage"' "${rb_args} code"
  assert_contains "$output" "gos status --json" "${rb_args} hints status"
done

# errexit inside a wrapped activation command still aborts mid-function and emits one error JSON document on stdout.
# shellcheck disable=SC2016 # Variables expand inside the child shell.
GOS_TEST_STDERR_FILE="${err_case}/errexit-stderr" run_gos "$err_case" bash -c '
  . "$1"
  _gos_boom() {
    echo "progress before boom"
    false
    echo "should not run after boom"
  }
  GOS_OUTPUT_JSON=1
  _gos_run_activation _gos_boom
' bash "$sourceable_script"
assert_status 1 "$status" "activation errexit error document" "$output"
assert_schema error "$output" "activation errexit error"
assert_contains "$output" '"code":"failure"' "activation errexit error code"
assert_contains "$(cat "${err_case}/errexit-stderr")" "progress before boom" "activation errexit keeps progress on stderr"
assert_not_contains "$(cat "${err_case}/errexit-stderr")" "should not run after boom" "activation keeps errexit active inside command"

# Even when the caller suppresses errexit, a failing activation command must not emit false-success JSON.
# shellcheck disable=SC2016 # Variables expand inside the child shell.
GOS_TEST_STDERR_FILE="${err_case}/suppressed-errexit-stderr" run_gos "$err_case" bash -c '
  . "$1"
  _gos_fail_rc() {
    echo "progress before return"
    return 1
  }
  GOS_OUTPUT_JSON=1
  rc=0
  _gos_run_activation _gos_fail_rc || rc=$?
  printf "rc=%s emitted=%s\n" "$rc" "$GOS_JSON_REPORT_EMITTED" >&2
  exit 0
' bash "$sourceable_script"
assert_status 0 "$status" "suppressed errexit wrapper probe" "$output"
[ -z "$output" ] || fail "suppressed errexit emitted false-success JSON on stdout: ${output}"
assert_contains "$(cat "${err_case}/suppressed-errexit-stderr")" "rc=1 emitted=0" "suppressed errexit propagates failure without setting emitted"
pass "activation --json commands, side-by-side paths, fd-9 isolation, and error documents validate"

# The validator itself must reject drift, or the suite proves nothing.
if printf '{"gos_version":"1.0.0","extra":true}\n' | python3 "$validator" "${schema_dir}/version.schema.json" >/dev/null 2>&1; then
  fail "the schema validator accepted an undeclared field"
fi
if printf '{"found":true}\n' | python3 "$validator" "${schema_dir}/current.schema.json" >/dev/null 2>&1; then
  fail "the schema validator accepted a document missing required fields"
fi
if printf '{"error":{"code":"weird","message":"x"}}\n' | python3 "$validator" "${schema_dir}/error.schema.json" >/dev/null 2>&1; then
  fail "the schema validator accepted a value outside the enum"
fi
for schema_file in "${schema_dir}"/*.schema.json; do
  schema_name=$(basename "$schema_file" .schema.json)
  case " ${validated} " in
    *" ${schema_name} "*) ;;
    *) fail "schema ${schema_name} was never exercised by this suite" ;;
  esac
done
pass "the validator rejects drift and every schema was exercised"

# Canonical gos versions cannot have arbitrary suffixes in any nested field.
for bad in 1.10.0-corrupt 1.10.0suffix; do
  if printf '{"gos_version":"%s"}\n' "$bad" | python3 "$validator" "${schema_dir}/version.schema.json" >/dev/null 2>&1; then
    fail "version schema accepted ${bad}"
  fi
  for field in current latest; do
    document=$(
      python3 - "$field" "$bad" <<'PY'
import json, sys
obj = {"current": "go1.21.6", "latest": "go1.21.6", "up_to_date": True, "supported": True,
       "latest_patch": "go1.21.6", "patch_behind": False,
       "gos": {"current": "v1.10.0", "latest": "v1.10.0", "up_to_date": True}}
obj["gos"][sys.argv[1]] = "v" + sys.argv[2]
print(json.dumps(obj))
PY
    )
    if printf '%s\n' "$document" | python3 "$validator" "${schema_dir}/check.schema.json" >/dev/null 2>&1; then
      fail "check schema accepted suffixed gos.${field}"
    fi
  done
done
pass "schemas reject noncanonical gos version suffixes in every affected field"

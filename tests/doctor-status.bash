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
assert_contains "$output" '"name":"checksum-hash"' "doctor json checks"
assert_contains "$output" '"name":"residue","status":"ok"' "doctor json residue check"
assert_contains "$output" '"name":"lock","status":"ok"' "doctor json lock check"
assert_contains "$output" '"name":"gotoolchain","status":"ok"' "doctor gotoolchain ok without override"
assert_not_contains "$output" '"name":"proxy"' "doctor omits the proxy check without proxy variables"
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
pass "offline support-window checks warn on EOL Go without network calls"

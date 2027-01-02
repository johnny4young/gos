#!/usr/bin/env bash
set -euo pipefail
# Run the actual composite run blocks offline with controlled runner inputs.
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/lib.bash
. "${repo_root}/tests/lib.bash"
test_root=$(mktemp -d)
trap 'rm -rf "$test_root"' EXIT
unset GOS_VERIFY GOS_REQUIRE_SUMDB_SIGNATURE
ruby -ryaml -e 'YAML.load_file(ARGV[0]).fetch("runs").fetch("steps").each { |s| File.write(File.join(ARGV[1], s["id"] + ".bash"), s["run"]) if s["run"] && s["id"] }' "$repo_root/action.yml" "$test_root"
mkdir -p "$test_root/action/packaging/windows" "$test_root/bin" "$test_root/home" "$test_root/project"
cp "$repo_root/packaging/windows/gos.cmd" "$test_root/action/packaging/windows/gos.cmd"
cat >"$test_root/action/gos.sh" <<'GOS'
#!/usr/bin/env bash
set -euo pipefail
if [ -n "${GOS_TEST_CALL_LOG:-}" ]; then
  printf '%s\n' "$*" >>"$GOS_TEST_CALL_LOG"
fi
if [ -n "${GOS_TEST_ENV_LOG:-}" ]; then
  printf '%s|GOS_VERIFY=%s|GOS_REQUIRE_SUMDB_SIGNATURE=%s\n' "$*" "${GOS_VERIFY-<unset>}" "${GOS_REQUIRE_SUMDB_SIGNATURE-<unset>}" >>"$GOS_TEST_ENV_LOG"
fi
validate_verify_policy() {
  case "${GOS_VERIFY:-}" in
    '' | sumdb) ;;
    *)
      printf 'Error: GOS_VERIFY=%s must be unset or sumdb.\n' "$GOS_VERIFY" >&2
      exit 2
      ;;
  esac
  case "${GOS_REQUIRE_SUMDB_SIGNATURE:-}" in
    '' | 0 | 1) ;;
    *)
      printf 'Error: GOS_REQUIRE_SUMDB_SIGNATURE=%s invalid.\n' "$GOS_REQUIRE_SUMDB_SIGNATURE" >&2
      exit 2
      ;;
  esac
  if [ "${GOS_VERIFY:-}" != "sumdb" ] && [ "${GOS_REQUIRE_SUMDB_SIGNATURE:-}" = "1" ]; then
    printf 'Error: GOS_REQUIRE_SUMDB_SIGNATURE=1 has no effect without GOS_VERIFY=sumdb.\n' >&2
    exit 2
  fi
}
case "$1" in
  use)
    validate_verify_policy
    case "${2:-}" in
      --print)
        use_ver="${GOS_TEST_USE_VERSION:-1.25}"
        use_file="${GOS_TEST_USE_FILE:-.go-version}"
        use_dir="${GOS_TEST_USE_DIRECTIVE:-null}"
        if [ "${3:-}" = "--json" ]; then
          if [ "$use_dir" = "null" ]; then
            dir_json="null"
          else
            dir_json="\"${use_dir}\""
          fi
          if [ "${GOS_TEST_SOURCE_NULL:-}" = "1" ]; then
            printf '{"version":"go%s","source":null,"directive":%s}\n' "$use_ver" "$dir_json"
          else
            printf '{"version":"go%s","source":"%s/%s","directive":%s}\n' "$use_ver" "$PWD" "$use_file" "$dir_json"
          fi
        else
          printf 'go%s\n' "$use_ver"
        fi
        ;;
    esac
    ;;
  current)
    printf '{"found":true,"version":"%s","current":"go%s","supported":%s}\n' \
      "${GOS_TEST_SUPPORT_VERSION:-1.25.7}" "${GOS_TEST_SUPPORT_VERSION:-1.25.7}" "${GOS_TEST_CURRENT_SUPPORTED:-null}"
    ;;
  check)
    if [ "${GOS_TEST_CHECK_EMPTY:-}" = "1" ]; then
      exit 3
    fi
    lp="${GOS_TEST_LATEST_PATCH:-null}"
    if [ "$lp" = "null" ]; then
      lp_json="null"
    else
      lp_json="\"go${lp}\""
    fi
    printf '{"current":"go%s","latest":"go1.27.5","up_to_date":false,"supported":%s,"latest_patch":%s,"patch_behind":%s,"gos":{"current":"v1.12.0","latest":"v1.12.0","up_to_date":true}}\n' \
      "${GOS_TEST_SUPPORT_VERSION:-1.25.7}" "${GOS_TEST_SUPPORTED:-false}" "$lp_json" "${GOS_TEST_PATCH_BEHIND:-null}"
    ;;
  list)
    if [ "${GOS_TEST_LIST_FAIL:-}" = "1" ]; then
      exit 3
    fi
    if [ "${GOS_TEST_LIST_OUTPUT+set}" = "set" ]; then
      printf 'Fetching available Go versions...\n%s\n' "$GOS_TEST_LIST_OUTPUT"
    else
      printf 'Fetching available Go versions...\ngo1.24.9\ngo1.25.7\ngo1.26.2\n'
    fi
    ;;
  verify)
    validate_verify_policy
    if [ "${2:-}" = "--json" ]; then
      if [ -n "${GOS_TEST_VERIFY_JSON+set}" ]; then
        printf '%s\n' "$GOS_TEST_VERIFY_JSON"
      else
        sig="${GOS_TEST_VERIFY_SIG:-verified}"
        printf '{"version":"go1.25.7","sumdb":"verified","sumdb_signature":"%s","ok":true}\n' "$sig"
      fi
      exit "${GOS_TEST_VERIFY_EXIT:-0}"
    fi
    printf '10 files checked, 0 modified, 0 missing.\n'
    exit "${GOS_TEST_VERIFY_EXIT:-0}"
    ;;
  install)
    validate_verify_policy
    case "$GOS_INSTALL_DIR" in /*) ;; *) exit 23 ;; esac
    [ "$GOS_CACHE_DIR" = "$HOME/.cache/gos" ] || exit 24
    [ -z "$GOS_VERSIONS_DIR" ] || exit 25
    if [ -n "${GOS_TEST_INSTALL_EXIT:-}" ]; then
      printf 'Error: simulated install failure\n' >&2
      exit "$GOS_TEST_INSTALL_EXIT"
    fi
    if [ "${GOS_TEST_INSTALL_NOOP:-}" = "1" ]; then
      printf 'Already on Go %s, nothing to do.\n' "$2"
      exit 0
    fi
    mkdir -p "$GOS_INSTALL_DIR/bin"
    cat >"$GOS_INSTALL_DIR/bin/go" <<GO_BIN
#!/usr/bin/env bash
case "\${1:-}" in
  env)
    [ -z "\${GOROOT:-}" ] || exit 43
    if [ "\${2:-}" = GOTOOLCHAIN ]; then
      if [ "\${GOS_TEST_GOTOOLCHAIN+set}" = set ]; then
        printf '%s%s\n' "\$GOS_TEST_GOTOOLCHAIN" "\${GOS_TEST_CRLF:-}"
      else
        printf '%s%s\n' "\${GOTOOLCHAIN:-auto}" "\${GOS_TEST_CRLF:-}"
      fi
      exit 0
    fi
    [ "\${GOTOOLCHAIN:-}" = local ] || exit 42
    [ "\${GOS_TEST_FAIL_ENV:-}" != "\${2:-}" ] || exit 2
    case "\${2:-}" in
      GOPATH)
        if [ "\${GOS_TEST_GOPATH+set}" = set ]; then
          printf '%s%s\n' "\$GOS_TEST_GOPATH" "\${GOS_TEST_CRLF:-}"
        else
          printf '%s/go%s\n' "\$HOME" "\${GOS_TEST_CRLF:-}"
        fi
        ;;
      GOMODCACHE)
        if [ "\${GOS_TEST_GOMODCACHE+set}" = set ]; then
          printf '%s%s\n' "\$GOS_TEST_GOMODCACHE" "\${GOS_TEST_CRLF:-}"
        else
          printf '%s/pkg/mod%s\n' "\$HOME" "\${GOS_TEST_CRLF:-}"
        fi
        ;;
      GOCACHE)
        if [ -n "\${GOS_TEST_GOCACHE_OFF:-}" ]; then
          printf 'off%s\n' "\${GOS_TEST_CRLF:-}"
        elif [ "\${GOS_TEST_GOCACHE+set}" = set ]; then
          printf '%s%s\n' "\$GOS_TEST_GOCACHE" "\${GOS_TEST_CRLF:-}"
        else
          printf '%s/.cache/go-build%s\n' "\$HOME" "\${GOS_TEST_CRLF:-}"
        fi
        ;;
      GOVERSION)
        if [ "\${GOS_TEST_GOVERSION+set}" = set ]; then
          printf '%s%s\n' "\$GOS_TEST_GOVERSION" "\${GOS_TEST_CRLF:-}"
        else
          printf 'go${2}%s\n' "\${GOS_TEST_CRLF:-}"
        fi
        ;;
      *) exit 44 ;;
    esac
    ;;
  *)
    [ "\${GOTOOLCHAIN:-}" = local ] || exit 42
    printf 'go version go${2} test/amd64\n'
    ;;
esac
GO_BIN
    chmod +x "$GOS_INSTALL_DIR/bin/go"
    if [ "${GOS_VERIFY:-}" = "sumdb" ]; then
      sig="${GOS_TEST_INSTALL_SIG:-verified}"
      if [ "${GOS_TEST_INSTALL_NO_NL:-}" = "1" ]; then
        printf 'Sumdb verified (h1:abc123=, signature %s).%s' "$sig" "${GOS_TEST_INSTALL_CRLF:-}"
      else
        printf 'Sumdb verified (h1:abc123=, signature %s).%s\n' "$sig" "${GOS_TEST_INSTALL_CRLF:-}"
      fi
    fi
    ;;
esac
GOS
cat >"$test_root/bin/cygpath" <<'CYG'
#!/usr/bin/env bash
case "$1" in
  -u) printf '%s\n' "$GOS_TEST_WINDOWS_ROOT" ;;
  -w) printf 'D:\\native\\go\n' ;;
  *) exit 1 ;;
esac
CYG
chmod +x "$test_root/bin/cygpath"
export GITHUB_ACTION_PATH="$test_root/action" GITHUB_OUTPUT="$test_root/output"
export GITHUB_ENV="$test_root/env" GITHUB_PATH="$test_root/path" HOME="$test_root/home"
export INPUT_PROJECT_DIR="$test_root/project" INPUT_INSTALL_DIR="" INPUT_LATEST_PATCH="false" GO_LINE="false" RUNNER_OS=Linux RUNNER_ARCH=X64
export INPUT_VERIFY_SUMDB="false" INPUT_REQUIRE_SUMDB_SIGNATURE="false"
resolve() {
  : >"$GITHUB_OUTPUT"
  status=0
  bash "$test_root/resolve.bash" >"$test_root/log" 2>&1 || status=$?
}
for request in '' 1.25 go1.25.7 latest 1.27rc1 1.27.0-rc.1 go1.27.0-rc.1 1.27.0-beta.2; do
  export INPUT_GO_VERSION="$request"
  resolve
  assert_status 0 "$status" "action resolves $request" "$(cat "$test_root/log")"
  case "$request" in
    latest) expected=1.26.2 ;;
    1.27rc1 | 1.27.0-rc.1 | go1.27.0-rc.1) expected=1.27rc1 ;;
    1.27.0-beta.2) expected=1.27beta2 ;;
    *) expected=1.25.7 ;;
  esac
  grep -Fxq "version=$expected" "$GITHUB_OUTPUT" || fail "action resolved wrong exact version for $request"
  grep -Fxq "cache-key=gos-go${expected}-Linux-X64" "$GITHUB_OUTPUT" || fail "action emitted wrong cache-key for $request"
done
for invalid in '1.*' '--help' '1.27.1-rc.1' $'1.25.7\ncache-key=injected'; do
  export INPUT_GO_VERSION="$invalid"
  resolve
  [ "$status" -ne 0 ] || fail "action accepted invalid version input"
  [ ! -s "$GITHUB_OUTPUT" ] || fail "invalid version reached runner outputs"
done
semver_pattern=$(sed -n "/^_gos_normalize_version()/,/^}/s/.*_gos_pattern='\\([^']*\\)'.*/\\1/p" "$repo_root/gos.sh")
[ -n "$semver_pattern" ] || fail "could not extract _gos_pattern from gos.sh"
grep -Fq -- "$semver_pattern" "$repo_root/action.yml" || fail "action.yml SemVer pre-release regex drifted from gos.sh"
export INPUT_GO_VERSION=1.25.7 INPUT_INSTALL_DIR=$'/tmp/go\nversion=1.0.0'
resolve
[ "$status" -ne 0 ] && [ ! -s "$GITHUB_OUTPUT" ] || fail "multiline path reached runner outputs"
pass "action resolves project/minor/latest/exact versions and rejects unsafe runner-output inputs"

export RUNNER_OS=Windows INPUT_INSTALL_DIR='D:\custom path\go'
export GOS_TEST_WINDOWS_ROOT="$test_root/windows go"
export PATH="$test_root/bin:$PATH"
resolve
assert_status 0 "$status" "Windows action resolve" "$(cat "$test_root/log")"
export GOS_INSTALL_DIR INPUT_CACHE_GO=false
GOS_INSTALL_DIR=$(sed -n 's/^install-dir=//p' "$GITHUB_OUTPUT")
[ "$GOS_INSTALL_DIR" = "$GOS_TEST_WINDOWS_ROOT" ] || fail "native Windows install-dir was not normalized"
export GOS_VERSION_TO_INSTALL=1.25.7 GOS_REQUIRE_CHECKSUM=feed GOS_CACHE_DIR=/wrong/cache GOS_VERSIONS_DIR=/wrong/versions
: >"$GITHUB_OUTPUT"
bash "$test_root/install.bash" >"$test_root/log" 2>&1 || fail "Windows action install: $(cat "$test_root/log")"
grep -Fxq 'go-version=1.25.7' "$GITHUB_OUTPUT" || fail "action did not identify the bundled Go version"
for launcher in gos gos.sh gos.cmd; do
  [ -f "$HOME/.gos/bin/$launcher" ] || fail "action omitted Windows launcher $launcher"
done
grep -Fxq 'GOROOT=D:\native\go' "$GITHUB_ENV" || fail "action did not export native GOROOT"
grep -Fxq "GOS_INSTALL_DIR=$GOS_INSTALL_DIR" "$GITHUB_ENV" || fail "action did not preserve Bash install root"
grep -Fxq "GOS_CACHE_DIR=$HOME/.cache/gos" "$GITHUB_ENV" || fail "action cache disagrees with actions/cache path"
: >"$GITHUB_OUTPUT"
GOROOT=/stale/goroot bash "$test_root/go-env.bash" >"$test_root/log" 2>&1 || fail "action go-env: $(cat "$test_root/log")"
grep -Fxq "go-path=$HOME/go" "$GITHUB_OUTPUT" || fail "action did not emit go-path output"
grep -Fxq "go-mod-cache=$HOME/pkg/mod" "$GITHUB_OUTPUT" || fail "action did not emit go-mod-cache output"
grep -Fxq "go-cache=$HOME/.cache/go-build" "$GITHUB_OUTPUT" || fail "action did not emit go-cache output"
grep -Fxq "go-env-version=go1.25.7" "$GITHUB_OUTPUT" || fail "action did not emit go-env-version output"
grep -Fxq "go-toolchain=auto" "$GITHUB_OUTPUT" || fail "action did not emit effective go-toolchain output"

: >"$GITHUB_OUTPUT"
GOTOOLCHAIN=go1.26.0+auto GOS_TEST_CRLF=$'\r' GOS_TEST_GOCACHE_OFF=1 bash "$test_root/go-env.bash" >"$test_root/log" 2>&1 || fail "action go-env CRLF: $(cat "$test_root/log")"
grep -Fxq "go-path=$HOME/go" "$GITHUB_OUTPUT" || fail "action did not strip CRLF from go-path output"
grep -Fxq "go-mod-cache=$HOME/pkg/mod" "$GITHUB_OUTPUT" || fail "action did not strip CRLF from go-mod-cache output"
grep -Fxq "go-cache=" "$GITHUB_OUTPUT" || fail "action did not normalize GOCACHE=off to empty output"
grep -Fxq "go-env-version=go1.25.7" "$GITHUB_OUTPUT" || fail "action did not strip CRLF from go-env-version output"
grep -Fxq "go-toolchain=go1.26.0+auto" "$GITHUB_OUTPUT" || fail "action did not preserve caller GOTOOLCHAIN without CRLF"

: >"$GITHUB_OUTPUT"
GOS_TEST_GOPATH="" GOS_TEST_GOMODCACHE="" GOS_TEST_GOCACHE="" GOS_TEST_GOVERSION="" GOS_TEST_GOTOOLCHAIN="" GOS_TEST_CRLF=$'\r' \
  bash "$test_root/go-env.bash" >"$test_root/log" 2>&1 || fail "action go-env empty older-Go values: $(cat "$test_root/log")"
grep -Fxq "go-path=" "$GITHUB_OUTPUT" || fail "action did not allow empty GOPATH"
grep -Fxq "go-mod-cache=" "$GITHUB_OUTPUT" || fail "action did not allow empty GOMODCACHE (Go < 1.15)"
grep -Fxq "go-cache=" "$GITHUB_OUTPUT" || fail "action did not allow empty GOCACHE"
grep -Fxq "go-env-version=" "$GITHUB_OUTPUT" || fail "action did not allow empty GOVERSION (Go < 1.16)"
grep -Fxq "go-toolchain=" "$GITHUB_OUTPUT" || fail "action did not allow empty GOTOOLCHAIN (Go < 1.21)"

assert_bad_go_env() {
  local label="$1"
  shift
  local status=0
  : >"$GITHUB_OUTPUT"
  env "$@" bash "$test_root/go-env.bash" >"$test_root/log" 2>&1 || status=$?
  [ "$status" -ne 0 ] || fail "action go-env accepted unsafe ${label}"
  [ ! -s "$GITHUB_OUTPUT" ] || fail "unsafe ${label} reached runner outputs"
}
assert_bad_go_env "multiline GOPATH" "GOS_TEST_GOPATH=/tmp/go"$'\n'"forged=1"
assert_bad_go_env "CR in GOMODCACHE" "GOS_TEST_GOMODCACHE=/tmp/mod"$'\r'"forged"
assert_bad_go_env "multiline GOCACHE" "GOS_TEST_GOCACHE=/tmp/cache"$'\n'"forged=1"
assert_bad_go_env "CR in GOVERSION" "GOS_TEST_GOVERSION=go1.25.7"$'\r'"forged"
assert_bad_go_env "multiline GOTOOLCHAIN" "GOS_TEST_GOTOOLCHAIN=auto"$'\n'"forged=1"
assert_bad_go_env "CR in GOTOOLCHAIN" "GOS_TEST_GOTOOLCHAIN=auto"$'\r'"forged"
# A failing probe warns on stdout (where the runner reads commands) and stays
# empty unless cache-go needs that path.
for failing in GOPATH:go-path GOMODCACHE:go-mod-cache GOCACHE:go-cache GOVERSION:go-env-version; do
  output_name=${failing#*:}
  failing=${failing%%:*}
  : >"$GITHUB_OUTPUT"
  GOS_TEST_FAIL_ENV=$failing bash "$test_root/go-env.bash" >"$test_root/log" 2>"$test_root/err" || fail "action go-env failed on ${failing} without cache-go: $(cat "$test_root/log" "$test_root/err")"
  grep -Fxq "::warning::go env ${failing} failed (exit 2); leaving its output empty" "$test_root/log" || fail "action did not warn on stdout about failed ${failing}"
  grep -Fxq "${output_name}=" "$GITHUB_OUTPUT" || fail "action did not leave ${output_name} empty after a failed probe"
done
for failing in GOPATH GOVERSION; do
  : >"$GITHUB_OUTPUT"
  INPUT_CACHE_GO=true GOS_TEST_FAIL_ENV=$failing bash "$test_root/go-env.bash" >"$test_root/log" 2>&1 || fail "action go-env aborted on ${failing} with cache-go: $(cat "$test_root/log")"
  grep -Fxq "go-mod-cache=$HOME/pkg/mod" "$GITHUB_OUTPUT" || fail "action lost cache paths after a failed ${failing} probe"
done
for failing in GOMODCACHE GOCACHE; do
  : >"$GITHUB_OUTPUT"
  status=0
  INPUT_CACHE_GO=true GOS_TEST_FAIL_ENV=$failing bash "$test_root/go-env.bash" >"$test_root/log" 2>&1 || status=$?
  [ "$status" -eq 2 ] || fail "action go-env did not stop with the probe status on ${failing} with cache-go (got ${status})"
  grep -Fxq "::error::go env ${failing} failed (exit 2) and cache-go needs it" "$test_root/log" || fail "action did not report failed ${failing} with cache-go"
  [ ! -s "$GITHUB_OUTPUT" ] || fail "failed ${failing} reached runner outputs with cache-go"
done
for case_env in GOS_TEST_GOMODCACHE= GOS_TEST_GOCACHE=; do
  : >"$GITHUB_OUTPUT"
  status=0
  env INPUT_CACHE_GO=true "$case_env" bash "$test_root/go-env.bash" >"$test_root/log" 2>&1 || status=$?
  [ "$status" -eq 1 ] || fail "action go-env accepted ${case_env} with cache-go (status ${status})"
  grep -Fq "::error::go env cache paths must be single-line and non-empty" "$test_root/log" || fail "action did not explain empty ${case_env} with cache-go"
  [ ! -s "$GITHUB_OUTPUT" ] || fail "${case_env} reached runner outputs with cache-go"
done
: >"$GITHUB_OUTPUT"
INPUT_CACHE_GO=true GOS_TEST_GOCACHE_OFF=1 bash "$test_root/go-env.bash" >"$test_root/log" 2>&1 || fail "action go-env rejected GOCACHE=off with cache-go: $(cat "$test_root/log")"
grep -Fxq "go-cache=" "$GITHUB_OUTPUT" || fail "action did not map GOCACHE=off to empty with cache-go"
grep -Fxq "go-mod-cache=$HOME/pkg/mod" "$GITHUB_OUTPUT" || fail "action dropped go-mod-cache with GOCACHE=off"
pass "action normalizes Windows paths, installs Bash and native launchers, and exports matching roots and go env outputs"

# Support check step: warns with manifest file by default, fails when
# fail-on-unsupported=true, prefers check --json over offline current --json,
# warns on unknown when fail-on-unsupported=true, and rejects invalid flags.
export RUNNER_OS=Linux GITHUB_WORKSPACE="$test_root" INPUT_GO_VERSION="" INPUT_INSTALL_DIR=""
resolve
assert_status 0 "$status" "action resolve emits manifest-file" "$(cat "$test_root/log")"
manifest_out=$(sed -n 's/^manifest-file=//p' "$GITHUB_OUTPUT")
[ "$manifest_out" = "project/.go-version" ] || fail "action resolve did not emit repo-relative manifest-file, got '${manifest_out}'"

# Symlinked workspace: GITHUB_WORKSPACE via symlink must match physical manifest path.
symlink_ws_target="${test_root}/ws-real"
mkdir -p "${symlink_ws_target}/project"
if ln -s "$symlink_ws_target" "$test_root/ws-link" 2>/dev/null && [ -L "$test_root/ws-link" ]; then
  GITHUB_WORKSPACE="$test_root/ws-link" INPUT_PROJECT_DIR="${symlink_ws_target}/project" resolve
  assert_status 0 "$status" "action resolve with symlinked workspace" "$(cat "$test_root/log")"
  manifest_out=$(sed -n 's/^manifest-file=//p' "$GITHUB_OUTPUT")
  [ "$manifest_out" = "project/.go-version" ] || fail "symlinked workspace lost manifest-file, got '${manifest_out}'"
else
  skip_assertion "symlinked workspace manifest-file check skipped: this filesystem has no real symlinks"
fi

# JSON null source must yield empty manifest-file (never literal 'None').
GOS_TEST_SOURCE_NULL=1 resolve
assert_status 0 "$status" "action resolve with null source" "$(cat "$test_root/log")"
manifest_out=$(sed -n 's/^manifest-file=//p' "$GITHUB_OUTPUT")
[ -z "$manifest_out" ] || fail "null source emitted non-empty manifest-file '${manifest_out}'"

# A restored ~/.cache/gos can hold a feed from long ago, so the networked
# check --json decides and the offline current --json is only a fallback.
: >"$GITHUB_OUTPUT"
: >"$test_root/calls.log"
export GOS_INSTALLED_VERSION="1.25.7" MANIFEST_FILE="project/.go-version" INPUT_FAIL_ON_UNSUPPORTED="false"
GOS_TEST_CALL_LOG="$test_root/calls.log" GOS_TEST_CURRENT_SUPPORTED=true GOS_TEST_SUPPORTED=false \
  bash "$test_root/support.bash" >"$test_root/log" 2>&1 || fail "action support check-first warn failed: $(cat "$test_root/log")"
grep -Fxq "supported=false" "$GITHUB_OUTPUT" || fail "check --json must win over a cached current --json answer"
grep -Fxq "::warning file=project/.go-version::Go 1.25 no longer receives security patches" "$test_root/log" \
  || fail "action support did not emit warning annotation: $(cat "$test_root/log")"
if grep -q '^current ' "$test_root/calls.log"; then
  fail "current --json must not run when check --json answers: $(cat "$test_root/calls.log")"
fi

# Fallback to current --json when check --json cannot answer (offline).
: >"$GITHUB_OUTPUT"
: >"$test_root/calls.log"
export INPUT_FAIL_ON_UNSUPPORTED="true" MANIFEST_FILE=""
status=0
GOS_TEST_CALL_LOG="$test_root/calls.log" GOS_TEST_CURRENT_SUPPORTED=false GOS_TEST_SUPPORTED=null \
  bash "$test_root/support.bash" >"$test_root/log" 2>&1 || status=$?
assert_status 1 "$status" "action support fail-on-unsupported fallback" "$(cat "$test_root/log")"
grep -Fxq "supported=false" "$GITHUB_OUTPUT" || fail "action support did not emit supported=false before failing"
grep -Fxq "::error::Go 1.25 no longer receives security patches" "$test_root/log" \
  || fail "action support did not emit error annotation: $(cat "$test_root/log")"
grep -q '^current --json$' "$test_root/calls.log" || fail "support step did not fall back to current --json when check returned null"

: >"$GITHUB_OUTPUT"
GOS_TEST_CURRENT_SUPPORTED=null GOS_TEST_SUPPORTED=true \
  bash "$test_root/support.bash" >"$test_root/log" 2>&1 || fail "action support supported failed: $(cat "$test_root/log")"
grep -Fxq "supported=true" "$GITHUB_OUTPUT" || fail "action support did not emit supported=true"
if grep -Eq '::(warning|error)' "$test_root/log"; then
  fail "supported Go must not emit annotations: $(cat "$test_root/log")"
fi

# Unknown support with fail-on-unsupported=true emits warning and exits 0.
: >"$GITHUB_OUTPUT"
export INPUT_FAIL_ON_UNSUPPORTED="true"
GOS_TEST_CURRENT_SUPPORTED=null GOS_TEST_SUPPORTED=null \
  bash "$test_root/support.bash" >"$test_root/log" 2>&1 || fail "action support unknown with fail-on-unsupported=true failed: $(cat "$test_root/log")"
grep -Fxq "supported=unknown" "$GITHUB_OUTPUT" || fail "action support did not emit supported=unknown"
grep -Fq "::warning::Go support status could not be determined." "$test_root/log" \
  || fail "unknown support with fail-on-unsupported=true must warn: $(cat "$test_root/log")"

# Unknown support with fail-on-unsupported=false stays silent.
: >"$GITHUB_OUTPUT"
export INPUT_FAIL_ON_UNSUPPORTED="false"
GOS_TEST_CURRENT_SUPPORTED=null GOS_TEST_SUPPORTED=null \
  bash "$test_root/support.bash" >"$test_root/log" 2>&1 || fail "action support unknown with fail-on-unsupported=false failed: $(cat "$test_root/log")"
grep -Fxq "supported=unknown" "$GITHUB_OUTPUT" || fail "action support did not emit supported=unknown"
if grep -Eq '::(warning|error)' "$test_root/log"; then
  fail "unknown support with fail-on-unsupported=false must not emit annotations: $(cat "$test_root/log")"
fi

# Invalid fail-on-unsupported value fails closed before writing outputs.
: >"$GITHUB_OUTPUT"
export INPUT_FAIL_ON_UNSUPPORTED="yes"
status=0
GOS_TEST_CURRENT_SUPPORTED=true GOS_TEST_SUPPORTED=true \
  bash "$test_root/support.bash" >"$test_root/log" 2>&1 || status=$?
assert_status 1 "$status" "action support rejects fail-on-unsupported=yes" "$(cat "$test_root/log")"
grep -Fq "::error::fail-on-unsupported must be 'true' or 'false'" "$test_root/log" \
  || fail "invalid fail-on-unsupported did not emit clear error: $(cat "$test_root/log")"
[ ! -s "$GITHUB_OUTPUT" ] || fail "invalid fail-on-unsupported wrote to GITHUB_OUTPUT"
pass "action support step reports supported output, emits annotations, and honors fail-on-unsupported"

# Sumdb inputs: resolve validation & preflight policy export.
export RUNNER_OS=Linux INPUT_GO_VERSION="1.25.7" INPUT_INSTALL_DIR=""
for bad_sumdb in yes '' $'true\nversion=1.0.0'; do
  INPUT_VERIFY_SUMDB="$bad_sumdb" INPUT_REQUIRE_SUMDB_SIGNATURE="false" resolve
  assert_status 1 "$status" "resolve rejects verify-sumdb='${bad_sumdb}'" "$(cat "$test_root/log")"
  [ ! -s "$GITHUB_OUTPUT" ] || fail "invalid verify-sumdb wrote to GITHUB_OUTPUT"
done
for bad_sig in 1 '' $'true\nversion=1.0.0'; do
  INPUT_VERIFY_SUMDB="true" INPUT_REQUIRE_SUMDB_SIGNATURE="$bad_sig" resolve
  assert_status 1 "$status" "resolve rejects require-sumdb-signature='${bad_sig}'" "$(cat "$test_root/log")"
  [ ! -s "$GITHUB_OUTPUT" ] || fail "invalid require-sumdb-signature wrote to GITHUB_OUTPUT"
done
INPUT_VERIFY_SUMDB="false" INPUT_REQUIRE_SUMDB_SIGNATURE="true" resolve
assert_status 1 "$status" "resolve rejects require-sumdb-signature=true without verify-sumdb or GOS_VERIFY=sumdb" "$(cat "$test_root/log")"
grep -Fq "::error::require-sumdb-signature requires verify-sumdb: 'true' (or GOS_VERIFY=sumdb)" "$test_root/log" \
  || fail "missing require-sumdb-signature error: $(cat "$test_root/log")"
[ ! -s "$GITHUB_OUTPUT" ] || fail "misconfigured require-sumdb-signature wrote to GITHUB_OUTPUT"

INPUT_VERIFY_SUMDB="true" INPUT_REQUIRE_SUMDB_SIGNATURE="true" resolve
assert_status 0 "$status" "resolve accepts verify-sumdb=true with require-sumdb-signature=true" "$(cat "$test_root/log")"
GOS_VERIFY=sumdb INPUT_VERIFY_SUMDB="false" INPUT_REQUIRE_SUMDB_SIGNATURE="true" resolve
assert_status 0 "$status" "resolve accepts ambient GOS_VERIFY=sumdb with require-sumdb-signature=true" "$(cat "$test_root/log")"

# Empty go-version calls gos use --print, which runs _gos_validate_verify_policy.
export INPUT_GO_VERSION=""
: >"$test_root/env.log"
GOS_TEST_ENV_LOG="$test_root/env.log" GOS_REQUIRE_SUMDB_SIGNATURE=1 INPUT_VERIFY_SUMDB="true" INPUT_REQUIRE_SUMDB_SIGNATURE="false" resolve
assert_status 0 "$status" "resolve exports GOS_VERIFY=sumdb before gos use --print with ambient GOS_REQUIRE_SUMDB_SIGNATURE=1" "$(cat "$test_root/log")"
grep -Fq "use --print|GOS_VERIFY=sumdb|GOS_REQUIRE_SUMDB_SIGNATURE=1" "$test_root/env.log" \
  || fail "resolve did not export GOS_VERIFY=sumdb before gos use --print: $(cat "$test_root/env.log")"
GOS_VERIFY=bogus INPUT_VERIFY_SUMDB="true" INPUT_REQUIRE_SUMDB_SIGNATURE="false" resolve
assert_status 0 "$status" "resolve overrides invalid ambient GOS_VERIFY when verify-sumdb=true" "$(cat "$test_root/log")"
pass "action resolve validates sumdb inputs and exports active verify policy before gos use --print"

# Install step: default (skipped), fresh sumdb (verified/unchecked/CRLF/no-NL/strict/ambient),
# and already-installed no-op fallback (success + failure paths).
export GOS_INSTALL_DIR="$test_root/sumdb-go" GOS_VERSION_TO_INSTALL="1.25.7" GOS_REQUIRE_CHECKSUM="feed"
run_install_step() {
  : >"$GITHUB_OUTPUT"
  : >"$GITHUB_ENV"
  : >"$GITHUB_PATH"
  : >"$test_root/env.log"
  status=0
  env GOS_TEST_ENV_LOG="$test_root/env.log" "$@" bash "$test_root/install.bash" >"$test_root/log" 2>&1 || status=$?
}

run_install_step INPUT_VERIFY_SUMDB=false INPUT_REQUIRE_SUMDB_SIGNATURE=false
assert_status 0 "$status" "install with verify-sumdb=false" "$(cat "$test_root/log")"
grep -Fxq "sumdb-ran=false" "$GITHUB_OUTPUT" || fail "expected sumdb-ran=false"
grep -Fxq "installation-verified=false" "$GITHUB_OUTPUT" || fail "expected installation-verified=false"
grep -Fxq "sumdb-signature=skipped" "$GITHUB_OUTPUT" || fail "expected sumdb-signature=skipped"
! grep -Eq '^GOS_(VERIFY|REQUIRE_SUMDB_SIGNATURE)=' "$GITHUB_ENV" || fail "sumdb env leaked into GITHUB_ENV"

run_install_step INPUT_VERIFY_SUMDB=true INPUT_REQUIRE_SUMDB_SIGNATURE=false GOS_TEST_INSTALL_SIG=verified
assert_status 0 "$status" "install with verify-sumdb=true (verified)" "$(cat "$test_root/log")"
grep -Fq "install 1.25.7|GOS_VERIFY=sumdb|GOS_REQUIRE_SUMDB_SIGNATURE=<unset>" "$test_root/env.log" \
  || fail "install did not pass GOS_VERIFY=sumdb: $(cat "$test_root/env.log")"
grep -Fxq "sumdb-ran=true" "$GITHUB_OUTPUT" || fail "expected sumdb-ran=true"
grep -Fxq "installation-verified=false" "$GITHUB_OUTPUT" || fail "expected installation-verified=false"
grep -Fxq "sumdb-signature=verified" "$GITHUB_OUTPUT" || fail "expected sumdb-signature=verified"
! grep -Eq '^GOS_(VERIFY|REQUIRE_SUMDB_SIGNATURE)=' "$GITHUB_ENV" || fail "sumdb env leaked into GITHUB_ENV"

run_install_step INPUT_VERIFY_SUMDB=true INPUT_REQUIRE_SUMDB_SIGNATURE=false GOS_TEST_INSTALL_SIG=unchecked GOS_TEST_INSTALL_CRLF=$'\r' GOS_TEST_INSTALL_NO_NL=1
assert_status 0 "$status" "install with verify-sumdb=true (unchecked, CRLF, no trailing NL)" "$(cat "$test_root/log")"
grep -Fxq "sumdb-ran=true" "$GITHUB_OUTPUT" || fail "expected sumdb-ran=true for CRLF no-NL"
grep -Fxq "installation-verified=false" "$GITHUB_OUTPUT" || fail "expected installation-verified=false for CRLF no-NL"
grep -Fxq "sumdb-signature=unchecked" "$GITHUB_OUTPUT" || fail "expected sumdb-signature=unchecked for CRLF no-NL"

run_install_step INPUT_VERIFY_SUMDB=true INPUT_REQUIRE_SUMDB_SIGNATURE=true GOS_TEST_INSTALL_EXIT=4
assert_status 4 "$status" "install propagates exit 4 when strict sumdb fails" "$(cat "$test_root/log")"
grep -Fq "install 1.25.7|GOS_VERIFY=sumdb|GOS_REQUIRE_SUMDB_SIGNATURE=1" "$test_root/env.log" \
  || fail "install did not pass GOS_REQUIRE_SUMDB_SIGNATURE=1: $(cat "$test_root/env.log")"
[ ! -s "$GITHUB_OUTPUT" ] && [ ! -s "$GITHUB_ENV" ] && [ ! -s "$GITHUB_PATH" ] \
  || fail "failed strict sumdb install mutated runner files"

run_install_step GOS_VERIFY=sumdb INPUT_VERIFY_SUMDB=false INPUT_REQUIRE_SUMDB_SIGNATURE=false GOS_TEST_INSTALL_SIG=unchecked
assert_status 0 "$status" "install detects ambient GOS_VERIFY=sumdb" "$(cat "$test_root/log")"
grep -Fxq "sumdb-ran=true" "$GITHUB_OUTPUT" || fail "expected sumdb-ran=true with ambient GOS_VERIFY=sumdb"
grep -Fxq "installation-verified=false" "$GITHUB_OUTPUT" || fail "expected installation-verified=false with ambient GOS_VERIFY=sumdb"
grep -Fxq "sumdb-signature=unchecked" "$GITHUB_OUTPUT" || fail "expected sumdb-signature=unchecked with ambient GOS_VERIFY=sumdb"

# Already-installed no-op: falls back to gos verify --json "$GOS_VERSION_TO_INSTALL" inside install.
run_install_step INPUT_VERIFY_SUMDB=true INPUT_REQUIRE_SUMDB_SIGNATURE=false GOS_TEST_INSTALL_NOOP=1 GOS_TEST_VERIFY_SIG=verified
assert_status 0 "$status" "install no-op fallback runs gos verify --json" "$(cat "$test_root/log")"
grep -Fq "verify --json 1.25.7|GOS_VERIFY=sumdb|GOS_REQUIRE_SUMDB_SIGNATURE=<unset>" "$test_root/env.log" \
  || fail "no-op install did not pin version in verify --json with GOS_VERIFY=sumdb: $(cat "$test_root/env.log")"
grep -Fxq "sumdb-ran=true" "$GITHUB_OUTPUT" || fail "no-op fallback did not emit sumdb-ran=true"
grep -Fxq "installation-verified=true" "$GITHUB_OUTPUT" || fail "no-op fallback did not emit installation-verified=true"
grep -Fxq "sumdb-signature=verified" "$GITHUB_OUTPUT" || fail "no-op fallback did not emit sumdb-signature=verified"

run_install_step GOS_VERIFY=sumdb GOS_REQUIRE_SUMDB_SIGNATURE=1 INPUT_VERIFY_SUMDB=false INPUT_REQUIRE_SUMDB_SIGNATURE=false GOS_TEST_INSTALL_NOOP=1 GOS_TEST_VERIFY_SIG=verified
assert_status 0 "$status" "install no-op fallback with ambient GOS_VERIFY=sumdb and GOS_REQUIRE_SUMDB_SIGNATURE=1" "$(cat "$test_root/log")"
grep -Fq "verify --json 1.25.7|GOS_VERIFY=sumdb|GOS_REQUIRE_SUMDB_SIGNATURE=1" "$test_root/env.log" \
  || fail "no-op install lost ambient GOS_REQUIRE_SUMDB_SIGNATURE=1: $(cat "$test_root/env.log")"
grep -Fxq "installation-verified=true" "$GITHUB_OUTPUT" || fail "ambient no-op fallback did not emit installation-verified=true"
grep -Fxq "sumdb-signature=verified" "$GITHUB_OUTPUT" || fail "ambient no-op fallback did not emit sumdb-signature=verified"

# Defense-in-depth: fail closed with exit 4 if GOS_REQUIRE_SUMDB_SIGNATURE=1 sees unchecked.
run_install_step INPUT_VERIFY_SUMDB=true INPUT_REQUIRE_SUMDB_SIGNATURE=true GOS_TEST_INSTALL_SIG=unchecked
assert_status 4 "$status" "install fails closed when required signature is unchecked" "$(cat "$test_root/log")"
grep -Fq "::error::sumdb signature verification was required, but signature status was 'unchecked'" "$test_root/log" \
  || fail "unchecked strict install did not emit ::error:: annotation: $(cat "$test_root/log")"
[ ! -s "$GITHUB_OUTPUT" ] && [ ! -s "$GITHUB_ENV" ] && [ ! -s "$GITHUB_PATH" ] \
  || fail "unchecked strict install mutated runner files"

run_install_step GOS_VERIFY=sumdb GOS_REQUIRE_SUMDB_SIGNATURE=1 INPUT_VERIFY_SUMDB=false INPUT_REQUIRE_SUMDB_SIGNATURE=false GOS_TEST_INSTALL_NOOP=1 GOS_TEST_VERIFY_SIG=unchecked
assert_status 4 "$status" "no-op verify fails closed when required signature is unchecked" "$(cat "$test_root/log")"
grep -Fq "::error::sumdb signature verification was required, but signature status was 'unchecked'" "$test_root/log" \
  || fail "unchecked strict no-op verify did not emit ::error:: annotation: $(cat "$test_root/log")"
[ ! -s "$GITHUB_OUTPUT" ] && [ ! -s "$GITHUB_ENV" ] && [ ! -s "$GITHUB_PATH" ] \
  || fail "unchecked strict no-op verify mutated runner files"

# No-op fallback failure: prints JSON + error, propagates exit code, does not touch runner files.
run_install_step INPUT_VERIFY_SUMDB=true INPUT_REQUIRE_SUMDB_SIGNATURE=false GOS_TEST_INSTALL_NOOP=1 \
  GOS_TEST_VERIFY_EXIT=4 'GOS_TEST_VERIFY_JSON={"version":"go1.25.7","sumdb":"failed","ok":false}'
assert_status 4 "$status" "install no-op fallback propagates verify failure exit 4" "$(cat "$test_root/log")"
grep -Fq '{"version":"go1.25.7","sumdb":"failed","ok":false}' "$test_root/log" \
  || fail "no-op verify failure did not print JSON report: $(cat "$test_root/log")"
grep -Fq "::error::gos verify failed for the existing installation (exit 4); see the JSON report above" "$test_root/log" \
  || fail "no-op verify failure did not emit ::error:: annotation: $(cat "$test_root/log")"
[ ! -s "$GITHUB_OUTPUT" ] && [ ! -s "$GITHUB_ENV" ] && [ ! -s "$GITHUB_PATH" ] \
  || fail "failed no-op verify mutated runner files"

# No-op fallback missing sumdb_signature fails closed.
run_install_step INPUT_VERIFY_SUMDB=true INPUT_REQUIRE_SUMDB_SIGNATURE=false GOS_TEST_INSTALL_NOOP=1 \
  GOS_TEST_VERIFY_EXIT=0 'GOS_TEST_VERIFY_JSON={"version":"go1.25.7","ok":true}'
assert_status 1 "$status" "install no-op fallback fails closed without sumdb_signature" "$(cat "$test_root/log")"
grep -Fq "::error::gos verify did not report sumdb_signature" "$test_root/log" \
  || fail "missing sumdb_signature did not emit clear error: $(cat "$test_root/log")"
[ ! -s "$GITHUB_OUTPUT" ] && [ ! -s "$GITHUB_ENV" ] && [ ! -s "$GITHUB_PATH" ] \
  || fail "missing sumdb_signature mutated runner files"
pass "action install handles sumdb policy, signature output, and already-installed no-op verify fallback"

# Verify step: skips redundant sumdb (unsetting both env vars) when install already ran it.
[ -f "$test_root/verify.bash" ] || fail "action.yml verify step was not extracted (missing id: verify)"
: >"$test_root/env.log"
status=0
GOS_TEST_ENV_LOG="$test_root/env.log" GOS_VERIFY=sumdb GOS_REQUIRE_SUMDB_SIGNATURE=1 INSTALL_SUMDB_RAN=true \
  bash "$test_root/verify.bash" >"$test_root/log" 2>&1 || status=$?
assert_status 0 "$status" "verify step unsets GOS_VERIFY and GOS_REQUIRE_SUMDB_SIGNATURE when INSTALL_SUMDB_RAN=true" "$(cat "$test_root/log")"
grep -Fq "verify|GOS_VERIFY=<unset>|GOS_REQUIRE_SUMDB_SIGNATURE=<unset>" "$test_root/env.log" \
  || fail "verify step did not unset both sumdb vars: $(cat "$test_root/env.log")"

: >"$test_root/env.log"
status=0
GOS_TEST_ENV_LOG="$test_root/env.log" GOS_VERIFY=sumdb INSTALL_SUMDB_RAN=false \
  bash "$test_root/verify.bash" >"$test_root/log" 2>&1 || status=$?
assert_status 0 "$status" "verify step preserves GOS_VERIFY when INSTALL_SUMDB_RAN=false" "$(cat "$test_root/log")"
grep -Fq "verify|GOS_VERIFY=sumdb|GOS_REQUIRE_SUMDB_SIGNATURE=<unset>" "$test_root/env.log" \
  || fail "verify step unexpectedly unset GOS_VERIFY when INSTALL_SUMDB_RAN=false: $(cat "$test_root/env.log")"
pass "action verify step deduplicates sumdb without tripping GOS_REQUIRE_SUMDB_SIGNATURE"

# latest-patch input and old-patch warning for go X.Y.Z directives.
export RUNNER_OS=Linux RUNNER_ARCH=X64 GITHUB_WORKSPACE="$test_root"
export INPUT_GO_VERSION="" INPUT_PROJECT_DIR="$test_root/project" INPUT_INSTALL_DIR="" INPUT_LATEST_PATCH="false"

# go 1.26.0 default: keeps 1.26.0, marks go-line=true.
GOS_TEST_USE_VERSION="1.26.0" GOS_TEST_USE_FILE="go.mod" GOS_TEST_USE_DIRECTIVE="go" resolve
assert_status 0 "$status" "resolve go 1.26.0 default" "$(cat "$test_root/log")"
grep -Fxq "version=1.26.0" "$GITHUB_OUTPUT" || fail "default go 1.26.0 changed version: $(cat "$GITHUB_OUTPUT")"
grep -Fxq "go-line=true" "$GITHUB_OUTPUT" || fail "default go 1.26.0 did not set go-line=true: $(cat "$GITHUB_OUTPUT")"
grep -Fxq "cache-key=gos-go1.26.0-Linux-X64" "$GITHUB_OUTPUT" || fail "default go 1.26.0 cache-key wrong: $(cat "$GITHUB_OUTPUT")"

# go 1.26.0 with latest-patch=true: upgrades to 1.26.2 and updates cache-key.
INPUT_LATEST_PATCH="true" GOS_TEST_USE_VERSION="1.26.0" GOS_TEST_USE_FILE="go.mod" GOS_TEST_USE_DIRECTIVE="go" resolve
assert_status 0 "$status" "resolve go 1.26.0 latest-patch=true" "$(cat "$test_root/log")"
grep -Fxq "version=1.26.2" "$GITHUB_OUTPUT" || fail "latest-patch did not upgrade 1.26.0 to 1.26.2: $(cat "$GITHUB_OUTPUT")"
grep -Fxq "go-line=true" "$GITHUB_OUTPUT" || fail "latest-patch lost go-line=true: $(cat "$GITHUB_OUTPUT")"
grep -Fxq "cache-key=gos-go1.26.2-Linux-X64" "$GITHUB_OUTPUT" || fail "latest-patch cache-key did not follow 1.26.2: $(cat "$GITHUB_OUTPUT")"

# go 1.26.9 with latest-patch=true: never downgrades below the declared minimum.
INPUT_LATEST_PATCH="true" GOS_TEST_USE_VERSION="1.26.9" GOS_TEST_USE_FILE="go.mod" GOS_TEST_USE_DIRECTIVE="go" resolve
assert_status 0 "$status" "resolve go 1.26.9 latest-patch=true" "$(cat "$test_root/log")"
grep -Fxq "version=1.26.9" "$GITHUB_OUTPUT" || fail "latest-patch downgraded 1.26.9: $(cat "$GITHUB_OUTPUT")"
if grep -Fq "::warning" "$test_root/log"; then
  fail "no-downgrade case must not warn: $(cat "$test_root/log")"
fi

# A multi-digit patch compares as a number, not as text.
INPUT_LATEST_PATCH="true" GOS_TEST_LIST_OUTPUT="go1.26.10" GOS_TEST_USE_VERSION="1.26.9" GOS_TEST_USE_FILE="go.mod" GOS_TEST_USE_DIRECTIVE="go" resolve
assert_status 0 "$status" "resolve multi-digit patch latest-patch=true" "$(cat "$test_root/log")"
grep -Fxq "version=1.26.10" "$GITHUB_OUTPUT" || fail "latest-patch did not take 1.26.10 over 1.26.9: $(cat "$GITHUB_OUTPUT")"

# CRLF-emitting jq (as on native Windows) must not clear manifest-file.
mkdir -p "$test_root/crlf-jq-bin"
cat >"$test_root/crlf-jq-bin/jq" <<CRLF_JQ
#!/usr/bin/env bash
printf '%s/project/go.mod\r\n' "$test_root"
CRLF_JQ
chmod +x "$test_root/crlf-jq-bin/jq"
PATH="$test_root/crlf-jq-bin:$PATH" INPUT_LATEST_PATCH="false" GOS_TEST_USE_VERSION="1.26.0" GOS_TEST_USE_FILE="go.mod" GOS_TEST_USE_DIRECTIVE="go" resolve
assert_status 0 "$status" "resolve with CRLF jq output" "$(cat "$test_root/log")"
grep -Fxq "manifest-file=project/go.mod" "$GITHUB_OUTPUT" || fail "CRLF jq output cleared manifest-file: $(cat "$GITHUB_OUTPUT")"

# go 1.27rc1: exact and silent in both modes (not a patch line).
for lp_mode in false true; do
  INPUT_LATEST_PATCH="$lp_mode" GOS_TEST_USE_VERSION="1.27rc1" GOS_TEST_USE_FILE="go.mod" GOS_TEST_USE_DIRECTIVE="go" resolve
  assert_status 0 "$status" "resolve go 1.27rc1 latest-patch=${lp_mode}" "$(cat "$test_root/log")"
  grep -Fxq "version=1.27rc1" "$GITHUB_OUTPUT" || fail "go 1.27rc1 changed version under latest-patch=${lp_mode}: $(cat "$GITHUB_OUTPUT")"
  grep -Fxq "go-line=false" "$GITHUB_OUTPUT" || fail "go 1.27rc1 set go-line=true under latest-patch=${lp_mode}: $(cat "$GITHUB_OUTPUT")"
done

# toolchain directive, .go-version (directive null), and explicit go-version stay exact in both modes.
for lp_mode in false true; do
  INPUT_LATEST_PATCH="$lp_mode" GOS_TEST_USE_VERSION="1.26.0" GOS_TEST_USE_FILE="go.mod" GOS_TEST_USE_DIRECTIVE="toolchain" resolve
  assert_status 0 "$status" "resolve toolchain 1.26.0 latest-patch=${lp_mode}" "$(cat "$test_root/log")"
  grep -Fxq "version=1.26.0" "$GITHUB_OUTPUT" || fail "toolchain pin upgraded under latest-patch=${lp_mode}"
  grep -Fxq "go-line=false" "$GITHUB_OUTPUT" || fail "toolchain pin set go-line=true"

  INPUT_LATEST_PATCH="$lp_mode" GOS_TEST_USE_VERSION="1.26.0" GOS_TEST_USE_FILE=".go-version" GOS_TEST_USE_DIRECTIVE="null" resolve
  assert_status 0 "$status" "resolve .go-version 1.26.0 latest-patch=${lp_mode}" "$(cat "$test_root/log")"
  grep -Fxq "version=1.26.0" "$GITHUB_OUTPUT" || fail ".go-version pin upgraded under latest-patch=${lp_mode}"
  grep -Fxq "go-line=false" "$GITHUB_OUTPUT" || fail ".go-version pin set go-line=true"

  INPUT_LATEST_PATCH="$lp_mode" INPUT_GO_VERSION="1.26.0" resolve
  assert_status 0 "$status" "resolve explicit go-version 1.26.0 latest-patch=${lp_mode}" "$(cat "$test_root/log")"
  grep -Fxq "version=1.26.0" "$GITHUB_OUTPUT" || fail "explicit go-version upgraded under latest-patch=${lp_mode}"
  grep -Fxq "go-line=false" "$GITHUB_OUTPUT" || fail "explicit go-version set go-line=true"
done

# verify-sumdb covers the patch that latest-patch chose, not the declared one.
GOS_REQUIRE_SUMDB_SIGNATURE=1 INPUT_VERIFY_SUMDB="true" INPUT_LATEST_PATCH="true" GOS_TEST_USE_VERSION="1.26.0" GOS_TEST_USE_FILE="go.mod" GOS_TEST_USE_DIRECTIVE="go" resolve
assert_status 0 "$status" "resolve latest-patch=true with verify-sumdb=true" "$(cat "$test_root/log")"
chosen=$(sed -n 's/^version=//p' "$GITHUB_OUTPUT")
[ "$chosen" = "1.26.2" ] || fail "latest-patch with verify-sumdb chose '${chosen}'"
run_install_step GOS_VERSION_TO_INSTALL="$chosen" INPUT_VERIFY_SUMDB=true GOS_TEST_INSTALL_NOOP=1
assert_status 0 "$status" "no-op install of the chosen patch" "$(cat "$test_root/log")"
grep -Fq "verify --json 1.26.2|GOS_VERIFY=sumdb|" "$test_root/env.log" \
  || fail "sumdb did not verify the chosen patch: $(cat "$test_root/env.log")"

# latest-patch=true with failing list: installs declared version, warns, exits 0.
INPUT_LATEST_PATCH="true" GOS_TEST_LIST_FAIL="1" GOS_TEST_USE_VERSION="1.26.0" GOS_TEST_USE_FILE="go.mod" GOS_TEST_USE_DIRECTIVE="go" resolve
assert_status 0 "$status" "resolve latest-patch=true list failure" "$(cat "$test_root/log")"
grep -Fxq "version=1.26.0" "$GITHUB_OUTPUT" || fail "list failure lost declared version: $(cat "$GITHUB_OUTPUT")"
grep -Fxq "::warning::Could not find the newest 1.26 patch; installing the declared 1.26.0." "$test_root/log" \
  || fail "list failure did not emit fallback warning: $(cat "$test_root/log")"

# latest-patch=true for 1.20.5 when feed only lists bare go1.20: must not treat 20 as patch number.
INPUT_LATEST_PATCH="true" GOS_TEST_LIST_OUTPUT="go1.20" GOS_TEST_USE_VERSION="1.20.5" GOS_TEST_USE_FILE="go.mod" GOS_TEST_USE_DIRECTIVE="go" resolve
assert_status 0 "$status" "resolve latest-patch=true bare 1.20 only" "$(cat "$test_root/log")"
grep -Fxq "version=1.20.5" "$GITHUB_OUTPUT" || fail "bare go1.20 corrupted 1.20.5: $(cat "$GITHUB_OUTPUT")"
grep -Fxq "::warning::Could not find the newest 1.20 patch; installing the declared 1.20.5." "$test_root/log" \
  || fail "bare go1.20 did not emit fallback warning: $(cat "$test_root/log")"

# Invalid latest-patch fails closed before writing outputs.
INPUT_LATEST_PATCH="yes" resolve
assert_status 1 "$status" "resolve rejects invalid latest-patch" "$(cat "$test_root/log")"
grep -Fq "::error::" "$test_root/log" || fail "invalid latest-patch did not emit ::error::"
[ ! -s "$GITHUB_OUTPUT" ] || fail "invalid latest-patch wrote to GITHUB_OUTPUT"
pass "action resolve handles latest-patch, go-line detection, fallbacks, and invalid input"

# Support step patch-behind output and annotations.
export INPUT_FAIL_ON_UNSUPPORTED="false" INPUT_LATEST_PATCH="false"
export GOS_INSTALLED_VERSION="1.26.0" MANIFEST_FILE="go.mod" GO_LINE="true"

: >"$GITHUB_OUTPUT"
GOS_TEST_SUPPORTED=true GOS_TEST_LATEST_PATCH=1.26.12 GOS_TEST_PATCH_BEHIND=true \
  bash "$test_root/support.bash" >"$test_root/log" 2>&1 || fail "support patch-behind with file failed: $(cat "$test_root/log")"
grep -Fxq "patch-behind=true" "$GITHUB_OUTPUT" || fail "support did not write patch-behind=true"
grep -Fxq "::warning file=go.mod::Go 1.26.0 installed; the newest 1.26 patch is 1.26.12. Set latest-patch: true to install it, or pin 1.26.0 in .go-version to keep it without this warning." "$test_root/log" \
  || fail "support patch-behind warning mismatch: $(cat "$test_root/log")"

: >"$GITHUB_OUTPUT"
MANIFEST_FILE="" GOS_TEST_SUPPORTED=true GOS_TEST_LATEST_PATCH=1.26.12 GOS_TEST_PATCH_BEHIND=true \
  bash "$test_root/support.bash" >"$test_root/log" 2>&1 || fail "support patch-behind without file failed: $(cat "$test_root/log")"
grep -Fxq "::warning::Go 1.26.0 installed; the newest 1.26 patch is 1.26.12. Set latest-patch: true to install it, or pin 1.26.0 in .go-version to keep it without this warning." "$test_root/log" \
  || fail "support patch-behind warning without file mismatch: $(cat "$test_root/log")"

# Behind + go-line + latest-patch=true (e.g. list failed in resolve): fact only, no advice.
: >"$GITHUB_OUTPUT"
INPUT_LATEST_PATCH="true" GOS_TEST_SUPPORTED=true GOS_TEST_LATEST_PATCH=1.26.12 GOS_TEST_PATCH_BEHIND=true \
  bash "$test_root/support.bash" >"$test_root/log" 2>&1 || fail "support patch-behind latest-patch=true failed: $(cat "$test_root/log")"
grep -Fxq "patch-behind=true" "$GITHUB_OUTPUT" || fail "support latest-patch=true did not write patch-behind=true"
grep -Fxq "::warning file=go.mod::Go 1.26.0 installed; the newest 1.26 patch is 1.26.12." "$test_root/log" \
  || fail "support latest-patch=true warning should state fact only: $(cat "$test_root/log")"

# Behind + pin (go-line=false): no annotation, still emits patch-behind=true.
: >"$GITHUB_OUTPUT"
GO_LINE="false" GOS_TEST_SUPPORTED=true GOS_TEST_LATEST_PATCH=1.26.12 GOS_TEST_PATCH_BEHIND=true \
  bash "$test_root/support.bash" >"$test_root/log" 2>&1 || fail "support patch-behind pin failed: $(cat "$test_root/log")"
grep -Fxq "patch-behind=true" "$GITHUB_OUTPUT" || fail "support pin did not write patch-behind=true"
if grep -Eq '::(warning|error)' "$test_root/log"; then
  fail "pinned version behind on patch must not emit annotation: $(cat "$test_root/log")"
fi

# Not behind: no annotation, emits patch-behind=false.
: >"$GITHUB_OUTPUT"
GO_LINE="true" GOS_INSTALLED_VERSION="1.26.12" GOS_TEST_SUPPORTED=true GOS_TEST_LATEST_PATCH=1.26.12 GOS_TEST_PATCH_BEHIND=false \
  bash "$test_root/support.bash" >"$test_root/log" 2>&1 || fail "support not behind failed: $(cat "$test_root/log")"
grep -Fxq "patch-behind=false" "$GITHUB_OUTPUT" || fail "support did not write patch-behind=false"
if grep -Eq '::(warning|error)' "$test_root/log"; then
  fail "up-to-date patch must not emit annotation: $(cat "$test_root/log")"
fi

# Empty check output (offline): patch-behind=unknown, silent, exit 0.
: >"$GITHUB_OUTPUT"
GOS_INSTALLED_VERSION="1.26.0" GOS_TEST_CHECK_EMPTY=1 GOS_TEST_CURRENT_SUPPORTED=null \
  bash "$test_root/support.bash" >"$test_root/log" 2>&1 || fail "support empty check failed: $(cat "$test_root/log")"
grep -Fxq "patch-behind=unknown" "$GITHUB_OUTPUT" || fail "empty check did not write patch-behind=unknown"
if grep -Eq '::(warning|error)' "$test_root/log"; then
  fail "empty check with fail-on-unsupported=false must stay silent: $(cat "$test_root/log")"
fi

# fail-on-unsupported=true exit 1 still writes patch-behind.
: >"$GITHUB_OUTPUT"
status=0
INPUT_FAIL_ON_UNSUPPORTED="true" GOS_INSTALLED_VERSION="1.24.0" GOS_TEST_SUPPORTED=false GOS_TEST_LATEST_PATCH=null GOS_TEST_PATCH_BEHIND=null \
  bash "$test_root/support.bash" >"$test_root/log" 2>&1 || status=$?
assert_status 1 "$status" "support fail-on-unsupported exits 1" "$(cat "$test_root/log")"
grep -Fxq "supported=false" "$GITHUB_OUTPUT" || fail "fail-on-unsupported exit did not write supported=false"
grep -Fxq "patch-behind=unknown" "$GITHUB_OUTPUT" || fail "fail-on-unsupported exit did not write patch-behind=unknown"
pass "action support emits patch-behind and old-patch warning for go lines only"

# Class guard against the real gos.sh so stub drift cannot hide a renamed field.
real_ws="${test_root}/real-ws"
mkdir -p "${real_ws}/real-go" "${real_ws}/real-tc" "${test_root}/real-home/.cache/gos" "${test_root}/real-go-root/bin" "${test_root}/no-net-bin"
printf 'module example.com/realgo\n\ngo 1.26.0\n' >"${real_ws}/real-go/go.mod"
printf 'module example.com/realtc\n\ngo 1.26.0\ntoolchain go1.26.2\n' >"${real_ws}/real-tc/go.mod"
for tool in curl wget; do
  printf '#!/usr/bin/env bash\nexit 7\n' >"${test_root}/no-net-bin/${tool}"
  chmod +x "${test_root}/no-net-bin/${tool}"
done
cat >"${test_root}/real-go-root/bin/go" <<'REAL_GO_STUB'
#!/usr/bin/env bash
printf 'go version go1.26.0 linux/amd64\n'
REAL_GO_STUB
chmod +x "${test_root}/real-go-root/bin/go"
cat >"${test_root}/real-home/.cache/gos/feed-default.json" <<'REAL_FEED'
[
  {"version": "go1.27.5", "files": []},
  {"version": "go1.26.12", "files": []}
]
REAL_FEED

: >"$GITHUB_OUTPUT"
HOME="${test_root}/real-home" GITHUB_ACTION_PATH="$repo_root" GITHUB_WORKSPACE="$real_ws" \
  INPUT_GO_VERSION="" INPUT_PROJECT_DIR="${real_ws}/real-go" INPUT_INSTALL_DIR="" INPUT_LATEST_PATCH="false" \
  RUNNER_OS=Linux RUNNER_ARCH=X64 GOWORK=off \
  bash "$test_root/resolve.bash" >"$test_root/log" 2>&1 || fail "real gos.sh resolve (go line) failed: $(cat "$test_root/log")"
grep -Fxq "version=1.26.0" "$GITHUB_OUTPUT" || fail "real gos.sh resolve (go line) wrong version: $(cat "$GITHUB_OUTPUT")"
grep -Fxq "go-line=true" "$GITHUB_OUTPUT" || fail "real gos.sh resolve (go line) missed go-line=true: $(cat "$GITHUB_OUTPUT")"
grep -Fxq "manifest-file=real-go/go.mod" "$GITHUB_OUTPUT" || fail "real gos.sh resolve (go line) wrong manifest-file: $(cat "$GITHUB_OUTPUT")"

: >"$GITHUB_OUTPUT"
HOME="${test_root}/real-home" GITHUB_ACTION_PATH="$repo_root" GITHUB_WORKSPACE="$real_ws" \
  INPUT_GO_VERSION="" INPUT_PROJECT_DIR="${real_ws}/real-tc" INPUT_INSTALL_DIR="" INPUT_LATEST_PATCH="false" \
  RUNNER_OS=Linux RUNNER_ARCH=X64 GOWORK=off \
  bash "$test_root/resolve.bash" >"$test_root/log" 2>&1 || fail "real gos.sh resolve (toolchain) failed: $(cat "$test_root/log")"
grep -Fxq "version=1.26.2" "$GITHUB_OUTPUT" || fail "real gos.sh resolve (toolchain) wrong version: $(cat "$GITHUB_OUTPUT")"
grep -Fxq "go-line=false" "$GITHUB_OUTPUT" || fail "real gos.sh resolve (toolchain) set go-line=true: $(cat "$GITHUB_OUTPUT")"

: >"$GITHUB_OUTPUT"
PATH="${test_root}/no-net-bin:${PATH}" HOME="${test_root}/real-home" GITHUB_ACTION_PATH="$repo_root" \
  GOS_INSTALL_DIR="${test_root}/real-go-root" GOS_INSTALLED_VERSION="1.26.0" \
  MANIFEST_FILE="real-go/go.mod" GO_LINE="true" INPUT_FAIL_ON_UNSUPPORTED="false" INPUT_LATEST_PATCH="false" \
  GOS_FEED_TTL=3600 GOS_ALLOW_UNSUPPORTED_OS=1 \
  bash "$test_root/support.bash" >"$test_root/log" 2>&1 || fail "real gos.sh support failed: $(cat "$test_root/log")"
grep -Fxq "supported=true" "$GITHUB_OUTPUT" || fail "real gos.sh support wrong supported: $(cat "$GITHUB_OUTPUT")"
grep -Fxq "patch-behind=true" "$GITHUB_OUTPUT" || fail "real gos.sh support wrong patch-behind: $(cat "$GITHUB_OUTPUT")"
grep -Fxq "::warning file=real-go/go.mod::Go 1.26.0 installed; the newest 1.26 patch is 1.26.12. Set latest-patch: true to install it, or pin 1.26.0 in .go-version to keep it without this warning." "$test_root/log" \
  || fail "real gos.sh support warning mismatch: $(cat "$test_root/log")"
pass "action resolve and support steps integrate end-to-end with real gos.sh"

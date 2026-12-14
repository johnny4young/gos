#!/usr/bin/env bash
set -euo pipefail
# Run the actual composite run blocks offline with controlled runner inputs.
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/lib.bash
. "${repo_root}/tests/lib.bash"
test_root=$(mktemp -d)
trap 'rm -rf "$test_root"' EXIT
ruby -ryaml -e 'YAML.load_file(ARGV[0]).fetch("runs").fetch("steps").each { |s| File.write(File.join(ARGV[1], s["id"] + ".bash"), s["run"]) if s["run"] && s["id"] }' "$repo_root/action.yml" "$test_root"
mkdir -p "$test_root/action/packaging/windows" "$test_root/bin" "$test_root/home" "$test_root/project"
cp "$repo_root/packaging/windows/gos.cmd" "$test_root/action/packaging/windows/gos.cmd"
cat >"$test_root/action/gos.sh" <<'GOS'
#!/usr/bin/env bash
set -euo pipefail
case "$1" in
  use)
    case "${2:-}" in
      --print)
        if [ "${3:-}" = "--json" ]; then
          printf '{"version":"go1.25","source":"%s/.go-version"}\n' "$PWD"
        else
          printf 'go1.25\n'
        fi
        ;;
    esac
    ;;
  check)
    printf '{"current":"go%s","latest":"go1.27.5","up_to_date":false,"supported":%s,"gos":{"current":"v1.12.0","latest":"v1.12.0","up_to_date":true}}\n' \
      "${GOS_TEST_SUPPORT_VERSION:-1.25.7}" "${GOS_TEST_SUPPORTED:-false}"
    ;;
  status)
    if [ "${GOS_TEST_SUPPORTED:-false}" = "false" ]; then
      printf 'Active:       go%s\nSupport:      unsupported (Go 1.25 no longer receives security patches; supported: 1.27, 1.26)\n' \
        "${GOS_TEST_SUPPORT_VERSION:-1.25.7}"
    else
      printf 'Active:       go%s\n' "${GOS_TEST_SUPPORT_VERSION:-1.25.7}"
    fi
    ;;
  list) printf 'Fetching available Go versions...\ngo1.24.9\ngo1.25.7\ngo1.26.2\n' ;;
  install)
    case "$GOS_INSTALL_DIR" in /*) ;; *) exit 23 ;; esac
    [ "$GOS_CACHE_DIR" = "$HOME/.cache/gos" ] || exit 24
    [ -z "$GOS_VERSIONS_DIR" ] || exit 25
    mkdir -p "$GOS_INSTALL_DIR/bin"
    cat >"$GOS_INSTALL_DIR/bin/go" <<GO_BIN
#!/usr/bin/env bash
[ "\${GOTOOLCHAIN:-}" = local ] || exit 42
case "\${1:-}" in
  env)
    case "\${2:-}" in
      GOMODCACHE) printf '%s/pkg/mod%s\n' "\$HOME" "\${GOS_TEST_CRLF:-}" ;;
      GOCACHE)
        if [ -n "\${GOS_TEST_GOCACHE_OFF:-}" ]; then
          printf 'off%s\n' "\${GOS_TEST_CRLF:-}"
        else
          printf '%s/.cache/go-build%s\n' "\$HOME" "\${GOS_TEST_CRLF:-}"
        fi
        ;;
    esac
    ;;
  *) printf 'go version go${2} test/amd64\n' ;;
esac
GO_BIN
    chmod +x "$GOS_INSTALL_DIR/bin/go"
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
export INPUT_PROJECT_DIR="$test_root/project" INPUT_INSTALL_DIR="" RUNNER_OS=Linux RUNNER_ARCH=X64
resolve() {
  : >"$GITHUB_OUTPUT"
  status=0
  bash "$test_root/resolve.bash" >"$test_root/log" 2>&1 || status=$?
}
for request in '' 1.25 go1.25.7 latest 1.27rc1; do
  export INPUT_GO_VERSION="$request"
  resolve
  assert_status 0 "$status" "action resolves $request" "$(cat "$test_root/log")"
  case "$request" in latest) expected=1.26.2 ;; 1.27rc1) expected=1.27rc1 ;; *) expected=1.25.7 ;; esac
  grep -Fxq "version=$expected" "$GITHUB_OUTPUT" || fail "action resolved wrong exact version"
done
for invalid in '1.*' '--help' $'1.25.7\ncache-key=injected'; do
  export INPUT_GO_VERSION="$invalid"
  resolve
  [ "$status" -ne 0 ] || fail "action accepted invalid version input"
  [ ! -s "$GITHUB_OUTPUT" ] || fail "invalid version reached runner outputs"
done
export INPUT_GO_VERSION=1.25.7 INPUT_INSTALL_DIR=$'/tmp/go\nversion=1.0.0'
resolve
[ "$status" -ne 0 ] && [ ! -s "$GITHUB_OUTPUT" ] || fail "multiline path reached runner outputs"
pass "action resolves project/minor/latest/exact versions and rejects unsafe runner-output inputs"

export RUNNER_OS=Windows INPUT_INSTALL_DIR='D:\custom path\go'
export GOS_TEST_WINDOWS_ROOT="$test_root/windows go"
export PATH="$test_root/bin:$PATH"
resolve
assert_status 0 "$status" "Windows action resolve" "$(cat "$test_root/log")"
export GOS_INSTALL_DIR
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
bash "$test_root/go-cache-paths.bash" >"$test_root/log" 2>&1 || fail "action go-cache-paths: $(cat "$test_root/log")"
grep -Fxq "gomodcache=$HOME/pkg/mod" "$GITHUB_OUTPUT" || fail "action did not emit gomodcache output"
grep -Fxq "gocache=$HOME/.cache/go-build" "$GITHUB_OUTPUT" || fail "action did not emit gocache output"
: >"$GITHUB_OUTPUT"
GOS_TEST_CRLF=$'\r' GOS_TEST_GOCACHE_OFF=1 bash "$test_root/go-cache-paths.bash" >"$test_root/log" 2>&1 || fail "action go-cache-paths CRLF: $(cat "$test_root/log")"
grep -Fxq "gomodcache=$HOME/pkg/mod" "$GITHUB_OUTPUT" || fail "action did not strip CRLF from gomodcache output"
grep -Fxq "gocache=" "$GITHUB_OUTPUT" || fail "action did not normalize GOCACHE=off to empty output"
pass "action normalizes Windows paths, installs Bash and native launchers, and exports matching roots"

# Support check step: warns with manifest file by default, fails when
# fail-on-unsupported=true, and stays silent when supported or unknown.
export RUNNER_OS=Linux GITHUB_WORKSPACE="$test_root" INPUT_GO_VERSION="" INPUT_INSTALL_DIR=""
resolve
assert_status 0 "$status" "action resolve emits manifest-file" "$(cat "$test_root/log")"
manifest_out=$(sed -n 's/^manifest-file=//p' "$GITHUB_OUTPUT")
[ "$manifest_out" = "project/.go-version" ] || fail "action resolve did not emit repo-relative manifest-file, got '${manifest_out}'"

: >"$GITHUB_OUTPUT"
export GOS_INSTALLED_VERSION="1.25.7" MANIFEST_FILE="project/.go-version" INPUT_FAIL_ON_UNSUPPORTED="false"
GOS_TEST_SUPPORTED=false bash "$test_root/support.bash" >"$test_root/log" 2>&1 || fail "action support warn failed: $(cat "$test_root/log")"
grep -Fxq "supported=false" "$GITHUB_OUTPUT" || fail "action support did not emit supported=false"
grep -Fq "::warning file=project/.go-version::Go 1.25 no longer receives security patches (supported: 1.27, 1.26)" "$test_root/log" \
  || fail "action support did not emit warning annotation: $(cat "$test_root/log")"

: >"$GITHUB_OUTPUT"
export INPUT_FAIL_ON_UNSUPPORTED="true" MANIFEST_FILE=""
status=0
GOS_TEST_SUPPORTED=false bash "$test_root/support.bash" >"$test_root/log" 2>&1 || status=$?
assert_status 1 "$status" "action support fail-on-unsupported" "$(cat "$test_root/log")"
grep -Fxq "supported=false" "$GITHUB_OUTPUT" || fail "action support did not emit supported=false before failing"
grep -Fq "::error::Go 1.25 no longer receives security patches (supported: 1.27, 1.26)" "$test_root/log" \
  || fail "action support did not emit error annotation: $(cat "$test_root/log")"

: >"$GITHUB_OUTPUT"
GOS_TEST_SUPPORTED=true bash "$test_root/support.bash" >"$test_root/log" 2>&1 || fail "action support supported failed: $(cat "$test_root/log")"
grep -Fxq "supported=true" "$GITHUB_OUTPUT" || fail "action support did not emit supported=true"
if grep -Eq '::(warning|error)' "$test_root/log"; then
  fail "supported Go must not emit annotations: $(cat "$test_root/log")"
fi

: >"$GITHUB_OUTPUT"
GOS_TEST_SUPPORTED=null bash "$test_root/support.bash" >"$test_root/log" 2>&1 || fail "action support unknown failed: $(cat "$test_root/log")"
grep -Fxq "supported=unknown" "$GITHUB_OUTPUT" || fail "action support did not emit supported=unknown"
pass "action support step reports supported output, emits annotations, and honors fail-on-unsupported"

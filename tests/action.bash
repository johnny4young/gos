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
  use) printf 'go1.25\n' ;;
  list) printf 'Fetching available Go versions...\ngo1.24.9\ngo1.25.7\ngo1.26.2\n' ;;
  install)
    case "$GOS_INSTALL_DIR" in /*) ;; *) exit 23 ;; esac
    [ "$GOS_CACHE_DIR" = "$HOME/.cache/gos" ] || exit 24
    [ -z "$GOS_VERSIONS_DIR" ] || exit 25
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
pass "action normalizes Windows paths, installs Bash and native launchers, and exports matching roots and go env outputs"

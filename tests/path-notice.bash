#!/usr/bin/env bash
set -euo pipefail
# gos-suite: skip-os=windows
# Warnings about a Go that was activated but that the user's shell will not run.

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/lib.bash
. "${repo_root}/tests/lib.bash"
script="${repo_root}/gos.sh"
# shellcheck source=tests/lib-features.bash
. "${repo_root}/tests/lib-features.bash"

setup_hint="add it to your shell profile after any other Go setup"
stderr=""

make_go() {
  mkdir -p "${1%/*}"
  printf '#!/usr/bin/env bash\necho "go version go%s darwin/arm64"\n' "$2" >"$1"
  chmod +x "$1"
}

# Run gos with stderr kept apart in $stderr; it must succeed, and stdout must
# never carry the warning.
run_split() {
  local name="$1" case_dir="$2"
  shift 2
  mkdir -p "$case_dir"
  GOS_TEST_STDERR_FILE="${case_dir}/stderr" run_gos "$case_dir" "$@"
  stderr=$(<"${case_dir}/stderr")
  assert_status 0 "$status" "$name" "${output} ${stderr}"
  assert_not_contains "$output" "Warning:" "${name}: stdout"
}

# The same, with no go in PATH.
run_without_go() {
  mv "${fake_bin}/go" "${test_root}/go.aside"
  GOS_TEST_PARSERS="$parser" run_split "$@"
  mv "${test_root}/go.aside" "${fake_bin}/go"
}

assert_silent() {
  assert_not_contains "$stderr" "Warning:" "$1"
  assert_not_contains "$stderr" "$setup_hint" "$1"
}

symlinks=1
symlink_probe="${test_root}/symlink-probe"
ln -s "$script" "$symlink_probe" 2>/dev/null && [ -L "$symlink_probe" ] || symlinks=0
rm -f "$symlink_probe"

parser=""
if [ -x "${parser_jq_bin}/jq" ]; then
  parser="jq"
elif [ -x "${parser_python3_bin}/python3" ]; then
  parser="python3"
fi

# Run every activating command through a runner and an assertion. "switch" is
# a side-by-side switch to a version that is already installed.
for_each_activation() {
  local kind="$1" runner="$2" check="$3" activation dir
  for activation in latest install use switch rollback; do
    dir="${test_root}/${kind}-${activation}"
    case "$activation" in
      latest) "$runner" "${kind} latest" "$dir" bash "$script" latest ;;
      install) "$runner" "${kind} install" "$dir" bash "$script" install 1.21.6 ;;
      use) "$runner" "${kind} use" "$dir" bash "$script" use 1.21.6 ;;
      switch)
        [ "$symlinks" -eq 1 ] || continue
        make_go "${dir}/versions/go1.21.6/bin/go" 1.21.6
        GOS_TEST_VERSIONS_DIR="${dir}/versions" "$runner" "${kind} switch" "$dir" bash "$script" use 1.21.6
        ;;
      rollback)
        make_go "${dir}/go/bin/go" 1.20.0
        make_go "${dir}/go.gos-rollback/bin/go" 1.21.6
        "$runner" "${kind} rollback" "$dir" bash "$script" rollback
        ;;
    esac
    assert_contains "$output" "go version go1.21.6" "${kind} ${activation} activated"
    "$check" "${kind} ${activation}" "$dir"
  done
}

check_missing() {
  assert_contains "$stderr" "Warning: go is not in your PATH, so your shell will not find the Go in ${2}/go/bin." "$1"
  assert_contains "$stderr" "$setup_hint" "$1"
  assert_contains "$stderr" "  export PATH='${2}/go/bin':\"\$PATH\"" "$1"
}

check_shadowed() {
  assert_contains "$stderr" "Warning: your shell will still use go1.20rc1 from ${fake_bin}/go instead of the Go in ${2}/go/bin." "$1"
  assert_contains "$stderr" "$setup_hint" "$1"
  assert_contains "$stderr" "  export PATH='${2}/go/bin':\"\$PATH\"" "$1"
}

if [ -n "$parser" ]; then
  for_each_activation "no-go" run_without_go check_missing
  pass "every activation warns when PATH has no go"
else
  skip_assertion "activation without go in PATH skipped: jq and python3 unavailable"
fi
for_each_activation "other-go" run_split check_shadowed
pass "every activation names the go that comes first in PATH"
[ "$symlinks" -eq 1 ] || skip_assertion "side-by-side switch skipped: no symlink support"

case_dir="${test_root}/broken-go"
GOS_TEST_GO_BROKEN=1 run_split "broken go first" "$case_dir" bash "$script" install 1.21.6
assert_contains "$stderr" "Warning: your shell will still use ${fake_bin}/go instead of the Go in ${case_dir}/go/bin." "broken go first"
pass "a broken go that comes first is named without a version"

case_dir="${test_root}/in-path"
run_split "managed go first" "$case_dir" env PATH="${case_dir}/go/bin:${fake_bin}:${original_path}" bash "$script" install 1.21.6
assert_silent "managed go first"
if [ "$symlinks" -eq 1 ]; then
  case_dir="${test_root}/linked"
  mkdir -p "${case_dir}/bin"
  ln -s "${case_dir}/go/bin/go" "${case_dir}/bin/go"
  run_split "link to the managed go first" "$case_dir" env PATH="${case_dir}/bin:${fake_bin}:${original_path}" bash "$script" install 1.21.6
  assert_silent "link to the managed go first"
else
  skip_assertion "link to the managed go skipped: no symlink support"
fi
pass "a PATH that reaches the activated Go adds no output"

if [ "$symlinks" -eq 1 ]; then
  case_dir="${test_root}/on-demand"
  GOS_TEST_VERSIONS_DIR="${case_dir}/versions" run_split "run on demand" "$case_dir" bash "$script" run 1.21.6 go version
  [ -x "${case_dir}/versions/go1.21.6/bin/go" ] || fail "run did not install on demand"
  assert_silent "run on demand"
  rm -rf "${case_dir}/versions"
  GOS_TEST_VERSIONS_DIR="${case_dir}/versions" run_split "each on demand" "$case_dir" bash "$script" each 1.21.6 -- go version
  [ -x "${case_dir}/versions/go1.21.6/bin/go" ] || fail "each did not install on demand"
  assert_silent "each on demand"
  pass "run and each do not warn when they install a version"
else
  skip_assertion "run and each skipped: no symlink support"
fi

case_dir="${test_root}/suppressed"
run_split "control" "$case_dir" bash "$script" install 1.21.6
check_shadowed "control" "$case_dir"
rm -rf "${case_dir}/go"
GOS_TEST_GITHUB_ACTIONS=true run_split "GitHub Actions" "$case_dir" bash "$script" install 1.21.6
assert_contains "$output" "Done!" "GitHub Actions"
assert_silent "GitHub Actions"
rm -rf "${case_dir}/go"
GOS_TEST_SUDO_USER=dev run_split "sudo" "$case_dir" bash "$script" install 1.21.6
assert_contains "$output" "Done!" "sudo"
assert_silent "sudo"
pass "GitHub Actions and sudo runs, whose PATH is not the user's, do not warn"

case_dir="${test_root}/it's fish"
GOS_TEST_SHELL=/usr/bin/fish run_split "fish shadowed" "$case_dir" bash "$script" install 1.21.6
assert_contains "$stderr" "  fish_add_path --move --path '${test_root}/it\\'s fish/go/bin'" "fish shadowed"
assert_not_contains "$stderr" "export PATH" "fish shadowed"
case_dir="${test_root}/it's posix"
run_split "quoted posix" "$case_dir" bash "$script" install 1.21.6
assert_contains "$stderr" "  export PATH='${test_root}/it'\\''s posix/go/bin':\"\$PATH\"" "quoted posix"
if [ -n "$parser" ]; then
  case_dir="${test_root}/fish-missing"
  GOS_TEST_SHELL=/usr/bin/fish run_without_go "fish missing" "$case_dir" bash "$script" install 1.21.6
  assert_contains "$stderr" "  fish_add_path --path '${case_dir}/go/bin'" "fish missing"
fi
pass "the PATH line matches the shell and stays quoted"

case_dir="${test_root}/reports"
make_go "${case_dir}/go/bin/go" 1.21.6
not_in_path="none (go1.21.6 is installed in ${case_dir}/go/bin, but it is not in PATH)"
if [ -n "$parser" ]; then
  run_without_go "bare gos outside PATH" "$case_dir" bash "$script"
  assert_contains "$output" "Active:  ${not_in_path}" "bare gos outside PATH"
  [ "$(printf '%s\n' "$output" | wc -l | tr -d ' ')" -eq 3 ] || fail "bare gos must print three lines: ${output}"
  [ ! -s "${case_dir}/urls.log" ] || fail "bare gos must remain offline"
  run_without_go "check outside PATH" "$case_dir" bash "$script" check
  assert_contains "$output" "Current: ${not_in_path}" "check outside PATH"
  assert_contains "$output" "  export PATH='${case_dir}/go/bin':\"\$PATH\"" "check outside PATH"
  assert_not_contains "$output" "Install it with: gos latest" "check outside PATH"
  run_without_go "check --json outside PATH" "$case_dir" bash "$script" check --json
  assert_json "$output" "check --json outside PATH"
  assert_contains "$output" '{"current":null,' "check --json outside PATH"
  run_without_go "bare gos without Go" "${test_root}/reports-empty" bash "$script"
  assert_contains "$output" "Active:  none (install one with: gos latest)" "bare gos without Go"
fi
GOS_TEST_GO_BROKEN=1 run_split "bare gos with a broken go" "$case_dir" bash "$script"
assert_contains "$output" "Active:  none (install one with: gos latest)" "bare gos with a broken go"
GOS_TEST_GO_BROKEN=1 run_split "check with a broken go" "$case_dir" bash "$script" check
assert_contains "$output" "Current: none (no Go installation found)" "check with a broken go"
assert_contains "$output" "Install it with: gos latest" "check with a broken go"
pass "bare gos and gos check tell a Go outside PATH from no Go"

# The auto-switch hook, sourced as a user's shell does. Each case sets the
# project up, runs one line, and checks what the next prompt runs.
hook_case() {
  local name="$1" before="$2" command="$3" after="$4"
  hook_dir="${test_root}/hook-${name}"
  mkdir -p "${hook_dir}/project" "${hook_dir}/bin"
  printf '#!/usr/bin/env bash\nexec bash "%s" "$@"\n' "$script" >"${hook_dir}/bin/gos"
  chmod +x "${hook_dir}/bin/gos"
  make_go "${hook_dir}/versions/go1.20.0/bin/go" 1.20.0
  make_go "${hook_dir}/versions/go1.21.5/bin/go" 1.21.5
  make_go "${hook_dir}/versions/go1.22.0/bin/go" 1.22.0
  ln -s "${hook_dir}/versions/go1.22.0" "${hook_dir}/go"
  cat >"${hook_dir}/session.bash" <<SESSION
set -euo pipefail
unset GITHUB_ACTIONS SUDO_USER GOS_AUTO_BIN GOS_AUTO_PWD GOS_AUTO_STATE GOS_AUTO_HINTED GOWORK GOS_HOME
unset GOS_AUTO_MANIFEST GOS_AUTO_INSTALLED PROMPT_COMMAND
export SHELL=/bin/bash GOS_INSTALL_DIR="\$1/go" GOS_VERSIONS_DIR="\$1/versions" GOS_CACHE_DIR="\$1/cache"
cd "\$1/project"
${before}
eval "\$(gos env --auto)"
__gos_auto_switch
printf 'before=%s\n' "\${GOS_AUTO_BIN:-}"
{ ${command}; } 2>"\$1/stderr"
__gos_auto_switch
printf 'next=%s\n' "\$(command -v go >/dev/null && go version || echo none)"
SESSION
  output=$(PATH="${hook_dir}/bin:${tools_bin}" bash "${hook_dir}/session.bash" "$hook_dir" 2>&1) \
    || fail "hook ${name}: session failed: ${output} $(cat "${hook_dir}/stderr" 2>/dev/null)"
  stderr=$(<"${hook_dir}/stderr")
  assert_contains "$output" "before=${hook_dir}/versions/go${after%%|*}/bin" "hook ${name}: selected pin"
  assert_contains "$output" "next=${after#*|}" "hook ${name}: next prompt"
}

if [ "$symlinks" -eq 1 ]; then
  pin='echo 1.20.0 >.go-version'
  # Drop the managed bin from PATH, keeping the hook's own entry.
  # shellcheck disable=SC2016 # Expanded by the session.
  drop_managed='PATH="${PATH%%:$GOS_INSTALL_DIR/bin:*}:${PATH#*:$GOS_INSTALL_DIR/bin:}"; [ "$(command -v go)" = "$GOS_AUTO_BIN/go" ]'

  hook_case "pin-kept" "$pin" "gos use 1.21.5" "1.20.0|go version go1.20.0"
  assert_contains "$stderr" "Warning: the auto-switch hook keeps ${hook_dir}/versions/go1.20.0/bin first in PATH, so go1.21.5 is not in use in this shell" "hook keeps the pin"
  assert_not_contains "$stderr" "export PATH" "hook keeps the pin"

  hook_case "new-pin" "$pin" "gos pin 1.21.5 && gos use 1.22.0" "1.20.0|go version go1.21.5"
  assert_contains "$stderr" "hook keeps ${hook_dir}/versions/go1.21.5/bin first in PATH, so go1.22.0 is not in use" "hook names the new pin"

  hook_case "use-pin" "$pin" "gos use" "1.20.0|go version go1.20.0"
  assert_silent "activating the pin"

  hook_case "pin-and-use" "$pin" "gos pin 1.21.5 && gos use" "1.20.0|go version go1.21.5"
  assert_silent "pin and use"

  # shellcheck disable=SC2016 # Expanded by the session.
  add_patch='cp -R "$GOS_VERSIONS_DIR/go1.21.5" "$GOS_VERSIONS_DIR/go1.21.6"; sed "s/1\.21\.5/1.21.6/" "$GOS_VERSIONS_DIR/go1.21.5/bin/go" >"$GOS_VERSIONS_DIR/go1.21.6/bin/go"'
  hook_case "minor-only" "printf 'module m\n\ngo 1.21\n' >go.mod" "${add_patch}; gos use 1.21.6" "1.21.5|go version go1.21.6"
  assert_silent "a second patch of a minor-only pin"

  hook_case "pin-removed" "$pin" "rm .go-version; gos use 1.21.5" "1.20.0|go version go1.21.5"
  assert_silent "pin removed"

  hook_case "removed-missing" "$pin" "${drop_managed}; rm .go-version; gos use 1.21.5" "1.20.0|none"
  assert_contains "$stderr" "Warning: go is not in your PATH" "pin removed without the managed bin"

  make_go "${test_root}/other/go" 1.19.0
  hook_case "removed-shadowed" "$pin" "${drop_managed}; PATH=\"\$PATH:${test_root}/other\"; rm .go-version; gos use 1.21.5" "1.20.0|go version go1.19.0"
  assert_contains "$stderr" "Warning: your shell will still use go1.19.0 from ${test_root}/other/go instead" "pin removed with another go"
  pass "with the auto-switch hook, the warning matches what the next prompt runs"
else
  skip_assertion "auto-switch hook cases skipped: no symlink support"
fi

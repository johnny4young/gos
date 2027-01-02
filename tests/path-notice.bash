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

# gos.cmd also starts gos from PowerShell and cmd, so no command is given as is.
case_dir="${test_root}/windows"
make_go "${case_dir}/go/bin/go" 1.20.0
make_go "${case_dir}/go.gos-rollback/bin/go" 1.21.6
mkdir -p "${case_dir}/bin"
# shellcheck disable=SC2016 # Expanded by the fake.
printf '#!/usr/bin/env bash\n[ "$1" = -w ] && echo "C:\\\\native${2##*/windows}"\n' >"${case_dir}/bin/cygpath"
chmod +x "${case_dir}/bin/cygpath"
GOS_TEST_UNAME_S=MINGW64_NT-10.0 run_split "windows" "$case_dir" env PATH="${case_dir}/bin:${fake_bin}:${original_path}" bash "$script" rollback
assert_contains "$stderr" "Add this directory to your PATH, before any other Go: C:\\native/go/bin" "windows"
assert_contains "$stderr" "In Git Bash: export PATH='${case_dir}/go/bin':\"\$PATH\"" "windows"
assert_not_contains "$stderr" "Run this now" "windows"
pass "on Windows the PATH advice fits PowerShell, cmd and Git Bash"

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
  assert_not_contains "$output" "gos latest" "check outside PATH"
  mkdir -p "${case_dir}/project"
  printf '1.21.6\n' >"${case_dir}/project/.go-version"
  pushd "${case_dir}/project" >/dev/null
  run_without_go "bare gos in a project outside PATH" "$case_dir" bash "$script"
  popd >/dev/null
  assert_contains "$output" "Project: go1.21.6 (" "bare gos in a project outside PATH"
  assert_contains "$output" "run 'gos env' for the PATH setup" "bare gos in a project outside PATH"
  assert_not_contains "$output" "gos use" "bare gos in a project outside PATH"
  make_go "${test_root}/reports-old/go/bin/go" 1.18.0
  run_without_go "check outdated outside PATH" "${test_root}/reports-old" bash "$script" check
  assert_contains "$output" "Update available. Install it with: gos latest" "check outdated outside PATH"
  assert_contains "$output" "Go 1.18 no longer receives security patches" "check outdated outside PATH"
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

# A project's environment file can set these paths.
case_dir="${test_root}/hostile"
hostile_dir="${case_dir}/p"$'\033[31m\302\2332J'
shown_dir="${case_dir}/p?[31m?2J"
export GOS_TEST_INSTALL_DIR="${hostile_dir}/go"
make_go "${hostile_dir}/other/go" 1.19.0
for shell in bash fish mingw; do
  rm -rf "${hostile_dir}/go"
  make_go "${hostile_dir}/go/bin/go" 1.20.0
  make_go "${hostile_dir}/go.gos-rollback/bin/go" 1.21.6
  uname_s=""
  [ "$shell" != "mingw" ] || uname_s="MINGW64_NT-10.0"
  GOS_TEST_SHELL="/bin/${shell}" GOS_TEST_UNAME_S="$uname_s" run_split "hostile paths, ${shell}" "$case_dir" \
    env PATH="${hostile_dir}/other:${fake_bin}:${original_path}" bash "$script" rollback
  assert_terminal_safe "$stderr" "hostile paths, ${shell}"
  assert_contains "$stderr" "go1.19.0 from ${shown_dir}/other/go instead of the Go in ${shown_dir}/go/bin." "hostile paths, ${shell}"
  case "$shell" in
    bash) assert_contains "$stderr" "  export PATH='${shown_dir}/go/bin':\"\$PATH\"" "hostile paths, bash" ;;
    fish) assert_contains "$stderr" "  fish_add_path --move --path '${shown_dir}/go/bin'" "hostile paths, fish" ;;
    *)
      assert_contains "$stderr" "before any other Go: ${shown_dir}/go/bin" "hostile paths, Windows"
      assert_contains "$stderr" "In Git Bash: export PATH='${shown_dir}/go/bin'" "hostile paths, Windows"
      ;;
  esac
done
if [ -n "$parser" ]; then
  mkdir -p "${hostile_dir}/project"
  printf '1.21.6\n' >"${hostile_dir}/project/.go-version"
  pushd "${hostile_dir}/project" >/dev/null
  run_without_go "bare gos with hostile paths" "$case_dir" bash "$script"
  popd >/dev/null
  assert_terminal_safe "$output" "bare gos with hostile paths"
  assert_contains "$output" "is installed in ${shown_dir}/go/bin, but" "bare gos with hostile paths"
  assert_contains "$output" "/p?[31m?2J/project/.go-version — run 'gos env' for the PATH setup)" "bare gos with hostile paths"
  run_without_go "check with hostile paths" "$case_dir" bash "$script" check
  assert_terminal_safe "$output" "check with hostile paths"
  assert_contains "$output" "is installed in ${shown_dir}/go/bin, but" "check with hostile paths"
fi
run_split "env with hostile paths" "$case_dir" bash "$script" env
assert_contains "$output" "export PATH='${hostile_dir}/go/bin':\"\$PATH\"" "gos env keeps the exact path"
unset GOS_TEST_INSTALL_DIR
pass "PATH notices mask terminal controls and gos env keeps the exact path"

# Stands in for the hook in hook_case: like direnv, restore PATH, then load the
# project's use_gos.
# shellcheck disable=SC2016 # Expanded by the session.
direnv_setup='root="$1" entry_path="$GOS_INSTALL_DIR/bin:$PATH"
watch_file() { :; }
PATH_add() { PATH="$1:$PATH"; }
eval "$(gos env --direnv)"
__gos_auto_switch() {
  local dir="$PWD"
  PATH="$entry_path"
  unset GOS_DIRENV_DIR GOS_DIRENV_BIN
  case "${dir}/" in "${root}/project/"*) cd "${root}/project" && use_gos && cd "$dir" ;; esac
}'
# shellcheck disable=SC2016 # Expanded by the session.
hook_setup='eval "$(gos env --auto)"'

# Run one line in a real shell with the auto-switch hook loaded. Expected is
# "<selected pin>|<next go in the project>|<go outside it>", and every version
# that gos names must match what that shell ran.
hook_case() {
  local name="$1" before="$2" command="$3" expected="$4" selected next outside done_go sentence setup="$hook_setup"
  [ "$hook_tool" != direnv ] || setup="$direnv_setup"
  hook_dir="${test_root}/${hook_tool}-${hook_shell##*/}-${name}"
  mkdir -p "${hook_dir}/project" "${hook_dir}/outside" "${hook_dir}/bin"
  printf '#!/usr/bin/env bash\nexec bash "%s" "$@"\n' "$script" >"${hook_dir}/bin/gos"
  chmod +x "${hook_dir}/bin/gos"
  make_go "${hook_dir}/versions/go1.20.0/bin/go" 1.20.0
  make_go "${hook_dir}/versions/go1.21.5/bin/go" 1.21.5
  make_go "${hook_dir}/versions/go1.22.0/bin/go" 1.22.0
  ln -s "${hook_dir}/versions/go1.22.0" "${hook_dir}/go"
  cat >"${hook_dir}/session" <<SESSION
set -euo pipefail
unset GITHUB_ACTIONS SUDO_USER GOS_AUTO_SWITCH GOS_AUTO_BIN GOS_AUTO_PWD GOS_AUTO_STATE GOS_AUTO_HINTED GOWORK GOS_HOME GOS_DIRENV_DIR GOS_DIRENV_BIN
unset GOS_AUTO_MANIFEST GOS_AUTO_INSTALLED PROMPT_COMMAND
report() { printf '%s=%s\n' "\$1" "\$(command -v go >/dev/null && go version || echo none)"; }
export SHELL=/bin/bash GOS_INSTALL_DIR="\$1/go" GOS_VERSIONS_DIR="\$1/versions" GOS_CACHE_DIR="\$1/cache"
cd "\$1/project"
${before}
${setup}
__gos_auto_switch
printf 'before=%s\n' "\${GOS_DIRENV_BIN:-\${GOS_AUTO_BIN:-none}}"
{ ${command}; } 2>"\$1/stderr"
__gos_auto_switch
report next
cd "\$1/outside"
__gos_auto_switch
report outside
SESSION
  name="${hook_shell##*/} ${hook_tool} ${name}"
  output=$(PATH="${hook_dir}/bin:${tools_bin}" "$hook_shell" "${hook_dir}/session" "$hook_dir" 2>&1) \
    || fail "${name}: session failed: ${output} $(cat "${hook_dir}/stderr" 2>/dev/null)"
  stderr=$(<"${hook_dir}/stderr")
  selected="${expected%%|*}"
  [ "$selected" = "none" ] || selected="${hook_dir}/versions/go${selected}/bin"
  assert_contains "$output" "before=${selected}" "${name}: selected pin"
  next=$(printf '%s\n' "$output" | sed -n 's/^next=//p' | sed 's/^go version go\([^ ]*\).*/\1/')
  outside=$(printf '%s\n' "$output" | sed -n 's/^outside=//p' | sed 's/^go version go\([^ ]*\).*/\1/')
  [ "${next}|${outside}" = "${expected#*|}" ] || fail "${name}: expected ${expected}, the shell ran ${next}|${outside}"
  done_go=$(printf '%s\n' "$output" | sed -n 's/^Done! go version go\([^ ]*\).*/\1/p')

  while IFS= read -r sentence; do
    case "$sentence" in
      *"hook selects go"* | *"direnv selects go"*)
        # Conditional: gos cannot tell a one-command GOS_AUTO_SWITCH=0 from an export.
        # Its pin then runs only if the hook did not pause.
        case "$sentence" in *"go${next} in"*) ;; *"unless GOS_AUTO_SWITCH=0"*) continue ;; esac
        assert_contains "$sentence" "selects go${next} in this project, not go${done_go}" "${name}: real next go"
        [ "$next" != "$done_go" ] || fail "${name}: false warning: ${sentence}"
        case "$sentence" in *"applies outside"*) [ "$outside" = "$done_go" ] || fail "${name}: outside runs ${outside}: ${sentence}" ;; esac
        ;;
      *"outside this project, go is not in"*) [ "$outside" = "none" ] || fail "${name}: outside runs ${outside}: ${sentence}" ;;
      *"outside this project, your shell"*) assert_contains "$sentence" "use go${outside} from" "${name}: real outside go" ;;
      *"go is not in your PATH"*) [ "$next" = "none" ] || fail "${name}: next runs ${next}: ${sentence}" ;;
      *"your shell will still use"*) assert_contains "$sentence" "use go${next} from" "${name}: real next go" ;;
    esac
  done <<<"$stderr"
}

hook_cases() {
  local pin='echo 1.20.0 >.go-version' other="${test_root}/other" drop_managed add_patch
  # Drop the managed bin from PATH, keeping the hook's own entry.
  # shellcheck disable=SC2016 # Expanded by the session.
  drop_managed='PATH="${PATH%%:$GOS_INSTALL_DIR/bin:*}:${PATH#*:$GOS_INSTALL_DIR/bin:}"; [ "$(command -v go)" = "$GOS_AUTO_BIN/go" ]'
  make_go "${other}/go" 1.19.0

  hook_case "pin-kept" "$pin" "gos use 1.21.5" "1.20.0|1.20.0|1.21.5"
  assert_contains "$stderr" "Warning: the auto-switch hook selects go1.20.0 in this project, not go1.21.5, which applies outside it or after you change the pin." "hook keeps the pin"
  assert_not_contains "$stderr" "export PATH" "hook keeps the pin"

  hook_case "new-pin" "$pin" "gos pin 1.21.5 && gos use 1.22.0" "1.20.0|1.21.5|1.22.0"
  assert_contains "$stderr" "hook selects go1.21.5 in this project, not go1.22.0" "hook names the new pin"

  hook_case "first-pin" ":" "gos pin 1.20.0 && gos use 1.21.5" "none|1.20.0|1.21.5"
  assert_contains "$stderr" "hook selects go1.20.0 in this project, not go1.21.5" "hook selects a pin added now"

  hook_case "pin-managed" "$pin" "gos pin 1.21.5 && gos use 1.20.0" "1.20.0|1.21.5|1.20.0"
  assert_contains "$stderr" "hook selects go1.21.5 in this project, not go1.20.0" "activating the pin that the hook leaves"

  # shellcheck disable=SC2016 # Expanded by the session.
  hook_case "next-project" "$pin" 'mkdir ../second; echo 1.21.5 >../second/.go-version; cd ../second && gos use 1.22.0' "1.20.0|1.21.5|1.22.0"
  assert_contains "$stderr" "hook selects go1.21.5 in this project, not go1.22.0" "another pinned project"

  hook_case "use-pin" "$pin" "gos use" "1.20.0|1.20.0|1.20.0"
  assert_silent "activating the pin"

  # shellcheck disable=SC2016 # Expanded by the session.
  hook_case "rollback-copy" "$pin" 'cp -R "$GOS_VERSIONS_DIR/go1.20.0" "$GOS_INSTALL_DIR.gos-rollback"; gos rollback' "1.20.0|1.20.0|1.20.0"
  assert_contains "$output" "Rolled back! go version go1.20.0" "rolling back to a copy of the pin"
  assert_silent "rolling back to a copy of the pin"

  hook_case "pin-and-use" "$pin" "gos pin 1.21.5 && gos use" "1.20.0|1.21.5|1.21.5"
  assert_silent "pin and use"

  # shellcheck disable=SC2016 # Expanded by the session.
  hook_case "pin-installed-now" 'mv "$GOS_VERSIONS_DIR/go1.21.5" "$1/aside"; echo 1.21.5 >.go-version' \
    "PATH=\"${other}:\$PATH\"; mv \"\$1/aside\" \"\$GOS_VERSIONS_DIR/go1.21.5\"; gos use" "none|1.21.5|1.19.0"
  assert_silent "activating the pin the hook asked for"

  # shellcheck disable=SC2016 # Expanded by the session.
  add_patch='cp -R "$GOS_VERSIONS_DIR/go1.21.5" "$GOS_VERSIONS_DIR/go1.21.6"; sed "s/1\.21\.5/1.21.6/" "$GOS_VERSIONS_DIR/go1.21.5/bin/go" >"$GOS_VERSIONS_DIR/go1.21.6/bin/go"'
  hook_case "minor-only" "printf 'module m\n\ngo 1.21\n' >go.mod" "${add_patch}; gos use 1.21.6" "1.21.5|1.21.6|1.21.6"
  assert_silent "a second patch of a minor-only pin"

  hook_case "minor-older-patch" "${add_patch//1.21.6/1.21.10}; printf 'module m\n\ngo 1.21\n' >go.mod" \
    "gos use 1.21.5" "1.21.10|1.21.10|1.21.5"
  assert_contains "$stderr" "hook selects go1.21.10 in this project, not go1.21.5" "an older patch of a minor-only pin"

  # shellcheck disable=SC2016 # Expanded by the session.
  hook_case "minor-exact-release" 'mkdir -p "$GOS_VERSIONS_DIR/go1.20/bin"; sed "s/1\.20\.0/1.20/" "$GOS_VERSIONS_DIR/go1.20.0/bin/go" >"$GOS_VERSIONS_DIR/go1.20/bin/go"; chmod +x "$GOS_VERSIONS_DIR/go1.20/bin/go"; echo 1.20 >.go-version' \
    "gos use 1.20.0" "1.20|1.20|1.20.0"
  assert_contains "$stderr" "hook selects go1.20 in this project, not go1.20.0" "an exact release over its patch"

  hook_case "pin-removed" "$pin" "rm .go-version; gos use 1.21.5" "1.20.0|1.21.5|1.21.5"
  assert_silent "pin removed"

  hook_case "pin-uninstalled" "$pin" "rm -rf \"\$GOS_VERSIONS_DIR/go1.20.0\"; gos use 1.21.5" "1.20.0|1.21.5|1.21.5"
  assert_silent "pin uninstalled"

  hook_case "removed-missing" "$pin" "${drop_managed}; rm .go-version; gos use 1.21.5" "1.20.0|none|none"
  assert_contains "$stderr" "Warning: go is not in your PATH" "pin removed without the managed bin"
  assert_contains "$stderr" "Run this now, and add it" "pin removed without the managed bin"

  hook_case "removed-shadowed" "$pin" "${drop_managed}; PATH=\"\$PATH:${other}\"; rm .go-version; gos use 1.21.5" "1.20.0|1.19.0|1.19.0"
  assert_contains "$stderr" "Warning: your shell will still use go1.19.0 from ${other}/go instead" "pin removed with another go"

  hook_case "outside-missing" "$pin" "${drop_managed}; gos use 1.21.5" "1.20.0|1.20.0|none"
  assert_contains "$stderr" "hook selects go1.20.0 in this project, not go1.21.5." "pin kept without the managed bin"
  assert_contains "$stderr" "Warning: outside this project, go is not in your PATH" "pin kept without the managed bin"

  hook_case "outside-shadowed" "$pin" "${drop_managed}; PATH=\"\$PATH:${other}:\$GOS_INSTALL_DIR/bin\"; gos use 1.21.5" "1.20.0|1.20.0|1.19.0"
  assert_contains "$stderr" "Warning: outside this project, your shell will still use go1.19.0 from ${other}/go" "pin kept with another go"
  assert_contains "$stderr" "Add this to your shell profile" "pin kept with another go"
  assert_not_contains "$stderr" "Run this now" "the PATH line must not replace the pin"

  # The hook leaves a PATH edited since it selected the same pin, unless
  # something else changed: gos only states what is true either way.
  hook_case "edited-shadowed" "$pin" "PATH=\"${other}:\$PATH\"; gos use 1.21.5" "1.20.0|1.19.0|1.19.0"
  assert_contains "$stderr" "Warning: outside this project, your shell will still use go1.19.0" "PATH edited in the project"
  assert_not_contains "$stderr" "hook selects" "PATH edited in the project"
  hook_case "edited-managed" "$pin" "PATH=\"\$GOS_INSTALL_DIR/bin:\$PATH\"; gos use 1.21.5" "1.20.0|1.21.5|1.21.5"
  assert_silent "managed bin put before the pin"

  # shellcheck disable=SC2016 # Expanded by the session.
  hook_case "one-off-dirs" "$pin" 'cp -R "$1/versions" "$1/tmp-versions"; GOS_VERSIONS_DIR="$1/tmp-versions" GOS_INSTALL_DIR="$1/tmp-go" gos use 1.21.5' "1.20.0|1.20.0|1.22.0"
  assert_silent "directories set for one command"

  local unless_exported="hook selects go1.20.0 in this project, not go1.21.5, unless GOS_AUTO_SWITCH=0 is exported"
  hook_case "one-off-pause" "$pin" "GOS_AUTO_SWITCH=0 gos use 1.21.5" "1.20.0|1.20.0|1.21.5"
  assert_contains "$stderr" "$unless_exported" "pause set for one command"

  hook_case "paused-then-use" "${pin}; export GOS_AUTO_SWITCH=0" "gos use 1.21.5" "none|1.21.5|1.21.5"
  assert_silent "paused hook lets gos use take effect"

  hook_case "paused-use" "$pin" "export GOS_AUTO_SWITCH=0; gos use 1.21.5" "1.20.0|1.21.5|1.21.5"
  assert_contains "$stderr" "$unless_exported" "export and use on one line"

  hook_case "paused-missing" "$pin" "export GOS_AUTO_SWITCH=0; ${drop_managed}; gos use 1.21.5" "1.20.0|none|none"
  assert_contains "$stderr" "Warning: outside this project, go is not in your PATH" "paused hook without managed bin"

  hook_case "paused-same-pin-missing" "$pin" "export GOS_AUTO_SWITCH=0; ${drop_managed}; gos use 1.20.0" "1.20.0|none|none"
  assert_contains "$stderr" "Warning: go is not in your PATH" "paused hook warns when pin matches but PATH is missing"

  hook_case "resumed-use" "${pin}; export GOS_AUTO_SWITCH=0" "unset GOS_AUTO_SWITCH; gos use 1.21.5" "none|1.20.0|1.21.5"
  assert_contains "$stderr" "hook selects go1.20.0 in this project, not go1.21.5" "resuming hook warns that pin will select again"
  pass "with the auto-switch hook in ${hook_shell##*/}, the warning matches what the shell runs next"
}

direnv_cases() {
  local pin='echo 1.20.0 >.go-version'
  hook_case "pin-kept" "$pin" "gos use 1.21.5" "1.20.0|1.20.0|1.21.5"
  assert_contains "$stderr" "Warning: direnv selects go1.20.0 in this project, not go1.21.5, which applies outside it or after you change the pin." "direnv keeps the pin"
  assert_not_contains "$stderr" "export PATH" "direnv keeps the pin"

  hook_case "subdirectory" "${pin}; mkdir sub; echo 1.22.0 >sub/.go-version" "cd sub; gos use 1.21.5" "1.20.0|1.20.0|1.21.5"
  assert_contains "$stderr" "direnv selects go1.20.0 in this project" "direnv resolves from the directory of .envrc"

  hook_case "new-pin" "$pin" "gos pin 1.21.5 && gos use 1.22.0" "1.20.0|1.21.5|1.22.0"
  assert_contains "$stderr" "direnv selects go1.21.5 in this project, not go1.22.0" "direnv reads the new pin"

  hook_case "pause" "$pin" "GOS_AUTO_SWITCH=0 gos use 1.21.5" "1.20.0|1.20.0|1.21.5"
  assert_contains "$stderr" "direnv selects go1.20.0" "GOS_AUTO_SWITCH does not pause direnv"
  assert_not_contains "$stderr" "unless GOS_AUTO_SWITCH" "GOS_AUTO_SWITCH does not pause direnv"

  hook_case "use-pin" "$pin" "gos use" "1.20.0|1.20.0|1.20.0"
  assert_silent "activating the direnv pin"

  hook_case "pin-removed" "$pin" "rm .go-version; gos use 1.21.5" "1.20.0|1.21.5|1.21.5"
  assert_silent "direnv pin removed"

  # shellcheck disable=SC2016 # Expanded by the session.
  hook_case "left" "$pin" 'cd "$1/outside"; gos use 1.21.5' "1.20.0|1.21.5|1.21.5"
  assert_silent "leaving the direnv project"
  pass "with use_gos in direnv, the warning matches what the shell runs next"
}

if [ "$symlinks" -eq 1 ]; then
  hook_tool=direnv hook_shell=$(command -v bash)
  direnv_cases
  hook_tool=hook
  for hook_shell in bash zsh; do
    if hook_shell=$(command -v "$hook_shell"); then
      hook_cases
    else
      skip_assertion "auto-switch hook cases in zsh skipped: zsh unavailable"
    fi
  done
else
  skip_assertion "auto-switch hook cases skipped: no symlink support"
fi

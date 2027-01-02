#!/usr/bin/env bash
set -euo pipefail
# gos-suite: skip-os=windows
# gos env and its quoting, project manifests, __project-version, and the
# auto-switch hook.

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/lib.bash
. "${repo_root}/tests/lib.bash"
script="${repo_root}/gos.sh"
# shellcheck source=tests/lib-features.bash
. "${repo_root}/tests/lib-features.bash"
unset GOS_AUTO_SWITCH GOS_AUTO_PWD GOS_AUTO_MANIFEST GOS_AUTO_INSTALLED GOS_AUTO_STATE GOS_AUTO_BIN GOS_AUTO_HINTED

# `gos env` output is meant to be run with `eval "$(gos env)"`, so a path
# carrying shell metacharacters must be single-quoted, never interpolated raw,
# or it becomes command injection.
case_dir="${test_root}/env-injection"
mkdir -p "$case_dir"
# shellcheck disable=SC2016
evil_dir='/tmp/x";id > '"${case_dir}"'/pwned;"go'
rm -f "${case_dir}/pwned"
GOS_TEST_INSTALL_DIR="$evil_dir" run_gos "$case_dir" bash "$script" env
[ "$status" -eq 0 ] || fail "env with a hostile install dir failed: ${output}"
env_line="$output"
# Run the emitted line the way the README tells users to.
(eval "$env_line") >/dev/null 2>&1 || true
[ -f "${case_dir}/pwned" ] && fail "gos env output executed injected command via eval"
assert_contains "$env_line" "export PATH='" "env single-quotes the path"
pass "gos env output is injection-safe under eval"

case_dir="${test_root}/env-quoting-matrix"
mkdir -p "$case_dir"
# Mix spaces, a single quote, backslash, dollar, and semicolon. The basename
# still contains "go" so install-dir validation accepts it.
hostile_dir="${case_dir}/team go/it'\\\$weird;go"
GOS_TEST_INSTALL_DIR="$hostile_dir" run_gos "$case_dir" bash "$script" env
[ "$status" -eq 0 ] || fail "env with hostile quoting matrix failed: ${output}"
env_line="$output"
(
  eval "$env_line"
  case ":$PATH:" in *":${hostile_dir}/bin:"*) ;; *) exit 1 ;; esac
) \
  || fail "env POSIX quoting did not preserve the hostile path exactly"
GOS_TEST_INSTALL_DIR="$hostile_dir" run_gos "$case_dir" bash "$script" env --fish
[ "$status" -eq 0 ] || fail "env --fish with hostile quoting matrix failed: ${output}"
assert_contains "$output" "fish_add_path --move --path '" "env fish quotes hostile path"
assert_contains "$output" "\$weird;go/bin'" "env fish preserves dollar/semicolon"
if command -v fish >/dev/null 2>&1; then
  fish_check="${test_root}/env-fish-check.fish"
  printf '%s\n' "$output" >"$fish_check"
  fish --no-config --no-execute "$fish_check" \
    || fail "env --fish output is not valid fish syntax"
else
  skip_assertion "env --fish syntax check skipped: fish unavailable"
fi
pass "env quoting preserves hostile paths for POSIX and Fish"

case_dir="${test_root}/use-no-manifest"
mkdir -p "${case_dir}/empty"
run_gos "$case_dir" bash "$script" use "${case_dir}/empty"
[ "$status" -ne 0 ] || fail "use without manifests should fail"
assert_contains "$output" "no .go-version, .tool-versions, go.work, or go.mod found" "use without manifests"
pass "use fails with a clear error when no project manifest exists"

# A manifest that exists but declares no version is named, never "not found".
case_dir="${test_root}/use-invalid-manifest"
mkdir -p "${case_dir}/empty-pin" "${case_dir}/bare-mod"
: >"${case_dir}/empty-pin/.go-version"
printf 'module example.com/bare\n' >"${case_dir}/bare-mod/go.mod"
for project in empty-pin/.go-version bare-mod/go.mod; do
  run_gos "$case_dir" bash "$script" use --print "${case_dir}/${project%/*}"
  assert_nonzero_status "$status" "use with an invalid ${project##*/}" "$output"
  assert_contains "$output" "could not read a Go version from ${case_dir}/${project}" "invalid ${project##*/} names the file"
  assert_not_contains "$output" 'found from' "invalid ${project##*/} is not reported as missing"
done
pushd "${case_dir}/empty-pin" >/dev/null
run_gos "$case_dir" bash "$script" run -- true
popd >/dev/null
assert_nonzero_status "$status" 'run -- with an invalid manifest' "$output"
assert_contains "$output" "could not read a Go version from ${case_dir}/empty-pin/.go-version" 'run -- names the invalid manifest'
pass "use and run -- name a manifest that declares no Go version"

case_dir="${test_root}/pin-no-arg"
mkdir -p "$case_dir/project"
pushd "$case_dir/project" >/dev/null
run_gos "$case_dir" bash "$script" pin
popd >/dev/null
[ "$status" -eq 0 ] || fail "pin without a version should pin the active Go: ${output}"
assert_contains "$output" "Pinning the active Go 1.20rc1." "pin active notice"
assert_contains "$output" "Pinned Go 1.20rc1 in .go-version" "pin active confirmation"
[ "$(cat "${case_dir}/project/.go-version")" = "1.20rc1" ] || fail "pin did not write the active version"
pushd "$case_dir/project" >/dev/null
GOS_TEST_GO_BROKEN=1 run_gos "$case_dir" bash "$script" pin
popd >/dev/null
[ "$status" -ne 0 ] || fail "pin without a version and without a working go should fail"
assert_contains "$output" "no version given and no active Go found to pin." "pin without active go"
pushd "$case_dir/project" >/dev/null
run_gos "$case_dir" bash "$script" pin 1.24.0
popd >/dev/null
[ "$status" -eq 0 ] || fail "pin with an explicit version failed: ${output}"
[ "$(cat "${case_dir}/project/.go-version")" = "1.24.0" ] || fail "pin did not write the explicit version"
pass "pin defaults to the active version and still accepts explicit ones"

case_dir="${test_root}/env"
run_gos "$case_dir" bash "$script" env
[ "$status" -eq 0 ] || fail "env failed: ${output}"
assert_contains "$output" "export PATH='${case_dir}/go/bin':\"\$PATH\"" "env posix"
run_gos "$case_dir" bash "$script" env --fish
[ "$status" -eq 0 ] || fail "env --fish failed: ${output}"
assert_contains "$output" "fish_add_path --move --path '${case_dir}/go/bin'" "env fish"
run_gos "$case_dir" bash "$script" env --auto --fish
assert_contains "$output" "fish_add_path --path '${case_dir}/go/bin'" "env fish keeps the pin first when sourced again"
run_gos "$case_dir" bash "$script" env --json
[ "$status" -eq 0 ] || fail "env --json failed: ${output}"
assert_json "$output" "env --json"
assert_contains "$output" "\"bin_dir\":\"${case_dir}/go/bin\"" "env json"
assert_contains "$output" '"auto":false' "env json auto flag"
run_gos "$case_dir" bash "$script" env --bogus
[ "$status" -ne 0 ] || fail "env with unknown option should fail"
pass "env prints PATH setup for POSIX shells, fish, and JSON"

case_dir="${test_root}/project-version"
mkdir -p "${case_dir}/project/sub" "${case_dir}/empty"
printf 'go1.21.6\n' >"${case_dir}/project/.go-version"
pushd "${case_dir}/project/sub" >/dev/null
run_gos "$case_dir" bash "$script" __project-version
popd >/dev/null
[ "$status" -eq 0 ] || fail "__project-version failed: ${output}"
[ "$output" = "1.21.6" ] || fail "__project-version output changed: ${output}"
if [ -s "${case_dir}/urls.log" ]; then
  fail "__project-version must not reach the network"
fi
run_gos "$case_dir" bash "$script" __project-version "${case_dir}/empty"
[ "$status" -eq 0 ] || fail "__project-version without manifest should exit 0: ${output}"
[ -z "$output" ] || fail "__project-version without manifest should be empty: ${output}"
pass "__project-version resolves project manifests offline"

# A bare minor in go.mod (the common form) must resolve to the installed patch
# release offline, so the shell hook can find go<version>/bin; with none or
# several installed the minor passes through unchanged.
mkdir -p "${case_dir}/minor" "${case_dir}/versions/go1.21.6/bin" "${case_dir}/versions/go1.20.0/bin"
printf 'module example.com/minor\n\ngo 1.21\n' >"${case_dir}/minor/go.mod"
for fixture_version in 1.21.6 1.20.0; do
  printf '#!/usr/bin/env bash\necho "go version go%s darwin/arm64"\n' "$fixture_version" >"${case_dir}/versions/go${fixture_version}/bin/go"
  chmod +x "${case_dir}/versions/go${fixture_version}/bin/go"
done
GOS_TEST_VERSIONS_DIR="${case_dir}/versions" run_gos "$case_dir" bash "$script" __project-version "${case_dir}/minor"
[ "$status" -eq 0 ] || fail "__project-version bare minor failed: ${output}"
[ "$output" = "1.21.6" ] || fail "__project-version should resolve go.mod 'go 1.21' to the installed 1.21.6, got: ${output}"
if [ -s "${case_dir}/urls.log" ]; then
  fail "__project-version bare minor resolution must not reach the network"
fi
GOS_TEST_VERSIONS_DIR="${case_dir}/none" run_gos "$case_dir" bash "$script" __project-version "${case_dir}/minor"
[ "$output" = "1.21" ] || fail "__project-version should keep an uninstalled bare minor, got: ${output}"
mkdir -p "${case_dir}/versions/go1.21.7/bin"
cp "${case_dir}/versions/go1.21.6/bin/go" "${case_dir}/versions/go1.21.7/bin/go"
GOS_TEST_VERSIONS_DIR="${case_dir}/versions" run_gos "$case_dir" bash "$script" __project-version "${case_dir}/minor"
[ "$status" -eq 0 ] || fail "__project-version with two installed patches failed: ${output}"
[ "$output" = "1.21.7" ] || fail "__project-version should pick the newest installed patch, got: ${output}"
pass "__project-version resolves a bare go.mod minor against installed versions"

# Multi-language repositories commonly pin Ruby/Node/Python with asdf while
# Go comes from go.mod or a parent pin. A manifest without Go is not a pin.
case_dir="${test_root}/project-tool-versions-fallback"
mkdir -p "${case_dir}/project/child"
printf 'nodejs 24.0.0\npython 3.13.0\n' >"${case_dir}/project/.tool-versions"
printf 'module example.com/multitool\n\ngo 1.20\ntoolchain go1.21.6\n' >"${case_dir}/project/go.mod"
run_gos "$case_dir" bash "$script" __project-version "${case_dir}/project"
assert_status 0 "$status" 'non-Go tool manifest fallback' "$output"
[ "$output" = "1.21.6" ] || fail "non-Go tool manifest masked go.mod: ${output}"
printf 'ruby 3.3.0\n' >"${case_dir}/project/child/.tool-versions"
run_gos "$case_dir" bash "$script" __project-version "${case_dir}/project/child"
[ "$output" = "1.21.6" ] || fail "non-Go tool manifest masked a parent Go pin: ${output}"
printf 'golang 1.20.0\n' >"${case_dir}/project/.tool-versions"
run_gos "$case_dir" bash "$script" __project-version "${case_dir}/project"
[ "$output" = "1.20.0" ] || fail "explicit Go tool version lost precedence: ${output}"
printf 'golang\n' >"${case_dir}/project/.tool-versions"
run_gos "$case_dir" bash "$script" use --print "${case_dir}/project"
assert_nonzero_status "$status" 'incomplete Go entry must not fall back' "$output"
assert_contains "$output" 'golang entry has no version' 'incomplete Go entry names the cause'
assert_not_contains "$output" 'found from' 'an existing manifest is not reported as missing'
[ ! -s "${case_dir}/urls.log" ] || fail 'incomplete Go entry must stay offline'
# The first Go entry decides: a bare entry must not let a later line win, and
# a `go` prefix that leaves nothing behind is just as incomplete.
printf 'golang\ngo 1.20.0\n' >"${case_dir}/project/.tool-versions"
run_gos "$case_dir" bash "$script" use --print "${case_dir}/project"
assert_nonzero_status "$status" 'a bare first Go entry must not defer to a later line' "$output"
assert_not_contains "$output" '1.20.0' 'a later Go entry must not win over a bare first one'
printf 'go go\n' >"${case_dir}/project/.tool-versions"
run_gos "$case_dir" bash "$script" use --print "${case_dir}/project"
assert_nonzero_status "$status" 'a go-prefix-only Go entry is incomplete' "$output"
assert_contains "$output" 'go entry has no version' 'go-prefix-only entry names the cause'
# Fields are split without pathname expansion: a stray file named like a
# version in the caller's directory must not turn `golang *` into a pin.
mkdir -p "${case_dir}/decoy"
: >"${case_dir}/decoy/1.21.6"
printf 'golang *\n' >"${case_dir}/project/.tool-versions"
cd "${case_dir}/decoy"
run_gos "$case_dir" bash "$script" use --print "${case_dir}/project"
cd "$OLDPWD"
assert_nonzero_status "$status" 'a glob version must not expand against the working directory' "$output"
assert_not_contains "$output" '1.21.6' 'tool versions fields are not pathname-expanded'
# run_gos truncates urls.log on every call, so check after each use --print.
[ ! -s "${case_dir}/urls.log" ] || fail 'a glob Go entry must stay offline'
printf 'ruby 3.3.0\n' >"${case_dir}/project/.tool-versions"
chmod 000 "${case_dir}/project/.tool-versions"
if [ ! -r "${case_dir}/project/.tool-versions" ]; then
  run_gos "$case_dir" bash "$script" use --print "${case_dir}/project"
  assert_nonzero_status "$status" 'unreadable tool manifest must not fall back' "$output"
else
  skip_assertion 'unreadable tool manifest check skipped: this host can read mode 000 files'
fi
chmod 600 "${case_dir}/project/.tool-versions"
[ ! -s "${case_dir}/urls.log" ] || fail 'manifest fallback must remain offline'
pass 'project resolution ignores unrelated tool versions but preserves explicit Go pins'

case_dir="${test_root}/env-auto"
mkdir -p "${case_dir}/project" "${case_dir}/missing" "${case_dir}/versions/go1.21.6/bin" "${case_dir}/versions/go1.20.0/bin" "${case_dir}/bin"
printf '1.21.6\n' >"${case_dir}/project/.go-version"
printf '1.99.0\n' >"${case_dir}/missing/.go-version"
cat >"${case_dir}/versions/go1.21.6/bin/go" <<'AUTO_GO'
#!/usr/bin/env bash
echo "go version go1.21.6 darwin/arm64"
AUTO_GO
chmod +x "${case_dir}/versions/go1.21.6/bin/go"
cat >"${case_dir}/versions/go1.20.0/bin/go" <<'AUTO_GO_OLD'
#!/usr/bin/env bash
echo "go version go1.20.0 darwin/arm64"
AUTO_GO_OLD
chmod +x "${case_dir}/versions/go1.20.0/bin/go"
ln -s "$script" "${case_dir}/bin/gos"
run_gos "$case_dir" bash "$script" env --auto
[ "$status" -eq 0 ] || fail "env --auto failed: ${output}"
assert_contains "$output" "__gos_auto_switch" "env auto hook function"
assert_contains "$output" "PROMPT_COMMAND" "env auto bash prompt hook"
assert_contains "$output" "GOS_AUTO_BIN" "env auto tracks injected bin path"
assert_not_contains "$output" "export PROMPT_COMMAND" "env auto must not export PROMPT_COMMAND"
printf '%s\n' "$output" >"${case_dir}/hook.sh"
PATH="${case_dir}/bin:${fake_bin}:${original_path}" \
  GOS_INSTALL_DIR="${case_dir}/go" \
  GOS_VERSIONS_DIR="${case_dir}/versions" \
  bash -c 'set -euo pipefail; source "$1"; cd "$2"; __gos_auto_switch; go version; cd "$3"; __gos_auto_switch; case ":$PATH:" in *":$4:"*) exit 9 ;; esac' \
  bash "${case_dir}/hook.sh" "${case_dir}/project" "$case_dir" "${case_dir}/versions/go1.21.6/bin" \
  >"${case_dir}/auto.out" \
  || fail "env --auto hook did not switch and restore PATH"
assert_contains "$(<"${case_dir}/auto.out")" "go version go1.21.6" "env auto go version"
# PATH additions made while inside a project (venv, nvm, direnv) must survive
# switching versions and leaving the project directory.
PATH="${case_dir}/bin:${fake_bin}:${original_path}" \
  GOS_INSTALL_DIR="${case_dir}/go" \
  GOS_VERSIONS_DIR="${case_dir}/versions" \
  bash -c 'set -euo pipefail; source "$1"; cd "$2"; __gos_auto_switch; export PATH="/custom/venv/bin:$PATH"; cd "$3"; __gos_auto_switch; case ":$PATH:" in *":/custom/venv/bin:"*) ;; *) exit 21 ;; esac; case ":$PATH:" in *":$4:"*) exit 22 ;; esac' \
  bash "${case_dir}/hook.sh" "${case_dir}/project" "$case_dir" "${case_dir}/versions/go1.21.6/bin" \
  || fail "env --auto clobbered user PATH additions on leaving project"
# PROMPT_COMMAND must stay shell-local (never exported to child shells) and
# preserve existing array entries when PROMPT_COMMAND is an array.
PATH="${case_dir}/bin:${fake_bin}:${original_path}" \
  GOS_INSTALL_DIR="${case_dir}/go" \
  GOS_VERSIONS_DIR="${case_dir}/versions" \
  bash -c 'set -euo pipefail; PROMPT_COMMAND=(existing_hook); source "$1"; [ "${PROMPT_COMMAND[0]}" = "__gos_auto_switch && :" ]; [ "${PROMPT_COMMAND[1]}" = "existing_hook" ]; child_pc=$(bash -c "printf \"%s\" \"\${PROMPT_COMMAND:-}\""); [ -z "$child_pc" ]' \
  bash "${case_dir}/hook.sh" \
  || fail "env --auto broke array PROMPT_COMMAND or leaked it to child shells"
if command -v zsh >/dev/null 2>&1; then
  PATH="${case_dir}/bin:${fake_bin}:${original_path}" \
    GOS_INSTALL_DIR="${case_dir}/go" \
    GOS_VERSIONS_DIR="${case_dir}/versions" \
    zsh -fc 'set -eu; unset PROMPT_COMMAND; source "$1"; [ -z "${PROMPT_COMMAND:-}" ]; cd "$2"; __gos_auto_switch; export PATH="/custom/venv/bin:$PATH"; cd "$3"; __gos_auto_switch; case ":$PATH:" in *":/custom/venv/bin:"*) ;; *) exit 23 ;; esac' \
    zsh "${case_dir}/hook.sh" "${case_dir}/project" "$case_dir" \
    || fail "zsh env --auto touched PROMPT_COMMAND or clobbered PATH"
fi
# Editing the selected manifest in place must invalidate the fast path even
# though PWD did not change (the same happens after gos pin or git checkout).
manifest_edit_output=$(
  PATH="${case_dir}/bin:${fake_bin}:${original_path}" \
    GOS_INSTALL_DIR="${case_dir}/go" \
    GOS_VERSIONS_DIR="${case_dir}/versions" \
    bash -c 'set -euo pipefail; source "$1"; cd "$2"; __gos_auto_switch; printf "1.20.0\n" >.go-version; __gos_auto_switch; go version' \
    bash "${case_dir}/hook.sh" "${case_dir}/project" 2>&1
) || fail "env --auto did not re-evaluate an in-place manifest edit: ${manifest_edit_output}"
assert_contains "$manifest_edit_output" "go version go1.20.0" "env auto invalidates on manifest edit"
# Exercise Bash and Zsh hook execution, not just emitted syntax: new, edited,
# and removed manifests must be noticed by the next prompt in the same PWD.
cat >"${case_dir}/edit-check.sh" <<'AUTO_EDIT_CHECK'
set -eu
cd "$2"
printf '1.21.6\n' >.go-version
source "$1"
printf '1.20.0\n' >.go-version
__gos_auto_switch
case "$GOS_AUTO_BIN" in */go1.20.0/bin) ;; *) exit 11 ;; esac
rm .go-version
printf 'module example.com/edit\n\ngo 1.21\n' >go.mod
__gos_auto_switch
case "$GOS_AUTO_BIN" in */go1.21.6/bin) ;; *) exit 12 ;; esac
# An unrelated asdf file must not hide the go.mod used by the resolver or
# keep its contents out of the prompt cache's invalidation snapshot.
printf 'ruby 3.3.0\n' >.tool-versions
__gos_auto_switch
case "$GOS_AUTO_BIN" in */go1.21.6/bin) ;; *) exit 16 ;; esac
printf 'module example.com/edit\n\ngo 1.20\n' >go.mod
__gos_auto_switch
case "$GOS_AUTO_BIN" in */go1.20.0/bin) ;; *) exit 17 ;; esac
# The hook runs in the user's interactive shell on every prompt, so scanning
# a Go entry must not clobber the user's last regex match.
[[ user-match =~ user-match ]]
printf 'golang 1.21.6\n' >.tool-versions
__gos_auto_switch
case "$GOS_AUTO_BIN" in */go1.21.6/bin) ;; *) exit 18 ;; esac
if [ -n "${ZSH_VERSION:-}" ]; then
  [ "${MATCH:-}" = user-match ] || exit 21
else
  [ "${BASH_REMATCH[0]:-}" = user-match ] || exit 21
fi
rm .tool-versions
printf 'module example.com/edit\n\ngo 1.21\n' >go.mod
__gos_auto_switch
# Installing a newer matching patch must refresh the choice.
mkdir -p "$GOS_VERSIONS_DIR/go1.21.7/bin"
cat "$GOS_VERSIONS_DIR/go1.21.6/bin/go" >"$GOS_VERSIONS_DIR/go1.21.7/bin/go"
chmod +x "$GOS_VERSIONS_DIR/go1.21.7/bin/go"
__gos_auto_switch
[ "${GOS_AUTO_STATE:-}" = "switched" ] || exit 22
case "$GOS_AUTO_BIN" in */go1.21.7/bin) ;; *) exit 22 ;; esac
rm -rf "$GOS_VERSIONS_DIR/go1.21.7"
__gos_auto_switch
case "$GOS_AUTO_BIN" in */go1.21.6/bin) ;; *) exit 15 ;; esac
printf 'module example.com/edit\n\ngo 1.20\n' >go.mod
__gos_auto_switch
case "$GOS_AUTO_BIN" in */go1.20.0/bin) ;; *) exit 13 ;; esac
rm go.mod
__gos_auto_switch
[ -z "${GOS_AUTO_BIN:-}" ]
# A child manifest with no Go must also observe edits to a parent Go pin.
mkdir -p nested
printf 'ruby 3.3.0\n' >nested/.tool-versions
printf '1.21.6\n' >.go-version
cd nested
__gos_auto_switch
case "$GOS_AUTO_BIN" in */go1.21.6/bin) ;; *) exit 19 ;; esac
printf '1.20.0\n' >../.go-version
__gos_auto_switch
case "$GOS_AUTO_BIN" in */go1.20.0/bin) ;; *) exit 20 ;; esac
cd ..
rm .go-version nested/.tool-versions
rmdir nested
__gos_auto_switch
[ -z "${GOS_AUTO_BIN:-}" ]
if [ -n "${ZSH_VERSION:-}" ]; then
  case " ${precmd_functions[*]} " in *" __gos_auto_switch "*) ;; *) exit 14 ;; esac
fi
AUTO_EDIT_CHECK
for hook_shell in bash zsh; do
  command -v "$hook_shell" >/dev/null 2>&1 || continue
  PATH="${case_dir}/bin:${fake_bin}:${original_path}" \
    GOS_INSTALL_DIR="${case_dir}/go" GOS_VERSIONS_DIR="${case_dir}/versions" \
    "$hook_shell" "${case_dir}/edit-check.sh" "${case_dir}/hook.sh" "${case_dir}/project" \
    || fail "${hook_shell} auto hook failed manifest invalidation"
done
printf '1.21.6\n' >"${case_dir}/project/.go-version"
mkdir -p "${case_dir}/project-minor"
printf 'module example.com/auto\n\ngo 1.21\n' >"${case_dir}/project-minor/go.mod"
minor_output=$(
  PATH="${case_dir}/bin:${fake_bin}:${original_path}" \
    GOS_INSTALL_DIR="${case_dir}/go" \
    GOS_VERSIONS_DIR="${case_dir}/versions" \
    bash -c 'set -euo pipefail; source "$1"; cd "$2"; __gos_auto_switch; go version' bash "${case_dir}/hook.sh" "${case_dir}/project-minor" 2>&1
) || fail "env --auto hook failed for a bare go.mod minor: ${minor_output}"
assert_contains "$minor_output" "go version go1.21.6" "env auto switches for a bare go.mod minor"
assert_not_contains "$minor_output" "is not installed" "env auto must not hint when the minor is installed"
# The hook runs on every prompt; it must only spawn gos when the directory
# changes (or while the project version is still missing).
mkdir -p "${case_dir}/counting-bin"
cat >"${case_dir}/counting-bin/gos" <<COUNTING_GOS
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"${case_dir}/hook-calls.log"
exec bash "$script" "\$@"
COUNTING_GOS
chmod +x "${case_dir}/counting-bin/gos"
: >"${case_dir}/hook-calls.log"
mkdir -p "${case_dir}/neutral"
PATH="${case_dir}/counting-bin:${fake_bin}:${original_path}" \
  GOS_INSTALL_DIR="${case_dir}/go" \
  GOS_VERSIONS_DIR="${case_dir}/versions" \
  bash -c 'set -euo pipefail; cd "$5"; source "$1"; cd "$2"; __gos_auto_switch; __gos_auto_switch; __gos_auto_switch; cd "$3"; __gos_auto_switch; __gos_auto_switch; cd "$4"; __gos_auto_switch; __gos_auto_switch' \
  bash "${case_dir}/hook.sh" "${case_dir}/project" "$case_dir" "${case_dir}/missing" "${case_dir}/neutral" 2>/dev/null \
  || fail "env --auto hook invocation counting run failed"
hook_calls=$(grep -c '__project-version' "${case_dir}/hook-calls.log" || true)
# 1 when the hook is sourced (in the neutral dir), 1 for the project dir (two
# repeats skipped), 1 for the plain dir (repeat skipped), 2 for the
# missing-version dir (re-checked every prompt until it is installed).
[ "$hook_calls" -eq 5 ] || fail "env --auto should spawn gos only when PWD changes or the version is missing, got ${hook_calls} calls: $(cat "${case_dir}/hook-calls.log")"
hint_output=$(
  PATH="${case_dir}/bin:${fake_bin}:${original_path}" \
    GOS_INSTALL_DIR="${case_dir}/go" \
    GOS_VERSIONS_DIR="${case_dir}/versions" \
    bash -c 'source "$1"; cd "$2"; __gos_auto_switch; __gos_auto_switch' bash "${case_dir}/hook.sh" "${case_dir}/missing" 2>&1 >/dev/null
)
hint_count=$(printf '%s\n' "$hint_output" | grep -c 'gos: go1.99.0 is not installed' || true)
[ "$hint_count" -eq 1 ] || fail "env --auto should hint once for a missing version, got ${hint_count}: ${hint_output}"
run_gos "$case_dir" bash "$script" env --auto --fish
[ "$status" -eq 0 ] || fail "env --auto --fish failed: ${output}"
assert_contains "$output" "--on-variable PWD" "env auto fish on PWD"
assert_contains "$output" "--on-event fish_prompt" "env auto fish on prompt"
assert_contains "$output" "gos __project-version" "env auto fish project lookup"
assert_contains "$output" "GOWORK" "env auto fish tracks GOWORK"
assert_contains "$output" "go.work" "env auto fish tracks go.work"
if command -v fish >/dev/null 2>&1; then
  fish_check="${test_root}/env-auto-fish-check.fish"
  printf '%s\n' "$output" >"$fish_check"
  fish --no-config --no-execute "$fish_check" \
    || fail "env --auto --fish output is not valid fish syntax"
  mkdir -p "${case_dir}/fish-proj"
  printf '1.21.6\n' >"${case_dir}/fish-proj/.go-version"
  # shellcheck disable=SC2016 # Fish expands $argv/$PATH/$GOS_AUTO_BIN, not Bash.
  PATH="${case_dir}/bin:${fake_bin}:${original_path}" \
    GOS_INSTALL_DIR="${case_dir}/go" \
    GOS_VERSIONS_DIR="${case_dir}/versions" \
    fish --no-config -c '
      source "$argv[1]"
      cd "$argv[2]"
      __gos_auto_switch
      test "$GOS_AUTO_BIN" = "$argv[4]"; or exit 31
      set -gx PATH /custom/venv/bin $PATH
      printf "1.20.0\n" >.go-version
      __gos_auto_switch
      test "$GOS_AUTO_BIN" = "$argv[5]"; or exit 32
      contains -- /custom/venv/bin $PATH; or exit 33
      cd "$argv[3]"
      __gos_auto_switch
      not set -q GOS_AUTO_BIN; or exit 34
      contains -- /custom/venv/bin $PATH; or exit 35
      not contains -- "$argv[5]" $PATH; or exit 36
    ' "$fish_check" "${case_dir}/fish-proj" "$case_dir" \
    "${case_dir}/versions/go1.21.6/bin" "${case_dir}/versions/go1.20.0/bin" \
    || fail "fish env --auto failed in-dir invalidation or PATH preservation"
  mkdir -p "${case_dir}/versions/go1.21.10/bin"
  cp "${case_dir}/versions/go1.21.6/bin/go" "${case_dir}/versions/go1.21.10/bin/go"
  # shellcheck disable=SC2016 # Fish expands $argv/$GOS_AUTO_BIN, not Bash.
  PATH="${case_dir}/bin:${fake_bin}:${original_path}" \
    GOS_INSTALL_DIR="${case_dir}/go" \
    GOS_VERSIONS_DIR="${case_dir}/versions" \
    fish --no-config -c '
      source "$argv[1]"
      cd "$argv[2]"
      __gos_auto_switch
      test "$GOS_AUTO_BIN" = "$argv[3]"; or exit 37
    ' "$fish_check" "${case_dir}/project-minor" "${case_dir}/versions/go1.21.10/bin" \
    || fail "fish env --auto did not select the newest installed patch"
  rm -rf "${case_dir}/versions/go1.21.10"
else
  skip_assertion "env --auto --fish syntax check skipped: fish unavailable"
fi
pass "env --auto emits offline per-shell auto-switch hooks"

# GOS_HOME alone (with GOS_VERSIONS_DIR unset) must also drive env --auto.
gos_home_auto="${case_dir}/gos-home-auto"
mkdir -p "${gos_home_auto}/go/bin" "${gos_home_auto}/versions/go1.21.6/bin" "${case_dir}/gos-home-proj"
printf '#!/usr/bin/env bash\necho "go version go1.20.0 darwin/arm64"\n' >"${gos_home_auto}/go/bin/go"
printf '#!/usr/bin/env bash\necho "go version go1.21.6 darwin/arm64"\n' >"${gos_home_auto}/versions/go1.21.6/bin/go"
chmod +x "${gos_home_auto}/go/bin/go" "${gos_home_auto}/versions/go1.21.6/bin/go"
printf '1.21.6\n' >"${case_dir}/gos-home-proj/.go-version"
gos_home_auto_out=$(
  # shellcheck disable=SC2016 # Evaluated inside the child shell.
  env -u GOS_INSTALL_DIR -u GOS_VERSIONS_DIR -u GOS_CACHE_DIR \
    GOS_HOME="$gos_home_auto" PATH="${case_dir}/bin:${fake_bin}:${original_path}" \
    bash -c 'set -euo pipefail; eval "$(gos env --auto)"; cd "$1"; __gos_auto_switch; go version' bash "${case_dir}/gos-home-proj" 2>&1
) || fail "env --auto with GOS_HOME failed: ${gos_home_auto_out}"
assert_contains "$gos_home_auto_out" "go version go1.21.6" "env --auto resolves versions under GOS_HOME"
pass "env --auto derives GOS_VERSIONS_DIR from GOS_HOME when unset"

# go.work and GOWORK resolution across use --print, status, doctor, and hooks.
unset GOWORK
case_dir="${test_root}/go-work"
mkdir -p "${case_dir}/above/ws/child/nested" "${case_dir}/external" "${case_dir}/ws-only" "${case_dir}/ws-empty-only"
printf '1.20.0\n' >"${case_dir}/above/.go-version"
printf 'go 1.27\n\nuse ./child\n' >"${case_dir}/above/ws/go.work"
printf 'module example.com/child\n\ngo 1.25\n' >"${case_dir}/above/ws/child/go.mod"
printf 'go 1.26.2\n' >"${case_dir}/external/other.work"
printf 'go 1.27\n' >"${case_dir}/ws-only/go.work"
printf 'use ./mod\n' >"${case_dir}/ws-empty-only/go.work"

# Workspace root go.work (1.27) wins over child go.mod (1.25) and over a
# .go-version in a directory above the workspace.
pushd "${case_dir}/above/ws/child/nested" >/dev/null
run_gos "$case_dir" bash "$script" use --print
assert_status 0 "$status" "use --print in workspace child" "$output"
[ "$output" = "go1.27" ] || fail "expected go1.27 from go.work, got: ${output}"

run_gos "$case_dir" bash "$script" use --print --json
assert_status 0 "$status" "use --print --json in workspace child" "$output"
assert_json "$output" "use --print --json in workspace child"
assert_contains "$output" '"version":"go1.27"' "use --print --json version from go.work"
assert_contains "$output" "\"source\":\"${case_dir}/above/ws/go.work\"" "use --print --json cites go.work"

run_gos "$case_dir" bash "$script" status
assert_status 0 "$status" "status in workspace child" "$output"
assert_contains "$output" "go1.27 (${case_dir}/above/ws/go.work" "status cites go.work"

run_gos "$case_dir" bash "$script" status --json
assert_status 0 "$status" "status --json in workspace child" "$output"
assert_json "$output" "status --json in workspace child"
assert_contains "$output" '"project":{"version":"go1.27","source":"'"${case_dir}/above/ws/go.work"'"' "status --json cites go.work"

run_gos "$case_dir" bash "$script" doctor
assert_status 0 "$status" "doctor in workspace child" "$output"
assert_contains "$output" "ok - project: project requests go1.27 (from ${case_dir}/above/ws/go.work)" "doctor cites go.work"

run_gos "$case_dir" bash "$script" doctor --json
assert_status 0 "$status" "doctor --json in workspace child" "$output"
assert_json "$output" "doctor --json in workspace child"
assert_contains "$output" '"name":"project","status":"ok","message":"project requests go1.27 (from '"${case_dir}/above/ws/go.work"')"' "doctor --json cites go.work"

run_gos "$case_dir" bash "$script" __project-version
assert_status 0 "$status" "__project-version in workspace child" "$output"
[ "$output" = "1.27" ] || fail "__project-version expected 1.27 from go.work, got: ${output}"

# GOWORK=auto matches unset.
GOWORK=auto run_gos "$case_dir" bash "$script" use --print --json
assert_status 0 "$status" "use --print --json with GOWORK=auto" "$output"
assert_contains "$output" '"version":"go1.27"' "GOWORK=auto version"
assert_contains "$output" "\"source\":\"${case_dir}/above/ws/go.work\"" "GOWORK=auto source"

# GOWORK=off falls back to child go.mod (1.25).
GOWORK=off run_gos "$case_dir" bash "$script" use --print --json
assert_status 0 "$status" "use --print --json with GOWORK=off" "$output"
assert_contains "$output" '"version":"go1.25"' "GOWORK=off version from go.mod"
assert_contains "$output" "\"source\":\"${case_dir}/above/ws/child/go.mod\"" "GOWORK=off source is go.mod"

GOWORK=off run_gos "$case_dir" bash "$script" status --json
assert_status 0 "$status" "status --json with GOWORK=off" "$output"
assert_contains "$output" '"project":{"version":"go1.25","source":"'"${case_dir}/above/ws/child/go.mod"'"' "status --json with GOWORK=off"

GOWORK=off run_gos "$case_dir" bash "$script" doctor --json
assert_status 0 "$status" "doctor --json with GOWORK=off" "$output"
assert_contains "$output" 'project requests go1.25 (from '"${case_dir}/above/ws/child/go.mod"')' "doctor --json with GOWORK=off"

# Explicit GOWORK=/path/to/other.work overrides both parent go.work and child go.mod.
GOWORK="${case_dir}/external/other.work" run_gos "$case_dir" bash "$script" use --print --json
assert_status 0 "$status" "use --print --json with explicit GOWORK" "$output"
assert_contains "$output" '"version":"go1.26.2"' "explicit GOWORK version"
assert_contains "$output" "\"source\":\"${case_dir}/external/other.work\"" "explicit GOWORK source"
assert_contains "$output" '"directive":"go"' "explicit GOWORK directive"

GOWORK="${case_dir}/external/other.work" run_gos "$case_dir" bash "$script" doctor --json
assert_status 0 "$status" "doctor --json with explicit GOWORK" "$output"
assert_contains "$output" 'project requests go1.26.2 (from '"${case_dir}/external/other.work"')' "doctor --json with explicit GOWORK"

# `go` rejects a relative GOWORK, so gos ignores it and doctor warns.
GOWORK="../../../../external/other.work" run_gos "$case_dir" bash "$script" use --print --json
assert_status 0 "$status" "use --print --json with relative GOWORK" "$output"
assert_contains "$output" '"version":"go1.25"' "relative GOWORK ignored"
assert_contains "$output" "\"source\":\"${case_dir}/above/ws/child/go.mod\"" "relative GOWORK falls back to go.mod"

GOWORK="../../../../external/other.work" run_gos "$case_dir" bash "$script" doctor --json
assert_status 0 "$status" "doctor with relative GOWORK" "$output"
assert_contains "$output" '"name":"gowork","status":"warn"' "doctor warns on relative GOWORK"

# Unreadable/missing explicit GOWORK falls back to go.mod and warns in doctor.
GOWORK="${case_dir}/external/missing.work" run_gos "$case_dir" bash "$script" use --print --json
assert_status 0 "$status" "missing explicit GOWORK falls back to go.mod" "$output"
assert_contains "$output" '"version":"go1.25"' "missing GOWORK fallback version"
assert_contains "$output" "\"source\":\"${case_dir}/above/ws/child/go.mod\"" "missing GOWORK fallback source"

GOWORK="${case_dir}/external/missing.work" run_gos "$case_dir" bash "$script" doctor --json
assert_status 0 "$status" "doctor warns on unreadable GOWORK" "$output"
assert_contains "$output" '"name":"gowork","status":"warn"' "doctor gowork warning"
popd >/dev/null
pass "go.work and GOWORK resolve consistently across use --print, status, doctor, and __project-version"

# A newer toolchain wins over go in go.work, handling comments, quotes, and CRLF.
printf 'go "1.27" // workspace go\r\ntoolchain "go1.27.3"//pinned toolchain\r\nuse ./child\r\n' >"${case_dir}/above/ws/go.work"
run_gos "$case_dir" bash "$script" use --print --json "${case_dir}/above/ws/child"
assert_status 0 "$status" "go.work toolchain over go with quotes/comments/CRLF" "$output"
assert_contains "$output" '"version":"go1.27.3"' "go.work toolchain wins over go"
assert_contains "$output" "\"source\":\"${case_dir}/above/ws/go.work\"" "go.work toolchain source"

# toolchain default falls back to go directive in go.work.
printf 'go 1.27 // comment\ntoolchain default\nuse ./child\n' >"${case_dir}/above/ws/go.work"
run_gos "$case_dir" bash "$script" use --print "${case_dir}/above/ws/child"
assert_status 0 "$status" "go.work toolchain default falls back to go" "$output"
[ "$output" = "go1.27" ] || fail "expected go1.27 when toolchain is default, got: ${output}"

# go.mod and go.work both resolve to the newer of toolchain and go, as `go`
# does; within one minor, a bare go line accepts any toolchain, rc included.
newer_dir="${case_dir}/newer-directive"
mkdir -p "${newer_dir}/mod" "${newer_dir}/work"
while read -r go_line toolchain_line expected expected_directive; do
  printf 'module example.com/newer\n\ngo %s\ntoolchain %s\n' "$go_line" "$toolchain_line" >"${newer_dir}/mod/go.mod"
  printf 'go %s\ntoolchain %s\n' "$go_line" "$toolchain_line" >"${newer_dir}/work/go.work"
  for newer_kind in mod work; do
    run_gos "$case_dir" bash "$script" use --print "${newer_dir}/${newer_kind}"
    assert_status 0 "$status" "go.${newer_kind} go ${go_line} + toolchain ${toolchain_line}" "$output"
    [ "$output" = "go${expected}" ] \
      || fail "go.${newer_kind} with go ${go_line} + toolchain ${toolchain_line}: expected go${expected}, got: ${output}"
    run_gos "$case_dir" bash "$script" use --print --json "${newer_dir}/${newer_kind}"
    assert_status 0 "$status" "go.${newer_kind} --json go ${go_line} + toolchain ${toolchain_line}" "$output"
    assert_contains "$output" "\"directive\":\"${expected_directive}\"" \
      "go.${newer_kind} directive for go ${go_line} + toolchain ${toolchain_line}"
  done
done <<'NEWER_DIRECTIVE_CASES'
1.99.3 go1.98.0 1.99.3 go
1.98.0 go1.99.3 1.99.3 toolchain
1.99.0 go1.99.0 1.99.0 toolchain
1.99.10 go1.99.9 1.99.10 go
1.99 go1.98.5 1.99 go
1.99 go1.99.0 1.99.0 toolchain
1.99 go1.99rc2 1.99rc2 toolchain
1.99.0 go1.99rc2 1.99.0 go
1.99rc2 go1.99rc1 1.99rc2 go
1.99rc1 go1.99.0 1.99.0 toolchain
1.99.3 go1.99 1.99.3 go
1.99.3 go1.98.0-custom 1.99.3 go
1.99.3 default 1.99.3 go
NEWER_DIRECTIVE_CASES
pass "go.mod and go.work resolve to the newer of toolchain and go"

# go.work without a go/toolchain directive falls back to child go.mod, and
# fails naming go.work when no go.mod exists.
printf 'use ./child\n' >"${case_dir}/above/ws/go.work"
run_gos "$case_dir" bash "$script" use --print --json "${case_dir}/above/ws/child"
assert_status 0 "$status" "directive-less go.work falls back to go.mod" "$output"
assert_contains "$output" '"version":"go1.25"' "directive-less go.work fallback version"
assert_contains "$output" "\"source\":\"${case_dir}/above/ws/child/go.mod\"" "directive-less go.work fallback source"

run_gos "$case_dir" bash "$script" use --print "${case_dir}/ws-empty-only"
assert_nonzero_status "$status" "directive-less go.work without go.mod fails" "$output"
assert_contains "$output" "could not read a Go version from ${case_dir}/ws-empty-only/go.work" "directive-less go.work names the file"

# Workspace root with only go.work (no go.mod) resolves go.work.
run_gos "$case_dir" bash "$script" use --print --json "${case_dir}/ws-only"
assert_status 0 "$status" "go.work alone resolves" "$output"
assert_contains "$output" '"version":"go1.27"' "go.work alone version"
assert_contains "$output" "\"source\":\"${case_dir}/ws-only/go.work\"" "go.work alone source"

# Precedence: .go-version and .tool-versions in child module or workspace root
# win over go.work.
printf 'go 1.27\n\nuse ./child\n' >"${case_dir}/above/ws/go.work"
printf '1.25.4\n' >"${case_dir}/above/ws/child/.go-version"
run_gos "$case_dir" bash "$script" use --print --json "${case_dir}/above/ws/child"
assert_status 0 "$status" "child .go-version wins over parent go.work" "$output"
assert_contains "$output" '"version":"go1.25.4"' "child .go-version version"
assert_contains "$output" "\"source\":\"${case_dir}/above/ws/child/.go-version\"" "child .go-version source"
assert_contains "$output" '"directive":null' "child .go-version directive is null"
rm -f "${case_dir}/above/ws/child/.go-version"

printf 'golang 1.25.2\n' >"${case_dir}/above/ws/child/.tool-versions"
run_gos "$case_dir" bash "$script" use --print --json "${case_dir}/above/ws/child"
assert_status 0 "$status" "child .tool-versions wins over parent go.work" "$output"
assert_contains "$output" '"version":"go1.25.2"' "child .tool-versions version"
assert_contains "$output" "\"source\":\"${case_dir}/above/ws/child/.tool-versions\"" "child .tool-versions source"
assert_contains "$output" '"directive":null' "child .tool-versions directive is null"

# Non-Go .tool-versions in child still defers to parent go.work.
printf 'nodejs 24.0.0\n' >"${case_dir}/above/ws/child/.tool-versions"
run_gos "$case_dir" bash "$script" use --print --json "${case_dir}/above/ws/child"
assert_status 0 "$status" "non-Go .tool-versions defers to parent go.work" "$output"
assert_contains "$output" '"version":"go1.27"' "non-Go .tool-versions defers to go.work"
assert_contains "$output" "\"source\":\"${case_dir}/above/ws/go.work\"" "non-Go .tool-versions source is go.work"
rm -f "${case_dir}/above/ws/child/.tool-versions"

# .go-version in the same directory as go.work wins over go.work from both root
# and child module.
printf '1.26.0\n' >"${case_dir}/above/ws/.go-version"
for check_dir in "${case_dir}/above/ws" "${case_dir}/above/ws/child"; do
  run_gos "$case_dir" bash "$script" use --print --json "$check_dir"
  assert_status 0 "$status" "workspace-root .go-version wins over go.work" "$output"
  assert_contains "$output" '"version":"go1.26.0"' "workspace-root .go-version version"
  assert_contains "$output" "\"source\":\"${case_dir}/above/ws/.go-version\"" "workspace-root .go-version source"
done
rm -f "${case_dir}/above/ws/.go-version"
pass "go.work precedence, toolchain parsing, and fallback rules hold"

# Auto-switch hooks (bash, zsh, fish) detect go.work, invalidate on go.work
# edits and GOWORK changes, and stay spawn-free on unchanged prompts.
ws_hook_dir="${case_dir}/hook-ws"
mkdir -p "${ws_hook_dir}/child" "${ws_hook_dir}/versions/go1.21.6/bin" "${ws_hook_dir}/versions/go1.20.0/bin" "${ws_hook_dir}/versions/go1.22.1/bin" "${ws_hook_dir}/bin"
for hook_ver in 1.20.0 1.21.6 1.22.1; do
  printf '#!/usr/bin/env bash\necho "go version go%s darwin/arm64"\n' "$hook_ver" >"${ws_hook_dir}/versions/go${hook_ver}/bin/go"
  chmod +x "${ws_hook_dir}/versions/go${hook_ver}/bin/go"
done
printf 'go 1.21\n\nuse ./child\n' >"${ws_hook_dir}/go.work"
printf 'module example.com/hook-child\n\ngo 1.20\n' >"${ws_hook_dir}/child/go.mod"
printf 'go 1.22.1\n' >"${ws_hook_dir}/alt.work"
mkdir -p "${ws_hook_dir}/outer/ws/sub"
printf 'go // todo\n' >"${ws_hook_dir}/outer/ws/go.work"
cat >"${ws_hook_dir}/bin/gos" <<WS_COUNTING_GOS
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"${ws_hook_dir}/hook-calls.log"
exec bash "$script" "\$@"
WS_COUNTING_GOS
chmod +x "${ws_hook_dir}/bin/gos"
run_gos "$case_dir" bash "$script" env --auto
assert_status 0 "$status" "env --auto for go.work hook test" "$output"
printf '%s\n' "$output" >"${ws_hook_dir}/hook.sh"

cat >"${ws_hook_dir}/check-gowork-hook.sh" <<'GOWORK_HOOK_CHECK'
set -eu
unset GOWORK
cd "$2"
source "$1"
case "$GOS_AUTO_BIN" in */go1.21.6/bin) ;; *) exit 41 ;; esac
# Unchanged prompts must hit the pure-shell fast path (no extra gos spawns).
__gos_auto_switch
__gos_auto_switch
# Editing parent go.work in place invalidates the cache.
printf 'go 1.22.1\n\nuse ./child\n' >../go.work
__gos_auto_switch
case "$GOS_AUTO_BIN" in */go1.22.1/bin) ;; *) exit 42 ;; esac
# GOWORK=off invalidates and falls back to child go.mod (1.20 -> 1.20.0).
export GOWORK=off
__gos_auto_switch
case "$GOS_AUTO_BIN" in */go1.20.0/bin) ;; *) exit 43 ;; esac
# Explicit GOWORK file invalidates and uses that file.
export GOWORK="$3"
__gos_auto_switch
case "$GOS_AUTO_BIN" in */go1.22.1/bin) ;; *) exit 44 ;; esac
# Editing the explicit GOWORK file in place invalidates the cache.
printf 'go 1.21.6\n' >"$3"
__gos_auto_switch
case "$GOS_AUTO_BIN" in */go1.21.6/bin) ;; *) exit 45 ;; esac
# Unsetting GOWORK returns to parent go.work (1.22.1).
unset GOWORK
__gos_auto_switch
case "$GOS_AUTO_BIN" in */go1.22.1/bin) ;; *) exit 46 ;; esac
# A .go-version added in the workspace root wins over go.work.
printf '1.20.0\n' >../.go-version
__gos_auto_switch
case "$GOS_AUTO_BIN" in */go1.20.0/bin) ;; *) exit 47 ;; esac
rm -f ../.go-version
__gos_auto_switch
case "$GOS_AUTO_BIN" in */go1.22.1/bin) ;; *) exit 48 ;; esac
# An unexported GOWORK is invisible to gos and go, so the hook ignores it too.
GOWORK=off
__gos_auto_switch
printf 'go 1.21.6\n\nuse ./child\n' >../go.work
__gos_auto_switch
case "$GOS_AUTO_BIN" in */go1.21.6/bin) ;; *) exit 49 ;; esac
unset GOWORK
# A go.work without a usable version defers to manifests above the workspace,
# so the snapshot must keep covering them.
cd "$4"
__gos_auto_switch
case "$GOS_AUTO_BIN" in */go1.20.0/bin) ;; *) exit 50 ;; esac
printf '1.21.6\n' >../../.go-version
__gos_auto_switch
case "$GOS_AUTO_BIN" in */go1.21.6/bin) ;; *) exit 51 ;; esac
GOWORK_HOOK_CHECK

for hook_shell in bash zsh; do
  command -v "$hook_shell" >/dev/null 2>&1 || continue
  printf 'go 1.21\n\nuse ./child\n' >"${ws_hook_dir}/go.work"
  printf 'go 1.22.1\n' >"${ws_hook_dir}/alt.work"
  rm -f "${ws_hook_dir}/.go-version"
  printf '1.20.0\n' >"${ws_hook_dir}/outer/.go-version"
  : >"${ws_hook_dir}/hook-calls.log"
  PATH="${ws_hook_dir}/bin:${fake_bin}:${original_path}" \
    GOS_INSTALL_DIR="${case_dir}/go" GOS_VERSIONS_DIR="${ws_hook_dir}/versions" \
    "$hook_shell" "${ws_hook_dir}/check-gowork-hook.sh" "${ws_hook_dir}/hook.sh" "${ws_hook_dir}/child" "${ws_hook_dir}/alt.work" "${ws_hook_dir}/outer/ws/sub" \
    || fail "${hook_shell} auto hook failed go.work/GOWORK invalidation (exit $?)"
  ws_hook_calls=$(grep -c '__project-version' "${ws_hook_dir}/hook-calls.log" || true)
  # 11 state transitions (initial, go.work edit, GOWORK=off, GOWORK=alt, alt edit,
  # unset GOWORK, root .go-version added and removed, go.work edit under an
  # unexported GOWORK, versionless workspace, outer .go-version edit); 3 no-op
  # prompts skipped.
  [ "$ws_hook_calls" -eq 11 ] || fail "${hook_shell} go.work hook should spawn gos 11 times (not on no-op prompts), got ${ws_hook_calls}: $(cat "${ws_hook_dir}/hook-calls.log")"
done

if command -v fish >/dev/null 2>&1; then
  run_gos "$case_dir" bash "$script" env --auto --fish
  assert_status 0 "$status" "env --auto --fish for go.work hook test" "$output"
  printf '%s\n' "$output" >"${ws_hook_dir}/hook.fish"
  printf 'go 1.21\n\nuse ./child\n' >"${ws_hook_dir}/go.work"
  printf 'go 1.22.1\n' >"${ws_hook_dir}/alt.work"
  rm -f "${ws_hook_dir}/.go-version"
  printf '1.20.0\n' >"${ws_hook_dir}/outer/.go-version"
  : >"${ws_hook_dir}/hook-calls.log"
  # shellcheck disable=SC2016 # Fish expands $argv/$GOS_AUTO_BIN, not Bash.
  PATH="${ws_hook_dir}/bin:${fake_bin}:${original_path}" \
    GOS_INSTALL_DIR="${case_dir}/go" GOS_VERSIONS_DIR="${ws_hook_dir}/versions" \
    fish --no-config -c '
      set -e GOWORK
      cd "$argv[2]"
      source "$argv[1]"
      test "$GOS_AUTO_BIN" = "$argv[4]"; or exit 51
      __gos_auto_switch
      printf "go 1.22.1\n\nuse ./child\n" >../go.work
      __gos_auto_switch
      test "$GOS_AUTO_BIN" = "$argv[5]"; or exit 52
      set -gx GOWORK off
      __gos_auto_switch
      test "$GOS_AUTO_BIN" = "$argv[6]"; or exit 53
      set -gx GOWORK "$argv[3]"
      __gos_auto_switch
      test "$GOS_AUTO_BIN" = "$argv[5]"; or exit 54
      printf "go 1.21.6\n" >"$argv[3]"
      __gos_auto_switch
      test "$GOS_AUTO_BIN" = "$argv[4]"; or exit 55
      set -e GOWORK
      __gos_auto_switch
      set -g GOWORK off
      __gos_auto_switch
      printf "go 1.21.6\n\nuse ./child\n" >../go.work
      __gos_auto_switch
      test "$GOS_AUTO_BIN" = "$argv[4]"; or exit 56
      set -e GOWORK
      cd "$argv[7]"
      __gos_auto_switch
      test "$GOS_AUTO_BIN" = "$argv[6]"; or exit 57
      printf "1.21.6\n" >../../.go-version
      __gos_auto_switch
      test "$GOS_AUTO_BIN" = "$argv[4]"; or exit 58
    ' "${ws_hook_dir}/hook.fish" "${ws_hook_dir}/child" "${ws_hook_dir}/alt.work" \
    "${ws_hook_dir}/versions/go1.21.6/bin" "${ws_hook_dir}/versions/go1.22.1/bin" "${ws_hook_dir}/versions/go1.20.0/bin" \
    "${ws_hook_dir}/outer/ws/sub" \
    || fail "fish env --auto failed go.work/GOWORK invalidation (exit $?)"
  fish_ws_calls=$(grep -c '__project-version' "${ws_hook_dir}/hook-calls.log" || true)
  [ "$fish_ws_calls" -eq 9 ] || fail "fish go.work hook should spawn gos 9 times, got ${fish_ws_calls}"
else
  skip_assertion "fish go.work/GOWORK hook execution skipped: fish unavailable"
fi
pass "auto-switch hooks detect go.work, recompute on edits and GOWORK changes, and skip unchanged prompts"

# Explicit GOWORK=/ws/go.work stops at /ws (without walking up to an ancestor
# .go-version), matching auto-discovery parity even when /ws has no go.mod.
parity_dir="${case_dir}/env-parity"
mkdir -p "${parity_dir}/ws/sub"
printf '1.20.0\n' >"${parity_dir}/.go-version"
printf 'go 1.27\n' >"${parity_dir}/ws/go.work"
for check_dir in "${parity_dir}/ws" "${parity_dir}/ws/sub"; do
  run_gos "$case_dir" bash "$script" use --print --json "$check_dir"
  assert_status 0 "$status" "auto go.work parity (${check_dir##*/})" "$output"
  assert_contains "$output" '"version":"go1.27"' "auto parity version"
  assert_contains "$output" "\"source\":\"${parity_dir}/ws/go.work\"" "auto parity source"

  GOWORK="${parity_dir}/ws/go.work" run_gos "$case_dir" bash "$script" use --print --json "$check_dir"
  assert_status 0 "$status" "explicit GOWORK parity (${check_dir##*/})" "$output"
  assert_contains "$output" '"version":"go1.27"' "explicit GOWORK parity version"
  assert_contains "$output" "\"source\":\"${parity_dir}/ws/go.work\"" "explicit GOWORK parity source"
done
pass "explicit GOWORK=/ws/go.work matches auto-discovery parity with ancestor .go-version"

# An explicit GOWORK outranks ancestor pins unless a go.mod bounds the project;
# a pin in the project directory itself always wins.
env_rank_dir="${case_dir}/env-rank"
mkdir -p "${env_rank_dir}/home/proj/sub" "${env_rank_dir}/home/pinned" "${env_rank_dir}/home/tools/sub" \
  "${env_rank_dir}/home/mod/deep" "${env_rank_dir}/home/modpin/deep"
printf '1.20.0\n' >"${env_rank_dir}/home/.go-version"
printf '1.21.6\n' >"${env_rank_dir}/home/pinned/.go-version"
printf 'golang 1.21.6\n' >"${env_rank_dir}/home/tools/.tool-versions"
printf 'module example.com/mod\n\ngo 1.21\n' >"${env_rank_dir}/home/mod/go.mod"
printf 'module example.com/modpin\n\ngo 1.21\n' >"${env_rank_dir}/home/modpin/go.mod"
printf '1.20.0\n' >"${env_rank_dir}/home/modpin/.go-version"
env_rank_work="${env_rank_dir}/x.work"
printf 'go 1.22.1\n' >"$env_rank_work"
while read -r rank_path rank_version rank_source; do
  GOWORK="$env_rank_work" run_gos "$case_dir" bash "$script" use --print --json "${env_rank_dir}/${rank_path}"
  assert_status 0 "$status" "explicit GOWORK rank in ${rank_path}" "$output"
  assert_contains "$output" "\"version\":\"go${rank_version}\"" "explicit GOWORK rank version in ${rank_path}"
  assert_contains "$output" "\"source\":\"${env_rank_dir}/${rank_source}\"" "explicit GOWORK rank source in ${rank_path}"
done <<'ENV_RANK_CASES'
home/proj/sub 1.22.1 x.work
home/pinned 1.21.6 home/pinned/.go-version
home/tools 1.21.6 home/tools/.tool-versions
home/tools/sub 1.22.1 x.work
home/mod 1.22.1 x.work
home/mod/deep 1.22.1 x.work
home/modpin/deep 1.20.0 home/modpin/.go-version
ENV_RANK_CASES
for rank_gowork in off auto ""; do
  GOWORK="$rank_gowork" run_gos "$case_dir" bash "$script" use --print --json "${env_rank_dir}/home/proj/sub"
  assert_status 0 "$status" "ancestor pin with GOWORK='${rank_gowork}'" "$output"
  assert_contains "$output" "\"source\":\"${env_rank_dir}/home/.go-version\"" "ancestor pin still wins with GOWORK='${rank_gowork}'"
done
pass "explicit GOWORK outranks ancestor pins only when no go.mod exists"

# The hooks must pick what the resolver picks, including when a go.mod appears
# above an ancestor pin that the explicit GOWORK was outranking.
cat >"${ws_hook_dir}/check-env-rank-hook.sh" <<'ENV_RANK_HOOK_CHECK'
set -eu
export GOWORK="$3"
cd "$2/home/proj/sub"
source "$1"
for rank_path in home/proj/sub home/pinned home/tools home/tools/sub home/mod home/mod/deep home/modpin/deep; do
  cd "$2/$rank_path"
  __gos_auto_switch
  [ "$GOS_AUTO_BIN" = "$GOS_VERSIONS_DIR/go$(gos __project-version)/bin" ] || exit 71
done
cd "$2/home/proj/sub"
__gos_auto_switch
case "$GOS_AUTO_BIN" in */go1.22.1/bin) ;; *) exit 72 ;; esac
printf 'module example.com/outer\n\ngo 1.21\n' >"$2/go.mod"
__gos_auto_switch
case "$GOS_AUTO_BIN" in */go1.20.0/bin) ;; *) exit 73 ;; esac
rm -f "$2/go.mod"
__gos_auto_switch
case "$GOS_AUTO_BIN" in */go1.22.1/bin) ;; *) exit 74 ;; esac
: >"$4"
__gos_auto_switch
[ ! -s "$4" ] || exit 75
ENV_RANK_HOOK_CHECK
for hook_shell in bash zsh; do
  command -v "$hook_shell" >/dev/null 2>&1 || continue
  PATH="${ws_hook_dir}/bin:${fake_bin}:${original_path}" \
    GOS_INSTALL_DIR="${case_dir}/go" GOS_VERSIONS_DIR="${ws_hook_dir}/versions" \
    "$hook_shell" "${ws_hook_dir}/check-env-rank-hook.sh" "${ws_hook_dir}/hook.sh" "$env_rank_dir" "$env_rank_work" "${ws_hook_dir}/hook-calls.log" \
    || fail "${hook_shell} auto hook disagrees with the resolver under an explicit GOWORK (exit $?)"
done
if command -v fish >/dev/null 2>&1; then
  # shellcheck disable=SC2016 # Fish expands $argv/$GOS_AUTO_BIN, not Bash.
  PATH="${ws_hook_dir}/bin:${fake_bin}:${original_path}" \
    GOS_INSTALL_DIR="${case_dir}/go" GOS_VERSIONS_DIR="${ws_hook_dir}/versions" \
    fish --no-config -c '
      set -gx GOWORK "$argv[3]"
      cd "$argv[2]/home/proj/sub"
      source "$argv[1]"
      for rank_path in home/proj/sub home/pinned home/tools home/tools/sub home/mod home/mod/deep home/modpin/deep
        cd "$argv[2]/$rank_path"
        __gos_auto_switch
        set -l want (gos __project-version)
        test "$GOS_AUTO_BIN" = "$GOS_VERSIONS_DIR/go$want/bin"; or exit 71
      end
      cd "$argv[2]/home/proj/sub"
      __gos_auto_switch
      test "$GOS_AUTO_BIN" = "$GOS_VERSIONS_DIR/go1.22.1/bin"; or exit 72
      printf "module example.com/outer\n\ngo 1.21\n" >"$argv[2]/go.mod"
      __gos_auto_switch
      test "$GOS_AUTO_BIN" = "$GOS_VERSIONS_DIR/go1.20.0/bin"; or exit 73
      rm -f "$argv[2]/go.mod"
      __gos_auto_switch
      test "$GOS_AUTO_BIN" = "$GOS_VERSIONS_DIR/go1.22.1/bin"; or exit 74
      printf "" >"$argv[4]"
      __gos_auto_switch
      test ! -s "$argv[4]"; or exit 75
    ' "${ws_hook_dir}/hook.fish" "$env_rank_dir" "$env_rank_work" "${ws_hook_dir}/hook-calls.log" \
    || fail "fish auto hook disagrees with the resolver under an explicit GOWORK (exit $?)"
else
  skip_assertion "fish explicit GOWORK rank check skipped: fish unavailable"
fi
pass "auto-switch hooks agree with the resolver under an explicit GOWORK"

# Auto-discovered unreadable go.work fails closed instead of silently falling
# back to child go.mod, while a closer .go-version still wins and doctor warns.
unreadable_dir="${case_dir}/unreadable-ws"
mkdir -p "${unreadable_dir}/ws/child"
printf '1.20.0\n' >"${unreadable_dir}/.go-version"
printf 'go 1.27\n\nuse ./child\n' >"${unreadable_dir}/ws/go.work"
printf 'module example.com/unreadable-child\n\ngo 1.25\n' >"${unreadable_dir}/ws/child/go.mod"
chmod 000 "${unreadable_dir}/ws/go.work"
if [ "$(id -u)" -eq 0 ] || [ -r "${unreadable_dir}/ws/go.work" ]; then
  chmod 644 "${unreadable_dir}/ws/go.work"
  skip_assertion "unreadable go.work fail-closed check skipped: chmod 000 not enforced"
else
  for check_dir in "${unreadable_dir}/ws/child" "${unreadable_dir}/ws"; do
    run_gos "$case_dir" bash "$script" use --print "$check_dir"
    assert_nonzero_status "$status" "unreadable go.work fails closed (${check_dir##*/})" "$output"
    assert_contains "$output" "could not read a Go version from ${unreadable_dir}/ws/go.work" "unreadable go.work names go.work"
  done

  pushd "${unreadable_dir}/ws/child" >/dev/null
  run_gos "$case_dir" bash "$script" doctor --json
  assert_status 0 "$status" "doctor with unreadable auto go.work" "$output"
  assert_contains "$output" '"name":"gowork","status":"warn"' "doctor warns on unreadable auto go.work"
  popd >/dev/null

  # Closer .go-version still wins over unreadable go.work.
  printf '1.25.4\n' >"${unreadable_dir}/ws/child/.go-version"
  run_gos "$case_dir" bash "$script" use --print --json "${unreadable_dir}/ws/child"
  assert_status 0 "$status" "closer .go-version wins over unreadable go.work" "$output"
  assert_contains "$output" '"version":"go1.25.4"' "closer .go-version version"
  chmod 644 "${unreadable_dir}/ws/go.work"
  pass "auto-discovered unreadable go.work fails closed and warns in doctor"
fi

# go.work with a commented/invalid `go // todo` line alongside go.mod: the
# auto-switch hook must still snapshot go.mod and invalidate when go.mod edits.
bad_gw_dir="${test_root}/bad-gowork-hook-check"
mkdir -p "$bad_gw_dir"
printf 'go // todo\n' >"${bad_gw_dir}/go.work"
printf 'module example.com/bad-gw\n\ngo 1.21\n' >"${bad_gw_dir}/go.mod"
cat >"${ws_hook_dir}/check-bad-gowork-hook.sh" <<'BAD_GOWORK_HOOK_CHECK'
set -eu
unset GOWORK
cd "$2"
source "$1"
case "$GOS_AUTO_BIN" in */go1.21.6/bin) ;; *) exit 61 ;; esac
printf 'module example.com/bad-gw\n\ngo 1.22.1\n' >go.mod
__gos_auto_switch
case "$GOS_AUTO_BIN" in */go1.22.1/bin) ;; *) exit 62 ;; esac
# A go line newer than the toolchain line selects the go line's version.
printf 'module example.com/bad-gw\n\ngo 1.21.6\ntoolchain go1.20.0\n' >go.mod
__gos_auto_switch
case "$GOS_AUTO_BIN" in */go1.21.6/bin) ;; *) exit 63 ;; esac
BAD_GOWORK_HOOK_CHECK

for hook_shell in bash zsh; do
  command -v "$hook_shell" >/dev/null 2>&1 || continue
  printf 'module example.com/bad-gw\n\ngo 1.21\n' >"${bad_gw_dir}/go.mod"
  : >"${ws_hook_dir}/hook-calls.log"
  PATH="${ws_hook_dir}/bin:${fake_bin}:${original_path}" \
    GOS_INSTALL_DIR="${case_dir}/go" GOS_VERSIONS_DIR="${ws_hook_dir}/versions" \
    "$hook_shell" "${ws_hook_dir}/check-bad-gowork-hook.sh" "${ws_hook_dir}/hook.sh" "$bad_gw_dir" \
    || fail "${hook_shell} auto hook failed to invalidate go.mod beside commented go.work"
  bad_gw_calls=$(grep -c '__project-version' "${ws_hook_dir}/hook-calls.log" || true)
  [ "$bad_gw_calls" -eq 3 ] || fail "${hook_shell} expected 3 hook spawns for commented go.work + go.mod edits, got ${bad_gw_calls}"
done
pass "auto-switch hook invalidates fallback go.mod alongside malformed go.work"

# Manifest-less directory does not spawn gos on repeated prompts.
manifestless_dir="${test_root}/manifestless-hook-check"
mkdir -p "$manifestless_dir"
cat >"${ws_hook_dir}/check-manifestless-hook.sh" <<'MANIFESTLESS_HOOK_CHECK'
set -eu
unset GOWORK
cd "$2"
source "$1"
__gos_auto_switch
__gos_auto_switch
__gos_auto_switch
[ -z "${GOS_AUTO_BIN:-}" ] || exit 71
MANIFESTLESS_HOOK_CHECK

for hook_shell in bash zsh; do
  command -v "$hook_shell" >/dev/null 2>&1 || continue
  : >"${ws_hook_dir}/hook-calls.log"
  PATH="${ws_hook_dir}/bin:${fake_bin}:${original_path}" \
    GOS_INSTALL_DIR="${case_dir}/go" GOS_VERSIONS_DIR="${ws_hook_dir}/versions" \
    "$hook_shell" "${ws_hook_dir}/check-manifestless-hook.sh" "${ws_hook_dir}/hook.sh" "$manifestless_dir" \
    || fail "${hook_shell} manifest-less auto hook check failed"
  manifestless_calls=$(grep -c '__project-version' "${ws_hook_dir}/hook-calls.log" || true)
  [ "$manifestless_calls" -eq 1 ] || fail "${hook_shell} manifest-less dir should spawn gos once (not on repeated prompts), got ${manifestless_calls}"
done
pass "auto-switch hook skips gos spawns on repeated prompts in a manifest-less directory"

# The hook keeps $? for the prompt without tripping errexit or ERR traps.
case_dir="${test_root}/env-auto-exit-status"
mkdir -p "${case_dir}/neutral" "${case_dir}/project" "${case_dir}/missing" "${case_dir}/versions/go1.21.6/bin" "${case_dir}/bin"
ln -s "$script" "${case_dir}/bin/gos"
printf '1.21.6\n' >"${case_dir}/project/.go-version"
printf '1.99.0\n' >"${case_dir}/missing/.go-version"
printf '#!/usr/bin/env bash\necho "go version go1.21.6 darwin/arm64"\n' >"${case_dir}/versions/go1.21.6/bin/go"
chmod +x "${case_dir}/versions/go1.21.6/bin/go"
run_gos "$case_dir" bash "$script" env --auto
assert_status 0 "$status" "env --auto for exit status" "$output"
printf '%s\n' "$output" >"${case_dir}/hook.sh"

PATH="${case_dir}/bin:${fake_bin}:${original_path}" \
  GOS_INSTALL_DIR="${case_dir}/go" \
  GOS_VERSIONS_DIR="${case_dir}/versions" \
  bash -c '
    set -u
    capture() { seen=$?; }
    PROMPT_COMMAND=capture
    source "$1"
    for dir in "$2" "$3" "$4"; do
      cd "$dir" || exit 90
      (exit 2)
      eval "$PROMPT_COMMAND" 2>/dev/null
      [ "$seen" -eq 2 ] || exit 11
    done
    [ "$GOS_AUTO_STATE" = missing ] || exit 12
  ' bash "${case_dir}/hook.sh" "${case_dir}/neutral" "${case_dir}/project" "${case_dir}/missing" \
  || fail "bash PROMPT_COMMAND did not see the previous exit status (exit $?)"

# Interactive shells, so that the prompt hooks really run.
for hook_shell in bash zsh; do
  if ! command -v "$hook_shell" >/dev/null 2>&1; then
    skip_assertion "${hook_shell} errexit auto-switch check skipped: ${hook_shell} unavailable"
    continue
  fi
  # +Z: with a terminal, zsh's line editor would read it instead of the pipe.
  hook_flags=(-f -i +Z)
  [ "$hook_shell" != bash ] || hook_flags=(--norc --noprofile -i)
  # shellcheck disable=SC2016 # The interactive shell expands these.
  hook_out="$(printf '%s\n' 'set -e' 'false && true' 'source "$HOOK"' 'false && true' 'echo survived' \
    'set +e' 'trap "echo trapped" ERR' 'false' 'false || cd "$PROJECT"' 'echo done' \
    | HOME="$case_dir" HOOK="${case_dir}/hook.sh" PROJECT="${case_dir}/project" \
      PATH="${case_dir}/bin:${fake_bin}:${original_path}" \
      GOS_INSTALL_DIR="${case_dir}/go" GOS_VERSIONS_DIR="${case_dir}/versions" \
      "$hook_shell" "${hook_flags[@]}" 2>/dev/null)" || true
  [ "$hook_out" = $'survived\ntrapped\ndone' ] \
    || fail "${hook_shell} auto-switch hook tripped errexit or an ERR trap: ${hook_out}"
done
pass "auto-switch hook preserves the exit status without tripping errexit or ERR traps"

# Manifests and directory names come from cloned repositories: their bytes must
# not drive the terminal, and a version gos rejects must not be used or skipped.
case_dir="${test_root}/hostile-project"
mkdir -p "$case_dir"
run_in() {
  local dir="$1"
  shift
  cd "$dir"
  run_gos "$case_dir" bash "$script" "$@"
  cd "$OLDPWD"
}
# Usage: assert_invalid_pin <dir> <manifest> <version as shown>
assert_invalid_pin() {
  local dir="$1" manifest="$2" shown="$3" args name
  for args in '' status 'status --json' 'use --print' 'use --print --json' 'run -- true' doctor __project-version; do
    name="gos ${args} in ${dir##*/}"
    # shellcheck disable=SC2086 # each entry is a list of arguments
    run_in "$dir" $args
    assert_terminal_safe "$output" "$name"
    [ ! -s "${case_dir}/urls.log" ] || fail "${name} must stay offline"
    case "$args" in
      use* | run*)
        assert_status 2 "$status" "$name" "$output"
        assert_contains "$output" "Error: invalid version format '${shown}' in ${manifest}." "$name"
        ;;
      __project-version)
        assert_status 0 "$status" "$name" "$output"
        [ -z "$output" ] || fail "${name} must print nothing: ${output}"
        ;;
      'status --json')
        assert_status 0 "$status" "$name" "$output"
        assert_contains "$output" '"project":null' "$name"
        ;;
      doctor)
        assert_contains "$output" "warn - project: project manifest ${manifest} has an unrecognized Go version '${shown}'" "$name"
        ;;
      *)
        assert_status 0 "$status" "$name" "$output"
        assert_contains "$output" "invalid ('${shown}' in ${manifest} is not a version gos accepts)" "$name"
        ;;
    esac
  done
}
# Usage: assert_invalid_manifest <case> <file> <contents> <version as shown>
assert_invalid_manifest() {
  local dir="${case_dir}/$1"
  mkdir -p "$dir"
  printf '%s' "$3" >"${dir}/$2"
  assert_invalid_pin "$dir" "${dir}/$2" "$4"
}
assert_invalid_manifest go-version-osc .go-version $'1.24.0\a\033]0;pwn\a\n' '1.24.0??]0;pwn?'
assert_invalid_manifest go-version-c1 .go-version $'1.24.3\302\2332J\n' '1.24.3?2J'
LC_ALL=C assert_invalid_manifest go-version-c1-c .go-version $'1.24.3\302\2332J\n' '1.24.3?2J'
assert_invalid_manifest go-version-path .go-version $'../evil\n' '../evil'
assert_invalid_manifest go-version-pipe .go-version $'1.24.3|/etc/forged\n' '1.24.3|/etc/forged'
# A cut version must stay invalid, and must not end inside a UTF-8 character.
digits=$(printf '%300s' '' | tr ' ' 1)
assert_invalid_manifest go-version-cut .go-version "1.${digits}x" "1.${digits:0:253}..."
LC_ALL=C assert_invalid_manifest go-version-cut-utf8 .go-version "1.24${digits//1/é}" '1.24...'
assert_invalid_manifest tool-versions .tool-versions $'golang 1.24\033[31mINJ\n' '1.24?[31mINJ'
assert_invalid_manifest go-mod go.mod $'module x\n\ngo 1.24\033[31mINJ\n' '1.24?[31mINJ'

# An invalid go.work must not fall back to a valid child go.mod or parent pin.
mkdir -p "${case_dir}/parent/work/child" "${case_dir}/parent/no-mod" "${case_dir}/elsewhere"
printf '1.21.6\n' >"${case_dir}/parent/.go-version"
printf 'module x\n\ngo 1.21.6\n' >"${case_dir}/parent/work/child/go.mod"
for payload in $'\033[31mINJ=?[31mINJ' '.3|x=.3|x'; do
  printf 'go 1.24%s\n' "${payload%=*}" >"${case_dir}/parent/work/go.work"
  assert_invalid_pin "${case_dir}/parent/work/child" "${case_dir}/parent/work/go.work" "1.24${payload#*=}"
  mv "${case_dir}/parent/work/go.work" "${case_dir}/elsewhere/go.work"
  for dir in work/child no-mod; do
    GOWORK="${case_dir}/elsewhere/go.work" \
      assert_invalid_pin "${case_dir}/parent/${dir}" "${case_dir}/elsewhere/go.work" "1.24${payload#*=}"
  done
done
pass "a manifest version gos does not accept is reported masked and never used"

# __project-version runs on every prompt, so a long pin must not stall the shell.
dir="${case_dir}/long"
mkdir -p "$dir"
for manifest in $'.go-version=1.2' $'.tool-versions=golang 1.2' $'go.mod=go 1.2'; do
  rm -f "${dir}/.go-version" "${dir}/.tool-versions"
  printf '%s%s\n' "${manifest#*=}" "$long_payload" >"${dir}/${manifest%%=*}"
  for args in __project-version '' status 'doctor --json' 'use --print' 'use --print --json' 'run -- true'; do
    # Every reader ends in the same code, so one of them is enough for the rest.
    [ "$args" = __project-version ] || [ "${manifest%%=*}" = go.mod ] || continue
    SECONDS=0
    # shellcheck disable=SC2086 # each entry is a list of arguments
    run_in "$dir" $args
    assert_fast "$SECONDS" "gos ${args} with a long ${manifest%%=*}"
    assert_terminal_safe "$output" "gos ${args} with a long ${manifest%%=*}"
  done
done
pass "a long manifest version does not slow gos or the auto-switch hook down"

# The macOS awk stops at an invalid byte in a UTF-8 locale and quotes the line.
dir="${case_dir}/latin1"
mkdir -p "$dir"
printf 'module x // caf\351 \033[31mINJ\n\ngo 1.24.3\n' >"${dir}/go.mod"
for locale in C en_US.UTF-8; do
  # The shell itself warns on stderr when the machine lacks the locale.
  LC_ALL="$locale" GOS_TEST_STDERR_FILE="${case_dir}/stderr" run_in "$dir" use --print
  assert_status 0 "$status" "use --print with an invalid byte in go.mod under ${locale}" "$output"
  assert_terminal_safe "$(<"${case_dir}/stderr")" "use --print with an invalid byte in go.mod under ${locale}"
  [ "$output" = go1.24.3 ] || fail "invalid byte in go.mod under ${locale}: $(printf '%s' "$output" | cat -v)"
done
pass "an invalid byte in go.mod does not hide its version or reach the terminal"

# Every message that names a path, with every payload in the directory name.
hostile_dir="${case_dir}/d"$'\033[31m_\302\2332J_\nFORGED|x'
shown_dir="${case_dir}/d?[31m_?2J_?FORGED|x"
mkdir -p "$hostile_dir"
for pin in none empty invalid valid; do
  case "$pin" in
    none)
      expected="found from ${shown_dir} upward"
      ;;
    empty)
      : >"${hostile_dir}/.go-version"
      expected="${shown_dir}/.go-version"
      ;;
    invalid)
      printf '../evil\n' >"${hostile_dir}/.go-version"
      expected="'../evil' in ${shown_dir}/.go-version"
      ;;
    valid)
      printf '1.24.3\n' >"${hostile_dir}/.go-version"
      expected="${shown_dir}/.go-version"
      ;;
  esac
  for args in '' status doctor 'use --print' use 'run -- true'; do
    name="gos ${args} in a hostile directory (${pin} pin)"
    # shellcheck disable=SC2086 # each entry is a list of arguments
    run_in "$hostile_dir" $args
    assert_terminal_safe "$output" "$name"
    case "${pin}:${args}" in
      none:doctor | 'valid:use --print') ;;
      invalid:doctor | empty:doctor) assert_contains "$output" "${shown_dir}/.go-version" "$name" ;;
      valid:use | valid:run*) assert_contains "$output" "Using Go 1.24.3 from ${expected}" "$name" ;;
      *) assert_contains "$output" "$expected" "$name" ;;
    esac
    case "${pin}:${args}" in
      empty: | empty:status) assert_contains "$output" "unreadable (no Go version could be read from ${expected})" "$name" ;;
    esac
  done
done
printf '1.20rc1\n' >"${hostile_dir}/.go-version"
run_in "$hostile_dir"
assert_terminal_safe "$output" 'bare gos in a hostile directory (active pin)'
assert_contains "$output" "Project: go1.20rc1 (${shown_dir}/.go-version)" 'bare gos in a hostile directory (active pin)'

# PATH can name a project directory too, for example through direnv.
mkdir -p "${hostile_dir}/bin"
cp "${fake_bin}/go" "${hostile_dir}/bin/go"
for args in '' status; do
  # shellcheck disable=SC2086 # each entry is a list of arguments
  run_gos "$case_dir" env PATH="${hostile_dir}/bin:${fake_bin}:${original_path}" bash "$script" $args
  assert_terminal_safe "$output" "gos ${args} with a hostile PATH directory"
  assert_contains "$output" "${shown_dir}/bin/go" "gos ${args} shows the Go path masked"
done

# The shell and awk name the file in their own errors, so those must not show.
for manifest in .go-version .tool-versions go.mod; do
  rm -f "${hostile_dir}/.go-version" "${hostile_dir}/.tool-versions"
  printf 'golang 1.24.3\n' >"${hostile_dir}/${manifest}"
  chmod 000 "${hostile_dir}/${manifest}"
  if [ -r "${hostile_dir}/${manifest}" ]; then
    skip_assertion "unreadable ${manifest} (this account can read any file)"
    continue
  fi
  for args in 'use --print' 'run -- true'; do
    # shellcheck disable=SC2086 # each entry is a list of arguments
    run_in "$hostile_dir" $args
    assert_status 1 "$status" "gos ${args} with an unreadable ${manifest}" "$output"
    [ "$output" = "Error: could not read a Go version from ${shown_dir}/${manifest} (permission denied)." ] \
      || fail "gos ${args} with an unreadable ${manifest}: $(printf '%s' "$output" | cat -v)"
  done
  run_in "$hostile_dir" doctor
  assert_contains "$output" "from ${shown_dir}/${manifest} (permission denied)" "doctor with an unreadable ${manifest}"
  assert_contains "$output" "Make ${shown_dir}/${manifest} readable." "doctor with an unreadable ${manifest}"
done
pass "a directory name cannot drive the terminal or forge output lines"

# Ordinary files and names keep working and print unchanged in any locale.
plain_dir="${case_dir}/"$'caf\303\251 \360\237\230\200 a\342\200\214b'
mkdir -p "$plain_dir"
for manifest in $'.go-version=1.24.3\r\n' $'.go-version=go1.24.3\n' $'.go-version=gogo1.24.3\n' \
  $'.tool-versions=nodejs\t24.0.0\033[31m\r\ngolang\t1.24.3\r\n'; do
  rm -f "${plain_dir}/.go-version" "${plain_dir}/.tool-versions"
  printf '%s' "${manifest#*=}" >"${plain_dir}/${manifest%%=*}"
  run_in "$plain_dir" use --print
  assert_status 0 "$status" "use --print with an ordinary ${manifest%%=*}" "$output"
  [ "$output" = go1.24.3 ] || fail "an ordinary ${manifest%%=*} changed: $(printf '%s' "$output" | cat -v)"
done
for locale in C en_US.UTF-8; do
  for args in '' status doctor; do
    # shellcheck disable=SC2086 # each entry is a list of arguments
    LC_ALL="$locale" run_in "$plain_dir" $args
    assert_contains "$output" "${plain_dir}/.tool-versions" "gos ${args} shows a UTF-8 path unchanged under ${locale}"
  done
done
pass "ordinary manifests and UTF-8 paths are unaffected by masking"

# GOS_AUTO_SWITCH=0 pauses the auto-switch hook, strips any previously injected
# version bin once, and resumes on unset or GOS_AUTO_SWITCH=1.
case_dir="${test_root}/auto-switch-opt-out"
mkdir -p "${case_dir}/project" "${case_dir}/missing" "${case_dir}/neutral" \
  "${case_dir}/versions/go1.21.6/bin" "${case_dir}/bin" "${case_dir}/count-bin"
printf '1.21.6\n' >"${case_dir}/project/.go-version"
printf '1.99.0\n' >"${case_dir}/missing/.go-version"
cat >"${case_dir}/versions/go1.21.6/bin/go" <<'OPT_OUT_GO'
#!/usr/bin/env bash
echo "go version go1.21.6 darwin/arm64"
OPT_OUT_GO
chmod +x "${case_dir}/versions/go1.21.6/bin/go"
ln -s "$script" "${case_dir}/bin/gos"
cat >"${case_dir}/count-bin/gos" <<COUNT_GOS
#!/usr/bin/env bash
printf 'call\n' >>"${case_dir}/gos-calls"
exec bash "${script}" "\$@"
COUNT_GOS
chmod +x "${case_dir}/count-bin/gos"
run_gos "$case_dir" bash "$script" env --auto
assert_status 0 "$status" "env --auto for opt-out" "$output"
printf '%s\n' "$output" >"${case_dir}/hook.sh"

for hook_shell in bash zsh; do
  if ! command -v "$hook_shell" >/dev/null 2>&1; then
    skip_assertion "${hook_shell} auto-switch opt-out checks skipped: ${hook_shell} unavailable"
    continue
  fi
  hook_flags=(-c)
  [ "$hook_shell" != zsh ] || hook_flags=(-fc)

  # a. Paused before sourcing: PATH unchanged, no hint and no gos call in any dir.
  rm -f "${case_dir}/gos-calls"
  # shellcheck disable=SC2016 # Expanded inside the child shell.
  opt_out_err=$(
    PATH="${case_dir}/count-bin:${fake_bin}:${original_path}" \
      GOS_INSTALL_DIR="${case_dir}/go" \
      GOS_VERSIONS_DIR="${case_dir}/versions" \
      GOS_AUTO_SWITCH=0 \
      "$hook_shell" "${hook_flags[@]}" '
        set -eu
        source "$1"
        before_path="$PATH"
        for d in "$2" "$3" "$4"; do
          cd "$d"
          __gos_auto_switch
          [ "$PATH" = "$before_path" ] || exit 11
          [ "${GOS_AUTO_STATE:-}" = "paused" ] || exit 12
        done
      ' "$hook_shell" "${case_dir}/hook.sh" "${case_dir}/project" "${case_dir}/missing" "${case_dir}/neutral" 2>&1
  ) || fail "${hook_shell} paused before entering project/missing failed (exit $?): ${opt_out_err}"
  [ -z "$opt_out_err" ] || fail "${hook_shell} paused hook wrote to stderr: ${opt_out_err}"
  [ ! -s "${case_dir}/gos-calls" ] \
    || fail "${hook_shell} paused hook invoked gos: $(cat "${case_dir}/gos-calls")"

  # b & c. Pause while switched strips injected dir and preserves user PATH edits;
  # unset GOS_AUTO_SWITCH and GOS_AUTO_SWITCH=1 both resume in the same directory.
  # shellcheck disable=SC2016 # Expanded inside the child shell.
  PATH="${case_dir}/bin:${fake_bin}:${original_path}" \
    GOS_INSTALL_DIR="${case_dir}/go" \
    GOS_VERSIONS_DIR="${case_dir}/versions" \
    "$hook_shell" "${hook_flags[@]}" '
      set -eu
      source "$1"
      cd "$2"
      __gos_auto_switch
      [ "${GOS_AUTO_BIN:-}" = "$3" ] || exit 21
      export PATH="/custom/venv/bin:$PATH"
      GOS_AUTO_SWITCH=0
      __gos_auto_switch
      case ":$PATH:" in *":$3:"*) exit 22 ;; esac
      case ":$PATH:" in *":/custom/venv/bin:"*) ;; *) exit 23 ;; esac
      [ -z "${GOS_AUTO_BIN+x}" ] || exit 24
      [ -z "${GOS_AUTO_PWD+x}" ] || exit 25
      [ "${GOS_AUTO_STATE:-}" = "paused" ] || exit 26
      unset GOS_AUTO_SWITCH
      __gos_auto_switch
      [ "${GOS_AUTO_BIN:-}" = "$3" ] || exit 27
      [ "${GOS_AUTO_STATE:-}" = "switched" ] || exit 28
      GOS_AUTO_SWITCH=0
      __gos_auto_switch
      [ "${GOS_AUTO_STATE:-}" = "paused" ] || exit 29
      GOS_AUTO_SWITCH=1
      __gos_auto_switch
      [ "${GOS_AUTO_BIN:-}" = "$3" ] || exit 30
      [ "${GOS_AUTO_STATE:-}" = "switched" ] || exit 31
    ' "$hook_shell" "${case_dir}/hook.sh" "${case_dir}/project" "${case_dir}/versions/go1.21.6/bin" \
    || fail "${hook_shell} pause/resume cycle failed (exit $?)"

done

# Fish opt-out: a, b, and c.
run_gos "$case_dir" bash "$script" env --auto --fish
assert_status 0 "$status" "env --auto --fish for opt-out" "$output"
assert_contains "$output" 'GOS_AUTO_SWITCH' "env auto fish checks GOS_AUTO_SWITCH"
assert_contains "$output" '__gos_auto_unswitch' "env auto fish defines __gos_auto_unswitch"
if command -v fish >/dev/null 2>&1; then
  fish_opt_out="${case_dir}/hook.fish"
  printf '%s\n' "$output" >"$fish_opt_out"
  fish --no-config --no-execute "$fish_opt_out" \
    || fail "env --auto --fish opt-out output is not valid fish syntax"
  # shellcheck disable=SC2016 # Fish expands $argv/$PATH/$GOS_AUTO_*, not Bash.
  fish_opt_err=$(
    PATH="${case_dir}/bin:${fake_bin}:${original_path}" \
      GOS_INSTALL_DIR="${case_dir}/go" \
      GOS_VERSIONS_DIR="${case_dir}/versions" \
      fish --no-config -c '
        source "$argv[1]"
        set -l before_path (string join : -- $PATH)
        set -gx GOS_AUTO_SWITCH 0
        cd "$argv[2]"
        __gos_auto_switch
        test (string join : -- $PATH) = "$before_path"; or exit 61
        test "$GOS_AUTO_STATE" = paused; or exit 62
        cd "$argv[3]"
        __gos_auto_switch
        test (string join : -- $PATH) = "$before_path"; or exit 63
        test "$GOS_AUTO_STATE" = paused; or exit 64
        set -e GOS_AUTO_SWITCH
        cd "$argv[2]"
        __gos_auto_switch
        test "$GOS_AUTO_BIN" = "$argv[4]"; or exit 65
        set -gx PATH /custom/venv/bin $PATH
        set -gx GOS_AUTO_SWITCH 0
        __gos_auto_switch
        not contains -- "$argv[4]" $PATH; or exit 66
        contains -- /custom/venv/bin $PATH; or exit 67
        not set -q GOS_AUTO_BIN; or exit 68
        not set -q GOS_AUTO_PWD; or exit 69
        test "$GOS_AUTO_STATE" = paused; or exit 70
        set -e GOS_AUTO_SWITCH
        __gos_auto_switch
        test "$GOS_AUTO_BIN" = "$argv[4]"; or exit 71
        set -gx GOS_AUTO_SWITCH 0
        __gos_auto_switch
        test "$GOS_AUTO_STATE" = paused; or exit 72
        set -gx GOS_AUTO_SWITCH 1
        __gos_auto_switch
        test "$GOS_AUTO_BIN" = "$argv[4]"; or exit 73
      ' "$fish_opt_out" "${case_dir}/project" "${case_dir}/missing" \
      "${case_dir}/versions/go1.21.6/bin" 2>&1
  ) || fail "fish env --auto opt-out failed (exit $?): ${fish_opt_err}"
  [ -z "$fish_opt_err" ] || fail "fish paused hook wrote to stderr: ${fish_opt_err}"
else
  skip_assertion "env --auto --fish opt-out check skipped: fish unavailable"
fi
pass "GOS_AUTO_SWITCH=0 pauses the auto-switch hook and resumes cleanly"

# SemVer pre-releases in .go-version, .tool-versions, pin, and use.
case_dir="${test_root}/semver-prerelease-project"
semver_versions="${case_dir}/versions"
mkdir -p "${semver_versions}/go1.22rc1/bin"
printf '#!/usr/bin/env bash\necho "go version go1.22rc1 darwin/arm64"\n' >"${semver_versions}/go1.22rc1/bin/go"
chmod +x "${semver_versions}/go1.22rc1/bin/go"

semver_idx=0
for spec in \
  ".go-version|1.22.0-rc.1" \
  ".tool-versions|golang go1.22.0-rc.1"; do
  semver_idx=$((semver_idx + 1))
  manifest="${spec%%|*}"
  content="${spec#*|}"
  proj="${case_dir}/proj-${semver_idx}"
  mkdir -p "$proj"
  printf '%s\n' "$content" >"${proj}/${manifest}"

  run_in "$proj" use --print
  assert_status 0 "$status" "use --print for ${manifest} (${content})" "$output"
  [ "$output" = "go1.22rc1" ] || fail "use --print for ${manifest} (${content}): got '${output}'"

  run_in "$proj" use --print --json
  assert_status 0 "$status" "use --print --json for ${manifest} (${content})" "$output"
  assert_contains "$output" '"version":"go1.22rc1"' "use --print --json canonical version (${manifest})"

  run_in "$proj" __project-version
  assert_status 0 "$status" "__project-version for ${manifest} (${content})" "$output"
  [ "$output" = "1.22rc1" ] || fail "__project-version for ${manifest} (${content}): got '${output}'"

  run_in "$proj" status --json
  assert_status 0 "$status" "status --json for ${manifest} (${content})" "$output"
  assert_contains "$output" '"version":"go1.22rc1"' "status --json canonical project version (${manifest})"

  GOS_TEST_VERSIONS_DIR="$semver_versions" run_in "$proj" run -- go version
  assert_status 0 "$status" "run -- for ${manifest} (${content})" "$output"
  assert_contains "$output" "go version go1.22rc1 darwin/arm64" "run -- runs canonical go1.22rc1 (${manifest})"
done

run_in "${case_dir}/proj-1" doctor
assert_contains "$output" "project requests go1.22rc1" "doctor accepts .go-version 1.22.0-rc.1"

pin_dir="${case_dir}/pin-semver"
mkdir -p "$pin_dir"
run_in "$pin_dir" pin 1.22.0-rc.1
assert_status 0 "$status" "pin 1.22.0-rc.1" "$output"
[ "$(cat "${pin_dir}/.go-version")" = "1.22rc1" ] || fail "pin 1.22.0-rc.1 wrote '$(cat "${pin_dir}/.go-version")'"

run_in "$pin_dir" use --print 1.22.0-rc.1
assert_status 2 "$status" "use --print rejects explicit SemVer pre-release" "$output"
assert_contains "$output" "resolves a project directory, not an explicit version" "use --print explicit SemVer message"

for bad_pre in 1.22.1-rc.1 1.22.0-alpha.1 1.22.0-RC.1; do
  run_in "$pin_dir" use "$bad_pre"
  assert_status 2 "$status" "use rejects ${bad_pre} with exit 2" "$output"
  assert_contains "$output" "'${bad_pre}'" "use error names ${bad_pre}"
  run_in "$pin_dir" use --print "$bad_pre"
  assert_status 2 "$status" "use --print rejects ${bad_pre} with exit 2" "$output"
  assert_contains "$output" "'${bad_pre}'" "use --print error names ${bad_pre}"
done

# Guards: existing directory named like a SemVer pre-release, go.mod/go.work
# syntax, missing paths, and double-go prefix in run.
dir_named_pre="${case_dir}/dir-named-pre"
mkdir -p "${dir_named_pre}/1.22.0-rc.1"
printf '1.21.6\n' >"${dir_named_pre}/1.22.0-rc.1/.go-version"
run_in "$dir_named_pre" use --print 1.22.0-rc.1
assert_status 0 "$status" "existing directory 1.22.0-rc.1 still resolves as directory" "$output"
[ "$output" = "go1.21.6" ] || fail "existing directory 1.22.0-rc.1 resolved to '${output}'"

for modfile in go.mod go.work; do
  mod_dir="${case_dir}/mod-${modfile}"
  mkdir -p "$mod_dir"
  if [ "$modfile" = "go.mod" ]; then
    printf 'module example.com/app\n\ngo 1.22.0-rc.1\n' >"${mod_dir}/${modfile}"
  else
    printf 'go 1.22.0-rc.1\n' >"${mod_dir}/${modfile}"
  fi
  run_in "$mod_dir" use --print
  assert_status 2 "$status" "${modfile} still rejects SemVer pre-release" "$output"
done

for missing_path in nosuchdir 1.26-app/sub 1.26-app; do
  run_in "$pin_dir" use "$missing_path"
  assert_status 1 "$status" "use missing path ${missing_path} exits 1" "$output"
  assert_contains "$output" "no .go-version, .tool-versions, go.work, or go.mod found" "use missing path ${missing_path} message"
done

GOS_TEST_VERSIONS_DIR="$semver_versions" run_in "$pin_dir" run gogo1.21.6 go version
assert_status 2 "$status" "run gogo1.21.6 exits 2" "$output"
assert_contains "$output" "invalid version format 'go1.21.6'" "run strips only one leading go"
pass "SemVer pre-releases work in project files, pin, and use while keeping existing guards"

# `gos env --direnv` emits a self-contained use_gos() helper for direnvrc / lib.
case_dir="${test_root}/env-direnv"
mkdir -p \
  "${case_dir}/bin" \
  "${case_dir}/versions/go1.21.6/bin" \
  "${case_dir}/versions/go1.24.2/bin" \
  "${case_dir}/versions/go1.24.5/bin" \
  "${case_dir}/proj-exact" \
  "${case_dir}/proj-minor" \
  "${case_dir}/proj-missing" \
  "${case_dir}/proj-empty" \
  "${case_dir}/parent-ws/child" \
  "${case_dir}/external"
for fixture_version in 1.21.6 1.24.2 1.24.5; do
  printf '#!/usr/bin/env bash\necho "go version go%s darwin/arm64"\n' "$fixture_version" \
    >"${case_dir}/versions/go${fixture_version}/bin/go"
  chmod +x "${case_dir}/versions/go${fixture_version}/bin/go"
done
ln -s "$script" "${case_dir}/bin/gos"
printf '1.21.6\n' >"${case_dir}/proj-exact/.go-version"
printf 'module example.com/minor\n\ngo 1.24\n' >"${case_dir}/proj-minor/go.mod"
printf '1.99.0\n' >"${case_dir}/proj-missing/.go-version"
printf '1.21.6\n' >"${case_dir}/parent-ws/.go-version"
printf 'module example.com/child\n\ngo 1.21.6\n' >"${case_dir}/parent-ws/child/go.mod"
printf 'go 1.24.5\n' >"${case_dir}/external/custom.work"

run_gos "$case_dir" bash "$script" env --direnv
assert_status 0 "$status" "env --direnv exits 0" "$output"
assert_contains "$output" "use_gos()" "env --direnv defines use_gos"
assert_not_contains "$output" "export PATH=" "env --direnv must not emit global export PATH"
[ ! -s "${case_dir}/urls.log" ] || fail "env --direnv must be offline"
[ ! -e "${case_dir}/go" ] || fail "env --direnv must not create or mutate GOS_INSTALL_DIR"

direnv_snippet="${case_dir}/gos-direnv.sh"
printf '%s\n' "$output" >"$direnv_snippet"
bash -n "$direnv_snippet" || fail "env --direnv output failed bash -n"
if command -v shellcheck >/dev/null 2>&1; then
  shellcheck "$direnv_snippet" || fail "env --direnv output failed default shellcheck"
  shellcheck -s bash "$direnv_snippet" || fail "env --direnv output failed shellcheck -s bash"
else
  skip_assertion "env --direnv shellcheck skipped: shellcheck unavailable"
fi

# Sourcing the snippet must only define use_gos without executing anything.
source_only_log="${case_dir}/source-only.log"
: >"$source_only_log"
bash -c '
  set -euo pipefail
  watch_file() { printf "watch:%s\n" "$1" >>"$2"; }
  PATH_add() { printf "path:%s\n" "$1" >>"$2"; }
  source "$1"
  declare -F use_gos >/dev/null
' bash "$direnv_snippet" "$source_only_log" \
  || fail "sourcing env --direnv snippet failed"
[ ! -s "$source_only_log" ] || fail "env --direnv must not invoke use_gos at top level: $(cat "$source_only_log")"

# Reject mutually exclusive flags in every argument order, including leading --json.
for bad_combo in \
  "env --direnv --fish" \
  "env --fish --direnv" \
  "env --direnv --auto" \
  "env --auto --direnv" \
  "env --direnv --fish --auto"; do
  # shellcheck disable=SC2086 # intentional word splitting for CLI args
  run_gos "$case_dir" bash "$script" $bad_combo
  assert_status 2 "$status" "${bad_combo} rejected with usage exit 2" "$output"
done

for bad_json_combo in "env --direnv --json" "--json env --direnv"; do
  # shellcheck disable=SC2086 # intentional word splitting for CLI args
  GOS_TEST_STDERR_FILE="${case_dir}/direnv-json.err" run_gos "$case_dir" bash "$script" $bad_json_combo
  assert_status 2 "$status" "${bad_json_combo} rejected with usage exit 2" "$output"
  assert_json "$output" "${bad_json_combo} stdout JSON error"
  assert_contains "$output" '"code":"usage"' "${bad_json_combo} reports usage error code"
done
pass "env --direnv emits a valid standalone helper and rejects incompatible flags"

run_use_gos_case() {
  local work_dir="$1" log_prefix="$2" use_args="${3:-}"
  shift 3
  : >"${log_prefix}.watch"
  : >"${log_prefix}.path"
  : >"${log_prefix}.err"
  set +e
  env "$@" \
    bash -c '
      set -euo pipefail
      watch_log="$1"
      path_log="$2"
      work_dir="$3"
      snippet="$4"
      use_args="$5"
      watch_file() { printf "%s\n" "$1" >>"$watch_log"; }
      PATH_add() { printf "%s\n" "$1" >>"$path_log"; }
      source "$snippet"
      cd "$work_dir"
      if [ -n "$use_args" ]; then
        # shellcheck disable=SC2086
        use_gos $use_args
      else
        use_gos
      fi
    ' bash "${log_prefix}.watch" "${log_prefix}.path" "$work_dir" "$direnv_snippet" "$use_args" \
    2>"${log_prefix}.err"
  status=$?
  set -e
}

# Exact installed version: watches all 4 manifests, calls PATH_add, stays offline.
run_use_gos_case "${case_dir}/proj-exact" "${case_dir}/exact" "" \
  -u GOS_HOME -u GOWORK \
  PATH="${case_dir}/bin:${fake_bin}:${original_path}" \
  GOS_INSTALL_DIR="${case_dir}/go" \
  GOS_VERSIONS_DIR="${case_dir}/versions" \
  GOS_TEST_URL_LOG="${case_dir}/urls.log"
assert_status 0 "$status" "use_gos exact version" "$(cat "${case_dir}/exact.err")"
[ "$(cat "${case_dir}/exact.path")" = "${case_dir}/versions/go1.21.6/bin" ] \
  || fail "use_gos exact PATH_add mismatch: $(cat "${case_dir}/exact.path")"
[ ! -s "${case_dir}/exact.err" ] || fail "use_gos exact unexpected stderr: $(cat "${case_dir}/exact.err")"
[ "$(cat "${case_dir}/exact.watch")" = "$(printf '.go-version\n.tool-versions\ngo.work\ngo.mod\n%s' "${case_dir}/versions")" ] \
  || fail "use_gos exact watched unexpected files: $(cat "${case_dir}/exact.watch")"
[ ! -s "${case_dir}/urls.log" ] || fail "use_gos exact must stay offline"
[ ! -e "${case_dir}/go" ] || fail "use_gos exact must not touch GOS_INSTALL_DIR"

# Bare minor resolution selects newest installed patch offline.
run_use_gos_case "${case_dir}/proj-minor" "${case_dir}/minor" "" \
  -u GOS_HOME -u GOWORK \
  PATH="${case_dir}/bin:${fake_bin}:${original_path}" \
  GOS_INSTALL_DIR="${case_dir}/go" \
  GOS_VERSIONS_DIR="${case_dir}/versions" \
  GOS_TEST_URL_LOG="${case_dir}/urls.log"
assert_status 0 "$status" "use_gos bare minor" "$(cat "${case_dir}/minor.err")"
[ "$(cat "${case_dir}/minor.path")" = "${case_dir}/versions/go1.24.5/bin" ] \
  || fail "use_gos bare minor PATH_add mismatch: $(cat "${case_dir}/minor.path")"
[ ! -s "${case_dir}/minor.err" ] || fail "use_gos bare minor unexpected stderr: $(cat "${case_dir}/minor.err")"

# Missing version prints a single hint, returns 0, does not call PATH_add, still watches manifests.
run_use_gos_case "${case_dir}/proj-missing" "${case_dir}/missing" "" \
  -u GOS_HOME -u GOWORK \
  PATH="${case_dir}/bin:${fake_bin}:${original_path}" \
  GOS_INSTALL_DIR="${case_dir}/go" \
  GOS_VERSIONS_DIR="${case_dir}/versions"
assert_status 0 "$status" "use_gos missing version" "$(cat "${case_dir}/missing.err")"
[ ! -s "${case_dir}/missing.path" ] || fail "use_gos missing should not call PATH_add"
[ "$(cat "${case_dir}/missing.err")" = "gos: go1.99.0 is not installed; run: gos use" ] \
  || fail "use_gos missing hint mismatch: $(cat "${case_dir}/missing.err")"
[ "$(cat "${case_dir}/missing.watch")" = "$(printf '.go-version\n.tool-versions\ngo.work\ngo.mod\n%s' "${case_dir}/versions")" ] \
  || fail "use_gos missing must still watch all 4 manifests and versions dir"

# No manifest: silent return 0, no PATH_add, still watches all 4 manifests.
run_use_gos_case "${case_dir}/proj-empty" "${case_dir}/empty" "" \
  -u GOS_HOME -u GOWORK \
  PATH="${case_dir}/bin:${fake_bin}:${original_path}" \
  GOS_INSTALL_DIR="${case_dir}/go" \
  GOS_VERSIONS_DIR="${case_dir}/versions"
assert_status 0 "$status" "use_gos without manifest" "$(cat "${case_dir}/empty.err")"
[ ! -s "${case_dir}/empty.path" ] || fail "use_gos without manifest should not call PATH_add"
[ ! -s "${case_dir}/empty.err" ] || fail "use_gos without manifest should be silent: $(cat "${case_dir}/empty.err")"
[ "$(cat "${case_dir}/empty.watch")" = "$(printf '.go-version\n.tool-versions\ngo.work\ngo.mod\n%s' "${case_dir}/versions")" ] \
  || fail "use_gos without manifest must watch all 4 manifests and versions dir"

# GOS_HOME derivation (with trailing slashes) when GOS_VERSIONS_DIR is unset.
mkdir -p "${case_dir}/home-root/versions/go1.21.6/bin"
cp "${case_dir}/versions/go1.21.6/bin/go" "${case_dir}/home-root/versions/go1.21.6/bin/go"
run_use_gos_case "${case_dir}/proj-exact" "${case_dir}/goshome" "" \
  -u GOS_VERSIONS_DIR -u GOS_INSTALL_DIR -u GOWORK \
  PATH="${case_dir}/bin:${fake_bin}:${original_path}" \
  GOS_HOME="${case_dir}/home-root///"
assert_status 0 "$status" "use_gos with GOS_HOME" "$(cat "${case_dir}/goshome.err")"
[ "$(cat "${case_dir}/goshome.path")" = "${case_dir}/home-root/versions/go1.21.6/bin" ] \
  || fail "use_gos GOS_HOME PATH_add mismatch: $(cat "${case_dir}/goshome.path")"

# Explicit empty GOS_VERSIONS_DIR disables side-by-side even if GOS_HOME is set.
run_use_gos_case "${case_dir}/proj-exact" "${case_dir}/empty-vdir" "" \
  -u GOWORK \
  PATH="${case_dir}/bin:${fake_bin}:${original_path}" \
  GOS_HOME="${case_dir}/home-root" \
  GOS_VERSIONS_DIR=""
assert_status 0 "$status" "use_gos explicit empty GOS_VERSIONS_DIR" "$(cat "${case_dir}/empty-vdir.err")"
[ ! -s "${case_dir}/empty-vdir.path" ] || fail "use_gos explicit empty GOS_VERSIONS_DIR should not call PATH_add"
assert_contains "$(cat "${case_dir}/empty-vdir.err")" "gos: set GOS_HOME or GOS_VERSIONS_DIR for per-project switching" \
  "use_gos explicit empty GOS_VERSIONS_DIR hint"

# Flat mode (both GOS_VERSIONS_DIR and GOS_HOME unset) prints hint and returns 0.
run_use_gos_case "${case_dir}/proj-exact" "${case_dir}/flat" "" \
  -u GOS_VERSIONS_DIR -u GOS_HOME -u GOWORK \
  PATH="${case_dir}/bin:${fake_bin}:${original_path}" \
  GOS_INSTALL_DIR="${case_dir}/go"
assert_status 0 "$status" "use_gos flat mode" "$(cat "${case_dir}/flat.err")"
[ ! -s "${case_dir}/flat.path" ] || fail "use_gos flat mode should not call PATH_add"
assert_contains "$(cat "${case_dir}/flat.err")" "gos: set GOS_HOME or GOS_VERSIONS_DIR for per-project switching" \
  "use_gos flat mode hint"

# Explicit GOWORK + find_up stub watches ancestor manifest and GOWORK without duplicating $PWD.
: >"${case_dir}/findup.watch"
: >"${case_dir}/findup.path"
: >"${case_dir}/findup.err"
env -u GOS_HOME \
  PATH="${case_dir}/bin:${fake_bin}:${original_path}" \
  GOS_INSTALL_DIR="${case_dir}/go" \
  GOS_VERSIONS_DIR="${case_dir}/versions" \
  GOWORK="${case_dir}/external/custom.work" \
  bash -c '
    set -euo pipefail
    watch_log="$1"
    path_log="$2"
    work_dir="$3"
    snippet="$4"
    watch_file() { printf "%s\n" "$1" >>"$watch_log"; }
    PATH_add() { printf "%s\n" "$1" >>"$path_log"; }
    find_up() {
      local d="$PWD"
      while true; do
        if [ -e "${d%/}/$1" ]; then
          printf "%s\n" "${d%/}/$1"
          return 0
        fi
        [ "$d" = "/" ] && return 1
        d="${d%/*}"
        [ -n "$d" ] || d="/"
      done
    }
    source "$snippet"
    cd "$work_dir"
    use_gos
  ' bash "${case_dir}/findup.watch" "${case_dir}/findup.path" "${case_dir}/parent-ws/child" "$direnv_snippet" \
  2>"${case_dir}/findup.err" \
  || fail "use_gos with find_up and GOWORK failed: $(cat "${case_dir}/findup.err")"
assert_file_contains "${case_dir}/findup.watch" "${case_dir}/parent-ws/.go-version"
assert_file_not_contains "${case_dir}/findup.watch" "${case_dir}/parent-ws/child/go.mod"
assert_file_contains "${case_dir}/findup.watch" "${case_dir}/external/custom.work"
[ "$(cat "${case_dir}/findup.path")" = "${case_dir}/versions/go1.24.5/bin" ] \
  || fail "use_gos with GOWORK PATH_add mismatch: $(cat "${case_dir}/findup.path")"
assert_file_contains "${case_dir}/findup.watch" "${case_dir}/versions"

# Unexported GOS_VERSIONS_DIR still resolves bare minors via gos __project-version.
: >"${case_dir}/unexported.path"
: >"${case_dir}/unexported.err"
env -u GOS_HOME -u GOS_VERSIONS_DIR -u GOWORK \
  PATH="${case_dir}/bin:${fake_bin}:${original_path}" \
  GOS_INSTALL_DIR="${case_dir}/go" \
  bash -c '
    set -euo pipefail
    path_log="$1"
    work_dir="$2"
    snippet="$3"
    vdir="$4"
    watch_file() { :; }
    PATH_add() { printf "%s\n" "$1" >>"$path_log"; }
    source "$snippet"
    GOS_VERSIONS_DIR="$vdir"
    cd "$work_dir"
    use_gos
  ' bash "${case_dir}/unexported.path" "${case_dir}/proj-minor" "$direnv_snippet" "${case_dir}/versions" \
  2>"${case_dir}/unexported.err" \
  || fail "use_gos with unexported GOS_VERSIONS_DIR failed: $(cat "${case_dir}/unexported.err")"
[ "$(cat "${case_dir}/unexported.path")" = "${case_dir}/versions/go1.24.5/bin" ] \
  || fail "use_gos unexported GOS_VERSIONS_DIR PATH_add mismatch: $(cat "${case_dir}/unexported.path")"

# Ancestor .tool-versions with go is watched even when child .tool-versions has no go entry.
mkdir -p "${case_dir}/tv-parent/app"
printf 'go 1.24.5\n' >"${case_dir}/tv-parent/.tool-versions"
printf 'nodejs 20.0.0\n' >"${case_dir}/tv-parent/app/.tool-versions"
: >"${case_dir}/tv.watch"
: >"${case_dir}/tv.path"
: >"${case_dir}/tv.err"
env -u GOS_HOME -u GOWORK \
  PATH="${case_dir}/bin:${fake_bin}:${original_path}" \
  GOS_INSTALL_DIR="${case_dir}/go" \
  GOS_VERSIONS_DIR="${case_dir}/versions" \
  bash -c '
    set -euo pipefail
    watch_log="$1"
    path_log="$2"
    work_dir="$3"
    snippet="$4"
    watch_file() { printf "%s\n" "$1" >>"$watch_log"; }
    PATH_add() { printf "%s\n" "$1" >>"$path_log"; }
    find_up() { return 1; }
    source "$snippet"
    cd "$work_dir"
    use_gos
  ' bash "${case_dir}/tv.watch" "${case_dir}/tv.path" "${case_dir}/tv-parent/app" "$direnv_snippet" \
  2>"${case_dir}/tv.err" \
  || fail "use_gos nested .tool-versions failed: $(cat "${case_dir}/tv.err")"
assert_file_contains "${case_dir}/tv.watch" "${case_dir}/tv-parent/.tool-versions"
[ "$(cat "${case_dir}/tv.path")" = "${case_dir}/versions/go1.24.5/bin" ] \
  || fail "use_gos nested .tool-versions PATH_add mismatch: $(cat "${case_dir}/tv.path")"

# Missing gos on PATH prints a clear hint and returns 0.
run_use_gos_case "${case_dir}/proj-exact" "${case_dir}/nogos" "" \
  -u GOS_HOME -u GOWORK \
  PATH="${tools_bin}" \
  GOS_VERSIONS_DIR="${case_dir}/versions"
assert_status 0 "$status" "use_gos without gos on PATH" "$(cat "${case_dir}/nogos.err")"
[ ! -s "${case_dir}/nogos.path" ] || fail "use_gos without gos should not call PATH_add"
[ "$(cat "${case_dir}/nogos.err")" = "gos: command not found" ] \
  || fail "use_gos missing gos message mismatch: $(cat "${case_dir}/nogos.err")"

# Hostile GOS_VERSIONS_DIR preserves exact path with zero command injection.
hostile_versions="${case_dir}/dir space/it's \$x;touch ${case_dir}/direnv-pwned;v"
mkdir -p "${hostile_versions}/go1.21.6/bin"
cp "${case_dir}/versions/go1.21.6/bin/go" "${hostile_versions}/go1.21.6/bin/go"
rm -f "${case_dir}/direnv-pwned"
: >"${case_dir}/hostile.path"
env -u GOS_HOME -u GOWORK \
  PATH="${case_dir}/bin:${fake_bin}:${original_path}" \
  GOS_INSTALL_DIR="${case_dir}/go" \
  GOS_VERSIONS_DIR="$hostile_versions" \
  bash -c '
    set -euo pipefail
    path_log="$1"
    work_dir="$2"
    watch_file() { :; }
    PATH_add() { printf "%s\n" "$1" >>"$path_log"; }
    eval "$(gos env --direnv)"
    cd "$work_dir"
    use_gos
  ' bash "${case_dir}/hostile.path" "${case_dir}/proj-exact" \
  || fail "use_gos with hostile GOS_VERSIONS_DIR failed"
[ ! -e "${case_dir}/direnv-pwned" ] || fail "use_gos executed injected command from GOS_VERSIONS_DIR"
[ "$(cat "${case_dir}/hostile.path")" = "${hostile_versions}/go1.21.6/bin" ] \
  || fail "use_gos mangled hostile GOS_VERSIONS_DIR: $(cat "${case_dir}/hostile.path")"

# Unexpected positional arguments fail non-zero without calling PATH_add.
run_use_gos_case "${case_dir}/proj-exact" "${case_dir}/badarg" "1.21.6" \
  -u GOS_HOME -u GOWORK \
  PATH="${case_dir}/bin:${fake_bin}:${original_path}" \
  GOS_INSTALL_DIR="${case_dir}/go" \
  GOS_VERSIONS_DIR="${case_dir}/versions"
assert_status 1 "$status" "use_gos rejects positional arguments" "$(cat "${case_dir}/badarg.err")"
[ ! -s "${case_dir}/badarg.path" ] || fail "use_gos with unexpected arg should not call PATH_add"
assert_contains "$(cat "${case_dir}/badarg.err")" "use_gos does not take arguments" "use_gos unexpected arg error"
pass "use_gos resolves versions, watches manifests, handles edge cases, and rejects args"

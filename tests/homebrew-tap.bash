#!/usr/bin/env bash
set -euo pipefail
# gos-suite: only-os=linux

# Functional tests for scripts/update-homebrew-tap.sh — the one script that
# pushes directly to a user-facing channel. A local bare repository stands in
# for the tap (via the GOS_TAP_REMOTE test hook), so the full regenerate →
# validate → commit → push flow runs without network or SSH.

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/lib.bash
. "${repo_root}/tests/lib.bash"
# The script under test appends to the job summary; fixture releases must not
# reach the real CI summary, which lists partial suites.
unset GITHUB_STEP_SUMMARY
script="${repo_root}/scripts/update-homebrew-tap.sh"
test_root="$(mktemp -d)"

cleanup() {
  rm -rf "$test_root"
}
trap cleanup EXIT

command -v git >/dev/null 2>&1 || fail "git is required for the tap tests"
command -v ruby >/dev/null 2>&1 || fail "ruby is required for the tap tests"

missing_value_output=""
missing_value_status=0
set +e
missing_value_output=$(bash "$script" --kind 2>&1)
missing_value_status=$?
set -e
[ "$missing_value_status" -eq 2 ] || fail "missing option values should fail with usage status"
assert_contains "$missing_value_output" "--kind requires a value" "missing option value"

option_value_output=""
option_value_status=0
set +e
option_value_output=$(bash "$script" --kind --name gos 2>&1)
option_value_status=$?
set -e
[ "$option_value_status" -eq 2 ] || fail "option-looking values should fail with usage status"
assert_contains "$option_value_output" "--kind requires a value" "option-looking value"
pass "options cannot consume the following option as their value"

network_bin="${test_root}/network-bin"
network_home="${test_root}/network-home"
network_xdg="${test_root}/network-xdg"
network_curl_log="${test_root}/network-curl.log"
mkdir -p "$network_bin" "$network_home" "$network_xdg"
cat >"${network_bin}/curl" <<'SH'
#!/usr/bin/env bash
set -euo pipefail

printf '%s\n' "$*" >"$GOS_TEST_CURL_LOG"
printf '{"ssh_keys":["ssh-ed25519 AAAATEST"]}\n'
SH
cat >"${network_bin}/jq" <<'SH'
#!/usr/bin/env bash
set -euo pipefail

cat >/dev/null
printf 'github.com ssh-ed25519 AAAATEST\n'
SH
cat >"${network_bin}/git" <<'SH'
#!/usr/bin/env bash
exit 1
SH
cat >"${network_bin}/ssh" <<'SH'
#!/usr/bin/env bash
exit 1
SH
chmod +x "${network_bin}/curl" "${network_bin}/jq" "${network_bin}/git" "${network_bin}/ssh"

set +e
network_output="$(
  HOME="$network_home" \
    XDG_CONFIG_HOME="$network_xdg" \
    GIT_CONFIG_GLOBAL=/dev/null \
    GIT_CONFIG_NOSYSTEM=1 \
    PATH="${network_bin}:${PATH}" \
    GOS_TAP_REMOTE="" \
    GOS_TEST_CURL_LOG="$network_curl_log" \
    TAP_DEPLOY_KEY="test-key" \
    bash "$script" \
    --kind formula \
    --name gos \
    --version 9.9.9 \
    --sha256 1111111111111111111111111111111111111111111111111111111111111111 \
    --url https://github.com/johnny4young/gos/archive/refs/tags/v9.9.9.tar.gz \
    --template "${repo_root}/packaging/Formula/gos.rb" 2>&1
)"
network_status=$?
set -e
[ "$network_status" -ne 0 ] || fail "fake git should stop publication after the host-key lookup: ${network_output}"
network_curl_args="$(cat "$network_curl_log")"
assert_contains "$network_curl_args" "--proto =https" "GitHub meta HTTPS protocol"
assert_contains "$network_curl_args" "--proto-redir =https" "GitHub meta redirect protocol"
assert_contains "$network_curl_args" "--tlsv1.2" "GitHub meta TLS floor"
assert_contains "$network_curl_args" "--connect-timeout 5" "GitHub meta connect timeout"
assert_contains "$network_curl_args" "--max-time 15" "GitHub meta total timeout"
assert_contains "$network_curl_args" "--retry 1" "GitHub meta retry bound"
pass "GitHub SSH host-key lookup is HTTPS-only and time-bounded"

# Seed a bare "tap" repository with an empty main branch.
tap_remote="${test_root}/tap.git"
seed_dir="${test_root}/seed"
git init -q --bare "$tap_remote"
git -C "$tap_remote" symbolic-ref HEAD refs/heads/main
git init -q "$seed_dir"
git -C "$seed_dir" config user.name "test"
git -C "$seed_dir" config user.email "test@example.invalid"
git -C "$seed_dir" commit -q --allow-empty -m "init"
git -C "$seed_dir" branch -M main
git -C "$seed_dir" push -q "$tap_remote" main

good_sha="1111111111111111111111111111111111111111111111111111111111111111"
placeholder_sha="0000000000000000000000000000000000000000000000000000000000000000"
url="https://github.com/johnny4young/gos/archive/refs/tags/v9.9.9.tar.gz"

ssh_test_dir="${test_root}/ssh-transport"
ssh_home="${ssh_test_dir}/home"
ssh_xdg="${ssh_test_dir}/xdg"
ssh_log="${ssh_test_dir}/ssh.log"
mkdir -p "${ssh_test_dir}/bin" "$ssh_home" "$ssh_xdg"
cat >"${ssh_test_dir}/bin/ssh" <<'SH'
#!/bin/sh
printf '%s\n' "$@" >"$GOS_TEST_SSH_LOG"
exit 1
SH
chmod +x "${ssh_test_dir}/bin/ssh"
hostile_key="${ssh_test_dir}/key\$(touch GOS_TAP_INJECTED)"
: >"$hostile_key"

set +e
ssh_output="$({
  cd "$ssh_test_dir" \
    && HOME="$ssh_home" \
      XDG_CONFIG_HOME="$ssh_xdg" \
      GIT_CONFIG_GLOBAL=/dev/null \
      GIT_CONFIG_NOSYSTEM=1 \
      PATH="${ssh_test_dir}/bin:${PATH}" \
      GOS_TEST_SSH_LOG="$ssh_log" \
      GOS_TAP_REMOTE="git@example.invalid:tap.git" \
      bash "$script" \
      --kind formula \
      --name gos \
      --version 9.9.9 \
      --sha256 "$good_sha" \
      --url "$url" \
      --template "${repo_root}/packaging/Formula/gos.rb" \
      --deploy-key-file "$hostile_key"
} 2>&1)"
ssh_status=$?
set -e

[ "$ssh_status" -ne 0 ] || fail "the fake SSH transport should make clone fail"
[ ! -e "${ssh_test_dir}/GOS_TAP_INJECTED" ] || fail "deploy key paths must not execute shell syntax"
failed_clone_path="$(printf '%s\n' "$ssh_output" | sed -n "s/^Cloning into '\(.*\)'\.\.\.$/\1/p" | head -1)"
[ -n "$failed_clone_path" ] || fail "failed SSH clone output should expose its temporary path"
[ ! -e "$failed_clone_path" ] || fail "failed SSH clones must not leave a temporary checkout"
assert_file_contains "$ssh_log" "$hostile_key"
assert_file_contains "$ssh_log" "IdentitiesOnly=yes"
[ -f "$hostile_key" ] || fail "caller-provided deploy keys must be preserved"
assert_contains "$ssh_output" "Could not read from remote repository" "fake SSH clone failure"
pass "deploy key paths are passed to SSH as opaque data"

run_tap() {
  output=""
  status=0
  set +e
  output="$(
    cd "$repo_root" \
      && GOS_TAP_REMOTE="$tap_remote" \
        TAP_DEPLOY_KEY="${GOS_TEST_TAP_KEY-dummy-key}" \
        bash "$script" "$@" 2>&1
  )"
  status=$?
  set -e
}

assert_tap_clone_cleaned() {
  local command_output="$1" clone_path
  clone_path="$(printf '%s\n' "$command_output" | sed -n "s/^Cloning into '\(.*\)'\.\.\.$/\1/p" | head -1)"
  [ -n "$clone_path" ] || fail "tap publish output should expose the temporary clone path"
  [ ! -e "$clone_path" ] || fail "temporary tap clone should be removed: ${clone_path}"
}

run_tap --kind formula --name gos --version 9.9.9 --sha256 "$good_sha" \
  --url "$url" --template packaging/Formula/gos.rb
[ "$status" -eq 0 ] || fail "publish failed: ${output}"
assert_contains "$output" "Updated johnny4young/homebrew-tap" "publish output"
assert_tap_clone_cleaned "$output"
check_dir="${test_root}/check"
git clone -q "$tap_remote" "$check_dir"
formula="${check_dir}/Formula/gos.rb"
[ -f "$formula" ] || fail "publish did not create Formula/gos.rb in the tap"
grep -Fxq "  version \"9.9.9\"" "$formula" || fail "published formula is missing the version stanza"
grep -Fxq "  sha256 \"${good_sha}\"" "$formula" || fail "published formula is missing the sha256 stanza"
grep -Fxq "  url \"${url}\"" "$formula" || fail "published formula is missing the url stanza"
grep -q '^class ' "$formula" || fail "published formula lost its class header"
formula_first_line=""
IFS= read -r formula_first_line <"$formula" || true
case "$formula_first_line" in
  \#*) fail "published formula kept the repo-only header comment" ;;
esac
ruby -c "$formula" >/dev/null || fail "published formula is not valid Ruby"
pass "publish pushes the regenerated formula and removes its temporary clone"

run_tap --kind formula --name gos --version 9.9.9 --sha256 "$good_sha" \
  --url "$url" --template packaging/Formula/gos.rb
[ "$status" -eq 0 ] || fail "idempotent publish failed: ${output}"
assert_contains "$output" "nothing to push" "idempotent publish"
assert_tap_clone_cleaned "$output"
pass "idempotent publishes remove their temporary clone"

query_url="https://github.com/johnny4young/gos/archive/refs/tags/v9.9.9.tar.gz?download=1&mirror=primary"
run_tap --kind formula --name gos --version 9.9.9 --sha256 "$good_sha" \
  --url "$query_url" --template packaging/Formula/gos.rb
[ "$status" -eq 0 ] || fail "URL query rendering failed: ${output}"
published_formula="$(git --git-dir="$tap_remote" show main:Formula/gos.rb)"
assert_contains "$published_formula" "  url \"${query_url}\"" "URL query rendering"
pass "formula URLs render ampersands as data instead of sed syntax"

run_tap --kind formula --name gos --version 9.9.10 --sha256 "$placeholder_sha" \
  --url "$url" --template packaging/Formula/gos.rb
[ "$status" -ne 0 ] || fail "placeholder sha should be rejected"
assert_contains "$output" "placeholder" "placeholder sha rejection"
pass "the all-zeros placeholder checksum is refused before any push"

run_tap --kind formula --name gos --version 9.9.10 --sha256 "not-a-sha" \
  --url "$url" --template packaging/Formula/gos.rb
[ "$status" -ne 0 ] || fail "malformed sha should be rejected"
pass "malformed checksums are refused before any push"

multiline_sha="$(printf '%s\nextra' "$good_sha")"
run_tap --kind formula --name gos --version 9.9.10 --sha256 "$multiline_sha" \
  --url "$url" --template packaging/Formula/gos.rb
[ "$status" -ne 0 ] || fail "multiline sha should be rejected"
assert_contains "$output" "sha256 is missing, malformed, or the placeholder" "multiline sha rejection"
pass "multiline checksums are refused before any push"

GOS_TEST_TAP_KEY="" run_tap --kind formula --name gos --version bad/version --sha256 "$good_sha" \
  --url "$url" --template packaging/Formula/gos.rb
[ "$status" -eq 1 ] || fail "invalid versions should fail before the missing-key skip: ${output}"
assert_contains "$output" "--version must be semver" "version validation"
pass "invalid release versions are refused before publication"

run_tap --kind formula --name ../gos --version 9.9.10 --sha256 "$good_sha" \
  --url "$url" --template packaging/Formula/gos.rb
[ "$status" -eq 1 ] || fail "unsafe Homebrew names should fail: ${output}"
assert_contains "$output" "--name must be a safe Homebrew token" "name validation"
pass "unsafe Homebrew tokens cannot escape the tap output path"

run_tap --kind formula --name gos --version 9.9.10 --sha256 "$good_sha" \
  --url "http://example.invalid/gos.tar.gz" --template packaging/Formula/gos.rb
[ "$status" -eq 1 ] || fail "non-HTTPS source URLs should fail: ${output}"
assert_contains "$output" "--url must use https" "source URL validation"
pass "published Homebrew source URLs must use HTTPS"

run_tap --kind formula --name gos --version 9.9.10 --sha256 "$good_sha" \
  --url "$url" --template packaging/Formula/gos.rb --tap-repo invalid
[ "$status" -eq 1 ] || fail "invalid tap repositories should fail: ${output}"
assert_contains "$output" "--tap-repo must use the owner/repository form" "tap repository validation"
pass "tap targets must use an explicit owner/repository pair"

run_tap --kind formula --name gos --version 9.9.10 --sha256 "$good_sha" \
  --url "$url" --template packaging/Formula/gos.rb --deploy-key-file "${test_root}/missing-key"
[ "$status" -eq 2 ] || fail "missing deploy key files should fail with usage status: ${output}"
assert_contains "$output" "deploy key file not found" "deploy key file validation"
pass "missing deploy key files fail before cloning the tap"

duplicate_template="${test_root}/duplicate-formula.rb"
sed '/^  version /p' "${repo_root}/packaging/Formula/gos.rb" >"$duplicate_template"
run_tap --kind formula --name gos --version 9.9.10 --sha256 "$good_sha" \
  --url "$url" --template "$duplicate_template"
[ "$status" -eq 1 ] || fail "duplicate metadata stanzas should fail: ${output}"
assert_contains "$output" "exactly one version stanza (found 2)" "duplicate version validation"
pass "templates with duplicate metadata stanzas fail before publication"

GOS_TEST_TAP_KEY="" run_tap --kind formula --name gos --version 9.9.10 \
  --sha256 "$good_sha" --url "$url" --template packaging/Formula/gos.rb
[ "$status" -eq 0 ] || fail "missing deploy key should exit 0 for forks: ${output}"
assert_contains "$output" "TAP_DEPLOY_KEY is not configured" "missing key warning"
rm -rf "$check_dir"
git clone -q "$tap_remote" "$check_dir"
if grep -q '9.9.10' "${check_dir}/Formula/gos.rb"; then
  fail "missing deploy key must not publish anything"
fi
pass "a missing deploy key warns and skips without failing the release"

run_tap --kind formula --name gos --version 9.9.10 --sha256 "$good_sha" \
  --template packaging/Formula/gos.rb
[ "$status" -ne 0 ] || fail "formula publish without --url should fail"
assert_contains "$output" "--url is required" "url requirement"
pass "formula publishes require the versioned source tarball url"

meta_dir="${test_root}/meta-host-keys"
meta_bin="${meta_dir}/bin"
meta_home="${meta_dir}/home"
meta_xdg="${meta_dir}/xdg"
mkdir -p "$meta_bin" "$meta_home" "$meta_xdg"
cat >"${meta_bin}/curl" <<'SH'
#!/bin/sh
set -eu
printf '{"ssh_keys":["ssh-ed25519 AAAAOTHER"]}\n'
exit "${GOS_TEST_CURL_STATUS:-0}"
SH
cat >"${meta_bin}/jq" <<'SH'
#!/bin/sh
set -eu
cat >/dev/null
printf 'github.com ssh-ed25519 AAAAOTHER\n'
SH
cat >"${meta_bin}/ssh" <<'SH'
#!/bin/sh
set -eu
printf '%s\n' "$@" >"$GOS_TEST_SSH_LOG"
for arg in "$@"; do
  case "$arg" in
    UserKnownHostsFile=*)
      kh="${arg#UserKnownHostsFile=}"
      kh="${kh#\"}"
      kh="${kh%\"}"
      cp "$kh" "$GOS_TEST_KNOWN_HOSTS_COPY"
      ;;
  esac
done
exit 1
SH
chmod +x "${meta_bin}/curl" "${meta_bin}/jq" "${meta_bin}/ssh"

meta_down_ssh_log="${meta_dir}/down-ssh.log"
meta_down_kh="${meta_dir}/down-known-hosts"
set +e
meta_down_output="$(
  HOME="$meta_home" \
    XDG_CONFIG_HOME="$meta_xdg" \
    GIT_CONFIG_GLOBAL=/dev/null \
    GIT_CONFIG_NOSYSTEM=1 \
    PATH="${meta_bin}:${PATH}" \
    GOS_TAP_REMOTE="" \
    GOS_TEST_CURL_STATUS=22 \
    GOS_TEST_SSH_LOG="$meta_down_ssh_log" \
    GOS_TEST_KNOWN_HOSTS_COPY="$meta_down_kh" \
    TAP_DEPLOY_KEY="test-key" \
    bash "$script" \
    --kind formula \
    --name gos \
    --version 9.9.9 \
    --sha256 "$good_sha" \
    --url "$url" \
    --template "${repo_root}/packaging/Formula/gos.rb" 2>&1
)"
meta_down_status=$?
set -e
[ "$meta_down_status" -ne 0 ] || fail "fake ssh should stop clone when meta is down: ${meta_down_output}"
assert_file "$meta_down_kh"
assert_file_contains "$meta_down_ssh_log" "StrictHostKeyChecking=yes"
assert_file_not_contains "$meta_down_ssh_log" "accept-new"
assert_contains "$meta_down_output" "using the pinned keys" "meta fallback warning"
if command -v ssh-keygen >/dev/null 2>&1; then
  meta_down_fps="$(ssh-keygen -lf "$meta_down_kh")"
  assert_contains "$meta_down_fps" "SHA256:+DiY3wvvV6TuJJhbpZisF/zLDA0zPMSvHdkr4UvCOqU" "pinned ED25519 host key"
  assert_contains "$meta_down_fps" "SHA256:p2QAMXNIC1TJYWeIOttrVc98/R1BUFWu3/LiyKgUfQM" "pinned ECDSA host key"
  assert_contains "$meta_down_fps" "SHA256:uNiVztksCsDhcc0u9e8BujQXVUpKZIDTMczCvj3tD2s" "pinned RSA host key"
else
  skip_assertion "pinned host-key fingerprint check skipped (ssh-keygen unavailable)"
fi
assert_file_not_contains "$meta_down_kh" "AAAAOTHER"
pass "failed meta lookup falls back to pinned GitHub SSH host keys with StrictHostKeyChecking=yes"

meta_up_ssh_log="${meta_dir}/up-ssh.log"
meta_up_kh="${meta_dir}/up-known-hosts"
set +e
meta_up_output="$(
  HOME="$meta_home" \
    XDG_CONFIG_HOME="$meta_xdg" \
    GIT_CONFIG_GLOBAL=/dev/null \
    GIT_CONFIG_NOSYSTEM=1 \
    PATH="${meta_bin}:${PATH}" \
    GOS_TAP_REMOTE="" \
    GOS_TEST_CURL_STATUS=0 \
    GOS_TEST_SSH_LOG="$meta_up_ssh_log" \
    GOS_TEST_KNOWN_HOSTS_COPY="$meta_up_kh" \
    TAP_DEPLOY_KEY="test-key" \
    bash "$script" \
    --kind formula \
    --name gos \
    --version 9.9.9 \
    --sha256 "$good_sha" \
    --url "$url" \
    --template "${repo_root}/packaging/Formula/gos.rb" 2>&1
)"
meta_up_status=$?
set -e
[ "$meta_up_status" -ne 0 ] || fail "fake ssh should stop clone when meta is up: ${meta_up_output}"
assert_file "$meta_up_kh"
assert_file_contains "$meta_up_ssh_log" "StrictHostKeyChecking=yes"
assert_file_not_contains "$meta_up_ssh_log" "accept-new"
assert_not_contains "$meta_up_output" "using the pinned keys" "meta up warning"
[ "$(cat "$meta_up_kh")" = "github.com ssh-ed25519 AAAAOTHER" ] \
  || fail "meta-up known_hosts should contain only the fetched key"
pass "successful meta lookup replaces pinned keys and keeps StrictHostKeyChecking=yes"

assert_file_not_contains "$script" "accept-new"
pass "update-homebrew-tap.sh never uses accept-new host-key checking"

if command -v jq >/dev/null 2>&1; then
  meta_real_jq_dir="${test_root}/meta-real-jq"
  meta_real_jq_bin="${meta_real_jq_dir}/bin"
  meta_real_jq_home="${meta_real_jq_dir}/home"
  meta_real_jq_xdg="${meta_real_jq_dir}/xdg"
  mkdir -p "$meta_real_jq_bin" "$meta_real_jq_home" "$meta_real_jq_xdg"
  cat >"${meta_real_jq_bin}/curl" <<'SH'
#!/bin/sh
set -eu
printf '%s\n' "$GOS_TEST_META_PAYLOAD"
SH
  cp "${meta_bin}/ssh" "${meta_real_jq_bin}/ssh"
  chmod +x "${meta_real_jq_bin}/curl" "${meta_real_jq_bin}/ssh"

  meta_null_ssh_log="${meta_real_jq_dir}/null-ssh.log"
  meta_null_kh="${meta_real_jq_dir}/null-known-hosts"
  set +e
  meta_null_output="$(
    HOME="$meta_real_jq_home" \
      XDG_CONFIG_HOME="$meta_real_jq_xdg" \
      GIT_CONFIG_GLOBAL=/dev/null \
      GIT_CONFIG_NOSYSTEM=1 \
      PATH="${meta_real_jq_bin}:${PATH}" \
      GOS_TAP_REMOTE="" \
      GOS_TEST_META_PAYLOAD='{"ssh_keys":[null,"","ssh-ed25519 AAAA\nevil.com ssh-ed25519 BBBB",123]}' \
      GOS_TEST_SSH_LOG="$meta_null_ssh_log" \
      GOS_TEST_KNOWN_HOSTS_COPY="$meta_null_kh" \
      TAP_DEPLOY_KEY="test-key" \
      bash "$script" \
      --kind formula \
      --name gos \
      --version 9.9.9 \
      --sha256 "$good_sha" \
      --url "$url" \
      --template "${repo_root}/packaging/Formula/gos.rb" 2>&1
  )"
  meta_null_status=$?
  set -e
  [ "$meta_null_status" -ne 0 ] || fail "fake ssh should stop clone when meta returns invalid ssh_keys: ${meta_null_output}"
  assert_file "$meta_null_kh"
  assert_contains "$meta_null_output" "using the pinned keys" "invalid meta ssh_keys fallback warning"
  assert_file_not_contains "$meta_null_kh" "null"
  assert_file_not_contains "$meta_null_kh" "evil.com"
  if command -v ssh-keygen >/dev/null 2>&1; then
    meta_null_fps="$(ssh-keygen -lf "$meta_null_kh")"
    assert_contains "$meta_null_fps" "SHA256:+DiY3wvvV6TuJJhbpZisF/zLDA0zPMSvHdkr4UvCOqU" "invalid-meta pinned ED25519 host key"
    assert_contains "$meta_null_fps" "SHA256:p2QAMXNIC1TJYWeIOttrVc98/R1BUFWu3/LiyKgUfQM" "invalid-meta pinned ECDSA host key"
    assert_contains "$meta_null_fps" "SHA256:uNiVztksCsDhcc0u9e8BujQXVUpKZIDTMczCvj3tD2s" "invalid-meta pinned RSA host key"
  else
    skip_assertion "invalid-meta pinned host-key fingerprint check skipped (ssh-keygen unavailable)"
  fi

  meta_valid_ssh_log="${meta_real_jq_dir}/valid-ssh.log"
  meta_valid_kh="${meta_real_jq_dir}/valid-known-hosts"
  set +e
  meta_valid_output="$(
    HOME="$meta_real_jq_home" \
      XDG_CONFIG_HOME="$meta_real_jq_xdg" \
      GIT_CONFIG_GLOBAL=/dev/null \
      GIT_CONFIG_NOSYSTEM=1 \
      PATH="${meta_real_jq_bin}:${PATH}" \
      GOS_TAP_REMOTE="" \
      GOS_TEST_META_PAYLOAD='{"ssh_keys":["ssh-ed25519 AAAAOTHER",null]}' \
      GOS_TEST_SSH_LOG="$meta_valid_ssh_log" \
      GOS_TEST_KNOWN_HOSTS_COPY="$meta_valid_kh" \
      TAP_DEPLOY_KEY="test-key" \
      bash "$script" \
      --kind formula \
      --name gos \
      --version 9.9.9 \
      --sha256 "$good_sha" \
      --url "$url" \
      --template "${repo_root}/packaging/Formula/gos.rb" 2>&1
  )"
  meta_valid_status=$?
  set -e
  [ "$meta_valid_status" -ne 0 ] || fail "fake ssh should stop clone when meta returns valid ssh_keys: ${meta_valid_output}"
  assert_file "$meta_valid_kh"
  assert_not_contains "$meta_valid_output" "using the pinned keys" "valid meta ssh_keys warning"
  [ "$(cat "$meta_valid_kh")" = "github.com ssh-ed25519 AAAAOTHER" ] \
    || fail "real jq filter should keep only valid ssh_keys entries"
  pass "invalid meta ssh_keys entries fall back to pinned GitHub SSH host keys"
else
  skip_assertion "real jq ssh_keys validation skipped (jq unavailable)"
fi

ssh_iso_dir="${test_root}/ssh-isolation"
ssh_iso_bin="${ssh_iso_dir}/bin"
ssh_iso_home="${ssh_iso_dir}/home"
ssh_iso_xdg="${ssh_iso_dir}/xdg"
ssh_iso_tmpdir="${ssh_iso_dir}/tmp with space"
ssh_iso_log="${ssh_iso_dir}/ssh.log"
ssh_iso_kh="${ssh_iso_dir}/known-hosts"
ssh_iso_bypass="${ssh_iso_dir}/core-ssh-bypassed"
ssh_iso_bypass_script="${ssh_iso_dir}/bypass-ssh.sh"
ssh_iso_gitconfig="${ssh_iso_dir}/gitconfig"
mkdir -p "$ssh_iso_bin" "$ssh_iso_home" "$ssh_iso_xdg" "$ssh_iso_tmpdir"
cat >"$ssh_iso_bypass_script" <<'SH'
#!/bin/sh
: >"$GOS_TEST_CORE_SSH_BYPASS"
exit 1
SH
cp "${meta_bin}/ssh" "${ssh_iso_bin}/ssh"
chmod +x "$ssh_iso_bypass_script" "${ssh_iso_bin}/ssh"
printf '[core]\n  sshCommand = "%s"\n' "$ssh_iso_bypass_script" >"$ssh_iso_gitconfig"

set +e
ssh_iso_output="$(
  HOME="$ssh_iso_home" \
    XDG_CONFIG_HOME="$ssh_iso_xdg" \
    GIT_CONFIG_GLOBAL="$ssh_iso_gitconfig" \
    GIT_CONFIG_NOSYSTEM=1 \
    TMPDIR="$ssh_iso_tmpdir" \
    PATH="${ssh_iso_bin}:${PATH}" \
    GOS_TAP_REMOTE="git@example.invalid:tap.git" \
    GOS_TEST_CORE_SSH_BYPASS="$ssh_iso_bypass" \
    GOS_TEST_SSH_LOG="$ssh_iso_log" \
    GOS_TEST_KNOWN_HOSTS_COPY="$ssh_iso_kh" \
    TAP_DEPLOY_KEY="test-key" \
    bash "$script" \
    --kind formula \
    --name gos \
    --version 9.9.9 \
    --sha256 "$good_sha" \
    --url "$url" \
    --template "${repo_root}/packaging/Formula/gos.rb" 2>&1
)"
ssh_iso_status=$?
set -e
[ "$ssh_iso_status" -ne 0 ] || fail "fake ssh should stop isolated SSH clone: ${ssh_iso_output}"
[ ! -e "$ssh_iso_bypass" ] || fail "core.sshCommand must not bypass the SSH wrapper"
assert_file "$ssh_iso_log"
awk 'prev == "-F" && $0 == "/dev/null" { found = 1 } { prev = $0 } END { exit !found }' "$ssh_iso_log" \
  || fail "SSH wrapper must pass -F /dev/null"
assert_file_contains "$ssh_iso_log" "GlobalKnownHostsFile=/dev/null"
assert_file_contains "$ssh_iso_log" "StrictHostKeyChecking=yes"
assert_file_contains "$ssh_iso_log" "IdentitiesOnly=yes"
grep -Eq '^UserKnownHostsFile=".*tmp with space.*"$' "$ssh_iso_log" \
  || fail "SSH wrapper must quote UserKnownHostsFile for OpenSSH paths with spaces"
assert_file "$ssh_iso_kh"
assert_file_contains "$ssh_iso_kh" "github.com ssh-ed25519"
pass "SSH wrapper overrides core.sshCommand, isolates SSH config, and quotes UserKnownHostsFile"

race_dir="${test_root}/push-race"
race_remote="${race_dir}/tap.git"
race_seed="${race_dir}/seed"
race_bin="${race_dir}/bin"
race_flag="${race_dir}/pushed-sibling"
real_git="$(command -v git)"
mkdir -p "$race_bin"
git init -q --bare "$race_remote"
git -C "$race_remote" symbolic-ref HEAD refs/heads/main
git init -q "$race_seed"
git -C "$race_seed" config user.name "test"
git -C "$race_seed" config user.email "test@example.invalid"
git -C "$race_seed" commit -q --allow-empty -m "init"
git -C "$race_seed" branch -M main
git -C "$race_seed" push -q "$race_remote" main
mkdir -p "${race_seed}/Formula"
printf '# sibling\n' >"${race_seed}/Formula/other.rb"
git -C "$race_seed" add Formula/other.rb
git -C "$race_seed" commit -q -m "chore(other): sibling bump"
cat >"${race_bin}/git" <<'SH'
#!/bin/sh
set -eu
if [ "${1:-}" = "push" ] && [ ! -e "$GOS_TEST_RACE_FLAG" ]; then
  : >"$GOS_TEST_RACE_FLAG"
  "$GOS_TEST_REAL_GIT" -C "$GOS_TEST_RACE_SEED" push -q "$GOS_TEST_RACE_REMOTE" main
fi
exec "$GOS_TEST_REAL_GIT" "$@"
SH
chmod +x "${race_bin}/git"

set +e
race_output="$(
  cd "$repo_root" \
    && PATH="${race_bin}:${PATH}" \
      GOS_TEST_REAL_GIT="$real_git" \
      GOS_TEST_RACE_FLAG="$race_flag" \
      GOS_TEST_RACE_SEED="$race_seed" \
      GOS_TEST_RACE_REMOTE="$race_remote" \
      GOS_TAP_REMOTE="file://${race_remote}" \
      TAP_DEPLOY_KEY="dummy-key" \
      bash "$script" \
      --kind formula \
      --name gos \
      --version 9.9.9 \
      --sha256 "$good_sha" \
      --url "$url" \
      --template packaging/Formula/gos.rb 2>&1
)"
race_status=$?
set -e
[ "$race_status" -eq 0 ] || fail "concurrent tap push should succeed after rebase retry: ${race_output}"
assert_contains "$race_output" "[rejected]" "tap push race"
git --git-dir="$race_remote" cat-file -e main:Formula/gos.rb \
  || fail "tap push race lost Formula/gos.rb"
git --git-dir="$race_remote" cat-file -e main:Formula/other.rb \
  || fail "tap push race lost sibling Formula/other.rb"
assert_tap_clone_cleaned "$race_output"
pass "concurrent pushes to the tap rebase and retry cleanly"

run_tap --kind formula --name gos-guard --version 9.9.10 --sha256 "$good_sha" \
  --url "$url" --template packaging/Formula/gos.rb
[ "$status" -eq 0 ] || fail "initial gos-guard publish failed: ${output}"
guard_before_rev="$(git --git-dir="$tap_remote" rev-parse main)"
run_tap --kind formula --name gos-guard --version 9.9.9 --sha256 "$good_sha" \
  --url "$url" --template packaging/Formula/gos.rb
[ "$status" -eq 0 ] || fail "downgrade publish should warn and exit 0: ${output}"
assert_contains "$output" "::warning::" "downgrade warning"
assert_contains "$output" "9.9.10" "downgrade current version"
assert_contains "$output" "9.9.9" "downgrade requested version"
[ "$(git --git-dir="$tap_remote" rev-parse main)" = "$guard_before_rev" ] \
  || fail "downgrade publish must not modify tap main"
assert_tap_clone_cleaned "$output"
pass "older releases warn and skip instead of downgrading the tap"

run_tap --kind formula --name gos-rc --version 1.0.0-rc1 --sha256 "$good_sha" \
  --url "$url" --template packaging/Formula/gos.rb
[ "$status" -eq 0 ] || fail "prerelease gos-rc publish failed: ${output}"
run_tap --kind formula --name gos-rc --version 1.0.0 --sha256 "$good_sha" \
  --url "$url" --template packaging/Formula/gos.rb
[ "$status" -eq 0 ] || fail "stable release after prerelease failed: ${output}"
assert_contains "$output" "Updated johnny4young/homebrew-tap" "stable after prerelease"
rc_before_rev="$(git --git-dir="$tap_remote" rev-parse main)"
run_tap --kind formula --name gos-rc --version 1.0.0-rc1 --sha256 "$good_sha" \
  --url "$url" --template packaging/Formula/gos.rb
[ "$status" -eq 0 ] || fail "prerelease after stable should warn and exit 0: ${output}"
assert_contains "$output" "::warning::" "prerelease downgrade warning"
assert_contains "$output" "1.0.0" "prerelease downgrade current version"
assert_contains "$output" "1.0.0-rc1" "prerelease downgrade requested version"
[ "$(git --git-dir="$tap_remote" rev-parse main)" = "$rc_before_rev" ] \
  || fail "prerelease after stable must not downgrade tap main"
assert_tap_clone_cleaned "$output"
pass "stable releases outrank prereleases in the downgrade guard"

run_tap --kind formula --name gos-semver --version 1.0.0-alpha.1 --sha256 "$good_sha" \
  --url "$url" --template packaging/Formula/gos.rb
[ "$status" -eq 0 ] || fail "initial gos-semver publish failed: ${output}"
run_tap --kind formula --name gos-semver --version 1.0.0-alpha.beta --sha256 "$good_sha" \
  --url "$url" --template packaging/Formula/gos.rb
[ "$status" -eq 0 ] || fail "prerelease numeric-to-alpha upgrade failed: ${output}"
assert_contains "$output" "Updated johnny4young/homebrew-tap" "1.0.0-alpha.beta outranks 1.0.0-alpha.1"
semver_beta_rev="$(git --git-dir="$tap_remote" rev-parse main)"
run_tap --kind formula --name gos-semver --version 1.0.0-alpha.1 --sha256 "$good_sha" \
  --url "$url" --template packaging/Formula/gos.rb
[ "$status" -eq 0 ] || fail "prerelease alpha-to-numeric downgrade should warn and exit 0: ${output}"
assert_contains "$output" "::warning::" "prerelease alpha-to-numeric downgrade warning"
assert_contains "$output" "1.0.0-alpha.beta" "prerelease downgrade current version"
assert_contains "$output" "1.0.0-alpha.1" "prerelease downgrade requested version"
[ "$(git --git-dir="$tap_remote" rev-parse main)" = "$semver_beta_rev" ] \
  || fail "1.0.0-alpha.1 must not downgrade 1.0.0-alpha.beta"
assert_tap_clone_cleaned "$output"

run_tap --kind formula --name gos-semver-len --version 1.0.0-alpha.0 --sha256 "$good_sha" \
  --url "$url" --template packaging/Formula/gos.rb
[ "$status" -eq 0 ] || fail "initial gos-semver-len publish failed: ${output}"
semver_len_rev="$(git --git-dir="$tap_remote" rev-parse main)"
run_tap --kind formula --name gos-semver-len --version 1.0.0-alpha --sha256 "$good_sha" \
  --url "$url" --template packaging/Formula/gos.rb
[ "$status" -eq 0 ] || fail "shorter prerelease downgrade should warn and exit 0: ${output}"
assert_contains "$output" "::warning::" "shorter prerelease downgrade warning"
assert_contains "$output" "1.0.0-alpha.0" "shorter prerelease current version"
assert_contains "$output" "1.0.0-alpha" "shorter prerelease requested version"
[ "$(git --git-dir="$tap_remote" rev-parse main)" = "$semver_len_rev" ] \
  || fail "1.0.0-alpha must not downgrade 1.0.0-alpha.0"
assert_tap_clone_cleaned "$output"

run_tap --kind formula --name gos-semver-len --version 2.0.0-a-b --sha256 "$good_sha" \
  --url "$url" --template packaging/Formula/gos.rb
[ "$status" -eq 0 ] || fail "hyphenated prerelease publish failed: ${output}"
semver_dash_rev="$(git --git-dir="$tap_remote" rev-parse main)"
run_tap --kind formula --name gos-semver-len --version 2.0.0-a.z --sha256 "$good_sha" \
  --url "$url" --template packaging/Formula/gos.rb
[ "$status" -eq 0 ] || fail "hyphenated prerelease downgrade should warn and exit 0: ${output}"
assert_contains "$output" "::warning::" "hyphenated prerelease downgrade warning"
[ "$(git --git-dir="$tap_remote" rev-parse main)" = "$semver_dash_rev" ] \
  || fail "2.0.0-a.z must not downgrade 2.0.0-a-b"
assert_tap_clone_cleaned "$output"
pass "SemVer 2.0.0 prerelease precedence governs the downgrade guard"

bad_clone="${test_root}/bad-clone"
git clone -q "$tap_remote" "$bad_clone"
git -C "$bad_clone" config user.name "test"
git -C "$bad_clone" config user.email "test@example.invalid"
mkdir -p "${bad_clone}/Formula"
for bad_case in empty space trailing-space missing duplicate; do
  case "$bad_case" in
    empty)
      printf 'class GosBad < Formula\n  version ""\nend\n' >"${bad_clone}/Formula/gos-bad.rb"
      ;;
    space)
      printf 'class GosBad < Formula\n  version " "\nend\n' >"${bad_clone}/Formula/gos-bad.rb"
      ;;
    trailing-space)
      printf 'class GosBad < Formula\n  version "1.0 "\nend\n' >"${bad_clone}/Formula/gos-bad.rb"
      ;;
    missing)
      printf 'class GosBad < Formula\nend\n' >"${bad_clone}/Formula/gos-bad.rb"
      ;;
    duplicate)
      printf 'class GosBad < Formula\n  version "1.0.0"\n  version "1.0.1"\nend\n' >"${bad_clone}/Formula/gos-bad.rb"
      ;;
  esac
  git -C "$bad_clone" add Formula/gos-bad.rb
  git -C "$bad_clone" commit -q -m "test(gos-bad): ${bad_case}"
  git -C "$bad_clone" push -q origin main
  bad_before_rev="$(git --git-dir="$tap_remote" rev-parse main)"
  run_tap --kind formula --name gos-bad --version 9.9.10 --sha256 "$good_sha" \
    --url "$url" --template packaging/Formula/gos.rb
  [ "$status" -eq 1 ] || fail "unreadable tap version (${bad_case}) should exit 1: ${output}"
  assert_contains "$output" "cannot read the version published" "unreadable tap version (${bad_case})"
  [ "$(git --git-dir="$tap_remote" rev-parse main)" = "$bad_before_rev" ] \
    || fail "unreadable tap version (${bad_case}) must not modify tap main"
  assert_tap_clone_cleaned "$output"
done
pass "existing tap entries with missing, invalid, or duplicate versions fail closed"

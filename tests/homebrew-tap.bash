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
network_curl_log="${test_root}/network-curl.log"
mkdir -p "$network_bin"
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
chmod +x "${network_bin}/curl" "${network_bin}/jq" "${network_bin}/git"

set +e
network_output="$(
  PATH="${network_bin}:${PATH}" \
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
ssh_log="${ssh_test_dir}/ssh.log"
mkdir -p "${ssh_test_dir}/bin"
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
    && PATH="${ssh_test_dir}/bin:${PATH}" \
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

# Publish over a fake ssh, from a TMPDIR with spaces and with a core.sshCommand
# that must lose to the script's own wrapper. Records the ssh arguments and the
# known_hosts file ssh would have trusted.
transport_dir="${test_root}/host-keys"
mkdir -p "${transport_dir}/bin" "${transport_dir}/tmp with space"
cat >"${transport_dir}/bin/curl" <<'SH'
#!/bin/sh
printf '%s\n' "$GOS_TEST_META_PAYLOAD"
exit "$GOS_TEST_CURL_STATUS"
SH
cat >"${transport_dir}/bin/ssh" <<'SH'
#!/bin/sh
printf '%s\n' "$@" >"${GOS_TEST_TRANSPORT_DIR}/args"
cp "$GOS_TAP_SSH_KNOWN_HOSTS_FILE" "${GOS_TEST_TRANSPORT_DIR}/known_hosts"
exit 1
SH
chmod +x "${transport_dir}/bin/curl" "${transport_dir}/bin/ssh"
printf '[core]\n  sshCommand = false\n' >"${transport_dir}/gitconfig"

run_tap_over_ssh() {
  rm -f "${transport_dir}/args" "${transport_dir}/known_hosts"
  GOS_TEST_CURL_STATUS="$1" GOS_TEST_META_PAYLOAD="$2" \
    GOS_TEST_TRANSPORT_DIR="$transport_dir" GIT_CONFIG_GLOBAL="${transport_dir}/gitconfig" \
    TMPDIR="${transport_dir}/tmp with space" PATH="${transport_dir}/bin:${PATH}" tap_remote="" \
    run_tap --kind formula --name gos --version 9.9.9 --sha256 "$good_sha" \
    --url "$url" --template packaging/Formula/gos.rb
  [ "$status" -ne 0 ] || fail "the fake SSH transport should make clone fail"
  assert_file "${transport_dir}/args"
  assert_file_contains "${transport_dir}/args" "StrictHostKeyChecking=yes"
}

run_tap_over_ssh 22 '{"ssh_keys":["ssh-ed25519 AAAAOTHER"]}'
assert_contains "$output" "using the pinned keys" "meta fallback warning"
assert_file_contains "${transport_dir}/args" "GlobalKnownHostsFile=/dev/null"
assert_contains "$(cat "${transport_dir}/args")" $'-F\n/dev/null\n' "ssh_config isolation"
grep -Eq '^UserKnownHostsFile=".*/tmp with space/.*"$' "${transport_dir}/args" \
  || fail "UserKnownHostsFile must be quoted, or OpenSSH splits it on spaces"
if command -v ssh-keygen >/dev/null 2>&1; then
  # Published at docs.github.com, "GitHub's SSH key fingerprints".
  pinned_fingerprints="$(ssh-keygen -lf "${transport_dir}/known_hosts" | awk '{ print $2 }' | LC_ALL=C sort)"
  [ "$pinned_fingerprints" = "SHA256:+DiY3wvvV6TuJJhbpZisF/zLDA0zPMSvHdkr4UvCOqU
SHA256:p2QAMXNIC1TJYWeIOttrVc98/R1BUFWu3/LiyKgUfQM
SHA256:uNiVztksCsDhcc0u9e8BujQXVUpKZIDTMczCvj3tD2s" ] || fail "unexpected pinned host keys: ${pinned_fingerprints}"
else
  skip_assertion "pinned host-key fingerprints (ssh-keygen unavailable)"
fi
pass "an unreachable meta API falls back to GitHub's pinned host keys, never to trust on first use"

if command -v jq >/dev/null 2>&1; then
  run_tap_over_ssh 0 '{"ssh_keys":["ssh-ed25519 AAAAOTHER",null,"ssh-rsa AAAA\nevil.example ssh-rsa BBBB"]}'
  assert_not_contains "$output" "using the pinned keys" "meta success"
  [ "$(cat "${transport_dir}/known_hosts")" = "github.com ssh-ed25519 AAAAOTHER" ] \
    || fail "known_hosts should hold only the valid fetched key"
  run_tap_over_ssh 0 '{"ssh_keys":[null]}'
  assert_contains "$output" "using the pinned keys" "malformed meta fallback warning"
  pass "host keys from the meta API replace the pinned ones only when they are valid"
else
  skip_assertion "host keys from the meta API (jq unavailable)"
fi

# Commit a tap entry directly, as another release would have left it.
tap_clone="${test_root}/tap-clone"
git clone -q "$tap_remote" "$tap_clone"
git -C "$tap_clone" config user.name "test"
git -C "$tap_clone" config user.email "test@example.invalid"
seed_tap_entry() {
  printf 'class GosGuard < Formula\n%send\n' "$1" >"${tap_clone}/Formula/gos-guard.rb"
  git -C "$tap_clone" add Formula/gos-guard.rb
  git -C "$tap_clone" commit -q -m "seed"
  git -C "$tap_clone" push -q origin HEAD:main
  seeded_rev="$(git -C "$tap_clone" rev-parse HEAD)"
}
publish_guarded() {
  run_tap --kind formula --name gos-guard --version "$1" --sha256 "$good_sha" \
    --url "$url" --template packaging/Formula/gos.rb
}
assert_tap_unchanged() {
  [ "$(git --git-dir="$tap_remote" rev-parse main)" = "$seeded_rev" ] || fail "$1 must not change the tap"
}

for versions in "9.9.10 9.9.9" "1.0.0 1.0.0-rc1" "1.0.0-rc.10 1.0.0-rc.9" "1.0.0-beta 1.0.0-1" "1.0.0-rc.1 1.0.0-rc"; do
  newer="${versions% *}"
  older="${versions#* }"
  seed_tap_entry "  version \"${newer}\"
"
  publish_guarded "$older"
  [ "$status" -eq 0 ] || fail "publishing ${older} over ${newer} should warn and exit 0: ${output}"
  assert_contains "$output" "already serves gos-guard ${newer}, newer than ${older}" "downgrade warning"
  assert_tap_unchanged "publishing ${older} over ${newer}"
done
pass "an older release warns and skips instead of downgrading the tap"

for stanzas in "" '  version "1.0 "
' '  version "1.0.0"
  version "1.0.1"
'; do
  seed_tap_entry "$stanzas"
  publish_guarded 9.9.9
  [ "$status" -eq 1 ] || fail "an unreadable tap version should fail: ${output}"
  assert_contains "$output" "cannot read the version published" "unreadable tap version"
  assert_tap_unchanged "an unreadable tap version"
done
pass "a tap entry without one readable version fails closed"

# The sibling bump lands between this publish's clone and its push.
seed_tap_entry '  version "1.0.0-rc1"
'
printf '# sibling\n' >"${tap_clone}/Formula/other.rb"
git -C "$tap_clone" add Formula/other.rb
git -C "$tap_clone" commit -q -m "sibling bump"
race_bin="${test_root}/race-bin"
mkdir -p "$race_bin"
cat >"${race_bin}/git" <<'SH'
#!/bin/sh
if [ "$1" = push ] && [ ! -e "$GOS_TEST_RACE_FLAG" ]; then
  : >"$GOS_TEST_RACE_FLAG"
  "$GOS_TEST_REAL_GIT" -C "$GOS_TEST_RACE_CLONE" push -q origin HEAD:main
fi
exec "$GOS_TEST_REAL_GIT" "$@"
SH
chmod +x "${race_bin}/git"
GOS_TEST_REAL_GIT="$(command -v git)" GOS_TEST_RACE_FLAG="${test_root}/raced" \
  GOS_TEST_RACE_CLONE="$tap_clone" PATH="${race_bin}:${PATH}" tap_remote="file://${tap_remote}" \
  publish_guarded 1.0.0
[ "$status" -eq 0 ] || fail "a lost push race should be retried: ${output}"
assert_contains "$output" "[rejected]" "tap push race"
git --git-dir="$tap_remote" cat-file -e main:Formula/other.rb || fail "the retry dropped the sibling bump"
assert_contains "$(git --git-dir="$tap_remote" show main:Formula/gos-guard.rb)" '  version "1.0.0"' "upgrade after a race"
pass "an upgrade that loses a push race rebases and retries"

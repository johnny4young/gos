#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/lib.bash
. "${repo_root}/tests/lib.bash"
script="${repo_root}/install.sh"
test_root="$(mktemp -d)"
fake_bin="${test_root}/bin"
gh_bin="${test_root}/gh-bin"
original_path="$PATH"
real_mkdir="$(command -v mkdir)"
real_chmod="$(command -v chmod)"
real_id="$(command -v id)"

cleanup() {
  rm -rf "$test_root"
}
trap cleanup EXIT

mkdir -p "$fake_bin"
write_fake_gh "$gh_bin"

# A PATH without gh. Runners ship gh next to the system tools, so link only the
# tools the installer needs; MSYS copies instead of linking, so use its own bin.
case "$(uname -s)" in
  MINGW* | MSYS* | CYGWIN*) no_gh_path="${fake_bin}:/usr/bin:/bin" ;;
  *)
    mkdir -p "${test_root}/tools-bin"
    for tool in bash sh env grep sed tr tail cut mktemp rm cp mv basename cat; do
      ln -s "$(command -v "$tool")" "${test_root}/tools-bin/${tool}"
    done
    no_gh_path="${fake_bin}:${test_root}/tools-bin"
    ;;
esac
if (PATH="$no_gh_path" && command -v gh) >/dev/null 2>&1; then
  fail "the PATH for missing-gh cases must not contain gh"
fi

cat >"${fake_bin}/curl" <<'FAKE_CURL'
#!/usr/bin/env bash
set -euo pipefail

printf '%s\n' "$*" >>"$GOS_TEST_CURL_ARGS_LOG"
[ -z "${GOS_TEST_TMPDIR_LOG:-}" ] || printf '%s\n' "${TMPDIR:-}" >"$GOS_TEST_TMPDIR_LOG"

output=""
url=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o)
      output="$2"
      shift 2
      ;;
    --proto|--proto-redir|--connect-timeout|--max-time|--retry)
      shift 2
      ;;
    --tlsv1.2|-fsSL)
      shift
      ;;
    *)
      url="$1"
      shift
      ;;
  esac
done

if [ -z "$output" ]; then
  echo "missing curl output path" >&2
  exit 1
fi

printf '%s\n' "$url" >>"$GOS_TEST_URL_LOG"
case "${GOS_TEST_DOWNLOAD_MODE:-ok}" in
  fail)
    echo "curl: (6) Could not resolve host: github.com" >&2
    exit 6
    ;;
  html)
    # A captive portal or proxy answering 200 with a page instead of the script.
    printf '<!DOCTYPE html>\n<html><body>Sign in to the network</body></html>\n' >"$output"
    exit 0
    ;;
  empty)
    : >"$output"
    exit 0
    ;;
esac
cat >"$output" <<'FAKE_GOS'
#!/usr/bin/env bash
GOS_VERSION="0.0.0-test"
echo "fake gos"
FAKE_GOS
FAKE_CURL

cat >"${fake_bin}/sha256sum" <<'FAKE_SHA256SUM'
#!/usr/bin/env bash
set -euo pipefail

printf 'unusedsha  %s\n' "$1"
FAKE_SHA256SUM

cat >"${fake_bin}/shasum" <<'FAKE_SHASUM'
#!/usr/bin/env bash
set -euo pipefail

file=""
for arg in "$@"; do
  file="$arg"
done

printf 'unusedsha  %s\n' "$file"
FAKE_SHASUM

cat >"${fake_bin}/mkdir" <<'FAKE_MKDIR'
#!/usr/bin/env bash
set -euo pipefail

target=""
for arg in "$@"; do
  target="$arg"
done

if [ -n "${GOS_TEST_MKDIR_FAIL_PATH:-}" ] && [ "$target" = "$GOS_TEST_MKDIR_FAIL_PATH" ]; then
  if [ "${GOS_TEST_MKDIR_MODE:-fail}" = "sudo-ok" ] && [ "${GOS_TEST_UNDER_SUDO:-}" = "1" ]; then
    exec "$GOS_TEST_REAL_MKDIR" "$@"
  fi

  echo "fake mkdir failure: $target" >&2
  exit 1
fi

exec "$GOS_TEST_REAL_MKDIR" "$@"
FAKE_MKDIR

cat >"${fake_bin}/sudo" <<'FAKE_SUDO'
#!/usr/bin/env bash
set -euo pipefail

{
  printf 'sudo'
  printf ' %s' "$@"
  printf '\n'
} >>"$GOS_TEST_SUDO_LOG"
GOS_TEST_UNDER_SUDO=1 "$@"
FAKE_SUDO

cat >"${fake_bin}/chmod" <<'FAKE_CHMOD'
#!/usr/bin/env bash
set -euo pipefail

target=""
for arg in "$@"; do
  target="$arg"
done
if [ "${GOS_TEST_CHMOD_FAIL:-0}" = "1" ] && [ "${target##*/}" = "gos" ]; then
  echo "simulated chmod failure: $target" >&2
  exit 1
fi
exec "$GOS_TEST_REAL_CHMOD" "$@"
FAKE_CHMOD

"$real_chmod" +x "${fake_bin}/curl" "${fake_bin}/sha256sum" "${fake_bin}/shasum" \
  "${fake_bin}/mkdir" "${fake_bin}/sudo" "${fake_bin}/chmod"

assert_file_contains() {
  local file="$1" needle="$2" name="$3"
  if ! grep -Fq "$needle" "$file"; then
    fail "${name}: ${file} does not contain '${needle}'"
  fi
}

assert_installed() {
  local bin_dir="$1" name="$2"
  if [ ! -x "${bin_dir}/gos" ]; then
    fail "${name}: gos was not installed as executable"
  fi
  if [ "$("${bin_dir}/gos")" != "fake gos" ]; then
    fail "${name}: installed gos did not run"
  fi
}

assert_not_installed() {
  local bin_dir="$1" name="$2"
  if [ -e "${bin_dir}/gos" ]; then
    fail "${name}: gos was installed unexpectedly"
  fi
}

run_installer() {
  local name="$1" install_kind="$2" strict="default"
  local require_checksum="${GOS_TEST_REQUIRE_CHECKSUM:-}"
  shift 2
  case "${1:-}" in
    default | strict)
      strict="$1"
      shift
      ;;
  esac
  if [ "$strict" = "strict" ]; then
    require_checksum="1"
  fi
  case_dir="${test_root}/${name}"
  url_log="${case_dir}/urls.log"
  curl_args_log="${case_dir}/curl-args.log"
  sudo_log="${case_dir}/sudo.log"
  gh_log="${case_dir}/gh.log"
  gh_env_log="${case_dir}/gh-env.log"
  mkdir_fail_path=""
  mkdir_mode="fail"
  output=""
  status=0

  mkdir -p "$case_dir"
  : >"$url_log"
  : >"$curl_args_log"
  : >"$sudo_log"
  : >"$gh_log"
  : >"$gh_env_log"

  case "$install_kind" in
    existing)
      bin_dir="${case_dir}/bin"
      mkdir -p "$bin_dir"
      ;;
    missing)
      bin_dir="${case_dir}/missing/bin"
      ;;
    sudo-created)
      bin_dir="${case_dir}/sudo/bin"
      mkdir_fail_path="$bin_dir"
      mkdir_mode="sudo-ok"
      ;;
    fail)
      bin_dir="${case_dir}/blocked/bin"
      mkdir_fail_path="$bin_dir"
      mkdir_mode="fail"
      ;;
    relative)
      bin_dir="relative/bin"
      ;;
    dot-component)
      bin_dir="${case_dir}/nested/../bin"
      ;;
    trailing-slash)
      bin_dir="${case_dir}/bin/"
      mkdir -p "${case_dir}/bin"
      ;;
    *)
      fail "unknown install kind: ${install_kind}"
      ;;
  esac

  set +e
  output="$(
    cd "$case_dir"
    PATH="${GOS_TEST_EXTRA_PATH:+${GOS_TEST_EXTRA_PATH}:}${GOS_TEST_BASE_PATH:-${gh_bin}:${fake_bin}:${original_path}}" \
      SHELL="${GOS_TEST_SHELL:-/bin/bash}" \
      GOS_TEST_GH_LOG="$gh_log" \
      GOS_TEST_GH_ENV_LOG="$gh_env_log" \
      GOS_TEST_GH_MODE="${GOS_TEST_GH_MODE:-verified}" \
      GOS_REQUIRE_ATTESTATION="${GOS_TEST_REQUIRE_ATTESTATION:-}" \
      GOS_BIN_DIR="$bin_dir" \
      GOS_TEST_URL_LOG="$url_log" \
      GOS_TEST_CURL_ARGS_LOG="$curl_args_log" \
      GOS_TEST_SUDO_LOG="$sudo_log" \
      GOS_TEST_REAL_MKDIR="$real_mkdir" \
      GOS_TEST_REAL_CHMOD="$real_chmod" \
      GOS_TEST_REAL_ID="$real_id" \
      GOS_TEST_MKDIR_FAIL_PATH="$mkdir_fail_path" \
      GOS_TEST_MKDIR_MODE="$mkdir_mode" \
      GOS_TEST_CHMOD_FAIL="${GOS_TEST_CHMOD_FAIL:-0}" \
      GOS_TEST_DOWNLOAD_MODE="${GOS_TEST_DOWNLOAD_MODE:-ok}" \
      GOS_REQUIRE_CHECKSUM="$require_checksum" \
      bash "${script_under_test:-$script}" "$@" 2>&1
  )"
  status=$?
  set -e
}
script_under_test=""

run_installer "unexpected_argument" "existing" default unexpected
assert_status 2 "$status" "unexpected installer argument" "$output"
assert_contains "$output" "unexpected argument: unexpected" "unexpected installer argument"
assert_contains "$output" "Usage: install.sh" "unexpected installer argument usage"
assert_not_installed "$bin_dir" "unexpected installer argument"
[ ! -s "$url_log" ] || fail "unexpected installer argument should fail before downloading"
pass "installer rejects positional arguments before download"

GOS_TEST_REQUIRE_CHECKSUM=required run_installer "invalid_checksum_policy" "existing"
assert_nonzero_status "$status" "invalid checksum policy" "$output"
assert_contains "$output" "GOS_REQUIRE_CHECKSUM='required' must be unset, '1', or 'feed'" "invalid checksum policy"
assert_not_installed "$bin_dir" "invalid checksum policy"
[ ! -s "$url_log" ] || fail "invalid checksum policy should fail before downloading"
pass "installer rejects unknown checksum policies before download"

run_installer "relative_bin" "relative"
assert_nonzero_status "$status" "relative GOS_BIN_DIR" "$output"
assert_contains "$output" "must be an absolute path" "relative GOS_BIN_DIR"
assert_not_installed "${case_dir}/${bin_dir}" "relative GOS_BIN_DIR"
[ ! -s "$url_log" ] || fail "relative GOS_BIN_DIR should fail before downloading"
pass "installer rejects relative GOS_BIN_DIR before download"

run_installer "dot_component_bin" "dot-component"
assert_nonzero_status "$status" "dot-component GOS_BIN_DIR" "$output"
assert_contains "$output" "must not contain . or .. path components" "dot-component GOS_BIN_DIR"
assert_not_installed "$bin_dir" "dot-component GOS_BIN_DIR"
[ ! -s "$url_log" ] || fail "dot-component GOS_BIN_DIR should fail before downloading"
pass "installer rejects ambiguous GOS_BIN_DIR components before download"

GOS_TEST_DOWNLOAD_MODE=fail run_installer "download_failure" "existing"
assert_nonzero_status "$status" "download failure" "$output"
assert_contains "$output" "Error: could not download gos from" "download failure message"
assert_contains "$output" "try again in a moment" "download failure hint"
assert_not_installed "$bin_dir" "download failure"
pass "installer reports a failed download with a next step"

GOS_TEST_DOWNLOAD_MODE=html run_installer "download_html" "existing"
assert_nonzero_status "$status" "html download" "$output"
assert_contains "$output" "is not a gos script" "html download rejected"
assert_not_installed "$bin_dir" "html download"
pass "installer refuses a captive-portal page in place of the script"

GOS_TEST_DOWNLOAD_MODE=empty run_installer "download_empty" "existing"
assert_nonzero_status "$status" "empty download" "$output"
assert_contains "$output" "downloaded gos script is empty" "empty download rejected"
assert_not_installed "$bin_dir" "empty download"
pass "installer refuses an empty download"

GOS_TEST_EXTRA_PATH="${test_root}/trailing_slash/bin" run_installer "trailing_slash" "trailing-slash"
assert_status 0 "$status" "trailing slash" "$output"
assert_installed "${case_dir}/bin" "trailing slash"
assert_contains "$output" "gos installed to ${case_dir}/bin/gos" "trailing slash normalized in output"
assert_not_contains "$output" "Add gos to your PATH" "trailing slash must not defeat the PATH check"
pass "a trailing slash in GOS_BIN_DIR is normalized"

run_installer "missing_custom_bin" "missing"
assert_status 0 "$status" "missing custom bin" "$output"
assert_installed "$bin_dir" "missing custom bin"
assert_file_contains "$url_log" "https://raw.githubusercontent.com/johnny4young/gos/main/gos.sh" "missing custom bin"
pass "missing custom GOS_BIN_DIR is created"

run_installer "existing_bin" "existing"
assert_status 0 "$status" "existing bin" "$output"
assert_installed "$bin_dir" "existing bin"
# The post-install message lists concrete next steps, and warns when
# the install dir is not on PATH (the test bin dir never is).
assert_contains "$output" "Next steps:" "existing bin prints next steps"
assert_contains "$output" "gos latest" "existing bin suggests installing Go"
assert_contains "$output" "Add Go to your PATH now and in your shell profile:" "existing bin suggests the Go PATH step"
# shellcheck disable=SC2016 # The command is printed, not run.
assert_contains "$output" '      eval "$(gos env)"' "existing bin prints the Go PATH command"
assert_contains "$output" "gos completions" "existing bin suggests enabling completions"
assert_contains "$output" "gos help" "existing bin points to help"
assert_contains "$output" "not there yet" "existing bin warns when the bin dir is off PATH"
GOS_TEST_SHELL=/usr/bin/fish run_installer "next_steps_fish" "existing"
assert_status 0 "$status" "fish next steps" "$output"
assert_contains "$output" "      gos env --fish | source" "fish next steps print the Go PATH command"
assert_not_contains "$output" 'eval "' "fish next steps have no POSIX command"
pass "existing GOS_BIN_DIR still works and prints next steps"

chmod_case_dir="${test_root}/chmod_failure"
mkdir -p "${chmod_case_dir}/bin"
cat >"${chmod_case_dir}/bin/gos" <<'OLD_GOS'
#!/usr/bin/env bash
echo "old gos"
OLD_GOS
chmod +x "${chmod_case_dir}/bin/gos"
GOS_TEST_CHMOD_FAIL=1 run_installer "chmod_failure" "existing"
assert_nonzero_status "$status" "downloaded gos chmod failure" "$output"
assert_contains "$output" "failed to make the downloaded gos executable before installation" "downloaded gos chmod failure"
[ "$("${bin_dir}/gos")" = "old gos" ] || fail "downloaded gos chmod failure replaced the previous executable"
pass "installer applies executable mode before replacing the current gos"

run_installer "sudo_created_bin" "sudo-created"
assert_status 0 "$status" "sudo-created bin" "$output"
assert_installed "$bin_dir" "sudo-created bin"
assert_file_contains "$sudo_log" "sudo mkdir -p ${bin_dir}" "sudo-created bin"
pass "GOS_BIN_DIR creation retries with sudo"

run_installer "failed_bin" "fail"
assert_nonzero_status "$status" "failed bin" "$output"
assert_contains "$output" "failed to create GOS_BIN_DIR" "failed bin"
assert_not_installed "$bin_dir" "failed bin"
assert_file_contains "$sudo_log" "sudo mkdir -p ${bin_dir}" "failed bin"
pass "GOS_BIN_DIR creation failure aborts before install"

run_installer "unpinned_default_warns" "existing"
assert_status 0 "$status" "unpinned default" "$output"
assert_contains "$output" "Warning: no release checksum configured" "unpinned default"
assert_installed "$bin_dir" "unpinned default"
pass "unpinned installer warns but proceeds by default"

run_installer "unpinned_strict" "existing" "strict"
assert_nonzero_status "$status" "unpinned strict" "$output"
assert_contains "$output" "GOS_REQUIRE_CHECKSUM=1 but this installer is not release-pinned" "unpinned strict"
assert_contains "$output" "install.sh | GOS_REQUIRE_CHECKSUM=1 bash" "the suggested command must keep the policy"
assert_not_installed "$bin_dir" "unpinned strict"
pass "GOS_REQUIRE_CHECKSUM=1 fails closed for unpinned installers"

# The release workflow patches GOS_RELEASE_TAG/GOS_EXPECTED_SHA256 the same way
# these seds do, so this exercises the path every release-asset user runs.
# The fake sha256sum reports 'unusedsha' for any file.
pinned_script="${test_root}/install-pinned.sh"
sed -e 's|^GOS_RELEASE_TAG=.*|GOS_RELEASE_TAG="v9.9.9"|' \
  -e 's|^GOS_EXPECTED_SHA256=.*|GOS_EXPECTED_SHA256="unusedsha"|' \
  "$script" >"$pinned_script"
script_under_test="$pinned_script"
run_installer "pinned_verified" "existing"
assert_status 0 "$status" "pinned verified" "$output"
assert_contains "$output" "Checksum verified." "pinned verified"
assert_installed "$bin_dir" "pinned verified"
assert_file_contains "$url_log" "https://github.com/johnny4young/gos/releases/download/v9.9.9/gos.sh" "pinned verified"
download_args="$(tail -n 1 "$curl_args_log")"
assert_contains "$download_args" "--proto =https" "installer HTTPS protocol"
assert_contains "$download_args" "--proto-redir =https" "installer redirect protocol"
assert_contains "$download_args" "--tlsv1.2" "installer TLS floor"
assert_contains "$download_args" "--connect-timeout 15" "installer connect timeout"
assert_contains "$download_args" "--max-time 60" "installer total transfer timeout"
assert_contains "$download_args" "--retry 2" "installer retry policy"
# install.sh cannot share code with gos.sh (it runs before gos.sh exists), so
# keep the hardening flags identical by assertion instead.
shared_curl_flags="--proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 15"
grep -Fq -- "$shared_curl_flags" "$script" || fail "install.sh must keep the shared curl hardening flags: ${shared_curl_flags}"
grep -Fq -- "$shared_curl_flags" "${repo_root}/gos.sh" || fail "gos.sh must keep the shared curl hardening flags: ${shared_curl_flags}"
grep -Fq -- "--secure-protocol=TLSv1_2" "$script" || fail "install.sh wget path must enforce the TLS 1.2 floor"
grep -Fq -- "-e netrc=off" "$script" || fail "install.sh wget path must not read ~/.netrc"
pass "release-pinned installer downloads the release asset and verifies its checksum"

pinned_bad_script="${test_root}/install-pinned-bad.sh"
sed -e 's|^GOS_RELEASE_TAG=.*|GOS_RELEASE_TAG="v9.9.9"|' \
  -e 's|^GOS_EXPECTED_SHA256=.*|GOS_EXPECTED_SHA256="1111111111111111111111111111111111111111111111111111111111111111"|' \
  "$script" >"$pinned_bad_script"
script_under_test="$pinned_bad_script"
run_installer "pinned_mismatch" "existing"
assert_nonzero_status "$status" "pinned mismatch" "$output"
assert_contains "$output" "checksum mismatch" "pinned mismatch"
assert_not_installed "$bin_dir" "pinned mismatch"
[ ! -s "$gh_log" ] || fail "a checksum mismatch must stop before gh runs"
pass "release-pinned installer aborts on checksum mismatch"

script_under_test="$pinned_script"
for policy in "" 0 1; do
  GH_HOST=github.corp.example GOS_TEST_REQUIRE_ATTESTATION="$policy" \
    run_installer "attestation_verified_${policy:-unset}" "existing"
  assert_status 0 "$status" "verified attestation (policy '${policy}')" "$output"
  assert_contains "$output" "Verifying the release attestation..." "verified attestation progress"
  assert_contains "$output" "Attestation verified (johnny4young/gos/.github/workflows/release.yml)." "verified attestation"
  assert_installed "$bin_dir" "verified attestation"
  [ "$(wc -l <"$gh_log" | tr -d ' ')" = "1" ] || fail "gh must run exactly once: $(cat "$gh_log")"
  grep -qE '^GH_HOST=github\.com attestation verify --repo johnny4young/gos --signer-workflow johnny4young/gos/\.github/workflows/release\.yml --deny-self-hosted-runners -- [^ ].*/gos$' "$gh_log" \
    || fail "install.sh must pin GH_HOST, the repository and the signer workflow: $(cat "$gh_log")"
done
pass "release-pinned installer verifies the build attestation with the pinned signer workflow"

for mode in failed wrong-signer crlf-failed unknown unreadable tuf-blocked no-trusted-root old-trusted-root; do
  mkdir -p "${test_root}/attestation_${mode}/bin"
  printf 'old gos\n' >"${test_root}/attestation_${mode}/bin/gos"
  GOS_TEST_GH_MODE="$mode" run_installer "attestation_${mode}" "existing"
  assert_status 1 "$status" "attestation ${mode}" "$output"
  assert_contains "$output" "Error: release attestation verification failed (" "attestation ${mode}"
  assert_contains "$output" "). Aborting." "attestation ${mode} detail"
  case "$mode" in
    unreadable) assert_contains "$output" "Set TMPDIR to a directory gh can open" "attestation ${mode} next step" ;;
    *-trusted-root | tuf-blocked) assert_contains "$output" "Update gh, or allow access to" "attestation ${mode} next step" ;;
    *) assert_not_contains "$output" "Update gh" "attestation ${mode} is a real failure" ;;
  esac
  [ "$(cat "${bin_dir}/gos")" = "old gos" ] || fail "attestation ${mode} replaced the existing gos"
  for leftover in "${bin_dir}"/.gos.new.*; do
    [ ! -e "$leftover" ] || fail "attestation ${mode} left a staged file: ${leftover}"
  done
done
pass "a failed attestation aborts and keeps the existing gos"

for mode in unauthenticated unsupported unknown-flag network offline tls reset eof unexpected-eof missing; do
  base_path=""
  detail=""
  if [ "$mode" = "missing" ]; then
    base_path="$no_gh_path"
    detail="gh CLI not installed"
  fi
  for policy in "" 0; do
    GOS_TEST_GH_MODE="$mode" GOS_TEST_BASE_PATH="$base_path" GOS_TEST_REQUIRE_ATTESTATION="$policy" \
      run_installer "attestation_${mode}_${policy:-unset}" "existing"
    assert_status 0 "$status" "attestation ${mode}" "$output"
    assert_contains "$output" "Warning: release attestation not verified (${detail}" "attestation ${mode} warning"
    assert_not_contains "$output" "Attestation verified" "attestation ${mode}"
    assert_installed "$bin_dir" "attestation ${mode}"
  done
  GOS_TEST_GH_MODE="$mode" GOS_TEST_BASE_PATH="$base_path" GOS_TEST_REQUIRE_ATTESTATION=1 \
    run_installer "attestation_${mode}_required" "existing"
  assert_status 1 "$status" "attestation ${mode} required" "$output"
  assert_contains "$output" "Error: GOS_REQUIRE_ATTESTATION=1 but the release attestation could not be verified (${detail}" "attestation ${mode} required"
  assert_not_installed "$bin_dir" "attestation ${mode} required"
done
pass "an unavailable attestation check warns, and aborts under GOS_REQUIRE_ATTESTATION=1"

GOS_TEST_REQUIRE_ATTESTATION=yes run_installer "attestation_invalid_policy" "existing"
assert_status 1 "$status" "invalid attestation policy" "$output"
assert_contains "$output" "GOS_REQUIRE_ATTESTATION='yes' must be unset, '0', or '1'" "invalid attestation policy"
[ ! -s "$url_log" ] || fail "an invalid attestation policy should fail before downloading"
pass "installer rejects unknown attestation policies before download"

# Fake id so cache-isolation tests do not depend on the runner's real uid.
id_bin="${test_root}/id-bin"
mkdir -p "$id_bin"
cat >"${id_bin}/id" <<'FAKE_ID'
#!/usr/bin/env bash
if [ "${1:-}" = "-u" ] && [ -n "${GOS_TEST_UID:-}" ]; then
  printf '%s\n' "$GOS_TEST_UID"
  exit 0
fi
exec "$GOS_TEST_REAL_ID" "$@"
FAKE_ID
"$real_chmod" +x "${id_bin}/id"

# An isolated run points both variables at one temporary .../gh, never at the caller's.
assert_isolated_gh_env() {
  local line="$1" cache="${1#XDG_CACHE_HOME=}"
  cache="${cache%% XDG_STATE_HOME=*}"
  case "$cache" in
    "${test_root}"/*caller-*) fail "isolated gh must not use the caller's cache: ${line}" ;;
    */gh) ;;
    *) fail "isolated gh cache must live in a temporary .../gh: ${line}" ;;
  esac
  [ "$line" = "XDG_CACHE_HOME=${cache} XDG_STATE_HOME=${cache}" ] \
    || fail "isolated gh cache and state must share that directory: ${line}"
}

caller_cache="${test_root}/caller-cache"
caller_state="${test_root}/caller-state"
expected_caller_env="XDG_CACHE_HOME=${caller_cache} XDG_STATE_HOME=${caller_state}"

GOS_TEST_EXTRA_PATH="$id_bin" GOS_TEST_UID=1000 \
  XDG_CACHE_HOME="$caller_cache" XDG_STATE_HOME="$caller_state" \
  run_installer "attestation_cache_nonroot" "existing"
assert_status 0 "$status" "non-root caller gh cache" "$output"
assert_contains "$output" "Attestation verified" "non-root caller gh cache"
assert_installed "$bin_dir" "non-root caller gh cache"
[ "$(wc -l <"$gh_log" | tr -d ' ')" = "1" ] || fail "a working caller cache must run gh once: $(cat "$gh_log")"
[ "$(cat "$gh_env_log")" = "$expected_caller_env" ] \
  || fail "non-root installer must keep caller XDG cache/state: $(cat "$gh_env_log")"
pass "non-root installer uses the caller's gh Sigstore cache"

GOS_TEST_EXTRA_PATH="$id_bin" GOS_TEST_UID=1000 \
  GOS_TEST_CALLER_CACHE="$caller_cache" \
  XDG_CACHE_HOME="$caller_cache" XDG_STATE_HOME="$caller_state" \
  GOS_TEST_GH_MODE=unusable-caller-cache \
  run_installer "attestation_cache_nonroot_fallback" "existing"
assert_status 0 "$status" "non-root unusable gh cache fallback" "$output"
assert_contains "$output" "Attestation verified" "non-root unusable gh cache fallback"
assert_installed "$bin_dir" "non-root unusable gh cache fallback"
[ "$(wc -l <"$gh_log" | tr -d ' ')" = "2" ] || fail "unusable caller cache must retry gh once: $(cat "$gh_log")"
[ "$(sed -n '1p' "$gh_env_log")" = "$expected_caller_env" ] \
  || fail "first non-root attempt must use caller XDG cache/state: $(cat "$gh_env_log")"
assert_isolated_gh_env "$(sed -n '2p' "$gh_env_log")"
pass "non-root installer falls back to an isolated gh cache when the caller cache fails"

# Under sudo with the user's HOME, gh would leave a root-owned cache there.
root_caller_cache="${test_root}/root-caller-cache"
root_caller_state="${test_root}/root-caller-state"
GOS_TEST_EXTRA_PATH="$id_bin" GOS_TEST_UID=0 \
  XDG_CACHE_HOME="$root_caller_cache" XDG_STATE_HOME="$root_caller_state" \
  GOS_TEST_GH_MODE=writes-cache \
  run_installer "attestation_cache_root" "existing"
assert_status 0 "$status" "root gh cache" "$output"
assert_contains "$output" "Attestation verified" "root gh cache"
[ ! -e "$root_caller_cache" ] && [ ! -e "$root_caller_state" ] \
  || fail "root installer must not write to the caller's cache or state directory"
[ "$(wc -l <"$gh_log" | tr -d ' ')" = "1" ] || fail "root installer must run gh once: $(cat "$gh_log")"
assert_isolated_gh_env "$(cat "$gh_env_log")"
pass "root installer keeps the gh cache in its temporary directory"

write_fake_owner_stat "$id_bin"
for scenario in user root-only nonroot not-a-dir shared-tmp; do
  name="tmpdir_${scenario}"
  mkdir -p "${test_root}/${name}"
  set_tmpdir_scenario "$scenario" "${test_root}/${name}" || continue
  TMPDIR="$tmpdir" GOS_TEST_EXTRA_PATH="$id_bin" GOS_TEST_UID="$uid" GOS_TEST_USER_DIR="$user_dir" \
    GOS_TEST_TMPDIR_LOG="${test_root}/${name}/tmpdir.log" run_installer "$name" "existing"
  assert_status 0 "$status" "$name" "$output"
  assert_installed "$bin_dir" "$name"
  assert_tmpdir_scenario "$output" "$(cat "$curl_args_log")" "$(cat "${test_root}/${name}/tmpdir.log")" "$name"
done
pass "root installer downloads only where root alone can change files"

case "$(uname -s)" in
  MINGW* | MSYS* | CYGWIN*) ;;
  *)
    mkdir -p "${test_root}/only-id"
    cp "${id_bin}/id" "${test_root}/only-id/id"
    TMPDIR="$test_root" GOS_TEST_EXTRA_PATH="${test_root}/only-id" GOS_TEST_BASE_PATH="$no_gh_path" GOS_TEST_UID=0 \
      run_installer "tmpdir_unchecked" "existing"
    assert_status 0 "$status" "TMPDIR without stat and find" "$output"
    assert_contains "$output" "root needs stat and find to check TMPDIR (${test_root}), so it uses /tmp" "TMPDIR without stat and find"
    pass "root installer says when it cannot check TMPDIR"
    ;;
esac

for uid in 0 1000; do
  root_note=""
  [ "$uid" != "0" ] || root_note=" and only root can change"
  GOS_TEST_EXTRA_PATH="$id_bin" GOS_TEST_UID="$uid" GOS_TEST_GH_MODE=unreadable \
    run_installer "attestation_unreadable_${uid}" "existing"
  assert_status 1 "$status" "gh as uid ${uid} that cannot open the download" "$output"
  assert_contains "$output" "Set TMPDIR to a directory gh can open${root_note}, then retry." "TMPDIR hint as uid ${uid}"
done
pass "installer suggests a TMPDIR that both gh and the account can use"

# Without HOME, gh falls back to a shared temp cache and a state dir under the current one.
HOME='' GOS_TEST_EXTRA_PATH="$id_bin" GOS_TEST_UID=1000 \
  XDG_CACHE_HOME="$caller_cache" XDG_STATE_HOME="" \
  run_installer "attestation_cache_no_home" "existing"
assert_status 0 "$status" "gh cache without HOME" "$output"
[ "$(wc -l <"$gh_log" | tr -d ' ')" = "1" ] || fail "installer without HOME must run gh once: $(cat "$gh_log")"
assert_isolated_gh_env "$(cat "$gh_env_log")"
pass "installer without HOME keeps the gh cache in its temporary directory"

for mode in failed wrong-signer; do
  GOS_TEST_EXTRA_PATH="$id_bin" GOS_TEST_UID=1000 \
    XDG_CACHE_HOME="$caller_cache" XDG_STATE_HOME="$caller_state" \
    GOS_TEST_GH_MODE="$mode" \
    run_installer "attestation_cache_nonroot_${mode}" "existing"
  assert_status 1 "$status" "non-root ${mode}" "$output"
  assert_not_installed "$bin_dir" "non-root ${mode}"
  [ "$(wc -l <"$gh_log" | tr -d ' ')" = "1" ] \
    || fail "non-root ${mode} must not retry gh: $(cat "$gh_log")"
  [ "$(cat "$gh_env_log")" = "$expected_caller_env" ] \
    || fail "non-root ${mode} must use caller XDG cache/state: $(cat "$gh_env_log")"
done
GOS_TEST_EXTRA_PATH="$id_bin" GOS_TEST_UID=1000 \
  XDG_CACHE_HOME="$caller_cache" XDG_STATE_HOME="$caller_state" \
  GOS_TEST_GH_MODE=no-trusted-root \
  run_installer "attestation_cache_nonroot_no_trusted_root" "existing"
assert_status 1 "$status" "non-root no-trusted-root" "$output"
assert_not_installed "$bin_dir" "non-root no-trusted-root"
assert_contains "$output" "Update gh, or allow access to" "non-root no-trusted-root hint"
[ "$(wc -l <"$gh_log" | tr -d ' ')" = "2" ] \
  || fail "non-root no-trusted-root must retry gh exactly once: $(cat "$gh_log")"
pass "non-root installer retries only trust-root failures, not verification failures"

GOS_TEST_EXTRA_PATH="$id_bin" GOS_TEST_UID=1000 \
  GOS_TEST_CALLER_CACHE="$caller_cache" \
  XDG_CACHE_HOME="$caller_cache" XDG_STATE_HOME="$caller_state" \
  GOS_TEST_GH_MODE=unusable-caller-cache-offline \
  run_installer "attestation_cache_nonroot_retry_offline" "existing"
assert_status 1 "$status" "non-root offline retry" "$output"
assert_not_installed "$bin_dir" "non-root offline retry"
assert_contains "$output" "Update gh, or allow access to" "non-root offline retry hint"
pass "an unavailable retry does not soften a trust-root failure"

# curl | bash: gh must not swallow the rest of the script from stdin.
stdin_dir="${test_root}/attestation_stdin"
mkdir -p "${stdin_dir}/bin"
output="$({
  cat "$pinned_script"
  echo 'echo STDIN_INTACT'
} | PATH="${gh_bin}:${fake_bin}:${original_path}" \
  GOS_BIN_DIR="${stdin_dir}/bin" GOS_REQUIRE_CHECKSUM="" GOS_REQUIRE_ATTESTATION="" \
  GOS_TEST_URL_LOG="${stdin_dir}/urls.log" GOS_TEST_CURL_ARGS_LOG="${stdin_dir}/curl.log" \
  GOS_TEST_SUDO_LOG="${stdin_dir}/sudo.log" GOS_TEST_GH_LOG="${stdin_dir}/gh.log" GOS_TEST_GH_MODE=reads-stdin \
  GOS_TEST_REAL_MKDIR="$real_mkdir" GOS_TEST_REAL_CHMOD="$real_chmod" bash 2>&1)" \
  || fail "piped installer failed: ${output}"
assert_contains "$output" "Attestation verified" "piped installer"
assert_contains "$output" "STDIN_INTACT" "gh must not read the piped installer"
pass "gh does not consume an installer piped to bash"

script_under_test=""
for policy in "" 0; do
  GOS_TEST_GH_MODE=failed GOS_TEST_REQUIRE_ATTESTATION="$policy" run_installer "from_main_${policy:-unset}" "existing"
  assert_status 0 "$status" "main installer" "$output"
  assert_not_contains "$output" "ttestation" "main installer output"
  assert_installed "$bin_dir" "main installer"
  [ ! -s "$gh_log" ] || fail "the main installer has no attestation to check"
done
GOS_TEST_REQUIRE_ATTESTATION=1 run_installer "attestation_main_required" "existing"
assert_status 1 "$status" "main installer with a required attestation" "$output"
assert_contains "$output" "GOS_REQUIRE_ATTESTATION=1 but this installer is not release-pinned" "main installer with a required attestation"
assert_contains "$output" "install.sh | GOS_REQUIRE_ATTESTATION=1 bash" "the suggested command must keep the policy"
[ ! -s "$url_log" ] || fail "a required attestation should fail before downloading from main"
pass "the main installer skips the attestation, and refuses to run when it is required"

# install.sh runs before gos.sh is trusted, so it carries its own copy.
function_copy() { sed -n "/^$1() {/,/^}/p" "$2"; }
for name in _gos_verify_release_attestation _gh_lacks_trust_root _gh_trust_root_hint _gh_download_hint \
  _gos_verify_release_attestation_isolating _gos_path_uid _gos_dirname _gos_is_root \
  _gos_only_root_can_replace_in _gos_root_only_dir _gos_make_work_dir; do
  [ -n "$(function_copy "$name" "$script")" ] || fail "install.sh must define ${name}"
  [ "$(function_copy "$name" "$script")" = "$(function_copy "$name" "${repo_root}/gos.sh")" ] \
    || fail "${name} differs between install.sh and gos.sh"
done
pass "install.sh and gos.sh share an identical attestation verifier and work directory rule"

# Under a restrictive umask (0077), install.sh must still install 0755 on POSIX
# filesystems and leave no sibling staging residue inside GOS_BIN_DIR.
umask_mode=$(
  umask 0077
  run_installer "restrictive_umask" "existing"
  [ "$status" -eq 0 ] || exit 1
  stat -c '%a' "${bin_dir}/gos" 2>/dev/null || stat -f '%Lp' "${bin_dir}/gos"
)
case "$(uname -s)" in
  MINGW* | MSYS* | CYGWIN*)
    [ -x "${test_root}/restrictive_umask/bin/gos" ] || fail "install.sh did not leave an executable gos under umask 0077"
    skip_assertion "POSIX group/other 0755 mode bits are not modeled on Windows NTFS"
    ;;
  *)
    [ "$umask_mode" = "755" ] || fail "install.sh must apply explicit 0755 mode under umask 0077, got ${umask_mode}"
    ;;
esac
for leftover in "${test_root}/restrictive_umask/bin"/.gos.new.*; do
  [ ! -e "$leftover" ] || fail "install.sh left staging sibling behind: ${leftover}"
done
pass "install.sh installs with explicit 0755 mode under umask 0077 and leaves no staging residue"

#!/usr/bin/env bash
# Shared helpers for gos shell tests. Keep these portable for macOS bash 3.2.

# A developer's exported values would change the minimum version of each/bisect.
unset GOWORK GO111MODULE

fail() {
  printf 'not ok - %s\n' "$*" >&2
  exit 1
}

pass() {
  printf 'ok - %s\n' "$*"
}

# A skipped assertion is not proof of validation. The runner supplies a private
# per-suite marker so nested test commands cannot hide that distinction in stdout.
skip_assertion() {
  printf 'skip - %s\n' "$*"
  if [ -n "${GOS_TEST_ASSERTION_SKIP_FILE:-}" ]; then
    printf 'skipped\n' >>"$GOS_TEST_ASSERTION_SKIP_FILE" || fail 'cannot record skipped assertion'
  fi
}

assert_contains() {
  local haystack="$1" needle="$2" name="$3"
  case "$haystack" in
    *"$needle"*) ;;
    *) fail "${name}: missing '${needle}'. Output: ${haystack}" ;;
  esac
}

assert_not_contains() {
  local haystack="$1" needle="$2" name="$3"
  case "$haystack" in
    *"$needle"*) fail "${name}: unexpected '${needle}'. Output: ${haystack}" ;;
  esac
}

# True when text holds a control character other than a newline (C1 included), a
# bidi or line separator character, or a line starting with $2, which a payload
# smuggled in after a newline.
has_terminal_controls() {
  local LC_ALL=C text="$1" injected="${2:-}"
  case "${text//$'\n'/}" in
    *[$'\001'-$'\037'$'\177']* | *$'\302'[$'\200'-$'\237']*) return 0 ;;
    *$'\342\200'[$'\250'-$'\256']* | *$'\342\201'[$'\246'-$'\251']*) return 0 ;;
  esac
  [ -n "$injected" ] || return 1
  case $'\n'"$text" in *$'\n'"$injected"*) return 0 ;; esac
  return 1
}

for sample in $'a\033[31m' $'a\a' $'a\177' $'a\302\2332J' $'a\nFORGED' \
  $'a\342\200\250' $'a\342\200\256' $'a\342\201\246'; do
  has_terminal_controls "$sample" FORGED || fail 'has_terminal_controls missed a payload'
done
for sample in $'caf\303\251' $'\360\237\230\200' $'a\342\200\214b' $'\342\200\224\342\200\246' $'a\nb FORGED'; do
  ! has_terminal_controls "$sample" FORGED || fail 'has_terminal_controls flagged ordinary text'
done
unset sample

assert_terminal_safe() {
  local text="$1" name="$2"
  if has_terminal_controls "$text" FORGED; then
    fail "${name}: output can drive the terminal: $(printf '%s' "$text" | cat -v)"
  fi
}

# 15 KB of ESC: about a second per command, or over a minute on Bash 3.2 if one
# substitutes in it, so the limit in assert_fast has room for a slow machine.
# shellcheck disable=SC2034 # used by the suites that source this file
long_payload=$(printf '%15000s' '' | tr ' ' '\033')
assert_fast() {
  local elapsed="$1" name="$2"
  [ "$elapsed" -lt 20 ] || fail "${name} took ${elapsed}s with a long payload"
}

assert_status() {
  local expected="$1" actual="$2" name="$3" output_text="$4"
  if [ "$actual" -ne "$expected" ]; then
    fail "${name}: expected status ${expected}, got ${actual}. Output: ${output_text}"
  fi
}

assert_nonzero_status() {
  local actual="$1" name="$2" output_text="$3"
  if [ "$actual" -eq 0 ]; then
    fail "${name}: expected non-zero status. Output: ${output_text}"
  fi
}

assert_json() {
  local json="$1" name="$2"
  if command -v jq >/dev/null 2>&1; then
    printf '%s\n' "$json" | jq -e . >/dev/null || fail "${name}: output is not valid JSON: ${json}"
  elif command -v python3 >/dev/null 2>&1; then
    printf '%s\n' "$json" | python3 -c 'import json, sys; json.load(sys.stdin)' >/dev/null \
      || fail "${name}: output is not valid JSON: ${json}"
  else
    skip_assertion "${name}: JSON validation skipped (jq/python3 unavailable)"
  fi
}

assert_file() {
  [ -f "$1" ] || fail "missing required file $1"
}

assert_file_contains() {
  local file="$1" text="$2"
  grep -Fq -- "$text" "$file" || fail "$file must contain $text"
}

assert_file_not_contains() {
  local file="$1" text="$2"
  if grep -Fq -- "$text" "$file"; then
    fail "$file must not contain $text"
  fi
}

sha256_file() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | cut -d' ' -f1
  else
    shasum -a 256 "$1" | cut -d' ' -f1
  fi
}

# Fake gh for release attestation outcomes, selected with GOS_TEST_GH_MODE.
write_fake_gh() {
  local dir="$1"
  mkdir -p "$dir"
  cat >"${dir}/gh" <<'FAKE_GH'
#!/usr/bin/env bash
# Messages copy what gh 2.107 prints when its output is captured.
printf 'GH_HOST=%s %s\n' "${GH_HOST:-}" "$*" >>"$GOS_TEST_GH_LOG"
if [ -n "${GOS_TEST_GH_ENV_LOG:-}" ]; then
  printf 'XDG_CACHE_HOME=%s XDG_STATE_HOME=%s\n' "${XDG_CACHE_HOME:-}" "${XDG_STATE_HOME:-}" >>"$GOS_TEST_GH_ENV_LOG"
fi
api='https://api.github.com/repos/johnny4young/gos/attestations/sha256:aaaa'
case "${GOS_TEST_GH_MODE:-verified}" in
  verified) exit 0 ;;
  failed) printf '\nError: HTTP 404: Not Found (%s)\n' "$api" >&2; exit 1 ;;
  wrong-signer) printf '\nError: verifying with issuer "sigstore.dev"\n' >&2; exit 1 ;;
  crlf-failed) printf '\r\nError: verifying with issuer "sigstore.dev"\r\n\r\n' >&2; exit 1 ;;
  unknown) echo "Error: unexpected stuff from the rate service" >&2; exit 1 ;;
  unsupported) echo 'unknown command "attestation" for "gh"' >&2; exit 1 ;;
  unknown-flag) echo "unknown flag: --deny-self-hosted-runners" >&2; exit 1 ;;
  unauthenticated) echo "To get started with GitHub CLI, please run:  gh auth login" >&2; exit 4 ;;
  network) printf 'Error: Get "%s": proxyconnect tcp: dial tcp 127.0.0.1:9: connect: connection refused\n' "$api" >&2; exit 1 ;;
  offline) printf 'error connecting to api.github.com\ncheck your internet connection or https://githubstatus.com\n' >&2; exit 1 ;;
  tls) printf 'Error: Get "%s": tls: failed to verify certificate: x509: certificate signed by unknown authority\n' "$api" >&2; exit 1 ;;
  reset) printf 'Error: Get "%s": read tcp 10.0.0.2:50000->140.82.112.5:443: read: operation timed out\n' "$api" >&2; exit 1 ;;
  eof) printf 'Error: Get "%s": EOF\n' "$api" >&2; exit 1 ;;
  unexpected-eof) printf 'Error: Get "%s": unexpected EOF\n' "$api" >&2; exit 1 ;;
  unreadable) printf '\nError: failed to open local artifact: open /tmp/gos: no such file or directory\n' >&2; exit 1 ;;
  # gh prints these for genuine and tampered files alike, so they must stay failures.
  no-trusted-root) echo 'error creating Sigstore verifier: no valid Sigstore verifiers could be initialized' >&2; exit 1 ;;
  old-trusted-root) printf '\nError: failed to find recognized issuer from bundle content: failed to create Public Good Sigstore verifier: failed to get trusted root: unsupported tlog public key type: PKIX_ED25519\n' >&2; exit 1 ;;
  tuf-blocked) echo 'error creating Sigstore verifier: failed to create TUF client: tuf refresh failed: Get "https://tuf-repo-cdn.sigstore.dev/13.root.json": proxyconnect tcp: dial tcp 127.0.0.1:9: connect: connection refused' >&2; exit 1 ;;
  unusable-caller-cache)
    if [ "${XDG_CACHE_HOME:-}" = "${GOS_TEST_CALLER_CACHE:-}" ]; then
      echo 'error creating Sigstore verifier: no valid Sigstore verifiers could be initialized' >&2
      exit 1
    fi
    mkdir -p "${XDG_CACHE_HOME}/gh" "${XDG_STATE_HOME}/gh"
    ;;
  unusable-caller-cache-offline)
    if [ "${XDG_CACHE_HOME:-}" = "${GOS_TEST_CALLER_CACHE:-}" ]; then
      echo 'error creating Sigstore verifier: no valid Sigstore verifiers could be initialized' >&2
    else
      echo 'error connecting to api.github.com' >&2
    fi
    exit 1
    ;;
  writes-cache) mkdir -p "${XDG_CACHE_HOME}/gh" "${XDG_STATE_HOME}/gh" ;;
  reads-stdin) cat >/dev/null; exit 0 ;;
esac
FAKE_GH
  chmod +x "${dir}/gh"
}

# Usage: write_fake_owner_stat <dir>. Paths below GOS_TEST_USER_DIR belong to
# uid 1000, and everything else to root.
write_fake_owner_stat() {
  local real_stat
  real_stat="$(command -v stat)"
  cat >"${1}/stat" <<FAKE_STAT
#!/usr/bin/env bash
[ "\${2:-}" = "%u" ] || exec "${real_stat}" "\$@"
case "\$3/" in
  "\${GOS_TEST_USER_DIR:-none}"/*) echo 1000 ;;
  *) echo 0 ;;
esac
FAKE_STAT
  chmod +x "${1}/stat"
}

# Usage: set_tmpdir_scenario <scenario> <case-dir>. Sets tmpdir, uid and user_dir
# for a run with the fake id and stat, and what assert_tmpdir_scenario expects.
# Fails where the scenario cannot happen.
# shellcheck disable=SC2034 # tmpdir, uid and user_dir are for the caller.
set_tmpdir_scenario() {
  # Windows has no uid 0, and its modes do not say who can write.
  case "$(uname -s)" in MINGW* | MSYS* | CYGWIN*) [ "$1" = "nonroot" ] || return 1 ;; esac
  mkdir -p "${2}/home/tmp"
  chmod 0755 "$2" "${2}/home" "${2}/home/tmp"
  user_dir="$(cd "${2}/home" && pwd -P)"
  tmpdir="${user_dir}/tmp" uid=0 expected_tmpdir="/tmp"
  case "$1" in
    user) expected_warning="another account can change TMPDIR (${tmpdir}), so root uses /tmp" ;;
    root-only)
      user_dir="" expected_warning="" expected_tmpdir="$tmpdir"
      ;;
    nonroot) uid=1000 expected_warning="" expected_tmpdir="$tmpdir" ;;
    not-a-dir)
      tmpdir="${tmpdir}/missing"
      expected_warning="TMPDIR (${tmpdir}) is not a directory, so root uses /tmp"
      ;;
    shared-tmp)
      tmpdir="/tmp/" user_dir="$(cd /tmp && pwd -P)"
      expected_warning="root works in /tmp, which another account can change"
      ;;
  esac
}

# Usage: assert_tmpdir_scenario <output> <curl arguments> <TMPDIR curl got> <name>.
assert_tmpdir_scenario() {
  # A file directly in a /tmp work directory; the suite's own root can be in /tmp.
  local in_tmp='-o /tmp/tmp\.[^/ ]+/[^/ ]+ '
  [ "$3" = "$expected_tmpdir" ] || fail "${4}: child tools got TMPDIR='${3}', not '${expected_tmpdir}'"
  if [ -n "$expected_warning" ]; then
    assert_contains "$1" "$expected_warning" "$4"
    [ "$(grep -c '^Warning: .*/tmp' <<<"$1")" -eq 1 ] || fail "${4}: expected one TMPDIR warning: ${1}"
  else
    assert_not_contains "$1" "root uses /tmp" "$4"
    assert_not_contains "$1" "root works in /tmp" "$4"
  fi
  if [ "$expected_tmpdir" = "/tmp" ]; then
    grep -qE -e "$in_tmp" <<<"$2" || fail "${4}: did not work in /tmp: ${2}"
  else
    ! grep -qE -e "$in_tmp" <<<"$2" || fail "${4}: worked in /tmp: ${2}"
    [ "$uid" != "0" ] || assert_contains "$2" "-o ${expected_tmpdir}/tmp." "$4"
    [ -z "$(ls -A "$expected_tmpdir")" ] || fail "${4}: left files in ${expected_tmpdir}"
  fi
}

# True when this filesystem actually denies a write into a mode 555 directory,
# leaving the directory writable again either way. Cases that turn a denied
# write into an assertion have to probe first: root ignores the bit, and the
# Windows filesystems the completions suite runs on do not carry it at all.
readonly_bit_enforced() {
  local dir="$1" probe="${1}/.gos-write-probe" probe_wrote="false"
  chmod 555 "$dir" 2>/dev/null || return 1
  # Brace-grouped for the same reason gos.sh groups its pid write: bash reports
  # a failed redirection on the stderr in effect when it is attempted.
  if { : >"$probe"; } 2>/dev/null; then
    rm -f "$probe"
    probe_wrote="true"
  fi
  chmod 755 "$dir" 2>/dev/null || true
  # A probe that went through means the mode was ignored, so the bit is not
  # enforced. This test is the function's exit status.
  [ "$probe_wrote" = "false" ]
}

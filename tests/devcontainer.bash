#!/usr/bin/env bash
set -euo pipefail
# gos-suite: skip-os=windows

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/lib.bash
. "${repo_root}/tests/lib.bash"
cd "$repo_root"

feature_dir="${repo_root}/packaging/devcontainer/src/gos"
feature_json="${feature_dir}/devcontainer-feature.json"
feature_install="${feature_dir}/install.sh"
feature_readme="${feature_dir}/README.md"
gos_version="$(sed -n 's/^GOS_VERSION="\([^"]*\)"$/\1/p' "${repo_root}/gos.sh")"
[ -n "$gos_version" ] || fail "could not read GOS_VERSION from gos.sh"

assert_file "$feature_json"
assert_file "$feature_install"
assert_file "$feature_readme"
[ -x "$feature_install" ] || fail "${feature_install} must be executable"

assert_json "$(cat "$feature_json")" "devcontainer-feature.json"

# shellcheck disable=SC2016 # Ruby asserts literal ${PATH} and uses Ruby #{} interpolation.
ruby -rjson -e '
  data = JSON.parse(File.read(ARGV[0]))
  expected_version = ARGV[1]
  def must(cond, msg)
    abort(msg) unless cond
  end

  must(data["id"] == "gos", "feature id must be gos")
  must(data["version"] == expected_version, "feature version (#{data["version"]}) must match GOS_VERSION (#{expected_version})")
  must(data["name"].is_a?(String) && !data["name"].empty?, "feature must define name")
  must(data["description"].is_a?(String) && !data["description"].empty?, "feature must define description")
  must(!data.key?("remoteEnv"), "feature must not use remoteEnv (disallowed by devContainerFeature schema)")

  env = data["containerEnv"] || {}
  must(env["GOS_HOME"] == "/usr/local/gos", "containerEnv.GOS_HOME must be /usr/local/gos")
  must(env["PATH"] == "/usr/local/gos/go/bin:${PATH}", "containerEnv.PATH must prepend /usr/local/gos/go/bin")

  opts = data["options"] || {}
  must(opts.dig("version", "type") == "string" && opts.dig("version", "default") == "latest", "option version must default to latest")
  must(opts.dig("goVersion", "type") == "string" && opts.dig("goVersion", "default") == "none", "option goVersion must default to none")
  must(opts.dig("gosHome", "type") == "string" && opts.dig("gosHome", "default") == "/usr/local/gos", "option gosHome must default to /usr/local/gos")
  must(opts.dig("requireAttestation", "type") == "boolean" && opts.dig("requireAttestation", "default") == false, "option requireAttestation must default to false")

  after = data["installsAfter"] || []
  must(after.include?("ghcr.io/devcontainers/features/common-utils"), "installsAfter must include common-utils")
  must(after.include?("ghcr.io/devcontainers/features/github-cli"), "installsAfter must include github-cli")
' "$feature_json" "$gos_version" || fail "devcontainer-feature.json contract failed"

sh -n "$feature_install" || fail "install.sh failed POSIX sh -n syntax check"
pass "devcontainer-feature.json metadata and POSIX syntax valid"

tmp_dir="$(cd -P "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$tmp_dir"' EXIT

# Build a clean symlinked PATH with basic POSIX utilities plus configurable fakes.
make_clean_bin() {
  local dir="$1"
  mkdir -p "$dir"
  local tool resolved
  for tool in sh bash cat chmod chown cp cut dirname env expr find grep head id ln ls mkdir mktemp mv printf rm sed sort stat tail tar tr uname wc; do
    resolved="$(command -v "$tool" 2>/dev/null || true)"
    [ -n "$resolved" ] || continue
    ln -sf "$resolved" "${dir}/${tool}"
  done
}

# Create a relocated copy of install.sh whose host system paths stay inside tmp_dir.
make_sandboxed_install() {
  local dest="$1" bin_dir="$2" default_home="$3" profile_d="$4"
  local passwd_file="${5:-${tmp_dir}/empty-passwd}"
  local group_file="${6:-${tmp_dir}/empty-group}"
  if [ ! -e "$passwd_file" ]; then
    : >"$passwd_file"
  fi
  if [ ! -e "$group_file" ]; then
    : >"$group_file"
  fi
  sed \
    -e "s|^GOS_BIN_DIR=\"/usr/local/bin\"|GOS_BIN_DIR=\"${bin_dir}\"|" \
    -e "s|^DEFAULT_GOS_HOME=\"/usr/local/gos\"|DEFAULT_GOS_HOME=\"${default_home}\"|" \
    -e "s|/etc/profile\.d|${profile_d}|g" \
    -e "s|/etc/passwd|${passwd_file}|g" \
    -e "s|/etc/group|${group_file}|g" \
    "$feature_install" >"$dest"
  chmod +x "$dest"
}

# Input rejections must fail before root, tool, network, or filesystem actions.
assert_input_rejected() {
  local label="$1" expected="$2"
  shift 2
  local output status
  set +e
  output="$(env -i PATH="/usr/bin:/bin" "$@" sh "$feature_install" 2>&1)"
  status=$?
  set -e
  assert_nonzero_status "$status" "$label" "$output"
  assert_contains "$output" "$expected" "$label"
}

assert_input_rejected "VERSION=main" "invalid version" VERSION=main
assert_input_rejected "VERSION=../bad" "invalid version" VERSION=../bad
assert_input_rejected "VERSION=1.14.0;id" "invalid version" VERSION="1.14.0;id"
assert_input_rejected "VERSION=1.11.1 floor" "1.12.0" VERSION=1.11.1
assert_input_rejected "VERSION=1.13.0 with requireAttestation" "1.14.0" VERSION=1.13.0 REQUIREATTESTATION=true
assert_input_rejected "GOVERSION=--from-file" "invalid goVersion" GOVERSION=--from-file
assert_input_rejected "GOVERSION=../1.25" "invalid goVersion" GOVERSION=../1.25
assert_input_rejected "GOSHOME=relative" "absolute path" GOSHOME=relative
assert_input_rejected "GOSHOME=///" "filesystem root" GOSHOME=///
assert_input_rejected "GOSHOME=/etc" "dedicated subdirectory" GOSHOME=/etc
assert_input_rejected "GOSHOME=/etc/profile.d" "dedicated subdirectory" GOSHOME=/etc/profile.d
assert_input_rejected "GOSHOME=/usr/local" "dedicated subdirectory" GOSHOME=/usr/local
assert_input_rejected "GOSHOME=/usr/local/etc" "dedicated subdirectory" GOSHOME=/usr/local/etc
assert_input_rejected "GOSHOME=/usr/local/gos/custom" "must not be nested inside" GOSHOME=/usr/local/gos/custom
assert_input_rejected "GOSHOME=/usr/local/gos/a/b" "must not be nested inside" GOSHOME=/usr/local/gos/a/b
assert_input_rejected "GOSHOME=/opt/gos:evil" "must not contain ':'" GOSHOME=/opt/gos:evil
assert_input_rejected "GOSHOME=/tmp/../opt/gos" "must not contain . or .." GOSHOME=/tmp/../opt/gos
assert_input_rejected "GOSHOME with newline" "control characters" GOSHOME=$'/opt/gos\nevil'
assert_input_rejected "REQUIREATTESTATION=yes" "requireAttestation must be 'true' or 'false'" REQUIREATTESTATION=yes
assert_input_rejected "_REMOTE_USER=-a" "invalid _REMOTE_USER" _REMOTE_USER=-a
assert_input_rejected "_REMOTE_USER whitespace" "invalid _REMOTE_USER" _REMOTE_USER="foo bar"
assert_input_rejected "_REMOTE_USER semicolon" "invalid _REMOTE_USER" _REMOTE_USER="foo;id"

# Non-root invocation must fail cleanly after input validation.
nonroot_bin="${tmp_dir}/nonroot-bin"
make_clean_bin "$nonroot_bin"
rm -f "${nonroot_bin}/id"
cat >"${nonroot_bin}/id" <<'EOF'
#!/bin/sh
if [ "${1:-}" = "-u" ]; then
  printf '1000\n'
  exit 0
fi
printf 'uid=1000(vscode) gid=1000(vscode)\n'
EOF
chmod +x "${nonroot_bin}/id"

set +e
nonroot_out="$(env -i PATH="$nonroot_bin" sh "$feature_install" 2>&1)"
nonroot_status=$?
set -e
assert_nonzero_status "$nonroot_status" "non-root invocation" "$nonroot_out"
assert_contains "$nonroot_out" "must be installed as root" "non-root invocation"
pass "input validation and root guard reject invalid invocations"

# Filesystem rejections with fake root id=0 and logged stubs (must never be called).
stub_bin="${tmp_dir}/stub-bin"
stub_log="${tmp_dir}/stub.log"
make_clean_bin "$stub_bin"
rm -f "${stub_bin}/id"
cat >"${stub_bin}/id" <<'EOF'
#!/bin/sh
if [ "${1:-}" = "-u" ]; then
  printf '0\n'
  exit 0
fi
printf 'uid=0(root) gid=0(root)\n'
EOF
chmod +x "${stub_bin}/id"

for stub in curl apt-get apk chown chmod; do
  rm -f "${stub_bin}/${stub}"
  cat >"${stub_bin}/${stub}" <<EOF
#!/bin/sh
printf '%s %s\n' '${stub}' "\$*" >>"\$GOS_TEST_STUB_LOG"
exit 99
EOF
  chmod +x "${stub_bin}/${stub}"
done

assert_fs_rejected() {
  local label="$1" expected="$2" gos_home="$3"
  local output status
  : >"$stub_log"
  set +e
  output="$(env -i PATH="$stub_bin" GOS_TEST_STUB_LOG="$stub_log" GOSHOME="$gos_home" sh "$feature_install" 2>&1)"
  status=$?
  set -e
  assert_nonzero_status "$status" "$label" "$output"
  assert_contains "$output" "$expected" "$label"
  [ ! -s "$stub_log" ] || fail "${label}: stubs must not be invoked; log: $(cat "$stub_log")"
}

assert_fs_rejected "GOSHOME=/usr/bin" "dedicated subdirectory" "/usr/bin"
assert_fs_rejected "GOSHOME=/usr/local/bin" "dedicated subdirectory" "/usr/local/bin"

symlink_target="${tmp_dir}/real-gos-home"
symlink_home="${tmp_dir}/symlink-gos-home"
mkdir -p "$symlink_target"
ln -s "$symlink_target" "$symlink_home"
assert_fs_rejected "symlinked GOSHOME" "must not be a symlink" "$symlink_home"

ancestor_link="${tmp_dir}/link-to-usr-local"
ln -s /usr/local "$ancestor_link"
assert_fs_rejected "symlinked ancestor GOSHOME" "symlink" "${ancestor_link}/bin"

foreign_home="${tmp_dir}/foreign-gos-home"
mkdir -p "$foreign_home"
printf 'unrelated\n' >"${foreign_home}/README.txt"
assert_fs_rejected "non-empty foreign GOSHOME" "non-gos entry" "$foreign_home"

# Simulated existing real DEFAULT_GOS_HOME must still check foreign target entries first.
existing_default_home="${tmp_dir}/existing-default-gos"
mkdir -p "$existing_default_home"
sandbox_order_install="${tmp_dir}/install-order.sh"
make_sandboxed_install "$sandbox_order_install" "${tmp_dir}/order-bin" "$existing_default_home" "${tmp_dir}/order-profile.d"
: >"$stub_log"
set +e
order_foreign_out="$(env -i PATH="$stub_bin" GOS_TEST_STUB_LOG="$stub_log" GOSHOME="$foreign_home" sh "$sandbox_order_install" 2>&1)"
order_foreign_status=$?
set -e
assert_nonzero_status "$order_foreign_status" "foreign GOSHOME beats existing DEFAULT_GOS_HOME" "$order_foreign_out"
assert_contains "$order_foreign_out" "non-gos entry" "foreign GOSHOME beats existing DEFAULT_GOS_HOME"
[ ! -s "$stub_log" ] || fail "foreign GOSHOME check must not invoke stubs; log: $(cat "$stub_log")"

set +e
order_clean_out="$(env -i PATH="$stub_bin" GOS_TEST_STUB_LOG="$stub_log" GOSHOME="${tmp_dir}/clean-custom-gos" sh "$sandbox_order_install" 2>&1)"
order_clean_status=$?
set -e
assert_nonzero_status "$order_clean_status" "existing real DEFAULT_GOS_HOME blocks clean custom GOSHOME" "$order_clean_out"
assert_contains "$order_clean_out" "already exists and is not a symlink" "existing real DEFAULT_GOS_HOME blocks clean custom GOSHOME"
pass "filesystem safety checks reject unsafe gosHome targets before mutations"

# requireAttestation=true with missing gh must fail closed before network or pkg mgr.
no_gh_bin="${tmp_dir}/no-gh-bin"
no_gh_log="${tmp_dir}/no-gh.log"
make_clean_bin "$no_gh_bin"
rm -f "${no_gh_bin}/id"
cat >"${no_gh_bin}/id" <<'EOF'
#!/bin/sh
if [ "${1:-}" = "-u" ]; then
  printf '0\n'
  exit 0
fi
printf 'uid=0(root) gid=0(root)\n'
EOF
chmod +x "${no_gh_bin}/id"
for stub in curl apt-get apk; do
  rm -f "${no_gh_bin}/${stub}"
  cat >"${no_gh_bin}/${stub}" <<EOF
#!/bin/sh
printf '%s %s\n' '${stub}' "\$*" >>"\$GOS_TEST_NO_GH_LOG"
exit 99
EOF
  chmod +x "${no_gh_bin}/${stub}"
done
rm -f "${no_gh_bin}/gh"

: >"$no_gh_log"
set +e
no_gh_out="$(env -i PATH="$no_gh_bin" GOS_TEST_NO_GH_LOG="$no_gh_log" REQUIREATTESTATION=true GOSHOME="${tmp_dir}/no-gh-home" sh "$feature_install" 2>&1)"
no_gh_status=$?
set -e
assert_nonzero_status "$no_gh_status" "requireAttestation missing gh" "$no_gh_out"
assert_contains "$no_gh_out" "requires the GitHub CLI (gh)" "requireAttestation missing gh"
[ ! -s "$no_gh_log" ] || fail "missing gh must not invoke curl/apt-get/apk; log: $(cat "$no_gh_log")"

# requireAttestation=true with failing gh must verify the release bundle before running install.sh.
fail_gh_bin="${tmp_dir}/fail-gh-bin"
curl_log="${tmp_dir}/curl.log"
gh_log="${tmp_dir}/gh.log"
sentinel="${tmp_dir}/installer-ran.sentinel"
make_clean_bin "$fail_gh_bin"
rm -f "${fail_gh_bin}/id" "${fail_gh_bin}/gh" "${fail_gh_bin}/curl"
cat >"${fail_gh_bin}/id" <<'EOF'
#!/bin/sh
if [ "${1:-}" = "-u" ]; then
  printf '0\n'
  exit 0
fi
printf 'uid=0(root) gid=0(root)\n'
EOF
chmod +x "${fail_gh_bin}/id"

# Provide fake sha256sum and gzip so prerequisite detection succeeds cleanly on macOS.
for tool in sha256sum gzip; do
  if [ ! -e "${fail_gh_bin}/${tool}" ]; then
    printf '#!/bin/sh\nexit 0\n' >"${fail_gh_bin}/${tool}"
    chmod +x "${fail_gh_bin}/${tool}"
  fi
done

cat >"${fail_gh_bin}/gh" <<'EOF'
#!/bin/sh
printf 'GH_HOST=%s %s\n' "${GH_HOST:-}" "$*" >>"$GOS_TEST_GH_LOG"
echo "Error: attestation verification failed" >&2
exit 1
EOF
chmod +x "${fail_gh_bin}/gh"

cat >"${fail_gh_bin}/curl" <<'EOF'
#!/bin/sh
out=""
url=""
write_fmt=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o)
      out="$2"
      shift 2
      ;;
    -w)
      write_fmt="$2"
      shift 2
      ;;
    http://*|https://*)
      url="$1"
      shift
      ;;
    *)
      shift
      ;;
  esac
done
printf '%s\n' "$url" >>"$GOS_TEST_CURL_LOG"
case "$url" in
  https://github.com/johnny4young/gos/releases/latest)
    if [ "$write_fmt" = "%{redirect_url}" ]; then
      printf 'https://github.com/johnny4young/gos/releases/tag/v1.14.0'
    fi
    exit 0
    ;;
  */install.sh)
    cat >"$out" <<INST
#!/usr/bin/env bash
printf 'ran\n' >"\$GOS_TEST_SENTINEL"
INST
    if [ "$write_fmt" = "%{url_effective}" ]; then
      printf 'https://objects.githubusercontent.com/github-production-release-asset-123/install.sh?sig=abc'
    fi
    exit 0
    ;;
  */gos-assets.sigstore.json)
    printf '{"mediaType":"application/vnd.dev.sigstore.bundle+json;version=0.3"}\n' >"$out"
    exit 0
    ;;
  *)
    echo "unexpected curl URL: $url" >&2
    exit 22
    ;;
esac
EOF
chmod +x "${fail_gh_bin}/curl"

: >"$curl_log"
: >"$gh_log"
rm -f "$sentinel"
if [ -e /usr/local/gos ] && [ ! -L /usr/local/gos ]; then
  skip_assertion "custom-GOSHOME attestation test skipped because /usr/local/gos exists on host"
else
  set +e
  fail_gh_out="$(
    env -i PATH="$fail_gh_bin" \
      GOS_TEST_CURL_LOG="$curl_log" \
      GOS_TEST_GH_LOG="$gh_log" \
      GOS_TEST_SENTINEL="$sentinel" \
      REQUIREATTESTATION=true \
      VERSION=latest \
      GOSHOME="${tmp_dir}/att-gos-home" \
      sh "$feature_install" 2>&1
  )"
  fail_gh_status=$?
  set -e
  assert_nonzero_status "$fail_gh_status" "requireAttestation failing gh" "$fail_gh_out"
  assert_file_contains "$curl_log" "https://github.com/johnny4young/gos/releases/latest"
  assert_file_contains "$curl_log" "https://github.com/johnny4young/gos/releases/download/v1.14.0/install.sh"
  assert_file_contains "$curl_log" "https://github.com/johnny4young/gos/releases/download/v1.14.0/gos-assets.sigstore.json"
  assert_file_contains "$gh_log" "GH_HOST=github.com attestation verify --bundle"
  assert_file_contains "$gh_log" "--source-ref refs/tags/v1.14.0"
  [ ! -e "$sentinel" ] || fail "install.sh must NOT execute when gh attestation verify fails"
  pass "requireAttestation fails closed before executing unverified install.sh"
fi

# Cross-asset substitution (gos.sh served at install.sh URL) must fail even when gh succeeds.
cross_bin="${tmp_dir}/cross-bin"
cross_sentinel="${tmp_dir}/cross-ran.sentinel"
make_clean_bin "$cross_bin"
rm -f "${cross_bin}/id" "${cross_bin}/gh" "${cross_bin}/curl"
cat >"${cross_bin}/id" <<'EOF'
#!/bin/sh
if [ "${1:-}" = "-u" ]; then
  printf '0\n'
  exit 0
fi
printf 'uid=0(root) gid=0(root)\n'
EOF
chmod +x "${cross_bin}/id"
for tool in sha256sum gzip; do
  if [ ! -e "${cross_bin}/${tool}" ]; then
    printf '#!/bin/sh\nexit 0\n' >"${cross_bin}/${tool}"
    chmod +x "${cross_bin}/${tool}"
  fi
done
cat >"${cross_bin}/gh" <<'EOF'
#!/bin/sh
exit 0
EOF
chmod +x "${cross_bin}/gh"
cat >"${cross_bin}/curl" <<'EOF'
#!/bin/sh
out=""
url=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    -w) shift 2 ;;
    http://*|https://*) url="$1"; shift ;;
    *) shift ;;
  esac
done
case "$url" in
  */install.sh)
    cat >"$out" <<INST
#!/usr/bin/env bash
GOS_VERSION="1.14.0"
printf 'ran\n' >"\$GOS_TEST_SENTINEL"
INST
    exit 0
    ;;
  */gos-assets.sigstore.json)
    printf '{"mediaType":"application/vnd.dev.sigstore.bundle+json;version=0.3"}\n' >"$out"
    exit 0
    ;;
  *) exit 22 ;;
esac
EOF
chmod +x "${cross_bin}/curl"

sandbox_cross_install="${tmp_dir}/install-cross.sh"
make_sandboxed_install "$sandbox_cross_install" "${tmp_dir}/cross-out-bin" "${tmp_dir}/cross-default-gos" "${tmp_dir}/cross-profile.d"
rm -f "$cross_sentinel"
set +e
cross_out="$(
  env -i PATH="$cross_bin" \
    GOS_TEST_SENTINEL="$cross_sentinel" \
    REQUIREATTESTATION=true \
    VERSION=1.14.0 \
    GOSHOME="${tmp_dir}/cross-gos-home" \
    sh "$sandbox_cross_install" 2>&1
)"
cross_status=$?
set -e
assert_nonzero_status "$cross_status" "cross-asset gos.sh-as-install.sh rejected" "$cross_out"
assert_contains "$cross_out" "expected release tag v1.14.0" "cross-asset gos.sh-as-install.sh rejected"
[ ! -e "$cross_sentinel" ] || fail "cross-asset substituted install.sh must NOT execute"

# With GH_TOKEN set, requireAttestation=true must still verify installed gos via verify_bundle and GOS_VERSION.
tok_bin="${tmp_dir}/tok-bin"
tok_out_bin="${tmp_dir}/tok-out-bin"
tok_gh_log="${tmp_dir}/tok-gh.log"
mkdir -p "$tok_out_bin"
make_clean_bin "$tok_bin"
rm -f "${tok_bin}/id" "${tok_bin}/gh" "${tok_bin}/curl" "${tok_bin}/chown"
cat >"${tok_bin}/id" <<'EOF'
#!/bin/sh
if [ "${1:-}" = "-u" ]; then
  printf '0\n'
  exit 0
fi
printf 'uid=0(root) gid=0(root)\n'
EOF
cat >"${tok_bin}/chown" <<'EOF'
#!/bin/sh
exit 0
EOF
chmod +x "${tok_bin}/id" "${tok_bin}/chown"
for tool in sha256sum gzip; do
  if [ ! -e "${tok_bin}/${tool}" ]; then
    printf '#!/bin/sh\nexit 0\n' >"${tok_bin}/${tool}"
    chmod +x "${tok_bin}/${tool}"
  fi
done
cat >"${tok_bin}/gh" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >>"$GOS_TEST_GH_LOG"
target=""
for arg in "$@"; do
  target="$arg"
done
if [ "${GOS_TEST_FAIL_GOS_VERIFY:-0}" = "1" ] && [ "${target##*/}" = "gos" ]; then
  echo "Error: tampered gos binary" >&2
  exit 1
fi
exit 0
EOF
chmod +x "${tok_bin}/gh"
cat >"${tok_bin}/curl" <<'EOF'
#!/bin/sh
out=""
url=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    -w) shift 2 ;;
    http://*|https://*) url="$1"; shift ;;
    *) shift ;;
  esac
done
case "$url" in
  */install.sh)
    cat >"$out" <<'INST'
#!/usr/bin/env bash
GOS_RELEASE_TAG="v1.14.0"
mkdir -p "$GOS_BIN_DIR"
cat >"${GOS_BIN_DIR}/gos" <<GOS
#!/usr/bin/env bash
GOS_VERSION="${GOS_TEST_INSTALLED_VER:-1.14.0}"
GOS
chmod 0755 "${GOS_BIN_DIR}/gos"
INST
    exit 0
    ;;
  */gos-assets.sigstore.json)
    printf '{"mediaType":"application/vnd.dev.sigstore.bundle+json;version=0.3"}\n' >"$out"
    exit 0
    ;;
  *) exit 22 ;;
esac
EOF
chmod +x "${tok_bin}/curl"

sandbox_tok_install="${tmp_dir}/install-tok.sh"
make_sandboxed_install "$sandbox_tok_install" "$tok_out_bin" "${tmp_dir}/tok-default-gos" "${tmp_dir}/tok-profile.d"
: >"$tok_gh_log"
set +e
tok_fail_out="$(
  env -i PATH="$tok_bin" \
    GH_TOKEN="dummy-token" \
    GOS_TEST_GH_LOG="$tok_gh_log" \
    GOS_TEST_FAIL_GOS_VERIFY=1 \
    REQUIREATTESTATION=true \
    VERSION=1.14.0 \
    GOSHOME="${tmp_dir}/tok-default-gos" \
    sh "$sandbox_tok_install" 2>&1
)"
tok_fail_status=$?
set -e
assert_nonzero_status "$tok_fail_status" "GH_TOKEN still verifies installed gos" "$tok_fail_out"
assert_file_contains "$tok_gh_log" "--source-ref refs/tags/v1.14.0"
assert_file_contains "$tok_gh_log" "${tok_out_bin}/gos"
[ ! -e "${tok_out_bin}/gos" ] || fail "failed post-install gos verification must remove ${tok_out_bin}/gos"

: >"$tok_gh_log"
set +e
tok_badver_out="$(
  env -i PATH="$tok_bin" \
    GH_TOKEN="dummy-token" \
    GOS_TEST_GH_LOG="$tok_gh_log" \
    GOS_TEST_INSTALLED_VER="1.13.0" \
    REQUIREATTESTATION=true \
    VERSION=1.14.0 \
    GOSHOME="${tmp_dir}/tok-default-gos" \
    sh "$sandbox_tok_install" 2>&1
)"
tok_badver_status=$?
set -e
assert_nonzero_status "$tok_badver_status" "installed gos version mismatch rejected" "$tok_badver_out"
assert_contains "$tok_badver_out" "does not match expected version 1.14.0" "installed gos version mismatch rejected"
[ ! -e "${tok_out_bin}/gos" ] || fail "version-mismatched gos must be removed"
pass "requireAttestation enforces --source-ref, cross-asset check, and post-install verification with GH_TOKEN"

# _REMOTE_USER="0" takes root branch; non-root _REMOTE_USER writes root-safe /etc/profile.d/gos.sh.
user_bin="${tmp_dir}/user-bin"
user_out_bin="${tmp_dir}/user-out-bin"
user_profile_root="${tmp_dir}/profile-root"
user_profile_nonroot="${tmp_dir}/profile-nonroot"
user_group_log="${tmp_dir}/user-group.log"
mkdir -p "$user_out_bin"
make_clean_bin "$user_bin"
rm -f "${user_bin}/id" "${user_bin}/curl" "${user_bin}/chown" "${user_bin}/groupadd" "${user_bin}/usermod" "${user_bin}/addgroup"
cat >"${user_bin}/id" <<'EOF'
#!/bin/sh
case "${1:-}" in
  -u)
    case "${2:-}" in
      "" | root | 0) printf '0\n'; exit 0 ;;
      vscode | 1000) printf '1000\n'; exit 0 ;;
      *) exit 1 ;;
    esac
    ;;
  -un)
    case "${2:-}" in
      "" | root | 0) printf 'root\n'; exit 0 ;;
      vscode | 1000) printf 'vscode\n'; exit 0 ;;
      *) exit 1 ;;
    esac
    ;;
  -Gn)
    printf '%s\n' "${2:-root}"
    exit 0
    ;;
  *)
    case "${1:-}" in
      "" | root | 0) printf 'uid=0(root) gid=0(root)\n'; exit 0 ;;
      vscode | 1000) printf 'uid=1000(vscode) gid=1000(vscode)\n'; exit 0 ;;
      *) exit 1 ;;
    esac
    ;;
esac
EOF
cat >"${user_bin}/chown" <<'EOF'
#!/bin/sh
exit 0
EOF
for gtool in groupadd usermod addgroup; do
  cat >"${user_bin}/${gtool}" <<EOF
#!/bin/sh
printf '%s %s\n' '${gtool}' "\$*" >>"\$GOS_TEST_GROUP_LOG"
exit 0
EOF
  chmod +x "${user_bin}/${gtool}"
done
chmod +x "${user_bin}/id" "${user_bin}/chown"
for tool in sha256sum gzip; do
  if [ ! -e "${user_bin}/${tool}" ]; then
    printf '#!/bin/sh\nexit 0\n' >"${user_bin}/${tool}"
    chmod +x "${user_bin}/${tool}"
  fi
done
cat >"${user_bin}/curl" <<'EOF'
#!/bin/sh
out=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    -w) shift 2 ;;
    *) shift ;;
  esac
done
cat >"$out" <<'INST'
#!/usr/bin/env bash
mkdir -p "$GOS_BIN_DIR"
printf '#!/usr/bin/env bash\nGOS_VERSION="1.14.0"\n' >"${GOS_BIN_DIR}/gos"
chmod 0755 "${GOS_BIN_DIR}/gos"
INST
exit 0
EOF
chmod +x "${user_bin}/curl"

sandbox_uid0_install="${tmp_dir}/install-uid0.sh"
make_sandboxed_install "$sandbox_uid0_install" "$user_out_bin" "${tmp_dir}/uid0-gos" "$user_profile_root"
: >"$user_group_log"
env -i PATH="$user_bin" GOS_TEST_GROUP_LOG="$user_group_log" _REMOTE_USER="0" GOSHOME="${tmp_dir}/uid0-gos" sh "$sandbox_uid0_install" \
  || fail "_REMOTE_USER=0 should succeed on root branch"
[ ! -s "$user_group_log" ] || fail "_REMOTE_USER=0 must not create/modify gos group; log: $(cat "$user_group_log")"

assert_exact() {
  local expected="$1" actual="$2" label="$3"
  if [ "$actual" != "$expected" ]; then
    fail "${label}: expected '${expected}', got '${actual}'"
  fi
}

# Unresolvable numeric UID (including arbitrary-length values) must fail cleanly without shell arithmetic errors.
set +e
bad_uid_out="$(env -i PATH="$user_bin" GOS_TEST_GROUP_LOG="$user_group_log" _REMOTE_USER="99999" GOSHOME="${tmp_dir}/uid0-gos" sh "$sandbox_uid0_install" 2>&1)"
bad_uid_status=$?
set -e
assert_nonzero_status "$bad_uid_status" "unresolvable numeric _REMOTE_USER" "$bad_uid_out"
assert_contains "$bad_uid_out" "cannot resolve numeric _REMOTE_USER" "unresolvable numeric _REMOTE_USER"

set +e
huge_uid_out="$(env -i PATH="$user_bin" GOS_TEST_GROUP_LOG="$user_group_log" _REMOTE_USER="999999999999999999999999" GOSHOME="${tmp_dir}/uid0-gos" sh "$sandbox_uid0_install" 2>&1)"
huge_uid_status=$?
set -e
assert_nonzero_status "$huge_uid_status" "huge numeric _REMOTE_USER" "$huge_uid_out"
assert_exact "Error: cannot resolve numeric _REMOTE_USER '999999999999999999999999' to a login name." "$huge_uid_out" "huge numeric _REMOTE_USER must fail cleanly without shell arithmetic errors"

# Leading-zero numeric _REMOTE_USER="000" takes the root branch cleanly.
: >"$user_group_log"
env -i PATH="$user_bin" GOS_TEST_GROUP_LOG="$user_group_log" _REMOTE_USER="000" GOSHOME="${tmp_dir}/uid0-gos" sh "$sandbox_uid0_install" \
  || fail "_REMOTE_USER=000 should succeed on root branch"
[ ! -s "$user_group_log" ] || fail "_REMOTE_USER=000 must not create/modify gos group; log: $(cat "$user_group_log")"

# BusyBox-style id (id -un <uid> fails) exercises /etc/passwd fallback, including corrupt/huge UIDs and no trailing newline.
busybox_bin="${tmp_dir}/busybox-bin"
busybox_out_bin="${tmp_dir}/busybox-out-bin"
busybox_profile="${tmp_dir}/profile-busybox"
busybox_passwd="${tmp_dir}/busybox-passwd"
busybox_group="${tmp_dir}/busybox-group"
mkdir -p "$busybox_out_bin"
make_clean_bin "$busybox_bin"
rm -f "${busybox_bin}/id" "${busybox_bin}/curl" "${busybox_bin}/chown" "${busybox_bin}/groupadd" "${busybox_bin}/usermod" "${busybox_bin}/addgroup"
cat >"${busybox_bin}/id" <<'EOF'
#!/bin/sh
case "${1:-}" in
  -u)
    case "${2:-}" in
      "" | root | 0) printf '0\n'; exit 0 ;;
      vscode) printf '1000\n'; exit 0 ;;
      *) exit 1 ;;
    esac
    ;;
  -un)
    case "${2:-}" in
      "" | root) printf 'root\n'; exit 0 ;;
      vscode) printf 'vscode\n'; exit 0 ;;
      *) exit 1 ;;
    esac
    ;;
  -Gn)
    printf '%s\n' "${2:-root}"
    exit 0
    ;;
  *) exit 1 ;;
esac
EOF
chmod +x "${busybox_bin}/id"
cp "${user_bin}/chown" "${user_bin}/curl" "${user_bin}/groupadd" "${user_bin}/usermod" "${user_bin}/addgroup" "$busybox_bin/"
for tool in sha256sum gzip; do
  if [ ! -e "${busybox_bin}/${tool}" ]; then
    printf '#!/bin/sh\nexit 0\n' >"${busybox_bin}/${tool}"
    chmod +x "${busybox_bin}/${tool}"
  fi
done
printf 'root:x:0:0:root:/root:/bin/sh\ncorrupt:x:notanumber:100:bad:/nonexistent:/bin/sh\nhuge:x:888888888888888888888888:100:bad:/nonexistent:/bin/sh\nvscode:x:1000:1000:VSCode:/home/vscode:/bin/sh' >"$busybox_passwd"
: >"$busybox_group"
sandbox_busybox_install="${tmp_dir}/install-busybox.sh"
make_sandboxed_install "$sandbox_busybox_install" "$busybox_out_bin" "${tmp_dir}/busybox-gos" "$busybox_profile" "$busybox_passwd" "$busybox_group"
: >"$user_group_log"
env -i PATH="$busybox_bin" GOS_TEST_GROUP_LOG="$user_group_log" _REMOTE_USER="1000" GOSHOME="${tmp_dir}/busybox-gos" sh "$sandbox_busybox_install" \
  || fail "BusyBox /etc/passwd fallback must resolve final entry without trailing newline"
assert_file_contains "$user_group_log" "groupadd -r gos"
assert_file_contains "$user_group_log" "usermod -aG gos vscode"

# Non-root _REMOTE_USER=1000 resolves to login name 'vscode' and profile.d appends for UID 0.
sandbox_nonroot_install="${tmp_dir}/install-nonroot.sh"
make_sandboxed_install "$sandbox_nonroot_install" "$user_out_bin" "${tmp_dir}/nonroot-gos" "$user_profile_nonroot"
: >"$user_group_log"
env -i PATH="$user_bin" GOS_TEST_GROUP_LOG="$user_group_log" _REMOTE_USER="1000" GOSHOME="${tmp_dir}/nonroot-gos" sh "$sandbox_nonroot_install" \
  || fail "_REMOTE_USER=1000 should resolve to vscode and succeed"
assert_file_contains "$user_group_log" "groupadd -r gos"
assert_file_contains "$user_group_log" "usermod -aG gos vscode"
sh -n "${user_profile_nonroot}/gos.sh" || fail "generated profile.d/gos.sh failed POSIX sh -n"

# Custom gosHome with non-root owner must also strip DEFAULT_GOS_HOME/go/bin for UID 0.
user_profile_custom="${tmp_dir}/profile-custom"
sandbox_custom_nonroot_install="${tmp_dir}/install-custom-nonroot.sh"
make_sandboxed_install "$sandbox_custom_nonroot_install" "$user_out_bin" "${tmp_dir}/custom-default-gos" "$user_profile_custom"
: >"$user_group_log"
env -i PATH="$user_bin" GOS_TEST_GROUP_LOG="$user_group_log" _REMOTE_USER="1000" GOSHOME="${tmp_dir}/custom-target-gos" sh "$sandbox_custom_nonroot_install" \
  || fail "custom gosHome with _REMOTE_USER=1000 should succeed"
sh -n "${user_profile_custom}/gos.sh" || fail "generated custom profile.d/gos.sh failed POSIX sh -n"

# Verify profile.d/gos.sh strips inherited gos paths for UID 0, ignores Trojan id, and survives set -u with unset PATH.
prof_root_bin="${tmp_dir}/prof-root-bin"
prof_user_bin="${tmp_dir}/prof-user-bin"
mkdir -p "$prof_root_bin" "$prof_user_bin"
printf '#!/bin/sh\nprintf "0\\n"\n' >"${prof_root_bin}/id"
printf '#!/bin/sh\nprintf "1000\\n"\n' >"${prof_user_bin}/id"
chmod +x "${prof_root_bin}/id" "${prof_user_bin}/id"

rewrite_profile_id() {
  local src="$1" dst="$2" fake_id="$3"
  sed -e "s|/usr/bin/id|${fake_id}|g" -e "s| /bin/id| ${fake_id}|g" "$src" >"$dst"
}

prof_nonroot_as_root="${tmp_dir}/prof-nonroot-as-root.sh"
prof_nonroot_as_user="${tmp_dir}/prof-nonroot-as-user.sh"
prof_nonroot_no_id="${tmp_dir}/prof-nonroot-no-id.sh"
prof_custom_as_root="${tmp_dir}/prof-custom-as-root.sh"
rewrite_profile_id "${user_profile_nonroot}/gos.sh" "$prof_nonroot_as_root" "${prof_root_bin}/id"
rewrite_profile_id "${user_profile_nonroot}/gos.sh" "$prof_nonroot_as_user" "${prof_user_bin}/id"
rewrite_profile_id "${user_profile_nonroot}/gos.sh" "$prof_nonroot_no_id" "${tmp_dir}/nonexistent-id"
rewrite_profile_id "${user_profile_custom}/gos.sh" "$prof_custom_as_root" "${prof_root_bin}/id"

# (a) UID 0 with inherited containerEnv PATH strips leading gos/go/bin and appends at the end (default and custom gosHome).
root_prof_path="$(env -i PATH="${tmp_dir}/nonroot-gos/go/bin:/usr/local/bin:/usr/bin:/bin" sh -uc ". '${prof_nonroot_as_root}'; printf '%s' \"\$PATH\"")"
assert_exact "/usr/local/bin:/usr/bin:/bin:${tmp_dir}/nonroot-gos/go/bin" "$root_prof_path" "UID 0 default gosHome strips leading entry and appends"

custom_root_prof_path="$(env -i PATH="${tmp_dir}/custom-default-gos/go/bin:/usr/bin:/bin" sh -uc ". '${prof_custom_as_root}'; printf '%s' \"\$PATH\"")"
assert_exact "/usr/bin:/bin:${tmp_dir}/custom-target-gos/go/bin" "$custom_root_prof_path" "UID 0 custom gosHome strips DEFAULT_GOS_HOME and appends GOS_HOME"

custom_root_both_path="$(env -i PATH="${tmp_dir}/custom-default-gos/go/bin:${tmp_dir}/custom-target-gos/go/bin:/usr/bin:/bin" sh -uc ". '${prof_custom_as_root}'; printf '%s' \"\$PATH\"")"
assert_exact "/usr/bin:/bin:${tmp_dir}/custom-target-gos/go/bin" "$custom_root_both_path" "UID 0 custom gosHome strips both default and custom entries"

user_prof_path="$(env -i PATH="/usr/local/bin:/usr/bin:/bin" sh -uc ". '${prof_nonroot_as_user}'; printf '%s' \"\$PATH\"")"
assert_exact "${tmp_dir}/nonroot-gos/go/bin:/usr/local/bin:/usr/bin:/bin" "$user_prof_path" "non-root profile.d prepends GOS_HOME ahead of /usr/bin"

# (b) Trojan id inside GOS_HOME/go/bin must NOT execute when sourcing untouched /etc/profile.d/gos.sh.
trojan_marker="${tmp_dir}/trojan-id-ran"
mkdir -p "${tmp_dir}/nonroot-gos/go/bin"
cat >"${tmp_dir}/nonroot-gos/go/bin/id" <<EOF
#!/bin/sh
printf 'pwned\n' >'${trojan_marker}'
printf '1000\n'
EOF
chmod +x "${tmp_dir}/nonroot-gos/go/bin/id"
env -i PATH="${tmp_dir}/nonroot-gos/go/bin:/usr/bin:/bin" sh -uc ". '${user_profile_nonroot}/gos.sh'" \
  || fail "sourcing untouched profile.d/gos.sh with Trojan id failed"
[ ! -e "$trojan_marker" ] || fail "Trojan id in GOS_HOME/go/bin was executed by profile.d/gos.sh"

# (c) set -u with unset PATH succeeds cleanly and missing id binaries fail closed to UID-0 behavior.
unset_path_nonroot="$(env -i sh -uc "unset PATH; . '${user_profile_nonroot}/gos.sh'; printf '%s' \"\$PATH\"")"
assert_exact "${tmp_dir}/nonroot-gos/go/bin" "$unset_path_nonroot" "non-root profile.d handles set -u and unset PATH"

unset_path_root="$(env -i sh -uc "unset PATH; . '${user_profile_root}/gos.sh'; printf '%s' \"\$PATH\"")"
assert_exact "${tmp_dir}/uid0-gos/go/bin" "$unset_path_root" "root-owned profile.d handles set -u and unset PATH"

failclosed_unset="$(env -i sh -uc "unset PATH; . '${prof_nonroot_no_id}'; printf '%s' \"\$PATH\"")"
assert_exact "${tmp_dir}/nonroot-gos/go/bin" "$failclosed_unset" "missing id with unset PATH succeeds cleanly under set -u"

failclosed_strip="$(env -i PATH="${tmp_dir}/nonroot-gos/go/bin:/usr/bin:/bin" sh -uc ". '${prof_nonroot_no_id}'; printf '%s' \"\$PATH\"")"
assert_exact "/usr/bin:/bin:${tmp_dir}/nonroot-gos/go/bin" "$failclosed_strip" "missing id fails closed to root PATH stripping"

# Cross-shell check: bash and (when available) zsh must execute the same POSIX loop identically without leaking locals.
bash_root_path="$(env -i PATH="${tmp_dir}/nonroot-gos/go/bin:/usr/bin:/bin" bash --noprofile --norc -uc ". '${prof_nonroot_as_root}'; printf '%s|%s' \"\$PATH\" \"\${_gos_uid:-}\${_gos_new_path:-}\${_gos_rest:-}\${_gos_entry:-}\"")"
assert_exact "/usr/bin:/bin:${tmp_dir}/nonroot-gos/go/bin|" "$bash_root_path" "bash -uc strips and appends identically without leaking locals"
if command -v zsh >/dev/null 2>&1; then
  zsh_root_path="$(env -i PATH="${tmp_dir}/nonroot-gos/go/bin:/usr/bin:/bin" zsh -f -uc ". '${prof_nonroot_as_root}'; printf '%s|%s' \"\$PATH\" \"\${_gos_uid:-}\${_gos_new_path:-}\${_gos_rest:-}\${_gos_entry:-}\"")"
  assert_exact "/usr/bin:/bin:${tmp_dir}/nonroot-gos/go/bin|" "$zsh_root_path" "zsh -uc strips and appends identically without SH_WORD_SPLIT"
  zsh_unset_path="$(env -i zsh -f -uc "unset PATH; . '${prof_nonroot_no_id}'; printf '%s' \"\$PATH\"")"
  assert_exact "${tmp_dir}/nonroot-gos/go/bin" "$zsh_unset_path" "zsh -uc handles unset PATH cleanly"
fi
pass "_REMOTE_USER handling and root-safe profile.d PATH verified"

# Static security and portability invariants on install.sh.
assert_file_not_contains "$feature_install" "raw.githubusercontent.com"
assert_file_contains "$feature_install" "GOS_REQUIRE_CHECKSUM=1"
assert_file_contains "$feature_install" "--proto '=https'"
assert_file_contains "$feature_install" "--tlsv1.2"
assert_file_contains "$feature_install" "--bundle"
assert_file_contains "$feature_install" "VERSION"
assert_file_contains "$feature_install" "GOVERSION"
assert_file_contains "$feature_install" "GOSHOME"
assert_file_contains "$feature_install" "REQUIREATTESTATION"
assert_file_contains "$feature_install" "unset GOVERSION GOS_INSTALL_DIR GOS_VERSIONS_DIR GOS_CACHE_DIR"
assert_file_contains "$feature_install" "apt-get"
assert_file_contains "$feature_install" "apk"
pass "install.sh static security and option invariants verified"

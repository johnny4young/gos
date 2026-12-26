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

tmp_dir="$(mktemp -d)"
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
assert_input_rejected "GOSHOME=/usr/local" "dedicated subdirectory" GOSHOME=/usr/local
assert_input_rejected "GOSHOME=/opt/gos:evil" "must not contain ':'" GOSHOME=/opt/gos:evil
assert_input_rejected "GOSHOME=/tmp/../opt/gos" "must not contain . or .." GOSHOME=/tmp/../opt/gos
assert_input_rejected "GOSHOME with newline" "control characters" GOSHOME=$'/opt/gos\nevil'
assert_input_rejected "REQUIREATTESTATION=yes" "requireAttestation must be 'true' or 'false'" REQUIREATTESTATION=yes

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

foreign_home="${tmp_dir}/foreign-gos-home"
mkdir -p "$foreign_home"
printf 'unrelated\n' >"${foreign_home}/README.txt"
assert_fs_rejected "non-empty foreign GOSHOME" "non-gos entry" "$foreign_home"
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
[ ! -e "$sentinel" ] || fail "install.sh must NOT execute when gh attestation verify fails"
pass "requireAttestation fails closed before executing unverified install.sh"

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

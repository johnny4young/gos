#!/usr/bin/env bash
set -euo pipefail
# gos-suite: skip-os=windows
# The wget download branch (never exercised before) and the no-downloader error.

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/lib.bash
. "${repo_root}/tests/lib.bash"
script="${repo_root}/gos.sh"
# shellcheck source=tests/lib-features.bash
. "${repo_root}/tests/lib-features.bash"

# The wget branch of _gos_http_get is a complete second downloader; it must
# install, verify, and discover exactly like the curl branch.
case_dir="${test_root}/wget-install"
GOS_TEST_DOWNLOADER=wget run_gos "$case_dir" bash "$script" install 1.21.6
[ "$status" -eq 0 ] || fail "install via wget failed: ${output}"
assert_contains "$output" "Checksum verified." "wget install verifies"
[ -x "${case_dir}/go/bin/go" ] || fail "wget install left no go binary"
[ ! -s "${case_dir}/curl-args.log" ] || fail "wget mode must not reach curl: $(cat "${case_dir}/curl-args.log")"
archive_wget=$(grep 'go1.21.6.darwin-arm64.tar.gz' "${case_dir}/wget-args.log" | tail -n 1 || true)
assert_contains "$archive_wget" "--https-only --secure-protocol=TLSv1_2 --timeout=15 --tries=3" "wget archive hardening flags"
assert_contains "$archive_wget" "-e netrc=off" "wget archive skips netrc"
assert_contains "$archive_wget" "-qO ${case_dir}/cache/go1.21.6.darwin-arm64.tar.gz.partial" "wget archive downloads into the partial"
feed_wget=$(grep 'mode=json' "${case_dir}/wget-args.log" | head -n 1 || true)
assert_contains "$feed_wget" "-e netrc=off" "wget feed skips netrc"
assert_contains "$feed_wget" "-qO- https://go.dev/dl/?mode=json" "wget feed fetch streams to stdout"
pass "the wget branch installs and verifies like curl"

case_dir="${test_root}/wget-list"
GOS_TEST_DOWNLOADER=wget run_gos "$case_dir" bash "$script" list --json
[ "$status" -eq 0 ] || fail "list via wget failed: ${output}"
assert_json "$output" "list --json via wget"
assert_contains "$output" '"versions":["go1.20.0","go1.21rc1","go1.21.6","go1.22rc1"]' "wget list json"
[ -s "${case_dir}/wget-args.log" ] || fail "wget-list must invoke wget"
! grep -Fqv -- '-e netrc=off' "${case_dir}/wget-args.log" \
  || fail "every wget call must skip netrc: $(cat "${case_dir}/wget-args.log")"
pass "the wget branch serves discovery commands"

case_dir="${test_root}/wget-mirror"
GOS_TEST_DOWNLOADER=wget GOS_TEST_MIRROR=https://mirror.test.invalid/dl run_gos "$case_dir" bash "$script" install 1.21.6
[ "$status" -eq 0 ] || fail "mirror install via wget failed: ${output}"
[ -x "${case_dir}/go/bin/go" ] || fail "mirror install via wget left no go binary"
mirror_wget=$(grep 'mirror.test.invalid/dl/go1.21.6.darwin-arm64.tar.gz' "${case_dir}/wget-args.log" | tail -n 1 || true)
assert_contains "$mirror_wget" "-e netrc=off" "wget mirror archive skips netrc"
pass "the wget branch skips ~/.netrc for mirror downloads like curl"

# wget -O restarts a file, so gos must not promise a resume it cannot do.
case_dir="${test_root}/wget-partial"
mkdir -p "${case_dir}/cache"
printf 'half of ' >"${case_dir}/cache/go1.21.6.darwin-arm64.tar.gz.partial"
GOS_TEST_DOWNLOADER=wget run_gos "$case_dir" bash "$script" install 1.21.6
[ "$status" -eq 0 ] || fail "install via wget with a partial failed: ${output}"
assert_contains "$output" "Downloading go1.21.6.darwin-arm64.tar.gz..." "wget restarts a partial"
assert_not_contains "$output" "Resuming download" "wget never claims to resume"
pass "wget-only hosts are told the download restarts, not resumes"

case_dir="${test_root}/no-downloader"
GOS_TEST_DOWNLOADER=none run_gos "$case_dir" bash "$script" install 1.21.6
[ "$status" -ne 0 ] || fail "install without curl or wget should fail"
assert_contains "$output" "neither curl nor wget found. Install one and try again." "no downloader error"
GOS_TEST_DOWNLOADER=none run_gos "$case_dir" bash "$script" doctor --json
assert_json "$output" "doctor --json without a downloader"
assert_contains "$output" '"name":"download","status":"problem"' "doctor reports the missing downloader"
pass "a host without curl or wget gets a clear error and a doctor problem"

case_dir="${test_root}/busybox-wget"
GOS_TEST_DOWNLOADER=wget GOS_TEST_WGET_BUSYBOX=1 run_gos "$case_dir" bash "$script" install 1.21.6
assert_status 1 "$status" "BusyBox wget rejected with exit 1 (not network exit 3)" "$output"
assert_contains "$output" "BusyBox wget" "BusyBox wget actionable error"
assert_contains "$output" "Install curl or GNU wget" "BusyBox wget guidance"
GOS_TEST_DOWNLOADER=wget GOS_TEST_WGET_BUSYBOX=1 run_gos "$case_dir" bash "$script" doctor --json
assert_json "$output" "doctor --json with BusyBox wget"
assert_contains "$output" '"name":"download","status":"problem"' "doctor reports BusyBox wget as problem"
pass "BusyBox wget lacking strict TLS flags is rejected with an actionable error and reported by doctor"

# BSD sha256 -q (FreeBSD/OpenBSD/DragonFly) and NetBSD cksum -a sha256 -q.
for bsd_tool in sha256 cksum; do
  case_dir="${test_root}/bsd-hash-${bsd_tool}"
  bsd_bin="${case_dir}/bsd-bin"
  mkdir -p "$bsd_bin"
  # Copy minimal tools excluding sha256sum and shasum so _gos_sha256_tool hits BSD paths.
  for t in bash uname tr cut awk sed grep head tail cat rm mv cp mkdir chmod ln mktemp find xargs sort uniq wc dirname basename readlink tar curl jq; do
    if tp=$(PATH="$original_path" command -v "$t" 2>/dev/null); then
      ln -sf "$tp" "${bsd_bin}/${t}"
    fi
  done
  empty_sha="e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
  if [ "$bsd_tool" = "sha256" ]; then
    cat >"${bsd_bin}/sha256" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = "-q" ]; then
  shift
  if [ "\$#" -eq 0 ]; then
    printf '%s\n' "${empty_sha}"
  else
    printf 'deadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeef\n'
  fi
  exit 0
fi
exit 1
EOF
    chmod +x "${bsd_bin}/sha256"
  else
    cat >"${bsd_bin}/cksum" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = "-a" ] && [ "\${2:-}" = "sha256" ] && [ "\${3:-}" = "-q" ]; then
  shift 3
  if [ "\$#" -eq 0 ]; then
    printf '%s\n' "${empty_sha}"
  else
    printf 'deadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeef\n'
  fi
  exit 0
fi
exit 1
EOF
    chmod +x "${bsd_bin}/cksum"
  fi
  printf 'payload' >"${case_dir}/sample"
  bsd_out=$(PATH="$bsd_bin" bash -c 'eval "$(sed "\$d" "$1")"; _gos_sha256 "$2"' _ "$script" "${case_dir}/sample")
  [ "$bsd_out" = "deadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeef" ] \
    || fail "BSD ${bsd_tool} fallback failed: got '${bsd_out}'"
done
pass "BSD sha256 -q and NetBSD cksum -a sha256 -q work when sha256sum/shasum are absent"

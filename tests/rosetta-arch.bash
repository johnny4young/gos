#!/usr/bin/env bash
set -euo pipefail
# gos-suite: skip-os=windows
# Architecture choice on Apple Silicon: releases and local archives that only
# exist as amd64, verify's reference archive, rollback and mixed-arch runs.

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/lib.bash
. "${repo_root}/tests/lib.bash"
script="${repo_root}/gos.sh"
# shellcheck source=tests/lib-features.bash
. "${repo_root}/tests/lib-features.bash"

# Digests differ per arch here: the fake archives all hash to "expectedsha".
feed="${test_root}/feed.json"
cat >"$feed" <<'JSON'
[
  {"version": "go1.21.6", "files": [
    {"filename": "go1.21.6.darwin-arm64.tar.gz", "os": "darwin", "arch": "arm64", "kind": "archive", "sha256": "arm64sha"},
    {"filename": "go1.21.6.darwin-amd64.tar.gz", "os": "darwin", "arch": "amd64", "kind": "archive", "sha256": "expectedsha"}
  ]},
  {"version": "go1.16.0", "files": [
    {"filename": "go1.16.0.darwin-arm64.tar.gz", "os": "darwin", "arch": "arm64", "kind": "archive", "sha256": "expectedsha"}
  ]},
  {"version": "go1.15.15", "files": [
    {"filename": "go1.15.15.darwin-amd64.tar.gz", "os": "darwin", "arch": "amd64", "kind": "archive", "sha256": "expectedsha"}
  ]}
]
JSON
export GOS_TEST_FEED_DEFAULT_FILE="$feed" GOS_TEST_FEED_ALL_FILE="$feed"

rosetta() { GOS_TEST_UNAME_M=x86_64 GOS_TEST_PROC_TRANSLATED=1 run_gos "$@"; }

# ---- releases with no darwin-arm64 build ----------------------------------

for shell_arch in x86_64 arm64; do
  case_dir="${test_root}/pre-1.16-${shell_arch}"
  GOS_TEST_UNAME_M="$shell_arch" GOS_TEST_PROC_TRANSLATED=1 \
    run_gos "$case_dir" bash "$script" install 1.15.15
  assert_status 0 "$status" "install 1.15.15 from ${shell_arch}" "$output"
  assert_contains "$output" "go1.15.15 has no darwin-arm64 build; using darwin-amd64, which needs Rosetta 2." "1.15.15 notice"
  assert_contains "$("${case_dir}/go/bin/go" version)" "go1.15.15 darwin/amd64" "1.15.15 is the amd64 build"
  GOS_TEST_UNAME_M="$shell_arch" GOS_TEST_PROC_TRANSLATED=1 \
    run_gos "$case_dir" env PATH="${case_dir}/go/bin:${fake_bin}:${original_path}" bash "$script" doctor
  assert_not_contains "$output" "go-arch" "doctor cannot ask for an arm64 1.15.15"
  GOS_TEST_UNAME_M="$shell_arch" GOS_TEST_PROC_TRANSLATED=1 \
    run_gos "$case_dir" bash "$script" install 1.16.0
  assert_status 0 "$status" "install 1.16.0 from ${shell_arch}" "$output"
  assert_not_contains "$output" "Rosetta" "1.16.0 needs no fallback"
  assert_contains "$("${case_dir}/go/bin/go" version)" "go1.16.0 darwin/arm64" "1.16.0 is the arm64 build"
done
case_dir="${test_root}/pre-1.16-explicit"
GOS_TEST_ARCH=arm64 rosetta "$case_dir" bash "$script" install 1.15.15
[ "$status" -ne 0 ] || fail "an explicit GOS_ARCH=arm64 must not fall back to amd64: ${output}"
pass "Apple Silicon installs amd64 for releases before 1.16 unless GOS_ARCH is set"

# ---- local archives -------------------------------------------------------

case_dir="${test_root}/from-file"
mkdir -p "$case_dir"
amd64_archive="${case_dir}/go1.21.6.darwin-amd64.tar.gz"
renamed_archive="${case_dir}/go.tar.gz"
printf 'local archive\n' >"$amd64_archive"
cp "$amd64_archive" "$renamed_archive"
rosetta "$case_dir" bash "$script" install 1.21.6 --from-file "$amd64_archive"
assert_status 0 "$status" "Rosetta --from-file amd64 archive" "$output"
assert_contains "$output" "Using ${amd64_archive} as go1.21.6.darwin-amd64.tar.gz." "from-file keeps the archive's arch"
assert_contains "$output" "Checksum verified." "from-file amd64 checksum"
assert_contains "$("${case_dir}/go/bin/go" version)" "darwin/amd64" "from-file installed amd64"

rosetta "$case_dir" bash "$script" install 1.21.6 --from-file "$renamed_archive"
assert_status 4 "$status" "renamed amd64 archive" "$output"
assert_contains "$output" "checksum mismatch! Expected arm64sha" "renamed archive is checked as the host arch"
assert_contains "$output" "set GOS_ARCH, for example GOS_ARCH=amd64." "renamed archive hint"
GOS_TEST_ARCH=amd64 rosetta "$case_dir" bash "$script" install 1.21.6 --from-file "$renamed_archive"
assert_status 0 "$status" "renamed amd64 archive with GOS_ARCH" "$output"

# The name selects which digest applies; it never relaxes the check.
GOS_TEST_SHA256_VALUE=arm64sha rosetta "$case_dir" bash "$script" install 1.21.6 --from-file "$amd64_archive"
assert_status 4 "$status" "amd64 name over other bytes" "$output"
assert_contains "$output" "checksum mismatch! Expected expectedsha, got arm64sha." "amd64 name requires the amd64 digest"
pass "install --from-file accepts a darwin-amd64 archive on Apple Silicon against its own digest"

# ---- verify ---------------------------------------------------------------

case_dir="${test_root}/verify"
verify_versions="${case_dir}/versions"
verify_go="${verify_versions}/go1.21.6"
export GOS_TEST_VERSIONS_DIR="$verify_versions"
GOS_TEST_ARCH=amd64 rosetta "$case_dir" bash "$script" install 1.21.6
assert_status 0 "$status" "amd64 install before verify" "$output"
for env_arch in "" arm64 amd64; do
  GOS_TEST_ARCH="$env_arch" rosetta "$case_dir" bash "$script" verify 1.21.6
  assert_status 0 "$status" "verify amd64 with GOS_ARCH='${env_arch}'" "$output"
  assert_contains "$output" "0 modified, 0 missing (archive go1.21.6.darwin-amd64.tar.gz" "verify uses the installed arch with GOS_ARCH='${env_arch}'"
done

cat >"${verify_go}/bin/go" <<TAMPERED_GO
#!/usr/bin/env bash
: >"${case_dir}/executed"
echo "go version go1.21.6 darwin/amd64"
TAMPERED_GO
GOS_TEST_ARCH=arm64 rosetta "$case_dir" bash "$script" verify 1.21.6
assert_status 4 "$status" "verify of a tampered go" "$output"
assert_contains "$output" "  modified: bin/go" "verify flags the tampered go"
assert_contains "$output" "GOS_ARCH=amd64 gos install 1.21.6 --from-file <archive>" "repair command names the arch"
rosetta "$case_dir" bash "$script" verify 1.21.6
[ ! -e "${case_dir}/executed" ] || fail "verify ran the go binary it was checking"
unset GOS_TEST_VERSIONS_DIR
pass "verify checks the installed arch without running the installed go"

# ---- side-by-side ---------------------------------------------------------

symlink_probe="${test_root}/symlink-probe"
if ln -s "$script" "$symlink_probe" 2>/dev/null && [ -L "$symlink_probe" ]; then
  # Replacing the active version in place keeps the older rollback.
  case_dir="${test_root}/rollback"
  export GOS_TEST_VERSIONS_DIR="${case_dir}/versions"
  run_gos "$case_dir" bash "$script" install 1.16.0
  assert_status 0 "$status" "rollback target install" "$output"
  GOS_TEST_ARCH=amd64 run_gos "$case_dir" bash "$script" install 1.15.15
  assert_contains "$output" "Rollback available: gos rollback" "switching versions saves a rollback"
  printf '#!/usr/bin/env bash\necho "go version go1.15.15 darwin/arm64"\n' >"${case_dir}/versions/go1.15.15/bin/go"
  GOS_TEST_ARCH=amd64 run_gos "$case_dir" env PATH="${case_dir}/go/bin:${fake_bin}:${original_path}" bash "$script" install 1.15.15
  assert_status 0 "$status" "replace the active version" "$output"
  assert_contains "$output" "reinstalling." "the active version was replaced"
  assert_not_contains "$output" "Rollback available" "replacing the active version offers no new rollback"
  [ "$(readlink "${case_dir}/go.gos-rollback")" = "${case_dir}/versions/go1.16.0" ] || fail "the older rollback was lost"
  for leftover in "${case_dir}"/go.gos-backup.*; do
    [ ! -L "$leftover" ] || fail "leftover activation backup: ${leftover}"
  done
  run_gos "$case_dir" bash "$script" rollback
  assert_status 0 "$status" "rollback after replacing the active version" "$output"
  assert_contains "$("${case_dir}/go/bin/go" version)" "go1.16.0" "rollback restores the older version"
  pass "replacing the active version with another arch keeps the older rollback"

  # A version another gos installs while this one waits for the lock is kept.
  case_dir="${test_root}/lock-race"
  race_go="${case_dir}/versions/go1.15.15/bin/go"
  race_bin="${case_dir}/bin"
  mkdir -p "$race_bin"
  real_mkdir="$(command -v mkdir)"
  cat >"${race_bin}/mkdir" <<RACE_MKDIR
#!/usr/bin/env bash
case "\$*" in
  *.gos-lock)
    "$real_mkdir" -p "${race_go%/*}"
    printf '#!/usr/bin/env bash\necho "go version go1.15.15 darwin/arm64"\n' >"$race_go"
    chmod +x "$race_go"
    ;;
esac
exec "$real_mkdir" "\$@"
RACE_MKDIR
  chmod +x "${race_bin}/mkdir"
  GOS_TEST_VERSIONS_DIR="${case_dir}/versions" GOS_TEST_ARCH=amd64 \
    run_gos "$case_dir" env PATH="${race_bin}:${fake_bin}:${original_path}" bash "$script" run 1.15.15 go version
  assert_status 2 "$status" "run over a version installed meanwhile" "$output"
  assert_contains "$output" "is arm64, but GOS_ARCH=amd64" "the concurrent install is reported"
  assert_contains "$("$race_go" version)" "darwin/arm64" "the concurrent install is kept"
  [ ! -e "${case_dir}/go.gos-lock" ] || fail "the refusal left the lock behind"
  pass "run refuses a wrong-arch version installed while it waited for the lock"

  # Mixed architectures warn once on stderr, and only without GOS_ARCH.
  case_dir="${test_root}/mixed"
  export GOS_TEST_VERSIONS_DIR="${case_dir}/versions"
  GOS_TEST_ARCH=amd64 rosetta "$case_dir" bash "$script" install 1.15.15
  GOS_TEST_STDERR_FILE="${case_dir}/stderr" rosetta "$case_dir" bash "$script" each 1.15.15,1.16.0 -- go version
  assert_status 0 "$status" "mixed each" "$output"
  assert_not_contains "$output" "mixes architectures" "each keeps the warning off stdout"
  assert_contains "$(cat "${case_dir}/stderr")" "gos each mixes architectures (go1.15.15 is amd64, go1.16.0 is arm64)" "each names both versions"
  assert_contains "$(cat "${case_dir}/stderr")" "set GOS_ARCH=amd64 to use one." "each names the fix"
  [ "$(grep -c 'mixes architectures' "${case_dir}/stderr")" -eq 1 ] || fail "each must warn once"
  rosetta "$case_dir" bash "$script" bisect --good 1.15.15 --bad 1.21.6 -- sh -c 'case "$(go version)" in *1.21.6*) exit 1 ;; esac'
  assert_contains "$output" "gos bisect mixes architectures" "bisect warns"
  rosetta "$case_dir" bash "$script" each 1.15.15 -- go version
  assert_not_contains "$output" "mixes architectures" "one arch does not warn"
  GOS_TEST_UNAME_M=x86_64 run_gos "$case_dir" bash "$script" each 1.15.15 -- go version
  assert_not_contains "$output" "mixes architectures" "an Intel Mac does not warn"
  GOS_TEST_ARCH=amd64 rosetta "$case_dir" bash "$script" each 1.15.15,1.21.6 -- go version
  assert_status 0 "$status" "each with GOS_ARCH=amd64" "$output"
  assert_not_contains "$output" "mixes architectures" "GOS_ARCH silences the warning"
  pass "each and bisect warn once when they would mix architectures"
fi

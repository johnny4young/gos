#!/usr/bin/env bash
set -euo pipefail
# gos-suite: skip-os=windows
# gos self-update verification and replacement.

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/lib.bash
. "${repo_root}/tests/lib.bash"
script="${repo_root}/gos.sh"
# shellcheck source=tests/lib-features.bash
. "${repo_root}/tests/lib-features.bash"

for candidate in 1.6.9 9.9.9evil; do
  case_dir="${test_root}/self-update-reject-${candidate}"
  mkdir -p "${case_dir}/app"
  cp "$script" "${case_dir}/app/gos"
  chmod +x "${case_dir}/app/gos"
  sed "s/^GOS_VERSION=.*/GOS_VERSION=\"${candidate}\"/" "$script" >"${case_dir}/release-gos.sh"
  original_self_update_sha="$(sha256_file "${case_dir}/app/gos")"

  GOS_TEST_SELFUPDATE_SCRIPT="${case_dir}/release-gos.sh" run_gos "$case_dir" bash "${case_dir}/app/gos" self-update
  [ "$status" -ne 0 ] || fail "self-update should reject release version ${candidate}"
  current_self_update_sha="$(sha256_file "${case_dir}/app/gos")"
  [ "$current_self_update_sha" = "$original_self_update_sha" ] \
    || fail "self-update changed the installed script for rejected version ${candidate}"

  case "$candidate" in
    1.6.9) assert_contains "$output" "Refusing to downgrade" "self-update downgrade rejection" ;;
    *) assert_contains "$output" "invalid version" "self-update malformed version rejection" ;;
  esac
done
pass "self-update rejects older and malformed release versions before replacement"

case_dir="${test_root}/self-update-duplicate-version"
mkdir -p "${case_dir}/app"
cp "$script" "${case_dir}/app/gos"
chmod +x "${case_dir}/app/gos"
awk '{ if ($0 ~ /^GOS_VERSION=/) { print "GOS_VERSION=\"9.9.9\""; print "GOS_VERSION=\"9.9.8\"" } else print }' \
  "$script" >"${case_dir}/release-gos.sh"
original_self_update_sha="$(sha256_file "${case_dir}/app/gos")"
GOS_TEST_SELFUPDATE_SCRIPT="${case_dir}/release-gos.sh" run_gos "$case_dir" bash "${case_dir}/app/gos" self-update
[ "$status" -ne 0 ] || fail "self-update should reject duplicate GOS_VERSION assignments"
assert_contains "$output" "exactly one GOS_VERSION assignment (found 2)" "self-update duplicate version rejection"
current_self_update_sha="$(sha256_file "${case_dir}/app/gos")"
[ "$current_self_update_sha" = "$original_self_update_sha" ] || fail "duplicate GOS_VERSION assignments changed the installed script"
pass "self-update requires exactly one release version assignment"

for manifest_kind in duplicate malformed; do
  case_dir="${test_root}/self-update-checksums-${manifest_kind}"
  mkdir -p "${case_dir}/app"
  cp "$script" "${case_dir}/app/gos"
  chmod +x "${case_dir}/app/gos"
  sed 's/^GOS_VERSION=.*/GOS_VERSION="9.9.9"/' "$script" >"${case_dir}/release-gos.sh"
  case "$manifest_kind" in
    duplicate)
      printf '%s  gos.sh\n%s  gos.sh\n' \
        aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa \
        aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa >"${case_dir}/checksums.txt"
      ;;
    malformed) printf 'not-a-sha  gos.sh\n' >"${case_dir}/checksums.txt" ;;
  esac
  original_self_update_sha="$(sha256_file "${case_dir}/app/gos")"
  GOS_TEST_SELFUPDATE_SCRIPT="${case_dir}/release-gos.sh" \
    GOS_TEST_SELFUPDATE_CHECKSUMS_FILE="${case_dir}/checksums.txt" \
    run_gos "$case_dir" bash "${case_dir}/app/gos" self-update
  [ "$status" -ne 0 ] || fail "self-update should reject ${manifest_kind} gos.sh checksum metadata"
  assert_contains "$output" "exactly one valid SHA256 entry for gos.sh" "self-update ${manifest_kind} checksum rejection"
  current_self_update_sha="$(sha256_file "${case_dir}/app/gos")"
  [ "$current_self_update_sha" = "$original_self_update_sha" ] || fail "${manifest_kind} checksum metadata changed the installed script"
done
pass "self-update rejects ambiguous and malformed checksum metadata"

case_dir="${test_root}/self-update"
mkdir -p "${case_dir}/app"
cp "$script" "${case_dir}/app/gos"
chmod +x "${case_dir}/app/gos"
sed 's/^GOS_VERSION=.*/GOS_VERSION="9.9.9"/' "$script" >"${case_dir}/release-gos.sh"
GOS_TEST_PARSERS=none GOS_TEST_SELFUPDATE_SCRIPT="${case_dir}/release-gos.sh" run_gos "$case_dir" bash "${case_dir}/app/gos" self-update
[ "$status" -eq 0 ] || fail "self-update failed: ${output}"
assert_contains "$output" "Checksum verified." "self-update checksum"
assert_contains "$output" "Warning: release attestation not verified (gh CLI not installed)" "self-update warns when gh is missing"
assert_contains "$output" "gos updated: v${gos_version} -> v9.9.9" "self-update version change"
grep -q '^GOS_VERSION="9.9.9"$' "${case_dir}/app/gos" || fail "self-update did not replace the script"
[ -x "${case_dir}/app/gos" ] || fail "self-update lost the executable bit"
GOS_TEST_PARSERS=none GOS_TEST_SELFUPDATE_SCRIPT="${case_dir}/release-gos.sh" run_gos "$case_dir" bash "${case_dir}/app/gos" self-update
[ "$status" -eq 0 ] || fail "idempotent self-update failed: ${output}"
assert_contains "$output" "Already on the latest gos (v9.9.9)." "self-update idempotent"
pass "self-update replaces the script after checksum and syntax validation"

# Attestation verification during self-update (fake gh on PATH + GOS_REQUIRE_ATTESTATION).
gh_dir="${test_root}/gh-bin"
mkdir -p "$gh_dir"
cat >"${gh_dir}/gh" <<'FAKE_GH'
#!/usr/bin/env bash
printf 'GH_HOST=%s %s\n' "${GH_HOST:-}" "$*" >>"$GOS_TEST_GH_LOG"
target="${!#}"
case "${GOS_TEST_GH_MODE:-verified}" in
  verified)
    echo "Loaded digest sha256:aaaa for file://${target}"
    echo "✓ Verification succeeded!"
    exit 0
    ;;
  unauthenticated)
    echo "To get started with GitHub CLI, please run:  gh auth login" >&2
    exit 4
    ;;
  unsupported)
    echo 'unknown command "attestation" for "gh"' >&2
    exit 1
    ;;
  unknown-flag)
    echo "unknown flag: --signer-workflow" >&2
    exit 1
    ;;
  network)
    echo "dial tcp: lookup api.github.com: no such host" >&2
    exit 1
    ;;
  failed)
    echo "Loaded digest sha256:aaaa for file://${target}"
    echo "✗ Verification failed: no attestations found for subject" >&2
    exit 1
    ;;
  crlf-failed)
    printf 'Loaded digest sha256:aaaa for file://%s\r\n' "$target"
    printf '✗ Verification failed: certificate identity mismatch\r\n\r\n' >&2
    exit 1
    ;;
esac
FAKE_GH
chmod +x "${gh_dir}/gh"

run_self_update_with_gh() {
  local case_dir="$1" mode="$2" req="${3:-}" target_script="$4" release_script="$5"
  output=""
  status=0
  mkdir -p "$case_dir"
  : >"${case_dir}/urls.log"
  : >"${case_dir}/gh.log"
  set +e
  output="$(
    PATH="${gh_dir}:${fake_bin}:${tools_bin}" \
      GOS_INSTALL_DIR="${case_dir}/go" \
      GOS_CACHE_DIR="${case_dir}/cache" \
      GOS_REQUIRE_ATTESTATION="$req" \
      GOS_TEST_URL_LOG="${case_dir}/urls.log" \
      GOS_TEST_CURL_ARGS_LOG="${case_dir}/curl-args.log" \
      GOS_TEST_REAL_MV="$real_mv" \
      GOS_TEST_REAL_CP="$real_cp" \
      GOS_TEST_SELFUPDATE_SCRIPT="$release_script" \
      GOS_TEST_GH_LOG="${case_dir}/gh.log" \
      GOS_TEST_GH_MODE="$mode" \
      bash "$target_script" self-update 2>&1
  )"
  status=$?
  set -e
}

case_dir="${test_root}/self-update-attestation-verified"
mkdir -p "${case_dir}/app"
cp "$script" "${case_dir}/app/gos"
chmod +x "${case_dir}/app/gos"
sed 's/^GOS_VERSION=.*/GOS_VERSION="9.9.9"/' "$script" >"${case_dir}/release-gos.sh"
GH_HOST=github.corp.example run_self_update_with_gh "$case_dir" verified 1 "${case_dir}/app/gos" "${case_dir}/release-gos.sh"
assert_status 0 "$status" "self-update with verified attestation" "$output"
assert_contains "$output" "Checksum verified." "self-update verified checksum"
assert_contains "$output" "Attestation verified (johnny4young/gos/.github/workflows/release.yml)." "self-update verified attestation message"
assert_contains "$output" "gos updated: v${gos_version} -> v9.9.9" "self-update verified updated"
grep -qE '^GH_HOST=github\.com attestation verify --repo johnny4young/gos --signer-workflow johnny4young/gos/\.github/workflows/release\.yml -- .+/gos\.sh$' "${case_dir}/gh.log" \
  || fail "self-update must pin GH_HOST=github.com and pass --signer-workflow before -- <file>: $(cat "${case_dir}/gh.log")"
grep -q '^GOS_VERSION="9.9.9"$' "${case_dir}/app/gos" || fail "self-update verified did not replace script"
pass "self-update verifies release attestation with pinned signer workflow and GH_HOST=github.com"

case_dir="${test_root}/self-update-attestation-failed"
mkdir -p "${case_dir}/app" "${case_dir}/connect-auth"
cp "$script" "${case_dir}/app/gos"
chmod +x "${case_dir}/app/gos"
sed 's/^GOS_VERSION=.*/GOS_VERSION="9.9.9"/' "$script" >"${case_dir}/release-gos.sh"
original_self_update_sha="$(sha256_file "${case_dir}/app/gos")"
TMPDIR="${case_dir}/connect-auth" run_self_update_with_gh "$case_dir" failed "" "${case_dir}/app/gos" "${case_dir}/release-gos.sh"
assert_status 4 "$status" "self-update failed attestation with connect-auth path" "$output"
assert_contains "$output" "release attestation verification failed for gos v9.9.9" "self-update failed attestation error"
current_self_update_sha="$(sha256_file "${case_dir}/app/gos")"
[ "$current_self_update_sha" = "$original_self_update_sha" ] || fail "failed attestation modified the installed script"

run_self_update_with_gh "$case_dir" crlf-failed "" "${case_dir}/app/gos" "${case_dir}/release-gos.sh"
assert_status 4 "$status" "self-update crlf failed attestation" "$output"
assert_contains "$output" "(✗ Verification failed: certificate identity mismatch). Aborting." "self-update strips CR from attestation detail"
case "$output" in
  *$'\r'*) fail "self-update attestation detail must not contain CR" ;;
esac
[ "$(sha256_file "${case_dir}/app/gos")" = "$original_self_update_sha" ] || fail "crlf failed attestation modified the installed script"
pass "self-update fails closed with exit 4 on attestation failure regardless of target path or CRLF output"

case_dir="${test_root}/self-update-attestation-unavailable"
mkdir -p "${case_dir}/app"
cp "$script" "${case_dir}/app/gos"
chmod +x "${case_dir}/app/gos"
sed 's/^GOS_VERSION=.*/GOS_VERSION="9.9.9"/' "$script" >"${case_dir}/release-gos.sh"
original_self_update_sha="$(sha256_file "${case_dir}/app/gos")"

# Missing gh + GOS_REQUIRE_ATTESTATION=1 -> abort exit 4 without modifying script.
GOS_TEST_PARSERS=none GOS_TEST_REQUIRE_ATTESTATION=1 GOS_TEST_SELFUPDATE_SCRIPT="${case_dir}/release-gos.sh" \
  run_gos "$case_dir" bash "${case_dir}/app/gos" self-update
assert_status 4 "$status" "self-update missing gh with GOS_REQUIRE_ATTESTATION=1" "$output"
assert_contains "$output" "GOS_REQUIRE_ATTESTATION=1 but the GitHub CLI (gh) is not installed" "self-update missing gh required error"
[ "$(sha256_file "${case_dir}/app/gos")" = "$original_self_update_sha" ] || fail "missing gh with GOS_REQUIRE_ATTESTATION=1 modified script"

# Unauthenticated, older gh missing --signer-workflow, and network errors all
# classify as unavailable: exit 4 when required, warn and proceed by default.
for unavail_mode in unauthenticated unknown-flag network; do
  cp "$script" "${case_dir}/app/gos"
  chmod +x "${case_dir}/app/gos"
  original_self_update_sha="$(sha256_file "${case_dir}/app/gos")"
  run_self_update_with_gh "$case_dir" "$unavail_mode" 1 "${case_dir}/app/gos" "${case_dir}/release-gos.sh"
  assert_status 4 "$status" "self-update ${unavail_mode} with GOS_REQUIRE_ATTESTATION=1" "$output"
  assert_contains "$output" "GOS_REQUIRE_ATTESTATION=1 but build attestation could not be verified" "self-update ${unavail_mode} required error"
  [ "$(sha256_file "${case_dir}/app/gos")" = "$original_self_update_sha" ] || fail "${unavail_mode} with GOS_REQUIRE_ATTESTATION=1 modified script"

  run_self_update_with_gh "$case_dir" "$unavail_mode" "" "${case_dir}/app/gos" "${case_dir}/release-gos.sh"
  assert_status 0 "$status" "self-update ${unavail_mode} default" "$output"
  assert_contains "$output" "Warning: release attestation not verified" "self-update ${unavail_mode} warning"
  assert_contains "$output" "gos updated: v${gos_version} -> v9.9.9" "self-update ${unavail_mode} updates"
  grep -q '^GOS_VERSION="9.9.9"$' "${case_dir}/app/gos" || fail "self-update ${unavail_mode} did not replace script"
done

# Explicit GOS_REQUIRE_ATTESTATION=0 behaves like default when gh is missing.
cp "$script" "${case_dir}/app/gos"
chmod +x "${case_dir}/app/gos"
GOS_TEST_PARSERS=none GOS_TEST_REQUIRE_ATTESTATION=0 GOS_TEST_SELFUPDATE_SCRIPT="${case_dir}/release-gos.sh" \
  run_gos "$case_dir" bash "${case_dir}/app/gos" self-update
assert_status 0 "$status" "self-update missing gh with GOS_REQUIRE_ATTESTATION=0" "$output"
assert_contains "$output" "Warning: release attestation not verified (gh CLI not installed)" "self-update explicit 0 warning"
pass "self-update warns on unavailable attestation by default and fails closed with exit 4 when GOS_REQUIRE_ATTESTATION=1"

case_dir="${test_root}/self-update-attestation-invalid-env"
mkdir -p "${case_dir}/app"
cp "$script" "${case_dir}/app/gos"
chmod +x "${case_dir}/app/gos"
sed 's/^GOS_VERSION=.*/GOS_VERSION="9.9.9"/' "$script" >"${case_dir}/release-gos.sh"
original_self_update_sha="$(sha256_file "${case_dir}/app/gos")"
GOS_TEST_PARSERS=none GOS_TEST_REQUIRE_ATTESTATION=yes GOS_TEST_SELFUPDATE_SCRIPT="${case_dir}/release-gos.sh" \
  run_gos "$case_dir" bash "${case_dir}/app/gos" self-update
assert_status 2 "$status" "self-update rejects invalid GOS_REQUIRE_ATTESTATION" "$output"
assert_contains "$output" "GOS_REQUIRE_ATTESTATION='yes' must be unset, '0', or '1'" "self-update invalid env message"
[ ! -s "${case_dir}/urls.log" ] || fail "invalid GOS_REQUIRE_ATTESTATION must fail before network access"
[ "$(sha256_file "${case_dir}/app/gos")" = "$original_self_update_sha" ] || fail "invalid GOS_REQUIRE_ATTESTATION modified script"
pass "self-update rejects invalid GOS_REQUIRE_ATTESTATION with exit 2 before network access"

case_dir="${test_root}/self-update-mv-failure"
mkdir -p "${case_dir}/app"
cp "$script" "${case_dir}/app/gos"
chmod +x "${case_dir}/app/gos"
sed 's/^GOS_VERSION=.*/GOS_VERSION="9.9.9"/' "$script" >"${case_dir}/release-gos.sh"
original_self_update_sha="$(shasum -a 256 "${case_dir}/app/gos" | cut -d' ' -f1)"
resolved_self_update_path="$(cd "${case_dir}/app" && pwd -P)/gos"
GOS_TEST_PARSERS=none \
  GOS_TEST_SELFUPDATE_SCRIPT="${case_dir}/release-gos.sh" \
  GOS_TEST_MV_FAIL_DEST="$resolved_self_update_path" \
  run_gos "$case_dir" bash "${case_dir}/app/gos" self-update
[ "$status" -ne 0 ] || fail "self-update should fail when final replacement mv fails"
assert_contains "$output" "failed to replace ${resolved_self_update_path}" "self-update mv failure message"
assert_contains "$output" "simulated mv failure" "self-update surfaces mv failure"
current_self_update_sha="$(shasum -a 256 "${case_dir}/app/gos" | cut -d' ' -f1)"
[ "$current_self_update_sha" = "$original_self_update_sha" ] || fail "self-update mv failure changed the installed script"
grep -q "^GOS_VERSION=\"${gos_version}\"$" "${case_dir}/app/gos" || fail "self-update mv failure did not preserve the original version"
pass "self-update preserves the current script when final replacement fails"

case_dir="${test_root}/self-update-git"
mkdir -p "${case_dir}/repo/.git"
cp "$script" "${case_dir}/repo/gos"
GOS_TEST_SELFUPDATE_SCRIPT="${case_dir}/repo/gos" run_gos "$case_dir" bash "${case_dir}/repo/gos" self-update
[ "$status" -ne 0 ] || fail "self-update inside a git checkout should fail"
assert_contains "$output" "runs from a git checkout" "self-update git guard"
pass "self-update refuses to overwrite a git checkout"

# gos self-uninstall previews with --dry-run, cleans cache/completions/script,
# preserves unrelated files and git checkouts, and removes Go toolchains with --all.
case_dir="${test_root}/self-uninstall"
mkdir -p "${case_dir}/bin" "${case_dir}/cache" "${case_dir}/xdg-data/bash-completion/completions" "${case_dir}/go/bin"
cp "$script" "${case_dir}/bin/gos"
chmod +x "${case_dir}/bin/gos"
printf 'archive' >"${case_dir}/cache/go1.21.6.darwin-arm64.tar.gz"
printf 'keep-me' >"${case_dir}/cache/unrelated.txt"
printf '# _gos_completions\n' >"${case_dir}/xdg-data/bash-completion/completions/gos"
printf '#!/bin/sh\necho "go version go1.21.6 darwin/arm64"\n' >"${case_dir}/go/bin/go"
chmod +x "${case_dir}/go/bin/go"

XDG_DATA_HOME="${case_dir}/xdg-data" XDG_CONFIG_HOME="${case_dir}/xdg-config" \
  run_gos "$case_dir" bash "${case_dir}/bin/gos" self-uninstall --dry-run
assert_status 0 "$status" "self-uninstall --dry-run" "$output"
assert_contains "$output" "Would remove cache file:" "dry-run previews cache removal"
assert_contains "$output" "Would remove bash completions:" "dry-run previews completion removal"
assert_contains "$output" "Would remove gos script:" "dry-run previews script removal"
[ -f "${case_dir}/bin/gos" ] && [ -f "${case_dir}/cache/go1.21.6.darwin-arm64.tar.gz" ] || fail "self-uninstall --dry-run deleted files"

XDG_DATA_HOME="${case_dir}/xdg-data" XDG_CONFIG_HOME="${case_dir}/xdg-config" \
  run_gos "$case_dir" bash "${case_dir}/bin/gos" self-uninstall
assert_status 0 "$status" "self-uninstall default" "$output"
[ ! -e "${case_dir}/bin/gos" ] || fail "self-uninstall did not remove the gos script"
[ ! -e "${case_dir}/cache/go1.21.6.darwin-arm64.tar.gz" ] || fail "self-uninstall did not remove cached archive"
[ -f "${case_dir}/cache/unrelated.txt" ] || fail "self-uninstall deleted unrelated file in cache dir"
[ ! -e "${case_dir}/xdg-data/bash-completion/completions/gos" ] || fail "self-uninstall did not remove gos completion"
[ -x "${case_dir}/go/bin/go" ] || fail "self-uninstall without --all must preserve Go installation"

cp "$script" "${case_dir}/bin/gos"
chmod +x "${case_dir}/bin/gos"
XDG_DATA_HOME="${case_dir}/xdg-data" XDG_CONFIG_HOME="${case_dir}/xdg-config" \
  run_gos "$case_dir" bash "${case_dir}/bin/gos" self-uninstall --all
assert_status 0 "$status" "self-uninstall --all" "$output"
[ ! -e "${case_dir}/go" ] || fail "self-uninstall --all did not remove managed Go"
[ ! -e "${case_dir}/bin/gos" ] || fail "self-uninstall --all did not remove gos script"

mkdir -p "${case_dir}/git-repo/.git"
cp "$script" "${case_dir}/git-repo/gos"
run_gos "$case_dir" bash "${case_dir}/git-repo/gos" self-uninstall
assert_status 0 "$status" "self-uninstall skips git checkout script" "$output"
assert_contains "$output" "Skipped removing gos script: runs from a git checkout" "self-uninstall git guard"
[ -f "${case_dir}/git-repo/gos" ] || fail "self-uninstall deleted a git checkout script"
pass "self-uninstall safely previews and removes gos artifacts while respecting git checkouts and unrelated files"

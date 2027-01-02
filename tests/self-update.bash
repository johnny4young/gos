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

# Attestation outcomes during self-update; classification itself is covered in verify.bash.
run_self_update_with_gh() {
  local case_dir="$1" mode="$2" req="${3:-}" target_script="$4" release_script="$5"
  output=""
  status=0
  mkdir -p "$case_dir"
  : >"${case_dir}/urls.log"
  : >"${case_dir}/gh.log"
  set +e
  output="$(
    PATH="${gh_bin}:${fake_bin}:${tools_bin}" \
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
assert_contains "$output" "Attestation verified (johnny4young/gos/.github/workflows/release.yml)." "self-update verified attestation message"
assert_contains "$output" "gos updated: v${gos_version} -> v9.9.9" "self-update verified updated"
grep -qE '^GH_HOST=github\.com attestation verify --repo johnny4young/gos --signer-workflow johnny4young/gos/\.github/workflows/release\.yml --deny-self-hosted-runners -- .+/gos\.sh$' "${case_dir}/gh.log" \
  || fail "self-update must pin GH_HOST=github.com, --signer-workflow and --deny-self-hosted-runners before -- <file>: $(cat "${case_dir}/gh.log")"
pass "self-update verifies release attestation with pinned signer workflow and GH_HOST=github.com"

case_dir="${test_root}/self-update-attestation-failed"
mkdir -p "${case_dir}/app"
cp "$script" "${case_dir}/app/gos"
chmod +x "${case_dir}/app/gos"
sed 's/^GOS_VERSION=.*/GOS_VERSION="9.9.9"/' "$script" >"${case_dir}/release-gos.sh"
original_self_update_sha="$(sha256_file "${case_dir}/app/gos")"
run_self_update_with_gh "$case_dir" failed "" "${case_dir}/app/gos" "${case_dir}/release-gos.sh"
assert_status 4 "$status" "self-update failed attestation" "$output"
assert_contains "$output" "release attestation verification failed for gos v9.9.9" "self-update failed attestation error"
[ "$(sha256_file "${case_dir}/app/gos")" = "$original_self_update_sha" ] || fail "failed attestation modified the installed script"
pass "self-update fails closed with exit 4 on attestation failure"

case_dir="${test_root}/self-update-attestation-unavailable"
mkdir -p "${case_dir}/app"
cp "$script" "${case_dir}/app/gos"
chmod +x "${case_dir}/app/gos"
sed 's/^GOS_VERSION=.*/GOS_VERSION="9.9.9"/' "$script" >"${case_dir}/release-gos.sh"
original_self_update_sha="$(sha256_file "${case_dir}/app/gos")"

GOS_TEST_PARSERS=none GOS_TEST_REQUIRE_ATTESTATION=1 GOS_TEST_SELFUPDATE_SCRIPT="${case_dir}/release-gos.sh" \
  run_gos "$case_dir" bash "${case_dir}/app/gos" self-update
assert_status 4 "$status" "self-update missing gh with GOS_REQUIRE_ATTESTATION=1" "$output"
assert_contains "$output" "GOS_REQUIRE_ATTESTATION=1 but the GitHub CLI (gh) is not installed" "self-update missing gh required error"
[ "$(sha256_file "${case_dir}/app/gos")" = "$original_self_update_sha" ] || fail "missing gh with GOS_REQUIRE_ATTESTATION=1 modified script"

run_self_update_with_gh "$case_dir" unauthenticated 1 "${case_dir}/app/gos" "${case_dir}/release-gos.sh"
assert_status 4 "$status" "self-update unauthenticated gh with GOS_REQUIRE_ATTESTATION=1" "$output"
assert_contains "$output" "GOS_REQUIRE_ATTESTATION=1 but build attestation could not be verified" "self-update unauthenticated required error"
[ "$(sha256_file "${case_dir}/app/gos")" = "$original_self_update_sha" ] || fail "unauthenticated gh with GOS_REQUIRE_ATTESTATION=1 modified script"

run_self_update_with_gh "$case_dir" unauthenticated "" "${case_dir}/app/gos" "${case_dir}/release-gos.sh"
assert_status 0 "$status" "self-update unauthenticated gh default" "$output"
assert_contains "$output" "Warning: release attestation not verified" "self-update unauthenticated warning"
grep -q '^GOS_VERSION="9.9.9"$' "${case_dir}/app/gos" || fail "self-update with unauthenticated gh did not replace script"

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
assert_status 0 "$status" "flat self-uninstall --all" "$output"
[ ! -e "${case_dir}/go" ] || fail "flat self-uninstall --all did not remove managed Go"
[ ! -e "${case_dir}/bin/gos" ] || fail "flat self-uninstall --all did not remove gos script"

# Side by side, with staging directories that killed installs left behind.
cp "$script" "${case_dir}/bin/gos"
chmod +x "${case_dir}/bin/gos"
mkdir -p "${case_dir}/go/bin"
staging_dirs="${case_dir}/go.gos-staging.999999 ${case_dir}/versions/go1.21.6.gos-staging.999999"
for dir in $staging_dirs; do mkdir -p "${dir}/go"; done
XDG_DATA_HOME="${case_dir}/xdg-data" XDG_CONFIG_HOME="${case_dir}/xdg-config" GOS_TEST_VERSIONS_DIR="${case_dir}/versions" \
  run_gos "$case_dir" bash "${case_dir}/bin/gos" self-uninstall --all --dry-run
for dir in $staging_dirs; do
  assert_contains "$output" "Would remove orphaned staging directory: ${dir}" "self-uninstall --all --dry-run"
  [ -d "${dir}/go" ] || fail "self-uninstall --all --dry-run deleted ${dir}"
done
# The preview names a directory whose creator still holds the lock.
mkdir -p "${case_dir}/go.gos-lock" "${case_dir}/go.gos-staging.$$"
printf '%s\n' "$$" >"${case_dir}/go.gos-lock/pid"
XDG_DATA_HOME="${case_dir}/xdg-data" XDG_CONFIG_HOME="${case_dir}/xdg-config" GOS_TEST_VERSIONS_DIR="${case_dir}/versions" \
  run_gos "$case_dir" bash "${case_dir}/bin/gos" self-uninstall --all --dry-run
assert_status 0 "$status" "self-uninstall --all --dry-run beside a live install" "$output"
assert_contains "$output" "Keeping staging directory at ${case_dir}/go.gos-staging.$$: a gos lock covers it." "dry-run names staging in use"
assert_not_contains "$output" "Would remove orphaned staging directory: ${case_dir}/go.gos-staging.$$" "dry-run never previews removing staging in use"
rm -rf "${case_dir}/go.gos-lock" "${case_dir}/go.gos-staging.$$"
XDG_DATA_HOME="${case_dir}/xdg-data" XDG_CONFIG_HOME="${case_dir}/xdg-config" GOS_TEST_VERSIONS_DIR="${case_dir}/versions" \
  run_gos "$case_dir" bash "${case_dir}/bin/gos" self-uninstall --all
[ ! -e "${case_dir}/versions" ] && [ ! -e "${case_dir}/go.gos-staging.999999" ] \
  || fail "self-uninstall --all left staging directories behind: ${output}"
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

# gos self-uninstall and --dry-run report identical actions for active, fresh,
# stale, aged, orphaned .reclaim guards and foreign-host partial locks.
case_dir="${test_root}/self-uninstall-reclaim-guards"
mkdir -p "${case_dir}/bin" "${case_dir}/cache" "${case_dir}/xdg-data" "${case_dir}/xdg-config"
cp "$script" "${case_dir}/bin/gos"
chmod +x "${case_dir}/bin/gos"

active_base="${case_dir}/cache/go1.21.1.darwin-arm64.tar.gz.partial"
mkdir -p "${active_base}.lock" "${active_base}.lock.reclaim"
printf '99999999\n' >"${active_base}.lock/pid"
printf '%s\n' "$$" >"${active_base}.lock.reclaim/pid.$$"
printf 'active-reclaim\n' >"$active_base"

fresh_base="${case_dir}/cache/go1.21.2.darwin-arm64.tar.gz.partial"
mkdir -p "${fresh_base}.lock" "${fresh_base}.lock.reclaim"
printf '%s\n' "$$" >"${fresh_base}.lock/pid"
printf 'fresh-reclaim\n' >"$fresh_base"

aged_base="${case_dir}/cache/go1.21.3.darwin-arm64.tar.gz.partial"
mkdir -p "${aged_base}.lock" "${aged_base}.lock.reclaim"
printf '99999999\n' >"${aged_base}.lock/pid"
printf 'aged-reclaim\n' >"$aged_base"
touch -t 202001010000 "${aged_base}.lock.reclaim"

stale_base="${case_dir}/cache/go1.21.4.darwin-arm64.tar.gz.partial"
mkdir -p "${stale_base}.lock" "${stale_base}.lock.reclaim"
printf '99999999\n' >"${stale_base}.lock/pid"
printf '99999998\n' >"${stale_base}.lock.reclaim/pid.99999998"
printf 'stale-reclaim\n' >"$stale_base"

orphan_reclaim="${case_dir}/cache/go1.21.5.darwin-arm64.tar.gz.partial.lock.reclaim"
mkdir -p "$orphan_reclaim"

foreign_base="${case_dir}/cache/go1.21.6.darwin-arm64.tar.gz.partial"
mkdir -p "${foreign_base}.lock"
printf '99999999\n' >"${foreign_base}.lock/pid"
printf 'other-host.example\n' >"${foreign_base}.lock/host"
printf 'foreign-partial\n' >"$foreign_base"

multi_dead_base="${case_dir}/cache/go1.21.7.darwin-arm64.tar.gz.partial"
mkdir -p "${multi_dead_base}.lock" "${multi_dead_base}.lock.reclaim"
printf '99999999\n' >"${multi_dead_base}.lock/pid"
printf '99999997\n' >"${multi_dead_base}.lock.reclaim/pid.99999997"
printf '99999998\n' >"${multi_dead_base}.lock.reclaim/pid.99999998"
printf 'multi-dead-reclaim\n' >"$multi_dead_base"

orphan_multi_reclaim="${case_dir}/cache/go1.21.8.darwin-arm64.tar.gz.partial.lock.reclaim"
mkdir -p "$orphan_multi_reclaim"
printf '99999995\n' >"${orphan_multi_reclaim}/pid.99999995"
printf '99999996\n' >"${orphan_multi_reclaim}/pid.99999996"

XDG_DATA_HOME="${case_dir}/xdg-data" XDG_CONFIG_HOME="${case_dir}/xdg-config" \
  run_gos "$case_dir" bash "${case_dir}/bin/gos" self-uninstall --dry-run
assert_status 0 "$status" "self-uninstall --dry-run with .reclaim guards" "$output"
dry_output="$output"

assert_contains "$dry_output" "Skipping active download: ${active_base}" "dry-run skips active-reclaim .partial"
assert_contains "$dry_output" "Skipping active reclaim lock: ${active_base}.lock.reclaim" "dry-run skips active .reclaim"
assert_contains "$dry_output" "Skipping active download lock: ${active_base}.lock" "dry-run skips active-reclaim .partial.lock"
assert_contains "$dry_output" "Skipping active download: ${fresh_base}" "dry-run skips fresh-reclaim .partial"
assert_contains "$dry_output" "Skipping active reclaim lock: ${fresh_base}.lock.reclaim" "dry-run skips fresh empty .reclaim"
assert_contains "$dry_output" "Skipping active download lock: ${fresh_base}.lock" "dry-run skips fresh-reclaim .partial.lock"
assert_contains "$dry_output" "Would remove cache file: ${aged_base}" "dry-run previews aged .partial removal"
assert_contains "$dry_output" "Would remove stale reclaim lock: ${aged_base}.lock.reclaim" "dry-run previews aged empty .reclaim removal"
assert_contains "$dry_output" "Would remove cache lock: ${aged_base}.lock" "dry-run previews aged .partial.lock removal"
assert_contains "$dry_output" "Would remove cache file: ${stale_base}" "dry-run previews stale .partial removal"
assert_contains "$dry_output" "Would remove stale reclaim lock: ${stale_base}.lock.reclaim" "dry-run previews stale .reclaim removal"
assert_contains "$dry_output" "Would remove cache lock: ${stale_base}.lock" "dry-run previews stale .partial.lock removal"
assert_contains "$dry_output" "Would remove stale reclaim lock: ${orphan_reclaim}" "dry-run previews orphan .reclaim removal"
assert_contains "$dry_output" "Would remove cache file: ${multi_dead_base}" "dry-run previews multi-dead .partial removal"
assert_contains "$dry_output" "Would remove stale reclaim lock: ${multi_dead_base}.lock.reclaim" "dry-run previews multi-dead .reclaim removal"
assert_contains "$dry_output" "Would remove cache lock: ${multi_dead_base}.lock" "dry-run previews multi-dead .partial.lock removal"
assert_contains "$dry_output" "Would remove stale reclaim lock: ${orphan_multi_reclaim}" "dry-run previews orphan multi-dead .reclaim removal"
assert_contains "$dry_output" "Skipping active download: ${foreign_base}" "dry-run skips foreign-host .partial"
assert_contains "$dry_output" "Skipping active download lock: ${foreign_base}.lock" "dry-run skips foreign-host .partial.lock"
[ -f "$aged_base" ] && [ -f "$stale_base" ] && [ -f "$multi_dead_base" ] && [ -d "$orphan_reclaim" ] && [ -d "$orphan_multi_reclaim" ] || fail "self-uninstall --dry-run modified cache entries"

XDG_DATA_HOME="${case_dir}/xdg-data" XDG_CONFIG_HOME="${case_dir}/xdg-config" \
  run_gos "$case_dir" bash "${case_dir}/bin/gos" self-uninstall
assert_status 0 "$status" "self-uninstall with .reclaim guards" "$output"
real_output="$output"

assert_contains "$real_output" "Skipping active download: ${active_base}" "real skips active-reclaim .partial"
assert_contains "$real_output" "Skipping active reclaim lock: ${active_base}.lock.reclaim" "real skips active .reclaim"
assert_contains "$real_output" "Skipping active download lock: ${active_base}.lock" "real skips active-reclaim .partial.lock"
assert_contains "$real_output" "Skipping active download: ${fresh_base}" "real skips fresh-reclaim .partial"
assert_contains "$real_output" "Skipping active reclaim lock: ${fresh_base}.lock.reclaim" "real skips fresh empty .reclaim"
assert_contains "$real_output" "Skipping active download lock: ${fresh_base}.lock" "real skips fresh-reclaim .partial.lock"
assert_contains "$real_output" "Removed cache file: ${aged_base}" "real removes aged .partial"
assert_contains "$real_output" "Removed stale reclaim lock: ${aged_base}.lock.reclaim" "real removes aged empty .reclaim"
assert_contains "$real_output" "Removed cache lock: ${aged_base}.lock" "real removes aged .partial.lock"
assert_contains "$real_output" "Removed cache file: ${stale_base}" "real removes stale .partial"
assert_contains "$real_output" "Removed stale reclaim lock: ${stale_base}.lock.reclaim" "real removes stale .reclaim"
assert_contains "$real_output" "Removed cache lock: ${stale_base}.lock" "real removes stale .partial.lock"
assert_contains "$real_output" "Removed stale reclaim lock: ${orphan_reclaim}" "real removes orphan .reclaim"
assert_contains "$real_output" "Removed cache file: ${multi_dead_base}" "real removes multi-dead .partial"
assert_contains "$real_output" "Removed stale reclaim lock: ${multi_dead_base}.lock.reclaim" "real removes multi-dead .reclaim"
assert_contains "$real_output" "Removed cache lock: ${multi_dead_base}.lock" "real removes multi-dead .partial.lock"
assert_contains "$real_output" "Removed stale reclaim lock: ${orphan_multi_reclaim}" "real removes orphan multi-dead .reclaim"
assert_contains "$real_output" "Skipping active download: ${foreign_base}" "real skips foreign-host .partial"
assert_contains "$real_output" "Skipping active download lock: ${foreign_base}.lock" "real skips foreign-host .partial.lock"

# Normalized dry-run vs real output parity across cache file/lock/reclaim lines.
dry_cache_lines=$(printf '%s\n' "$dry_output" | grep -E '^(Would remove|Skipping active) ' | sed 's/^Would remove /Removed /')
real_cache_lines=$(printf '%s\n' "$real_output" | grep -E '^(Removed|Skipping active) ' | grep -v '^Removed gos script: ')
dry_cache_lines=$(printf '%s\n' "$dry_cache_lines" | grep -v '^Removed gos script: ' | grep -v '^Removed empty cache directory if empty: ')
[ "$dry_cache_lines" = "$real_cache_lines" ] || fail "self-uninstall --dry-run and real output diverged:\n--- dry-run ---\n${dry_cache_lines}\n--- real ---\n${real_cache_lines}"

[ -f "$active_base" ] && [ -d "${active_base}.lock" ] && [ -f "${active_base}.lock.reclaim/pid.$$" ] \
  || fail "self-uninstall disturbed active .reclaim guard or its sibling files"
[ -f "$fresh_base" ] && [ -d "${fresh_base}.lock" ] && [ -d "${fresh_base}.lock.reclaim" ] \
  || fail "self-uninstall disturbed fresh empty .reclaim guard or its sibling files"
[ ! -e "$aged_base" ] && [ ! -d "${aged_base}.lock" ] && [ ! -d "${aged_base}.lock.reclaim" ] \
  || fail "self-uninstall left aged empty .reclaim or its stale siblings behind"
[ ! -e "$stale_base" ] && [ ! -d "${stale_base}.lock" ] && [ ! -d "${stale_base}.lock.reclaim" ] \
  || fail "self-uninstall left stale pid.<dead> .reclaim or its stale siblings behind"
[ ! -e "$multi_dead_base" ] && [ ! -d "${multi_dead_base}.lock" ] && [ ! -d "${multi_dead_base}.lock.reclaim" ] \
  || fail "self-uninstall left multi-dead .reclaim or its stale siblings behind"
[ ! -d "$orphan_reclaim" ] || fail "self-uninstall left orphaned empty .reclaim behind"
[ ! -d "$orphan_multi_reclaim" ] || fail "self-uninstall left orphaned multi-dead .reclaim behind"
[ -f "$foreign_base" ] && [ -d "${foreign_base}.lock" ] \
  || fail "self-uninstall removed foreign-host .partial or .partial.lock"

rm -rf "${active_base}.lock" "${active_base}.lock.reclaim" \
  "${fresh_base}.lock" "${fresh_base}.lock.reclaim" \
  "${foreign_base}.lock"
pass "self-uninstall and --dry-run preserve active/fresh .reclaim guards and foreign-host partial locks with output parity"

# Lock and download stay stubbed: these paths name real files on some hosts, and
# a regression run as root would replace them.
# shellcheck disable=SC2016 # expanded by the child shell
managed_probe='
  . "$1"
  fake_path="$2"
  _gos_self_path() { printf "%s\n" "$fake_path"; }
  _gos_acquire_lock() { echo "LOCK $1"; }
  _gos_download() { echo "DOWNLOAD $1"; return 1; }
  shift 2
  "$@"
'
case_dir="${test_root}/self-update-managed"
mkdir -p "${case_dir}/home"
for managed_path in /usr/bin/gos /usr/share/gos/gos.sh /nix/store/abc-gos/bin/gos \
  /c/ProgramData/chocolatey/lib/gos/tools/gos/gos.sh \
  /c/Users/u/AppData/Local/Microsoft/WinGet/Packages/gos_x/gos.sh; do
  run_gos "$case_dir" bash -c "$managed_probe" _ "$sourceable_script" "$managed_path" cmd_self_update
  assert_nonzero_status "$status" "self-update of ${managed_path}" "$output"
  assert_contains "$output" "${managed_path} is managed by a system package manager" "self-update names the owner of ${managed_path}"
  assert_not_contains "$output" "LOCK" "self-update must not lock ${managed_path}"
  assert_not_contains "$output" "DOWNLOAD" "self-update must not download for ${managed_path}"
  case "$managed_path" in
    /usr/*) assert_contains "$output" "GOS_BIN_DIR=/usr/local/bin" "self-update way out of ${managed_path}" ;;
    *) assert_not_contains "$output" "GOS_BIN_DIR" "self-update reinstall advice for ${managed_path}" ;;
  esac

  HOME="${case_dir}/home" XDG_DATA_HOME="${case_dir}/data" XDG_CONFIG_HOME="${case_dir}/config" \
    run_gos "$case_dir" bash -c "$managed_probe" _ "$sourceable_script" "$managed_path" cmd_self_uninstall --dry-run
  assert_status 0 "$status" "self-uninstall --dry-run of ${managed_path}" "$output"
  assert_contains "$output" "managed by a system package manager (${managed_path})" "self-uninstall skips ${managed_path}"
done

run_gos "$case_dir" bash -c "$managed_probe" _ "$sourceable_script" /opt/homebrew/Cellar/gos/1.0.0/bin/gos cmd_self_update
assert_nonzero_status "$status" "self-update of a Homebrew install" "$output"
assert_contains "$output" "this gos was installed with Homebrew. Update it with: brew upgrade gos" "self-update Homebrew message"
assert_not_contains "$output" "LOCK" "self-update must not lock a Homebrew install"

run_gos "$case_dir" bash -c "$managed_probe" _ "$sourceable_script" /usr/local/bin/gos cmd_self_update
assert_contains "$output" "LOCK /usr/local/bin/gos.gos-lock" "self-update proceeds for /usr/local/bin/gos"

# shellcheck disable=SC2016 # expanded by the child shell
run_gos "$case_dir" bash -c 'cd / && . "$1" && _gos_script_manager gos' _ "$sourceable_script"
assert_status 0 "$status" "script manager of a path without a slash" "$output"

for owner_pattern in '*/Cellar/*' '/usr/share/* | /nix/*'; do
  [ "$(grep -cF -- "$owner_pattern" "$script")" -eq 1 ] || fail "gos.sh must list '${owner_pattern}' once, in the shared helper"
done
pass "self-update and self-uninstall leave package-managed scripts alone"

# A checkout above the script, such as dotfiles in $HOME, owns it only when git tracks it.
# git_fixture <args...>: git without the caller's repository variables.
git_fixture() (
  unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR
  git "$@"
)
case_dir="${test_root}/self-update-parent-git"
mkdir -p "${case_dir}/h/.local/bin"
parent_root="$(cd "${case_dir}/h" && pwd -P)"
parent_script="${parent_root}/.local/bin/gos"
sed 's/^GOS_VERSION=.*/GOS_VERSION="9.9.9"/' "$script" >"${case_dir}/release-gos.sh"
cp "$script" "$parent_script"
original_self_update_sha="$(sha256_file "$parent_script")"

# parent_self_update: self-update offline, without the host's gh.
parent_self_update() {
  GOS_TEST_PARSERS=none GOS_TEST_SELFUPDATE_SCRIPT="${case_dir}/release-gos.sh" \
    run_gos "$case_dir" bash "$parent_script" self-update
}
# assert_tracked_refusal <label>: the tracked script was refused before any download.
assert_tracked_refusal() {
  assert_nonzero_status "$status" "$1" "$output"
  assert_contains "$output" "this gos is tracked by the git checkout at '${parent_root}'. Update it there." "$1"
  [ "$(sha256_file "$parent_script")" = "$original_self_update_sha" ] || fail "${1}: the tracked script changed"
  [ ! -s "${case_dir}/urls.log" ] || fail "${1}: reached the network"
}
assert_parent_uninstall_skips() {
  HOME="${case_dir}/home" XDG_DATA_HOME="${case_dir}/data" XDG_CONFIG_HOME="${case_dir}/config" \
    run_gos "$case_dir" bash "$parent_script" self-uninstall --dry-run
  assert_contains "$output" "runs from a git checkout at ${parent_root}" "$1"
}

if host_git="$(command -v git)"; then
  git_fixture init -q "$parent_root"
  git_fixture -C "$parent_root" add -f .local/bin/gos

  parent_self_update
  assert_status 0 "$status" "self-update of a tracked script without git installed" "$output"
  cp "$script" "$parent_script"

  ln -s "$host_git" "${tools_bin}/git"
  parent_self_update
  assert_tracked_refusal "self-update of a script tracked by a parent checkout"
  GIT_CEILING_DIRECTORIES="$parent_root" parent_self_update
  assert_tracked_refusal "self-update under GIT_CEILING_DIRECTORIES"
  GIT_COMMON_DIR="${case_dir}/missing" parent_self_update
  assert_tracked_refusal "self-update under a stale GIT_COMMON_DIR"
  GIT_GLOB_PATHSPECS=1 parent_self_update
  assert_tracked_refusal "self-update under GIT_GLOB_PATHSPECS"
  assert_parent_uninstall_skips "self-uninstall of a tracked script"

  git_fixture -C "$parent_root" rm -qf --cached .local/bin/gos
  assert_parent_uninstall_skips "self-uninstall of an untracked script under a checkout"
  parent_self_update
  assert_status 0 "$status" "self-update of an untracked script under a parent checkout" "$output"
  grep -q '^GOS_VERSION="9.9.9"$' "$parent_script" || fail "self-update skipped an untracked script under a parent checkout"
  rm -f "${tools_bin}/git"
  pass "self-update refuses a script tracked by a parent checkout and updates an untracked one"
else
  skip_assertion "self-update in a parent checkout needs git"
fi

# check_hint <label> <script path, or empty when unresolvable> <expected hint>
check_hint() {
  # shellcheck disable=SC2016 # expanded by the child shell
  GOS_TEST_GO_VERSION=1.20.0 run_gos "$case_dir" bash -c '
    . "$1"
    fake_path="$2"
    _gos_self_path() { [ -n "$fake_path" ] && printf "%s\n" "$fake_path"; }
    cmd_check
  ' _ "$sourceable_script" "$2"
  assert_status 0 "$status" "check hint: ${1}" "$output"
  assert_contains "$output" "gos v9.9.9 is available. ${3}" "check hint: ${1}"
}
check_hint "system package" /usr/bin/gos "Update with: your system package manager"
check_hint "Homebrew" /opt/homebrew/Cellar/gos/1.0.0/bin/gos "Update with: brew upgrade gos"
check_hint "unresolvable script" "" "Update with: gos self-update"
mkdir -p "${case_dir}/clone/.git"
check_hint "checkout" "${case_dir}/clone/gos.sh" "Update with: git -C '${case_dir}/clone' pull"
if [ -n "$host_git" ]; then
  check_hint "untracked under a checkout" "$parent_script" "Update with: gos self-update"
  git_fixture -C "$parent_root" add -f .local/bin/gos
  check_hint "tracked by a parent checkout" "$parent_script" "Update it in the git checkout at '${parent_root}'"
else
  skip_assertion "check hint in a parent checkout needs git"
fi
pass "check suggests the update command that fits the install"

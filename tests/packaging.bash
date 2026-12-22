#!/usr/bin/env bash
set -euo pipefail
# gos-suite: only-os=linux

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/lib.bash
. "${repo_root}/tests/lib.bash"
cd "$repo_root"

tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT

metadata_hash() {
  local repo="$1" label="$2" snapshot
  snapshot="${tmp_dir}/${label}.metadata"
  cat \
    "${repo}/packaging/chocolatey/gos.nuspec" \
    "${repo}/packaging/chocolatey/tools/chocolateyInstall.ps1" \
    "${repo}/packaging/winget/johnny4young.gos.yaml" \
    >"$snapshot"
  sha256_file "$snapshot"
}

set +e
output="$(bash scripts/build-windows-package.bash "${tmp_dir}/unused.zip" extra 2>&1)"
status=$?
set -e
assert_status 2 "$status" "build-windows-package extra arguments" "$output"
assert_contains "$output" "Usage: build-windows-package.bash [output.zip]" "build-windows-package usage output"
[ ! -e "${tmp_dir}/unused.zip" ] \
  || fail "build-windows-package must reject extra arguments before writing the package"

zip_one="${tmp_dir}/gos-windows-1.zip"
zip_two="${tmp_dir}/gos-windows-2.zip"
bash scripts/build-windows-package.bash "$zip_one"
bash scripts/build-windows-package.bash "$zip_two"

sha_one="$(sha256_file "$zip_one")"
sha_two="$(sha256_file "$zip_two")"
[ "$sha_one" = "$sha_two" ] || fail "Windows package build must be deterministic"
entries="$(unzip -Z1 "$zip_one")"
[ "$entries" = "$(LC_ALL=C sort <<<"$entries")" ] \
  || fail "Windows package entries must be sorted, not in directory read order"

unzip -l "$zip_one" >"${tmp_dir}/zip-list.txt"
assert_file_contains "${tmp_dir}/zip-list.txt" "gos/gos.sh"
assert_file_contains "${tmp_dir}/zip-list.txt" "gos/gos.cmd"
assert_file_contains "${tmp_dir}/zip-list.txt" "gos/uninstall.ps1"
assert_file_contains "${tmp_dir}/zip-list.txt" "gos/LICENSE"

tmp_repo="${tmp_dir}/repo"
mkdir -p "$tmp_repo"
cp -R LICENSE gos.sh packaging scripts "$tmp_repo/"

test_sha="0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
(
  cd "$tmp_repo"
  bash scripts/update-packaging.bash 9.8.7 "$test_sha"
)

windows_url="https://github.com/johnny4young/gos/releases/download/v9.8.7/gos-windows.zip"
assert_file_contains "$tmp_repo/packaging/chocolatey/gos.nuspec" "<version>9.8.7</version>"
assert_file_contains "$tmp_repo/packaging/chocolatey/tools/chocolateyInstall.ps1" "\$url = '${windows_url}'"
assert_file_contains "$tmp_repo/packaging/chocolatey/tools/chocolateyInstall.ps1" "\$checksum = '${test_sha}'"
assert_file_contains "$tmp_repo/packaging/winget/johnny4young.gos.yaml" "PackageVersion: 9.8.7"
assert_file_contains "$tmp_repo/packaging/winget/johnny4young.gos.yaml" "InstallerUrl: ${windows_url}"
assert_file_contains "$tmp_repo/packaging/winget/johnny4young.gos.yaml" "InstallerSha256: ${test_sha}"

invalid_repo="${tmp_dir}/invalid-repo"
mkdir -p "$invalid_repo"
cp -R LICENSE gos.sh packaging scripts "$invalid_repo/"
before_invalid_hash="$(metadata_hash "$invalid_repo" before-invalid)"

set +e
output="$(cd "$invalid_repo" && bash scripts/update-packaging.bash 2>&1)"
status=$?
set -e
assert_status 2 "$status" "update-packaging usage" "$output"
assert_contains "$output" "Usage: scripts/update-packaging.bash <version> <gos-windows.zip-sha256>" "update-packaging usage output"

set +e
output="$(cd "$invalid_repo" && bash scripts/update-packaging.bash "bad/version" "$test_sha" 2>&1)"
status=$?
set -e
assert_status 1 "$status" "update-packaging invalid version" "$output"
assert_contains "$output" "Error: invalid version 'bad/version'." "update-packaging invalid version output"

set +e
output="$(cd "$invalid_repo" && bash scripts/update-packaging.bash "9.8.7" "not-a-sha" 2>&1)"
status=$?
set -e
assert_status 1 "$status" "update-packaging invalid sha" "$output"
assert_contains "$output" "Error: invalid SHA256 'not-a-sha'." "update-packaging invalid sha output"

zero_sha="0000000000000000000000000000000000000000000000000000000000000000"
set +e
output="$(cd "$invalid_repo" && bash scripts/update-packaging.bash "9.8.7" "$zero_sha" 2>&1)"
status=$?
set -e
assert_status 1 "$status" "update-packaging placeholder sha" "$output"
assert_contains "$output" "Error: placeholder SHA256 is not allowed." "update-packaging placeholder sha output"

after_invalid_hash="$(metadata_hash "$invalid_repo" after-invalid)"
[ "$before_invalid_hash" = "$after_invalid_hash" ] \
  || fail "invalid update-packaging inputs must not mutate package metadata"

broken_repo="${tmp_dir}/broken-repo"
mkdir -p "$broken_repo"
cp -R LICENSE gos.sh packaging scripts "$broken_repo/"
ruby -0pi -e 'sub(/^\s*InstallerSha256: .*\n/, "")' \
  "${broken_repo}/packaging/winget/johnny4young.gos.yaml"
before_broken_hash="$(metadata_hash "$broken_repo" before-broken)"

set +e
output="$(cd "$broken_repo" && bash scripts/update-packaging.bash "9.8.7" "$test_sha" 2>&1)"
status=$?
set -e
assert_status 1 "$status" "update-packaging missing pattern" "$output"
assert_contains "$output" "pattern not found while updating packaging/winget/johnny4young.gos.yaml" "update-packaging missing pattern output"

after_broken_hash="$(metadata_hash "$broken_repo" after-broken)"
[ "$before_broken_hash" = "$after_broken_hash" ] \
  || fail "missing update-packaging patterns must not partially mutate package metadata"

duplicate_repo="${tmp_dir}/duplicate-repo"
mkdir -p "$duplicate_repo"
cp -R LICENSE gos.sh packaging scripts "$duplicate_repo/"
ruby -0pi -e 'sub(/^\s*InstallerSha256: .*\n/, "\\0\\0")' \
  "${duplicate_repo}/packaging/winget/johnny4young.gos.yaml"
before_duplicate_hash="$(metadata_hash "$duplicate_repo" before-duplicate)"

set +e
output="$(cd "$duplicate_repo" && bash scripts/update-packaging.bash "9.8.7" "$test_sha" 2>&1)"
status=$?
set -e
assert_status 1 "$status" "update-packaging duplicate pattern" "$output"
assert_contains "$output" "expected exactly one match while updating packaging/winget/johnny4young.gos.yaml; found 2" "update-packaging duplicate pattern output"

after_duplicate_hash="$(metadata_hash "$duplicate_repo" after-duplicate)"
[ "$before_duplicate_hash" = "$after_duplicate_hash" ] \
  || fail "duplicate update-packaging patterns must not partially mutate package metadata"

pass "Windows package asset and package metadata automation work"

# The AUR PKGBUILD and its generated .SRCINFO must agree, point at a real
# release tag, and only install files that exist, so `makepkg` cannot fail
# mid-build and `aur.archlinux.org` cannot reject the push for a metadata drift.
aur_pkgbuild="packaging/aur/PKGBUILD"
aur_srcinfo="packaging/aur/.SRCINFO"

pkgbuild_ver="$(sed -n 's/^pkgver=//p' "$aur_pkgbuild")"
srcinfo_ver="$(sed -n 's/^[[:space:]]*pkgver = //p' "$aur_srcinfo")"
[ -n "$pkgbuild_ver" ] || fail "AUR PKGBUILD must define pkgver"
[ "$pkgbuild_ver" = "$srcinfo_ver" ] \
  || fail "AUR PKGBUILD pkgver (${pkgbuild_ver}) and .SRCINFO (${srcinfo_ver}) disagree"

pkgbuild_rel="$(sed -n 's/^pkgrel=//p' "$aur_pkgbuild")"
srcinfo_rel="$(sed -n 's/^[[:space:]]*pkgrel = //p' "$aur_srcinfo")"
[ -n "$pkgbuild_rel" ] || fail "AUR PKGBUILD must define pkgrel"
[ "$pkgbuild_rel" = "$srcinfo_rel" ] \
  || fail "AUR PKGBUILD pkgrel (${pkgbuild_rel}) and .SRCINFO (${srcinfo_rel}) disagree"

# Read the digest from the sha256sums field specifically. A bare 64-hex grep
# would also match any other digest that later lands in these files, and it
# aborts the whole suite under `set -e` when it finds nothing; awk on the field
# yields an empty string that the length check below turns into a real failure.
pkgbuild_sha="$(awk -F"'" '/^sha256sums=/ {print $2}' "$aur_pkgbuild")"
srcinfo_sha="$(awk '/^[[:space:]]*sha256sums =/ {print $NF}' "$aur_srcinfo")"
[ "${#pkgbuild_sha}" -eq 64 ] || fail "AUR PKGBUILD sha256sums must be a 64-char hex digest"
[ "$pkgbuild_sha" = "$srcinfo_sha" ] \
  || fail "AUR PKGBUILD and .SRCINFO sha256sums disagree"

# PKGBUILD templates the tag through $pkgver; .SRCINFO carries the expanded URL.
# shellcheck disable=SC2016 # the literal $pkgver is the string we grep for
grep -qF 'archive/refs/tags/v$pkgver.tar.gz' "$aur_pkgbuild" \
  || fail "AUR PKGBUILD source must template the release tag through \$pkgver"
grep -qF "archive/refs/tags/v${srcinfo_ver}.tar.gz" "$aur_srcinfo" \
  || fail "AUR .SRCINFO source must track the v${srcinfo_ver} release tag"

# Derive the packaged sources from the PKGBUILD's own `install` lines, so a new
# install target that points at a path missing from the repo fails here too.
aur_sources="$(awk '/^[[:space:]]*install -Dm/ {print $3}' "$aur_pkgbuild")"
[ -n "$aur_sources" ] || fail "AUR PKGBUILD must install at least one file"
while IFS= read -r packaged; do
  [ -n "$packaged" ] || continue
  [ -f "$packaged" ] || fail "AUR PKGBUILD installs a missing file: ${packaged}"
done <<<"$aur_sources"

# The AUR package tracks GOS_VERSION. It may stay on the newest stable tag while
# a promoted version is unpublished or is a pre-release, or on the previous
# stable tag during the one-release post-tag window (unless strict mode is set).
check_aur_version_alignment() {
  local pkgbuild_ver="$1" gos_version="$2"
  local tag_list tag_pair released prev_released

  if [ "$pkgbuild_ver" = "$gos_version" ]; then
    return 0
  fi

  tag_list="$(git tag -l 'v[0-9]*' --sort=-v:refname 2>/dev/null || true)"
  tag_pair="$(awk '/^v[0-9]+\.[0-9]+\.[0-9]+$/ { n++; if (n == 1) a = $0; else if (n == 2) b = $0 } END { printf "%s\t%s\n", a, b }' <<<"$tag_list")"
  IFS=$'\t' read -r released prev_released <<<"$tag_pair"

  if ! grep -Fq "## [${gos_version}] - " CHANGELOG.md; then
    fail "AUR PKGBUILD pkgver (${pkgbuild_ver}) must match GOS_VERSION (${gos_version}); run scripts/update-aur.bash ${gos_version}"
  fi

  if [ -n "$released" ] && [ "v${pkgbuild_ver}" = "$released" ] && [ "v${gos_version}" != "$released" ]; then
    return 0
  fi

  if [ -n "$prev_released" ] && [ "$released" = "v${gos_version}" ] && [ "v${pkgbuild_ver}" = "$prev_released" ]; then
    if [ "${GOS_STRICT_AUR_VERSION:-0}" = "1" ]; then
      fail "AUR PKGBUILD pkgver (${pkgbuild_ver}) must match GOS_VERSION (${gos_version}); run scripts/update-aur.bash ${gos_version}"
    fi
    if [ "${GITHUB_ACTIONS:-}" = "true" ]; then
      printf '::warning title=AUR metadata pending::AUR PKGBUILD pkgver (%s) is still at previous stable tag %s while v%s is tagged; merge chore/aur-v%s or run scripts/update-aur.bash %s\n' \
        "$pkgbuild_ver" "$prev_released" "$gos_version" "$gos_version" "$gos_version"
    else
      printf 'warning: AUR PKGBUILD pkgver (%s) is still at previous stable tag %s while v%s is tagged; merge chore/aur-v%s or run scripts/update-aur.bash %s\n' \
        "$pkgbuild_ver" "$prev_released" "$gos_version" "$gos_version" "$gos_version" >&2
    fi
    return 0
  fi

  fail "AUR PKGBUILD pkgver (${pkgbuild_ver}) must match GOS_VERSION (${gos_version}); run scripts/update-aur.bash ${gos_version}"
}

gos_version="$(sed -n 's/^GOS_VERSION="\([^"]*\)"$/\1/p' gos.sh)"
[ -n "$gos_version" ] || fail "could not read GOS_VERSION from gos.sh"
check_aur_version_alignment "$pkgbuild_ver" "$gos_version"

# The tag run rejects a committed checksum that differs from its own build, so
# catch that before the tag exists. Without any tags this cannot be told apart.
if [ -n "$(git tag -l 'v[0-9]*')" ] \
  && ! git rev-parse -q --verify "refs/tags/v${gos_version}" >/dev/null 2>&1; then
  if ! grep -qF "\$checksum = '${sha_one}'" packaging/chocolatey/tools/chocolateyInstall.ps1 \
    || ! grep -qF "InstallerSha256: ${sha_one}" packaging/winget/johnny4young.gos.yaml; then
    fail "Windows checksum is stale for untagged v${gos_version}; run scripts/update-packaging.bash ${gos_version} ${sha_one}"
  fi
fi

# scripts/update-aur.bash rewrites both files transactionally from a version
# and the release tarball digest.
aur_tmp="${tmp_dir}/aur"
mkdir -p "$aur_tmp"
cp packaging/aur/PKGBUILD packaging/aur/.SRCINFO "$aur_tmp/"
aur_sha="fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210"
bash scripts/update-aur.bash 9.8.7 "$aur_sha" --dir "$aur_tmp" >/dev/null
assert_file_contains "$aur_tmp/PKGBUILD" "pkgver=9.8.7"
assert_file_contains "$aur_tmp/PKGBUILD" "pkgrel=1"
assert_file_contains "$aur_tmp/PKGBUILD" "sha256sums=('${aur_sha}')"
assert_file_contains "$aur_tmp/.SRCINFO" "pkgver = 9.8.7"
assert_file_contains "$aur_tmp/.SRCINFO" "source = gos-9.8.7.tar.gz::https://github.com/johnny4young/gos/archive/refs/tags/v9.8.7.tar.gz"
assert_file_contains "$aur_tmp/.SRCINFO" "sha256sums = ${aur_sha}"

# Inject a failure while replacing the second file. The first replacement must
# be rolled back so callers never get mismatched AUR metadata.
real_ruby="$(command -v ruby)"
fake_ruby_bin="${tmp_dir}/fake-ruby-bin"
mkdir -p "$fake_ruby_bin"
cat >"${fake_ruby_bin}/ruby" <<'FAKE_RUBY'
#!/usr/bin/env bash
set -euo pipefail

if [ "${GOS_TEST_AUR_FAILURE:-}" = "" ]; then
  exec "$GOS_TEST_REAL_RUBY" "$@"
fi

{
  cat <<'RUBY_PRELUDE'
class << File
  alias gos_original_rename rename
  def rename(source, target)
    if ENV['GOS_TEST_AUR_FAILURE'] == 'replace' &&
       File.basename(target) == '.SRCINFO' && source.include?('.gos-new.')
      raise IOError, 'simulated second AUR metadata replacement failure'
    end
    gos_original_rename(source, target)
  end
end
class File
  alias gos_original_fsync fsync
  def fsync
    if ENV['GOS_TEST_AUR_FAILURE'] == 'stage' && path.include?('.SRCINFO.gos-new.')
      raise IOError, 'simulated staged metadata flush failure'
    end
    gos_original_fsync
  end
end
RUBY_PRELUDE
  cat
} | "$GOS_TEST_REAL_RUBY" "$@"
FAKE_RUBY
chmod +x "${fake_ruby_bin}/ruby"
aur_pkgbuild_before="$(sha256_file "$aur_tmp/PKGBUILD")"
aur_srcinfo_before="$(sha256_file "$aur_tmp/.SRCINFO")"
for aur_failure in stage replace; do
  set +e
  aur_output="$(
    PATH="${fake_ruby_bin}:$PATH" \
      GOS_TEST_REAL_RUBY="$real_ruby" \
      GOS_TEST_AUR_FAILURE="$aur_failure" \
      bash scripts/update-aur.bash 9.8.8 "$aur_sha" --dir "$aur_tmp" 2>&1
  )"
  aur_status=$?
  set -e
  [ "$aur_status" -ne 0 ] || fail "update-aur should fail when the second replacement fails"
  assert_contains "$aur_output" "could not update AUR metadata transactionally" "update-aur transactional failure"
  [ "$(sha256_file "$aur_tmp/PKGBUILD")" = "$aur_pkgbuild_before" ] || fail "update-aur did not restore PKGBUILD after a late failure"
  [ "$(sha256_file "$aur_tmp/.SRCINFO")" = "$aur_srcinfo_before" ] || fail "update-aur changed .SRCINFO after a late failure"
  aur_residue="$(find "$aur_tmp" -maxdepth 1 \( -name '*.gos-new.*' -o -name '*.gos-old.*' \) -print)"
  [ -z "$aur_residue" ] || fail "update-aur left transaction files behind: ${aur_residue}"
done

set +e
aur_output="$(bash scripts/update-aur.bash 9.8.7 0000000000000000000000000000000000000000000000000000000000000000 --dir "$aur_tmp" 2>&1)"
aur_status=$?
set -e
[ "$aur_status" -ne 0 ] || fail "update-aur must reject the placeholder digest"
assert_contains "$aur_output" "placeholder SHA256 is not allowed" "update-aur placeholder"
set +e
aur_output="$(bash scripts/update-aur.bash 9.8.7-rc1 "$aur_sha" --dir "$aur_tmp" 2>&1)"
aur_status=$?
set -e
[ "$aur_status" -ne 0 ] || fail "update-aur must reject pre-release versions"
assert_contains "$aur_output" "stable X.Y.Z only" "update-aur pre-release"

# Self-contained fixtures covering every AUR version-alignment transition.
make_aur_fixture() {
  local dir="$1" gos_ver="$2" pkg_ver="$3" changelog_heading="$4" init_git="$5"
  shift 5
  local tag

  rm -rf "$dir"
  mkdir -p "${dir}/packaging/aur"
  cat >"${dir}/gos.sh" <<EOF
#!/usr/bin/env bash
GOS_VERSION="${gos_ver}"
EOF
  cat >"${dir}/CHANGELOG.md" <<EOF
# Changelog

## [Unreleased]

${changelog_heading}
EOF
  cat >"${dir}/packaging/aur/PKGBUILD" <<EOF
pkgname=gos
pkgver=${pkg_ver}
pkgrel=1
EOF
  cat >"${dir}/packaging/aur/.SRCINFO" <<EOF
pkgbase = gos
	pkgver = ${pkg_ver}
	pkgrel = 1
EOF

  if [ "$init_git" = "git" ]; then
    (
      cd "$dir"
      git init -q
      git config user.name "gos-test"
      git config user.email "gos-test@example.invalid"
      git add .
      git commit -q -m "fixture"
      for tag in "$@"; do
        git tag "$tag"
      done
    )
  fi
}

run_aur_alignment_fixture() {
  local dir="$1" strict_val="$2" gha_val="$3"
  set +e
  fixture_output="$(
    set -euo pipefail
    cd "$dir"
    GOS_STRICT_AUR_VERSION="$strict_val"
    GITHUB_ACTIONS="$gha_val"
    export GOS_STRICT_AUR_VERSION GITHUB_ACTIONS
    fixture_pkgver="$(sed -n 's/^pkgver=//p' packaging/aur/PKGBUILD)"
    fixture_gosver="$(sed -n 's/^GOS_VERSION="\([^"]*\)"$/\1/p' gos.sh)"
    check_aur_version_alignment "$fixture_pkgver" "$fixture_gosver" 2>&1
  )"
  fixture_status=$?
  set -e
}

aur_fixture="${tmp_dir}/aur-alignment-fixture"

# Case A: untagged promoted release passes even in strict mode.
make_aur_fixture "$aur_fixture" "1.14.0" "1.13.0" "## [1.14.0] - 2026-12-22" git v1.13.0
run_aur_alignment_fixture "$aur_fixture" "1" ""
assert_status 0 "$fixture_status" "Case A untagged promoted release" "$fixture_output"

# Case A: tagged pre-release keeps AUR on newest stable tag even in strict mode.
make_aur_fixture "$aur_fixture" "1.14.0-rc1" "1.13.0" "## [1.14.0-rc1] - 2026-12-22" git v1.13.0 v1.14.0-rc1
run_aur_alignment_fixture "$aur_fixture" "1" ""
assert_status 0 "$fixture_status" "Case A tagged pre-release" "$fixture_output"

# Case B: one-release post-tag window warns locally when non-strict.
make_aur_fixture "$aur_fixture" "1.14.0" "1.13.0" "## [1.14.0] - 2026-12-22" git v1.13.0 v1.14.0
run_aur_alignment_fixture "$aur_fixture" "0" ""
assert_status 0 "$fixture_status" "Case B non-strict local warning" "$fixture_output"
assert_contains "$fixture_output" "warning: AUR PKGBUILD pkgver (1.13.0)" "Case B local warning text"
assert_not_contains "$fixture_output" "::warning" "Case B local warning format"

# Case B: one-release post-tag window emits GitHub Actions warning annotation.
run_aur_alignment_fixture "$aur_fixture" "0" "true"
assert_status 0 "$fixture_status" "Case B non-strict GitHub Actions warning" "$fixture_output"
assert_contains "$fixture_output" "::warning title=AUR metadata pending::" "Case B GitHub Actions warning format"

# Case B: strict mode fails during the one-release window (chore/aur-* PRs and update-aur).
run_aur_alignment_fixture "$aur_fixture" "1" "true"
assert_status 1 "$fixture_status" "Case B strict mode failure" "$fixture_output"
assert_contains "$fixture_output" "AUR PKGBUILD pkgver (1.13.0) must match GOS_VERSION (1.14.0); run scripts/update-aur.bash 1.14.0" "Case B strict error message"

# Parent GOS_STRICT_AUR_VERSION=1 must not bleed into a fixture pinning 0.
set +e
parent_override_output="$(
  export GOS_STRICT_AUR_VERSION=1
  run_aur_alignment_fixture "$aur_fixture" "0" ""
  printf '%s' "$fixture_output"
  exit "$fixture_status"
)"
parent_override_status=$?
set -e
assert_status 0 "$parent_override_status" "Case B isolated from parent strict env" "$parent_override_output"

# Case C: stale by >1 stable release always fails even when non-strict.
make_aur_fixture "$aur_fixture" "1.15.0" "1.13.0" "## [1.15.0] - 2026-12-22" git v1.13.0 v1.14.0 v1.15.0
run_aur_alignment_fixture "$aur_fixture" "0" ""
assert_status 1 "$fixture_status" "Case C stale by >1 stable release" "$fixture_output"
assert_contains "$fixture_output" "AUR PKGBUILD pkgver (1.13.0) must match GOS_VERSION (1.15.0)" "Case C stale error message"

# Case C: missing changelog heading always fails even during one-release window.
make_aur_fixture "$aur_fixture" "1.14.0" "1.13.0" "" git v1.13.0 v1.14.0
run_aur_alignment_fixture "$aur_fixture" "0" ""
assert_status 1 "$fixture_status" "Case C missing changelog heading" "$fixture_output"

# Case C: failed-tag -> next-release sequence fails while unpublished tag exists,
# then passes as Case A once the failed tag is deleted.
make_aur_fixture "$aur_fixture" "1.14.1" "1.13.0" "## [1.14.1] - 2026-12-22" git v1.13.0 v1.14.0
run_aur_alignment_fixture "$aur_fixture" "0" ""
assert_status 1 "$fixture_status" "Case C failed tag blocks higher release" "$fixture_output"

(
  cd "$aur_fixture"
  git tag -d v1.14.0 >/dev/null
)
run_aur_alignment_fixture "$aur_fixture" "1" ""
assert_status 0 "$fixture_status" "Case A passes after failed tag deletion" "$fixture_output"

# Case D: shallow checkout (no tags) and exported non-git checkout never crash.
make_aur_fixture "$aur_fixture" "1.13.0" "1.13.0" "## [1.13.0] - 2026-12-22" git
run_aur_alignment_fixture "$aur_fixture" "0" ""
assert_status 0 "$fixture_status" "Case D no tags matching versions" "$fixture_output"

make_aur_fixture "$aur_fixture" "1.14.0" "1.13.0" "## [1.14.0] - 2026-12-22" git
run_aur_alignment_fixture "$aur_fixture" "0" ""
assert_status 1 "$fixture_status" "Case D no tags mismatched versions" "$fixture_output"
assert_contains "$fixture_output" "AUR PKGBUILD pkgver (1.13.0) must match GOS_VERSION (1.14.0)" "Case D no tags error message"

make_aur_fixture "$aur_fixture" "1.14.0" "1.13.0" "## [1.14.0] - 2026-12-22" nogit
run_aur_alignment_fixture "$aur_fixture" "0" ""
assert_status 1 "$fixture_status" "Case D exported checkout mismatched versions" "$fixture_output"
assert_contains "$fixture_output" "AUR PKGBUILD pkgver (1.13.0) must match GOS_VERSION (1.14.0)" "Case D exported error message"

pass "AUR PKGBUILD and .SRCINFO stay consistent and buildable"

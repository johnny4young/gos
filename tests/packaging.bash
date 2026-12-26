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

unzip -tq "$zip_one" >/dev/null || fail "Windows package must pass the zip integrity test"

# Without a fixed line ending, core.autocrlf changes the packaged bytes.
packaged_eol="$(git check-attr eol -- LICENSE gos.sh packaging/windows/*)"
loose_eol="$(grep -Ev ': eol: (lf|crlf)$' <<<"$packaged_eol" || true)"
[ -z "$loose_eol" ] || fail "packaged files need an eol rule in .gitattributes: ${loose_eol}"

# Fixed inputs must give fixed bytes, whatever the runner's tools, file modes,
# umask, mtimes or time zone.
golden="${tmp_dir}/golden"
mkdir -p "$golden/scripts" "$golden/packaging/windows" "$golden/no-python"
cp scripts/build-windows-package.bash "$golden/scripts/"
printf 'gos\n' >"$golden/gos.sh"
printf 'license\n' >"$golden/LICENSE"
printf 'cmd\r\n' >"$golden/packaging/windows/gos.cmd"
printf 'uninstall\n' >"$golden/packaging/windows/uninstall.ps1"
chmod 600 "$golden/gos.sh"
(umask 077 && TZ=Etc/GMT-14 bash "$golden/scripts/build-windows-package.bash" "$golden/out.zip")
[ "$(sha256_file "$golden/out.zip")" = "b5058a54c7e9553367c4d5c29e280b33bb7bc5184b9eee9a05d67cac45e537ad" ] \
  || fail "Windows package bytes changed for fixed inputs"

# A failed build exits 1 and leaves no zip, not even a previous one.
assert_build_fails() {
  local label="$1" message="$2" out="$3" output status
  shift 3
  set +e
  output="$(env "$@" "$BASH" "$golden/scripts/build-windows-package.bash" "$out" 2>&1)"
  status=$?
  set -e
  assert_status 1 "$status" "$label" "$output"
  assert_contains "$output" "$message" "$label"
  [ ! -e "$out" ] || fail "$label must leave no zip"
}

mv "$golden/LICENSE" "$golden/LICENSE.saved"
assert_build_fails "missing input" "Error: LICENSE is missing, unreadable or empty." "$golden/out.zip"
mv "$golden/LICENSE.saved" "$golden/LICENSE"

printf 'old\n' >"$golden/out.zip"
: >"$golden/gos.sh"
assert_build_fails "empty input" "Error: gos.sh is missing, unreadable or empty." "$golden/out.zip"
printf 'gos\n' >"$golden/gos.sh"

printf 'old\n' >"$golden/out.zip"
ln -s "$(command -v dirname)" "$(command -v rm)" "$golden/no-python/"
assert_build_fails "missing python3" "Error: python3 is required" "$golden/out.zip" PATH="$golden/no-python"

# A write that dies halfway must not leave a partial zip.
mkdir "$golden/broken-python"
# shellcheck disable=SC2016 # the fake python3 expands $3, not this shell.
printf '#!/bin/sh\nprintf partial >"$3"\nexit 1\n' >"$golden/broken-python/python3"
chmod 755 "$golden/broken-python/python3"
assert_build_fails "interrupted write" "Error: could not build" "$golden/out.zip" PATH="$golden/broken-python:$PATH"

# A file as parent directory fails for root too, unlike a read-only mode.
: >"$golden/not-a-dir"
assert_build_fails "unwritable output" "Error: cannot" "$golden/not-a-dir/out.zip"

[ -z "$(find "$golden" -name '.gos-zip.*')" ] \
  || fail "build-windows-package must remove its temporary directory"

assert_winget_manifest() {
  local manifest="$1"
  ruby -EUTF-8 - "$manifest" <<'RUBY'
require 'yaml'

path = ARGV.fetch(0)
text = File.read(path, encoding: 'UTF-8')

schema_matches = text.scan(%r{^# yaml-language-server: \$schema=https://aka\.ms/winget-manifest\.singleton\.(\d+\.\d+\.\d+)\.schema\.json$})
abort "#{path}: expected exactly one singleton $schema header" unless schema_matches.length == 1
schema_ver = schema_matches[0][0]

doc = YAML.safe_load(text)
abort "#{path}: YAML root must be a mapping" unless doc.is_a?(Hash)

required = %w[
  PackageIdentifier PackageVersion PackageLocale Publisher PackageName
  License ShortDescription Installers ManifestType ManifestVersion
]
missing = required.select do |key|
  value = doc[key]
  value.nil? || (value.respond_to?(:empty?) && value.empty?)
end
abort "#{path}: missing required singleton keys: #{missing.join(', ')}" unless missing.empty?

abort "#{path}: ManifestType must be singleton, got #{doc['ManifestType'].inspect}" unless doc['ManifestType'] == 'singleton'
abort "#{path}: Installers must be a non-empty list" unless doc['Installers'].is_a?(Array) && !doc['Installers'].empty?

manifest_ver = doc['ManifestVersion'].to_s
abort "#{path}: invalid ManifestVersion #{manifest_ver.inspect}" unless manifest_ver.match?(/\A\d+\.\d+\.\d+\z/)
abort "#{path}: $schema version (#{schema_ver}) disagrees with ManifestVersion (#{manifest_ver})" unless schema_ver == manifest_ver

ver_tuple = manifest_ver.split('.').map(&:to_i)
abort "#{path}: ManifestVersion #{manifest_ver} is below minimum 1.28.0" if (ver_tuple <=> [1, 28, 0]) < 0
RUBY
}

assert_winget_manifest "packaging/winget/johnny4young.gos.yaml"

tmp_repo="${tmp_dir}/repo"
mkdir -p "$tmp_repo"
cp -R LICENSE gos.sh packaging scripts "$tmp_repo/"

test_sha="0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
(
  cd "$tmp_repo"
  bash scripts/update-packaging.bash 9.8.7 "$test_sha"
)
subshell_status=$?
[ "$subshell_status" -eq 0 ] || fail "update-packaging subshell exited ${subshell_status}"

windows_url="https://github.com/johnny4young/gos/releases/download/v9.8.7/gos-windows.zip"
assert_file_contains "$tmp_repo/packaging/chocolatey/gos.nuspec" "<version>9.8.7</version>"
assert_file_contains "$tmp_repo/packaging/chocolatey/tools/chocolateyInstall.ps1" "\$url = '${windows_url}'"
assert_file_contains "$tmp_repo/packaging/chocolatey/tools/chocolateyInstall.ps1" "\$checksum = '${test_sha}'"
assert_file_contains "$tmp_repo/packaging/winget/johnny4young.gos.yaml" "PackageVersion: 9.8.7"
assert_file_contains "$tmp_repo/packaging/winget/johnny4young.gos.yaml" "InstallerUrl: ${windows_url}"
assert_file_contains "$tmp_repo/packaging/winget/johnny4young.gos.yaml" "InstallerSha256: ${test_sha}"
assert_winget_manifest "$tmp_repo/packaging/winget/johnny4young.gos.yaml"
winget_header_pattern='^# yaml-language-server: [$]schema=|^ManifestVersion:'
winget_header_before="$(grep -E "$winget_header_pattern" packaging/winget/johnny4young.gos.yaml)"
winget_header_after="$(grep -E "$winget_header_pattern" "$tmp_repo/packaging/winget/johnny4young.gos.yaml")"
[ "$winget_header_before" = "$winget_header_after" ] \
  || fail "update-packaging must preserve Winget schema header and ManifestVersion"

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

assert_aur_dependencies() {
  local pkgbuild="$1" srcinfo="$2"
  ruby -EUTF-8 - "$pkgbuild" "$srcinfo" <<'RUBY'
pkgbuild_path, srcinfo_path = ARGV
pkgbuild = File.read(pkgbuild_path, encoding: 'UTF-8')
srcinfo = File.read(srcinfo_path, encoding: 'UTF-8')

def parse_pkgbuild_array(text, name)
  match = text.match(/^#{Regexp.escape(name)}=\((.*?)\)/m)
  abort "AUR PKGBUILD is missing #{name}=(...)" unless match
  body = match[1]
  items = body.scan(/'([^']*)'/).map(&:first)
  leftover = body.gsub(/'[^']*'/, '').strip
  abort "AUR PKGBUILD #{name} contains unsupported entry syntax: #{leftover}" unless leftover.empty?
  items
end

def parse_srcinfo_field(text, name)
  text.scan(/^\t#{Regexp.escape(name)} = (.+)$/).map(&:first)
end

pkg_depends = parse_pkgbuild_array(pkgbuild, 'depends')
src_depends = parse_srcinfo_field(srcinfo, 'depends')
abort 'AUR PKGBUILD depends must not be empty' if pkg_depends.empty?
unless pkg_depends == src_depends
  abort "AUR PKGBUILD depends (#{pkg_depends.inspect}) and .SRCINFO (#{src_depends.inspect}) disagree"
end

pkg_optdepends = parse_pkgbuild_array(pkgbuild, 'optdepends')
src_optdepends = parse_srcinfo_field(srcinfo, 'optdepends')
unless pkg_optdepends == src_optdepends
  abort "AUR PKGBUILD optdepends (#{pkg_optdepends.inspect}) and .SRCINFO (#{src_optdepends.inspect}) disagree"
end

pkg_optdepends.each do |entry|
  unless entry.match?(/\A[a-z0-9@._+-]+: .+\z/)
    abort "AUR optdepends entry has invalid Arch format: #{entry.inspect}"
  end
end

required_optdepends = %w[jq coreutils python unzip github-cli]
present_optdepends = pkg_optdepends.map { |entry| entry.split(':', 2).first }
missing_optdepends = required_optdepends - present_optdepends
unless missing_optdepends.empty?
  abort "AUR optdepends is missing required packages: #{missing_optdepends.join(', ')}"
end
RUBY
}

assert_aur_dependencies "$aur_pkgbuild" "$aur_srcinfo"

# Derive the packaged sources from the PKGBUILD's own `install` lines, so a new
# install target that points at a path missing from the repo fails here too.
aur_sources="$(awk '/^[[:space:]]*install -Dm/ {print $3}' "$aur_pkgbuild")"
[ -n "$aur_sources" ] || fail "AUR PKGBUILD must install at least one file"
while IFS= read -r packaged; do
  [ -n "$packaged" ] || continue
  [ -f "$packaged" ] || fail "AUR PKGBUILD installs a missing file: ${packaged}"
done <<<"$aur_sources"

# The AUR package tracks GOS_VERSION. Its bump PR can only open after the tag, so
# it may stay on the newest other stable tag; CI's AUR Sync job reports the drift
# once the release is published.
gos_version="$(sed -n 's/^GOS_VERSION="\([^"]*\)"$/\1/p' gos.sh)"
[ -n "$gos_version" ] || fail "could not read GOS_VERSION from gos.sh"
if [ "$pkgbuild_ver" != "$gos_version" ]; then
  released="$(git tag -l 'v[0-9]*' --sort=-v:refname \
    | awk -v current="v${gos_version}" '/^v[0-9]+\.[0-9]+\.[0-9]+$/ && $0 != current && !seen++')"
  if ! grep -Fq "## [${gos_version}] - " CHANGELOG.md \
    || [ "v${pkgbuild_ver}" != "$released" ]; then
    fail "AUR PKGBUILD pkgver (${pkgbuild_ver}) must match GOS_VERSION (${gos_version}); run scripts/update-aur.bash ${gos_version}"
  fi
fi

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
assert_aur_dependencies "$aur_tmp/PKGBUILD" "$aur_tmp/.SRCINFO"
aur_pkgbuild_optdepends_before="$(sed -n '/^optdepends=(/,/^)/p' "$aur_pkgbuild")"
aur_pkgbuild_optdepends_after="$(sed -n '/^optdepends=(/,/^)/p' "$aur_tmp/PKGBUILD")"
[ "$aur_pkgbuild_optdepends_before" = "$aur_pkgbuild_optdepends_after" ] \
  || fail "update-aur must preserve PKGBUILD optdepends verbatim"
aur_srcinfo_optdepends_before="$(grep -E $'^\toptdepends = ' "$aur_srcinfo")"
aur_srcinfo_optdepends_after="$(grep -E $'^\toptdepends = ' "$aur_tmp/.SRCINFO")"
[ "$aur_srcinfo_optdepends_before" = "$aur_srcinfo_optdepends_after" ] \
  || fail "update-aur must preserve .SRCINFO optdepends verbatim"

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

pass "AUR PKGBUILD and .SRCINFO stay consistent and buildable"

#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/lib.bash
. "${repo_root}/tests/lib.bash"
script="$repo_root/scripts/update-changelog.bash"

unreleased_notes() {
  local file="$1"

  awk '
    $0 == "## [Unreleased]" {
      in_unreleased = 1
      next
    }
    in_unreleased && /^## \[[^]]+\]/ {
      exit
    }
    in_unreleased {
      print
    }
  ' "$file"
}

write_fixture() {
  local file="$1"

  cat >"$file" <<'CHANGELOG'
# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/), and this project adheres to [Semantic Versioning](https://semver.org/).

## [Unreleased]

### Changed

- Add a user-facing improvement.

### Fixed

- Fix a release-visible issue.

## [1.0.0] - 2025-01-15

### Added

- Initial release.

[Unreleased]: https://github.com/johnny4young/gos/compare/v1.0.0...HEAD
[1.0.0]: https://github.com/johnny4young/gos/releases/tag/v1.0.0
CHANGELOG
}

file_mode() {
  # GNU stat first: on GNU coreutils (Linux, Windows Git Bash) `-f` means
  # --file-system and would succeed with the wrong output, so BSD-first would
  # never fall through. `-c` is rejected by BSD stat, which then uses `-f`.
  stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1"
}

version_notes() {
  awk -v heading="## [$1] - " '/^## \[/ { inside = index($0, heading) == 1 } inside && /^- /'
}

current_changelog_requires_unreleased_notes_when_ahead_of_latest_tag() {
  local repo_root="${1:-$repo_root}" changelog latest_tag notes commit_count
  changelog="$repo_root/CHANGELOG.md"

  latest_tag=$(git -C "$repo_root" describe --tags --abbrev=0 --match 'v[0-9]*.[0-9]*.[0-9]*' 2>/dev/null || true)
  if [ -z "$latest_tag" ]; then
    # Shallow or exported checkouts cannot see tags: the guard did not run.
    skip_assertion 'current changelog Unreleased guard skipped: no reachable tag'
    return 0
  fi

  # The release workflow's post-tag AUR bump is automation, not a change that
  # needs release notes; without this exclusion main fails this guard after
  # every release until the next real change.
  commit_count=$(git -C "$repo_root" rev-list --count --invert-grep --grep='^chore(aur): point the package at v' "${latest_tag}..HEAD" 2>/dev/null || printf '0')
  if [ "$commit_count" -eq 0 ]; then
    # Nothing after the tag needs notes: the guard holds vacuously, which is
    # a pass rather than missing coverage.
    printf 'ok - current changelog Unreleased guard holds: no post-tag commits\n'
    return 0
  fi

  notes=$(unreleased_notes "$changelog")
  if ! grep -Eq '^- ' <<<"$notes"; then
    local gos_version release_commit released_notes
    gos_version=$(sed -n 's/^GOS_VERSION="\([^"]*\)"$/\1/p' "$repo_root/gos.sh")
    # Promoted notes cover HEAD only when nothing but merges follows the release commit.
    release_commit=$(git -C "$repo_root" log -1 -E --format=%H \
      --grep="^release: v${gos_version//./[.]}( [(]#[0-9]+[)])?\$" "${latest_tag}..HEAD")
    if [ -n "$release_commit" ] \
      && [ "$(git -C "$repo_root" rev-list --count --no-merges "${release_commit}..HEAD")" -eq 0 ] \
      && grep -Fq "## [${gos_version}] - " "$changelog"; then
      printf 'ok - current changelog has promoted notes for untagged v%s\n' "$gos_version"
      return 0
    fi
    # Until the tag exists, a later fix ships in that version and is noted there.
    if [ -n "$release_commit" ] \
      && ! git -C "$repo_root" rev-parse -q --verify "refs/tags/v${gos_version}" >/dev/null; then
      released_notes=$(git -C "$repo_root" show "${release_commit}:CHANGELOG.md" | version_notes "$gos_version")
      notes=$(version_notes "$gos_version" <"$changelog")
      if [ -n "$notes" ] && grep -Fxqv -f <(printf '%s\n' "$released_notes") <<<"$notes"; then
        printf 'ok - current changelog adds post-release notes to untagged v%s\n' "$gos_version"
        return 0
      fi
    fi
    printf 'not ok - CHANGELOG.md has %s post-%s commit(s), but Unreleased has no bullet notes\n' "$commit_count" "$latest_tag" >&2
    exit 1
  fi

  printf 'ok - current changelog keeps post-tag notes under Unreleased\n'
}

test_guard_accepts_fix_notes_in_the_untagged_version() {
  local tmp_dir repo output
  tmp_dir="$(mktemp -d)"
  trap 'rm -rf "$tmp_dir"' RETURN
  repo="$tmp_dir/repo"
  git init -q "$repo"
  git -C "$repo" config user.name "Test User"
  git -C "$repo" config user.email "test@example.com"
  git -C "$repo" config commit.gpgSign false
  git -C "$repo" config tag.gpgSign false

  guard_commit() {
    git -C "$repo" add -A
    git -C "$repo" commit -q --allow-empty -m "$1"
  }
  guard() {
    output="$(current_changelog_requires_unreleased_notes_when_ahead_of_latest_tag "$1" 2>&1)"
  }
  guard_rejects() {
    if guard "$repo"; then
      fail "$1: guard should fail. Output: $output"
    fi
    assert_contains "$output" "Unreleased has no bullet notes" "$1"
  }

  write_fixture "$repo/CHANGELOG.md"
  printf 'GOS_VERSION="1.0.0"\n' >"$repo/gos.sh"
  guard_commit "feat: before the release"
  git -C "$repo" tag v1.0.0
  printf 'GOS_VERSION="1.1.0"\n' >"$repo/gos.sh"
  GOS_CHANGELOG_FILE="$repo/CHANGELOG.md" GOS_PREVIOUS_TAG="v1.0.0" bash "$script" "1.1.0"
  guard_commit "release: v1.1.0"

  guard_commit "fix: without a note"
  guard_rejects "fix without a note"

  sed 's/^- Fix a release-visible issue\.$/&\
- Fix the release before its tag./' "$repo/CHANGELOG.md" >"$tmp_dir/next"
  cp "$tmp_dir/next" "$repo/CHANGELOG.md"
  guard_commit "fix: with a note"
  guard "$repo" || fail "fix noted in the untagged version: $output"
  assert_contains "$output" "untagged v1.1.0" "fix noted in the untagged version"

  git -C "$repo" tag -a v1.1.0 -m "Release v1.1.0"
  guard "$repo" || fail "tagged fix: $output"
  sed 's/^- Fix the release before its tag\.$/&\
- Fix something after the tag./' "$repo/CHANGELOG.md" >"$tmp_dir/next"
  cp "$tmp_dir/next" "$repo/CHANGELOG.md"
  guard_commit "fix: after the tag"
  guard_rejects "note added to a tagged version"

  git -C "$repo" checkout -q -b stale v1.1.0~1
  cp "$tmp_dir/next" "$repo/CHANGELOG.md"
  guard_commit "fix: branch that predates the tag"
  guard_rejects "note for a tagged version on a branch without the tag"

  git clone -q --no-local --depth 1 --no-tags "$repo" "$tmp_dir/shallow"
  [ "$(git -C "$tmp_dir/shallow" rev-list --count HEAD)" -eq 1 ] || fail "clone is not shallow"
  GOS_TEST_ASSERTION_SKIP_FILE="" guard "$tmp_dir/shallow" || fail "shallow clone: $output"
  assert_contains "$output" "skip - " "shallow clone skips the guard"

  printf 'ok - guard accepts fix notes in the untagged version only until it is tagged\n'
}

test_promotes_unreleased_notes() {
  local tmp_dir changelog notes before_mode after_mode
  tmp_dir="$(mktemp -d)"
  trap 'rm -rf "$tmp_dir"' RETURN
  changelog="$tmp_dir/CHANGELOG.md"
  write_fixture "$changelog"
  chmod 640 "$changelog"
  before_mode="$(file_mode "$changelog")"

  GOS_CHANGELOG_FILE="$changelog" \
    GOS_RELEASE_DATE="2026-05-07" \
    GOS_PREVIOUS_TAG="v1.0.0" \
    bash "$script" "1.1.0"

  assert_file_contains "$changelog" "## [Unreleased]"
  assert_file_contains "$changelog" "## [1.1.0] - 2026-05-07"
  assert_file_contains "$changelog" "- Add a user-facing improvement."
  assert_file_contains "$changelog" "- Fix a release-visible issue."
  assert_file_contains "$changelog" "[Unreleased]: https://github.com/johnny4young/gos/compare/v1.1.0...HEAD"
  assert_file_contains "$changelog" "[1.1.0]: https://github.com/johnny4young/gos/compare/v1.0.0...v1.1.0"

  notes="$(unreleased_notes "$changelog")"
  if grep -Eq '^- ' <<<"$notes"; then
    printf 'not ok - Unreleased should be reset after release\n' >&2
    exit 1
  fi

  after_mode="$(file_mode "$changelog")"
  if [[ "$after_mode" != "$before_mode" ]]; then
    printf 'not ok - changelog mode changed from %s to %s\n' "$before_mode" "$after_mode" >&2
    exit 1
  fi

  printf 'ok - changelog release promotes notes and preserves file mode\n'
}

test_invalid_release_date_fails_without_mutation() {
  local tmp_dir changelog before output status
  tmp_dir="$(mktemp -d)"
  trap 'rm -rf "$tmp_dir"' RETURN
  changelog="$tmp_dir/CHANGELOG.md"
  write_fixture "$changelog"
  before="$(<"$changelog")"

  set +e
  output="$(GOS_CHANGELOG_FILE="$changelog" GOS_RELEASE_DATE="2026-02-30" GOS_PREVIOUS_TAG="v1.0.0" bash "$script" --check "1.1.0" 2>&1)"
  status=$?
  set -e

  assert_status 1 "$status" "update-changelog invalid release date" "$output"
  assert_contains "$output" "invalid release date" "update-changelog invalid release date output"
  [[ "$(<"$changelog")" == "$before" ]] || fail "invalid release date should not mutate CHANGELOG.md"

  printf 'ok - invalid calendar dates fail check mode without mutation\n'
}

test_unsafe_previous_tag_fails_without_mutation() {
  local tmp_dir changelog before output status unsafe_tag
  tmp_dir="$(mktemp -d)"
  trap 'rm -rf "$tmp_dir"' RETURN
  changelog="$tmp_dir/CHANGELOG.md"
  write_fixture "$changelog"
  before="$(<"$changelog")"
  unsafe_tag=$'v1.0.0\n[evil]: https://example.invalid'

  set +e
  output="$(GOS_CHANGELOG_FILE="$changelog" GOS_RELEASE_DATE="2026-05-07" GOS_PREVIOUS_TAG="$unsafe_tag" bash "$script" --check "1.1.0" 2>&1)"
  status=$?
  set -e

  assert_status 1 "$status" "update-changelog unsafe previous tag" "$output"
  assert_contains "$output" "invalid previous tag" "update-changelog unsafe previous tag output"
  [[ "$(<"$changelog")" == "$before" ]] || fail "unsafe previous tag should not mutate CHANGELOG.md"

  printf 'ok - unsafe previous tags fail check mode without mutation\n'
}

test_empty_unreleased_without_commits_fails_without_mutation() {
  local tmp_dir changelog before
  tmp_dir="$(mktemp -d)"
  trap 'rm -rf "$tmp_dir"' RETURN
  changelog="$tmp_dir/CHANGELOG.md"

  cat >"$changelog" <<'CHANGELOG'
# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/), and this project adheres to [Semantic Versioning](https://semver.org/).

## [Unreleased]

## [1.0.0] - 2025-01-15

### Added

- Initial release.

[Unreleased]: https://github.com/johnny4young/gos/compare/v1.0.0...HEAD
[1.0.0]: https://github.com/johnny4young/gos/releases/tag/v1.0.0
CHANGELOG

  before="$(<"$changelog")"

  if GOS_CHANGELOG_FILE="$changelog" GOS_RELEASE_DATE="2026-05-07" GOS_PREVIOUS_TAG="HEAD" bash "$script" "1.1.0" >/dev/null 2>&1; then
    printf 'not ok - empty Unreleased without release commits should fail\n' >&2
    exit 1
  fi

  if [[ "$(<"$changelog")" != "$before" ]]; then
    printf 'not ok - failed changelog update should not mutate file\n' >&2
    exit 1
  fi

  printf 'ok - empty Unreleased without commits fails without mutation\n'
}

test_empty_unreleased_generates_notes_from_git() {
  local tmp_dir repo changelog subshell_status
  tmp_dir="$(mktemp -d)"
  trap 'rm -rf "$tmp_dir"' RETURN
  repo="$tmp_dir/repo"
  mkdir "$repo"

  git -C "$repo" init -q
  git -C "$repo" config user.name "Test User"
  git -C "$repo" config user.email "test@example.com"

  printf 'initial\n' >"$repo/file.txt"
  git -C "$repo" add file.txt
  git -C "$repo" commit -q -m "release: v1.0.0"
  git -C "$repo" tag v1.0.0

  printf 'feature\n' >>"$repo/file.txt"
  git -C "$repo" add file.txt
  git -C "$repo" commit -q -m "feat(dx): add project-aware version switching"

  printf 'fix\n' >>"$repo/file.txt"
  git -C "$repo" add file.txt
  git -C "$repo" commit -q -m "fix(installer): preserve rollback backups"

  printf 'docs\n' >>"$repo/file.txt"
  git -C "$repo" add file.txt
  git -C "$repo" commit -q -m "docs: clarify release checklist"

  changelog="$repo/CHANGELOG.md"
  cat >"$changelog" <<'CHANGELOG'
# Changelog

All notable changes to this project will be documented in this file.

## [Unreleased]

## [1.0.0] - 2025-01-15

### Added

- Initial release.

[Unreleased]: https://github.com/johnny4young/gos/compare/v1.0.0...HEAD
[1.0.0]: https://github.com/johnny4young/gos/releases/tag/v1.0.0
CHANGELOG

  (
    cd "$repo"
    GOS_CHANGELOG_FILE="$changelog" \
      GOS_RELEASE_DATE="2026-05-07" \
      GOS_PREVIOUS_TAG="v1.0.0" \
      bash "$script" "1.1.0"
  )
  subshell_status=$?
  [ "$subshell_status" -eq 0 ] || fail "update-changelog subshell exited ${subshell_status}"

  assert_file_contains "$changelog" "## [1.1.0] - 2026-05-07"
  assert_file_contains "$changelog" "### Added"
  assert_file_contains "$changelog" "- Add project-aware version switching."
  assert_file_contains "$changelog" "### Changed"
  assert_file_contains "$changelog" "- Clarify release checklist."
  assert_file_contains "$changelog" "### Fixed"
  assert_file_contains "$changelog" "- Preserve rollback backups."

  printf 'ok - empty Unreleased generates notes from git commits\n'
}

test_previous_tag_skips_major_alias() {
  local tmp_dir repo changelog subshell_status
  tmp_dir="$(mktemp -d)"
  trap 'rm -rf "$tmp_dir"' RETURN
  repo="$tmp_dir/repo"
  mkdir "$repo"

  git -C "$repo" init -q
  git -C "$repo" config user.name "Test User"
  git -C "$repo" config user.email "test@example.com"
  printf 'initial\n' >"$repo/file.txt"
  git -C "$repo" add file.txt
  git -C "$repo" commit -q -m "release: v1.0.0"
  # The release job moves the Action's major tag onto every stable release.
  git -C "$repo" tag v1.0.0
  git -C "$repo" tag v1
  printf 'fix\n' >>"$repo/file.txt"
  git -C "$repo" commit -q -am "fix: repair something"

  changelog="$repo/CHANGELOG.md"
  write_fixture "$changelog"
  (
    cd "$repo"
    unset GOS_PREVIOUS_TAG
    GOS_CHANGELOG_FILE="$changelog" GOS_RELEASE_DATE="2026-05-07" bash "$script" "1.1.0"
  )
  subshell_status=$?
  [ "$subshell_status" -eq 0 ] || fail "previous tag discovery subshell exited ${subshell_status}"

  assert_file_contains "$changelog" "compare/v1.0.0...v1.1.0"

  printf 'ok - previous tag discovery skips the major alias tag\n'
}

test_check_mode_validates_without_mutation() {
  local tmp_dir changelog before
  tmp_dir="$(mktemp -d)"
  trap 'rm -rf "$tmp_dir"' RETURN
  changelog="$tmp_dir/CHANGELOG.md"
  write_fixture "$changelog"
  before="$(<"$changelog")"

  GOS_CHANGELOG_FILE="$changelog" \
    GOS_RELEASE_DATE="2026-05-07" \
    GOS_PREVIOUS_TAG="v1.0.0" \
    bash "$script" --check "1.1.0"

  if [[ "$(<"$changelog")" != "$before" ]]; then
    printf 'not ok - check mode should not mutate CHANGELOG.md\n' >&2
    exit 1
  fi

  printf 'ok - check mode validates without mutation\n'
}

test_check_mode_empty_unreleased_fails_without_mutation() {
  local tmp_dir changelog before
  tmp_dir="$(mktemp -d)"
  trap 'rm -rf "$tmp_dir"' RETURN
  changelog="$tmp_dir/CHANGELOG.md"

  cat >"$changelog" <<'CHANGELOG'
# Changelog

All notable changes to this project will be documented in this file.

## [Unreleased]

## [1.0.0] - 2025-01-15

### Added

- Initial release.

[Unreleased]: https://github.com/johnny4young/gos/compare/v1.0.0...HEAD
[1.0.0]: https://github.com/johnny4young/gos/releases/tag/v1.0.0
CHANGELOG

  before="$(<"$changelog")"

  if GOS_CHANGELOG_FILE="$changelog" GOS_RELEASE_DATE="2026-05-07" GOS_PREVIOUS_TAG="HEAD" bash "$script" --check "1.1.0" >/dev/null 2>&1; then
    printf 'not ok - check mode should fail when Unreleased has no notes and no release commits\n' >&2
    exit 1
  fi

  if [[ "$(<"$changelog")" != "$before" ]]; then
    printf 'not ok - failed check mode should not mutate CHANGELOG.md\n' >&2
    exit 1
  fi

  printf 'ok - check mode empty Unreleased without commits fails without mutation\n'
}

test_unknown_option_fails_with_usage_without_mutation() {
  local tmp_dir changelog before output status
  tmp_dir="$(mktemp -d)"
  trap 'rm -rf "$tmp_dir"' RETURN
  changelog="$tmp_dir/CHANGELOG.md"
  write_fixture "$changelog"
  before="$(<"$changelog")"

  set +e
  output="$(GOS_CHANGELOG_FILE="$changelog" GOS_RELEASE_DATE="2026-05-07" GOS_PREVIOUS_TAG="v1.0.0" bash "$script" --bogus 2>&1)"
  status=$?
  set -e

  assert_status 2 "$status" "update-changelog unknown option" "$output"
  assert_contains "$output" "Usage: update-changelog.bash [--check] <version>" "update-changelog unknown option usage"

  if [[ "$(<"$changelog")" != "$before" ]]; then
    printf 'not ok - unknown option failure should not mutate CHANGELOG.md\n' >&2
    exit 1
  fi

  printf 'ok - unknown update-changelog option fails with usage without mutation\n'
}

test_check_mode_rejects_option_as_version_without_mutation() {
  local tmp_dir changelog before output status
  tmp_dir="$(mktemp -d)"
  trap 'rm -rf "$tmp_dir"' RETURN
  changelog="$tmp_dir/CHANGELOG.md"
  write_fixture "$changelog"
  before="$(<"$changelog")"

  set +e
  output="$(GOS_CHANGELOG_FILE="$changelog" GOS_RELEASE_DATE="2026-05-07" GOS_PREVIOUS_TAG="v1.0.0" bash "$script" --check --bogus 2>&1)"
  status=$?
  set -e

  assert_status 2 "$status" "update-changelog option after --check" "$output"
  assert_contains "$output" "Usage: update-changelog.bash [--check] <version>" "update-changelog option after --check usage"

  if [[ "$(<"$changelog")" != "$before" ]]; then
    printf 'not ok - option after --check should not mutate CHANGELOG.md\n' >&2
    exit 1
  fi

  printf 'ok - update-changelog rejects an option as the check-mode version\n'
}

test_existing_release_section_fails() {
  local tmp_dir changelog
  tmp_dir="$(mktemp -d)"
  trap 'rm -rf "$tmp_dir"' RETURN
  changelog="$tmp_dir/CHANGELOG.md"
  write_fixture "$changelog"

  if GOS_CHANGELOG_FILE="$changelog" GOS_RELEASE_DATE="2026-05-07" GOS_PREVIOUS_TAG="v0.9.0" bash "$script" "1.0.0" >/dev/null 2>&1; then
    printf 'not ok - existing release section should fail\n' >&2
    exit 1
  fi

  printf 'ok - existing release section fails\n'
}

test_heading_only_unreleased_fails_without_mutation() {
  local tmp_dir changelog before
  tmp_dir="$(mktemp -d)"
  trap 'rm -rf "$tmp_dir"' RETURN
  changelog="$tmp_dir/CHANGELOG.md"

  cat >"$changelog" <<'CHANGELOG'
# Changelog

All notable changes to this project will be documented in this file.

## [Unreleased]

### Added

### Fixed

## [1.0.0] - 2025-01-15

### Added

- Initial release.

[Unreleased]: https://github.com/johnny4young/gos/compare/v1.0.0...HEAD
[1.0.0]: https://github.com/johnny4young/gos/releases/tag/v1.0.0
CHANGELOG

  before="$(<"$changelog")"

  if GOS_CHANGELOG_FILE="$changelog" GOS_RELEASE_DATE="2026-05-07" GOS_PREVIOUS_TAG="v1.0.0" bash "$script" "1.1.0" >"$tmp_dir/out" 2>&1; then
    printf 'not ok - heading-only Unreleased should fail instead of falling back to git notes\n' >&2
    exit 1
  fi

  assert_file_contains "$tmp_dir/out" 'no "- " bullet items'

  if [[ "$(<"$changelog")" != "$before" ]]; then
    printf 'not ok - heading-only Unreleased failure should not mutate CHANGELOG.md\n' >&2
    exit 1
  fi

  printf 'ok - heading-only Unreleased fails instead of silently discarding headings\n'
}

current_changelog_requires_unreleased_notes_when_ahead_of_latest_tag
test_guard_accepts_fix_notes_in_the_untagged_version
test_promotes_unreleased_notes
test_invalid_release_date_fails_without_mutation
test_unsafe_previous_tag_fails_without_mutation
test_empty_unreleased_without_commits_fails_without_mutation
test_empty_unreleased_generates_notes_from_git
test_previous_tag_skips_major_alias
test_check_mode_validates_without_mutation
test_check_mode_empty_unreleased_fails_without_mutation
test_unknown_option_fails_with_usage_without_mutation
test_check_mode_rejects_option_as_version_without_mutation
test_existing_release_section_fails
test_heading_only_unreleased_fails_without_mutation

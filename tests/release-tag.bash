#!/usr/bin/env bash
set -euo pipefail
# gos-suite: skip-os=windows

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/lib.bash
. "${repo_root}/tests/lib.bash"

if ! command -v jq >/dev/null 2>&1; then
  skip_assertion "release tag validation skipped (jq unavailable)"
  exit 0
fi

tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT

# Stub gh with canned PRs, applying the script's own --jq filter (last argument).
mkdir "${tmp_dir}/bin"
cat >"${tmp_dir}/bin/gh" <<'STUB'
#!/usr/bin/env bash
if [ -n "${GH_STUB_ERROR:-}" ]; then
  printf '%s\n' "$GH_STUB_ERROR" >&2
  exit 1
fi
case "$*" in
  "pr list --head release/v1.2.3 --base main --state merged "*) ;;
  *) exit 64 ;;
esac
printf '%s\n' "$GH_STUB_PRS" | jq -r "${!#}"
STUB
chmod +x "${tmp_dir}/bin/gh"
export PATH="${tmp_dir}/bin:${PATH}"

repo="${tmp_dir}/repo"
git init -q "$repo"
cd "$repo"
git config user.name "Test User"
git config user.email "test@example.com"
git config commit.gpgSign false
git config tag.gpgSign false
commit() {
  git add -A
  git commit -q --allow-empty -m "$1"
  git rev-parse HEAD
}
add_note() {
  awk -v heading="$1" -v note="$2" '{ print } index($0, heading) == 1 { print "\n" note }' CHANGELOG.md >CHANGELOG.next
  mv CHANGELOG.next CHANGELOG.md
}
# Larger than a pipe buffer, so a reader that stops early breaks git show.
{
  printf '# Changelog\n\n## [Unreleased]\n\n- Add a feature.\n\n## [1.2.2] - 2026-01-01\n\n'
  awk 'BEGIN { for (i = 0; i < 4000; i++) print "- Older note that pads the changelog past the pipe buffer." }'
} >CHANGELOG.md
before="$(commit "feat: before the release")"
GOS_PREVIOUS_TAG=v1.2.2 bash "${repo_root}/scripts/update-changelog.bash" 1.2.3 >/dev/null
release="$(commit "release: v1.2.3")"
add_note "## [1.2.3] - " "- Fix the release."
fix="$(commit "fix: after the release PR")"
add_note "## [Unreleased]" "- Add something else."
unreleased_note="$(commit "feat: noted for the next version")"
printf '# Changelog\n' >CHANGELOG.md
no_heading="$(commit "docs: drop the Unreleased heading")"
rm CHANGELOG.md
no_changelog="$(commit "docs: drop the changelog")"
git update-ref refs/remotes/origin/main "$no_changelog"
off_main="$(commit "fix: not merged")"

# The fork PR comes first, so an unfiltered lookup would pick it.
export GH_STUB_PRS="[{\"isCrossRepository\":true,\"mergeCommit\":{\"oid\":\"${fix}\"}},{\"isCrossRepository\":false,\"mergeCommit\":{\"oid\":\"${release}\"}}]"

validate() {
  status=0
  output="$(bash "${repo_root}/scripts/validate-release-tag.bash" v1.2.3 2>&1)" || status=$?
}
tag_recovery() {
  git tag -f -a v1.2.3 "$1" -m "Release v1.2.3" -m "Release-Recovery: $2" >/dev/null
}

git tag v1.2.3 "$release"
validate
assert_status 0 "$status" "tag on the release PR merge commit" "$output"
pass "a tag on the release PR merge commit is accepted"

git tag -f v1.2.3 "$fix" >/dev/null
validate
assert_status 1 "$status" "tag on a later commit" "$output"
assert_contains "$output" "git tag -f v1.2.3 ${release}" "later commit names the expected commit"
git tag -f -a v1.2.3 "$fix" -m "Release v1.2.3" >/dev/null
validate
assert_status 1 "$status" "annotated tag without a trailer" "$output"
tag_recovery "$fix" "$before"
validate
assert_status 1 "$status" "recovery trailer naming another commit" "$output"
pass "an unconfirmed tag on a later commit is rejected"

tag_recovery "$fix" "$release"
validate
assert_status 0 "$status" "confirmed recovery tag" "$output"
pass "a confirmed recovery tag is accepted"

tag_recovery "$unreleased_note" "$release"
validate
assert_status 1 "$status" "recovery with Unreleased notes" "$output"
assert_contains "$output" "move them to the [1.2.3] section" "recovery with Unreleased notes"
for commit in "$no_heading" "$no_changelog"; do
  tag_recovery "$commit" "$release"
  validate
  assert_status 1 "$status" "recovery without an Unreleased section" "$output"
  assert_contains "$output" "no [Unreleased] section to check" "recovery without an Unreleased section"
done
pass "a recovery tag needs an empty Unreleased section"

tag_recovery "$before" "$release"
validate
assert_status 1 "$status" "recovery tag before the release" "$output"
tag_recovery "$off_main" "$release"
validate
assert_status 1 "$status" "recovery tag off main" "$output"
assert_contains "$output" "reachable from main" "recovery tag off main"
pass "a recovery tag must follow the release commit on main"

git tag -f v1.2.3 "$release" >/dev/null
GH_STUB_PRS="[]"
validate
assert_status 1 "$status" "no merged release PR" "$output"
assert_contains "$output" "No merged release/v1.2.3 pull request" "no merged release PR"
export GH_STUB_ERROR="HTTP 401: Bad credentials"
validate
assert_nonzero_status "$status" "gh failure" "$output"
assert_contains "$output" "HTTP 401" "gh failure is surfaced"
assert_not_contains "$output" "No merged" "gh failure is not a missing PR"
pass "a missing release PR and a failed lookup are rejected"

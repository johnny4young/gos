#!/usr/bin/env bash
set -euo pipefail
# gos-suite: skip-os=windows

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/lib.bash
. "${repo_root}/tests/lib.bash"

tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT

git init -q --bare "${tmp_dir}/remote.git"
git init -q "${tmp_dir}/repo"
cd "${tmp_dir}/repo"
git remote add origin "${tmp_dir}/remote.git"
git config commit.gpgSign false

commit() {
  local author="$1" committer="$2" subject="$3"
  GIT_AUTHOR_NAME="$author" GIT_AUTHOR_EMAIL=author@example.com \
    GIT_COMMITTER_NAME="$committer" GIT_COMMITTER_EMAIL=committer@example.com \
    git commit -q --allow-empty -m "$subject"
}
push_branch() {
  git push -q -f origin "HEAD:refs/heads/${branch}"
  tip="$(git rev-parse HEAD)"
}
guard() {
  status=0
  output="$(bash "${repo_root}/scripts/guard-workflow-branch.bash" "$branch" 2>&1)" || status=$?
}

bot="github-actions[bot]"
branch="release/v1.2.3"
unset ALLOW_OVERWRITE

commit Maintainer Maintainer "feat: base"
base="$(git rev-parse HEAD)"
commit Maintainer Maintainer "docs: move main"
git tag v1.2.2
git push -q origin HEAD:refs/heads/main v1.2.2
git fetch -q origin

guard
assert_status 0 "$status" "missing branch" "$output"
[ -z "$output" ] || fail "missing branch: expected no lease, got ${output}"
pass "a missing branch needs no lease"

git checkout -q --detach "$base"
commit "$bot" "$bot" "release: v1.2.3"
push_branch
guard
assert_status 0 "$status" "workflow commit" "$output"
[ "$output" = "$tip" ] || fail "workflow commit: expected ${tip}, got ${output}"
pass "a branch behind main with only workflow commits can be replaced"

git clone -q --depth 1 --no-tags --branch main "file://${tmp_dir}/remote.git" "${tmp_dir}/shallow"
cd "${tmp_dir}/shallow"
guard
assert_status 0 "$status" "shallow clone" "$output"
[ "$output" = "$tip" ] || fail "shallow clone: expected ${tip}, got ${output}"
[ -z "$(git tag)" ] || fail "shallow clone: the guard must not fetch tags"
cd "${tmp_dir}/repo"
pass "a shallow clone gets main's history without tags"

commit Maintainer GitHub "docs: edit the release notes"
push_branch
guard
assert_status 1 "$status" "manual commit" "$output"
assert_contains "$output" "docs: edit the release notes" "manual commit"
assert_not_contains "$output" "release: v1.2.3" "manual commit"
assert_not_contains "$output" "overwrite_release_branch" "job without the overwrite input"
pass "a manual commit blocks the replacement"

export ALLOW_OVERWRITE=false
guard
assert_status 1 "$status" "overwrite declined" "$output"
assert_contains "$output" "start a new Release run from main with overwrite_release_branch" "overwrite declined"
assert_not_contains "$output" "--delete" "overwrite declined"
export ALLOW_OVERWRITE=true
guard
assert_status 0 "$status" "overwrite allowed" "$output"
assert_contains "$output" "docs: edit the release notes" "overwrite allowed"
[ "$(bash "${repo_root}/scripts/guard-workflow-branch.bash" "$branch" 2>/dev/null)" = "$tip" ] \
  || fail "overwrite allowed: stdout must be only ${tip}"
unset ALLOW_OVERWRITE
pass "only an explicit overwrite replaces manual commits"

git checkout -q --detach "$base"
commit "$bot" Maintainer "release: v1.2.3"
push_branch
guard
assert_status 1 "$status" "amended workflow commit" "$output"
pass "an amended workflow commit blocks the replacement"

git remote set-url origin "${tmp_dir}/missing.git"
guard
assert_nonzero_status "$status" "unreachable remote" "$output"
pass "an unreachable remote is not mistaken for a missing branch"

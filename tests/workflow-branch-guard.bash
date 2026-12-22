#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/lib.bash
. "${repo_root}/tests/lib.bash"

guard="${repo_root}/scripts/guard-workflow-branch.bash"

tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT

remote_dir="${tmp_dir}/remote.git"
work_dir="${tmp_dir}/work"
peer_dir="${tmp_dir}/peer"

git init -q --bare "$remote_dir"
git -C "$remote_dir" symbolic-ref HEAD refs/heads/main

git init -q "$work_dir"
git -C "$work_dir" remote add origin "$remote_dir"
git -C "$work_dir" config user.name "Maintainer"
git -C "$work_dir" config user.email "maintainer@example.com"
git -C "$work_dir" config commit.gpgSign false
git -C "$work_dir" config core.autocrlf false
git -C "$work_dir" checkout -q -b main

printf 'GOS_VERSION="1.2.2"\n' >"${work_dir}/gos.sh"
printf '# Changelog\n\n## [Unreleased]\n' >"${work_dir}/CHANGELOG.md"
printf '# README\n' >"${work_dir}/README.md"
git -C "$work_dir" add gos.sh CHANGELOG.md README.md
git -C "$work_dir" commit -q -m "chore: initial commit"
git -C "$work_dir" push -q -u origin main

git clone -q "$remote_dir" "$peer_dir"
git -C "$peer_dir" config user.name "Maintainer"
git -C "$peer_dir" config user.email "maintainer@example.com"
git -C "$peer_dir" config commit.gpgSign false
git -C "$peer_dir" config core.autocrlf false

run_guard() {
  local stdout_file="${tmp_dir}/guard.stdout"
  local stderr_file="${tmp_dir}/guard.stderr"
  guard_status=0
  (
    cd "$work_dir"
    bash "$guard" "$@" >"$stdout_file" 2>"$stderr_file"
  ) || guard_status=$?
  guard_stdout="$(cat "$stdout_file")"
  guard_stderr="$(cat "$stderr_file")"
}

reset_work_to_main() {
  git -C "$work_dir" fetch -q origin main
  git -C "$work_dir" checkout -q -B main origin/main
}

push_bot_commit() {
  local repo="$1" branch="$2" email="$3" subject="$4"
  git -C "$repo" checkout -q -B "$branch" origin/main
  GIT_AUTHOR_NAME="github-actions[bot]" \
    GIT_AUTHOR_EMAIL="$email" \
    GIT_COMMITTER_NAME="github-actions[bot]" \
    GIT_COMMITTER_EMAIL="$email" \
    git -C "$repo" commit -q -m "$subject"
  git -C "$repo" push -q -f origin "HEAD:refs/heads/${branch}"
  git -C "$repo" rev-parse HEAD
}

# 1. CLI usage validation.
run_guard --help
assert_status 0 "$guard_status" "guard --help" "$guard_stderr"
assert_contains "$guard_stdout" "Usage:" "guard --help prints usage to stdout"
[ -z "$guard_stderr" ] || fail "guard --help must not write to stderr: ${guard_stderr}"

run_guard --branch "release/v1.2.3"
assert_status 2 "$guard_status" "guard missing required arguments" "$guard_stderr"
[ -z "$guard_stdout" ] || fail "guard invalid usage must not write to stdout: ${guard_stdout}"
assert_contains "$guard_stderr" "Usage:" "guard missing args prints usage to stderr"

run_guard --bogus
assert_status 2 "$guard_status" "guard unknown option" "$guard_stderr"
[ -z "$guard_stdout" ] || fail "guard unknown option must not write to stdout: ${guard_stdout}"
pass "guard CLI usage validation works"

# 2. Absent remote branch -> empty SHA and atomic create-only lease push.
reset_work_to_main
run_guard \
  --branch "release/v1.2.3" \
  --expected-subject "release: v1.2.3" \
  --allowed-path gos.sh \
  --allowed-path CHANGELOG.md
assert_status 0 "$guard_status" "absent remote branch" "$guard_stderr"
[ -z "$guard_stdout" ] || fail "absent remote branch must emit empty stdout, got '${guard_stdout}'"

printf 'GOS_VERSION="1.2.3"\n' >"${work_dir}/gos.sh"
git -C "$work_dir" checkout -q -B "release/v1.2.3"
git -C "$work_dir" add gos.sh
GIT_AUTHOR_NAME="github-actions[bot]" \
  GIT_AUTHOR_EMAIL="41898282+github-actions[bot]@users.noreply.github.com" \
  GIT_COMMITTER_NAME="github-actions[bot]" \
  GIT_COMMITTER_EMAIL="41898282+github-actions[bot]@users.noreply.github.com" \
  git -C "$work_dir" commit -q -m "release: v1.2.3"
git -C "$work_dir" push -q \
  --force-with-lease="refs/heads/release/v1.2.3:${guard_stdout}" \
  origin "HEAD:refs/heads/release/v1.2.3"
first_sha="$(git -C "$work_dir" rev-parse HEAD)"

# A stale empty lease must now be rejected when trying to replace an existing branch.
printf 'GOS_VERSION="1.2.3"\n# conflicting commit\n' >"${work_dir}/gos.sh"
git -C "$work_dir" add gos.sh
GIT_AUTHOR_NAME="github-actions[bot]" \
  GIT_AUTHOR_EMAIL="41898282+github-actions[bot]@users.noreply.github.com" \
  GIT_COMMITTER_NAME="github-actions[bot]" \
  GIT_COMMITTER_EMAIL="41898282+github-actions[bot]@users.noreply.github.com" \
  git -C "$work_dir" commit -q -m "release: v1.2.3"
create_again_status=0
git -C "$work_dir" push -q \
  --force-with-lease="refs/heads/release/v1.2.3:" \
  origin "HEAD:refs/heads/release/v1.2.3" 2>/dev/null || create_again_status=$?
assert_nonzero_status "$create_again_status" "empty lease rejected when branch already exists" ""
pass "absent remote branch returns empty SHA and supports atomic create-only push"

# 3. Single workflow commit with canonical bot email -> returns inspected SHA.
reset_work_to_main
run_guard \
  --branch "release/v1.2.3" \
  --expected-subject "release: v1.2.3" \
  --allowed-path gos.sh \
  --allowed-path CHANGELOG.md
assert_status 0 "$guard_status" "canonical bot workflow commit" "$guard_stderr"
[ "$guard_stdout" = "$first_sha" ] \
  || fail "expected inspected SHA ${first_sha}, got '${guard_stdout}'"

printf 'GOS_VERSION="1.2.3"\n' >"${work_dir}/gos.sh"
printf '# Changelog\n\n## [1.2.3] - 2026-12-22\n' >"${work_dir}/CHANGELOG.md"
git -C "$work_dir" checkout -q -B "release/v1.2.3"
git -C "$work_dir" add gos.sh CHANGELOG.md
GIT_AUTHOR_NAME="github-actions[bot]" \
  GIT_AUTHOR_EMAIL="41898282+github-actions[bot]@users.noreply.github.com" \
  GIT_COMMITTER_NAME="github-actions[bot]" \
  GIT_COMMITTER_EMAIL="41898282+github-actions[bot]@users.noreply.github.com" \
  git -C "$work_dir" commit -q -m "release: v1.2.3"
git -C "$work_dir" push -q \
  --force-with-lease="refs/heads/release/v1.2.3:${guard_stdout}" \
  origin "HEAD:refs/heads/release/v1.2.3"
pass "single canonical workflow commit passes guard and updates with force-with-lease"

# 4. Legacy bot email + origin/main advancing after branch creation -> still passes.
git -C "$peer_dir" fetch -q origin main
git -C "$peer_dir" checkout -q -B "release/v1.2.3" origin/main
printf 'GOS_VERSION="1.2.3"\n' >"${peer_dir}/gos.sh"
git -C "$peer_dir" add gos.sh
legacy_sha="$(push_bot_commit "$peer_dir" "release/v1.2.3" "github-actions[bot]@users.noreply.github.com" "release: v1.2.3")"

# Advance origin/main so release/v1.2.3 is behind main.
git -C "$peer_dir" checkout -q -B main origin/main
printf '# README\n\nUpdated on main.\n' >"${peer_dir}/README.md"
git -C "$peer_dir" add README.md
git -C "$peer_dir" commit -q -m "docs: advance main"
git -C "$peer_dir" push -q origin main

reset_work_to_main
run_guard \
  --branch "release/v1.2.3" \
  --expected-subject "release: v1.2.3" \
  --allowed-path gos.sh \
  --allowed-path CHANGELOG.md
assert_status 0 "$guard_status" "legacy bot email after main advanced" "$guard_stderr"
[ "$guard_stdout" = "$legacy_sha" ] \
  || fail "expected legacy SHA ${legacy_sha}, got '${guard_stdout}'"
pass "legacy bot email passes even after origin/main advances"

# 5. Branch already merged into origin/main (0 commits in origin/main..remote) -> passes.
git -C "$peer_dir" fetch -q origin main
git -C "$peer_dir" checkout -q -B main origin/main
git -C "$peer_dir" push -q -f origin "HEAD:refs/heads/release/v1.2.3"
merged_sha="$(git -C "$peer_dir" rev-parse HEAD)"

reset_work_to_main
run_guard \
  --branch "release/v1.2.3" \
  --expected-subject "release: v1.2.3" \
  --allowed-path gos.sh \
  --allowed-path CHANGELOG.md
assert_status 0 "$guard_status" "already-merged remote branch" "$guard_stderr"
[ "$guard_stdout" = "$merged_sha" ] \
  || fail "expected merged SHA ${merged_sha}, got '${guard_stdout}'"
pass "remote branch already merged into origin/main passes"

# 6. Extra manual commit -> refused by default, allowed with --allow-overwrite.
git -C "$peer_dir" fetch -q origin main
git -C "$peer_dir" checkout -q -B "release/v1.2.3" origin/main
printf 'GOS_VERSION="1.2.3"\n' >"${peer_dir}/gos.sh"
git -C "$peer_dir" add gos.sh
push_bot_commit "$peer_dir" "release/v1.2.3" "41898282+github-actions[bot]@users.noreply.github.com" "release: v1.2.3" >/dev/null
printf '# Changelog\n\n## [1.2.3] - 2026-12-22\n\n- Polished notes.\n' >"${peer_dir}/CHANGELOG.md"
git -C "$peer_dir" add CHANGELOG.md
git -C "$peer_dir" commit -q -m "docs: polish release notes"
git -C "$peer_dir" push -q origin "HEAD:refs/heads/release/v1.2.3"
manual_sha="$(git -C "$peer_dir" rev-parse HEAD)"

reset_work_to_main
run_guard \
  --branch "release/v1.2.3" \
  --expected-subject "release: v1.2.3" \
  --allowed-path gos.sh \
  --allowed-path CHANGELOG.md
assert_status 1 "$guard_status" "extra manual commit refused" "$guard_stderr"
[ -z "$guard_stdout" ] || fail "refused branch must emit empty stdout, got '${guard_stdout}'"
assert_contains "$guard_stderr" "::error::Refusing to overwrite release/v1.2.3:" "error prefix for manual commit"
assert_contains "$guard_stderr" "docs: polish release notes" "manual commit summary included"
assert_contains "$guard_stderr" "overwrite_release_branch" "release branch recovery mentions overwrite_release_branch"

run_guard \
  --branch "release/v1.2.3" \
  --expected-subject "release: v1.2.3" \
  --allowed-path gos.sh \
  --allowed-path CHANGELOG.md \
  --allow-overwrite
assert_status 0 "$guard_status" "manual commit allowed with --allow-overwrite" "$guard_stderr"
[ "$guard_stdout" = "$manual_sha" ] \
  || fail "expected manual SHA ${manual_sha} with --allow-overwrite, got '${guard_stdout}'"
assert_contains "$guard_stderr" "::warning::Overwriting non-workflow commits on release/v1.2.3" "warning emitted on explicit overwrite"
assert_contains "$guard_stderr" "docs: polish release notes" "overwrite warning lists commits"
pass "manual commit is refused by default and allowed with --allow-overwrite"

# 7. Fail-closed update-aur branch recovery guidance must not suggest overwrite_release_branch.
git -C "$peer_dir" fetch -q origin main
git -C "$peer_dir" checkout -q -B "chore/aur-v1.2.3" origin/main
mkdir -p "${peer_dir}/packaging/aur"
printf 'pkgver=1.2.3\n' >"${peer_dir}/packaging/aur/PKGBUILD"
git -C "$peer_dir" add packaging/aur/PKGBUILD
git -C "$peer_dir" commit -q -m "chore(aur): manual fix"
git -C "$peer_dir" push -q -f origin "HEAD:refs/heads/chore/aur-v1.2.3"

reset_work_to_main
run_guard \
  --branch "chore/aur-v1.2.3" \
  --expected-subject "chore(aur): point the package at v1.2.3" \
  --allowed-path packaging/aur/PKGBUILD \
  --allowed-path packaging/aur/.SRCINFO
assert_status 1 "$guard_status" "manual commit on AUR branch refused" "$guard_stderr"
assert_contains "$guard_stderr" "::error::Refusing to overwrite chore/aur-v1.2.3:" "AUR branch error prefix"
assert_contains "$guard_stderr" "git push origin --delete chore/aur-v1.2.3" "AUR recovery mentions delete command"
assert_not_contains "$guard_stderr" "overwrite_release_branch" "AUR recovery must not suggest workflow_dispatch-only input"
pass "update-aur branch refuses manual commits with fail-closed recovery guidance"

# 8. Workflow commit amended by a human committer -> refused.
git -C "$peer_dir" fetch -q origin main
git -C "$peer_dir" checkout -q -B "release/v1.2.3" origin/main
printf 'GOS_VERSION="1.2.3"\n' >"${peer_dir}/gos.sh"
git -C "$peer_dir" add gos.sh
GIT_AUTHOR_NAME="github-actions[bot]" \
  GIT_AUTHOR_EMAIL="41898282+github-actions[bot]@users.noreply.github.com" \
  GIT_COMMITTER_NAME="Maintainer" \
  GIT_COMMITTER_EMAIL="maintainer@example.com" \
  git -C "$peer_dir" commit -q -m "release: v1.2.3"
git -C "$peer_dir" push -q -f origin "HEAD:refs/heads/release/v1.2.3"

reset_work_to_main
run_guard \
  --branch "release/v1.2.3" \
  --expected-subject "release: v1.2.3" \
  --allowed-path gos.sh \
  --allowed-path CHANGELOG.md
assert_status 1 "$guard_status" "human committer refused" "$guard_stderr"

# Human author with bot committer -> also refused.
git -C "$peer_dir" fetch -q origin main
git -C "$peer_dir" checkout -q -B "release/v1.2.3" origin/main
printf 'GOS_VERSION="1.2.3"\n' >"${peer_dir}/gos.sh"
git -C "$peer_dir" add gos.sh
GIT_AUTHOR_NAME="Maintainer" \
  GIT_AUTHOR_EMAIL="maintainer@example.com" \
  GIT_COMMITTER_NAME="github-actions[bot]" \
  GIT_COMMITTER_EMAIL="41898282+github-actions[bot]@users.noreply.github.com" \
  git -C "$peer_dir" commit -q -m "release: v1.2.3"
git -C "$peer_dir" push -q -f origin "HEAD:refs/heads/release/v1.2.3"

reset_work_to_main
run_guard \
  --branch "release/v1.2.3" \
  --expected-subject "release: v1.2.3" \
  --allowed-path gos.sh \
  --allowed-path CHANGELOG.md
assert_status 1 "$guard_status" "human author refused" "$guard_stderr"
pass "workflow commit with non-bot author or committer is refused"

# 9. Merge commit (GitHub "Update branch") -> refused.
git -C "$peer_dir" fetch -q origin main
git -C "$peer_dir" checkout -q -B "release/v1.2.3" origin/main
printf 'GOS_VERSION="1.2.3"\n' >"${peer_dir}/gos.sh"
git -C "$peer_dir" add gos.sh
push_bot_commit "$peer_dir" "release/v1.2.3" "41898282+github-actions[bot]@users.noreply.github.com" "release: v1.2.3" >/dev/null
git -C "$peer_dir" checkout -q -B main origin/main
printf 'more main\n' >>"${peer_dir}/README.md"
git -C "$peer_dir" add README.md
git -C "$peer_dir" commit -q -m "docs: another main commit"
git -C "$peer_dir" push -q origin main
git -C "$peer_dir" checkout -q "release/v1.2.3"
GIT_AUTHOR_NAME="github-actions[bot]" \
  GIT_AUTHOR_EMAIL="41898282+github-actions[bot]@users.noreply.github.com" \
  GIT_COMMITTER_NAME="github-actions[bot]" \
  GIT_COMMITTER_EMAIL="41898282+github-actions[bot]@users.noreply.github.com" \
  git -C "$peer_dir" merge -q --no-ff origin/main -m "release: v1.2.3"
git -C "$peer_dir" push -q -f origin "HEAD:refs/heads/release/v1.2.3"

reset_work_to_main
run_guard \
  --branch "release/v1.2.3" \
  --expected-subject "release: v1.2.3" \
  --allowed-path gos.sh \
  --allowed-path CHANGELOG.md
assert_status 1 "$guard_status" "merge commit refused" "$guard_stderr"

# Orphan (0-parent root) commit on remote branch -> refused.
git -C "$peer_dir" checkout -q --orphan "orphan-test"
git -C "$peer_dir" rm -rfq .
printf 'GOS_VERSION="1.2.3"\n' >"${peer_dir}/gos.sh"
git -C "$peer_dir" add gos.sh
GIT_AUTHOR_NAME="github-actions[bot]" \
  GIT_AUTHOR_EMAIL="41898282+github-actions[bot]@users.noreply.github.com" \
  GIT_COMMITTER_NAME="github-actions[bot]" \
  GIT_COMMITTER_EMAIL="41898282+github-actions[bot]@users.noreply.github.com" \
  git -C "$peer_dir" commit -q -m "release: v1.2.3"
git -C "$peer_dir" push -q -f origin "HEAD:refs/heads/release/v1.2.3"

reset_work_to_main
run_guard \
  --branch "release/v1.2.3" \
  --expected-subject "release: v1.2.3" \
  --allowed-path gos.sh \
  --allowed-path CHANGELOG.md
assert_status 1 "$guard_status" "orphan root commit refused" "$guard_stderr"
pass "merge and orphan commits on remote branch are refused"

# 10. Empty workflow commit -> refused.
git -C "$peer_dir" fetch -q origin main
git -C "$peer_dir" checkout -q -B "release/v1.2.3" origin/main
GIT_AUTHOR_NAME="github-actions[bot]" \
  GIT_AUTHOR_EMAIL="41898282+github-actions[bot]@users.noreply.github.com" \
  GIT_COMMITTER_NAME="github-actions[bot]" \
  GIT_COMMITTER_EMAIL="41898282+github-actions[bot]@users.noreply.github.com" \
  git -C "$peer_dir" commit -q --allow-empty -m "release: v1.2.3"
git -C "$peer_dir" push -q -f origin "HEAD:refs/heads/release/v1.2.3"

reset_work_to_main
run_guard \
  --branch "release/v1.2.3" \
  --expected-subject "release: v1.2.3" \
  --allowed-path gos.sh \
  --allowed-path CHANGELOG.md
assert_status 1 "$guard_status" "empty workflow commit refused" "$guard_stderr"
pass "empty workflow commit is refused"

# 11. Unexpected path (ASCII and non-ASCII) refused; allowed non-ASCII path proves core.quotePath=false.
git -C "$peer_dir" fetch -q origin main
git -C "$peer_dir" checkout -q -B "release/v1.2.3" origin/main
printf 'unexpected\n' >>"${peer_dir}/README.md"
git -C "$peer_dir" add README.md
push_bot_commit "$peer_dir" "release/v1.2.3" "41898282+github-actions[bot]@users.noreply.github.com" "release: v1.2.3" >/dev/null

reset_work_to_main
run_guard \
  --branch "release/v1.2.3" \
  --expected-subject "release: v1.2.3" \
  --allowed-path gos.sh \
  --allowed-path CHANGELOG.md
assert_status 1 "$guard_status" "unexpected ASCII path refused" "$guard_stderr"

non_ascii_path="notas-ß.txt"
git -C "$peer_dir" fetch -q origin main
git -C "$peer_dir" checkout -q -B "release/v1.2.3" origin/main
printf 'utf8 path\n' >"${peer_dir}/${non_ascii_path}"
git -C "$peer_dir" add "$non_ascii_path"
non_ascii_sha="$(push_bot_commit "$peer_dir" "release/v1.2.3" "41898282+github-actions[bot]@users.noreply.github.com" "release: v1.2.3")"

reset_work_to_main
run_guard \
  --branch "release/v1.2.3" \
  --expected-subject "release: v1.2.3" \
  --allowed-path gos.sh
assert_status 1 "$guard_status" "unexpected non-ASCII path refused" "$guard_stderr"

run_guard \
  --branch "release/v1.2.3" \
  --expected-subject "release: v1.2.3" \
  --allowed-path "$non_ascii_path"
assert_status 0 "$guard_status" "allowed non-ASCII path accepted (core.quotePath=false)" "$guard_stderr"
[ "$guard_stdout" = "$non_ascii_sha" ] \
  || fail "expected non-ASCII SHA ${non_ascii_sha}, got '${guard_stdout}'"
pass "unexpected paths are refused and core.quotePath=false preserves non-ASCII paths"

# 12. Wrong commit subject -> refused.
git -C "$peer_dir" fetch -q origin main
git -C "$peer_dir" checkout -q -B "release/v1.2.3" origin/main
printf 'GOS_VERSION="1.2.3"\n' >"${peer_dir}/gos.sh"
git -C "$peer_dir" add gos.sh
push_bot_commit "$peer_dir" "release/v1.2.3" "41898282+github-actions[bot]@users.noreply.github.com" "release: v9.9.9" >/dev/null

reset_work_to_main
run_guard \
  --branch "release/v1.2.3" \
  --expected-subject "release: v1.2.3" \
  --allowed-path gos.sh
assert_status 1 "$guard_status" "wrong commit subject refused" "$guard_stderr"
pass "wrong commit subject is refused"

# 13. TOCTOU protection: concurrent push between guard and --force-with-lease push is rejected.
git -C "$peer_dir" fetch -q origin main
git -C "$peer_dir" checkout -q -B "release/v1.2.3" origin/main
printf 'GOS_VERSION="1.2.3"\n' >"${peer_dir}/gos.sh"
git -C "$peer_dir" add gos.sh
inspected_sha="$(push_bot_commit "$peer_dir" "release/v1.2.3" "41898282+github-actions[bot]@users.noreply.github.com" "release: v1.2.3")"

reset_work_to_main
run_guard \
  --branch "release/v1.2.3" \
  --expected-subject "release: v1.2.3" \
  --allowed-path gos.sh
assert_status 0 "$guard_status" "pre-race guard inspection" "$guard_stderr"
[ "$guard_stdout" = "$inspected_sha" ] \
  || fail "expected pre-race SHA ${inspected_sha}, got '${guard_stdout}'"

# Another contributor pushes a manual commit before the workflow pushes.
printf '# Changelog\n\n## [1.2.3] - 2026-12-22\n\n- Concurrent edit.\n' >"${peer_dir}/CHANGELOG.md"
git -C "$peer_dir" add CHANGELOG.md
git -C "$peer_dir" commit -q -m "docs: concurrent manual edit"
git -C "$peer_dir" push -q origin "HEAD:refs/heads/release/v1.2.3"
concurrent_sha="$(git -C "$peer_dir" rev-parse HEAD)"

printf 'GOS_VERSION="1.2.3"\n# rerun\n' >"${work_dir}/gos.sh"
git -C "$work_dir" checkout -q -B "release/v1.2.3"
git -C "$work_dir" add gos.sh
GIT_AUTHOR_NAME="github-actions[bot]" \
  GIT_AUTHOR_EMAIL="41898282+github-actions[bot]@users.noreply.github.com" \
  GIT_COMMITTER_NAME="github-actions[bot]" \
  GIT_COMMITTER_EMAIL="41898282+github-actions[bot]@users.noreply.github.com" \
  git -C "$work_dir" commit -q -m "release: v1.2.3"

toctou_status=0
git -C "$work_dir" push -q \
  --force-with-lease="refs/heads/release/v1.2.3:${guard_stdout}" \
  origin "HEAD:refs/heads/release/v1.2.3" 2>/dev/null || toctou_status=$?
assert_nonzero_status "$toctou_status" "force-with-lease rejects concurrent remote push" ""

remote_tip="$(git -C "$remote_dir" rev-parse refs/heads/release/v1.2.3)"
[ "$remote_tip" = "$concurrent_sha" ] \
  || fail "remote branch must retain concurrent commit ${concurrent_sha}, got ${remote_tip}"
pass "force-with-lease blocks TOCTOU overwrites when a concurrent commit lands"

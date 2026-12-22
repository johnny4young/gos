#!/usr/bin/env bash
set -euo pipefail
# gos-suite: skip-os=windows

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/lib.bash
. "${repo_root}/tests/lib.bash"
script="${repo_root}/scripts/validate-release-tag.bash"

tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT

stub_bin="${tmp_dir}/bin"
mkdir -p "$stub_bin"

# Stub gh so every case passes raw PR JSON through the script's real jq filter
# and validates the exact gh pr list arguments.
cat >"${stub_bin}/gh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
if [ -n "${GH_STUB_ARGS_LOG:-}" ]; then
  printf '%s\n' "$*" >"$GH_STUB_ARGS_LOG"
fi
if [ "${GH_STUB_EXIT:-0}" -ne 0 ]; then
  printf '%s\n' "${GH_STUB_STDERR:-gh stub error}" >&2
  exit "${GH_STUB_EXIT}"
fi
if [ -n "${GH_STUB_STDOUT_FILE:-}" ]; then
  cat "$GH_STUB_STDOUT_FILE"
else
  printf '%s\n' "${GH_STUB_STDOUT:-[]}"
fi
STUB
chmod +x "${stub_bin}/gh"

init_repo() {
  local dir="$1"
  mkdir -p "$dir"
  git -C "$dir" init -q -b main
  git -C "$dir" config user.name "Test User"
  git -C "$dir" config user.email "test@example.com"
  cat >"${dir}/gos.sh" <<'EOF'
#!/usr/bin/env bash
GOS_VERSION="1.0.0"
EOF
  cat >"${dir}/CHANGELOG.md" <<'EOF'
# Changelog

## [Unreleased]

- Initial work.

## [1.0.0] - 2026-01-01

- Initial release.
EOF
  git -C "$dir" add gos.sh CHANGELOG.md
  git -C "$dir" commit -q -m "chore: initial commit"
}

write_release_files() {
  local dir="$1" version="$2" extra_changelog_kb="${3:-0}"
  cat >"${dir}/gos.sh" <<EOF
#!/usr/bin/env bash
GOS_VERSION="${version}"
EOF
  cat >"${dir}/CHANGELOG.md" <<EOF
# Changelog

## [Unreleased]

## [${version}] - 2026-12-22

- Release ${version}.

## [1.0.0] - 2026-01-01

- Initial release.
EOF
  if [ "$extra_changelog_kb" -gt 0 ]; then
    awk -v kb="$extra_changelog_kb" 'BEGIN {
      line = "- Padding entry to exceed the 64 KiB pipe buffer and catch any SIGPIPE regression in changelog validation."
      target = kb * 1024
      written = 0
      while (written < target) {
        print line
        written += length(line) + 1
      }
    }' >>"${dir}/CHANGELOG.md"
  fi
}

run_validator() {
  local repo="$1" json_file="$2" tag="$3" version="$4"
  shift 4
  local gh_exit="${GH_STUB_EXIT:-0}"
  local gh_stderr="${GH_STUB_STDERR:-}"
  local args_log="${tmp_dir}/gh-args.log"
  rm -f "$args_log"
  set +e
  output="$(
    cd "$repo" || exit 1
    export PATH="${stub_bin}:${PATH}"
    export GH_STUB_STDOUT_FILE="$json_file"
    export GH_STUB_EXIT="$gh_exit"
    export GH_STUB_STDERR="$gh_stderr"
    export GH_STUB_ARGS_LOG="$args_log"
    bash "$script" "$tag" "$version" "$@" 2>&1
  )"
  status=$?
  set -e
  gh_args="$(cat "$args_log" 2>/dev/null || true)"
}

# Usage and help checks.
set +e
output="$(bash "$script" --help 2>&1)"
status=$?
set -e
assert_status 0 "$status" "help flag exits 0" "$output"
assert_contains "$output" "Usage:" "help prints usage"

set +e
output="$(bash "$script" v1.2.3 2>&1)"
status=$?
set -e
assert_status 2 "$status" "missing version exits 2" "$output"

set +e
output="$(bash "$script" --bogus v1.2.3 1.2.3 2>&1)"
status=$?
set -e
assert_status 2 "$status" "unknown flag exits 2" "$output"
pass "argument validation and help"

# 1. Exact match via merge commit, filtering out an earlier merged PR and a
# newer cross-repo fork PR in raw gh JSON.
repo_merge="${tmp_dir}/repo-merge"
init_repo "$repo_merge"
pre_release_sha="$(git -C "$repo_merge" rev-parse HEAD)"
git -C "$repo_merge" checkout -q -b release/v1.2.3
write_release_files "$repo_merge" "1.2.3"
git -C "$repo_merge" add gos.sh CHANGELOG.md
git -C "$repo_merge" commit -q -m "release: v1.2.3"
git -C "$repo_merge" checkout -q main
git -C "$repo_merge" merge -q --no-ff release/v1.2.3 -m "Merge pull request #42 from johnny4young/release/v1.2.3"
merge_sha="$(git -C "$repo_merge" rev-parse HEAD)"
git -C "$repo_merge" update-ref refs/remotes/origin/main "$merge_sha"
git -C "$repo_merge" tag v1.2.3 "$merge_sha"

json_merge="${tmp_dir}/merge.json"
cat >"$json_merge" <<EOF
[
  {"number": 40, "mergeCommit": {"oid": "${pre_release_sha}"}, "isCrossRepository": false, "mergedAt": "2026-12-20T10:00:00Z"},
  {"number": 42, "mergeCommit": {"oid": "${merge_sha}"}, "isCrossRepository": false, "mergedAt": "2026-12-22T10:00:00Z"},
  {"number": 99, "mergeCommit": {"oid": "${pre_release_sha}"}, "isCrossRepository": true, "mergedAt": "2026-12-23T10:00:00Z"}
]
EOF

run_validator "$repo_merge" "$json_merge" "v1.2.3" "1.2.3"
assert_status 0 "$status" "merge commit exact match" "$output"
assert_contains "$output" "PR #42" "merge commit output names release PR"
assert_contains "$gh_args" "pr list --state merged --base main --head release/v1.2.3 --json number,mergeCommit,isCrossRepository,mergedAt" "gh pr list args"
pass "exact match via merge commit with fork/earlier PR filtering"

# 2. Exact match via squash commit.
repo_squash="${tmp_dir}/repo-squash"
init_repo "$repo_squash"
write_release_files "$repo_squash" "1.2.3"
git -C "$repo_squash" add gos.sh CHANGELOG.md
git -C "$repo_squash" commit -q -m "release: v1.2.3 (#43)"
squash_sha="$(git -C "$repo_squash" rev-parse HEAD)"
git -C "$repo_squash" update-ref refs/remotes/origin/main "$squash_sha"
git -C "$repo_squash" tag v1.2.3 "$squash_sha"

json_squash="${tmp_dir}/squash.json"
cat >"$json_squash" <<EOF
[{"number": 43, "mergeCommit": {"oid": "${squash_sha}"}, "isCrossRepository": false, "mergedAt": "2026-12-22T11:00:00Z"}]
EOF

run_validator "$repo_squash" "$json_squash" "v1.2.3" "1.2.3"
assert_status 0 "$status" "squash commit exact match" "$output"
assert_contains "$output" "PR #43" "squash commit output names release PR"
pass "exact match via squash commit"

# 3. Exact match via rebase commit.
repo_rebase="${tmp_dir}/repo-rebase"
init_repo "$repo_rebase"
printf '# note\n' >>"${repo_rebase}/gos.sh"
git -C "$repo_rebase" add gos.sh
git -C "$repo_rebase" commit -q -m "chore: prep"
write_release_files "$repo_rebase" "1.2.3"
git -C "$repo_rebase" add gos.sh CHANGELOG.md
git -C "$repo_rebase" commit -q -m "release: v1.2.3"
rebase_sha="$(git -C "$repo_rebase" rev-parse HEAD)"
git -C "$repo_rebase" update-ref refs/remotes/origin/main "$rebase_sha"
git -C "$repo_rebase" tag v1.2.3 "$rebase_sha"

json_rebase="${tmp_dir}/rebase.json"
cat >"$json_rebase" <<EOF
[{"number": 44, "mergeCommit": {"oid": "${rebase_sha}"}, "isCrossRepository": false, "mergedAt": "2026-12-22T12:00:00Z"}]
EOF

run_validator "$repo_rebase" "$json_rebase" "v1.2.3" "1.2.3"
assert_status 0 "$status" "rebase commit exact match" "$output"
assert_contains "$output" "PR #44" "rebase commit output names release PR"
pass "exact match via rebase commit"

# 4. gh pr list API/auth failure must surface stderr and not claim no PR found.
GH_STUB_EXIT=1 GH_STUB_STDERR="HTTP 401: Bad credentials" \
  run_validator "$repo_merge" "$json_merge" "v1.2.3" "1.2.3"
assert_nonzero_status "$status" "gh API failure exits non-zero" "$output"
assert_contains "$output" "HTTP 401: Bad credentials" "gh API failure surfaces stderr"
assert_not_contains "$output" "No merged release PR found" "gh API failure must not misreport missing PR"
pass "gh API failure surfaces stderr cleanly"

# 5. Missing merged release PR, fork-only PR, and null mergeCommit PR all fail.
json_empty="${tmp_dir}/empty.json"
printf '[]\n' >"$json_empty"
run_validator "$repo_merge" "$json_empty" "v1.2.3" "1.2.3"
assert_nonzero_status "$status" "missing release PR fails" "$output"
assert_contains "$output" "No merged release PR found for release/v1.2.3" "missing release PR message"

json_fork_only="${tmp_dir}/fork-only.json"
cat >"$json_fork_only" <<EOF
[{"number": 50, "mergeCommit": {"oid": "${merge_sha}"}, "isCrossRepository": true, "mergedAt": "2026-12-22T12:00:00Z"}]
EOF
run_validator "$repo_merge" "$json_fork_only" "v1.2.3" "1.2.3"
assert_nonzero_status "$status" "fork-only PR fails" "$output"
assert_contains "$output" "No merged release PR found for release/v1.2.3" "fork-only PR rejected"

json_null_merge="${tmp_dir}/null-merge.json"
cat >"$json_null_merge" <<'EOF'
[{"number": 51, "mergeCommit": null, "isCrossRepository": false, "mergedAt": "2026-12-22T12:00:00Z"}]
EOF
run_validator "$repo_merge" "$json_null_merge" "v1.2.3" "1.2.3"
assert_nonzero_status "$status" "null mergeCommit fails" "$output"
assert_contains "$output" "No merged release PR found for release/v1.2.3" "null mergeCommit rejected"
pass "missing, fork-only, and null-mergeCommit release PRs rejected"

# 6. Tag pointing at a commit off origin/main fails.
git -C "$repo_merge" checkout -q -b side-branch "$merge_sha"
printf '# side\n' >>"${repo_merge}/README.md"
git -C "$repo_merge" add README.md
git -C "$repo_merge" commit -q -m "chore: side branch commit"
side_sha="$(git -C "$repo_merge" rev-parse HEAD)"
git -C "$repo_merge" tag -f v1.2.3 "$side_sha" >/dev/null
git -C "$repo_merge" checkout -q main

run_validator "$repo_merge" "$json_merge" "v1.2.3" "1.2.3"
assert_nonzero_status "$status" "commit off origin/main fails" "$output"
assert_contains "$output" "reachable from" "off-main error explains ancestry"
pass "commit off origin/main rejected"

# Prepare a post-release fix commit on main with >64 KiB CHANGELOG.md to test
# SIGPIPE immunity and all recovery cases.
write_release_files "$repo_merge" "1.2.3" 96
printf '# post-release fix\n' >>"${repo_merge}/gos.sh"
git -C "$repo_merge" add gos.sh CHANGELOG.md
git -C "$repo_merge" commit -q -m "fix: post-release fix before tagging"
fix_sha="$(git -C "$repo_merge" rev-parse HEAD)"
git -C "$repo_merge" update-ref refs/remotes/origin/main "$fix_sha"

expected_retag="git push origin :refs/tags/v1.2.3 && git tag -f v1.2.3 ${merge_sha} && git push origin v1.2.3"
expected_recovery="git push origin :refs/tags/v1.2.3 && git tag -a -f v1.2.3 ${fix_sha} -m \"Release v1.2.3\" -m \"Release-Recovery: ${merge_sha}\" && git push origin v1.2.3"

# 7. Later commit with lightweight tag fails and prints BOTH commands.
git -C "$repo_merge" tag -f v1.2.3 "$fix_sha" >/dev/null
run_validator "$repo_merge" "$json_merge" "v1.2.3" "1.2.3"
assert_nonzero_status "$status" "later commit lightweight tag fails" "$output"
assert_contains "$output" "$expected_retag" "lightweight tag prints merge-commit retag fix"
assert_contains "$output" "$expected_recovery" "lightweight tag prints recovery retag fix"
pass "later commit with lightweight tag fails with both fix commands"

# 8. Later commit with annotated tag lacking Release-Recovery fails.
git -C "$repo_merge" tag -a -f v1.2.3 "$fix_sha" -m "Release v1.2.3" >/dev/null
run_validator "$repo_merge" "$json_merge" "v1.2.3" "1.2.3"
assert_nonzero_status "$status" "annotated tag missing trailer fails" "$output"
assert_contains "$output" "$expected_retag" "missing trailer prints merge-commit retag fix"
assert_contains "$output" "$expected_recovery" "missing trailer prints recovery retag fix"

# 9. Malformed Release-Recovery trailers fail cleanly.
for bad_trailer in \
  "Release-Recovery: not-a-sha" \
  "  Release-Recovery: ${merge_sha}" \
  "Release-Recovery:${merge_sha}" \
  "Release-Recovery: deadbe" \
  "Release-Recovery: ${merge_sha} extra"; do
  git -C "$repo_merge" tag -a -f v1.2.3 "$fix_sha" -m "Release v1.2.3" -m "$bad_trailer" >/dev/null
  run_validator "$repo_merge" "$json_merge" "v1.2.3" "1.2.3"
  assert_nonzero_status "$status" "malformed trailer (${bad_trailer}) fails" "$output"
  assert_contains "$output" "$expected_recovery" "malformed trailer still offers recovery command"
done

# 10. Duplicate / conflicting Release-Recovery lines fail cleanly.
git -C "$repo_merge" tag -a -f v1.2.3 "$fix_sha" -m "Release v1.2.3" \
  -m "Release-Recovery: ${merge_sha}" \
  -m "Release-Recovery: ${merge_sha}" >/dev/null
run_validator "$repo_merge" "$json_merge" "v1.2.3" "1.2.3"
assert_nonzero_status "$status" "duplicate valid trailers fail" "$output"

git -C "$repo_merge" tag -a -f v1.2.3 "$fix_sha" -m "Release v1.2.3" \
  -m "Release-Recovery: ${merge_sha}" \
  -m "Release-Recovery: bogus" >/dev/null
run_validator "$repo_merge" "$json_merge" "v1.2.3" "1.2.3"
assert_nonzero_status "$status" "mixed valid and invalid trailers fail" "$output"

# 11. Wrong SHA and non-existent SHA fail cleanly (never raw git exit 128).
git -C "$repo_merge" tag -a -f v1.2.3 "$fix_sha" -m "Release v1.2.3" -m "Release-Recovery: ${pre_release_sha}" >/dev/null
run_validator "$repo_merge" "$json_merge" "v1.2.3" "1.2.3"
assert_status 1 "$status" "wrong trailer SHA fails cleanly with exit 1" "$output"

git -C "$repo_merge" tag -a -f v1.2.3 "$fix_sha" -m "Release v1.2.3" -m "Release-Recovery: deadbeefdeadbeefdeadbeefdeadbeefdeadbeef" >/dev/null
run_validator "$repo_merge" "$json_merge" "v1.2.3" "1.2.3"
assert_status 1 "$status" "non-existent trailer SHA fails cleanly with exit 1" "$output"
pass "missing, malformed, duplicate, wrong, and non-existent trailers fail cleanly"

# 12. Documented recovery path passes (full SHA, short SHA, CRLF, >64 KiB CHANGELOG.md).
git -C "$repo_merge" tag -a -f v1.2.3 "$fix_sha" -m "Release v1.2.3" -m "Release-Recovery: ${merge_sha}" >/dev/null
run_validator "$repo_merge" "$json_merge" "v1.2.3" "1.2.3"
assert_status 0 "$status" "valid full-SHA recovery tag passes" "$output"
assert_contains "$output" "PR #42" "recovery confirmation cites PR number"

short_merge_sha="${merge_sha:0:12}"
git -C "$repo_merge" tag -a -f v1.2.3 "$fix_sha" -m "Release v1.2.3" -m "Release-Recovery: ${short_merge_sha}" >/dev/null
run_validator "$repo_merge" "$json_merge" "v1.2.3" "1.2.3"
assert_status 0 "$status" "valid short-SHA recovery tag passes" "$output"

crlf_msg="${tmp_dir}/crlf-tag-msg.txt"
printf 'Release v1.2.3\r\n\r\nRelease-Recovery: %s\r\n' "$merge_sha" >"$crlf_msg"
git -C "$repo_merge" tag -a -f v1.2.3 "$fix_sha" --cleanup=verbatim -F "$crlf_msg" >/dev/null
run_validator "$repo_merge" "$json_merge" "v1.2.3" "1.2.3"
assert_status 0 "$status" "valid CRLF recovery tag passes" "$output"
pass "documented recovery path passes (full SHA, short SHA, CRLF, >64 KiB changelog)"

# 13. Earlier commit (pre-release-PR) fails even with valid Release-Recovery
# trailer and omits the Release-Recovery hint.
git -C "$repo_merge" tag -a -f v1.2.3 "$pre_release_sha" -m "Release v1.2.3" -m "Release-Recovery: ${merge_sha}" >/dev/null
run_validator "$repo_merge" "$json_merge" "v1.2.3" "1.2.3"
assert_nonzero_status "$status" "earlier commit fails even with recovery trailer" "$output"
assert_contains "$output" "$expected_retag" "earlier commit prints merge-commit retag fix"
assert_not_contains "$output" "Release-Recovery:" "earlier commit omits recovery command"
pass "earlier commit rejected without suggesting recovery command"

# 14. Recovery tag where gos.sh bumped past VERSION fails cleanly and omits
# Release-Recovery command.
repo_bumped="${tmp_dir}/repo-bumped"
cp -R "$repo_merge" "$repo_bumped"
write_release_files "$repo_bumped" "1.2.4"
git -C "$repo_bumped" add gos.sh CHANGELOG.md
git -C "$repo_bumped" commit -q -m "release: v1.2.4"
bumped_sha="$(git -C "$repo_bumped" rev-parse HEAD)"
git -C "$repo_bumped" update-ref refs/remotes/origin/main "$bumped_sha"
git -C "$repo_bumped" tag -a -f v1.2.3 "$bumped_sha" -m "Release v1.2.3" -m "Release-Recovery: ${merge_sha}" >/dev/null

run_validator "$repo_bumped" "$json_merge" "v1.2.3" "1.2.3"
assert_nonzero_status "$status" "bumped gos.sh version fails recovery" "$output"
assert_contains "$output" "$expected_retag" "bumped gos.sh prints merge-commit retag fix"
assert_not_contains "$output" "Release-Recovery:" "bumped gos.sh omits recovery command"

# 15. Recovery tag where CHANGELOG.md lacks ## [1.2.3] - fails cleanly and omits
# Release-Recovery command.
repo_no_changelog="${tmp_dir}/repo-no-changelog"
cp -R "$repo_merge" "$repo_no_changelog"
cat >"${repo_no_changelog}/CHANGELOG.md" <<'EOF'
# Changelog

## [Unreleased]

## [1.0.0] - 2026-01-01

- Initial release.
EOF
git -C "$repo_no_changelog" add CHANGELOG.md
git -C "$repo_no_changelog" commit -q -m "docs: drop release heading"
no_cl_sha="$(git -C "$repo_no_changelog" rev-parse HEAD)"
git -C "$repo_no_changelog" update-ref refs/remotes/origin/main "$no_cl_sha"
git -C "$repo_no_changelog" tag -a -f v1.2.3 "$no_cl_sha" -m "Release v1.2.3" -m "Release-Recovery: ${merge_sha}" >/dev/null

run_validator "$repo_no_changelog" "$json_merge" "v1.2.3" "1.2.3"
assert_nonzero_status "$status" "missing changelog heading fails recovery" "$output"
assert_contains "$output" "$expected_retag" "missing changelog heading prints merge-commit retag fix"
assert_not_contains "$output" "Release-Recovery:" "missing changelog heading omits recovery command"
pass "version/changelog parity failures omit recovery command"

# 16. Custom --origin-main ref override works.
git -C "$repo_merge" update-ref refs/heads/custom-main "$merge_sha"
git -C "$repo_merge" tag -f v1.2.3 "$merge_sha" >/dev/null
run_validator "$repo_merge" "$json_merge" "v1.2.3" "1.2.3" --origin-main refs/heads/custom-main
assert_status 0 "$status" "custom --origin-main ref succeeds" "$output"
pass "custom --origin-main ref override works"

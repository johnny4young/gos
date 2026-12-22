#!/usr/bin/env bash
# Fails unless a release tag points at its release PR's merge commit, or at a
# later commit on main that the annotated tag confirms with a trailer.
set -euo pipefail

if [ "$#" -ne 1 ] || [ -z "$1" ]; then
  printf 'Usage: %s <tag>\n' "${0##*/}" >&2
  exit 2
fi
tag="$1"

tag_commit="$(git rev-parse --verify "refs/tags/${tag}^{commit}")"
if ! git merge-base --is-ancestor "$tag_commit" origin/main; then
  printf '::error::Release tag %s does not point at a commit reachable from main\n' "$tag" >&2
  exit 1
fi

# --head also matches forks that reuse the branch name.
release_commit="$(gh pr list --head "release/${tag}" --base main --state merged --json mergeCommit,isCrossRepository --jq 'map(select(.isCrossRepository | not))[0].mergeCommit.oid // empty')"
if [ -z "$release_commit" ]; then
  printf '::error::No merged release/%s pull request found; merge it before tagging\n' "$tag" >&2
  exit 1
fi

if [ "$tag_commit" = "$release_commit" ]; then
  exit 0
fi

# cat-file rejects lightweight tags, so a commit message cannot confirm one.
if git merge-base --is-ancestor "$release_commit" "$tag_commit" \
  && git cat-file tag "refs/tags/${tag}" 2>/dev/null | grep -Fx "Release-Recovery: ${release_commit}" >/dev/null; then
  # awk reads to the end: exiting early would break the pipe under pipefail.
  unreleased="$(git show "${tag_commit}:CHANGELOG.md" | awk '
    /^## \[/ { inside = ($0 == "## [Unreleased]"); found = found || inside }
    inside && /^- / { notes = 1 }
    END { print (!found ? "missing" : (notes ? "notes" : "empty")) }
  ')" || unreleased="missing"
  case "$unreleased" in
    empty) ;;
    notes)
      printf '::error::CHANGELOG.md at %s has notes under [Unreleased]; move them to the [%s] section and tag that commit\n' "$tag_commit" "${tag#v}" >&2
      exit 1
      ;;
    *)
      printf '::error::CHANGELOG.md at %s has no [Unreleased] section to check\n' "$tag_commit" >&2
      exit 1
      ;;
  esac
  printf 'Release tag %s is a confirmed recovery of %s\n' "$tag" "$release_commit"
  exit 0
fi

printf '::error::Release tag %s points at %s, not at the release PR merge commit %s\n' "$tag" "$tag_commit" "$release_commit" >&2
printf 'Retag it: git push origin :refs/tags/%s && git tag -f %s %s && git push origin %s\n' "$tag" "$tag" "$release_commit" "$tag" >&2
printf 'To ship a fix merged after the release PR, see Recovery Notes in RELEASING.md.\n' >&2
exit 1

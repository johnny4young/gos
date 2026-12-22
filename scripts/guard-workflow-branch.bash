#!/usr/bin/env bash
# Prints the tip of a branch the release workflow is about to replace, or nothing
# if it does not exist. Fails if the branch has commits the workflow did not
# create, unless ALLOW_OVERWRITE is "true". Needs the full history of main.
set -euo pipefail

if [ "$#" -ne 1 ] || [ -z "$1" ]; then
  printf 'Usage: %s <branch>\n' "${0##*/}" >&2
  exit 2
fi
branch="$1"

remote_ref="$(git ls-remote origin "refs/heads/${branch}")"
if [ -z "$remote_ref" ]; then
  exit 0
fi
git fetch --quiet --no-tags origin "refs/heads/${branch}"
tip="$(git rev-parse FETCH_HEAD)"

# The committer, not the author: amending a workflow commit keeps its author.
manual_commits="$(git log --format='%cn%x09%h %s' "origin/main..${tip}" \
  | awk -F '\t' '$1 != "github-actions[bot]" { print $2 }')"

if [ -n "$manual_commits" ] && [ "${ALLOW_OVERWRITE:-}" != "true" ]; then
  printf '::error::%s has commits this workflow did not create:\n%s\n' "$branch" "$manual_commits" >&2
  printf 'Save what you need, then delete the branch and rerun: git push origin --delete %s\n' "$branch" >&2
  # Only the jobs that offer the input set the variable.
  if [ -n "${ALLOW_OVERWRITE:-}" ]; then
    printf 'To discard them and keep the pull request, rerun with overwrite_release_branch.\n' >&2
  fi
  exit 1
fi
printf '%s\n' "$tip"

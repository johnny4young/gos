#!/usr/bin/env bash
# Prints the tip of a branch the release workflow is about to replace, or nothing
# if it does not exist. Fails if the branch has commits the workflow did not
# create, unless ALLOW_OVERWRITE is "true".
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
# In a shallow clone, origin/main..branch would list main's own commits too.
# Tags stay out: tests/packaging.bash accepts an older AUR version when it sees them.
if [ "$(git rev-parse --is-shallow-repository)" = "true" ]; then
  git fetch --quiet --no-tags --unshallow origin main
fi
git fetch --quiet --no-tags origin "refs/heads/${branch}"
tip="$(git rev-parse FETCH_HEAD)"

# The committer, not the author: amending a workflow commit keeps its author.
manual_commits="$(git log --format='%cn%x09%h %s' "origin/main..${tip}" \
  | awk -F '\t' '$1 != "github-actions[bot]" { print $2 }')"

if [ -n "$manual_commits" ] && [ "${ALLOW_OVERWRITE:-}" = "true" ]; then
  printf '::warning::Discarding these commits from %s:\n%s\n' "$branch" "$manual_commits" >&2
elif [ -n "$manual_commits" ]; then
  printf '::error::%s has commits that this workflow did not create and this run does not see on main:\n%s\n' "$branch" "$manual_commits" >&2
  # Only the job that offers the input sets the variable. Re-running that job
  # keeps its old main and inputs, so it needs a new run.
  if [ -n "${ALLOW_OVERWRITE:-}" ]; then
    printf 'Save what you need, then start a new Release run from main with overwrite_release_branch selected.\n' >&2
  else
    printf 'Save what you need, then delete the branch and rerun: git push origin --delete %s\n' "$branch" >&2
  fi
  exit 1
fi
printf '%s\n' "$tip"

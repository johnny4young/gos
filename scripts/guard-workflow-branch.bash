#!/usr/bin/env bash
# Inspects a workflow-owned remote branch before overwriting it and prints the
# inspected commit SHA (or nothing if absent) for --force-with-lease.
set -euo pipefail

usage() {
  cat <<EOF
Usage: ${0##*/} --branch <branch> --expected-subject <subject> --allowed-path <path> [--allowed-path <path> ...] [--allow-overwrite] [--remote <origin>] [--base-ref <origin/main>]
EOF
}

branch=""
expected_subject=""
allowed_paths=()
allow_overwrite=0
remote="origin"
base_ref=""

while [ "$#" -gt 0 ]; do
  case "$1" in
    --branch)
      [ "$#" -ge 2 ] && [ -n "$2" ] || {
        usage >&2
        exit 2
      }
      branch="$2"
      shift 2
      ;;
    --expected-subject)
      [ "$#" -ge 2 ] && [ -n "$2" ] || {
        usage >&2
        exit 2
      }
      expected_subject="$2"
      shift 2
      ;;
    --allowed-path)
      [ "$#" -ge 2 ] && [ -n "$2" ] || {
        usage >&2
        exit 2
      }
      allowed_paths+=("$2")
      shift 2
      ;;
    --allow-overwrite)
      allow_overwrite=1
      shift
      ;;
    --remote)
      [ "$#" -ge 2 ] && [ -n "$2" ] || {
        usage >&2
        exit 2
      }
      remote="$2"
      shift 2
      ;;
    --base-ref)
      [ "$#" -ge 2 ] && [ -n "$2" ] || {
        usage >&2
        exit 2
      }
      base_ref="$2"
      shift 2
      ;;
    --help | -h)
      usage
      exit 0
      ;;
    *)
      usage >&2
      exit 2
      ;;
  esac
done

if [ -z "$branch" ] || [ -z "$expected_subject" ] || [ "${#allowed_paths[@]}" -eq 0 ]; then
  usage >&2
  exit 2
fi

if [ -z "$base_ref" ]; then
  base_ref="${remote}/main"
fi

is_bot_email() {
  case "$1" in
    "41898282+github-actions[bot]@users.noreply.github.com" | "github-actions[bot]@users.noreply.github.com")
      return 0
      ;;
    *)
      return 1
      ;;
  esac
}

is_allowed_path() {
  local candidate="$1" allowed
  for allowed in "${allowed_paths[@]}"; do
    if [ "$candidate" = "$allowed" ]; then
      return 0
    fi
  done
  return 1
}

paths_file=""
trap 'rm -f "${paths_file:-}"' EXIT

is_workflow_commit() {
  local commit_sha="$1"
  local parents_line _commit parent_one parent_two
  local author_name author_email committer_name committer_email subject
  local path_count=0 changed_path

  parents_line="$(git rev-list --parents -n 1 "$commit_sha")"
  IFS=' ' read -r _commit parent_one parent_two <<<"$parents_line"
  if [ -z "${parent_one:-}" ] || [ -n "${parent_two:-}" ]; then
    return 1
  fi

  author_name="$(git log -1 --format=%an "$commit_sha")"
  author_email="$(git log -1 --format=%ae "$commit_sha")"
  committer_name="$(git log -1 --format=%cn "$commit_sha")"
  committer_email="$(git log -1 --format=%ce "$commit_sha")"
  subject="$(git log -1 --format=%s "$commit_sha")"

  if [ "$author_name" != "github-actions[bot]" ] || [ "$committer_name" != "github-actions[bot]" ]; then
    return 1
  fi
  if ! is_bot_email "$author_email" || ! is_bot_email "$committer_email"; then
    return 1
  fi
  if [ "$subject" != "$expected_subject" ]; then
    return 1
  fi

  paths_file="$(mktemp)"
  git -c core.quotePath=false diff-tree --no-commit-id --name-only -r --root -z "$commit_sha" >"$paths_file"
  while IFS= read -r -d '' changed_path; do
    path_count=$((path_count + 1))
    if ! is_allowed_path "$changed_path"; then
      return 1
    fi
  done <"$paths_file"

  [ "$path_count" -ge 1 ]
}

remote_ref="refs/heads/${branch}"
ls_remote_out="$(git ls-remote --heads "$remote" "$remote_ref")"
matched_ref="$(printf '%s\n' "$ls_remote_out" | awk -v target="$remote_ref" '$2 == target { found = $1 } END { print found }')"

# Absent branch: empty stdout lets the caller push with an empty lease for create-only.
if [ -z "$matched_ref" ]; then
  exit 0
fi

# Fetch by ref rather than ls-remote's SHA so FETCH_HEAD is the exact inspected lease.
git fetch --quiet --no-tags "$remote" "$remote_ref" >/dev/null
remote_sha="$(git rev-parse --verify FETCH_HEAD)"

if ! git rev-parse --verify --quiet "${base_ref}^{commit}" >/dev/null; then
  printf '::error::Base ref %s is not available locally; fetch full history before running the branch guard.\n' "$base_ref" >&2
  exit 1
fi

commits_raw="$(git rev-list "${base_ref}..${remote_sha}")"
if [ -z "$commits_raw" ]; then
  printf '%s\n' "$remote_sha"
  exit 0
fi

commit_count=0
single_commit=""
while IFS= read -r line; do
  [ -n "$line" ] || continue
  commit_count=$((commit_count + 1))
  if [ "$commit_count" -eq 1 ]; then
    single_commit="$line"
  fi
done <<<"$commits_raw"

if [ "$commit_count" -eq 1 ] && is_workflow_commit "$single_commit"; then
  printf '%s\n' "$remote_sha"
  exit 0
fi

commit_summary="$(git log --oneline "${base_ref}..${remote_sha}")"
if [ "$allow_overwrite" -eq 1 ]; then
  printf '::warning::Overwriting non-workflow commits on %s (%s) because overwrite was explicitly requested:\n%s\n' \
    "$branch" "$remote_sha" "$commit_summary" >&2
  printf '%s\n' "$remote_sha"
  exit 0
fi

printf '::error::Refusing to overwrite %s: remote branch (%s) contains commits not created by this workflow:\n%s\n' \
  "$branch" "$remote_sha" "$commit_summary" >&2
case "$branch" in
  release/*)
    printf 'Preserve any manual commits on %s, then delete the remote branch (git push %s --delete %s) or rerun the Release workflow with overwrite_release_branch enabled.\n' \
      "$branch" "$remote" "$branch" >&2
    ;;
  *)
    printf 'Preserve any manual commits on %s, then delete the remote branch (git push %s --delete %s) and rerun the job, or update the PR branch manually.\n' \
      "$branch" "$remote" "$branch" >&2
    ;;
esac
exit 1

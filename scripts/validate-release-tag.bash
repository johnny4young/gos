#!/usr/bin/env bash
set -euo pipefail

usage() {
  printf 'Usage: %s [--origin-main <ref>] <tag> <version>\n' "${0##*/}"
}

origin_main="origin/main"
tag=""
version=""

while [ "$#" -gt 0 ]; do
  case "$1" in
    --origin-main)
      [ "$#" -ge 2 ] && [ -n "$2" ] || {
        usage >&2
        exit 2
      }
      origin_main="$2"
      shift 2
      ;;
    --help | -h)
      usage
      exit 0
      ;;
    --)
      shift
      while [ "$#" -gt 0 ]; do
        if [ -z "$tag" ]; then
          tag="$1"
        elif [ -z "$version" ]; then
          version="$1"
        else
          usage >&2
          exit 2
        fi
        shift
      done
      ;;
    -*)
      usage >&2
      exit 2
      ;;
    *)
      if [ -z "$tag" ]; then
        tag="$1"
      elif [ -z "$version" ]; then
        version="$1"
      else
        usage >&2
        exit 2
      fi
      shift
      ;;
  esac
done

if [ -z "$tag" ] || [ -z "$version" ]; then
  usage >&2
  exit 2
fi

if ! tag_commit="$(git rev-parse --verify --quiet "refs/tags/${tag}^{commit}")"; then
  printf '::error::Release tag %s does not resolve to a commit\n' "$tag" >&2
  exit 1
fi

if ! git rev-parse --verify --quiet "${origin_main}^{commit}" >/dev/null; then
  printf '::error::Base ref %s does not resolve to a commit\n' "$origin_main" >&2
  exit 1
fi

if ! git merge-base --is-ancestor "$tag_commit" "$origin_main"; then
  printf '::error::Release tag %s does not point at a commit reachable from %s\n' "$tag" "$origin_main" >&2
  exit 1
fi

# Capture raw JSON without masking gh exit codes so API/auth errors fail loudly.
pr_json="$(gh pr list --state merged --base main --head "release/${tag}" --json number,mergeCommit,isCrossRepository,mergedAt)"

pr_match="$(printf '%s\n' "$pr_json" | jq -r 'map(select((.isCrossRepository | not) and (.mergeCommit.oid != null) and (.mergeCommit.oid != ""))) | sort_by(.mergedAt) | last | if . == null then "" else "\(.number)\t\(.mergeCommit.oid)" end')"

if [ -z "$pr_match" ]; then
  printf '::error::No merged release PR found for release/%s targeting main; run the Release workflow first and merge its PR before tagging.\n' "$tag" >&2
  exit 1
fi

IFS=$'\t' read -r release_pr_number release_merge_commit <<<"$pr_match"

if [ "$tag_commit" = "$release_merge_commit" ]; then
  printf 'Verified release tag %s points at the merge commit of PR #%s (%s).\n' \
    "$tag" "$release_pr_number" "$release_merge_commit"
  exit 0
fi

recovery_descendant=0
if git merge-base --is-ancestor "$release_merge_commit" "$tag_commit" 2>/dev/null; then
  recovery_descendant=1
fi

recovery_version_ok=0
gos_blob="$(git show "${tag_commit}:gos.sh" 2>/dev/null || true)"
version_count="$(printf '%s\n' "$gos_blob" | grep -Fxc -- "GOS_VERSION=\"${version}\"" || true)"
if [ "${version_count:-0}" -eq 1 ]; then
  recovery_version_ok=1
fi

recovery_changelog_ok=0
changelog_blob="$(git show "${tag_commit}:CHANGELOG.md" 2>/dev/null || true)"
# Drain stdin without -q so a large CHANGELOG.md cannot trigger SIGPIPE under pipefail.
if printf '%s\n' "$changelog_blob" | grep -F -- "## [${version}] - " >/dev/null; then
  recovery_changelog_ok=1
fi

recovery_eligible=0
if [ "$recovery_descendant" -eq 1 ] && [ "$recovery_version_ok" -eq 1 ] && [ "$recovery_changelog_ok" -eq 1 ]; then
  recovery_eligible=1
fi

if [ "$recovery_eligible" -eq 1 ]; then
  tag_type="$(git cat-file -t "refs/tags/${tag}" 2>/dev/null || true)"
  if [ "$tag_type" = "tag" ]; then
    trailer_info="$(git for-each-ref --format='%(contents)' "refs/tags/${tag}" | tr -d '\r' | awk '
      /^Release-Recovery:/ {
        total++
        rest = substr($0, 18)
        if (rest ~ /^[[:space:]]+[0-9a-fA-F]+[[:space:]]*$/) {
          gsub(/^[[:space:]]+|[[:space:]]+$/, "", rest)
          if (length(rest) >= 7 && length(rest) <= 40) {
            valid++
            sha = rest
          }
        }
      }
      END {
        printf "%d\t%d\t%s\n", total + 0, valid + 0, sha
      }
    ')"
    IFS=$'\t' read -r recovery_total recovery_valid recovery_sha <<<"$trailer_info"
    if [ "$recovery_total" -eq 1 ] && [ "$recovery_valid" -eq 1 ] && [ -n "$recovery_sha" ]; then
      resolved_recovery="$(git rev-parse --verify --quiet "${recovery_sha}^{commit}" || true)"
      if [ -n "$resolved_recovery" ] && [ "$resolved_recovery" = "$release_merge_commit" ]; then
        printf 'Verified recovery release tag %s at %s (confirms PR #%s merge commit %s).\n' \
          "$tag" "$tag_commit" "$release_pr_number" "$release_merge_commit"
        exit 0
      fi
    fi
  fi
fi

printf '::error::Release tag %s points at %s, not the merge commit of PR #%s (%s).\n' \
  "$tag" "$tag_commit" "$release_pr_number" "$release_merge_commit" >&2
printf 'To retag the release PR merge commit:\n' >&2
printf '  git push origin :refs/tags/%s && git tag -f %s %s && git push origin %s\n' \
  "$tag" "$tag" "$release_merge_commit" "$tag" >&2

if [ "$recovery_eligible" -eq 1 ]; then
  printf 'If %s is an intentional post-merge recovery commit, push an annotated tag confirming the release PR merge commit:\n' "$tag_commit" >&2
  printf '  git push origin :refs/tags/%s && git tag -a -f %s %s -m "Release %s" -m "Release-Recovery: %s" && git push origin %s\n' \
    "$tag" "$tag" "$tag_commit" "$tag" "$release_merge_commit" "$tag" >&2
fi

exit 1

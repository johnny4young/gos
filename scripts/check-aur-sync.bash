#!/usr/bin/env bash
set -euo pipefail

# Check whether packaging/aur/PKGBUILD has caught up with a published stable
# GitHub release for GOS_VERSION. Intended for the non-required AUR Sync CI job.
#
# Usage: scripts/check-aur-sync.bash [--repo <owner/repo>] [--dir <path>]

usage() {
  echo "Usage: scripts/check-aur-sync.bash [--repo <owner/repo>] [--dir <path>]"
}

repo="${GITHUB_REPOSITORY:-}"
target_dir="."

while [ "$#" -gt 0 ]; do
  case "$1" in
    --repo)
      [ "$#" -ge 2 ] && [ -n "$2" ] || {
        usage >&2
        exit 2
      }
      repo="$2"
      shift 2
      ;;
    --dir)
      [ "$#" -ge 2 ] && [ -n "$2" ] || {
        usage >&2
        exit 2
      }
      target_dir="$2"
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

gos_sh="${target_dir}/gos.sh"
pkgbuild="${target_dir}/packaging/aur/PKGBUILD"

if [ ! -f "$gos_sh" ]; then
  printf '::error::Missing %s\n' "$gos_sh" >&2
  exit 1
fi
if [ ! -f "$pkgbuild" ]; then
  printf '::error::Missing %s\n' "$pkgbuild" >&2
  exit 1
fi

gos_version="$(sed -n 's/^GOS_VERSION="\([^"]*\)"$/\1/p' "$gos_sh")"
pkgver="$(sed -n 's/^pkgver=//p' "$pkgbuild")"
if [ -z "$gos_version" ]; then
  printf '::error::Could not read GOS_VERSION from %s\n' "$gos_sh" >&2
  exit 1
fi
if [ -z "$pkgver" ]; then
  printf '::error::Could not read pkgver from %s\n' "$pkgbuild" >&2
  exit 1
fi

if [ "$pkgver" = "$gos_version" ]; then
  printf 'AUR PKGBUILD pkgver (%s) matches GOS_VERSION (%s).\n' "$pkgver" "$gos_version"
  exit 0
fi

case "$gos_version" in
  *-*)
    printf 'GOS_VERSION (%s) is a pre-release; AUR tracks stable releases only.\n' "$gos_version"
    exit 0
    ;;
esac

if [ -z "$repo" ]; then
  printf '::error::Missing GitHub repository (--repo or GITHUB_REPOSITORY)\n' >&2
  exit 1
fi

tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT

raw_out="${tmp_dir}/gh.stdout"
err_out="${tmp_dir}/gh.stderr"
clean_out="${tmp_dir}/gh.clean"
body_file="${tmp_dir}/gh.body"
jq_err_file="${tmp_dir}/jq.stderr"

set +e
gh api -i "repos/${repo}/releases/tags/v${gos_version}" >"$raw_out" 2>"$err_out"
gh_status=$?
set -e

tr -d '\r' <"$raw_out" >"$clean_out"
# Parse the HTTP status only from the header block before the first blank line.
http_status="$(awk '!in_body && /^$/ { in_body = 1; next } !in_body && /^HTTP\/[0-9.]+[[:space:]]+[0-9]{3}/ { code = $2 } END { print code }' "$clean_out")"

if [ "$http_status" = "404" ]; then
  printf 'No published GitHub release for v%s yet; AUR sync not due.\n' "$gos_version"
  exit 0
fi

if [ "$gh_status" -ne 0 ] || [ "$http_status" != "200" ]; then
  printf '::error::Failed to query GitHub release for v%s (HTTP %s)\n' "$gos_version" "${http_status:-none}" >&2
  if [ -s "$err_out" ]; then
    cat "$err_out" >&2
  fi
  exit 1
fi

awk 'in_body { print } !in_body && /^$/ { in_body = 1 }' "$clean_out" >"$body_file"

set +e
release_state="$(jq -r 'if ((.draft | type) == "boolean") and ((.prerelease | type) == "boolean") then (if (.draft == false and .prerelease == false) then "published" else "non-published" end) else error("unexpected release payload") end' "$body_file" 2>"$jq_err_file")"
jq_status=$?
set -e

case "${jq_status}:${release_state}" in
  0:published)
    printf '::error::Published GitHub release v%s exists, but packaging/aur/PKGBUILD is still at %s; merge chore/aur-v%s or run scripts/update-aur.bash %s\n' \
      "$gos_version" "$pkgver" "$gos_version" "$gos_version" >&2
    exit 1
    ;;
  0:non-published)
    printf 'GitHub release v%s is a draft or pre-release; AUR sync not due.\n' "$gos_version"
    exit 0
    ;;
  *)
    printf '::error::Invalid GitHub release payload for v%s\n' "$gos_version" >&2
    if [ -s "$jq_err_file" ]; then
      cat "$jq_err_file" >&2
    fi
    exit 1
    ;;
esac

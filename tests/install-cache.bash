#!/usr/bin/env bash
set -euo pipefail
# gos-suite: skip-os=windows
# The archive cache: reuse, resumable partials and their promotion, corrupt
# and unwritable caches.

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/lib.bash
. "${repo_root}/tests/lib.bash"
script="${repo_root}/gos.sh"
# shellcheck source=tests/lib-features.bash
. "${repo_root}/tests/lib-features.bash"

case_dir="${test_root}/cache"
run_gos "$case_dir" bash "$script" install 1.21.6
[ "$status" -eq 0 ] || fail "initial cache install failed: ${output}"
[ ! -e "${case_dir}/go.gos-lock" ] || fail "install left the gos lock behind"
rm -rf "${case_dir}/go"
# Portable inode reader: GNU stat uses -c, BSD/macOS stat uses -f.
cache_inode() { stat -c '%i' "$1" 2>/dev/null || stat -f '%i' "$1"; }
cached_archive="${case_dir}/cache/go1.21.6.darwin-arm64.tar.gz"
cached_inode_before="$(cache_inode "$cached_archive")"
GOS_TEST_DOWNLOAD_MODE="fail-archives" run_gos "$case_dir" bash "$script" install 1.21.6
[ "$status" -eq 0 ] || fail "cached install failed: ${output}"
assert_contains "$output" "Using cached go1.21.6.darwin-arm64.tar.gz." "cache reuse"
# Snapshotting leaves the original cache entry untouched.
[ -f "$cached_archive" ] || fail "cache reuse must leave the cached archive in place"
[ "$(cache_inode "$cached_archive")" = "$cached_inode_before" ] || fail "cache reuse must not rewrite the cached archive"
pass "install reuses verified cached archives without rewriting them"

# An interrupted archive download leaves a .partial that a retry
# resumes instead of restarting.
case_dir="${test_root}/resume"
resume_partial="${case_dir}/cache/go1.21.6.darwin-arm64.tar.gz.partial"
resume_cached="${case_dir}/cache/go1.21.6.darwin-arm64.tar.gz"
GOS_TEST_DOWNLOAD_MODE="truncate-once" run_gos "$case_dir" bash "$script" install 1.21.6
[ "$status" -ne 0 ] || fail "a truncated download should fail"
assert_contains "$output" "the partial was kept" "interrupted download keeps the partial"
[ -f "$resume_partial" ] || fail "an interrupted download must leave a .partial in the cache"
GOS_TEST_DOWNLOAD_MODE="truncate-once" run_gos "$case_dir" bash "$script" install 1.21.6
[ "$status" -eq 0 ] || fail "resumed install failed: ${output}"
assert_contains "$output" "Resuming download of go1.21.6" "second attempt resumes the partial"
[ ! -f "$resume_partial" ] || fail "a completed download must not leave a .partial behind"
[ -f "$resume_cached" ] || fail "the verified partial should be promoted to the cache"
pass "interrupted archive downloads resume instead of restarting"

# When atomic publication fails, the install still completes from its private
# snapshot and the completed partial is discarded so the
# next run does not "resume" a complete file forever.
case_dir="${test_root}/resume-promotion-impossible"
stuck_partial="${case_dir}/cache/go1.21.6.darwin-arm64.tar.gz.partial"
stuck_cached="${case_dir}/cache/go1.21.6.darwin-arm64.tar.gz"
GOS_TEST_MV_FAIL_DEST="$stuck_cached" run_gos "$case_dir" bash "$script" install 1.21.6
[ "$status" -eq 0 ] || fail "install must still complete when the cache cannot be written: ${output}"
assert_contains "$output" "could not write Go archive cache" "cache promotion impossible warning"
assert_contains "$output" "Done! go version go1.21.6" "cache promotion impossible still installs"
[ ! -f "$stuck_partial" ] || fail "an unpromotable completed partial must be discarded"
[ ! -f "$stuck_cached" ] || fail "no cache entry should exist when promotion failed"
pass "cache publication failure preserves installation and discards the completed partial"

# The completed partial must also be discarded when extraction or
# staged validation fails; otherwise the next run tries to resume a file that
# was already complete.
for extract_mode in fail invalid interrupt; do
  case_dir="${test_root}/resume-promotion-${extract_mode}"
  failed_partial="${case_dir}/cache/go1.21.6.darwin-arm64.tar.gz.partial"
  failed_cached="${case_dir}/cache/go1.21.6.darwin-arm64.tar.gz"
  GOS_TEST_MV_FAIL_DEST="$failed_cached" \
    GOS_TEST_EXTRACT_MODE="$extract_mode" \
    run_gos "$case_dir" bash "$script" install 1.21.6
  [ "$status" -ne 0 ] || fail "${extract_mode} after an unpromotable partial should fail"
  if [ "$extract_mode" = "interrupt" ]; then
    assert_status 143 "$status" "interrupted one-shot extraction" "$output"
  fi
  [ ! -f "$failed_partial" ] || fail "${extract_mode} failure must discard the completed .partial"
done
pass "completed one-shot partials are discarded on extraction, validation, and interrupt failures"

# A resumed partial that still fails its checksum is discarded, not resumed
# forever (resume never rewrites earlier bytes).
case_dir="${test_root}/resume-corrupt"
mkdir -p "${case_dir}/cache"
# Seed a partial whose bytes hash wrong even after the resume appends more.
printf 'GOS-TEST-CORRUPT' >"${case_dir}/cache/go1.21.6.darwin-arm64.tar.gz.partial"
GOS_TEST_DOWNLOAD_MODE="truncate-once" run_gos "$case_dir" bash "$script" install 1.21.6
[ "$status" -ne 0 ] || fail "a resumed-but-corrupt download should fail its checksum"
assert_status 4 "$status" "checksum mismatch exit code" "$output"
assert_contains "$output" "checksum mismatch" "corrupt resume fails verification"
[ ! -f "${case_dir}/cache/go1.21.6.darwin-arm64.tar.gz.partial" ] || fail "a checksum-mismatched partial must be discarded"
pass "a corrupt resumable partial is discarded on a checksum mismatch"

case_dir="${test_root}/corrupted-cache"
run_gos "$case_dir" bash "$script" install 1.21.6
[ "$status" -eq 0 ] || fail "corrupted-cache setup install failed: ${output}"
rm -rf "${case_dir}/go"
printf 'GOS-TEST-CORRUPT\n' >"${case_dir}/cache/go1.21.6.darwin-arm64.tar.gz"
run_gos "$case_dir" bash "$script" install 1.21.6
[ "$status" -eq 0 ] || fail "install with corrupted cache failed: ${output}"
assert_contains "$output" "checksum mismatch; downloading a fresh archive." "corrupted cache warning"
assert_contains "$output" "Checksum verified." "corrupted cache re-download"
pass "corrupted cached archives are discarded and re-downloaded"

case_dir="${test_root}/cache-write-failure"
mkdir -p "$case_dir"
: >"${case_dir}/cache" # a file where the cache dir should go: mkdir -p fails
run_gos "$case_dir" bash "$script" install 1.21.6
[ "$status" -eq 0 ] || fail "install with unwritable cache failed: ${output}"
assert_contains "$output" "could not write Go archive cache" "cache write warning"
[ "$(<"${case_dir}/go/VERSION_MARKER")" = "new-1.21.6" ] || fail "install with unwritable cache did not complete"
pass "an unwritable cache warns but never blocks an install"

# Without checksum metadata the cache cannot be trusted, so it must not even
# be snapshotted: copying a ~70 MB archive only to reject it is wasted I/O.
case_dir="${test_root}/cache-no-metadata"
mkdir -p "${case_dir}/cache"
printf 'cached' >"${case_dir}/cache/go1.21.6.darwin-arm64.tar.gz"
cp_log="${case_dir}/cp.log"
cp "${fake_bin}/cp" "${test_root}/fake-cp"
cat >"${fake_bin}/cp" <<FAKE_CP
#!/usr/bin/env bash
printf '%s\\n' "\$*" >>"${cp_log}"
exec "${test_root}/fake-cp" "\$@"
FAKE_CP
chmod +x "${fake_bin}/cp"
GOS_TEST_PARSERS=none GOS_TEST_DOWNLOAD_MODE="fail-checksums" GOS_TEST_ALLOW_UNVERIFIED=1 run_gos "$case_dir" bash "$script" install 1.21.6
mv "${test_root}/fake-cp" "${fake_bin}/cp"
assert_status 0 "$status" "install without checksum metadata" "$output"
assert_contains "$output" "was not reused because checksum metadata is unavailable" "unverifiable cache warning"
! grep -Fq "${case_dir}/cache/go1.21.6.darwin-arm64.tar.gz " "$cp_log" 2>/dev/null || fail "an unverifiable cache entry must not be copied: $(cat "$cp_log")"
pass "an unverifiable cache entry is rejected before it is copied"

# Two concurrent installs with different GOS_INSTALL_DIR sharing GOS_CACHE_DIR
# must not race on the same .partial file: the second falls back to private
# staging and both succeed.
case_dir="${test_root}/concurrent-shared-cache"
mkdir -p "${case_dir}/cache" "${case_dir}/r1" "${case_dir}/r2" "${case_dir}/cbin"
cat >"${case_dir}/cbin/curl" <<CONC_CURL
#!/usr/bin/env bash
set -euo pipefail
out="" url=""
while [ "\$#" -gt 0 ]; do
  case "\$1" in
    -o) out="\$2"; shift 2 ;;
    --proto|--proto-redir|--connect-timeout|--max-time|--speed-limit|--speed-time|--retry|-C) shift 2 ;;
    --tlsv1.2|-fsSL|-fSL|--progress-bar|--compressed) shift ;;
    *) url="\$1"; shift ;;
  esac
done
case "\$url" in
  *.tar.gz)
    if [ "\$out" = "${case_dir}/cache/go1.21.6.darwin-arm64.tar.gz.partial" ]; then
      printf 'part1-' >>"\$out"
      : >"${case_dir}/dl.ready"
      for ((i = 0; i < 100; i++)); do
        [ -f "${case_dir}/dl.release" ] && break
        sleep 0.05
      done
      printf 'part2\n' >>"\$out"
    else
      : >"${case_dir}/private.used"
      printf 'private-archive\n' >"\$out"
    fi
    ;;
  *)
    exec "${fake_bin}/curl" "\$url"
    ;;
esac
CONC_CURL
chmod +x "${case_dir}/cbin/curl"
(
  GOS_TEST_INSTALL_DIR="${case_dir}/r1/go" GOS_TEST_CACHE_DIR="${case_dir}/cache" \
    run_gos "$case_dir/r1" env PATH="${case_dir}/cbin:${fake_bin}:${original_path}" \
    bash "$script" install 1.21.6
  printf '%s\n' "$output" >"${case_dir}/r1.out"
  exit "$status"
) &
p1=$!
for ((i = 0; i < 100; i++)); do
  [ -f "${case_dir}/dl.ready" ] && break
  sleep 0.05
done
[ -f "${case_dir}/dl.ready" ] || fail "first concurrent download never reached shared partial: $(cat "${case_dir}/r1.out" 2>/dev/null || true)"
GOS_TEST_INSTALL_DIR="${case_dir}/r2/go" GOS_TEST_CACHE_DIR="${case_dir}/cache" \
  run_gos "$case_dir/r2" env PATH="${case_dir}/cbin:${fake_bin}:${original_path}" \
  bash "$script" install 1.21.6
[ "$status" -eq 0 ] || fail "second concurrent install failed: ${output}"
[ -f "${case_dir}/private.used" ] || fail "second concurrent install did not fall back to private staging"
: >"${case_dir}/dl.release"
wait "$p1" || fail "first concurrent install failed: $(cat "${case_dir}/r1.out")"
[ ! -e "${case_dir}/cache/go1.21.6.darwin-arm64.tar.gz.partial.lock" ] || fail "concurrent download left .partial.lock behind"
[ -x "${case_dir}/r1/go/bin/go" ] && [ -x "${case_dir}/r2/go/bin/go" ] || fail "concurrent shared-cache installs missed a Go tree"
pass "concurrent installs sharing GOS_CACHE_DIR do not race on .partial"

# Prune cleans stale .partial.lock directories while leaving live held ones and
# their active .partial file untouched.
case_dir="${test_root}/prune-partial-lock"
mkdir -p "${case_dir}/cache/go1.21.6.darwin-arm64.tar.gz.partial.lock" \
  "${case_dir}/cache/go1.22.0.darwin-arm64.tar.gz.partial.lock"
printf '99999999\n' >"${case_dir}/cache/go1.21.6.darwin-arm64.tar.gz.partial.lock/pid"
printf '%s\n' "$$" >"${case_dir}/cache/go1.22.0.darwin-arm64.tar.gz.partial.lock/pid"
printf 'in-progress\n' >"${case_dir}/cache/go1.22.0.darwin-arm64.tar.gz.partial"
run_gos "$case_dir" bash "$script" prune
assert_status 0 "$status" "prune partial lock cleanup" "$output"
[ ! -d "${case_dir}/cache/go1.21.6.darwin-arm64.tar.gz.partial.lock" ] || fail "prune left stale .partial.lock behind"
[ -d "${case_dir}/cache/go1.22.0.darwin-arm64.tar.gz.partial.lock" ] || fail "prune removed a live held .partial.lock"
[ -f "${case_dir}/cache/go1.22.0.darwin-arm64.tar.gz.partial" ] || fail "prune removed an active .partial held by a live download"
rm -rf "${case_dir}/cache/go1.22.0.darwin-arm64.tar.gz.partial.lock"
pass "prune reclaims stale .partial.lock directories and preserves active partials"

# An install can start between the check of a .partial and its removal. curl then
# writes to a deleted file, so the install must not have been given that file.
for clean_command in prune self-uninstall; do
  case_dir="${test_root}/${clean_command}-during-install"
  partial="${case_dir}/cache/go1.21.6.darwin-arm64.tar.gz.partial"
  mkdir -p "${case_dir}/cache" "${case_dir}/bin" "${case_dir}/copy"
  # A copy, because self-uninstall removes the script it runs from.
  cp "$script" "${case_dir}/copy/gos"
  printf 'part1-' | tee "$partial" >"${case_dir}/cache/go1.22.0.darwin-arm64.tar.gz.partial"
  cat >"${case_dir}/bin/curl" <<'SLOW_CURL'
#!/usr/bin/env bash
out="" previous=""
for arg in "$@"; do
  [ "$previous" != -o ] || out="$arg"
  previous="$arg"
done
case "${!#}" in *.tar.gz) ;; *) exec "$GOS_TEST_FAKE_CURL" "$@" ;; esac
exec 3>>"$out"
: >"$GOS_TEST_CASE_DIR/download.started"
for ((i = 0; i < 200; i++)); do
  [ ! -e "$GOS_TEST_CASE_DIR/partial.removed" ] || break
  sleep 0.05
done
printf 'part2\n' >&3
SLOW_CURL
  cat >"${case_dir}/bin/rm" <<'RACY_RM'
#!/usr/bin/env bash
if [ "${!#}" = "$GOS_TEST_PARTIAL" ] && mkdir "$GOS_TEST_CASE_DIR/racing" 2>/dev/null; then
  {
    bash "$GOS_TEST_SCRIPT" install 1.21.6 >"$GOS_TEST_CASE_DIR/install.log" 2>&1
    echo "$?" >"$GOS_TEST_CASE_DIR/install.status"
  } &
  for ((i = 0; i < 200; i++)); do
    [ ! -e "$GOS_TEST_CASE_DIR/download.started" ] || break
    sleep 0.05
  done
  "$GOS_TEST_REAL_RM" "$@"
  : >"$GOS_TEST_CASE_DIR/partial.removed"
  wait
  exit 0
fi
exec "$GOS_TEST_REAL_RM" "$@"
RACY_RM
  chmod +x "${case_dir}/bin/curl" "${case_dir}/bin/rm"
  run_gos "$case_dir" env PATH="${case_dir}/bin:${fake_bin}:${original_path}" \
    GOS_TEST_CASE_DIR="$case_dir" GOS_TEST_PARTIAL="$partial" GOS_TEST_SCRIPT="$script" \
    GOS_TEST_FAKE_CURL="${fake_bin}/curl" GOS_TEST_REAL_RM="$(command -v rm)" \
    bash "${case_dir}/copy/gos" "$clean_command"
  assert_status 0 "$status" "${clean_command} while an install starts" "$output"
  [ -e "${case_dir}/download.started" ] || fail "no download started during ${clean_command}: $(cat "${case_dir}/install.log")"
  [ "$(<"${case_dir}/install.status")" = 0 ] \
    || fail "${clean_command} broke an install that had just started: $(cat "${case_dir}/install.log")"
  [ -z "$(find "${case_dir}/cache" -name '*.partial*')" ] || fail "${clean_command} left a .partial or its lock behind"
done
pass "prune and self-uninstall do not delete a .partial that an install just started to write"

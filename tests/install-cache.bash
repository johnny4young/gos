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

# Prune protects active/fresh .reclaim guards and foreign-host partial locks,
# while cleaning stale pid.<dead>, aged empty, and orphaned empty .reclaim dirs.
case_dir="${test_root}/prune-partial-reclaim"
mkdir -p "${case_dir}/cache"

# 1. Live pid.<pid> .reclaim beside stale .partial.lock + .partial: keep all three.
active_base="${case_dir}/cache/go1.21.1.darwin-arm64.tar.gz.partial"
mkdir -p "${active_base}.lock" "${active_base}.lock.reclaim"
printf '99999999\n' >"${active_base}.lock/pid"
printf '%s\n' "$$" >"${active_base}.lock.reclaim/pid.$$"
printf 'active-reclaim\n' >"$active_base"

# 2. Fresh empty .reclaim beside held .partial.lock + .partial: keep all three.
fresh_base="${case_dir}/cache/go1.21.2.darwin-arm64.tar.gz.partial"
mkdir -p "${fresh_base}.lock" "${fresh_base}.lock.reclaim"
printf '%s\n' "$$" >"${fresh_base}.lock/pid"
printf 'fresh-reclaim\n' >"$fresh_base"

# 3. Aged (>=60s) empty .reclaim beside stale .partial.lock + .partial: remove all three.
aged_base="${case_dir}/cache/go1.21.3.darwin-arm64.tar.gz.partial"
mkdir -p "${aged_base}.lock" "${aged_base}.lock.reclaim"
printf '99999999\n' >"${aged_base}.lock/pid"
printf 'aged-reclaim\n' >"$aged_base"
touch -t 202001010000 "${aged_base}.lock.reclaim"

# 4. Stale pid.<dead> .reclaim beside stale .partial.lock + .partial: remove all three.
stale_base="${case_dir}/cache/go1.21.4.darwin-arm64.tar.gz.partial"
mkdir -p "${stale_base}.lock" "${stale_base}.lock.reclaim"
printf '99999999\n' >"${stale_base}.lock/pid"
printf '99999998\n' >"${stale_base}.lock.reclaim/pid.99999998"
printf 'stale-reclaim\n' >"$stale_base"

# 5. Orphaned empty .reclaim (no sibling .partial.lock): remove immediately.
orphan_reclaim="${case_dir}/cache/go1.21.5.darwin-arm64.tar.gz.partial.lock.reclaim"
mkdir -p "$orphan_reclaim"

# 6. Foreign-host unknown .partial.lock + .partial: keep both.
foreign_base="${case_dir}/cache/go1.21.6.darwin-arm64.tar.gz.partial"
mkdir -p "${foreign_base}.lock"
printf '99999999\n' >"${foreign_base}.lock/pid"
printf 'other-host.example\n' >"${foreign_base}.lock/host"
printf 'foreign-partial\n' >"$foreign_base"

# 7. Multi-dead pid.<dead> .reclaim beside stale .partial.lock + .partial: remove all three.
multi_dead_base="${case_dir}/cache/go1.21.7.darwin-arm64.tar.gz.partial"
mkdir -p "${multi_dead_base}.lock" "${multi_dead_base}.lock.reclaim"
printf '99999999\n' >"${multi_dead_base}.lock/pid"
printf '99999997\n' >"${multi_dead_base}.lock.reclaim/pid.99999997"
printf '99999998\n' >"${multi_dead_base}.lock.reclaim/pid.99999998"
printf 'multi-dead-reclaim\n' >"$multi_dead_base"

# 8. Orphaned multi-dead pid.<dead> .reclaim (no sibling .partial.lock): remove in one pass.
orphan_multi_reclaim="${case_dir}/cache/go1.21.8.darwin-arm64.tar.gz.partial.lock.reclaim"
mkdir -p "$orphan_multi_reclaim"
printf '99999995\n' >"${orphan_multi_reclaim}/pid.99999995"
printf '99999996\n' >"${orphan_multi_reclaim}/pid.99999996"

run_gos "$case_dir" bash "$script" prune --dry-run
assert_status 0 "$status" "prune --dry-run with .reclaim guards" "$output"
assert_contains "$output" "Would remove 3 cached Go archive(s)" "prune --dry-run counts only removable partials"
[ -f "$aged_base" ] && [ -f "$stale_base" ] && [ -f "$multi_dead_base" ] && [ -d "$orphan_reclaim" ] && [ -d "$orphan_multi_reclaim" ] || fail "prune --dry-run modified cache entries"

run_gos "$case_dir" bash "$script" prune
assert_status 0 "$status" "prune with .reclaim guards" "$output"
assert_contains "$output" "Removed 3 cached Go archive(s)" "prune removes only removable partials"

[ -f "$active_base" ] && [ -d "${active_base}.lock" ] && [ -f "${active_base}.lock.reclaim/pid.$$" ] \
  || fail "prune disturbed active .reclaim guard or its sibling files"
[ -f "$fresh_base" ] && [ -d "${fresh_base}.lock" ] && [ -d "${fresh_base}.lock.reclaim" ] \
  || fail "prune disturbed fresh empty .reclaim guard or its sibling files"
[ ! -e "$aged_base" ] && [ ! -d "${aged_base}.lock" ] && [ ! -d "${aged_base}.lock.reclaim" ] \
  || fail "prune left aged empty .reclaim or its stale siblings behind"
[ ! -e "$stale_base" ] && [ ! -d "${stale_base}.lock" ] && [ ! -d "${stale_base}.lock.reclaim" ] \
  || fail "prune left stale pid.<dead> .reclaim or its stale siblings behind"
[ ! -e "$multi_dead_base" ] && [ ! -d "${multi_dead_base}.lock" ] && [ ! -d "${multi_dead_base}.lock.reclaim" ] \
  || fail "prune left multi-dead .reclaim or its stale siblings behind"
[ ! -d "$orphan_reclaim" ] || fail "prune left orphaned empty .reclaim behind"
[ ! -d "$orphan_multi_reclaim" ] || fail "prune left orphaned multi-dead .reclaim behind"
[ -f "$foreign_base" ] && [ -d "${foreign_base}.lock" ] \
  || fail "prune removed foreign-host .partial or .partial.lock"

rm -rf "${active_base}.lock" "${active_base}.lock.reclaim" \
  "${fresh_base}.lock" "${fresh_base}.lock.reclaim" \
  "${foreign_base}.lock"
pass "prune respects active/fresh .reclaim guards and foreign-host partial locks while cleaning stale/aged/orphaned ones"

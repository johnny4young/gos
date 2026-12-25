#!/usr/bin/env bash
set -euo pipefail
# gos-suite: skip-os=windows
# Real archives and digests exercise the bytes installed, not just fake output.

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/lib.bash
. "${repo_root}/tests/lib.bash"
script="${repo_root}/gos.sh"
# shellcheck source=tests/lib-features.bash
. "${repo_root}/tests/lib-features.bash"

real_tar=$(command -v tar)
real_shasum=$(command -v shasum)
pkg=go1.21.6.darwin-arm64.tar.gz
make_archive() {
  local archive="$1" marker="$2"
  mkdir -p "${test_root}/payload/go/bin"
  printf '#!/usr/bin/env bash\nprintf "go version go1.21.6 darwin/arm64\\n"\n' >"${test_root}/payload/go/bin/go"
  chmod +x "${test_root}/payload/go/bin/go"
  printf '%s\n' "$marker" >"${test_root}/payload/go/VERSION_MARKER"
  "$real_tar" -czf "$archive" -C "${test_root}/payload" go
}
make_archive "${test_root}/approved.tar.gz" approved
make_archive "${test_root}/replacement.tar.gz" replacement
digest=$("$real_shasum" -a 256 "${test_root}/approved.tar.gz" | cut -d' ' -f1)
rm "${fake_bin}/tar"
ln -s "$real_tar" "${fake_bin}/tar"
mv "${fake_bin}/curl" "${test_root}/original-curl"
cat >"${fake_bin}/curl" <<CURL
#!/usr/bin/env bash
set -euo pipefail
output=""
url=""
while [ "\$#" -gt 0 ]; do
  case "\$1" in
    -o) output="\$2"; shift 2 ;;
    *) url="\$1"; shift ;;
  esac
done
case "\$url" in
  *.tar.gz) "$real_cp" "\${GOS_TEST_ARCHIVE:-${test_root}/approved.tar.gz}" "\$output" ;;
  *) "${test_root}/original-curl" "\$url" | sed "s/expectedsha/\${GOS_TEST_DIGEST:-$digest}/g" ;;
esac
CURL
cat >"${fake_bin}/sha256sum" <<HASH
#!/usr/bin/env bash
set -euo pipefail
result=\$("$real_shasum" -a 256 "\$1")
if [ -n "\${GOS_TEST_SWAP_FILE:-}" ]; then
  "$real_cp" "${test_root}/replacement.tar.gz" "\$GOS_TEST_SWAP_FILE"
fi
printf '%s\\n' "\$result"
HASH
chmod +x "${fake_bin}/curl" "${fake_bin}/sha256sum"

for source in cache partial; do
  case_dir="${test_root}/replace-${source}"
  mkdir -p "${case_dir}/cache"
  swap="${case_dir}/cache/${pkg}.partial"
  if [ "$source" = cache ]; then
    swap="${case_dir}/cache/${pkg}"
    cp "${test_root}/approved.tar.gz" "$swap"
  fi
  GOS_TEST_SWAP_FILE="$swap" run_gos "$case_dir" bash "$script" install 1.21.6
  assert_status 0 "$status" "${source} replaced after hashing" "$output"
  [ "$(cat "${case_dir}/go/VERSION_MARKER")" = approved ] || fail "${source} replacement changed the installed bytes after checksum verification"
  if [ "$source" = partial ]; then
    [ "$("$real_shasum" -a 256 "${case_dir}/cache/${pkg}" | cut -d' ' -f1)" = "$digest" ] || fail "partial replacement changed the published cache bytes"
  fi
done
pass "cache and completed-download replacements cannot change verified installation bytes"

case_dir="${test_root}/cache-symlink"
mkdir -p "${case_dir}/cache"
printf preserved >"${case_dir}/unrelated"
ln -s "${case_dir}/unrelated" "${case_dir}/cache/${pkg}"
run_gos "$case_dir" bash "$script" install 1.21.6 --from-file "${test_root}/approved.tar.gz" --sha256 "$digest"
assert_status 0 "$status" "publish over a cache symlink" "$output"
[ "$(cat "${case_dir}/unrelated")" = preserved ] || fail "cache publication overwrote the symlink target"
[ ! -L "${case_dir}/cache/${pkg}" ] || fail "cache publication must replace the symlink itself"
pass "cache publication preserves an unrelated symlink target"

case_dir="${test_root}/cache-directory"
mkdir -p "${case_dir}/cache/${pkg}"
run_gos "$case_dir" bash "$script" install 1.21.6 --from-file "${test_root}/approved.tar.gz" --sha256 "$digest"
assert_status 0 "$status" "directory occupies cache entry" "$output"
assert_contains "$output" 'could not write Go archive cache' "cache directory warning"
[ -z "$(ls -A "${case_dir}/cache/${pkg}")" ] || fail "cache publication wrote inside the existing directory"
pass "an existing directory cannot redirect cache publication"

for kind in symlink directory; do
  case_dir="${test_root}/partial-${kind}"
  mkdir -p "${case_dir}/cache"
  partial="${case_dir}/cache/${pkg}.partial"
  if [ "$kind" = symlink ]; then
    printf preserved >"${case_dir}/unrelated"
    ln -s "${case_dir}/unrelated" "$partial"
  else
    mkdir "$partial"
  fi
  run_gos "$case_dir" bash "$script" install 1.21.6
  assert_status 0 "$status" "${kind} occupies partial path" "$output"
  if [ "$kind" = symlink ]; then
    [ "$(cat "${case_dir}/unrelated")" = preserved ] || fail "download overwrote a partial symlink target"
    [ -L "$partial" ] || fail "download removed a partial symlink it did not own"
  else
    [ -d "$partial" ] && [ -z "$(ls -A "$partial")" ] || fail "download modified the existing partial directory"
  fi
done
pass "non-regular partial paths are bypassed without mutation"

# Publication goes through mktemp (0600); entries must keep the umask mode so
# a cache shared between accounts stays readable.
case_dir="${test_root}/cache-mode"
(umask 022 && run_gos "$case_dir" bash "$script" install 1.21.6 --from-file "${test_root}/approved.tar.gz" --sha256 "$digest" \
  && [ "$status" -eq 0 ]) || fail "install for cache mode check failed"
# GNU stat uses -c, BSD/macOS stat uses -f.
mode=$(stat -c '%a' "${case_dir}/cache/${pkg}" 2>/dev/null || stat -f '%Lp' "${case_dir}/cache/${pkg}")
[ "$mode" = 644 ] || fail "cache publication must follow the umask, got mode ${mode}"
pass "published cache entries follow the umask instead of mktemp's 0600"

# An unreadable cache entry is a cache miss, not raw cp noise on stderr.
if [ "$(id -u)" != 0 ]; then
  case_dir="${test_root}/cache-unreadable"
  mkdir -p "${case_dir}/cache"
  cp "${test_root}/approved.tar.gz" "${case_dir}/cache/${pkg}"
  chmod 000 "${case_dir}/cache/${pkg}"
  run_gos "$case_dir" bash "$script" install 1.21.6
  chmod 644 "${case_dir}/cache/${pkg}"
  assert_status 0 "$status" "unreadable cache entry" "$output"
  assert_contains "$output" "could not be read; downloading a fresh archive" "unreadable cache warning"
  assert_not_contains "$output" "cp:" "unreadable cache cp noise"
  pass "an unreadable cache entry falls back to a download without cp noise"
else
  skip_assertion "unreadable cache entry case skipped: running as root (id -u == 0) can read mode 000 files"
fi

# A failed staging copy must leave an existing cache entry intact, and remove
# its incomplete private publication file. No download or mock digest involved.
case_dir="${test_root}/publication-failure"
mkdir -p "${case_dir}/cache"
printf preserved >"${case_dir}/cache/${pkg}"
cat >"${fake_bin}/cp" <<COPY
#!/usr/bin/env bash
set -euo pipefail
for destination in "\$@"; do :; done
case "\$destination" in
  "${case_dir}/cache/"*)
    printf truncated >"\$destination"
    exit 1
    ;;
esac
exec "$real_cp" "\$@"
COPY
run_gos "$case_dir" bash "$script" install 1.21.6 --from-file "${test_root}/approved.tar.gz" --sha256 "$digest"
assert_status 0 "$status" "cache staging copy failure" "$output"
assert_contains "$output" 'could not write Go archive cache' "cache staging failure warning"
[ "$(cat "${case_dir}/cache/${pkg}")" = preserved ] || fail "failed publication damaged the previous cache entry"
[ "$(cat "${case_dir}/go/VERSION_MARKER")" = approved ] || fail "cache staging failure prevented a verified install"
for leftover in "${case_dir}/cache/"*.partial*; do
  [ ! -e "$leftover" ] || fail "failed publication leaked ${leftover}"
done
pass "failed cache publication preserves the old entry, cleans staging, and completes the install"

# Untrappable termination can leave a publication temporary. The cache's
# existing prune contract must reclaim it as well as ordinary resumable files.
case_dir="${test_root}/publication-residue"
mkdir -p "${case_dir}/cache"
printf residue >"${case_dir}/cache/${pkg}.partial.abcdef"
printf resume >"${case_dir}/cache/${pkg}.partial"
printf keep >"${case_dir}/cache/unrelated"
run_gos "$case_dir" bash "$script" prune --json
assert_status 0 "$status" "prune publication residue" "$output"
assert_contains "$output" '"removed_archives":2' "prune counts publication and resumable files"
[ "$(ls -A "${case_dir}/cache")" = unrelated ] || fail "prune must remove publication residue and preserve unrelated files"
pass "prune reclaims abandoned publication files and preserves unrelated files"

# Pre-extraction archive inspection rejects path traversal, outside-go/ paths,
# and escaping symlinks before activating anything.
python3 - "$test_root" <<'PYTAR'
import io, os, tarfile, sys
root = sys.argv[1]

def make_tar(path, entries):
    with tarfile.open(path, "w:gz") as tf:
        for name, kind, data, *mode in entries:
            ti = tarfile.TarInfo(name)
            ti.mode = mode[0] if mode else 0o755
            if kind == "file":
                ti.size = len(data)
                tf.addfile(ti, io.BytesIO(data))
            elif kind == "dir":
                ti.type = tarfile.DIRTYPE
                tf.addfile(ti)
            elif kind == "symlink":
                ti.type = tarfile.SYMTYPE
                ti.linkname = data
                tf.addfile(ti)
            elif kind == "hardlink":
                ti.type = tarfile.LNKTYPE
                ti.linkname = data
                tf.addfile(ti)

make_tar(os.path.join(root, "evil-traversal.tar.gz"), [
    ("go/bin/go", "file", b"#!/bin/sh\necho go version go1.21.6 darwin/arm64\n"),
    ("../escape.txt", "file", b"evil"),
])
make_tar(os.path.join(root, "evil-outside.tar.gz"), [
    ("other/bin/go", "file", b"#!/bin/sh\necho hi\n"),
])
make_tar(os.path.join(root, "evil-symlink.tar.gz"), [
    ("go/bin/go", "file", b"#!/bin/sh\necho go version go1.21.6 darwin/arm64\n"),
    ("go/escape-link", "symlink", "../../outside"),
])
make_tar(os.path.join(root, "evil-hardlink.tar.gz"), [
    ("go/bin/go", "file", b"#!/bin/sh\necho go version go1.21.6 darwin/arm64\n"),
    ("go/hard-leak", "hardlink", "../../outside/secret"),
])
make_tar(os.path.join(root, "evil-root-symlink.tar.gz"), [
    ("go", "symlink", ".."),
])
make_tar(os.path.join(root, "evil-empty.tar.gz"), [])
good_go = ("go/bin/go", "file", b"#!/bin/sh\necho go version go1.21.6 darwin/arm64\n")
for name, entry in {
    "setuid": ("go/bin/gofmt", "file", b"x", 0o4755),
    "setgid": ("go/bin/gofmt", "file", b"x", 0o2755),
    "inert": ("go/VERSION", "file", b"x", 0o6644),
    "setgid-dir": ("go/pkg", "dir", None, 0o2755),
}.items():
    make_tar(os.path.join(root, "evil-special-" + name + ".tar.gz"), [good_go, entry])
make_tar(os.path.join(root, "plain-modes.tar.gz"), [
    good_go,
    ("go/src/Strings", "dir", None),
    ("go/src/Strings/README.S", "file", b"x", 0o644),
])
make_tar(os.path.join(root, "non-ascii.tar.gz"), [
    good_go,
    ("go/test/issue.dir/\u00defoo.go", "file", b"x", 0o644),
])
PYTAR
for evil_kind in evil-traversal evil-outside evil-symlink evil-hardlink evil-root-symlink evil-empty \
  evil-special-setuid evil-special-setgid evil-special-inert evil-special-setgid-dir; do
  evil_tar="${test_root}/${evil_kind}.tar.gz"
  evil_sha=$(sha256_file "$evil_tar")
  case_dir="${test_root}/${evil_kind}"
  GOS_TEST_SHA256_VALUE="$evil_sha" run_gos "$case_dir" bash "$script" install 1.21.6 --from-file "$evil_tar" --sha256 "$evil_sha"
  assert_status 4 "$status" "${evil_kind} rejected with exit 4" "$output"
  [ ! -e "${case_dir}/go" ] || fail "${evil_kind} must not activate an install"
  case "$evil_kind" in
    evil-special-setuid) assert_contains "$output" "go/bin/gofmt. If you built this archive, run 'chmod -R a-s go'" "${evil_kind} entry and remedy" ;;
  esac
  case "$evil_kind" in
    evil-special-*) assert_contains "$output" "setuid or setgid entry" "${evil_kind} reason" ;;
  esac
done
pass "archive pre-inspection rejects traversal, outside-go/ entries, hardlinks, root/escaping symlinks, setuid/setgid entries, and empty archives"

plain_sha=$(sha256_file "${test_root}/plain-modes.tar.gz")
case_dir="${test_root}/plain-modes"
GOS_TEST_SHA256_VALUE="$plain_sha" run_gos "$case_dir" bash "$script" install 1.21.6 --from-file "${test_root}/plain-modes.tar.gz" --sha256 "$plain_sha"
assert_status 0 "$status" "names containing s and S" "$output"
[ -f "${case_dir}/go/src/Strings/README.S" ] || fail "an archive with plain modes was not installed"
pass "archive pre-inspection reads special bits from the mode, not from entry names"

# Official archives have a non-ASCII name, which tar quotes in a C locale.
plain_sha=$(sha256_file "${test_root}/non-ascii.tar.gz")
case_dir="${test_root}/non-ascii"
LC_ALL=C GOS_TEST_SHA256_VALUE="$plain_sha" run_gos "$case_dir" bash "$script" install 1.21.6 --from-file "${test_root}/non-ascii.tar.gz" --sha256 "$plain_sha"
assert_status 0 "$status" "a non-ASCII name in a C locale" "$output"
[ -f "${case_dir}/go/test/issue.dir/"$'\303\236foo.go' ] || fail "the non-ASCII file was not installed"
for entry in 'go/x\\303y' 'go/..\\303' 'go/../\303' '\303/x'; do
  printf '%s\n' "$entry" >"${test_root}/listing"
  if bash -c '. "$1"; _gos_normalize_tar_listing "$2" && _gos_inspect_archive_entries_file label "$2"' \
    bash "$sourceable_script" "${test_root}/listing" >/dev/null 2>&1; then
    fail "listing accepted: ${entry}"
  fi
done
pass "a non-ASCII archive name installs in a C locale, and backslashes and traversal are still rejected"

# gos verify inspects the archive it downloads, even when its digest is official.
case_dir="${test_root}/verify-special"
run_gos "$case_dir" bash "$script" install 1.21.6
assert_status 0 "$status" "install before verify" "$output"
evil_tar="${test_root}/evil-special-setuid.tar.gz"
GOS_TEST_ARCHIVE="$evil_tar" GOS_TEST_DIGEST="$(sha256_file "$evil_tar")" run_gos "$case_dir" bash "$script" verify
assert_status 4 "$status" "verify with a setuid archive" "$output"
assert_contains "$output" "setuid or setgid entry" "verify with a setuid archive"
pass "verify rejects an official-digest archive with a setuid entry"

# BusyBox lists a hard link as a regular file (or a directory) with " -> ", and
# no tar quotes " -> " inside a name or a link target. The lines are real output.
inspect_listing() {
  printf '%s\n' "$1" >"${test_root}/listing"
  set +e
  output=$(bash -c '. "$1"; _gos_inspect_tar_verbose_file label "$2"' bash "$sourceable_script" "${test_root}/listing" 2>&1)
  status=$?
  set -e
}
for listing in \
  'hardlink|-rwxr-xr-x 0/0         0 1970-01-01 00:00:00 go/x -> /victim/su' \
  'hardlink|-rw-r--r-- 0/0         0 1970-01-01 00:00:00 go/x -> go/bin/go' \
  'hardlink|drwxr-xr-x 0/0         0 1970-01-01 00:00:00 go/x/ -> /victim/su' \
  'hardlink|-rwxr-xr-x  0 0      0           0 Dec 31  1969 go/x link to /victim/su' \
  'disallowed|hrwxr-xr-x 0/0               0 1970-01-01 00:00 go/x link to victim/su' \
  'ambiguous|lrwxrwxrwx 0/0         0 1970-01-01 00:00:00 go/s -> /victim/d -> x' \
  'ambiguous|lrwxrwxrwx 0/0         0 1970-01-01 00:00:00 go/s -> y -> bin/go' \
  'unreadable|lrwxrwxrwx 0/0         0 1970-01-01 00:00:00 go/s'; do
  inspect_listing "${listing#*|}"
  [ "$status" -ne 0 ] || fail "listing accepted: ${listing#*|}"
  assert_contains "$output" "${listing%%|*}" "reason for ${listing#*|}"
done
for listing in \
  '-rwxr-xr-x 0/0        49 1970-01-01 00:00:00 go/bin/go' \
  'drwxr-xr-x 0/0         0 1970-01-01 00:00:00 go/src/' \
  'lrwxrwxrwx 0/0         0 1970-01-01 00:00:00 go/s -> bin/go'; do
  inspect_listing "$listing"
  assert_status 0 "$status" "listing: ${listing}" "$output"
done
pass "archive pre-inspection rejects hard links and ambiguous symlinks in every tar's listing format"

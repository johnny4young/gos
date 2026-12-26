#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/lib.bash
. "${repo_root}/tests/lib.bash"
script="${repo_root}/gos.sh"
test_root="$(mktemp -d)"
real_tools_path="$PATH"

cleanup() {
  rm -rf "$test_root"
}
trap cleanup EXIT

link_tool() {
  local tool="$1" target
  target=$(PATH="$real_tools_path" command -v "$tool") || fail "missing required tool: ${tool}"
  if [ "$tool" = "bash" ]; then
    cat >"${case_bin}/${tool}" <<EOF
#!$target
exec "$target" "\$@"
EOF
  else
    cat >"${case_bin}/${tool}" <<EOF
#!/usr/bin/env bash
exec "$target" "\$@"
EOF
  fi
  chmod +x "${case_bin}/${tool}"
}

write_go_tree_script() {
  local path="$1"
  cat >"$path" <<'FAKE_EXTRACTOR'
#!/usr/bin/env bash
set -euo pipefail

dest="$1"
mkdir -p "${dest}/go/bin"
cat >"${dest}/go/bin/go" <<'FAKE_GO_BIN'
#!/usr/bin/env bash
echo "go version go1.21.6 windows/amd64"
FAKE_GO_BIN
chmod +x "${dest}/go/bin/go"
printf 'new\n' >"${dest}/go/VERSION_MARKER"
FAKE_EXTRACTOR
  chmod +x "$path"
}

write_common_fakes() {
  cat >"${case_bin}/uname" <<'FAKE_UNAME'
#!/usr/bin/env bash
set -euo pipefail

case "${1:-}" in
  -s) echo "MINGW64_NT-10.0" ;;
  -m) echo "x86_64" ;;
  *) echo "MINGW64_NT-10.0" ;;
esac
FAKE_UNAME

  cat >"${case_bin}/curl" <<'FAKE_CURL'
#!/usr/bin/env bash
set -euo pipefail

output=""
url=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o)
      output="$2"
      shift 2
      ;;
    --proto|--connect-timeout|--retry)
      shift 2
      ;;
    --tlsv1.2|-fsSL)
      shift
      ;;
    *)
      url="$1"
      shift
      ;;
  esac
done

case "$url" in
  'https://go.dev/dl/?mode=json'|'https://go.dev/dl/?mode=json&include=all')
    printf '[{"files":[{"filename":"go1.21.6.windows-amd64.zip","sha256":"expectedsha"}]}]\n'
    ;;
  https://go.dev/dl/go*)
    printf 'fake zip for %s\n' "$url" >"$output"
    ;;
  *)
    echo "unexpected curl URL: $url" >&2
    exit 1
    ;;
esac
FAKE_CURL

  cat >"${case_bin}/jq" <<'FAKE_JQ'
#!/usr/bin/env bash
set -euo pipefail

cat >/dev/null
printf 'expectedsha\n'
FAKE_JQ

  cat >"${case_bin}/sha256sum" <<'FAKE_SHA256SUM'
#!/usr/bin/env bash
set -euo pipefail

# One line per argument, like the real tool: gos verify hashes trees in bulk.
if [ "$#" -eq 0 ]; then
  cat >/dev/null
  printf 'expectedsha  -\n'
fi
for file in "$@"; do
  case "$file" in
    *.zip | *.partial) printf 'expectedsha  %s\n' "$file" ;;
    *) printf '%064x  %s\n' "$(cksum <"$file" | cut -d' ' -f1)" "$file" ;;
  esac
done
FAKE_SHA256SUM

  cat >"${case_bin}/go" <<'FAKE_GO'
#!/usr/bin/env bash
echo "go version go1.20.0 windows/amd64"
FAKE_GO

  write_go_tree_script "${case_bin}/write-go-tree"

  chmod +x "${case_bin}/uname" "${case_bin}/curl" "${case_bin}/jq" \
    "${case_bin}/sha256sum" "${case_bin}/go"

  # Wrap tools instead of symlinking them: symlinks may execute from the fake
  # bin directory, which can break DLL discovery on Windows.
  for tool in bash dirname basename grep sed tr wc head mktemp rm chmod mv cp cut cat mkdir find sort awk xargs paste cksum; do
    link_tool "$tool"
  done
}

write_unzip_fake() {
  cat >"${case_bin}/unzip" <<'FAKE_UNZIP'
#!/usr/bin/env bash
set -euo pipefail

if [ "${1:-}" = "-Z1" ]; then
  printf 'go/\ngo/bin/go.exe\n'
  exit 0
elif [ "${1:-}" = "-Z" ]; then
  printf -- '-rwxr-xr-x  2.0 unx        2 b- stor 26-Nov-29 00:51 go/bin/go.exe\n'
  exit 0
fi

dest=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    -d)
      dest="$2"
      shift 2
      ;;
    *)
      shift
      ;;
  esac
done

printf 'unzip\n' >>"$GOS_TEST_EXTRACT_LOG"
write-go-tree "$dest"
FAKE_UNZIP
  chmod +x "${case_bin}/unzip"
}

write_tar_fake() {
  cat >"${case_bin}/tar" <<'FAKE_TAR'
#!/usr/bin/env bash
set -euo pipefail

case "${1:-}" in
  -tv*)
    printf 'drwxr-xr-x 0 0 0 0 Jan 1 2025 go/\n-rwxr-xr-x 0 0 0 0 Jan 1 2025 go/bin/go.exe\n'
    exit 0
    ;;
  -t*)
    printf 'go/\ngo/bin/go.exe\n'
    exit 0
    ;;
esac

dest=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    -C)
      dest="$2"
      shift 2
      ;;
    *)
      shift
      ;;
  esac
done

printf 'tar\n' >>"$GOS_TEST_EXTRACT_LOG"
write-go-tree "$dest"
FAKE_TAR
  chmod +x "${case_bin}/tar"
}

write_powershell_fakes() {
  cat >"${case_bin}/cygpath" <<'FAKE_CYGPATH'
#!/usr/bin/env bash
set -euo pipefail

if { [ "${1:-}" != "-w" ] && [ "${1:-}" != "-u" ]; } || [ "$#" -ne 2 ]; then
  echo "unexpected cygpath args: $*" >&2
  exit 1
fi

printf 'cygpath %s\n' "$2" >>"$GOS_TEST_CYGPATH_LOG"
printf '%s\n' "$2"
FAKE_CYGPATH

  cat >"${case_bin}/powershell.exe" <<'FAKE_POWERSHELL'
#!/usr/bin/env bash
set -euo pipefail

: "${GOS_PS_ARCHIVE:?missing GOS_PS_ARCHIVE}"
: "${GOS_PS_DESTINATION:?missing GOS_PS_DESTINATION}"

{
  printf 'powershell\n'
  printf 'archive=%s\n' "$GOS_PS_ARCHIVE"
  printf 'destination=%s\n' "$GOS_PS_DESTINATION"
  printf 'args'
  printf ' <%s>' "$@"
  printf '\n'
} >>"$GOS_TEST_EXTRACT_LOG"

case " $* " in
  *"$GOS_PS_ARCHIVE"*|*"$GOS_PS_DESTINATION"*)
    echo "PowerShell command received interpolated path values" >&2
    exit 1
    ;;
esac

case " $* " in
  *"-LiteralPath"*'$env:GOS_PS_ARCHIVE'*"-DestinationPath"*'$env:GOS_PS_DESTINATION'*"-Force"*) ;;
  *)
    echo "PowerShell command did not use LiteralPath environment variables" >&2
    exit 1
    ;;
esac

write-go-tree "$GOS_PS_DESTINATION"
FAKE_POWERSHELL

  chmod +x "${case_bin}/cygpath" "${case_bin}/powershell.exe"
}

write_broken_unzip_fake() {
  cat >"${case_bin}/unzip" <<'FAKE_UNZIP'
#!/usr/bin/env bash
printf 'unzip-list\n' >>"$GOS_TEST_EXTRACT_LOG"
echo "  End-of-central-directory signature not found." >&2
exit 9
FAKE_UNZIP
  chmod +x "${case_bin}/unzip"
}

# GNU tar, as Git for Windows ships it: it cannot read zip archives.
write_gnu_tar_fake() {
  cat >"${case_bin}/tar" <<'FAKE_TAR'
#!/usr/bin/env bash
printf 'gnu-tar-list\n' >>"$GOS_TEST_EXTRACT_LOG"
echo "tar: This does not look like a tar archive" >&2
exit 2
FAKE_TAR
  chmod +x "${case_bin}/tar"
}

# Windows' own bsdtar under SYSTEMROOT, which reads zip.
write_system_tar_fake() {
  local system_dir="${case_dir}/Windows/System32"
  mkdir -p "$system_dir"
  write_tar_fake
  sed 's/^printf .tar.n. >>/printf '"'"'system-tar\\n'"'"' >>/' "${case_bin}/tar" >"${system_dir}/tar.exe"
  chmod +x "${system_dir}/tar.exe"
  rm -f "${case_bin}/tar"
}

run_install() {
  local name="$1" extractor="$2"
  case_dir="${test_root}/${name} path with spaces 'quote"
  case_bin="${case_dir}/bin"
  install_dir="${case_dir}/go"
  extract_log="${case_dir}/extract.log"
  cygpath_log="${case_dir}/cygpath.log"
  output=""
  status=0

  mkdir -p "$case_bin"
  : >"$extract_log"
  : >"$cygpath_log"

  write_common_fakes

  case "$extractor" in
    unzip)
      write_unzip_fake
      write_tar_fake
      write_powershell_fakes
      ;;
    tar)
      write_tar_fake
      write_powershell_fakes
      ;;
    powershell)
      write_powershell_fakes
      ;;
    none)
      ;;
    broken_unzip_then_tar)
      write_broken_unzip_fake
      write_tar_fake
      ;;
    gnu_tar_then_system_tar)
      write_system_tar_fake
      write_gnu_tar_fake
      write_powershell_fakes
      ;;
    gnu_tar_then_powershell)
      write_gnu_tar_fake
      write_powershell_fakes
      ;;
    all_broken)
      write_broken_unzip_fake
      write_gnu_tar_fake
      ;;
    *)
      fail "unknown extractor: ${extractor}"
      ;;
  esac

  set +e
  output="$(
    PATH="$case_bin" \
      SYSTEMROOT="${case_dir}/Windows" \
      GOS_INSTALL_DIR="$install_dir" \
      GOS_CACHE_DIR="${case_dir}/cache" \
      GOS_TEST_EXTRACT_LOG="$extract_log" \
      GOS_TEST_CYGPATH_LOG="$cygpath_log" \
      bash "$script" install 1.21.6 2>&1
  )"
  status=$?
  set -e
}

assert_file_contains() {
  local file="$1" needle="$2" name="$3"
  if ! grep -Fq "$needle" "$file"; then
    fail "${name}: ${file} does not contain '${needle}'"
  fi
}

assert_file_not_contains() {
  local file="$1" needle="$2" name="$3"
  if grep -Fq "$needle" "$file"; then
    fail "${name}: ${file} unexpectedly contains '${needle}'"
  fi
}

assert_new_install_active() {
  local name="$1"
  if [ "$(cat "${install_dir}/VERSION_MARKER")" != "new" ]; then
    fail "${name}: new marker was not installed"
  fi
  if [ "$("${install_dir}/bin/go" version)" != "go version go1.21.6 windows/amd64" ]; then
    fail "${name}: new go binary is not active"
  fi
}

run_install "unzip_first" "unzip"
assert_status 0 "$status" "unzip first" "$output"
assert_file_contains "$extract_log" "unzip" "unzip first"
assert_file_not_contains "$extract_log" "tar" "unzip first"
assert_file_not_contains "$extract_log" "powershell" "unzip first"
assert_new_install_active "unzip first"
pass "Windows zip extraction prefers unzip"

run_install "tar_second" "tar"
assert_status 0 "$status" "tar second" "$output"
assert_file_contains "$extract_log" "tar" "tar second"
assert_file_not_contains "$extract_log" "powershell" "tar second"
assert_new_install_active "tar second"
pass "Windows zip extraction uses tar before PowerShell"

run_install "powershell_env" "powershell"
assert_status 0 "$status" "powershell env" "$output"
assert_file_contains "$extract_log" "powershell" "powershell env"
assert_file_contains "$extract_log" 'args <-NoProfile> <-NonInteractive> <-Command>' "powershell env"
assert_file_contains "$extract_log" "\$env:GOS_PS_ARCHIVE" "powershell env"
assert_file_contains "$extract_log" "\$env:GOS_PS_DESTINATION" "powershell env"
# ::new() needs PowerShell 5; hosts without tar.exe may only have older ones.
assert_file_not_contains "$extract_log" ']::new(' "powershell env"
assert_file_contains "$cygpath_log" "cygpath" "powershell env"
assert_new_install_active "powershell env"
pass "Windows PowerShell fallback uses LiteralPath environment variables"

run_install "broken_unzip" "broken_unzip_then_tar"
assert_status 0 "$status" "broken unzip" "$output"
assert_file_contains "$extract_log" "unzip-list" "broken unzip"
assert_file_contains "$extract_log" "tar" "broken unzip"
assert_new_install_active "broken unzip"
pass "Windows zip extraction falls back to tar when unzip cannot read the archive"

run_install "gnu_tar_system_tar" "gnu_tar_then_system_tar"
assert_status 0 "$status" "system tar" "$output"
assert_file_contains "$extract_log" "gnu-tar-list" "system tar"
assert_file_contains "$extract_log" "system-tar" "system tar"
assert_file_not_contains "$extract_log" "powershell" "system tar"
assert_new_install_active "system tar"
pass "Windows zip extraction uses System32 tar.exe when Git's GNU tar cannot read zip"

run_install "gnu_tar_powershell" "gnu_tar_then_powershell"
assert_status 0 "$status" "gnu tar powershell" "$output"
assert_file_contains "$extract_log" "gnu-tar-list" "gnu tar powershell"
assert_file_contains "$extract_log" "powershell" "gnu tar powershell"
assert_new_install_active "gnu tar powershell"
pass "Windows zip extraction falls back to PowerShell when no tar reads zip"

run_install "all_broken" "all_broken"
assert_nonzero_status "$status" "all broken" "$output"
case "$output" in
  *"failed to list zip archive entries"*"tried unzip, tar"*"does not look like a tar archive"*) ;;
  *) fail "all broken: missing tool list or reason. Output: ${output}" ;;
esac
pass "Windows zip extraction names the tools it tried when none can read the archive"

run_install "no_tools" "none"
assert_nonzero_status "$status" "no tools" "$output"
case "$output" in
  *"no extraction tool found"*) ;;
  *) fail "no tools: missing extraction error. Output: ${output}" ;;
esac
pass "Windows zip extraction fails clearly without tools"

# Run the fallback under a real PowerShell. Both archives hold one entry that
# inflates to 4096 bytes, but lying.zip declares 10. Windows PowerShell inflates
# it whole, so it must refuse; pwsh itself stops at the declared size.
ps_root="${test_root}/real-powershell"
mkdir -p "${ps_root}/bin"
ps_command=$(command -v powershell.exe || command -v pwsh || true)
if [ -n "$ps_command" ]; then
  [ "${ps_command##*/}" = "powershell.exe" ] || ln -s "$ps_command" "${ps_root}/bin/powershell.exe"
  if ! command -v cygpath >/dev/null 2>&1; then
    cat >"${ps_root}/bin/cygpath" <<'FAKE_CYGPATH'
#!/usr/bin/env bash
printf '%s\n' "$2"
FAKE_CYGPATH
    chmod +x "${ps_root}/bin/cygpath"
  fi
  sed '$d' "$script" >"${ps_root}/gos-lib.sh"
  base64 -d >"${ps_root}/honest.zip" <<'HONEST_ZIP'
UEsDBBQAAAAIAAAAIQARABzHFAAAAAAQAAAIAAAAcm9vdC9iaWftwQENAAAAwqD3T20PBxQAAADwblBLAQIUAxQAAAAIAAAAIQARABzHFAAAAAAQAAAIAAAAAAAAAAAAAACAAQAAAAByb290L2JpZ1BLBQYAAAAAAQABADYAAAA6AAAAAAA=
HONEST_ZIP
  base64 -d >"${ps_root}/lying.zip" <<'LYING_ZIP'
UEsDBBQAAAAIAAAAIQARABzHFAAAAAoAAAAIAAAAcm9vdC9iaWftwQENAAAAwqD3T20PBxQAAADwblBLAQIUAxQAAAAIAAAAIQARABzHFAAAAAoAAAAIAAAAAAAAAAAAAACAAQAAAAByb290L2JpZ1BLBQYAAAAAAQABADYAAAA6AAAAAAA=
LYING_ZIP
  for ps_case in "honest 4096 0" "honest 4095 4" "lying 1024 4"; do
    [ "$ps_case" != "lying 1024 4" ] || [ "${ps_command##*/}" = "powershell.exe" ] || ps_case="lying 1024 0"
    read -r ps_name ps_max ps_expected <<<"$ps_case"
    ps_stage="${ps_root}/${ps_name}-${ps_max}"
    mkdir -p "$ps_stage"
    status=0
    # shellcheck disable=SC2016
    output=$(PATH="${ps_root}/bin:${PATH}" bash -c '
      . "$1"
      _GOS_TOOLCHAIN_ZIP_MAX_BYTES="$4"
      _gos_extract_zip_powershell "$2" "$3" archive.zip root
    ' bash "${ps_root}/gos-lib.sh" "${ps_root}/${ps_name}.zip" "$ps_stage" "$ps_max" 2>&1) || status=$?
    assert_status "$ps_expected" "$status" "real PowerShell (${ps_case})" "$output"
    if [ "$ps_expected" -eq 0 ]; then
      ps_size=$(wc -c <"${ps_stage}/root/big" | tr -d ' ')
      [ "$ps_size" -gt 0 ] && [ "$ps_size" -le "$ps_max" ] \
        || fail "real PowerShell (${ps_case}) extracted ${ps_size} bytes"
    else
      assert_contains "$output" "exceeds limit" "real PowerShell (${ps_case}) message"
      [ -z "$(ls -A "$ps_stage")" ] || fail "real PowerShell (${ps_case}) must not extract"
    fi
  done
  pass "real PowerShell caps module zips by the bytes they hold, not the declared size"
else
  skip_assertion "real PowerShell zip cap needs powershell.exe or pwsh"
fi

# Exercise the new local-archive path on every runner, including native Git
# Bash: Windows go.exe prints CRLF, unlike the existing shell fixture.
run_install "local_archive" "unzip"
assert_status 0 "$status" "local archive setup" "$output"
link_tool cp
link_tool find
link_tool cmp
cat >"${case_bin}/write-go-tree" <<'LOCAL_EXTRACTOR'
#!/usr/bin/env bash
set -euo pipefail
mkdir -p "$1/go/bin"
cat >"$1/go/bin/go" <<'GO'
#!/usr/bin/env bash
printf 'go version go1.21.6 windows/amd64\r\n'
GO
chmod +x "$1/go/bin/go"
printf repaired >"$1/go/VERSION_MARKER"
LOCAL_EXTRACTOR
printf local >"${case_dir}/local archive.zip"
output=$(PATH="$case_bin" GOS_INSTALL_DIR="$install_dir" GOS_CACHE_DIR="${case_dir}/cache" \
  GOS_TEST_EXTRACT_LOG="$extract_log" bash "$script" install 1.21.6 --from-file "${case_dir}/local archive.zip" 2>&1) \
  || fail "Windows local archive repair failed: ${output}"
[ "$(cat "${install_dir}/VERSION_MARKER")" = repaired ] || fail "Windows local archive was not activated"
pass "Windows local archive snapshot and repair accept CRLF version output"

# verify snapshots cache entries and consumes NUL-delimited paths on Windows.
output=$(PATH="$case_bin" GOS_INSTALL_DIR="$install_dir" GOS_CACHE_DIR="${case_dir}/cache" \
  GOS_TEST_EXTRACT_LOG="$extract_log" bash "$script" verify --json 2>"${case_dir}/stderr") \
  || fail "Windows verify failed: ${output} $(cat "${case_dir}/stderr")"
assert_contains "$output" '"ok":true' "Windows verify snapshot"
pass "Windows verification reads private cache snapshots and reports JSON success"

# tests/sumdb.bash does not run on Windows, so exercise _gos_sumdb_python,
# _gos_sumdb_note_helper and _gos_sumdb_authenticate here with real python3.
if (cd / && python3 -I -c 'import hashlib') >/dev/null 2>&1 </dev/null; then
  sed '$d' "$script" >"${test_root}/gos-lib.sh"

  status=0
  # shellcheck disable=SC2016
  output="$(
    bash -c '
      . "$1"
      python=$(_gos_sumdb_python) || exit 1
      printf "path=%s\n" "$python"
      "$python" -I -c "print(\"ran\")"
    ' bash "${test_root}/gos-lib.sh" 2>&1
  )" || status=$?
  assert_status 0 "$status" "resolved python3" "$output"
  py_path_line="${output%%$'\n'*}"
  py_path="${py_path_line#path=}"
  py_ran="${output#*$'\n'}"
  [ "$py_path_line" != "$output" ] || fail "resolved python3 output missing path marker: ${output}"
  if command -v cygpath >/dev/null 2>&1; then
    case "$py_path" in
      /*) ;;
      *) fail "expected cygpath -u POSIX path for python3, got: ${py_path}" ;;
    esac
  fi
  [ "${py_ran%$'\r'}" = "ran" ] || fail "resolved python3 did not run: ${output}"
  pass "the python3 resolved for the sumdb signature can run"

  # Production-key check on a recorded sum.golang.org lookup plus an unknown
  # second signature (matching dual-signed notes), in a directory with spaces.
  known_dir="${test_root}/sumdb auth dir"
  mkdir -p "$known_dir"
  cat >"${known_dir}/recorded" <<'LOOKUP'
49871717
golang.org/toolchain v0.0.1-go1.26.0.linux-amd64 h1:1p2G5COR51f8Q3EQ4HLJQDDL2ytLEqfL/yTawB0Jr8w=
golang.org/toolchain v0.0.1-go1.26.0.linux-amd64/go.mod h1:8wlg68NqwW7eMnI1aABk/C2pDYXj8mrMY4TyRfiLeS0=

go.sum database tree
74774998
/0QxR7I4JhZOnUJttoJPC3NFFZ0w1zy+rTfjp3xR7j0=

— sum.golang.org Az3grkYv27ZNgRhzZOf7NfWUIT0VAVX7bkOyoRMjousPMzcRMIv/i5J/lw20FTQCAWvVNle5dS6u8H8R5MoL8xrIigw=
— sum.golang.org yYdAfwUFBQUFBQUFBQUFBQUFBQU=
LOOKUP
  cat >"${known_dir}/expected-tiles" <<'TILES'
tile/8/3/000.p/4
tile/8/2/002
tile/8/1/760
tile/8/0/x194/811
tile/8/2/004.p/116
tile/8/1/x001/140.p/249
tile/8/0/x292/089.p/214
ok
TILES
  cp "${known_dir}/recorded" "${known_dir}/sumdb-lookup"
  status=0
  # shellcheck disable=SC2016
  raw_tiles="$(
    bash -c '
      . "$1"
      CDPATH="" cd -- "$2"
      python=$(_gos_sumdb_python)
      _gos_sumdb_note_helper "$python" tiles
    ' bash "${test_root}/gos-lib.sh" "$known_dir" 2>&1
  )" || status=$?
  assert_status 0 "$status" "production sumdb note helper" "$raw_tiles"
  if "$py_path" -I -c 'import os, sys; sys.exit(0 if os.linesep == "\r\n" else 1)' >/dev/null 2>&1 </dev/null; then
    case "$raw_tiles" in
      *$'\r'*) ;;
      *) fail "expected Windows python3 to emit CRLF in _gos_sumdb_note_helper output" ;;
    esac
  elif [ -n "${GITHUB_ACTIONS:-}" ] && command -v cygpath >/dev/null 2>&1; then
    fail "expected Windows CI python3 (${py_path}) to use CRLF line endings"
  fi
  [ "${raw_tiles//$'\r'/}" = "$(cat "${known_dir}/expected-tiles")" ] \
    || fail "production sumdb note helper tiles mismatch: ${raw_tiles}"

  sed 's/^74774998$/74774999/' "${known_dir}/recorded" >"${known_dir}/sumdb-lookup"
  status=0
  # shellcheck disable=SC2016
  bad_sig_out="$(
    bash -c '
      . "$1"
      CDPATH="" cd -- "$2"
      python=$(_gos_sumdb_python)
      _gos_sumdb_note_helper "$python" tiles
    ' bash "${test_root}/gos-lib.sh" "$known_dir" 2>&1
  )" || status=$?
  [ "$status" -ne 0 ] || fail "tampered production sumdb note must fail"
  [ "${bad_sig_out//$'\r'/}" = "signature" ] \
    || fail "tampered production sumdb note reason: ${bad_sig_out}"
  pass "the production key verifies a dual-signed sum.golang.org note and rejects tampering"

  # 2-record vector signed with the tests/sumdb.bash test key: record 0 is
  # go1.24.0.windows-amd64, tile/8/0/000.p/2 holds [leaf0|leaf1], root is node(leaf0, leaf1).
  auth_dir="${test_root}/sumdb auth roundtrip"
  mkdir -p "$auth_dir"
  cat >"${auth_dir}/recorded" <<'LOOKUP'
0
golang.org/toolchain v0.0.1-go1.24.0.windows-amd64 h1:3Pq4MkdmsP+OJ9fMYl7UkmKBjORjaTJ/nzTt2s+Br+g=
golang.org/toolchain v0.0.1-go1.24.0.windows-amd64/go.mod h1:8wlg68NqwW7eMnI1aABk/C2pDYXj8mrMY4TyRfiLeS0=

go.sum database tree
2
rABDxAqVWcQTTvcYAmk2O51k/S7zePaoe5qRbBe0Xws=

— sum.golang.org EWTJt1I6bWV70CKK6OWTuS8ErAOI8cOEVNOUFLKUAVkR9Nbe4AB5Ots5Lkl23/SVRrn+aHGgR932WLxn6gbgNJwJBwA=
— sum.golang.org yYdAfwUFBQUFBQUFBQUFBQUFBQU=
LOOKUP
  test_sumdb_key='sum.golang.org+1164c9b7+AYqI4910CfGV/VLbLTy6XXLKZwm/HZQSG/N0iAG0D29c'
  good_tile_b64='wjBihCI648HHHRZvxjfKfvT1g7dnUjh14YrlPAeQJT2AztKL+e6pNFZXu74zdB0kU7lIIaDBZ4bIti0ufxu4Lw=='
  # Mutate sibling bytes at offset >= 32 (record 0 hashes its own leaf locally).
  bad_tile_b64='wjBihCI648HHHRZvxjfKfvT1g7dnUjh14YrlPAeQJT2AztKL+e6pNFZXu74zdB0kU7lIIaDBZ4bIti0uAAAALw=='
  sumdb_url_log="${test_root}/sumdb-urls.log"

  run_sumdb_auth() {
    local tile_b64="$1"
    : >"$sumdb_url_log"
    status=0
    # shellcheck disable=SC2016
    auth_out="$(
      bash -c '
        . "$1"
        _GOS_SUMDB_KEY="$3"
        python=$(_gos_sumdb_python)
        url_log="$4"
        tile_b64="$5"
        _gos_sumdb_download() {
          printf "%s\n" "$1" >>"$url_log"
          if [ "$1" != "https://sum.golang.org/tile/8/0/000.p/2" ]; then
            return 2
          fi
          "$python" -I -c "import base64, sys; sys.stdout.buffer.write(base64.b64decode(sys.argv[1]))" \
            "$tile_b64" >"$2"
        }
        rc=0
        _gos_sumdb_authenticate "$2" "https://sum.golang.org" "no-netrc" \
          "golang.org/toolchain@v0.0.1-go1.24.0.windows-amd64" true "$python" || rc=$?
        printf "rc=%s\nerr=%s\n" "$rc" "${_GOS_SUMDB_ERROR:-}"
      ' bash "${test_root}/gos-lib.sh" "$auth_dir" "$test_sumdb_key" "$sumdb_url_log" "$tile_b64" 2>&1
    )" || status=$?
    assert_status 0 "$status" "sumdb authenticate child" "$auth_out"
    auth_rc="${auth_out%%$'\n'*}"
    auth_err="${auth_out#*$'\n'}"
  }

  cp "${auth_dir}/recorded" "${auth_dir}/sumdb-lookup"
  run_sumdb_auth "$good_tile_b64"
  [ "$auth_rc" = "rc=0" ] || fail "_gos_sumdb_authenticate happy path failed (${auth_rc}): ${auth_err}"
  [ "$auth_err" = "err=" ] || fail "_gos_sumdb_authenticate happy path recorded error: ${auth_err}"
  [ "$(cat "$sumdb_url_log")" = "https://sum.golang.org/tile/8/0/000.p/2" ] \
    || fail "_gos_sumdb_authenticate fetched unexpected tile URLs: $(cat "$sumdb_url_log")"

  run_sumdb_auth "$bad_tile_b64"
  [ "$auth_rc" != "rc=0" ] || fail "_gos_sumdb_authenticate must reject tampered sibling hash"
  assert_contains "$auth_err" "(inclusion)" "tampered proof tile error"

  sed 's/^2$/3/' "${auth_dir}/recorded" >"${auth_dir}/sumdb-lookup"
  run_sumdb_auth "$good_tile_b64"
  [ "$auth_rc" != "rc=0" ] || fail "_gos_sumdb_authenticate must reject tampered signature"
  assert_contains "$auth_err" "(signature)" "tampered signature error"
  [ ! -s "$sumdb_url_log" ] \
    || fail "_gos_sumdb_authenticate must not fetch tiles after signature failure: $(cat "$sumdb_url_log")"
  pass "_gos_sumdb_authenticate verifies dual-signed proofs and fails closed on tampering"
else
  skip_assertion "the resolved python3 check needs a working python3"
fi

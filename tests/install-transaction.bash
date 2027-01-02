#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/lib.bash
. "${repo_root}/tests/lib.bash"
script="${repo_root}/gos.sh"
test_root="$(cd "$(mktemp -d)" && pwd -P)"
fake_bin="${test_root}/bin"
original_path="$PATH"
real_mkdir="$(command -v mkdir)"
real_mv="$(command -v mv)"
real_ln="$(command -v ln)"
real_rm="$(command -v rm)"
GOS_TEST_REAL_RMDIR="$(command -v rmdir)"
export GOS_TEST_REAL_RMDIR
real_chmod="$(command -v chmod)"
GOS_TEST_REAL_STAT="$(command -v stat)"
GOS_TEST_REAL_MKTEMP="$(command -v mktemp)"
GOS_TEST_ROOT="$test_root"
export GOS_TEST_REAL_STAT GOS_TEST_REAL_MKTEMP GOS_TEST_ROOT

cleanup() {
  rm -rf "$test_root"
}
trap cleanup EXIT

mkdir -p "$fake_bin"

cat >"${fake_bin}/uname" <<'FAKE_UNAME'
#!/usr/bin/env bash
set -euo pipefail

case "${1:-}" in
  -s) echo "${GOS_TEST_OS:-Darwin}" ;;
  -m) echo "arm64" ;;
  *) echo "Darwin" ;;
esac
FAKE_UNAME

cat >"${fake_bin}/curl" <<'FAKE_CURL'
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
    --proto|--proto-redir|--connect-timeout|--max-time|--speed-limit|--speed-time|--retry)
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
    printf '[{"files":[{"filename":"go1.21.6.darwin-arm64.tar.gz","sha256":"expectedsha"}]}]\n'
    ;;
  https://go.dev/dl/go*)
    printf 'fake archive for %s\n' "$url" >"$output"
    ;;
  *)
    echo "unexpected curl URL: $url" >&2
    exit 1
    ;;
esac
FAKE_CURL

cat >"${fake_bin}/jq" <<'FAKE_JQ'
#!/usr/bin/env bash
set -euo pipefail

cat >/dev/null
printf 'expectedsha\n'
FAKE_JQ

cat >"${fake_bin}/sha256sum" <<'FAKE_SHA256SUM'
#!/usr/bin/env bash
set -euo pipefail

printf 'expectedsha  %s\n' "$1"
FAKE_SHA256SUM

cat >"${fake_bin}/tar" <<'FAKE_TAR'
#!/usr/bin/env bash
set -euo pipefail

case "${1:-}" in
  -tv*)
    printf 'drwxr-xr-x 0 0 0 0 Jan 1 2025 go/\n-rwxr-xr-x 0 0 0 0 Jan 1 2025 go/bin/go\n'
    exit 0
    ;;
  -t*)
    printf 'go/\ngo/bin/go\n'
    exit 0
    ;;
esac

stage_dir=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    -C)
      stage_dir="$2"
      shift 2
      ;;
    *)
      shift
      ;;
  esac
done

printf 'tar called\n' >>"$GOS_TEST_TAR_LOG"

case "${GOS_TEST_EXTRACT_MODE:-ok}" in
  fail)
    echo "fake extraction failure" >&2
    exit 1
    ;;
  invalid)
    mkdir -p "${stage_dir}/go"
    ;;
  bad-go)
    mkdir -p "${stage_dir}/go/bin"
    cat >"${stage_dir}/go/bin/go" <<'BAD_GO'
#!/usr/bin/env bash
echo "bad staged go" >&2
exit 1
BAD_GO
    chmod +x "${stage_dir}/go/bin/go"
    ;;
  ok)
    mkdir -p "${stage_dir}/go/bin"
    cat >"${stage_dir}/go/bin/go" <<'GOOD_GO'
#!/usr/bin/env bash
echo "go version go1.21.6 darwin/arm64"
GOOD_GO
    chmod +x "${stage_dir}/go/bin/go"
    printf 'new\n' >"${stage_dir}/go/VERSION_MARKER"
    if [ "${GOS_TEST_STAGE_DANGLING_LINK:-0}" = "1" ]; then
      ln -s "nonexistent-target" "${stage_dir}/go/dangling-link"
    fi
    if [ "${GOS_TEST_STAGE_LOOSE_MODES:-0}" = "1" ]; then
      chmod 0777 "${stage_dir}/go" "${stage_dir}/go/bin" "${stage_dir}/go/bin/go"
      chmod 0666 "${stage_dir}/go/VERSION_MARKER"
      case "$OSTYPE" in darwin*) /bin/chmod +a "everyone allow write,append" "${stage_dir}/go/bin/go" ;; esac
    fi
    if [ "${GOS_TEST_STAGE_SPECIAL_BITS:-0}" = "1" ]; then
      # chmod drops setgid without an error when the caller is not in the group,
      # and macOS gives files in /tmp the group of /tmp.
      chgrp "${GROUPS[0]}" "${stage_dir}/go" "${stage_dir}/go/VERSION_MARKER"
      chmod u+s "${stage_dir}/go/bin/go"
      chmod g+s "${stage_dir}/go" "${stage_dir}/go/VERSION_MARKER"
      if [ ! -g "${stage_dir}/go" ] || [ ! -g "${stage_dir}/go/VERSION_MARKER" ]; then
        echo "fixture could not set setgid under ${stage_dir}" >&2
        exit 1
      fi
    fi
    ;;
  *)
    echo "unknown GOS_TEST_EXTRACT_MODE=${GOS_TEST_EXTRACT_MODE:-}" >&2
    exit 1
    ;;
esac
FAKE_TAR

cat >"${fake_bin}/unzip" <<'FAKE_UNZIP'
#!/usr/bin/env bash
echo "unexpected unzip call" >&2
exit 1
FAKE_UNZIP

cat >"${fake_bin}/go" <<'FAKE_GO'
#!/usr/bin/env bash
echo "go version go1.20.0 darwin/arm64"
FAKE_GO

cat >"${fake_bin}/mkdir" <<'FAKE_MKDIR'
#!/usr/bin/env bash
set -euo pipefail

target=""
for arg in "$@"; do
  target="$arg"
done

# mkdir -m can run chmod by path, so root may use it only from inside a parent
# where nobody can plant a link, and never on macOS.
if [ "${GOS_TEST_UID:-}" = "0" ]; then
  case "${GOS_TEST_OS:-Darwin} $(stat -c %u .) $* " in
    *.gos-lock" ") ;;
    "Linux 0 -m "*" ./"*) echo "root mkdir $2 $3" ;;
    *" -m "*)
      echo "fake mkdir: root used -m: $*" >&2
      exit 1
      ;;
  esac
fi

if [ -n "${GOS_TEST_MKDIR_FAIL_PATH:-}" ] && [ "$target" = "$GOS_TEST_MKDIR_FAIL_PATH" ]; then
  echo "fake mkdir failure: $target" >&2
  exit 1
fi

if [ -n "${GOS_TEST_PROTECTED_PARENT:-}" ] && [ "$(dirname "$target")" = "$GOS_TEST_PROTECTED_PARENT" ]; then
  if [ "${GOS_TEST_UNDER_SUDO:-}" != "1" ]; then
    echo "fake mkdir permission denied: $target" >&2
    exit 1
  fi
  "$GOS_TEST_REAL_CHMOD" u+w "$GOS_TEST_PROTECTED_PARENT"
  set +e
  "$GOS_TEST_REAL_MKDIR" "$@"
  status=$?
  set -e
  "$GOS_TEST_REAL_CHMOD" u-w "$GOS_TEST_PROTECTED_PARENT"
  exit "$status"
fi

"$GOS_TEST_REAL_MKDIR" "$@"
if [ "${GOS_TEST_PLANT_IN_CONTAINER:-0}" = "1" ]; then
  case "$target" in *.gos-staging.*) "$GOS_TEST_REAL_MKDIR" "${target}/go" ;; esac
fi
FAKE_MKDIR

cat >"${fake_bin}/mv" <<'FAKE_MV'
#!/usr/bin/env bash
set -euo pipefail

source_path="${1:-}"
target_path="${2:-}"
if [ "${GOS_TEST_UID:-}" = "0" ]; then
  echo "root mv $*"
  # shellcheck disable=SC2012 # ls is the portable way to print a mode.
  case "$source_path" in
    *.gos-staging.*/go)
      echo "root container $(ls -ld "$(dirname "$source_path")" | cut -c 1-10)"
      [ -z "${GOS_TEST_SCAN_SCRIPT:-}" ] || bash "$GOS_TEST_SCAN_SCRIPT" prune --rollback --dry-run
      ;;
  esac
fi

is_protected_parent_op() {
  local path="$1"
  [ -n "${GOS_TEST_PROTECTED_PARENT:-}" ] || return 1
  [ "$(dirname "$path")" = "$GOS_TEST_PROTECTED_PARENT" ]
}

if [ -n "${GOS_TEST_MV_FAIL_TARGET:-}" ] && [ "$target_path" = "$GOS_TEST_MV_FAIL_TARGET" ]; then
  if [ -n "${GOS_TEST_MV_FAIL_LOCK_LOG:-}" ]; then
    if [ -d "${GOS_INSTALL_DIR}.gos-lock" ]; then echo held; else echo free; fi >>"$GOS_TEST_MV_FAIL_LOCK_LOG"
  fi
  echo "fake mv failure: $target_path" >&2
  exit 1
fi

if [ -n "${GOS_TEST_MV_FAIL_ONCE_TARGET:-}" ] && [ "$target_path" = "$GOS_TEST_MV_FAIL_ONCE_TARGET" ] \
  && [ ! -e "${GOS_TEST_MV_FAIL_ONCE_TARGET_MARKER:-}" ]; then
  : >"$GOS_TEST_MV_FAIL_ONCE_TARGET_MARKER"
  echo "fake mv once failure: $target_path" >&2
  exit 1
fi

# Fail the first mv whose source matches the glob, then behave normally, so a
# test can make one restore attempt fail and verify the EXIT trap retries it.
if [ -n "${GOS_TEST_MV_FAIL_ONCE_SOURCE_GLOB:-}" ]; then
  # shellcheck disable=SC2254 # The glob is the whole point of this variable.
  case "$source_path" in
    $GOS_TEST_MV_FAIL_ONCE_SOURCE_GLOB)
      if [ ! -e "$GOS_TEST_MV_FAIL_ONCE_MARKER" ]; then
        : >"$GOS_TEST_MV_FAIL_ONCE_MARKER"
        echo "fake mv transient failure: $source_path" >&2
        exit 1
      fi
      ;;
  esac
fi

# Simulate gos being killed between two renames: terminate the gos process
# (its pid is in the mutation lock) instead of performing this mv, once, so
# the EXIT trap's own retry of the rename goes through.
if [ -n "${GOS_TEST_MV_KILL_ON_TARGET:-}" ] && [ "$target_path" = "$GOS_TEST_MV_KILL_ON_TARGET" ] \
  && [ ! -e "$GOS_TEST_MV_KILL_ONCE_MARKER" ]; then
  : >"$GOS_TEST_MV_KILL_ONCE_MARKER"
  kill -TERM "$(cat "${GOS_INSTALL_DIR}.gos-lock/pid")"
  echo "fake mv: gos terminated before rename" >&2
  exit 1
fi

# Act like a copy across filesystems that stops halfway, by a signal or an error.
if [ -n "${GOS_TEST_MV_PARTIAL:-}" ] && [ "$target_path" = "$GOS_TEST_MV_PARTIAL_TARGET" ] \
  && [ -e "${source_path}/VERSION_MARKER" ] && [ ! -e "${GOS_TEST_TAR_LOG}.mv-partial" ]; then
  : >"${GOS_TEST_TAR_LOG}.mv-partial"
  "$GOS_TEST_REAL_MKDIR" "$target_path"
  cp -R "${source_path}/bin" "${target_path}/bin"
  [ "$GOS_TEST_MV_PARTIAL" != "term" ] || kill -TERM "$(cat "${GOS_INSTALL_DIR}.gos-lock/pid")"
  echo "fake mv: copy stopped halfway" >&2
  exit 1
fi

# Deliver TERM while the parent shell is waiting for the first rename. Bash
# handles the deferred trap after this child exits but before the parent's next
# assignment, which proves the recovery variable was armed before mv started.
if [ -n "${GOS_TEST_MV_KILL_AFTER_TARGET_GLOB:-}" ] \
  && [ ! -e "$GOS_TEST_MV_KILL_AFTER_ONCE_MARKER" ]; then
  # shellcheck disable=SC2254 # The injected target glob is intentional.
  case "$target_path" in
    $GOS_TEST_MV_KILL_AFTER_TARGET_GLOB)
      "$GOS_TEST_REAL_MV" "$@"
      : >"$GOS_TEST_MV_KILL_AFTER_ONCE_MARKER"
      kill -TERM "$(cat "${GOS_INSTALL_DIR}.gos-lock/pid")"
      exit 0
      ;;
  esac
fi

if is_protected_parent_op "$source_path" || is_protected_parent_op "$target_path"; then
  if [ "${GOS_TEST_UNDER_SUDO:-}" != "1" ]; then
    echo "fake mv permission denied: $source_path -> $target_path" >&2
    exit 1
  fi

  "$GOS_TEST_REAL_CHMOD" u+w "$GOS_TEST_PROTECTED_PARENT"
  set +e
  "$GOS_TEST_REAL_MV" "$@"
  status=$?
  set -e
  "$GOS_TEST_REAL_CHMOD" u-w "$GOS_TEST_PROTECTED_PARENT"
  exit "$status"
fi

exec "$GOS_TEST_REAL_MV" "$@"
FAKE_MV

cat >"${fake_bin}/ln" <<'FAKE_LN'
#!/usr/bin/env bash
set -euo pipefail

target_path=""
for arg in "$@"; do
  case "$arg" in
    -*) ;;
    *) target_path="$arg" ;;
  esac
done

if [ -n "${GOS_TEST_PROTECTED_PARENT:-}" ]; then
  case "$target_path" in
    "${GOS_TEST_PROTECTED_PARENT}"/*)
      if [ "${GOS_TEST_UNDER_SUDO:-}" != "1" ]; then
        echo "fake ln permission denied: $target_path" >&2
        exit 1
      fi
      "$GOS_TEST_REAL_CHMOD" u+w "$GOS_TEST_PROTECTED_PARENT"
      set +e
      "$GOS_TEST_REAL_LN" "$@"
      status=$?
      set -e
      "$GOS_TEST_REAL_CHMOD" u-w "$GOS_TEST_PROTECTED_PARENT"
      exit "$status"
      ;;
  esac
fi

exec "$GOS_TEST_REAL_LN" "$@"
FAKE_LN

cat >"${fake_bin}/rm" <<'FAKE_RM'
#!/usr/bin/env bash
set -euo pipefail

target=""
for arg in "$@"; do
  case "$arg" in
    -*) ;;
    *) target="$arg" ;;
  esac
done

if [ -n "${GOS_TEST_RM_FAIL_TARGET:-}" ] && [ "$target" = "$GOS_TEST_RM_FAIL_TARGET" ]; then
  echo "fake rm failure: $target" >&2
  exit 1
fi

# shellcheck disable=SC2254 # The injected target glob is intentional.
case "$target" in
  ${GOS_TEST_RM_FAIL_GLOB:-})
    echo "fake rm failure: $target" >&2
    exit 1
    ;;
esac

if [ -n "${GOS_TEST_RM_KILL_AFTER_TARGET_GLOB:-}" ] \
  && [ ! -e "${GOS_TEST_RM_KILL_AFTER_ONCE_MARKER:-}" ]; then
  # shellcheck disable=SC2254 # The injected target glob is intentional.
  case "$target" in
    $GOS_TEST_RM_KILL_AFTER_TARGET_GLOB)
      "$GOS_TEST_REAL_RM" "$@"
      : >"$GOS_TEST_RM_KILL_AFTER_ONCE_MARKER"
      kill -TERM "$(cat "${GOS_INSTALL_DIR}.gos-lock/pid")"
      exit 0
      ;;
  esac
fi

# Signal gos and this rm together, once, like Ctrl-C signals the whole process
# group. An rm started with the signal ignored carries on.
if [ -n "${GOS_TEST_RM_SIGNAL_GLOB:-}" ] && [ ! -e "${GOS_TEST_TAR_LOG}.rm-signal" ]; then
  # shellcheck disable=SC2254 # The injected target glob is intentional.
  case "$target" in
    $GOS_TEST_RM_SIGNAL_GLOB)
      : >"${GOS_TEST_TAR_LOG}.rm-signal"
      kill -TERM "$(cat "${GOS_INSTALL_DIR}.gos-lock/pid")" "$$"
      ;;
  esac
fi

if [ -n "${GOS_TEST_PROTECTED_PARENT:-}" ] && [ "$(dirname "$target")" = "$GOS_TEST_PROTECTED_PARENT" ]; then
  if [ "${GOS_TEST_UNDER_SUDO:-}" != "1" ]; then
    echo "fake rm permission denied: $target" >&2
    exit 1
  fi
  "$GOS_TEST_REAL_CHMOD" u+w "$GOS_TEST_PROTECTED_PARENT"
  set +e
  "$GOS_TEST_REAL_RM" "$@"
  status=$?
  set -e
  "$GOS_TEST_REAL_CHMOD" u-w "$GOS_TEST_PROTECTED_PARENT"
  exit "$status"
fi

exec "$GOS_TEST_REAL_RM" "$@"
FAKE_RM

# Root may remove a lock directory from the protected parent.
cat >"${fake_bin}/rmdir" <<'FAKE_RMDIR'
#!/usr/bin/env bash
if [ "${GOS_TEST_UNDER_SUDO:-}" != "1" ] || [ "$(dirname "$1")" != "${GOS_TEST_PROTECTED_PARENT:-}" ]; then
  exec "$GOS_TEST_REAL_RMDIR" "$@"
fi
"$GOS_TEST_REAL_CHMOD" u+w "$GOS_TEST_PROTECTED_PARENT"
"$GOS_TEST_REAL_RMDIR" "$@"
status=$?
"$GOS_TEST_REAL_CHMOD" u-w "$GOS_TEST_PROTECTED_PARENT"
exit "$status"
FAKE_RMDIR

cat >"${fake_bin}/chown" <<'FAKE_CHOWN'
#!/usr/bin/env bash
set -euo pipefail

if [ "${GOS_TEST_UID:-}" = "0" ]; then
  echo "root chown $*"
elif [ "${GOS_TEST_UNDER_SUDO:-}" != "1" ]; then
  echo "fake chown permission denied: $*" >&2
  exit 1
fi
case "${GOS_TEST_CHOWN_MODE:-ok}" in
  fail)
    echo "fake chown failure: $*" >&2
    exit 1
    ;;
  term) kill -TERM "$(cat "${GOS_INSTALL_DIR}.gos-lock/pid")" ;;
esac
FAKE_CHOWN

cat >"${fake_bin}/id" <<'FAKE_ID'
#!/usr/bin/env bash
[ "$*" = "-u" ] || exit 1
echo "${GOS_TEST_UID:-1000}"
FAKE_ID

# Under the test root, only what is inside GOS_TEST_ROOT_OWNED belongs to root.
cat >"${fake_bin}/stat" <<'FAKE_STAT'
#!/usr/bin/env bash
[ "${2:-}" = "%u" ] || exec "$GOS_TEST_REAL_STAT" "$@"
[ -z "${GOS_TEST_STAT_FAIL:-}" ] || exit 1
path="$3"
[ "$path" != "." ] || path="$PWD"
case "$path/" in
  "${GOS_TEST_ROOT_OWNED:-none}"/*) echo 0 ;;
  "$GOS_TEST_ROOT"/*) echo 1000 ;;
  *) echo 0 ;;
esac
FAKE_STAT

cat >"${fake_bin}/mktemp" <<'FAKE_MKTEMP'
#!/usr/bin/env bash
[ "${GOS_TEST_UID:-}" != "0" ] || echo "root mktemp $*" >&2
exec "$GOS_TEST_REAL_MKTEMP" "$@"
FAKE_MKTEMP

cat >"${fake_bin}/sudo" <<'FAKE_SUDO'
#!/usr/bin/env bash
set -euo pipefail

printf 'sudo'
printf ' %s' "$@"
printf '\n'
GOS_TEST_UNDER_SUDO=1 "$@"
FAKE_SUDO

chmod +x "${fake_bin}/uname" "${fake_bin}/curl" "${fake_bin}/jq" \
  "${fake_bin}/sha256sum" "${fake_bin}/tar" "${fake_bin}/unzip" \
  "${fake_bin}/go" "${fake_bin}/mkdir" "${fake_bin}/mv" \
  "${fake_bin}/rm" "${fake_bin}/rmdir" "${fake_bin}/ln" "${fake_bin}/chown" "${fake_bin}/sudo" \
  "${fake_bin}/id" "${fake_bin}/stat" "${fake_bin}/mktemp"

create_old_install() {
  local install_dir="$1"
  mkdir -p "${install_dir}/bin"
  cat >"${install_dir}/bin/go" <<'OLD_GO'
#!/usr/bin/env bash
echo "go version go1.20.0 darwin/arm64"
OLD_GO
  chmod +x "${install_dir}/bin/go"
  printf 'old\n' >"${install_dir}/VERSION_MARKER"
}

run_install() {
  local name="$1" extract_mode="$2" install_kind="$3" versions_dir="${4:-}"
  case_dir="${test_root}/${name}"
  tar_log="${case_dir}/tar.log"
  mkdir_fail_path=""
  protected_parent=""
  mv_fail_target=""
  rm_fail_target=""
  mv_fail_once_glob=""
  mv_kill_after_glob=""
  output=""
  status=0

  mkdir -p "$case_dir"
  : >"$tar_log"

  case "$install_kind" in
    default)
      install_dir="${case_dir}/usr/local/go"
      mkdir -p "$(dirname "$install_dir")"
      ;;
    custom)
      install_dir="${case_dir}/custom/golang"
      mkdir -p "$(dirname "$install_dir")"
      ;;
    missing-parent)
      install_dir="${case_dir}/.local/go"
      ;;
    mkdir-fail)
      install_dir="${case_dir}/blocked/go"
      mkdir_fail_path="$(dirname "$install_dir")"
      ;;
    protected-parent)
      install_dir="${case_dir}/usr/local/go"
      protected_parent="$(dirname "$install_dir")"
      ;;
    rollback-mv-fail)
      install_dir="${case_dir}/usr/local/go"
      mv_fail_target="${install_dir}.gos-rollback"
      ;;
    rollback-rm-fail)
      install_dir="${case_dir}/usr/local/go"
      rm_fail_target="${install_dir}.gos-rollback"
      ;;
    restore-mv-fail-once)
      install_dir="${case_dir}/usr/local/go"
      mv_fail_once_glob="*.gos-backup.*"
      ;;
    interrupt-after-backup)
      install_dir="${case_dir}/usr/local/go"
      mv_kill_after_glob="*.gos-backup.*"
      ;;
    interrupt-after-slot)
      install_dir="${case_dir}/usr/local/go"
      mv_kill_after_glob="$install_dir"
      ;;
    *)
      fail "unknown install kind: ${install_kind}"
      ;;
  esac

  set -- install 1.21.6
  [ -z "${GOS_TEST_CHILD:-}" ] || set -- run 1.21.6 -- "$GOS_TEST_CHILD"
  set +e
  output="$(
    PATH="${fake_bin}:${original_path}" \
      GOS_INSTALL_DIR="$install_dir" \
      GOS_VERSIONS_DIR="$versions_dir" \
      GOS_CACHE_DIR="${case_dir}/cache" \
      GOS_TEST_TAR_LOG="$tar_log" \
      GOS_TEST_EXTRACT_MODE="$extract_mode" \
      GOS_TEST_REAL_MKDIR="$real_mkdir" \
      GOS_TEST_REAL_MV="$real_mv" \
      GOS_TEST_REAL_RM="$real_rm" \
      GOS_TEST_REAL_LN="$real_ln" \
      GOS_TEST_REAL_CHMOD="$real_chmod" \
      GOS_TEST_MKDIR_FAIL_PATH="$mkdir_fail_path" \
      GOS_TEST_PROTECTED_PARENT="$protected_parent" \
      GOS_TEST_MV_FAIL_TARGET="$mv_fail_target" \
      GOS_TEST_RM_FAIL_TARGET="$rm_fail_target" \
      GOS_TEST_MV_FAIL_ONCE_SOURCE_GLOB="$mv_fail_once_glob" \
      GOS_TEST_MV_FAIL_ONCE_MARKER="${case_dir}/mv-failed-once" \
      GOS_TEST_MV_KILL_AFTER_TARGET_GLOB="$mv_kill_after_glob" \
      GOS_TEST_MV_KILL_AFTER_ONCE_MARKER="${case_dir}/mv-killed-after-once" \
      bash "$script" "$@" 2>&1
  )"
  status=$?
  set -e
}

assert_old_install_intact() {
  local install_dir="$1" name="$2"
  if [ "$(cat "${install_dir}/VERSION_MARKER")" != "old" ]; then
    fail "${name}: old marker was not preserved"
  fi
  if [ "$("${install_dir}/bin/go" version)" != "go version go1.20.0 darwin/arm64" ]; then
    fail "${name}: old go binary was not preserved"
  fi
}

assert_new_install_active() {
  local install_dir="$1" name="$2"
  if [ "$(cat "${install_dir}/VERSION_MARKER")" != "new" ]; then
    fail "${name}: new marker was not installed"
  fi
  if [ "$("${install_dir}/bin/go" version)" != "go version go1.21.6 darwin/arm64" ]; then
    fail "${name}: new go binary is not active"
  fi
}

assert_normalized_modes() {
  local tree="$1" name="$2" expected_mode actual_mode
  for expected_mode in "drwxr-xr-x ." "-rwxr-xr-x bin/go" "-rw-r--r-- VERSION_MARKER"; do
    # shellcheck disable=SC2012 # ls is the portable way to print a mode.
    actual_mode=$(ls -ld "${tree}/${expected_mode#* }" | cut -c 1-10)
    [ "$actual_mode" = "${expected_mode%% *}" ] || fail "${name}: ${expected_mode#* } has mode ${actual_mode}"
  done
  case "$OSTYPE" in
    darwin*) assert_not_contains "$(/bin/ls -le "${tree}/bin/go")" "allow write" "${name}: archived ACL" ;;
  esac
}

assert_no_backup_left() {
  local install_dir="$1" name="$2"
  local backups
  backups=$(find "$(dirname "$install_dir")" -maxdepth 1 -name "$(basename "$install_dir").gos-backup.*" -print)
  if [ -n "$backups" ]; then
    fail "${name}: backup path was left behind: ${backups}"
  fi
}

assert_backup_left() {
  local install_dir="$1" name="$2"
  local backups
  backups=$(find "$(dirname "$install_dir")" -maxdepth 1 -name "$(basename "$install_dir").gos-backup.*" -print)
  if [ -z "$backups" ]; then
    fail "${name}: expected backup path to remain"
  fi
}

create_old_install "${test_root}/extract_failure/usr/local/go"
run_install "extract_failure" "fail" "default"
assert_nonzero_status "$status" "extract failure" "$output"
assert_contains "$output" "extraction failed" "extract failure"
assert_old_install_intact "$install_dir" "extract failure"
assert_no_backup_left "$install_dir" "extract failure"
pass "extraction failure leaves old install intact"

create_old_install "${test_root}/invalid_archive/usr/local/go"
run_install "invalid_archive" "invalid" "default"
assert_nonzero_status "$status" "invalid archive" "$output"
assert_contains "$output" "archive did not contain" "invalid archive"
assert_old_install_intact "$install_dir" "invalid archive"
assert_no_backup_left "$install_dir" "invalid archive"
pass "invalid staged archive leaves old install intact"

create_old_install "${test_root}/activation_failure/usr/local/go"
run_install "activation_failure" "bad-go" "default"
assert_nonzero_status "$status" "activation failure" "$output"
assert_contains "$output" "Rolling back Go installation" "activation failure"
assert_old_install_intact "$install_dir" "activation failure"
assert_no_backup_left "$install_dir" "activation failure"
pass "activation validation failure restores backup"

create_old_install "${test_root}/success_existing/custom/golang"
run_install "success_existing" "ok" "custom"
assert_status 0 "$status" "success existing" "$output"
assert_new_install_active "$install_dir" "success existing"
assert_no_backup_left "$install_dir" "success existing"
assert_not_contains "$output" "sudo " "a user-writable target must stay user-owned"
pass "successful install replaces existing custom install"

# The protected-parent cases make the install slot's parent unwritable with
# chmod u-w. root can still write there, so gos would take its
# permission-retry path instead of the needs-sudo path these cases assert.
# Skip them explicitly as root rather than reporting a different code path
# as covered (or failing on root-only output differences).
if [ "$(id -u)" -ne 0 ]; then
  create_old_install "${test_root}/protected_parent/usr/local/go"
  chmod u-w "${test_root}/protected_parent/usr/local"
  run_install "protected_parent" "ok" "protected-parent"
  chmod u+w "${test_root}/protected_parent/usr/local"
  assert_status 0 "$status" "protected parent" "$output"
  assert_new_install_active "$install_dir" "protected parent"
  assert_no_backup_left "$install_dir" "protected parent"
  assert_contains "$output" "sudo mv ${install_dir} ${install_dir}.gos-backup" "protected parent backup sudo"
  assert_contains "$output" "sudo mv ${install_dir}.gos-backup" "protected parent rollback sudo"
  assert_contains "$output" "Rollback available: gos rollback" "protected parent rollback output"
  pass "install uses sudo for sibling renames when parent is not writable"

  # Mixed layout: a root-owned install slot next to a user-owned versions tree.
  # Escalation must follow the path being written, not the install slot: the
  # staged tree moves into the versions dir without sudo (a sudo mv there would
  # leave root-owned directories under $HOME), while the symlink swap in the
  # protected parent still escalates.
  # Side-by-side mode needs real symlinks; Git Bash's ln -s copies (and the fake
  # uname above reports Darwin, so gos would not refuse), so probe the filesystem
  # like tests/features.bash does and skip the case where links are not links.
  symlink_probe="${test_root}/symlink-probe"
  if ln -s "$script" "$symlink_probe" 2>/dev/null && [ -L "$symlink_probe" ]; then
    rm -f "$symlink_probe"

    # The tree is root-owned and readable by everyone before it reaches the slot.
    create_old_install "${test_root}/protected_ownership/usr/local/go"
    chmod u-w "${test_root}/protected_ownership/usr/local"
    caller_umask=$(umask)
    umask 077
    GOS_TEST_STAGE_DANGLING_LINK=1 GOS_TEST_STAGE_LOOSE_MODES=1 GOS_TEST_STAGE_SPECIAL_BITS=1 run_install "protected_ownership" "ok" "protected-parent"
    umask "$caller_umask"
    chmod u+w "$protected_parent"
    assert_status 0 "$status" "protected ownership" "$output"
    assert_normalized_modes "$install_dir" "protected ownership"
    steps=$(printf '%s\n' "$output" | grep -E '^sudo .*gos-(staging|backup)' \
      | sed -e "s|${protected_parent}/||g" -e 's|/[^ ]*/stage/go|STAGED|' -e 's|\(gos-[a-z]*\)\.[0-9]*|\1|g')
    acl_step=""
    case "$OSTYPE" in darwin*) acl_step=$'\nsudo /usr/bin/find go.gos-staging/go ! -type l -acl -exec /bin/chmod -N {} +' ;; esac
    [ "$steps" = "sudo mkdir -m 0700 go.gos-staging
sudo mv STAGED go.gos-staging/go
sudo chown -Rh 0:0 go.gos-staging/go
sudo find go.gos-staging/go ! -type l -exec chmod a-s,u+rwX,go+rX,go-w {} +${acl_step}
sudo mv go go.gos-backup
sudo mv go.gos-staging/go go
sudo mv go.gos-backup go.gos-rollback
sudo rm -rf go.gos-staging" ] || fail "protected ownership: unexpected sudo steps: ${steps}"
    [ -L "${install_dir}/dangling-link" ] || fail "protected ownership: dangling link was not preserved"
    pass "a protected install is root-owned and world-readable before activation, whatever the umask"

    for scenario in chown-fail chown-term chown-term-twice cleanup-term; do
      create_old_install "${test_root}/protected_${scenario}/usr/local/go"
      chmod u-w "${test_root}/protected_${scenario}/usr/local"
      chown_mode="ok" rm_signal_glob=""
      case "$scenario" in
        chown-fail) chown_mode="fail" ;;
        chown-term*) chown_mode="term" ;;
      esac
      case "$scenario" in *-twice | cleanup-term) rm_signal_glob="*.gos-staging.*" ;; esac
      GOS_TEST_CHOWN_MODE="$chown_mode" GOS_TEST_RM_SIGNAL_GLOB="$rm_signal_glob" \
        run_install "protected_${scenario}" "ok" "protected-parent"
      chmod u+w "$protected_parent"
      case "$scenario" in
        chown-fail)
          assert_nonzero_status "$status" "$scenario" "$output"
          assert_contains "$output" "failed to prepare a root-owned Go tree" "$scenario"
          ;;
        chown-term*) assert_status 143 "$status" "$scenario" "$output" ;;
        cleanup-term) assert_status 0 "$status" "$scenario" "$output" ;;
      esac
      if [ "$scenario" = "cleanup-term" ]; then
        assert_new_install_active "$install_dir" "$scenario"
      else
        assert_old_install_intact "$install_dir" "$scenario"
      fi
      residue=$(find "$protected_parent" -mindepth 1 -maxdepth 1 ! -name go ! -name go.gos-rollback)
      [ -z "$residue" ] || fail "${scenario}: left behind ${residue}"
    done
    pass "a failed or interrupted protected install leaves no lock or staging container"

    # The container a failed cleanup strands is what status and prune look for.
    create_old_install "${test_root}/protected_cleanup_fail/usr/local/go"
    chmod u-w "${test_root}/protected_cleanup_fail/usr/local"
    GOS_TEST_RM_FAIL_GLOB="*.gos-staging.*" run_install "protected_cleanup_fail" "ok" "protected-parent"
    chmod u+w "$protected_parent"
    assert_status 0 "$status" "failed staging cleanup" "$output"
    assert_contains "$output" "Warning: could not remove ${install_dir}.gos-staging." "failed staging cleanup"
    report=$(PATH="${fake_bin}:${original_path}" GOS_INSTALL_DIR="$install_dir" GOS_VERSIONS_DIR="" \
      GOS_CACHE_DIR="${case_dir}/cache" bash "$script" status --json 2>/dev/null)
    assert_contains "$report" '"orphaned_staging":1' "status after a failed staging cleanup"
    report=$(PATH="$original_path" GOS_INSTALL_DIR="$install_dir" GOS_VERSIONS_DIR="" \
      GOS_CACHE_DIR="${case_dir}/cache" bash "$script" prune --rollback --json 2>/dev/null)
    assert_contains "$report" '"orphaned_staging_found":1,"orphaned_staging_removed":1' "prune after a failed staging cleanup"
    residue=$(find "$protected_parent" -mindepth 1 -maxdepth 1 ! -name go)
    [ -z "$residue" ] || fail "prune after a failed staging cleanup: left behind ${residue}"
    pass "status and prune --rollback handle the container a failed cleanup leaves"

    create_old_install "${test_root}/protected_parent_sbs/usr/local/go"
    mkdir -p "${test_root}/protected_parent_sbs/home/.gos"
    chmod u-w "${test_root}/protected_parent_sbs/usr/local"
    run_install "protected_parent_sbs" "ok" "protected-parent" "${test_root}/protected_parent_sbs/home/.gos/versions"
    chmod u+w "${test_root}/protected_parent_sbs/usr/local"
    assert_status 0 "$status" "protected parent side-by-side" "$output"
    sbs_versions_dir="${test_root}/protected_parent_sbs/home/.gos/versions"
    [ -L "$install_dir" ] || fail "protected parent side-by-side: install dir is not a symlink"
    [ "$(readlink "$install_dir")" = "${sbs_versions_dir}/go1.21.6" ] || fail "protected parent side-by-side: symlink target is $(readlink "$install_dir")"
    assert_new_install_active "$install_dir" "protected parent side-by-side"
    assert_contains "$output" "sudo ln -s ${sbs_versions_dir}/go1.21.6 ${install_dir}" "protected parent side-by-side link sudo"
    sudo_in_versions_dir=$(printf '%s\n' "$output" | grep -E "^sudo (mkdir|mv|rm|chown|find) .*${sbs_versions_dir}" || true)
    [ -z "$sudo_in_versions_dir" ] || fail "protected parent side-by-side: sudo was used inside the user-owned versions dir: ${sudo_in_versions_dir}"
    [ ! -e "${sbs_versions_dir}/.gos-lock" ] || fail "protected parent side-by-side: versions lock left behind"
    pass "sudo follows the path being written, not the install slot"

    # Read-only parent of a user-owned GOS_VERSIONS_DIR: the in-tree versions
    # lock and every write inside the tree or the install slot need no sudo.
    case_dir="${test_root}/protected_versions_parent"
    install_dir="${case_dir}/home/go"
    versions_parent="${case_dir}/opt"
    versions_dir="${versions_parent}/versions"
    tar_log="${case_dir}/tar.log"
    mkdir -p "$(dirname "$install_dir")" "$versions_dir"
    : >"$tar_log"
    chmod u-w "$versions_parent"
    set +e
    output="$(
      PATH="${fake_bin}:${original_path}" \
        GOS_INSTALL_DIR="$install_dir" \
        GOS_VERSIONS_DIR="$versions_dir" \
        GOS_CACHE_DIR="${case_dir}/cache" \
        GOS_TEST_TAR_LOG="$tar_log" \
        GOS_TEST_EXTRACT_MODE="ok" \
        GOS_TEST_REAL_MKDIR="$real_mkdir" \
        GOS_TEST_REAL_MV="$real_mv" \
        GOS_TEST_REAL_RM="$real_rm" \
        GOS_TEST_REAL_LN="$real_ln" \
        GOS_TEST_REAL_CHMOD="$real_chmod" \
        GOS_TEST_PROTECTED_PARENT="$versions_parent" \
        bash "$script" install 1.21.6 2>&1
    )"
    status=$?
    set -e
    chmod u+w "$versions_parent"
    assert_status 0 "$status" "protected versions parent" "$output"
    assert_new_install_active "$install_dir" "protected versions parent"
    sudo_used=$(printf '%s\n' "$output" | grep -E "^sudo " || true)
    [ -z "$sudo_used" ] || fail "protected versions parent: unexpected sudo: ${sudo_used}"
    [ ! -e "${versions_dir}/.gos-lock" ] || fail "protected versions parent: versions lock left behind"
    pass "the versions lock needs no sudo when only the GOS_VERSIONS_DIR parent is read-only"

    run_protected_each() {
      case_dir="${test_root}/$1"
      versions_dir="${case_dir}/opt/versions"
      tar_log="${case_dir}/tar.log"
      mkdir -p "${case_dir}/home" "$versions_dir"
      : >"$tar_log"
      chmod u-w "$versions_dir"
      set +e
      output="$(
        PATH="${fake_bin}:${original_path}" \
          GOS_INSTALL_DIR="${case_dir}/home/go" \
          GOS_VERSIONS_DIR="$versions_dir" \
          GOS_CACHE_DIR="${case_dir}/cache" \
          GOS_TEST_TAR_LOG="$tar_log" \
          GOS_TEST_EXTRACT_MODE="ok" \
          GOS_TEST_REAL_MKDIR="$real_mkdir" \
          GOS_TEST_REAL_MV="$real_mv" \
          GOS_TEST_REAL_RM="$real_rm" \
          GOS_TEST_REAL_LN="$real_ln" \
          GOS_TEST_REAL_CHMOD="$real_chmod" \
          GOS_TEST_PROTECTED_PARENT="$versions_dir" \
          bash "$script" each 1.21.6 -- find "$versions_dir" -mindepth 1 -maxdepth 1 2>&1
      )"
      status=$?
      set -e
      chmod u+w "$versions_dir"
    }

    # The child runs while gos is alive, so it sees anything left for the EXIT trap.
    run_protected_each protected_versions_dir
    assert_status 0 "$status" "protected versions dir" "$output"
    assert_new_install_active "${versions_dir}/go1.21.6" "protected versions dir"
    assert_contains "$output" "sudo chown -Rh 0:0 ${versions_dir}/go1.21.6.gos-staging." "protected versions dir chown"
    entries=$(printf '%s\n' "$output" | grep "^${versions_dir}/" || true)
    [ "$entries" = "${versions_dir}/go1.21.6" ] || fail "protected versions dir: child saw ${entries}"
    pass "a protected GOS_VERSIONS_DIR gets a root-owned version and no staging left before the command runs"

    GOS_TEST_CHOWN_MODE="fail" GOS_TEST_RM_SIGNAL_GLOB="*.gos-staging.*" run_protected_each protected_each_term
    assert_status 143 "$status" "each interrupted during cleanup" "$output"
    residue=$(find "$versions_dir" "${case_dir}/home" -mindepth 1 -maxdepth 1)
    [ -z "$residue" ] || fail "each interrupted during cleanup: left behind ${residue}"
    pass "the EXIT trap finishes a staging removal that a signal interrupted"
  else
    skip_assertion "protected ownership and mixed-layout sudo cases skipped: this filesystem has no real symlinks"
  fi
else
  skip_assertion "protected-parent sudo cases skipped: running as root (id -u == 0) bypasses the read-only parent"
fi

# gos itself as root: the tree is always root's; the parent's owner only decides
# whether the tree goes through a container next to the target.
# A caller's umask of 002 would open the test directories to a group.
umask 022
root_probe="${test_root}/root-symlink-probe"
if ln -s "$script" "$root_probe" 2>/dev/null && [ -L "$root_probe" ]; then
  for scenario in flat side-by-side unknown-owner user-flat user-side-by-side user-missing-flat user-missing-side-by-side; do
    name="root_${scenario}"
    root_owned="${test_root}/${name}" stat_fail="" created_dirs=""
    case "$scenario" in
      *side-by-side)
        install_kind="default" versions_dir="${root_owned}/opt/gos/versions" tree="${root_owned}/opt/gos/versions/go1.21.6"
        created_dirs="${root_owned}/opt/gos ${versions_dir}"
        mkdir -p "${root_owned}/opt"
        ;;
      user-flat) install_kind="default" versions_dir="" tree="${root_owned}/usr/local/go" ;;
      *)
        install_kind="missing-parent" versions_dir="" tree="${root_owned}/.local/go"
        created_dirs="${root_owned}/.local"
        ;;
    esac
    case "$scenario" in
      unknown-owner) root_owned="" stat_fail="1" ;;
      # Real root owns the directories it just created below the user's own.
      user-missing-flat) root_owned="${root_owned}/.local" ;;
      user-missing-side-by-side) root_owned="${root_owned}/opt/gos" ;;
      user-*)
        root_owned="" created_dirs=""
        [ -z "$versions_dir" ] || mkdir -p "$versions_dir"
        ;;
    esac

    caller_umask=$(umask)
    umask 077
    GOS_TEST_UID=0 GOS_TEST_ROOT_OWNED="$root_owned" GOS_TEST_STAT_FAIL="$stat_fail" GOS_TEST_STAGE_LOOSE_MODES=1 GOS_TEST_STAGE_SPECIAL_BITS=1 \
      run_install "$name" "ok" "$install_kind" "$versions_dir"
    umask "$caller_umask"
    assert_status 0 "$status" "$name" "$output"
    assert_new_install_active "$install_dir" "$name"
    assert_not_contains "$output" "sudo " "$name"
    [ -n "$stat_fail" ] || assert_not_contains "$output" "so root uses /tmp" "$name"
    # Never by a path below the target's parent, which another user may swap.
    chowned=$(printf '%s\n' "$output" | sed -n 's|^root chown ||p')
    case "$chowned" in
      *"$test_root/$name"* | *$'\n'*) fail "${name}: unexpected chown: '${chowned}'" ;;
      "-Rh 0:0 "*/stage/go) ;;
      *) fail "${name}: unexpected chown: '${chowned}'" ;;
    esac
    assert_normalized_modes "$tree" "$name"
    moved=$(printf '%s\n' "$output" | sed -n "s|^root mv \(.*\) ${tree}\$|\1|p")
    case "${scenario}:${moved}" in
      user-flat:*gos-staging* | user-side-by-side:*gos-staging* | unknown-owner:*gos-staging*)
        fail "${name}: used a container where root may not be the owner: ${moved}"
        ;;
      user-flat:*/stage/go | user-side-by-side:*/stage/go | unknown-owner:*/stage/go) ;;
      *:"${tree}.gos-staging."*/go) ;;
      *) fail "${name}: unexpected activation source: '${moved}'" ;;
    esac
    container_mode=$(printf '%s\n' "$output" | sed -n 's|^root container ||p')
    case "${moved}:${container_mode}" in
      *gos-staging*:drwx------ | */stage/go:) ;;
      *) fail "${name}: unexpected container mode: '${container_mode}'" ;;
    esac
    for dir in $created_dirs; do
      # shellcheck disable=SC2012 # ls is the portable way to print a mode.
      actual_mode=$(ls -ld "$dir" | cut -c 1-10)
      [ "$actual_mode" = "drwxr-xr-x" ] || fail "${name}: created ${dir} with mode ${actual_mode}"
    done
    residue=$(find "${test_root}/${name}" -name '*.gos-staging.*')
    [ -z "$residue" ] || fail "${name}: left behind ${residue}"
  done
  pass "an install run as root is root-owned whoever owns the parent directory"

  # A default ACL makes Linux ignore the umask, so only -m keeps these modes.
  name="root_linux_modes"
  mkdir -p "${test_root}/${name}"
  GOS_TEST_OS="Linux" GOS_TEST_UID=0 GOS_TEST_ROOT_OWNED="${test_root}/${name}" \
    run_install "$name" "ok" "missing-parent"
  assert_status 0 "$status" "$name" "$output"
  created=$(printf '%s\n' "$output" | sed -n 's|^root mkdir \(.*\)|\1|p' | sed 's|\(gos-staging\)\.[0-9]*|\1|')
  [ "$created" = 'u=rwx,go=rx ./.local
u=rwx,go= ./go.gos-staging' ] || fail "${name}: unexpected explicit modes: '${created}'"
  # Below a directory another user owns, -m could follow a link planted there.
  name="root_linux_user_parent"
  mkdir -p "${test_root}/${name}"
  GOS_TEST_OS="Linux" GOS_TEST_UID=0 run_install "$name" "ok" "missing-parent"
  assert_status 0 "$status" "$name" "$output"
  assert_not_contains "$output" "root mkdir" "$name"
  # The same goes for root's own directory when a group can write to it.
  name="root_linux_shared_parent"
  mkdir -p "${test_root}/${name}"
  chmod 0775 "${test_root}/${name}"
  GOS_TEST_OS="Linux" GOS_TEST_UID=0 GOS_TEST_ROOT_OWNED="${test_root}/${name}" \
    run_install "$name" "ok" "missing-parent"
  assert_status 0 "$status" "$name" "$output"
  assert_not_contains "$output" "root mkdir u=rwx,go=rx ./.local" "$name"
  assert_contains "$output" "root mkdir u=rwx,go= ./go.gos-staging" "$name"
  name="root_linux_shared_target"
  mkdir -p "${test_root}/${name}/usr/local"
  chmod 0775 "${test_root}/${name}/usr/local"
  GOS_TEST_OS="Linux" GOS_TEST_UID=0 GOS_TEST_ROOT_OWNED="${test_root}/${name}" \
    run_install "$name" "ok" "default"
  assert_status 0 "$status" "$name" "$output"
  assert_not_contains "$output" "gos-staging" "$name"
  assert_normalized_modes "$install_dir" "$name"
  pass "root sets explicit modes on Linux only where nobody else can plant a link"

  for scenario in user below-user shared missing link; do
    name="root_tmpdir_${scenario}"
    work_parent="${test_root}/${name}/home/tmp" root_owned="$test_root" expected_parent="/tmp"
    mkdir -p "$work_parent"
    tmpdir="$work_parent"
    case "$scenario" in
      user) root_owned="" ;;
      below-user) root_owned="$work_parent" ;;
      shared) chmod 0775 "$work_parent" ;;
      missing) tmpdir="${work_parent}/missing" ;;
      link)
        # A link can be repointed after the check, so only its target may be used.
        chmod 1777 "$work_parent"
        tmpdir="${test_root}/${name}/link" expected_parent="$work_parent"
        ln -s "$work_parent" "$tmpdir"
        ;;
    esac
    TMPDIR="$tmpdir" GOS_TEST_UID=0 GOS_TEST_ROOT_OWNED="$root_owned" run_install "$name" "ok" "default"
    assert_status 0 "$status" "$name" "$output"
    assert_new_install_active "$install_dir" "$name"
    if [ "$scenario" = "link" ]; then
      assert_not_contains "$output" "so root uses /tmp" "$name"
      assert_not_contains "$output" "${tmpdir}/" "$name"
    else
      warning="another account can change TMPDIR (${tmpdir}), so root uses /tmp"
      [ "$scenario" != "missing" ] || warning="TMPDIR (${tmpdir}) is not a directory, so root uses /tmp"
      assert_contains "$output" "$warning" "$name"
    fi
    assert_contains "$output" "root chown -Rh 0:0 ${expected_parent}/tmp." "$name"
    # A stderr file there could be swapped for a link that root then truncates.
    assert_not_contains "$output" "root mktemp -t" "$name"
    residue=$(find "$work_parent" -mindepth 1)
    [ -z "$residue" ] || fail "${name}: left behind ${residue}"
  done
  pass "a root run works only where root alone can change files"

  # gos moves its own TMPDIR, never the one a command it runs inherits.
  name="root_tmpdir_child"
  mkdir -p "${test_root}/${name}/versions"
  # shellcheck disable=SC2016 # Expands in the child.
  printf '#!/bin/sh\necho "child TMPDIR=$TMPDIR"\n' >"${test_root}/${name}/child"
  chmod +x "${test_root}/${name}/child"
  TMPDIR="${test_root}/${name}" GOS_TEST_UID=0 GOS_TEST_CHILD="${test_root}/${name}/child" \
    run_install "$name" "ok" "default" "${test_root}/${name}/versions"
  assert_status 0 "$status" "$name" "$output"
  assert_contains "$output" "TMPDIR (${test_root}/${name}), so root uses /tmp" "$name"
  assert_contains "$output" "child TMPDIR=${test_root}/${name}" "$name"
  pass "gos run keeps the caller's TMPDIR for the command when root installs elsewhere"

  name="root_chown_fail"
  create_old_install "${test_root}/${name}/usr/local/go"
  GOS_TEST_UID=0 GOS_TEST_CHOWN_MODE="fail" run_install "$name" "ok" "default"
  assert_status 1 "$status" "$name" "$output"
  assert_contains "$output" "failed to prepare a root-owned Go tree in" "$name"
  assert_contains "$output" "/stage/go." "$name staged tree"
  assert_old_install_intact "$install_dir" "$name"
  assert_no_backup_left "$install_dir" "$name"
  residue=$(find "${test_root}/${name}/usr/local" -mindepth 1 -maxdepth 1 ! -name go)
  [ -z "$residue" ] || fail "${name}: left behind ${residue}"
  pass "a root run that cannot set the owner leaves the previous install alone"

  name="root_planted_container"
  create_old_install "${test_root}/${name}/usr/local/go"
  GOS_TEST_UID=0 GOS_TEST_ROOT_OWNED="${test_root}/${name}" GOS_TEST_PLANT_IN_CONTAINER=1 \
    run_install "$name" "ok" "default"
  assert_status 1 "$status" "$name" "$output"
  assert_contains "$output" "failed to prepare a root-owned Go tree in" "$name"
  assert_old_install_intact "$install_dir" "$name"
  residue=$(find "${test_root}/${name}/usr/local" -mindepth 1 -maxdepth 1 ! -name go)
  [ -z "$residue" ] || fail "${name}: left behind ${residue}"
  pass "a root run refuses a container that another account wrote to"

  # What root creates must match the scan: in use during the install, and
  # residue once a failed cleanup strands it.
  for layout in flat side-by-side; do
    name="root_staging_scan_${layout}"
    root_owned="${test_root}/${name}" versions_dir="" tree="${test_root}/${name}/usr/local/go"
    if [ "$layout" = "side-by-side" ]; then
      versions_dir="${root_owned}/versions" tree="${root_owned}/versions/go1.21.6"
      mkdir -p "$versions_dir"
    fi
    GOS_TEST_UID=0 GOS_TEST_ROOT_OWNED="$root_owned" GOS_TEST_SCAN_SCRIPT="$script" GOS_TEST_RM_FAIL_GLOB="*.gos-staging.*" \
      run_install "$name" "ok" "default" "$versions_dir"
    assert_status 0 "$status" "$name" "$output"
    container=$(find "$root_owned" -name '*.gos-staging.*')
    case "$container" in "${tree}.gos-staging."*[0-9]) ;; *) fail "${name}: unexpected container: '${container}'" ;; esac
    assert_contains "$output" "Keeping staging directory at ${container}: a gos lock covers it." "$name during the install"
    assert_not_contains "$output" "Would remove orphaned staging" "$name during the install"
    report=$(PATH="$original_path" GOS_INSTALL_DIR="$install_dir" GOS_VERSIONS_DIR="$versions_dir" \
      GOS_CACHE_DIR="${case_dir}/cache" bash "$script" prune --rollback --json 2>/dev/null)
    assert_contains "$report" '"orphaned_staging_found":1,"orphaned_staging_removed":1' "$name after the install"
    [ ! -e "$container" ] || fail "${name}: prune --rollback retained ${container}"
    assert_new_install_active "$install_dir" "$name"
  done
  pass "the staging scan matches the containers a root run creates"

  if [ "$(id -u)" -ne 0 ]; then
    # A path test must not send root back to chown inside the container.
    name="root_unwritable_parent"
    create_old_install "${test_root}/${name}/usr/local/go"
    chmod u-w "${test_root}/${name}/usr/local"
    GOS_TEST_UID=0 run_install "$name" "ok" "protected-parent"
    chmod u+w "$protected_parent"
    chowned=$(printf '%s\n' "$output" | sed -n 's|^root chown ||p')
    case "$chowned" in
      *"$test_root/$name"* | *$'\n'*) fail "${name}: unexpected chown: '${chowned}'" ;;
      "-Rh 0:0 "*/stage/go) ;;
      *) fail "${name}: unexpected chown: '${chowned}'. Output: ${output}" ;;
    esac
    assert_status 0 "$status" "$name" "$output"
    assert_new_install_active "$install_dir" "$name"
    pass "a root run sets the owner in its own directory even when the parent looks read-only"
  else
    skip_assertion "root_unwritable_parent skipped: real root can write to a read-only parent"
  fi
else
  skip_assertion "root-run ownership cases skipped: this filesystem has no real symlinks or modes"
fi

create_old_install "${test_root}/rollback_mv_failure/usr/local/go"
run_install "rollback_mv_failure" "ok" "rollback-mv-fail"
assert_status 0 "$status" "rollback mv failure" "$output"
assert_new_install_active "$install_dir" "rollback mv failure"
assert_backup_left "$install_dir" "rollback mv failure"
assert_not_contains "$output" "Rollback available: gos rollback" "rollback mv failure output"
assert_contains "$output" "Warning: failed to save rollback installation" "rollback mv failure warning"
assert_contains "$output" "previous Go installation remains at:" "rollback mv failure backup"
assert_contains "$output" "sudo mv" "rollback mv failure manual command"
pass "rollback save mv failure keeps backup and avoids false availability"

create_old_install "${test_root}/rollback_rm_failure/usr/local/go"
mkdir -p "${test_root}/rollback_rm_failure/usr/local/go.gos-rollback"
run_install "rollback_rm_failure" "ok" "rollback-rm-fail"
assert_status 0 "$status" "rollback rm failure" "$output"
assert_new_install_active "$install_dir" "rollback rm failure"
assert_backup_left "$install_dir" "rollback rm failure"
assert_not_contains "$output" "Rollback available: gos rollback" "rollback rm failure output"
assert_contains "$output" "Warning: failed to remove existing rollback installation" "rollback rm failure warning"
assert_contains "$output" "previous Go installation remains at:" "rollback rm failure backup"
pass "rollback save rm failure keeps backup and avoids false availability"

# A validation failure after activation restores the backup; if that restore
# mv itself fails, the slot is empty and the backup intact, and only the EXIT
# trap can put it back. It used to be disarmed right after the failed restore.
create_old_install "${test_root}/restore_mv_failure/usr/local/go"
run_install "restore_mv_failure" "bad-go" "restore-mv-fail-once"
assert_nonzero_status "$status" "restore mv failure" "$output"
assert_contains "$output" "fake mv transient failure" "restore mv failure simulated"
assert_contains "$output" "restoring the previous one" "restore mv failure trap retry"
assert_old_install_intact "$install_dir" "restore mv failure"
assert_no_backup_left "$install_dir" "restore mv failure"
pass "EXIT trap retries a failed backup restore instead of being disarmed"

# TERM delivered while gos waits for the first backup mv is handled before the
# next shell statement. The trap must already know the backup path then.
create_old_install "${test_root}/install_interrupted_after_backup/usr/local/go"
run_install "install_interrupted_after_backup" "ok" "interrupt-after-backup"
assert_status 143 "$status" "install interrupted after backup" "$output"
assert_contains "$output" "restoring the previous one" "install interrupted after backup trap"
assert_old_install_intact "$install_dir" "install interrupted after backup"
assert_no_backup_left "$install_dir" "install interrupted after backup"
[ ! -d "${install_dir}.gos-lock" ] || fail "install interrupted after backup: lock left behind"
pass "install arms crash recovery before the backup rename starts"

# Across filesystems mv copies into the slot, so it can stop with the slot half
# full. The EXIT trap must empty it to restore the old Go, but never empty a slot
# that is complete or was already restored.
name="partial_slot"
create_old_install "${test_root}/${name}/usr/local/go"
GOS_TEST_MV_PARTIAL=term GOS_TEST_MV_PARTIAL_TARGET="${test_root}/${name}/usr/local/go" run_install "$name" "ok" "default"
assert_status 143 "$status" "$name" "$output"
assert_contains "$output" "restoring the previous one" "$name"
assert_old_install_intact "$install_dir" "$name"
assert_no_backup_left "$install_dir" "$name"
pass "interrupting a copy into the slot restores the old install"

name="partial_slot_new"
mkdir -p "${test_root}/${name}/usr/local"
GOS_TEST_MV_PARTIAL=term GOS_TEST_MV_PARTIAL_TARGET="${test_root}/${name}/usr/local/go" run_install "$name" "ok" "default"
assert_status 143 "$status" "$name" "$output"
[ ! -e "$install_dir" ] || fail "${name}: partial install left behind"
for mode in term fail; do
  name="partial_version_${mode}"
  versions_dir="${test_root}/${name}/versions"
  mkdir -p "$versions_dir" "${test_root}/${name}/usr/local"
  GOS_TEST_MV_PARTIAL="$mode" GOS_TEST_MV_PARTIAL_TARGET="${versions_dir}/go1.21.6" run_install "$name" "ok" "default" "$versions_dir"
  assert_nonzero_status "$status" "$name" "$output"
  [ ! -e "${versions_dir}/go1.21.6" ] || fail "${name}: partial version left behind"
done
pass "a copy that stops halfway leaves no partial first install or version"

name="partial_slot_restored"
create_old_install "${test_root}/${name}/usr/local/go"
GOS_TEST_MV_PARTIAL=fail GOS_TEST_MV_PARTIAL_TARGET="${test_root}/${name}/usr/local/go" run_install "$name" "ok" "interrupt-after-slot"
assert_status 143 "$status" "$name" "$output"
assert_contains "$output" "copy stopped halfway" "$name"
assert_old_install_intact "$install_dir" "$name"
assert_no_backup_left "$install_dir" "$name"
pass "an interrupt after a failed copy was rolled back keeps the restored install"

name="complete_slot"
create_old_install "${test_root}/${name}/usr/local/go"
run_install "$name" "ok" "interrupt-after-slot"
assert_status 143 "$status" "$name" "$output"
assert_new_install_active "$install_dir" "$name"
assert_backup_left "$install_dir" "$name"
pass "an interrupt after a complete move keeps the new install"

# gos rollback moves the active install aside and then the rollback into
# place; killed in between, the machine has no Go unless the EXIT trap
# restores the displaced install. Rollback never armed that trap.
run_rollback() {
  local name="$1" interrupt_point="${2:-before-restore}"
  case_dir="${test_root}/${name}"
  install_dir="${case_dir}/usr/local/go"
  output=""
  status=0
  mkdir -p "$(dirname "$install_dir")"
  create_old_install "$install_dir"
  mkdir -p "${install_dir}.gos-rollback/bin"
  printf '#!/usr/bin/env bash\necho "go version go1.19.0 darwin/arm64"\n' >"${install_dir}.gos-rollback/bin/go"
  chmod +x "${install_dir}.gos-rollback/bin/go"

  local kill_on_target="" kill_after_glob=""
  case "$interrupt_point" in
    before-restore) kill_on_target="$install_dir" ;;
    after-backup) kill_after_glob="*.gos-current.*" ;;
    *) fail "unknown rollback interrupt point: ${interrupt_point}" ;;
  esac

  set +e
  output="$(
    PATH="${fake_bin}:${original_path}" \
      GOS_INSTALL_DIR="$install_dir" \
      GOS_CACHE_DIR="${case_dir}/cache" \
      GOS_TEST_REAL_MKDIR="$real_mkdir" \
      GOS_TEST_REAL_MV="$real_mv" \
      GOS_TEST_REAL_RM="$real_rm" \
      GOS_TEST_REAL_LN="$real_ln" \
      GOS_TEST_REAL_CHMOD="$real_chmod" \
      GOS_TEST_MV_KILL_ON_TARGET="$kill_on_target" \
      GOS_TEST_MV_KILL_ONCE_MARKER="${case_dir}/mv-killed-once" \
      GOS_TEST_MV_KILL_AFTER_TARGET_GLOB="$kill_after_glob" \
      GOS_TEST_MV_KILL_AFTER_ONCE_MARKER="${case_dir}/mv-killed-after-once" \
      bash "$script" rollback 2>&1
  )"
  status=$?
  set -e
}

run_rollback "rollback_interrupted"
assert_status 143 "$status" "rollback interrupted" "$output"
assert_contains "$output" "restoring the previous one" "rollback interrupted trap"
assert_old_install_intact "$install_dir" "rollback interrupted"
[ -x "${install_dir}.gos-rollback/bin/go" ] || fail "rollback interrupted: rollback slot should be untouched"
current_backups=$(find "$(dirname "$install_dir")" -maxdepth 1 -name "go.gos-current.*" -print)
[ -z "$current_backups" ] || fail "rollback interrupted: displaced install left behind: ${current_backups}"
[ ! -d "${install_dir}.gos-lock" ] || fail "rollback interrupted: lock left behind"
pass "EXIT trap restores the active install when rollback is killed mid-swap"

run_rollback "rollback_interrupted_after_backup" "after-backup"
assert_status 143 "$status" "rollback interrupted after backup" "$output"
assert_contains "$output" "restoring the previous one" "rollback interrupted after backup trap"
assert_old_install_intact "$install_dir" "rollback interrupted after backup"
[ -x "${install_dir}.gos-rollback/bin/go" ] || fail "rollback interrupted after backup: rollback slot should be untouched"
current_backups=$(find "$(dirname "$install_dir")" -maxdepth 1 -name "go.gos-current.*" -print)
[ -z "$current_backups" ] || fail "rollback interrupted after backup: displaced install left behind: ${current_backups}"
[ ! -d "${install_dir}.gos-lock" ] || fail "rollback interrupted after backup: lock left behind"
pass "rollback arms crash recovery before the active-install rename starts"

# A repair in a root-owned versions tree is interrupted with the old version in
# its backup dir. The EXIT trap restores it through sudo, where a bare return on
# Bash 5 reports the signal's status instead of the command's.
case_dir="${test_root}/repair_interrupted_sudo"
install_dir="${case_dir}/usr/local/go"
versions_dir="${case_dir}/versions"
version_dir="${versions_dir}/go1.21.6"
archive="${case_dir}/go1.21.6.darwin-arm64.tar.gz"
mkdir -p "$(dirname "$install_dir")" "$versions_dir"
: >"${case_dir}/tar.log"
printf 'fake local archive\n' >"$archive"
create_old_install "$version_dir"
chmod u-w "$versions_dir"
if [ "$(id -u)" -ne 0 ] && [ ! -w "$versions_dir" ]; then
  set +e
  output="$(
    PATH="${fake_bin}:${original_path}" \
      GOS_INSTALL_DIR="$install_dir" \
      GOS_VERSIONS_DIR="$versions_dir" \
      GOS_CACHE_DIR="${case_dir}/cache" \
      GOS_TEST_TAR_LOG="${case_dir}/tar.log" \
      GOS_TEST_EXTRACT_MODE="ok" \
      GOS_TEST_REAL_MKDIR="$real_mkdir" \
      GOS_TEST_REAL_MV="$real_mv" \
      GOS_TEST_REAL_RM="$real_rm" \
      GOS_TEST_REAL_CHMOD="$real_chmod" \
      GOS_TEST_PROTECTED_PARENT="$versions_dir" \
      GOS_TEST_MV_KILL_ON_TARGET="$version_dir" \
      GOS_TEST_MV_KILL_ONCE_MARKER="${case_dir}/mv-killed-once" \
      bash "$script" install 1.21.6 --from-file "$archive" 2>&1
  )"
  status=$?
  set -e
  chmod u+w "$versions_dir"
  assert_status 143 "$status" "repair interrupted under sudo" "$output"
  assert_contains "$output" "sudo rm -rf ${version_dir}" "repair interrupted under sudo trap"
  assert_not_contains "$output" "could not restore" "repair interrupted under sudo"
  assert_old_install_intact "$version_dir" "repair interrupted under sudo"
  assert_no_backup_left "$version_dir" "repair interrupted under sudo"
  pass "an interrupted repair restores the previous version through sudo"
else
  chmod u+w "$versions_dir"
  skip_assertion "interrupted sudo repair case skipped: the versions dir stays writable"
fi

run_install "success_empty" "ok" "default"
assert_status 0 "$status" "success empty" "$output"
assert_new_install_active "$install_dir" "success empty"
assert_no_backup_left "$install_dir" "success empty"
pass "successful install works without previous install"

run_install "success_missing_parent" "ok" "missing-parent"
assert_status 0 "$status" "success missing parent" "$output"
assert_new_install_active "$install_dir" "success missing parent"
assert_no_backup_left "$install_dir" "success missing parent"
pass "successful install creates missing parent directory"

run_install "parent_creation_failure" "ok" "mkdir-fail"
assert_nonzero_status "$status" "parent creation failure" "$output"
assert_contains "$output" "failed to create parent directory" "parent creation failure"
assert_not_contains "$output" "Activating new Go installation" "parent creation failure"
if [ -e "$install_dir" ]; then
  fail "parent creation failure: install dir was created unexpectedly"
fi
if [ -s "$tar_log" ]; then
  fail "parent creation failure: extraction should not run when the install parent cannot be locked"
fi
pass "parent directory creation failure aborts before download or activation"

# Side-by-side post-validation TERM regression tests: once _gos_check_go_version
# passes inside _gos_activate_install, the replacement is committed and TERM
# during rollback save or same-link cleanup must not revert the new version tree.
post_val_symlink_probe="${test_root}/post-val-symlink-probe"
if ln -s "$script" "$post_val_symlink_probe" 2>/dev/null && [ -L "$post_val_symlink_probe" ]; then
  rm -f "$post_val_symlink_probe"

  # 1. TERM after saving *.gos-rollback while repairing an inactive version.
  case_dir="${test_root}/term_after_validation_rollback_save"
  install_dir="${case_dir}/usr/local/go"
  versions_dir="${case_dir}/versions"
  archive="${case_dir}/go1.21.6.darwin-arm64.tar.gz"
  tar_log="${case_dir}/tar.log"
  mkdir -p "$(dirname "$install_dir")" "$versions_dir"
  : >"$tar_log"
  printf 'fake local archive\n' >"$archive"
  create_old_install "${versions_dir}/go1.20.0"
  create_old_install "${versions_dir}/go1.21.6"
  printf '#!/usr/bin/env bash\necho "go version go1.21.6 darwin/arm64"\n' >"${versions_dir}/go1.21.6/bin/go"
  chmod +x "${versions_dir}/go1.21.6/bin/go"
  ln -s "${versions_dir}/go1.20.0" "$install_dir"

  set +e
  output="$(
    PATH="${fake_bin}:${original_path}" \
      GOS_INSTALL_DIR="$install_dir" \
      GOS_VERSIONS_DIR="$versions_dir" \
      GOS_CACHE_DIR="${case_dir}/cache" \
      GOS_TEST_TAR_LOG="$tar_log" \
      GOS_TEST_EXTRACT_MODE="ok" \
      GOS_TEST_REAL_MKDIR="$real_mkdir" \
      GOS_TEST_REAL_MV="$real_mv" \
      GOS_TEST_REAL_RM="$real_rm" \
      GOS_TEST_REAL_LN="$real_ln" \
      GOS_TEST_REAL_CHMOD="$real_chmod" \
      GOS_TEST_MV_KILL_AFTER_TARGET_GLOB="*.gos-rollback" \
      GOS_TEST_MV_KILL_AFTER_ONCE_MARKER="${case_dir}/mv-killed-after-once" \
      bash "$script" install 1.21.6 --from-file "$archive" 2>&1
  )"
  status=$?
  set -e
  assert_status 143 "$status" "term after validation (rollback save)" "$output"
  [ "$(cat "${versions_dir}/go1.21.6/VERSION_MARKER")" = "new" ] \
    || fail "term after validation (rollback save): committed new version tree was reverted"
  [ -L "$install_dir" ] && [ "$(readlink "$install_dir")" = "${versions_dir}/go1.21.6" ] \
    || fail "term after validation (rollback save): active symlink did not stay on go1.21.6"
  version_backups=$(find "$versions_dir" -maxdepth 1 -name "go1.21.6.gos-backup.*" -print)
  [ -n "$version_backups" ] || fail "term after validation (rollback save): expected replacement backup residue"
  [ ! -d "${install_dir}.gos-lock" ] || fail "term after validation (rollback save): lock left behind"
  pass "post-validation TERM during rollback save preserves committed version tree"

  # 2. TERM after rm -f of same-version symlink backup while repairing active version.
  case_dir="${test_root}/term_after_validation_same_link_rm"
  install_dir="${case_dir}/usr/local/go"
  versions_dir="${case_dir}/versions"
  archive="${case_dir}/go1.21.6.darwin-arm64.tar.gz"
  tar_log="${case_dir}/tar.log"
  mkdir -p "$(dirname "$install_dir")" "$versions_dir"
  : >"$tar_log"
  printf 'fake local archive\n' >"$archive"
  create_old_install "${versions_dir}/go1.21.6"
  printf '#!/usr/bin/env bash\necho "go version go1.21.6 darwin/arm64"\n' >"${versions_dir}/go1.21.6/bin/go"
  chmod +x "${versions_dir}/go1.21.6/bin/go"
  ln -s "${versions_dir}/go1.21.6" "$install_dir"

  set +e
  output="$(
    PATH="${fake_bin}:${original_path}" \
      GOS_INSTALL_DIR="$install_dir" \
      GOS_VERSIONS_DIR="$versions_dir" \
      GOS_CACHE_DIR="${case_dir}/cache" \
      GOS_TEST_TAR_LOG="$tar_log" \
      GOS_TEST_EXTRACT_MODE="ok" \
      GOS_TEST_REAL_MKDIR="$real_mkdir" \
      GOS_TEST_REAL_MV="$real_mv" \
      GOS_TEST_REAL_RM="$real_rm" \
      GOS_TEST_REAL_LN="$real_ln" \
      GOS_TEST_REAL_CHMOD="$real_chmod" \
      GOS_TEST_RM_KILL_AFTER_TARGET_GLOB="${install_dir}.gos-backup.*" \
      GOS_TEST_RM_KILL_AFTER_ONCE_MARKER="${case_dir}/rm-killed-after-once" \
      bash "$script" install 1.21.6 --from-file "$archive" 2>&1
  )"
  status=$?
  set -e
  assert_status 143 "$status" "term after validation (same-link rm)" "$output"
  [ "$(cat "${versions_dir}/go1.21.6/VERSION_MARKER")" = "new" ] \
    || fail "term after validation (same-link rm): committed new version tree was reverted"
  [ -L "$install_dir" ] && [ "$(readlink "$install_dir")" = "${versions_dir}/go1.21.6" ] \
    || fail "term after validation (same-link rm): active symlink did not stay on go1.21.6"
  version_backups=$(find "$versions_dir" -maxdepth 1 -name "go1.21.6.gos-backup.*" -print)
  [ -n "$version_backups" ] || fail "term after validation (same-link rm): expected replacement backup residue"
  [ ! -d "${install_dir}.gos-lock" ] || fail "term after validation (same-link rm): lock left behind"
  pass "post-validation TERM during same-link cleanup preserves committed version tree"

  # 5a. A pre-commit replacement failure (staged move or initial backup move)
  # leaves the version dir intact and disarmed, so later gos each iterations run.
  for fault in staged-move backup-move; do
    case_dir="${test_root}/no_activate_${fault}_fail"
    install_dir="${case_dir}/usr/local/go"
    versions_dir="${case_dir}/versions"
    tar_log="${case_dir}/tar.log"
    mkdir -p "$(dirname "$install_dir")" "${versions_dir}/go1.21.6/bin" "${versions_dir}/go1.20.0/bin"
    : >"$tar_log"
    printf 'old-incomplete\n' >"${versions_dir}/go1.21.6/VERSION_MARKER"
    printf 'old-1200\n' >"${versions_dir}/go1.20.0/VERSION_MARKER"
    fail_once_target="" fail_once_source=""
    if [ "$fault" = "staged-move" ]; then
      fail_once_target="${versions_dir}/go1.21.6"
    else
      fail_once_source="${versions_dir}/go1.21.6"
    fi
    set +e
    output="$(
      PATH="${fake_bin}:${original_path}" \
        GOS_INSTALL_DIR="$install_dir" \
        GOS_VERSIONS_DIR="$versions_dir" \
        GOS_CACHE_DIR="${case_dir}/cache" \
        GOS_TEST_TAR_LOG="$tar_log" \
        GOS_TEST_EXTRACT_MODE="ok" \
        GOS_TEST_REAL_MKDIR="$real_mkdir" \
        GOS_TEST_REAL_MV="$real_mv" \
        GOS_TEST_REAL_RM="$real_rm" \
        GOS_TEST_REAL_LN="$real_ln" \
        GOS_TEST_REAL_CHMOD="$real_chmod" \
        GOS_TEST_MV_FAIL_ONCE_TARGET="$fail_once_target" \
        GOS_TEST_MV_FAIL_ONCE_TARGET_MARKER="${case_dir}/mv-once-failed" \
        GOS_TEST_MV_FAIL_ONCE_SOURCE_GLOB="$fail_once_source" \
        GOS_TEST_MV_FAIL_ONCE_MARKER="${case_dir}/mv-once-failed" \
        bash "$script" each 1.21.6,1.20.0 -- true 2>&1
    )"
    status=$?
    set -e
    assert_nonzero_status "$status" "${fault} failure in gos each" "$output"
    assert_not_contains "$output" "pending replacement backup still armed" "${fault} failure must disarm the replacement"
    [ "$(cat "${versions_dir}/go1.21.6/VERSION_MARKER")" = "old-incomplete" ] \
      || fail "${fault} failure did not keep the previous version dir"
    [ "$(cat "${versions_dir}/go1.20.0/VERSION_MARKER")" = "new" ] \
      || fail "${fault} failure blocked the next gos each iteration. Output: ${output}"
    version_backups=$(find "$versions_dir" -maxdepth 1 -name "go1.2*.gos-backup.*" -print)
    [ -z "$version_backups" ] || fail "${fault} failure left replacement backup behind: ${version_backups}"
    [ ! -d "${install_dir}.gos-lock" ] || fail "${fault} failure left lock behind"
  done
  pass "pre-commit replacement failures restore and disarm before the next gos each iteration"

  # 5b. A failed restore keeps the lock for the EXIT trap's retry, releases it
  # afterwards, and blocks later gos each iterations from disarming the backup.
  case_dir="${test_root}/no_activate_restore_fail_loop"
  install_dir="${case_dir}/usr/local/go"
  versions_dir="${case_dir}/versions"
  tar_log="${case_dir}/tar.log"
  mkdir -p "$(dirname "$install_dir")" "${versions_dir}/go1.21.6/bin"
  : >"$tar_log"
  printf 'old-1216\n' >"${versions_dir}/go1.21.6/VERSION_MARKER"
  : >"${case_dir}/lock.log"
  set +e
  output="$(
    PATH="${fake_bin}:${original_path}" \
      GOS_INSTALL_DIR="$install_dir" \
      GOS_VERSIONS_DIR="$versions_dir" \
      GOS_CACHE_DIR="${case_dir}/cache" \
      GOS_TEST_TAR_LOG="$tar_log" \
      GOS_TEST_EXTRACT_MODE="ok" \
      GOS_TEST_REAL_MKDIR="$real_mkdir" \
      GOS_TEST_REAL_MV="$real_mv" \
      GOS_TEST_REAL_RM="$real_rm" \
      GOS_TEST_REAL_LN="$real_ln" \
      GOS_TEST_REAL_CHMOD="$real_chmod" \
      GOS_TEST_MV_FAIL_TARGET="${versions_dir}/go1.21.6" \
      GOS_TEST_MV_FAIL_LOCK_LOG="${case_dir}/lock.log" \
      bash "$script" each 1.21.6,1.20.0 -- true 2>&1
  )"
  status=$?
  set -e
  assert_nonzero_status "$status" "activate=false restore fail loop" "$output"
  assert_contains "$output" "could not restore ${versions_dir}/go1.21.6.gos-backup." "failed restore warning"
  assert_contains "$output" "pending replacement backup still armed at ${versions_dir}/go1.21.6.gos-backup." "loop guard rejects clobbering armed backup"
  [ ! -e "${versions_dir}/go1.20.0" ] || fail "loop guard let a later iteration install and disarm the backup"
  [ "$(tr '\n' ' ' <"${case_dir}/lock.log")" = "held held held " ] \
    || fail "replacement restore attempts must hold the lock: $(tr '\n' ' ' <"${case_dir}/lock.log")"
  version_backups=$(find "$versions_dir" -maxdepth 1 -name "go1.21.6.gos-backup.*" -print)
  [ -n "$version_backups" ] || fail "failed restore did not preserve original backup directory"
  [ ! -d "${install_dir}.gos-lock" ] || fail "failed restore aborted cleanup before releasing lock"
  pass "failed replacement restore releases locks and blocks later loop iterations from overwriting armed backup"
else
  skip_assertion "post-validation TERM cases skipped: this filesystem has no real symlinks"
fi

# 3. Post-validation rollback rotation mv failure degrades to warnings and keeps
# the validated rollback active; subsequent prune --rollback cleans up residue.
case_dir="${test_root}/rollback_rotation_mv_fail"
install_dir="${case_dir}/usr/local/go"
mkdir -p "$(dirname "$install_dir")"
create_old_install "$install_dir"
mkdir -p "${install_dir}.gos-rollback/bin"
printf '#!/usr/bin/env bash\necho "go version go1.19.0 darwin/arm64"\n' >"${install_dir}.gos-rollback/bin/go"
chmod +x "${install_dir}.gos-rollback/bin/go"
printf 'rollback-119\n' >"${install_dir}.gos-rollback/VERSION_MARKER"
set +e
output="$(
  PATH="${fake_bin}:${original_path}" \
    GOS_INSTALL_DIR="$install_dir" \
    GOS_CACHE_DIR="${case_dir}/cache" \
    GOS_TEST_REAL_MKDIR="$real_mkdir" \
    GOS_TEST_REAL_MV="$real_mv" \
    GOS_TEST_REAL_RM="$real_rm" \
    GOS_TEST_REAL_LN="$real_ln" \
    GOS_TEST_REAL_CHMOD="$real_chmod" \
    GOS_TEST_MV_FAIL_TARGET="${install_dir}.gos-rollback" \
    bash "$script" rollback 2>&1
)"
status=$?
set -e
assert_status 0 "$status" "rollback post-validation rotation mv failure" "$output"
assert_contains "$output" "Rolled back! go version go1.19.0 darwin/arm64" "rollback completed message"
assert_contains "$output" "Warning: failed to save rollback installation" "rollback rotation warning"
assert_contains "$output" "previous Go installation remains at: ${install_dir}.gos-current." "preserved current backup path"
assert_not_contains "$output" "Rollback available: gos rollback" "no false rollback availability on rotation failure"
[ "$(cat "${install_dir}/VERSION_MARKER")" = "rollback-119" ] || fail "rollback did not keep validated tree active"
current_backups=$(find "$(dirname "$install_dir")" -maxdepth 1 -name "go.gos-current.*" -print)
[ -n "$current_backups" ] || fail "expected preserved go.gos-current.<pid> residue"
set +e
output="$(
  PATH="${fake_bin}:${original_path}" \
    GOS_INSTALL_DIR="$install_dir" \
    GOS_CACHE_DIR="${case_dir}/cache" \
    GOS_TEST_REAL_MKDIR="$real_mkdir" \
    GOS_TEST_REAL_MV="$real_mv" \
    GOS_TEST_REAL_RM="$real_rm" \
    GOS_TEST_REAL_LN="$real_ln" \
    GOS_TEST_REAL_CHMOD="$real_chmod" \
    bash "$script" prune --rollback 2>&1
)"
status=$?
set -e
assert_status 0 "$status" "prune cleans preserved rollback current residue" "$output"
current_backups=$(find "$(dirname "$install_dir")" -maxdepth 1 -name "go.gos-current.*" -print)
[ -z "$current_backups" ] || fail "prune --rollback did not clean preserved current residue: ${current_backups}"
pass "post-validation rollback rotation failure degrades cleanly and prune --rollback cleans residue"

# 4. Rollback when GOS_INSTALL_DIR did not exist beforehand produces no spurious
# rotation warnings or Rollback available message.
case_dir="${test_root}/rollback_without_prior_install"
install_dir="${case_dir}/usr/local/go"
mkdir -p "${install_dir}.gos-rollback/bin"
printf '#!/usr/bin/env bash\necho "go version go1.19.0 darwin/arm64"\n' >"${install_dir}.gos-rollback/bin/go"
chmod +x "${install_dir}.gos-rollback/bin/go"
printf 'rollback-119\n' >"${install_dir}.gos-rollback/VERSION_MARKER"
set +e
output="$(
  PATH="${install_dir}/bin:${fake_bin}:${original_path}" \
    GOS_INSTALL_DIR="$install_dir" \
    GOS_CACHE_DIR="${case_dir}/cache" \
    GOS_TEST_REAL_MKDIR="$real_mkdir" \
    GOS_TEST_REAL_MV="$real_mv" \
    GOS_TEST_REAL_RM="$real_rm" \
    GOS_TEST_REAL_LN="$real_ln" \
    GOS_TEST_REAL_CHMOD="$real_chmod" \
    bash "$script" rollback 2>&1
)"
status=$?
set -e
assert_status 0 "$status" "rollback without prior GOS_INSTALL_DIR" "$output"
assert_contains "$output" "Rolled back! go version go1.19.0 darwin/arm64" "rollback without prior install output"
assert_not_contains "$output" "Warning:" "rollback without prior install must not warn"
assert_not_contains "$output" "Rollback available:" "rollback without prior install has no new rollback"
[ "$(cat "${install_dir}/VERSION_MARKER")" = "rollback-119" ] || fail "rollback without prior install did not restore tree"
pass "rollback without a prior GOS_INSTALL_DIR succeeds without spurious warnings"

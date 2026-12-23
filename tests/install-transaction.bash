#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/lib.bash
. "${repo_root}/tests/lib.bash"
script="${repo_root}/gos.sh"
test_root="$(mktemp -d)"
fake_bin="${test_root}/bin"
original_path="$PATH"
real_mkdir="$(command -v mkdir)"
real_mv="$(command -v mv)"
real_ln="$(command -v ln)"
real_rm="$(command -v rm)"
real_chmod="$(command -v chmod)"

cleanup() {
  rm -rf "$test_root"
}
trap cleanup EXIT

mkdir -p "$fake_bin"

cat >"${fake_bin}/uname" <<'FAKE_UNAME'
#!/usr/bin/env bash
set -euo pipefail

case "${1:-}" in
  -s) echo "Darwin" ;;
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

exec "$GOS_TEST_REAL_MKDIR" "$@"
FAKE_MKDIR

cat >"${fake_bin}/mv" <<'FAKE_MV'
#!/usr/bin/env bash
set -euo pipefail

source_path="${1:-}"
target_path="${2:-}"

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

# Deliver TERM while the parent shell is waiting for the first rename. Bash
# handles the deferred trap after this child exits but before the parent's next
# assignment, which proves the recovery variable was armed before mv started.
if [ -n "${GOS_TEST_MV_KILL_AFTER_TARGET_GLOB:-}" ] \
  && [ ! -e "$GOS_TEST_MV_KILL_AFTER_ONCE_MARKER" ]; then
  # shellcheck disable=SC2254 # The injected target glob is intentional.
  case "$target_path" in
    $GOS_TEST_MV_KILL_AFTER_TARGET_GLOB)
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
        [ "$status" -eq 0 ] || exit "$status"
      else
        "$GOS_TEST_REAL_MV" "$@"
      fi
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

cat >"${fake_bin}/chown" <<'FAKE_CHOWN'
#!/usr/bin/env bash
set -euo pipefail

if [ -n "${GOS_TEST_CHOWN_LOG:-}" ]; then
  printf 'chown %s\n' "$*" >>"$GOS_TEST_CHOWN_LOG"
fi

target=""
for arg in "$@"; do
  target="$arg"
done

if [ "${GOS_TEST_CHOWN_FAIL:-0}" = "1" ]; then
  echo "fake chown failure: $target" >&2
  exit 1
fi

if [ -n "${GOS_TEST_PROTECTED_PARENT:-}" ]; then
  case "$target" in
    "${GOS_TEST_PROTECTED_PARENT}"/*)
      if [ "${GOS_TEST_UNDER_SUDO:-}" != "1" ]; then
        echo "fake chown permission denied: $target" >&2
        exit 1
      fi
      ;;
  esac
fi

exit 0
FAKE_CHOWN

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
  "${fake_bin}/rm" "${fake_bin}/ln" "${fake_bin}/chown" "${fake_bin}/sudo"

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
    *)
      fail "unknown install kind: ${install_kind}"
      ;;
  esac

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
      bash "$script" install 1.21.6 2>&1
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
    sudo_in_versions_dir=$(printf '%s\n' "$output" | grep -E "^sudo (mkdir|mv|rm|chown|chmod|find) .*${sbs_versions_dir}" || true)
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
  else
    skip_assertion "mixed-layout sudo case skipped: this filesystem has no real symlinks"
  fi
else
  skip_assertion "protected-parent sudo cases skipped: running as root (id -u == 0) bypasses the read-only parent"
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
  PATH="${fake_bin}:${original_path}" \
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

assert_no_staging_left() {
  local target_path="$1" name="$2"
  local staging
  staging=$(find "$(dirname "$target_path")" -maxdepth 1 -name "$(basename "$target_path").gos-staging.*" -print)
  if [ -n "$staging" ]; then
    fail "${name}: staging path was left behind: ${staging}"
  fi
}

file_mode_octal() {
  stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1" 2>/dev/null
}

# Protected-parent ownership and permissions: staging container, chown 0:0,
# symlink-safe chmod normalization, failure/TERM cleanup, and user-owned skips.
protected_probe="${test_root}/protected-ownership-probe"
mkdir -p "$protected_probe"
chmod u-w "$protected_probe"
protected_writable="true"
[ -w "$protected_probe" ] || protected_writable="false"
chmod u+w "$protected_probe"
rmdir "$protected_probe"

if [ "$(id -u)" -ne 0 ] && [ "$protected_writable" = "false" ]; then
  # 1. Flat protected-parent install stages inside a 0700 sibling container,
  # normalizes ownership and permissions before backup/swap, and cleans up.
  create_old_install "${test_root}/protected_ownership_flat/usr/local/go"
  chmod u-w "${test_root}/protected_ownership_flat/usr/local"
  run_install "protected_ownership_flat" "ok" "protected-parent"
  chmod u+w "${test_root}/protected_ownership_flat/usr/local"
  assert_status 0 "$status" "protected ownership flat" "$output"
  assert_new_install_active "$install_dir" "protected ownership flat"
  assert_no_backup_left "$install_dir" "protected ownership flat"
  assert_no_staging_left "$install_dir" "protected ownership flat"
  assert_contains "$output" "sudo mkdir -m 0700 ${install_dir}.gos-staging." "protected flat staging mkdir"
  assert_contains "$output" "sudo chown -Rh 0:0 ${install_dir}.gos-staging." "protected flat chown"
  assert_contains "$output" "sudo find ${install_dir}.gos-staging." "protected flat find chmod"
  assert_contains "$output" "! -type l -exec chmod u+rwX,go+rX,go-w {} +" "protected flat symlink-safe chmod"
  mkdir_line=$(printf '%s\n' "$output" | grep -n "sudo mkdir -m 0700 ${install_dir}.gos-staging." | head -n 1 | cut -d: -f1)
  chown_line=$(printf '%s\n' "$output" | grep -n "sudo chown -Rh 0:0 ${install_dir}.gos-staging." | head -n 1 | cut -d: -f1)
  find_line=$(printf '%s\n' "$output" | grep -n "sudo find ${install_dir}.gos-staging." | head -n 1 | cut -d: -f1)
  backup_line=$(printf '%s\n' "$output" | grep -n "sudo mv ${install_dir} ${install_dir}.gos-backup." | head -n 1 | cut -d: -f1)
  activate_line=$(printf '%s\n' "$output" | grep -n "sudo mv ${install_dir}.gos-staging..*/go ${install_dir}" | head -n 1 | cut -d: -f1)
  if [ -z "$mkdir_line" ] || [ -z "$chown_line" ] || [ -z "$find_line" ] || [ -z "$backup_line" ] || [ -z "$activate_line" ] \
    || ! [ "$mkdir_line" -lt "$chown_line" ] || ! [ "$chown_line" -lt "$find_line" ] \
    || ! [ "$find_line" -lt "$backup_line" ] || ! [ "$backup_line" -lt "$activate_line" ]; then
    fail "protected ownership flat: unexpected step order (mkdir=${mkdir_line} chown=${chown_line} find=${find_line} backup=${backup_line} activate=${activate_line}). Output: ${output}"
  fi
  pass "protected-parent flat install normalizes ownership and permissions in a 0700 sibling container before swap"

  # 2. Under umask 077 with a non-escaping dangling symlink in the staged tree,
  # binaries become 755, regular files become 644, and dangling symlinks survive.
  case_dir="${test_root}/protected_umask_077"
  install_dir="${case_dir}/usr/local/go"
  protected_parent="$(dirname "$install_dir")"
  tar_log="${case_dir}/tar.log"
  mkdir -p "$protected_parent"
  : >"$tar_log"
  chmod u-w "$protected_parent"
  set +e
  output="$(
    umask 077
    PATH="${fake_bin}:${original_path}" \
      GOS_INSTALL_DIR="$install_dir" \
      GOS_CACHE_DIR="${case_dir}/cache" \
      GOS_TEST_TAR_LOG="$tar_log" \
      GOS_TEST_EXTRACT_MODE="ok" \
      GOS_TEST_STAGE_DANGLING_LINK="1" \
      GOS_TEST_REAL_MKDIR="$real_mkdir" \
      GOS_TEST_REAL_MV="$real_mv" \
      GOS_TEST_REAL_RM="$real_rm" \
      GOS_TEST_REAL_LN="$real_ln" \
      GOS_TEST_REAL_CHMOD="$real_chmod" \
      GOS_TEST_PROTECTED_PARENT="$protected_parent" \
      bash "$script" install 1.21.6 2>&1
  )"
  status=$?
  set -e
  chmod u+w "$protected_parent"
  assert_status 0 "$status" "protected umask 077 install" "$output"
  assert_new_install_active "$install_dir" "protected umask 077 install"
  assert_no_staging_left "$install_dir" "protected umask 077 install"
  bin_mode=$(file_mode_octal "${install_dir}/bin/go")
  file_mode=$(file_mode_octal "${install_dir}/VERSION_MARKER")
  dir_mode=$(file_mode_octal "$install_dir")
  [ "$bin_mode" = "755" ] || fail "protected umask 077: expected bin/go mode 755, got ${bin_mode}"
  [ "$file_mode" = "644" ] || fail "protected umask 077: expected VERSION_MARKER mode 644, got ${file_mode}"
  [ "$dir_mode" = "755" ] || fail "protected umask 077: expected install dir mode 755, got ${dir_mode}"
  [ -L "${install_dir}/dangling-link" ] || fail "protected umask 077: dangling symlink was not preserved"
  pass "protected-parent install normalizes umask 077 permissions without failing on dangling symlinks"

  # 3. Failed chown aborts before backup, removes staging, and preserves old install (flat).
  case_dir="${test_root}/protected_chown_fail_flat"
  install_dir="${case_dir}/usr/local/go"
  protected_parent="$(dirname "$install_dir")"
  tar_log="${case_dir}/tar.log"
  create_old_install "$install_dir"
  : >"$tar_log"
  chmod u-w "$protected_parent"
  set +e
  output="$(
    PATH="${fake_bin}:${original_path}" \
      GOS_INSTALL_DIR="$install_dir" \
      GOS_CACHE_DIR="${case_dir}/cache" \
      GOS_TEST_TAR_LOG="$tar_log" \
      GOS_TEST_EXTRACT_MODE="ok" \
      GOS_TEST_CHOWN_FAIL="1" \
      GOS_TEST_REAL_MKDIR="$real_mkdir" \
      GOS_TEST_REAL_MV="$real_mv" \
      GOS_TEST_REAL_RM="$real_rm" \
      GOS_TEST_REAL_LN="$real_ln" \
      GOS_TEST_REAL_CHMOD="$real_chmod" \
      GOS_TEST_PROTECTED_PARENT="$protected_parent" \
      bash "$script" install 1.21.6 2>&1
  )"
  status=$?
  set -e
  chmod u+w "$protected_parent"
  assert_nonzero_status "$status" "protected chown failure flat" "$output"
  assert_contains "$output" "failed to set root ownership" "protected chown failure flat error"
  assert_not_contains "$output" "gos-backup." "protected chown failure must happen before backup"
  assert_old_install_intact "$install_dir" "protected chown failure flat"
  assert_no_backup_left "$install_dir" "protected chown failure flat"
  assert_no_staging_left "$install_dir" "protected chown failure flat"
  [ ! -d "${install_dir}.gos-lock" ] || fail "protected chown failure flat: lock left behind"
  pass "failed chown cleans up staging and leaves previous flat install untouched"

  # 4. SIGTERM right after moving staged tree into sibling container cleans up staging via EXIT trap.
  case_dir="${test_root}/protected_term_after_staging"
  install_dir="${case_dir}/usr/local/go"
  protected_parent="$(dirname "$install_dir")"
  tar_log="${case_dir}/tar.log"
  kill_marker="${case_dir}/mv-killed-after-once"
  create_old_install "$install_dir"
  : >"$tar_log"
  chmod u-w "$protected_parent"
  set +e
  output="$(
    PATH="${fake_bin}:${original_path}" \
      GOS_INSTALL_DIR="$install_dir" \
      GOS_CACHE_DIR="${case_dir}/cache" \
      GOS_TEST_TAR_LOG="$tar_log" \
      GOS_TEST_EXTRACT_MODE="ok" \
      GOS_TEST_REAL_MKDIR="$real_mkdir" \
      GOS_TEST_REAL_MV="$real_mv" \
      GOS_TEST_REAL_RM="$real_rm" \
      GOS_TEST_REAL_LN="$real_ln" \
      GOS_TEST_REAL_CHMOD="$real_chmod" \
      GOS_TEST_PROTECTED_PARENT="$protected_parent" \
      GOS_TEST_MV_KILL_AFTER_TARGET_GLOB="*.gos-staging.*/go" \
      GOS_TEST_MV_KILL_AFTER_ONCE_MARKER="$kill_marker" \
      bash "$script" install 1.21.6 2>&1
  )"
  status=$?
  set -e
  chmod u+w "$protected_parent"
  assert_status 143 "$status" "SIGTERM after sibling staging" "$output"
  [ -e "$kill_marker" ] || fail "SIGTERM after sibling staging: kill marker was not written"
  assert_old_install_intact "$install_dir" "SIGTERM after sibling staging"
  assert_no_backup_left "$install_dir" "SIGTERM after sibling staging"
  assert_no_staging_left "$install_dir" "SIGTERM after sibling staging"
  [ ! -d "${install_dir}.gos-lock" ] || fail "SIGTERM after sibling staging: lock left behind"
  pass "SIGTERM after sibling staging cleans up .gos-staging via EXIT trap and preserves old install"

  # Side-by-side protected GOS_VERSIONS_DIR cases require real symlinks.
  sbs_ownership_probe="${test_root}/sbs-ownership-symlink-probe"
  if ln -s "$script" "$sbs_ownership_probe" 2>/dev/null && [ -L "$sbs_ownership_probe" ]; then
    rm -f "$sbs_ownership_probe"

    # 5. Protected GOS_VERSIONS_DIR side-by-side install runs sibling staging,
    # chown, and find/chmod before moving into version_dir and linking.
    case_dir="${test_root}/protected_sbs_versions"
    install_dir="${case_dir}/home/go"
    versions_dir="${case_dir}/opt/versions"
    version_dir="${versions_dir}/go1.21.6"
    tar_log="${case_dir}/tar.log"
    mkdir -p "$(dirname "$install_dir")" "$versions_dir"
    : >"$tar_log"
    chmod u-w "$versions_dir"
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
        GOS_TEST_PROTECTED_PARENT="$versions_dir" \
        bash "$script" install 1.21.6 2>&1
    )"
    status=$?
    set -e
    chmod u+w "$versions_dir"
    assert_status 0 "$status" "protected side-by-side versions install" "$output"
    [ -L "$install_dir" ] && [ "$(readlink "$install_dir")" = "$version_dir" ] \
      || fail "protected side-by-side versions: install_dir did not link to ${version_dir}"
    assert_new_install_active "$install_dir" "protected side-by-side versions"
    assert_no_staging_left "$version_dir" "protected side-by-side versions"
    assert_contains "$output" "sudo mkdir -m 0700 ${version_dir}.gos-staging." "protected sbs staging mkdir"
    assert_contains "$output" "sudo chown -Rh 0:0 ${version_dir}.gos-staging." "protected sbs chown"
    assert_contains "$output" "sudo find ${version_dir}.gos-staging." "protected sbs find chmod"
    pass "protected GOS_VERSIONS_DIR side-by-side install normalizes ownership and permissions before move"

    # 6. Failed chown during protected side-by-side replacement leaves old version intact.
    case_dir="${test_root}/protected_chown_fail_sbs"
    install_dir="${case_dir}/home/go"
    versions_dir="${case_dir}/opt/versions"
    version_dir="${versions_dir}/go1.21.6"
    archive="${case_dir}/go1.21.6.darwin-arm64.tar.gz"
    tar_log="${case_dir}/tar.log"
    mkdir -p "$(dirname "$install_dir")" "$versions_dir"
    : >"$tar_log"
    printf 'fake local archive\n' >"$archive"
    create_old_install "$version_dir"
    ln -s "$version_dir" "$install_dir"
    chmod u-w "$versions_dir"
    set +e
    output="$(
      PATH="${fake_bin}:${original_path}" \
        GOS_INSTALL_DIR="$install_dir" \
        GOS_VERSIONS_DIR="$versions_dir" \
        GOS_CACHE_DIR="${case_dir}/cache" \
        GOS_TEST_TAR_LOG="$tar_log" \
        GOS_TEST_EXTRACT_MODE="ok" \
        GOS_TEST_CHOWN_FAIL="1" \
        GOS_TEST_REAL_MKDIR="$real_mkdir" \
        GOS_TEST_REAL_MV="$real_mv" \
        GOS_TEST_REAL_RM="$real_rm" \
        GOS_TEST_REAL_LN="$real_ln" \
        GOS_TEST_REAL_CHMOD="$real_chmod" \
        GOS_TEST_PROTECTED_PARENT="$versions_dir" \
        bash "$script" install 1.21.6 --from-file "$archive" 2>&1
    )"
    status=$?
    set -e
    chmod u+w "$versions_dir"
    assert_nonzero_status "$status" "protected chown failure sbs" "$output"
    assert_contains "$output" "failed to set root ownership" "protected chown failure sbs error"
    assert_old_install_intact "$version_dir" "protected chown failure sbs"
    assert_no_backup_left "$version_dir" "protected chown failure sbs"
    assert_no_staging_left "$version_dir" "protected chown failure sbs"
    pass "failed chown cleans up staging and leaves previous side-by-side version untouched"

    # 7. Same-process retry after post-prepare final mv failure (gos each/bisect):
    # staging must be removed synchronously before the second call starts.
    case_dir="${test_root}/protected_same_pid_retry"
    install_dir="${case_dir}/home/go"
    versions_dir="${case_dir}/opt/versions"
    version_dir="${versions_dir}/go1.21.6"
    tar_log="${case_dir}/tar.log"
    sourceable_script="${case_dir}/gos-sourceable.bash"
    mkdir -p "$(dirname "$install_dir")" "$versions_dir"
    sed '$d' "$script" >"$sourceable_script"
    : >"$tar_log"
    chmod u-w "$versions_dir"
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
        GOS_TEST_PROTECTED_PARENT="$versions_dir" \
        GOS_TEST_MV_FAIL_ONCE_TARGET="$version_dir" \
        GOS_TEST_MV_FAIL_ONCE_TARGET_MARKER="${case_dir}/mv-fail-once" \
        bash -c '
          set -euo pipefail
          . "$1"
          if _gos_install_version 1.21.6 false false; then
            echo "first call unexpectedly succeeded" >&2
            exit 1
          fi
          if [ -e "${GOS_VERSIONS_DIR}/go1.21.6.gos-staging.$$" ]; then
            echo "staging leaked before retry" >&2
            exit 1
          fi
          if [ -n "${_GOS_STAGING_DIR:-}" ]; then
            echo "staging global still armed before retry" >&2
            exit 1
          fi
          _gos_install_version 1.21.6 false false
        ' _ "$sourceable_script" 2>&1
    )"
    status=$?
    set -e
    chmod u+w "$versions_dir"
    assert_status 0 "$status" "same-process retry after post-prepare mv failure" "$output"
    assert_new_install_active "$version_dir" "same-process retry after post-prepare mv failure"
    assert_no_staging_left "$version_dir" "same-process retry after post-prepare mv failure"
    pass "post-prepare mv failure cleans staging synchronously so same-process retries succeed"

    # 8. GOS_HOME (user-writable) uses zero sudo and zero chown calls.
    case_dir="${test_root}/user_gos_home_no_chown"
    gos_home_dir="${case_dir}/home/.gos"
    tar_log="${case_dir}/tar.log"
    chown_log="${case_dir}/chown.log"
    mkdir -p "$case_dir"
    : >"$tar_log"
    : >"$chown_log"
    set +e
    output="$(
      env -u GOS_INSTALL_DIR -u GOS_VERSIONS_DIR -u GOS_CACHE_DIR \
        PATH="${fake_bin}:${original_path}" \
        GOS_HOME="$gos_home_dir" \
        GOS_TEST_TAR_LOG="$tar_log" \
        GOS_TEST_CHOWN_LOG="$chown_log" \
        GOS_TEST_EXTRACT_MODE="ok" \
        GOS_TEST_REAL_MKDIR="$real_mkdir" \
        GOS_TEST_REAL_MV="$real_mv" \
        GOS_TEST_REAL_RM="$real_rm" \
        GOS_TEST_REAL_LN="$real_ln" \
        GOS_TEST_REAL_CHMOD="$real_chmod" \
        bash "$script" install 1.21.6 2>&1
    )"
    status=$?
    set -e
    assert_status 0 "$status" "GOS_HOME install" "$output"
    assert_new_install_active "${gos_home_dir}/go" "GOS_HOME install"
    assert_not_contains "$output" "sudo " "GOS_HOME install must not invoke sudo"
    [ ! -s "$chown_log" ] || fail "GOS_HOME install invoked chown: $(<"$chown_log")"
    pass "GOS_HOME user-owned install never invokes sudo or chown"
  else
    skip_assertion "protected side-by-side ownership cases skipped: this filesystem has no real symlinks"
  fi
else
  skip_assertion "protected-parent ownership cases skipped: read-only parent bit is not enforced"
fi

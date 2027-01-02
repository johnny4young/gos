#!/usr/bin/env bash
# gos — install and switch Go versions. One script, zero dependencies.
#
# Map (search for the "# ───" section headers; docs/ARCHITECTURE.md has the
# long version):
#   Helpers            configuration defaults, the EXIT trap, output/colour,
#                      path validation, downloads (_gos_http_get)
#   Go downloads feed  feed fetch and memo (_gos_feed_json), the jq/python3/grep
#                      parser cascade (_gos_feed_query), checksums and the
#                      archive cache, sudo (_gos_sudo_for), the mutation lock,
#                      activation (_gos_activate_install / _gos_install_version),
#                      project manifests, version ordering
#   Commands           one cmd_<name> per manifest entry, plus the hidden
#                      __commands / __versions / __project-version helpers,
#                      the embedded completions, and the command manifest
#   Entrypoint         _gos_preflight and main's dispatcher
# Capture the caller's shell options before enabling strict mode so `run` and
# `each` can restore them right before `exec` when SHELLOPTS was exported.
_GOS_CALLER_SET_E=0
_GOS_CALLER_SET_U=0
_GOS_CALLER_PIPEFAIL=0
case "$-" in *e*) _GOS_CALLER_SET_E=1 ;; esac
case "$-" in *u*) _GOS_CALLER_SET_U=1 ;; esac
case ":${SHELLOPTS:-}:" in *:pipefail:*) _GOS_CALLER_PIPEFAIL=1 ;; esac
set -euo pipefail

# Bash exports a local when it shadows an inherited exported name. Capture the
# caller's values before main/run/each declare locals, then restore them only at
# the child execution boundary. Arrays preserve empty values and embedded or
# trailing newlines without eval, parsing shell code, or adding an exec wrapper.
# Never restore GOS-owned state/configuration: cleanup traps still use it until
# exec, and re-importing caller-supplied paths could delete unrelated data.
_GOS_CHILD_ENV_NAMES=()
_GOS_CHILD_ENV_VALUES=()
_GOS_CHILD_ENV_CAPTURE_FAILED=0
_GOS_ARG_CMD=""
for _GOS_ARG_SCAN in "$@"; do
  case "$_GOS_ARG_SCAN" in
    --) break ;;
    -*) continue ;;
    *)
      _GOS_ARG_CMD="$_GOS_ARG_SCAN"
      break
      ;;
  esac
done
unset _GOS_ARG_SCAN
case "$_GOS_ARG_CMD" in
  run | each | bisect)
    if compgen -e >/dev/null 2>&1; then
      while IFS= read -r _GOS_CHILD_ENV_NAME; do
        case "$_GOS_CHILD_ENV_NAME" in PATH | GOROOT | SHELLOPTS | GOS_* | _GOS_* | _gos_*) continue ;; esac
        _GOS_CHILD_ENV_NAMES+=("$_GOS_CHILD_ENV_NAME")
        _GOS_CHILD_ENV_VALUES+=("${!_GOS_CHILD_ENV_NAME}")
      done < <(compgen -e)
    elif export -p >/dev/null 2>&1; then
      while IFS= read -r _GOS_EXPORT_LINE; do
        case "$_GOS_EXPORT_LINE" in
          'declare -x '*) _GOS_CHILD_ENV_NAME="${_GOS_EXPORT_LINE#declare -x }" ;;
          'export '*) _GOS_CHILD_ENV_NAME="${_GOS_EXPORT_LINE#export }" ;;
          *) continue ;;
        esac
        _GOS_CHILD_ENV_NAME="${_GOS_CHILD_ENV_NAME%%=*}"
        case "$_GOS_CHILD_ENV_NAME" in
          '' | *[!A-Za-z0-9_]* | [0-9]* | PATH | GOROOT | SHELLOPTS | GOS_* | _GOS_* | _gos_*) continue ;;
        esac
        case "$(declare -p "$_GOS_CHILD_ENV_NAME" 2>/dev/null || true)" in
          'declare -'*x*' '*)
            _GOS_CHILD_ENV_NAMES+=("$_GOS_CHILD_ENV_NAME")
            _GOS_CHILD_ENV_VALUES+=("${!_GOS_CHILD_ENV_NAME}")
            ;;
        esac
      done < <(export -p)
      unset _GOS_EXPORT_LINE
    else
      _GOS_CHILD_ENV_CAPTURE_FAILED=1
    fi
    ;;
esac
unset _GOS_ARG_CMD

GOS_VERSION="1.14.0"
# Single-knob side-by-side root on Unix (e.g. GOS_HOME="$HOME/.gos").
# Derives GOS_INSTALL_DIR, GOS_CACHE_DIR, and (on non-Windows when unset)
# GOS_VERSIONS_DIR unless individually overridden. Ignore Windows drive paths
# inherited from install.ps1 into Git Bash.
GOS_HOME="${GOS_HOME:-}"
_GOS_HOME_APPLIED="false"
while [ -n "$GOS_HOME" ] && [ "$GOS_HOME" != "/" ] && [ "$GOS_HOME" != "${GOS_HOME%/}" ]; do
  GOS_HOME="${GOS_HOME%/}"
done
if [ -n "$GOS_HOME" ]; then
  case "$GOS_HOME" in
    [A-Za-z]:\\* | [A-Za-z]:/* | \\\\*) ;;
    *)
      _gos_home_base="${GOS_HOME%/}"
      if [ -z "${GOS_INSTALL_DIR:-}" ]; then
        GOS_INSTALL_DIR="${_gos_home_base}/go"
        _GOS_HOME_APPLIED="true"
      fi
      if [ -z "${GOS_CACHE_DIR:-}" ]; then
        GOS_CACHE_DIR="${_gos_home_base}/cache"
        _GOS_HOME_APPLIED="true"
      fi
      if [ "${GOS_VERSIONS_DIR+x}" != "x" ]; then
        case "${OSTYPE:-}" in
          msys* | mingw* | cygwin*) ;;
          *)
            GOS_VERSIONS_DIR="${_gos_home_base}/versions"
            _GOS_HOME_APPLIED="true"
            ;;
        esac
      fi
      unset _gos_home_base
      ;;
  esac
fi
GOS_INSTALL_DIR="${GOS_INSTALL_DIR:-/usr/local/go}"
# Strip trailing slashes so sibling paths (backup, rollback) are computed as
# true siblings: /usr/local/go/ would otherwise yield /usr/local/go/.gos-backup.
while [ "$GOS_INSTALL_DIR" != "/" ] && [ "$GOS_INSTALL_DIR" != "${GOS_INSTALL_DIR%/}" ]; do
  GOS_INSTALL_DIR="${GOS_INSTALL_DIR%/}"
done
GOS_CACHE_DIR="${GOS_CACHE_DIR:-${XDG_CACHE_HOME:-${HOME:-/tmp}/.cache}/gos}"
while [ "$GOS_CACHE_DIR" != "/" ] && [ "$GOS_CACHE_DIR" != "${GOS_CACHE_DIR%/}" ]; do
  GOS_CACHE_DIR="${GOS_CACHE_DIR%/}"
done
# Optional HTTPS mirror for Go archive downloads (e.g. https://golang.google.cn/dl).
# Version/checksum metadata always comes from go.dev, so mirror bytes are still
# verified against the official checksums before activation.
GOS_DOWNLOAD_MIRROR="${GOS_DOWNLOAD_MIRROR:-}"
# Optional independent toolchain verification against the Go checksum database
# (set GOS_VERIFY=sumdb). Endpoints default to sum.golang.org / proxy.golang.org
# and are unaffected by GOS_DOWNLOAD_MIRROR.
GOS_VERIFY="${GOS_VERIFY:-}"
GOS_SUMDB_URL="${GOS_SUMDB_URL:-https://sum.golang.org}"
GOS_GOPROXY_URL="${GOS_GOPROXY_URL:-https://proxy.golang.org}"
# Optional Go architecture override (e.g. GOS_ARCH=arm64 or GOS_ARCH=amd64).
# When unset, gos detects the target architecture from uname -m and selects
# arm64 on macOS when running under Rosetta 2.
GOS_ARCH="${GOS_ARCH:-}"
# Discovery-only Go downloads feed cache TTL in seconds. Set to 0 to disable
# the on-disk feed cache and force discovery commands to fetch every run.
GOS_FEED_TTL="${GOS_FEED_TTL:-600}"
# Seconds to wait for each held mutation lock before failing with exit 5.
# 0 (default) fails fast; stale and foreign-host locks always fail fast.
GOS_LOCK_WAIT="${GOS_LOCK_WAIT:-0}"
# Opt-in side-by-side layout: when set, each Go version is installed under
# $GOS_VERSIONS_DIR/go<version> and GOS_INSTALL_DIR becomes a symlink to the
# active one, making version switches instant and enabling gos uninstall.
GOS_VERSIONS_DIR="${GOS_VERSIONS_DIR:-}"
while [ -n "$GOS_VERSIONS_DIR" ] && [ "$GOS_VERSIONS_DIR" != "/" ] && [ "$GOS_VERSIONS_DIR" != "${GOS_VERSIONS_DIR%/}" ]; do
  GOS_VERSIONS_DIR="${GOS_VERSIONS_DIR%/}"
done
GOS_RELEASE_REPO="johnny4young/gos"
GOS_RELEASE_BASE_URL="https://github.com/${GOS_RELEASE_REPO}/releases/latest/download"
GOS_RELEASE_SIGNER_WORKFLOW="${GOS_RELEASE_REPO}/.github/workflows/release.yml"
GOS_OUTPUT_JSON=0
GOS_JSON_REPORT_EMITTED=0
GOS_TMP_DIR=""
GOS_COMPLETED_PARTIAL=""
# gos install --from-file: a local archive (and optional digest) that replaces the download.
GOS_ARCHIVE_FROM_FILE=""
GOS_ARCHIVE_SHA256=""
GOS_LOCK_DIR=""
GOS_VERSIONS_LOCK_DIR=""
_GOS_LOCK_PID_WRITTEN="false"
_GOS_VERSIONS_LOCK_PID_WRITTEN="false"
_GOS_PARTIAL_LOCK_DIR=""
unset _GOS_EXEC_FORCE_LOCAL_TOOLCHAIN

# ─── Helpers ──────────────────────────────────────────────────────────────────

# Set while the previous installation sits in a backup dir during activation.
# The EXIT trap restores it if gos dies between the backup mv and the
# activation mv, so an interrupt cannot leave the machine with no Go at all.
GOS_ACTIVATION_BACKUP=""
GOS_REPLACEMENT_BACKUP=""
GOS_REPLACEMENT_TARGET=""
_GOS_FILLING_SLOT=""
_GOS_FILLING_FROM=""
_GOS_FILLING_BACKUP=""
GOS_SUDO_TARGET=""
_GOS_SUDO_ERR_FILE=""
_GOS_JSON_FD=1
_GOS_RESULT_ACTION="unchanged"
_GOS_RESULT_PREVIOUS=""
_GOS_SELF_UPDATE_STAGED=""
_GOS_SELF_UPDATE_SUDO="false"
_GOS_STAGING_DIR=""
_GOS_PREPARED_STAGE=""
_GOS_ATTESTATION_STATE=""
_GOS_ATTESTATION_DETAIL=""

# Create a lock's pid file with O_EXCL. This, not mkdir, decides who owns the
# lock: uutils mkdir can report success to two callers racing for one directory.
# Returns 1 if the file could not be created and 3 if it could not be written.
_gos_claim_pid_file() {
  (
    # An interrupt must not leave an empty pid file, which no process owns.
    trap '' HUP INT TERM
    set -o noclobber
    # shellcheck disable=SC2094 # rm deletes the file; nothing reads it.
    {
      printf '%s\n' "$$" || {
        rm -f "$1"
        exit 3
      }
    } >"$1"
  ) 2>/dev/null
}

# Create a lock directory and its pid file. Returns 1 if either could not be
# created, and 3 (keeping the directory) if the disk has no room for the pid.
_gos_create_partial_lock() {
  local status=0
  mkdir "$1" || return 1
  _gos_claim_pid_file "${1}/pid" || status=$?
  [ "$status" -ne 1 ] || rmdir "$1"
  return "$status"
}

# Create a partial lock or guard, calling $2 to clear a crashed one. Ignoring
# signals keeps an interrupt from leaving it without a pid. Returns 1 if another
# process has it, 3 as above, and 4 if nobody can create it: the disk is full or
# the cache is read-only.
_gos_take_partial_lock() {
  local status
  while :; do
    status=0
    (
      trap '' HUP INT TERM
      _gos_create_partial_lock "$1" || status=$?
      if [ "$status" -eq 1 ] && [ ! -e "$1" ] && [ ! -L "$1" ]; then
        # It was released just after our mkdir, unless another name fails too.
        status=5
        _gos_create_partial_lock "${1}.$$" || [ "$?" -eq 3 ] || status=4
        rm -f "${1}.$$/pid"
        rmdir "${1}.$$"
      fi
      exit "$status"
    ) 2>/dev/null || status=$?
    case "$status" in
      1)
        [ -n "${2:-}" ] && "$2" "$1" || return 1
        set -- "$1"
        ;;
      5) ;;
      *) return "$status" ;;
    esac
  done
}

_gos_is_minute_old() {
  local mtime now
  mtime=$(_gos_file_mtime "$1") || mtime=""
  now=$(date +%s 2>/dev/null) || now=""
  case "$mtime$now" in
    *[!0-9]*) return 1 ;;
  esac
  [ -n "$mtime" ] && [ -n "$now" ] && [ "$((now - mtime))" -ge 60 ]
}

# A partial lock or guard is left from a crash if its process is dead, or if it
# has had no pid for 60 seconds. Pass "aged" to apply the limit to a live pid too,
# which may be a reused one, and to a guard this user cannot read.
_gos_partial_lock_is_crashed() {
  local file="$1"
  [ ! -L "$1" ] || return 1
  case "$(_gos_lock_state "$1")" in
    stale\|*) return 0 ;;
    # gos 1.14 and older never write a pid in a guard, and download even if they
    # could not write the lock's.
    'held||'*) [ ! -e "${1%.lock}" ] || _gos_is_minute_old "${1%.lock}" || return 1 ;;
    held\|* | unreadable\|*) [ "${2:-}" = aged ] || return 1 ;;
    *) return 1 ;;
  esac
  [ ! -e "${1}/pid" ] || file="${1}/pid"
  _gos_is_minute_old "$file"
}

# Files that gos did not create, such as .DS_Store, go too: they would keep the
# guard, and nobody could reclaim its lock.
_gos_clear_crashed_reclaim_guard() {
  local guard="$1" pid_file="" file
  [ ! -e "${guard}/pid" ] || pid_file="${guard}/pid"
  _gos_partial_lock_is_crashed "$guard" "${2:-}" || return 1
  # A late process can take a new owner's pid: harmless, it works inside its guard.
  [ -z "$pid_file" ] || mv -f "$pid_file" "${guard}/old" 2>/dev/null || return 1
  for file in "$guard"/* "$guard"/.[!.]*; do
    # A pid that is here now belongs to a new owner.
    [ "$file" = "${guard}/pid" ] || rm -f "$file" 2>/dev/null || true
  done
  rmdir "$guard" 2>/dev/null
}

# Clear a crashed lock, or with $2 delete that .partial even if the lock cannot be
# cleared. Returns 1 if in use, 2 if it could not be removed and 4 if nobody can
# create the guard.
_gos_reclaim_stale_partial_lock() {
  local lock_dir="$1" partial="${2:-}" guard="${1}.reclaim" owner="$$" status=0 pid_file=""
  [ -d "$lock_dir" ] && [ ! -L "$lock_dir" ] || return 1
  _gos_take_partial_lock "$guard" _gos_clear_crashed_reclaim_guard || status=$?
  case "$status" in
    0) ;;
    3) owner="" ;;
    *) return "$status" ;;
  esac
  # Work from inside the guard: if another process cleared it, mv cannot write
  # "old" here and nothing is lost, even with a new guard at the same path.
  (
    cd "$guard" || exit 1
    _gos_read_first_line pid || true
    [ "$_GOS_FIRST_LINE" = "$owner" ] || exit 1
    status=1
    [ ! -e "${lock_dir}/pid" ] || pid_file="${lock_dir}/pid"
    if _gos_partial_lock_is_crashed "$lock_dir"; then
      status=2
      # A full disk can refuse the mv but not the rm.
      if [ -z "$partial" ] || mv -f "$partial" old \
        || { [ . -ef "$guard" ] && rm -f "$partial" 2>&3; }; then
        [ -z "$partial" ] || status=0
        if [ -z "$pid_file" ] || mv -f "$pid_file" old; then
          if rmdir "$lock_dir"; then
            status=0
          elif [ -n "$pid_file" ]; then
            mv -f old "$pid_file"
          fi
        fi
      fi
    fi
    rm -f old pid
    if [ . -ef "$guard" ]; then cd / && rmdir "$guard"; else status=1; fi
    exit "$status"
  ) 3>&2 2>/dev/null
}

_gos_acquire_partial_lock() {
  local status=0
  # Recorded first, so the EXIT trap releases it after an interrupt.
  _GOS_PARTIAL_LOCK_DIR="$1"
  _gos_take_partial_lock "$1" _gos_reclaim_stale_partial_lock || status=$?
  [ "$status" -ne 0 ] || return 0
  _GOS_PARTIAL_LOCK_DIR=""
  [ "$status" -ne 3 ] || rmdir "$1" 2>/dev/null || true
  return "$status"
}

_GOS_FIRST_LINE=""
# Read line 1 without forking sed, dropping NULs and a trailing CR; returns 1
# when there is nothing. Byte by byte and capped, because Bash 3.2 cuts a line
# at a NUL and strips a huge one very slowly.
_gos_read_first_line() {
  local char left=256
  _GOS_FIRST_LINE=""
  {
    while [ "$left" -gt 0 ] && IFS= read -r -d '' -n 1 char; do
      [ "$char" != $'\n' ] || break
      _GOS_FIRST_LINE="${_GOS_FIRST_LINE}${char}"
      left=$((left - 1))
    done <"$1"
  } 2>/dev/null
  _GOS_FIRST_LINE="${_GOS_FIRST_LINE%$'\r'}"
  [ -n "$_GOS_FIRST_LINE" ]
}

_gos_release_partial_lock() {
  local owner=""
  if [ -n "$_GOS_PARTIAL_LOCK_DIR" ] && [ -d "$_GOS_PARTIAL_LOCK_DIR" ] && [ ! -L "$_GOS_PARTIAL_LOCK_DIR" ]; then
    if [ -f "${_GOS_PARTIAL_LOCK_DIR}/pid" ] && _gos_read_first_line "${_GOS_PARTIAL_LOCK_DIR}/pid"; then
      owner="$_GOS_FIRST_LINE"
    fi
    if [ "$owner" = "$$" ]; then
      (
        # An interrupt between the two would leave a lock without a pid.
        trap '' HUP INT TERM
        rm -f "${_GOS_PARTIAL_LOCK_DIR}/pid"
        # Only an empty directory may go: another claim may be in it.
        rmdir "$_GOS_PARTIAL_LOCK_DIR"
      ) 2>/dev/null || true
    fi
  fi
  _GOS_PARTIAL_LOCK_DIR=""
}

# Remove a .partial, its lock or its reclaim guard. Returns 1 if it is in use and
# 2 if it could not be removed.
_gos_clean_partial() {
  local file="$1" dry_run="$2" lock_dir="${1%.lock}.lock" status=0 removed=0
  case "$file" in
    *.reclaim)
      _gos_partial_lock_is_crashed "$file" aged || return 1
      [ "$dry_run" = "true" ] || _gos_clear_crashed_reclaim_guard "$file" aged || return 2
      return 0
      ;;
  esac
  if [ "$dry_run" = "true" ]; then
    [ -e "$lock_dir" ] || return 0
    _gos_partial_lock_is_crashed "$lock_dir" || return 1
    [ ! -e "${lock_dir}.reclaim" ] || _gos_partial_lock_is_crashed "${lock_dir}.reclaim" aged
    return
  fi
  if [ "$file" = "$lock_dir" ]; then
    _gos_reclaim_stale_partial_lock "$lock_dir" || status=$?
    [ "$status" -ne 4 ] || status=2
    return "$status"
  fi
  # Delete only under the lock, or the guard of a crashed one: an install may be
  # writing to the file. Status 4 means that no install can lock it either.
  if _gos_partial_lock_is_crashed "$lock_dir"; then
    _gos_reclaim_stale_partial_lock "$lock_dir" "$file" || status=$?
    [ "$status" -eq 4 ] || return "$status"
  else
    _gos_acquire_partial_lock "$lock_dir" || status=$?
    case "$status" in
      0 | 4) ;;
      # No room for a pid, so the empty directory is the lock.
      3) mkdir "$lock_dir" 2>/dev/null || return 1 ;;
      *) return 1 ;;
    esac
  fi
  rm -f "$file" || removed=2
  _gos_release_partial_lock
  [ "$status" -ne 3 ] || rmdir "$lock_dir" 2>/dev/null || true
  return "$removed"
}

_gos_discard_completed_partial() {
  if [ -n "$GOS_COMPLETED_PARTIAL" ]; then
    rm -f "$GOS_COMPLETED_PARTIAL" || _gos_warning "could not remove completed partial at ${GOS_COMPLETED_PARTIAL}."
    GOS_COMPLETED_PARTIAL=""
  fi
  _gos_release_partial_lock
}

# Temp staging is cleaned from a trap so interrupted installs (Ctrl-C, kill)
# do not leak partially extracted archives.
_gos_cleanup_sudo_err_file() {
  if [ -n "$_GOS_SUDO_ERR_FILE" ] && [ -f "$_GOS_SUDO_ERR_FILE" ] && [ ! -L "$_GOS_SUDO_ERR_FILE" ]; then
    rm -f "$_GOS_SUDO_ERR_FILE"
  fi
  _GOS_SUDO_ERR_FILE=""
}

_gos_cleanup_staging_dir() {
  local dir="$_GOS_STAGING_DIR"
  if [ -n "$dir" ] && [ -d "$dir" ]; then
    _gos_sudo_for "$dir" rm -rf "$dir" 2>/dev/null \
      || _gos_warning "could not remove ${dir}; remove it with sudo rm -rf."
  fi
  # Disarm last, so the EXIT trap finishes an interrupted removal.
  _GOS_STAGING_DIR=""
}

_gos_cleanup_tmp() {
  local status=$?
  # A second signal would abort the cleanup and leave a lock behind.
  trap '' INT TERM HUP
  _gos_discard_partial_slot
  # Restore the backup only if the install slot is genuinely empty. -L catches a
  # side-by-side symlink backup (for which -d would be false) and guards against
  # clobbering a symlink that the activation step already managed to create.
  if [ -n "$GOS_ACTIVATION_BACKUP" ] \
    && { [ -e "$GOS_ACTIVATION_BACKUP" ] || [ -L "$GOS_ACTIVATION_BACKUP" ]; } \
    && [ ! -e "$GOS_INSTALL_DIR" ] && [ ! -L "$GOS_INSTALL_DIR" ]; then
    echo "Interrupted while switching Go installations; restoring the previous one..." >&2
    # The backup was created with sudo for root-owned installs (default
    # /usr/local/go), so a plain mv cannot restore it; escalate on failure or the
    # trap would leave the machine with no Go at all.
    if ! mv "$GOS_ACTIVATION_BACKUP" "$GOS_INSTALL_DIR" 2>/dev/null; then
      if [ "$(_gos_os)" != "windows" ] && command -v sudo &>/dev/null \
        && sudo mv "$GOS_ACTIVATION_BACKUP" "$GOS_INSTALL_DIR" 2>/dev/null; then
        :
      else
        _gos_warning "could not restore ${GOS_ACTIVATION_BACKUP}; move it back to ${GOS_INSTALL_DIR} manually."
      fi
    fi
  fi
  # A local repair of an existing version directory has its own transaction.
  _gos_restore_replacement_backup || true
  _gos_discard_completed_partial
  _gos_release_partial_lock
  if [ -n "$_GOS_SELF_UPDATE_STAGED" ] && [ -e "$_GOS_SELF_UPDATE_STAGED" ]; then
    if [ "$_GOS_SELF_UPDATE_SUDO" = "true" ]; then
      sudo rm -f "$_GOS_SELF_UPDATE_STAGED" 2>/dev/null || true
    else
      rm -f "$_GOS_SELF_UPDATE_STAGED" 2>/dev/null || true
    fi
  fi
  _GOS_SELF_UPDATE_STAGED=""
  _GOS_SELF_UPDATE_SUDO="false"
  if [ -n "$GOS_TMP_DIR" ] && [ -d "$GOS_TMP_DIR" ]; then
    rm -rf "$GOS_TMP_DIR"
  fi
  _gos_release_lock
  _gos_cleanup_sudo_err_file
  _gos_finish_status "$status"
}
trap _gos_cleanup_tmp EXIT

# Last step of the EXIT trap: promote a generic failure to its classified
# exit code, and under --json give parsers one error document on the original
# stdout (fd _GOS_JSON_FD; nothing was written there before). Interrupts
# (130/143) and successes pass through untouched.
_gos_finish_status() {
  local status="$1"
  if [ "$status" -eq 1 ] && [ -n "$GOS_EXIT_CODE" ]; then
    status="$GOS_EXIT_CODE"
  fi
  if [ "$status" -ne 0 ] && [ "$status" -ne 130 ] && [ "$status" -ne 143 ] \
    && _gos_json_enabled && [ "$GOS_JSON_REPORT_EMITTED" -eq 0 ]; then
    # External commands may fail without going through _gos_error. Keep the
    # machine contract in that case too; their diagnostic remains on stderr.
    printf '{"error":{"code":%s,"message":%s}}\n' \
      "$(_gos_json_string "${GOS_EXIT_CLASS:-failure}")" "$(_gos_json_string "${GOS_LAST_ERROR:-command failed with exit status ${status}.}")" >&"$_GOS_JSON_FD"
  fi
  [ "$status" -eq "$1" ] || exit "$status"
}
trap 'exit 130' INT
trap 'exit 143' TERM

_GOS_OS_CACHE=""
_GOS_ARCH_CACHE=""
_GOS_MACOS_VERSION_CACHE=""
_GOS_MACOS_VERSION_PROBED=0
_GOS_REQUIRED_MACOS=""
_GOS_MIN_MACOS_RESULT=""

# Warm OS detection lazily in the parent shell so subshells inherit it without
# paying for `uname -s` on commands that never inspect the host OS.
_gos_init_os() {
  [ -n "$_GOS_OS_CACHE" ] || _GOS_OS_CACHE=$(_gos_detect_os)
}

# Warm macOS version detection lazily in the parent shell so subshells inherit
# it without re-running sw_vers, including when sw_vers is missing or fails.
_gos_init_macos_version() {
  _gos_init_os
  if [ "$_GOS_MACOS_VERSION_PROBED" -eq 0 ]; then
    _GOS_MACOS_VERSION_PROBED=1
    if [ "$_GOS_OS_CACHE" = "darwin" ]; then
      _GOS_MACOS_VERSION_CACHE=$(_gos_detect_macos_version)
    else
      _GOS_MACOS_VERSION_CACHE=""
    fi
  fi
}

_gos_macos_version() {
  if [ "$_GOS_MACOS_VERSION_PROBED" -eq 0 ]; then
    _gos_init_macos_version
  fi
  if [ -n "$_GOS_MACOS_VERSION_CACHE" ]; then
    printf '%s\n' "$_GOS_MACOS_VERSION_CACHE"
  fi
}

_gos_detect_macos_version() {
  local version cr=$'\r' pattern='^[0-9]+(\.[0-9]+)*$'
  local LC_ALL=C
  [ "$(_gos_os)" = "darwin" ] || return 0
  version=$(SYSTEM_VERSION_COMPAT=0 sw_vers -productVersion 2>/dev/null) || return 0
  version="${version%"$cr"}"
  if [[ "$version" =~ $pattern ]]; then
    printf '%s\n' "$version"
  fi
}

# Minimum macOS version documented in the Go release notes for each Go minor,
# stored in _GOS_MIN_MACOS_RESULT (empty before Go 1.15) so feed scans avoid a
# subshell per version. Unlisted newer minors inherit the newest floor.
_gos_min_macos_for_go() {
  local LC_ALL=C pattern='^0*([0-9]+)\.0*([0-9]+)'
  _GOS_MIN_MACOS_RESULT=""
  [[ "${1#go}" =~ $pattern ]] || return 0
  case "${BASH_REMATCH[1]}.${BASH_REMATCH[2]}" in
    0.* | 1.[0-9] | 1.1[0-4]) ;;
    1.1[56]) _GOS_MIN_MACOS_RESULT="10.12" ;;
    1.1[789] | 1.20) _GOS_MIN_MACOS_RESULT="10.13" ;;
    1.2[12]) _GOS_MIN_MACOS_RESULT="10.15" ;;
    1.2[34]) _GOS_MIN_MACOS_RESULT="11" ;;
    1.2[56]) _GOS_MIN_MACOS_RESULT="12" ;;
    *) _GOS_MIN_MACOS_RESULT="13" ;;
  esac
}

# Compare macOS versions by major then minor; patch releases never move a floor.
_gos_macos_version_at_least() {
  local LC_ALL=C pattern='^0*([0-9]+)(\.0*([0-9]+))?'
  local actual_major actual_minor req_major req_minor
  [[ "$1" =~ $pattern ]] || return 1
  actual_major="${BASH_REMATCH[1]}"
  actual_minor="${BASH_REMATCH[3]:-0}"
  [[ "$2" =~ $pattern ]] || return 0
  req_major="${BASH_REMATCH[1]}"
  req_minor="${BASH_REMATCH[3]:-0}"
  if [ "$actual_major" != "$req_major" ]; then
    _gos_decimal_is_greater "$actual_major" "$req_major"
    return
  fi
  [ "$actual_minor" = "$req_minor" ] || _gos_decimal_is_greater "$actual_minor" "$req_minor"
}

_gos_platform_supports() {
  local version="$1" host_macos min_macos
  _GOS_REQUIRED_MACOS=""
  _gos_init_macos_version
  [ "$_GOS_OS_CACHE" = "darwin" ] || return 0
  host_macos="$_GOS_MACOS_VERSION_CACHE"
  [ -n "$host_macos" ] || return 0
  _gos_min_macos_for_go "$version"
  min_macos="$_GOS_MIN_MACOS_RESULT"
  [ -n "$min_macos" ] || return 0
  _GOS_REQUIRED_MACOS="$min_macos"
  _gos_macos_version_at_least "$host_macos" "$min_macos"
}

_gos_validate_platform_policy() {
  case "${GOS_ALLOW_UNSUPPORTED_OS:-}" in
    '' | 0 | 1) ;;
    *)
      _gos_fail usage "GOS_ALLOW_UNSUPPORTED_OS='${GOS_ALLOW_UNSUPPORTED_OS}' must be unset, '0', or '1'."
      return 1
      ;;
  esac
}

_gos_allow_unsupported_os() {
  [ "${GOS_ALLOW_UNSUPPORTED_OS:-}" = "1" ]
}

_gos_check_platform_support() {
  local version="$1"
  _gos_validate_platform_policy || return 1
  if _gos_platform_supports "$version"; then
    return 0
  fi
  if _gos_allow_unsupported_os; then
    _gos_warning "go${version} requires macOS ${_GOS_REQUIRED_MACOS} or later; this machine runs macOS ${_GOS_MACOS_VERSION_CACHE} (proceeding because GOS_ALLOW_UNSUPPORTED_OS=1)."
    return 0
  fi
  _gos_fail usage "go${version} requires macOS ${_GOS_REQUIRED_MACOS} or later; this machine runs macOS ${_GOS_MACOS_VERSION_CACHE}. Set GOS_ALLOW_UNSUPPORTED_OS=1 to force installation."
  return 1
}

_gos_os() {
  if [ -n "$_GOS_OS_CACHE" ]; then
    printf '%s\n' "$_GOS_OS_CACHE"
  else
    _gos_detect_os
  fi
}

_gos_detect_os() {
  case "$(uname -s)" in
    Darwin) echo "darwin" ;;
    Linux) echo "linux" ;;
    MINGW* | MSYS* | CYGWIN*) echo "windows" ;;
    # go.dev publishes current archives for the BSDs (verified through the
    # latest release), so map the ones whose uname -s is unambiguous. They use
    # the same unix install path as Linux (tar, optional sudo — never the
    # windows branch).
    FreeBSD) echo "freebsd" ;;
    OpenBSD) echo "openbsd" ;;
    NetBSD) echo "netbsd" ;;
    DragonFly) echo "dragonfly" ;;
    *) echo "unsupported" ;;
  esac
}

_GOS_SUPPORTED_ARCHES="amd64 arm64 386 armv6l ppc64le ppc64 s390x riscv64 loong64"

_gos_supported_arches_list() {
  printf '%s\n' "${_GOS_SUPPORTED_ARCHES// /, }"
}

_gos_validate_arch() {
  [ -n "${GOS_ARCH:-}" ] || return 0
  case "$GOS_ARCH" in
    *[[:space:]]*) ;;
    *)
      case " ${_GOS_SUPPORTED_ARCHES} " in
        *" ${GOS_ARCH} "*) return 0 ;;
      esac
      ;;
  esac
  _gos_fail usage "GOS_ARCH='${GOS_ARCH}' is not a supported Go architecture (supported: $(_gos_supported_arches_list))."
  return 1
}

# launchd and cron PATHs (/usr/bin:/bin) omit /usr/sbin, where macOS keeps sysctl.
_GOS_SYSCTL_FALLBACK="/usr/sbin/sysctl"

_gos_sysctl() {
  if command -v sysctl >/dev/null 2>&1; then
    sysctl "$@"
  else
    "$_GOS_SYSCTL_FALLBACK" "$@"
  fi
}

_gos_is_rosetta() {
  [ "$(_gos_os)" = "darwin" ] || return 1
  [ "$(_gos_sysctl -n sysctl.proc_translated 2>/dev/null)" = "1" ]
}

# Warm arch detection lazily in the parent shell so subshells inherit it
# without re-running uname -m (or sysctl under macOS Rosetta 2).
_gos_init_arch() {
  [ -n "${GOS_ARCH:-}" ] || [ -n "$_GOS_ARCH_CACHE" ] || _GOS_ARCH_CACHE=$(_gos_detect_arch)
}

# GOS_ARCH is validated up front by _gos_preflight and by doctor.
_gos_arch() {
  if [ -n "${GOS_ARCH:-}" ]; then
    printf '%s\n' "$GOS_ARCH"
  elif [ -n "$_GOS_ARCH_CACHE" ]; then
    printf '%s\n' "$_GOS_ARCH_CACHE"
  else
    _gos_detect_arch
  fi
}

# go.dev publishes darwin-arm64 archives from Go 1.16 on.
_gos_has_darwin_arm64() {
  ! _gos_go_version_is_newer 1.16 "$(_gos_go_version_major_minor "$1")"
}

# Arch of the archive that serves a version. Without GOS_ARCH, Apple Silicon
# falls back to amd64 (Rosetta 2) for releases with no arm64 build and for a
# local archive named as the amd64 one; the checksum is still that arch's own.
_gos_arch_for() {
  local version="$1" arch
  arch=$(_gos_arch)
  if [ -z "${GOS_ARCH:-}" ] && [ "$(_gos_os)/${arch}" = "darwin/arm64" ]; then
    if ! _gos_has_darwin_arm64 "$version" \
      || [ "${GOS_ARCHIVE_FROM_FILE##*/}" = "go${version}.darwin-amd64.tar.gz" ]; then
      arch="amd64"
    fi
  fi
  printf '%s\n' "$arch"
}

# GOARCH spells 32-bit ARM arm; gos and go.dev's Linux archives say armv6l.
_gos_goarch() {
  if [ "$1" = "armv6l" ]; then
    printf '%s\n' "arm"
  else
    printf '%s\n' "$1"
  fi
}

_gos_detect_arch() {
  local raw_arch
  raw_arch=$(uname -m)
  case "$raw_arch" in
    x86_64)
      if _gos_is_rosetta; then
        echo "arm64"
      else
        echo "amd64"
      fi
      ;;
    amd64) echo "amd64" ;;
    arm64 | aarch64) echo "arm64" ;;
    # Go ships a single 32-bit ARM build (armv6l); armv7l/armv8l CPUs run it.
    armv6l | armv7l | armv8l) echo "armv6l" ;;
    i386 | i486 | i586 | i686) echo "386" ;;
    # Non-x86 targets go.dev publishes archives for. loong64 is Go's name for
    # LoongArch, whose uname -m is loongarch64. Endianness-ambiguous MIPS is
    # left out on purpose — uname -m cannot tell mips from mipsle reliably.
    riscv64) echo "riscv64" ;;
    loongarch64 | loong64) echo "loong64" ;;
    ppc64le) echo "ppc64le" ;;
    ppc64) echo "ppc64" ;;
    s390x) echo "s390x" ;;
    *) echo "unsupported" ;;
  esac
}

_gos_ext() {
  [ "$(_gos_os)" = "windows" ] && echo "zip" || echo "tar.gz"
}

_gos_json_enabled() {
  [ "$GOS_OUTPUT_JSON" = "1" ]
}

_gos_json_escape() {
  # Bytes, so that the result does not depend on the caller's locale.
  local LC_ALL=C value="$1"
  value=${value//\\/\\\\}
  value=${value//\"/\\\"}
  value=${value//$'\n'/\\n}
  value=${value//$'\r'/\\r}
  value=${value//$'\t'/\\t}
  # Escape any other control, bidi or line separator character (a symlink target
  # or PATH entry can carry one) as \uXXXX. Only the rare string that contains
  # one pays for the per-byte loop.
  case "$value" in
    *[$'\001'-$'\037'$'\177']* | *$'\302'[$'\200'-$'\237']* | \
      *$'\342\200'[$'\250'-$'\256']* | *$'\342\201'[$'\246'-$'\251']*)
      local escaped="" char code i
      for ((i = 0; i < ${#value}; i++)); do
        char=${value:i:1}
        case "${value:i:3}" in
          [$'\001'-$'\037'$'\177']*)
            printf -v code '%d' "'$char"
            printf -v char '\\u%04x' "$code"
            ;;
          $'\302'[$'\200'-$'\237']*)
            printf -v code '%d' "'${value:i+1:1}"
            printf -v char '\\u%04x' "$((code & 255))"
            i=$((i + 1))
            ;;
          $'\342\200'[$'\250'-$'\256']* | $'\342\201'[$'\246'-$'\251']*)
            printf -v code '%d' "'${value:i+2:1}"
            code=$((code & 63))
            [ "${value:i+1:1}" = $'\200' ] || code=$((code + 64))
            printf -v char '\\u20%02x' "$code"
            i=$((i + 2))
            ;;
        esac
        escaped="${escaped}${char}"
      done
      value="$escaped"
      ;;
  esac
  printf '%s' "$value"
}

_gos_json_string() {
  printf '"'
  _gos_json_escape "$1"
  printf '"'
}

# Color is interactive-only: never under --json, NO_COLOR, GOS_NO_COLOR=1,
# TERM=dumb, or when the given file descriptor is not a terminal.
_gos_fd_color_enabled() {
  [ "${GOS_OUTPUT_JSON:-0}" != "1" ] || return 1
  [ -t "$1" ] || return 1
  [ -z "${NO_COLOR:-}" ] || return 1
  [ "${GOS_NO_COLOR:-0}" != "1" ] || return 1
  [ "${TERM:-}" != "dumb" ] || return 1
}

_gos_color_enabled() {
  _gos_fd_color_enabled 1
}

_gos_color_text() {
  local code="$1" text="$2"
  printf '\033[%sm%s\033[0m' "$code" "$text"
}

# Print external text on one line, with control, bidi, and line separator characters
# as `?`. A lone C1 byte stays, since UTF-8 letters contain the same bytes. Not with
# ${text//}, which takes Bash 3.2 minutes on long text.
_gos_printable() {
  local LC_ALL=C text="$1"
  case "$text" in
    *[$'\001'-$'\037'$'\177']* | *[$'\200'-$'\237']*) ;;
    *)
      printf '%s' "$text"
      return
      ;;
  esac
  printf '%s' "$text" | LC_ALL=C tr '\001-\037\177' '????????????????????????????????' \
    | LC_ALL=C sed $'s/\302[\200-\237]/?/g; s/\342\200[\250-\256]/?/g; s/\342\201[\246-\251]/?/g'
}

# Cut long external text, which Bash 3.2 is slow to substitute in. The mark keeps a cut
# version from looking valid, and no partial UTF-8 character is left before it.
_gos_cut_text() {
  local LC_ALL=C text="$1"
  if [ "${#text}" -gt 255 ]; then
    text="${text:0:255}"
    text="${text%"${text##*[!$'\200'-$'\377']}"}..."
  fi
  printf '%s' "$text"
}

# Print "<prefix><value><suffix>" with only the value colored when
# interactive color is enabled. Must be called at top level, never inside
# command substitution: there stdout is a pipe, so the TTY check in
# _gos_color_enabled would always disable color.
_gos_print_styled_value() {
  local code="$1" prefix="$2" value suffix
  value=$(_gos_printable "$3")
  suffix=$(_gos_printable "${4-}")
  if _gos_color_enabled; then
    printf '%s%s%s\n' "$prefix" "$(_gos_color_text "$code" "$value")" "$suffix"
  else
    printf '%s%s%s\n' "$prefix" "$value" "$suffix"
  fi
}

_gos_stderr_color_enabled() {
  _gos_fd_color_enabled 2
}

# Exit codes. 1 stays the generic failure; the classes below let scripts tell
# a typo from an outage from a tampered download. Documented in gos help,
# the man page (EXIT STATUS), and the README.
GOS_EXIT_USAGE=2        # invalid arguments or configuration
GOS_EXIT_NETWORK=3      # a download or feed fetch failed
GOS_EXIT_VERIFICATION=4 # a checksum or release could not be verified
GOS_EXIT_LOCK=5         # another gos holds the mutation lock
GOS_EXIT_PERMISSION=6   # writing the lock needs sudo, which failed or is unavailable
# Set by _gos_fail; the EXIT trap turns a run that failed with status 1 into
# this status, so the classification survives every `|| return 1` chain.
GOS_EXIT_CODE=""
GOS_EXIT_CLASS=""
GOS_LAST_ERROR=""

_gos_error() {
  local message="$1"
  GOS_LAST_ERROR="$message"
  message=$(_gos_printable "$message")
  if _gos_stderr_color_enabled; then
    printf '%s %s\n' "$(_gos_color_text 31 '✗')" "$(_gos_color_text 31 "Error: ${message}")" >&2
  else
    printf 'Error: %s\n' "$message" >&2
  fi
}

# Human progress lines for installs. They go to stdout for install/latest/use
# (scripts have always seen them there) but to stderr when the top-level
# command is run/each, whose stdout belongs to the command being run: an
# on-demand install must not corrupt `gos run 1.24 go env GOPATH > out`.
GOS_PROGRESS_FD=1
_gos_progress() {
  printf '%s\n' "$(_gos_printable "$*")" >&"$GOS_PROGRESS_FD"
}

# Report an error of a known class: usage, network, verification, lock, or
# permission. A drop-in for _gos_error (returns 0 so callers keep their return).
_gos_fail() {
  local class="$1" message="$2"
  case "$class" in
    usage) GOS_EXIT_CODE="$GOS_EXIT_USAGE" ;;
    network) GOS_EXIT_CODE="$GOS_EXIT_NETWORK" ;;
    verification) GOS_EXIT_CODE="$GOS_EXIT_VERIFICATION" ;;
    lock) GOS_EXIT_CODE="$GOS_EXIT_LOCK" ;;
    permission) GOS_EXIT_CODE="$GOS_EXIT_PERMISSION" ;;
    *)
      _gos_error "internal: unknown error class '${class}'."
      return 0
      ;;
  esac
  GOS_EXIT_CLASS="$class"
  _gos_error "$message"
}

_gos_warning() {
  local message
  message=$(_gos_printable "$1")
  if _gos_stderr_color_enabled; then
    printf '%s %s\n' "$(_gos_color_text 33 '!')" "$(_gos_color_text 33 "Warning: ${message}")" >&2
  else
    printf 'Warning: %s\n' "$message" >&2
  fi
}

# Recognize output mode without validating or consuming the arguments.
_gos_detect_json_args() {
  local arg
  for arg in "$@"; do
    if [ "$arg" = "--json" ]; then GOS_OUTPUT_JSON=1; fi
  done
}

# Parse the flags shared by commands that take only [--json]. Unknown arguments
# are rejected rather than silently ignored, so `gos check --bogus` errors like
# the hand-rolled parsers in list/env/prune already do.
_gos_set_json_from_args() {
  local arg
  for arg in "$@"; do
    case "$arg" in
      --json) GOS_OUTPUT_JSON=1 ;;
      *)
        _gos_fail usage "unexpected argument: ${arg}"
        return 1
        ;;
    esac
  done
}

# Silent syntax check shared by validation and `gos use <version|path>`.
_gos_version_syntax_is_valid() {
  local version="$1" LC_ALL=C
  local pattern='^[0-9]+\.[0-9]+(\.[0-9]+)?(rc[0-9]+|beta[0-9]+)?$'
  [[ "$version" =~ $pattern ]]
}

# Assign to $1 the Go release name for $2: drop a leading "go" and rewrite
# SemVer pre-releases (1.28.0-rc.1) to Go's 1.28rc1; keep anything else as is.
_gos_normalize_version() {
  local _gos_version="${2#go}" LC_ALL=C
  local _gos_pattern='^([0-9]+\.[0-9]+)(\.0)?-(rc|beta)\.?([0-9]+)$'
  if [[ "$_gos_version" =~ $_gos_pattern ]]; then
    _gos_version="${BASH_REMATCH[1]}${BASH_REMATCH[3]}${BASH_REMATCH[4]}"
  fi
  printf -v "$1" '%s' "$_gos_version"
}

# True for a version with a pre-release suffix (1.22.1-rc.1), but not for a path.
_gos_version_looks_like_prerelease() {
  local LC_ALL=C pattern='^[0-9]+\.[0-9]+(\.[0-9]+)?-([Rr][Cc]|[Bb][Ee][Tt][Aa]|[Aa][Ll][Pp][Hh][Aa]|[Pp][Rr][Ee])([^A-Za-z/][^/]*)?$'
  [[ "$1" =~ $pattern ]]
}

# Validate version string to prevent path traversal and URL injection.
# Accepts: 1.22, 1.22.0, 1.23rc1, 1.23beta2. $2 names the file it came from.
_gos_validate_version() {
  local version="$1" file="${2:-}"
  if ! _gos_version_syntax_is_valid "$version"; then
    _gos_fail usage "invalid version format '${version}'${file:+ in ${file}}."
    echo "Expected format: X.Y[.Z][rcN|betaN]  e.g. 1.22.0, 1.23rc1" >&2
    return 1
  fi
}

# Reject path values that are unsafe to interpolate or to feed to privileged
# rm -rf/mv. Shared by every user-controlled directory knob so a hardening added
# here can never drift between them. Shell metacharacters remain literal data.
# Usage: _gos_reject_unsafe_path <var-name> <value>
_gos_reject_unsafe_path() {
  local label="$1" value="$2"
  # Reject control characters that make paths ambiguous in logs and commands.
  case "$value" in
    *$'\n'* | *$'\r'* | *$'\t'*)
      _gos_fail usage "${label} must not contain control characters."
      return 1
      ;;
  esac
  # Reject . and .. components; without canonicalization they would let a path
  # like /usr/local/../../etc/go slip past the system-critical denylist.
  case "/${value}/" in
    *"/../"* | *"/./"*)
      _gos_fail usage "${label}='${value}' must not contain . or .. path components."
      return 1
      ;;
  esac
}

# Number of slashes in a path, without the tr | wc | tr pipeline.
_gos_path_depth() {
  local slashes="${1//[!\/]/}"
  printf '%s\n' "${#slashes}"
}

# dirname for absolute paths without the fork: the project-manifest walk
# runs it once per directory level on every prompt from the auto-switch hook.
_gos_dirname() {
  local path="$1"
  while [ "$path" != "/" ] && [ "$path" != "${path%/}" ]; do
    path="${path%/}"
  done
  case "$path" in
    */*)
      path="${path%/*}"
      printf '%s\n' "${path:-/}"
      ;;
    *) printf '.\n' ;;
  esac
}

# Guard against catastrophic rm -rf on dangerous paths.
_gos_validate_install_dir() {
  local dir="$1"
  # Reject empty
  if [ -z "$dir" ]; then
    _gos_fail usage "GOS_INSTALL_DIR is empty."
    return 1
  fi
  # Require an absolute path so install/cleanup never depends on the CWD
  case "$dir" in
    /*) ;;
    *)
      _gos_fail usage "GOS_INSTALL_DIR='${dir}' must be an absolute path."
      return 1
      ;;
  esac
  _gos_reject_unsafe_path "GOS_INSTALL_DIR" "$dir" || return 1
  # Reject known system-critical roots
  case "$dir" in
    / | /usr | /etc | /home | /var | /bin | /sbin | /lib | /opt | /tmp | /root | /sys | /proc | /dev)
      _gos_fail usage "GOS_INSTALL_DIR='${dir}' is a system-critical path. Refusing."
      return 1
      ;;
  esac
  # Require at least 2 path components (e.g. /usr/local/go, not /go)
  local depth
  depth=$(_gos_path_depth "$dir")
  if [ "$depth" -lt 2 ]; then
    _gos_fail usage "GOS_INSTALL_DIR='${dir}' is too shallow. Use a path like /usr/local/go."
    return 1
  fi
  # Require basename to contain "go" to prevent accidental misconfiguration
  local base
  base="${dir##*/}"
  case "$base" in
    *go*) ;;
    *)
      _gos_fail usage "GOS_INSTALL_DIR basename '${base}' does not contain 'go'. Refusing."
      return 1
      ;;
  esac
}

# Validate the optional side-by-side versions directory.
_gos_validate_versions_dir() {
  [ -z "$GOS_VERSIONS_DIR" ] && return 0
  _gos_init_os
  # Git Bash's ln -s copies instead of linking, which would silently turn
  # "instant switching" into full copies with broken uninstall semantics.
  if [ "$(_gos_os)" = "windows" ]; then
    _gos_fail usage "GOS_VERSIONS_DIR (side-by-side mode) requires real symlinks and is not supported on Git Bash. Use WSL, or unset GOS_VERSIONS_DIR."
    return 1
  fi
  case "$GOS_VERSIONS_DIR" in
    /*) ;;
    *)
      _gos_fail usage "GOS_VERSIONS_DIR='${GOS_VERSIONS_DIR}' must be an absolute path."
      return 1
      ;;
  esac
  _gos_reject_unsafe_path "GOS_VERSIONS_DIR" "$GOS_VERSIONS_DIR" || return 1

  local depth
  depth=$(_gos_path_depth "$GOS_VERSIONS_DIR")
  if [ "$depth" -lt 2 ]; then
    _gos_fail usage "GOS_VERSIONS_DIR='${GOS_VERSIONS_DIR}' is too shallow. Use a path like /home/user/.gos/versions."
    return 1
  fi

  # Version trees must stay outside the activation slot. If they are equal to
  # or nested below GOS_INSTALL_DIR, moving the current install aside during a
  # switch also moves the staged version that is about to be activated.
  if _gos_path_is_under "$GOS_VERSIONS_DIR" "$GOS_INSTALL_DIR"; then
    _gos_fail usage "GOS_VERSIONS_DIR='${GOS_VERSIONS_DIR}' must not equal or be inside GOS_INSTALL_DIR='${GOS_INSTALL_DIR}'."
    return 1
  fi
}

# The cache dir is user-controlled like the install and versions dirs and
# feeds mkdir -p, globbed rm -f, and JSON output, so it gets the same
# absolute-path and unsafe-component checks.
_gos_validate_cache_dir() {
  local depth
  case "$GOS_CACHE_DIR" in
    /*) ;;
    *)
      _gos_fail usage "GOS_CACHE_DIR='${GOS_CACHE_DIR}' must be an absolute path."
      return 1
      ;;
  esac
  _gos_reject_unsafe_path "GOS_CACHE_DIR" "$GOS_CACHE_DIR" || return 1
  # prune removes matching archive names directly under this directory. Do not
  # let a typo broaden that glob to a filesystem or system root shared with
  # unrelated software.
  case "$GOS_CACHE_DIR" in
    / | /usr | /etc | /home | /var | /bin | /sbin | /lib | /opt | /tmp | /root | /sys | /proc | /dev)
      _gos_fail usage "GOS_CACHE_DIR='${GOS_CACHE_DIR}' is a system-critical path. Refusing."
      return 1
      ;;
  esac
  depth=$(_gos_path_depth "$GOS_CACHE_DIR")
  if [ "$depth" -lt 2 ]; then
    _gos_fail usage "GOS_CACHE_DIR='${GOS_CACHE_DIR}' is too shallow. Use a path like /tmp/gos-cache."
    return 1
  fi
}

_gos_versions_mode() {
  [ -n "$GOS_VERSIONS_DIR" ]
}

# Validate GOS_INSTALL_DIR in a subshell so diagnostic callers do not mutate
# classified error globals when GOS_INSTALL_DIR is invalid.
_gos_install_dir_is_valid() {
  (_gos_validate_install_dir "$GOS_INSTALL_DIR") >/dev/null 2>&1
}

# Validate GOS_VERSIONS_DIR in a subshell so diagnostic callers do not mutate
# classified error globals when GOS_VERSIONS_DIR is invalid.
_gos_versions_dir_is_valid() {
  _gos_versions_mode && (_gos_validate_versions_dir) >/dev/null 2>&1
}

# Fail with the standard message when a side-by-side-only feature is used in
# the flat layout. Usage: _gos_require_versions_mode <what> [<hint line>]
_gos_require_versions_mode() {
  local what="$1" hint="${2:-}"
  _gos_versions_mode && return 0
  _gos_fail usage "${what} requires side-by-side mode (set GOS_VERSIONS_DIR)."
  [ -z "$hint" ] || echo "$hint" >&2
  return 1
}
# shellcheck disable=SC2016 # The hint shows the user the literal line to run.
GOS_VERSIONS_MODE_EXAMPLE='Example: export GOS_INSTALL_DIR="$HOME/.gos/go"; export GOS_VERSIONS_DIR="$HOME/.gos/versions"'

# True for a bare X.Y (no patch, no pre-release suffix), the form that names a
# minor rather than one release and has to be resolved before use.
_gos_version_is_bare_minor() {
  case "$1" in
    *rc* | *beta* | *.*.*) return 1 ;;
    *) return 0 ;;
  esac
}

# Warn when a mutating command would silently convert a side-by-side layout back
# to a flat install because GOS_VERSIONS_DIR is unset in this shell (e.g. a cron
# job or sudo shell that doesn't source the user's rc). Fires only when the
# install dir is a symlink into a gos-managed go<version> directory, so an
# unrelated manual symlink does not trigger it.
_gos_warn_orphaned_versions_link() {
  _gos_versions_mode && return 0
  [ -L "$GOS_INSTALL_DIR" ] || return 0
  local target base
  target=$(readlink "$GOS_INSTALL_DIR") || return 0
  base="${target##*/}"
  case "$base" in
    go[0-9]*)
      if _gos_validate_version "${base#go}" 2>/dev/null; then
        _gos_warning "${GOS_INSTALL_DIR} is a side-by-side symlink (-> ${target}) but GOS_VERSIONS_DIR is not set in this shell."
        echo "         Proceeding will convert it to a flat install; export GOS_VERSIONS_DIR to keep managing versions side by side." >&2
      fi
      ;;
  esac
  return 0
}

_gos_version_dir_for() {
  printf '%s/go%s' "$GOS_VERSIONS_DIR" "$1"
}

# Validate the optional archive download mirror without echoing it: the value may
# hold a secret. user:password@ stays accepted, unlike GOS_SUMDB_URL, because gos
# does not turn ~/.netrc on for the mirror.
_gos_validate_mirror() {
  [ -z "$GOS_DOWNLOAD_MIRROR" ] && return 0
  local LC_ALL=C authority
  case "$GOS_DOWNLOAD_MIRROR" in
    *[[:space:][:cntrl:]?#]*) ;;
    https://*)
      authority="${GOS_DOWNLOAD_MIRROR#https://}"
      authority="${authority%%/*}"
      case "$authority" in
        *@*@*) ;; # an unescaped '@' in the password; curl cuts at the first
        *) _gos_is_valid_https_base_url "https://${authority##*@}" && return 0 ;;
      esac
      ;;
  esac
  _gos_fail usage "GOS_DOWNLOAD_MIRROR must be an https:// base URL without a query, a fragment, spaces, or control characters; percent-encode special characters in the password."
  return 1
}

# Base URL that Go archives are downloaded from. The mirror only replaces the
# archive source; the version feed and checksum metadata still come from go.dev.
_gos_archive_base_url() {
  if [ -n "$GOS_DOWNLOAD_MIRROR" ]; then
    _gos_strip_trailing_slashes "$GOS_DOWNLOAD_MIRROR"
  else
    printf '%s' "https://go.dev/dl"
  fi
}

_gos_download_progress_enabled() {
  [ "${GOS_OUTPUT_JSON:-0}" != "1" ] || return 1
  [ -t 2 ] || return 1
}

# One place builds the curl/wget argument list for every download, so the
# hardening flags cannot drift between the archive and the metadata paths.
# Security: HTTPS integrity relies on the system CA certificate store. For
# hardened environments, set SSL_CERT_FILE or --cacert as needed.
# --proto-redir '=https' / --https-only disallow HTTP fallback via redirects.
# Metadata bodies are small and get a total --max-time; archives are large,
# so they abort when the transfer stalls below 1 KB/s for 30 s instead
# (--connect-timeout only bounds the handshake). wget's --timeout is already
# a per-read timeout. --compressed lets go.dev serve the JSON feed
# gzip-encoded (~4x smaller); for archives it is a no-op, and if a mirror
# ever sends Content-Encoding: gzip on one, curl restores the exact bytes the
# checksum is computed against. wget cannot resume with -O and cannot ask for
# compression portably, so it just fetches.
#
# Usage: _gos_http_get <url> [<output-file> [resume|netrc|no-netrc]]
# Without an output file the body goes to stdout under the metadata limits; "-"
# keeps the archive limits. Only "netrc" turns ~/.netrc on; a curlrc still can.
_GOS_WGET_STRICT_TLS=""

_gos_wget_supports_strict_tls() {
  if [ -z "$_GOS_WGET_STRICT_TLS" ]; then
    local help_out=""
    help_out=$(wget --help 2>&1) || true
    case "$help_out" in
      *--https-only*--secure-protocol* | *--secure-protocol*--https-only*)
        _GOS_WGET_STRICT_TLS="yes"
        ;;
      *)
        _GOS_WGET_STRICT_TLS="no"
        ;;
    esac
  fi
  [ "$_GOS_WGET_STRICT_TLS" = "yes" ]
}

_gos_http_get() {
  local url="$1" output="${2:-}" mode="${3:-}"
  if command -v curl &>/dev/null; then
    local -a args
    # Unbalanced []{} would otherwise make curl print the URL, password included.
    args=(--globoff --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 15)
    [ "$mode" = "netrc" ] && args=("${args[@]}" --netrc-optional)
    if [ -n "$output" ]; then
      args=("${args[@]}" --speed-limit 1024 --speed-time 30 --compressed)
      # A retry on stdout would append to the bytes already written.
      [ "$output" = "-" ] || args=("${args[@]}" --retry 2)
      [ "$mode" = "resume" ] && args=("${args[@]}" -C -)
      if _gos_download_progress_enabled; then
        args=("${args[@]}" --progress-bar -fSL)
      else
        args=("${args[@]}" -fsSL)
      fi
      curl "${args[@]}" -o "$output" "$url"
    else
      curl "${args[@]}" --max-time 60 --retry 2 --compressed -fsSL "$url"
    fi
  elif command -v wget &>/dev/null; then
    if ! _gos_wget_supports_strict_tls; then
      _gos_error "wget on PATH lacks --https-only/--secure-protocol (BusyBox wget?). Install curl or GNU wget."
      return 1
    fi
    local -a wget_args
    wget_args=(--https-only --secure-protocol=TLSv1_2 --timeout=15 --tries=3)
    # -e rather than --no-netrc, which GNU wget before 1.19.2 rejects.
    [ "$mode" != "netrc" ] && wget_args=("${wget_args[@]}" -e netrc=off)
    if [ -n "$output" ]; then
      if _gos_download_progress_enabled; then
        wget "${wget_args[@]}" -q --show-progress -O "$output" "$url"
      else
        wget "${wget_args[@]}" -qO "$output" "$url"
      fi
    else
      wget "${wget_args[@]}" -qO- "$url"
    fi
  else
    _gos_error "neither curl nor wget found. Install one and try again."
    return 1
  fi
}

# Download a URL to a file; "resume" continues a partial file.
_gos_download() {
  _gos_http_get "$1" "$2" "${3:-}"
}

# Download a URL to stdout.
_gos_download_stdout() {
  _gos_http_get "$1"
}

# Write at most <max> bytes of a body to a file without trusting its declared
# length. <target> is "" or "-", as for _gos_http_get. Returns 2 when the body
# is larger.
_gos_download_capped() {
  local url="$1" file="$2" max="$3" target="$4" mode="$5" rc=0 size
  (
    set -o pipefail
    _gos_http_get "$url" "$target" "$mode" | head -c "$((max + 1))"
  ) >"$file" || rc=1
  size=$(wc -c <"$file" | tr -d ' ') || return 1
  [ "$size" -le "$max" ] || return 2
  return "$rc"
}

# ─── Go downloads feed ────────────────────────────────────────────────────────
# The feed is fetched at most once per feed variant per run. Helpers that run
# inside command substitutions inherit a cache warmed in the parent shell, so
# commands like `gos latest` resolve version and checksum with one request.

GOS_FEED_JSON_DEFAULT=""
GOS_FEED_JSON_ALL=""
# Whether the memoized copy came from the on-disk TTL cache. Discovery
# lookups (resolving a bare minor, listing) may use the disk cache, but
# checksum lookups never trust it: a caller that asks for a fresh feed while
# the memo is disk-backed triggers a re-download.
GOS_FEED_JSON_DEFAULT_FROM_DISK=0
GOS_FEED_JSON_ALL_FROM_DISK=0

_gos_validate_feed_ttl() {
  case "$GOS_FEED_TTL" in
    '' | *[!0-9]*)
      _gos_fail usage "GOS_FEED_TTL='${GOS_FEED_TTL}' must be a non-negative integer number of seconds."
      return 1
      ;;
  esac
}

_gos_validate_lock_wait() {
  case "$GOS_LOCK_WAIT" in
    '' | *[!0-9]*)
      _gos_fail usage "GOS_LOCK_WAIT='${GOS_LOCK_WAIT}' must be a non-negative integer number of seconds."
      return 1
      ;;
  esac
}

_gos_feed_ttl_seconds() {
  local ttl="$GOS_FEED_TTL"
  _gos_validate_feed_ttl >/dev/null 2>&1 || return 1
  while [ "${#ttl}" -gt 1 ] && [ "${ttl#0}" != "$ttl" ]; do
    ttl="${ttl#0}"
  done
  printf '%s\n' "${ttl:-0}"
}

_gos_feed_cache_enabled() {
  local ttl
  ttl=$(_gos_feed_ttl_seconds) || return 1
  [ "$ttl" != "0" ]
}

_gos_feed_cache_path() {
  local include_all="$1"
  if [ "$include_all" = "true" ]; then
    printf '%s/feed-all.json' "$GOS_CACHE_DIR"
  else
    printf '%s/feed-default.json' "$GOS_CACHE_DIR"
  fi
}

_gos_file_mtime() {
  local file="$1"
  # GNU stat first: on GNU coreutils (Linux, Windows Git Bash) `-f` means
  # --file-system and would succeed with a non-mtime value, so a BSD-first form
  # never falls through and the feed cache is never honored. BSD stat rejects
  # `-c`, which lets it fall through to its own `-f` format.
  stat -c %Y "$file" 2>/dev/null || stat -f %m "$file" 2>/dev/null
}

# GNU stat first for the same reason as _gos_file_mtime.
_gos_path_uid() {
  local path="$1"
  stat -c %u "$path" 2>/dev/null || stat -f %u "$path" 2>/dev/null
}

_gos_path_mode() {
  local path="$1"
  # GNU stat first for the same reason as _gos_file_mtime.
  stat -c %a "$path" 2>/dev/null || stat -f %Lp "$path" 2>/dev/null
}

_gos_feed_cache_fresh() {
  local cache_file="$1" mtime now age ttl

  _gos_feed_cache_enabled || return 1
  ttl=$(_gos_feed_ttl_seconds) || return 1
  [ -f "$cache_file" ] && [ -r "$cache_file" ] || return 1
  mtime=$(_gos_file_mtime "$cache_file") || return 1
  case "$mtime" in '' | *[!0-9]*) return 1 ;; esac
  now=$(date +%s 2>/dev/null) || return 1
  age=$((now - mtime))
  [ "$age" -ge 0 ] || return 1
  [ "$age" = "$ttl" ] || _gos_decimal_is_greater "$ttl" "$age"
}

_gos_cached_feed_json() {
  local include_all="$1" cache_file
  cache_file=$(_gos_feed_cache_path "$include_all")
  _gos_feed_cache_fresh "$cache_file" || return 1
  cat "$cache_file"
}

_gos_write_feed_cache() {
  local include_all="$1" json="$2" cache_file tmp_file

  _gos_feed_cache_enabled || return 0
  # A captive portal answers 200 too; caching it would outlast the portal.
  [ -n "$(_gos_feed_versions "$json" 2>/dev/null)" ] || return 0
  cache_file=$(_gos_feed_cache_path "$include_all")
  if ! mkdir -p "$GOS_CACHE_DIR" 2>/dev/null; then
    _gos_warning "could not write Go downloads feed cache at ${GOS_CACHE_DIR}."
    return 0
  fi
  tmp_file=$(mktemp "${cache_file}.XXXXXX" 2>/dev/null) || {
    _gos_warning "could not write Go downloads feed cache at ${GOS_CACHE_DIR}."
    return 0
  }
  printf '%s\n' "$json" >"$tmp_file" || {
    rm -f "$tmp_file"
    _gos_warning "could not write Go downloads feed cache at ${GOS_CACHE_DIR}."
    return 0
  }
  mv "$tmp_file" "$cache_file" 2>/dev/null || {
    rm -f "$tmp_file"
    _gos_warning "could not write Go downloads feed cache at ${GOS_CACHE_DIR}."
    return 0
  }
}

_gos_feed_json() {
  local include_all="${1:-false}"
  local allow_disk_cache="${2:-false}" json

  if [ "$allow_disk_cache" = "true" ]; then
    _gos_validate_feed_ttl || return 1
  fi

  if [ "$include_all" = "true" ]; then
    if [ -z "$GOS_FEED_JSON_ALL" ] || { [ "$allow_disk_cache" != "true" ] && [ "$GOS_FEED_JSON_ALL_FROM_DISK" = "1" ]; }; then
      if [ "$allow_disk_cache" = "true" ] && json=$(_gos_cached_feed_json true); then
        GOS_FEED_JSON_ALL="$json"
        GOS_FEED_JSON_ALL_FROM_DISK=1
      else
        GOS_FEED_JSON_ALL=$(_gos_download_stdout 'https://go.dev/dl/?mode=json&include=all') || return 1
        GOS_FEED_JSON_ALL_FROM_DISK=0
        [ "$allow_disk_cache" = "true" ] && _gos_write_feed_cache true "$GOS_FEED_JSON_ALL"
      fi
    fi
    printf '%s\n' "$GOS_FEED_JSON_ALL"
  else
    if [ -z "$GOS_FEED_JSON_DEFAULT" ] || { [ "$allow_disk_cache" != "true" ] && [ "$GOS_FEED_JSON_DEFAULT_FROM_DISK" = "1" ]; }; then
      if [ "$allow_disk_cache" = "true" ] && json=$(_gos_cached_feed_json false); then
        GOS_FEED_JSON_DEFAULT="$json"
        GOS_FEED_JSON_DEFAULT_FROM_DISK=1
      else
        GOS_FEED_JSON_DEFAULT=$(_gos_download_stdout 'https://go.dev/dl/?mode=json') || return 1
        GOS_FEED_JSON_DEFAULT_FROM_DISK=0
        [ "$allow_disk_cache" = "true" ] && _gos_write_feed_cache false "$GOS_FEED_JSON_DEFAULT"
      fi
    fi
    printf '%s\n' "$GOS_FEED_JSON_DEFAULT"
  fi
}

# The downloads feed is parsed with jq, then python3, then a grep scrape.
# The choice is made once per run and every query goes through the same
# cascade, so the three parsers can no longer drift apart one query at a
# time (the python3 platforms branch shipped with a syntax error for months
# because nothing shared code with the jq branch that everyone ran).
GOS_FEED_PARSER=""
_gos_feed_parser() {
  if [ -z "$GOS_FEED_PARSER" ]; then
    if command -v jq &>/dev/null; then
      GOS_FEED_PARSER="jq"
    elif command -v python3 &>/dev/null; then
      GOS_FEED_PARSER="python3"
    else
      GOS_FEED_PARSER="grep"
    fi
  fi
}

# Query feed JSON read from stdin. Usage:
#   _gos_feed_query versions             bare versions (no "go" prefix), feed order
#   _gos_feed_query checksum <pkg>       sha256 of one archive filename (jq/python3 only)
#   _gos_feed_query platforms <goX.Y.Z>  sorted os/arch pairs with an archive
_gos_feed_query() {
  local kind="$1" arg="${2:-}"
  _gos_feed_parser
  # A body that is not the release array must fail; only bad entries are skipped.
  local jq_entries='if type == "array" then .[] | objects else error("unexpected feed") end'
  case "${kind}:${GOS_FEED_PARSER}" in
    versions:jq)
      jq -r "$jq_entries"' | .version | strings | select(. != "")' | sed 's/^go//'
      ;;
    versions:python3)
      python3 -c '
import json, sys

data = json.load(sys.stdin)
if not isinstance(data, list):
    sys.exit("unexpected feed")
for item in data:
    if not isinstance(item, dict):
        continue
    version = item.get("version")
    if isinstance(version, str) and version:
        print(version[2:] if version.startswith("go") else version)
'
      ;;
    versions:grep)
      # Last-resort text scraping; the character class keeps rc/beta suffixes.
      grep -o '"version": *"go[0-9][0-9A-Za-z.]*"' \
        | grep -o 'go[0-9][0-9A-Za-z.]*' \
        | sed 's/^go//'
      ;;
    checksum:jq)
      # objects/arrays/strings skip null and mistyped fields: jq would otherwise
      # abort before a later valid entry, or print "null".
      jq -r --arg pkg "$arg" \
        "$jq_entries"' | .files | arrays[] | objects | select(.filename == $pkg) | .sha256 | strings | select(. != "")'
      ;;
    checksum:python3)
      python3 -c '
import json, sys

pkg = sys.argv[1]
data = json.load(sys.stdin)
if not isinstance(data, list):
    sys.exit("unexpected feed")
for v in data:
    if not isinstance(v, dict):
        continue
    files = v.get("files")
    if not isinstance(files, list):
        continue
    for f in files:
        if isinstance(f, dict) and f.get("filename") == pkg:
            sha = f.get("sha256")
            if isinstance(sha, str) and sha:
                print(sha)
                sys.exit(0)
' "$arg"
      ;;
    checksum:grep)
      # The scrape does not read checksums; callers fall back to the .sha256
      # companion file (or fail closed under GOS_REQUIRE_CHECKSUM=feed).
      cat >/dev/null
      ;;
    platforms:jq)
      jq -r --arg version "$arg" \
        "$jq_entries"' | select(.version == $version) | .files | arrays[] | objects | select(.kind == "archive") | "\(.os | strings | select(. != ""))/\(.arch | strings | select(. != ""))"' \
        | sort -u
      ;;
    platforms:python3)
      python3 -c '
import json
import sys

version = sys.argv[1]
data = json.load(sys.stdin)
if not isinstance(data, list):
    sys.exit("unexpected feed")
platforms = set()
for item in data:
    if not isinstance(item, dict) or item.get("version") != version:
        continue
    files = item.get("files")
    if not isinstance(files, list):
        continue
    for file in files:
        if isinstance(file, dict) and file.get("kind") == "archive":
            os_name = file.get("os")
            arch_name = file.get("arch")
            if isinstance(os_name, str) and os_name and isinstance(arch_name, str) and arch_name:
                platforms.add("%s/%s" % (os_name, arch_name))
for platform in sorted(platforms):
    print(platform)
' "$arg"
      ;;
    platforms:grep)
      # Filter the scraped filenames to plain os/arch pairs: non-archive
      # entries (go1.x.src.tar.gz) pass through the sed unchanged and must not
      # leak into the output as bogus platforms.
      grep -o "${arg}\\.[^\"]*" \
        | sed -E "s/^${arg//./\\.}\\.([^-]+)-([^.]*)\\..*/\\1\\/\\2/" \
        | grep -E '^[a-z0-9]+/[a-z0-9]+$' \
        | sort -u
      ;;
    *)
      _gos_error "internal: unknown feed query '${kind}' for parser '${GOS_FEED_PARSER}'."
      return 1
      ;;
  esac | LC_ALL=C tr -d '\r' # Windows jq and python3 end lines with CRLF.
}

# Print bare version numbers (no "go" prefix) from feed JSON in feed order.
_gos_feed_versions() {
  printf '%s\n' "$1" | _gos_feed_query versions
}

_gos_latest_from_json() {
  local json="$1"
  [ -n "$json" ] || return 1
  _gos_feed_versions "$json" \
    | grep -E '^[0-9]+\.[0-9]+(\.[0-9]+)?$' \
    | _gos_sort_versions \
    | tail -1
}

_gos_fetch_latest() {
  local allow_disk_cache="${1:-false}"
  local json
  json=$(_gos_feed_json false "$allow_disk_cache") || return 1
  _gos_latest_from_json "$json"
}

_gos_resolved_latest=""
_gos_resolved_latest_from_all="false"

# Resolve the newest Go release from the feed that supports the host OS version.
# Runs in the parent shell so feed memoization and classified errors survive.
_gos_resolve_latest() {
  local include_pre="${1:-false}" allow_disk_cache="${2:-false}"
  local use_all="$include_pre" json versions pattern v latest_compatible=""
  local skipped_newest="" skipped_min_macos="" filter_platform="false"
  _gos_resolved_latest=""
  _gos_resolved_latest_from_all="false"

  _gos_validate_platform_policy || return 1
  _gos_init_macos_version
  if [ "$_GOS_OS_CACHE" = "darwin" ] && [ -n "$_GOS_MACOS_VERSION_CACHE" ] && ! _gos_allow_unsupported_os; then
    filter_platform="true"
  fi
  pattern='^[0-9]+\.[0-9]+(\.[0-9]+)?$'
  [ "$include_pre" != "true" ] || pattern='^[0-9]+\.[0-9]+(\.[0-9]+)?(rc[0-9]+|beta[0-9]+)?$'

  # The default feed only lists the two active minors; when neither supports the
  # host macOS, retry once with include=all so older machines still resolve.
  while :; do
    if ! _gos_feed_json "$use_all" "$allow_disk_cache" >/dev/null; then
      [ -n "$GOS_EXIT_CODE" ] || _gos_fail network "could not fetch latest version. Check your internet connection."
      return 1
    fi
    json="$GOS_FEED_JSON_DEFAULT"
    [ "$use_all" != "true" ] || json="$GOS_FEED_JSON_ALL"
    versions=$(_gos_feed_versions "$json" | grep -E "$pattern" | _gos_sort_versions) || versions=""
    if [ -z "$versions" ]; then
      _gos_fail network "could not fetch latest version. Check your internet connection."
      return 1
    fi
    while IFS= read -r v; do
      if [ "$filter_platform" != "true" ] || _gos_platform_supports "$v"; then
        latest_compatible="$v"
      else
        skipped_newest="$v"
        skipped_min_macos="$_GOS_REQUIRED_MACOS"
      fi
    done <<EOF_VERSIONS
$versions
EOF_VERSIONS
    if [ -n "$latest_compatible" ] || [ "$filter_platform" != "true" ] || [ "$use_all" = "true" ]; then
      break
    fi
    use_all="true"
  done

  if [ -z "$latest_compatible" ]; then
    _gos_fail usage "no Go release in the downloads feed supports macOS ${_GOS_MACOS_VERSION_CACHE} (newest available is go${skipped_newest}, which requires macOS ${skipped_min_macos} or later). Set GOS_ALLOW_UNSUPPORTED_OS=1 to allow unsupported releases."
    return 1
  fi
  # Floors only rise with the Go minor, so any skip means the newest was skipped.
  if [ -n "$skipped_newest" ]; then
    _gos_warning "skipping go${skipped_newest} (requires macOS ${skipped_min_macos} or later; this machine runs macOS ${_GOS_MACOS_VERSION_CACHE}); using latest compatible go${latest_compatible}. Set GOS_ALLOW_UNSUPPORTED_OS=1 to include unsupported releases."
  fi

  _gos_resolved_latest="$latest_compatible"
  _gos_resolved_latest_from_all="$use_all"
}

# Print the semantic maximum version of minor X.Y from feed JSON, or return 1
# when none matches.
_gos_newest_in_minor() {
  local LC_ALL=C json="$1" minor="$2" include_pre="${3:-false}"
  local minor_re='^[0-9]+\.[0-9]+$' escaped pattern resolved

  [ -n "$json" ] || return 1
  [[ "$minor" =~ $minor_re ]] || return 1

  escaped=${minor//./\\.}
  if [ "$include_pre" = "true" ]; then
    pattern="^${escaped}(\.[0-9]+)?(rc[0-9]+|beta[0-9]+)?$"
  else
    pattern="^${escaped}(\.[0-9]+)?$"
  fi
  resolved=$(
    _gos_feed_versions "$json" \
      | grep -E "$pattern" \
      | _gos_sort_versions \
      | tail -1
  ) || resolved=""

  [ -n "$resolved" ] || return 1
  printf '%s\n' "$resolved"
}

# Resolve a bare X.Y version to the newest matching release in the feed.
# Since Go 1.21 the first release of every minor ships as X.Y.0, so `gos
# install 1.22` (or a go.mod `go 1.22` directive) has no matching archive.
# Older minors did ship a bare X.Y release, which the feed also lists. Resolve
# the semantic maximum instead of depending on the feed's current ordering.
# Prints the input unchanged when it already has a patch or pre-release
# component, or when the feed is unavailable.
_gos_resolve_bare_minor() {
  local version="$1" include_pre="${2:-false}" json resolved

  if ! _gos_version_is_bare_minor "$version"; then
    printf '%s\n' "$version"
    return 0
  fi

  # Discovery only: the TTL disk cache is fine here (the checksum lookup that
  # follows always fetches fresh metadata), and it is what keeps
  # `gos install 1.24` from downloading the full release history every run.
  json=$(_gos_feed_json true true) || {
    printf '%s\n' "$version"
    return 0
  }
  resolved=$(_gos_newest_in_minor "$json" "$version" "$include_pre") || resolved=""

  if [ -n "$resolved" ]; then
    printf '%s\n' "$resolved"
  else
    printf '%s\n' "$version"
  fi
}

_gos_version_minor_line() {
  local version="${1#go}" core v_major v_minor
  core="${version%%beta*}"
  core="${core%%rc*}"
  IFS=. read -r v_major v_minor _ <<<"$core"
  printf '%s.%s\n' "$v_major" "$v_minor"
}

_gos_supported_minors_from_json() {
  local lines newest older
  lines=$(
    _gos_feed_versions "$1" 2>/dev/null \
      | grep -E '^[0-9]+\.[0-9]+(\.[0-9]+)?$' \
      | awk -F. '{ printf "%s.%s\n", $1, $2 }' \
      | _gos_sort_versions \
      | uniq \
      | tail -n 2
  ) || return 1
  newest="${lines##*$'\n'}"
  older="${lines%%$'\n'*}"
  [ -n "$older" ] && [ "$older" != "$newest" ] || return 1
  printf '%s|%s\n' "$newest" "$older"
}

# Print "<newest>|<older>" for the two supported stable Go major.minor lines,
# with a "|stale" suffix when read from a disk cache older than GOS_FEED_TTL.
# Reads only in-memory feed data or existing on-disk discovery caches; never
# contacts the network or mutates parent error state.
_gos_supported_minors() {
  local json file window
  for json in "${GOS_FEED_JSON_DEFAULT:-}" "${GOS_FEED_JSON_ALL:-}"; do
    [ -n "$json" ] && _gos_supported_minors_from_json "$json" && return 0
  done

  (_gos_validate_cache_dir >/dev/null 2>&1) || return 1
  (_gos_feed_cache_enabled >/dev/null 2>&1) || return 1
  # Prefer the small default feed (~20 KB) over the full history feed (~2 MB),
  # unless the full one is fresh and was fetched later.
  set -- "$(_gos_feed_cache_path false)" "$(_gos_feed_cache_path true)"
  if [ "$2" -nt "$1" ] && (_gos_feed_cache_fresh "$2"); then
    set -- "$2" "$1"
  fi
  for file in "$@"; do
    [ -f "$file" ] && [ -r "$file" ] || continue
    json=$(cat "$file" 2>/dev/null) && [ -n "$json" ] || continue
    window=$(_gos_supported_minors_from_json "$json") || continue
    (_gos_feed_cache_fresh "$file") || window="${window}|stale"
    printf '%s\n' "$window"
    return 0
  done
  return 1
}

# Set _GOS_SUPPORTED_MINORS to a fresh support window, fetching the default feed
# when no fresh cache has one or $1, the newest installed stable version, is from
# a later minor. Call it in the parent shell: a command substitution would lose
# the network exit code.
_GOS_SUPPORTED_MINORS=""
_gos_resolve_supported_minors() {
  local newest_installed="$1" window error
  _gos_validate_feed_ttl || return 1
  _GOS_SUPPORTED_MINORS=$(_gos_supported_minors) || _GOS_SUPPORTED_MINORS=""
  case "$_GOS_SUPPORTED_MINORS" in *'|stale') _GOS_SUPPORTED_MINORS="" ;; esac
  if [ -n "$_GOS_SUPPORTED_MINORS" ] && { [ -z "$newest_installed" ] \
    || ! _gos_go_version_is_newer "$(_gos_version_minor_line "$newest_installed")" "${_GOS_SUPPORTED_MINORS%%|*}"; }; then
    return 0
  fi

  # Skip the disk cache, and replace it only with a usable feed: a fresh but
  # broken file would otherwise fail every run until GOS_FEED_TTL expires.
  error="could not fetch the Go version list. Check your internet connection."
  if _gos_feed_json false >/dev/null; then
    if window=$(_gos_supported_minors_from_json "$GOS_FEED_JSON_DEFAULT"); then
      _gos_write_feed_cache false "$GOS_FEED_JSON_DEFAULT"
      _GOS_SUPPORTED_MINORS="$window"
      return 0
    fi
    error="could not determine supported Go versions from the go.dev feed."
  fi
  if [ -n "$_GOS_SUPPORTED_MINORS" ]; then
    _gos_warning "could not refresh the Go version list; using the cached one."
    return 0
  fi
  _gos_fail network "$error"
  return 1
}

# Report whether a Go version falls within the two supported stable release
# lines ("supported", "unsupported", or "unknown"). Offline-safe.
_gos_version_support() {
  local version="${1:-}" supported_minors="${2:-}"
  local v_line newest older stale=false
  version="${version#go}"

  if [ -z "$version" ] || [ "$version" = "none" ] || ! _gos_version_syntax_is_valid "$version"; then
    printf 'unknown\n'
    return 0
  fi

  if [ "$#" -lt 2 ]; then
    supported_minors=$(_gos_supported_minors) || {
      printf 'unknown\n'
      return 0
    }
  elif [ -z "$supported_minors" ]; then
    printf 'unknown\n'
    return 0
  fi

  newest="${supported_minors%%|*}"
  older="${supported_minors#*|}"
  case "$older" in *'|stale') stale=true older="${older%|stale}" ;; esac
  if [ -z "$newest" ] || [ -z "$older" ] || [ "$newest" = "$supported_minors" ]; then
    printf 'unknown\n'
    return 0
  fi

  v_line=$(_gos_version_minor_line "$version")
  if [ "$v_line" = "$newest" ] || [ "$v_line" = "$older" ] || _gos_go_version_is_newer "$v_line" "$newest"; then
    # Newer minors may have shipped since a stale feed was cached.
    if [ "$stale" = true ]; then
      printf 'unknown\n'
    else
      printf 'supported\n'
    fi
  else
    printf 'unsupported\n'
  fi
}

_gos_support_json_value() {
  case "${1:-}" in
    supported) printf 'true' ;;
    unsupported) printf 'false' ;;
    *) printf 'null' ;;
  esac
}

# Resolve the first working SHA256 command across Linux (sha256sum), macOS
# (shasum), FreeBSD/OpenBSD/DragonFly (sha256 -q), and NetBSD (cksum -a sha256 -q).
_gos_sha256_tool() {
  local empty_sha="e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
  if command -v sha256sum &>/dev/null; then
    printf '%s\n' "sha256sum"
  elif command -v shasum &>/dev/null; then
    printf '%s\n' "shasum -a 256"
  elif command -v sha256 &>/dev/null \
    && [ "$(printf '' | sha256 -q 2>/dev/null || true)" = "$empty_sha" ]; then
    printf '%s\n' "sha256 -q"
  elif command -v cksum &>/dev/null \
    && [ "$(printf '' | cksum -a sha256 -q 2>/dev/null || true)" = "$empty_sha" ]; then
    printf '%s\n' "cksum -a sha256 -q"
  else
    return 1
  fi
}

# Compute SHA256 checksum across Linux, macOS, and BSD toolchains.
# Callers must guard the substitution (|| actual_sha=""): under pipefail a
# present-but-broken tool makes it fail, and set -e would otherwise abort the
# install silently instead of reaching the "no hash output" handling.
_gos_sha256() {
  local file="$1" tool
  tool=$(_gos_sha256_tool) || {
    echo ""
    return 0
  }
  # shellcheck disable=SC2086
  $tool "$file" | cut -d' ' -f1
}

_gos_cache_path() {
  local pkg="$1"
  printf '%s/%s' "$GOS_CACHE_DIR" "$pkg"
}

# Publish a complete file by rename in the cache filesystem. Direct cp to the
# public name can expose incomplete bytes or overwrite an unrelated symlink
# target. The subshell owns its temporary file and cleanup, including signals.
_gos_store_cache() (
  local pkg="$1" archive="$2" expected_sha="$3"
  local cache_file tmp_file=""

  [ -n "$expected_sha" ] || return 0
  cache_file=$(_gos_cache_path "$pkg")
  trap '[ -z "$tmp_file" ] || rm -f "$tmp_file"' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM

  # Keep XXXXXX last for both BSD and GNU mktemp; prune reclaims crash residue.
  # mktemp creates 0600, so restore the umask mode a shared cache relies on.
  if mkdir -p "$GOS_CACHE_DIR" 2>/dev/null && [ ! -d "$cache_file" ] \
    && tmp_file=$(mktemp "${cache_file}.partial.XXXXXX" 2>/dev/null) \
    && cp "$archive" "$tmp_file" 2>/dev/null \
    && chmod "$(printf '%o' $((0666 & ~$(umask))))" "$tmp_file" 2>/dev/null \
    && [ ! -d "$cache_file" ] && mv -f "$tmp_file" "$cache_file" 2>/dev/null; then
    return 0
  fi

  _gos_warning "could not write Go archive cache at ${GOS_CACHE_DIR}."
)

# Validate a private snapshot of the cache entry. Hashing and extracting the
# same private file prevents concurrent cache writes from changing trusted bytes.
_gos_try_cache() {
  local pkg="$1" expected_sha="$2" cache_file="$3" snapshot="$4"
  local actual_sha

  [ -f "$cache_file" ] || return 1

  if [ -z "$expected_sha" ]; then
    _gos_warning "cached ${pkg} was not reused because checksum metadata is unavailable."
    return 1
  fi

  if ! cp "$cache_file" "$snapshot" 2>/dev/null; then
    _gos_warning "cached ${pkg} could not be read; downloading a fresh archive."
    return 1
  fi

  actual_sha=$(_gos_sha256 "$snapshot") || actual_sha=""
  if [ -z "$actual_sha" ]; then
    _gos_warning "cached ${pkg} was not reused because no SHA256 tool output was available."
    return 1
  fi

  if [ "$actual_sha" != "$expected_sha" ]; then
    _gos_warning "cached ${pkg} checksum mismatch; downloading a fresh archive."
    return 1
  fi

  _gos_progress "Using cached ${pkg}."
}

# Fetch expected SHA256 for a package filename from the Go API.
# Uses jq if available, falls back to python3 (always present on macOS).
_gos_has_checksum_parser() {
  _gos_feed_parser
  [ "$GOS_FEED_PARSER" != "grep" ]
}

_gos_strip_trailing_slashes() {
  local val="$1"
  while [ -n "$val" ] && [ "$val" != "${val%/}" ]; do
    val="${val%/}"
  done
  printf '%s' "$val"
}

_gos_sumdb_base_url() {
  _gos_strip_trailing_slashes "$GOS_SUMDB_URL"
}

_gos_goproxy_base_url() {
  _gos_strip_trailing_slashes "$GOS_GOPROXY_URL"
}

# Host of a validated base URL, lowercased, without its port or trailing dot.
_gos_url_host() {
  local host="${1#https://}"
  host="${host%%/*}"
  host="${host%%:*}"
  printf '%s' "${host%.}" | LC_ALL=C tr '[:upper:]' '[:lower:]'
}

# curl expands globs and maps Unicode, which can spell a public host, so netrc is
# only for a plainly written host that is not public.
_gos_url_may_use_netrc() {
  local LC_ALL=C re='^https://([0-9A-Za-z._-]+|\[[0-9A-Fa-f]*:[0-9A-Za-z:.%]*\])(:[0-9]+)?(/|$)'
  [[ "$1" =~ $re ]] || return 1
  case "$(_gos_url_host "$1")" in
    sum.golang.org | sum.golang.google.cn | proxy.golang.org) return 1 ;;
  esac
}

_gos_is_valid_https_base_url() {
  # No commas: GOPROXY-style lists ("https://a,direct") are not supported.
  local LC_ALL=C re='^https://([^][:space:]/?#,:@[]+|\[[0-9A-Za-z:.%]+\])(:[0-9]+)?(/[^[:space:]?#,]*)?$'
  [[ "$1" =~ $re ]]
}

# Credentials in the URL would reach curl/wget argv, which `ps` shows to other
# local users. Only the authority holds userinfo; '@' is legal in a path.
_gos_validate_sumdb_endpoint() {
  local name="$1" url="$2" authority
  authority="${url#*://}"
  authority="${authority%%[/?#]*}"
  case "$authority" in
    *@*)
      _gos_fail usage "${name} must not contain credentials. Remove them from the URL and add the host to ~/.netrc instead."
      return 1
      ;;
  esac
  _gos_is_valid_https_base_url "$url" && return 0
  # Never echo the URL: a malformed one may hold a password or a token.
  _gos_fail usage "${name} must be a single https:// base URL without credentials, a query, or a fragment."
  return 1
}

_gos_validate_verify_policy() {
  case "${GOS_VERIFY:-}" in
    '' | sumdb) ;;
    *)
      _gos_fail usage "GOS_VERIFY='${GOS_VERIFY}' must be unset or 'sumdb'."
      return 1
      ;;
  esac
  case "${GOS_REQUIRE_SUMDB_SIGNATURE:-}" in
    '' | 0 | 1) ;;
    *)
      _gos_fail usage "GOS_REQUIRE_SUMDB_SIGNATURE='${GOS_REQUIRE_SUMDB_SIGNATURE}' must be unset, '0', or '1'."
      return 1
      ;;
  esac
  if [ "${GOS_VERIFY:-}" != "sumdb" ]; then
    [ "${GOS_REQUIRE_SUMDB_SIGNATURE:-}" = "1" ] || return 0
    _gos_fail usage "GOS_REQUIRE_SUMDB_SIGNATURE=1 has no effect without GOS_VERIFY=sumdb. Set GOS_VERIFY=sumdb or unset GOS_REQUIRE_SUMDB_SIGNATURE."
    return 1
  fi
  _gos_validate_sumdb_endpoint GOS_SUMDB_URL "$GOS_SUMDB_URL" || return 1
  _gos_validate_sumdb_endpoint GOS_GOPROXY_URL "$GOS_GOPROXY_URL" || return 1
}

_gos_validate_checksum_policy() {
  case "${GOS_REQUIRE_CHECKSUM:-}" in
    '' | 1 | feed) ;;
    *)
      _gos_fail usage "GOS_REQUIRE_CHECKSUM='${GOS_REQUIRE_CHECKSUM}' must be unset, '1', or 'feed'."
      return 1
      ;;
  esac
  case "${GOS_ALLOW_UNVERIFIED:-}" in
    '' | 1) ;;
    *)
      _gos_fail usage "GOS_ALLOW_UNVERIFIED='${GOS_ALLOW_UNVERIFIED}' must be unset or '1'."
      return 1
      ;;
  esac
  if [ "${GOS_ALLOW_UNVERIFIED:-}" = "1" ] && _gos_require_checksum; then
    _gos_fail usage "GOS_ALLOW_UNVERIFIED=1 cannot be combined with GOS_REQUIRE_CHECKSUM='${GOS_REQUIRE_CHECKSUM}'."
    return 1
  fi
}

# Checksum verification is fail-closed by default.
# GOS_REQUIRE_CHECKSUM=1    -> explicit fail-closed enforcement (disallows GOS_ALLOW_UNVERIFIED=1).
# GOS_REQUIRE_CHECKSUM=feed -> additionally require the digest to come from
#   the go.dev downloads feed (cross-origin from the archive host), rejecting
#   the same-origin .sha256 companion-file fallback.
# GOS_ALLOW_UNVERIFIED=1    -> explicit opt-out when metadata or a local hasher is unavailable.
_gos_require_checksum() {
  [ "${GOS_REQUIRE_CHECKSUM:-}" = "1" ] || [ "${GOS_REQUIRE_CHECKSUM:-}" = "feed" ]
}

_gos_require_feed_checksum() {
  [ "${GOS_REQUIRE_CHECKSUM:-}" = "feed" ]
}

_gos_validate_attestation_policy() {
  case "${GOS_REQUIRE_ATTESTATION:-}" in
    '' | 0 | 1) ;;
    *)
      _gos_fail usage "GOS_REQUIRE_ATTESTATION='${GOS_REQUIRE_ATTESTATION}' must be unset, '0', or '1'."
      return 1
      ;;
  esac
}

_gos_require_attestation() {
  [ "${GOS_REQUIRE_ATTESTATION:-}" = "1" ]
}

_gos_checksum_unavailable() {
  local reason="$1"

  if [ "${GOS_ALLOW_UNVERIFIED:-}" = "1" ] && ! _gos_require_checksum; then
    _gos_warning "skipping integrity verification (${reason}; GOS_ALLOW_UNVERIFIED=1)."
    return 0
  fi

  if _gos_require_checksum; then
    _gos_fail verification "checksum verification required but ${reason}."
  else
    _gos_fail verification "refusing unverified install (${reason})."
    echo "To override checksum verification explicitly, re-run with GOS_ALLOW_UNVERIFIED=1." >&2
  fi
  return 1
}

_gos_fetch_checksum() {
  local pkg="$1"
  local include_all="${2:-false}"
  local json

  if ! _gos_has_checksum_parser; then
    echo ""
    return 0
  fi

  json=$(_gos_feed_json "$include_all") || {
    echo ""
    return 0
  }

  printf '%s\n' "$json" | _gos_feed_query checksum "$pkg"
}

# Fallback checksum source: the companion .sha256 file published next to each
# archive. go.dev redirects archive downloads to dl.google.com, so this stays
# within the trust boundary already used for the archive bytes. It enables
# verification even when jq/python3 are unavailable or feed metadata is absent.
_gos_fetch_checksum_file() {
  local pkg="$1" sha

  sha=$(_gos_download_stdout "https://dl.google.com/go/${pkg}.sha256" 2>/dev/null) || return 1
  # Some companion files publish "<sha256>  <filename>"; keep only the digest.
  sha="${sha%%[[:space:]]*}"
  case "$sha" in
    *[!0-9a-fA-F]*) return 1 ;;
  esac
  if [ "${#sha}" -ne 64 ]; then
    return 1
  fi

  printf '%s\n' "$sha" | tr '[:upper:]' '[:lower:]'
}

# Run `go version` isolated from the caller: no stale GOROOT, no toolchain
# switch, and no access to stdin. Shared by the parsed probe below and by the
# activation, rollback, and local-archive identity checks so the isolation
# cannot drift between them. Usage: _gos_run_go_version <go-binary>
_gos_run_go_version() {
  GOROOT='' GOTOOLCHAIN=local "$1" version </dev/null 9>&-
}

# Probe the effective GOTOOLCHAIN configured in go.env or `go env -w`, isolated
# from stale GOROOT, caller GOTOOLCHAIN, stdin, and any $PWD/go.mod.
_gos_run_go_env_gotoolchain() {
  local go_bin="$1"
  (
    case "$go_bin" in
      /* | [A-Za-z]:/* | [A-Za-z]:\\*) CDPATH='' cd / 2>/dev/null || true ;;
    esac
    GOROOT='' GOTOOLCHAIN='' "$go_bin" env GOTOOLCHAIN </dev/null
  )
}

# True when an effective GOTOOLCHAIN value may select or download a different
# toolchain than the managed `go` binary on PATH.
_gos_gotoolchain_is_overriding() {
  local LC_ALL=C
  local pattern='^(auto|path|go[0-9][A-Za-z0-9._-]*|(local|go[0-9][A-Za-z0-9._-]*)\+(auto|path))$'
  [[ "$1" =~ $pattern ]]
}

# Identify a toolchain: it must exit 0 and print output doctor accepts. Stderr
# is left to the caller. Sets _gos_checked_version on success, _gos_check_problem
# otherwise. Usage: _gos_check_go_version <go-binary>
_gos_check_go_version() {
  local status=0
  _gos_checked_version=$(_gos_run_go_version "$1") || status=$?
  _gos_checked_version="${_gos_checked_version%$'\r'}"
  if [ "$status" -ne 0 ]; then
    _gos_check_problem="go version exited ${status}"
  elif ! _gos_go_version_output_is_valid "$_gos_checked_version"; then
    _gos_check_problem="unrecognized go version output"
  else
    return 0
  fi
  return 1
}

# Extract the bare version (e.g. 1.22.0, 1.23rc1) from `go version` output.
# The parse lives here once so the rc/beta regex cannot drift between callers.
# An empty GOROOT lets the binary locate its own tree (a stale exported GOROOT
# would make a healthy go exit 2), and stdin is closed so a probe inside a
# `while read` loop can never consume the loop's input. A nonzero exit or
# output activation would reject yields no version.
_gos_extract_go_version() {
  local LC_ALL=C
  local pattern='go([0-9]+\.[0-9]+(\.[0-9]+)?(rc[0-9]+|beta[0-9]+)?)'
  if [[ "$1" =~ $pattern ]]; then
    printf '%s\n' "${BASH_REMATCH[1]}"
    return 0
  fi
  return 1
}

_gos_go_version_of() {
  _gos_check_go_version "$1" 2>/dev/null || return 1
  _gos_extract_go_version "$_gos_checked_version"
}

_gos_current() {
  local version=""
  # A broken go binary (wrong arch, corrupt install) must not abort gos under
  # set -e: gos latest exists precisely to repair such installations.
  if command -v go &>/dev/null; then
    version=$(_gos_go_version_of go) || version=""
  fi

  if [ -n "$version" ]; then
    printf '%s\n' "$version"
  else
    echo "none"
  fi
}

# Prints the Go architecture a go binary reports (armv6l for arm); fails on
# unreadable or malformed version output.
_gos_installed_arch() {
  local reported
  reported=$(_gos_run_go_version "$1" 2>/dev/null) || return 1
  reported="${reported%$'\r'}"
  _gos_go_version_output_is_valid "$reported" || return 1
  reported="${reported##*/}"
  [ "$reported" != "arm" ] || reported="armv6l"
  printf '%s\n' "$reported"
}

# Prints an installed tree's arch from its pkg/tool/<os>_<arch> directory, which
# every Go release ships, without running anything in the tree.
_gos_tree_arch() {
  local tool_dir arch=""
  for tool_dir in "$1/pkg/tool/$(_gos_os)_"*/; do
    [ -d "$tool_dir" ] || continue
    [ -z "$arch" ] || return 1
    tool_dir="${tool_dir%/}"
    arch="${tool_dir##*_}"
  done
  [ "$arch" != "arm" ] || arch="armv6l"
  case " ${_GOS_SUPPORTED_ARCHES} " in
    *" ${arch:-none} "*) printf '%s\n' "$arch" ;;
    *) return 1 ;;
  esac
}

# Only an explicit GOS_ARCH replaces an installed toolchain of another arch:
# an amd64 install kept on purpose under Rosetta stays usable (doctor warns).
# With GOS_ARCH set, a go that cannot report its arch counts as a mismatch.
_gos_installed_arch_matches() {
  local installed
  [ -n "${GOS_ARCH:-}" ] || return 0
  installed=$(_gos_installed_arch "$1") || return 1
  [ "$installed" = "$GOS_ARCH" ]
}

# Set by _gos_active_install_matches to the install whose arch is wrong.
_GOS_ARCH_MISMATCH_DIR=""

# True when the requested version is genuinely served by the managed install
# for the target architecture: either PATH's go resolves from inside
# GOS_INSTALL_DIR, or GOS_INSTALL_DIR's own go reports that version, and its
# reported architecture matches. Prevents a matching go elsewhere on PATH
# (e.g. Homebrew's) or a wrong-arch managed install from masking an install.
_gos_active_install_matches() {
  local version="$1" go_path installed_go installed_version version_dir
  _GOS_ARCH_MISMATCH_DIR=""

  # GOS_INSTALL_DIR may still be a real directory here, so a matching active go
  # says nothing about the side-by-side copy that run, each and bisect use.
  if _gos_versions_mode; then
    version_dir=$(_gos_version_dir_for "$version")
    if [ -x "${version_dir}/bin/go" ] && ! _gos_installed_arch_matches "${version_dir}/bin/go"; then
      _GOS_ARCH_MISMATCH_DIR="$version_dir"
      return 1
    fi
  fi

  go_path=$(command -v go 2>/dev/null) || go_path=""
  case "$go_path" in
    "${GOS_INSTALL_DIR}/"*)
      if _gos_installed_arch_matches "$go_path"; then
        return 0
      fi
      _GOS_ARCH_MISMATCH_DIR="$GOS_INSTALL_DIR"
      return 1
      ;;
  esac

  installed_go="${GOS_INSTALL_DIR}/bin/go"
  [ -x "$installed_go" ] || return 1
  installed_version=$(_gos_go_version_of "$installed_go") || installed_version=""
  [ "$installed_version" = "$version" ] || return 1
  if _gos_installed_arch_matches "$installed_go"; then
    return 0
  fi
  _GOS_ARCH_MISMATCH_DIR="$GOS_INSTALL_DIR"
  return 1
}

_gos_existing_parent_for() {
  local dir="$1" parent
  parent=$(_gos_dirname "$dir")

  while [ ! -d "$parent" ] && [ "$parent" != "/" ]; do
    parent=$(_gos_dirname "$parent")
  done

  printf '%s\n' "$parent"
}

# Determine if sudo is needed to write inside the given path's nearest
# existing parent (default: GOS_INSTALL_DIR's). Callers that touch the
# side-by-side versions tree pass that path, since it can be user-owned while
# the install slot is root-owned (or the reverse): deciding from the install
# slot alone would run user-space renames as root and leave root-owned
# directories under $HOME.
_gos_needs_sudo() {
  local target="${1:-$GOS_INSTALL_DIR}"
  # Never use sudo on Windows
  if [ "$(_gos_os)" = "windows" ]; then
    return 1
  fi

  local parent
  parent=$(_gos_existing_parent_for "$target")
  if [ -w "$parent" ]; then
    return 1
  fi

  return 0
}

_gos_is_root() {
  local uid
  uid=$(id -u 2>/dev/null) || uid="$EUID"
  [ "$uid" = "0" ]
}

# Report a failed lock or lock-parent creation from its captured output. It is a
# permission error only when sudo never got to run mkdir.
_gos_fail_unwritable() {
  local path="$1" prefix="$2" output="$3" line ran="" said="" first="" detail permission="false"
  while IFS= read -r line; do
    case "$line" in
      mkdir:* | /*/mkdir:*) [ -n "$ran" ] || ran="$line" ;;
      # After a failed plain mkdir, sudo may refuse the retry.
      sudo:*) said="$line" ran="" ;;
      *) [ -n "$first" ] || first="$line" ;;
    esac
  done <<<"$output"
  detail="${ran:-$first}"
  if [ -z "$ran" ] && ! _gos_is_root; then
    detail="${said:-$first}"
    if [ -n "$said" ] || _gos_needs_sudo "$path"; then
      command -v sudo &>/dev/null || detail="sudo is not installed"
      if [ ! -e "$path" ] && [ ! -L "$path" ]; then permission="true"; fi
    fi
  fi
  detail="${detail%$'\r'}"
  detail=$(_gos_printable "$(_gos_cut_text "${detail%.}")")
  # JSON must be UTF-8, and sudo writes in the user's locale.
  if ! printf '%s' "$detail" | iconv -f UTF-8 -t UTF-8 &>/dev/null; then
    detail=$(printf '%s' "$detail" | LC_ALL=C tr '\200-\377' '?')
  fi
  if [ "$permission" = "true" ]; then
    _gos_fail permission "${prefix}: writing there needs sudo, which failed or is not available${detail:+ (${detail})}. Use a location you own (for Go: export GOS_HOME=\"\$HOME/.gos\") or run gos from a terminal where sudo can ask for your password."
  else
    _gos_error "${prefix}${detail:+: ${detail}}."
  fi
}

# Whether a new path must belong to root: writing there needs sudo, or gos
# already runs as root, whoever owns the parent.
_gos_target_is_root_owned() {
  _gos_needs_sudo "$1" || _gos_is_root
}

# Whether other accounts cannot replace what root puts in a directory: it is
# root's, and closed to other writers unless sticky.
_gos_only_root_can_replace_in() {
  [ "$(_gos_path_uid "$1")" = "0" ] \
    && [ -n "$(find "$1" -prune \( -perm -1000 -o ! -perm -0020 ! -perm -0002 \))" ]
}

# Whether an installed Go tree is safe from other accounts, if its parent belongs
# to root; the owner of any other parent can replace the tree anyway. When it is
# not, returns 1 and sets _gos_ownership_problem and _gos_ownership_fix.
_gos_check_tree_ownership() {
  local tree parent path uid mode quoted sudo="sudo " problem=""
  _gos_ownership_problem="" _gos_ownership_fix=""
  [ "$(_gos_os)" != "windows" ] || return 0
  [ -d "$1" ] || return 0
  # Resolve the link so side-by-side mode checks the version's own parent.
  tree=$(CDPATH='' cd -- "$1" 2>/dev/null && pwd -P) || return 0
  parent=$(_gos_dirname "$tree")
  if [ "$(_gos_path_uid "$parent")" != "0" ] || ! _gos_target_is_root_owned "$tree"; then
    return 0
  fi
  # Root sees other users' own installs in a sticky parent (/tmp); leave those out.
  if [ -k "$parent" ] && ! _gos_needs_sudo "$tree"; then
    return 0
  fi

  for path in "$tree" "${tree}/bin" "${tree}/bin/go"; do
    uid=$(_gos_path_uid "$path") || continue
    if [ "$uid" != "0" ]; then
      problem="is owned by uid ${uid}"
      break
    fi
    # A link's own mode means nothing, and the repair does not follow links.
    [ ! -L "$path" ] || return 0
    mode=$(_gos_path_mode "$path") || continue
    case "$mode" in
      *[2367]? | *[2367])
        problem="is writable by group or others (mode ${mode})"
        break
        ;;
    esac
  done
  [ -n "$problem" ] || return 0

  quoted=$(_gos_shquote_posix "$tree")
  _gos_ownership_problem="${path} ${problem} inside root-owned parent ${parent}"
  uid=$(id -u 2>/dev/null) || uid="$EUID"
  [ "$uid" != "0" ] || sudo=""
  # The command keeps the contents, which another account may have changed.
  _gos_ownership_fix="If another account may have changed this Go, remove ${quoted} and install it again. Otherwise run: ${sudo}chown -Rh 0:0 ${quoted} && ${sudo}find ${quoted} ! -type l -exec chmod ${_GOS_ROOT_TREE_MODES} {} +"
  return 1
}

# Only warns: activating an existing tree must neither fail nor repair a tree
# the user did not reinstall. The subshell keeps a closed or broken stderr, or
# its SIGPIPE, from ending gos once the tree is active.
_gos_warn_tree_ownership() {
  _gos_check_tree_ownership "$1" && return 0
  (
    _gos_warning "${_gos_ownership_problem}."
    printf '%s\n' "$(_gos_printable "$_gos_ownership_fix")" >&2
  ) || true
}

# Run a command with sudo only if needed for GOS_INSTALL_DIR's parent. The
# command's stdout and stderr are kept separate so tool warnings never leak
# into data output.
_gos_sudo() {
  GOS_SUDO_TARGET="$GOS_INSTALL_DIR" _gos_sudo_for_target "$@"
}

# Same, deciding from an explicit target path instead of the install slot.
# Usage: _gos_sudo_for <path> <command...>
_gos_sudo_for() {
  local target="$1"
  shift
  GOS_SUDO_TARGET="$target" _gos_sudo_for_target "$@"
}

# Replay captured stdout/stderr of a command run by _gos_sudo_for_target.
# Command substitution strips trailing newlines, so restore one per non-empty
# stream: otherwise the next progress or error line is glued onto the
# command's last line (e.g. "...: Permission deniedError: ...").
_gos_sudo_replay() {
  if [ -n "$1" ]; then
    printf '%s\n' "$1"
  fi
  if [ -n "$2" ]; then
    printf '%s\n' "$2" >&2
  fi
}

_gos_sudo_for_target() {
  local output status err err_file sudo_output sudo_status sudo_err keep_err_file="false"

  _gos_init_os
  if _gos_needs_sudo "$GOS_SUDO_TARGET"; then
    sudo "$@"
    # Explicit status: in a trap, Bash 5 makes a bare return report the earlier one.
    return $?
  fi
  # Root has no use for the sudo retry below, and its stderr file would be in a
  # TMPDIR whose owner can swap it for a link.
  if _gos_is_root; then
    LC_ALL=C "$@"
    return $?
  fi

  if [ "${BASH_SUBSHELL:-0}" -eq 0 ] \
    && [ -n "$_GOS_SUDO_ERR_FILE" ] && [ -f "$_GOS_SUDO_ERR_FILE" ] && [ ! -L "$_GOS_SUDO_ERR_FILE" ]; then
    err_file="$_GOS_SUDO_ERR_FILE"
    keep_err_file="true"
  else
    err_file=$(mktemp -t gos.XXXXXX) || {
      # No temp file for stderr capture; run the command directly.
      LC_ALL=C "$@"
      return $?
    }
    if [ "${BASH_SUBSHELL:-0}" -eq 0 ]; then
      _GOS_SUDO_ERR_FILE="$err_file"
      keep_err_file="true"
    fi
  fi

  # LC_ALL=C keeps failure messages in English so the permission-error
  # detection below works regardless of the user's locale.
  set +e
  output=$(LC_ALL=C "$@" 2>"$err_file")
  status=$?
  set -e
  err=$(<"$err_file")
  : >"$err_file"

  if [ "$status" -eq 0 ]; then
    [ "$keep_err_file" = "true" ] || rm -f "$err_file"
    _gos_sudo_replay "$output" "$err"
    return 0
  fi

  # Some environments (notably Git Bash on Windows) can report the install parent as
  # writable even when operations like sibling renames fail with a permissions error.
  # Retry with sudo when available and the error looks permission-related.
  if [ "$(_gos_os)" != "windows" ] && command -v sudo &>/dev/null; then
    case "${err}${output}" in
      *"Permission denied"* | *"permission denied"* | *"Operation not permitted"* | *"operation not permitted"* | *"Access is denied"* | *"access denied"*)
        set +e
        sudo_output=$(LC_ALL=C sudo "$@" 2>"$err_file")
        sudo_status=$?
        set -e
        sudo_err=$(<"$err_file")
        : >"$err_file"
        [ "$keep_err_file" = "true" ] || rm -f "$err_file"
        if [ "$sudo_status" -eq 0 ]; then
          _gos_sudo_replay "$sudo_output" "$sudo_err"
          return 0
        fi
        _gos_sudo_replay "" "$err"
        _gos_sudo_replay "" "$sudo_err"
        return "$sudo_status"
        ;;
    esac
  fi

  [ "$keep_err_file" = "true" ] || rm -f "$err_file"
  _gos_sudo_replay "$output" "$err"
  return "$status"
}

_gos_lock_dir() {
  printf '%s.gos-lock' "$GOS_INSTALL_DIR"
}

# Inside the tree, so every path that reaches it on this host (symlink, bind
# mount) shares one lock and its creation never needs write access to the parent.
_gos_versions_lock_dir() {
  printf '%s/.gos-lock' "$GOS_VERSIONS_DIR"
}

_GOS_LOCK_HOST_CACHE=""
_GOS_LOCK_HOST_PROBED=0

# Ask the kernel: bash imports HOSTNAME from the environment, so two processes
# on one machine could otherwise record different hosts.
_gos_lock_host() {
  if [ "$_GOS_LOCK_HOST_PROBED" -eq 1 ]; then
    printf '%s\n' "$_GOS_LOCK_HOST_CACHE"
    return 0
  fi
  local host=""
  if command -v uname >/dev/null 2>&1; then
    host=$(uname -n 2>/dev/null) || host=""
  fi
  if [ -z "$host" ] && command -v hostname >/dev/null 2>&1; then
    host=$(hostname 2>/dev/null) || host=""
  fi
  host="${host%$'\r'}"
  host="${host%%$'\n'*}"
  host="${host//|/}"
  printf '%s\n' "$host"
}

_gos_init_lock_host() {
  if [ "$_GOS_LOCK_HOST_PROBED" -eq 0 ]; then
    _GOS_LOCK_HOST_CACHE=$(_gos_lock_host)
    _GOS_LOCK_HOST_PROBED=1
  fi
}

_gos_lock_is_unreadable() {
  local lock_dir="$1" file
  [ -r "$lock_dir" ] && [ -x "$lock_dir" ] || return 0
  for file in "${lock_dir}/pid" "${lock_dir}/host"; do
    # The second -e covers a file deleted between the first two tests.
    if [ -e "$file" ] && [ ! -r "$file" ] && [ -e "$file" ]; then
      return 0
    fi
  done
  return 1
}

_gos_lock_owned_by_self() {
  local lock_dir="$1" pid_written="${2:-true}"
  local recorded_pid="" recorded_host="" local_host=""
  [ -d "$lock_dir" ] || return 1
  if _gos_lock_is_unreadable "$lock_dir"; then
    [ "$pid_written" = "true" ] && [ "$(_gos_os)" != "windows" ] || return 1
    recorded_pid=$(sudo cat "${lock_dir}/pid" 2>/dev/null) || return 1
    recorded_host=$(sudo cat "${lock_dir}/host" 2>/dev/null) || return 1
    [ "$recorded_pid" = "$$" ] && [ "$recorded_host" = "$(_gos_lock_host)" ] || return 1
    # Explicit: in a trap, a bare return yields the status from before the trap.
    return 0
  fi
  if [ -f "${lock_dir}/pid" ]; then
    if _gos_read_first_line "${lock_dir}/pid"; then
      recorded_pid="$_GOS_FIRST_LINE"
    fi
    [ "$recorded_pid" = "$$" ] || return 1
  elif [ "$pid_written" = "true" ]; then
    # Our pid was recorded on acquire, so a missing pid file means the lock
    # directory was replaced by another process.
    return 1
  fi
  if [ -f "${lock_dir}/host" ]; then
    if _gos_read_first_line "${lock_dir}/host"; then
      recorded_host="$_GOS_FIRST_LINE"
    fi
    local_host=$(_gos_lock_host)
    if [ -n "$recorded_host" ] && [ -n "$local_host" ] && [ "$recorded_host" != "$local_host" ]; then
      return 1
    fi
  fi
  return 0
}

_gos_release_lock_dir() {
  local lock_dir="$1" pid_written="${2:-true}"
  [ -n "$lock_dir" ] && [ -d "$lock_dir" ] || return 0
  _gos_lock_owned_by_self "$lock_dir" "$pid_written" || return 0
  if [ "$pid_written" != "true" ] \
    && ! { _gos_read_first_line "${lock_dir}/pid" && [ "$_GOS_FIRST_LINE" = "$$" ]; }; then
    _gos_sudo_for "$lock_dir" rmdir "$lock_dir" 2>/dev/null || true
    return 0
  fi
  # The pid goes last: whoever claims the directory after that keeps it, because
  # rmdir then fails. rm -rf could delete that claim.
  # shellcheck disable=SC2016
  _gos_sudo_for "$lock_dir" sh -c 'trap "" HUP INT TERM; rm -f "$1/host" "$1/pid" && rmdir "$1"' \
    sh "$lock_dir" 2>/dev/null || true
}

_gos_release_lock() {
  # Every install, and the EXIT trap, ends here with the locks still held.
  _gos_cleanup_staging_dir
  _gos_release_lock_dir "$GOS_VERSIONS_LOCK_DIR" "$_GOS_VERSIONS_LOCK_PID_WRITTEN"
  GOS_VERSIONS_LOCK_DIR=""
  _GOS_VERSIONS_LOCK_PID_WRITTEN="false"
  _gos_release_lock_dir "$GOS_LOCK_DIR" "$_GOS_LOCK_PID_WRITTEN"
  GOS_LOCK_DIR=""
  _GOS_LOCK_PID_WRITTEN="false"
}

# Print a status lock object from _gos_lock_state fields, or null for none.
_gos_json_lock() {
  local state="$1" pid="$2"
  if [ "$state" = "none" ]; then
    printf 'null'
    return 0
  fi
  printf '{"state":'
  _gos_json_string "$state"
  printf ',"pid":'
  case "$pid" in
    '' | *[!0-9]*) printf 'null' ;;
    *) printf '%s' "$pid" ;;
  esac
  printf '}'
}

_gos_pid_is_running() {
  local pid="$1"
  case "$pid" in '' | *[!0-9]*) return 1 ;; esac
  kill -0 "$pid" 2>/dev/null && return 0
  # kill -0 also fails with EPERM for a live process owned by another user
  # (a root-held lock seen from a user shell); ps settles that case.
  if command -v ps >/dev/null 2>&1 && ps -p "$pid" >/dev/null 2>&1; then
    return 0
  fi
  return 1
}

# Single-pass probe of a mutation lock: prints "<state>|<pid>|<host>" with
# state none, held, stale, unknown, or unreadable. Never calls sudo.
_gos_lock_state_once() {
  local lock_dir="${1:-}" pid="" lock_host="" local_host=""
  [ -n "$lock_dir" ] || lock_dir=$(_gos_lock_dir)
  if [ ! -d "$lock_dir" ]; then
    # A parent this user cannot enter hides whether the lock exists.
    if [ -x "$(_gos_existing_parent_for "$lock_dir")" ]; then
      printf 'none||\n'
    else
      printf 'unreadable||\n'
    fi
    return 0
  fi
  if _gos_lock_is_unreadable "$lock_dir"; then
    # It may have been released since the check above.
    if [ -d "$lock_dir" ]; then
      printf 'unreadable||\n'
    else
      printf 'none||\n'
    fi
    return 0
  fi
  if [ -f "${lock_dir}/pid" ] && _gos_read_first_line "${lock_dir}/pid"; then
    pid="$_GOS_FIRST_LINE"
  fi
  case "$pid" in
    '' | *[!0-9]*) pid="" ;;
  esac
  if [ -f "${lock_dir}/host" ] && _gos_read_first_line "${lock_dir}/host"; then
    lock_host=$(_gos_cut_text "$_GOS_FIRST_LINE")
    lock_host="${lock_host//|/}"
  fi
  if [ -n "$lock_host" ]; then
    local_host=$(_gos_lock_host)
    if [ -n "$local_host" ] && [ "$lock_host" != "$local_host" ]; then
      printf 'unknown|%s|%s\n' "$pid" "$lock_host"
      return 0
    fi
  fi
  if [ -z "$pid" ]; then
    printf 'held||%s\n' "$lock_host"
    return 0
  fi
  if _gos_pid_is_running "$pid"; then
    printf 'held|%s|%s\n' "$pid" "$lock_host"
  else
    printf 'stale|%s|%s\n' "$pid" "$lock_host"
  fi
}

# Describe the mutation lock for status, doctor, and acquisition. A holder can
# release it mid-probe, so a result that suggests removing the lock must be seen
# twice.
_gos_lock_state() {
  local raw previous=""
  raw=$(_gos_lock_state_once "${1:-}")
  while [ "$raw" != "$previous" ]; do
    case "$raw" in
      'stale|'* | 'held||'*) ;;
      *) break ;;
    esac
    previous="$raw"
    raw=$(_gos_lock_state_once "${1:-}")
  done
  printf '%s\n' "$raw"
}

_gos_report_existing_lock() {
  local lock_dir="$1" raw="$2" state rest pid host shown_dir shown_host
  state="${raw%%|*}"
  rest="${raw#*|}"
  pid="${rest%%|*}"
  host="${rest#*|}"
  shown_dir=$(_gos_printable "$lock_dir")
  shown_host=$(_gos_printable "$host")

  case "$state" in
    held)
      if [ -n "$pid" ]; then
        _gos_fail lock "another gos operation is running (pid ${pid})."
      else
        _gos_fail lock "another gos operation appears to be running (the lock has no pid recorded)."
        echo "If no gos install/update is active, remove the lock manually: rm -rf \"${shown_dir}\"" >&2
      fi
      echo "Lock: ${shown_dir}" >&2
      return 1
      ;;
    unknown)
      if [ -n "$pid" ]; then
        _gos_fail lock "another gos operation may be running on host ${host:-unknown} (pid ${pid})."
      else
        _gos_fail lock "another gos operation may be running on host ${host:-unknown}."
      fi
      echo "Cannot verify whether a pid on another host or container is still active." >&2
      echo "Lock: ${shown_dir}" >&2
      echo "Verify no gos operation is running on ${shown_host:-that host} before removing it manually." >&2
      return 1
      ;;
    unreadable)
      _gos_fail lock "gos lock at ${lock_dir} cannot be read."
      echo "Inspect its permissions and ownership with: sudo ls -la \"${shown_dir}\"" >&2
      echo "Verify no gos operation is running before removing it manually." >&2
      return 1
      ;;
  esac

  _gos_fail lock "stale gos lock found at ${lock_dir}."
  if [ -n "$pid" ]; then
    echo "The recorded pid (${pid}) is not running." >&2
  fi
  echo "Remove it manually if no gos install/update is active: rm -rf \"${shown_dir}\"" >&2
  return 1
}

# Claim the directory mkdir just reported as created, and record it as held so
# the EXIT trap can release it. Returns 1 if another process owns it or did
# until just now, so a missing pid file alone never means the lock is free.
_gos_claim_lock() {
  local lock_dir="$1" slot="$2" pid_file="${1}/pid" host_file="${1}/host"
  local local_host="" claim_status=0 lock_var="GOS_LOCK_DIR" pid_written_var="_GOS_LOCK_PID_WRITTEN"
  if [ "$slot" = "versions" ]; then
    lock_var="GOS_VERSIONS_LOCK_DIR"
    pid_written_var="_GOS_VERSIONS_LOCK_PID_WRITTEN"
  fi
  printf -v "$pid_written_var" false
  printf -v "$lock_var" '%s' "$lock_dir"
  local_host=$(_gos_lock_host)
  _gos_claim_pid_file "$pid_file" || claim_status=$?
  if [ "$claim_status" -eq 0 ]; then
    printf -v "$pid_written_var" true
    if [ -n "$local_host" ]; then
      # The group silences bash's own error about a failed redirection.
      { printf '%s\n' "$local_host" >"$host_file"; } 2>/dev/null || true
    fi
    return 0
  fi
  if [ "$claim_status" -ne 3 ] && [ -d "$lock_dir" ] && [ ! -w "$lock_dir" ]; then
    claim_status=2
    _gos_init_os
    if [ ! -e "$pid_file" ] && [ "$(_gos_os)" != "windows" ] && command -v sudo &>/dev/null; then
      # Root created the directory. One call with a fixed umask, so an interrupt
      # never leaves files this user cannot read and release. Status 17 means
      # sudo worked but the pid file could not be created.
      # shellcheck disable=SC2016
      sudo sh -c 'trap "" HUP INT TERM; umask 022; set -C; { printf "%s\n" "$4" || { rm -f "$1"; exit 3; }; } >"$1" || exit 17; [ -z "$3" ] || printf "%s\n" "$3" >|"$2" || :' \
        sh "$pid_file" "$host_file" "$local_host" "$$" >/dev/null 2>&1 && claim_status=0 || claim_status=$?
      if [ "$claim_status" -eq 0 ]; then
        printf -v "$pid_written_var" true
        return 0
      fi
    fi
    # With no answer from sudo, only a pid file shows that the race was lost.
    [ "$claim_status" -eq 17 ] || [ ! -x "$lock_dir" ] || [ -e "$pid_file" ] || claim_status=3
  fi
  # Nobody could write a pid: keep the lock on mkdir's word.
  [ "$claim_status" -ne 3 ] || return 0
  printf -v "$lock_var" '%s' ''
  return 1
}

_gos_acquire_lock_path() {
  local lock_dir="$1" slot="$2" create_parent="${3:-true}"
  local lock_parent existing_parent wait_seconds deadline waited="false"
  local lock_raw lock_state mkdir_output
  _gos_validate_lock_wait || return 1
  # Force base 10 so leading zeros are not read as octal.
  wait_seconds=$((10#$GOS_LOCK_WAIT))
  lock_parent=$(_gos_dirname "$lock_dir")

  if [ ! -d "$lock_parent" ] && [ "$create_parent" != "true" ]; then
    return 0
  fi
  existing_parent=$(_gos_existing_parent_for "$lock_dir")
  if [ ! -x "$existing_parent" ]; then
    _gos_error "cannot enter ${existing_parent}, so gos cannot lock or use ${lock_parent}."
    echo "Inspect it with: ls -ld \"$(_gos_printable "$existing_parent")\". If it is meant to be private, choose another GOS_INSTALL_DIR or GOS_VERSIONS_DIR." >&2
    return 1
  fi
  if [ ! -d "$lock_parent" ]; then
    if ! mkdir_output=$(_gos_ensure_dir "$lock_parent" 2>&1); then
      _gos_fail_unwritable "$lock_parent" "failed to create parent directory for gos lock: ${lock_parent}" "$mkdir_output"
      return 1
    fi
    [ -z "$mkdir_output" ] || printf '%s\n' "$mkdir_output" >&2
  fi

  # Before the loop, so the probes of a contended lock reuse it too.
  _gos_init_lock_host
  deadline=$((SECONDS + wait_seconds))
  while :; do
    if mkdir "$lock_dir" 2>/dev/null; then
      _gos_claim_lock "$lock_dir" "$slot" && return 0
    elif [ ! -d "$lock_dir" ]; then
      if mkdir_output=$(_gos_sudo_for "$lock_dir" mkdir -m 0755 "$lock_dir" 2>&1); then
        _gos_claim_lock "$lock_dir" "$slot" && return 0
      elif [ ! -d "$lock_dir" ]; then
        # Another process took the lock and released it since our attempts.
        if [ ! -e "$lock_dir" ] && [ ! -L "$lock_dir" ]; then
          case "$mkdir_output" in *"File exists") continue ;; esac
        fi
        _gos_fail_unwritable "$lock_dir" "could not create gos lock at ${lock_dir}" "$mkdir_output"
        return 1
      fi
    fi
    lock_raw=$(_gos_lock_state "$lock_dir")
    lock_state="${lock_raw%%|*}"
    # The holder released it since our attempt: try again.
    [ "$lock_state" != "none" ] || continue
    if { [ "$lock_state" = "held" ] || [ "$lock_state" = "unreadable" ]; } && [ "$SECONDS" -lt "$deadline" ]; then
      if [ "$waited" = "false" ]; then
        echo "Waiting up to ${wait_seconds}s for gos lock at $(_gos_printable "$lock_dir")..." >&2
        waited="true"
      fi
      sleep 0.2 2>/dev/null || sleep 1
      continue
    fi
    _gos_report_existing_lock "$lock_dir" "$lock_raw"
    return 1
  done
}

_gos_acquire_lock() {
  local lock_dir="${1:-}"
  if [ -n "$lock_dir" ]; then
    [ -z "$GOS_LOCK_DIR" ] || return 0
    _gos_acquire_lock_path "$lock_dir" install true
    return $?
  fi

  if [ -z "$GOS_LOCK_DIR" ]; then
    _gos_acquire_lock_path "$(_gos_lock_dir)" install true || return 1
  fi

  # A missing tree or one this user cannot write is only read from here
  # (switching to an installed version); writers take the lock themselves.
  if [ -d "$GOS_VERSIONS_DIR" ] && [ ! -w "$GOS_VERSIONS_DIR" ]; then
    return 0
  fi
  _gos_acquire_versions_lock
}

# Take the versions-tree lock before writing into GOS_VERSIONS_DIR, escalating
# if needed; only installs pass create=true to create a missing tree. On
# contention also drop the install lock taken before it.
_gos_acquire_versions_lock() {
  local create="${1:-false}"
  [ -z "$GOS_VERSIONS_LOCK_DIR" ] || return 0
  _gos_versions_dir_is_valid || return 0
  if ! _gos_acquire_lock_path "$(_gos_versions_lock_dir)" versions "$create"; then
    _gos_release_lock
    return 1
  fi
}

# Usage: _gos_root_mkdir <symbolic mode> <dir>. On Linux a default ACL overrides
# the umask, so the mode needs -m. But -m can run chmod by path, which follows a
# planted link, so use it only where nobody can plant one.
_gos_root_mkdir() {
  local mode="$1" parent name
  parent=$(_gos_dirname "$2")
  name="./${2#"${parent}/"}"
  (
    umask "$mode"
    # Stay in the parent: its path can be swapped between the check and mkdir.
    CDPATH='' cd -P -- "$parent" || exit 1
    if [ "$(_gos_os)" != "darwin" ] && _gos_only_root_can_replace_in .; then
      mkdir -m "$mode" "$name"
    else
      mkdir "$name"
    fi
  )
}

# Create a directory, with sudo only when needed and mode 0755 when it must be
# root-owned. One place for this policy so callers cannot drift.
_gos_ensure_dir() {
  local dir="$1"
  [ -d "$dir" ] && return 0
  if ! _gos_target_is_root_owned "$dir" && mkdir -p "$dir" 2>/dev/null; then
    return 0
  fi
  # mkdir -m sets only the last component's mode, so go level by level to keep a
  # strict root umask from hiding a parent.
  _gos_ensure_dir "$(_gos_dirname "$dir")" || return 1
  if _gos_is_root; then
    _gos_root_mkdir u=rwx,go=rx "$dir" || [ -d "$dir" ]
    return
  fi
  _gos_sudo_for "$dir" mkdir -p -m 0755 "$dir" && return 0
  return 1
}

_gos_prepare_install_parent() {
  local parent
  parent=$(_gos_dirname "$GOS_INSTALL_DIR")

  if ! _gos_ensure_dir "$parent"; then
    _gos_error "failed to create parent directory for GOS_INSTALL_DIR: ${parent}"
    return 1
  fi
}

_gos_validate_archive_entry() {
  local entry="${1%$'\r'}" expected_root="${2:-go}" normalized
  [ -n "$entry" ] || return 0
  case "$entry" in
    [A-Za-z]:* | /* | \\*) return 1 ;;
  esac
  normalized="${entry//\\//}"
  while [ "${normalized#./}" != "$normalized" ]; do
    normalized="${normalized#./}"
  done
  [ -n "$normalized" ] || return 0
  case "$normalized" in
    /* | *//* | */./* | */.) return 1 ;;
  esac
  case "/${normalized}/" in
    *"/../"*) return 1 ;;
  esac
  case "$normalized" in
    "$expected_root" | "$expected_root"/*) return 0 ;;
    *) return 1 ;;
  esac
}

_gos_inspect_archive_entries_file() {
  local archive_label="$1" entries_file="$2" expected_root="${3:-go}" entry normalized count=0
  if [ "$expected_root" != "go" ]; then
    exec 4>"${entries_file}.files"
  fi
  while IFS= read -r entry || [ -n "$entry" ]; do
    entry="${entry%$'\r'}"
    [ -n "$entry" ] || continue
    count=$((count + 1))
    if ! _gos_validate_archive_entry "$entry" "$expected_root"; then
      [ "$expected_root" = "go" ] || exec 4>&-
      _gos_fail verification "archive ${archive_label} contains unsafe or unexpected path: ${entry//[[:cntrl:]]/?}."
      return 1
    fi
    if [ "$expected_root" != "go" ]; then
      normalized="${entry//\\//}"
      while [ "${normalized#./}" != "$normalized" ]; do
        normalized="${normalized#./}"
      done
      case "$normalized" in
        '' | */) ;;
        *) printf '%s\n' "$normalized" >&4 ;;
      esac
    fi
  done <"$entries_file"
  [ "$expected_root" = "go" ] || exec 4>&-
  if [ "$count" -eq 0 ]; then
    _gos_fail verification "archive ${archive_label} contains no entries."
    return 1
  fi
  if [ "$expected_root" != "go" ] && [ -s "${entries_file}.files" ]; then
    local dup_entry=""
    # Fold case: entries differing only in case collide on macOS and Windows.
    if ! LC_ALL=C tr '[:upper:]' '[:lower:]' <"${entries_file}.files" | LC_ALL=C sort | LC_ALL=C uniq -d >"${entries_file}.dups"; then
      _gos_fail verification "could not inspect archive ${archive_label} for duplicate entries."
      return 1
    fi
    if [ -s "${entries_file}.dups" ]; then
      IFS= read -r dup_entry <"${entries_file}.dups" || dup_entry=""
      _gos_fail verification "archive ${archive_label} contains duplicate entry: ${dup_entry//[[:cntrl:]]/?}."
      return 1
    fi
  fi
}

# In a C locale, tar lists a non-ASCII byte as \303, which is not a path separator:
# show it as %303. A real backslash is listed as \\ and becomes //, still rejected.
_gos_normalize_tar_listing() {
  LC_ALL=C sed 's|\\\\|//|g; s|\\\([23][0-7][0-7]\)|%\1|g' "$1" >"$1.normalized" \
    && mv -f "$1.normalized" "$1"
}

# Pre-validate tar entry types and link targets from `tar -tv*` output before
# extraction so hardlinks, device nodes, FIFOs, setuid/setgid modes, and
# symlink-dir-before-file chains are blocked before tar touches stage_dir.
_gos_inspect_tar_verbose_file() {
  local archive_label="$1" verbose_file="$2" reject_symlinks="${3:-false}" line mode target
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"
    [ -n "$line" ] || continue
    mode="${line%%[[:space:]]*}"
    case "$mode" in
      -*[sS]* | d*[sS]*)
        _gos_fail verification "archive ${archive_label} contains a setuid or setgid entry: ${line//[[:cntrl:]]/?}. If you built this archive, run 'chmod -R a-s go' before packaging it."
        return 1
        ;;
      -* | d*)
        # BusyBox lists a hard link as "file -> target".
        case "$line" in
          *' link to '* | *' -> '*)
            _gos_fail verification "archive ${archive_label} contains a hardlink entry."
            return 1
            ;;
        esac
        ;;
      l*)
        if [ "$reject_symlinks" = "true" ]; then
          _gos_fail verification "archive ${archive_label} contains a symlink entry."
          return 1
        fi
        # Reject symlinks with absolute targets, drive letters, or '..' traversal
        # before extraction; stage verification checks resolved paths afterwards.
        case "$line" in
          *' -> '*' -> '*)
            _gos_fail verification "archive ${archive_label} contains ambiguous symlink entry."
            return 1
            ;;
          *' -> '*)
            target="${line##* -> }"
            case "$target" in
              /* | [A-Za-z]:* | \\*)
                _gos_fail verification "archive ${archive_label} contains symlink with absolute target: ${target}."
                return 1
                ;;
            esac
            case "/${target//\\//}/" in
              *"/../"*)
                _gos_fail verification "archive ${archive_label} contains symlink with parent traversal: ${target}."
                return 1
                ;;
            esac
            ;;
          *)
            _gos_fail verification "archive ${archive_label} contains unreadable symlink entry."
            return 1
            ;;
        esac
        ;;
      *)
        _gos_fail verification "archive ${archive_label} contains disallowed non-regular entry (${mode})."
        return 1
        ;;
    esac
  done <"$verbose_file"
}

# Reject symlinks inside the extracted tree that point outside stage_dir/go,
# and refuse a top-level go symlink outright.
_gos_verify_staged_symlinks() {
  local stage_dir="$1" links_file link target resolved_go resolved_target link_dir
  if [ -L "${stage_dir}/go" ]; then
    _gos_fail verification "archive root go/ must not be a symlink."
    return 1
  fi
  [ -d "${stage_dir}/go" ] || return 0
  resolved_go=$(cd -- "${stage_dir}/go" && pwd -P) || return 1
  links_file="$(_gos_dirname "$stage_dir")/staged-links"
  if ! find "${stage_dir}/go" -type l -print0 >"$links_file" 2>/dev/null; then
    _gos_fail verification "could not scan extracted archive for symlinks."
    return 1
  fi
  while IFS= read -r -d '' link; do
    if ! target=$(readlink "$link" 2>/dev/null); then
      _gos_fail verification "could not read symlink target in extracted archive: ${link#"${stage_dir}/"}."
      return 1
    fi
    case "$target" in
      /* | [A-Za-z]:* | \\*)
        _gos_fail verification "archive contains symlink with absolute target: ${link#"${stage_dir}/"} -> ${target}."
        return 1
        ;;
    esac
    link_dir=$(_gos_dirname "$link")
    if [ -e "$link" ]; then
      if [ -d "$link" ]; then
        resolved_target=$(cd -- "$link" 2>/dev/null && pwd -P) || resolved_target=""
      else
        resolved_target=$(cd -- "$(_gos_dirname "${link_dir}/${target}")" 2>/dev/null && pwd -P) || resolved_target=""
      fi
      if [ -z "$resolved_target" ] || ! _gos_path_is_under "$resolved_target" "$resolved_go"; then
        _gos_fail verification "archive symlink escapes go/ root: ${link#"${stage_dir}/"} -> ${target}."
        return 1
      fi
    else
      case "/${target//\\//}/" in
        *"/../"*)
          _gos_fail verification "archive contains escaping dangling symlink: ${link#"${stage_dir}/"} -> ${target}."
          return 1
          ;;
      esac
    fi
  done <"$links_file"
}

# Zip extractors return 0 on success, 1 on a hard failure (unsafe entries or a
# failed extraction), and 3 when the tool cannot read the archive, so the caller
# can fall back to the next tool. _gos_zip_list_error keeps the first line of the
# listing error for the final message.
_gos_zip_list_failed() {
  local tool="$1" err_file="$2" line=""
  [ -f "$err_file" ] && IFS= read -r line <"$err_file" || true
  line="${line%$'\r'}"
  _gos_zip_list_error="${tool}: ${line:-could not list entries}"
}

# Go's x/mod/zip caps module zips and their uncompressed contents at 500 MiB.
_GOS_TOOLCHAIN_ZIP_MAX_BYTES=524288000

_gos_check_zip_size() {
  local archive_label="$1" kind="$2" bytes="$3"
  case "$bytes" in
    '' | *[!0-9]*)
      _gos_fail verification "could not determine ${kind} size of archive ${archive_label}."
      return 1
      ;;
  esac
  if [ "${#bytes}" -gt 15 ] || [ "$bytes" -gt "$_GOS_TOOLCHAIN_ZIP_MAX_BYTES" ]; then
    _gos_fail verification "archive ${archive_label} ${kind} size exceeds ${_GOS_TOOLCHAIN_ZIP_MAX_BYTES} bytes."
    return 1
  fi
}

# Count the bytes the extractor really writes, stopping just past the cap:
# listed sizes come from the archive, and tar listing columns vary by tool.
_gos_check_zip_output_size() {
  local archive_label="$1" bytes
  shift
  bytes=$(
    set -o pipefail
    "$@" 2>/dev/null </dev/null | head -c "$((_GOS_TOOLCHAIN_ZIP_MAX_BYTES + 1))" | wc -c | tr -d ' '
  ) || [ "${bytes:-0}" -gt "$_GOS_TOOLCHAIN_ZIP_MAX_BYTES" ] || bytes=""
  _gos_check_zip_size "$archive_label" uncompressed "$bytes"
}

_gos_extract_zip_unzip() {
  local tmp_file="$1" stage_dir="$2" entries_file="$3" verbose_file="$4" archive_label="$5" err_file="$6" expected_root="${7:-go}"
  if ! unzip -Z1 "$tmp_file" >"$entries_file" 2>"$err_file"; then
    _gos_zip_list_failed unzip "$err_file"
    return 3
  fi
  _gos_inspect_archive_entries_file "$archive_label" "$entries_file" "$expected_root" || return 1
  if unzip -Z "$tmp_file" >"$verbose_file" 2>"$err_file"; then
    if grep -qE '^l' "$verbose_file"; then
      _gos_fail verification "archive ${archive_label} contains a symlink entry."
      return 1
    fi
  elif [ "$expected_root" != "go" ]; then
    # BSD unzip has -Z1 but no long listing, so let tar inspect the module zip.
    _gos_zip_list_failed unzip "$err_file"
    return 3
  fi
  if [ "$expected_root" != "go" ]; then
    _gos_check_zip_size "$archive_label" uncompressed \
      "$(awk '/ bytes uncompressed, / { t = $3 } END { print t }' "$verbose_file")" || return 1
    _gos_check_zip_output_size "$archive_label" unzip -P gos -p "$tmp_file" || return 1
  fi
  # The dummy password makes encrypted entries fail instead of prompting.
  unzip -P gos -q "$tmp_file" -d "$stage_dir" || return 1
}

_gos_extract_zip_tar() {
  local tar_cmd="$1" tmp_file="$2" stage_dir="$3" entries_file="$4" verbose_file="$5" archive_label="$6" err_file="$7" expected_root="${8:-go}"
  local reject_symlinks="false"
  local -a extract
  [ "$expected_root" = "go" ] || reject_symlinks="true"
  extract=("$tar_cmd")
  # bsdtar also prompts on the terminal for encrypted zip entries.
  case "$("$tar_cmd" --version 2>/dev/null)" in *bsdtar*) extract=("$tar_cmd" --passphrase gos) ;; esac
  # GNU tar (the one Git for Windows puts first on PATH) cannot read zip, so a
  # listing failure here means "try the next tool", not a broken archive.
  if ! "$tar_cmd" -tf "$tmp_file" >"$entries_file" 2>"$err_file"; then
    _gos_zip_list_failed "$tar_cmd" "$err_file"
    return 3
  fi
  _gos_normalize_tar_listing "$entries_file" || return 1
  _gos_inspect_archive_entries_file "$archive_label" "$entries_file" "$expected_root" || return 1
  if ! "$tar_cmd" -tvf "$tmp_file" >"$verbose_file" 2>/dev/null \
    || ! _gos_normalize_tar_listing "$verbose_file"; then
    _gos_error "failed to inspect zip archive metadata: ${archive_label}."
    return 1
  fi
  _gos_inspect_tar_verbose_file "$archive_label" "$verbose_file" "$reject_symlinks" || return 1
  if [ "$expected_root" != "go" ]; then
    _gos_check_zip_output_size "$archive_label" "${extract[@]}" -xOf "$tmp_file" || return 1
  fi
  "${extract[@]}" -xf "$tmp_file" -C "$stage_dir" || return 1
}

# Windows 10+ ships bsdtar as System32\tar.exe, which reads zip. In Git Bash it
# sits behind Git's own GNU tar on PATH, so name it explicitly as a candidate.
_gos_windows_system_tar() {
  local root="${SYSTEMROOT:-${WINDIR:-}}" unix_root candidate
  [ -n "$root" ] || return 1
  command -v cygpath &>/dev/null || return 1
  unix_root=$(cygpath -u "$root" 2>/dev/null) || return 1
  candidate="${unix_root%/}/System32/tar.exe"
  [ -f "$candidate" ] || return 1
  printf '%s\n' "$candidate"
}

_gos_extract_zip_powershell() {
  local tmp_file="$1" stage_dir="$2" archive_label="$3" expected_root="${4:-go}"
  local ps_archive ps_stage
  ps_archive=$(cygpath -w "$tmp_file") || {
    _gos_error "failed to convert archive path for PowerShell."
    return 1
  }
  ps_stage=$(cygpath -w "$stage_dir") || {
    _gos_error "failed to convert stage path for PowerShell."
    return 1
  }
  # Validate archive entries against ZipSlip before Expand-Archive runs, and
  # count the bytes each module zip entry really holds: declared sizes can lie.
  # The PowerShell command intentionally receives literal $env: lookups.
  local ps_rc=0
  # shellcheck disable=SC2016
  GOS_PS_ARCHIVE="$ps_archive" \
    GOS_PS_DESTINATION="$ps_stage" \
    GOS_PS_EXPECTED_ROOT="$expected_root" \
    GOS_PS_MAX_BYTES="$_GOS_TOOLCHAIN_ZIP_MAX_BYTES" \
    powershell.exe -NoProfile -NonInteractive -Command \
    '$ErrorActionPreference = "Stop"; Add-Type -AssemblyName System.IO.Compression.FileSystem; $root = $env:GOS_PS_EXPECTED_ROOT; $seen = New-Object "System.Collections.Generic.HashSet[string]" ([StringComparer]::OrdinalIgnoreCase); $total = [long]0; $buf = New-Object byte[] 65536; $z = [IO.Compression.ZipFile]::OpenRead($env:GOS_PS_ARCHIVE); try { if ($z.Entries.Count -eq 0) { exit 44 }; foreach ($e in $z.Entries) { $p = ($e.FullName -replace "\\","/") -replace "^(\./)+",""; if ($p -match "^([A-Za-z]:|/)" -or ($p -match "//|/\./|/\.$") -or ("/$p/" -match "/\.\./") -or (($p -cne $root) -and (-not $p.StartsWith($root + "/", [StringComparison]::Ordinal)))) { [Console]::Error.WriteLine("Unsafe archive entry: $($e.FullName)"); exit 44 }; if ($root -cne "go") { if (($p -cne "") -and (-not $p.EndsWith("/", [StringComparison]::Ordinal)) -and (-not $seen.Add($p))) { [Console]::Error.WriteLine("Duplicate archive entry: $($e.FullName)"); exit 44 }; $s = $e.Open(); try { while (($n = $s.Read($buf, 0, $buf.Length)) -gt 0) { $total += $n; if ($total -gt [long]$env:GOS_PS_MAX_BYTES) { [Console]::Error.WriteLine("Archive uncompressed size exceeds limit"); exit 44 } } } finally { $s.Dispose() } } } } finally { $z.Dispose() }; Expand-Archive -LiteralPath $env:GOS_PS_ARCHIVE -DestinationPath $env:GOS_PS_DESTINATION -Force' || ps_rc=$?
  if [ "$ps_rc" -eq 44 ]; then
    _gos_fail verification "archive ${archive_label} contains unsafe or empty zip entries."
    return 1
  elif [ "$ps_rc" -ne 0 ]; then
    return 1
  fi
}

# Try each zip extractor in turn: unzip, tar on PATH, Windows' own tar.exe, then
# PowerShell. A tool that cannot read the archive hands over to the next one.
_gos_extract_zip() {
  local tmp_file="$1" stage_dir="$2" entries_file="$3" verbose_file="$4" archive_label="$5" expected_root="${6:-go}"
  local err_file="${entries_file}.err" rc tried="" path_tar="" system_tar=""
  _gos_zip_list_error=""
  if [ "$expected_root" != "go" ]; then
    _gos_check_zip_size "$archive_label" compressed "$(wc -c <"$tmp_file" | tr -d ' ')" || return 1
  fi

  if command -v unzip &>/dev/null; then
    tried="unzip"
    rc=0
    _gos_extract_zip_unzip "$tmp_file" "$stage_dir" "$entries_file" "$verbose_file" "$archive_label" "$err_file" "$expected_root" || rc=$?
    [ "$rc" -eq 3 ] || return "$rc"
  fi

  if path_tar=$(command -v tar 2>/dev/null) && [ -n "$path_tar" ]; then
    tried="${tried:+${tried}, }tar"
    rc=0
    _gos_extract_zip_tar tar "$tmp_file" "$stage_dir" "$entries_file" "$verbose_file" "$archive_label" "$err_file" "$expected_root" || rc=$?
    [ "$rc" -eq 3 ] || return "$rc"
  fi

  if system_tar=$(_gos_windows_system_tar) && [ "$system_tar" != "$path_tar" ]; then
    tried="${tried:+${tried}, }System32 tar.exe"
    rc=0
    _gos_extract_zip_tar "$system_tar" "$tmp_file" "$stage_dir" "$entries_file" "$verbose_file" "$archive_label" "$err_file" "$expected_root" || rc=$?
    [ "$rc" -eq 3 ] || return "$rc"
  fi

  if command -v powershell.exe &>/dev/null && command -v cygpath &>/dev/null; then
    _gos_extract_zip_powershell "$tmp_file" "$stage_dir" "$archive_label" "$expected_root"
    return
  fi

  if [ -z "$tried" ]; then
    _gos_error "no extraction tool found (unzip, tar, or powershell with cygpath)."
  else
    _gos_error "failed to list zip archive entries: ${archive_label} (tried ${tried}; ${_gos_zip_list_error})."
  fi
  return 1
}

_gos_extract_archive() {
  local ext="$1" tmp_file="$2" stage_dir="$3"
  local work_dir entries_file verbose_file archive_label="${tmp_file##*/}"
  work_dir=$(_gos_dirname "$stage_dir")
  entries_file="${work_dir}/archive-entries"
  verbose_file="${work_dir}/archive-verbose"

  if [ "$ext" = "zip" ]; then
    _gos_extract_zip "$tmp_file" "$stage_dir" "$entries_file" "$verbose_file" "$archive_label" || return 1
  else
    if ! tar -tzf "$tmp_file" >"$entries_file" 2>/dev/null \
      || ! _gos_normalize_tar_listing "$entries_file"; then
      _gos_error "failed to list archive entries: ${archive_label}."
      return 1
    fi
    _gos_inspect_archive_entries_file "$archive_label" "$entries_file" || return 1
    if ! tar -tvzf "$tmp_file" >"$verbose_file" 2>/dev/null \
      || ! _gos_normalize_tar_listing "$verbose_file"; then
      _gos_error "failed to inspect archive metadata: ${archive_label}."
      return 1
    fi
    _gos_inspect_tar_verbose_file "$archive_label" "$verbose_file" || return 1
    tar -C "$stage_dir" -xzf "$tmp_file" || return 1
  fi
  _gos_verify_staged_symlinks "$stage_dir"
}

_gos_validate_staged_install() {
  local staged_go_dir="$1"
  local staged_go_bin="${staged_go_dir}/bin/go"

  if [ ! -x "$staged_go_bin" ]; then
    _gos_error "archive did not contain an executable go/bin/go."
    return 1
  fi
}

_gos_has_base64_tool() {
  command -v base64 &>/dev/null || command -v openssl &>/dev/null || command -v python3 &>/dev/null
}

_gos_hex_to_base64() {
  local hex="$1" i=0 byte oct="" part="" out=""
  local LC_ALL=C hex_re='^[0-9a-fA-F]{64}$' b64_re='^[A-Za-z0-9+/]{43}=$'
  [[ "$hex" =~ $hex_re ]] || return 1
  while [ "$i" -lt 64 ]; do
    byte="${hex:$i:2}"
    printf -v part '\\0%03o' "0x${byte}"
    oct="${oct}${part}"
    i=$((i + 2))
  done
  if command -v base64 &>/dev/null; then
    out=$(printf '%b' "$oct" | base64 | tr -d '\r\n') || return 1
  elif command -v openssl &>/dev/null; then
    out=$(printf '%b' "$oct" | openssl base64 -A | tr -d '\r\n') || return 1
  elif command -v python3 &>/dev/null; then
    out=$(printf '%b' "$oct" | python3 -c 'import base64, sys; sys.stdout.write(base64.b64encode(sys.stdin.buffer.read()).decode("ascii"))') || return 1
  else
    return 1
  fi
  [[ "$out" =~ $b64_re ]] || return 1
  printf '%s\n' "$out"
}

# Parse a sumdb /lookup/<module>@<version> response and extract the exact h1:
# hash for <module> <version> from the record body before the first blank line.
_gos_parse_sumdb_h1() {
  local lookup_file="$1" module_path="$2" mod_ver="$3"
  local line="" line_num=0 matched="" match_count=0 prefix="${module_path} ${mod_ver} " candidate=""
  local LC_ALL=C num_re='^[0-9]+$' h1_re='^h1:[A-Za-z0-9+/]{43}=$'
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"
    line_num=$((line_num + 1))
    if [ "$line_num" -eq 1 ]; then
      [[ "$line" =~ $num_re ]] || return 1
      continue
    fi
    [ -n "$line" ] || break
    case "$line" in
      "${prefix}"*)
        candidate="${line#"${prefix}"}"
        if [[ "$candidate" =~ $h1_re ]]; then
          matched="$candidate"
          match_count=$((match_count + 1))
        else
          return 1
        fi
        ;;
    esac
  done <"$lookup_file"
  [ "$match_count" -eq 1 ] || return 1
  printf '%s\n' "$matched"
}

# Verifier key of sum.golang.org, as in Go's cmd/go/internal/modfetch/key.go.
# Never read it from the environment: it is what the signature is checked against.
_GOS_SUMDB_KEY='sum.golang.org+033de0ae+Ac4zctda0e5eza+HJyk9SxEdh+s3Ux18htTTAD8OuAn8'

_GOS_SUMDB_PYTHON_HINT="Install a python3 that works in any directory (on macOS: xcode-select --install)."
_GOS_SUMDB_PYTHON_REQUIRED="GOS_REQUIRE_SUMDB_SIGNATURE=1 requires a working python3 to check the sumdb signature. ${_GOS_SUMDB_PYTHON_HINT}"

# Print the real path of the python3 that checks the sumdb signature. Resolving
# it from / keeps version-manager shims and relative PATH entries from letting
# the current directory choose it.
_gos_sumdb_python() (
  cd / || exit 1
  python=$(command -v python3) || exit 1
  # This macOS path is a shim that may offer to install the developer tools.
  if [ "$python" = "/usr/bin/python3" ] && [ "$(_gos_os)" = "darwin" ]; then
    xcode-select -p >/dev/null 2>&1 </dev/null || exit 1
  fi
  # On Windows, print() would encode the path in the ANSI code page.
  python=$("$python" -I -c 'import os, sys; sys.stdout.buffer.write(os.fsencode(sys.executable))' 2>/dev/null </dev/null) || exit 1
  if command -v cygpath >/dev/null 2>&1; then
    python=$(cygpath -u "$python" 2>/dev/null) || exit 1
  fi
  "$python" -I -c 'import base64, hashlib; hashlib.sha512()' >/dev/null 2>&1 </dev/null || exit 1
  printf '%s\n' "$python"
)

# Read ./sumdb-lookup and check its Ed25519 signature. "tiles" then prints the
# tiles the inclusion proof needs and "ok"; "check" recomputes the tree root from
# them and prints "verified". A failure prints a fixed reason and exits 1.
_gos_sumdb_note_helper() {
  local python="$1" mode="$2"
  "$python" -I - "$mode" "$_GOS_SUMDB_KEY" <<'GOS_SUMDB_PY'
import base64, hashlib, sys

KEY = sys.argv[2]
P = 2**255 - 19
L = 2**252 + 27742317777372353535851937790883648493
D = -121665 * pow(121666, P - 2, P) % P
SQRT_M1 = pow(2, (P - 1) // 4, P)


class Bad(Exception):
    pass


# Ed25519 (RFC 8032) on extended coordinates. All inputs are public, so nothing
# here needs constant time.
def add(p, q):
    a = (p[1] - p[0]) * (q[1] - q[0]) % P
    b = (p[1] + p[0]) * (q[1] + q[0]) % P
    c = 2 * p[3] * q[3] * D % P
    d = 2 * p[2] * q[2] % P
    e, f, g, h = b - a, d - c, d + c, b + a
    return (e * f % P, g * h % P, f * g % P, e * h % P)


def mul(s, p):
    q = (0, 1, 1, 0)
    while s:
        if s & 1:
            q = add(q, p)
        p = add(p, p)
        s >>= 1
    return q


def point(b):
    y = int.from_bytes(b, "little")
    sign = y >> 255
    y &= (1 << 255) - 1
    if y >= P:
        raise Bad("point")
    x2 = (y * y - 1) * pow(D * y * y + 1, P - 2, P) % P
    x = pow(x2, (P + 3) // 8, P)
    if (x * x - x2) % P:
        x = x * SQRT_M1 % P
    if (x * x - x2) % P or (x == 0 and sign):
        raise Bad("point")
    if x & 1 != sign:
        x = P - x
    return (x, y, 1, x * y % P)


BASE = point(b"\x58" + b"\x66" * 31)


def ed25519(pub, msg, sig):
    if len(pub) != 32 or len(sig) != 64:
        return False
    s = int.from_bytes(sig[32:], "little")
    if s >= L:
        return False
    a, r = point(pub), point(sig[:32])
    k = int.from_bytes(hashlib.sha512(sig[:32] + pub + msg).digest(), "little") % L
    x, y = mul(s, BASE), add(r, mul(k, a))
    return (x[0] * y[2] - y[0] * x[2]) % P == 0 and (x[1] * y[2] - y[1] * x[2]) % P == 0


# <id>\n<record>\n\n<tree note>\n\n<signatures>, split as Go's note package does.
# Other signers and extra note lines are allowed, as Go does.
def parse(raw):
    for c in raw.decode("utf-8"):
        if (c < " " and c != "\n") or "\x7f" <= c <= "\x9f":
            raise Bad("control character")
    head, _, rest = raw.partition(b"\n\n")
    num, _, record = (head + b"\n").partition(b"\n")
    note, _, sigs = rest.rpartition(b"\n\n")
    note += b"\n"
    f = note.split(b"\n")
    if f[0] != b"go.sum database tree" or len(f) < 4:
        raise Bad("note")
    for n in (num, f[1]):
        if not n.isdigit() or len(n) > 18 or str(int(n)).encode() != n:
            raise Bad("number")
    root = base64.b64decode(f[2], validate=True)
    if len(root) != 32:
        raise Bad("root")
    # The first key byte is the algorithm; 1 is Ed25519.
    name, key_id, key = KEY.split("+", 2)
    key_id, key = bytes.fromhex(key_id), base64.b64decode(key)[1:]
    if not sigs.endswith(b"\n"):
        raise Bad("signatures")
    signed = False
    for line in sigs.decode("utf-8")[:-1].split("\n"):
        p = line.split(" ")
        if len(p) != 3 or p[0] != "\u2014":
            raise Bad("signature line")
        sig = base64.b64decode(p[2], validate=True)
        if p[1] == name and sig[:4] == key_id and not signed:
            if not ed25519(key, note, sig[4:]):
                raise Bad("signature")
            signed = True
    if not signed:
        raise Bad("no known signature")
    n, size = int(num), int(f[1])
    if n >= size:
        raise Bad("record outside tree")
    return n, size, record, root


def node(a, b):
    return hashlib.sha256(b"\x01" + a + b).digest()


# A tile holds up to 256 hashes of one level: tile/8/<level>/<index>[.p/<width>].
def tile_path(level, n, width):
    s = "%03d" % (n % 1000)
    while n >= 1000:
        n //= 1000
        s = "x%03d/%s" % (n % 1000, s)
    return "tile/8/%d/%s%s" % (level, s, "" if width == 256 else ".p/%d" % width)


# Tree root computed from this record's own hash and the tiles around it.
def tree_root(n, size, leaf, get):
    def subtree(height, i):
        level, k = height // 8, height % 8
        first = i << k
        tile = first >> 8
        width = min(256, (size >> (8 * level)) - (tile << 8))
        data = get(tile_path(level, tile, width), width * 32)
        first &= 255
        hs = [data[32 * j:32 * j + 32] for j in range(first, first + (1 << k))]
        while len(hs) > 1:
            hs = [node(hs[j], hs[j + 1]) for j in range(0, len(hs), 2)]
        return hs[0]

    def span(lo, hi):
        m = hi - lo
        if lo <= n < hi:
            if m == 1:
                return leaf
        elif m & (m - 1) == 0:
            height = m.bit_length() - 1
            return subtree(height, lo >> height)
        k = 1 << ((m - 1).bit_length() - 1)
        return node(span(lo, lo + k), span(lo + k, hi))

    return span(0, size)


def main():
    with open("sumdb-lookup", "rb") as lookup:
        n, size, record, root = parse(lookup.read())
    leaf = hashlib.sha256(b"\x00" + record).digest()
    if sys.argv[1] == "tiles":
        need = []

        def get(path, length):
            if path not in need:
                need.append(path)
            return bytes(length)

        tree_root(n, size, leaf, get)
        return "\n".join(need + ["ok"])

    def get(path, length):
        with open(path.replace("/", "_"), "rb") as tile:
            data = tile.read()
        if len(data) != length:
            raise Bad("tile size")
        return data

    if tree_root(n, size, leaf, get) != root:
        raise Bad("inclusion")
    return "verified"


try:
    print(main())
except Exception as e:
    print(e if isinstance(e, Bad) else type(e).__name__)
    sys.exit(1)
GOS_SUMDB_PY
}

# Download <url> to <file>, at most <max> bytes. Each attempt starts over, as a
# curl retry on stdout would append to the bytes already written. Waiting between
# attempts, as curl does, lets a brief server error pass.
_gos_sumdb_download() {
  local url="$1" file="$2" max="$3" netrc_mode="$4" rc=0 delay
  for delay in 1 2 ""; do
    rc=0
    _gos_download_capped "$url" "$file" "$max" - "$netrc_mode" 2>/dev/null </dev/null || rc=$?
    if [ "$rc" -ne 1 ] || [ -z "$delay" ]; then
      break
    fi
    sleep "$delay"
  done
  return "$rc"
}

# Check that the downloaded lookup is signed by sum.golang.org and that its
# record is in the signed tree. Any failure here is exit 4: once python3 works,
# nothing the server sends or omits may downgrade the check to "unchecked".
_gos_sumdb_authenticate() {
  local work_dir="$1" sumdb_base="$2" netrc_mode="$3" mod_prefix="$4" quiet="$5" python="$6"
  local out path file rc=0 width
  local no_result="python3 (${python}) failed while checking the sumdb signature for ${mod_prefix}."
  out=$(CDPATH='' cd -- "$work_dir" && _gos_sumdb_note_helper "$python" tiles 2>/dev/null) || rc=$?
  # Python on Windows ends its lines with CRLF.
  out="${out//$'\r'/}"
  if [ "$rc" -ne 0 ] || [ "${out##*$'\n'}" != "ok" ]; then
    out="${out##*$'\n'}"
    if [ -n "$out" ]; then
      out="sumdb response for ${mod_prefix} is not a valid record signed by sum.golang.org (${out})."
    fi
    _gos_sumdb_fail "$quiet" "${out:-$no_result}"
    return 1
  fi

  for path in ${out%ok}; do
    file="${work_dir}/${path//\//_}"
    rc=0
    _gos_sumdb_download "${sumdb_base}/${path}" "$file" 8192 "$netrc_mode" || rc=$?
    # Servers may drop a partial tile once the full one exists.
    if [ "$rc" -eq 1 ] && [ "$path" != "${path%.p/*}" ]; then
      width="${path##*/}"
      rc=0
      { _gos_sumdb_download "${sumdb_base}/${path%.p/*}" "${file}.full" 8192 "$netrc_mode" \
        && [ "$(wc -c <"${file}.full" | tr -d ' ')" = "8192" ] \
        && head -c "$((width * 32))" "${file}.full" >"$file"; } || rc=1
    fi
    if [ "$rc" -ne 0 ]; then
      _gos_sumdb_fail "$quiet" "could not download the inclusion proof for ${mod_prefix} from ${sumdb_base}."
      return 1
    fi
  done

  rc=0
  out=$(CDPATH='' cd -- "$work_dir" && _gos_sumdb_note_helper "$python" check 2>/dev/null) || rc=$?
  out="${out//$'\r'/}"
  if [ "$rc" -ne 0 ] || [ "$out" != "verified" ]; then
    out="${out##*$'\n'}"
    if [ -n "$out" ]; then
      out="sumdb record for ${mod_prefix} is not included in the signed tree (${out})."
    fi
    _gos_sumdb_fail "$quiet" "${out:-$no_result}"
    return 1
  fi
}

# Compute Go's golang.org/x/mod/sumdb/dirhash.Hash1 ("h1:...") over <dir>,
# prefixing each relative file path with <prefix>/. Leaves sorted names and
# aligned SHA-256 hashes under <work_dir> so callers can reuse them.
_gos_dirhash_h1() {
  local dir="$1" prefix="$2" work_dir="$3"
  local hash_tool rel file_count=0 summary_hex b64
  hash_tool=$(_gos_sha256_tool) || return 1
  mkdir -p "$work_dir" || return 1

  if ! (cd "$dir" && find . -type f -print0) >"${work_dir}/dirhash-raw" \
    || [ ! -s "${work_dir}/dirhash-raw" ]; then
    return 1
  fi

  exec 4>"${work_dir}/dirhash-unsorted"
  while IFS= read -r -d '' rel; do
    rel="${rel#./}"
    [ -n "$rel" ] || continue
    case "$rel" in
      *$'\n'*)
        exec 4>&-
        return 1
        ;;
    esac
    printf '%s\n' "$rel" >&4
  done <"${work_dir}/dirhash-raw"
  exec 4>&-

  [ -s "${work_dir}/dirhash-unsorted" ] || return 1
  LC_ALL=C sort "${work_dir}/dirhash-unsorted" >"${work_dir}/dirhash-names" || return 1

  exec 4>"${work_dir}/dirhash-nul"
  while IFS= read -r rel; do
    [ -n "$rel" ] || continue
    printf './%s\0' "$rel" >&4
    file_count=$((file_count + 1))
  done <"${work_dir}/dirhash-names"
  exec 4>&-
  [ "$file_count" -gt 0 ] || return 1

  # shellcheck disable=SC2086 # hash_tool is a command plus its flags
  if ! (cd "$dir" && xargs -0 $hash_tool <"${work_dir}/dirhash-nul" | awk '{ sub(/^\\/, "", $1); if (length($1) != 64 || $1 !~ /^[0-9a-fA-F]+$/) exit 1; print tolower($1) }') >"${work_dir}/dirhash-hashes" \
    || [ "$(grep -c . "${work_dir}/dirhash-hashes")" -ne "$file_count" ]; then
    return 1
  fi

  if ! _GOS_DIRHASH_NAMES="${work_dir}/dirhash-names" _GOS_DIRHASH_PREFIX="$prefix" awk '
    BEGIN {
      name_file = ENVIRON["_GOS_DIRHASH_NAMES"]
      prefix = ENVIRON["_GOS_DIRHASH_PREFIX"]
    }
    {
      if ((getline name < name_file) <= 0) exit 1
      if (prefix != "") printf "%s  %s/%s\n", $0, prefix, name
      else printf "%s  %s\n", $0, name
    }
    END {
      if ((getline extra < name_file) > 0) exit 1
    }
  ' "${work_dir}/dirhash-hashes" >"${work_dir}/dirhash-summary"; then
    return 1
  fi

  # shellcheck disable=SC2086 # hash_tool is a command plus its flags
  summary_hex=$($hash_tool "${work_dir}/dirhash-summary" | awk '{ sub(/^\\/, "", $1); print tolower($1) }') || summary_hex=""
  b64=$(_gos_hex_to_base64 "$summary_hex") || return 1
  printf 'h1:%s\n' "$b64"
}

_GOS_SUMDB_ERROR=""
# "verified", or "unchecked" when no python3 can check the signature.
_GOS_SUMDB_SIGNATURE=""
# A lookup record and its signed tree note take about 1 KiB.
_GOS_SUMDB_LOOKUP_MAX_BYTES=1048576

_gos_sumdb_fail() {
  local quiet="$1" message="$2"
  _GOS_SUMDB_ERROR="$message"
  if [ "$quiet" != "true" ]; then
    _gos_fail verification "$message"
  fi
}

# Independently verify a staged or installed Go tree against sum.golang.org and
# proxy.golang.org (golang.org/toolchain@v0.0.1-go<version>.<os>-<arch>).
# Fails closed with exit 4 (verification) on missing tools (without python3 it
# succeeds and leaves _GOS_SUMDB_SIGNATURE="unchecked" for the caller), pre-1.21
# versions, network errors, h1: mismatch, unexpected symlinks, or file
# discrepancies. Also rejects files under the space-separated extra_dirs that
# are absent from the verified module zip. When quiet is true, records _GOS_SUMDB_ERROR without
# calling _gos_fail so cmd_verify can emit a single report/error.
_gos_verify_sumdb() {
  local version="$1" os="$2" arch="$3" installed_go_dir="$4" work_dir="$5"
  local extra_dirs="${6:-}" quiet="${7:-false}"
  local hash_tool sumdb_arch mod_path="golang.org/toolchain" mod_ver mod_prefix
  local sumdb_base goproxy_base lookup_url zip_url rc
  local sumdb_netrc="no-netrc" goproxy_netrc="no-netrc"
  local expected_h1 actual_h1 zip_stage zip_root
  local ver_major ver_minor ver_rest LC_ALL=C digits_re='^[0-9]+$' python=""
  _GOS_SUMDB_ERROR=""
  _GOS_SUMDB_SIGNATURE=""
  # Later steps cd into trees and read work files, so a relative TMPDIR breaks.
  # Let cd resolve it: Git Bash also accepts drive paths such as D:\a.
  if ! mkdir -p "$work_dir" || ! work_dir=$(CDPATH='' cd -- "$work_dir" && pwd); then
    _gos_sumdb_fail "$quiet" "could not create temporary staging directory for sumdb verification."
    return 1
  fi

  ver_major="${version%%.*}"
  ver_rest="${version#*.}"
  ver_minor="${ver_rest%%[!0-9]*}"
  if [[ "$ver_major" =~ $digits_re ]] && [[ "$ver_minor" =~ $digits_re ]] \
    && { [ "$ver_major" -lt 1 ] || { [ "$ver_major" -eq 1 ] && [ "$ver_minor" -lt 21 ]; }; }; then
    _gos_sumdb_fail "$quiet" "GOS_VERIFY=sumdb requires Go 1.21 or newer (go${version} has no published golang.org/toolchain module)."
    return 1
  fi

  if ! hash_tool=$(_gos_sha256_tool); then
    _gos_sumdb_fail "$quiet" "GOS_VERIFY=sumdb requires a SHA256 tool (sha256sum, shasum, or BSD sha256)."
    return 1
  fi
  if ! _gos_has_base64_tool; then
    _gos_sumdb_fail "$quiet" "GOS_VERIFY=sumdb requires base64, openssl, or python3 to compute dirhash h1: digests."
    return 1
  fi
  # GNU tar cannot read zip; only bsdtar (libarchive) can.
  local tar_version
  tar_version=$(tar --version 2>/dev/null) || tar_version=""
  if ! command -v unzip &>/dev/null && [[ "$tar_version" != *bsdtar* ]] \
    && ! _gos_windows_system_tar >/dev/null \
    && ! { command -v powershell.exe &>/dev/null && command -v cygpath &>/dev/null; }; then
    _gos_sumdb_fail "$quiet" "GOS_VERIFY=sumdb requires unzip (or a zip-capable tar) to inspect toolchain module zips."
    return 1
  fi

  sumdb_arch=$(_gos_goarch "$arch")
  mod_ver="v0.0.1-go${version}.${os}-${sumdb_arch}"
  mod_prefix="${mod_path}@${mod_ver}"
  sumdb_base=$(_gos_sumdb_base_url)
  goproxy_base=$(_gos_goproxy_base_url)
  # A netrc "default" entry matches any host, so keep it from the public ones.
  ! _gos_url_may_use_netrc "$sumdb_base" || sumdb_netrc="netrc"
  ! _gos_url_may_use_netrc "$goproxy_base" || goproxy_netrc="netrc"
  if ! python=$(_gos_sumdb_python); then
    if [ "${GOS_REQUIRE_SUMDB_SIGNATURE:-}" = "1" ]; then
      _gos_sumdb_fail "$quiet" "$_GOS_SUMDB_PYTHON_REQUIRED"
      return 1
    fi
    _GOS_SUMDB_SIGNATURE="unchecked"
    if [ "$(_gos_url_host "$sumdb_base")" = "sum.golang.org" ]; then
      _gos_progress "The sumdb signature will not be checked (no usable python3)."
    else
      _gos_warning "the hash from ${sumdb_base} is not authenticated: checking its sumdb signature needs a working python3. ${_GOS_SUMDB_PYTHON_HINT}"
    fi
  fi
  lookup_url="${sumdb_base}/lookup/${mod_prefix}"
  zip_url="${goproxy_base}/${mod_path}/@v/${mod_ver}.zip"
  zip_stage="${work_dir}/zip-stage"
  zip_root="${zip_stage}/${mod_prefix}"

  mkdir -p "$zip_stage" || {
    _gos_sumdb_fail "$quiet" "could not create temporary staging directory for sumdb verification."
    return 1
  }

  _gos_progress "Verifying against sumdb (${mod_prefix})..."
  if ! _gos_download_capped "$lookup_url" "${work_dir}/sumdb-lookup" "$_GOS_SUMDB_LOOKUP_MAX_BYTES" "" "$sumdb_netrc" 2>/dev/null \
    || [ ! -s "${work_dir}/sumdb-lookup" ]; then
    _gos_sumdb_fail "$quiet" "sumdb lookup failed for ${mod_prefix} at ${sumdb_base}."
    return 1
  fi

  expected_h1=$(_gos_parse_sumdb_h1 "${work_dir}/sumdb-lookup" "$mod_path" "$mod_ver") || expected_h1=""
  if [ -z "$expected_h1" ]; then
    _gos_sumdb_fail "$quiet" "sumdb lookup response for ${mod_prefix} did not contain a valid h1: hash."
    return 1
  fi
  if [ "$_GOS_SUMDB_SIGNATURE" != "unchecked" ]; then
    _gos_sumdb_authenticate "$work_dir" "$sumdb_base" "$sumdb_netrc" "$mod_prefix" "$quiet" "$python" || return 1
    _GOS_SUMDB_SIGNATURE="verified"
  fi

  rc=0
  _gos_sumdb_download "$zip_url" "${work_dir}/toolchain.zip" "$_GOS_TOOLCHAIN_ZIP_MAX_BYTES" "$goproxy_netrc" || rc=$?
  if [ "$rc" -eq 2 ]; then
    _gos_sumdb_fail "$quiet" "toolchain module zip for ${mod_prefix} exceeds ${_GOS_TOOLCHAIN_ZIP_MAX_BYTES} bytes."
    return 1
  fi
  if [ "$rc" -ne 0 ] || [ ! -s "${work_dir}/toolchain.zip" ]; then
    _gos_sumdb_fail "$quiet" "failed to download toolchain module zip for ${mod_prefix} from ${goproxy_base}."
    return 1
  fi

  if [ "$quiet" = "true" ]; then
    local saved_exit_code="$GOS_EXIT_CODE" saved_exit_class="$GOS_EXIT_CLASS" saved_last_error="$GOS_LAST_ERROR"
    GOS_LAST_ERROR=""
    if ! _gos_extract_zip "${work_dir}/toolchain.zip" "$zip_stage" \
      "${work_dir}/zip-entries" "${work_dir}/zip-verbose" "${mod_ver}.zip" "$mod_prefix" 2>/dev/null; then
      _GOS_SUMDB_ERROR="${GOS_LAST_ERROR:-failed to inspect or extract toolchain module zip for ${mod_prefix}.}"
      GOS_EXIT_CODE="$saved_exit_code"
      GOS_EXIT_CLASS="$saved_exit_class"
      GOS_LAST_ERROR="$saved_last_error"
      return 1
    fi
    GOS_EXIT_CODE="$saved_exit_code"
    GOS_EXIT_CLASS="$saved_exit_class"
    GOS_LAST_ERROR="$saved_last_error"
  else
    if ! _gos_extract_zip "${work_dir}/toolchain.zip" "$zip_stage" \
      "${work_dir}/zip-entries" "${work_dir}/zip-verbose" "${mod_ver}.zip" "$mod_prefix"; then
      [ "$GOS_EXIT_CODE" = "$GOS_EXIT_VERIFICATION" ] \
        || _gos_fail verification "failed to inspect or extract toolchain module zip for ${mod_prefix}."
      _GOS_SUMDB_ERROR="$GOS_LAST_ERROR"
      return 1
    fi
  fi

  if ! find "$zip_stage" -type l -print0 >"${work_dir}/zip-links" 2>/dev/null; then
    _gos_sumdb_fail "$quiet" "could not scan extracted toolchain module zip for symlinks."
    return 1
  fi
  if [ -s "${work_dir}/zip-links" ]; then
    _gos_sumdb_fail "$quiet" "toolchain module zip for ${mod_prefix} contains a symlink."
    return 1
  fi
  if [ ! -d "$zip_root" ] || [ -L "$zip_root" ]; then
    _gos_sumdb_fail "$quiet" "toolchain module zip for ${mod_prefix} did not contain expected root directory."
    return 1
  fi

  actual_h1=$(_gos_dirhash_h1 "$zip_root" "$mod_prefix" "${work_dir}/dirhash") || actual_h1=""
  if [ -z "$actual_h1" ]; then
    _gos_sumdb_fail "$quiet" "could not compute dirhash h1: for ${mod_prefix}."
    return 1
  fi
  if [ "$actual_h1" != "$expected_h1" ]; then
    _gos_sumdb_fail "$quiet" "sumdb h1: mismatch for ${mod_prefix}! Expected ${expected_h1}, got ${actual_h1}."
    return 1
  fi

  # Reject any symlink inside the target tree (including symlinked parent dirs
  # like src/ or bin/), since official Go toolchains ship only regular files.
  if ! (cd "$installed_go_dir" && find . -type l -print0) >"${work_dir}/installed-links" 2>/dev/null; then
    _gos_sumdb_fail "$quiet" "could not scan target tree for symlinks during sumdb verification of go${version}."
    return 1
  fi
  if [ -s "${work_dir}/installed-links" ]; then
    local first_link=""
    IFS= read -r -d '' first_link <"${work_dir}/installed-links" || first_link=""
    first_link="${first_link#./}"
    _gos_sumdb_fail "$quiet" "sumdb verification failed for go${version}: target tree contains unexpected symlink (${first_link//[[:cntrl:]]/?})."
    return 1
  fi

  # Compare every file shipped in the verified module zip against the staged or
  # installed Go tree. Real golang.org/toolchain zips omit a root go.mod and
  # rename nested go.mod files to _go.mod.
  local rel target_rel zip_hash target_hash
  local existing_count=0 missing_count=0 modified_count=0
  local first_missing="" first_modified=""
  exec 4>"${work_dir}/target-nul" 5>"${work_dir}/expected-hashes" 6>"${work_dir}/target-names"
  exec 7<"${work_dir}/dirhash/dirhash-names" 8<"${work_dir}/dirhash/dirhash-hashes"
  while IFS= read -r rel <&7; do
    IFS= read -r zip_hash <&8 || zip_hash=""
    [ -n "$rel" ] || continue
    case "$rel" in
      _go.mod) target_rel="go.mod" ;;
      */_go.mod) target_rel="${rel%_go.mod}go.mod" ;;
      *) target_rel="$rel" ;;
    esac
    if [ ! -f "${installed_go_dir}/${target_rel}" ]; then
      missing_count=$((missing_count + 1))
      [ -n "$first_missing" ] || first_missing="$target_rel"
    elif [ -L "${installed_go_dir}/${target_rel}" ]; then
      modified_count=$((modified_count + 1))
      [ -n "$first_modified" ] || first_modified="$target_rel"
    else
      printf './%s\0' "$target_rel" >&4
      printf '%s\n' "$zip_hash" >&5
      printf '%s\n' "$target_rel" >&6
      existing_count=$((existing_count + 1))
    fi
  done
  exec 4>&- 5>&- 6>&- 7<&- 8<&-

  if [ "$existing_count" -gt 0 ]; then
    # shellcheck disable=SC2086 # hash_tool is a command plus its flags
    if ! (cd "$installed_go_dir" && xargs -0 $hash_tool <"${work_dir}/target-nul" | awk '{ sub(/^\\/, "", $1); if (length($1) != 64 || $1 !~ /^[0-9a-fA-F]+$/) exit 1; print tolower($1) }') >"${work_dir}/target-hashes" \
      || [ "$(grep -c . "${work_dir}/target-hashes")" -ne "$existing_count" ]; then
      _gos_sumdb_fail "$quiet" "could not hash installed files during sumdb verification of go${version}."
      return 1
    fi
    exec 4<"${work_dir}/target-names" 5<"${work_dir}/expected-hashes" 6<"${work_dir}/target-hashes"
    while IFS= read -r target_rel <&4; do
      IFS= read -r zip_hash <&5 || zip_hash=""
      IFS= read -r target_hash <&6 || target_hash=""
      if [ -z "$zip_hash" ] || [ "$zip_hash" != "$target_hash" ]; then
        modified_count=$((modified_count + 1))
        [ -n "$first_modified" ] || first_modified="$target_rel"
      fi
    done
    exec 4<&- 5<&- 6<&-
  fi

  if [ "$modified_count" -ne 0 ] || [ "$missing_count" -ne 0 ]; then
    local detail=""
    if [ "$modified_count" -ne 0 ]; then
      detail="${modified_count} modified (${first_modified})"
    fi
    if [ "$missing_count" -ne 0 ]; then
      detail="${detail:+${detail}, }${missing_count} missing (${first_missing})"
    fi
    _gos_sumdb_fail "$quiet" "sumdb verification failed for go${version}: tree differs from ${mod_prefix} (${detail})."
    return 1
  fi

  # Reject files injected under executable or stdlib trees. Official go.dev
  # archives only add api/, doc/, misc/, and test/ beyond the module zip.
  if [ -n "$extra_dirs" ]; then
    local check_dir
    local -a check_dirs=()
    for check_dir in $extra_dirs; do
      [ -d "${installed_go_dir}/${check_dir}" ] && check_dirs+=("$check_dir")
    done
    if [ "${#check_dirs[@]}" -gt 0 ]; then
      if ! (cd "$installed_go_dir" && find "${check_dirs[@]}" -type f -print0) >"${work_dir}/staged-exec-raw" 2>/dev/null; then
        _gos_sumdb_fail "$quiet" "could not scan target tree for unexpected files during sumdb verification of go${version}."
        return 1
      fi
      exec 4>"${work_dir}/staged-exec-names"
      while IFS= read -r -d '' rel; do
        rel="${rel#./}"
        [ -n "$rel" ] || continue
        case "$rel" in
          *$'\n'*)
            exec 4>&-
            _gos_sumdb_fail "$quiet" "sumdb verification failed for go${version}: target tree contains filename with newline."
            return 1
            ;;
        esac
        printf '%s\n' "$rel" >&4
      done <"${work_dir}/staged-exec-raw"
      exec 4>&-
      if ! awk '
        NR == FNR { allowed[$0] = 1; next }
        !($0 in allowed) { print }
      ' "${work_dir}/target-names" "${work_dir}/staged-exec-names" | LC_ALL=C sort >"${work_dir}/extra-files"; then
        _gos_sumdb_fail "$quiet" "could not compare staged files against ${mod_prefix}."
        return 1
      fi
      if [ -s "${work_dir}/extra-files" ]; then
        local extra_count first_extra=""
        extra_count=$(grep -c . "${work_dir}/extra-files") || extra_count=1
        IFS= read -r first_extra <"${work_dir}/extra-files" || first_extra=""
        _gos_sumdb_fail "$quiet" "sumdb verification failed for go${version}: tree contains ${extra_count} unexpected file(s) not in ${mod_prefix} (${first_extra//[[:cntrl:]]/?})."
        return 1
      fi
    fi
  fi

  if [ "$_GOS_SUMDB_SIGNATURE" = "verified" ]; then
    _gos_progress "Sumdb verified (${expected_h1}, signature verified)."
  else
    _gos_progress "Sumdb verified (${expected_h1}, signature unchecked)."
  fi
}

_gos_restore_backup() {
  local backup_dir="$1"

  _gos_progress "Rolling back Go installation..."
  _gos_sudo rm -rf "$GOS_INSTALL_DIR" || return 1

  # -L so a side-by-side symlink backup is restored too; -d alone would silently
  # drop it and leave the install slot empty.
  if [ -n "$backup_dir" ] && { [ -e "$backup_dir" ] || [ -L "$backup_dir" ]; }; then
    _gos_sudo mv "$backup_dir" "$GOS_INSTALL_DIR" || return 1
  fi
}

_gos_restore_replacement_backup() {
  if [ -n "$GOS_REPLACEMENT_BACKUP" ] && { [ -e "$GOS_REPLACEMENT_BACKUP" ] || [ -L "$GOS_REPLACEMENT_BACKUP" ]; }; then
    if ! _gos_sudo_for "$GOS_REPLACEMENT_TARGET" rm -rf "$GOS_REPLACEMENT_TARGET" \
      || ! _gos_sudo_for "$GOS_REPLACEMENT_TARGET" mv "$GOS_REPLACEMENT_BACKUP" "$GOS_REPLACEMENT_TARGET"; then
      _gos_warning "could not restore ${GOS_REPLACEMENT_BACKUP}; move it back to ${GOS_REPLACEMENT_TARGET} manually."
      return 1
    fi
    GOS_REPLACEMENT_BACKUP=""
    GOS_REPLACEMENT_TARGET=""
  fi
  return 0
}

# Crash residue: interrupted activations can strand *.gos-backup.<pid> /
# *.gos-current.<pid> siblings of the install slot, and interrupted repairs
# can strand go<version>.gos-backup.<pid> under GOS_VERSIONS_DIR. Prints each
# existing one (directories and symlinks, dangling included), NUL-delimited.
_gos_orphaned_backups() {
  local orphan
  for orphan in "${GOS_INSTALL_DIR}.gos-backup."* "${GOS_INSTALL_DIR}.gos-current."*; do
    [ -d "$orphan" ] || [ -L "$orphan" ] || continue
    printf '%s\0' "$orphan"
  done
  if _gos_versions_dir_is_valid && [ -d "$GOS_VERSIONS_DIR" ]; then
    for orphan in "${GOS_VERSIONS_DIR}"/go[0-9]*.gos-backup.*; do
      [ -d "$orphan" ] || [ -L "$orphan" ] || continue
      # An install slot nested here (named go1, say) was already listed above.
      case "$orphan" in "${GOS_INSTALL_DIR}".gos-*) continue ;; esac
      printf '%s\0' "$orphan"
    done
  fi
}

# Staging containers of protected installs. Prints NUL-delimited records:
# orphaned|<path>, or covered|<path> when a lock guarding that path may still
# belong to its creator. Only real directories named exactly as gos names them.
_gos_staging_dirs() {
  local dir base state
  for dir in "${GOS_INSTALL_DIR}.gos-staging."*; do
    [ "${dir%.gos-staging.*}" = "$GOS_INSTALL_DIR" ] || continue
    state=$(_gos_staging_state "$dir") || continue
    printf '%s|%s\0' "$state" "$dir"
  done
  if _gos_versions_dir_is_valid && [ -d "$GOS_VERSIONS_DIR" ]; then
    for dir in "${GOS_VERSIONS_DIR}"/go[0-9]*.gos-staging.*; do
      base="${dir%.gos-staging.*}"
      # An install slot nested here was already listed above.
      [ "$base" != "$GOS_INSTALL_DIR" ] || continue
      _gos_version_syntax_is_valid "${base##*/go}" || continue
      state=$(_gos_staging_state "$dir") || continue
      printf '%s|%s\0' "$state" "$dir"
    done
  fi
}

# Print orphaned or covered for a staging container, or fail when it is not one
# gos created. The suffix is its creator's pid.
_gos_staging_state() {
  local dir="$1" base="${1%.gos-staging.*}" pid="${1##*.gos-staging.}" lock_dir state="orphaned"
  case "$pid" in '' | 0* | *[!0-9]*) return 1 ;; esac
  { [ -d "$dir" ] && [ ! -L "$dir" ]; } || return 1
  # One gos's install slot can be another's version directory, so its creator
  # may hold the lock of either kind.
  for lock_dir in "${base}.gos-lock" "$(_gos_dirname "$base")/.gos-lock"; do
    # Under our own lock nobody else can be using it.
    case "$lock_dir" in "$GOS_LOCK_DIR" | "$GOS_VERSIONS_LOCK_DIR") continue ;; esac
    case "$(_gos_lock_state "$lock_dir")" in
      "held|${pid}|"* | 'held||'*) state="covered" ;;
      'none|'* | 'stale|'* | 'held|'*) ;;
      *) state="covered" ;;
    esac
  done
  # An install removes its container before its lock, so one that finished
  # during the probe is gone by now.
  [ -d "$dir" ] || return 1
  printf '%s\n' "$state"
}

# A leftover container is harmless, so callers keep going when this fails.
_gos_remove_staging_dir() {
  _gos_sudo_for "$1" rm -rf "$1" && return 0
  _gos_warning "could not remove ${1}; remove it with: sudo rm -rf $(_gos_shquote_posix "$1")"
  return 1
}

# Size of a regular file in bytes (0 on failure), portable across stat flavors.
_gos_file_size_bytes() {
  local size
  size=$({ wc -c <"$1"; } 2>/dev/null) || size=0
  size="${size#"${size%%[![:space:]]*}"}"
  size="${size%"${size##*[![:space:]]}"}"
  case "$size" in
    '' | *[!0-9]*) size=0 ;;
  esac
  printf '%s\n' "$size"
}

_gos_rollback_dir() {
  printf '%s.gos-rollback' "$GOS_INSTALL_DIR"
}

# Describe the rollback slot in one place so status, rollback, and its dry
# run can never disagree: prints "<state>|<version>|<target>" where state is
# none (nothing there), ok (a runnable install, version filled when its go
# reports one), or broken (a dangling symlink: the side-by-side version it
# pointed at was uninstalled; target is the missing path).
_gos_rollback_state() {
  local rollback_dir version="" target=""
  rollback_dir=$(_gos_rollback_dir)
  if [ -L "$rollback_dir" ] && [ ! -e "$rollback_dir" ]; then
    target=$(readlink "$rollback_dir" 2>/dev/null) || target=""
    printf 'broken||%s\n' "$target"
    return 0
  fi
  if [ ! -d "$rollback_dir" ]; then
    printf 'none||\n'
    return 0
  fi
  if [ -x "${rollback_dir}/bin/go" ]; then
    version=$(_gos_go_version_of "${rollback_dir}/bin/go") || version=""
  fi
  printf 'ok|%s|\n' "$version"
}

_gos_warn_rollback_unavailable() {
  local backup_dir="$1" rollback_dir="$2"

  _gos_warning "rollback was not saved automatically."
  _gos_warning "previous Go installation remains at: ${backup_dir}"
  _gos_warning "to enable rollback manually, run: sudo mv \"${backup_dir}\" \"${rollback_dir}\""
}

_gos_save_rollback_backup() {
  local backup_dir="$1" rollback_dir
  rollback_dir=$(_gos_rollback_dir)

  # -L catches a dangling rollback symlink left after uninstalling the version
  # it pointed at; without removing that path first, the mv below fails and the
  # otherwise-good backup is stranded outside the rollback slot.
  if { [ -e "$rollback_dir" ] || [ -L "$rollback_dir" ]; } && ! _gos_sudo rm -rf "$rollback_dir"; then
    _gos_warning "failed to remove existing rollback installation at ${rollback_dir}."
    _gos_warn_rollback_unavailable "$backup_dir" "$rollback_dir"
    return 0
  fi

  if ! _gos_sudo mv "$backup_dir" "$rollback_dir"; then
    _gos_warning "failed to save rollback installation at ${rollback_dir}."
    _gos_warn_rollback_unavailable "$backup_dir" "$rollback_dir"
    return 0
  fi

  _gos_progress "Rollback available: gos rollback"
}

# Refuse a recovery path that is already occupied (crash residue whose PID was
# reused): renaming onto it would nest an installation inside unrelated data.
# -L also catches a dangling symlink. Usage: _gos_require_free_backup_path <path>
_gos_require_free_backup_path() {
  if [ -e "$1" ] || [ -L "$1" ]; then
    _gos_error "backup path already exists: ${1}"
    return 1
  fi
}

# Re-check the symlink target after switching against a read-only versions tree
# without holding its lock so a concurrent privileged removal cannot exit 0.
_gos_verify_unlocked_switch_target() {
  _gos_versions_mode || return 0
  [ -z "$GOS_VERSIONS_LOCK_DIR" ] || return 0
  [ -L "$GOS_INSTALL_DIR" ] || return 0
  if [ ! -d "$GOS_INSTALL_DIR" ] || [ ! -x "${GOS_INSTALL_DIR}/bin/go" ]; then
    local target="" rb_state=""
    target=$(readlink "$GOS_INSTALL_DIR" 2>/dev/null) || target=""
    _gos_error "target of ${GOS_INSTALL_DIR} (${target:-unknown}) disappeared or became incomplete during activation."
    rb_state=$(_gos_rollback_state)
    if [ "${rb_state%%|*}" = "ok" ]; then
      echo "Restore the previous Go installation with: gos rollback" >&2
    fi
    return 1
  fi
}

# Shared with the repair command in _gos_check_tree_ownership. a-s because chown
# keeps setgid on directories, and a parent directory can pass it on.
_GOS_ROOT_TREE_MODES="a-s,u+rwX,go+rX,go-w"

# Numeric IDs because root's group is wheel on macOS. chmod follows symlinks,
# and fails on a dangling one, so find leaves them out.
_gos_normalize_tree() {
  _gos_sudo_for "$1" chown -Rh 0:0 "$2" \
    && _gos_sudo_for "$1" find "$2" ! -type l -exec chmod "$_GOS_ROOT_TREE_MODES" {} + \
    || return 1
  # macOS tar restores archived ACLs, which can grant writes whatever the mode.
  # Only Apple's tools know ACLs, so ask Bash for the real system, not PATH.
  # chmod -N fails on a volume that cannot store ACLs; -acl finds none there.
  case "$OSTYPE" in
    darwin*) _gos_sudo_for "$1" /usr/bin/find "$2" ! -type l -acl -exec /bin/chmod -N {} + ;;
  esac
}

# Print the physical path of a directory if only root can replace what is in it
# or any directory above it. Use that path: a link in the given one can change.
_gos_root_only_dir() {
  local dir parent
  dir=$(CDPATH='' cd -P -- "$1" 2>/dev/null && pwd -P) || return 1
  parent="$dir"
  while _gos_only_root_can_replace_in "$parent"; do
    if [ "$parent" = "/" ]; then
      printf '%s\n' "$dir"
      return 0
    fi
    parent=$(_gos_dirname "$parent")
  done
  return 1
}

# Set GOS_TMP_DIR to a new private directory. Root uses files in it by path, so it
# works only where no other account can replace them. TMPDIR follows, because Bash
# here-documents and child tools keep files there too.
_gos_make_work_dir() {
  local parent="/tmp"
  GOS_TMP_DIR=""
  if ! _gos_is_root; then
    GOS_TMP_DIR=$(mktemp -d)
    return
  fi
  if ! command -v stat &>/dev/null || ! command -v find &>/dev/null; then
    [ "${TMPDIR:-/tmp}" = "/tmp" ] \
      || _gos_warning "root needs stat and find to check TMPDIR (${TMPDIR}), so it uses /tmp."
  elif ! parent=$(_gos_root_only_dir "${TMPDIR:-/tmp}"); then
    parent="/tmp"
    if ! _gos_root_only_dir /tmp >/dev/null; then
      _gos_warning "root works in /tmp, which another account can change. Give /tmp to root with mode 1777, or set TMPDIR to a directory only root can change."
    elif [ -d "$TMPDIR" ]; then
      _gos_warning "another account can change TMPDIR (${TMPDIR}), so root uses /tmp. To use another place, set TMPDIR to a directory only root can change."
    else
      _gos_warning "TMPDIR (${TMPDIR}) is not a directory, so root uses /tmp."
    fi
  fi
  [ -z "${TMPDIR:-}" ] || export TMPDIR="$parent"
  GOS_TMP_DIR=$(mktemp -d "${parent}/tmp.XXXXXXXXXX")
}

# Usage: _gos_make_container <target> <container>.
_gos_make_container() {
  if _gos_is_root; then
    # BusyBox opens it to a default ACL until its chmod, so check for a planted go.
    _gos_root_mkdir u=rwx,go= "$2" && [ -z "$(ls -A "$2")" ]
  else
    _gos_sudo_for "$1" mkdir -m 0700 "$2"
  fi
}

# Give a tree that must be root's its owner and modes before the swap: in the
# extraction directory as root, or in a root-only sibling container with sudo.
# Sets _GOS_PREPARED_STAGE; _gos_release_lock removes the container.
_gos_prepare_protected_tree() {
  local staged_go_dir="$1" target_path="$2" container
  _GOS_PREPARED_STAGE="$staged_go_dir"
  _gos_target_is_root_owned "$target_path" || return 0

  # Decide by uid: another user can change what a path test on the target says.
  if _gos_is_root; then
    if ! _gos_normalize_tree "$target_path" "$staged_go_dir"; then
      _gos_error "failed to prepare a root-owned Go tree in ${staged_go_dir}."
      return 1
    fi
    # Elsewhere the container could be swapped, or opened by a default ACL.
    _gos_only_root_can_replace_in "$(_gos_existing_parent_for "$target_path")/." || return 0
  fi

  container="${target_path}.gos-staging.$$"
  _gos_require_free_backup_path "$container" || return 1
  # Arm before mkdir so a deferred TERM still removes the container.
  _GOS_STAGING_DIR="$container"
  _GOS_PREPARED_STAGE="${container}/go"
  if ! _gos_make_container "$target_path" "$container" \
    || ! _gos_sudo_for "$target_path" mv "$staged_go_dir" "$_GOS_PREPARED_STAGE" \
    || { ! _gos_is_root && ! _gos_normalize_tree "$target_path" "$_GOS_PREPARED_STAGE"; }; then
    _gos_error "failed to prepare a root-owned Go tree in ${container}."
    return 1
  fi
}

# Usage: _gos_fill_slot <staged tree> <slot> <backup of the slot, or empty>.
# Across filesystems mv copies, so an interrupted one leaves a partial slot.
_gos_fill_slot() {
  _GOS_FILLING_FROM="$1"
  _GOS_FILLING_BACKUP="$3"
  # Arm last, and before mv, so the EXIT trap only acts on a slot mv started on.
  _GOS_FILLING_SLOT="$2"
  _gos_sudo_for "$2" mv "$1" "$2" || return 1
  _GOS_FILLING_SLOT=""
}

# mv removes its source last: while that exists, the slot is not complete. Once
# a recorded backup is gone, the slot holds the previous Go again.
_gos_discard_partial_slot() {
  local slot="$_GOS_FILLING_SLOT" backup="$_GOS_FILLING_BACKUP"
  if [ -n "$slot" ] && [ -e "$_GOS_FILLING_FROM" ] \
    && { [ -e "$slot" ] || [ -L "$slot" ]; } \
    && { [ -z "$backup" ] || [ -e "$backup" ] || [ -L "$backup" ]; }; then
    _gos_sudo_for "$slot" rm -rf "$slot" \
      || _gos_warning "could not remove the incomplete ${slot}${backup:+; the previous Go is at ${backup}}."
  fi
  _GOS_FILLING_SLOT=""
}

_gos_slot_version() {
  local v=""
  if [ -x "${GOS_INSTALL_DIR}/bin/go" ]; then
    v=$(_gos_go_version_of "${GOS_INSTALL_DIR}/bin/go") || v=""
  fi
  [ -z "$v" ] || printf 'go%s\n' "$v"
}

_gos_record_previous_version() {
  _gos_json_enabled || return 0
  _GOS_RESULT_PREVIOUS=$(_gos_slot_version)
}

# Activate a new Go installation transactionally: back up whatever occupies
# GOS_INSTALL_DIR, put the new tree in place, validate it runs, and either save
# the displaced install for rollback or restore it on any failure. The single
# activation step differs by mode:
#   move  — rename a staged directory into place (flat layout)
#   link  — symlink GOS_INSTALL_DIR at a version directory (side-by-side layout)
# Both share the exact same crash-safety flow so it can never drift between them.
_gos_activate_install() {
  local activate_kind="$1" source="$2"
  local backup_dir="" go_bin

  # -L also catches a (possibly dangling) side-by-side symlink; without it the
  # activation below fails with ENOTDIR when the slot is a symlink, not the empty
  # path a plain [ -e ] test assumes.
  if [ -e "$GOS_INSTALL_DIR" ] || [ -L "$GOS_INSTALL_DIR" ]; then
    backup_dir="${GOS_INSTALL_DIR}.gos-backup.$$"
    _gos_require_free_backup_path "$backup_dir" || return 1
    # Replacing one symlink with another is silent; a real install is not.
    if [ ! -L "$GOS_INSTALL_DIR" ]; then
      _gos_progress "Backing up existing Go installation..."
    fi
    # Arm before the rename. Bash defers a trapped TERM while waiting for a
    # foreground command, so arming afterwards leaves a signal window where
    # the rename completed but the EXIT trap still does not know the backup.
    GOS_ACTIVATION_BACKUP="$backup_dir"
    # Moving a symlink moves the link itself, so the previous target survives.
    if ! _gos_sudo mv "$GOS_INSTALL_DIR" "$backup_dir"; then
      GOS_ACTIVATION_BACKUP=""
      return 1
    fi
  fi

  if [ "$activate_kind" = "link" ]; then
    _gos_progress "Activating go from ${source}..."
    if ! _gos_sudo ln -s "$source" "$GOS_INSTALL_DIR"; then
      _gos_error "failed to link new Go installation into place."
      # Disarm the trap only if the restore succeeded: a failed restore leaves
      # the slot empty with the backup intact, exactly the state the EXIT trap
      # exists to repair.
      _gos_restore_backup "$backup_dir" && GOS_ACTIVATION_BACKUP=""
      return 1
    fi
  else
    _gos_progress "Activating new Go installation..."
    if ! _gos_fill_slot "$source" "$GOS_INSTALL_DIR" "$backup_dir"; then
      _gos_error "failed to move new Go installation into place."
      # Disarm the trap only if the restore succeeded: a failed restore leaves
      # the slot empty with the backup intact, exactly the state the EXIT trap
      # exists to repair.
      _gos_restore_backup "$backup_dir" && GOS_ACTIVATION_BACKUP=""
      _gos_discard_partial_slot
      return 1
    fi
  fi
  # Keep GOS_ACTIVATION_BACKUP armed through validation: a validation-failure
  # restore below deletes GOS_INSTALL_DIR before moving the backup back, so if it
  # is interrupted (Ctrl-C between its rm and mv) the EXIT trap is the only thing
  # that can put the previous install back. Clearing it here would disarm that.
  go_bin="${GOS_INSTALL_DIR}/bin/go"
  if [ ! -x "$go_bin" ]; then
    _gos_error "activated Go installation is missing bin/go."
    # Disarm the trap only if the restore succeeded: a failed restore leaves
    # the slot empty with the backup intact, exactly the state the EXIT trap
    # exists to repair.
    _gos_restore_backup "$backup_dir" && GOS_ACTIVATION_BACKUP=""
    return 1
  fi

  if ! _gos_check_go_version "$go_bin"; then
    _gos_error "activated Go failed validation: ${_gos_check_problem}."
    # Disarm the trap only if the restore succeeded: a failed restore leaves
    # the slot empty with the backup intact, exactly the state the EXIT trap
    # exists to repair.
    _gos_restore_backup "$backup_dir" && GOS_ACTIVATION_BACKUP=""
    return 1
  fi

  # Activation is validated and committed; post-validation interruptions must
  # not revert the replacement tree or activation slot.
  GOS_REPLACEMENT_BACKUP=""
  GOS_REPLACEMENT_TARGET=""
  GOS_ACTIVATION_BACKUP=""

  local same_target="false"
  if [ -L "$backup_dir" ] && [ "$backup_dir" -ef "$GOS_INSTALL_DIR" ]; then
    same_target="true"
    # Same version dir relinked: this link restores nothing, so it must not
    # displace an older rollback.
    _gos_sudo rm -f "$backup_dir" || _gos_warning "could not remove ${backup_dir}."
  elif [ -n "$backup_dir" ]; then
    _gos_save_rollback_backup "$backup_dir"
  fi

  _gos_verify_unlocked_switch_target || return 1
  [ "$same_target" = "true" ] || _GOS_RESULT_ACTION="activated"

  _gos_progress "Done! ${_gos_checked_version}"
  (_gos_warn_path_go) || true
}

# Fail with the right message when the rollback slot is empty or a dangling
# side-by-side link (its version was uninstalled): the latter is not "no
# rollback" but a stale pointer that gos prune --rollback clears.
_gos_require_rollback_slot() {
  local state rollback_dir
  rollback_dir=$(_gos_rollback_dir)
  state=$(_gos_rollback_state)
  case "${state%%|*}" in
    ok) return 0 ;;
    broken)
      _gos_error "the rollback link at ${rollback_dir} points at ${state##*|}, which no longer exists."
      echo "Its version was uninstalled; the next install creates a new rollback. Clear the stale link with: gos prune --rollback" >&2
      return 1
      ;;
    *)
      _gos_error "no rollback installation found at ${rollback_dir}."
      return 1
      ;;
  esac
}

_gos_activate_rollback() {
  local rollback_dir current_backup go_bin

  rollback_dir=$(_gos_rollback_dir)
  current_backup="${GOS_INSTALL_DIR}.gos-current.$$"

  _gos_require_rollback_slot || return 1
  _gos_require_free_backup_path "$current_backup" || return 1
  _gos_record_previous_version

  # -L also moves a (possibly dangling) side-by-side symlink out of the way;
  # otherwise the restore mv below fails because the slot is still occupied.
  if [ -e "$GOS_INSTALL_DIR" ] || [ -L "$GOS_INSTALL_DIR" ]; then
    # Arm before the rename for the same deferred-signal reason as install:
    # TERM may be handled immediately after mv succeeds but before the next
    # shell assignment executes.
    GOS_ACTIVATION_BACKUP="$current_backup"
    if ! _gos_sudo mv "$GOS_INSTALL_DIR" "$current_backup"; then
      GOS_ACTIVATION_BACKUP=""
      return 1
    fi
  fi

  if ! _gos_sudo mv "$rollback_dir" "$GOS_INSTALL_DIR"; then
    _gos_error "failed to restore rollback installation."
    if [ -e "$current_backup" ] || [ -L "$current_backup" ]; then
      _gos_sudo mv "$current_backup" "$GOS_INSTALL_DIR" && GOS_ACTIVATION_BACKUP=""
    fi
    return 1
  fi

  go_bin="${GOS_INSTALL_DIR}/bin/go"
  if [ ! -x "$go_bin" ]; then
    _gos_error "rollback installation is missing bin/go."
    _gos_restore_backup "$current_backup" && GOS_ACTIVATION_BACKUP=""
    return 1
  fi

  if ! _gos_check_go_version "$go_bin"; then
    _gos_error "rollback Go failed validation: ${_gos_check_problem}."
    _gos_restore_backup "$current_backup" && GOS_ACTIVATION_BACKUP=""
    return 1
  fi

  # The rollback is validated and in place; post-validation rotation failures
  # degrade to warnings instead of aborting or reverting it.
  GOS_ACTIVATION_BACKUP=""

  if [ -e "$current_backup" ] || [ -L "$current_backup" ]; then
    _gos_save_rollback_backup "$current_backup"
  fi

  _gos_verify_unlocked_switch_target || return 1
  _GOS_RESULT_ACTION="rolled_back"

  _gos_warn_tree_ownership "$GOS_INSTALL_DIR"
  echo "Rolled back! ${_gos_checked_version}"
  (_gos_warn_path_go) || true
}

# A local archive is checked as the host's build unless its name or GOS_ARCH
# says otherwise, so a renamed one for another arch needs this hint.
_gos_hint_from_file_arch() {
  if [ -n "$GOS_ARCHIVE_FROM_FILE" ] && [ -z "${GOS_ARCH:-}" ]; then
    echo "If the archive is for another architecture, set GOS_ARCH, for example GOS_ARCH=amd64." >&2
  fi
}

# Obtain the verified archive for a version: resolve the platform package
# name, the official checksum (feed, then the .sha256 companion, unless an
# explicit --sha256 digest was given), and the archive bytes from the cache,
# a resumable download, or GOS_ARCHIVE_FROM_FILE. On success sets
# _gos_obtained_archive (path to extract), _gos_obtained_ext, _gos_obtained_pkg,
# _gos_obtained_sha (empty when verification was skipped) and
# _gos_obtained_sha_source (feed, file, explicit, or empty). Shared by install
# and verify so both apply exactly the same trust rules.
_gos_obtain_archive() {
  local version="$1" include_all_checksums="$2" tmp_dir="$3" private="${4:-false}"
  local os arch pkg_arch ext pkg url tmp_file
  _gos_obtained_archive=""
  _gos_obtained_ext=""
  _gos_obtained_pkg=""
  _gos_obtained_arch=""
  _gos_obtained_sha=""
  _gos_obtained_sha_source=""
  _gos_obtained_needs_cache="false"

  _gos_init_os
  _gos_init_arch
  os=$(_gos_os)
  arch=$(_gos_arch_for "$version")
  ext=$(_gos_ext)

  if [ "$os" = "unsupported" ] || [ "$arch" = "unsupported" ]; then
    _gos_error "unsupported OS or architecture: detected $(uname -s)/$(uname -m) (mapped to ${os}/${arch})."
    return 1
  fi

  _gos_validate_mirror || return 1

  if [ -z "$GOS_ARCHIVE_FROM_FILE" ] && [ "$arch" != "$(_gos_arch)" ]; then
    _gos_progress "go${version} has no ${os}-$(_gos_arch) build; using ${os}-${arch}, which needs Rosetta 2."
  fi
  # go.dev names every OS's archive by GOARCH except Linux's.
  pkg_arch="$arch"
  [ "$os" = "linux" ] || pkg_arch=$(_gos_goarch "$arch")
  pkg="go${version}.${os}-${pkg_arch}.${ext}"
  url="$(_gos_archive_base_url)/${pkg}"
  tmp_file="${tmp_dir}/${pkg}"

  # Resolve checksum metadata before consulting the local archive cache.
  # The feed cache is warmed here, in the parent shell, so the command
  # substitution below reuses it instead of re-downloading the feed.
  local expected_sha actual_sha cache_hit sha_source feed_json from_file
  local feed_failed="false" default_feed_failed="false" feed_err="" feed_err_file="${tmp_dir}/http.err"
  expected_sha=""
  sha_source=""
  from_file="$GOS_ARCHIVE_FROM_FILE"
  if [ -n "$GOS_ARCHIVE_SHA256" ]; then
    # gos install --from-file ... --sha256 <hex>: the operator vouches for the
    # digest (air-gapped hosts have no feed to ask), so no lookup is attempted.
    expected_sha="$GOS_ARCHIVE_SHA256"
    sha_source="explicit"
  elif _gos_has_checksum_parser; then
    # Try the small default feed first — it lists the last two minors, which is
    # the common install — and escalate to the multi-megabyte include=all feed
    # only when the requested version is older than that. Each feed is warmed
    # in this parent shell so the command substitution reuses it. Net effect:
    # installing a recent version no longer downloads the full history.
    if _gos_feed_json false >/dev/null 2>"$feed_err_file"; then
      expected_sha=$(_gos_fetch_checksum "$pkg" false) || expected_sha=""
      [ -n "$expected_sha" ] && sha_source="feed"
      if [ -z "$expected_sha" ] && [ "$include_all_checksums" = "true" ]; then
        if _gos_feed_json true >/dev/null 2>"$feed_err_file"; then
          expected_sha=$(_gos_fetch_checksum "$pkg" true) || expected_sha=""
          [ -n "$expected_sha" ] && sha_source="feed"
        else
          # Only the full feed failed; go.dev is reachable so fall through to
          # .sha256 / archive download while skipping redundant include=all retries.
          feed_failed="true"
        fi
      fi
    else
      feed_failed="true"
      default_feed_failed="true"
      [ -f "$feed_err_file" ] && feed_err=$(<"$feed_err_file")
    fi
  fi
  # Fail fast when the requested version does not exist at all: if the feed
  # was fetched and parsed into a non-empty version list that never mentions
  # the version, the .sha256 lookup and the download can only 404, so a clear
  # up-front error beats a wasted request followed by a vague guess. An empty
  # parse result proves nothing (parser drift, hermetic test fakes), so it
  # falls through to the legacy attempt-and-report path, as does a missing
  # parser/feed.
  local feed_versions
  if [ -z "$expected_sha" ] && [ "$feed_failed" != "true" ] && _gos_has_checksum_parser \
    && feed_json=$(_gos_feed_json "$include_all_checksums" 2>/dev/null); then
    feed_versions=$(_gos_feed_versions "$feed_json") || feed_versions=""
    if [ -n "$feed_versions" ] \
      && ! grep -Fqx -- "$version" <<<"$feed_versions"; then
      _gos_error "go${version} was not found in the go.dev downloads feed."
      echo "Run 'gos list' to see available versions." >&2
      return 1
    fi
  fi
  if _gos_require_feed_checksum && [ "$sha_source" != "feed" ] && [ "$sha_source" != "explicit" ]; then
    _gos_fail verification "GOS_REQUIRE_CHECKSUM=feed but no checksum was found in the go.dev downloads feed for ${pkg}."
    echo "Install jq or python3 so feed metadata can be parsed, or use GOS_REQUIRE_CHECKSUM=1 to accept the .sha256 fallback." >&2
    return 1
  fi

  local archive_file cache_file partial=""
  cache_file=$(_gos_cache_path "$pkg")

  # When the small go.dev feed already failed (and a downloader exists) and the
  # archive itself must come from go.dev, fail fast instead of issuing redundant
  # .sha256 and archive requests.
  if [ "$default_feed_failed" = "true" ] && [ -z "$expected_sha" ] \
    && [ -z "$from_file" ] && [ -z "$GOS_DOWNLOAD_MIRROR" ] && [ ! -f "$cache_file" ]; then
    if ! command -v curl &>/dev/null; then
      if ! command -v wget &>/dev/null; then
        _gos_error "neither curl nor wget found. Install one and try again."
        return 1
      elif ! _gos_wget_supports_strict_tls; then
        _gos_error "wget on PATH lacks --https-only/--secure-protocol (BusyBox wget?). Install curl or GNU wget."
        return 1
      fi
    fi
    _gos_fail network "download of ${pkg} failed."
    if [ -n "$feed_err" ]; then
      # Extract the last non-empty line with parameter expansion (no here-string
      # temp file on Bash 3.2) so curl retry warnings do not hide the final error.
      local trimmed_err="$feed_err" cause=""
      while [ -n "$trimmed_err" ] && [ "${trimmed_err%$'\n'}" != "$trimmed_err" ]; do
        trimmed_err="${trimmed_err%$'\n'}"
      done
      cause="${trimmed_err##*$'\n'}"
      [ -n "$cause" ] && echo "Cause: ${cause}" >&2
    fi
    echo "The network may be down or go.dev may be temporarily unavailable; try again, or run 'gos list' to confirm the version exists." >&2
    return 1
  fi

  if [ -z "$expected_sha" ]; then
    expected_sha=$(_gos_fetch_checksum_file "$pkg") || expected_sha=""
    [ -n "$expected_sha" ] && sha_source="file"
  fi
  # Mirror downloads and read-only verification always require an official
  # checksum; never download unverifiable bytes or honor GOS_ALLOW_UNVERIFIED.
  if [ "$private" = "true" ] && [ -z "$expected_sha" ]; then
    _gos_fail verification "no official checksum is available for ${pkg}, so go${version} cannot be verified."
    echo "Install jq or python3 so the go.dev downloads feed can be parsed." >&2
    return 1
  fi
  if [ -n "$GOS_DOWNLOAD_MIRROR" ] && [ -z "$expected_sha" ]; then
    _gos_fail verification "GOS_DOWNLOAD_MIRROR is set but no official checksum is available for ${pkg}."
    echo "Refusing to download unverifiable bytes from a mirror. Install jq or python3, or unset GOS_DOWNLOAD_MIRROR." >&2
    return 1
  fi
  # Fail closed before copying or downloading ~75 MB when no checksum metadata
  # is available and the caller did not opt out via GOS_ALLOW_UNVERIFIED=1.
  if [ -z "$expected_sha" ] && { [ "${GOS_ALLOW_UNVERIFIED:-}" != "1" ] || _gos_require_checksum; }; then
    local missing_reason
    if _gos_has_checksum_parser; then
      missing_reason="checksum metadata was not found for ${pkg}"
    else
      missing_reason="no checksum source was available (jq/python3 missing and the ${pkg}.sha256 lookup failed)"
    fi
    if [ -n "$from_file" ]; then
      missing_reason="${missing_reason}; pass --sha256 <hex> to verify a local archive offline"
    fi
    _gos_checksum_unavailable "$missing_reason" || return 1
  fi
  cache_hit="false"

  # Always hash and extract private bytes. Install locks are scoped to the Go
  # root, so another root may share (and replace or prune) this cache.
  if [ -n "$from_file" ]; then
    # Hash and extract the same private snapshot, never the mutable input path.
    archive_file="$tmp_file"
    if ! cp -- "$from_file" "$archive_file"; then
      _gos_error "could not snapshot local archive: ${from_file}."
      return 1
    fi
    _gos_progress "Using ${from_file} as ${pkg}."
  elif _gos_try_cache "$pkg" "$expected_sha" "$cache_file" "$tmp_file"; then
    cache_hit="true"
    archive_file="$tmp_file"
  elif [ "$private" != "true" ] && [ -n "$expected_sha" ] \
    && mkdir -p "$GOS_CACHE_DIR" 2>/dev/null && [ -w "$GOS_CACHE_DIR" ] \
    && [ ! -L "${cache_file}.partial" ] \
    && { [ ! -e "${cache_file}.partial" ] || [ -f "${cache_file}.partial" ]; } \
    && _gos_acquire_partial_lock "${cache_file}.partial.lock"; then
    # Per-archive lock keeps concurrent installs sharing GOS_CACHE_DIR from
    # corrupting the same .partial; contested installs fall through to tmp_file.
    partial="${cache_file}.partial"
    archive_file="$tmp_file"
    # Only curl resumes (wget -O restarts the file), so only promise it there.
    if [ -s "$partial" ] && command -v curl &>/dev/null; then
      _gos_progress "Resuming download of ${pkg}..."
    else
      _gos_progress "Downloading ${pkg}..."
    fi
    _gos_download "$url" "$partial" resume || {
      _gos_release_partial_lock
      _gos_fail network "download of ${pkg} failed."
      echo "The network may be down or go.dev/the mirror may be temporarily unavailable; the partial was kept, so 'gos install ${version}' resumes it." >&2
      return 1
    }
    if ! cp "$partial" "$archive_file"; then
      _gos_release_partial_lock
      _gos_error "could not snapshot downloaded archive: ${partial}."
      return 1
    fi
    GOS_COMPLETED_PARTIAL="$partial"
  else
    archive_file="$tmp_file"
    _gos_progress "Downloading ${pkg}..."
    _gos_download "$url" "$tmp_file" || {
      _gos_fail network "download of ${pkg} failed."
      echo "The network may be down or go.dev/the mirror may be temporarily unavailable; try again, or run 'gos list' to confirm the version exists." >&2
      return 1
    }
  fi

  # Verify the freshly downloaded archive. A cache hit is already verified
  # inside _gos_try_cache (with a non-empty expected_sha), so re-hashing it
  # would just repeat that work.
  if [ "$cache_hit" = "true" ]; then
    :
  elif [ -n "$expected_sha" ]; then
    actual_sha=$(_gos_sha256 "$archive_file") || actual_sha=""
    if [ -z "$actual_sha" ]; then
      _gos_discard_completed_partial
      if [ "$private" = "true" ]; then
        _gos_fail verification "no SHA256 tool output was available, so go${version} cannot be verified."
        return 1
      fi
      if [ -n "$GOS_DOWNLOAD_MIRROR" ]; then
        _gos_fail verification "GOS_DOWNLOAD_MIRROR is set but no SHA256 tool is available to verify ${pkg}."
        echo "Install sha256sum or shasum, or unset GOS_DOWNLOAD_MIRROR." >&2
        return 1
      fi
      if [ -n "$GOS_ARCHIVE_SHA256" ]; then
        _gos_fail verification "no SHA256 tool output was available to verify the explicit --sha256 digest."
        return 1
      fi
      _gos_checksum_unavailable "no SHA256 tool output was available" || return 1
      expected_sha=""
      sha_source=""
    elif [ "$actual_sha" != "$expected_sha" ]; then
      # A resumed partial that fails is corrupt beyond repair (resume never
      # rewrites earlier bytes), so discard it while still holding its lock.
      _gos_discard_completed_partial
      _gos_fail verification "checksum mismatch! Expected ${expected_sha}, got ${actual_sha}."
      echo "The download may be corrupted. Aborting." >&2
      [ -n "$GOS_ARCHIVE_SHA256" ] || _gos_hint_from_file_arch
      return 1
    else
      _gos_progress "Checksum verified."
      if [ -z "$from_file" ] && [ "$private" != "true" ]; then
        if [ "${GOS_VERIFY:-}" = "sumdb" ]; then
          _gos_obtained_needs_cache="true"
        else
          _gos_store_cache "$pkg" "$archive_file" "$expected_sha"
        fi
      fi
      _gos_discard_completed_partial
    fi
  else
    local reason
    if _gos_has_checksum_parser; then
      reason="checksum metadata was not found for ${pkg}"
    else
      reason="no checksum source was available (jq/python3 missing and the ${pkg}.sha256 lookup failed)"
    fi
    if [ -n "$from_file" ]; then
      reason="${reason}; pass --sha256 <hex> to verify a local archive offline"
    fi
    _gos_checksum_unavailable "$reason" || return 1
  fi

  _gos_obtained_archive="$archive_file"
  _gos_obtained_ext="$ext"
  _gos_obtained_pkg="$pkg"
  _gos_obtained_arch="$arch"
  _gos_obtained_sha="$expected_sha"
  _gos_obtained_sha_source="$sha_source"
}

_gos_install_version() {
  local version=$1
  local include_all_checksums="${2:-false}"
  local activate="${3:-true}"
  local ext tmp_dir stage_dir staged_go_dir version_dir replacement_backup=""

  _gos_validate_version "$version" || return 1
  _gos_record_previous_version
  # A gos each/bisect iteration whose restore failed still owns the trap's
  # replacement state; a later install would otherwise clear it unrestored.
  if [ -n "$GOS_REPLACEMENT_BACKUP" ]; then
    _gos_error "pending replacement backup still armed at ${GOS_REPLACEMENT_BACKUP}; restore it before retrying."
    return 1
  fi

  # Side-by-side fast path: the requested version is already installed, so
  # switching is just a symlink flip — no network, no extraction.
  if _gos_versions_mode; then
    _gos_validate_versions_dir || return 1
    version_dir=$(_gos_version_dir_for "$version")
    if [ -z "$GOS_ARCHIVE_FROM_FILE" ] && [ -x "${version_dir}/bin/go" ] && _gos_installed_arch_matches "${version_dir}/bin/go"; then
      if [ "$activate" = "true" ]; then
        _gos_progress "Using installed go${version} from ${version_dir}."
        _gos_prepare_install_parent || return 1
        _gos_activate_install link "$version_dir" || return 1
        _gos_warn_tree_ownership "$GOS_INSTALL_DIR"
      fi
      return 0
    fi
    # Recheck under the tree lock: another gos may have installed it meanwhile.
    if [ -z "$GOS_VERSIONS_LOCK_DIR" ]; then
      _gos_acquire_versions_lock true || return 1
      if [ -n "$GOS_VERSIONS_LOCK_DIR" ]; then
        _gos_install_version "$version" "$include_all_checksums" "$activate"
        return
      fi
    fi
  fi

  if [ "$activate" != "true" ]; then
    _gos_require_versions_mode "installing without activation" || return 1
  fi
  # Guard only what is about to be downloaded; installed toolchains stay usable.
  _gos_check_platform_support "$version" || return 1
  if [ "${GOS_REQUIRE_SUMDB_SIGNATURE:-}" = "1" ] && ! _gos_sumdb_python >/dev/null; then
    _gos_fail verification "$_GOS_SUMDB_PYTHON_REQUIRED"
    return 1
  fi

  # Use a unique temp directory to prevent symlink/TOCTOU attacks.
  # The EXIT/INT/TERM trap removes it on every exit path.
  _gos_make_work_dir || {
    _gos_error "failed to create temp directory."
    return 1
  }
  tmp_dir="$GOS_TMP_DIR"
  stage_dir="${tmp_dir}/stage"
  staged_go_dir="${stage_dir}/go"

  # Resolve the platform archive, its official checksum, and its bytes (cache,
  # resumable download, or a local file); shared with gos verify.
  _gos_obtain_archive "$version" "$include_all_checksums" "$tmp_dir" || return 1
  ext="$_gos_obtained_ext"
  local archive_file="$_gos_obtained_archive"

  _gos_progress "Extracting..."
  if ! mkdir -p "$stage_dir" || ! _gos_extract_archive "$ext" "$archive_file" "$stage_dir"; then
    _gos_discard_completed_partial
    [ -n "$GOS_EXIT_CODE" ] || _gos_error "extraction failed."
    return 1
  fi
  _gos_discard_completed_partial

  _gos_validate_staged_install "$staged_go_dir" || return 1
  # Verify before the --from-file identity probe runs the staged bin/go.
  if [ "${GOS_VERIFY:-}" = "sumdb" ]; then
    _gos_verify_sumdb "$version" "$(_gos_os)" "$_gos_obtained_arch" "$staged_go_dir" "${tmp_dir}/sumdb" "bin pkg src lib" || return 1
  fi

  if [ -n "$GOS_ARCHIVE_FROM_FILE" ]; then
    # A digest binds bytes, not the version/platform requested by the operator.
    # Suppress Go's per-project toolchain selection when identifying those bytes.
    local reported expected_platform
    expected_platform="$(_gos_os)/$(_gos_goarch "$_gos_obtained_arch")"
    reported=$(_gos_run_go_version "${staged_go_dir}/bin/go" 2>/dev/null) || reported=""
    reported="${reported%$'\r'}"
    if [ "$reported" != "go version go${version} ${expected_platform}" ]; then
      _gos_fail verification "local archive does not provide go${version} for ${expected_platform}."
      _gos_hint_from_file_arch
      return 1
    fi
  fi

  if [ -n "$GOS_ARCHIVE_FROM_FILE" ] || [ "$_gos_obtained_needs_cache" = "true" ]; then
    # Do not poison the named cache with an archive for another package or
    # one that failed sumdb verification.
    _gos_store_cache "$_gos_obtained_pkg" "$archive_file" "$_gos_obtained_sha"
  fi

  _gos_prepare_install_parent || return 1

  if _gos_versions_mode; then
    version_dir=$(_gos_version_dir_for "$version")
    if ! _gos_ensure_dir "$GOS_VERSIONS_DIR"; then
      _gos_error "failed to create GOS_VERSIONS_DIR: ${GOS_VERSIONS_DIR}"
      return 1
    fi
    _gos_prepare_protected_tree "$staged_go_dir" "$version_dir" || return 1
    # Preserve a previous copy until replacement and activation both succeed.
    if [ -e "$version_dir" ] || [ -L "$version_dir" ]; then
      replacement_backup="${version_dir}.gos-backup.$$"
      _gos_require_free_backup_path "$replacement_backup" || return 1
      GOS_REPLACEMENT_TARGET="$version_dir"
      GOS_REPLACEMENT_BACKUP="$replacement_backup"
      if ! _gos_sudo_for "$version_dir" mv "$version_dir" "$replacement_backup"; then
        GOS_REPLACEMENT_BACKUP=""
        GOS_REPLACEMENT_TARGET=""
        replacement_backup=""
        _gos_error "failed to back up existing ${version_dir}."
        return 1
      fi
    fi
    if ! _gos_fill_slot "$_GOS_PREPARED_STAGE" "$version_dir" "$replacement_backup"; then
      _gos_error "failed to move new Go installation into ${GOS_VERSIONS_DIR}."
      _gos_restore_replacement_backup || true
      _gos_discard_partial_slot
      return 1
    fi
    if [ "$activate" = "true" ]; then
      if ! _gos_activate_install link "$version_dir"; then
        _gos_restore_replacement_backup || true
        return 1
      fi
    else
      GOS_REPLACEMENT_BACKUP=""
      GOS_REPLACEMENT_TARGET=""
      _gos_progress "Installed go${version} at ${version_dir}."
    fi
  else
    _gos_warn_orphaned_versions_link
    _gos_prepare_protected_tree "$staged_go_dir" "$GOS_INSTALL_DIR" || return 1
    _gos_activate_install move "$_GOS_PREPARED_STAGE" || return 1
  fi
  [ "$activate" != "true" ] || _GOS_RESULT_ACTION="installed"

  if [ -n "$replacement_backup" ]; then
    _gos_sudo_for "$replacement_backup" rm -rf "$replacement_backup" \
      || _gos_warning "could not remove replaced Go backup at ${replacement_backup}."
  fi
  rm -rf "$tmp_dir"
  GOS_TMP_DIR=""
}

_gos_read_go_version_file() {
  local file="$1" line
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%%#*}
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    [ -z "$line" ] && continue
    _gos_normalize_version line "$line"
    printf '%s\n' "$line"
    return 0
  done 2>/dev/null <"$file"
  return 1
}

_gos_read_tool_versions_file() {
  local file="$1" line tool version incomplete=""
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%%#*}
    # Trim with parameter expansion, not a sed subprocess per line: the
    # resolver can now read a .tool-versions at every directory level.
    line="${line#"${line%%[![:space:]]*}"}"
    [ -z "$line" ] && continue

    # Split the whitespace-delimited fields with parameter expansion, not an
    # unquoted `set -- $line`: field splitting would also glob, so an entry
    # such as `golang *` must never expand against the current directory.
    tool="${line%%[[:space:]]*}"
    version="${line#"$tool"}"
    version="${version#"${version%%[![:space:]]*}"}"
    version="${version%%[[:space:]]*}"
    case "$tool" in
      go | golang)
        _gos_normalize_version version "$version"
        if [ -z "$version" ]; then
          incomplete="$tool"
          break
        fi
        printf '%s\n' "$version"
        return 0
        ;;
    esac
  done 2>/dev/null <"$file" || return 2
  if [ -n "$incomplete" ]; then
    _gos_error "${file}: the ${incomplete} entry has no version."
    return 2
  fi
  # A readable multi-tool manifest without Go is not a Go version pin.
  return 1
}

# True when the `go` line $1 needs a newer Go than the `toolchain` line $2. A
# bare X.Y on either side is met by any release of that minor, rc included, so
# within one minor the line that names an exact version wins.
_gos_go_line_outranks_toolchain() {
  local go_version="$1" toolchain="${2%%-*}" LC_ALL=C
  local pattern='^[0-9]+\.[0-9]+(\.[0-9]+)?(rc[0-9]+|beta[0-9]+)?$'

  [[ "$go_version" =~ $pattern && "$toolchain" =~ $pattern ]] || return 1
  if [ "$(_gos_go_version_major_minor "$go_version")" = "$(_gos_go_version_major_minor "$toolchain")" ]; then
    ! _gos_version_is_bare_minor "$go_version" || return 1
    ! _gos_version_is_bare_minor "$toolchain" || return 0
  fi
  _gos_go_version_is_newer "$go_version" "$toolchain"
}

# Resolve the Go version requested by a go.mod or go.work file. Like the Go
# toolchain itself, use the newer of the `toolchain goX.Y.Z` and `go X.Y`
# directives; only the first `go` directive is considered. Handles inline `//` comments, optional quotes, and CRLF endings.
# Prints "<go|toolchain>|<version>"; when $2 is "go-only", ignores `toolchain`
# and prints only the `go` version.
_gos_read_go_mod_version() {
  local file="$1" mode="${2:-default}" directives go_version toolchain
  # In a UTF-8 locale the macOS awk stops at an invalid byte and quotes the raw line.
  directives=$(LC_ALL=C awk -v mode="$mode" '
    {
      sub(/\r$/, "")
      sub(/\/\/.*/, "")
    }
    NF == 2 {
      v = $2
      if ((v ~ /^".*"$/) || (v ~ /^`.*`$/)) {
        v = substr(v, 2, length(v) - 2)
      }
      if (mode != "go-only" && $1 == "toolchain" && v ~ /^go[0-9]+\.[0-9]+/) {
        sub(/^go/, "", v)
        toolchain = v
      } else if ($1 == "go" && v ~ /^[0-9]+\.[0-9]+/ && go_version == "") {
        go_version = v
      }
    }
    END {
      if (toolchain == "" && go_version == "") {
        exit 1
      }
      print go_version " " toolchain
    }
  ' "$file" 2>/dev/null) || return 1
  go_version="${directives%% *}"
  toolchain="${directives#* }"

  if [ "$mode" = "go-only" ]; then
    printf '%s\n' "$go_version"
  elif [ -z "$toolchain" ] || { [ -n "$go_version" ] && _gos_go_line_outranks_toolchain "$go_version" "$toolchain"; }; then
    printf 'go|%s\n' "$go_version"
  else
    printf 'toolchain|%s\n' "$toolchain"
  fi
}

# Locate go.work the way `go` does: GOWORK=off disables it, unset/empty/auto
# walks upward from start_dir, and anything else must be an absolute path to a
# readable file (`go` rejects relative values). Prints "<auto|env>|<path>".
_gos_find_go_work() {
  local dir="$1" gowork="${GOWORK:-}"

  case "$gowork" in
    off)
      return 1
      ;;
    "" | auto)
      while :; do
        if [ -f "${dir%/}/go.work" ]; then
          printf 'auto|%s\n' "${dir%/}/go.work"
          return 0
        fi
        [ "$dir" = "/" ] && break
        dir="${dir%/*}"
        [ -n "$dir" ] || dir="/"
      done
      return 1
      ;;
    /* | [A-Za-z]:/* | [A-Za-z]:\\* | \\\\*)
      if [ -f "$gowork" ] && [ -r "$gowork" ]; then
        printf 'env|%s\n' "$gowork"
        return 0
      fi
      return 1
      ;;
  esac
  return 1
}

# Print the nearest go.mod walking upward from the absolute directory $1.
_gos_find_go_mod() {
  local dir="$1"
  while :; do
    if [ -f "${dir%/}/go.mod" ]; then
      printf '%s\n' "${dir%/}/go.mod"
      return 0
    fi
    [ "$dir" = "/" ] && return 1
    dir="${dir%/*}"
    [ -n "$dir" ] || dir="/"
  done
}

# Print "<version>|<file>" for the `go` line `go` enforces from $1: go.work's
# when a workspace applies, else the nearest go.mod's. In a workspace `go` ignores
# an unlisted go.mod, and Go 1.21+ rejects a listed one above go.work's line on
# every version. `toolchain` lines are ignored. Returns 1 when no minimum applies.
_gos_find_go_min_version() {
  local start_dir="${1:-$PWD}" dir source version
  local LC_ALL=C
  local pattern='^[0-9]+\.[0-9]+(\.[0-9]+)?(rc[0-9]+|beta[0-9]+)?$'

  # `go` reads neither file in GOPATH mode.
  [ "${GO111MODULE:-}" != "off" ] || return 1
  dir=$(CDPATH='' cd -- "$start_dir" 2>/dev/null && pwd) || return 1
  if source=$(_gos_find_go_work "$dir"); then
    source="${source#*|}"
  else
    source=$(_gos_find_go_mod "$dir") || return 1
  fi
  version=$(_gos_read_go_mod_version "$source" go-only 2>/dev/null) || return 1
  [[ "$version" =~ $pattern ]] || return 1
  printf '%s|%s\n' "$version" "$source"
}

_gos_go_version_major_minor() {
  local core="${1%%beta*}"
  core="${core%%rc*}"
  local major minor _rest
  IFS=. read -r major minor _rest <<<"$core"
  printf '%s.%s\n' "$major" "$minor"
}

# True when <version> would refuse the go.work/go.mod minimum <min>. Go 1.20
# and older treat the go line as advisory, so they never qualify. A bare X.Y on
# either side names a whole minor (Go orders 1.21 before 1.21rc1), so only
# major.minor is compared then.
_gos_version_below_go_mod() {
  local min="$1" version="$2" version_minor
  version_minor=$(_gos_go_version_major_minor "$version")
  ! _gos_go_version_is_newer 1.21 "$version_minor" || return 1
  if _gos_version_is_bare_minor "$min" || _gos_version_is_bare_minor "$version"; then
    min=$(_gos_go_version_major_minor "$min")
    version="$version_minor"
  fi
  _gos_go_version_is_newer "$min" "$version"
}

# Print "<version>|<directive>|<manifest>", or version and manifest on separate
# lines with status 3 when gos does not accept the version, which may hold a `|`
# and is cut to keep messages and JSON escaping short. The directive is empty
# outside go.mod and go.work. A function status: as an exit code, 3 means network.
_gos_print_project_version() {
  local version="${1#go}" manifest="$2" directive="${3:-}"
  if _gos_version_syntax_is_valid "$version"; then
    printf '%s|%s|%s\n' "$version" "$directive" "$manifest"
    return 0
  fi
  printf '%s\n%s\n' "$(_gos_cut_text "$version")" "$manifest"
  return 3
}

_gos_unread_manifest_message() {
  printf 'could not read a Go version from %s' "$1"
  [ ! -e "$1" ] || [ -r "$1" ] || printf ' (permission denied)'
}

# Prints "<version>|<directive>|<manifest>". Returns 1 when no manifest exists, 2 with
# only the manifest path when the nearest one declares no version, or 3 as above.
_gos_resolve_project_version() {
  local start_dir="$1" dir candidate version pair=""
  local gowork_found="" gowork_mode="" gowork_file="" gowork_dir="" gowork_norm=""
  local gowork_version="" gowork_directive="" gowork_unreadable="false" gowork_over_ancestors="false"

  dir=$(CDPATH='' cd -- "$start_dir" 2>/dev/null && pwd) || return 1

  if gowork_found=$(_gos_find_go_work "$dir"); then
    gowork_mode="${gowork_found%%|*}"
    gowork_file="${gowork_found#*|}"
    gowork_norm="${gowork_file//\\//}"
    gowork_dir="${gowork_norm%/*}"
    [ -n "$gowork_dir" ] || gowork_dir="/"
    if [ ! -r "$gowork_file" ]; then
      gowork_unreadable="true"
    else
      if pair=$(_gos_read_go_mod_version "$gowork_file" 2>/dev/null); then
        gowork_directive="${pair%%|*}"
        gowork_version="${pair#*|}"
      fi
    fi
    # Without a go.mod to bound the project, an ancestor pin (say, in $HOME) is
    # less specific than an explicit GOWORK; only a pin in start_dir beats it.
    if [ "$gowork_mode" = "env" ] && [ -n "$gowork_version" ] \
      && ! _gos_find_go_mod "$dir" >/dev/null; then
      gowork_over_ancestors="true"
    fi
  fi

  while :; do
    candidate="${dir%/}/.go-version"
    if [ -f "$candidate" ]; then
      version=$(_gos_read_go_version_file "$candidate") || {
        printf '%s\n' "$candidate"
        return 2
      }
      _gos_print_project_version "$version" "$candidate"
      return
    fi

    candidate="${dir%/}/.tool-versions"
    if [ -f "$candidate" ]; then
      if version=$(_gos_read_tool_versions_file "$candidate"); then
        _gos_print_project_version "$version" "$candidate"
        return
      else
        # Status 1 means no Go entry: keep looking in go.work, go.mod, and parents.
        # An unreadable file or explicit incomplete Go entry must still fail.
        if [ "$?" -ne 1 ]; then
          printf '%s\n' "$candidate"
          return 2
        fi
      fi
    fi

    if [ "$gowork_over_ancestors" = "true" ]; then
      _gos_print_project_version "$gowork_version" "$gowork_file" "$gowork_directive"
      return
    fi

    if [ -n "$gowork_dir" ] && { [ "$dir" = "$gowork_dir" ] || [ "$dir" -ef "$gowork_dir" ]; }; then
      if [ "$gowork_unreadable" = "true" ]; then
        printf '%s\n' "$gowork_file"
        return 2
      fi
      if [ -n "$gowork_version" ]; then
        _gos_print_project_version "$gowork_version" "$gowork_file" "$gowork_directive"
        return
      fi
    fi

    candidate="${dir%/}/go.mod"
    if [ -f "$candidate" ]; then
      if [ "$gowork_unreadable" = "true" ]; then
        # Fail closed on an unreadable auto-discovered go.work rather than
        # silently falling back to a child go.mod; keep walking so a closer
        # .go-version or .tool-versions in the workspace root still wins.
        :
      elif [ -n "$gowork_version" ]; then
        if [ "$gowork_mode" = "env" ]; then
          _gos_print_project_version "$gowork_version" "$gowork_file" "$gowork_directive"
          return
        fi
        # Auto-discovered go.work lives in an ancestor directory; keep walking
        # so a .go-version or .tool-versions closer to (or alongside) go.work
        # still takes precedence before go.work is selected.
      else
        pair=$(_gos_read_go_mod_version "$candidate") || {
          printf '%s\n' "$candidate"
          return 2
        }
        _gos_print_project_version "${pair#*|}" "$candidate" "${pair%%|*}"
        return
      fi
    fi

    [ "$dir" = "/" ] && break
    dir="${dir%/*}"
    [ -n "$dir" ] || dir="/"
  done

  if [ "$gowork_unreadable" = "true" ]; then
    printf '%s\n' "$gowork_file"
    return 2
  fi
  if [ -n "$gowork_version" ]; then
    _gos_print_project_version "$gowork_version" "$gowork_file" "$gowork_directive"
    return
  fi
  if [ -n "$gowork_file" ]; then
    printf '%s\n' "$gowork_file"
    return 2
  fi

  return 1
}

# Sort bare version numbers semantically: beta < rc < release, and pre-releases
# sort before the final release of the same minor (1.24rc2 < 1.24.0). A plain
# `sort -t. -kN,Nn` treats 1.24rc2 as 1.24, interleaving pre-releases wrongly.
_gos_sort_versions() {
  awk '
    function canonical_decimal(number) {
      sub(/^0+/, "", number)
      return (number == "") ? "0" : number
    }
    {
      v = $0
      if (v !~ /^[0-9]+\.[0-9]+(\.[0-9]+)?(rc[0-9]+|beta[0-9]+)?$/) {
        next
      }
      major = v
      sub(/\..*$/, "", major)
      rest = substr(v, length(major) + 2)
      rank = 2
      pre = "0"
      if (match(rest, /beta[0-9]+$/)) {
        rank = 0
        pre = substr(rest, RSTART + 4)
        rest = substr(rest, 1, RSTART - 1)
      } else if (match(rest, /rc[0-9]+$/)) {
        rank = 1
        pre = substr(rest, RSTART + 2)
        rest = substr(rest, 1, RSTART - 1)
      }
      n = split(rest, parts, ".")
      major = canonical_decimal(major)
      minor = canonical_decimal((n >= 1) ? parts[1] : "0")
      patch = canonical_decimal((n >= 2) ? parts[2] : "0")
      pre = canonical_decimal(pre)
      printf "%010d %s %010d %s %010d %s %d %010d %s %s\n", \
        length(major), major, length(minor), minor, length(patch), patch, \
        rank, length(pre), pre, v
    }
  ' \
    | LC_ALL=C sort -k1,1 -k2,2 -k3,3 -k4,4 -k5,5 -k6,6 -k7,7 -k8,8 -k9,9 -k10,10 \
    | cut -d' ' -f10
}

_gos_list_versions() {
  local json
  json=$(_gos_feed_json true true) || {
    _gos_fail network "could not fetch the Go version list. Check your internet connection."
    return 1
  }

  _gos_feed_versions "$json" \
    | _gos_sort_versions \
    | uniq \
    | sed 's/^/go/'
}

_gos_platforms_for_version() {
  local version="$1" include_all="${2:-false}" json go_version
  go_version="go${version#go}"
  json=$(_gos_feed_json "$include_all" true) || {
    _gos_fail network "could not fetch the Go downloads feed. Check your internet connection."
    return 1
  }

  printf '%s\n' "$json" | _gos_feed_query platforms "$go_version"
}

_gos_json_array_from_lines() {
  local first="true" line
  printf '['
  while IFS= read -r line; do
    line=${line%$'\r'}
    [ -z "$line" ] && continue
    if [ "$first" = "true" ]; then
      first="false"
    else
      printf ','
    fi
    _gos_json_string "$line"
  done
  printf ']'
}

_gos_path_is_under() {
  local path="$1" dir="$2"
  dir="${dir%/}"
  case "$path" in
    "$dir" | "$dir"/*) return 0 ;;
    *) return 1 ;;
  esac
}

# True when the go at $1 is the one in GOS_INSTALL_DIR/bin, also via a symlink.
_gos_is_install_go() {
  local bin="${GOS_INSTALL_DIR}/bin"
  [ "$1" = "${bin}/go" ] || [ "$1" = "${bin}/go.exe" ] || [ "$1" -ef "${bin}/go" ]
}

# True when the go at $1 belongs to gos: under GOS_INSTALL_DIR or
# GOS_VERSIONS_DIR, by name or through a symlink. An invalid directory owns none.
_gos_path_is_managed() {
  local path="$1" root="${1%/bin/*}"
  [ -n "$path" ] || return 1
  if { _gos_path_is_under "$path" "$GOS_INSTALL_DIR" || _gos_is_install_go "$path"; } \
    && _gos_install_dir_is_valid; then
    return 0
  fi
  _gos_versions_mode \
    && { _gos_path_is_under "$path" "$GOS_VERSIONS_DIR" || [ "${root%/*}" -ef "$GOS_VERSIONS_DIR" ]; } \
    && _gos_versions_dir_is_valid
}

_gos_active_go_path() {
  command -v go 2>/dev/null || return 1
}

# Set _gos_path_go to the go that the PATH in $1 finds, and _gos_path_state to
# missing, ok (the managed one) or shadowed. Always returns 0: callers run
# under errexit.
_gos_check_path_go() {
  local PATH="$1"
  _gos_path_go=$(_gos_active_go_path) || _gos_path_go=""
  if [ -z "$_gos_path_go" ]; then
    _gos_path_state="missing"
  elif _gos_is_install_go "$_gos_path_go"; then
    _gos_path_state="ok"
  else
    _gos_path_state="shadowed"
  fi
}

# Print PATH without the entries added by the gos env --auto hook and by use_gos
# in direnv: what the shell uses where no installed pin applies.
_gos_path_without_project() {
  local path=":${PATH}:" entry
  for entry in "${GOS_AUTO_BIN:-}" "${GOS_DIRENV_BIN:-}"; do
    [ -n "$entry" ] || continue
    case "$path" in
      *":${entry}:"*) path="${path%%":${entry}:"*}:${path#*":${entry}:"}" ;;
    esac
  done
  path="${path#:}"
  printf '%s\n' "${path%:}"
}

# Predict the go that runs after the next prompt. _gos_path_go and _gos_path_state
# ignore project entries in PATH; _gos_path_hook is "pin" when _gos_path_selector
# (the hook or direnv) puts its pin first. Returns 1 when the activated version
# will run or gos cannot tell.
_gos_predict_path_go() {
  local pinned_go entry="${GOS_AUTO_BIN:-}" start_dir="" selected_dir="${GOS_AUTO_PWD:-}"
  _gos_path_hook="" _gos_path_pin="" _gos_path_selector="the auto-switch hook"
  if [ -n "${GOS_DIRENV_DIR:-}" ] && _gos_path_is_under "$PWD" "$GOS_DIRENV_DIR"; then
    # direnv resolves from the directory that runs use_gos, not from PWD.
    _gos_path_selector="direnv"
    entry="${GOS_DIRENV_BIN:-}" start_dir="$GOS_DIRENV_DIR" selected_dir="$GOS_DIRENV_DIR"
  elif [ -n "${GOS_AUTO_STATE:-}" ] \
    && ! { [ "${GOS_AUTO_SWITCH:-}" = "0" ] && [ "$GOS_AUTO_STATE" = "paused" ]; }; then
    # GOS_AUTO_SWITCH=0 may be set for this command only: trust it once the
    # hook has paused too.
    start_dir="$PWD"
  fi
  if [ -n "$entry" ] && ! [ "${entry%/*/bin}" -ef "$GOS_VERSIONS_DIR" ]; then
    # The hook or direnv reads another versions directory than this run.
    return 1
  fi

  if [ -n "$start_dir" ] && _gos_versions_mode; then
    _gos_path_pin=$(cmd___project_version "$start_dir" 2>/dev/null) || _gos_path_pin=""
    pinned_go="${GOS_VERSIONS_DIR}/go${_gos_path_pin}/bin/go"
    if [ -n "$_gos_path_pin" ] && [ -x "$pinned_go" ]; then
      _gos_path_hook="pin"
      # With this pin already selected here, the hook or direnv may see no change
      # and leave alone a PATH that was edited since.
      if [ "$selected_dir" = "$start_dir" ] && [ "${pinned_go%/*}" -ef "$entry" ] \
        && ! [ "$(_gos_active_go_path)" -ef "$pinned_go" ]; then
        _gos_path_hook="unsure"
      elif [ "$pinned_go" -ef "${GOS_INSTALL_DIR}/bin/go" ] \
        || [ "$_gos_path_pin" = "$(_gos_extract_go_version "$_gos_checked_version")" ]; then
        _gos_hook_may_pause || return 1
        # Same Go while switching; check PATH as if the hook pauses.
        _gos_path_hook=""
      fi
    fi
  fi

  _gos_check_path_go "$(_gos_path_without_project)"
  [ -n "$_gos_path_hook" ] || [ "$_gos_path_state" != "ok" ]
}

# GOS_AUTO_SWITCH=0 pauses the hook, not direnv.
_gos_hook_may_pause() {
  [ "${GOS_AUTO_SWITCH:-}" = "0" ] && [ "$_gos_path_selector" != "direnv" ]
}

# Print the version of a working managed Go when PATH has no go at all.
_gos_go_version_outside_path() {
  ! _gos_active_go_path >/dev/null || return 1
  _gos_go_version_of "${GOS_INSTALL_DIR}/bin/go"
}

# Print how to put the managed Go on PATH. The literal line works even when gos
# itself is not on PATH or GOS_INSTALL_DIR was set for one command only.
# Usage: _gos_print_path_setup now|profile [move]
_gos_print_path_setup() {
  local when="$1" shell="${SHELL:-}" kind="posix" dir="${GOS_INSTALL_DIR}/bin"
  shift
  if [ "$(_gos_os)" = "windows" ]; then
    # gos.cmd also runs this from PowerShell and cmd, which have no export.
    dir=$(cygpath -w "$dir" 2>/dev/null) || dir="${GOS_INSTALL_DIR}/bin"
    echo "Add this directory to your PATH, before any other Go: $(_gos_printable "$dir")"
    printf 'In Git Bash: %s\n' "$(_gos_printable "$(_gos_path_setup_line posix)")"
    return 0
  fi

  [ "${shell##*/}" != "fish" ] || kind="fish"
  if [ "$when" = "now" ]; then
    echo "Run this now, and add it to your shell profile after any other Go setup (and before a 'gos env --auto' line):"
  else
    echo "Add this to your shell profile after any other Go setup (and before the 'gos env --auto' line):"
  fi
  printf '  %s\n' "$(_gos_printable "$(_gos_path_setup_line "$kind" "$@")")"
}

# After an activation, warn when the user's shell will run another go or none.
# Call it in a subshell: a broken stderr must not end gos once Go is active.
_gos_warn_path_go() {
  local bin="${GOS_INSTALL_DIR}/bin" new version when="now" where=""
  # This PATH is not the user's: the action adds bin for later steps only, and
  # sudo usually replaces it.
  if [ "${GITHUB_ACTIONS:-}" = "true" ] || [ -n "${SUDO_USER:-}" ]; then
    return 0
  fi

  _gos_predict_path_go || return 0
  if [ "$_gos_path_hook" = "pin" ]; then
    new=$(_gos_extract_go_version "$_gos_checked_version") || new=""
    new="${new:+go${new}}"
    version="${_gos_path_selector} selects go${_gos_path_pin} in this project, not ${new:-the activated Go}"
    if _gos_hook_may_pause; then
      version="${version}, unless GOS_AUTO_SWITCH=0 is exported in your shell"
    elif [ "$_gos_path_state" = "ok" ]; then
      version="${version}, which applies outside it or after you change the pin"
    fi
    _gos_warning "${version}."
  fi
  if [ -n "$_gos_path_hook" ]; then
    # Run now, the line would put the managed Go ahead of the pin.
    when="profile"
    where="outside this project, "
  fi

  case "$_gos_path_state" in
    missing)
      _gos_warning "${where}go is not in your PATH, so your shell will not find the Go in ${bin}."
      _gos_print_path_setup "$when" >&2
      ;;
    shadowed)
      version=$(_gos_go_version_of "$_gos_path_go") || version=""
      _gos_warning "${where}your shell will still use ${version:+go${version} from }${_gos_path_go} instead of the Go in ${bin}."
      _gos_print_path_setup "$when" move >&2
      ;;
  esac
}

_gos_cache_archive_stats() {
  local file count=0 bytes=0 wc_out last_line parsed parsed_ok="false"
  local -a files=()

  if [ -d "$GOS_CACHE_DIR" ]; then
    for file in "$GOS_CACHE_DIR"/go*.tar.gz "$GOS_CACHE_DIR"/go*.zip; do
      [ -f "$file" ] || continue
      files+=("$file")
      count=$((count + 1))
    done
  fi

  if [ "$count" -eq 1 ]; then
    bytes=$(_gos_file_size_bytes "${files[0]}")
    case "$bytes" in
      '' | *[!0-9]*) bytes=0 ;;
    esac
  elif [ "$count" -gt 1 ]; then
    # Batch all archives into one wc invocation instead of forking per file.
    if wc_out=$(LC_ALL=C wc -c -- "${files[@]}" 2>/dev/null); then
      last_line="${wc_out##*$'\n'}"
      last_line="${last_line#"${last_line%%[![:space:]]*}"}"
      parsed="${last_line%%[[:space:]]*}"
      case "$parsed" in
        '' | *[!0-9]*) ;;
        *)
          bytes="$parsed"
          parsed_ok="true"
          ;;
      esac
    fi
    if [ "$parsed_ok" != "true" ]; then
      for file in "${files[@]}"; do
        bytes=$((bytes + $(_gos_file_size_bytes "$file")))
      done
    fi
  fi

  printf '%s|%s\n' "$count" "$bytes"
}

# Format a raw byte count for humans using binary units with one decimal
# (129448695 -> "123.4 MiB"). Integer shell arithmetic only, so the output is
# locale-independent. JSON output keeps raw byte counts; this is only for
# human-facing lines.
_gos_format_bytes() {
  local bytes="$1" tenths=0
  set -- B KiB MiB GiB TiB PiB
  while [ "$bytes" -ge 1024 ] && [ "$#" -gt 1 ]; do
    tenths=$(((bytes % 1024) * 10 / 1024))
    bytes=$((bytes / 1024))
    shift
  done
  if [ "$1" = "B" ]; then
    printf '%s B' "$bytes"
  else
    printf '%s.%s %s' "$bytes" "$tenths" "$1"
  fi
}

_gos_semver_is_valid() {
  local LC_ALL=C
  local pattern='^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$'
  [[ "$1" =~ $pattern ]]
}

# Compare canonical, non-negative decimal strings without coercing them to the
# shell's machine-sized integer type. SemVer numeric identifiers have no size
# limit, so arithmetic tests would reject or misorder otherwise-valid releases.
_gos_decimal_is_greater() {
  local candidate="$1" current="$2" LC_ALL=C

  if [ "${#candidate}" -ne "${#current}" ]; then
    [ "${#candidate}" -gt "${#current}" ]
    return
  fi
  [[ "$candidate" > "$current" ]]
}

_gos_fetch_latest_gos_release() {
  command -v curl >/dev/null 2>&1 || return 1

  local effective version
  effective=$(
    curl --proto '=https' --proto-redir '=https' --tlsv1.2 \
      --connect-timeout 5 --max-time 15 --retry 1 \
      -sIL -o /dev/null -w '%{url_effective}' \
      'https://github.com/johnny4young/gos/releases/latest' 2>/dev/null
  ) || return 1
  case "$effective" in
    https://github.com/johnny4young/gos/releases/tag/v*) ;;
    *) return 1 ;;
  esac
  version="${effective#https://github.com/johnny4young/gos/releases/tag/v}"
  if ! _gos_semver_is_valid "$version"; then
    return 1
  fi
  printf '%s\n' "$version"
}

_gos_semver_is_newer() {
  local candidate_major candidate_minor candidate_patch
  local current_major current_minor current_patch
  IFS=. read -r candidate_major candidate_minor candidate_patch <<<"$1"
  IFS=. read -r current_major current_minor current_patch <<<"$2"

  if [ "$candidate_major" != "$current_major" ]; then
    _gos_decimal_is_greater "$candidate_major" "$current_major"
    return
  fi
  if [ "$candidate_minor" != "$current_minor" ]; then
    _gos_decimal_is_greater "$candidate_minor" "$current_minor"
    return
  fi
  _gos_decimal_is_greater "$candidate_patch" "$current_patch"
}

# Compare validated Go versions, including beta/rc ordering. The components use
# the same decimal-string comparator as SemVer so unusually long versions do not
# inherit the shell's integer limit.
# Split a validated Go version into "core|rank|pre": beta < rc < release
# (ranks 0, 1, 2) and the pre-release number, so ordering is one comparison
# chain instead of the same case block written twice.
_gos_split_go_version() {
  case "$1" in
    *beta*) printf '%s|0|%s\n' "${1%%beta*}" "${1##*beta}" ;;
    *rc*) printf '%s|1|%s\n' "${1%%rc*}" "${1##*rc}" ;;
    *) printf '%s|2|0\n' "$1" ;;
  esac
}

_gos_go_version_is_newer() {
  local candidate current
  candidate=$(_gos_split_go_version "$1")
  current=$(_gos_split_go_version "$2")
  local candidate_core="${candidate%%|*}" current_core="${current%%|*}"
  local candidate_rank current_rank candidate_pre="${candidate##*|}" current_pre="${current##*|}"
  candidate_rank="${candidate#*|}"
  candidate_rank="${candidate_rank%%|*}"
  current_rank="${current#*|}"
  current_rank="${current_rank%%|*}"
  local candidate_major candidate_minor candidate_patch
  local current_major current_minor current_patch

  IFS=. read -r candidate_major candidate_minor candidate_patch <<<"$candidate_core"
  IFS=. read -r current_major current_minor current_patch <<<"$current_core"
  candidate_patch="${candidate_patch:-0}"
  current_patch="${current_patch:-0}"

  if [ "$candidate_major" != "$current_major" ]; then
    _gos_decimal_is_greater "$candidate_major" "$current_major"
    return
  fi
  if [ "$candidate_minor" != "$current_minor" ]; then
    _gos_decimal_is_greater "$candidate_minor" "$current_minor"
    return
  fi
  if [ "$candidate_patch" != "$current_patch" ]; then
    _gos_decimal_is_greater "$candidate_patch" "$current_patch"
    return
  fi
  if [ "$candidate_rank" -ne "$current_rank" ]; then
    [ "$candidate_rank" -gt "$current_rank" ]
    return
  fi
  _gos_decimal_is_greater "$candidate_pre" "$current_pre"
}

# ─── Commands ─────────────────────────────────────────────────────────────────

cmd_latest() {
  local include_pre="false" arg
  for arg in "$@"; do
    case "$arg" in
      --pre) include_pre="true" ;;
      --json) GOS_OUTPUT_JSON=1 ;;
      *)
        _gos_fail usage "unexpected argument for gos latest: ${arg}"
        _gos_usage latest
        return 1
        ;;
    esac
  done

  _gos_acquire_lock || return 1

  local latest current
  if [ "$include_pre" = "true" ]; then
    echo "Fetching latest Go version (including pre-releases)..."
  else
    echo "Fetching latest stable Go version..."
  fi
  _gos_resolve_latest "$include_pre" false || return 1
  latest="$_gos_resolved_latest"

  current=$(_gos_current)
  echo "Latest: go${latest}"

  if [ "$current" != "none" ] && _gos_go_version_is_newer "$current" "$latest"; then
    if [ "$include_pre" = "true" ]; then
      echo "Current: go${current} is newer than latest go${latest}; nothing to do."
    else
      echo "Current: go${current} is newer than latest stable go${latest}; nothing to do."
    fi
    return 0
  fi

  if [ "$current" = "$latest" ]; then
    if _gos_active_install_matches "$latest"; then
      echo "Already on Go ${latest}, nothing to do."
      return 0
    fi
    if [ -n "$_GOS_ARCH_MISMATCH_DIR" ]; then
      echo "Go ${latest} is installed at ${_GOS_ARCH_MISMATCH_DIR}, but not for $(_gos_arch); reinstalling."
    else
      echo "Go ${latest} is active on PATH, but ${GOS_INSTALL_DIR} does not provide it; installing."
    fi
  fi

  if [ "$current" = "none" ]; then
    echo "Current: none -> go${latest}"
  else
    echo "Current: go${current} -> go${latest}"
  fi
  _gos_install_version "$latest" "$_gos_resolved_latest_from_all"
}

cmd_check() {
  local latest current up_to_date ahead_of_latest="false" gos_latest="" gos_up_to_date="null"
  local supported_minors="" support_status="unknown" supported_json="null" support_newest="" support_older="" support_minor=""
  local latest_patch="" patch_behind="null" current_minor=""
  local installed
  _gos_set_json_from_args "$@" || return 1
  _gos_validate_feed_ttl || return 1

  if ! _gos_json_enabled; then
    echo "Checking for Go updates..."
  fi

  _gos_resolve_latest false true || return 1
  latest="$_gos_resolved_latest"

  current=$(_gos_current)
  if [ "$current" = "$latest" ]; then
    up_to_date="true"
  elif [ "$current" != "none" ] && _gos_go_version_is_newer "$current" "$latest"; then
    up_to_date="true"
    ahead_of_latest="true"
  else
    up_to_date="false"
  fi

  if [ "$current" != "none" ]; then
    supported_minors=$(_gos_supported_minors) || supported_minors=""
    support_status=$(_gos_version_support "$current" "$supported_minors")
    supported_json=$(_gos_support_json_value "$support_status")
    current_minor=$(_gos_version_minor_line "$current")
    if latest_patch=$(_gos_newest_in_minor "${GOS_FEED_JSON_DEFAULT:-}" "$current_minor" false); then
      if _gos_go_version_is_newer "$latest_patch" "$current"; then
        patch_behind="true"
      else
        patch_behind="false"
      fi
    else
      latest_patch=""
    fi
  fi

  gos_latest=$(_gos_fetch_latest_gos_release 2>/dev/null) || gos_latest=""
  if [ -n "$gos_latest" ]; then
    if _gos_semver_is_newer "$gos_latest" "$GOS_VERSION"; then
      gos_up_to_date="false"
    else
      gos_up_to_date="true"
    fi
  fi

  if _gos_json_enabled; then
    printf '{"current":'
    if [ "$current" = "none" ]; then
      printf 'null'
    else
      _gos_json_string "go${current}"
    fi
    printf ',"latest":'
    _gos_json_string "go${latest}"
    printf ',"up_to_date":%s,"supported":%s,"latest_patch":' "$up_to_date" "$supported_json"
    if [ -n "$latest_patch" ]; then
      _gos_json_string "go${latest_patch}"
    else
      printf 'null'
    fi
    printf ',"patch_behind":%s,"gos":{"current":' "$patch_behind"
    _gos_json_string "v${GOS_VERSION}"
    printf ',"latest":'
    if [ -n "$gos_latest" ]; then
      _gos_json_string "v${gos_latest}"
    else
      printf 'null'
    fi
    printf ',"up_to_date":%s}}\n' "$gos_up_to_date"
    return 0
  fi

  echo "Latest:  go${latest}"
  if [ "$current" = "none" ] && installed=$(_gos_go_version_outside_path); then
    echo "Current: none (go${installed} is installed in $(_gos_printable "$GOS_INSTALL_DIR")/bin, but it is not in PATH)"
    if _gos_go_version_is_newer "$latest" "$installed"; then
      _gos_print_styled_value 33 '' 'Update available. Install it with: gos latest'
    fi
    _gos_print_path_setup now
    # The support line below then covers this Go too.
    current="$installed"
    supported_minors=$(_gos_supported_minors) || supported_minors=""
    support_status=$(_gos_version_support "$current" "$supported_minors")
  elif [ "$current" = "none" ]; then
    echo "Current: none (no Go installation found)"
    echo "Install it with: gos latest"
  elif [ "$ahead_of_latest" = "true" ]; then
    echo "Current: go${current}"
    echo "Current Go is newer than latest stable go${latest}."
  elif [ "$up_to_date" = "true" ]; then
    echo "Current: go${current}"
    _gos_print_styled_value 32 '' 'Already up to date.'
  else
    echo "Current: go${current}"
    _gos_print_styled_value 33 '' 'Update available. Install it with: gos latest'
  fi

  if [ "$support_status" = "unsupported" ]; then
    support_newest="${supported_minors%%|*}"
    support_older="${supported_minors#*|}"
    support_minor=$(_gos_version_minor_line "$current")
    _gos_print_styled_value 33 '' "Go ${support_minor} no longer receives security patches (supported: ${support_newest}, ${support_older})."
  fi

  if [ -n "$gos_latest" ] && [ "$gos_up_to_date" = "false" ]; then
    _gos_print_styled_value 33 '' "gos v${gos_latest} is available. $(_gos_self_update_hint)"
  fi
}

cmd_install() {
  local version="" arg from_file="" sha256="" include_pre="false"
  GOS_ARCHIVE_FROM_FILE=""
  GOS_ARCHIVE_SHA256=""
  while [ "$#" -gt 0 ]; do
    arg="$1"
    case "$arg" in
      --pre)
        include_pre="true"
        shift
        ;;
      --json)
        GOS_OUTPUT_JSON=1
        shift
        ;;
      --from-file)
        if [ "$#" -lt 2 ] || [ -z "$2" ]; then
          _gos_fail usage "--from-file needs the path of a Go archive."
          _gos_usage install "e.g. gos install 1.26.1 --from-file ./go1.26.1.linux-amd64.tar.gz"
          return 1
        fi
        from_file="$2"
        shift 2
        ;;
      --sha256)
        if [ "$#" -lt 2 ]; then
          _gos_fail usage "--sha256 needs a 64-character hex digest."
          _gos_usage install
          return 1
        fi
        sha256=$(printf '%s' "$2" | tr '[:upper:]' '[:lower:]')
        case "$sha256" in
          '' | *[!0-9a-f]*)
            _gos_fail usage "--sha256 must be a 64-character hex digest, got '${2}'."
            return 1
            ;;
        esac
        if [ "${#sha256}" -ne 64 ]; then
          _gos_fail usage "--sha256 must be a 64-character hex digest, got '${2}'."
          return 1
        fi
        shift 2
        ;;
      *)
        if [ -n "$version" ] || [ "$arg" != "${arg#-}" ]; then
          _gos_fail usage "unexpected argument for gos install: ${arg}"
          _gos_usage install "e.g. gos install 1.26.1"
          return 1
        fi
        version="$arg"
        shift
        ;;
    esac
  done
  if [ -z "$version" ]; then
    _gos_fail usage "gos install requires a version."
    _gos_usage install "e.g. gos install 1.26.1"
    return 1
  fi
  if [ -n "$sha256" ] && [ -z "$from_file" ]; then
    _gos_fail usage "--sha256 only applies together with --from-file."
    return 1
  fi
  if [ -n "$from_file" ]; then
    if [ ! -f "$from_file" ]; then
      _gos_fail usage "--from-file: ${from_file} is not a file."
      return 1
    fi
    if [ "$version" = "latest" ] || _gos_version_is_bare_minor "${version#go}"; then
      _gos_fail usage "--from-file needs the exact version of the archive (e.g. 1.26.1, not 1.26)."
      return 1
    fi
    GOS_ARCHIVE_FROM_FILE="$from_file"
    GOS_ARCHIVE_SHA256="$sha256"
  fi

  if [ "$include_pre" = "true" ] && [ "$version" != "latest" ]; then
    _gos_fail usage "--pre only applies together with 'gos latest' or 'gos install latest'."
    return 1
  fi

  if [ "$version" = "latest" ]; then
    if [ "$include_pre" = "true" ]; then
      cmd_latest --pre
    else
      cmd_latest
    fi
    return
  fi

  _gos_normalize_version version "$version"

  _gos_validate_version "$version" || return 1
  _gos_validate_platform_policy || return 1
  _gos_acquire_lock || return 1

  # Only a bare X.Y needs resolution to the newest patch release. The warm and
  # the resolver are gated on that case for two reasons: warming the feed for an
  # already-satisfied specific version would reach the network before the
  # idempotent check below (which must stay offline), and warming in the parent
  # shell — not the resolver's command-substitution subshell — is what lets the
  # resolver and the install below share a single feed request.
  local resolved
  if _gos_version_is_bare_minor "$version"; then
    _gos_validate_feed_ttl || return 1
    _gos_feed_json true true >/dev/null 2>&1 || true
    resolved=$(_gos_resolve_bare_minor "$version")
    if [ "$resolved" != "$version" ]; then
      _gos_progress "Resolved Go ${version} to go${resolved}."
      version="$resolved"
    fi
  fi

  _gos_install_exact "$version"
}

# Install and activate exactly this version: unlike cmd_install, a bare X.Y is
# not looked up in the feed. Callers hold the lock.
_gos_install_exact() {
  local version="$1" current
  current=$(_gos_current)
  if [ -z "$GOS_ARCHIVE_FROM_FILE" ] && [ "$current" = "$version" ]; then
    if _gos_active_install_matches "$version"; then
      echo "Already on Go ${version}, nothing to do."
      return 0
    fi
    if [ -n "$_GOS_ARCH_MISMATCH_DIR" ]; then
      echo "Go ${version} is installed at ${_GOS_ARCH_MISMATCH_DIR}, but not for $(_gos_arch); reinstalling."
    else
      echo "Go ${version} is active on PATH, but ${GOS_INSTALL_DIR} does not provide it; installing."
    fi
  fi

  _gos_install_version "$version" true
}

# Refuse an installed side-by-side version that an explicit GOS_ARCH does not
# match: only install, use and latest may replace a toolchain others rely on.
_gos_require_version_dir_arch() {
  local version="$1" go_bin installed found="does not report its architecture"
  go_bin="$(_gos_version_dir_for "$version")/bin/go"
  if [ ! -x "$go_bin" ] || _gos_installed_arch_matches "$go_bin"; then
    return 0
  fi
  if installed=$(_gos_installed_arch "$go_bin"); then
    found="is ${installed}"
  fi
  _gos_fail usage "go${version} under ${GOS_VERSIONS_DIR} ${found}, but GOS_ARCH=${GOS_ARCH}; run 'GOS_ARCH=${GOS_ARCH} gos install ${version}' to replace it."
  return 1
}

# Vet every version each or bisect may use before its first command: refuse
# wrong-arch installs, and without GOS_ARCH warn once on macOS when installed
# and missing versions would mix architectures.
_gos_check_versions_arch() {
  local cmd_name="$1" version version_dir arch arm64="" amd64="" refused="false"
  shift
  _gos_init_os
  _gos_init_arch
  for version in "$@"; do
    _gos_require_version_dir_arch "$version" || refused="true"
    if [ -n "${GOS_ARCH:-}" ] || [ "$_GOS_OS_CACHE" != "darwin" ]; then
      continue
    fi
    version_dir=$(_gos_version_dir_for "$version")
    if [ -x "${version_dir}/bin/go" ]; then
      arch=$(_gos_tree_arch "$version_dir") || continue
    else
      arch=$(_gos_arch_for "$version")
    fi
    case "$arch" in
      arm64) arm64="$version" ;;
      amd64) amd64="$version" ;;
    esac
  done
  if [ -n "$arm64" ] && [ -n "$amd64" ]; then
    _gos_warning "gos ${cmd_name} mixes architectures (go${amd64} is amd64, go${arm64} is arm64), which can look like a Go regression; set GOS_ARCH=amd64 to use one."
  fi
  [ "$refused" = "false" ]
}

# Set _gos_selected_version and _gos_selected_from for run and each: installed
# stable release, else the feed's, else an installed rc or beta, else X.Y
# itself. Call it in the parent shell so the feed stays warm.
_gos_select_minor() {
  local version="$1" resolved
  _gos_selected_version="$version"
  _gos_selected_from="installed"
  if resolved=$(_gos_newest_installed_patch "$version"); then
    _gos_selected_version="$resolved"
    return 0
  fi
  _gos_validate_feed_ttl || return 1
  if _gos_feed_json true true >/dev/null 2>&1; then
    resolved=$(_gos_resolve_bare_minor "$version")
    if [ "$resolved" != "$version" ]; then
      _gos_selected_version="$resolved"
      _gos_selected_from="feed"
      return 0
    fi
  fi
  if resolved=$(_gos_newest_installed_patch "$version" true); then
    _gos_selected_version="$resolved"
  fi
}

# Resolve a requested version to an installed side-by-side directory,
# installing it if missing. On success sets _gos_ensured_dir (the version's
# root) and _gos_ensured_version (the resolved bare version). Progress and the
# notice naming the choice follow GOS_PROGRESS_FD. Callers must have validated
# side-by-side mode and the versions dir first. The install lock is held only
# around the install itself and released immediately, so an exec afterwards
# (which skips the EXIT trap) never leaves it behind.
_gos_ensure_version_dir() {
  local version="$1" exact="${2:-false}" version_dir
  _gos_ensured_dir=""
  _gos_ensured_version=""

  _gos_validate_version "$version" || return 1

  if [ "$exact" != "true" ] && _gos_version_is_bare_minor "$version"; then
    _gos_select_minor "$version" || return 1
    if [ "$_gos_selected_version" != "$version" ]; then
      if [ "$_gos_selected_from" = "feed" ]; then
        _gos_progress "Resolved Go ${version} to go${_gos_selected_version}."
      else
        _gos_progress "Using installed go${_gos_selected_version} for Go ${version}."
      fi
      version="$_gos_selected_version"
    fi
  fi

  version_dir=$(_gos_version_dir_for "$version")
  _gos_require_version_dir_arch "$version" || return 1
  if [ ! -x "${version_dir}/bin/go" ]; then
    _gos_acquire_lock || return 1
    # Another gos may have installed it before this one got the lock.
    if ! _gos_require_version_dir_arch "$version" || ! _gos_install_version "$version" true false; then
      # An unrestored replacement is retried by the EXIT trap, under this lock.
      [ -n "$GOS_REPLACEMENT_BACKUP" ] || _gos_release_lock
      return 1
    fi
    _gos_release_lock
  fi
  if [ ! -x "${version_dir}/bin/go" ]; then
    _gos_error "go${version} is not installed under ${GOS_VERSIONS_DIR}."
    return 1
  fi

  _gos_ensured_dir="$version_dir"
  _gos_ensured_version="$version"
}

_gos_validate_toolchain_arg() {
  case "$2" in
    local | inherit) return 0 ;;
    "") _gos_fail usage "--toolchain requires 'local' or 'inherit'." ;;
    *) _gos_fail usage "invalid --toolchain value '${2}' (expected 'local' or 'inherit')." ;;
  esac
  _gos_usage "$1"
  return 1
}

# Resolve the each/bisect GOTOOLCHAIN policy: an explicit --toolchain wins;
# otherwise force local unless the caller exported a non-local GOTOOLCHAIN,
# which is honored with a warning. Under local, _gos_go_mod_min holds the
# go.work/go.mod minimum, if any, and _gos_go_min_source names its file.
_gos_resolve_toolchain_policy() {
  local cmd_name="$1" policy="${2:-local}" found
  if [ -z "${2:-}" ] && [ -n "${GOTOOLCHAIN:-}" ] && [ "$GOTOOLCHAIN" != "local" ]; then
    policy="inherit"
    _gos_warning "GOTOOLCHAIN=${GOTOOLCHAIN} is exported; gos ${cmd_name} may run a different Go version than requested (pass --toolchain=local to force GOTOOLCHAIN=local or --toolchain=inherit to silence this warning)."
  fi
  _gos_go_mod_min="" _gos_go_min_source=""
  if [ "$policy" = "local" ]; then
    _GOS_EXEC_FORCE_LOCAL_TOOLCHAIN=1
    if found=$(_gos_find_go_min_version "$PWD"); then
      _gos_go_mod_min="${found%%|*}"
      _gos_go_min_source="${found##*[/\\]}"
    fi
  fi
}

# Execute a user command with one resolved version. This must stay a normal
# function: run replaces gos itself, while each/bisect own per-version
# subshells. Probe-only GOTOOLCHAIN=local must never leak into run; each and
# bisect opt into forcing GOTOOLCHAIN=local via _GOS_EXEC_FORCE_LOCAL_TOOLCHAIN.
# The helper declares no locals: bash exports a local that shadows a variable
# the caller exported, so a named local would rewrite that variable for the child.
_gos_exec_version_command() {
  if [ "${_GOS_CHILD_ENV_CAPTURE_FAILED:-0}" -eq 1 ]; then
    _gos_error "could not snapshot caller environment before running child command."
    return 1
  fi
  # Recreate every snapshotted name as an exported scalar without forking per
  # variable (this runs before each child). unset drops the innermost shadowing
  # local, array or not; it fails only for readonly shell metadata, which is
  # never assigned. Unchanged names are rewritten with their own value.
  for _GOS_CHILD_ENV_INDEX in ${_GOS_CHILD_ENV_NAMES[@]:+"${!_GOS_CHILD_ENV_NAMES[@]}"}; do
    _GOS_CHILD_ENV_NAME="${_GOS_CHILD_ENV_NAMES[$_GOS_CHILD_ENV_INDEX]}"
    unset -v "$_GOS_CHILD_ENV_NAME" 2>/dev/null || continue
    export "${_GOS_CHILD_ENV_NAME}=${_GOS_CHILD_ENV_VALUES[$_GOS_CHILD_ENV_INDEX]}"
  done
  unset GOROOT
  if [ "${_GOS_EXEC_FORCE_LOCAL_TOOLCHAIN:-0}" -eq 1 ]; then
    export GOTOOLCHAIN=local
  fi
  [ "${_GOS_CALLER_SET_E:-0}" -eq 1 ] || set +e
  [ "${_GOS_CALLER_SET_U:-0}" -eq 1 ] || set +u
  [ "${_GOS_CALLER_PIPEFAIL:-0}" -eq 1 ] || set +o pipefail
  PATH="${1}/bin:${PATH}" exec "${@:2}"
}

cmd_run() {
  local version="${1:-}" project_resolved project_source project_status=0

  if [ -z "$version" ]; then
    _gos_fail usage "gos run requires a version or -- and a command."
    _gos_usage run
    return 1
  fi
  shift
  if [ "$version" = "--json" ]; then
    _gos_fail usage "gos run does not support --json."
    return 1
  fi
  # A leading -- with no version runs the command with the version the
  # surrounding project requests, resolved like gos run <version>. The notice
  # goes to stderr so the command's stdout stays clean for pipes.
  if [ "$version" = "--" ]; then
    if [ "$#" -eq 0 ]; then
      _gos_fail usage "gos run requires a command."
      _gos_usage run
      return 1
    fi
    project_resolved=$(_gos_resolve_project_version "$PWD") || project_status=$?
    case "$project_status" in
      0) ;;
      2)
        _gos_error "$(_gos_unread_manifest_message "$project_resolved")."
        return 1
        ;;
      3)
        _gos_validate_version "${project_resolved%%$'\n'*}" "${project_resolved#*$'\n'}"
        return 1
        ;;
      *)
        _gos_error "no version given and no .go-version, .tool-versions, go.work, or go.mod found from ${PWD} upward."
        _gos_usage run
        return 1
        ;;
    esac
    version="${project_resolved%%|*}"
    project_source="${project_resolved#*|*|}"
    version="${version#go}"
    _gos_progress "Using Go ${version} from ${project_source}"
  else
    _gos_normalize_version version "$version"
    [ "${1:-}" != "--" ] || shift
  fi
  if [ "$#" -eq 0 ]; then
    _gos_fail usage "gos run requires a command."
    _gos_usage run
    return 1
  fi

  _gos_require_versions_mode "gos run" "$GOS_VERSIONS_MODE_EXAMPLE" || return 1
  _gos_validate_versions_dir || return 1

  _gos_ensure_version_dir "$version" || return 1

  _gos_release_lock
  _gos_cleanup_sudo_err_file
  _gos_exec_version_command "$_gos_ensured_dir" "$@"
}

cmd_each() {
  local versions_arg="" toolchain_arg="" arg saw_versions="false"
  local -a command=()

  # gos each [--toolchain <local/inherit>] <v1,v2,...> [--] <command...>.
  # Leading options precede the comma-separated version list; everything after
  # the version list (past an optional --) is the command to run.
  while [ "$#" -gt 0 ]; do
    arg="$1"
    if [ "$saw_versions" != "true" ]; then
      case "$arg" in
        --json)
          _gos_fail usage "gos each does not support --json."
          return 1
          ;;
        --toolchain)
          _gos_validate_toolchain_arg each "${2:-}" || return 1
          toolchain_arg="$2"
          shift 2
          continue
          ;;
        --toolchain=*)
          _gos_validate_toolchain_arg each "${arg#--toolchain=}" || return 1
          toolchain_arg="${arg#--toolchain=}"
          shift
          continue
          ;;
        --)
          _gos_fail usage "gos each needs a comma-separated version list before --."
          _gos_usage each
          return 1
          ;;
        -*)
          _gos_fail usage "unknown option for gos each: ${arg}"
          _gos_usage each
          return 1
          ;;
        *)
          versions_arg="$arg"
          saw_versions="true"
          shift
          [ "${1:-}" = "--" ] && shift
          continue
          ;;
      esac
    fi
    command+=("$arg")
    shift
  done

  if [ -z "$versions_arg" ]; then
    _gos_fail usage "gos each requires a comma-separated version list."
    _gos_usage each
    return 1
  fi
  if [ "${#command[@]}" -eq 0 ]; then
    _gos_fail usage "gos each requires a command."
    _gos_usage each
    return 1
  fi

  _gos_require_versions_mode "gos each" "$GOS_VERSIONS_MODE_EXAMPLE" || return 1
  _gos_validate_versions_dir || return 1

  # Split literally, with no pathname expansion. Validate the whole list before
  # any install or child command, including empty entries and line breaks.
  local raw_version version skip_version rc failures=0 skipped=0 passed=0 total=0
  # Parallel result arrays kept as raw data (never pre-colored, since coloring
  # inside a command substitution always disables itself); the summary is
  # styled at top level below.
  local -a result_label=() result_ok=()
  local -a raw_versions=() requested=()
  case ",${versions_arg}," in
    *,,* | *$'\n'* | *$'\r'*)
      _gos_fail usage "gos each requires a nonempty comma-separated list of versions."
      return 1
      ;;
  esac
  IFS=',' read -r -a raw_versions <<<"$versions_arg"
  for raw_version in "${raw_versions[@]}"; do
    _gos_normalize_version version "$raw_version"
    _gos_validate_version "$version" || return 1
    requested+=("$version")
  done

  _gos_resolve_toolchain_policy each "$toolchain_arg"

  # Vet every install before the first command runs. Versions below the minimum
  # are never used.
  local -a usable=()
  for version in "${requested[@]}"; do
    # Check the minimum first, so a skipped minor never reads the feed, and again
    # once the minor resolves to a patch.
    if [ -n "$_gos_go_mod_min" ] && _gos_version_below_go_mod "$_gos_go_mod_min" "$version"; then
      continue
    fi
    # Resolve only minors with something installed; the rest have no tree to vet.
    if _gos_version_is_bare_minor "$version" \
      && _gos_newest_installed_patch "$version" true >/dev/null; then
      _gos_select_minor "$version" || return 1
      version="$_gos_selected_version"
    fi
    if [ -n "$_gos_go_mod_min" ] && _gos_version_below_go_mod "$_gos_go_mod_min" "$version"; then
      continue
    fi
    usable+=("$version")
  done
  _gos_check_versions_arch each ${usable[@]+"${usable[@]}"} || return 1

  for version in "${requested[@]}"; do
    total=$((total + 1))
    _gos_print_styled_value 36 '' "=== go${version} ==="
    # Check before installing, then again once a bare minor resolves to a patch.
    skip_version=""
    if [ -n "$_gos_go_mod_min" ] && _gos_version_below_go_mod "$_gos_go_mod_min" "$version"; then
      skip_version="$version"
    elif ! _gos_ensure_version_dir "$version"; then
      # The summary's exit status means "some version failed", whatever the
      # cause; do not let the install's classification override it.
      GOS_EXIT_CODE=""
      GOS_EXIT_CLASS=""
      failures=$((failures + 1))
      result_label+=("go${version}: could not install")
      result_ok+=("no")
      continue
    elif [ -n "$_gos_go_mod_min" ] && _gos_version_below_go_mod "$_gos_go_mod_min" "$_gos_ensured_version"; then
      skip_version="$_gos_ensured_version"
    fi
    if [ -n "$skip_version" ]; then
      if [ "$skip_version" != "$version" ]; then
        _gos_print_styled_value 33 '' "skipped: ${_gos_go_min_source} requires go${_gos_go_mod_min} (go${version} resolved to go${skip_version}; request go${_gos_go_mod_min} or newer)"
      else
        _gos_print_styled_value 33 '' "skipped: ${_gos_go_min_source} requires go${_gos_go_mod_min}"
      fi
      skipped=$((skipped + 1))
      result_label+=("go${skip_version} (skipped: ${_gos_go_min_source} requires go${_gos_go_mod_min})")
      result_ok+=("skip")
      continue
    fi
    # Run in a subshell so PATH/GOROOT/GOTOOLCHAIN changes never leak into the
    # next iteration, and capture the command's real exit code. `|| rc=$?` keeps
    # a non-zero command from tripping set -e and aborting the whole run.
    rc=0
    (
      _gos_exec_version_command "$_gos_ensured_dir" "${command[@]}"
    ) || rc=$?
    if [ "$rc" -eq 0 ]; then
      result_label+=("go${_gos_ensured_version}")
      result_ok+=("yes")
    else
      failures=$((failures + 1))
      result_label+=("go${_gos_ensured_version} (exit ${rc})")
      result_ok+=("no")
    fi
  done

  echo ""
  _gos_print_styled_value 36 '' "=== summary ==="
  local i
  for i in "${!result_label[@]}"; do
    case "${result_ok[$i]}" in
      yes) _gos_print_styled_value 32 '' "✓ ${result_label[$i]}" ;;
      skip) _gos_print_styled_value 33 '' "- ${result_label[$i]}" ;;
      *) _gos_print_styled_value 31 '' "✗ ${result_label[$i]}" ;;
    esac
  done
  if [ "$failures" -gt 0 ]; then
    if [ "$skipped" -gt 0 ]; then
      _gos_print_styled_value 31 '' "${failures}/${total} version(s) failed (${skipped} skipped)."
    else
      _gos_print_styled_value 31 '' "${failures}/${total} version(s) failed."
    fi
    return 1
  fi
  if [ "$skipped" -gt 0 ]; then
    passed=$((total - skipped))
    if [ "$passed" -eq 0 ]; then
      _gos_print_styled_value 33 '' "all ${total} version(s) skipped."
      return 1
    fi
    _gos_print_styled_value 32 '' "${passed}/${total} version(s) passed (${skipped} skipped)."
    return 0
  fi
  _gos_print_styled_value 32 '' "all ${total} version(s) passed."
}

cmd_bisect() {
  local good_arg="" bad_arg="" toolchain_arg="" include_pre="false" arg saw_cmd="false"
  local -a command=()

  while [ "$#" -gt 0 ]; do
    arg="$1"
    if [ "$saw_cmd" != "true" ]; then
      case "$arg" in
        --json)
          _gos_fail usage "gos bisect does not support --json."
          return 1
          ;;
        --good)
          if [ "$#" -lt 2 ] || [ -z "$2" ]; then
            _gos_fail usage "--good requires a Go version."
            _gos_usage bisect
            return 1
          fi
          good_arg="$2"
          shift 2
          continue
          ;;
        --bad)
          if [ "$#" -lt 2 ] || [ -z "$2" ]; then
            _gos_fail usage "--bad requires a Go version."
            _gos_usage bisect
            return 1
          fi
          bad_arg="$2"
          shift 2
          continue
          ;;
        --pre)
          include_pre="true"
          shift
          continue
          ;;
        --toolchain)
          _gos_validate_toolchain_arg bisect "${2:-}" || return 1
          toolchain_arg="$2"
          shift 2
          continue
          ;;
        --toolchain=*)
          _gos_validate_toolchain_arg bisect "${arg#--toolchain=}" || return 1
          toolchain_arg="${arg#--toolchain=}"
          shift
          continue
          ;;
        --)
          saw_cmd="true"
          shift
          continue
          ;;
        -*)
          _gos_fail usage "unknown option for gos bisect: ${arg}"
          _gos_usage bisect
          return 1
          ;;
        *)
          saw_cmd="true"
          ;;
      esac
    fi
    command+=("$arg")
    shift
  done

  if [ -z "$good_arg" ] || [ -z "$bad_arg" ]; then
    _gos_fail usage "gos bisect requires both --good <version> and --bad <version>."
    _gos_usage bisect
    return 1
  fi
  if [ "${#command[@]}" -eq 0 ]; then
    _gos_fail usage "gos bisect requires a command."
    _gos_usage bisect
    return 1
  fi

  _gos_require_versions_mode "gos bisect" "$GOS_VERSIONS_MODE_EXAMPLE" || return 1
  _gos_validate_versions_dir || return 1
  _gos_validate_feed_ttl || return 1

  local good bad
  _gos_normalize_version good "$good_arg"
  _gos_normalize_version bad "$bad_arg"
  _gos_validate_version "$good" || return 1
  _gos_validate_version "$bad" || return 1

  local json feed_vers
  if ! _gos_feed_json true true >/dev/null; then
    _gos_fail network "could not fetch the Go version list for bisect. Check your internet connection."
    return 1
  fi
  json=$(_gos_feed_json true true) || {
    _gos_fail network "could not fetch the Go version list for bisect. Check your internet connection."
    return 1
  }

  good=$(_gos_resolve_bare_minor "$good" "$include_pre") || return 1
  bad=$(_gos_resolve_bare_minor "$bad" "$include_pre") || return 1
  if [ -z "$good" ] || [ -z "$bad" ]; then
    _gos_error "could not resolve --good or --bad Go version."
    return 1
  fi

  if [ "$good" = "$bad" ]; then
    _gos_fail usage "--good (go${good}) and --bad (go${bad}) must be different versions."
    return 1
  fi
  if ! _gos_go_version_is_newer "$bad" "$good"; then
    _gos_fail usage "--good (go${good}) must be older than --bad (go${bad})."
    return 1
  fi

  # Verify both endpoints exist in the feed or locally before running commands.
  feed_vers=$(_gos_feed_versions "$json")
  local endpoint endpoint_dir
  for endpoint in "$good" "$bad"; do
    endpoint_dir=$(_gos_version_dir_for "$endpoint")
    if [ ! -x "${endpoint_dir}/bin/go" ] && ! grep -Fqx -- "$endpoint" <<<"$feed_vers"; then
      _gos_error "go${endpoint} was not found in the go.dev downloads feed or under ${GOS_VERSIONS_DIR}."
      echo "Run 'gos list' to see available versions." >&2
      return 1
    fi
  done

  local ver filter_regex='^[0-9]+\.[0-9]+(\.[0-9]+)?$'
  [ "$include_pre" != "true" ] || filter_regex='^[0-9]+\.[0-9]+(\.[0-9]+)?(rc[0-9]+|beta[0-9]+)?$'
  local -a candidates=()
  while IFS= read -r ver; do
    [ -n "$ver" ] || continue
    if [ "$ver" = "$good" ] || [ "$ver" = "$bad" ] \
      || { _gos_go_version_is_newer "$ver" "$good" && _gos_go_version_is_newer "$bad" "$ver"; }; then
      candidates+=("$ver")
    fi
  done < <({
    printf '%s\n%s\n' "$good" "$bad"
    printf '%s\n' "$feed_vers" | grep -E "$filter_regex" || true
  } | _gos_sort_versions | uniq)

  local count="${#candidates[@]}"
  if [ "$count" -lt 2 ]; then
    _gos_error "could not build a version range between go${good} and go${bad}."
    return 1
  fi

  _gos_resolve_toolchain_policy bisect "$toolchain_arg"

  echo "Bisecting ${count} Go versions from go${good} (good) to go${bad} (bad)..." >&2

  local low=0 high=$((count - 1)) mid rc probe_idx offset all_skipped="false"
  local -a skipped=()

  # Verify endpoints before searching so inverted or non-reproducing commands fail clearly.
  # An endpoint below the minimum cannot run.
  if [ -n "$_gos_go_mod_min" ] && _gos_version_below_go_mod "$_gos_go_mod_min" "${candidates[$low]}"; then
    _gos_print_styled_value 33 '' "[bisect] go${candidates[$low]} -> skip (${_gos_go_min_source} requires go${_gos_go_mod_min})" >&2
    _gos_error "expected --good version go${candidates[$low]} to pass, but it was skipped because ${_gos_go_min_source} requires go${_gos_go_mod_min} (raise --good to at least go${_gos_go_mod_min})."
    return 1
  fi
  # Go 1.20 and older ignore the minimum, so a runnable --good can still leave
  # later candidates below it.
  if [ -n "$_gos_go_mod_min" ] && _gos_version_below_go_mod "$_gos_go_mod_min" "${candidates[$high]}"; then
    _gos_print_styled_value 33 '' "[bisect] go${candidates[$high]} -> skip (${_gos_go_min_source} requires go${_gos_go_mod_min})" >&2
    _gos_error "expected --bad version go${candidates[$high]} to fail, but it was skipped because ${_gos_go_min_source} requires go${_gos_go_mod_min} (raise --bad to at least go${_gos_go_mod_min})."
    return 1
  fi
  # Check every version that can run up front: a refused midpoint would otherwise
  # count as skipped and blur the result.
  local -a usable=()
  for ver in "${candidates[@]}"; do
    if [ -n "$_gos_go_mod_min" ] && _gos_version_below_go_mod "$_gos_go_mod_min" "$ver"; then
      continue
    fi
    usable+=("$ver")
  done
  _gos_check_versions_arch bisect "${usable[@]}" || return 1

  _gos_ensure_version_dir "${candidates[$low]}" true || return 1
  rc=0
  (_gos_exec_version_command "$_gos_ensured_dir" "${command[@]}") || rc=$?
  if [ "$rc" -ge 126 ]; then
    _gos_error "bisect command aborted on --good version go${candidates[$low]} with exit ${rc}."
    return "$rc"
  fi
  if [ "$rc" -ne 0 ]; then
    _gos_error "expected --good version go${candidates[$low]} to pass (exit 0), got exit ${rc}."
    return 1
  fi
  _gos_print_styled_value 32 '' "[bisect] go${candidates[$low]} -> good" >&2

  _gos_ensure_version_dir "${candidates[$high]}" true || return 1
  rc=0
  (_gos_exec_version_command "$_gos_ensured_dir" "${command[@]}") || rc=$?
  if [ "$rc" -ge 126 ]; then
    _gos_error "bisect command aborted on --bad version go${candidates[$high]} with exit ${rc}."
    return "$rc"
  fi
  if [ "$rc" -eq 0 ] || [ "$rc" -eq 125 ]; then
    _gos_error "expected --bad version go${candidates[$high]} to fail (non-zero, not 125), got exit ${rc}."
    return 1
  fi
  _gos_print_styled_value 31 '' "[bisect] go${candidates[$high]} -> bad (exit ${rc})" >&2

  while [ $((high - low)) -gt 1 ]; do
    mid=$(((low + high) / 2))
    probe_idx=-1
    for ((offset = 0; offset < (high - low); offset++)); do
      if [ $((mid + offset)) -lt "$high" ] && [ -z "${skipped[$((mid + offset))]:-}" ]; then
        probe_idx=$((mid + offset))
        break
      fi
      if [ "$offset" -gt 0 ] && [ $((mid - offset)) -gt "$low" ] && [ -z "${skipped[$((mid - offset))]:-}" ]; then
        probe_idx=$((mid - offset))
        break
      fi
    done
    if [ "$probe_idx" -lt 0 ]; then
      all_skipped="true"
      break
    fi

    ver="${candidates[$probe_idx]}"
    if [ -n "$_gos_go_mod_min" ] && _gos_version_below_go_mod "$_gos_go_mod_min" "$ver"; then
      _gos_print_styled_value 33 '' "[bisect] go${ver} -> skip (${_gos_go_min_source} requires go${_gos_go_mod_min})" >&2
      skipped[probe_idx]=1
      continue
    fi
    if ! _gos_ensure_version_dir "$ver" true; then
      # Treat an unavailable midpoint (e.g. missing archive for this platform) as skipped.
      GOS_EXIT_CODE=""
      GOS_EXIT_CLASS=""
      _gos_print_styled_value 33 '' "[bisect] go${ver} -> skip (install unavailable)" >&2
      skipped[probe_idx]=1
      continue
    fi
    rc=0
    (_gos_exec_version_command "$_gos_ensured_dir" "${command[@]}") || rc=$?
    if [ "$rc" -ge 126 ]; then
      _gos_error "bisect command aborted on go${ver} with exit ${rc}."
      return "$rc"
    elif [ "$rc" -eq 0 ]; then
      _gos_print_styled_value 32 '' "[bisect] go${ver} -> good" >&2
      low="$probe_idx"
    elif [ "$rc" -eq 125 ]; then
      _gos_print_styled_value 33 '' "[bisect] go${ver} -> skip (exit 125)" >&2
      skipped[probe_idx]=1
    else
      _gos_print_styled_value 31 '' "[bisect] go${ver} -> bad (exit ${rc})" >&2
      high="$probe_idx"
    fi
  done

  if [ "$all_skipped" = "true" ]; then
    echo "Could not isolate a single first bad version; remaining candidates were skipped:" >&2
    local idx
    for ((idx = low + 1; idx <= high; idx++)); do
      echo "  go${candidates[$idx]}" >&2
    done
    return 1
  fi

  echo "First bad Go version: go${candidates[$high]} (last good: go${candidates[$low]})"
}

cmd___project_version() {
  local start_dir="${1:-$PWD}" resolved version

  if [ "$#" -gt 1 ]; then
    _gos_fail usage "unexpected argument for gos __project-version: ${2}"
    echo "Usage: gos __project-version [path]" >&2
    return 1
  fi

  resolved=$(_gos_resolve_project_version "$start_dir" 2>/dev/null) || return 0
  version="${resolved%%|*}"
  version="${version#go}"
  _gos_validate_version "$version" >/dev/null 2>&1 || return 0
  # A bare X.Y (the common go.mod form) names a minor, not a directory: the
  # shell hook builds go<version>/bin from this output, so print the installed
  # match, offline. With none, the minor is unchanged and the hook hints.
  version=$(_gos_resolve_installed_version "$version")
  printf '%s\n' "$version"
}

cmd_current() {
  local current support_status="unknown" supported_json="null"
  _gos_set_json_from_args "$@" || return 1
  current=$(_gos_current)
  if _gos_json_enabled; then
    if [ "$current" = "none" ]; then
      printf '{"found":false,"version":null,"current":null,"supported":null}\n'
    else
      support_status=$(_gos_version_support "$current")
      supported_json=$(_gos_support_json_value "$support_status")
      printf '{"found":true,"version":'
      _gos_json_string "$current"
      printf ',"current":'
      _gos_json_string "go${current}"
      printf ',"supported":%s}\n' "$supported_json"
    fi
    return 0
  fi

  if [ "$current" = "none" ]; then
    echo "No Go installation found."
  else
    echo "go${current}"
  fi
}

# Bare version numbers of locally installed Go versions, one per line.
_gos_installed_versions() {
  local entry base version installed_go

  if _gos_versions_mode; then
    [ -d "$GOS_VERSIONS_DIR" ] || return 0
    for entry in "$GOS_VERSIONS_DIR"/go*/; do
      entry="${entry%/}"
      [ -x "${entry}/bin/go" ] || continue
      base="${entry##*/}"
      version="${base#go}"
      _gos_version_syntax_is_valid "$version" || continue
      printf '%s\n' "$version"
    done
    return 0
  fi

  installed_go="${GOS_INSTALL_DIR}/bin/go"
  if [ -x "$installed_go" ]; then
    version=$(_gos_go_version_of "$installed_go") || version=""
    [ -n "$version" ] && printf '%s\n' "$version"
  fi
  return 0
}

# Print the installed stable release a bare X.Y selects: X.Y itself (a real
# release up to Go 1.20), else its newest patch. With include_pre, an rc or
# beta is used when no stable release of that minor is installed.
_gos_newest_installed_patch() {
  local LC_ALL=C version="$1" include_pre="${2:-false}" matches newest
  local minor_re='^[0-9]+\.[0-9]+$'
  # The version becomes a pattern, so accept only digits.
  [[ "$version" =~ $minor_re ]] || return 1
  matches=$(
    _gos_installed_versions \
      | grep -E "^${version//./\\.}(\.[0-9]+)?(rc[0-9]+|beta[0-9]+)?$" \
      | _gos_sort_versions
  ) || return 1
  case $'\n'"$matches"$'\n' in
    *$'\n'"$version"$'\n'*)
      printf '%s\n' "$version"
      return 0
      ;;
  esac
  newest=$(printf '%s\n' "$matches" | grep -Ev 'rc|beta' | tail -n 1) || newest=""
  if [ -z "$newest" ] && [ "$include_pre" = "true" ]; then
    newest="${matches##*$'\n'}"
  fi
  [ -n "$newest" ] || return 1
  printf '%s\n' "$newest"
}

# Print the installed match of a bare X.Y. Any other version, or one with no
# match, is printed unchanged.
_gos_resolve_installed_version() {
  local version="$1"
  if ! _gos_version_is_bare_minor "$version" || ! _gos_newest_installed_patch "$version" true; then
    printf '%s\n' "$version"
  fi
}

# Only for uninstall: several matches are an error, because a guess would
# delete something. To select a version, use _gos_newest_installed_patch.
_gos_resolve_installed_bare_minor() {
  local version="$1" installed match_count=0 resolved=""

  while IFS= read -r installed; do
    [ -n "$installed" ] || continue
    case "$installed" in
      "$version" | "$version".*)
        resolved="$installed"
        match_count=$((match_count + 1))
        ;;
    esac
  done < <(_gos_installed_versions)
  if [ "$match_count" -eq 1 ]; then
    printf '%s\n' "$resolved"
    return 0
  fi
  if [ "$match_count" -gt 1 ]; then
    _gos_error "'${version}' matches multiple installed Go versions; re-run with an exact version:"
    while IFS= read -r installed; do
      [ -n "$installed" ] || continue
      case "$installed" in "$version" | "$version".*) echo "  go${installed}" >&2 ;; esac
    done < <(_gos_installed_versions)
    return 2
  fi
  return 1
}

cmd___versions() {
  local include_remote_cached="false" arg json versions

  for arg in "$@"; do
    case "$arg" in
      --remote-cached) include_remote_cached="true" ;;
      *)
        _gos_fail usage "unknown option for gos __versions: ${arg}"
        echo "Usage: gos __versions [--remote-cached]" >&2
        return 1
        ;;
    esac
  done

  # Remote suggestions collapse to the newest release per minor so tab
  # completion offers a screenful, not the full 300-entry history. Installed
  # versions always pass through unfiltered: whatever is on disk must stay
  # completable for uninstall/run even when a newer patch exists remotely.
  versions=$(
    {
      _gos_installed_versions
      if [ "$include_remote_cached" = "true" ] && json=$(_gos_cached_feed_json true 2>/dev/null); then
        _gos_feed_versions "$json" | _gos_sort_versions | _gos_newest_per_minor
      fi
    } | _gos_sort_versions | uniq
  )
  [ -n "$versions" ] && printf '%s\n' "$versions"
  return 0
}

# Keep only the newest entry per X.Y minor from an ascending semantically
# sorted version list. Tolerates a "go" prefix and preserves the minors'
# ascending order, so it can filter both bare and display-ready lists.
_gos_newest_per_minor() {
  awk '
    {
      v = $0
      sub(/^go/, "", v)
      if (match(v, /^[0-9]+\.[0-9]+/)) {
        key = substr(v, 1, RLENGTH)
      } else {
        key = v
      }
      if (!(key in newest)) order[++minors] = key
      newest[key] = $0
    }
    END {
      for (i = 1; i <= minors; i++) print newest[order[i]]
    }
  '
}

# Keep the stable versions of the older supported minor and later. Like
# _gos_version_support, this counts a minor newer than the feed as supported.
_gos_filter_supported_versions() {
  awk -F. -v older="${1#*|}" '
    BEGIN { split(older, min, ".") }
    /^go[0-9]+[.][0-9]+([.][0-9]+)?$/ {
      major = substr($1, 3) - min[1]
      if (major > 0 || (major == 0 && $2 >= min[2] + 0)) print
    }
  '
}

cmd_list() {
  local versions installed="false" minor_only="false" supported="false"
  local supported_minors current arg
  for arg in "$@"; do
    case "$arg" in
      --json) GOS_OUTPUT_JSON=1 ;;
      --installed) installed="true" ;;
      --minor) minor_only="true" ;;
      --supported) supported="true" ;;
      *)
        _gos_fail usage "unknown option for gos list: ${arg}"
        _gos_usage list
        return 1
        ;;
    esac
  done

  if [ "$installed" = "true" ]; then
    versions=$(_gos_installed_versions | _gos_sort_versions | sed 's/^/go/')
    if [ "$supported" = "true" ]; then
      # From 0.0 up, the filter keeps every stable version.
      _gos_resolve_supported_minors "$(printf '%s\n' "$versions" | _gos_filter_supported_versions 0.0 | tail -n 1)" || return 1
      versions=$(printf '%s\n' "$versions" | _gos_filter_supported_versions "$_GOS_SUPPORTED_MINORS")
    fi
    if [ "$minor_only" = "true" ]; then
      versions=$(printf '%s\n' "$versions" | _gos_newest_per_minor)
    fi
    if _gos_json_enabled; then
      current=$(_gos_current)
      printf '{"installed":'
      printf '%s\n' "$versions" | _gos_json_array_from_lines
      printf ',"active":'
      if [ "$current" = "none" ]; then
        printf 'null'
      else
        _gos_json_string "go${current}"
      fi
      printf '}\n'
    elif [ -z "$versions" ]; then
      if [ "$supported" = "true" ]; then
        echo "No supported Go versions installed."
      else
        echo "No Go versions installed."
      fi
    elif _gos_color_enabled; then
      # Interactive-only marker: piped output keeps the bare one-per-line
      # contract that scripts already parse.
      current=$(_gos_current)
      while IFS= read -r arg; do
        if [ "$arg" = "go${current}" ]; then
          _gos_print_styled_value 32 '' "$arg" ' (active)'
        else
          printf '%s\n' "$arg"
        fi
      done <<EOF
$versions
EOF
    else
      printf '%s\n' "$versions"
    fi
    return 0
  fi

  _gos_validate_feed_ttl || return 1

  # Classify fetch failures in the parent, before JSON command substitutions
  # or filtering pipelines. Their children reuse this memoized feed.
  if ! _gos_json_enabled; then echo "Fetching available Go versions..."; fi
  if ! _gos_feed_json true true >/dev/null; then
    _gos_fail network "could not fetch the Go version list. Check your internet connection."
    return 1
  fi

  if [ "$supported" = "true" ]; then
    supported_minors=$(_gos_supported_minors_from_json "$GOS_FEED_JSON_ALL") || {
      _gos_fail network "could not determine supported Go versions from the go.dev feed."
      return 1
    }
  fi

  versions=$(_gos_list_versions) || return 1
  if [ "$supported" = "true" ]; then
    versions=$(printf '%s\n' "$versions" | _gos_filter_supported_versions "$supported_minors")
  fi
  if [ "$minor_only" = "true" ]; then
    versions=$(printf '%s\n' "$versions" | _gos_newest_per_minor)
  fi

  if _gos_json_enabled; then
    printf '{"versions":'
    printf '%s\n' "$versions" | _gos_json_array_from_lines
    printf '}\n'
  elif [ -n "$versions" ]; then
    printf '%s\n' "$versions"
  fi
}

cmd_platforms() {
  local version="" arg platforms include_all="false"
  for arg in "$@"; do
    case "$arg" in
      --json) GOS_OUTPUT_JSON=1 ;;
      -*)
        _gos_fail usage "unknown option for gos platforms: ${arg}"
        _gos_usage platforms
        return 1
        ;;
      *)
        if [ -n "$version" ]; then
          _gos_fail usage "unexpected argument for gos platforms: ${arg}"
          _gos_usage platforms
          return 1
        fi
        _gos_normalize_version version "$arg"
        ;;
    esac
  done

  _gos_validate_feed_ttl || return 1

  if [ -z "$version" ]; then
    # Warm the default feed in the parent shell so the lookup below reuses it.
    if _gos_feed_json false true >/dev/null; then
      version=$(_gos_latest_from_json "$GOS_FEED_JSON_DEFAULT") || version=""
    fi
    if [ -z "$version" ]; then
      _gos_fail network "could not fetch latest version. Check your internet connection."
      return 1
    fi
  fi

  _gos_validate_version "$version" || return 1

  # A fresh full cache answers without the network when there is no default one.
  if [ -z "$GOS_FEED_JSON_DEFAULT" ] \
    && ! _gos_feed_cache_fresh "$(_gos_feed_cache_path false)" \
    && _gos_feed_cache_fresh "$(_gos_feed_cache_path true)"; then
    include_all="true"
  fi
  # The small default feed first, then include=all when it has no archives for
  # the version. Fetched in the parent shell so classified failures survive.
  while :; do
    if ! _gos_feed_json "$include_all" true >/dev/null; then
      _gos_fail network "could not fetch the Go downloads feed. Check your internet connection."
      return 1
    fi
    platforms=$(_gos_platforms_for_version "$version" "$include_all") || platforms=""
    if [ -n "$platforms" ] || [ "$include_all" = "true" ]; then
      break
    fi
    include_all="true"
  done

  if [ -z "$platforms" ]; then
    # A body with no releases cannot say that the version is missing.
    if [ -z "$(_gos_feed_versions "$GOS_FEED_JSON_ALL" 2>/dev/null)" ]; then
      _gos_fail network "could not read the Go downloads feed. Check your internet connection."
      return 1
    fi
    _gos_error "no supported platforms found for go${version}."
    return 1
  fi

  if _gos_json_enabled; then
    printf '{"version":'
    _gos_json_string "go${version}"
    printf ',"platforms":'
    printf '%s\n' "$platforms" | _gos_json_array_from_lines
    printf '}\n'
    return 0
  fi

  echo "Supported platforms for go${version}:"
  printf '%s\n' "$platforms"
}

cmd_which() {
  local version="" arg go_path managed="false" version_dir

  for arg in "$@"; do
    case "$arg" in
      --json) GOS_OUTPUT_JSON=1 ;;
      -*)
        _gos_fail usage "unknown option for gos which: ${arg}"
        _gos_usage which
        return 1
        ;;
      *)
        if [ -z "$version" ]; then
          _gos_normalize_version version "$arg"
        else
          _gos_fail usage "unexpected argument for gos which: ${arg}"
          _gos_usage which
          return 1
        fi
        ;;
    esac
  done

  if [ -n "$version" ]; then
    _gos_validate_version "$version" || return 1
    _gos_require_versions_mode "gos which <version>" || return 1
    _gos_validate_versions_dir || return 1
    version=$(_gos_resolve_installed_version "$version")
    version_dir=$(_gos_version_dir_for "$version")
    go_path="${version_dir}/bin/go"
    if [ ! -x "$go_path" ]; then
      _gos_error "go${version} is not installed under ${GOS_VERSIONS_DIR}."
      return 1
    fi
    managed="true"
  else
    if ! go_path=$(_gos_active_go_path); then
      _gos_error "no go binary found on PATH."
      return 1
    fi
    if _gos_path_is_managed "$go_path"; then
      managed="true"
    fi
  fi

  if _gos_json_enabled; then
    printf '{"path":'
    _gos_json_string "$go_path"
    printf ',"managed":%s,"install_dir":' "$managed"
    _gos_json_string "$GOS_INSTALL_DIR"
    if [ -n "$version" ]; then
      printf ',"version":'
      _gos_json_string "go${version}"
    fi
    printf '}\n'
    return 0
  fi

  printf '%s\n' "$go_path"
}

# Re-verify an installed Go tree against the official release: obtain the
# archive for that version through the same trust path as an install (cache
# or download, checksum from the go.dev feed), extract it to a temp dir, and
# compare every file the archive ships with the installed copy. Files the
# install has gained since (build caches, editor droppings) are ignored; a
# modified or missing shipped file is a verification failure (exit 4).
cmd_verify() {
  local version="" arg target_dir installed tmp_dir stage_dir staged_go_dir
  local checked=0 modified_count=0 missing_count=0 modified="" missing="" rel
  local modified_json="" missing_json=""

  for arg in "$@"; do
    case "$arg" in
      --json) GOS_OUTPUT_JSON=1 ;;
      -*)
        _gos_fail usage "unknown option for gos verify: ${arg}"
        _gos_usage verify
        return 1
        ;;
      *)
        if [ -z "$version" ]; then
          _gos_normalize_version version "$arg"
        else
          _gos_fail usage "unexpected argument for gos verify: ${arg}"
          _gos_usage verify
          return 1
        fi
        ;;
    esac
  done
  # Progress lines belong to the human report; a JSON consumer gets one document.
  if _gos_json_enabled; then
    GOS_PROGRESS_FD=2
  fi

  if [ -n "$version" ]; then
    _gos_validate_version "$version" || return 1
    version=$(_gos_resolve_installed_version "$version")
    if _gos_versions_mode; then
      _gos_validate_versions_dir || return 1
      target_dir=$(_gos_version_dir_for "$version")
      if [ ! -x "${target_dir}/bin/go" ]; then
        _gos_error "go${version} is not installed under ${GOS_VERSIONS_DIR}."
        echo "Run 'gos list --installed' to see the installed versions." >&2
        return 1
      fi
    else
      target_dir="$GOS_INSTALL_DIR"
      installed=$(_gos_go_version_of "${target_dir}/bin/go" 2>/dev/null) || installed=""
      if [ "$installed" != "$version" ]; then
        _gos_error "go${version} is not the managed Go at ${GOS_INSTALL_DIR} (found go${installed:-none})."
        echo "Set GOS_VERSIONS_DIR to keep several versions and verify any of them." >&2
        return 1
      fi
    fi
  else
    target_dir="$GOS_INSTALL_DIR"
    if [ ! -x "${target_dir}/bin/go" ]; then
      _gos_error "no managed Go installation at ${GOS_INSTALL_DIR}."
      echo "Run 'gos latest' or 'gos install <version>' first." >&2
      return 1
    fi
    version=$(_gos_go_version_of "${target_dir}/bin/go" 2>/dev/null) || version=""
    if [ -z "$version" ]; then
      _gos_error "could not read the Go version reported by ${target_dir}/bin/go."
      return 1
    fi
  fi

  # Compare against the arch the tree was installed for, whatever the host or
  # GOS_ARCH says. The tree is not trusted yet, so do not run its go to ask.
  local installed_arch repair_env=""
  if installed_arch=$(_gos_tree_arch "$target_dir"); then
    [ "$installed_arch" = "$(_gos_arch)" ] || repair_env="GOS_ARCH=${installed_arch} "
    local GOS_ARCH="$installed_arch"
  fi

  _gos_progress "Verifying go${version} at ${target_dir}..."
  _gos_make_work_dir || {
    _gos_error "failed to create temp directory."
    return 1
  }
  tmp_dir="$GOS_TMP_DIR"
  stage_dir="${tmp_dir}/stage"
  staged_go_dir="${stage_dir}/go"

  _gos_obtain_archive "$version" true "$tmp_dir" true || return 1
  if [ -z "$_gos_obtained_sha" ]; then
    _gos_fail verification "no official checksum is available for ${_gos_obtained_pkg}, so go${version} cannot be verified."
    echo "Install jq or python3 so the go.dev downloads feed can be parsed." >&2
    return 1
  fi

  _gos_progress "Extracting..."
  if ! mkdir -p "$stage_dir" || ! _gos_extract_archive "$_gos_obtained_ext" "$_gos_obtained_archive" "$stage_dir"; then
    _gos_discard_completed_partial
    [ -n "$GOS_EXIT_CODE" ] || _gos_error "extraction failed."
    return 1
  fi
  _gos_discard_completed_partial
  if [ ! -d "$staged_go_dir" ]; then
    _gos_error "the archive ${_gos_obtained_pkg} does not contain a go/ directory."
    return 1
  fi

  _gos_progress "Comparing files..."
  # Check the producer separately: a heredoc substitution hides find failures.
  if ! (cd "$staged_go_dir" && find . -type f -print0) >"${tmp_dir}/files" || [ ! -s "${tmp_dir}/files" ]; then
    _gos_fail verification "could not enumerate the official archive files."
    return 1
  fi
  # Existence and symlink tests stay builtin; the byte comparison hashes both
  # trees in bulk (one hasher process per xargs batch) instead of one cmp per
  # file, which is what keeps 15k files under a minute on Git Bash for Windows.
  local hash_tool existing_count=0 stage_hash target_hash hash_pattern
  if ! hash_tool=$(_gos_sha256_tool); then
    _gos_fail verification "no SHA256 tool is available to compare files."
    return 1
  fi
  exec 4>"${tmp_dir}/existing"
  while IFS= read -r -d '' rel; do
    rel="${rel#./}"
    [ -n "$rel" ] || continue
    checked=$((checked + 1))
    if [ ! -f "${target_dir}/${rel}" ]; then
      missing="${missing}${rel}"$'\n'
      missing_json="${missing_json}${missing_json:+,}$(_gos_json_string "$rel")"
      missing_count=$((missing_count + 1))
    elif [ -L "${target_dir}/${rel}" ]; then
      # The archive ships a regular file; a symlink in its place is a change.
      modified="${modified}${rel}"$'\n'
      modified_json="${modified_json}${modified_json:+,}$(_gos_json_string "$rel")"
      modified_count=$((modified_count + 1))
    else
      case "$rel" in
        *$'\n'*)
          # Hashers disagree on how to print such names (GNU escapes them,
          # BSD does not), so hash these few through stdin, one at a time.
          # shellcheck disable=SC2086
          stage_hash=$($hash_tool <"${staged_go_dir}/${rel}" | awk '{ print $1 }') || stage_hash=""
          # shellcheck disable=SC2086
          target_hash=$($hash_tool <"${target_dir}/${rel}" | awk '{ print $1 }') || target_hash=""
          hash_pattern='^[0-9a-fA-F]{64}$'
          if ! [[ "$stage_hash" =~ $hash_pattern ]] || ! [[ "$target_hash" =~ $hash_pattern ]]; then
            _gos_fail verification "could not hash a file with a newline in its name."
            return 1
          fi
          if [ "$stage_hash" != "$target_hash" ]; then
            modified="${modified}${rel}"$'\n'
            modified_json="${modified_json}${modified_json:+,}$(_gos_json_string "$rel")"
            modified_count=$((modified_count + 1))
          fi
          ;;
        *)
          printf './%s\0' "$rel" >&4
          existing_count=$((existing_count + 1))
          ;;
      esac
    fi
  done <"${tmp_dir}/files"
  exec 4>&-
  if [ "$existing_count" -gt 0 ]; then
    # shellcheck disable=SC2086 # hash_tool is a command plus its flags
    if ! (cd "$staged_go_dir" && xargs -0 $hash_tool <"${tmp_dir}/existing" | awk '{ sub(/^\\/, "", $1); if (length($1) != 64 || $1 !~ /^[0-9a-fA-F]+$/) exit 1; print tolower($1) }') >"${tmp_dir}/stage-hashes" \
      || [ "$(grep -c . "${tmp_dir}/stage-hashes")" -ne "$existing_count" ]; then
      _gos_fail verification "could not hash every file of the official go${version} archive."
      return 1
    fi
    # shellcheck disable=SC2086
    if ! (cd "$target_dir" && xargs -0 $hash_tool <"${tmp_dir}/existing" | awk '{ sub(/^\\/, "", $1); if (length($1) != 64 || $1 !~ /^[0-9a-fA-F]+$/) exit 1; print tolower($1) }') >"${tmp_dir}/target-hashes" \
      || [ "$(grep -c . "${tmp_dir}/target-hashes")" -ne "$existing_count" ]; then
      _gos_fail verification "could not hash every file of go${version} at ${target_dir}."
      return 1
    fi
    # Pair each NUL-separated name with its hash line by position: names may
    # contain newlines (the hashers escape those into one line per file).
    exec 5<"${tmp_dir}/stage-hashes" 6<"${tmp_dir}/target-hashes"
    while IFS= read -r -d '' rel; do
      rel="${rel#./}"
      IFS= read -r stage_hash <&5 || stage_hash=""
      IFS= read -r target_hash <&6 || target_hash=""
      if [ -z "$stage_hash" ] || [ "$stage_hash" != "$target_hash" ]; then
        modified="${modified}${rel}"$'\n'
        modified_json="${modified_json}${modified_json:+,}$(_gos_json_string "$rel")"
        modified_count=$((modified_count + 1))
      fi
    done <"${tmp_dir}/existing"
    exec 5<&- 6<&-
  fi
  local sumdb_status="skipped" sumdb_error=""
  if [ "${GOS_VERIFY:-}" = "sumdb" ]; then
    # Skip the rest of pkg/ in an installed tree, where build caches may appear.
    if _gos_verify_sumdb "$version" "$(_gos_os)" "$_gos_obtained_arch" "$target_dir" "${tmp_dir}/sumdb" "bin src lib pkg/tool" true; then
      sumdb_status="verified"
    else
      sumdb_status="failed"
      sumdb_error="${_GOS_SUMDB_ERROR:-sumdb verification failed for go${version}.}"
    fi
  fi

  rm -rf "$tmp_dir"
  GOS_TMP_DIR=""

  local ok="true"
  if [ "$modified_count" -ne 0 ] || [ "$missing_count" -ne 0 ] || [ "$sumdb_status" = "failed" ]; then
    ok="false"
  fi

  if _gos_json_enabled; then
    printf '{"version":'
    _gos_json_string "go${version}"
    printf ',"install_dir":'
    _gos_json_string "$target_dir"
    printf ',"archive":{"filename":'
    _gos_json_string "$_gos_obtained_pkg"
    printf ',"sha256":'
    _gos_json_string "$_gos_obtained_sha"
    printf ',"source":'
    _gos_json_string "$_gos_obtained_sha_source"
    printf '},"files":{"checked":%s,"modified":' "$checked"
    printf '[%s]' "$modified_json"
    printf ',"missing":'
    printf '[%s]' "$missing_json"
    printf '},"sumdb":'
    _gos_json_string "$sumdb_status"
    if [ "$sumdb_status" = "verified" ]; then
      printf ',"sumdb_signature":'
      _gos_json_string "$_GOS_SUMDB_SIGNATURE"
    fi
    if [ -n "$sumdb_error" ]; then
      printf ',"sumdb_error":'
      _gos_json_string "$sumdb_error"
    fi
    printf ',"ok":%s}\n' "$ok"
    GOS_JSON_REPORT_EMITTED=1
    if [ "$ok" != "true" ]; then
      GOS_EXIT_CODE="$GOS_EXIT_VERIFICATION"
      GOS_EXIT_CLASS="verification"
      return 1
    fi
    return 0
  fi

  printf '%s files checked, %s modified, %s missing (archive %s, sha256 from %s).\n' \
    "$checked" "$modified_count" "$missing_count" "$_gos_obtained_pkg" "$_gos_obtained_sha_source"
  if [ "$sumdb_status" = "verified" ]; then
    printf 'sumdb: verified.\n'
    if [ "$_GOS_SUMDB_SIGNATURE" = "verified" ]; then
      printf 'sumdb signature: verified.\n'
    else
      printf 'sumdb signature: not checked (no usable python3).\n'
    fi
  elif [ "$sumdb_status" = "failed" ]; then
    printf 'sumdb: FAILED.\n'
  fi
  if [ "$ok" = "true" ]; then
    if _gos_fd_color_enabled 1; then
      printf '%s %s\n' "$(_gos_color_text 32 '✓')" "$(_gos_color_text 32 "go${version} at ${target_dir} matches the official release.")"
    else
      printf 'go%s at %s matches the official release.\n' "$version" "$target_dir"
    fi
    return 0
  fi
  [ -z "$modified" ] || printf '%s\n' "$modified" | sed '/^$/d; s/^/  modified: /'
  [ -z "$missing" ] || printf '%s\n' "$missing" | sed '/^$/d; s/^/  missing:  /'
  if [ "$modified_count" -ne 0 ] || [ "$missing_count" -ne 0 ]; then
    if [ "$sumdb_status" = "failed" ]; then
      _gos_fail verification "go${version} at ${target_dir} differs from the official release (${modified_count} modified, ${missing_count} missing); ${sumdb_error}"
    else
      _gos_fail verification "go${version} at ${target_dir} differs from the official release (${modified_count} modified, ${missing_count} missing)."
    fi
    echo "Reinstall from the matching official archive: ${repair_env}gos install ${version} --from-file <archive> --sha256 <official-digest>." >&2
  else
    _gos_fail verification "$sumdb_error"
  fi
  return 1
}

# URL of an asset published with a specific gos release tag.
_gos_release_asset_url() {
  local tag="$1" asset="$2"
  printf '%s/download/%s/%s\n' "${GOS_RELEASE_BASE_URL%/latest/download}" "$tag" "$asset"
}

# Verify a gos script's release attestation pinned to GOS_RELEASE_SIGNER_WORKFLOW.
# Populates _GOS_ATTESTATION_STATE (verified|unavailable|failed) and _GOS_ATTESTATION_DETAIL.
_gos_verify_release_attestation() {
  local target_file="$1" gh_output="" gh_diag=""

  _GOS_ATTESTATION_STATE="unavailable"
  _GOS_ATTESTATION_DETAIL=""

  if ! command -v gh &>/dev/null; then
    return 0
  fi

  if gh_output=$(GH_HOST=github.com gh attestation verify --repo "$GOS_RELEASE_REPO" --signer-workflow "$GOS_RELEASE_SIGNER_WORKFLOW" --deny-self-hosted-runners -- "$target_file" </dev/null 2>&1); then
    _GOS_ATTESTATION_STATE="verified"
    return 0
  fi

  gh_output=$(printf '%s\n' "$gh_output" | tr -d '\r') || gh_output=""
  _GOS_ATTESTATION_DETAIL=$(printf '%s\n' "$gh_output" | sed '/^$/d' | tail -1) || _GOS_ATTESTATION_DETAIL=""
  gh_diag=$(printf '%s\n' "$gh_output" | LC_ALL=C tr '[:upper:]' '[:lower:]') || gh_diag=""

  # Failure markers win; only known gh, auth, and network errors count as
  # unavailable, so any other output fails closed. A gh that cannot set up its
  # Sigstore verifier prints the same error for a tampered file.
  case "$gh_diag" in
    *"verifying with issuer"* | *"http 404"* | *"no attestations"* | *"verification failed"* | *"certificate identity"* | \
      *"sigstore verifier"*)
      _GOS_ATTESTATION_STATE="failed"
      ;;
    *'unknown command "attestation"'* | *'unknown command "verify" for "gh attestation"'* | *"unknown flag: --"* | \
      *"gh auth login"* | *"http 401"* | \
      *"error connecting to"* | *"proxyconnect"* | *"dial tcp"* | *"no such host"* | *"connection reset"* | \
      *"i/o timeout"* | *"context deadline exceeded"* | *"client.timeout"* | *"tls: "* | *"x509: "* | \
      *"read tcp"* | *'": eof'* | *'": unexpected eof'* | \
      *"http 5"[0-9][0-9]* | *"rate limit exceeded"*)
      _GOS_ATTESTATION_STATE="unavailable"
      ;;
    *)
      _GOS_ATTESTATION_STATE="failed"
      ;;
  esac
  return 0
}

_gh_lacks_trust_root() {
  [ "$_GOS_ATTESTATION_STATE" = "failed" ] || return 1
  case "$_GOS_ATTESTATION_DETAIL" in
    *"igstore verifier"* | *"trusted root"* | *"verifier is not available"*) return 0 ;;
    *) return 1 ;;
  esac
}

_gh_trust_root_hint() {
  echo "gh could not load Sigstore's trust root, so it checked nothing. Update gh, or allow access to tuf-repo-cdn.sigstore.dev and tuf-repo.github.com, then retry." >&2
}

# gh may not see the download, as when a sandbox gives it a /tmp of its own.
_gh_download_hint() {
  local who=""
  if _gh_lacks_trust_root; then
    _gh_trust_root_hint
  elif [[ "$_GOS_ATTESTATION_DETAIL" == *"open local artifact"* ]]; then
    ! _gos_is_root || who=" and only root can change"
    echo "gh cannot open the downloaded file. Set TMPDIR to a directory gh can open${who}, then retry." >&2
  fi
}

# Root must not write to the user's HOME, and without HOME gh writes to the shared
# temp and current directories. Others fall back if their own cache fails.
_gos_verify_release_attestation_isolating() {
  local file="$1" cache_dir="$2" uid isolate=0 trust_root_detail=""
  uid=$(id -u 2>/dev/null) || uid="${EUID:-}"
  if [ "$uid" = "0" ] || [ -z "${HOME:-}" ]; then isolate=1; fi
  if [ "$isolate" = "0" ]; then
    _gos_verify_release_attestation "$file"
    _gh_lacks_trust_root || return 0
    trust_root_detail="$_GOS_ATTESTATION_DETAIL"
  fi
  XDG_CACHE_HOME="$cache_dir" XDG_STATE_HOME="$cache_dir" \
    _gos_verify_release_attestation "$file"
  # A retry that could not check must not soften the trust-root failure.
  if [ -n "$trust_root_detail" ] && [ "$_GOS_ATTESTATION_STATE" = "unavailable" ]; then
    _GOS_ATTESTATION_STATE="failed"
    _GOS_ATTESTATION_DETAIL="$trust_root_detail"
  fi
}

# Verify the running script against the checksums published with its own
# release, and, when the GitHub CLI can do it, against the release's build
# attestation pinned to the release workflow. A checksum mismatch or a failed
# attestation exits 4; an unavailable gh downgrades to "unavailable" unless
# GOS_REQUIRE_ATTESTATION=1 is set.
cmd_self_verify() {
  local arg script_path tmp_dir checksums release_url expected_candidates expected_count expected actual
  local checksum_state attestation="unavailable" attestation_detail="" ok="true"

  for arg in "$@"; do
    case "$arg" in
      --json) GOS_OUTPUT_JSON=1 ;;
      *)
        _gos_fail usage "unexpected argument for gos self-verify: ${arg}"
        _gos_usage self-verify
        return 1
        ;;
    esac
  done

  script_path=$(_gos_self_path) || {
    _gos_error "could not resolve the path of the running gos script."
    return 1
  }
  actual=$(_gos_sha256 "$script_path") || actual=""
  if [ -z "$actual" ]; then
    _gos_fail verification "no SHA256 tool is available to hash ${script_path}."
    echo "Install sha256sum or shasum." >&2
    return 1
  fi

  _gos_make_work_dir || {
    _gos_error "failed to create temp directory."
    return 1
  }
  tmp_dir="$GOS_TMP_DIR"
  checksums="${tmp_dir}/checksums.txt"
  release_url=$(_gos_release_asset_url "v${GOS_VERSION}" checksums.txt)
  _gos_json_enabled || echo "Fetching the checksums of gos v${GOS_VERSION}..."
  if ! command -v curl &>/dev/null && command -v wget &>/dev/null && ! _gos_wget_supports_strict_tls; then
    _gos_error "wget on PATH lacks --https-only/--secure-protocol (BusyBox wget?). Install curl or GNU wget."
    return 1
  fi
  if ! _gos_download "$release_url" "$checksums" 2>/dev/null; then
    _gos_fail network "could not download the checksums of gos v${GOS_VERSION} from ${release_url}."
    echo "A git checkout or an unreleased build has no release to compare against." >&2
    return 1
  fi
  expected_candidates=$(awk '{ f=$2; sub(/^\*/, "", f); if (f == "gos.sh") print $1 }' "$checksums")
  expected_count=$(printf '%s\n' "$expected_candidates" | grep -c . || true)
  if [ "$expected_count" -ne 1 ] \
    || ! LC_ALL=C grep -qE '^[0-9a-fA-F]{64}$' <<<"$expected_candidates"; then
    _gos_fail verification "checksums.txt of gos v${GOS_VERSION} must contain exactly one valid SHA256 entry for gos.sh."
    return 1
  fi
  expected=$(printf '%s' "$expected_candidates" | tr '[:upper:]' '[:lower:]')

  if [ "$actual" = "$expected" ]; then
    checksum_state="match"
  else
    checksum_state="mismatch"
    ok="false"
  fi

  # Provenance: only meaningful once the bytes are the released ones.
  if [ "$checksum_state" = "match" ]; then
    _gos_verify_release_attestation_isolating "$script_path" "${tmp_dir}/gh"
    attestation="$_GOS_ATTESTATION_STATE"
    attestation_detail="$_GOS_ATTESTATION_DETAIL"
    if [ "$attestation" = "failed" ]; then
      ok="false"
      ! _gh_lacks_trust_root || _gh_trust_root_hint
    elif [ "$attestation" = "unavailable" ] && _gos_require_attestation; then
      ok="false"
    fi
  fi
  rm -rf "$tmp_dir"
  GOS_TMP_DIR=""

  if _gos_json_enabled; then
    printf '{"version":'
    _gos_json_string "$GOS_VERSION"
    printf ',"path":'
    _gos_json_string "$script_path"
    printf ',"sha256":'
    _gos_json_string "$actual"
    printf ',"expected_sha256":'
    _gos_json_string "$expected"
    printf ',"checksum":'
    _gos_json_string "$checksum_state"
    printf ',"attestation":'
    _gos_json_string "$attestation"
    printf ',"attestation_detail":'
    _gos_json_string "$attestation_detail"
    printf ',"ok":%s}\n' "$ok"
    GOS_JSON_REPORT_EMITTED=1
    if [ "$ok" != "true" ]; then
      GOS_EXIT_CODE="$GOS_EXIT_VERIFICATION"
      GOS_EXIT_CLASS="verification"
      return 1
    fi
    return 0
  fi

  printf 'gos v%s at %s\n' "$GOS_VERSION" "$script_path"
  if [ "$checksum_state" = "match" ]; then
    printf 'Checksum:    matches release v%s (%s)\n' "$GOS_VERSION" "$actual"
  else
    printf 'Checksum:    MISMATCH (expected %s, got %s)\n' "$expected" "$actual"
  fi
  case "$attestation" in
    verified) printf 'Attestation: verified by gh attestation (%s)\n' "$GOS_RELEASE_SIGNER_WORKFLOW" ;;
    failed) printf 'Attestation: FAILED (%s)\n' "$attestation_detail" ;;
    *)
      if [ "$checksum_state" != "match" ]; then
        printf 'Attestation: not checked (checksum mismatch)\n'
      elif command -v gh &>/dev/null; then
        printf 'Attestation: not checked (%s)\n' "${attestation_detail:-gh could not verify}"
      else
        printf 'Attestation: not checked (install the GitHub CLI and run: gh attestation verify %s --repo %s --signer-workflow %s)\n' "$script_path" "$GOS_RELEASE_REPO" "$GOS_RELEASE_SIGNER_WORKFLOW"
      fi
      ;;
  esac
  if [ "$ok" = "true" ]; then
    if _gos_fd_color_enabled 1; then
      printf '%s %s\n' "$(_gos_color_text 32 '✓')" "$(_gos_color_text 32 "gos v${GOS_VERSION} is the released script.")"
    else
      printf 'gos v%s is the released script.\n' "$GOS_VERSION"
    fi
    return 0
  fi
  if [ "$checksum_state" != "match" ]; then
    _gos_fail verification "the running gos does not match release v${GOS_VERSION}."
    echo "A git checkout or a locally edited script differs on purpose; otherwise reinstall gos the way you installed it (the installer or your package manager)." >&2
  elif [ "$attestation" = "unavailable" ] && _gos_require_attestation; then
    _gos_fail verification "GOS_REQUIRE_ATTESTATION=1 but the build attestation of gos v${GOS_VERSION} is unavailable."
  else
    _gos_fail verification "the build attestation of gos v${GOS_VERSION} could not be verified."
  fi
  return 1
}

# The project line of status and bare gos when no version can be used.
_gos_print_unusable_project() {
  local label="$1" status="$2" resolved="$3"
  case "$status" in
    2) _gos_print_styled_value 33 "$label" 'unreadable' " (no Go version could be read from ${resolved})" ;;
    3) _gos_print_styled_value 33 "$label" 'invalid' " ('${resolved%%$'\n'*}' in ${resolved#*$'\n'} is not a version gos accepts)" ;;
    *) printf '%snone found from %s upward\n' "$label" "$(_gos_printable "$PWD")" ;;
  esac
}

cmd_status() {
  local active go_path source layout layout_target resolved project_status=0 project_version project_source project_resolved
  local project_matches="null" rollback_available="false" rollback_version="" rollback_state rollback_target stats cache_count cache_bytes
  local orphan orphaned_backups=0 orphaned_staging=0 covered_staging=0 lock_dir lock_raw lock_rest lock_pid="" lock_host="" lock_state="none"
  local versions_lock_dir="" versions_lock_raw versions_lock_rest versions_lock_pid="" versions_lock_host="" versions_lock_state="none"
  local supported_minors="" active_support="unknown" active_supported_json="null" project_support="unknown"
  local support_newest="" support_older="" active_minor="" project_minor=""
  local auto_paused="false"

  _gos_set_json_from_args "$@" || return 1
  [ "${GOS_AUTO_SWITCH:-}" != "0" ] || auto_paused="true"

  active=$(_gos_current)
  go_path=$(_gos_active_go_path 2>/dev/null) || go_path=""
  source="none"
  if [ -n "$go_path" ]; then
    if _gos_path_is_managed "$go_path"; then
      source="managed"
    else
      source="path"
    fi
  fi

  if _gos_versions_mode; then
    layout="side-by-side"
  else
    layout="flat"
  fi
  layout_target=""
  if [ -L "$GOS_INSTALL_DIR" ]; then
    layout_target=$(readlink "$GOS_INSTALL_DIR" 2>/dev/null || true)
    if ! _gos_versions_mode; then
      layout="symlink"
    fi
  fi

  resolved=$(_gos_resolve_project_version "$PWD" 2>/dev/null) || project_status=$?
  project_version=""
  project_source=""
  project_resolved=""
  if [ "$project_status" -eq 0 ]; then
    project_version="${resolved%%|*}"
    project_source="${resolved#*|*|}"
    project_version="${project_version#go}"
    # A bare X.Y in go.mod is satisfied by any installed X.Y.Z; resolve it the
    # way the shell hook does so "go 1.24" with go1.24.3 active reads as a
    # match instead of a difference.
    project_resolved=$(_gos_resolve_installed_version "$project_version")
    [ "$project_resolved" != "$project_version" ] || project_resolved=""
    if [ "$active" = "$project_version" ] || { [ -n "$project_resolved" ] && [ "$active" = "$project_resolved" ]; }; then
      project_matches="true"
    else
      project_matches="false"
    fi
  fi

  rollback_state=$(_gos_rollback_state)
  rollback_target="${rollback_state##*|}"
  rollback_version="${rollback_state#*|}"
  rollback_version="${rollback_version%%|*}"
  rollback_state="${rollback_state%%|*}"
  # A slot without a runnable go still reports as available, just without a
  # version; a dangling link is not available (gos rollback would refuse it).
  [ "$rollback_state" = "ok" ] && rollback_available="true"
  # Crash residue and the mutation lock are exactly the state a user needs
  # visible when something feels off; both checks stay offline.
  while IFS= read -r -d '' orphan; do
    orphaned_backups=$((orphaned_backups + 1))
  done < <(_gos_orphaned_backups)
  while IFS= read -r -d '' orphan; do
    case "$orphan" in
      'orphaned|'*) orphaned_staging=$((orphaned_staging + 1)) ;;
      *) covered_staging=$((covered_staging + 1)) ;;
    esac
  done < <(_gos_staging_dirs)
  lock_dir=$(_gos_lock_dir)
  lock_raw=$(_gos_lock_state "$lock_dir")
  lock_state="${lock_raw%%|*}"
  lock_rest="${lock_raw#*|}"
  lock_pid="${lock_rest%%|*}"
  lock_host="${lock_rest#*|}"
  if _gos_versions_dir_is_valid; then
    versions_lock_dir=$(_gos_versions_lock_dir)
    versions_lock_raw=$(_gos_lock_state "$versions_lock_dir")
    versions_lock_state="${versions_lock_raw%%|*}"
    versions_lock_rest="${versions_lock_raw#*|}"
    versions_lock_pid="${versions_lock_rest%%|*}"
    versions_lock_host="${versions_lock_rest#*|}"
  fi

  stats=$(_gos_cache_archive_stats)
  cache_count="${stats%%|*}"
  cache_bytes="${stats#*|}"

  if [ "$active" != "none" ] || [ -n "$project_version" ]; then
    supported_minors=$(_gos_supported_minors) || supported_minors=""
    if [ -n "$supported_minors" ]; then
      support_newest="${supported_minors%%|*}"
      support_older="${supported_minors#*|}"
      support_older="${support_older%|stale}"
    fi
    if [ "$active" != "none" ]; then
      active_support=$(_gos_version_support "$active" "$supported_minors")
      active_supported_json=$(_gos_support_json_value "$active_support")
    fi
    if [ -n "$project_version" ]; then
      project_support=$(_gos_version_support "$project_version" "$supported_minors")
    fi
  fi

  if _gos_json_enabled; then
    printf '{"active":'
    if [ "$active" = "none" ]; then
      printf 'null'
    else
      _gos_json_string "go${active}"
    fi
    printf ',"supported":%s' "$active_supported_json"
    printf ',"source":'
    _gos_json_string "$source"
    printf ',"go_path":'
    if [ -n "$go_path" ]; then _gos_json_string "$go_path"; else printf 'null'; fi
    printf ',"install_dir":'
    _gos_json_string "$GOS_INSTALL_DIR"
    printf ',"layout":'
    _gos_json_string "$layout"
    printf ',"layout_target":'
    if [ -n "$layout_target" ]; then _gos_json_string "$layout_target"; else printf 'null'; fi
    printf ',"project":'
    if [ -n "$project_version" ]; then
      printf '{"version":'
      _gos_json_string "go${project_version}"
      printf ',"source":'
      _gos_json_string "$project_source"
      printf ',"resolved":'
      if [ -n "$project_resolved" ]; then _gos_json_string "go${project_resolved}"; else printf 'null'; fi
      printf ',"matches_active":%s}' "$project_matches"
    else
      printf 'null'
    fi
    printf ',"rollback_available":%s,"rollback_version":' "$rollback_available"
    if [ -n "$rollback_version" ]; then
      _gos_json_string "go${rollback_version}"
    else
      printf 'null'
    fi
    printf ',"rollback_state":'
    _gos_json_string "$rollback_state"
    printf ',"cache":{"dir":'
    _gos_json_string "$GOS_CACHE_DIR"
    printf ',"archives":%s,"bytes":%s},"orphaned_backups":%s,"lock":' "$cache_count" "$cache_bytes" "$orphaned_backups"
    _gos_json_lock "$lock_state" "$lock_pid"
    printf ',"versions_lock":'
    _gos_json_lock "$versions_lock_state" "$versions_lock_pid"
    printf ',"orphaned_staging":%s,"auto_switch_paused":%s,"gos_version":' "$orphaned_staging" "$auto_paused"
    _gos_json_string "$GOS_VERSION"
    printf '}\n'
    return 0
  fi

  if [ "$active" = "none" ]; then
    _gos_print_styled_value 33 'Active:       ' 'none'
  else
    _gos_print_styled_value 32 'Active:       ' "go${active}"
  fi
  if [ "$active_support" = "unsupported" ]; then
    active_minor=$(_gos_version_minor_line "$active")
    if [ "$project_support" = "unsupported" ]; then
      project_minor=$(_gos_version_minor_line "$project_version")
    fi
    if [ -n "$project_minor" ] && [ "$project_minor" != "$active_minor" ]; then
      _gos_print_styled_value 33 'Support:      ' 'unsupported' " (Go ${active_minor} and project Go ${project_minor} no longer receive security patches; supported: ${support_newest}, ${support_older})"
    else
      _gos_print_styled_value 33 'Support:      ' 'unsupported' " (Go ${active_minor} no longer receives security patches; supported: ${support_newest}, ${support_older})"
    fi
  elif [ "$project_support" = "unsupported" ]; then
    project_minor=$(_gos_version_minor_line "$project_version")
    _gos_print_styled_value 33 'Support:      ' 'project unsupported' " (project Go ${project_minor} no longer receives security patches; supported: ${support_newest}, ${support_older})"
  fi
  if [ -n "$go_path" ]; then
    printf 'Go path:      %s (%s)\n' "$(_gos_printable "$go_path")" "$source"
  else
    printf 'Go path:      not found on PATH\n'
  fi
  printf 'Install dir:  %s\n' "$(_gos_printable "$GOS_INSTALL_DIR")"
  if [ -n "$layout_target" ]; then
    printf 'Layout:       %s -> %s\n' "$layout" "$(_gos_printable "$layout_target")"
  else
    printf 'Layout:       %s\n' "$layout"
  fi
  if [ -n "$project_version" ]; then
    if [ "$project_matches" = "true" ] && [ -n "$project_resolved" ]; then
      _gos_print_styled_value 32 'Project:      ' "go${project_version}" " (${project_source}, satisfied by active go${project_resolved})"
    elif [ "$project_matches" = "true" ]; then
      _gos_print_styled_value 32 'Project:      ' "go${project_version}" " (${project_source}, matches active)"
    elif [ -n "$project_resolved" ]; then
      _gos_print_styled_value 33 'Project:      ' "go${project_version}" " (${project_source}, resolves to installed go${project_resolved}, differs from active)"
    else
      _gos_print_styled_value 33 'Project:      ' "go${project_version}" " (${project_source}, differs from active)"
    fi
  else
    _gos_print_unusable_project 'Project:      ' "$project_status" "$resolved"
  fi
  if [ "$auto_paused" = "true" ]; then
    _gos_print_styled_value 33 'Auto-switch:  ' 'paused' ' (GOS_AUTO_SWITCH=0)'
  fi
  if [ "$rollback_available" = "true" ] && [ -n "$rollback_version" ]; then
    printf 'Rollback:     available (go%s)\n' "$rollback_version"
  elif [ "$rollback_available" = "true" ]; then
    printf 'Rollback:     available\n'
  elif [ "$rollback_state" = "broken" ]; then
    _gos_print_styled_value 33 'Rollback:     ' 'broken link' " -> ${rollback_target} (its version was uninstalled; clear with: gos prune --rollback)"
  else
    printf 'Rollback:     unavailable\n'
  fi
  if [ "$orphaned_backups" -gt 0 ]; then
    _gos_print_styled_value 33 'Residue:      ' "${orphaned_backups} orphaned backup(s)" ' (clean with: gos prune --rollback)'
  fi
  if [ "$orphaned_staging" -gt 0 ]; then
    _gos_print_styled_value 33 'Residue:      ' "${orphaned_staging} orphaned staging dir(s)" ' (clean with: gos prune --rollback, which also removes the rollback copy)'
  fi
  if [ "$covered_staging" -gt 0 ]; then
    printf 'Staging:      %s dir(s) kept by a gos lock (in use, or left by a killed install)\n' "$covered_staging"
  fi
  if [ "$lock_state" = "held" ]; then
    printf 'Lock:         held by PID %s\n' "${lock_pid:-unknown}"
  elif [ "$lock_state" = "unknown" ]; then
    _gos_print_styled_value 33 'Lock:         ' 'unknown' " (host ${lock_host:-unknown}, PID ${lock_pid:-unknown}; verify on that host before removing)"
  elif [ "$lock_state" = "unreadable" ]; then
    _gos_print_styled_value 33 'Lock:         ' 'unreadable' " (cannot read ${lock_dir}; check permissions or inspect with sudo)"
  elif [ "$lock_state" = "stale" ]; then
    _gos_print_styled_value 33 'Lock:         ' 'stale' " (remove with: rm -rf \"${lock_dir}\")"
  fi
  if [ "$versions_lock_state" = "held" ]; then
    printf 'Versions lock: held by PID %s\n' "${versions_lock_pid:-unknown}"
  elif [ "$versions_lock_state" = "unknown" ]; then
    _gos_print_styled_value 33 'Versions lock: ' 'unknown' " (host ${versions_lock_host:-unknown}, PID ${versions_lock_pid:-unknown}; verify on that host before removing)"
  elif [ "$versions_lock_state" = "unreadable" ]; then
    _gos_print_styled_value 33 'Versions lock: ' 'unreadable' " (cannot read ${versions_lock_dir}; check permissions or inspect with sudo)"
  elif [ "$versions_lock_state" = "stale" ]; then
    _gos_print_styled_value 33 'Versions lock: ' 'stale' " (remove with: rm -rf \"${versions_lock_dir}\")"
  fi
  printf 'Cache:        %s archive(s), %s in %s\n' "$cache_count" "$(_gos_format_bytes "$cache_bytes")" "$(_gos_printable "$GOS_CACHE_DIR")"
  printf 'gos:          v%s\n' "$GOS_VERSION"
}

cmd_use() {
  local target="" start_dir="" print_only="false" resolved project_status=0 version directive="" source arg

  for arg in "$@"; do
    case "$arg" in
      --print) print_only="true" ;;
      --json) GOS_OUTPUT_JSON=1 ;;
      -*)
        _gos_fail usage "unknown option for gos use: ${arg}"
        _gos_usage use
        return 1
        ;;
      *)
        if [ -n "$target" ]; then
          _gos_fail usage "unexpected argument for gos use: ${arg}"
          _gos_usage use
          return 1
        fi
        target="$arg"
        ;;
    esac
  done

  # A non-directory argument matching a Go version or "latest" switches
  # directly; --print only resolves project manifests and rejects versions.
  if [ -n "$target" ] && [ ! -d "$target" ]; then
    local requested_ver="" resolved_local=""
    _gos_normalize_version requested_ver "$target"
    if [ "$target" = "latest" ] || _gos_version_syntax_is_valid "$requested_ver"; then
      if [ "$print_only" = "true" ]; then
        _gos_fail usage "gos use --print resolves a project directory, not an explicit version."
        _gos_usage use
        return 1
      fi
      if [ "$target" = "latest" ]; then
        cmd_latest
        return
      fi
      if _gos_versions_mode && _gos_version_is_bare_minor "$requested_ver"; then
        if resolved_local=$(_gos_newest_installed_patch "$requested_ver"); then
          _gos_validate_platform_policy || return 1
          _gos_acquire_lock || return 1
          _gos_install_exact "$resolved_local"
          return
        fi
      fi
      cmd_install "$requested_ver"
      return
    fi
    # A rejected pre-release such as 1.22.1-rc.1 is a bad version, not a path.
    if _gos_version_looks_like_prerelease "$requested_ver"; then
      _gos_validate_version "$requested_ver" || return 1
    fi
  fi

  start_dir="${target:-$PWD}"
  # --print only resolves; a read-only query must not take (or be blocked
  # by) the mutation lock, so the lock is taken here, after parsing.
  if [ "$print_only" != "true" ]; then
    _gos_acquire_lock || return 1
  fi

  resolved=$(_gos_resolve_project_version "$start_dir") || project_status=$?
  case "$project_status" in
    0) ;;
    2)
      _gos_error "$(_gos_unread_manifest_message "$resolved")."
      return 1
      ;;
    3)
      _gos_validate_version "${resolved%%$'\n'*}" "${resolved#*$'\n'}"
      return 1
      ;;
    *)
      _gos_error "no .go-version, .tool-versions, go.work, or go.mod found from ${start_dir} upward."
      return 1
      ;;
  esac

  version="${resolved%%|*}"
  source="${resolved#*|*|}"
  directive="${resolved#*|}"
  directive="${directive%%|*}"
  version="${version#go}"

  _gos_validate_version "$version" || return 1

  # --print resolves without installing — "what Go does this project want?"
  # for scripts and CI. Bare go<version> on stdout keeps it composable.
  if [ "$print_only" = "true" ]; then
    if _gos_json_enabled; then
      printf '{"version":'
      _gos_json_string "go${version}"
      printf ',"source":'
      _gos_json_string "$source"
      printf ',"directive":'
      if [ -n "$directive" ]; then
        _gos_json_string "$directive"
      else
        printf 'null'
      fi
      printf '}\n'
    else
      printf 'go%s\n' "$version"
    fi
    return 0
  fi

  _gos_progress "Using Go ${version} from ${source}"
  cmd_install "$version"
}

cmd_pin() {
  local version="${1:-}"
  if [ "$#" -gt 1 ]; then
    _gos_fail usage "unexpected argument for gos pin: ${2}"
    _gos_usage pin "e.g. gos pin 1.24.0"
    return 1
  fi

  # Without an argument, pin whatever Go is active — the "make this project
  # use what I am using right now" gesture.
  if [ -z "$version" ]; then
    version=$(_gos_current)
    if [ "$version" = "none" ]; then
      _gos_error "no version given and no active Go found to pin."
      _gos_usage pin "e.g. gos pin 1.24.0"
      return 1
    fi
    echo "Pinning the active Go ${version}."
  fi

  _gos_normalize_version version "$version"
  _gos_validate_version "$version" || return 1
  printf '%s\n' "$version" >.go-version
  echo "Pinned Go ${version} in .go-version"
}

cmd_rollback() {
  local dry_run="false" arg rollback_dir rollback_version current

  for arg in "$@"; do
    case "$arg" in
      --dry-run) dry_run="true" ;;
      --json) GOS_OUTPUT_JSON=1 ;;
      *)
        _gos_fail usage "unexpected argument for gos rollback: ${arg}"
        _gos_usage rollback
        return 1
        ;;
    esac
  done

  if [ "$dry_run" = "true" ] && _gos_json_enabled; then
    _gos_fail usage "gos rollback --dry-run does not support --json; inspect the rollback slot with: gos status --json"
    return 1
  fi

  if [ "$dry_run" != "true" ]; then
    _gos_acquire_lock || return 1
    _gos_activate_rollback
    return
  fi

  # Preview the same swap the real run performs: the rollback becomes active
  # and the active install takes its place, so both directions are reported.
  rollback_dir=$(_gos_rollback_dir)
  _gos_require_rollback_slot || return 1

  rollback_version=$(_gos_rollback_state)
  rollback_version="${rollback_version#*|}"
  rollback_version="${rollback_version%%|*}"
  if [ -n "$rollback_version" ]; then
    echo "Would roll back to go${rollback_version} from ${rollback_dir}."
  else
    echo "Would roll back to the installation at ${rollback_dir}."
  fi
  _gos_warn_tree_ownership "$rollback_dir"

  current=""
  if [ -x "${GOS_INSTALL_DIR}/bin/go" ]; then
    current=$(_gos_go_version_of "${GOS_INSTALL_DIR}/bin/go") || current=""
  fi
  if [ -n "$current" ]; then
    echo "The active go${current} would become the new rollback."
  fi
}

# Past-tense verb for a real run, "Would ..." for a dry run, so previews and
# real runs describe the same actions. Usage: _gos_action_verb <dry_run> <done> <would>
_gos_action_verb() {
  if [ "$1" = "true" ]; then printf '%s\n' "$3"; else printf '%s\n' "$2"; fi
}

# Remove every installed side-by-side version except the active and rollback
# targets. Explicit single-version removal warns before disarming rollback.
_gos_uninstall_inactive() {
  local dry_run="$1" installed version_dir rollback_dir removed=0 size removed_kib=0
  local removal_verb
  removal_verb=$(_gos_action_verb "$dry_run" "Uninstalled" "Would uninstall")

  rollback_dir=$(_gos_rollback_dir)
  while IFS= read -r installed <&3; do
    [ -n "$installed" ] || continue
    version_dir=$(_gos_version_dir_for "$installed")
    [ -d "$version_dir" ] || continue
    if [ "$GOS_INSTALL_DIR" -ef "$version_dir" ]; then
      continue
    fi
    if [ -e "$rollback_dir" ] && [ "$rollback_dir" -ef "$version_dir" ]; then
      echo "Keeping go${installed}: the rollback points at it (remove it explicitly with: gos uninstall ${installed})."
      continue
    fi
    size=$(du -sk "$version_dir" 2>/dev/null | cut -f1) || size=0
    [ -n "$size" ] || size=0
    if [ "$dry_run" != "true" ]; then
      _gos_sudo_for "$version_dir" rm -rf "$version_dir" || return 1
    fi
    removed=$((removed + 1))
    removed_kib=$((removed_kib + size))
    echo "${removal_verb} go${installed} from ${version_dir}."
  done 3< <(_gos_installed_versions)

  if [ "$removed" -eq 0 ]; then
    echo "No inactive Go versions to remove under ${GOS_VERSIONS_DIR}."
  else
    echo "${removal_verb} ${removed} inactive version(s) ($(_gos_format_bytes $((removed_kib * 1024))))."
  fi
}

cmd_uninstall() {
  local version="" inactive="false" dry_run="false" version_dir rollback_dir arg

  for arg in "$@"; do
    case "$arg" in
      --inactive) inactive="true" ;;
      --dry-run) dry_run="true" ;;
      -*)
        _gos_fail usage "unknown option for gos uninstall: ${arg}"
        _gos_usage uninstall
        return 1
        ;;
      *)
        if [ -n "$version" ]; then
          _gos_fail usage "unexpected argument for gos uninstall: ${arg}"
          _gos_usage uninstall
          return 1
        fi
        version="$arg"
        ;;
    esac
  done

  if [ "$inactive" = "true" ] && [ -n "$version" ]; then
    _gos_fail usage "--inactive removes every inactive version and cannot be combined with one."
    return 1
  fi
  if [ -z "$version" ] && [ "$inactive" != "true" ]; then
    _gos_fail usage "gos uninstall requires a version or --inactive."
    _gos_usage uninstall "e.g. gos uninstall 1.24.0"
    return 1
  fi

  _gos_require_versions_mode "gos uninstall" "In the classic layout there is only one install; replace it with gos install/latest." || return 1
  _gos_validate_versions_dir || return 1
  # A dry run mutates nothing and must not take (or be blocked by) the lock.
  if [ "$dry_run" != "true" ]; then
    { _gos_acquire_lock && _gos_acquire_versions_lock; } || return 1
  fi

  if [ "$inactive" = "true" ]; then
    _gos_uninstall_inactive "$dry_run"
    return
  fi

  _gos_normalize_version version "$version"
  _gos_validate_version "$version" || return 1

  # A bare X.Y resolves to the matching installed patch release, mirroring
  # `gos install 1.21` (which installs the newest 1.21.x): resolve against
  # what is actually installed so uninstall stays network-free.
  if _gos_version_is_bare_minor "$version"; then
    local resolved
    set +e
    resolved=$(_gos_resolve_installed_bare_minor "$version")
    case "$?" in
      0)
        set -e
        version="$resolved"
        ;;
      1) set -e ;;
      *)
        # Ambiguous: the helper already listed the candidates on stderr.
        set -e
        return 1
        ;;
    esac
  fi

  version_dir=$(_gos_version_dir_for "$version")
  if [ ! -d "$version_dir" ]; then
    _gos_error "go${version} is not installed under ${GOS_VERSIONS_DIR}."
    return 1
  fi

  # Compare by device+inode (-ef), not by readlink string: a differently spelled
  # but filesystem-equivalent path (case-insensitive FS, symlinked component)
  # would otherwise bypass the guard and delete the live Go.
  if [ "$GOS_INSTALL_DIR" -ef "$version_dir" ]; then
    _gos_error "go${version} is the active version. Switch to another version first."
    return 1
  fi

  rollback_dir=$(_gos_rollback_dir)
  if [ -e "$rollback_dir" ] && [ "$rollback_dir" -ef "$version_dir" ]; then
    _gos_warning "the rollback link points at go${version}; gos rollback will not work until the next install."
  fi

  if [ "$dry_run" = "true" ]; then
    echo "Would uninstall go${version} from ${version_dir}."
    return 0
  fi

  _gos_sudo_for "$version_dir" rm -rf "$version_dir" || return 1
  echo "Uninstalled go${version} from ${version_dir}."
}

# Single-quote a value so it is inert when the caller runs it through eval.
# Wrapping in single quotes neutralizes every shell metacharacter; an embedded
# single quote is closed, escaped, and reopened ('\''). This is what keeps
# `eval "$(gos env)"` safe when GOS_INSTALL_DIR contains shell metacharacters.
_gos_shquote_posix() {
  local s=${1//\'/\'\\\'\'}
  printf "'%s'" "$s"
}

# Single-quote a value for `gos env --fish | source`. Inside fish single quotes
# only backslash and the single quote itself are special.
_gos_shquote_fish() {
  local s=$1
  s=${s//\\/\\\\}
  s=${s//\'/\\\'}
  printf "'%s'" "$s"
}

_gos_env_auto_posix() {
  cat <<'GOS_ENV_AUTO_POSIX'
__gos_auto_unswitch() {
  local gos_p
  # Strip only the leftmost (hook-injected) GOS_AUTO_BIN entry so PATH edits
  # made inside a project (venv, nvm, direnv, custom exports) are preserved.
  if [ -n "${GOS_AUTO_BIN:-}" ]; then
    gos_p=":${PATH:-}:"
    case "$gos_p" in
      *":${GOS_AUTO_BIN}:"*)
        gos_p="${gos_p%%":${GOS_AUTO_BIN}:"*}:${gos_p#*":${GOS_AUTO_BIN}:"}"
        ;;
    esac
    gos_p="${gos_p#:}"
    PATH="${gos_p%:}"
    export PATH
    unset GOS_AUTO_BIN
  fi
}

__gos_auto_switch_run() {
  # Paused: drop the injected entry once, and forget PWD so resuming switches again.
  if [ "${GOS_AUTO_SWITCH:-}" = "0" ]; then
    __gos_auto_unswitch
    unset GOS_AUTO_PWD
    GOS_AUTO_STATE="paused"
    export GOS_AUTO_STATE
    return 0
  fi

  local gos_versions_dir=""
  if [ "${GOS_VERSIONS_DIR+x}" = "x" ]; then
    gos_versions_dir="$GOS_VERSIONS_DIR"
  elif [ -n "${GOS_HOME:-}" ]; then
    case "$GOS_HOME" in
      [A-Za-z]:\\* | [A-Za-z]:/* | \\\\*) ;;
      *)
        case "${OSTYPE:-}" in
          msys* | mingw* | cygwin*) ;;
          *) gos_versions_dir="${GOS_HOME%/}/versions" ;;
        esac
        ;;
    esac
  fi
  [ -n "$gos_versions_dir" ] || return 0
  if [ -n "${ZSH_VERSION:-}" ]; then
    setopt local_options nonomatch
  fi

  # Pure-shell snapshot of GOWORK, go.work, and the nearest manifest so an
  # unchanged prompt avoids spawning gos, while `gos pin`, an editor save, a
  # Git branch switch, or changing GOWORK still invalidates the cached PATH.
  local gos_version gos_bin gos_key gos_manifest="" gos_manifest_line gos_trimmed
  local gos_dir="$PWD" gos_candidate gos_installed="$gos_versions_dir"
  local gos_has_pin gos_pin_found
  local gos_gowork="" gos_gowork_file="" gos_gowork_is_auto=false gos_wdir gos_decl
  # Only an exported GOWORK reaches gos and go; the fork runs only when it is set.
  if [ -n "${GOWORK+x}" ]; then
    gos_decl=$(declare -p GOWORK 2>/dev/null)
    case "${gos_decl%% GOWORK=*}" in
      export | *-*x*) gos_gowork="$GOWORK" ;;
    esac
  fi
  gos_manifest="GOWORK=${gos_gowork}"$'\n'
  case "$gos_gowork" in
    off) ;;
    "" | auto)
      gos_wdir="$PWD"
      while :; do
        gos_candidate="${gos_wdir%/}/go.work"
        if [ -f "$gos_candidate" ]; then
          gos_gowork_file="$gos_candidate"
          gos_gowork_is_auto=true
          break
        fi
        [ "$gos_wdir" = "/" ] && break
        gos_wdir="${gos_wdir%/*}"
        [ -n "$gos_wdir" ] || gos_wdir="/"
      done
      ;;
    /* | [A-Za-z]:/* | [A-Za-z]:\\* | \\\\*)
      if [ -f "$gos_gowork" ] && [ -r "$gos_gowork" ]; then
        gos_gowork_file="$gos_gowork"
      fi
      ;;
  esac
  if [ -n "$gos_gowork_file" ]; then
    gos_manifest+="gowork:${gos_gowork_file}"$'\n'
    if {
      while IFS= read -r gos_manifest_line || [ -n "$gos_manifest_line" ]; do
        case "$gos_manifest_line" in
          go[[:space:]]* | toolchain[[:space:]]* | [[:space:]]*go[[:space:]]* | [[:space:]]*toolchain[[:space:]]*)
            gos_trimmed="${gos_manifest_line#"${gos_manifest_line%%[![:space:]]*}"}"
            case "$gos_trimmed" in
              go[[:space:]]* | toolchain[[:space:]]*)
                gos_manifest+="${gos_trimmed}"$'\n'
                ;;
            esac
            ;;
        esac
      done <"$gos_gowork_file"
    } 2>/dev/null; then
      :
    else
      gos_manifest+="unreadable:${gos_gowork_file}"$'\n'
    fi
  fi

  while :; do
    gos_pin_found=false
    for gos_candidate in "${gos_dir%/}/.go-version" "${gos_dir%/}/.tool-versions"; do
      if [ -f "$gos_candidate" ]; then
        gos_manifest+="${gos_candidate}"$'\n'
        gos_has_pin=true
        case "${gos_candidate##*/}" in
          .tool-versions) gos_has_pin=false ;;
        esac
        if {
          while IFS= read -r gos_manifest_line || [ -n "$gos_manifest_line" ]; do
            gos_manifest+="${gos_manifest_line}"$'\n'
            if [ "$gos_has_pin" = false ]; then
              case "${gos_manifest_line#"${gos_manifest_line%%[![:space:]]*}"}" in
                go | golang | go[[:space:]]* | golang[[:space:]]*) gos_has_pin=true ;;
              esac
            fi
          done <"$gos_candidate"
        } 2>/dev/null; then
          gos_pin_found="$gos_has_pin"
        else
          gos_manifest+="unreadable:${gos_candidate}"
          gos_pin_found=true
        fi
        [ "$gos_pin_found" = false ] || break
      fi
    done
    # Under an explicit GOWORK an ancestor pin counts only when a go.mod exists
    # at or above it, so keep walking until that go.mod is in the key.
    if [ "$gos_pin_found" = true ]; then
      if [ -z "$gos_gowork_file" ] || [ "$gos_gowork_is_auto" = true ] || [ "$gos_dir" = "$PWD" ]; then
        break
      fi
    fi
    gos_candidate="${gos_dir%/}/go.mod"
    if [ -f "$gos_candidate" ]; then
      gos_manifest+="${gos_candidate}"$'\n'
      if {
        while IFS= read -r gos_manifest_line || [ -n "$gos_manifest_line" ]; do
          # Only go/toolchain directives affect the selected version; skip
          # large require blocks so prompts stay fast in big modules.
          case "$gos_manifest_line" in
            go[[:space:]]* | toolchain[[:space:]]* | [[:space:]]*go[[:space:]]* | [[:space:]]*toolchain[[:space:]]*)
              gos_trimmed="${gos_manifest_line#"${gos_manifest_line%%[![:space:]]*}"}"
              case "$gos_trimmed" in
                go[[:space:]]* | toolchain[[:space:]]*) gos_manifest+="${gos_trimmed}"$'\n' ;;
              esac
              ;;
          esac
        done <"$gos_candidate"
      } 2>/dev/null; then
        :
      else
        gos_manifest+="unreadable:${gos_candidate}"
      fi
      # Under an auto-discovered go.work the resolver may look past go.mod and
      # past the workspace root, so keep walking; extra entries only widen the key.
      [ "$gos_gowork_is_auto" = true ] || break
    fi
    [ "$gos_dir" = "/" ] && break
    gos_dir="${gos_dir%/*}"
    [ -n "$gos_dir" ] || gos_dir="/"
  done

  for gos_candidate in "${gos_versions_dir%/}"/go*/bin/go; do
    if [ -x "$gos_candidate" ]; then
      gos_installed+=$'\n'"${gos_candidate}"
    fi
  done

  if [ "$PWD" = "${GOS_AUTO_PWD:-}" ] \
    && [ "$gos_manifest" = "${GOS_AUTO_MANIFEST:-}" ] \
    && [ "$gos_installed" = "${GOS_AUTO_INSTALLED:-}" ] \
    && [ "${GOS_AUTO_STATE:-}" != "missing" ]; then
    return 0
  fi
  GOS_AUTO_PWD="$PWD"
  GOS_AUTO_MANIFEST="$gos_manifest"
  GOS_AUTO_INSTALLED="$gos_installed"
  GOS_AUTO_STATE="none"
  export GOS_AUTO_PWD GOS_AUTO_STATE

  __gos_auto_unswitch

  gos_version=$(gos __project-version 2>/dev/null || true)
  if [ -n "$gos_version" ]; then
    gos_bin="${gos_versions_dir%/}/go${gos_version}/bin"
    if [ -x "${gos_bin}/go" ]; then
      PATH="${gos_bin}${PATH:+:${PATH}}"
      GOS_AUTO_BIN="$gos_bin"
      GOS_AUTO_STATE="switched"
      export PATH GOS_AUTO_BIN GOS_AUTO_STATE
      return 0
    fi

    GOS_AUTO_STATE="missing"
    export GOS_AUTO_STATE
    gos_key="${PWD}:${gos_version}"
    if [ "${GOS_AUTO_HINTED:-}" != "$gos_key" ]; then
      echo "gos: go${gos_version} is not installed; run: gos use" >&2
      GOS_AUTO_HINTED="$gos_key"
      export GOS_AUTO_HINTED
    fi
  fi
}

__gos_auto_switch() {
  local gos_status=$?
  __gos_auto_switch_run || true
  # Zsh restores $? for each hook, so a nonzero return would only fire traps.
  [ -z "${ZSH_VERSION:-}" ] || gos_status=0
  return "$gos_status"
}

if [ -n "${ZSH_VERSION:-}" ]; then
  autoload -Uz add-zsh-hook 2>/dev/null || true
  if command -v add-zsh-hook >/dev/null 2>&1; then
    add-zsh-hook chpwd __gos_auto_switch 2>/dev/null || true
    add-zsh-hook precmd __gos_auto_switch 2>/dev/null || true
  fi
else
  # Keep PROMPT_COMMAND shell-local so subshells do not inherit __gos_auto_switch.
  export -n PROMPT_COMMAND 2>/dev/null || true
  # `&& :` keeps the hook's status from firing errexit or an ERR trap.
  case "$(declare -p PROMPT_COMMAND 2>/dev/null || true)" in
    *"declare -"*a*" PROMPT_COMMAND"*)
      case "${PROMPT_COMMAND[*]:-}" in
        *__gos_auto_switch*) ;;
        *) PROMPT_COMMAND=("__gos_auto_switch && :" ${PROMPT_COMMAND[@]:+"${PROMPT_COMMAND[@]}"}) ;;
      esac
      ;;
    *)
      case "${PROMPT_COMMAND:-}" in
        *__gos_auto_switch*) ;;
        "") PROMPT_COMMAND="__gos_auto_switch && :" ;;
        *) PROMPT_COMMAND="__gos_auto_switch && :; ${PROMPT_COMMAND}" ;;
      esac
      ;;
  esac
fi

__gos_auto_switch
GOS_ENV_AUTO_POSIX
}

_gos_env_auto_fish() {
  cat <<'GOS_ENV_AUTO_FISH'
function __gos_auto_unswitch
  if set -q GOS_AUTO_BIN
    if set -l idx (contains -i -- "$GOS_AUTO_BIN" $PATH)
      set -e PATH[$idx]
    end
    set -e GOS_AUTO_BIN
  end
end

function __gos_auto_switch --on-variable PWD --on-event fish_prompt
  if test "$GOS_AUTO_SWITCH" = 0
    __gos_auto_unswitch
    set -e GOS_AUTO_PWD
    set -gx GOS_AUTO_STATE paused
    return 0
  end

  set -l gos_versions_dir ""
  if set -q GOS_VERSIONS_DIR
    set gos_versions_dir "$GOS_VERSIONS_DIR"
  else if test -n "$GOS_HOME"
    if not string match -qr '^([A-Za-z]:[\\\\/]|\\\\\\\\)' -- "$GOS_HOME"
      set gos_versions_dir (string trim -r -c / -- "$GOS_HOME")"/versions"
    end
  end
  test -n "$gos_versions_dir"; or return 0

  set -l gos_gowork ""
  # Only an exported GOWORK reaches gos and go.
  if set -qx GOWORK
    set gos_gowork "$GOWORK"
  end
  set -l gos_manifest "GOWORK=$gos_gowork"\n
  set -l gos_gowork_file ""
  set -l gos_gowork_is_auto 0
  if test "$gos_gowork" != off
    if test -z "$gos_gowork"; or test "$gos_gowork" = auto
      set -l gos_wdir "$PWD"
      while true
        set -l gos_wcandidate (string trim -r -c / -- "$gos_wdir")"/go.work"
        if test -f "$gos_wcandidate"
          set gos_gowork_file "$gos_wcandidate"
          set gos_gowork_is_auto 1
          break
        end
        test "$gos_wdir" = /; and break
        set gos_wdir (string replace -r '/[^/]*$' '' -- "$gos_wdir")
        test -n "$gos_wdir"; or set gos_wdir /
      end
    else
      if string match -qr '^(/|[A-Za-z]:[\\\\/]|\\\\\\\\)' -- "$gos_gowork"; and test -f "$gos_gowork"; and test -r "$gos_gowork"
        set gos_gowork_file "$gos_gowork"
      end
    end
  end
  if test -n "$gos_gowork_file"
    set gos_manifest "$gos_manifest""gowork:$gos_gowork_file"\n
    if test -r "$gos_gowork_file"
      while read -l gos_line
        set -l gos_trim (string trim -l -- "$gos_line")
        if string match -qr '^(go|toolchain)[[:space:]]' -- "$gos_trim"
          set gos_manifest "$gos_manifest$gos_trim"\n
        end
      end <"$gos_gowork_file"
    else
      set gos_manifest "$gos_manifest""unreadable:$gos_gowork_file"\n
    end
  end

  set -l gos_dir "$PWD"
  while true
    set -l gos_found 0
    for gos_name in .go-version .tool-versions
      set -l gos_candidate (string trim -r -c / -- "$gos_dir")"/$gos_name"
      if test -f "$gos_candidate"
        set gos_manifest "$gos_manifest$gos_candidate"\n
        set -l gos_has_pin 1
        test "$gos_name" = .tool-versions; and set gos_has_pin 0
        if test -r "$gos_candidate"
          while read -l gos_line
            set gos_manifest "$gos_manifest$gos_line"\n
            if test "$gos_has_pin" -eq 0
              if string match -qr '^[[:space:]]*(go|golang)([[:space:]]|$)' -- "$gos_line"
                set gos_has_pin 1
              end
            end
          end <"$gos_candidate"
          if test "$gos_has_pin" -eq 1
            set gos_found 1
            break
          end
        else
          set gos_manifest "$gos_manifest""unreadable:$gos_candidate"
          set gos_found 1
          break
        end
      end
    end
    # Under an explicit GOWORK an ancestor pin counts only when a go.mod exists
    # at or above it, so keep walking until that go.mod is in the key.
    if test "$gos_found" -eq 1
      if test -z "$gos_gowork_file"; or test "$gos_gowork_is_auto" -eq 1; or test "$gos_dir" = "$PWD"
        break
      end
    end
    set -l gos_mod_candidate (string trim -r -c / -- "$gos_dir")"/go.mod"
    if test -f "$gos_mod_candidate"
      set gos_manifest "$gos_manifest$gos_mod_candidate"\n
      if test -r "$gos_mod_candidate"
        while read -l gos_line
          set -l gos_trim (string trim -l -- "$gos_line")
          if string match -qr '^(go|toolchain)[[:space:]]' -- "$gos_trim"
            set gos_manifest "$gos_manifest$gos_trim"\n
          end
        end <"$gos_mod_candidate"
      else
        set gos_manifest "$gos_manifest""unreadable:$gos_mod_candidate"
      end
      # Under an auto-discovered go.work the resolver may look past go.mod and
      # past the workspace root, so keep walking; extra entries only widen the key.
      test "$gos_gowork_is_auto" -eq 1; or break
    end
    test "$gos_dir" = /; and break
    set gos_dir (string replace -r '/[^/]*$' '' -- "$gos_dir")
    test -n "$gos_dir"; or set gos_dir /
  end

  set -l gos_installed "$gos_versions_dir"
  for gos_candidate in (string trim -r -c / -- "$gos_versions_dir")/go*/bin/go
    if test -x "$gos_candidate"
      set gos_installed "$gos_installed"\n"$gos_candidate"
    end
  end

  if test "$PWD" = "$GOS_AUTO_PWD"; and test "$gos_manifest" = "$GOS_AUTO_MANIFEST"; and test "$gos_installed" = "$GOS_AUTO_INSTALLED"; and test "$GOS_AUTO_STATE" != missing
    return 0
  end
  set -gx GOS_AUTO_PWD "$PWD"
  set -g GOS_AUTO_MANIFEST "$gos_manifest"
  set -g GOS_AUTO_INSTALLED "$gos_installed"
  set -gx GOS_AUTO_STATE none

  __gos_auto_unswitch

  set -l gos_version (gos __project-version 2>/dev/null)
  if test -n "$gos_version"
    set -l gos_bin (string trim -r -c / -- "$gos_versions_dir")"/go$gos_version/bin"
    if test -x "$gos_bin/go"
      set -gx PATH "$gos_bin" $PATH
      set -gx GOS_AUTO_BIN "$gos_bin"
      set -gx GOS_AUTO_STATE switched
      return 0
    end

    set -gx GOS_AUTO_STATE missing
    set -l gos_key "$PWD:$gos_version"
    if test "$GOS_AUTO_HINTED" != "$gos_key"
      echo "gos: go$gos_version is not installed; run: gos use" >&2
      set -gx GOS_AUTO_HINTED "$gos_key"
    end
  end
end

__gos_auto_switch
GOS_ENV_AUTO_FISH
}

_gos_env_direnv() {
  cat <<'GOS_ENV_DIRENV'
# shellcheck shell=bash
# gos direnv helper: save it as ~/.config/direnv/lib/gos.sh,
# then put `use gos` in a project's .envrc.
use_gos() {
  if [ "$#" -gt 0 ]; then
    echo "gos: use_gos does not take arguments; set the version in .go-version, .tool-versions, go.work, or go.mod" >&2
    return 1
  fi

  local gos_versions_dir="" gos_dir="$PWD" gos_version gos_bin gos_error
  if [ "${GOS_VERSIONS_DIR+x}" = "x" ]; then
    gos_versions_dir="$GOS_VERSIONS_DIR"
  elif [ -n "${GOS_HOME:-}" ]; then
    case "$GOS_HOME" in
      [A-Za-z]:\\* | [A-Za-z]:/* | \\\\*) ;;
      *)
        case "${OSTYPE:-}" in
          msys* | mingw* | cygwin*) ;;
          *) gos_versions_dir="${GOS_HOME%/}/versions" ;;
        esac
        ;;
    esac
  fi
  if [ -z "$gos_versions_dir" ]; then
    echo "gos: set GOS_HOME or GOS_VERSIONS_DIR for per-project switching" >&2
    return 0
  fi
  # gos doctor and gos use read GOS_DIRENV_*; direnv unsets them on exit.
  export GOS_DIRENV_DIR="$PWD"

  # A parent's manifest can set the version, even one created later.
  while :; do
    watch_file "${gos_dir%/}/.go-version" "${gos_dir%/}/.tool-versions" \
      "${gos_dir%/}/go.work" "${gos_dir%/}/go.mod"
    [ "$gos_dir" != "/" ] || break
    gos_dir="${gos_dir%/*}"
    [ -n "$gos_dir" ] || gos_dir="/"
  done
  case "${GOWORK:-}" in
    /*) watch_file "$GOWORK" ;;
  esac
  # Installing or removing a version reloads the project.
  watch_file "$gos_versions_dir"

  if ! command -v gos >/dev/null 2>&1; then
    echo "gos: command not found" >&2
    return 0
  fi

  gos_version="$(GOS_VERSIONS_DIR="$gos_versions_dir" gos __project-version 2>/dev/null || true)"
  if [ -z "$gos_version" ]; then
    # Nothing was resolved, so this only prints the reason.
    gos_error="$(GOS_VERSIONS_DIR="$gos_versions_dir" gos use --print 2>&1 >/dev/null || true)"
    gos_error="${gos_error%%$'\n'*}"
    [ -z "$gos_error" ] || echo "gos: ${gos_error#Error: }" >&2
    return 0
  fi

  gos_bin="${gos_versions_dir%/}/go${gos_version}/bin"
  if [ ! -x "${gos_bin}/go" ]; then
    echo "gos: go${gos_version} is not installed; run: gos use" >&2
    return 0
  fi

  # direnv restores the PATH it found on entry, including the prompt hook's entry.
  case "${GOS_AUTO_BIN:+:${PATH}:}" in
    *":${GOS_AUTO_BIN:-}:"*)
      echo "gos: the gos env --auto hook had already put a Go on PATH, and direnv will put it back when you leave; use only one of them: remove the hook from your shell profile, or export GOS_AUTO_SWITCH=0 there" >&2
      ;;
  esac
  PATH_add "$gos_bin"
  export GOS_DIRENV_BIN="$gos_bin"
}
GOS_ENV_DIRENV
}

# Print the line that puts the managed Go on PATH, for posix shells or fish.
# "move" makes fish reorder a directory that PATH already lists.
_gos_path_setup_line() {
  local shell_kind="$1" move="${2:-}" go_bin="${GOS_INSTALL_DIR}/bin"
  if [ "$shell_kind" = "fish" ]; then
    printf 'fish_add_path %s--path %s\n' "${move:+--move }" "$(_gos_shquote_fish "$go_bin")"
  else
    # The path is single-quoted so any metacharacter is inert; $PATH is left
    # outside the quotes so the user's shell still expands it.
    # shellcheck disable=SC2016
    printf 'export PATH=%s:"$PATH"\n' "$(_gos_shquote_posix "$go_bin")"
  fi
}

# Print the shell configuration needed to put the managed Go on PATH.
# Usage: eval "$(gos env)"    or    gos env --fish | source
cmd_env() {
  local arg shell_kind="posix" go_bin auto="false" direnv="false"

  for arg in "$@"; do
    case "$arg" in
      --json) GOS_OUTPUT_JSON=1 ;;
      --fish) shell_kind="fish" ;;
      --auto) auto="true" ;;
      --direnv) direnv="true" ;;
      *)
        _gos_fail usage "unknown option for gos env: ${arg}"
        _gos_usage env
        return 1
        ;;
    esac
  done

  if [ "$direnv" = "true" ]; then
    if [ "$shell_kind" = "fish" ]; then
      _gos_fail usage "gos env --direnv cannot be combined with --fish."
      _gos_usage env
      return 1
    fi
    if [ "$auto" = "true" ]; then
      _gos_fail usage "gos env --direnv cannot be combined with --auto."
      _gos_usage env
      return 1
    fi
    if _gos_json_enabled; then
      _gos_fail usage "gos env --direnv cannot be combined with --json."
      _gos_usage env
      return 1
    fi
    _gos_env_direnv
    return 0
  fi

  go_bin="${GOS_INSTALL_DIR}/bin"

  if _gos_json_enabled; then
    printf '{"install_dir":'
    _gos_json_string "$GOS_INSTALL_DIR"
    printf ',"bin_dir":'
    _gos_json_string "$go_bin"
    printf ',"auto":%s' "$auto"
    printf '}\n'
    return 0
  fi

  if [ "$auto" != "true" ]; then
    _gos_path_setup_line "$shell_kind" move
  else
    # No move in fish: sourcing this again would put the managed Go before the pin.
    _gos_path_setup_line "$shell_kind"
    "_gos_env_auto_${shell_kind}"
  fi
}

# Resolve the on-disk path of the running script, following symlinks when the
# platform allows it (git-clone setups symlink gos -> gos.sh).
_gos_self_path() {
  # BASH_SOURCE[0] is unbound under `set -u` when gos runs from stdin
  # (curl ... | bash -s doctor), so default it and fail cleanly rather than
  # aborting with "unbound variable" and silently resolving to the caller's cwd.
  local src="${BASH_SOURCE[0]:-}"
  if [ -z "$src" ] || [ "$src" = "bash" ] || [ "$src" = "sh" ]; then
    return 1
  fi

  if command -v realpath &>/dev/null; then
    realpath "$src" 2>/dev/null && return 0
  fi

  # Fallback for platforms without realpath (older macOS): follow symlinks by
  # hand so the git-checkout / Homebrew guards inspect the real script's
  # directory, not the symlink's.
  local link
  while [ -L "$src" ]; do
    link=$(readlink "$src") || break
    case "$link" in
      /*) src="$link" ;;
      *) src="$(dirname "$src")/${link}" ;;
    esac
  done

  printf '%s/%s\n' "$(cd "$(dirname "$src")" && pwd)" "$(basename "$src")"
}

# Who owns the script at <path>: homebrew, system, git|<root>, or nothing.
_gos_script_manager() {
  local path="$1" dir parent
  case "$path" in
    */Cellar/* | */homebrew/* | */linuxbrew/*)
      echo homebrew
      return 0
      ;;
    /usr/bin/* | /usr/share/* | /nix/* | */chocolatey/lib/* | */WinGet/Packages/*)
      echo system
      return 0
      ;;
  esac
  dir=$(_gos_dirname "$path")
  while :; do
    if [ -e "${dir}/.git" ]; then
      printf 'git|%s\n' "$dir"
      return 0
    fi
    # Stops at / and, for a path without a slash, at "."
    parent=$(_gos_dirname "$dir")
    [ "$parent" != "$dir" ] || return 0
    dir="$parent"
  done
}

# Same, but a parent checkout (say, dotfiles in $HOME) counts only when git
# tracks the script. If git cannot answer, nobody owns it, so updates still work.
_gos_script_updater() {
  local path="$1" owner root
  owner=$(_gos_script_manager "$path")
  case "$owner" in
    'git|'*)
      root="${owner#git|}"
      # Inherited repository variables would make git answer for another repository.
      if [ "$root" != "$(_gos_dirname "$path")" ] && ! (
        unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY \
          GIT_GLOB_PATHSPECS GIT_ICASE_PATHSPECS
        git --literal-pathspecs -c core.fsmonitor=false -C "$root" \
          ls-files --error-unmatch -- "${path#"${root%/}"/}"
      ) >/dev/null 2>&1; then
        return 0
      fi
      ;;
  esac
  [ -z "$owner" ] || printf '%s\n' "$owner"
}

# Print how to update the running script, for the "newer gos" notice.
_gos_self_update_hint() {
  local path owner="" root
  path=$(_gos_self_path) || path=""
  [ -z "$path" ] || owner=$(_gos_script_updater "$path")
  case "$owner" in
    homebrew) echo "Update with: brew upgrade gos" ;;
    system) echo "Update with: your system package manager" ;;
    'git|'*)
      root="${owner#git|}"
      if [ "$root" = "$(_gos_dirname "$path")" ]; then
        echo "Update with: git -C '${root}' pull"
      else
        echo "Update it in the git checkout at '${root}'"
      fi
      ;;
    *) echo "Update with: gos self-update" ;;
  esac
}

cmd_self_update() {
  local script_path owner tmp_dir new_script checksums
  local expected_sha expected_sha_candidates expected_sha_count actual_sha
  local new_version new_version_candidates new_version_count

  if [ "$#" -gt 0 ]; then
    _gos_fail usage "unexpected argument for gos self-update: ${1}"
    _gos_usage self-update
    return 1
  fi

  script_path=$(_gos_self_path) || {
    _gos_error "could not resolve the path of the running gos script."
    return 1
  }

  # Whoever installed this file updates it; self-updating would fight them.
  owner=$(_gos_script_updater "$script_path")
  case "$owner" in
    homebrew)
      _gos_error "this gos was installed with Homebrew. Update it with: brew upgrade gos"
      return 1
      ;;
    system)
      _gos_error "${script_path} is managed by a system package manager. Update gos with that package manager."
      case "$script_path" in
        /usr/bin/* | /usr/share/*)
          echo "If you put it there yourself, remove it and run the installer with GOS_BIN_DIR=/usr/local/bin (see the README installation section)." >&2
          ;;
      esac
      return 1
      ;;
    'git|'*)
      owner="${owner#git|}"
      if [ "$owner" = "$(_gos_dirname "$script_path")" ]; then
        _gos_error "this gos runs from a git checkout. Update it with: git -C '${owner}' pull"
      else
        _gos_error "this gos is tracked by the git checkout at '${owner}'. Update it there."
      fi
      return 1
      ;;
  esac

  # Serialize replacement by the resolved script path, not GOS_INSTALL_DIR.
  # Two shells can manage different Go roots while updating the same gos file;
  # an install-root lock would let their final renames race.
  _gos_acquire_lock "${script_path}.gos-lock" || return 1

  echo "Checking for the latest gos release..."
  _gos_make_work_dir || {
    _gos_error "failed to create temp directory."
    return 1
  }
  tmp_dir="$GOS_TMP_DIR"
  new_script="${tmp_dir}/gos.sh"
  checksums="${tmp_dir}/checksums.txt"

  _gos_download "${GOS_RELEASE_BASE_URL}/gos.sh" "$new_script" || {
    _gos_fail network "could not download the latest gos release. Check your internet connection."
    return 1
  }

  new_version_candidates=$(sed -n 's/^GOS_VERSION="\([^"]*\)"$/\1/p' "$new_script")
  new_version_count=$(printf '%s\n' "$new_version_candidates" | grep -c . || true)
  if [ "$new_version_count" -ne 1 ]; then
    _gos_fail verification "the downloaded gos release must contain exactly one GOS_VERSION assignment (found ${new_version_count}). Aborting."
    return 1
  fi
  new_version="$new_version_candidates"
  if ! _gos_semver_is_valid "$new_version"; then
    _gos_fail verification "the downloaded gos release has an invalid version 'v${new_version}'. Aborting."
    return 1
  fi

  if [ "$new_version" = "$GOS_VERSION" ]; then
    echo "Already on the latest gos (v${GOS_VERSION})."
    return 0
  fi
  if ! _gos_semver_is_newer "$new_version" "$GOS_VERSION"; then
    _gos_fail verification "the downloaded gos release v${new_version} is older than current v${GOS_VERSION}. Refusing to downgrade."
    return 1
  fi

  # Verify against the checksum manifest published with the release. Unlike a
  # Go archive install (which may fall back to a warning), self-update replaces
  # the running script — often via sudo — so it always fails closed: an
  # unverifiable download is refused regardless of GOS_REQUIRE_CHECKSUM.
  expected_sha_candidates=""
  if _gos_download "${GOS_RELEASE_BASE_URL}/checksums.txt" "$checksums" 2>/dev/null; then
    # Accept both text-mode ("<hash>  gos.sh") and binary-mode ("<hash> *gos.sh")
    # sha256sum manifests so a future release format change cannot silently
    # blank out the digest and disable verification.
    expected_sha_candidates=$(awk '{ f=$2; sub(/^\*/, "", f); if (f == "gos.sh") print $1 }' "$checksums")
  fi
  expected_sha_count=$(printf '%s\n' "$expected_sha_candidates" | grep -c . || true)
  if [ "$expected_sha_count" -ne 1 ] \
    || ! LC_ALL=C grep -qE '^[0-9a-fA-F]{64}$' <<<"$expected_sha_candidates"; then
    _gos_fail verification "checksums.txt must contain exactly one valid SHA256 entry for gos.sh; refusing to self-update."
    echo "The release checksums.txt manifest was missing or unreadable. Re-run the installer instead (see the README)." >&2
    return 1
  fi
  expected_sha=$(printf '%s' "$expected_sha_candidates" | tr '[:upper:]' '[:lower:]')
  actual_sha=$(_gos_sha256 "$new_script") || actual_sha=""
  if [ -z "$actual_sha" ]; then
    _gos_fail verification "no SHA256 tool is available to verify the downloaded gos release; refusing to self-update."
    echo "Install sha256sum or shasum, or re-run the installer instead." >&2
    return 1
  fi
  if [ "$actual_sha" != "$expected_sha" ]; then
    _gos_fail verification "checksum mismatch for the downloaded gos release."
    echo "Expected ${expected_sha}, got ${actual_sha}. Aborting." >&2
    return 1
  fi
  echo "Checksum verified."

  # Verify the release build attestation pinned to the release workflow so
  # self-update does not rely solely on checksums.txt from the same release.
  _gos_verify_release_attestation_isolating "$new_script" "${tmp_dir}/gh"
  case "$_GOS_ATTESTATION_STATE" in
    verified)
      echo "Attestation verified (${GOS_RELEASE_SIGNER_WORKFLOW})."
      ;;
    failed)
      _gos_fail verification "release attestation verification failed for gos v${new_version}${_GOS_ATTESTATION_DETAIL:+ (${_GOS_ATTESTATION_DETAIL})}. Aborting."
      _gh_download_hint
      return 1
      ;;
    *)
      if _gos_require_attestation; then
        if command -v gh &>/dev/null; then
          _gos_fail verification "GOS_REQUIRE_ATTESTATION=1 but build attestation could not be verified (${_GOS_ATTESTATION_DETAIL:-gh could not verify}). Aborting."
        else
          _gos_fail verification "GOS_REQUIRE_ATTESTATION=1 but the GitHub CLI (gh) is not installed. Aborting."
        fi
        return 1
      fi
      if command -v gh &>/dev/null; then
        _gos_warning "release attestation not verified (${_GOS_ATTESTATION_DETAIL:-gh could not verify}); proceeding based on release checksum."
      else
        _gos_warning "release attestation not verified (gh CLI not installed); proceeding based on release checksum. Set GOS_REQUIRE_ATTESTATION=1 to require it."
      fi
      ;;
  esac

  # A syntax check catches truncated or mangled downloads before activation.
  if ! bash -n "$new_script" 2>/dev/null; then
    _gos_fail verification "the downloaded gos release failed a syntax check. Aborting."
    return 1
  fi

  chmod 0755 "$new_script"
  # Create an O_EXCL sibling in the target directory so the final mv is an
  # atomic same-FS rename even when TMPDIR is on a separate filesystem (tmpfs),
  # without risking predictable-name symlink attacks in shared directories.
  local script_dir staged_sibling="" mv_err="" mv_status=0
  script_dir=$(_gos_dirname "$script_path")
  set +e
  staged_sibling=$(LC_ALL=C mktemp "${script_dir}/.gos.self-update.XXXXXX" 2>&1)
  mv_status=$?
  set -e
  if [ "$mv_status" -eq 0 ]; then
    _GOS_SELF_UPDATE_STAGED="$staged_sibling"
    _GOS_SELF_UPDATE_SUDO="false"
    set +e
    mv_err=$(LC_ALL=C cp "$new_script" "$staged_sibling" 2>&1)
    mv_status=$?
    if [ "$mv_status" -eq 0 ]; then
      mv_err=$(LC_ALL=C chmod 0755 "$staged_sibling" 2>&1)
      mv_status=$?
    fi
    if [ "$mv_status" -eq 0 ] && [ -f "$staged_sibling" ] && [ ! -L "$staged_sibling" ]; then
      mv_err=$(LC_ALL=C mv -f "$staged_sibling" "$script_path" 2>&1)
      mv_status=$?
    elif [ "$mv_status" -eq 0 ]; then
      mv_err="staged sibling is not a regular file"
      mv_status=1
    fi
    set -e
    if [ "$mv_status" -eq 0 ]; then
      _GOS_SELF_UPDATE_STAGED=""
    else
      rm -f "$staged_sibling" 2>/dev/null || true
      _GOS_SELF_UPDATE_STAGED=""
    fi
  else
    mv_err="$staged_sibling"
    staged_sibling=""
  fi
  if [ "$mv_status" -ne 0 ]; then
    case "$mv_err" in
      *"Permission denied"* | *"permission denied"* | *"Operation not permitted"* | *"operation not permitted"*)
        _gos_init_os
        if [ "$(_gos_os)" != "windows" ] && command -v sudo &>/dev/null; then
          staged_sibling=$(sudo mktemp "${script_dir}/.gos.self-update.XXXXXX") || {
            _gos_error "failed to replace ${script_path} even with sudo."
            return 1
          }
          _GOS_SELF_UPDATE_STAGED="$staged_sibling"
          _GOS_SELF_UPDATE_SUDO="true"
          if ! sudo cp "$new_script" "$staged_sibling" \
            || ! sudo chmod 0755 "$staged_sibling" \
            || [ ! -f "$staged_sibling" ] || [ -L "$staged_sibling" ] \
            || ! sudo mv -f "$staged_sibling" "$script_path"; then
            sudo rm -f "$staged_sibling" 2>/dev/null || true
            _GOS_SELF_UPDATE_STAGED=""
            _GOS_SELF_UPDATE_SUDO="false"
            _gos_error "failed to replace ${script_path} even with sudo."
            return 1
          fi
          _GOS_SELF_UPDATE_STAGED=""
          _GOS_SELF_UPDATE_SUDO="false"
        else
          _gos_error "failed to replace ${script_path}: ${mv_err}"
          echo "Re-run the installer instead (see the README installation section)." >&2
          return 1
        fi
        ;;
      *)
        _gos_error "failed to replace ${script_path}: ${mv_err}"
        echo "Re-run the installer instead (see the README installation section)." >&2
        return 1
        ;;
    esac
  fi

  echo "gos updated: v${GOS_VERSION} -> v${new_version}"
  rm -rf "$tmp_dir"
  GOS_TMP_DIR=""
}

cmd_self_uninstall() {
  local dry_run="false" remove_all="false" arg verb took_lock="false"
  local raw_src="${BASH_SOURCE[0]:-}" script_path="" owner=""
  local script_removable="false" script_skip_reason=""

  for arg in "$@"; do
    case "$arg" in
      --dry-run) dry_run="true" ;;
      --all) remove_all="true" ;;
      *)
        _gos_fail usage "unknown option for gos self-uninstall: ${arg}"
        _gos_usage self-uninstall
        return 1
        ;;
    esac
  done

  verb=$(_gos_action_verb "$dry_run" "Removed" "Would remove")

  # Validate managed paths before mutating anything.
  _gos_validate_cache_dir || return 1
  if [ "$remove_all" = "true" ]; then
    _gos_validate_install_dir "$GOS_INSTALL_DIR" || return 1
    _gos_validate_versions_dir || return 1
  fi

  # Inspect both the invoked path and resolved target before deciding whether
  # gos owns the script file (never break package managers, symlinks, or git repos).
  if [ -n "$raw_src" ] && [ -L "$raw_src" ]; then
    script_skip_reason="${raw_src} is a symlink (remove the symlink or package manually)"
  elif script_path=$(_gos_self_path); then
    owner=$(_gos_script_manager "$script_path")
    case "$script_path" in
      /dev/* | /proc/*) owner="device" ;;
    esac
    case "$owner" in
      device)
        script_skip_reason="not a regular installed script (${script_path})"
        ;;
      homebrew)
        script_skip_reason="installed with Homebrew (remove with: brew uninstall gos)"
        ;;
      system)
        script_skip_reason="managed by a system package manager (${script_path})"
        ;;
      *)
        if [ ! -f "$script_path" ] || [ -L "$script_path" ]; then
          script_skip_reason="not a regular file (${script_path})"
        elif [ "$owner" != "${owner#git|}" ]; then
          script_skip_reason="runs from a git checkout at ${owner#git|} (remove that clone manually)"
        else
          script_removable="true"
        fi
        ;;
    esac
  else
    script_skip_reason="could not resolve the running gos script path"
  fi

  # Take each mutation lock whose parent directory already exists (never
  # creating directories during uninstall).
  if [ "$remove_all" = "true" ] && [ "$dry_run" != "true" ]; then
    _gos_acquire_lock_path "$(_gos_lock_dir)" install false || return 1
    if _gos_versions_dir_is_valid && ! _gos_acquire_lock_path "$(_gos_versions_lock_dir)" versions false; then
      _gos_release_lock
      return 1
    fi
    if [ -n "$GOS_LOCK_DIR" ] || [ -n "$GOS_VERSIONS_LOCK_DIR" ]; then
      took_lock="true"
    fi
  fi

  # 1. Remove known gos cache entries only, respecting active partial locks.
  local file feed_file kind active status
  if [ -d "$GOS_CACHE_DIR" ]; then
    for file in "$GOS_CACHE_DIR"/go[0-9]*.*.tar.gz "$GOS_CACHE_DIR"/go[0-9]*.*.zip \
      "$GOS_CACHE_DIR"/go[0-9]*.*.partial.*; do
      [ -f "$file" ] || continue
      if [ "$dry_run" != "true" ]; then
        rm -f "$file" || return 1
      fi
      echo "${verb} cache file: ${file}"
    done
    for file in "$GOS_CACHE_DIR"/go[0-9]*.*.partial.lock.reclaim \
      "$GOS_CACHE_DIR"/go[0-9]*.*.partial.lock "$GOS_CACHE_DIR"/go[0-9]*.*.partial; do
      [ -f "$file" ] || { [ -d "$file" ] && [ ! -L "$file" ]; } || continue
      case "$file" in
        *.reclaim) kind="stale reclaim lock" active="reclaim lock" ;;
        *.lock) kind="cache lock" active="download lock" ;;
        *) kind="cache file" active="download" ;;
      esac
      status=0
      _gos_clean_partial "$file" "$dry_run" || status=$?
      case "$status" in
        0) echo "${verb} ${kind}: ${file}" ;;
        1) echo "Skipping active ${active}: ${file}" ;;
        *)
          [ ! -f "$file" ] || return 1
          # Unless another gos removed it first.
          [ ! -e "$file" ] || echo "Could not remove ${kind}: ${file}" >&2
          ;;
      esac
    done
    for feed_file in "$(_gos_feed_cache_path false)" "$(_gos_feed_cache_path true)"; do
      [ -f "$feed_file" ] || continue
      if [ "$dry_run" != "true" ]; then
        rm -f "$feed_file" || return 1
      fi
      echo "${verb} feed cache: ${feed_file}"
    done
    if [ "$dry_run" = "true" ]; then
      echo "Would remove empty cache directory if empty: ${GOS_CACHE_DIR}"
    elif rmdir "$GOS_CACHE_DIR" 2>/dev/null; then
      echo "Removed empty cache directory: ${GOS_CACHE_DIR}"
    fi
  fi

  # 2. Remove completion files only when regular non-symlink files owned by gos.
  local shell_name comp_target comp_marker
  for shell_name in bash zsh fish; do
    comp_target=$(_gos_completion_target "$shell_name")
    [ -f "$comp_target" ] && [ ! -L "$comp_target" ] || continue
    case "$shell_name" in
      bash) comp_marker="_gos_completions" ;;
      zsh) comp_marker="#compdef gos" ;;
      fish) comp_marker="complete -c gos" ;;
    esac
    if grep -Fq "$comp_marker" "$comp_target" 2>/dev/null; then
      if [ "$dry_run" != "true" ]; then
        rm -f "$comp_target" || return 1
      fi
      echo "${verb} ${shell_name} completions: ${comp_target}"
    fi
  done

  # 3. With --all, remove managed Go installations, rollback, backups, and versions.
  if [ "$remove_all" = "true" ]; then
    local rollback_dir orphan installed version_dir
    rollback_dir=$(_gos_rollback_dir)
    if [ -e "$GOS_INSTALL_DIR" ] || [ -L "$GOS_INSTALL_DIR" ]; then
      if [ "$dry_run" != "true" ]; then
        _gos_sudo rm -rf "$GOS_INSTALL_DIR" || return 1
      fi
      echo "${verb} managed Go: ${GOS_INSTALL_DIR}"
    fi
    if [ -e "$rollback_dir" ] || [ -L "$rollback_dir" ]; then
      if [ "$dry_run" != "true" ]; then
        _gos_sudo rm -rf "$rollback_dir" || return 1
      fi
      echo "${verb} rollback copy: ${rollback_dir}"
    fi
    while IFS= read -r -d '' orphan <&3; do
      if [ "$dry_run" != "true" ]; then
        _gos_sudo_for "$orphan" rm -rf "$orphan" || return 1
      fi
      echo "${verb} orphaned backup: ${orphan}"
    done 3< <(_gos_orphaned_backups)
    while IFS= read -r -d '' orphan <&3; do
      case "$orphan" in
        'orphaned|'*) orphan="${orphan#*|}" ;;
        *)
          echo "Keeping staging directory at $(_gos_printable "${orphan#*|}"): a gos lock covers it."
          continue
          ;;
      esac
      [ "$dry_run" = "true" ] || _gos_remove_staging_dir "$orphan" || continue
      echo "${verb} orphaned staging directory: $(_gos_printable "$orphan")"
    done 3< <(_gos_staging_dirs)
    if _gos_versions_mode && [ -d "$GOS_VERSIONS_DIR" ]; then
      while IFS= read -r installed <&3; do
        [ -n "$installed" ] || continue
        version_dir=$(_gos_version_dir_for "$installed")
        [ -d "$version_dir" ] || continue
        if [ "$dry_run" != "true" ]; then
          _gos_sudo_for "$version_dir" rm -rf "$version_dir" || return 1
        fi
        echo "${verb} installed version: ${version_dir}"
      done 3< <(_gos_installed_versions)
      # The versions lock lives inside the tree; drop it first so rmdir can
      # succeed (a lock taken meanwhile by another gos keeps the dir).
      if [ -n "$GOS_VERSIONS_LOCK_DIR" ]; then
        _gos_release_lock_dir "$GOS_VERSIONS_LOCK_DIR" "$_GOS_VERSIONS_LOCK_PID_WRITTEN"
        GOS_VERSIONS_LOCK_DIR=""
        _GOS_VERSIONS_LOCK_PID_WRITTEN="false"
      fi
      if [ "$dry_run" = "true" ]; then
        echo "Would remove empty versions directory if empty: ${GOS_VERSIONS_DIR}"
      elif _gos_sudo_for "$GOS_VERSIONS_DIR" rmdir "$GOS_VERSIONS_DIR" 2>/dev/null; then
        echo "Removed empty versions directory: ${GOS_VERSIONS_DIR}"
      fi
    fi
    [ "$took_lock" != "true" ] || _gos_release_lock
  else
    echo "Preserved managed Go installation(s) (re-run with --all to remove Go toolchains too)."
  fi

  # 4. Remove the gos command itself when directly managed.
  if [ "$script_removable" = "true" ]; then
    if [ "$dry_run" != "true" ]; then
      _gos_sudo_for "$script_path" rm -f "$script_path" || return 1
    fi
    echo "${verb} gos script: ${script_path}"
  else
    echo "Skipped removing gos script: ${script_skip_reason}."
  fi

  # 5. Remove empty GOS_HOME only if GOS_HOME actively derived managed paths.
  if [ "$remove_all" = "true" ] && [ "$_GOS_HOME_APPLIED" = "true" ] && [ -n "$GOS_HOME" ] && [ -d "$GOS_HOME" ]; then
    local home_depth
    home_depth=$(_gos_path_depth "$GOS_HOME")
    if [ "$home_depth" -ge 2 ]; then
      if [ "$dry_run" = "true" ]; then
        echo "Would remove empty GOS_HOME directory if empty: ${GOS_HOME}"
      elif _gos_sudo_for "$GOS_HOME" rmdir "$GOS_HOME" 2>/dev/null; then
        echo "Removed empty GOS_HOME directory: ${GOS_HOME}"
      fi
    fi
  fi

  echo "Remember to remove gos PATH/env lines from your shell config (~/.bashrc, ~/.zshrc, or config.fish)."
}

cmd_prune() {
  local prune_rollback="false" dry_run="false" arg rollback_dir removed=0 removed_bytes=0 size file rollback_state
  local removed_feed=0 removed_feed_bytes=0
  local removal_verb

  for arg in "$@"; do
    case "$arg" in
      --rollback) prune_rollback="true" ;;
      --dry-run) dry_run="true" ;;
      --json) GOS_OUTPUT_JSON=1 ;;
      *)
        _gos_fail usage "unknown option for gos prune: ${arg}"
        _gos_usage prune
        return 1
        ;;
    esac
  done

  if [ "$prune_rollback" = "true" ]; then
    _gos_validate_versions_dir || return 1
  fi

  # A dry run mutates nothing, so it must not take (or be blocked by) the
  # mutation lock either.
  if [ "$prune_rollback" = "true" ] && [ "$dry_run" != "true" ]; then
    _gos_acquire_lock || return 1
    # Version-tree residue is probed and removed below; lock the tree first.
    # Drain the whole listing: leaving it early breaks the producer's pipe.
    if _gos_versions_mode; then
      local residue tree_residue="false" tree_staging="false"
      while IFS= read -r -d '' residue; do
        case "$residue" in "${GOS_VERSIONS_DIR}"/*) tree_residue="true" ;; esac
      done < <(_gos_orphaned_backups)
      while IFS= read -r -d '' residue; do
        case "$residue" in "orphaned|${GOS_VERSIONS_DIR}"/*) tree_staging="true" ;; esac
      done < <(_gos_staging_dirs)
      if [ "$tree_residue" = "true" ]; then
        _gos_acquire_versions_lock || return 1
      elif [ "$tree_staging" = "true" ] && [ -z "$GOS_VERSIONS_LOCK_DIR" ]; then
        # Not worth failing or waiting for: without the lock it stays.
        if ! GOS_LOCK_WAIT=0 _gos_acquire_lock_path "$(_gos_versions_lock_dir)" versions false 2>/dev/null; then
          GOS_EXIT_CODE="" GOS_EXIT_CLASS="" GOS_LAST_ERROR=""
          case "$(_gos_lock_state "$(_gos_versions_lock_dir)")" in
            'stale|'*) _gos_warning "stale gos lock found at $(_gos_versions_lock_dir); keeping the leftover staging directories in ${GOS_VERSIONS_DIR}. gos doctor prints the command that removes the lock." ;;
            *) _gos_warning "could not lock ${GOS_VERSIONS_DIR}; keeping its leftover staging directories." ;;
          esac
        fi
      fi
    fi
  fi
  removal_verb=$(_gos_action_verb "$dry_run" "Removed" "Would remove")

  # Delete only files that look like cached Go archives, including .partial
  # files left by an interrupted (resumable) download. GOS_CACHE_DIR is
  # user-controlled, so prune never runs rm -rf against it. Crashed guards go
  # before the locks they block, and locks before their .partial.
  if [ -d "$GOS_CACHE_DIR" ]; then
    for file in "$GOS_CACHE_DIR"/go*.tar.gz "$GOS_CACHE_DIR"/go*.zip "$GOS_CACHE_DIR"/go*.partial.lock.reclaim \
      "$GOS_CACHE_DIR"/go*.partial.lock "$GOS_CACHE_DIR"/go*.partial "$GOS_CACHE_DIR"/go*.partial.*; do
      if [ -L "$file" ] && [ -d "$file" ]; then
        continue
      fi
      if [ -d "$file" ]; then
        case "$file" in
          *.partial.lock | *.partial.lock.reclaim) _gos_clean_partial "$file" "$dry_run" || true ;;
        esac
        continue
      fi
      [ -f "$file" ] || continue
      size=$(_gos_file_size_bytes "$file")
      case "$file" in
        *.partial)
          status=0
          _gos_clean_partial "$file" "$dry_run" || status=$?
          [ "$status" -ne 2 ] || return 1
          if [ "$status" -ne 0 ]; then
            echo "Skipping active download: ${file}" >&2
            continue
          fi
          ;;
        *) [ "$dry_run" = "true" ] || rm -f "$file" ;;
      esac
      removed=$((removed + 1))
      removed_bytes=$((removed_bytes + size))
    done
  fi
  if ! _gos_json_enabled; then
    if [ "$removed" -gt 0 ]; then
      echo "${removal_verb} ${removed} cached Go archive(s) ($(_gos_format_bytes "$removed_bytes")) from ${GOS_CACHE_DIR}."
    else
      echo "No cached Go archives found in ${GOS_CACHE_DIR}."
    fi
  fi

  # The discovery feed cache lives in the same directory and is pure
  # regenerable metadata (the all-versions feed alone runs to megabytes), so
  # reclaiming the cache has to include it. Only the two exact filenames gos
  # writes are touched.
  local feed_file
  for feed_file in "$(_gos_feed_cache_path false)" "$(_gos_feed_cache_path true)"; do
    [ -f "$feed_file" ] || continue
    size=$(_gos_file_size_bytes "$feed_file")
    [ "$dry_run" = "true" ] || rm -f "$feed_file"
    removed_feed=$((removed_feed + 1))
    removed_feed_bytes=$((removed_feed_bytes + size))
  done
  if ! _gos_json_enabled && [ "$removed_feed" -gt 0 ]; then
    echo "${removal_verb} ${removed_feed} discovery feed cache file(s) ($(_gos_format_bytes "$removed_feed_bytes"))."
  fi

  rollback_dir=$(_gos_rollback_dir)
  rollback_state="none"
  if [ "$prune_rollback" = "true" ]; then
    if [ -d "$rollback_dir" ] || [ -L "$rollback_dir" ]; then
      if [ "$dry_run" != "true" ]; then
        _gos_sudo rm -rf "$rollback_dir" || return 1
      fi
      rollback_state="removed"
      _gos_json_enabled || echo "${removal_verb} rollback installation at ${rollback_dir}."
    else
      _gos_json_enabled || echo "No rollback installation found at ${rollback_dir}."
    fi
  elif [ -d "$rollback_dir" ] || [ -L "$rollback_dir" ]; then
    rollback_state="kept"
    _gos_json_enabled || echo "Rollback installation kept at ${rollback_dir} (remove it with: gos prune --rollback)."
  fi

  # Crash residue: interrupted activations can strand *.gos-backup.<pid> /
  # *.gos-current.<pid> siblings, and interrupted repairs can strand
  # go<version>.gos-backup.<pid> under GOS_VERSIONS_DIR. Remove each copy only
  # when its corresponding Go tree is healthy, and only with --rollback.
  local orphan orphans_removed=0 orphans_found=0 active_version="" active_checked="false"
  local target_dir target_version target_problem
  # The listing goes on fd 3 because sudo may read stdin.
  while IFS= read -r -d '' orphan <&3; do
    orphans_found=$((orphans_found + 1))
    if [ "$prune_rollback" != "true" ]; then
      _gos_json_enabled || echo "Orphaned backup found at ${orphan} (remove it with: gos prune --rollback)."
      continue
    fi
    case "$orphan" in
      "${GOS_INSTALL_DIR}".gos-*)
        if [ "$active_checked" = "false" ]; then
          # Executable mode alone does not prove the runtime works (wrong arch,
          # missing loader, or a partially installed binary). Probe once, only when
          # residue exists; the shared helper forces GOTOOLCHAIN=local and rejects
          # a nonzero exit or malformed output.
          active_checked="true"
          active_version=$(_gos_go_version_of "${GOS_INSTALL_DIR}/bin/go") || active_version=""
        fi
        target_dir="" target_version="$active_version"
        ;;
      *)
        # Residue that appeared after the locking decision above may belong to
        # another gos mid-replacement; only touch the tree under its lock.
        if [ "$dry_run" != "true" ] && [ -z "$GOS_VERSIONS_LOCK_DIR" ]; then
          _gos_json_enabled || echo "Keeping orphaned backup at ${orphan}: it appeared while gos held no lock on ${GOS_VERSIONS_DIR}. Retry gos prune --rollback."
          continue
        fi
        target_dir="${orphan%.gos-backup.*}"
        target_version=$(_gos_go_version_of "${target_dir}/bin/go") || target_version=""
        target_problem="could not report its local version"
        # A half-copied or half-deleted tree can still run bin/go, so also
        # require the top-level entries every Go distribution ships.
        if [ -n "$target_version" ] \
          && { [ ! -f "${target_dir}/VERSION" ] || [ ! -d "${target_dir}/src" ] || [ ! -d "${target_dir}/pkg" ]; }; then
          target_version="" target_problem="is missing VERSION, src or pkg"
        fi
        ;;
    esac
    if [ -n "$target_version" ]; then
      if [ "$dry_run" != "true" ]; then
        _gos_sudo_for "$orphan" rm -rf "$orphan" || return 1
      fi
      orphans_removed=$((orphans_removed + 1))
      _gos_json_enabled || echo "${removal_verb} orphaned backup at ${orphan}."
    elif [ -n "$target_dir" ]; then
      _gos_json_enabled || echo "Keeping orphaned backup at ${orphan}: ${target_dir} ${target_problem}. Repair or restore ${target_dir} before retrying gos prune --rollback."
    else
      _gos_json_enabled || echo "Keeping orphaned backup at ${orphan}: the active Go could not report its local version. Repair the active install before retrying gos prune --rollback."
    fi
  done 3< <(_gos_orphaned_backups)

  # Staging never holds recovery state, so its removal probes no Go: the lock
  # covering each directory decides.
  local record staging_dir staging_found=0 staging_removed=0
  while IFS= read -r -d '' record <&3; do
    staging_dir="${record#*|}"
    if [ "${record%%|*}" != "orphaned" ]; then
      if [ "$prune_rollback" = "true" ] && ! _gos_json_enabled; then
        echo "Keeping staging directory at $(_gos_printable "$staging_dir"): a gos lock covers it."
      fi
      continue
    fi
    staging_found=$((staging_found + 1))
    if [ "$prune_rollback" != "true" ]; then
      _gos_json_enabled || echo "Orphaned staging directory found at $(_gos_printable "$staging_dir") (remove it with: gos prune --rollback, which also removes the rollback copy; to keep that copy: sudo rm -rf $(_gos_printable "$(_gos_shquote_posix "$staging_dir")"))."
      continue
    fi
    if [ "$dry_run" != "true" ]; then
      case "$staging_dir" in
        "${GOS_INSTALL_DIR}".gos-*) ;;
        *)
          # As above, only touch the tree under its lock.
          if [ -z "$GOS_VERSIONS_LOCK_DIR" ]; then
            _gos_json_enabled || echo "Keeping orphaned staging directory at $(_gos_printable "$staging_dir"): gos holds no lock on $(_gos_printable "$GOS_VERSIONS_DIR"). Retry gos prune --rollback when gos doctor shows no versions lock."
            continue
          fi
          ;;
      esac
      _gos_remove_staging_dir "$staging_dir" || continue
    fi
    staging_removed=$((staging_removed + 1))
    _gos_json_enabled || echo "${removal_verb} orphaned staging directory at $(_gos_printable "$staging_dir")."
  done 3< <(_gos_staging_dirs)

  if _gos_json_enabled; then
    printf '{"dry_run":%s,"removed_archives":%s,"removed_bytes":%s,"removed_feed_files":%s,"removed_feed_bytes":%s,"cache_dir":' \
      "$dry_run" "$removed" "$removed_bytes" "$removed_feed" "$removed_feed_bytes"
    _gos_json_string "$GOS_CACHE_DIR"
    printf ',"rollback":'
    _gos_json_string "$rollback_state"
    printf ',"orphaned_backups_found":%s,"orphaned_backups_removed":%s,"orphaned_staging_found":%s,"orphaned_staging_removed":%s}\n' \
      "$orphans_found" "$orphans_removed" "$staging_found" "$staging_removed"
  fi
}

_gos_doctor_add_json_check() {
  local status="$1" name="$2" message="$3" fix="$4"

  if [ -n "${GOS_DOCTOR_JSON_ITEMS:-}" ]; then
    GOS_DOCTOR_JSON_ITEMS="${GOS_DOCTOR_JSON_ITEMS},"
  fi

  GOS_DOCTOR_JSON_ITEMS="${GOS_DOCTOR_JSON_ITEMS}{\"name\":$(_gos_json_string "$name"),\"status\":$(_gos_json_string "$status"),\"message\":$(_gos_json_string "$message")"
  if [ -n "$fix" ]; then
    GOS_DOCTOR_JSON_ITEMS="${GOS_DOCTOR_JSON_ITEMS},\"fix\":$(_gos_json_string "$fix")"
  fi
  GOS_DOCTOR_JSON_ITEMS="${GOS_DOCTOR_JSON_ITEMS}}"
}

_gos_doctor_check() {
  local status="$1" name="$2" message="$3" fix="${4:-}"

  [ "$status" = "problem" ] && GOS_DOCTOR_PROBLEMS=$((GOS_DOCTOR_PROBLEMS + 1))
  [ "$status" = "warn" ] && GOS_DOCTOR_WARNINGS=$((GOS_DOCTOR_WARNINGS + 1))

  if _gos_json_enabled; then
    _gos_doctor_add_json_check "$status" "$name" "$message" "$fix"
    return 0
  fi

  message=$(_gos_printable "$message")
  fix=$(_gos_printable "$fix")
  if _gos_color_enabled; then
    case "$status" in
      ok) printf '%s %s - %s: %s\n' "$(_gos_color_text 32 '✓')" "$(_gos_color_text 32 "$status")" "$name" "$message" ;;
      warn) printf '%s %s - %s: %s\n' "$(_gos_color_text 33 '!')" "$(_gos_color_text 33 "$status")" "$name" "$message" ;;
      problem) printf '%s %s - %s: %s\n' "$(_gos_color_text 31 '✗')" "$(_gos_color_text 31 "$status")" "$name" "$message" ;;
      *) printf '%s - %s: %s\n' "$status" "$name" "$message" ;;
    esac
  else
    printf '%s - %s: %s\n' "$status" "$name" "$message"
  fi
  if [ -n "$fix" ]; then
    printf 'fix - %s\n' "$fix"
  fi
}

_gos_parent_writable_or_sudo() {
  local dir="$1" parent
  parent=$(_gos_existing_parent_for "$dir")

  [ -w "$parent" ] && return 0
  [ "$(_gos_os)" != "windows" ] && command -v sudo &>/dev/null && return 0
  return 1
}

_gos_doctor_record_fix() {
  local item="$1"

  if [ -n "${GOS_DOCTOR_FIXED_JSON:-}" ]; then
    GOS_DOCTOR_FIXED_JSON="${GOS_DOCTOR_FIXED_JSON},"
  fi
  GOS_DOCTOR_FIXED_JSON="${GOS_DOCTOR_FIXED_JSON}$(_gos_json_string "$item")"
  GOS_DOCTOR_FIXED_LINES="${GOS_DOCTOR_FIXED_LINES}${item}"$'\n'
}

_gos_doctor_apply_fixes() {
  local cache_dir_valid="$1" install_parent path_setup
  install_parent=$(_gos_dirname "$GOS_INSTALL_DIR")

  # This is a handled probe, not the command's failure. Isolate its error
  # state just like the other doctor validators captured in substitutions.
  if ! (_gos_validate_install_dir "$GOS_INSTALL_DIR") >/dev/null 2>&1; then
    _gos_warning "GOS_INSTALL_DIR is invalid; not creating its parent."
  elif [ ! -d "$install_parent" ]; then
    if _gos_ensure_dir "$install_parent"; then
      _gos_doctor_record_fix "created install parent: ${install_parent}"
    else
      _gos_warning "could not create install parent: ${install_parent}"
    fi
  fi

  if [ "$cache_dir_valid" = "true" ] && [ ! -d "$GOS_CACHE_DIR" ]; then
    if mkdir -p "$GOS_CACHE_DIR" 2>/dev/null; then
      _gos_doctor_record_fix "created cache dir: ${GOS_CACHE_DIR}"
    else
      _gos_warning "could not create cache dir: ${GOS_CACHE_DIR}"
    fi
  fi

  path_setup=$(_gos_path_setup_line posix)
  GOS_DOCTOR_PATH_SETUP="$path_setup"
}

# True when $1 is one line of `go version` output from a runnable toolchain.
# runtime.Version permits vendor/development suffixes and experiment metadata.
# Every class is ASCII under the C locale, so control, C1 and other non-ASCII
# bytes are rejected instead of being echoed into the text or JSON report.
_gos_go_version_output_is_valid() {
  local LC_ALL=C
  local fast_pattern='^go version go[0-9]+(\.[0-9]+(\.[0-9]+)?((rc|beta)[0-9]+)?)? [a-z0-9]+/[a-z0-9]+$'
  if [[ "$1" =~ $fast_pattern ]]; then
    return 0
  fi
  local pattern='^go version (go[0-9]+(\.[0-9]+(\.[0-9]+)?((rc|beta)[0-9]+)?)?(-[[:graph:]]+)?( [[:print:]]+)?|devel [[:print:]]+) [a-z0-9]+/[a-z0-9]+$'
  # Git Bash's C locale still classifies bytes above 0x7e as printable, so
  # reject anything outside printable ASCII byte-wise before the pattern.
  [ -z "$(printf '%s' "$1" | LC_ALL=C tr -d ' -~')" ] || return 1
  [[ "$1" =~ $pattern ]]
}

_gos_doctor_check_lock() {
  local check_name="$1" lock_dir="$2" none_msg="$3" held_prefix="$4" noun="$5"
  local raw rest state pid host
  raw=$(_gos_lock_state "$lock_dir")
  state="${raw%%|*}"
  rest="${raw#*|}"
  pid="${rest%%|*}"
  host="${rest#*|}"
  case "$state" in
    none) _gos_doctor_check "ok" "$check_name" "$none_msg" ;;
    held) _gos_doctor_check "ok" "$check_name" "${held_prefix} (pid ${pid:-unknown})" ;;
    unknown) _gos_doctor_check "warn" "$check_name" "a ${noun} at ${lock_dir} is owned by host ${host:-unknown} (pid ${pid:-unknown}) and cannot be verified locally" "Verify no gos operation is running on ${host:-that host} before removing ${lock_dir}." ;;
    unreadable) _gos_doctor_check "warn" "$check_name" "${lock_dir} cannot be read, which blocks mutating commands" "Check permissions or inspect ${lock_dir} with sudo before removing it." ;;
    *) _gos_doctor_check "warn" "$check_name" "a stale ${noun} at ${lock_dir} blocks mutating commands" "Remove it if no gos install/update is active: rm -rf \"${lock_dir}\"" ;;
  esac
}

cmd_doctor() {
  local go_status
  local os arch macos_version raw_os raw_arch arch_error arch_note rosetta install_error mirror_error versions_error feed_ttl_error cache_dir_error go_path go_version go_valid go_bin arg selector="" doctor_fix="false" cache_dir_valid="true"
  GOS_DOCTOR_PROBLEMS=0
  GOS_DOCTOR_WARNINGS=0
  GOS_DOCTOR_JSON_ITEMS=""
  GOS_DOCTOR_FIXED_JSON=""
  GOS_DOCTOR_FIXED_LINES=""
  GOS_DOCTOR_PATH_SETUP=""

  for arg in "$@"; do
    case "$arg" in
      --json) GOS_OUTPUT_JSON=1 ;;
      --fix) doctor_fix="true" ;;
      *)
        _gos_fail usage "unexpected argument: ${arg}"
        return 1
        ;;
    esac
  done

  # Validate every path before --fix performs filesystem writes. In particular,
  # an invalid relative cache path must be reported, not created under PWD.
  if ! cache_dir_error=$(_gos_validate_cache_dir 2>&1); then
    cache_dir_valid="false"
  fi

  if [ "$doctor_fix" = "true" ]; then
    _gos_doctor_apply_fixes "$cache_dir_valid"
  fi

  _gos_init_os
  _gos_init_macos_version
  os=$(_gos_os)
  macos_version=$(_gos_macos_version)
  raw_os=$(uname -s)
  raw_arch=$(uname -m)
  rosetta="false"
  arch_note=""
  if [ "$os" = "darwin" ] && [ "$raw_arch" = "x86_64" ] && _gos_is_rosetta; then
    rosetta="true"
    arch_note="running under Rosetta 2"
  fi
  [ -z "${GOS_ARCH:-}" ] || arch_note="overridden by GOS_ARCH=${GOS_ARCH}${arch_note:+; ${arch_note}}"
  if ! arch_error=$(_gos_validate_arch 2>&1); then
    arch="unsupported"
    _gos_doctor_check "problem" "platform" "$arch_error" "Unset GOS_ARCH or set it to one of: $(_gos_supported_arches_list)."
  else
    _gos_init_arch
    arch=$(_gos_arch)
    if [ "$os" = "unsupported" ] || [ "$arch" = "unsupported" ]; then
      _gos_doctor_check "problem" "platform" "unsupported platform detected: ${raw_os}/${raw_arch}" "Open an issue with the detected OS and architecture before installing Go."
    else
      _gos_doctor_check "ok" "platform" "detected ${os}/${arch}${macos_version:+ (macOS ${macos_version})} from ${raw_os}/${raw_arch}${arch_note:+ (${arch_note})}"
    fi
  fi

  if install_error=$(_gos_validate_install_dir "$GOS_INSTALL_DIR" 2>&1); then
    if [ -d "$GOS_INSTALL_DIR" ] && [ -w "$GOS_INSTALL_DIR" ]; then
      _gos_doctor_check "ok" "install-dir" "${GOS_INSTALL_DIR} exists and is writable"
    elif _gos_parent_writable_or_sudo "$GOS_INSTALL_DIR"; then
      _gos_doctor_check "ok" "install-dir" "${GOS_INSTALL_DIR} can be created or updated"
    else
      _gos_doctor_check "problem" "install-dir" "${GOS_INSTALL_DIR} is not writable and sudo is unavailable" "Use GOS_INSTALL_DIR under your home directory or install sudo."
    fi

    if ! _gos_check_tree_ownership "$GOS_INSTALL_DIR"; then
      _gos_doctor_check "warn" "install-ownership" "$_gos_ownership_problem" "$_gos_ownership_fix"
    fi
  else
    _gos_doctor_check "problem" "install-dir" "$install_error" "Set GOS_INSTALL_DIR to a safe path whose basename contains go."
  fi

  go_path=""
  go_version=""
  go_valid="false"
  local active_go_ver=""
  if go_path=$(command -v go 2>/dev/null); then
    # Probe only the runtime on PATH, without Go's automatic toolchain download.
    # Finding an executable is not evidence that it can actually run.
    go_status=0
    go_version=$(_gos_run_go_version go 2>/dev/null) || go_status=$?
    # A final CR is the Windows CRLF terminator; embedded control bytes are invalid.
    go_version="${go_version%$'\r'}"
    if [ "$go_status" -ne 0 ]; then
      _gos_doctor_check "problem" "go" "${go_path}: go version failed (exit ${go_status})" "Check PATH and repair or reinstall the Go runtime at ${go_path}; then rerun gos doctor."
    elif ! _gos_go_version_output_is_valid "$go_version"; then
      _gos_doctor_check "problem" "go" "${go_path}: unrecognized go version output" "Check PATH and repair or reinstall the Go runtime at ${go_path}; then rerun gos doctor."
    else
      go_valid="true"
      _gos_doctor_check "ok" "go" "${go_path} reports: ${go_version}"
      active_go_ver=$(_gos_extract_go_version "$go_version") || active_go_ver=""
      if [ "$os" = "darwin" ] && [ -n "$macos_version" ] && [ -n "$active_go_ver" ]; then
        if ! _gos_platform_supports "$active_go_ver"; then
          _gos_doctor_check "warn" "macos-version" "active go${active_go_ver} requires macOS ${_GOS_REQUIRED_MACOS} or later; this machine runs macOS ${macos_version}" "Upgrade macOS or switch to a supported Go release with gos latest."
        fi
      fi
    fi
  else
    _gos_doctor_check "problem" "go" "go is not on PATH" "Run gos latest or add ${GOS_INSTALL_DIR}/bin to PATH after installing Go."
  fi

  local support_minors="" support_newest="" support_older="" versions_dir_valid="false"
  if _gos_versions_dir_is_valid; then
    versions_dir_valid="true"
  fi
  if [ -n "$active_go_ver" ] || [ "$versions_dir_valid" = "true" ]; then
    support_minors=$(_gos_supported_minors) || support_minors=""
    if [ -n "$support_minors" ]; then
      support_newest="${support_minors%%|*}"
      support_older="${support_minors#*|}"
      support_older="${support_older%|stale}"
    fi
  fi

  if [ -n "$active_go_ver" ]; then
    local support_status="unknown" support_minor=""
    support_status=$(_gos_version_support "$active_go_ver" "$support_minors")
    if [ "$support_status" = "unsupported" ]; then
      support_minor=$(_gos_version_minor_line "$active_go_ver")
      _gos_doctor_check "warn" "support" \
        "Go ${support_minor} (active: go${active_go_ver}) no longer receives security patches (supported: ${support_newest}, ${support_older})" \
        "Upgrade with: gos latest (or gos install ${support_older})"
    elif [ "$support_status" = "supported" ]; then
      _gos_doctor_check "ok" "support" \
        "go${active_go_ver} receives security patches (supported: ${support_newest}, ${support_older})"
    else
      _gos_doctor_check "ok" "support" \
        "support status unknown (no fresh feed metadata; run 'gos check' or 'gos list' to refresh)"
    fi
  fi

  # Resolved here so inactive-support can mark the pin; `project` reports it.
  local doctor_project_resolved="" doctor_project_status=0 doctor_project_version="" doctor_project_source="" doctor_project_installed=""
  doctor_project_resolved=$(_gos_resolve_project_version "$PWD" 2>/dev/null) || doctor_project_status=$?
  if [ "$doctor_project_status" -eq 0 ] && [ -n "$doctor_project_resolved" ]; then
    doctor_project_version="${doctor_project_resolved%%|*}"
    doctor_project_source="${doctor_project_resolved#*|*|}"
    doctor_project_version="${doctor_project_version#go}"
    doctor_project_installed="$doctor_project_version"
    if _gos_versions_mode; then
      doctor_project_installed=$(_gos_resolve_installed_version "$doctor_project_version")
    fi
  fi

  if [ "$versions_dir_valid" = "true" ]; then
    local inactive_rollback_dir="" installed_versions="" installed_ver="" inactive_ver_dir="" inactive_status="" inactive_marks=""
    local inactive_count=0 unsupported_count=0 unknown_count=0 unsupported_list="" removable="" unknown_reason="pre-release"
    inactive_rollback_dir=$(_gos_rollback_dir)
    installed_versions=$(_gos_installed_versions | _gos_sort_versions) || installed_versions=""
    while IFS= read -r installed_ver; do
      [ -n "$installed_ver" ] || continue
      inactive_ver_dir=$(_gos_version_dir_for "$installed_ver")
      if [ "$GOS_INSTALL_DIR" -ef "$inactive_ver_dir" ]; then
        continue
      fi
      if [ -n "$active_go_ver" ] && [ "$installed_ver" = "$active_go_ver" ]; then
        continue
      fi
      inactive_count=$((inactive_count + 1))
      inactive_status=$(_gos_version_support "$installed_ver" "$support_minors")
      # As in `gos list --supported`, an rc or beta in the window is not supported.
      case "${inactive_status}:${installed_ver}" in
        supported:*rc* | supported:*beta*)
          _gos_go_version_is_newer "$(_gos_version_minor_line "$installed_ver")" "$support_newest" || inactive_status="unknown"
          ;;
      esac
      case "$inactive_status" in
        unsupported)
          unsupported_count=$((unsupported_count + 1))
          inactive_marks=""
          [ "$installed_ver" != "$doctor_project_installed" ] || inactive_marks=" (pinned here)"
          [ ! "$inactive_rollback_dir" -ef "$inactive_ver_dir" ] || inactive_marks="${inactive_marks} (rollback)"
          [ -n "${inactive_marks}${removable}" ] || removable="$installed_ver"
          unsupported_list="${unsupported_list:+${unsupported_list}, }go${installed_ver}${inactive_marks}"
          ;;
        unknown)
          unknown_count=$((unknown_count + 1))
          ;;
      esac
    done <<<"$installed_versions"
    if [ "$inactive_count" -gt 0 ]; then
      if [ "$unsupported_count" -gt 0 ]; then
        _gos_doctor_check "warn" "inactive-support" \
          "${unsupported_count} inactive Go toolchain(s) no longer receive security patches: ${unsupported_list} (supported: ${support_newest}, ${support_older})" \
          "${removable:+Remove with: gos uninstall ${removable}}"
      elif [ "$unknown_count" -gt 0 ]; then
        case "$support_minors" in
          '' | *'|stale') unknown_reason="no fresh feed metadata; run 'gos check' or 'gos list' to refresh" ;;
        esac
        _gos_doctor_check "ok" "inactive-support" \
          "inactive support status unknown for ${unknown_count} toolchain(s) (${unknown_reason})"
      else
        _gos_doctor_check "ok" "inactive-support" \
          "all ${inactive_count} inactive Go toolchain(s) receive security patches (supported: ${support_newest}, ${support_older})"
      fi
    fi
  fi

  go_bin="${GOS_INSTALL_DIR}/bin"
  if [ -d "$go_bin" ]; then
    # Judge what is left where no pin applies: a project entry hides it.
    _gos_check_path_go "$(_gos_path_without_project)"
    case "${go_path%/*}" in
      "") ;;
      "${GOS_DIRENV_BIN:-}") selector="direnv" ;;
      "${GOS_AUTO_BIN:-}") selector="gos env --auto" ;;
    esac
    case "$_gos_path_state" in
      ok) _gos_doctor_check "ok" "path-order" "PATH resolves go from ${go_path%/*}${selector:+ (set by ${selector})}" ;;
      missing) _gos_doctor_check "problem" "path-order" "${go_bin} exists but go is not on PATH${selector:+ outside the pinned project}" "Add ${go_bin} to PATH." ;;
      *) _gos_doctor_check "problem" "path-order" "${selector:+outside the pinned project, }PATH resolves go from ${_gos_path_go}, not ${go_bin}" "Put ${go_bin} before other Go installations in PATH." ;;
    esac
  else
    _gos_doctor_check "warn" "path-order" "${go_bin} does not exist yet"
  fi

  if [ "$os" = "darwin" ] && [ "${GOS_ARCH:-}" != "amd64" ]; then
    local hw_arm64="" managed_go_version=""
    if [ "$raw_arch" = "arm64" ] || [ "$rosetta" = "true" ]; then
      hw_arm64="1"
    else
      hw_arm64=$(_gos_sysctl -n hw.optional.arm64 2>/dev/null) || hw_arm64=""
    fi
    if [ "$hw_arm64" = "1" ]; then
      if _gos_path_is_managed "$go_path"; then
        [ "$go_valid" = "true" ] && managed_go_version="$go_version"
      elif [ -x "${go_bin}/go" ] && _gos_install_dir_is_valid; then
        managed_go_version=$(_gos_run_go_version "${go_bin}/go" 2>/dev/null) || managed_go_version=""
        managed_go_version="${managed_go_version%$'\r'}"
        _gos_go_version_output_is_valid "$managed_go_version" || managed_go_version=""
      fi
      case "$managed_go_version" in
        *' darwin/amd64')
          managed_go_version=$(_gos_extract_go_version "$managed_go_version") || managed_go_version=""
          if [ -z "$managed_go_version" ] || _gos_has_darwin_arm64 "$managed_go_version"; then
            _gos_doctor_check "warn" "go-arch" \
              "active managed go is darwin/amd64 on Apple Silicon" \
              "Reinstall native arm64 Go with: GOS_ARCH=arm64 gos install <version>."
          fi
          ;;
      esac
    fi
  fi

  # Informational: since Go 1.21, GOTOOLCHAIN (from the env, go.env, or
  # `go env -w`) can make `go` run a different toolchain per module than the one
  # gos manages on PATH. Surfacing both env and effective config explains a
  # surprising `go version` and shows how to pin GOTOOLCHAIN=local.
  if [ -n "${GOTOOLCHAIN:-}" ] && [ "${GOTOOLCHAIN}" != "local" ]; then
    _gos_doctor_check "warn" "gotoolchain" "GOTOOLCHAIN=${GOTOOLCHAIN} may run a per-module toolchain instead of the go on PATH" "This composes with gos; set GOTOOLCHAIN=local to always use the managed go, or leave it for automatic per-module switching."
  elif [ -z "${GOTOOLCHAIN:-}" ]; then
    local probe_go="" effective_toolchain=""
    if [ -x "${go_bin}/go" ]; then
      probe_go="${go_bin}/go"
    elif [ -x "${go_bin}/go.exe" ]; then
      probe_go="${go_bin}/go.exe"
    elif [ -n "${go_path:-}" ] && [ -x "$go_path" ]; then
      probe_go="$go_path"
    fi
    if [ -n "$probe_go" ]; then
      effective_toolchain=$(_gos_run_go_env_gotoolchain "$probe_go" 2>/dev/null) || effective_toolchain=""
      effective_toolchain="${effective_toolchain%$'\r'}"
    fi
    if _gos_gotoolchain_is_overriding "$effective_toolchain"; then
      _gos_doctor_check "warn" "gotoolchain" "effective GOTOOLCHAIN=${effective_toolchain} (from go.env or go env -w) may run a per-module toolchain instead of the go on PATH" "This composes with gos; export GOTOOLCHAIN=local (or run 'go env -w GOTOOLCHAIN=local') to always use the managed go, or leave it for automatic per-module switching."
    else
      _gos_doctor_check "ok" "gotoolchain" "GOTOOLCHAIN does not override the managed go"
    fi
  else
    _gos_doctor_check "ok" "gotoolchain" "GOTOOLCHAIN does not override the managed go"
  fi

  local doctor_gowork_found="" doctor_gowork_file=""
  if [ -n "${GOWORK:-}" ] && [ "${GOWORK}" != "off" ] && [ "${GOWORK}" != "auto" ]; then
    if ! _gos_find_go_work "$PWD" >/dev/null 2>&1; then
      _gos_doctor_check "warn" "gowork" "GOWORK=${GOWORK} is not an absolute path to a readable file; workspace resolution falls back to other manifests" "Point GOWORK at a readable go.work file, set GOWORK=off, or unset it."
    fi
  elif [ "${GOWORK:-}" != "off" ] && doctor_gowork_found=$(_gos_find_go_work "$PWD" 2>/dev/null); then
    doctor_gowork_file="${doctor_gowork_found#*|}"
    if [ ! -r "$doctor_gowork_file" ]; then
      _gos_doctor_check "warn" "gowork" "${doctor_gowork_file} is not readable" "Fix file permissions on ${doctor_gowork_file} or set GOWORK=off."
    fi
  fi

  if [ "$doctor_project_status" -eq 0 ] && [ -n "$doctor_project_resolved" ]; then
    if [ "$doctor_project_installed" != "$doctor_project_version" ]; then
      _gos_doctor_check "ok" "project" "project requests go${doctor_project_version} (from ${doctor_project_source}), resolves to installed go${doctor_project_installed}"
    else
      _gos_doctor_check "ok" "project" "project requests go${doctor_project_version} (from ${doctor_project_source})"
    fi
  elif [ "$doctor_project_status" -eq 3 ]; then
    doctor_project_version="${doctor_project_resolved%%$'\n'*}"
    doctor_project_source="${doctor_project_resolved#*$'\n'}"
    _gos_doctor_check "warn" "project" "project manifest ${doctor_project_source} has an unrecognized Go version '${doctor_project_version}'" "Fix the Go version in ${doctor_project_source}."
  elif [ "$doctor_project_status" -eq 2 ] && [ -n "$doctor_project_resolved" ]; then
    local doctor_project_hint="Add a valid Go version to ${doctor_project_resolved}."
    [ ! -e "$doctor_project_resolved" ] || [ -r "$doctor_project_resolved" ] \
      || doctor_project_hint="Make ${doctor_project_resolved} readable."
    _gos_doctor_check "warn" "project" "$(_gos_unread_manifest_message "$doctor_project_resolved")" "$doctor_project_hint"
  fi

  if command -v curl &>/dev/null; then
    _gos_doctor_check "ok" "download" "curl is available"
  elif command -v wget &>/dev/null; then
    if _gos_wget_supports_strict_tls; then
      _gos_doctor_check "ok" "download" "wget is available"
    else
      _gos_doctor_check "problem" "download" "wget on PATH lacks --https-only/--secure-protocol (BusyBox wget?)" "Install curl or GNU wget."
    fi
  else
    _gos_doctor_check "problem" "download" "neither curl nor wget is available" "Install curl or wget."
  fi

  # Report only variable names: URLs may contain credentials, tokens or paths.
  # This is configuration, not proof a request used a proxy (NO_PROXY/config
  # files may override it). curl prefers lowercase; wget uses https_proxy.
  local proxy_name=""
  if command -v curl &>/dev/null; then
    if [ -n "${https_proxy:-}" ]; then
      proxy_name="https_proxy"
    elif [ -n "${HTTPS_PROXY:-}" ]; then
      proxy_name="HTTPS_PROXY"
    elif [ -n "${all_proxy:-}" ]; then
      proxy_name="all_proxy"
    elif [ -n "${ALL_PROXY:-}" ]; then
      proxy_name="ALL_PROXY"
    fi
  elif command -v wget &>/dev/null && [ -n "${https_proxy:-}" ]; then
    proxy_name="https_proxy"
  fi
  if [ -n "$proxy_name" ]; then
    _gos_doctor_check "ok" "proxy" "HTTPS proxy configured via ${proxy_name} (value hidden; no_proxy/NO_PROXY and downloader configuration may exempt hosts)"
  fi

  if [ -n "$GOS_DOWNLOAD_MIRROR" ]; then
    if mirror_error=$(_gos_validate_mirror 2>&1); then
      _gos_doctor_check "ok" "mirror" "custom HTTPS mirror configured via GOS_DOWNLOAD_MIRROR (value hidden)"
    else
      _gos_doctor_check "problem" "mirror" "$mirror_error" "Set GOS_DOWNLOAD_MIRROR to an https:// base URL without a query or fragment, or unset it."
    fi
  fi

  if _gos_versions_mode; then
    if versions_error=$(_gos_validate_versions_dir 2>&1); then
      _gos_doctor_check "ok" "versions-dir" "side-by-side installs under ${GOS_VERSIONS_DIR}"
    else
      _gos_doctor_check "problem" "versions-dir" "$versions_error" "Set GOS_VERSIONS_DIR to a safe absolute path or unset it."
    fi
  fi

  if feed_ttl_error=$(_gos_validate_feed_ttl 2>&1); then
    _gos_doctor_check "ok" "feed-ttl" "discovery cache TTL is ${GOS_FEED_TTL} second(s)"
  else
    _gos_doctor_check "problem" "feed-ttl" "$feed_ttl_error" "Set GOS_FEED_TTL to a non-negative integer number of seconds."
  fi

  local lock_wait_error
  if lock_wait_error=$(_gos_validate_lock_wait 2>&1); then
    _gos_doctor_check "ok" "lock-wait" "mutation lock wait is ${GOS_LOCK_WAIT} second(s)"
  else
    _gos_doctor_check "problem" "lock-wait" "$lock_wait_error" "Set GOS_LOCK_WAIT to a non-negative integer number of seconds."
  fi

  if [ "$cache_dir_valid" = "true" ]; then
    _gos_doctor_check "ok" "cache-dir" "archives and feed metadata cache under ${GOS_CACHE_DIR}"
  else
    _gos_doctor_check "problem" "cache-dir" "$cache_dir_error" "Set GOS_CACHE_DIR to a safe absolute path or unset it."
  fi

  # Crash residue and the lock are diagnosable state, so doctor reports them
  # like status does. Neither is a "problem": an interrupted install left the
  # backup on purpose, and a held lock means another gos is simply running.
  local orphan doctor_orphans=0 doctor_staging=0 doctor_covered=0 doctor_residue="" doctor_residue_fix="Remove them with: gos prune --rollback"
  while IFS= read -r -d '' orphan; do
    doctor_orphans=$((doctor_orphans + 1))
  done < <(_gos_orphaned_backups)
  while IFS= read -r -d '' orphan; do
    case "$orphan" in
      'orphaned|'*) doctor_staging=$((doctor_staging + 1)) ;;
      *) doctor_covered=$((doctor_covered + 1)) ;;
    esac
  done < <(_gos_staging_dirs)
  [ "$doctor_orphans" -eq 0 ] || doctor_residue="${doctor_orphans} orphaned backup(s)"
  if [ "$doctor_staging" -gt 0 ]; then
    doctor_residue="${doctor_residue:+${doctor_residue} and }${doctor_staging} orphaned staging dir(s)"
    doctor_residue_fix="${doctor_residue_fix}, which also removes the rollback copy. To keep it, run gos prune: it prints the command that removes each staging directory."
  fi
  if [ -n "$doctor_residue" ]; then
    _gos_doctor_check "warn" "residue" "${doctor_residue} from interrupted installs are using disk space" "$doctor_residue_fix"
  elif [ "$doctor_covered" -gt 0 ]; then
    _gos_doctor_check "ok" "residue" "no orphaned backups; ${doctor_covered} staging dir(s) kept by a gos lock (in use, or left by a killed install)"
  else
    _gos_doctor_check "ok" "residue" "no orphaned backups or staging directories from interrupted installs"
  fi

  _gos_doctor_check_lock "lock" "$(_gos_lock_dir)" \
    "no gos operation lock is present" \
    "another gos operation is running" \
    "lock"

  if _gos_versions_dir_is_valid; then
    _gos_doctor_check_lock "versions-lock" "$(_gos_versions_lock_dir)" \
      "no gos versions lock is present" \
      "another gos operation is using ${GOS_VERSIONS_DIR}" \
      "versions lock"
  fi

  if _gos_has_checksum_parser; then
    _gos_doctor_check "ok" "checksum-metadata" "jq or python3 is available"
  elif _gos_require_checksum; then
    _gos_doctor_check "problem" "checksum-metadata" "GOS_REQUIRE_CHECKSUM=1 but jq/python3 is missing" "Install jq or python3."
  else
    _gos_doctor_check "warn" "checksum-metadata" "jq/python3 is missing; checksum metadata cannot be parsed"
  fi

  local checksum_policy_error
  if checksum_policy_error=$(_gos_validate_checksum_policy 2>&1); then
    if [ "${GOS_ALLOW_UNVERIFIED:-}" = "1" ]; then
      _gos_doctor_check "warn" "checksum-policy" "GOS_ALLOW_UNVERIFIED=1 is set; installs may skip checksum verification" "Unset GOS_ALLOW_UNVERIFIED to restore fail-closed checksum verification."
    else
      _gos_doctor_check "ok" "checksum-policy" "GOS_REQUIRE_CHECKSUM is valid"
    fi
  else
    _gos_doctor_check "problem" "checksum-policy" "$checksum_policy_error" "Unset GOS_REQUIRE_CHECKSUM or set it to 1 or feed (and do not combine it with GOS_ALLOW_UNVERIFIED=1)."
  fi

  local verify_policy_error
  if verify_policy_error=$(_gos_validate_verify_policy 2>&1); then
    if [ "${GOS_VERIFY:-}" != "sumdb" ] || _gos_sumdb_python >/dev/null; then
      _gos_doctor_check "ok" "verify-policy" "GOS_VERIFY is valid"
    elif [ "${GOS_REQUIRE_SUMDB_SIGNATURE:-}" = "1" ]; then
      _gos_doctor_check "problem" "verify-policy" "GOS_REQUIRE_SUMDB_SIGNATURE=1 but python3 is missing or does not work" "$_GOS_SUMDB_PYTHON_HINT"
    elif [ "$(_gos_url_host "$(_gos_sumdb_base_url)")" != "sum.golang.org" ]; then
      _gos_doctor_check "warn" "verify-policy" "GOS_SUMDB_URL is not authenticated: its signature cannot be checked without a working python3" "$_GOS_SUMDB_PYTHON_HINT"
    else
      _gos_doctor_check "ok" "verify-policy" "GOS_VERIFY is valid; the sumdb signature will not be checked without a working python3"
    fi
  else
    _gos_doctor_check "problem" "verify-policy" "$verify_policy_error" "Unset GOS_VERIFY or set it to sumdb with https:// GOS_SUMDB_URL and GOS_GOPROXY_URL, keeping credentials in ~/.netrc. GOS_REQUIRE_SUMDB_SIGNATURE must be unset, 0 or 1, and 1 needs GOS_VERIFY=sumdb."
  fi

  local platform_policy_error
  if [ -n "${GOS_ALLOW_UNSUPPORTED_OS:-}" ]; then
    if platform_policy_error=$(_gos_validate_platform_policy 2>&1); then
      if _gos_allow_unsupported_os; then
        _gos_doctor_check "warn" "platform-policy" "GOS_ALLOW_UNSUPPORTED_OS=1 is set; macOS minimum-version checks are bypassed" "Unset GOS_ALLOW_UNSUPPORTED_OS to restore macOS minimum-version enforcement."
      fi
    else
      _gos_doctor_check "problem" "platform-policy" "$platform_policy_error" "Unset GOS_ALLOW_UNSUPPORTED_OS or set it to 0 or 1."
    fi
  fi

  local attestation_policy_error
  if attestation_policy_error=$(_gos_validate_attestation_policy 2>&1); then
    _gos_doctor_check "ok" "attestation-policy" "GOS_REQUIRE_ATTESTATION is valid"
  else
    _gos_doctor_check "problem" "attestation-policy" "$attestation_policy_error" "Unset GOS_REQUIRE_ATTESTATION or set it to 0 or 1."
  fi

  # Actually hash something, so a present-but-broken tool — a shasum missing a
  # Perl module, a wrong-arch binary — is caught here instead of only when an
  # install later fails.
  local hash_tool hash_out="" hash_hex_pattern='^[0-9a-fA-F]{64}$'
  if hash_tool=$(_gos_sha256_tool); then
    # shellcheck disable=SC2086
    hash_out=$(printf 'gos' | $hash_tool 2>/dev/null | cut -d' ' -f1) || hash_out=""
  fi
  if [[ "$hash_out" =~ $hash_hex_pattern ]]; then
    _gos_doctor_check "ok" "checksum-hash" "SHA256 hash tool is available"
  elif [ "${GOS_ALLOW_UNVERIFIED:-}" = "1" ] && ! _gos_require_checksum; then
    _gos_doctor_check "warn" "checksum-hash" "no working SHA256 tool found; downloads cannot be locally hashed"
  else
    _gos_doctor_check "problem" "checksum-hash" "no working SHA256 tool is available; installs fail closed without one" "Install sha256sum, shasum, or BSD sha256."
  fi

  if [ "$os" = "windows" ]; then
    if command -v unzip &>/dev/null || command -v tar &>/dev/null || { command -v powershell.exe &>/dev/null && command -v cygpath &>/dev/null; }; then
      _gos_doctor_check "ok" "extract" "Windows zip extraction tool is available"
    else
      _gos_doctor_check "problem" "extract" "no Windows extraction tool is available" "Install unzip, tar, or Git for Windows with PowerShell access."
    fi
  elif command -v tar &>/dev/null; then
    _gos_doctor_check "ok" "extract" "tar is available"
  else
    _gos_doctor_check "problem" "extract" "tar is not available" "Install tar."
  fi

  local script_dir self_path
  # Resolve symlinks (a symlinked gos on PATH is common for git-clone
  # installs) so the completions check looks next to the real script.
  if self_path=$(_gos_self_path); then
    script_dir=$(_gos_dirname "$self_path")
    if [ -f "${script_dir}/completions/gos.bash" ] && [ -f "${script_dir}/completions/gos.zsh" ] && [ -f "${script_dir}/completions/gos.fish" ]; then
      _gos_doctor_check "ok" "completions" "Bash, Zsh, and Fish completion files are present"
    else
      _gos_doctor_check "warn" "completions" "one or more completion files are missing" "Run gos completions <bash|zsh|fish> to write or source an embedded completion script."
    fi
  else
    # No on-disk script path (e.g. run from stdin: curl ... | bash -s doctor).
    _gos_doctor_check "warn" "completions" "cannot locate the gos script on disk to check completions" "After installing gos, run gos completions <bash|zsh|fish> to write or source an embedded completion script."
  fi

  if _gos_json_enabled; then
    if [ "$GOS_DOCTOR_PROBLEMS" -gt 0 ]; then
      printf '{"status":"problem","problems":%s,"warnings":%s,"checks":[%s]' "$GOS_DOCTOR_PROBLEMS" "$GOS_DOCTOR_WARNINGS" "$GOS_DOCTOR_JSON_ITEMS"
    else
      printf '{"status":"ok","problems":0,"warnings":%s,"checks":[%s]' "$GOS_DOCTOR_WARNINGS" "$GOS_DOCTOR_JSON_ITEMS"
    fi
    if [ "$doctor_fix" = "true" ]; then
      printf ',"fixed":[%s],"path_setup":' "$GOS_DOCTOR_FIXED_JSON"
      _gos_json_string "$GOS_DOCTOR_PATH_SETUP"
    fi
    printf '}\n'
    GOS_JSON_REPORT_EMITTED=1
  elif [ "$doctor_fix" = "true" ]; then
    if [ -n "$GOS_DOCTOR_FIXED_LINES" ]; then
      while IFS= read -r arg; do
        [ -n "$arg" ] && printf 'fix - %s\n' "$arg"
      done <<EOF
$GOS_DOCTOR_FIXED_LINES
EOF
    else
      printf 'fix - no safe automatic fixes needed\n'
    fi
    printf 'fix - shell setup: %s\n' "$GOS_DOCTOR_PATH_SETUP"
  fi

  [ "$GOS_DOCTOR_PROBLEMS" -eq 0 ]
}

cmd_version() {
  _gos_set_json_from_args "$@" || return 1
  if _gos_json_enabled; then
    printf '{"gos_version":'
    _gos_json_string "$GOS_VERSION"
    printf '}\n'
    return 0
  fi

  echo "gos v${GOS_VERSION}"
}

# gos-completions:bash:begin
_gos_completion_bash() {
  cat <<'GOS_COMPLETION_BASH'
#!/usr/bin/env bash
# Bash completion for gos

_gos_completions() {
  local cur="${COMP_WORDS[COMP_CWORD]}"
  # gos-commands:bash:begin
  local fallback_commands="latest install rollback uninstall use pin run each bisect check current list platforms status which verify prune doctor env completions self-update self-verify self-uninstall version help"
  # gos-commands:bash:end
  local commands="$fallback_commands"
  local cmd_index=1 cmd words="" line slot
  local versions=""

  if command -v gos >/dev/null 2>&1; then
    commands="$(gos __commands 2>/dev/null || printf '%s\n' "$fallback_commands")"
  fi

  # A leading --json shifts the command to the next position (gos --json list).
  if [ "${COMP_WORDS[1]:-}" = "--json" ]; then
    cmd_index=2
  fi

  COMPREPLY=()
  if [ "$COMP_CWORD" -le "$cmd_index" ]; then
    words="$commands"
    if [ "$cmd_index" -eq 1 ]; then
      words="$words --json"
    fi
  else
    cmd="${COMP_WORDS[$cmd_index]:-}"
    case "$cmd" in
      latest)
        words="--pre --json"
        ;;
      prune)
        words="--rollback --dry-run --json"
        ;;
      self-uninstall)
        words="--dry-run --all"
        ;;
      bisect)
        if [ "${COMP_WORDS[$((COMP_CWORD - 1))]:-}" = "--good" ] || [ "${COMP_WORDS[$((COMP_CWORD - 1))]:-}" = "--bad" ]; then
          if command -v gos >/dev/null 2>&1; then
            versions=$(gos __versions --remote-cached 2>/dev/null || true)
          fi
          words="$versions"
        elif [ "${COMP_WORDS[$((COMP_CWORD - 1))]:-}" = "--toolchain" ]; then
          words="local inherit"
          [ "$cur" != "=" ] || cur=""
        elif [ "${COMP_WORDS[$((COMP_CWORD - 1))]:-}" = "=" ] && [ "${COMP_WORDS[$((COMP_CWORD - 2))]:-}" = "--toolchain" ]; then
          words="local inherit"
        elif [[ "$cur" == --toolchain=* ]]; then
          words="--toolchain=local --toolchain=inherit"
        else
          words="--good --bad --pre --toolchain --"
        fi
        ;;
      install | platforms)
        if command -v gos >/dev/null 2>&1; then
          versions=$(gos __versions --remote-cached 2>/dev/null || true)
        fi
        words="--from-file --sha256 --pre --json latest $versions"
        [ "$cmd" = "platforms" ] && words="--json $versions"
        ;;
      run | each)
        # Slot after the command is the version (or a bare -- for run's
        # project mode); for each, leading --toolchain options may precede it.
        # The slot after that (past an optional --) is the command to run,
        # then its arguments as files.
        slot=$((cmd_index + 1))
        if [ "$cmd" = "each" ]; then
          while [ "$slot" -lt "$COMP_CWORD" ]; do
            if [ "${COMP_WORDS[$slot]:-}" = "--toolchain" ]; then
              if [ "${COMP_WORDS[$((slot + 1))]:-}" = "=" ]; then
                slot=$((slot + 3))
              else
                slot=$((slot + 2))
              fi
            elif [[ "${COMP_WORDS[$slot]:-}" == --toolchain=* ]]; then
              slot=$((slot + 1))
            else
              break
            fi
          done
        fi
        if [ "$cmd" = "each" ] && [ "${COMP_WORDS[$((COMP_CWORD - 1))]:-}" = "--toolchain" ] && { [ "$COMP_CWORD" -eq "$((slot - 1))" ] || { [ "$cur" = "=" ] && [ "$COMP_CWORD" -eq "$((slot - 2))" ]; }; }; then
          words="local inherit"
          [ "$cur" != "=" ] || cur=""
        elif [ "$cmd" = "each" ] && [ "${COMP_WORDS[$((COMP_CWORD - 1))]:-}" = "=" ] && [ "${COMP_WORDS[$((COMP_CWORD - 2))]:-}" = "--toolchain" ] && [ "$COMP_CWORD" -eq "$((slot - 1))" ]; then
          words="local inherit"
        elif [ "$COMP_CWORD" -eq "$slot" ]; then
          if [ "$cmd" = "each" ] && [[ "$cur" == --toolchain=* ]]; then
            words="--toolchain=local --toolchain=inherit"
          elif [ "$cmd" = "each" ] && [[ "$cur" == -* ]]; then
            words="--toolchain"
          else
            if command -v gos >/dev/null 2>&1; then
              versions=$(gos __versions --remote-cached 2>/dev/null || true)
            fi
            words="$versions"
            [ "$cmd" != "run" ] || words="-- $words"
            [ "$cmd" != "each" ] || words="--toolchain $words"
          fi
        else
          [ "${COMP_WORDS[$slot]:-}" = "--" ] || slot=$((slot + 1))
          [ "${COMP_WORDS[$slot]:-}" != "--" ] || slot=$((slot + 1))
          if [ "$COMP_CWORD" -eq "$slot" ]; then
            while IFS= read -r line; do
              COMPREPLY+=("$line")
            done < <(compgen -c -- "$cur")
          else
            while IFS= read -r line; do
              COMPREPLY+=("$line")
            done < <(compgen -f -- "$cur")
          fi
          return
        fi
        ;;
      pin)
        if command -v gos >/dev/null 2>&1; then
          versions=$(gos __versions 2>/dev/null || true)
        fi
        words="$versions"
        ;;
      uninstall)
        if command -v gos >/dev/null 2>&1; then
          versions=$(gos __versions 2>/dev/null || true)
        fi
        words="--inactive --dry-run $versions"
        ;;
      which | verify)
        if command -v gos >/dev/null 2>&1; then
          versions=$(gos __versions 2>/dev/null || true)
        fi
        words="--json $versions"
        ;;
      self-verify)
        words="--json"
        ;;
      list)
        words="--installed --minor --supported --json"
        ;;
      rollback)
        words="--dry-run --json"
        ;;
      help)
        words="$commands"
        ;;
      env)
        words="--fish --auto --direnv --json"
        ;;
      completions)
        words="bash zsh fish --install"
        ;;
      doctor)
        words="--fix --json"
        ;;
      check | current | status | version)
        words="--json"
        ;;
      use)
        if command -v gos >/dev/null 2>&1; then
          versions=$(gos __versions --remote-cached 2>/dev/null || true)
        fi
        while IFS= read -r line; do
          COMPREPLY+=("$line")
        done < <(compgen -d -- "$cur")
        while IFS= read -r line; do
          COMPREPLY+=("$line")
        done < <(compgen -W "--print --json latest $versions" -- "$cur")
        return
        ;;
      *)
        return
        ;;
    esac
  fi

  while IFS= read -r line; do
    COMPREPLY+=("$line")
  done < <(compgen -W "$words" -- "$cur")
}

complete -F _gos_completions gos
GOS_COMPLETION_BASH
}
# gos-completions:bash:end

# gos-completions:zsh:begin
_gos_completion_zsh() {
  cat <<'GOS_COMPLETION_ZSH'
#compdef gos
# Zsh completion for gos

_gos() {
  local context state state_descr line
  typeset -A opt_args
  local -a commands versions
  local cmd slot
  # gos-commands:zsh:begin
  commands=(
    'latest:Install the latest stable Go version (or newest pre-release with --pre)'
    'install:Install a specific Go version, optionally from a local archive (air-gapped) verified by an explicit digest'
    'rollback:Restore the previous Go installation, if available; --dry-run only previews the swap'
    'uninstall:Remove an installed version (side-by-side mode); --inactive removes all but the active and rollback'
    'use:Switch to a version or install the Go version from .go-version, .tool-versions, go.work, or go.mod; --print only resolves it'
    'pin:Write .go-version in the current directory (active version by default)'
    'run:Run a command with a side-by-side Go version without activating it globally; a bare -- uses the project version'
    'each:Run a command against several side-by-side Go versions and report a pass/fail summary (defaults to GOTOOLCHAIN=local)'
    'bisect:Binary search Go versions in side-by-side mode to find the first release where a command fails (defaults to GOTOOLCHAIN=local)'
    'check:Check whether newer stable Go or gos releases are available (no install)'
    'current:Show the currently active Go version'
    'list:List available Go versions (or locally installed ones); --minor keeps the newest per minor, --supported limits to security-supported lines'
    'platforms:List supported OS/arch archives for a Go version'
    'status:Show an offline dashboard for gos and the active Go'
    'which:Show the active or side-by-side Go binary path'
    'verify:Re-verify an installed Go file by file against the official go.dev archive and its checksum'
    'prune:Remove cached Go archives; --rollback also removes the rollback copy, --dry-run only previews'
    'doctor:Diagnose gos, Go, PATH, and local tool dependencies; --fix creates safe missing directories and prints the shell setup line'
    'env:Print the PATH setup line, per-shell auto-switch hook, or direnv helper'
    'completions:Print a Bash, Zsh, or Fish completion script (or install it with --install)'
    'self-update:Update gos itself to the latest verified release'
    'self-verify:Verify the running gos script against its release checksums and build attestation'
    'self-uninstall:Remove gos cache, completions, and script safely (add --all to also remove managed Go toolchains)'
    'version:Show gos version'
    'help:Show this help message, or usage for one command'
  )
  # gos-commands:zsh:end

  _arguments '--json[Output machine-readable JSON where supported]' '1:command:->cmds' '*::arg:->args'

  case "$state" in
    cmds)
      _describe -t commands 'gos command' commands
      ;;
    args)
      case "${line[1]}" in
        latest)
          _arguments '--pre[Include pre-release (rc/beta) versions]' '--json[Output machine-readable JSON]'
          ;;
        prune)
          _arguments '--rollback[Also remove the rollback installation]' '--dry-run[Preview removals without deleting]' '--json[Output machine-readable JSON]'
          ;;
        self-uninstall)
          _arguments '--dry-run[Preview removals without deleting]' '--all[Also remove managed Go installations and versions]'
          ;;
        bisect)
          versions=()
          if command -v gos >/dev/null 2>&1; then
            versions=(${(f)"$(gos __versions --remote-cached 2>/dev/null)"})
          fi
          _arguments "--good[Known-good older Go version]:version:(${versions[*]})" \
            "--bad[Known-bad newer Go version]:version:(${versions[*]})" \
            '--pre[Include pre-release versions in the range]' \
            '--toolchain=[Toolchain policy for each probe (default: local)]:mode:(local inherit)'
          ;;
        install)
          versions=(latest)
          if command -v gos >/dev/null 2>&1; then
            versions+=(${(f)"$(gos __versions --remote-cached 2>/dev/null)"})
          fi
          _arguments '--from-file[Install from a local Go archive instead of downloading]:archive:_files' \
            '--sha256[Expected SHA256 digest of the local archive]:digest:' \
            '--pre[With latest, include pre-release (rc/beta) versions]' \
            '--json[Output machine-readable JSON]' \
            "1:Go version:(${versions[*]})"
          ;;
        run | each)
          # _arguments shifts words to start with run/each for the args
          # state. Count the version/optional separator explicitly: -- is a
          # real version-slot value for run, not an _arguments option marker.
          cmd="${line[1]}"
          slot=2
          if [ "$cmd" = "each" ]; then
            while ((slot < CURRENT)); do
              if [ "${words[$slot]}" = "--toolchain" ]; then
                ((slot += 2))
              elif [[ "${words[$slot]}" == --toolchain=* ]]; then
                ((slot += 1))
              else
                break
              fi
            done
          fi
          if [ "$cmd" = "each" ] && [ "${words[$((CURRENT - 1))]}" = "--toolchain" ] && ((CURRENT == slot - 1)); then
            _values 'Toolchain policy' local inherit
          elif ((CURRENT == slot)); then
            versions=()
            if command -v gos >/dev/null 2>&1; then
              versions=(${(f)"$(gos __versions --remote-cached 2>/dev/null)"})
            fi
            if [ "$cmd" = "each" ]; then
              if [[ "${words[$CURRENT]}" == --toolchain=* ]]; then
                compadd -- --toolchain=local --toolchain=inherit
              elif [[ "${words[$CURRENT]}" == -* ]]; then
                _arguments '--toolchain[Toolchain policy for each version (default: local)]:mode:(local inherit)'
              else
                compadd -- "${versions[@]}"
              fi
            else
              versions=(-- "${versions[@]}")
              compadd -- "${versions[@]}"
            fi
          else
            if [ "$cmd" != "run" ] || [ "${words[$slot]}" != "--" ]; then
              ((slot += 1))
              [ "${words[$slot]}" != "--" ] || ((slot += 1))
            else
              ((slot += 1))
            fi
            # Give _normal the nested command as words[1], preserving its
            # arguments and their own -- terminators verbatim.
            shift "$((slot - 1))" words
            ((CURRENT -= slot - 1))
            _normal
          fi
          ;;
        pin)
          if command -v gos >/dev/null 2>&1; then
            _values 'Installed Go version' ${(f)"$(gos __versions 2>/dev/null)"}
          fi
          ;;
        platforms)
          _arguments '--json[Output machine-readable JSON]'
          if command -v gos >/dev/null 2>&1; then
            _values 'Go version' ${(f)"$(gos __versions --remote-cached 2>/dev/null)"}
          fi
          ;;
        uninstall)
          _arguments '--inactive[Remove all inactive versions]' '--dry-run[Preview removals without deleting]'
          if command -v gos >/dev/null 2>&1; then
            _values 'Installed Go version' ${(f)"$(gos __versions 2>/dev/null)"}
          fi
          ;;
        which | verify)
          _arguments '--json[Output machine-readable JSON]'
          if command -v gos >/dev/null 2>&1; then
            _values 'Installed Go version' ${(f)"$(gos __versions 2>/dev/null)"}
          fi
          ;;
        self-verify)
          _arguments '--json[Output machine-readable JSON]'
          ;;
        list)
          _arguments '--installed[List locally installed versions]' '--minor[Keep only the newest version per minor]' '--supported[Limit to security-supported Go release lines]' '--json[Output machine-readable JSON]'
          ;;
        rollback)
          _arguments '--dry-run[Preview the rollback without switching]' '--json[Output machine-readable JSON]'
          ;;
        help)
          _describe -t commands 'gos command' commands
          ;;
        env)
          _arguments '--fish[Emit fish shell syntax]' '--auto[Emit opt-in auto-switch hook]' '--direnv[Emit direnv use_gos helper]' '--json[Output machine-readable JSON]'
          ;;
        completions)
          _arguments '--install[Write the completion to the standard per-user directory]' '*:shell:(bash zsh fish)'
          ;;
        doctor)
          _arguments '--fix[Apply safe non-destructive fixes]' '--json[Output machine-readable JSON]'
          ;;
        check | current | status | version)
          _arguments '--json[Output machine-readable JSON]'
          ;;
        use)
          versions=(latest)
          if command -v gos >/dev/null 2>&1; then
            versions+=(${(f)"$(gos __versions --remote-cached 2>/dev/null)"})
          fi
          _arguments '--print[Only resolve the project version]' '--json[Output machine-readable JSON]' \
            "*:version or directory:_alternative 'versions:Go version:(${versions[*]})' 'directories:Project directory:_files -/'"
          ;;
      esac
      ;;
  esac
}

_gos "$@"
GOS_COMPLETION_ZSH
}
# gos-completions:zsh:end

# gos-completions:fish:begin
_gos_completion_fish() {
  cat <<'GOS_COMPLETION_FISH'
# Fish completion for gos

complete -c gos -f

# True while no command has been typed yet. Unlike __fish_use_subcommand it
# ignores a leading --json, so `gos --json <TAB>` still offers the commands.
function __gos_needs_command
  set -l tokens (commandline -opc)
  set -e tokens[1]
  for token in $tokens
    test "$token" = --json; or return 1
  end
  return 0
end

# True while run/each still expect their version slot; for each, leading
# --toolchain options may precede the version list.
function __gos_wants_version
  set -l tokens (commandline -opc)
  set -e tokens[1]
  if test "$tokens[1]" = --json
    set -e tokens[1]
  end
  if test "$tokens[1]" = each
    set -l i 2
    while test $i -le (count $tokens)
      if test "$tokens[$i]" = --toolchain
        set i (math $i + 2)
      else if string match -q -- '--toolchain=*' "$tokens[$i]"
        set i (math $i + 1)
      else
        return 1
      end
    end
    test $i -eq (math (count $tokens) + 1)
    return
  end
  test (count $tokens) -eq 1
end

# True for `each` before its version list, including right after `--toolchain`.
function __gos_each_before_version
  set -l tokens (commandline -opc)
  set -e tokens[1]
  if test "$tokens[1]" = --json
    set -e tokens[1]
  end
  test "$tokens[1]" = each; or return 1
  set -l i 2
  while test $i -le (count $tokens)
    if test "$tokens[$i]" = --toolchain
      set i (math $i + 2)
    else if string match -q -- '--toolchain=*' "$tokens[$i]"
      set i (math $i + 1)
    else
      return 1
    end
  end
  return 0
end

# Match the actual gos command, never a word inside run/each's nested argv.
function __gos_using_command
  set -l tokens (commandline -opc)
  set -e tokens[1]
  if test "$tokens[1]" = --json
    set -e tokens[1]
  end
  contains -- "$tokens[1]" $argv
end

function __gos_complete_command
  set -l tokens (commandline -opc)
  set -e tokens[1]
  if test "$tokens[1]" = --json
    set -e tokens[1]
  end
  # Fish skips non-option tokens, so bare -- does not occupy the version slot.
  if test "$tokens[1]" = run; and test "$tokens[2]" = --
    __fish_complete_subcommand --fcs-skip=2
  else if test "$tokens[1]" = each
    set -l skip 3
    set -l i 2
    while test $i -le (count $tokens)
      if test "$tokens[$i]" = --toolchain
        set skip (math $skip + 1)
        set i (math $i + 2)
      else if string match -q -- '--toolchain=*' "$tokens[$i]"
        set i (math $i + 1)
      else
        break
      end
    end
    __fish_complete_subcommand --fcs-skip=$skip
  else
    __fish_complete_subcommand --fcs-skip=3
  end
end

# gos-commands:fish:begin
complete -c gos -n '__gos_needs_command' -a 'latest' -d 'Install the latest stable Go version (or newest pre-release with --pre)'
complete -c gos -n '__gos_needs_command' -a 'install' -d 'Install a specific Go version, optionally from a local archive (air-gapped) verified by an explicit digest'
complete -c gos -n '__gos_needs_command' -a 'rollback' -d 'Restore the previous Go installation, if available; --dry-run only previews the swap'
complete -c gos -n '__gos_needs_command' -a 'uninstall' -d 'Remove an installed version (side-by-side mode); --inactive removes all but the active and rollback'
complete -c gos -n '__gos_needs_command' -a 'use' -d 'Switch to a version or install the Go version from .go-version, .tool-versions, go.work, or go.mod; --print only resolves it'
complete -c gos -n '__gos_needs_command' -a 'pin' -d 'Write .go-version in the current directory (active version by default)'
complete -c gos -n '__gos_needs_command' -a 'run' -d 'Run a command with a side-by-side Go version without activating it globally; a bare -- uses the project version'
complete -c gos -n '__gos_needs_command' -a 'each' -d 'Run a command against several side-by-side Go versions and report a pass/fail summary (defaults to GOTOOLCHAIN=local)'
complete -c gos -n '__gos_needs_command' -a 'bisect' -d 'Binary search Go versions in side-by-side mode to find the first release where a command fails (defaults to GOTOOLCHAIN=local)'
complete -c gos -n '__gos_needs_command' -a 'check' -d 'Check whether newer stable Go or gos releases are available (no install)'
complete -c gos -n '__gos_needs_command' -a 'current' -d 'Show the currently active Go version'
complete -c gos -n '__gos_needs_command' -a 'list' -d 'List available Go versions (or locally installed ones); --minor keeps the newest per minor, --supported limits to security-supported lines'
complete -c gos -n '__gos_needs_command' -a 'platforms' -d 'List supported OS/arch archives for a Go version'
complete -c gos -n '__gos_needs_command' -a 'status' -d 'Show an offline dashboard for gos and the active Go'
complete -c gos -n '__gos_needs_command' -a 'which' -d 'Show the active or side-by-side Go binary path'
complete -c gos -n '__gos_needs_command' -a 'verify' -d 'Re-verify an installed Go file by file against the official go.dev archive and its checksum'
complete -c gos -n '__gos_needs_command' -a 'prune' -d 'Remove cached Go archives; --rollback also removes the rollback copy, --dry-run only previews'
complete -c gos -n '__gos_needs_command' -a 'doctor' -d 'Diagnose gos, Go, PATH, and local tool dependencies; --fix creates safe missing directories and prints the shell setup line'
complete -c gos -n '__gos_needs_command' -a 'env' -d 'Print the PATH setup line, per-shell auto-switch hook, or direnv helper'
complete -c gos -n '__gos_needs_command' -a 'completions' -d 'Print a Bash, Zsh, or Fish completion script (or install it with --install)'
complete -c gos -n '__gos_needs_command' -a 'self-update' -d 'Update gos itself to the latest verified release'
complete -c gos -n '__gos_needs_command' -a 'self-verify' -d 'Verify the running gos script against its release checksums and build attestation'
complete -c gos -n '__gos_needs_command' -a 'self-uninstall' -d 'Remove gos cache, completions, and script safely (add --all to also remove managed Go toolchains)'
complete -c gos -n '__gos_needs_command' -a 'version' -d 'Show gos version'
complete -c gos -n '__gos_needs_command' -a 'help' -d 'Show this help message, or usage for one command'
# gos-commands:fish:end
# --json only where gos actually supports it (leading flag or per command).
complete -c gos -n '__gos_needs_command' -l json -d 'Output machine-readable JSON where supported'
complete -c gos -n '__gos_using_command latest install rollback use check current list platforms status which verify self-verify doctor prune env version' -l json -d 'Output machine-readable JSON'
complete -c gos -n '__gos_using_command latest' -l pre -d 'Include pre-release (rc/beta) versions'
complete -c gos -n '__gos_using_command self-uninstall' -l dry-run -d 'Preview removals without deleting'
complete -c gos -n '__gos_using_command self-uninstall' -l all -d 'Also remove managed Go installations and versions'
complete -c gos -n '__gos_using_command bisect' -l good -r -a '(gos __versions --remote-cached 2>/dev/null)' -d 'Known-good older Go version'
complete -c gos -n '__gos_using_command bisect' -l bad -r -a '(gos __versions --remote-cached 2>/dev/null)' -d 'Known-bad newer Go version'
complete -c gos -n '__gos_using_command bisect' -l pre -d 'Include pre-release versions in the range'
complete -c gos -n '__gos_using_command bisect' -l toolchain -r -a 'local inherit' -d 'Toolchain policy for each probe (default: local)'
complete -c gos -n '__gos_each_before_version; and __gos_using_command each' -l toolchain -r -a 'local inherit' -d 'Toolchain policy for each version (default: local)'
complete -c gos -n '__gos_using_command prune' -l rollback -d 'Also remove the rollback installation'
complete -c gos -n '__gos_using_command prune' -l dry-run -d 'Preview removals without deleting'
complete -c gos -n '__gos_using_command rollback' -l dry-run -d 'Preview the rollback without switching'
complete -c gos -n '__gos_using_command doctor' -l fix -d 'Apply safe non-destructive fixes'
complete -c gos -n '__gos_using_command use' -l print -d 'Only resolve the project version'
complete -c gos -n '__gos_using_command help' -a '(gos __commands 2>/dev/null)' -d 'gos command'
complete -c gos -n '__gos_using_command list' -l installed -d 'List locally installed versions'
complete -c gos -n '__gos_using_command list' -l minor -d 'Keep only the newest version per minor'
complete -c gos -n '__gos_using_command list' -l supported -d 'Limit to security-supported Go release lines'
complete -c gos -n '__gos_using_command install platforms' -a '(gos __versions --remote-cached 2>/dev/null)' -d 'Go version'
complete -c gos -n '__gos_using_command install use' -a 'latest' -d 'Latest stable Go version'
complete -c gos -n '__gos_using_command use' -a '(gos __versions --remote-cached 2>/dev/null)' -d 'Go version'
complete -c gos -n '__gos_using_command install' -l from-file -r -F -d 'Install from a local Go archive instead of downloading'
complete -c gos -n '__gos_using_command install' -l sha256 -r -d 'Expected SHA256 digest of the local archive'
complete -c gos -n '__gos_using_command install' -l pre -d 'With latest, include pre-release (rc/beta) versions'
complete -c gos -n '__gos_using_command run each; and __gos_wants_version' -a '(gos __versions --remote-cached 2>/dev/null)' -d 'Go version'
complete -c gos -n '__gos_using_command run; and __gos_wants_version' -a -- -d 'Use the project Go version'
complete -c gos -n '__gos_using_command run; and not __gos_wants_version' -a '(__gos_complete_command)'
complete -c gos -n '__gos_using_command each; and not __gos_each_before_version' -a '(__gos_complete_command)'
complete -c gos -n '__gos_using_command pin' -a '(gos __versions 2>/dev/null)' -d 'Installed Go version'
complete -c gos -n '__gos_using_command uninstall which verify' -a '(gos __versions 2>/dev/null)' -d 'Installed Go version'
complete -c gos -n '__gos_using_command uninstall' -l inactive -d 'Remove all inactive versions'
complete -c gos -n '__gos_using_command uninstall' -l dry-run -d 'Preview removals without deleting'
complete -c gos -n '__gos_using_command env' -l fish -d 'Emit fish shell syntax'
complete -c gos -n '__gos_using_command env' -l auto -d 'Emit opt-in auto-switch hook'
complete -c gos -n '__gos_using_command env' -l direnv -d 'Emit direnv use_gos helper'
complete -c gos -n '__gos_using_command use' -a '(__fish_complete_directories)' -d 'Project directory'
complete -c gos -n '__gos_using_command completions' -a 'bash zsh fish' -d 'Shell'
complete -c gos -n '__gos_using_command completions' -l install -d 'Write the completion to the standard per-user directory'
GOS_COMPLETION_FISH
}
# gos-completions:fish:end

# Standard per-user, auto-loaded completion path for each shell, honoring the
# XDG base directories so it stays predictable and testable.
_gos_completion_target() {
  case "$1" in
    bash) printf '%s/bash-completion/completions/gos' "${XDG_DATA_HOME:-${HOME}/.local/share}" ;;
    zsh) printf '%s/zsh/site-functions/_gos' "${XDG_DATA_HOME:-${HOME}/.local/share}" ;;
    fish) printf '%s/fish/completions/gos.fish' "${XDG_CONFIG_HOME:-${HOME}/.config}" ;;
  esac
}

cmd_completions() {
  local shell_name="" do_install="false" arg

  for arg in "$@"; do
    case "$arg" in
      --install) do_install="true" ;;
      -*)
        _gos_fail usage "unknown option for gos completions: ${arg}"
        _gos_usage completions
        return 1
        ;;
      *)
        if [ -n "$shell_name" ]; then
          _gos_fail usage "unexpected argument for gos completions: ${arg}"
          _gos_usage completions
          return 1
        fi
        shell_name="$arg"
        ;;
    esac
  done

  if [ -z "$shell_name" ]; then
    _gos_fail usage "gos completions requires a shell."
    _gos_usage completions
    return 1
  fi

  local emitter
  case "$shell_name" in
    bash) emitter=_gos_completion_bash ;;
    zsh) emitter=_gos_completion_zsh ;;
    fish) emitter=_gos_completion_fish ;;
    *)
      _gos_fail usage "unsupported shell for gos completions: ${shell_name}"
      _gos_usage completions
      return 1
      ;;
  esac

  if [ "$do_install" != "true" ]; then
    "$emitter"
    return
  fi

  # --install writes the completion to the shell's standard per-user directory.
  # It never edits rc files; for bash/zsh it prints the one-time setup line the
  # user still needs (fish auto-loads its directory).
  local target target_dir
  target=$(_gos_completion_target "$shell_name")
  target_dir=$(_gos_dirname "$target")
  if ! mkdir -p "$target_dir" 2>/dev/null; then
    _gos_error "could not create completion directory: ${target_dir}"
    return 1
  fi
  # Brace-grouped so the redirection failure itself is silenced too, leaving
  # only the message below. See _gos_acquire_lock_path for the ordering rule.
  if ! { "$emitter" >"$target"; } 2>/dev/null; then
    _gos_error "could not write completion file: ${target}"
    return 1
  fi
  echo "Installed ${shell_name} completions to ${target}"
  case "$shell_name" in
    bash) echo "Ensure bash-completion is enabled, then restart your shell." ;;
    zsh) echo "Ensure ${target_dir} is on your fpath (before compinit), then restart your shell." ;;
    fish) echo "Restart fish or run: source ${target}" ;;
  esac
}

_gos_command_manifest() {
  local name usage description group
  while IFS='|' read -r name usage description group; do
    case "$GOS_JSON_COMMANDS" in
      *" ${name} "*) usage="${usage} [--json]" ;;
    esac
    printf '%s|%s|%s|%s\n' "$name" "$usage" "$description" "$group"
  done <<'GOS_COMMANDS'
latest|latest [--pre]|Install the latest stable Go version (or newest pre-release with --pre)|Install & switch
install|install <version> [--from-file <archive> [--sha256 <hex>]]|Install a specific Go version, optionally from a local archive (air-gapped) verified by an explicit digest|Install & switch
rollback|rollback [--dry-run]|Restore the previous Go installation, if available; --dry-run only previews the swap|Install & switch
uninstall|uninstall <version or --inactive> [--dry-run]|Remove an installed version (side-by-side mode); --inactive removes all but the active and rollback|Install & switch
use|use [--print] [version or path]|Switch to a version or install the Go version from .go-version, .tool-versions, go.work, or go.mod; --print only resolves it|Project
pin|pin [version]|Write .go-version in the current directory (active version by default)|Project
run|run [version] [--] <command> [args...]|Run a command with a side-by-side Go version without activating it globally; a bare -- uses the project version|Project
each|each [--toolchain <local/inherit>] <v1,v2,...> [--] <command> [args...]|Run a command against several side-by-side Go versions and report a pass/fail summary (defaults to GOTOOLCHAIN=local)|Project
bisect|bisect --good <v1> --bad <v2> [--pre] [--toolchain <local/inherit>] [--] <command> [args...]|Binary search Go versions in side-by-side mode to find the first release where a command fails (defaults to GOTOOLCHAIN=local)|Project
check|check|Check whether newer stable Go or gos releases are available (no install)|Inspect
current|current|Show the currently active Go version|Inspect
list|list [--installed] [--minor] [--supported]|List available Go versions (or locally installed ones); --minor keeps the newest per minor, --supported limits to security-supported lines|Inspect
platforms|platforms [version]|List supported OS/arch archives for a Go version|Inspect
status|status|Show an offline dashboard for gos and the active Go|Inspect
which|which [version]|Show the active or side-by-side Go binary path|Inspect
verify|verify [version]|Re-verify an installed Go file by file against the official go.dev archive and its checksum|Inspect
prune|prune [--rollback] [--dry-run]|Remove cached Go archives; --rollback also removes the rollback copy, --dry-run only previews|Maintain
doctor|doctor [--fix]|Diagnose gos, Go, PATH, and local tool dependencies; --fix creates safe missing directories and prints the shell setup line|Maintain
env|env [--fish] [--auto] [--direnv]|Print the PATH setup line, per-shell auto-switch hook, or direnv helper|Maintain
completions|completions <shell> [--install]|Print a Bash, Zsh, or Fish completion script (or install it with --install)|Maintain
self-update|self-update|Update gos itself to the latest verified release|Maintain
self-verify|self-verify|Verify the running gos script against its release checksums and build attestation|Maintain
self-uninstall|self-uninstall [--dry-run] [--all]|Remove gos cache, completions, and script safely (add --all to also remove managed Go toolchains)|Maintain
version|version|Show gos version|Meta
help|help [command]|Show this help message, or usage for one command|Meta
GOS_COMMANDS
}

# Print "Usage: gos <usage>" for a manifest command on stderr, so the usage
# line in an argument error can never drift from gos help <command>, the
# README table, and the man page. The manifest formats JSON flags for all
# consumers; an optional example is printed after two spaces.
_gos_usage() {
  local cmd="$1" example="${2:-}" usage
  usage=$(_gos_command_manifest | while IFS='|' read -r entry_name entry_usage _entry_description _entry_group; do
    if [ "$entry_name" = "$cmd" ]; then
      printf '%s' "$entry_usage"
    fi
  done)
  [ -n "$usage" ] || usage="$cmd"
  if [ -n "$example" ]; then
    printf 'Usage: gos %s  %s\n' "$usage" "$example" >&2
  else
    printf 'Usage: gos %s\n' "$usage" >&2
  fi
}

# Every environment variable a user can set, in one place: the README
# configuration table and the man page ENVIRONMENT section are generated from
# it (scripts/sync-command-surfaces.bash), and
# tests/workflows.bash refuses a GOS_* variable read by gos.sh that is missing
# here. Fields: name|readers|default|description; readers is a comma-separated
# list of gos, install.sh, install.ps1, or packaging/windows/uninstall.ps1.
# Descriptions must not contain "|".
_gos_env_manifest() {
  cat <<'GOS_ENV'
GOS_INSTALL_DIR|gos|/usr/local/go|Where Go gets installed. Override to install without sudo. Path basename must contain "go".
GOS_VERSIONS_DIR|gos|unset|Opt-in side-by-side layout (e.g. $HOME/.gos/versions). Each version installs to $GOS_VERSIONS_DIR/go<version> and GOS_INSTALL_DIR becomes a symlink to the active one, so switching is instant. The versions root must not be /, equal to, or inside GOS_INSTALL_DIR. Requires symlink support (macOS, Linux, WSL).
GOS_CACHE_DIR|gos|$XDG_CACHE_HOME/gos or $HOME/.cache/gos|Where verified Go archives, resumable partial downloads, and discovery-only feed metadata are cached. Must be an absolute path. Clear it with gos prune.
GOS_ARCH|gos|auto-detected|Override the target Go architecture (amd64, arm64, 386, armv6l, ppc64le, ppc64, s390x, riscv64, loong64). By default gos detects the architecture from uname -m, and selects arm64 on macOS when running under Rosetta 2, or amd64 on Apple Silicon for Go releases before 1.16, which have no arm64 build. When set, gos install, gos use and gos latest replace an installed version of another architecture, while gos run, gos each and gos bisect refuse it with exit 2.
GOS_DOWNLOAD_MIRROR|gos|unset|HTTPS base URL to download Go archives from (e.g. https://golang.google.cn/dl behind restrictive networks). Checksums are still resolved from go.dev, and mirror downloads fail closed when they cannot be verified. Must not contain a query, fragment, or spaces; a user:password@ is visible to other local users in ps.
GOS_REQUIRE_CHECKSUM|gos,install.sh,install.ps1|unset|Checksum verification is fail-closed by default in gos. Set to 1 to enforce strict verification explicitly (disallowing GOS_ALLOW_UNVERIFIED=1) and to make unpinned install.sh/install.ps1 runs fail closed. Set to feed to additionally require the digest to come from the go.dev downloads feed (cross-origin), rejecting the same-origin .sha256 fallback.
GOS_ALLOW_UNVERIFIED|gos|unset|Set to 1 to allow installing an archive when checksum metadata or a local SHA256 tool is unavailable. Cannot be combined with GOS_REQUIRE_CHECKSUM; never applies to GOS_DOWNLOAD_MIRROR, gos verify, or gos self-update.
GOS_VERIFY|gos|unset|Optional independent toolchain verification mode for Go 1.21+. Set to sumdb to fetch the h1: dirhash over HTTPS from sum.golang.org and verify the proxy.golang.org toolchain module zip and extracted files byte-for-byte before activation and during gos verify. With python3, also checks the Ed25519 signature of sum.golang.org and that the record is in the signed tree; without it, gos says that the signature was not checked. Fails closed with exit 4 on any mismatch or fetch error.
GOS_REQUIRE_SUMDB_SIGNATURE|gos|unset|Set to 1 to fail with exit 4 when GOS_VERIFY=sumdb cannot check the sumdb signature because python3 is missing or does not work. Exits 2 when GOS_VERIFY is not sumdb. Unset or 0 continues without that check.
GOS_SUMDB_URL|gos|https://sum.golang.org|HTTPS base URL for the Go checksum database, or a mirror of sum.golang.org that also serves /tile/, queried when GOS_VERIFY=sumdb. Must not contain credentials; put them in ~/.netrc.
GOS_GOPROXY_URL|gos|https://proxy.golang.org|HTTPS base URL for the Go module proxy used to download golang.org/toolchain module zips when GOS_VERIFY=sumdb (unaffected by GOS_DOWNLOAD_MIRROR). Must not contain credentials; put them in ~/.netrc.
GOS_ALLOW_UNSUPPORTED_OS|gos|unset|Set to 1 to bypass macOS minimum-version checks when resolving latest or installing Go releases that require a newer macOS version. Set to 0 or leave unset to enforce them.
GOS_REQUIRE_ATTESTATION|gos,install.sh,install.ps1|unset|Set to 1 to require GitHub release build attestation verification (via gh attestation verify pinned to johnny4young/gos/.github/workflows/release.yml) during gos self-update, gos self-verify, and installs with install.sh or install.ps1. When unset or 0, unavailable attestation verification warns during self-update and installs and reports unavailable in self-verify. An explicit verification failure always aborts: gos exits 4, install.sh exits 1, and install.ps1 stops with an error. Setting 1 also makes unpinned installers from main fail, and checks a local install.ps1 package, which is otherwise not checked.
GOS_FEED_TTL|gos|600|Non-negative integer seconds that discovery commands (list, platforms, check, bare-minor resolution, shell completion suggestions) may reuse cached feed metadata. Set to 0 to disable. Invalid values fail before remote discovery and are reported by gos doctor; checksum verification always fetches fresh metadata.
GOS_LOCK_WAIT|gos|0|Non-negative integer seconds mutating commands wait for each held mutation lock (per lock, not per command) before failing with exit 5. Set to 0 (default) to fail fast; stale and foreign-host locks always fail fast. Invalid values fail with exit 2 and are reported by gos doctor.
GOS_AUTO_SWITCH|gos|unset|Set to 0 to pause the gos env --auto hook in this shell and the shells it starts: at the next prompt the project's Go leaves PATH, and the version activated with gos use applies. Unset it, or set it to 1, to resume.
GOS_NO_COLOR|gos|unset|Set to 1 to disable interactive color and symbol styling.
NO_COLOR|gos|unset|The standard no-color convention: when set to a non-empty value, color and symbols are disabled (same as GOS_NO_COLOR=1).
TERM|gos|from the terminal|TERM=dumb disables color and symbols; output is never colored when it is not a terminal or under --json.
GOTOOLCHAIN|gos|unset|Read by gos doctor (which also probes go env GOTOOLCHAIN when unset) and by gos each/bisect (which default to GOTOOLCHAIN=local unless GOTOOLCHAIN is explicitly exported non-local or --toolchain=inherit is passed).
GO111MODULE|gos|unset|When off, gos each and gos bisect apply no minimum version from go.work or go.mod, because go reads neither file.
GOWORK|gos|auto|Controls go.work discovery during project version resolution, auto-switching, and the minimum version for gos each and gos bisect (off disables workspaces, unset or auto walks upward for go.work, an absolute file path selects that workspace file when readable; relative values are ignored, as go rejects them).
XDG_CACHE_HOME|gos|$HOME/.cache|Base of the default GOS_CACHE_DIR.
XDG_DATA_HOME|gos|$HOME/.local/share|Where gos completions bash --install and zsh --install write their files (bash-completion/completions/gos, zsh/site-functions/_gos).
XDG_CONFIG_HOME|gos|$HOME/.config|Where gos completions fish --install writes fish/completions/gos.fish.
GOS_BIN_DIR|install.sh|/usr/local/bin|Where the gos command is installed by install.sh. Missing custom directories are created when possible.
GOS_HOME|gos,install.ps1,packaging/windows/uninstall.ps1|%LOCALAPPDATA%\Programs\gos|On Unix (when set, e.g. $HOME/.gos), derives GOS_INSTALL_DIR=$GOS_HOME/go, GOS_VERSIONS_DIR=$GOS_HOME/versions (side-by-side mode), and GOS_CACHE_DIR=$GOS_HOME/cache unless individually overridden. On Windows, sets where install.ps1 puts gos and what uninstall.ps1 removes.
GOS_WINDOWS_PACKAGE_PATH|install.ps1|unset|Install from a local gos-windows.zip instead of downloading it (same as -PackagePath).
GOS_WINDOWS_PACKAGE_SHA256|install.ps1|unset|Expected SHA256 of a local package given with GOS_WINDOWS_PACKAGE_PATH (same as -ExpectedSha256); without it the local package is installed unverified with a warning.
GOS_ENV
}

# Print the environment manifest for the surface generators; --json gives
# {variables: [{name, readers: [...], default, description}]}.
cmd___env() {
  local arg first="true" name readers default description
  for arg in "$@"; do
    case "$arg" in
      --json) GOS_OUTPUT_JSON=1 ;;
      *)
        _gos_fail usage "unknown option for gos __env: ${arg}"
        echo "Usage: gos __env [--json]" >&2
        return 1
        ;;
    esac
  done
  if ! _gos_json_enabled; then
    _gos_env_manifest
    return 0
  fi
  printf '{"variables":['
  _gos_env_manifest | while IFS='|' read -r name readers default description; do
    if [ "$first" = "true" ]; then
      first="false"
    else
      printf ','
    fi
    printf '{"name":'
    _gos_json_string "$name"
    printf ',"readers":'
    printf '%s\n' "$readers" | tr ',' '\n' | _gos_json_array_from_lines
    printf ',"default":'
    _gos_json_string "$default"
    printf ',"description":'
    _gos_json_string "$description"
    printf '}'
  done
  printf ']}\n'
}

# The COMMANDS block of gos help: entries under their manifest group. Group
# headers sit at column 0 so the two-space-indented entries stay the only
# lines that look like commands (completions and tests parse them that way).
_gos_command_help() {
  local _command_name command_usage command_description command_group last_group=""
  _gos_command_manifest | while IFS='|' read -r _command_name command_usage command_description command_group; do
    if [ "$command_group" != "$last_group" ]; then
      [ -z "$last_group" ] || printf '\n'
      printf '%s\n' "$command_group"
      last_group="$command_group"
    fi
    printf '  %-19s %s\n' "$command_usage" "$command_description"
  done
}

_gos_json_commands_help() {
  local cmd line="  --json              Machine-readable output for"
  local -a names=()
  local i last_idx token
  for cmd in $GOS_JSON_COMMANDS; do
    case "$cmd" in
      __*) continue ;;
    esac
    names+=("$cmd")
  done
  last_idx=$((${#names[@]} - 1))
  for ((i = 0; i <= last_idx; i++)); do
    if [ "$last_idx" -eq 0 ]; then
      token="${names[i]}"
    elif [ "$i" -eq "$last_idx" ]; then
      token="and ${names[i]}"
    else
      token="${names[i]},"
    fi
    if [ $((${#line} + 1 + ${#token})) -gt 78 ]; then
      printf '%s\n' "$line"
      line="                      ${token}"
    else
      line="${line} ${token}"
    fi
  done
  printf '%s\n' "$line"
}

cmd_help() {
  local topic="${1:-}" entry entry_usage entry_description

  if [ "$#" -gt 1 ]; then
    _gos_fail usage "unexpected argument for gos help: ${2}"
    _gos_usage help
    return 1
  fi

  # Per-command help straight from the manifest, so it can never drift from
  # the full listing, the README table, or the completions.
  if [ -n "$topic" ]; then
    entry=$(_gos_command_manifest | while IFS='|' read -r entry_name entry_usage entry_description _entry_group; do
      if [ "$entry_name" = "$topic" ]; then
        printf '%s|%s\n' "$entry_usage" "$entry_description"
      fi
    done)
    if [ -z "$entry" ]; then
      _gos_report_unknown_command "$topic"
      return 1
    fi
    entry_usage="${entry%%|*}"
    entry_description="${entry#*|}"
    printf 'Usage: gos %s\n' "$entry_usage"
    printf '%s\n' "$entry_description"
    return 0
  fi

  cat <<EOF

gos — Go Switch v${GOS_VERSION}
Manage your Go installation with ease.

USAGE:
  gos <command> [options]

COMMANDS:
$(_gos_command_help)

OPTIONS:
$(_gos_json_commands_help)

EXIT CODES:
  0 success  1 failure  2 invalid arguments or configuration
  3 download or feed fetch failed  4 checksum or release not verifiable
  5 another gos holds the lock  6 sudo needed to write the lock failed or is
  unavailable  (with --json, a failed command prints
  {"error":{"code":...,"message":...}} on stdout; doctor --json keeps
  its diagnostic report and exits 1 when it reports problems)

EXAMPLES:
  gos latest
  gos install 1.24.0
  gos run 1.24 go test ./...
  gos use
  gos pin 1.24.0
  gos check --json
  gos doctor --fix
  gos current
  gos list --json
  gos status
  gos which
  gos completions bash

EOF
}

_gos_commands() {
  local command_name _command_usage _command_description
  _gos_command_manifest | while IFS='|' read -r command_name _command_usage _command_description _command_group; do
    printf '%s\n' "$command_name"
  done
}

_gos_command_details_json() {
  local first="true" command_name command_usage command_description command_group
  printf '['
  _gos_command_manifest | while IFS='|' read -r command_name command_usage command_description command_group; do
    if [ "$first" = "true" ]; then
      first="false"
    else
      printf ','
    fi
    printf '{"name":'
    _gos_json_string "$command_name"
    printf ',"usage":'
    _gos_json_string "$command_usage"
    printf ',"description":'
    _gos_json_string "$command_description"
    printf ',"group":'
    _gos_json_string "$command_group"
    printf '}'
  done
  printf ']'
}

# The three-field name|usage|description form the surface generators parse;
# the group column stays internal to gos help and the --json details.
_gos_command_details() {
  local command_name command_usage command_description _command_group
  _gos_command_manifest | while IFS='|' read -r command_name command_usage command_description _command_group; do
    printf '%s|%s|%s\n' "$command_name" "$command_usage" "$command_description"
  done
}

cmd___commands() {
  local arg details="false"
  for arg in "$@"; do
    case "$arg" in
      --json) GOS_OUTPUT_JSON=1 ;;
      --details) details="true" ;;
      *)
        _gos_fail usage "unknown option for gos __commands: ${arg}"
        echo "Usage: gos __commands [--json] [--details]" >&2
        return 1
        ;;
    esac
  done

  if _gos_json_enabled; then
    printf '{"commands":'
    if [ "$details" = "true" ]; then
      _gos_command_details_json
    else
      _gos_commands | _gos_json_array_from_lines
    fi
    printf '}\n'
  elif [ "$details" = "true" ]; then
    _gos_command_details
  else
    _gos_commands
  fi
}

# "unknown command" plus the did-you-mean list, shared by the dispatcher and
# gos help <topic>.
_gos_report_unknown_command() {
  local input="$1" suggestion suggestions
  _gos_fail usage "unknown command: ${input}"
  suggestions=$(_gos_suggest_command "$input")
  if [ -n "$suggestions" ]; then
    echo "Did you mean?" >&2
    while IFS= read -r suggestion; do
      echo "  ${suggestion}" >&2
    done <<EOF
$suggestions
EOF
  fi
}

_gos_suggest_command() {
  local input="$1"

  # Avoid noisy guesses for one- or two-letter typos. Prefix matching is
  # deterministic, offline, and cheap enough for the unknown-command path.
  [ "${#input}" -ge 3 ] || return 0

  # One awk pass handles both suggestion tiers. Exact prefix matches win;
  # otherwise common typos — transpositions and doubled, dropped, or replaced
  # letters (isntall, veersion, chek) — are ranked by optimal-string-alignment
  # distance and only the closest tier is suggested: one edit for short
  # inputs, up to two once the input is long enough that two edits still
  # leave most of the word intact. The typo reaches awk via the environment
  # because -v escape processing would mangle backslashes.
  _gos_commands | GOS_SUGGEST_INPUT="$input" awk '
    function osa_distance(a, b, la, lb, i, j, cost, best, d) {
      la = length(a)
      lb = length(b)
      for (i = 0; i <= la; i++) d[i, 0] = i
      for (j = 0; j <= lb; j++) d[0, j] = j
      for (i = 1; i <= la; i++) {
        for (j = 1; j <= lb; j++) {
          cost = substr(a, i, 1) == substr(b, j, 1) ? 0 : 1
          best = d[i - 1, j] + 1
          if (d[i, j - 1] + 1 < best) best = d[i, j - 1] + 1
          if (d[i - 1, j - 1] + cost < best) best = d[i - 1, j - 1] + cost
          if (i > 1 && j > 1 \
            && substr(a, i, 1) == substr(b, j - 1, 1) \
            && substr(a, i - 1, 1) == substr(b, j, 1) \
            && d[i - 2, j - 2] + 1 < best) best = d[i - 2, j - 2] + 1
          d[i, j] = best
        }
      }
      return d[la, lb]
    }
    BEGIN {
      typo = ENVIRON["GOS_SUGGEST_INPUT"]
      max_distance = length(typo) >= 6 ? 2 : 1
      prefix_count = 0
      count = 0
      closest = max_distance + 1
    }
    {
      if (index($0, typo) == 1) {
        prefix_matches[prefix_count] = $0
        prefix_count++
        next
      }
      if (length($0) < length(typo) - max_distance) next
      if (length($0) > length(typo) + max_distance) next
      distance = osa_distance(typo, $0)
      if (distance > max_distance) next
      commands[count] = $0
      distances[count] = distance
      count++
      if (distance < closest) closest = distance
    }
    END {
      if (prefix_count > 0) {
        for (i = 0; i < prefix_count; i++) print prefix_matches[i]
        exit
      }
      for (i = 0; i < count; i++) {
        if (distances[i] == closest) print commands[i]
      }
    }
  '
}

# ─── Entrypoint ───────────────────────────────────────────────────────────────

# Commands with a JSON contract. A leading --json is only accepted for these:
# for the others it used to be swallowed silently (disabling color and
# progress, then printing human text), and it bypassed run/each's own
# rejection of the flag.
GOS_JSON_COMMANDS=" latest install rollback use check current list platforms status which verify self-verify env doctor prune version __commands __env "

# Preconditions a command needs before it runs, named so every dispatcher
# line reads as a list. The mutation lock is not among them for commands
# whose flags decide whether they mutate (use --print, rollback/uninstall
# --dry-run): those take it themselves once their arguments are parsed.
_gos_preflight() {
  local check
  for check in "$@"; do
    case "$check" in
      arch) _gos_validate_arch || return 1 ;;
      checksum-policy) { _gos_validate_checksum_policy && _gos_validate_verify_policy; } || return 1 ;;
      platform-policy) _gos_validate_platform_policy || return 1 ;;
      attestation-policy) _gos_validate_attestation_policy || return 1 ;;
      install-dir) _gos_validate_install_dir "$GOS_INSTALL_DIR" || return 1 ;;
      cache-dir) _gos_validate_cache_dir || return 1 ;;
      versions-dir) _gos_validate_versions_dir || return 1 ;;
      lock) _gos_acquire_lock || return 1 ;;
      *)
        _gos_error "internal: unknown preflight check '${check}'."
        return 1
        ;;
    esac
  done
}

_gos_brief_status() {
  local active go_path resolved project_status=0 version source project_resolved installed=""
  active=$(_gos_current)
  if [ "$active" = "none" ] && installed=$(_gos_go_version_outside_path); then
    _gos_print_styled_value 33 'Active:  ' 'none' " (go${installed} is installed in ${GOS_INSTALL_DIR}/bin, but it is not in PATH)"
  elif [ "$active" = "none" ]; then
    _gos_print_styled_value 33 'Active:  ' 'none' ' (install one with: gos latest)'
  else
    go_path=$(_gos_active_go_path 2>/dev/null) || go_path=""
    _gos_print_styled_value 32 'Active:  ' "go${active}" "${go_path:+ (${go_path})}"
  fi
  resolved=$(_gos_resolve_project_version "$PWD" 2>/dev/null) || project_status=$?
  if [ "$project_status" -eq 0 ]; then
    version="${resolved%%|*}"
    version="${version#go}"
    source="${resolved#*|*|}"
    project_resolved=$(_gos_resolve_installed_version "$version")
    local brief_matches="false"
    active="${installed:-$active}"
    if [ "$active" = "$version" ] || [ "$active" = "$project_resolved" ]; then
      brief_matches="true"
    elif [ "$active" != "none" ] && _gos_version_is_bare_minor "$version"; then
      case "$active" in
        "$version" | "$version".*) brief_matches="true" ;;
      esac
    fi
    if [ "$brief_matches" != "true" ]; then
      printf "Project: go%s (%s — run 'gos use' to switch)\n" "$version" "$(_gos_printable "$source")"
    elif [ -n "$installed" ]; then
      printf "Project: go%s (%s — run 'gos env' for the PATH setup)\n" "$version" "$(_gos_printable "$source")"
    else
      printf 'Project: go%s (%s)\n' "$version" "$(_gos_printable "$source")"
    fi
  else
    _gos_print_unusable_project 'Project: ' "$project_status" "$resolved"
  fi
  printf "Run 'gos help' for the commands and 'gos status' for the full dashboard.\n"
}

# Wrap install/latest/use/rollback so --json keeps all human output on stderr
# and emits one result (or error, via _gos_finish_status) on fd 9.
_gos_run_activation() {
  if ! _gos_json_enabled; then
    "$@"
    return
  fi
  exec 9>&1 1>&2
  _GOS_JSON_FD=9
  local rc=0
  "$@"
  rc=$?
  [ "$rc" -eq 0 ] || return "$rc"
  local ver prev changed="false" ver_json="null" prev_json="null" dir_json doc
  ver=$(_gos_slot_version)
  if [ "$_GOS_RESULT_ACTION" = "unchanged" ]; then
    prev="$ver"
  else
    prev="$_GOS_RESULT_PREVIOUS"
    changed="true"
  fi
  [ -z "$ver" ] || ver_json=$(_gos_json_string "$ver")
  [ -z "$prev" ] || prev_json=$(_gos_json_string "$prev")
  dir_json=$(_gos_json_string "$GOS_INSTALL_DIR")
  doc="{\"action\":\"${_GOS_RESULT_ACTION}\",\"changed\":${changed},\"previous_version\":${prev_json},\"version\":${ver_json},\"install_dir\":${dir_json}}"
  GOS_JSON_REPORT_EMITTED=1
  printf '%s\n' "$doc" >&9
}

main() {
  # Select in the parent before any feed pipeline/command substitution. The
  # children inherit this choice; assignments made inside them cannot memoize
  # parser discovery for subsequent queries in the parent.
  _gos_feed_parser
  local leading_json="false"
  if [ "${1:-}" = "--json" ]; then
    GOS_OUTPUT_JSON=1
    leading_json="true"
    shift
  fi

  # Bare `gos` answers the question people actually have (which Go is
  # active, what does this project want) in three lines; `gos help` still
  # lists every command.
  if [ "$#" -eq 0 ] && [ "$leading_json" != "true" ]; then
    _gos_brief_status
    return
  fi

  local cmd="${1:-help}"
  shift || true

  # Support `<command> --help` / `-h` before preflight/locks; never scan
  # child-command arguments after `run`, `each`, or `bisect`'s command slot.
  case "$cmd" in
    run)
      if [ "${1:-}" = "--help" ] || [ "${1:-}" = "-h" ]; then
        GOS_OUTPUT_JSON=0
        cmd_help "$cmd"
        return 0
      fi
      ;;
    latest | install | rollback | uninstall | use | pin | each | bisect | check | current | list | platforms | status | which | verify | prune | doctor | env | completions | self-update | selfupdate | self-verify | selfverify | self-uninstall | selfuninstall | version | help)
      local help_arg help_skip="false" help_topic="$cmd"
      [ "$help_topic" = "selfupdate" ] && help_topic="self-update"
      [ "$help_topic" = "selfverify" ] && help_topic="self-verify"
      [ "$help_topic" = "selfuninstall" ] && help_topic="self-uninstall"
      for help_arg in "$@"; do
        if [ "$help_skip" = "true" ]; then
          help_skip="false"
          continue
        fi
        case "$help_arg" in
          --) break ;;
          --from-file | --sha256 | --good | --bad | --toolchain) help_skip="true" ;;
          --help | -h)
            GOS_OUTPUT_JSON=0
            cmd_help "$help_topic"
            return 0
            ;;
          *)
            # For each and bisect, the first bare token starts the version list
            # or child command; never scan past it for --help/-h.
            if [ "$cmd" = "each" ] || [ "$cmd" = "bisect" ]; then
              [ "$help_arg" = "${help_arg#-}" ] && break
            fi
            ;;
        esac
      done
      ;;
  esac

  # Detect JSON for supported commands before preflight or an earlier invalid
  # argument can fail. Never scan run/each: their remaining arguments belong
  # to the child command, whose --json must pass through unchanged.
  case "$cmd" in
    --version | -V | -v) _gos_detect_json_args "$@" ;;
    *)
      case "$GOS_JSON_COMMANDS" in
        *" ${cmd} "*) _gos_detect_json_args "$@" ;;
      esac
      ;;
  esac

  if [ "$leading_json" = "true" ]; then
    case "$GOS_JSON_COMMANDS" in
      *" ${cmd} "*) ;;
      *)
        _gos_fail usage "gos ${cmd} does not support --json."
        return 1
        ;;
    esac
  fi

  case "$cmd" in
    latest)
      _gos_preflight arch checksum-policy platform-policy install-dir cache-dir versions-dir || return 1
      _gos_run_activation cmd_latest "$@"
      ;;
    install)
      _gos_preflight arch checksum-policy platform-policy install-dir cache-dir versions-dir || return 1
      _gos_run_activation cmd_install "$@"
      ;;
    run)
      GOS_PROGRESS_FD=2
      _gos_preflight arch checksum-policy platform-policy install-dir cache-dir versions-dir || return 1
      cmd_run "$@"
      ;;
    each)
      GOS_PROGRESS_FD=2
      # Each version installs under its own lock; no command-level lock here.
      _gos_preflight arch checksum-policy platform-policy install-dir cache-dir versions-dir || return 1
      cmd_each "$@"
      ;;
    bisect)
      GOS_PROGRESS_FD=2
      _gos_preflight arch checksum-policy platform-policy install-dir cache-dir versions-dir || return 1
      cmd_bisect "$@"
      ;;
    use)
      _gos_preflight arch checksum-policy platform-policy install-dir cache-dir versions-dir || return 1
      local use_print="false" use_arg
      for use_arg in "$@"; do
        [ "$use_arg" = "--print" ] && use_print="true"
      done
      if [ "$use_print" = "true" ]; then
        cmd_use "$@"
      else
        _gos_run_activation cmd_use "$@"
      fi
      ;;
    pin) cmd_pin "$@" ;;
    rollback)
      _gos_preflight install-dir versions-dir || return 1
      _gos_run_activation cmd_rollback "$@"
      ;;
    prune)
      _gos_preflight install-dir cache-dir || return 1
      cmd_prune "$@"
      ;;
    check)
      _gos_preflight platform-policy cache-dir || return 1
      cmd_check "$@"
      ;;
    self-update | selfupdate)
      # cmd_self_update resolves the running file and locks that exact path;
      # GOS_INSTALL_DIR is unrelated to the script being replaced.
      _gos_preflight attestation-policy || return 1
      cmd_self_update "$@"
      ;;
    self-uninstall | selfuninstall)
      cmd_self_uninstall "$@"
      ;;
    uninstall)
      _gos_preflight install-dir versions-dir || return 1
      cmd_uninstall "$@"
      ;;
    env)
      _gos_preflight install-dir || return 1
      cmd_env "$@"
      ;;
    __commands) cmd___commands "$@" ;;
    __env) cmd___env "$@" ;;
    __project-version) cmd___project_version "$@" ;;
    completions) cmd_completions "$@" ;;
    current) cmd_current "$@" ;;
    list)
      _gos_preflight cache-dir || return 1
      cmd_list "$@"
      ;;
    platforms)
      _gos_preflight cache-dir || return 1
      cmd_platforms "$@"
      ;;
    status) cmd_status "$@" ;;
    which) cmd_which "$@" ;;
    verify)
      # Read-only: archives are downloaded or snapshotted into private staging.
      _gos_preflight arch checksum-policy install-dir cache-dir versions-dir || return 1
      cmd_verify "$@"
      ;;
    self-verify | selfverify)
      _gos_preflight attestation-policy || return 1
      cmd_self_verify "$@"
      ;;
    __versions) cmd___versions "$@" ;;
    doctor) cmd_doctor "$@" ;;
    version | --version | -V | -v) cmd_version "$@" ;;
    help | --help | -h) cmd_help "$@" ;;
    *)
      _gos_report_unknown_command "$cmd"
      cmd_help
      return 1
      ;;
  esac
}

main "$@"

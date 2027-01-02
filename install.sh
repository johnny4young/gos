#!/usr/bin/env bash
set -euo pipefail

# NOTE: This installer downloads and runs code from GitHub over HTTPS.
# For maximum security, consider cloning the repo and verifying manually:
#   git clone https://github.com/johnny4young/gos.git
#   cp gos/gos.sh /usr/local/bin/gos && chmod +x /usr/local/bin/gos

GOS_BIN_DIR="${GOS_BIN_DIR-/usr/local/bin}"

# These two values are patched by the release workflow when this script is
# shipped as a release asset. When unpatched (running from main), we fall back
# to fetching gos.sh from main without checksum verification.
GOS_RELEASE_TAG="UPDATE_ON_RELEASE"
GOS_EXPECTED_SHA256="UPDATE_ON_RELEASE"

GOS_RELEASE_REPO="johnny4young/gos"
GOS_RELEASE_SIGNER_WORKFLOW="${GOS_RELEASE_REPO}/.github/workflows/release.yml"

if [ "$GOS_RELEASE_TAG" != "UPDATE_ON_RELEASE" ]; then
  GOS_SCRIPT_URL="https://github.com/johnny4young/gos/releases/download/${GOS_RELEASE_TAG}/gos.sh"
else
  GOS_SCRIPT_URL="https://raw.githubusercontent.com/johnny4young/gos/main/gos.sh"
fi

_usage() {
  echo "Usage: install.sh" >&2
}

_validate_inputs() {
  if [ "$#" -gt 0 ]; then
    echo "Error: unexpected argument: $1" >&2
    _usage
    return 2
  fi

  case "${GOS_REQUIRE_CHECKSUM:-}" in
    '' | 1 | feed) ;;
    *)
      echo "Error: GOS_REQUIRE_CHECKSUM='${GOS_REQUIRE_CHECKSUM}' must be unset, '1', or 'feed'." >&2
      return 1
      ;;
  esac

  case "${GOS_REQUIRE_ATTESTATION:-}" in
    '' | 0 | 1) ;;
    *)
      echo "Error: GOS_REQUIRE_ATTESTATION='${GOS_REQUIRE_ATTESTATION}' must be unset, '0', or '1'." >&2
      return 1
      ;;
  esac
  if [ "${GOS_REQUIRE_ATTESTATION:-}" = "1" ] && [ "$GOS_RELEASE_TAG" = "UPDATE_ON_RELEASE" ]; then
    echo "Error: GOS_REQUIRE_ATTESTATION=1 but this installer is not release-pinned." >&2
    echo "Use the release asset instead:" >&2
    echo "  curl -fsSL https://github.com/johnny4young/gos/releases/latest/download/install.sh | GOS_REQUIRE_ATTESTATION=1 bash" >&2
    return 1
  fi

  if [ -z "$GOS_BIN_DIR" ]; then
    echo "Error: GOS_BIN_DIR is empty." >&2
    return 1
  fi
  case "$GOS_BIN_DIR" in
    /*) ;;
    *)
      echo "Error: GOS_BIN_DIR='${GOS_BIN_DIR}' must be an absolute path." >&2
      return 1
      ;;
  esac
  case "$GOS_BIN_DIR" in
    *$'\n'* | *$'\r'* | *$'\t'*)
      echo "Error: GOS_BIN_DIR must not contain control characters." >&2
      return 1
      ;;
  esac
  case "/${GOS_BIN_DIR}/" in
    *"/../"* | *"/./"*)
      echo "Error: GOS_BIN_DIR='${GOS_BIN_DIR}' must not contain . or .. path components." >&2
      return 1
      ;;
  esac
  case "$GOS_BIN_DIR" in
    *[!/]*) ;;
    *)
      echo "Error: GOS_BIN_DIR must not resolve to the filesystem root." >&2
      return 1
      ;;
  esac
  # Strip trailing slashes so the PATH hint below compares like with like:
  # /usr/local/bin/ is on PATH as /usr/local/bin.
  while [ "$GOS_BIN_DIR" != "${GOS_BIN_DIR%/}" ]; do
    GOS_BIN_DIR="${GOS_BIN_DIR%/}"
  done
}

# Cross-platform SHA256 helper (Linux, macOS, FreeBSD/OpenBSD/DragonFly, NetBSD)
_sha256() {
  local empty_sha="e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
  if command -v sha256sum &>/dev/null; then
    sha256sum "$1" | cut -d' ' -f1
  elif command -v shasum &>/dev/null; then
    shasum -a 256 "$1" | cut -d' ' -f1
  elif command -v sha256 &>/dev/null \
    && [ "$(printf '' | sha256 -q 2>/dev/null || true)" = "$empty_sha" ]; then
    sha256 -q "$1" | cut -d' ' -f1
  elif command -v cksum &>/dev/null \
    && [ "$(printf '' | cksum -a sha256 -q 2>/dev/null || true)" = "$empty_sha" ]; then
    cksum -a sha256 -q "$1" | cut -d' ' -f1
  else
    echo ""
  fi
}

# Download a URL to a file. HTTPS only, even across redirects.
# Supports curl and GNU wget so the installer matches gos.sh's download tooling.
_download() {
  local url="$1" output="$2" help_out=""
  if command -v curl &>/dev/null; then
    # --max-time bounds the whole transfer: --connect-timeout only covers the
    # handshake, so a server that accepts and then stalls would hang forever.
    curl --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 15 --max-time 60 --retry 2 -fsSL -o "$output" "$url"
  elif command -v wget &>/dev/null; then
    help_out=$(wget --help 2>&1) || true
    case "$help_out" in
      *--https-only*--secure-protocol* | *--secure-protocol*--https-only*) ;;
      *)
        echo "Error: wget on PATH lacks --https-only/--secure-protocol (BusyBox wget?). Install curl or GNU wget." >&2
        return 1
        ;;
    esac
    # wget reads ~/.netrc unless told not to; curl does not by default.
    wget --https-only --secure-protocol=TLSv1_2 --timeout=15 --tries=3 -e netrc=off -qO "$output" "$url"
  else
    echo "Error: neither curl nor wget found. Install one and try again." >&2
    return 1
  fi
}

# "feed" is gos.sh's stricter variant; for the installer both values mean
# "fail closed when the download cannot be verified".
_require_checksum() {
  [ "${GOS_REQUIRE_CHECKSUM:-}" = "1" ] || [ "${GOS_REQUIRE_CHECKSUM:-}" = "feed" ]
}

# Verify integrity if a checksum is configured and tools are available.
# GOS_REQUIRE_CHECKSUM=1 turns every skipped verification into a hard failure.
_verify_checksum() {
  local file="$1" actual_sha

  if [ "$GOS_EXPECTED_SHA256" = "UPDATE_ON_RELEASE" ]; then
    if _require_checksum; then
      echo "Error: GOS_REQUIRE_CHECKSUM=1 but this installer is not release-pinned." >&2
      echo "Use the release asset instead:" >&2
      echo "  curl -fsSL https://github.com/johnny4young/gos/releases/latest/download/install.sh | GOS_REQUIRE_CHECKSUM=${GOS_REQUIRE_CHECKSUM} bash" >&2
      return 1
    fi
    echo "Warning: no release checksum configured, skipping integrity check." >&2
    echo "         For a pinned, verified install use:" >&2
    echo "         curl -fsSL https://github.com/johnny4young/gos/releases/latest/download/install.sh | bash" >&2
    return 0
  fi

  actual_sha=$(_sha256 "$file")
  if [ -z "$actual_sha" ]; then
    if _require_checksum; then
      echo "Error: GOS_REQUIRE_CHECKSUM=1 but no SHA256 tool (sha256sum or shasum) was found." >&2
      return 1
    fi
    echo "Warning: no SHA256 tool found, skipping integrity check." >&2
    return 0
  fi

  if [ "$actual_sha" != "$GOS_EXPECTED_SHA256" ]; then
    echo "Error: checksum mismatch! Download may be corrupted or tampered with." >&2
    echo "  Expected: ${GOS_EXPECTED_SHA256}" >&2
    echo "  Got:      ${actual_sha}" >&2
    return 1
  fi

  echo "Checksum verified."
}

# Copied verbatim from gos.sh, which is not trusted yet at this point.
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

# Prove that the release workflow built the download. Scripts from main have no attestation.
_verify_attestation() {
  local file="$1" detail

  [ "$GOS_RELEASE_TAG" != "UPDATE_ON_RELEASE" ] || return 0

  ! command -v gh &>/dev/null || echo "Verifying the release attestation..."
  _gos_verify_release_attestation_isolating "$file" "${GOS_TMP_DIR}/gh"
  if [ "$_GOS_ATTESTATION_STATE" = "verified" ]; then
    echo "Attestation verified (${GOS_RELEASE_SIGNER_WORKFLOW})."
    return 0
  fi

  detail="${_GOS_ATTESTATION_DETAIL:-gh could not verify}"
  if [ "$_GOS_ATTESTATION_STATE" = "failed" ]; then
    echo "Error: release attestation verification failed (${detail}). Aborting." >&2
    _gh_download_hint
    return 1
  fi

  command -v gh &>/dev/null || detail="gh CLI not installed"
  if [ "${GOS_REQUIRE_ATTESTATION:-}" = "1" ]; then
    echo "Error: GOS_REQUIRE_ATTESTATION=1 but the release attestation could not be verified (${detail}). Aborting." >&2
    return 1
  fi
  echo "Warning: release attestation not verified (${detail})." >&2
}

_gos_warning() { printf 'Warning: %s\n' "$1" >&2; }

# GNU stat first: its -f reports on the file system instead of failing.
_gos_path_uid() {
  local path="$1"
  stat -c %u "$path" 2>/dev/null || stat -f %u "$path" 2>/dev/null
}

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

_gos_is_root() {
  local uid
  uid=$(id -u 2>/dev/null) || uid="$EUID"
  [ "$uid" = "0" ]
}

# Whether other accounts cannot replace what root puts in a directory: it is
# root's, and closed to other writers unless sticky.
_gos_only_root_can_replace_in() {
  [ "$(_gos_path_uid "$1")" = "0" ] \
    && [ -n "$(find "$1" -prune \( -perm -1000 -o ! -perm -0020 ! -perm -0002 \))" ]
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

# Only use sudo if the target directory is not writable
_maybe_sudo() {
  if [ -w "$GOS_BIN_DIR" ]; then
    "$@"
    return
  fi

  if ! command -v sudo >/dev/null 2>&1; then
    echo "Error: ${GOS_BIN_DIR} is not writable and sudo is unavailable." >&2
    echo "Re-run with GOS_BIN_DIR set to a writable directory, e.g.:" >&2
    echo "  curl -fsSL .../install.sh | GOS_BIN_DIR=\"\$HOME/.local/bin\" bash" >&2
    return 1
  fi

  sudo "$@"
}

_prepare_bin_dir() {
  if [ -d "$GOS_BIN_DIR" ]; then
    return 0
  fi

  if mkdir -p "$GOS_BIN_DIR" 2>/dev/null; then
    return 0
  fi

  if command -v sudo >/dev/null 2>&1 && sudo mkdir -p "$GOS_BIN_DIR"; then
    return 0
  fi

  echo "Error: failed to create GOS_BIN_DIR='${GOS_BIN_DIR}'." >&2
  echo "Create it manually or choose a writable install directory." >&2
  return 1
}

GOS_TMP_DIR=""
GOS_STAGED_FILE=""

# Refuse anything that is not a parseable gos script. The unpinned (main)
# install path has no checksum at all, so a captive portal or proxy answering
# 200 with HTML would otherwise be chmod 0755'd into GOS_BIN_DIR. gos self-update
# applies the same syntax check before activating a download.
_verify_script() {
  local file="$1"
  if [ ! -s "$file" ]; then
    echo "Error: the downloaded gos script is empty. Aborting." >&2
    return 1
  fi
  if ! grep -q '^GOS_VERSION=' "$file" || ! bash -n "$file" 2>/dev/null; then
    echo "Error: the download from ${GOS_SCRIPT_URL} is not a gos script (a proxy or captive portal may have answered instead). Aborting." >&2
    return 1
  fi
}

_cleanup_tmp() {
  if [ -n "$GOS_STAGED_FILE" ] && [ -e "$GOS_STAGED_FILE" ]; then
    _maybe_sudo rm -f "$GOS_STAGED_FILE" 2>/dev/null || rm -f "$GOS_STAGED_FILE" 2>/dev/null || true
  fi
  if [ -n "$GOS_TMP_DIR" ] && [ -d "$GOS_TMP_DIR" ]; then
    rm -rf "$GOS_TMP_DIR"
  fi
}

main() {
  local tmp_dir tmp_file staged_file

  _validate_inputs "$@" || return "$?"

  # Use a unique temp directory to prevent symlink/TOCTOU attacks; the trap
  # cleans it on every exit path, including interrupts.
  _gos_make_work_dir || {
    echo "Error: failed to create temp directory." >&2
    return 1
  }
  tmp_dir="$GOS_TMP_DIR"
  tmp_file="${tmp_dir}/gos"
  trap _cleanup_tmp EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM

  echo "Downloading gos..."
  if ! _download "$GOS_SCRIPT_URL" "$tmp_file"; then
    echo "Error: could not download gos from ${GOS_SCRIPT_URL}." >&2
    echo "The network may be down or GitHub may be temporarily unavailable; try again in a moment." >&2
    return 1
  fi

  _verify_checksum "$tmp_file"
  _verify_attestation "$tmp_file"
  _verify_script "$tmp_file"
  if ! chmod 0755 "$tmp_file"; then
    echo "Error: failed to make the downloaded gos executable before installation." >&2
    return 1
  fi

  _prepare_bin_dir
  # Create an O_EXCL sibling in GOS_BIN_DIR first so the final mv is an atomic
  # same-FS rename even when TMPDIR is on a separate filesystem (e.g. tmpfs).
  staged_file=$(_maybe_sudo mktemp "${GOS_BIN_DIR}/.gos.new.XXXXXX") || {
    echo "Error: failed to stage replacement in ${GOS_BIN_DIR}." >&2
    return 1
  }
  GOS_STAGED_FILE="$staged_file"
  _maybe_sudo cp "$tmp_file" "$staged_file"
  _maybe_sudo chmod 0755 "$staged_file"
  if [ ! -f "$staged_file" ] || [ -L "$staged_file" ]; then
    echo "Error: staged replacement is not a regular file: ${staged_file}." >&2
    return 1
  fi
  _maybe_sudo mv -f "$staged_file" "$GOS_BIN_DIR/gos"
  GOS_STAGED_FILE=""
  _next_steps
}

# Print concrete next steps after a successful install: fix PATH if needed,
# install Go, enable completions for the detected shell, and where to look next.
_next_steps() {
  local shell_name
  echo "gos installed to ${GOS_BIN_DIR}/gos"
  echo ""
  echo "Next steps:"
  case ":${PATH}:" in
    *":${GOS_BIN_DIR}:"*) ;;
    *)
      echo "  • Add gos to your PATH (it is not there yet):"
      echo "      export PATH=\"${GOS_BIN_DIR}:\$PATH\""
      ;;
  esac
  shell_name=$(basename "${SHELL:-}")
  echo "  • Install the latest Go:   gos latest"
  echo "  • Add Go to your PATH now and in your shell profile:"
  if [ "$shell_name" = "fish" ]; then
    echo '      gos env --fish | source'
  else
    # shellcheck disable=SC2016 # Printed for the user to run.
    echo '      eval "$(gos env)"'
  fi
  case "$shell_name" in
    bash | zsh | fish)
      echo "  • Enable tab-completion:   gos completions ${shell_name} --install"
      ;;
    *)
      echo "  • Enable tab-completion:   gos completions <bash|zsh|fish> --install"
      ;;
  esac
  echo "  • See all commands:        gos help"
}

# Everything is wrapped in main() so a partially downloaded script does nothing
# when piped to bash: execution starts only after the full file has parsed.
main "$@"

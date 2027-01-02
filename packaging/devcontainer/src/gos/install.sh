#!/bin/sh
set -eu

gos_version="${VERSION:-latest}"
go_version="${GOVERSION:-none}"
target_gos_home="${GOSHOME:-}"
require_attestation="${REQUIREATTESTATION:-false}"
remote_user="${_REMOTE_USER:-}"

unset GOVERSION GOS_INSTALL_DIR GOS_VERSIONS_DIR GOS_CACHE_DIR

GOS_REPO="johnny4young/gos"
GOS_SIGNER_WORKFLOW="johnny4young/gos/.github/workflows/release.yml"
GOS_BIN_DIR="/usr/local/bin"
DEFAULT_GOS_HOME="/usr/local/gos"

fail() {
  printf 'Error: %s\n' "$*" >&2
  exit 1
}

has_control_chars() {
  # Octal range avoids POSIX [:print:] classes unsupported by BusyBox tr.
  ctrl_count=$(printf '%s' "$1" | LC_ALL=C tr -cd '\001-\037\177' | wc -c)
  [ "$ctrl_count" -ne 0 ]
}

normalize_uint() {
  normalized_uint="$1"
  case "$normalized_uint" in
    "" | *[!0-9]*) return 1 ;;
  esac
  while [ "${#normalized_uint}" -gt 1 ]; do
    case "$normalized_uint" in
      0*) normalized_uint="${normalized_uint#0}" ;;
      *) break ;;
    esac
  done
}

validate_username() {
  if has_control_chars "$1"; then
    return 1
  fi
  case "$1" in
    "" | . | .. | -* | *[!A-Za-z0-9._-]*)
      return 1
      ;;
  esac
  return 0
}

check_gos_home_path() {
  check_path="$1"
  orig_path="$2"

  case "$check_path" in
    /*/*) ;;
    *) fail "gosHome='${orig_path}' must be a dedicated subdirectory (not a system root)." ;;
  esac
  case "$check_path" in
    "${DEFAULT_GOS_HOME}/"*)
      fail "gosHome='${orig_path}' must not be nested inside ${DEFAULT_GOS_HOME}."
      ;;
  esac
  case "$check_path" in
    / | /usr | /usr/local | /home | /var | /var/tmp | /opt | /tmp | /root | /run | /var/run | \
      /etc | /etc/* | \
      /bin | /bin/* | \
      /sbin | /sbin/* | \
      /lib | /lib/* | \
      /lib64 | /lib64/* | \
      /usr/bin | /usr/bin/* | \
      /usr/sbin | /usr/sbin/* | \
      /usr/lib | /usr/lib/* | \
      /usr/lib64 | /usr/lib64/* | \
      /usr/include | /usr/include/* | \
      /usr/local/bin | /usr/local/bin/* | \
      /usr/local/sbin | /usr/local/sbin/* | \
      /usr/local/etc | /usr/local/etc/* | \
      /usr/local/lib | /usr/local/lib/* | \
      /usr/local/lib64 | /usr/local/lib64/* | \
      /usr/local/include | /usr/local/include/* | \
      /proc | /proc/* | \
      /sys | /sys/* | \
      /dev | /dev/*)
      fail "gosHome='${orig_path}' must be a dedicated subdirectory (not a system root)."
      ;;
  esac
}

is_semver_num() {
  case "$1" in
    0) return 0 ;;
    [1-9]) return 0 ;;
    [1-9]*[!0-9]*) return 1 ;;
    [1-9]*) return 0 ;;
    *) return 1 ;;
  esac
}

# Parses [v]X.Y.Z[-prerelease], sets parsed_semver, and enforces the numeric floor.
parse_and_check_version() {
  raw_ver="$1"
  req_maj="$2"
  req_min="$3"
  req_pat="$4"
  floor_msg="$5"

  if has_control_chars "$raw_ver"; then
    fail "invalid version '${raw_ver}' (expected 'latest' or X.Y.Z)."
  fi

  ver="${raw_ver#v}"
  case "$ver" in
    "" | *-) fail "invalid version '${raw_ver}' (expected 'latest' or X.Y.Z)." ;;
    *-*)
      core="${ver%%-*}"
      prerelease="${ver#*-}"
      ;;
    *)
      core="$ver"
      prerelease=""
      ;;
  esac

  case "$core" in
    *.*.*.*) fail "invalid version '${raw_ver}' (expected 'latest' or X.Y.Z)." ;;
    *.*.*)
      maj="${core%%.*}"
      rest="${core#*.}"
      min="${rest%%.*}"
      pat="${rest#*.}"
      ;;
    *) fail "invalid version '${raw_ver}' (expected 'latest' or X.Y.Z)." ;;
  esac

  if ! is_semver_num "$maj" || ! is_semver_num "$min" || ! is_semver_num "$pat"; then
    fail "invalid version '${raw_ver}' (expected 'latest' or X.Y.Z)."
  fi

  if [ -n "$prerelease" ]; then
    case "$prerelease" in
      .* | *. | *..* | *[!0-9A-Za-z.-]*)
        fail "invalid version '${raw_ver}' (expected 'latest' or X.Y.Z)."
        ;;
    esac
  fi

  if [ "$maj" -lt "$req_maj" ]; then
    fail "$floor_msg"
  fi
  if [ "$maj" -eq "$req_maj" ] && [ "$min" -lt "$req_min" ]; then
    fail "$floor_msg"
  fi
  if [ "$maj" -eq "$req_maj" ] && [ "$min" -eq "$req_min" ] && [ "$pat" -lt "$req_pat" ]; then
    fail "$floor_msg"
  fi
  if [ "$maj" -eq "$req_maj" ] && [ "$min" -eq "$req_min" ] && [ "$pat" -eq "$req_pat" ] && [ -n "$prerelease" ]; then
    fail "$floor_msg"
  fi

  parsed_semver="$ver"
}

validate_inputs() {
  case "$require_attestation" in
    true | false) ;;
    *) fail "requireAttestation must be 'true' or 'false' (got '${require_attestation}')." ;;
  esac

  if has_control_chars "$gos_version"; then
    fail "invalid version '${gos_version}' (expected 'latest' or X.Y.Z)."
  fi
  pinned_version=""
  if [ "$gos_version" != "latest" ]; then
    parse_and_check_version "$gos_version" 1 12 0 \
      "version '${gos_version}' is unsupported; Dev Container Feature requires gos >= 1.12.0 (Unix GOS_HOME support)."
    if [ "$require_attestation" = "true" ]; then
      parse_and_check_version "$gos_version" 1 14 0 \
        "version '${gos_version}' does not support requireAttestation=true; gos >= 1.14.0 is required."
    fi
    pinned_version="$parsed_semver"
  fi

  if has_control_chars "$go_version"; then
    fail "invalid goVersion '${go_version}' (expected 'none', 'latest', or a Go version such as '1.25' or '1.25.0')."
  fi
  if [ "$go_version" != "none" ] && [ "$go_version" != "latest" ]; then
    case "$go_version" in
      *..* | *[!0-9A-Za-z._-]*)
        fail "invalid goVersion '${go_version}' (expected 'none', 'latest', or a Go version such as '1.25' or '1.25.0')."
        ;;
      [0-9]*.*)
        go_maj="${go_version%%.*}"
        go_rest="${go_version#*.}"
        case "$go_maj" in
          "" | *[!0-9]*)
            fail "invalid goVersion '${go_version}' (expected 'none', 'latest', or a Go version such as '1.25' or '1.25.0')."
            ;;
        esac
        case "$go_rest" in
          [0-9]*) ;;
          *)
            fail "invalid goVersion '${go_version}' (expected 'none', 'latest', or a Go version such as '1.25' or '1.25.0')."
            ;;
        esac
        ;;
      *)
        fail "invalid goVersion '${go_version}' (expected 'none', 'latest', or a Go version such as '1.25' or '1.25.0')."
        ;;
    esac
  fi

  if [ -z "$target_gos_home" ]; then
    target_gos_home="$DEFAULT_GOS_HOME"
  fi
  if has_control_chars "$target_gos_home"; then
    fail "gosHome must not contain control characters."
  fi
  case "$target_gos_home" in
    /*) ;;
    *) fail "gosHome='${target_gos_home}' must be an absolute path." ;;
  esac
  case "$target_gos_home" in
    *[!/]*) ;;
    *) fail "gosHome='${target_gos_home}' must not be the filesystem root." ;;
  esac
  case "$target_gos_home" in
    *:*) fail "gosHome='${target_gos_home}' must not contain ':'." ;;
  esac
  case "/${target_gos_home}/" in
    */./* | */../*) fail "gosHome='${target_gos_home}' must not contain . or .. path components." ;;
  esac

  target_gos_home=$(printf '%s' "$target_gos_home" | tr -s '/')
  while [ "$target_gos_home" != "/" ] && [ "$target_gos_home" != "${target_gos_home%/}" ]; do
    target_gos_home="${target_gos_home%/}"
  done

  check_gos_home_path "$target_gos_home" "$target_gos_home"

  if [ -z "$remote_user" ]; then
    remote_user="root"
  fi
  if ! validate_username "$remote_user"; then
    fail "invalid _REMOTE_USER '${remote_user}'."
  fi
}

validate_filesystem() {
  if [ -L "$target_gos_home" ]; then
    fail "gosHome='${target_gos_home}' must not be a symlink."
  fi
  if [ -e "$target_gos_home" ] && [ ! -d "$target_gos_home" ]; then
    fail "gosHome='${target_gos_home}' already exists and is not a directory."
  fi

  walk_path="$target_gos_home"
  while [ "$walk_path" != "/" ]; do
    parent_path=$(dirname "$walk_path")
    if [ "$parent_path" != "/" ]; then
      if [ -L "$parent_path" ]; then
        fail "gosHome='${target_gos_home}' must not traverse symlinked ancestor '${parent_path}'."
      fi
      if [ -e "$parent_path" ] && [ ! -d "$parent_path" ]; then
        fail "gosHome='${target_gos_home}' has non-directory ancestor '${parent_path}'."
      fi
    fi
    walk_path="$parent_path"
  done

  existing_ancestor="$target_gos_home"
  rel_suffix=""
  while [ ! -e "$existing_ancestor" ] && [ "$existing_ancestor" != "/" ]; do
    comp="${existing_ancestor##*/}"
    rel_suffix="/${comp}${rel_suffix}"
    existing_ancestor=$(dirname "$existing_ancestor")
  done
  if [ -L "$existing_ancestor" ]; then
    fail "gosHome='${target_gos_home}' must not traverse symlinked ancestor '${existing_ancestor}'."
  fi
  if [ ! -d "$existing_ancestor" ]; then
    fail "gosHome='${target_gos_home}' has non-directory ancestor '${existing_ancestor}'."
  fi
  canonical_ancestor=$(cd -P "$existing_ancestor" && pwd -P) \
    || fail "failed to resolve canonical path for gosHome='${target_gos_home}'."
  if [ "$canonical_ancestor" = "/" ]; then
    canonical_target="${rel_suffix:-/}"
  else
    canonical_target="${canonical_ancestor}${rel_suffix}"
  fi
  check_gos_home_path "$canonical_target" "$target_gos_home"

  if [ -d "$target_gos_home" ]; then
    for entry in "$target_gos_home"/* "$target_gos_home"/.[!.]* "$target_gos_home"/..?*; do
      [ -e "$entry" ] || [ -L "$entry" ] || continue
      base="${entry##*/}"
      case "$base" in
        go | go.gos-* | versions | cache | .lock | .gos-lock*) ;;
        *)
          fail "gosHome='${target_gos_home}' already exists and contains non-gos entry '${base}'; choose a dedicated directory."
          ;;
      esac
    done
  fi
  if [ "$target_gos_home" != "$DEFAULT_GOS_HOME" ] && [ -e "$DEFAULT_GOS_HOME" ] && [ ! -L "$DEFAULT_GOS_HOME" ]; then
    fail "${DEFAULT_GOS_HOME} already exists and is not a symlink; cannot link custom gosHome='${target_gos_home}'."
  fi
}

has_ca_bundle() {
  [ -r /etc/ssl/certs/ca-certificates.crt ] \
    || [ -r /etc/ssl/cert.pem ] \
    || [ -r /etc/pki/tls/certs/ca-bundle.crt ]
}

ensure_prerequisites() {
  missing_tools=""
  need_ca=0
  for tool in bash curl tar gzip sha256sum; do
    if ! command -v "$tool" >/dev/null 2>&1; then
      missing_tools="${missing_tools:+${missing_tools} }${tool}"
    fi
  done
  if ! has_ca_bundle; then
    need_ca=1
  fi
  if [ -z "$missing_tools" ] && [ "$need_ca" -eq 0 ]; then
    return 0
  fi

  if command -v apt-get >/dev/null 2>&1; then
    pkgs=""
    for tool in $missing_tools; do
      case "$tool" in
        sha256sum) pkgs="${pkgs:+${pkgs} }coreutils" ;;
        *) pkgs="${pkgs:+${pkgs} }${tool}" ;;
      esac
    done
    if [ "$need_ca" -eq 1 ]; then
      pkgs="${pkgs:+${pkgs} }ca-certificates"
    fi
    # shellcheck disable=SC2086 # pkgs is built from a fixed list of package names.
    DEBIAN_FRONTEND=noninteractive apt-get update \
      && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends $pkgs \
      && rm -rf /var/lib/apt/lists/*
  elif command -v apk >/dev/null 2>&1; then
    pkgs=""
    for tool in $missing_tools; do
      case "$tool" in
        sha256sum) pkgs="${pkgs:+${pkgs} }coreutils" ;;
        *) pkgs="${pkgs:+${pkgs} }${tool}" ;;
      esac
    done
    if [ "$need_ca" -eq 1 ]; then
      pkgs="${pkgs:+${pkgs} }ca-certificates"
    fi
    # shellcheck disable=SC2086 # pkgs is built from a fixed list of package names.
    apk add --no-cache $pkgs
  else
    if [ "$need_ca" -eq 1 ]; then
      missing_tools="${missing_tools:+${missing_tools} }ca-certificates"
    fi
    fail "missing required prerequisites (${missing_tools}) and no supported package manager (apt-get or apk) found."
  fi

  for tool in bash curl tar gzip sha256sum; do
    command -v "$tool" >/dev/null 2>&1 \
      || fail "prerequisite '${tool}' is still missing after package installation."
  done
  has_ca_bundle || fail "CA certificate bundle is still missing after package installation."
}

curl_fetch() {
  curl --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --connect-timeout 15 --max-time 120 --retry 2 \
    -fsSL -o "$2" "$1"
}

verify_bundle() {
  GH_HOST=github.com \
    XDG_CACHE_HOME="${tmp_dir}/gh" \
    XDG_STATE_HOME="${tmp_dir}/gh" \
    gh attestation verify \
    --bundle "${tmp_dir}/gos-assets.sigstore.json" \
    --repo "$GOS_REPO" \
    --signer-workflow "$GOS_SIGNER_WORKFLOW" \
    --source-ref "refs/tags/v${expected_ver}" \
    --deny-self-hosted-runners \
    -- "$1" </dev/null
}

resolve_remote_user() {
  remote_login=""
  remote_uid="0"
  non_root_owner=0

  case "$remote_user" in
    *[!0-9]*)
      if [ "$remote_user" = "root" ]; then
        return 0
      fi
      if resolved_uid=$(id -u "$remote_user" 2>/dev/null) \
        && resolved_name=$(id -un "$remote_user" 2>/dev/null); then
        if ! validate_username "$resolved_name"; then
          fail "resolved _REMOTE_USER '${resolved_name}' contains invalid characters."
        fi
        normalize_uint "$resolved_uid" \
          || fail "resolved UID '${resolved_uid}' for _REMOTE_USER '${resolved_name}' is invalid."
        if [ "$normalized_uint" != "0" ]; then
          remote_uid="$normalized_uint"
          remote_login="$resolved_name"
          non_root_owner=1
        fi
      fi
      ;;
    *)
      normalize_uint "$remote_user" \
        || fail "invalid numeric _REMOTE_USER '${remote_user}'."
      target_uid="$normalized_uint"
      if [ "$target_uid" = "0" ]; then
        return 0
      fi
      resolved_name=$(id -un "$remote_user" 2>/dev/null || true)
      if [ -z "$resolved_name" ] && [ -r /etc/passwd ]; then
        while IFS=: read -r pw_name _ pw_uid _ || [ -n "${pw_name:-}" ]; do
          normalize_uint "$pw_uid" || continue
          if [ "$normalized_uint" = "$target_uid" ]; then
            resolved_name="$pw_name"
            break
          fi
        done </etc/passwd
      fi
      if [ -z "$resolved_name" ]; then
        fail "cannot resolve numeric _REMOTE_USER '${remote_user}' to a login name."
      fi
      if ! validate_username "$resolved_name"; then
        fail "resolved _REMOTE_USER '${resolved_name}' contains invalid characters."
      fi
      resolved_uid=$(id -u "$resolved_name" 2>/dev/null) \
        || fail "resolved _REMOTE_USER '${resolved_name}' is not a valid user."
      normalize_uint "$resolved_uid" \
        || fail "resolved UID '${resolved_uid}' for _REMOTE_USER '${resolved_name}' is invalid."
      if [ "$normalized_uint" != "0" ]; then
        remote_uid="$normalized_uint"
        remote_login="$resolved_name"
        non_root_owner=1
      fi
      ;;
  esac
}

ensure_gos_group_for_user() {
  user="$1"
  if ! grep -q '^gos:' /etc/group 2>/dev/null; then
    if command -v groupadd >/dev/null 2>&1; then
      groupadd -r gos
    elif command -v addgroup >/dev/null 2>&1; then
      addgroup -S gos
    else
      fail "cannot create 'gos' group: neither groupadd nor addgroup is available."
    fi
  fi

  user_groups=" $(id -Gn "$user") "
  case "$user_groups" in
    *" gos "*) ;;
    *)
      if command -v usermod >/dev/null 2>&1; then
        usermod -aG gos "$user"
      elif command -v addgroup >/dev/null 2>&1; then
        addgroup "$user" gos
      else
        fail "cannot add '${user}' to 'gos' group: neither usermod nor addgroup is available."
      fi
      ;;
  esac
}

validate_inputs

if [ "$(id -u)" -ne 0 ]; then
  fail "this feature must be installed as root."
fi

if [ "$require_attestation" = "true" ] && ! command -v gh >/dev/null 2>&1; then
  fail "requireAttestation=true requires the GitHub CLI (gh) on PATH."
fi

validate_filesystem
resolve_remote_user
ensure_prerequisites

tmp_dir=$(mktemp -d) || fail "failed to create temporary directory."
chmod 0700 "$tmp_dir"
trap 'rm -rf "$tmp_dir"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

bundle_url=""
expected_ver=""
if [ -n "$pinned_version" ]; then
  expected_ver="$pinned_version"
  release_base="https://github.com/${GOS_REPO}/releases/download/v${expected_ver}"
  install_url="${release_base}/install.sh"
  bundle_url="${release_base}/gos-assets.sigstore.json"
elif [ "$require_attestation" = "true" ]; then
  redirect_url=$(curl --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --connect-timeout 15 --max-time 60 --retry 2 \
    -fsS -I -o /dev/null -w '%{redirect_url}' \
    "https://github.com/${GOS_REPO}/releases/latest") \
    || fail "failed to resolve latest gos release tag."
  case "$redirect_url" in
    "https://github.com/${GOS_REPO}/releases/tag/v"*)
      resolved_tag="${redirect_url#"https://github.com/${GOS_REPO}/releases/tag/"}"
      ;;
    *)
      fail "unexpected redirect URL while resolving latest gos release: '${redirect_url}'."
      ;;
  esac
  parse_and_check_version "$resolved_tag" 1 14 0 \
    "latest release '${resolved_tag}' does not support requireAttestation=true; gos >= 1.14.0 is required."
  expected_ver="$parsed_semver"
  release_base="https://github.com/${GOS_REPO}/releases/download/v${expected_ver}"
  install_url="${release_base}/install.sh"
  bundle_url="${release_base}/gos-assets.sigstore.json"
else
  install_url="https://github.com/${GOS_REPO}/releases/latest/download/install.sh"
fi

curl_fetch "$install_url" "${tmp_dir}/install.sh" \
  || fail "failed to download gos installer from ${install_url}."

req_att=0
if [ "$require_attestation" = "true" ]; then
  curl_fetch "$bundle_url" "${tmp_dir}/gos-assets.sigstore.json" \
    || fail "failed to download Sigstore attestation bundle from ${bundle_url}."
  verify_bundle "${tmp_dir}/install.sh" \
    || fail "attestation verification failed for downloaded install.sh."
  grep -Fqx "GOS_RELEASE_TAG=\"v${expected_ver}\"" "${tmp_dir}/install.sh" \
    || fail "downloaded installer does not match expected release tag v${expected_ver}."
  if [ -n "${GH_TOKEN:-}" ] || [ -n "${GITHUB_TOKEN:-}" ]; then
    req_att=1
  fi
fi

GOS_BIN_DIR="$GOS_BIN_DIR" \
  GOS_REQUIRE_CHECKSUM=1 \
  GOS_REQUIRE_ATTESTATION="$req_att" \
  bash "${tmp_dir}/install.sh" \
  || fail "gos installer failed."

if [ "$require_attestation" = "true" ]; then
  if [ ! -f "${GOS_BIN_DIR}/gos" ] || ! verify_bundle "${GOS_BIN_DIR}/gos"; then
    rm -f "${GOS_BIN_DIR}/gos"
    fail "attestation verification failed for installed ${GOS_BIN_DIR}/gos."
  fi
  if ! grep -Fqx "GOS_VERSION=\"${expected_ver}\"" "${GOS_BIN_DIR}/gos"; then
    rm -f "${GOS_BIN_DIR}/gos"
    fail "installed ${GOS_BIN_DIR}/gos does not match expected version ${expected_ver}."
  fi
fi

chown 0:0 "${GOS_BIN_DIR}/gos"
chmod 0755 "${GOS_BIN_DIR}/gos"

mkdir -p "$target_gos_home"
chmod 0755 "$target_gos_home"

# Login shells (notably Alpine /etc/profile) reset PATH before sourcing profile.d.
# Strip any inherited gos entries and append for UID 0 when gosHome is non-root-writable.
escaped_gos_home=$(printf '%s' "$target_gos_home" | sed "s/'/'\\\\''/g")
escaped_default_gos_home=$(printf '%s' "$DEFAULT_GOS_HOME" | sed "s/'/'\\\\''/g")
mkdir -p /etc/profile.d
if [ "$non_root_owner" -eq 1 ]; then
  cat >/etc/profile.d/gos.sh <<EOF
export GOS_HOME='${escaped_gos_home}'
_gos_uid=\$(/usr/bin/id -u 2>/dev/null || /bin/id -u 2>/dev/null || :)
case "\${_gos_uid:-}" in
  0 | "" | *[!0-9]*)
    _gos_new_path=""
    if [ -n "\${PATH:-}" ]; then
      _gos_rest="\${PATH}:"
      while [ -n "\$_gos_rest" ]; do
        _gos_entry="\${_gos_rest%%:*}"
        _gos_rest="\${_gos_rest#*:}"
        case "\$_gos_entry" in
          "" | "\${GOS_HOME}/go/bin" | "\${GOS_HOME}/go/bin/" | '${escaped_default_gos_home}/go/bin' | '${escaped_default_gos_home}/go/bin/') ;;
          *)
            if [ -n "\$_gos_new_path" ]; then
              _gos_new_path="\${_gos_new_path}:\${_gos_entry}"
            else
              _gos_new_path="\$_gos_entry"
            fi
            ;;
        esac
      done
    fi
    export PATH="\${_gos_new_path:+\${_gos_new_path}:}\${GOS_HOME}/go/bin"
    unset _gos_new_path _gos_rest _gos_entry
    ;;
  *)
    case "\${PATH:-}:" in
      "\${GOS_HOME}/go/bin:"*) ;;
      *) export PATH="\${GOS_HOME}/go/bin\${PATH:+:\${PATH}}" ;;
    esac
    ;;
esac
unset _gos_uid
EOF
else
  cat >/etc/profile.d/gos.sh <<EOF
export GOS_HOME='${escaped_gos_home}'
case "\${PATH:-}:" in
  "\${GOS_HOME}/go/bin:"*) ;;
  *) export PATH="\${GOS_HOME}/go/bin\${PATH:+:\${PATH}}" ;;
esac
EOF
fi
chmod 0644 /etc/profile.d/gos.sh

if [ "$target_gos_home" != "$DEFAULT_GOS_HOME" ]; then
  mkdir -p "$(dirname "$DEFAULT_GOS_HOME")"
  ln -sfn "$target_gos_home" "$DEFAULT_GOS_HOME"
fi

if [ "$go_version" != "none" ]; then
  if [ "$go_version" = "latest" ]; then
    GOS_HOME="$target_gos_home" GOS_REQUIRE_CHECKSUM=1 "${GOS_BIN_DIR}/gos" latest \
      || fail "failed to install latest Go with gos."
  else
    GOS_HOME="$target_gos_home" GOS_REQUIRE_CHECKSUM=1 "${GOS_BIN_DIR}/gos" install "$go_version" \
      || fail "failed to install Go ${go_version} with gos."
  fi
  GOS_HOME="$target_gos_home" "${GOS_BIN_DIR}/gos" prune \
    || fail "failed to prune gos download cache."
  "${target_gos_home}/go/bin/go" version >/dev/null \
    || fail "installed Go binary failed verification at ${target_gos_home}/go/bin/go."
fi

# Non-root containers use a shared setgid 'gos' group so updateRemoteUserUID
# remapping keeps gos install/use/uninstall/prune writable without sudo.
if [ "$non_root_owner" -eq 1 ] && [ "$remote_uid" != "0" ]; then
  ensure_gos_group_for_user "$remote_login"
  chown -Rh "${remote_uid}:gos" "$target_gos_home"
  find "$target_gos_home" ! -type l -exec chmod a-s,u+rwX,g+rwX,o+rX,o-w {} +
  find "$target_gos_home" -type d -exec chmod g+s {} +
else
  chown -Rh 0:0 "$target_gos_home"
  find "$target_gos_home" ! -type l -exec chmod a-s,u+rwX,go+rX,go-w {} +
  chmod 0755 "$target_gos_home"
fi

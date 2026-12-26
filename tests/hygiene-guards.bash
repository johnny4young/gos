#!/usr/bin/env bash
set -euo pipefail
# gos-suite: skip-os=windows
# Root gh cache isolation for self-update/self-verify and cross-cutting hygiene guards.

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/lib.bash
. "${repo_root}/tests/lib.bash"
script="${repo_root}/gos.sh"
# shellcheck source=tests/lib-features.bash
. "${repo_root}/tests/lib-features.bash"

real_id="$(command -v id)"

# Self-verify and self-update must route attestation checks through the root-isolating wrapper.
direct_calls=$(awk '
  /^_gos_verify_release_attestation\(\)/ { in_fn = 1 }
  /^_gos_verify_release_attestation_safe\(\)/ { in_safe = 1 }
  in_fn && /^\}/ { in_fn = 0; next }
  in_safe && /^\}/ { in_safe = 0; next }
  !in_fn && !in_safe && /_gos_verify_release_attestation[[:space:]]/ { print NR ": " $0 }
' "$script")
[ -z "$direct_calls" ] || fail "gos.sh calls _gos_verify_release_attestation directly outside _gos_verify_release_attestation_safe: ${direct_calls}"
pass "gos.sh routes all release attestation checks through _gos_verify_release_attestation_safe"

make_xdg_logging_gh() {
  local bin_dir="$1"
  cat >"${bin_dir}/gh" <<'GH_STUB'
#!/usr/bin/env bash
printf 'cache=%s|state=%s\n' "${XDG_CACHE_HOME:-<unset>}" "${XDG_STATE_HOME:-<unset>}" >>"$GOS_TEST_GH_XDG_LOG"
exit 0
GH_STUB
  chmod +x "${bin_dir}/gh"
}

make_root_id_stub() {
  local bin_dir="$1"
  cat >"${bin_dir}/id" <<ID_STUB
#!/usr/bin/env bash
if [ "\${1:-}" = "-u" ]; then
  echo "0"
  exit 0
fi
exec "${real_id}" "\$@"
ID_STUB
  chmod +x "${bin_dir}/id"
}

matching_sha="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

# 1. Root self-verify isolates XDG_CACHE_HOME and XDG_STATE_HOME away from caller HOME/XDG.
case_dir="${test_root}/root-self-verify"
mkdir -p "${case_dir}/app" "${case_dir}/root-bin" "${case_dir}/user-cache" "${case_dir}/user-state"
cp "$script" "${case_dir}/app/gos"
chmod +x "${case_dir}/app/gos"
make_xdg_logging_gh "${case_dir}/root-bin"
make_root_id_stub "${case_dir}/root-bin"
: >"${case_dir}/gh-xdg.log"

GOS_TEST_SHA256_VALUE="$matching_sha" \
  run_gos "$case_dir" env \
  GOS_TEST_GH_XDG_LOG="${case_dir}/gh-xdg.log" \
  PATH="${case_dir}/root-bin:${fake_bin}:${original_path}" \
  XDG_CACHE_HOME="${case_dir}/user-cache" \
  XDG_STATE_HOME="${case_dir}/user-state" \
  bash "${case_dir}/app/gos" self-verify --json
assert_status 0 "$status" "root self-verify --json" "$output"
assert_contains "$output" '"attestation":"verified"' "root self-verify attestation verified"
gh_xdg_line="$(cat "${case_dir}/gh-xdg.log")"
assert_contains "$gh_xdg_line" "/gos-gh." "root self-verify isolated gh cache to temp dir"
assert_not_contains "$gh_xdg_line" "${case_dir}/user-cache" "root self-verify did not use caller XDG_CACHE_HOME"
assert_not_contains "$gh_xdg_line" "${case_dir}/user-state" "root self-verify did not use caller XDG_STATE_HOME"
gh_tmp_root="${gh_xdg_line#cache=}"
gh_tmp_root="${gh_tmp_root%/cache|*}"
[ ! -e "$gh_tmp_root" ] || fail "root self-verify leaked isolated gh temp dir: ${gh_tmp_root}"

# 2. Non-root self-verify preserves caller XDG_CACHE_HOME and XDG_STATE_HOME.
mkdir -p "${case_dir}/user-bin"
make_xdg_logging_gh "${case_dir}/user-bin"
: >"${case_dir}/gh-xdg-user.log"
GOS_TEST_SHA256_VALUE="$matching_sha" \
  run_gos "$case_dir" env \
  GOS_TEST_GH_XDG_LOG="${case_dir}/gh-xdg-user.log" \
  PATH="${case_dir}/user-bin:${fake_bin}:${original_path}" \
  XDG_CACHE_HOME="${case_dir}/user-cache" \
  XDG_STATE_HOME="${case_dir}/user-state" \
  bash "${case_dir}/app/gos" self-verify --json
assert_status 0 "$status" "non-root self-verify --json" "$output"
gh_user_line="$(cat "${case_dir}/gh-xdg-user.log")"
[ "$gh_user_line" = "cache=${case_dir}/user-cache|state=${case_dir}/user-state" ] \
  || fail "non-root self-verify altered caller XDG paths: ${gh_user_line}"
pass "self-verify isolates gh cache when running as root and preserves it for non-root"

# 3. Root self-update isolates XDG_CACHE_HOME and XDG_STATE_HOME away from caller HOME/XDG.
case_dir="${test_root}/root-self-update"
mkdir -p "${case_dir}/app" "${case_dir}/root-bin" "${case_dir}/user-cache" "${case_dir}/user-state"
cp "$script" "${case_dir}/app/gos"
chmod +x "${case_dir}/app/gos"
sed 's/^GOS_VERSION=.*/GOS_VERSION="9.9.9"/' "$script" >"${case_dir}/release-gos.sh"
make_xdg_logging_gh "${case_dir}/root-bin"
make_root_id_stub "${case_dir}/root-bin"
: >"${case_dir}/gh-xdg.log"

GOS_TEST_SELFUPDATE_SCRIPT="${case_dir}/release-gos.sh" \
  GOS_TEST_SHA256_VALUE="$matching_sha" \
  run_gos "$case_dir" env \
  GOS_TEST_GH_XDG_LOG="${case_dir}/gh-xdg.log" \
  PATH="${case_dir}/root-bin:${fake_bin}:${original_path}" \
  XDG_CACHE_HOME="${case_dir}/user-cache" \
  XDG_STATE_HOME="${case_dir}/user-state" \
  bash "${case_dir}/app/gos" self-update
assert_status 0 "$status" "root self-update" "$output"
gh_xdg_line="$(cat "${case_dir}/gh-xdg.log")"
assert_contains "$gh_xdg_line" "/gos-gh." "root self-update isolated gh cache to temp dir"
assert_not_contains "$gh_xdg_line" "${case_dir}/user-cache" "root self-update did not use caller XDG_CACHE_HOME"
assert_not_contains "$gh_xdg_line" "${case_dir}/user-state" "root self-update did not use caller XDG_STATE_HOME"
gh_tmp_root="${gh_xdg_line#cache=}"
gh_tmp_root="${gh_tmp_root%/cache|*}"
[ ! -e "$gh_tmp_root" ] || fail "root self-update leaked isolated gh temp dir: ${gh_tmp_root}"
pass "self-update isolates gh cache when running as root and cleans up its temp dir"

# 4. CRLF guard: _gos_supported_minors_from_json tolerates CRLF output from Windows jq.
crlf_bin="${test_root}/crlf-jq-bin"
mkdir -p "$crlf_bin"
cat >"${crlf_bin}/jq" <<'JQ_STUB'
#!/usr/bin/env bash
printf '1.27.5\r\n1.26.12\r\n1.25.9\r\n'
JQ_STUB
chmod +x "${crlf_bin}/jq"
sed '$d' "$script" >"${test_root}/gos-lib.sh"
crlf_out="$(
  PATH="${crlf_bin}:${original_path}" bash -c '
    . "$1"
    _gos_supported_minors_from_json "[{\"version\":\"go1.27.5\"}]"
  ' bash "${test_root}/gos-lib.sh"
)"
[ "$crlf_out" = "1.27|1.26" ] || fail "_gos_supported_minors_from_json failed on CRLF jq output: ${crlf_out}"
pass "feed support-window parser tolerates CRLF jq output"

#!/usr/bin/env bash
set -euo pipefail
# gos-suite: skip-os=windows
# GOTOOLCHAIN policy for each/bisect (--toolchain, go.mod skip) and doctor's
# effective go env GOTOOLCHAIN probe.

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/lib.bash
. "${repo_root}/tests/lib.bash"
script="${repo_root}/gos.sh"
# shellcheck source=tests/lib-features.bash
. "${repo_root}/tests/lib-features.bash"

# ─── 1. doctor effective GOTOOLCHAIN probe when env var is unset ──────────────

case_dir="${test_root}/doctor-effective-gotoolchain"
mkdir -p "${case_dir}/go/bin" "${case_dir}/home"
export HOME="${case_dir}/home"

cat >"${case_dir}/go/bin/go" <<'DOCTOR_GO'
#!/usr/bin/env bash
set -euo pipefail
if [ -n "${GOROOT:-}" ]; then
  echo "stale GOROOT leaked into doctor probe" >&2
  exit 91
fi
if IFS= read -r _unexpected; then
  echo "stdin leaked into doctor probe" >&2
  exit 92
fi
if [ "${1:-}" = "version" ]; then
  [ "${GOTOOLCHAIN:-}" = "local" ] || exit 93
  printf 'go version go1.24.0 linux/amd64\n'
elif [ "${1:-}" = "env" ] && [ "${2:-}" = "GOTOOLCHAIN" ]; then
  [ -z "${GOTOOLCHAIN:-}" ] || exit 94
  if [ -f go.mod ]; then
    echo "doctor go env GOTOOLCHAIN ran inside a directory with go.mod" >&2
    exit 96
  fi
  printf '%s\n' "${GOS_TEST_EFFECTIVE_GOTOOLCHAIN:-}"
else
  exit 95
fi
DOCTOR_GO
chmod +x "${case_dir}/go/bin/go"

for eff in auto path go1.24.0+auto go1.24.0+path; do
  for mode in text json; do
    args=()
    [ "$mode" != json ] || args=(--json)
    printf 'caller stdin\n' >"${case_dir}/stdin"
    exec 7<"${case_dir}/stdin"
    GOROOT="${case_dir}/stale-goroot" \
      GOS_TEST_EFFECTIVE_GOTOOLCHAIN="$eff" \
      run_gos "$case_dir" env -u GOTOOLCHAIN PATH="${case_dir}/go/bin:${fake_bin}:${original_path}" \
      bash "$script" doctor ${args[@]+"${args[@]}"} <&7
    assert_status 0 "$status" "doctor effective GOTOOLCHAIN=${eff} (${mode})" "$output"
    IFS= read -r remaining <&7 || fail "doctor consumed caller stdin (${eff}/${mode})"
    exec 7<&-
    [ "$remaining" = "caller stdin" ] || fail "doctor altered caller stdin (${eff}/${mode})"
    assert_contains "$output" "effective GOTOOLCHAIN=${eff} (from go.env or go env -w)" "doctor warns on effective ${eff} (${mode})"
    assert_contains "$output" "GOTOOLCHAIN=local" "doctor fix mentions GOTOOLCHAIN=local (${eff}/${mode})"
    if [ "$mode" = json ]; then
      assert_json "$output" "doctor effective GOTOOLCHAIN=${eff} json"
      assert_contains "$output" '"name":"gotoolchain","status":"warn"' "doctor json gotoolchain warn (${eff})"
    else
      assert_contains "$output" "warn - gotoolchain:" "doctor text gotoolchain warn (${eff})"
    fi
  done
done

for eff in local ""; do
  GOS_TEST_EFFECTIVE_GOTOOLCHAIN="$eff" \
    run_gos "$case_dir" env -u GOTOOLCHAIN PATH="${case_dir}/go/bin:${fake_bin}:${original_path}" \
    bash "$script" doctor --json
  assert_status 0 "$status" "doctor effective GOTOOLCHAIN='${eff}' ok" "$output"
  assert_json "$output" "doctor effective GOTOOLCHAIN='${eff}' json"
  assert_contains "$output" '"name":"gotoolchain","status":"ok"' "doctor treats effective '${eff}' as ok"
done

# Doctor run from a directory with a newer go.mod must not probe from $PWD.
doctor_mod_dir="${case_dir}/with-gomod"
mkdir -p "$doctor_mod_dir"
printf 'module example.com/doctor-high\n\ngo 1.99\n' >"${doctor_mod_dir}/go.mod"
pushd "$doctor_mod_dir" >/dev/null
GOS_TEST_EFFECTIVE_GOTOOLCHAIN="auto" \
  run_gos "$case_dir" env -u GOTOOLCHAIN PATH="${case_dir}/go/bin:${fake_bin}:${original_path}" \
  bash "$script" doctor --json
assert_status 0 "$status" "doctor probes go env GOTOOLCHAIN outside PWD with go.mod" "$output"
assert_contains "$output" '"name":"gotoolchain","status":"warn"' "doctor still warns on effective auto from go.mod dir"
popd >/dev/null

# Explicit GOTOOLCHAIN=local in env overrides go.env's auto.
GOTOOLCHAIN=local GOS_TEST_EFFECTIVE_GOTOOLCHAIN="auto" \
  run_gos "$case_dir" env PATH="${case_dir}/go/bin:${fake_bin}:${original_path}" \
  bash "$script" doctor --json
assert_status 0 "$status" "doctor env GOTOOLCHAIN=local overrides go.env" "$output"
assert_contains "$output" '"name":"gotoolchain","status":"ok"' "doctor env local stays ok"
pass "doctor probes effective go env GOTOOLCHAIN when unset and warns on auto/path"

# ─── 2. each & bisect GOTOOLCHAIN policy, --toolchain, and go.mod skips ──────

symlink_probe="${test_root}/symlink-probe"
if ! { ln -s "$script" "$symlink_probe" 2>/dev/null && [ -L "$symlink_probe" ]; }; then
  rm -f "$symlink_probe"
  skip_assertion "each/bisect toolchain policy tests skipped (filesystem lacks symlink support)"
  exit 0
fi
rm -f "$symlink_probe"

case_dir="${test_root}/toolchain-policy"
versions_dir="${case_dir}/versions"
work_dir="${case_dir}/work"
mkdir -p "$work_dir"

for v in 1.20.0 1.21rc1 1.21.6 1.22rc1; do
  mkdir -p "${versions_dir}/go${v}/bin"
  cat >"${versions_dir}/go${v}/bin/go" <<FAKE_VER_GO
#!/usr/bin/env bash
if [ "\${1:-}" = "version" ]; then
  printf 'go version go${v} darwin/arm64\n'
elif [ "\${1:-}" = "env" ] && [ "\${2:-}" = "GOTOOLCHAIN" ]; then
  printf 'TC=%s VER=${v}\n' "\${GOTOOLCHAIN-<unset>}"
else
  printf 'VER=${v} TC=%s\n' "\${GOTOOLCHAIN-<unset>}"
fi
FAKE_VER_GO
  chmod +x "${versions_dir}/go${v}/bin/go"
done

# Default each (GOTOOLCHAIN unset): exports GOTOOLCHAIN=local to children.
pushd "$work_dir" >/dev/null
GOS_TEST_VERSIONS_DIR="$versions_dir" \
  GOS_TEST_STDERR_FILE="${case_dir}/each-default.err" \
  run_gos "$case_dir" env -u GOTOOLCHAIN bash "$script" each 1.20.0,1.21.6 -- go env GOTOOLCHAIN
assert_status 0 "$status" "each default GOTOOLCHAIN=local" "$output"
assert_contains "$output" "TC=local VER=1.20.0" "each default sets GOTOOLCHAIN=local for first version"
assert_contains "$output" "TC=local VER=1.21.6" "each default sets GOTOOLCHAIN=local for second version"
assert_not_contains "$(<"${case_dir}/each-default.err")" "Warning:" "each default emits no warning"

# gos run stays unchanged (leaves GOTOOLCHAIN unset when unset, auto when auto).
GOS_TEST_VERSIONS_DIR="$versions_dir" \
  run_gos "$case_dir" env -u GOTOOLCHAIN bash "$script" run 1.20.0 -- go env GOTOOLCHAIN
assert_status 0 "$status" "run keeps GOTOOLCHAIN unset" "$output"
assert_contains "$output" "TC=<unset> VER=1.20.0" "run leaves unset GOTOOLCHAIN untouched"
GOTOOLCHAIN=auto GOS_TEST_VERSIONS_DIR="$versions_dir" \
  run_gos "$case_dir" bash "$script" run 1.20.0 -- go env GOTOOLCHAIN
assert_status 0 "$status" "run keeps exported GOTOOLCHAIN=auto" "$output"
assert_contains "$output" "TC=auto VER=1.20.0" "run preserves caller GOTOOLCHAIN=auto"

# Exported non-local GOTOOLCHAIN without flag: honored with ONE warning on stderr.
GOTOOLCHAIN=auto GOS_TEST_VERSIONS_DIR="$versions_dir" \
  GOS_TEST_STDERR_FILE="${case_dir}/each-warn.err" \
  run_gos "$case_dir" bash "$script" each 1.20.0,1.21.6 -- go env GOTOOLCHAIN
assert_status 0 "$status" "each honors exported non-local GOTOOLCHAIN" "$output"
assert_contains "$output" "TC=auto VER=1.20.0" "each child sees exported GOTOOLCHAIN=auto (1)"
assert_contains "$output" "TC=auto VER=1.21.6" "each child sees exported GOTOOLCHAIN=auto (2)"
warn_text="$(<"${case_dir}/each-warn.err")"
assert_contains "$warn_text" "Warning: GOTOOLCHAIN=auto is exported; gos each may run a different Go version" "each warns on exported non-local GOTOOLCHAIN"
warn_count=$(printf '%s\n' "$warn_text" | grep -c 'Warning: GOTOOLCHAIN=auto is exported' || true)
[ "$warn_count" -eq 1 ] || fail "each should warn once, got ${warn_count}: ${warn_text}"

# Explicit --toolchain=local and --toolchain local force GOTOOLCHAIN=local with no warning.
for form in "--toolchain=local" "--toolchain local"; do
  # shellcheck disable=SC2086 # Intentional word-split for the two CLI forms.
  GOTOOLCHAIN=auto GOS_TEST_VERSIONS_DIR="$versions_dir" \
    GOS_TEST_STDERR_FILE="${case_dir}/each-force-local.err" \
    run_gos "$case_dir" bash "$script" each $form 1.20.0,1.21.6 -- go env GOTOOLCHAIN
  assert_status 0 "$status" "each ${form} forces local" "$output"
  assert_contains "$output" "TC=local VER=1.20.0" "each ${form} forces local (1)"
  assert_contains "$output" "TC=local VER=1.21.6" "each ${form} forces local (2)"
  assert_not_contains "$(<"${case_dir}/each-force-local.err")" "Warning:" "each ${form} emits no warning"
done

# Explicit --toolchain=inherit and --toolchain inherit keep caller env untouched with no warning.
GOS_TEST_VERSIONS_DIR="$versions_dir" \
  GOS_TEST_STDERR_FILE="${case_dir}/each-inherit-unset.err" \
  run_gos "$case_dir" env -u GOTOOLCHAIN bash "$script" each --toolchain=inherit 1.20.0,1.21.6 -- go env GOTOOLCHAIN
assert_status 0 "$status" "each --toolchain=inherit with unset env" "$output"
assert_contains "$output" "TC=<unset> VER=1.20.0" "each inherit leaves unset GOTOOLCHAIN untouched"
assert_not_contains "$(<"${case_dir}/each-inherit-unset.err")" "Warning:" "each inherit emits no warning"

GOTOOLCHAIN=auto GOS_TEST_VERSIONS_DIR="$versions_dir" \
  GOS_TEST_STDERR_FILE="${case_dir}/each-inherit-auto.err" \
  run_gos "$case_dir" bash "$script" each --toolchain inherit 1.20.0,1.21.6 -- go env GOTOOLCHAIN
assert_status 0 "$status" "each --toolchain inherit with auto env" "$output"
assert_contains "$output" "TC=auto VER=1.20.0" "each inherit keeps GOTOOLCHAIN=auto"
assert_not_contains "$(<"${case_dir}/each-inherit-auto.err")" "Warning:" "each inherit silences warning"

# Usage errors and --help handling for --toolchain.
GOS_TEST_VERSIONS_DIR="$versions_dir" run_gos "$case_dir" bash "$script" each --toolchain=auto 1.20.0 -- true
assert_status 2 "$status" "each rejects invalid --toolchain=auto" "$output"
assert_contains "$output" "invalid --toolchain value 'auto'" "each invalid --toolchain message"

GOS_TEST_VERSIONS_DIR="$versions_dir" run_gos "$case_dir" bash "$script" each --toolchain=bogus --toolchain=local 1.20.0 -- true
assert_status 2 "$status" "each eagerly rejects invalid --toolchain before later valid flag" "$output"
assert_contains "$output" "invalid --toolchain value 'bogus'" "each eager invalid --toolchain message"

GOS_TEST_VERSIONS_DIR="$versions_dir" run_gos "$case_dir" bash "$script" each --toolchain "" 1.20.0 -- true
assert_status 2 "$status" "each rejects empty --toolchain" "$output"

GOS_TEST_VERSIONS_DIR="$versions_dir" run_gos "$case_dir" bash "$script" each --toolchain local --help
assert_status 0 "$status" "each --toolchain local --help" "$output"
assert_contains "$output" "Usage: gos each [--toolchain <local/inherit>]" "each help shows --toolchain"

# Child --help must still pass through after version list.
# shellcheck disable=SC2016 # Positional parameter belongs to child shell.
GOS_TEST_VERSIONS_DIR="$versions_dir" run_gos "$case_dir" bash "$script" each --toolchain local 1.20.0 -- sh -c 'printf "CHILD_ARG=%s\n" "$1"' _ --help
assert_status 0 "$status" "each passes child --help through" "$output"
assert_contains "$output" "CHILD_ARG=--help" "each forwards child --help"
pass "each supports --toolchain=local|inherit, defaults to local, and warns on exported non-local GOTOOLCHAIN"

# ─── 3. go.mod `go` directive skips in each ──────────────────────────────────

mod_high="${case_dir}/mod-high"
mkdir -p "$mod_high"
printf 'module example.com/high\n\ngo 1.99\n' >"${mod_high}/go.mod"

pushd "$mod_high" >/dev/null
GOS_TEST_VERSIONS_DIR="$versions_dir" \
  run_gos "$case_dir" env -u GOTOOLCHAIN bash "$script" each 1.20.0,1.21.6 -- sh -c 'echo SHOULD_NOT_RUN; exit 1'
assert_status 1 "$status" "each exits 1 when all versions are skipped below go.mod go 1.99" "$output"
assert_not_contains "$output" "SHOULD_NOT_RUN" "each must not run command for skipped versions"
assert_contains "$output" "skipped: module requires go1.99" "each reports skip reason"
assert_contains "$output" "- go1.20.0 (skipped: module requires go1.99)" "each summary lists skipped go1.20.0"
assert_contains "$output" "- go1.21.6 (skipped: module requires go1.99)" "each summary lists skipped go1.21.6"
assert_contains "$output" "all 2 version(s) skipped." "each summary reports all skipped"

# Under --toolchain=inherit, go.mod does NOT skip.
GOS_TEST_VERSIONS_DIR="$versions_dir" \
  run_gos "$case_dir" env -u GOTOOLCHAIN bash "$script" each --toolchain=inherit 1.20.0,1.21.6 -- go env GOTOOLCHAIN
assert_status 0 "$status" "each --toolchain=inherit does not skip on go.mod" "$output"
assert_contains "$output" "TC=<unset> VER=1.20.0" "each inherit runs go1.20.0 despite go 1.99"
assert_contains "$output" "all 2 version(s) passed." "each inherit passes all versions"
popd >/dev/null

# go.mod with go 1.21.0 AND toolchain go1.99.0: check ONLY `go` directive, ignore `toolchain`.
mod_mixed="${case_dir}/mod-mixed"
mkdir -p "${mod_mixed}/sub/pkg"
printf 'module example.com/mixed\n\ngo 1.21.0\n\ntoolchain go1.99.0\n' >"${mod_mixed}/go.mod"

pushd "${mod_mixed}/sub/pkg" >/dev/null
GOS_TEST_VERSIONS_DIR="$versions_dir" \
  run_gos "$case_dir" env -u GOTOOLCHAIN bash "$script" each 1.20.0,1.21.6 -- go env GOTOOLCHAIN
assert_status 0 "$status" "each ignores toolchain directive and skips only below go directive" "$output"
assert_not_contains "$output" "VER=1.20.0" "each skips go1.20.0 below go 1.21.0"
assert_contains "$output" "- go1.20.0 (skipped: module requires go1.21.0)" "each summary marks go1.20.0 skipped"
assert_contains "$output" "TC=local VER=1.21.6" "each runs go1.21.6 despite toolchain go1.99.0"
assert_contains "$output" "✓ go1.21.6" "each summary marks go1.21.6 passed"
assert_contains "$output" "1/2 version(s) passed (1 skipped)." "each partial-skip summary"

# Bare-minor versions: 1.20 skips before resolution, 1.21 resolves to 1.21.6 (>= 1.21.0) and runs.
GOS_TEST_VERSIONS_DIR="$versions_dir" \
  run_gos "$case_dir" env -u GOTOOLCHAIN bash "$script" each 1.20,1.21 -- go env GOTOOLCHAIN
assert_status 0 "$status" "each bare-minor skip vs run against go 1.21.0" "$output"
assert_contains "$output" "- go1.20 (skipped: module requires go1.21.0)" "each bare-minor 1.20 skipped"
assert_contains "$output" "TC=local VER=1.21.6" "each bare-minor 1.21 resolved to 1.21.6 and ran"
assert_contains "$output" "1/2 version(s) passed (1 skipped)." "each bare-minor partial-skip summary"

# When the non-skipped version fails, aggregate exit is still 1.
GOS_TEST_VERSIONS_DIR="$versions_dir" \
  run_gos "$case_dir" env -u GOTOOLCHAIN bash "$script" each 1.20.0,1.21.6 -- false
assert_status 1 "$status" "each fails when non-skipped version fails" "$output"
assert_contains "$output" "1/2 version(s) failed (1 skipped)." "each mixed fail+skip summary"
popd >/dev/null

# Same-minor bare version resolved to older patch (1.21 -> 1.21.6 < go 1.21.7) skips after resolution.
mod_patch="${case_dir}/mod-patch"
mkdir -p "$mod_patch"
printf 'module example.com/patch\n\ngo 1.21.7\n' >"${mod_patch}/go.mod"
pushd "$mod_patch" >/dev/null
GOS_TEST_VERSIONS_DIR="$versions_dir" \
  run_gos "$case_dir" env -u GOTOOLCHAIN bash "$script" each 1.21 -- sh -c 'echo SHOULD_NOT_RUN; exit 1'
assert_status 1 "$status" "each exits 1 when single resolved version is skipped below go.mod" "$output"
assert_not_contains "$output" "SHOULD_NOT_RUN" "each must not run when resolved patch < go.mod"
assert_contains "$output" "- go1.21.6 (skipped: module requires go1.21.7)" "each reports resolved skipped version"
assert_contains "$output" "all 1 version(s) skipped." "each reports all skipped"
popd >/dev/null
pass "each skips versions below go.mod go directive under local policy while ignoring toolchain directive"

# ─── 4. bisect GOTOOLCHAIN policy, --toolchain, and go.mod skips ─────────────

cat >"${case_dir}/bisect-probe.sh" <<'BISECT_PROBE'
#!/usr/bin/env bash
set -euo pipefail
tc_line=$(go env GOTOOLCHAIN)
printf '%s\n' "$tc_line" >>"$GOS_TEST_BISECT_LOG"
v=$(go version)
case "$v" in
  *go1.20.0* | *go1.21rc1*) exit 0 ;;
  *) exit 1 ;;
esac
BISECT_PROBE
chmod +x "${case_dir}/bisect-probe.sh"

# Default bisect (GOTOOLCHAIN unset): exports GOTOOLCHAIN=local.
: >"${case_dir}/bisect-default.log"
GOS_TEST_BISECT_LOG="${case_dir}/bisect-default.log" \
  GOS_TEST_VERSIONS_DIR="$versions_dir" \
  GOS_TEST_STDERR_FILE="${case_dir}/bisect-default.err" \
  run_gos "$case_dir" env -u GOTOOLCHAIN bash "$script" bisect --good 1.20.0 --bad 1.22rc1 --pre -- "${case_dir}/bisect-probe.sh"
assert_status 0 "$status" "bisect default GOTOOLCHAIN=local" "$output"
assert_contains "$output" "First bad Go version: go1.21.6 (last good: go1.21rc1)" "bisect finds first bad"
assert_contains "$(<"${case_dir}/bisect-default.log")" "TC=local VER=1.20.0" "bisect child sees GOTOOLCHAIN=local"
assert_not_contains "$(<"${case_dir}/bisect-default.log")" "TC=<unset>" "bisect never leaves GOTOOLCHAIN unset by default"
assert_not_contains "$(<"${case_dir}/bisect-default.err")" "Warning:" "bisect default emits no warning"

# Exported non-local GOTOOLCHAIN without flag: honored with ONE warning.
: >"${case_dir}/bisect-warn.log"
GOTOOLCHAIN=auto GOS_TEST_BISECT_LOG="${case_dir}/bisect-warn.log" \
  GOS_TEST_VERSIONS_DIR="$versions_dir" \
  GOS_TEST_STDERR_FILE="${case_dir}/bisect-warn.err" \
  run_gos "$case_dir" bash "$script" bisect --good 1.20.0 --bad 1.22rc1 --pre -- "${case_dir}/bisect-probe.sh"
assert_status 0 "$status" "bisect honors exported non-local GOTOOLCHAIN" "$output"
assert_contains "$(<"${case_dir}/bisect-warn.log")" "TC=auto VER=1.20.0" "bisect preserves exported GOTOOLCHAIN=auto"
bisect_warn="$(<"${case_dir}/bisect-warn.err")"
assert_contains "$bisect_warn" "Warning: GOTOOLCHAIN=auto is exported; gos bisect may run a different Go version" "bisect warns on exported non-local GOTOOLCHAIN"
warn_count=$(printf '%s\n' "$bisect_warn" | grep -c 'Warning: GOTOOLCHAIN=auto is exported' || true)
[ "$warn_count" -eq 1 ] || fail "bisect should warn once, got ${warn_count}: ${bisect_warn}"

# Explicit --toolchain=local forces local even with exported GOTOOLCHAIN=auto, no warning.
: >"${case_dir}/bisect-local.log"
GOTOOLCHAIN=auto GOS_TEST_BISECT_LOG="${case_dir}/bisect-local.log" \
  GOS_TEST_VERSIONS_DIR="$versions_dir" \
  GOS_TEST_STDERR_FILE="${case_dir}/bisect-local.err" \
  run_gos "$case_dir" bash "$script" bisect --good 1.20.0 --bad 1.22rc1 --pre --toolchain=local -- "${case_dir}/bisect-probe.sh"
assert_status 0 "$status" "bisect --toolchain=local forces local" "$output"
assert_contains "$(<"${case_dir}/bisect-local.log")" "TC=local VER=1.20.0" "bisect --toolchain=local sets local"
assert_not_contains "$(<"${case_dir}/bisect-local.err")" "Warning:" "bisect --toolchain=local emits no warning"

# Explicit --toolchain inherit keeps unset env untouched, no warning.
: >"${case_dir}/bisect-inherit.log"
GOS_TEST_BISECT_LOG="${case_dir}/bisect-inherit.log" \
  GOS_TEST_VERSIONS_DIR="$versions_dir" \
  GOS_TEST_STDERR_FILE="${case_dir}/bisect-inherit.err" \
  run_gos "$case_dir" env -u GOTOOLCHAIN bash "$script" bisect --good 1.20.0 --bad 1.22rc1 --pre --toolchain inherit -- "${case_dir}/bisect-probe.sh"
assert_status 0 "$status" "bisect --toolchain inherit with unset env" "$output"
assert_contains "$(<"${case_dir}/bisect-inherit.log")" "TC=<unset> VER=1.20.0" "bisect --toolchain inherit leaves GOTOOLCHAIN unset"
assert_not_contains "$(<"${case_dir}/bisect-inherit.err")" "Warning:" "bisect --toolchain inherit emits no warning"

# Invalid --toolchain value for bisect (including when followed by a valid one).
GOS_TEST_VERSIONS_DIR="$versions_dir" run_gos "$case_dir" bash "$script" bisect --good 1.20.0 --bad 1.22rc1 --toolchain=bogus -- true
assert_status 2 "$status" "bisect rejects invalid --toolchain" "$output"
assert_contains "$output" "invalid --toolchain value 'bogus'" "bisect invalid --toolchain error"

GOS_TEST_VERSIONS_DIR="$versions_dir" run_gos "$case_dir" bash "$script" bisect --toolchain=bogus --toolchain=local --good 1.20.0 --bad 1.22rc1 -- true
assert_status 2 "$status" "bisect eagerly rejects invalid --toolchain before later valid flag" "$output"
assert_contains "$output" "invalid --toolchain value 'bogus'" "bisect eager invalid --toolchain error"

# go.mod with go 1.99 causes bisect to skip without running the command under local policy.
pushd "$mod_high" >/dev/null
: >"${case_dir}/bisect-skip.log"
GOS_TEST_BISECT_LOG="${case_dir}/bisect-skip.log" \
  GOS_TEST_VERSIONS_DIR="$versions_dir" \
  run_gos "$case_dir" env -u GOTOOLCHAIN bash "$script" bisect --good 1.20.0 --bad 1.22rc1 --pre -- "${case_dir}/bisect-probe.sh"
assert_status 1 "$status" "bisect skips endpoint when go.mod requires go 1.99" "$output"
assert_contains "$output" "[bisect] go1.20.0 -> skip (module requires go1.99)" "bisect reports go.mod skip"
assert_contains "$output" "go.mod requires go1.99" "bisect error explains go.mod requirement"
assert_contains "$output" "raise --good to at least go1.99" "bisect suggests raising --good"
assert_not_contains "$output" "--toolchain=inherit" "bisect endpoint skip does not suggest --toolchain=inherit"
[ ! -s "${case_dir}/bisect-skip.log" ] || fail "bisect must not execute child when skipped by go.mod"

# With --toolchain=inherit, bisect runs despite go 1.99.
GOS_TEST_BISECT_LOG="${case_dir}/bisect-skip.log" \
  GOS_TEST_VERSIONS_DIR="$versions_dir" \
  run_gos "$case_dir" env -u GOTOOLCHAIN bash "$script" bisect --good 1.20.0 --bad 1.22rc1 --pre --toolchain=inherit -- "${case_dir}/bisect-probe.sh"
assert_status 0 "$status" "bisect --toolchain=inherit runs despite go 1.99" "$output"
assert_contains "$output" "First bad Go version: go1.21.6 (last good: go1.21rc1)" "bisect inherit succeeds"
popd >/dev/null

# Midpoint skip when go.mod requires a newer Go version during the search loop.
mod_mid="${case_dir}/mod-mid"
mkdir -p "$mod_mid"
printf 'module example.com/mid\n\ngo 1.20.0\n' >"${mod_mid}/go.mod"
cat >"${case_dir}/bisect-mid-probe.sh" <<'MID_PROBE'
#!/usr/bin/env bash
set -euo pipefail
v=$(go version)
case "$v" in
  *go1.20.0*) exit 0 ;;
  *go1.22rc1*)
    printf 'module example.com/mid\n\ngo 1.99\n' >go.mod
    exit 1
    ;;
  *)
    echo "MIDPOINT_RAN"
    exit 1
    ;;
esac
MID_PROBE
chmod +x "${case_dir}/bisect-mid-probe.sh"
pushd "$mod_mid" >/dev/null
GOS_TEST_VERSIONS_DIR="$versions_dir" \
  run_gos "$case_dir" env -u GOTOOLCHAIN bash "$script" bisect --good 1.20.0 --bad 1.22rc1 --pre -- "${case_dir}/bisect-mid-probe.sh"
assert_status 1 "$status" "bisect skips midpoints below go.mod go 1.99" "$output"
assert_not_contains "$output" "MIDPOINT_RAN" "bisect must not run skipped midpoints"
assert_contains "$output" "[bisect] go1.21rc1 -> skip (module requires go1.99)" "bisect skips 1.21rc1 midpoint"
assert_contains "$output" "[bisect] go1.21.6 -> skip (module requires go1.99)" "bisect skips 1.21.6 midpoint"
assert_contains "$output" "Could not isolate a single first bad version; remaining candidates were skipped:" "bisect all-skipped summary"
popd >/dev/null
popd >/dev/null

pass "bisect supports --toolchain=local|inherit, defaults to local, warns on exported non-local GOTOOLCHAIN, and skips on go.mod"

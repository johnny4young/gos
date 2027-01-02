#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/lib.bash
. "${repo_root}/tests/lib.bash"
test_root="$(mktemp -d)"
trap 'rm -rf "$test_root"' EXIT
fixture="${test_root}/fixture with spaces"
mkdir -p "${fixture}/scripts" "${fixture}/tests/nested"
cp "${repo_root}/scripts/run-tests.bash" "${fixture}/scripts/"
git -C "$fixture" init -q

cat >"${fixture}/tests/pass.bash" <<'SUITE'
#!/usr/bin/env bash
set -euo pipefail
printf 'PASS stdout\n'
printf 'PASS stderr\n' >&2
# A header inside an executable fixture is not this suite's OS metadata.
cat <<'EMBEDDED'
# gos-suite: only-os=windows
EMBEDDED
if IFS= read -r input; then
  echo 'unexpected stdin' >&2
  exit 19
fi
SUITE
cat >"${fixture}/tests/fail.bash" <<'SUITE'
#!/usr/bin/env bash
printf 'FAIL stdout\n'
printf 'FAIL stderr\n' >&2
exit 7
SUITE
cat >"${fixture}/tests/nested/pass.bash" <<'SUITE'
#!/usr/bin/env bash
printf 'NESTED stdout\n'
exit 9
SUITE
cat >"${fixture}/tests/signal.bash" <<'SUITE'
#!/usr/bin/env bash
printf 'SIGNAL stdout\n'
kill -TERM "$$"
SUITE
cat >"${fixture}/tests/skipped.bash" <<'SUITE'
#!/usr/bin/env bash
# gos-suite: only-os=macos,windows
printf 'SKIPPED body must not run\n'
exit 8
SUITE
cat >"${fixture}/tests/skip-rule.bash" <<'SUITE'
#!/usr/bin/env bash
# gos-suite: skip-os=linux,windows
exit 0
SUITE
printf 'exit 8\n' >"${fixture}/tests/lib-helper.bash"
printf 'exit 8\n' >"${fixture}/tests/untracked.bash"
cp "${fixture}/tests/pass.bash" "${fixture}/tests/literal [x].bash"
git -C "$fixture" add scripts tests
# Keep an untracked suite in the directory to prove git controls discovery.
git -C "$fixture" rm -q --cached tests/untracked.bash

# Fixture runs must never append to a real CI job summary; a test opts in
# with GOS_TEST_STEP_SUMMARY.
run_runner() {
  status=0
  output="$(GITHUB_STEP_SUMMARY="${GOS_TEST_STEP_SUMMARY:-}" "$BASH" "${fixture}/scripts/run-tests.bash" --os linux "$@" 2>&1)" || status=$?
}

run_runner --list
assert_status 0 "$status" discovery "$output"
assert_contains "$output" 'tests/literal [x].bash' 'literal discovery'
assert_not_contains "$output" 'lib-helper' 'helper exclusion'
assert_not_contains "$output" 'untracked.bash' 'untracked exclusion'
for name in '.*' 'pass.b.sh' '[pf]ass' unknown; do
  run_runner --list "$name"
  assert_status 2 "$status" "unknown ${name}" "$output"
  assert_contains "$output" 'unknown test suite' 'unknown diagnostic'
done
for jobs in 0 00 01 -1 999999999999999999999999999 nope ''; do
  run_runner --jobs "$jobs" --list
  assert_status 2 "$status" "invalid jobs ${jobs}" "$output"
done
for mode in 1 2; do
  run_runner --jobs "$mode" pass 'literal [x]' skipped skip-rule
  assert_status 0 "$status" "passing jobs=${mode}" "$output"
  assert_contains "$output" '2 test suite(s) passed, 2 skipped' 'passing summary'
  assert_not_contains "$output" 'SKIPPED body' 'skip execution'

  run_runner --jobs "$mode" pass fail tests/nested/pass.bash signal 'literal [x]'
  assert_status 1 "$status" "failure jobs=${mode}" "$output"
  for log in 'PASS stdout' 'PASS stderr' 'FAIL stdout' 'FAIL stderr' 'NESTED stdout' 'SIGNAL stdout'; do
    assert_contains "$output" "$log" "all logs jobs=${mode}"
  done
  assert_contains "$output" 'tests/pass.bash (ok)' 'basename isolation pass'
  assert_contains "$output" 'tests/fail.bash (FAILED, status 7)' 'child exit status'
  assert_contains "$output" 'tests/nested/pass.bash (FAILED, status 9)' 'basename isolation failure'
  assert_contains "$output" 'tests/literal [x].bash (ok)' 'suites after a failure still run'
  assert_contains "$output" 'not ok - test suites failed:' 'failure aggregation'
  assert_not_contains "$output" 'test suite(s) passed' 'no green failure summary'

  run_runner --jobs "$mode" pass pass tests/pass.bash
  assert_status 0 "$status" "duplicates jobs=${mode}" "$output"
  assert_contains "$output" '1 test suite(s) passed' 'duplicate requests execute once'
  run_runner --jobs "$mode" skipped
  assert_status 0 "$status" "all skipped jobs=${mode}" "$output"
  assert_contains "$output" '0 test suite(s) passed, 1 skipped' 'all-skipped summary'
done
pass 'runner preserves child status, all logs, stdin isolation, skips and literal names in serial and parallel modes'

# Dynamic worker pool: a slow suite in slot 1 must not stall slot 2 behind a
# wave barrier, and every suite runs once with deterministic output ordering.
pool_dir="${test_root}/pool"
mkdir -p "$pool_dir"
# uutils mkdir can succeed for two racing callers; claims must not rely on it.
real_mkdir="$(command -v mkdir)"
cat >"${pool_dir}/mkdir" <<'TOOL'
#!/usr/bin/env bash
exec "$GOS_TEST_RUNNER_REAL_MKDIR" -p "$@"
TOOL
chmod +x "${pool_dir}/mkdir"
cat >"${fixture}/tests/pool-slow.bash" <<'SUITE'
#!/usr/bin/env bash
printf 'slow\n' >>"${GOS_TEST_POOL_LOG}"
for ((i = 0; i < 200; i++)); do
  [ -f "${GOS_TEST_POOL_DONE}" ] && break
  sleep 0.05
done
[ -f "${GOS_TEST_POOL_DONE}" ] || { echo 'fast suites stalled behind slow suite' >&2; exit 1; }
SUITE
cat >"${fixture}/tests/pool-fast-1.bash" <<'SUITE'
#!/usr/bin/env bash
printf 'fast-1\n' >>"${GOS_TEST_POOL_LOG}"
SUITE
cat >"${fixture}/tests/pool-fast-2.bash" <<'SUITE'
#!/usr/bin/env bash
printf 'fast-2\n' >>"${GOS_TEST_POOL_LOG}"
SUITE
cat >"${fixture}/tests/pool-fast-3.bash" <<'SUITE'
#!/usr/bin/env bash
printf 'fast-3\n' >>"${GOS_TEST_POOL_LOG}"
: >"${GOS_TEST_POOL_DONE}"
SUITE
git -C "$fixture" add tests/pool-slow.bash tests/pool-fast-1.bash tests/pool-fast-2.bash tests/pool-fast-3.bash
GOS_TEST_POOL_LOG="${pool_dir}/order.log" GOS_TEST_POOL_DONE="${pool_dir}/done" \
  GOS_TEST_RUNNER_REAL_MKDIR="$real_mkdir" PATH="${pool_dir}:${PATH}" \
  run_runner --jobs 2 pool-slow pool-fast-1 pool-fast-2 pool-fast-3
assert_status 0 "$status" 'dynamic worker pool avoids wave stalls' "$output"
[ "$(wc -l <"${pool_dir}/order.log" | tr -d ' ')" -eq 4 ] || fail 'every suite must execute exactly once in worker pool'
# Reported output preserves deterministic selection order even though fast suites finish first.
pool_headers="$(printf '%s\n' "$output" | grep '^=== tests/pool-')"
expected_headers=$'=== tests/pool-slow.bash (ok) ===\n=== tests/pool-fast-1.bash (ok) ===\n=== tests/pool-fast-2.bash (ok) ===\n=== tests/pool-fast-3.bash (ok) ==='
[ "$pool_headers" = "$expected_headers" ] || fail "worker pool output order drifted: ${pool_headers}"
git -C "$fixture" rm -qf tests/pool-slow.bash tests/pool-fast-1.bash tests/pool-fast-2.bash tests/pool-fast-3.bash
pass 'runner schedules suites with a dynamic worker pool without wave stalls'

# Reports keep selection order, so progress lines must show what a still
# running suite would otherwise hide. The first suite waits to see them.
cat >"${fixture}/tests/hang-wait.bash" <<'SUITE'
#!/usr/bin/env bash
for ((i = 0; i < 200; i++)); do
  if grep -qx 'start - tests/hang-wait.bash' "$GOS_TEST_HANG_OUTPUT" \
    && grep -qx 'finished - tests/hang-fail.bash (status 3)' "$GOS_TEST_HANG_OUTPUT" \
    && grep -qx 'not ok - hang marker' "$GOS_TEST_HANG_OUTPUT"; then
    exit 0
  fi
  sleep 0.05
done
echo 'finished suite hidden behind a running one' >&2
exit 1
SUITE
cat >"${fixture}/tests/hang-fail.bash" <<'SUITE'
#!/usr/bin/env bash
printf 'not ok - hang marker\n'
exit 3
SUITE
git -C "$fixture" add tests/hang-wait.bash tests/hang-fail.bash
# shellcheck disable=SC2094 # The first suite reads the live output on purpose.
GOS_TEST_HANG_OUTPUT="${pool_dir}/hang.log" GITHUB_STEP_SUMMARY='' \
  "$BASH" "${fixture}/scripts/run-tests.bash" --os linux --jobs 2 hang-wait hang-fail >"${pool_dir}/hang.log" 2>&1 || :
assert_file_contains "${pool_dir}/hang.log" '=== tests/hang-wait.bash (ok) ==='
git -C "$fixture" rm -qf tests/hang-wait.bash tests/hang-fail.bash
pass 'runner shows finished suites while another is still running'

# Missing status/log data must not be masked by a successful child status.
mkdir -p "${test_root}/tools"
cat >"${test_root}/tools/cat" <<'TOOL'
#!/usr/bin/env bash
case "${1:-}" in
  *."$GOS_TEST_RUNNER_FAIL_READ") exit 1 ;;
esac
exec "$GOS_TEST_RUNNER_REAL_CAT" "$@"
TOOL
chmod +x "${test_root}/tools/cat"
real_cat="$(command -v cat)"
for mode in 1 2; do
  for suffix in status log; do
    GOS_TEST_RUNNER_REAL_CAT="$real_cat" GOS_TEST_RUNNER_FAIL_READ="$suffix" \
      PATH="${test_root}/tools:${PATH}" run_runner --jobs "$mode" pass
    assert_status 1 "$status" "unreadable ${suffix} jobs=${mode}" "$output"
    assert_contains "$output" 'not ok - test suites failed:' 'missing result fails closed'
  done
done
pass 'runner fails closed when status markers or logs cannot be read'

# Invalid metadata must fail even when an earlier rule would skip the suite.
for header in 'only-os=linxu' 'skip-os=' 'only-os=macos unknown=linux' 'only-os=linux,'; do
  printf '#!/usr/bin/env bash\n# gos-suite: %s\nexit 0\n' "$header" >"${fixture}/tests/invalid.bash"
  git -C "$fixture" add tests/invalid.bash
  for list in --list ''; do
    if [ -n "$list" ]; then
      run_runner "$list" invalid
    else
      run_runner invalid
    fi
    assert_status 2 "$status" "invalid metadata ${header}" "$output"
  done
done
rm "${fixture}/tests/invalid.bash"
run_runner --list invalid
assert_status 2 "$status" 'tracked suite missing on disk' "$output"
pass 'runner rejects malformed metadata and missing suites instead of reporting green'

# Upstream Bash 3.2 can lose the status of a failed ( ... ): a printed failure
# must fail the suite even when it exits 0.
cat >"${fixture}/tests/reported.bash" <<'SUITE'
#!/usr/bin/env bash
printf 'not ok - swallowed failure\n' >&2
exit 0
SUITE
git -C "$fixture" add tests/reported.bash
for mode in 1 2; do
  summary="${test_root}/reported-${mode}.json"
  run_runner --jobs "$mode" --summary "$summary" reported pass
  assert_status 1 "$status" "reported failure jobs=${mode}" "$output"
  assert_contains "$output" 'tests/reported.bash (FAILED, reported-failure)' 'swallowed failure is named'
  ruby -rjson -e 'suite = JSON.parse(File.read(ARGV[0])).fetch("suites").find { |row| row["path"] == "tests/reported.bash" }; abort "swallowed failure accepted" unless suite["status"] == "failed" && suite["reason"] == "reported-failure" && suite["exitStatus"] == 0' "$summary" || fail 'a printed failure fails the suite in the summary'
done
git -C "$fixture" rm -qf tests/reported.bash
pass 'runner fails a suite that prints a failed assertion and exits 0'

# Opt-in summaries preserve every selected result in deterministic order and
# identify the exact interpreter/source rather than claiming scheduler savings.
for mode in 1 2; do
  summary="${test_root}/summary-${mode}.json"
  run_runner --jobs "$mode" --summary "$summary" pass fail signal 'literal [x]' skipped
  assert_status 1 "$status" "summary failure jobs=${mode}" "$output"
  ruby -rjson -e '
    report = JSON.parse(File.read(ARGV[0]))
    abort "missing metadata" unless report.values_at("schemaVersion", "os", "hostOs", "durationUnit") == [1, "linux", ARGV[1], "seconds"]
    abort "missing shell/head metadata" unless report["shell"].is_a?(String) && report.key?("head") && report.key?("dirty")
    suites = report.fetch("suites")
    states = suites.to_h { |suite| [suite.fetch("path"), suite.fetch("status")] }
    abort "incorrect states" unless states == {"tests/pass.bash"=>"passed", "tests/fail.bash"=>"failed", "tests/signal.bash"=>"failed", "tests/literal [x].bash"=>"passed", "tests/skipped.bash"=>"skipped"}
    abort "incorrect exit status" unless suites.find { |suite| suite["path"] == "tests/fail.bash" }["exitStatus"] == 7
    abort "signal was lost" unless suites.find { |suite| suite["path"] == "tests/signal.bash" }["exitStatus"] > 128
    suites.each do |suite|
      duration = suite.fetch("durationSeconds")
      abort "invalid duration" unless suite["status"] == "skipped" ? duration.nil? : duration.is_a?(Integer) && duration >= 0
    end
  ' "$summary" "$(uname -s)" || fail 'summary preserves metadata, statuses, signals and timing'
done
# JSON string quoting must be tested without creating filenames Windows forbids.
# Exercise the exact runner helper with an argument string, then use a portable
# filename for the duration observation.
helper="${test_root}/json-string.bash"
sed -n '/^json_string() {/,/^}/p' "${fixture}/scripts/run-tests.bash" >"$helper"
quoted='quote" and \name'
# shellcheck disable=SC2016 # The child shell expands its own arguments.
quoted_json="$("$BASH" -c '. "$1"; json_string "$2"' _ "$helper" "$quoted")"
ruby -rjson -e 'abort "JSON quoting lost" unless JSON.parse(ARGV[0]) == ARGV[1]' "$quoted_json" "$quoted" || fail 'JSON quotes and backslashes'
printf '#!/usr/bin/env bash\nsleep 1\n' >"${fixture}/tests/duration.bash"
git -C "$fixture" add tests/duration.bash
run_runner --jobs 1 --summary "${test_root}/duration.json" duration
assert_status 0 "$status" 'duration summary' "$output"
ruby -rjson -e 'suite = JSON.parse(File.read(ARGV[0])).fetch("suites").fetch(0); abort "timing lost" unless suite["path"] == "tests/duration.bash" && suite["durationSeconds"] >= 1' "${test_root}/duration.json" || fail 'portable duration observation'
for suffix in status log duration; do
  GOS_TEST_RUNNER_REAL_CAT="$real_cat" GOS_TEST_RUNNER_FAIL_READ="$suffix" \
    PATH="${test_root}/tools:${PATH}" run_runner --jobs 2 --summary "${test_root}/missing-${suffix}.json" pass 'literal [x]'
  assert_status 1 "$status" "summary unreadable ${suffix}" "$output"
  ruby -rjson -e 'report = JSON.parse(File.read(ARGV[0])); abort "missing failures" unless report["suites"].length == 2 && report["suites"].all? { |suite| suite["status"] == "failed" && suite["reason"].start_with?("missing-") }' "${test_root}/missing-${suffix}.json" || fail 'missing measurement/status/log fails closed in summary'
done
for corrupt in corrupt 007; do
  cat >"${test_root}/tools/cat" <<TOOL
#!/usr/bin/env bash
case "\${1:-}" in
  *."\$GOS_TEST_RUNNER_FAIL_READ") printf '%s\\n' '${corrupt}'; exit 0 ;;
esac
exec "\$GOS_TEST_RUNNER_REAL_CAT" "\$@"
TOOL
  for suffix in status duration; do
    GOS_TEST_RUNNER_REAL_CAT="$real_cat" GOS_TEST_RUNNER_FAIL_READ="$suffix" \
      PATH="${test_root}/tools:${PATH}" run_runner --jobs 1 --summary "${test_root}/corrupt-${suffix}.json" pass
    assert_status 1 "$status" "summary corrupt ${suffix} ${corrupt}" "$output"
    assert_contains "$output" 'PASS stdout' "corrupt ${suffix} keeps the suite log"
    ruby -rjson -e 'suite = JSON.parse(File.read(ARGV[0])).fetch("suites").fetch(0); abort "corruption accepted" unless suite["status"] == "failed" && suite["reason"].start_with?("invalid-")' "${test_root}/corrupt-${suffix}.json" || fail 'corrupt markers fail closed'
  done
done
run_runner --summary
assert_status 2 "$status" 'missing summary argument' "$output"
run_runner --summary "${test_root}/summary-1.json/child" pass fail
assert_status 1 "$status" 'unwritable summary destination' "$output"
assert_contains "$output" 'could not write test summary' 'summary write fails closed'
assert_contains "$output" 'not ok - test suites failed: tests/fail.bash' 'summary write failure keeps the failed suite list'
mkdir -p "${test_root}/summary-dir"
run_runner --summary "${test_root}/summary-dir" pass
assert_status 1 "$status" 'directory summary destination' "$output"
[ -z "$(ls -A "${test_root}/summary-dir")" ] || fail 'a directory summary destination must not receive the report'
# The runner changes into the repository root; a relative summary path must
# still land beside the caller instead of dirtying the checkout.
relative_dir="${test_root}/relative-cwd"
mkdir -p "$relative_dir"
status=0
output="$(cd "$relative_dir" && "$BASH" "${fixture}/scripts/run-tests.bash" --os linux --jobs 1 --summary relative.json pass 2>&1)" || status=$?
assert_status 0 "$status" 'relative summary path' "$output"
[ -f "${relative_dir}/relative.json" ] || fail 'relative summary path resolves against the caller directory'
[ ! -e "${fixture}/relative.json" ] || fail 'relative summary path must not write into the repository'
pass 'optional summaries preserve serial/parallel outcomes, timings, metadata and failure evidence'

# A successful child with missing assertion prerequisites is partial coverage,
# while a failing child stays failed even if it also records a skipped assertion.
cp "${repo_root}/tests/lib.bash" "${fixture}/tests/lib.bash"
cat >"${fixture}/tests/partial.bash" <<'SUITE'
#!/usr/bin/env bash
. "${0%/*}/lib.bash"
PATH=/no-parsers assert_json '{malformed' 'optional local parser'
SUITE
cat >"${fixture}/tests/partial-fail.bash" <<'SUITE'
#!/usr/bin/env bash
. "${0%/*}/lib.bash"
PATH=/no-parsers assert_json '{malformed' 'optional local parser'
exit 7
SUITE
git -C "$fixture" add tests
for mode in 1 2; do
  summary="${test_root}/partial-${mode}.json"
  run_runner --jobs "$mode" --summary "$summary" partial pass skipped
  assert_status 0 "$status" "partial local run jobs=${mode}" "$output"
  assert_contains "$output" 'tests/partial.bash (partial, 1 skipped assertion(s))' 'partial is visible'
  assert_contains "$output" '1 test suite(s) passed, 1 partial (skipped assertions), 1 skipped' 'partial is not counted as passed'
  ruby -rjson -e 'report = JSON.parse(File.read(ARGV[0])); suite = report.fetch("suites").find { |row| row["path"] == "tests/partial.bash" }; abort "skip lost" unless suite["status"] == "partial" && suite["skippedAssertions"] == 1 && suite["exitStatus"] == 0' "$summary" || fail 'summary distinguishes assertion skips from OS skips'
  run_runner --jobs "$mode" --summary "$summary" partial-fail pass
  assert_status 1 "$status" "failed partial run jobs=${mode}" "$output"
  ruby -rjson -e 'suite = JSON.parse(File.read(ARGV[0])).fetch("suites").find { |row| row["path"] == "tests/partial-fail.bash" }; abort "failure weakened" unless suite["status"] == "failed" && suite["exitStatus"] == 7 && suite["skippedAssertions"] == 1' "$summary" || fail 'assertion skips never hide child failure'
  run_runner --jobs "$mode" partial
  assert_status 0 "$status" 'partial reporting without summary' "$output"
  assert_contains "$output" '0 test suite(s) passed, 1 partial' 'ordinary local runs also distinguish skips'
  assert_contains "$output" 'partial - suites with skipped assertions on linux: tests/partial.bash' 'partial suites are named'
  # --fail-on-partial turns a partial (but otherwise green) run red, keeps
  # real failures reported as failures, and leaves fully passing runs green.
  run_runner --jobs "$mode" --fail-on-partial partial pass
  assert_status 1 "$status" "fail-on-partial rejects partial jobs=${mode}" "$output"
  assert_contains "$output" 'not ok - partial suites are not allowed with --fail-on-partial: tests/partial.bash' 'fail-on-partial names the partial suites'
  run_runner --jobs "$mode" --fail-on-partial pass
  assert_status 0 "$status" "fail-on-partial accepts full passes jobs=${mode}" "$output"
  assert_not_contains "$output" 'partial -' 'no partial listing without partial suites'
  run_runner --jobs "$mode" --fail-on-partial partial-fail partial
  assert_status 1 "$status" "fail-on-partial with a real failure jobs=${mode}" "$output"
  assert_contains "$output" 'not ok - test suites failed: tests/partial-fail.bash' 'real failures stay failures under fail-on-partial'
  step_summary="${test_root}/step-summary-${mode}.md"
  : >"$step_summary"
  GOS_TEST_STEP_SUMMARY="$step_summary" run_runner --jobs "$mode" partial pass
  assert_status 0 "$status" "step summary partial run jobs=${mode}" "$output"
  # shellcheck disable=SC2016 # Literal Markdown code span.
  assert_file_contains "$step_summary" '- `tests/partial.bash`'
  step_summary_before="$(cat "$step_summary")"
  GITHUB_STEP_SUMMARY="$step_summary" run_runner --jobs "$mode" partial
  [ "$(cat "$step_summary")" = "$step_summary_before" ] || fail 'fixture runs must not write the outer job summary'
done
cat >"${fixture}/tests/invalid-skip-marker.bash" <<'SUITE'
#!/usr/bin/env bash
printf 'corrupt\n' >"$GOS_TEST_ASSERTION_SKIP_FILE"
SUITE
git -C "$fixture" add tests/invalid-skip-marker.bash
run_runner --summary "${test_root}/invalid-skip-marker.json" invalid-skip-marker pass
assert_status 1 "$status" 'corrupt assertion skip marker' "$output"
ruby -rjson -e 'suite = JSON.parse(File.read(ARGV[0])).fetch("suites").find { |row| row["path"] == "tests/invalid-skip-marker.bash" }; abort "corrupt skip evidence accepted" unless suite["status"] == "failed" && suite["reason"] == "invalid-assertion-skip-marker"' "${test_root}/invalid-skip-marker.json" || fail 'corrupt skip marker fails closed without losing suite evidence'
# A failed child keeps its own exit status as the diagnostic, not the marker.
printf 'exit 3\n' >>"${fixture}/tests/invalid-skip-marker.bash"
run_runner --summary "${test_root}/invalid-skip-marker-fail.json" invalid-skip-marker
assert_status 1 "$status" 'corrupt marker with failed child' "$output"
assert_contains "$output" 'tests/invalid-skip-marker.bash (FAILED, status 3)' 'child status stays the header diagnostic'
ruby -rjson -e 'suite = JSON.parse(File.read(ARGV[0])).fetch("suites").find { |row| row["path"] == "tests/invalid-skip-marker.bash" }; abort "child failure masked" unless suite["status"] == "failed" && suite["reason"] == "child-exit" && suite["exitStatus"] == 3' "${test_root}/invalid-skip-marker-fail.json" || fail 'a corrupt marker never masks the child exit reason'
pass 'missing optional parsers report partial coverage without weakening failures or OS exclusions'

# Exported sources have no git metadata; they still discover suites on disk.
exported="${test_root}/exported"
mkdir -p "${exported}/scripts" "${exported}/tests"
cp "${fixture}/scripts/run-tests.bash" "${exported}/scripts/"
cp "${fixture}/tests/pass.bash" "${exported}/tests/"
fixture="$exported"
run_runner --jobs 1
assert_status 0 "$status" 'exported source discovery' "$output"
assert_contains "$output" '1 test suite(s) passed' 'exported source summary'
pass 'runner supports exported source trees without git metadata'

# Bash treats extra script arguments as positional parameters, not more files
# to parse. A syntax error after the first tracked file must stop validation.
syntax_fixture="${test_root}/syntax"
mkdir -p "${syntax_fixture}/scripts" "${syntax_fixture}/.github/workflows"
cp "${repo_root}/scripts/validate-local.bash" "${syntax_fixture}/scripts/"
printf '#!/usr/bin/env bash\nexit 0\n' >"${syntax_fixture}/gos.sh"
printf '#!/usr/bin/env bash\nexit 0\n' >"${syntax_fixture}/scripts/sync-command-surfaces.bash"
printf '#!/usr/bin/env bash\necho RUNNER_REACHED\n' >"${syntax_fixture}/scripts/run-tests.bash"
printf 'name: fixture\n' >"${syntax_fixture}/.github/workflows/ci.yml"
printf 'if then\n' >"${syntax_fixture}/z-invalid.bash"
chmod +x "${syntax_fixture}/gos.sh" "${syntax_fixture}/scripts/"*.bash
git -C "$syntax_fixture" init -q
git -C "$syntax_fixture" add .
status=0
output="$("$BASH" "${syntax_fixture}/scripts/validate-local.bash" --required-only 2>&1)" || status=$?
assert_nonzero_status "$status" 'syntax after first file' "$output"
assert_contains "$output" 'z-invalid.bash' 'later file checked'
assert_not_contains "$output" 'RUNNER_REACHED' 'syntax failure stops before suites'
printf 'exit 0\n' >"${syntax_fixture}/z-invalid.bash"
status=0
output="$("$BASH" "${syntax_fixture}/scripts/validate-local.bash" --required-only 2>&1)" || status=$?
assert_status 0 "$status" 'valid syntax fixture' "$output"
assert_contains "$output" 'RUNNER_REACHED' 'valid syntax reaches suites'
pass 'validate-local checks syntax of every tracked shell file before running suites'

# PowerShell -Command treats trailing filenames as code, not $args. Exercise
# the real optional gate: valid files must only be parsed, while a syntax
# error in a later file must stop before the functional installer test.
if command -v pwsh >/dev/null 2>&1 || command -v powershell >/dev/null 2>&1; then
  powershell_fixture="${test_root}/powershell validator"
  mkdir -p "${powershell_fixture}/scripts" "${powershell_fixture}/tests" \
    "${powershell_fixture}/packaging/chocolatey/tools" "${powershell_fixture}/packaging/windows"
  sed '/^require_tool ruby /,$d' "${repo_root}/scripts/validate-local.bash" >"${powershell_fixture}/scripts/functions.bash"
  for file in install.ps1 packaging/chocolatey/tools/chocolateyInstall.ps1 packaging/chocolatey/tools/chocolateyUninstall.ps1 packaging/windows/uninstall.ps1 tests/windows-lifecycle.ps1; do
    printf "throw 'PARSE_ONLY_FILE_EXECUTED'\n" >"${powershell_fixture}/${file}"
  done
  printf "Write-Output 'POWERSHELL_TEST_REACHED'\n" >"${powershell_fixture}/tests/install-ps1.ps1"
  status=0
  # shellcheck disable=SC2016 # The child shell expands its own arguments.
  output="$("$BASH" -c 'helper=$1; shift; . "$helper"; run_optional_powershell' _ "${powershell_fixture}/scripts/functions.bash" 2>&1)" || status=$?
  assert_status 0 "$status" 'valid PowerShell files are parsed without execution' "$output"
  assert_contains "$output" 'POWERSHELL_TEST_REACHED' 'valid PowerShell reaches functional tests'
  printf 'function Broken {\n' >"${powershell_fixture}/packaging/windows/uninstall.ps1"
  status=0
  # shellcheck disable=SC2016 # The child shell expands its own arguments.
  output="$("$BASH" -c 'helper=$1; shift; . "$helper"; run_optional_powershell' _ "${powershell_fixture}/scripts/functions.bash" 2>&1)" || status=$?
  assert_nonzero_status "$status" 'later PowerShell syntax error' "$output"
  assert_not_contains "$output" 'POWERSHELL_TEST_REACHED' 'PowerShell syntax failure stops before functional tests'
  pass 'validate-local parses every PowerShell file as data and fails closed before functional tests'
else
  skip_assertion 'PowerShell validator argument regression skipped: pwsh/powershell is not installed'
fi

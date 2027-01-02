#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root"

test_root="$(mktemp -d)"

cleanup() {
  rm -rf "$test_root"
}
trap cleanup EXIT

fail_shell() {
  printf 'not ok - %s\n' "$1" >&2
  exit 1
}

assert_validate_help_stdout() {
  local label="$1"
  shift
  local stdout_file="${test_root}/${label}.stdout"
  local stderr_file="${test_root}/${label}.stderr"

  bash scripts/validate-local.bash "$@" >"$stdout_file" 2>"$stderr_file"
  grep -Fq "Usage: validate-local.bash [--required-only|--strict|--help]" "$stdout_file" \
    || fail_shell "validate-local ${label} must print usage to stdout"
  grep -Fq "workflow YAML syntax" "$stdout_file" \
    || fail_shell "validate-local ${label} must list workflow YAML checks"
  grep -Fq "Required external tools:" "$stdout_file" \
    || fail_shell "validate-local ${label} must list required external tools"
  grep -Fq -- "--required-only" "$stdout_file" \
    || fail_shell "validate-local ${label} must list required-only mode"
  grep -Fq "ruby (workflow YAML syntax)" "$stdout_file" \
    || fail_shell "validate-local ${label} must list Ruby as required"
  grep -Fq "CLI smoke checks" "$stdout_file" \
    || fail_shell "validate-local ${label} must list CLI smoke checks"
  grep -Fq "git whitespace checks" "$stdout_file" \
    || fail_shell "validate-local ${label} must list whitespace checks"
  [ ! -s "$stderr_file" ] \
    || fail_shell "validate-local ${label} must not print stderr"
}

assert_validate_invalid_usage() {
  local label="$1"
  shift
  local stdout_file="${test_root}/${label}.stdout"
  local stderr_file="${test_root}/${label}.stderr"
  local cmd_status

  set +e
  bash scripts/validate-local.bash "$@" >"$stdout_file" 2>"$stderr_file"
  cmd_status=$?
  set -e
  [ "$cmd_status" -eq 2 ] \
    || fail_shell "validate-local ${label} must exit 2"
  [ ! -s "$stdout_file" ] \
    || fail_shell "validate-local ${label} must not print stdout"
  grep -Fq "Usage: validate-local.bash [--required-only|--strict|--help]" "$stderr_file" \
    || fail_shell "validate-local ${label} must print usage to stderr"
}

assert_validate_help_stdout "help-long" --help
assert_validate_help_stdout "help-short" -h
assert_validate_invalid_usage "invalid-option" --bogus
assert_validate_invalid_usage "extra-argument" --help extra
assert_validate_invalid_usage "required-only-extra-argument" --required-only extra

# -EUTF-8 keeps file parsing locale-independent (repo files contain UTF-8).
ruby -EUTF-8 <<'RUBY'
require "yaml"

def fail!(message)
  warn "not ok - #{message}"
  exit 1
end

def assert(condition, message)
  fail!(message) unless condition
end

def workflow(path)
  YAML.load_file(path)
rescue Psych::Exception => error
  fail!("#{path} is not valid YAML: #{error.message}")
end

def workflow_on(config)
  config["on"] || config[true] || {}
end

def job_needs(job)
  needs = job["needs"]
  needs.is_a?(Array) ? needs : [needs].compact
end

def steps_for(jobs, job_name)
  job = jobs.fetch(job_name) { fail!("workflow must define #{job_name} job") }
  job.fetch("steps") { fail!("#{job_name} job must define steps") }
end

def step_named(steps, name)
  steps.find { |step| step["name"] == name }
end

def file_text(path)
  File.file?(path) ? File.read(path) : ""
end

def script_array(script, name)
  body = script[/^#{Regexp.escape(name)}=\(\n(.*?)^\)/m, 1]
  fail!("scripts/validate-local.bash must define #{name}") unless body

  body.lines.map { |line| line.sub(/#.*/, "").strip }.reject(&:empty?)
end

workflow_paths = Dir[".github/workflows/*.{yml,yaml}"].sort
assert(!workflow_paths.empty?, "repository must include GitHub Actions workflows")
workflows = {}
workflow_paths.each { |path| workflows[path] = workflow(path) }

release = workflows.fetch(".github/workflows/release.yml")
ci = workflows.fetch(".github/workflows/ci.yml")
canary = workflows.fetch(".github/workflows/canary.yml")
scorecard = workflows.fetch(".github/workflows/scorecard.yml")
codeql = workflows.fetch(".github/workflows/codeql.yml")
check_ci_tools = workflows.fetch(".github/workflows/check-ci-tools.yml")
readme = file_text("README.md")
releasing = file_text("RELEASING.md")
contributing = file_text("CONTRIBUTING.md")
pr_template = file_text(".github/PULL_REQUEST_TEMPLATE.md")
validate_local = file_text("scripts/validate-local.bash")
security = file_text("SECURITY.md")
bash_completion = file_text("completions/gos.bash")
zsh_completion = file_text("completions/gos.zsh")
fish_completion_file = file_text("completions/gos.fish")
gos_version = file_text("gos.sh")[/^GOS_VERSION="([^"]+)"$/, 1]
assert(gos_version && !gos_version.empty?, "gos.sh must define GOS_VERSION")
public_commands = `bash gos.sh __commands`.lines.map(&:strip).reject(&:empty?)
assert($?.success?, "gos __commands must succeed for workflow invariants")
assert(!public_commands.empty?, "gos __commands must list public commands")
command_surfaces_sync_output = `bash scripts/sync-command-surfaces.bash --check 2>&1`
assert($?.success?, "Command surfaces must match gos command manifest: #{command_surfaces_sync_output}")
assert(!releasing.empty?, "repository must include RELEASING.md")
assert(!contributing.empty?, "repository must include CONTRIBUTING.md")
assert(!pr_template.empty?, "repository must include PULL_REQUEST_TEMPLATE.md")
assert(!validate_local.empty?, "repository must include scripts/validate-local.bash")
assert(!security.empty?, "repository must include SECURITY.md")
tracked_files = `git ls-files`.lines.map(&:strip)
assert($?.success?, "git ls-files must succeed for repository inventory checks")
assert(!tracked_files.empty?, "repository inventory must not be empty")

# A mutable tag can silently change the code executed with repository tokens.
# Cover every current and future workflow, including reusable workflows invoked
# at the job level, so the supply-chain hardening cannot drift after this PR.
workflows.each do |path, config|
  jobs = config.fetch("jobs") { fail!("#{path} must define jobs") }
  references = jobs.values.flat_map do |job|
    [job["uses"], *(job["steps"] || []).map { |step| step["uses"] }]
  end.compact
  references.reject { |used| used.start_with?("./") }.each do |used|
    assert(used.match?(/\A[^@\s]+@[0-9a-f]{40}\z/), "#{path} must pin #{used} to a full commit SHA")
  end
end

# A persisted checkout token stays readable by every later step, so only the
# jobs that push with it may keep it.
jobs_pushing_with_checkout_token = { ".github/workflows/release.yml" => %w[version-bump update-aur] }
%w[release ci canary].map { |name| ".github/workflows/#{name}.yml" }.each do |path|
  workflows.fetch(path).fetch("jobs").each do |job_name, job|
    next if jobs_pushing_with_checkout_token.fetch(path, []).include?(job_name)

    (job["steps"] || []).select { |step| step["uses"].to_s.start_with?("actions/checkout@") }.each do |checkout|
      assert(checkout.dig("with", "persist-credentials") == false, "#{path} #{job_name} checkout must set persist-credentials: false")
    end
    (job["steps"] || []).flat_map { |step| step["run"].to_s.lines }.grep(/^(?!\s*#).*\bgit\b.*\bpush\b/).each do |line|
      assert(line.include?("credential.helper='!gh auth git-credential' push"), "#{path} #{job_name} keeps no checkout token, so its git push must use the gh helper")
    end
  end
end

# Any workflow step that downloads files with curl must verify a pinned SHA-256
# digest before unpacking or installing them. The sole exception is release.yml's
# update-formula step, which hashes this repository's own just-tagged source
# tarball to populate Formula/gos.rb and immediately deletes the archive.
def curl_step_violation(path, job_name, step, job_env)
  run = step["run"].to_s
  return nil if run.empty?

  code_lines = run.lines.reject { |line| line.lstrip.start_with?("#") }
  curl_indices = code_lines.each_index.select { |idx| code_lines[idx].match?(/(?:^|[;&|(\s])curl(?:\s|$)/) }
  return nil if curl_indices.empty?

  step_label = step["name"] || step["id"] || "unnamed step"
  use_re = /(?:^|[;&|(\s])(?:tar|unzip|sudo|install|chmod|bash|sh)(?:\s|[;&|)]|$)/
  verify_re = /\b(?:sha256sum|shasum\s+-a\s+256)\b.*\s-c\b/

  if path == ".github/workflows/release.yml" && job_name == "update-formula" && step["name"] == "Publish the formula to the central Homebrew tap"
    unless curl_indices.length == 1 &&
        code_lines.any? { |line| line.include?("sha256sum /tmp/gos-release.tar.gz") } &&
        code_lines.any? { |line| line.include?("rm /tmp/gos-release.tar.gz") } &&
        code_lines.none? { |line| line.match?(use_re) }
      return "#{path} #{job_name} (#{step_label}) must only hash and delete the release tarball"
    end
    return nil
  end

  curl_indices.each_with_index do |curl_idx, pos|
    next_curl_idx = curl_indices[pos + 1] || code_lines.length
    use_line_idx = (curl_idx...next_curl_idx).find { |idx| code_lines[idx].match?(use_re) }
    verify_line_idx = ((curl_idx + 1)...next_curl_idx).find { |idx| code_lines[idx].match?(verify_re) }

    if use_line_idx == curl_idx
      return "#{path} #{job_name} (#{step_label}) must not pipe or chain curl directly into extraction, installation, or a shell"
    end
    unless verify_line_idx
      return "#{path} #{job_name} (#{step_label}) downloads with curl without verifying a SHA-256 checksum before the next download or end of step"
    end
    if use_line_idx && verify_line_idx >= use_line_idx
      return "#{path} #{job_name} (#{step_label}) must verify the SHA-256 checksum before extracting or installing"
    end
  end

  step_env = job_env.merge(step["env"].is_a?(Hash) ? step["env"] : {})
  pinned_sha_envs = step_env.select { |key, value| key.to_s.end_with?("_SHA256") && value.to_s.match?(/\A[0-9a-f]{64}\z/) }
  if pinned_sha_envs.empty?
    return "#{path} #{job_name} (#{step_label}) must pin a 64-hex *_SHA256 env var for its curl download"
  end

  referenced = pinned_sha_envs.keys.any? do |key|
    ref_re = /\$(?:\{#{Regexp.escape(key.to_s)}\b|#{Regexp.escape(key.to_s)}\b)/
    code_lines.any? { |line| line.match?(ref_re) }
  end
  unless referenced
    return "#{path} #{job_name} (#{step_label}) must reference a pinned *_SHA256 env var in its run script"
  end

  nil
end

workflows.each do |path, config|
  workflow_env = config["env"].is_a?(Hash) ? config["env"] : {}
  config.fetch("jobs").each do |job_name, job|
    job_env = workflow_env.merge(job["env"].is_a?(Hash) ? job["env"] : {})
    (job["steps"] || []).each do |step|
      violation = curl_step_violation(path, job_name, step, job_env)
      assert(violation.nil?, violation.to_s)
    end
  end
end

# Self-checks proving the curl checksum guard catches common bypasses.
sample_sha_env = { "TOOL_SHA256" => "a" * 64 }
assert(
  curl_step_violation(".github/workflows/ci.yml", "test", {
    "name" => "valid",
    "run" => "curl -fsSL -o /tmp/t.tgz https://example.invalid/t.tgz\nprintf '%s  %s\\n' \"$TOOL_SHA256\" /tmp/t.tgz | sha256sum -c -\ntar -xzf /tmp/t.tgz\n"
  }, sample_sha_env).nil?,
  "valid curl download + verify + unpack step must pass the checksum invariant"
)
assert(
  !curl_step_violation(".github/workflows/ci.yml", "test", {
    "name" => "pipe-to-tar",
    "run" => "curl -fsSL https://example.invalid/t.tgz | tar -xz\nprintf '%s  %s\\n' \"$TOOL_SHA256\" /tmp/dummy | sha256sum -c -\n"
  }, sample_sha_env).nil?,
  "curl piped directly to tar must be rejected"
)
assert(
  !curl_step_violation(".github/workflows/ci.yml", "test", {
    "name" => "multi-curl-bypass",
    "run" => "curl -fsSL -o /tmp/a https://example.invalid/a\nprintf '%s  %s\\n' \"$TOOL_SHA256\" /tmp/a | sha256sum -c -\ncurl -fsSL -o /tmp/b https://example.invalid/b\nchmod 0755 /tmp/b\n"
  }, sample_sha_env).nil?,
  "second unverified curl download in the same step must be rejected"
)
assert(
  !curl_step_violation(".github/workflows/ci.yml", "test", {
    "name" => "chmod-before-verify",
    "run" => "curl -fsSL -o /tmp/bin https://example.invalid/bin\nchmod 0755 /tmp/bin\nprintf '%s  %s\\n' \"$TOOL_SHA256\" /tmp/bin | sha256sum -c -\n"
  }, sample_sha_env).nil?,
  "chmod before checksum verification must be rejected"
)
assert(
  !curl_step_violation(".github/workflows/ci.yml", "test", {
    "name" => "unused-sha-env",
    "run" => "curl -fsSL -o /tmp/bin https://example.invalid/bin\nprintf '%s  %s\\n' \"$(sha256sum /tmp/bin)\" | sha256sum -c -\n"
  }, sample_sha_env).nil?,
  "inherited *_SHA256 env var that is never referenced in code_lines must be rejected"
)

validate_powershell_files = script_array(validate_local, "powershell_files")

tracked_shell_files = tracked_files.select { |path| path.end_with?(".bash", ".sh") }.sort
assert(validate_local.include?("git ls-files -z '*.sh' '*.bash'"), "validate-local must derive its Bash syntax file list from git ls-files like CI")
assert(tracked_shell_files.include?("scripts/run-tests.bash"), "the suite runner must be tracked")

# Suites are discovered by scripts/run-tests.bash from git, so the only
# registration is the file itself; assert the runner sees every tracked suite
# and that the per-OS rules match what CI used to hard-code.
tracked_test_scripts = tracked_files.select { |path| path.start_with?("tests/") && path.end_with?(".bash") && !File.basename(path).start_with?("lib") }.sort
assert(validate_local.include?("scripts/run-tests.bash"), "validate-local must run the suites through scripts/run-tests.bash")
linux_listing = `bash scripts/run-tests.bash --list --os linux`
assert($?.success?, "Linux suite discovery must succeed")
assert(linux_listing.lines.include?("tests/runner.bash\n"), "runner regressions must run on Linux, not inherit fixture metadata")
listed_suites = linux_listing.lines.map { |line| line.split("\t").first.strip }.sort
assert($?.success?, "scripts/run-tests.bash --list must succeed")
assert(listed_suites == tracked_test_scripts, "run-tests must discover every tracked suite: #{listed_suites.inspect} vs #{tracked_test_scripts.inspect}")
windows_skips = `bash scripts/run-tests.bash --list --os windows`.lines.select { |line| line.include?("skipped") }.map { |line| line.split("\t").first.strip }
assert($?.success?, "Windows suite discovery must succeed")
%w[tests/workflows.bash tests/runner.bash].each do |suite|
  assert(!windows_skips.include?(suite), "#{suite} must run on Windows")
end
%w[tests/side-by-side.bash tests/doctor-status.bash tests/packaging.bash tests/homebrew-tap.bash tests/release-tag.bash tests/workflow-branch-guard.bash].each do |suite|
  next unless tracked_test_scripts.include?(suite)
  assert(windows_skips.include?(suite), "#{suite} must declare it does not run on Windows")
end
macos_skips = `bash scripts/run-tests.bash --list --os macos`.lines.select { |line| line.include?("skipped") }.map { |line| line.split("\t").first.strip }
assert($?.success?, "macOS suite discovery must succeed")
%w[tests/packaging.bash tests/homebrew-tap.bash].each do |suite|
  assert(macos_skips.include?(suite), "#{suite} must declare only-os=linux")
end

tracked_powershell_files = tracked_files.select { |path| path.end_with?(".ps1") }.sort
assert(validate_powershell_files.sort == tracked_powershell_files, "validate-local powershell_files must cover every tracked PowerShell script")

scorecard_on = workflow_on(scorecard)
assert(scorecard_on.keys.map(&:to_s).sort == %w[push schedule], "Scorecard must run only on its supported push and schedule events")
assert(scorecard_on.dig("push", "branches") == ["main"], "Scorecard push runs must target only main")
assert(scorecard_on["schedule"].is_a?(Array) && !scorecard_on["schedule"].empty?, "Scorecard must keep a scheduled run")
assert(scorecard["permissions"] == "read-all", "Scorecard must default to read-only workflow permissions")

scorecard_jobs = scorecard.fetch("jobs") { fail!("Scorecard workflow must define jobs") }
scorecard_analysis = scorecard_jobs.fetch("analysis") { fail!("Scorecard workflow must define analysis job") }
assert(scorecard_analysis["runs-on"] == "ubuntu-latest", "Scorecard analysis must use a supported Ubuntu runner")
assert(scorecard_analysis["permissions"] == {
  "contents" => "read",
  "security-events" => "write",
  "id-token" => "write"
}, "Scorecard analysis must keep its exact least-privilege permissions")
scorecard_steps = steps_for(scorecard_jobs, "analysis")
scorecard_checkout = step_named(scorecard_steps, "Checkout code")
assert(scorecard_checkout&.dig("with", "persist-credentials") == false, "Scorecard checkout must not persist credentials")
scorecard_run = step_named(scorecard_steps, "Run analysis")
assert(scorecard_run&.dig("with", "results_file") == "results.sarif", "Scorecard must write results.sarif")
assert(scorecard_run&.dig("with", "results_format") == "sarif", "Scorecard must emit SARIF")
assert(scorecard_run&.dig("with", "publish_results") == true, "Scorecard must publish results for the public badge")
scorecard_artifact = step_named(scorecard_steps, "Upload artifact")
assert(scorecard_artifact&.dig("with", "path") == "results.sarif", "Scorecard artifact must upload results.sarif")
scorecard_upload = step_named(scorecard_steps, "Upload to code scanning")
assert(scorecard_upload&.dig("with", "sarif_file") == "results.sarif", "Scorecard code scanning upload must use results.sarif")

codeql_on = workflow_on(codeql)
assert(codeql_on.keys.map(&:to_s).sort == %w[pull_request push schedule], "CodeQL must run on push, pull_request, and schedule")
assert(codeql_on.dig("push", "branches") == ["main"], "CodeQL push runs must target only main")
assert(codeql_on["schedule"].is_a?(Array) && !codeql_on["schedule"].empty?, "CodeQL must keep a scheduled run")
assert(codeql.dig("permissions", "contents") == "read", "CodeQL must default to read-only contents permission")
codeql_jobs = codeql.fetch("jobs") { fail!("CodeQL workflow must define jobs") }
codeql_analyze = codeql_jobs.fetch("analyze") { fail!("CodeQL workflow must define analyze job") }
assert(codeql_analyze["runs-on"] == "ubuntu-latest", "CodeQL analyze must run on ubuntu-latest")
assert(codeql_analyze.dig("strategy", "fail-fast") == false, "CodeQL analyze matrix must not fail fast")
codeql_languages = codeql_analyze.dig("strategy", "matrix", "language") || []
%w[actions python ruby].each do |lang|
  assert(codeql_languages.include?(lang), "CodeQL matrix must include #{lang}")
end
assert(codeql_analyze["permissions"] == {
  "actions" => "read",
  "contents" => "read",
  "security-events" => "write"
}, "CodeQL analyze must keep its exact least-privilege permissions")
codeql_steps = steps_for(codeql_jobs, "analyze")
codeql_checkout = step_named(codeql_steps, "Checkout repository")
assert(codeql_checkout&.dig("with", "persist-credentials") == false, "CodeQL checkout must not persist credentials")
codeql_init = step_named(codeql_steps, "Initialize CodeQL")
assert(codeql_init&.fetch("uses", "").start_with?("github/codeql-action/init@"), "CodeQL must initialize with github/codeql-action/init")
assert(codeql_init&.dig("with", "build-mode") == "none", "CodeQL must use build-mode: none")
codeql_run = step_named(codeql_steps, "Perform CodeQL Analysis")
assert(codeql_run&.fetch("uses", "").start_with?("github/codeql-action/analyze@"), "CodeQL must analyze with github/codeql-action/analyze")

release_on = workflow_on(release)
assert(release_on.dig("workflow_dispatch", "inputs", "version"), "release workflow must keep workflow_dispatch version input")
assert(release_on.dig("workflow_dispatch", "inputs", "overwrite_release_branch", "default") == false, "release workflow must not discard manual commits by default")
assert(release.dig("permissions", "contents") == "read", "release workflow must use read-only top-level contents permission")
assert(release.dig("defaults", "run", "shell") == "bash", "release workflow must default to bash shell")

release_jobs = release.fetch("jobs") { fail!("release workflow must define jobs") }
%w[validate-release-ref release-preflight version-bump smoke-test release update-formula update-aur].each do |job|
  assert(release_jobs.key?(job), "release workflow must define #{job} job")
end

validate_job = release_jobs.fetch("validate-release-ref")
assert(validate_job.dig("permissions", "contents") == "read", "validate-release-ref must request contents: read")
assert(validate_job.dig("permissions", "pull-requests") == "read", "validate-release-ref must request pull-requests: read")
assert(validate_job.dig("outputs", "version") == "${{ steps.release-ref.outputs.version }}", "validate-release-ref must expose version output")
assert(validate_job.dig("outputs", "tag") == "${{ steps.release-ref.outputs.tag }}", "validate-release-ref must expose tag output")
validate_steps = steps_for(release_jobs, "validate-release-ref")
validate_checkout = validate_steps.find { |step| step["uses"].to_s.start_with?("actions/checkout@") }
assert(validate_checkout&.dig("with", "fetch-depth") == 0, "validate-release-ref must checkout full history so origin/main is available without a post-checkout fetch")
validate_step = step_named(validate_steps, "Validate release ref")
assert(validate_step, "validate-release-ref must validate the release ref")
validate_env = validate_step["env"] || {}
assert(validate_env["GH_TOKEN"].to_s.include?("secrets.GITHUB_TOKEN"), "validate-release-ref must pass GH_TOKEN for release PR lookup")
assert(validate_env["INPUT_VERSION"].to_s.include?("github.event.inputs.version"), "validate-release-ref must read manual input via env")
assert(validate_env["REF_NAME"].to_s.include?("github.ref_name"), "validate-release-ref must read tag ref via env")
validate_run = validate_step["run"].to_s
[
  "semver_re=",
  "workflow_dispatch)",
  "Manual releases must be run from main",
  "push)",
  "scripts/validate-release-tag.bash",
  "version=%s",
  "tag=%s",
  "GITHUB_OUTPUT"
].each do |fragment|
  assert(validate_run.include?(fragment), "validate-release-ref must include #{fragment}")
end
assert(!validate_run.include?("git fetch"), "validate-release-ref must rely on checkout fetch-depth: 0 instead of an unauthenticated post-checkout git fetch")

release_run_blocks = release_jobs.values.flat_map { |job| (job["steps"] || []).map { |step| step["run"].to_s } }.join("\n")
assert(!release_run_blocks.match?(/\$\{\{[^}]*\binputs\./), "release run scripts must not interpolate workflow inputs directly")

release_preflight = release_jobs.fetch("release-preflight")
assert(job_needs(release_preflight).include?("validate-release-ref"), "release-preflight must depend on validate-release-ref")
assert(release_preflight["if"].to_s.include?("workflow_dispatch"), "release-preflight must only run for manual releases")
assert(release_preflight.dig("permissions", "contents") != "write", "release-preflight must not request contents: write")
release_preflight_steps = steps_for(release_jobs, "release-preflight")
release_preflight_checkout = release_preflight_steps.find { |step| step["uses"].to_s.start_with?("actions/checkout@") }
assert(release_preflight_checkout, "release-preflight must checkout the repository")
assert(release_preflight_checkout.dig("with", "fetch-depth") == 0, "release-preflight must fetch tags before checking tag uniqueness")
release_preflight_step = step_named(release_preflight_steps, "Validate manual release readiness")
assert(release_preflight_step, "release-preflight must validate manual release readiness")
release_preflight_env = release_preflight_step["env"] || {}
assert(release_preflight_env.values.any? { |value| value.to_s.include?("needs.validate-release-ref.outputs") }, "release-preflight must use validated release outputs")
release_preflight_run = release_preflight_step["run"].to_s
assert(release_preflight_run.include?("refs/tags/${TAG}"), "release-preflight must fail before reusing an existing tag")
assert(release_preflight_run.include?("Release tag %s already exists"), "release-preflight must explain existing tag failures")
assert(release_preflight_run.include?('scripts/update-changelog.bash --check "$VERSION"'), "release-preflight must validate changelog notes without mutating files")

version_bump = release_jobs.fetch("version-bump")
assert(job_needs(version_bump).include?("validate-release-ref"), "version-bump must depend on validate-release-ref")
assert(job_needs(version_bump).include?("release-preflight"), "version-bump must wait for release-preflight")
assert(version_bump["if"].to_s.include?("workflow_dispatch"), "version-bump must only run for manual releases")
assert(version_bump.dig("permissions", "contents") == "write", "version-bump must scope contents: write to its job")
assert(version_bump.dig("permissions", "pull-requests") == "write", "version-bump must scope pull-requests: write to open the release PR")
version_bump_steps = steps_for(release_jobs, "version-bump")
version_bump_checkout = version_bump_steps.find { |step| step["uses"].to_s.start_with?("actions/checkout@") }
assert(version_bump_checkout, "version-bump must checkout the repository")
assert(version_bump_checkout.dig("with", "fetch-depth") == 0, "version-bump must fetch tags for changelog compare links")
["Update version in gos.sh", "Update CHANGELOG.md", "Open release pull request"].each do |name|
  step = step_named(version_bump_steps, name)
  assert(step, "version-bump must define #{name} step")
  step_env = step["env"] || {}
  assert(step_env.values.any? { |value| value.to_s.include?("needs.validate-release-ref.outputs") }, "#{name} must use validated release outputs")
end
version_update_run = step_named(version_bump_steps, "Update version in gos.sh")["run"].to_s
assert(version_update_run.include?("source.scan(pattern).length"), "version-bump must count GOS_VERSION assignments before rewriting gos.sh")
assert(version_update_run.include?("exactly one GOS_VERSION assignment"), "version-bump must reject missing or duplicate GOS_VERSION assignments")
open_release_pr_run = step_named(version_bump_steps, "Open release pull request")["run"].to_s
assert(open_release_pr_run.include?('grep -Fxc "GOS_VERSION=\"${VERSION}\""'), "version-bump must verify exactly one stamped GOS_VERSION before commit")
assert(open_release_pr_run.include?("gh pr create"), "version-bump must open a PR instead of pushing directly to protected main")

smoke_job = release_jobs.fetch("smoke-test")
assert(job_needs(smoke_job).include?("validate-release-ref"), "smoke-test must depend on validate-release-ref")
assert(smoke_job["if"].to_s.include?("github.event_name == 'push'"), "smoke-test must run on tag pushes after the release PR merges")
smoke_steps = steps_for(release_jobs, "smoke-test")
smoke_runs = smoke_steps.map { |step| step["run"].to_s }
smoke_checkout = smoke_steps.find { |step| step["uses"].to_s.start_with?("actions/checkout@") }
assert(smoke_checkout, "smoke-test must checkout the release tag")
assert(smoke_checkout.dig("with", "ref").nil?, "smoke-test must checkout the pushed tag through the event, which fails if it moved")
assert(smoke_runs.any? { |run| run.include?("./gos.sh version") }, "release smoke-test must run gos version")
assert(smoke_runs.any? { |run| run.include?("./gos.sh help") }, "release smoke-test must run gos help")

release_job = release_jobs.fetch("release")
assert(job_needs(release_job).include?("validate-release-ref"), "release job must depend on validate-release-ref")
assert(job_needs(release_job).include?("smoke-test"), "release job must depend on smoke-test")
assert(release_job["if"].to_s.include?("github.event_name == 'push'"), "release job must run on tag pushes after the release PR merges")
assert(release_job.dig("permissions", "contents") == "write", "release job must scope contents: write to release publishing")
assert(release_job.dig("permissions", "id-token") == "write", "release job must grant id-token: write for attestations")
assert(release_job.dig("permissions", "attestations") == "write", "release job must grant attestations: write")
release_steps = steps_for(release_jobs, "release")
release_uses = release_steps.map { |step| step["uses"].to_s }
assert(release_uses.any? { |used| used.start_with?("softprops/action-gh-release@") }, "release workflow must use softprops/action-gh-release")
assert(release_uses.any? { |used| used.start_with?("actions/attest@") }, "release workflow must use actions/attest")
release_checkout = release_steps.find { |step| step["uses"].to_s.start_with?("actions/checkout@") }
assert(release_checkout, "release job must checkout the release tag")
assert(release_checkout.dig("with", "ref").nil?, "release job must checkout the pushed tag through the event, which fails if it moved")

release_files = release_steps
  .map { |step| step.dig("with", "files").to_s }
  .join("\n")
%w[gos.sh install.sh install.ps1 gos-windows.zip checksums.txt gos-assets.sigstore.json checksums.txt.sigstore.json].each do |asset|
  assert(release_files.include?(asset), "release workflow must upload #{asset}")
end
stage_bundles_step = step_named(release_steps, "Stage attestation bundles")
assert(stage_bundles_step, "release workflow must stage Sigstore attestation bundles for upload")
assert(stage_bundles_step.dig("env", "ASSETS_BUNDLE").to_s.include?("outputs.bundle-path"), "release workflow must read assets attestation bundle-path via env")
assert(stage_bundles_step.dig("env", "CHECKSUMS_BUNDLE").to_s.include?("outputs.bundle-path"), "release workflow must read checksums attestation bundle-path via env")
create_release_step = step_named(release_steps, "Create GitHub Release")
assert(create_release_step&.dig("with", "draft") == true, "release workflow must create a draft release first for immutable releases")
assert(create_release_step&.dig("with", "fail_on_unmatched_files") == true, "release workflow must fail if any expected release asset is missing")
publish_release_step = step_named(release_steps, "Publish GitHub Release")
assert(publish_release_step, "release workflow must explicitly publish the draft release after uploading assets")
assert(publish_release_step.dig("env", "RELEASE_ID").to_s.include?("outputs.id"), "release publish step must target the created draft release id")
assert(publish_release_step["run"].to_s.include?("-F draft=false"), "release publish step must clear draft status via GitHub API")
assert(release_steps.any? { |step| step.dig("with", "subject-checksums").to_s == "checksums.txt" }, "release workflow must attest script assets from checksums.txt")
assert(release_steps.any? { |step| step.dig("with", "subject-path").to_s.include?("checksums.txt") }, "release workflow must attest checksums.txt")
release_runs = release_steps.map { |step| step["run"].to_s }.join("\n")
assert(release_runs.include?("gos-windows.zip"), "release workflow must build the Windows package asset")
assert(release_runs.include?("scripts/build-windows-package.bash"), "release workflow must use the Windows package builder")
assert(release_runs.include?("$GosExpectedZipSha256"), "release workflow must patch install.ps1 with the Windows package checksum")
assert(release_runs.include?("sha256sum install.ps1"), "release workflow must checksum install.ps1")
assert(release_runs.include?("sha256sum gos-windows.zip"), "release workflow must checksum gos-windows.zip")
assert(step_named(release_steps, "Validate package metadata"), "release workflow must validate package metadata before publishing")
assert(release_runs.include?("PackageVersion: ${VERSION}"), "release workflow must validate Winget version metadata")
assert(release_runs.include?("InstallerSha256: ${WINDOWS_SHA}"), "release workflow must validate Winget checksum metadata")

version_bump_runs = version_bump_steps.map { |step| step["run"].to_s }.join("\n")
assert(version_bump_runs.include?("scripts/update-packaging.bash"), "version-bump must update package metadata")
assert(version_bump_runs.include?("scripts/update-changelog.bash"), "version-bump must use the changelog release helper")
assert(!version_bump_runs.include?("git log"), "version-bump must not generate release notes from commit subjects")
assert(!version_bump_runs.include?("head -5 CHANGELOG.md"), "version-bump must not insert release notes before Unreleased")
assert(version_bump_runs.include?("packaging/chocolatey/gos.nuspec"), "version-bump commit must include Chocolatey metadata")
assert(version_bump_runs.include?("packaging/winget/johnny4young.gos.yaml"), "version-bump commit must include Winget metadata")

update_formula = release_jobs.fetch("update-formula")
assert(job_needs(update_formula).include?("validate-release-ref"), "update-formula must depend on validate-release-ref")
assert(job_needs(update_formula).include?("release"), "update-formula must depend on release")
assert(update_formula.dig("permissions", "contents") != "write", "update-formula must not request current-repo contents: write")
update_formula_steps = steps_for(release_jobs, "update-formula")
update_formula_checkout = update_formula_steps.find { |step| step["uses"].to_s.start_with?("actions/checkout@") }
assert(update_formula_checkout, "update-formula must checkout the released gos source for the bump script and template")
assert(update_formula_checkout.dig("with", "ref").nil?, "update-formula must checkout the pushed tag through the event, which fails if it moved")
publish_formula_step = step_named(update_formula_steps, "Publish the formula to the central Homebrew tap")
assert(publish_formula_step, "update-formula must define the formula publish step")
assert(publish_formula_step.dig("env", "GH_TOKEN") == "${{ secrets.GITHUB_TOKEN }}", "update-formula publish step must pass GH_TOKEN for tag-SHA verification")
assert(
  publish_formula_step["run"].to_s.lines.any? { |line| line.lstrip.start_with?(%q(curl --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 15 --max-time 120 --retry 2 -fsSL "$ARCHIVE_URL")) },
  "update-formula must download the release tarball over HTTPS only, with TLS 1.2+, timeouts and retries"
)
update_formula_runs = update_formula_steps.map { |step| step["run"].to_s }.join("\n")
assert(update_formula_runs.include?('TAG:?missing release tag'), "update-formula must use the validated release tag")
assert(update_formula_runs.include?("scripts/update-homebrew-tap.sh"), "update-formula must use the in-repo central-tap bump script")
tap_key_guard = update_formula_steps.find { |step| step["name"].to_s.include?("Require the tap deploy key") }
assert(tap_key_guard, "update-formula must fail on the canonical repository when TAP_DEPLOY_KEY is missing")
assert(tap_key_guard["if"].to_s.include?("github.repository == 'johnny4young/gos'"), "the tap deploy key guard must apply only to the canonical repository")

update_aur = release_jobs.fetch("update-aur")
assert(job_needs(update_aur).include?("release"), "update-aur must run after the release exists (its digest covers the tag tarball)")
assert(update_aur["if"].to_s.include?("is_prerelease != 'true'"), "update-aur must skip pre-releases")
assert(update_aur.dig("permissions", "contents") == "write", "update-aur pushes a branch and needs contents: write")
assert(update_aur.dig("permissions", "pull-requests") == "write", "update-aur opens a PR and needs pull-requests: write")
# A status function plus explicit results keeps cancelled or failed releases
# from reaching package updates.
%w[update-formula update-aur].each do |job_name|
  condition = release_jobs.fetch(job_name).fetch("if").to_s
  assert(condition.include?("!cancelled()"), "#{job_name} must override implicit success and honor cancellation")
  ["needs.validate-release-ref.result == 'success'", "needs.release.result == 'success'", "is_prerelease != 'true'"].each do |fragment|
    assert(condition.include?(fragment), "#{job_name} must require a validated successful stable release: #{fragment}")
  end
end
update_aur_runs = steps_for(release_jobs, "update-aur").map { |step| step["run"].to_s }.join("\n")
update_aur_checkout = steps_for(release_jobs, "update-aur").find { |step| step["uses"].to_s.start_with?("actions/checkout@") }
assert(!update_aur_checkout.fetch("with").key?("fetch-depth") && !update_aur_checkout.fetch("with").key?("fetch-tags"), "update-aur must not fetch tags, or tests/packaging.bash accepts an older release")
assert(update_aur_runs.include?("scripts/update-aur.bash"), "update-aur must use scripts/update-aur.bash")
{
  "release" => [publish_release_step["run"].to_s, "--method PATCH"],
  "update-formula" => [publish_formula_step["run"].to_s, "curl "],
  "update-aur" => [update_aur_runs, "scripts/update-aur.bash"]
}.each do |job_name, (run, action)|
  tag_check = run.index(%r{^[ \t]*if [^\n]*commits/refs/tags/\$\{TAG\}" --jq \.sha\)" != "\$GITHUB_SHA" \]; then\n[ \t]*printf [^\n]*\n[ \t]*exit 1$})
  action_idx = run.index(action)
  assert(tag_check && action_idx && tag_check < action_idx, "#{job_name} must require the tag to still point at the validated commit before #{action}")
end
assert(update_aur_runs.include?("bash tests/packaging.bash"), "update-aur must verify the bumped files before committing")
assert(update_aur_runs.include?("gh pr create"), "update-aur must open a PR instead of pushing directly to protected main")
%w[version-bump update-aur].each do |job_name|
  runs = steps_for(release_jobs, job_name).map { |step| step["run"].to_s }.join("\n")
  assert(!runs.match?(%r{git push\b[^\n&|;]*[\s:/]main\b}), "#{job_name} must not push directly to protected main")
  guard = runs.index('REMOTE_SHA=$(bash scripts/guard-workflow-branch.bash "$BRANCH")')
  push = runs.index('git push --force-with-lease="refs/heads/${BRANCH}:${REMOTE_SHA}" origin "HEAD:refs/heads/${BRANCH}"')
  assert(guard && push && guard < push && !runs.match?(/git push (-f|--force) /), "#{job_name} must only replace its branch at the commit the guard inspected")
  assert(runs.include?("map(select(.isCrossRepository | not))"), "#{job_name} must not update a fork PR that reuses its branch name")
  assert(runs.include?("Approve workflows to run"), "#{job_name} must tell the maintainer to approve CI on its PR")
end
# A PR or push made with GITHUB_TOKEN waits for approval before CI runs. An
# unset variable keeps that token, so forks need no App.
app_token_or_default = "${{ steps.app-token.outputs.token || secrets.GITHUB_TOKEN }}"
all_jobs = workflows.flat_map { |path, config| config.fetch("jobs").map { |name, job| ["#{path}:#{name}", job] } }
pr_jobs, other_jobs = all_jobs.partition { |_, job| (job["steps"] || []).any? { |step| step["run"].to_s.include?("gh pr create") } }
assert(pr_jobs.map(&:first) == %w[version-bump update-aur].map { |name| ".github/workflows/release.yml:#{name}" }, "only version-bump and update-aur may open pull requests")
pr_jobs.each do |name, job|
  steps = job.fetch("steps")
  token_step = steps.first
  assert(steps.count { |step| step["uses"].to_s.start_with?("actions/create-github-app-token@") } == 1 && token_step["uses"].to_s.start_with?("actions/create-github-app-token@"), "#{name} must create one App token, before its checkout")
  assert(token_step["id"] == "app-token" && token_step["if"] == "vars.RELEASE_APP_CLIENT_ID != ''", "#{name} must skip the App token while RELEASE_APP_CLIENT_ID is unset")
  assert(token_step["with"] == {
    "client-id" => "${{ vars.RELEASE_APP_CLIENT_ID }}",
    "private-key" => "${{ secrets.RELEASE_APP_PRIVATE_KEY }}",
    "permission-contents" => "write",
    "permission-pull-requests" => "write"
  }, "#{name} must limit the App token to this repository, contents and pull requests")
  assert(!token_step.key?("continue-on-error"), "#{name} must fail when the configured App key is broken")
  assert(job["permissions"].is_a?(Hash) && !job["permissions"].key?("id-token"), "#{name} must not grant id-token, or an empty App key falls back to OIDC")
  checkout = steps.find { |step| step["uses"].to_s.start_with?("actions/checkout@") }
  assert(checkout.dig("with", "token") == app_token_or_default && checkout.dig("with", "persist-credentials") != false, "#{name} must push with the App token, or GITHUB_TOKEN without it")
  pr_step = steps.find { |step| step["run"].to_s.include?("gh pr create") }
  assert(pr_step.dig("env", "GH_TOKEN") == app_token_or_default, "#{name} must open its PR with the App token, or GITHUB_TOKEN without it")
end
# In the release job, an App token would make the v1 tag push start another Release run.
other_jobs.each do |name, job|
  assert(!job.to_s.match?(/RELEASE_APP_|create-github-app-token|steps\.app-token/), "#{name} must not use the release App")
end
assert(workflows.values.sum { |config| config.to_s.scan("RELEASE_APP_PRIVATE_KEY").length } == 2, "only the two App token steps may read RELEASE_APP_PRIVATE_KEY")
all_jobs.each do |name, job|
  assert(job["secrets"] != "inherit", "#{name} must not offer every repository secret to a reusable workflow")
end
assert(update_formula_runs.include?("--kind formula"), "update-formula must publish a formula to the tap")
assert(update_formula_runs.include?("--template packaging/Formula/gos.rb"), "update-formula must regenerate the formula from the in-repo template")
update_formula_env = update_formula_steps.flat_map { |step| (step["env"] || {}).to_a }
assert(update_formula_env.any? { |key, value| key == "TAP_DEPLOY_KEY" && value.to_s.include?("secrets.TAP_DEPLOY_KEY") }, "update-formula must push to the central tap over the TAP_DEPLOY_KEY deploy key")
assert(!update_formula_runs.include?("HOMEBREW_TAP_TOKEN"), "update-formula must not use the deprecated homebrew-gos token")

# A job without a timeout runs to the 6-hour default: one hung macOS job bills
# thousands of minutes and a hung version-bump holds the release concurrency
# group forever.
[["ci", ci], ["release", release], ["canary", canary], ["scorecard", scorecard], ["codeql", codeql], ["check-ci-tools", check_ci_tools]].each do |name, workflow|
  workflow.fetch("jobs").each do |job_name, job|
    timeout = job["timeout-minutes"]
    assert(timeout.is_a?(Integer) && timeout.between?(1, 60), "#{name} job #{job_name} must set timeout-minutes between 1 and 60")
  end
end
assert(release.dig("jobs", "smoke-test", "strategy", "fail-fast") == false, "release smoke-test matrix must not cancel the other OSes on one failure")

canary_on = workflow_on(canary)
assert(canary_on.key?("schedule"), "canary workflow must run on a schedule")
assert(canary_on.key?("workflow_dispatch"), "canary workflow must support manual runs")
assert(canary.dig("permissions", "contents") == "read", "canary workflow must use read-only contents permission")
assert(canary.dig("concurrency", "group") == "canary-live-feed", "canary workflow must serialize its list-then-create issue upsert")
assert(canary.dig("concurrency", "cancel-in-progress") == false, "canary workflow must not cancel a live run when another run is dispatched")
canary_matrix = canary.dig("jobs", "live-feed", "strategy", "matrix", "os") || []
%w[ubuntu-latest windows-latest].each do |os|
  assert(canary_matrix.include?(os), "canary matrix must include #{os}")
end
assert(!canary_matrix.include?("macos-latest"), "canary matrix must not consume shared macOS runners")
canary_runs = canary.dig("jobs", "live-feed", "steps").map { |step| step["run"].to_s }.join("\n")
assert(canary_runs.include?("./gos.sh check"), "canary must run gos check against the live feed")
assert(canary_runs.include?("./gos.sh rollback"), "canary must exercise rollback against a real install")
canary_steps = canary.dig("jobs", "live-feed", "steps")
canary_pre_step = step_named(canary_steps, "Pre-release discovery and installation")
assert(canary_pre_step, "canary must define a pre-release verification step")
assert(!canary_pre_step.key?("if"), "canary pre-release step must run on every OS in the matrix")
assert(canary_pre_step.dig("env", "GOS_REQUIRE_CHECKSUM") == "feed", "canary pre-release step must require feed checksums")
canary_pre_run = canary_pre_step["run"].to_s
[
  "canary-pre-go",
  "./gos.sh list",
  "./gos.sh latest --pre",
  "./gos.sh install",
  "./gos.sh doctor",
  "./gos.sh verify --json"
].each do |fragment|
  assert(canary_pre_run.include?(fragment), "canary pre-release step must include #{fragment}")
end
canary_sumdb_step = step_named(canary_steps, "Verify toolchain against sumdb")
assert(canary_sumdb_step, "canary must define a sumdb verification step")
assert(canary_sumdb_step["if"] == "${{ !cancelled() }}", "canary sumdb step must run on every OS, even after an earlier step fails")
assert(canary_sumdb_step.dig("env", "GOS_REQUIRE_CHECKSUM") == "feed", "canary sumdb step must require feed checksums")
assert(canary_sumdb_step.dig("env", "GOS_VERIFY") == "sumdb", "canary sumdb step must enable sumdb verification")
assert(canary_sumdb_step.dig("env", "GOS_REQUIRE_SUMDB_SIGNATURE") == "1", "canary sumdb step must require sumdb signature verification")
canary_sumdb_run = canary_sumdb_step["run"].to_s
[
  "canary-sumdb-go",
  "./gos.sh latest",
  "./gos.sh verify --json",
  '"sumdb":"verified"',
  '"sumdb_signature":"verified"',
  '"ok":true'
].each do |fragment|
  assert(canary_sumdb_run.include?(fragment), "canary sumdb step must include #{fragment}")
end
assert(canary.dig("jobs", "live-feed", "permissions", "issues") == "write", "canary job must be allowed to open its tracking issue")
canary_failure_step = canary.dig("jobs", "live-feed", "steps").find { |step| step["if"].to_s == "failure()" }
assert(canary_failure_step, "canary must open or update a tracking issue when it fails")
assert(canary_failure_step["run"].to_s.include?("gh issue create"), "canary failure step must create an issue")
assert(canary_failure_step["run"].to_s.include?("gh issue comment"), "canary failure step must update an existing open issue instead of duplicating it")
canary_success_step = canary.dig("jobs", "live-feed", "steps").find { |step| step["if"].to_s == "success()" }
assert(canary_success_step, "canary must close its resolved tracking issue when it succeeds")
assert(canary_success_step["run"].to_s.include?("gh issue close"), "canary success step must close matching open issues")
assert(canary_success_step["timeout-minutes"].is_a?(Integer), "canary issue closer must have its own timeout")
[["failure", canary_failure_step], ["success", canary_success_step]].each do |label, step|
  run = step["run"].to_s
  ["--label canary", "--state open", "--limit 100", "--json number,title", 'TITLE="$title" gh issue list'].each do |fragment|
    assert(run.include?(fragment), "canary #{label} step must include #{fragment}")
  end
  assert(!run.include?("--search"), "canary #{label} step must list issues directly instead of using --search")
  assert(run.match?(/--jq\s+'[^']*select\(\.title == env\.TITLE\)[^']*'/) && !run.match?(/--jq\s+"/), "canary #{label} step must match exact title via single-quoted env.TITLE jq expression")
end
assert(canary_failure_step["run"].to_s.include?("existing=\"${existing%$'\\r'}\""), "canary failure step must strip trailing CR from gh output")

require "json"
require "open3"
require "tmpdir"

jq_path, _jq_err, jq_status = Open3.capture3("bash", "-c", "command -v jq")
if !jq_status.success? || jq_path.strip.empty?
  assert(!(ENV["CI"] == "true" && RUBY_PLATFORM.include?("linux")), "jq is required on Linux CI to exercise canary issue upsert behavior")
  puts "skip - canary issue upsert behavioral tests skipped (jq unavailable)"
  if (skip_file = ENV["GOS_TEST_ASSERTION_SKIP_FILE"]) && !skip_file.empty?
    File.open(skip_file, "a") { |file| file.puts("skipped") }
  end
else
  Dir.mktmpdir("gos-canary-upsert") do |tmp_dir|
    bin_dir = File.join(tmp_dir, "bin")
    Dir.mkdir(bin_dir)
    fake_gh = File.join(bin_dir, "gh")
    File.binwrite(fake_gh, <<~'SH')
      #!/usr/bin/env bash
      set -euo pipefail
      {
        first=1
        for arg in "$@"; do
          if [ "$first" -eq 0 ]; then
            printf '\t'
          fi
          first=0
          printf '%s' "$arg"
        done
        printf '\n'
      } >>"$FAKE_GH_LOG"
      if [ "${1:-}" = "issue" ] && [ "${2:-}" = "list" ]; then
        shift 2
        json_fields=""
        jq_expr=""
        while [ "$#" -gt 0 ]; do
          case "$1" in
            --json)
              json_fields="${2:-}"
              shift 2
              ;;
            --jq)
              jq_expr="${2:-}"
              shift 2
              ;;
            --label | --state | --limit | --search)
              shift 2
              ;;
            *)
              shift
              ;;
          esac
        done
        out="$(
          jq --arg fields "$json_fields" \
            '($fields | split(",")) as $f | map(with_entries(select(.key as $k | $f | index($k))))' \
            <"$FAKE_GH_ISSUES" | jq -r "$jq_expr"
        )"
        if [ -n "$out" ]; then
          while IFS= read -r line; do
            line="${line%$'\r'}"
            if [ "${FAKE_GH_CRLF:-0}" = "1" ]; then
              printf '%s\r\n' "$line"
            else
              printf '%s\n' "$line"
            fi
          done <<<"$out"
        fi
      fi
    SH
    File.chmod(0o755, fake_gh)

    fail_script = File.join(tmp_dir, "canary-fail.bash")
    close_script = File.join(tmp_dir, "canary-close.bash")
    File.binwrite(fail_script, canary_failure_step.fetch("run"))
    File.binwrite(close_script, canary_success_step.fetch("run"))

    path_prefix = File::ALT_SEPARATOR ? bin_dir.tr("/", File::ALT_SEPARATOR) : bin_dir
    base_path = "#{path_prefix}#{File::PATH_SEPARATOR}#{ENV.fetch("PATH", "")}"

    run_canary_step = lambda do |script_path, issues:, os_name:, crlf: false|
      issues_file = File.join(tmp_dir, "issues.json")
      log_file = File.join(tmp_dir, "gh.log")
      File.binwrite(issues_file, JSON.generate(issues))
      File.binwrite(log_file, "")
      step_env = {
        "PATH" => base_path,
        "FAKE_GH_ISSUES" => issues_file,
        "FAKE_GH_LOG" => log_file,
        "FAKE_GH_CRLF" => crlf ? "1" : "0",
        "OS_NAME" => os_name,
        "RUN_URL" => "https://example.invalid/actions/runs/42"
      }
      out, err, status = Open3.capture3(step_env, "bash", "--noprofile", "--norc", "-eo", "pipefail", script_path)
      assert(status.success?, "canary step #{File.basename(script_path)} failed for OS_NAME=#{os_name.inspect}: #{out}#{err}")
      File.binread(log_file).lines.map { |line| line.sub(/\r?\n\z/, "").split("\t", -1) }
    end

    # Failure with only a superstring-title issue open must create a new issue.
    superstring_only = [{ "number" => 10, "title" => "Canary failed on ubuntu-latest (sumdb)" }]
    calls = run_canary_step.call(fail_script, issues: superstring_only, os_name: "ubuntu-latest")
    assert(calls.none? { |args| args[0, 2] == %w[issue comment] }, "canary failure step must not comment on a superstring-title issue: #{calls.inspect}")
    create_call = calls.find { |args| args[0, 2] == %w[issue create] }
    assert(create_call && create_call.include?("--title") && create_call[create_call.index("--title") + 1] == "Canary failed on ubuntu-latest", "canary failure step must create an exact-title issue when only a superstring issue is open: #{calls.inspect}")

    # Failure with superstring + exact match under CRLF must comment on the exact issue without CR.
    mixed_issues = [
      { "number" => 10, "title" => "Canary failed on ubuntu-latest (sumdb)" },
      { "number" => 11, "title" => "Canary failed on ubuntu-latest" }
    ]
    calls = run_canary_step.call(fail_script, issues: mixed_issues, os_name: "ubuntu-latest", crlf: true)
    assert(calls.none? { |args| args[0, 2] == %w[issue create] }, "canary failure step must not create a duplicate when an exact-title issue is open: #{calls.inspect}")
    comment_calls = calls.select { |args| args[0, 2] == %w[issue comment] }
    assert(comment_calls.map { |args| args[2] } == ["11"], "canary failure step must comment only on exact match #11 without CR: #{comment_calls.inspect}")

    # Success with superstring + multiple exact matches under CRLF must close only exact matches.
    close_issues = mixed_issues + [{ "number" => 12, "title" => "Canary failed on ubuntu-latest" }]
    calls = run_canary_step.call(close_script, issues: close_issues, os_name: "ubuntu-latest", crlf: true)
    close_calls = calls.select { |args| args[0, 2] == %w[issue close] }
    assert(close_calls.map { |args| args[2] } == %w[11 12], "canary success step must close only exact matches #11 and #12 without CR: #{close_calls.inspect}")

    # Special jq characters in OS_NAME must match literally without jq injection.
    special_os = 'ubuntu"test\(1)'
    special_issues = [
      { "number" => 20, "title" => "Canary failed on #{special_os} (sumdb)" },
      { "number" => 21, "title" => "Canary failed on #{special_os}" }
    ]
    fail_special_calls = run_canary_step.call(fail_script, issues: special_issues, os_name: special_os, crlf: true)
    assert(fail_special_calls.select { |args| args[0, 2] == %w[issue comment] }.map { |args| args[2] } == ["21"], "canary failure step must handle special characters in OS_NAME safely: #{fail_special_calls.inspect}")
    close_special_calls = run_canary_step.call(close_script, issues: special_issues, os_name: special_os, crlf: true)
    assert(close_special_calls.select { |args| args[0, 2] == %w[issue close] }.map { |args| args[2] } == ["21"], "canary success step must handle special characters in OS_NAME safely: #{close_special_calls.inspect}")
  end
end
canary_live_steps = canary.dig("jobs", "live-feed", "steps").select { |step| step["run"].to_s.include?("./gos.sh") }
assert(!canary_live_steps.empty?, "canary must define live gos command steps")
canary_live_steps.each do |step|
  timeout = step["timeout-minutes"]
  assert(timeout.is_a?(Integer) && timeout.between?(1, 15), "canary live step #{step["name"]} must set a short timeout so issue reporting can still run")
end
assert(canary_failure_step["timeout-minutes"].is_a?(Integer), "canary issue reporter must have its own timeout")
canary_step_minutes = canary.dig("jobs", "live-feed", "steps").sum { |step| step["timeout-minutes"].to_i }
assert(canary_step_minutes < canary.dig("jobs", "live-feed", "timeout-minutes"), "canary job timeout must exceed its step timeouts combined so issue reporting can still run")

check_ci_tools_on = workflow_on(check_ci_tools)
assert(check_ci_tools_on["schedule"].is_a?(Array) && !check_ci_tools_on["schedule"].empty?, "check-ci-tools workflow must run on a weekly schedule")
assert(check_ci_tools_on.key?("workflow_dispatch"), "check-ci-tools workflow must support manual runs")
assert(check_ci_tools.dig("permissions", "contents") == "read", "check-ci-tools workflow must use read-only top-level contents permission")
assert(check_ci_tools.dig("defaults", "run", "shell") == "bash", "check-ci-tools workflow must default to bash shell")
assert(check_ci_tools.dig("concurrency", "group") == "check-ci-tools", "check-ci-tools workflow must serialize its issue upsert")
assert(check_ci_tools.dig("concurrency", "cancel-in-progress") == false, "check-ci-tools workflow must not cancel an active run")
check_ci_tools_job = check_ci_tools.fetch("jobs").fetch("check-ci-tools") { fail!("check-ci-tools workflow must define check-ci-tools job") }
assert(check_ci_tools_job.dig("permissions", "issues") == "write", "check-ci-tools job must scope issues: write to the job")
check_ci_tools_runs = check_ci_tools_job.fetch("steps").map { |step| step["run"].to_s }.join("\n")
[
  "repos/${repo}/releases/latest",
  ".github/workflows/ci.yml",
  "koalaman/shellcheck",
  "mvdan/sh",
  "rhysd/actionlint",
  '--author "app/github-actions"',
  "<!-- ci-linter-table:start -->",
  "<!-- ci-linter-table:end -->",
  "gh issue create",
  "gh issue edit",
  "gh issue close"
].each do |fragment|
  assert(check_ci_tools_runs.include?(fragment), "check-ci-tools workflow must include #{fragment}")
end
assert(!check_ci_tools_runs.include?("--search"), "check-ci-tools workflow must list issues directly instead of using --search")

ci_on = workflow_on(ci)
assert(ci_on.key?("pull_request"), "CI must run on pull_request")
assert(ci_on.dig("push", "branches")&.include?("main"), "CI must run on pushes to main")
ci_smoke_steps = steps_for(ci.fetch("jobs"), "smoke")
ci_smoke_checkout = ci_smoke_steps.find { |step| step["uses"].to_s.start_with?("actions/checkout@") }
assert(ci_smoke_checkout&.dig("with", "fetch-tags") == true, "CI smoke checkout must set fetch-tags: true so the AUR drift check sees published versions without post-checkout git fetch")
assert(ci_smoke_steps.none? { |step| step["run"].to_s.include?("git fetch") }, "CI smoke must not run a post-checkout git fetch step")
assert(ci.dig("permissions", "contents") == "read", "CI must use read-only contents permission")
assert(ci.dig("defaults", "run", "shell") == "bash", "CI must default to bash shell")

ci_pr_filters = (ci_on["pull_request"] || {}).to_h
assert(!ci_pr_filters.key?("branches") && !ci_pr_filters.key?("branches-ignore"), "CI must also qualify non-default stacked PR bases")
# Evaluate the configured concurrency expressions (not a copy of them) for
# representative events, so a config change that cancels main runs, merges
# PRs into one group, or stops superseding PR revisions fails here.
ci_concurrency = ci.fetch("concurrency") { fail!("CI must define concurrency") }
ci_group_template = ci_concurrency.fetch("group")
ci_cancel_template = ci_concurrency.fetch("cancel-in-progress")
gha_truthy = ->(value) { !(value.nil? || value == false || value == "" || value == 0) }
# GitHub compares strings case-insensitively.
gha_equal = ->(left, right) { left.is_a?(String) && right.is_a?(String) ? left.casecmp?(right) : left == right }
gha_eval = lambda do |source, context|
  tokens = source.scan(/\s*(\|\||&&|==|!=|\(|\)|'(?:[^']|'')*'|[A-Za-z_][A-Za-z0-9_.-]*)/).flatten
  assert(tokens.join.gsub(/\s+/, "") == source.gsub(/\s+/, ""), "unsupported expression in CI concurrency: #{source}")
  position = 0
  peek = -> { tokens[position] }
  take = -> { token = tokens[position]; position += 1; token }
  parse_or = nil
  parse_primary = lambda do
    token = take.call
    case token
    when "(" then value = parse_or.call; assert(take.call == ")", "unbalanced CI concurrency expression"); value
    when /\A'(.*)'\z/m then Regexp.last_match(1).gsub("''", "'")
    when "true" then true
    when "false" then false
    else
      assert(context.key?(token), "unknown CI concurrency context #{token}")
      context.fetch(token)
    end
  end
  parse_compare = lambda do
    left = parse_primary.call
    while %w[== !=].include?(peek.call)
      operator = take.call
      right = parse_primary.call
      left = operator == "==" ? gha_equal.call(left, right) : !gha_equal.call(left, right)
    end
    left
  end
  parse_and = lambda do
    left = parse_compare.call
    while peek.call == "&&"
      take.call
      right = parse_compare.call
      left = gha_truthy.call(left) ? right : left
    end
    left
  end
  parse_or = lambda do
    left = parse_and.call
    while peek.call == "||"
      take.call
      right = parse_and.call
      left = gha_truthy.call(left) ? left : right
    end
    left
  end
  value = parse_or.call
  assert(position == tokens.length, "trailing tokens in CI concurrency expression: #{source}")
  value
end
# A YAML scalar is used as-is; a lone expression keeps its type; anything
# else interpolates each expression as a string.
gha_render = lambda do |template, context|
  next template unless template.is_a?(String)

  whole = template.strip.match(/\A\$\{\{((?:(?!\}\}).)*)\}\}\z/m)
  next gha_eval.call(whole[1], context) if whole

  template.gsub(/\$\{\{(.*?)\}\}/m) { gha_eval.call(Regexp.last_match(1), context).to_s }
end
# github.workflow is the workflow name, or its file path when unnamed.
ci_name = ci.fetch("name", ".github/workflows/ci.yml")
ci_event = lambda do |event_name, ref, sha|
  { "github.workflow" => ci_name, "github.event_name" => event_name, "github.ref" => ref, "github.sha" => sha }
end
pr45_a = ci_event.call("pull_request", "refs/pull/45/merge", "a" * 40)
pr45_b = ci_event.call("pull_request", "refs/pull/45/merge", "b" * 40)
pr46 = ci_event.call("pull_request", "refs/pull/46/merge", "a" * 40)
main_a = ci_event.call("push", "refs/heads/main", "a" * 40)
main_b = ci_event.call("push", "refs/heads/main", "b" * 40)
group_of = ->(context) { gha_render.call(ci_group_template, context).to_s }
cancels = ->(context) { gha_truthy.call(gha_render.call(ci_cancel_template, context)) }
assert(group_of.call(pr45_a).include?(ci_name), "CI concurrency groups must include the workflow name")
assert(group_of.call(pr45_a) == group_of.call(pr45_b), "replacement PR commits must share a group")
assert(cancels.call(pr45_a), "CI must cancel superseded pull request runs")
assert(group_of.call(pr45_a) != group_of.call(pr46), "different PRs must remain independent")
assert(group_of.call(main_a) != group_of.call(pr45_a), "main and PR feedback must remain independent")
assert(group_of.call(main_a) != group_of.call(main_b), "each main commit must keep its own group so no merged commit loses CI")
assert(!cancels.call(main_a), "CI must never cancel runs for pushes to main")

ci_jobs = ci.fetch("jobs") { fail!("CI must define jobs") }
%w[shellcheck shfmt smoke workflow-validation actionlint aur-sync].each do |job|
  assert(ci_jobs.key?(job), "CI must define #{job} job")
end
aur_sync_runs = steps_for(ci_jobs, "aur-sync").map { |step| step["run"].to_s }.join("\n")
assert(aur_sync_runs.include?("releases/latest"), "AUR Sync must compare the AUR package with the published release, since tests/packaging.bash tolerates a pending bump")
workflow_validation_runs = ci_jobs.dig("workflow-validation", "steps").map { |step| step["run"].to_s }.join("\n")
actionlint_runs = ci_jobs.dig("actionlint", "steps").map { |step| step["run"].to_s }.join("\n")
assert(ci_jobs.dig("actionlint", "env", "ACTIONLINT_VERSION").to_s.match?(/\A\d+\.\d+\.\d+\z/), "actionlint job must pin an exact rhysd/actionlint release")
assert(ci_jobs.dig("actionlint", "env", "ACTIONLINT_SHA256").to_s.match?(/\A[0-9a-f]{64}\z/), "actionlint job must pin a SHA-256 checksum")
assert(actionlint_runs.include?('"$ACTIONLINT_SHA256"') && actionlint_runs.include?("sha256sum -c -"), "actionlint job must verify its release checksum before installing")
assert(actionlint_runs.match?(/^\s*actionlint\s*$/), "actionlint job must lint the workflows")
assert(workflow_validation_runs.include?("bash tests/workflows.bash"), "workflow-validation job must run the invariant suite")
assert(workflow_validation_runs.include?("git diff --check \"$(git hash-object -t tree /dev/null)\" HEAD"), "workflow-validation job must check every tracked file for whitespace errors and conflict markers")

shellcheck_runs = ci_jobs.dig("shellcheck", "steps").map { |step| step["run"].to_s }.join("\n")
shellcheck_run = step_named(ci_jobs.dig("shellcheck", "steps"), "Run ShellCheck")
assert(shellcheck_run && shellcheck_run["run"].to_s.lines.map(&:strip) == [
  "shellcheck gos.sh &",
  "gos_pid=$!",
  "rc=0",
  %q{printf '%s\0' install.sh completions/gos.bash scripts/*.bash scripts/*.sh tests/*.bash \\},
  '| xargs -0 -P "$(nproc)" -n 4 shellcheck -x || rc=$?',
  'wait "$gos_pid" || rc=$?',
  'exit "$rc"',
], "ShellCheck job must cover gos.sh, scripts, completions, and tests, and fail when either run fails")
assert(ci_jobs.dig("shellcheck", "env", "SHELLCHECK_VERSION").to_s.match?(/\Av\d+\.\d+\.\d+\z/), "ShellCheck job must pin an exact koalaman/shellcheck release")
assert(ci_jobs.dig("shellcheck", "env", "SHELLCHECK_SHA256").to_s.match?(/\A[0-9a-f]{64}\z/), "ShellCheck job must pin a SHA-256 checksum")
assert(shellcheck_runs.include?("koalaman/shellcheck/releases/download/${SHELLCHECK_VERSION}/shellcheck-${SHELLCHECK_VERSION}.linux.x86_64.tar.xz"), "ShellCheck job must install the pinned release binary")
assert(shellcheck_runs.include?('"$SHELLCHECK_SHA256"') && shellcheck_runs.include?("sha256sum -c -"), "ShellCheck job must verify its release checksum before installing")
assert(!shellcheck_runs.include?("apt-get install -y shellcheck"), "ShellCheck job must not depend on the runner image package")

shfmt_job = ci_jobs.fetch("shfmt") { fail!("CI must define shfmt job") }
assert(shfmt_job["runs-on"] == "ubuntu-latest", "shfmt job must run on ubuntu")
assert(shfmt_job.dig("env", "SHFMT_VERSION").to_s.match?(/\Av\d+\.\d+\.\d+\z/), "shfmt job must pin an exact mvdan/sh release")
assert(shfmt_job.dig("env", "SHFMT_SHA256").to_s.match?(/\A[0-9a-f]{64}\z/), "shfmt job must pin a SHA-256 checksum")
shfmt_runs = shfmt_job.fetch("steps").map { |step| step["run"].to_s }.join("\n")
assert(shfmt_runs.include?("mvdan/sh/releases/download/${SHFMT_VERSION}/shfmt_${SHFMT_VERSION}_linux_amd64"), "shfmt job must install pinned release binary")
assert(shfmt_runs.include?('"$SHFMT_SHA256"') && shfmt_runs.include?("sha256sum -c -"), "shfmt job must verify its release checksum before installing")
assert(shfmt_runs.include?("shfmt -d -i 2 -ci -bn ."), "shfmt job must enforce repo formatting")

matrix_os = ci_jobs.dig("smoke", "strategy", "matrix", "os") || []
%w[ubuntu-latest windows-latest].each do |os|
  assert(matrix_os.include?(os), "smoke matrix must include #{os}")
end
assert(!matrix_os.include?("macos-latest"), "smoke matrix must not consume shared macOS runners on PR/push")

smoke_runs = ci_jobs.dig("smoke", "steps").map { |step| step["run"].to_s }.join("\n")
smoke_steps = ci_jobs.dig("smoke", "steps")
bash32_cache = step_named(smoke_steps, "Cache Bash 3.2")
bash32_build = step_named(smoke_steps, "Build Bash 3.2")
assert(bash32_cache && bash32_cache["if"] == "runner.os == 'Linux'" && bash32_cache["uses"].to_s.start_with?("actions/cache@"), "smoke job must cache the compiled Bash 3.2 binary on Linux")
assert(bash32_cache.dig("with", "path") == "${{ runner.temp }}/bash32", "Bash 3.2 cache must target ${RUNNER_TEMP}/bash32")
assert(bash32_build && bash32_build["if"] == "runner.os == 'Linux' && steps.bash32-cache.outputs.cache-hit != 'true'", "smoke job must build Bash 3.2 on Linux when the cache misses")
bash32_version = bash32_build.dig("env", "BASH32_VERSION").to_s
bash32_sha256 = bash32_build.dig("env", "BASH32_SHA256").to_s
assert(bash32_version.match?(/\A3\.2\.\d+\z/), "the Bash 3.2 build must pin a 3.2 release")
assert(bash32_sha256.match?(/\A[0-9a-f]{64}\z/), "the Bash 3.2 build must pin a SHA-256 checksum")
assert(bash32_cache.dig("with", "key").to_s.include?(bash32_version) && bash32_cache.dig("with", "key").to_s.include?(bash32_sha256), "Bash 3.2 cache key must pin the Bash version and tarball SHA-256")
runner_image = step_named(smoke_steps, "Identify runner image")
assert(runner_image && runner_image["id"] == "runner-image" && smoke_steps.index(runner_image) < smoke_steps.index(bash32_cache) && runner_image["run"] == 'echo "os=${ImageOS:?}" >>"$GITHUB_OUTPUT"', "smoke job must identify the runner image before restoring Bash 3.2")
assert(["${{ steps.runner-image.outputs.os }}", "${{ hashFiles('.github/workflows/ci.yml') }}"].all? { |part| bash32_cache.dig("with", "key").to_s.include?(part) }, "Bash 3.2 cache key must change with the runner image and the build recipe")
bash32_suites = step_named(smoke_steps, "Bash 3.2 compatibility")
assert(bash32_suites && bash32_suites["if"] == "runner.os == 'Linux'", "smoke job must run the suites under Bash 3.2 on Linux")
bash32_build_run = bash32_build["run"].to_s
assert(bash32_build_run.include?('&& printf \'%s  %s\n\' "$BASH32_SHA256" "$archive" | sha256sum -c -; then break; fi'), "the Bash 3.2 build must try the next mirror when a download has the wrong checksum")
assert(bash32_build_run.include?(%q{
printf '%s  %s\n' "$BASH32_SHA256" "$archive" | sha256sum -c -
tar -xzf }), "the Bash 3.2 build must stop on a wrong checksum before unpacking")
assert([bash32_build, bash32_suites].none? { |step| step.key?("continue-on-error") }, "the Bash 3.2 steps must fail the smoke job")
# Compared whole: an added `|| true` or `exit 0` would keep every line present and prove nothing.
assert(bash32_suites["run"].to_s.lines.map(&:strip) == [
  'export PATH="${RUNNER_TEMP}/bash32:${PATH}"',
  %q{bash -c 'echo "$BASH_VERSION"; [ "${BASH_VERSINFO[0]}.${BASH_VERSINFO[1]}" = 3.2 ]'},
  "git ls-files -z '*.sh' '*.bash' | xargs -0 -n 1 bash -n --",
  'bash scripts/run-tests.bash --jobs auto --summary "${RUNNER_TEMP}/test-summary-bash32.json"',
], "the Bash 3.2 step must put the built Bash first on PATH, assert its version, then check the syntax and run every suite, with no failure ignored")
parser_dependencies = step_named(smoke_steps, "Require feed parser matrix dependencies")
assert(parser_dependencies, "smoke job must require jq and python3 for the feed parser matrix")
assert(parser_dependencies["if"] == "runner.os != 'Windows'", "feed parser dependencies must be required wherever feature tests run")
parser_dependency_run = parser_dependencies["run"].to_s
assert(parser_dependency_run.include?("command -v jq") && parser_dependency_run.include?("command -v python3"), "feed parser dependency step must fail when jq or python3 is unavailable")
install_completion_shells = smoke_steps.find { |step| step["name"] == "Install completion shells" }
assert(install_completion_shells, "smoke job must install completion shells")
assert(install_completion_shells["if"] == "runner.os == 'Linux'", "completion shell install must run on Linux")
install_completion_shells_run = install_completion_shells["run"].to_s
assert(install_completion_shells_run.include?("sudo apt-get install -y zsh fish"), "completion shell install must install zsh and fish")
assert(install_completion_shells_run.match?(/apt-get\b.*\bupdate \|\| echo .::warning/), "a failing third-party apt source must warn, not fail the smoke job")

fish_completion = smoke_steps.find { |step| step["name"] == "Fish completion syntax" }
assert(fish_completion, "smoke job must define Fish completion syntax step")
assert(fish_completion["if"] == "runner.os == 'Linux'", "Fish completion syntax must run on Linux")
assert(!fish_completion["run"].to_s.include?("skipping"), "Fish completion syntax must not be optional once fish is installed")

command_surface_sync = step_named(smoke_steps, "Command surface sync")
psscriptanalyzer = step_named(smoke_steps, "PSScriptAnalyzer")
assert(psscriptanalyzer["run"].to_s.include?("-Severity Error -ErrorAction Stop"), "PowerShell analyzer invocation failures must terminate the gate")
assert(psscriptanalyzer && psscriptanalyzer["if"] == "runner.os == 'Windows'" && psscriptanalyzer["run"].to_s.include?("Invoke-ScriptAnalyzer"), "smoke job must run PSScriptAnalyzer on Windows")
assert(command_surface_sync, "smoke job must check generated command surfaces")
assert(command_surface_sync["run"].to_s.include?("bash scripts/sync-command-surfaces.bash --check"), "command surface sync must use the orchestrator")

[
  "bash scripts/run-tests.bash",
  "bash scripts/sync-command-surfaces.bash --check",
  "git ls-files -z '*.sh' '*.bash' | xargs -0 -n 1 bash -n --",
  "./gos.sh version",
  "./gos.sh help",
  "zsh -n completions/gos.zsh",
  "fish --no-config --no-execute completions/gos.fish"
].each do |command|
  assert(smoke_runs.include?(command), "smoke job must run #{command}")
end
# The Bash syntax step derives its file list from git, so every tracked shell
# file is covered by construction; validate-local keeps the explicit list and
# the set-equality assertion above keeps the two in agreement.
bash_syntax = step_named(smoke_steps, "Bash syntax")
assert(bash_syntax, "smoke job must define Bash syntax step")
assert(bash_syntax["run"].to_s.include?("git ls-files -z '*.sh' '*.bash' | xargs -0 -n 1 bash -n --"), "smoke job Bash syntax must derive a NUL-delimited file list from git ls-files")
tracked_powershell_files.each do |path|
  assert(smoke_runs.include?(path), "smoke job PowerShell syntax must cover tracked PowerShell file #{path}")
end
assert(!smoke_runs.include?("--fail-on-partial"), "CI reports partial suites but must not fail on them: hosted runners legitimately lack some shells")
json_parser_step = step_named(smoke_steps, "Require JSON assertion parser")
assert(json_parser_step && !json_parser_step.key?("if"), "every smoke OS, including Windows, must require a JSON assertion parser")
assert(json_parser_step["run"].include?("command -v jq") && json_parser_step["run"].include?("command -v python3") && json_parser_step["run"].include?("exit 1"), "JSON assertions must fail CI prerequisites when no parser exists")
summary_upload = step_named(smoke_steps, "Upload suite observations")
assert(summary_upload && summary_upload["if"] == "always()", "suite summaries must survive failed suites")
assert(summary_upload.dig("with", "name") == "suite-observations-${{ matrix.os }}", "summary artifact names must distinguish OS jobs")
assert(summary_upload.dig("with", "path") == "${{ runner.temp }}/test-summary-*.json", "both current Bash and Bash 3.2 summaries must be retained")
assert(smoke_runs.include?('bash scripts/run-tests.bash --jobs auto --summary "${RUNNER_TEMP}/test-summary-current.json"'), "ordinary suite runs must collect comparable observations")
assert(!smoke_runs.match?(%r{bash tests/}), "smoke job must run suites through scripts/run-tests.bash, not hand-listed bash tests/ commands")
assert(smoke_runs.include?("packaging/chocolatey/tools/chocolateyInstall.ps1"), "smoke job must parse the Chocolatey PowerShell installer")
assert(smoke_runs.include?("packaging/chocolatey/tools/chocolateyUninstall.ps1"), "smoke job must parse the Chocolatey PowerShell uninstaller")
assert(smoke_runs.include?("packaging/windows/uninstall.ps1"), "smoke job must parse the Windows PowerShell uninstaller")
assert(smoke_runs.include?("tests/install-ps1.ps1"), "smoke job must parse the PowerShell installer test")
assert(smoke_runs.include?("powershell -NoProfile -ExecutionPolicy Bypass -File tests/install-ps1.ps1"), "smoke job must run the functional PowerShell installer test")

windows_package = step_named(smoke_steps, "Windows package install test")
assert(windows_package && windows_package["if"] == "runner.os == 'Windows'", "smoke job must install the built Windows package")
assert(windows_package.dig("env", "GOS_REQUIRE_CHECKSUM") == "1", "Windows package install test must fail without a checksum")
windows_package_run = windows_package["run"].to_s
["command -v python3", "bash scripts/build-windows-package.bash", "test -s", "-File install.ps1 -PackagePath", "-ExpectedSha256", "-NoPath",
 "cmp gos.sh", "cmp packaging/windows/gos.cmd", "cmp packaging/windows/uninstall.ps1", "cmp LICENSE"].each do |fragment|
  assert(windows_package_run.include?(fragment), "Windows package install test must run #{fragment}")
end

packaging_files = Dir.glob("packaging/**/*").select { |path| File.file?(path) }
packaging_text = packaging_files.map { |path| File.read(path) }.join("\n")
[
  "packaging/README.md",
  "packaging/Formula/gos.rb",
  "install.ps1",
  "scripts/build-windows-package.bash",
  "scripts/sync-command-surfaces.bash",
  "scripts/update-changelog.bash",
  "scripts/update-homebrew-tap.sh",
  "scripts/update-packaging.bash",
  "scripts/validate-local.bash",
  "packaging/windows/gos.cmd",
  "packaging/windows/uninstall.ps1",
  "tests/install-ps1.ps1",
  "tests/changelog.bash",
  "tests/lib-features.bash",
  "tests/side-by-side.bash",
  "scripts/run-tests.bash",
  "tests/packaging.bash",
  "packaging/chocolatey/gos.nuspec",
  "packaging/chocolatey/tools/chocolateyInstall.ps1",
  "packaging/chocolatey/tools/chocolateyUninstall.ps1",
  "packaging/winget/johnny4young.gos.yaml"
].each do |path|
  assert(File.file?(path), "packaging must keep #{path}")
end
assert(!packaging_text.include?("FILL_AFTER_RELEASE"), "packaging manifests must not contain placeholder checksums")
assert(!packaging_text.include?("v1.0.0"), "packaging manifests must not point at stale v1.0.0 assets")
assert(!packaging_text.include?("<version>1.0.0</version>"), "Chocolatey manifest must not keep stale 1.0.0 version")
assert(!packaging_text.include?("PackageVersion: 1.0.0"), "Winget manifest must not keep stale 1.0.0 version")
assert(packaging_text.include?("<version>#{gos_version}</version>"), "Chocolatey manifest must match GOS_VERSION")
assert(packaging_text.include?("PackageVersion: #{gos_version}"), "Winget manifest must match GOS_VERSION")
assert(packaging_text.include?("releases/download/v#{gos_version}/gos-windows.zip"), "package metadata must use the current Windows release asset")
# The Homebrew formula template legitimately pins a source tarball, so scope the
# "no source archives" rule to the Windows package-manager manifests it targets.
winget_manifest = file_text("packaging/winget/johnny4young.gos.yaml")
choco_install = file_text("packaging/chocolatey/tools/chocolateyInstall.ps1")
assert(!winget_manifest.include?("archive/refs/tags") && !choco_install.include?("archive/refs/tags"), "Windows package manifests must not point at source archives")
assert(packaging_text.include?("Get-ChocolateyUnzip"), "Chocolatey install must unpack the Windows release asset")
assert(packaging_text.include?("-ChecksumType 'sha256'"), "Chocolatey install must verify the release asset checksum")
assert(packaging_text.include?("Install-BinFile -Name 'gos'"), "Chocolatey install must expose a gos command shim")
assert(readme.include?("PowerShell"), "README must explain the PowerShell Windows install path")
assert(readme.include?("It does not install Go"), "README must say the PowerShell installer only installs gos")
assert(readme.include?("To update `gos`, run the same PowerShell installer again"), "README must document how to update gos on Windows")
assert(readme.include?("Windows Package Managers"), "README must explain Windows package-manager status")
assert(readme.include?("SECURITY.md"), "README must link to SECURITY.md")
assert(!readme.include?("winget install johnny4young.gos"), "README must not advertise unpublished Winget install command")
assert(!readme.include?("choco install gos"), "README must not advertise unpublished Chocolatey install command")

public_commands.each do |command|
  assert(readme.include?("gos #{command}"), "README must document gos #{command}")
  assert(bash_completion.include?(command), "Bash completion must include #{command}")
  assert(zsh_completion.include?(command), "Zsh completion must include #{command}")
  assert(fish_completion_file.include?(command), "Fish completion must include #{command}")
end
assert(readme.include?("gos completions bash"), "README must document embedded completion setup")
assert(readme.include?("Homebrew installs completion files automatically"), "README must not claim curl bash installs completions automatically")
assert(!readme.include?("curl | bash` or Homebrew, completions may already be set up"), "README must not claim curl bash installs completions automatically")
assert(!readme.include?("go1.24.1\ngo1.24.0"), "README gos list example must not show newest-first ordering")
assert(readme.include?("--json"), "README must document --json")
assert(bash_completion.include?("--json"), "Bash completion must include --json")
assert(zsh_completion.include?("--json"), "Zsh completion must include --json")
assert(fish_completion_file.include?("-l json"), "Fish completion must include --json")
assert(readme.include?("gos status --json"), "README must document status JSON")
assert(readme.include?("GOS_FEED_TTL"), "README must document feed cache TTL")
assert(readme.include?("gos doctor --fix"), "README must document doctor --fix")
assert(readme.include?("gos env --auto"), "README must document env --auto")
assert(readme.include?("gos env --direnv"), "README must document env --direnv")
assert(readme.include?(".gos-lock"), "README must mention the concurrent-operation guard")
assert(bash_completion.include?("__versions --remote-cached"), "Bash completion must use cached dynamic versions")
assert(zsh_completion.include?("__versions --remote-cached"), "Zsh completion must use cached dynamic versions")
assert(fish_completion_file.include?("__versions --remote-cached"), "Fish completion must use cached dynamic versions")
assert(bash_completion.include?("install | platforms)") && bash_completion.include?("run | each)"), "Bash completion must complete install/platforms and run/each versions")
assert(zsh_completion.include?("install)") && zsh_completion.include?("run | each)"), "Zsh completion must complete install and run/each versions")
assert(fish_completion_file.include?("__gos_using_command install platforms") && fish_completion_file.include?("__gos_using_command run each; and __gos_wants_version"), "Fish completion must complete install/platforms and run/each versions")
assert(fish_completion_file.include?("function __gos_needs_command"), "Fish completion must keep offering commands after a leading --json")
assert(bash_completion.include?("--fix"), "Bash completion must include doctor --fix")
assert(zsh_completion.include?("--fix"), "Zsh completion must include doctor --fix")
assert(fish_completion_file.include?("-l fix"), "Fish completion must include doctor --fix")
assert(bash_completion.include?("--auto"), "Bash completion must include env --auto")
assert(zsh_completion.include?("--auto"), "Zsh completion must include env --auto")
assert(fish_completion_file.include?("-l auto"), "Fish completion must include env --auto")
assert(bash_completion.include?("--direnv"), "Bash completion must include env --direnv")
assert(zsh_completion.include?("--direnv"), "Zsh completion must include env --direnv")
assert(fish_completion_file.include?("-l direnv"), "Fish completion must include env --direnv")

assert(contributing.include?("_gos_command_manifest"), "CONTRIBUTING must point command changes at the manifest")
assert(contributing.include?("scripts/sync-command-surfaces.bash --write"), "CONTRIBUTING must document command surface sync writes")
assert(contributing.include?("scripts/sync-command-surfaces.bash --check"), "CONTRIBUTING must document command surface sync checks")

assert(contributing.include?("scripts/validate-local.bash"), "CONTRIBUTING validation must use the local validation orchestrator")
assert(contributing.include?("workflow YAML parse"), "CONTRIBUTING must document workflow YAML validation")
assert(contributing.include?("Ruby is required for the workflow YAML parse checks"), "CONTRIBUTING must document required Ruby dependency")
assert(contributing.include?("scripts/validate-local.bash --required-only"), "CONTRIBUTING must document required-only validation mode")
assert(contributing.include?("docs/ARCHITECTURE.md"), "CONTRIBUTING must point contributors at docs/ARCHITECTURE.md")
architecture = file_text("docs/ARCHITECTURE.md")
assert(!architecture.empty?, "repository must include docs/ARCHITECTURE.md")
["_gos_command_manifest", "GOS_ACTIVATION_BACKUP", ".gos-rollback", "bash 3.2", "sync-command-surfaces.bash"].each do |fragment|
  assert(architecture.include?(fragment), "docs/ARCHITECTURE.md must mention #{fragment}")
end
assert(contributing.include?("`./gos.sh version`") && contributing.include?("`./gos.sh help`") && contributing.include?("CLI smoke checks"), "CONTRIBUTING must document local CLI smoke checks")
assert(contributing.include?("optional") && contributing.include?("ShellCheck/shfmt/zsh/Fish/PowerShell checks"), "CONTRIBUTING must explain optional local validation tools")
[["CONTRIBUTING.md", contributing], ["docs/ARCHITECTURE.md", architecture]].each do |name, text|
  flat = text.gsub(/\s+/, " ")
  ["suites under `/bin/bash` on macOS", "suites under `/bin/bash` there", "native macOS Bash 3.2 observations"].each do |stale|
    assert(!flat.include?(stale), "#{name} must not claim that CI runs the suites on macOS")
  end
  assert(flat.include?("`Bash 3.2 compatibility`"), "#{name} must name the Linux Bash 3.2 CI step")
end

[
  "pwsh",
  "powershell",
  "install.ps1",
  "packaging/chocolatey/tools/chocolateyInstall.ps1",
  "packaging/chocolatey/tools/chocolateyUninstall.ps1",
  "packaging/windows/uninstall.ps1",
  "tests/install-ps1.ps1",
  "foreach ($file in $args)",
  '"${powershell_files[@]}"',
  "run_quiet ./gos.sh help",
  "require_tool ruby",
  "missing required tool: %s (%s)",
  "--required-only",
  "optional checks disabled",
  'Dir[".github/workflows/*.{yml,yaml}"]',
  'abort "no GitHub Actions workflows found"',
  "workflows.each { |path| YAML.load_file(path) }"
].each do |fragment|
  assert(validate_local.include?(fragment), "validate-local must include #{fragment}")
end

[
  "scripts/validate-local.bash",
  "scripts/validate-local.bash --required-only",
  "optional local-tool skips noted",
  "shellcheck gos.sh install.sh completions/gos.bash scripts/*.bash scripts/*.sh tests/*.bash",
  "scripts/sync-command-surfaces.bash --check",
  "bash tests/completions.bash",
  "bash tests/workflows.bash"
].each do |command|
  assert(pr_template.include?(command), "PR template validation must include #{command}")
end

[
  "workflow_dispatch",
  "TAP_DEPLOY_KEY",
  "CHANGELOG.md",
  "## [Unreleased]",
  "README.md",
  "gos.sh",
  "install.sh",
  "install.ps1",
  "gos-windows.zip",
  "checksums.txt",
  "RELEASE_APP_CLIENT_ID",
  "RELEASE_APP_PRIVATE_KEY",
  "Homebrew",
  "PowerShell",
  "Chocolatey",
  "Winget",
  "bash tests/packaging.bash",
  "bash tests/completions.bash",
  "bash tests/homebrew-tap.bash",
  "bash tests/changelog.bash",
  "bash tests/workflows.bash",
  "scripts/validate-local.bash",
  "scripts/sync-command-surfaces.bash --check",
  "shfmt -d -i 2 -ci -bn .",
  "git diff --check",
  "scripts/update-changelog.bash",
  "scripts/update-packaging.bash",
  "scripts/update-aur.bash",
  "Dir[\".github/workflows/*.{yml,yaml}\"]"
].each do |fragment|
  assert(releasing.include?(fragment), "RELEASING.md must mention #{fragment}")
end
assert(releasing.include?("Start with the full orchestrator"), "RELEASING.md must explain full local validation orchestration")
assert(releasing.include?("release-candidate evidence explicit for CI/release parity"), "RELEASING.md must explain expanded release validation commands")
assert(releasing.include?("scripts/validate-local.bash --required-only") && releasing.include?("only for non-release local") && releasing.include?("triage, and note any optional local-tool skips"), "RELEASING.md must keep required-only out of release-candidate validation")
assert(releasing.include?("```bash\nscripts/validate-local.bash"), "RELEASING.md validation must start with local validation orchestrator")
assert(releasing.include?("fallback git commit subjects"), "RELEASING.md must explain fallback changelog generation")
assert(releasing.include?("tests/changelog.bash` fails a post-tag branch"), "RELEASING.md must explain the curated Unreleased guard")
assert(!releasing.include?("Curated bullets under `Unreleased` are optional"), "RELEASING.md must not describe curated release notes as optional")
assert(releasing.include?("SECURITY.md"), "RELEASING.md must include security-release checks")
assert(releasing.include?("no public Chocolatey or Winget install commands"), "RELEASING.md must keep package-manager commands gated")
assert(releasing.include?("`[Unreleased]` compare link"), "RELEASING.md must include changelog compare-link checks")

[
  "Supported Versions",
  "Reporting a Vulnerability",
  "GitHub Security Advisories",
  "Do not open public issues",
  "Security Scope",
  "Trust Model",
  "latest published `gos` version",
  "go.dev/dl",
  "include=all",
  "GOS_REQUIRE_CHECKSUM=1",
  "transactional",
  "install.sh",
  "install.ps1",
  "gos-windows.zip",
  "checksums.txt",
  "artifact attestations",
  "Raw `main` installer URLs"
].each do |fragment|
  assert(security.include?(fragment), "SECURITY.md must mention #{fragment}")
end

# Every helper that builds a path under GOS_CACHE_DIR must have a
# counterpart in cmd_prune. Without this, adding a new kind of cache file
# leaves it leaking forever — exactly how the discovery feed cache grew
# unreclaimed until v1.8.1.
gos_sh = file_text("gos.sh")
cmd_prune_body = gos_sh[/^cmd_prune\(\) \{.*?^\}/m]
assert(!cmd_prune_body.nil?, "could not locate cmd_prune in gos.sh")

cache_path_producers = gos_sh.scan(/^(_gos_\w+)\(\) \{/).flatten.select do |fn|
  body = gos_sh[/^#{Regexp.escape(fn)}\(\) \{.*?^\}/m]
  body && body =~ /printf\s+'[^']*%s[^']*'\s+"\$GOS_CACHE_DIR"/
end
assert(!cache_path_producers.empty?, "found no GOS_CACHE_DIR path helpers to check (regex drift?)")

# How cmd_prune reclaims each producer's files: the archive helper is globbed,
# the feed helper is called by name.
prune_coverage = {
  "_gos_cache_path" => cmd_prune_body.include?("/go*.tar.gz") && cmd_prune_body.include?("/go*.zip"),
  "_gos_feed_cache_path" => cmd_prune_body.include?("_gos_feed_cache_path"),
}
cache_path_producers.each do |fn|
  assert(prune_coverage.key?(fn),
    "cache-path helper #{fn} has no cmd_prune cleanup mapping: add it to cmd_prune and to this invariant")
  assert(prune_coverage[fn],
    "cmd_prune no longer reclaims the files produced by #{fn}")
end

# Errors should tell the user what to do next, not guess. The old
# archive-download failure blamed "Version may not exist" even on a network
# outage; keep that vague phrasing from creeping back.
# Usage lines in argument errors come from the manifest (_gos_usage); a literal
# is only allowed for the hidden __ commands that the manifest does not list.
gos_sh.each_line do |line|
  next unless line =~ /echo "Usage: gos ([^ "]+)/
  assert(Regexp.last_match(1).start_with?("__"), "gos.sh must print usage through _gos_usage instead of a literal for #{Regexp.last_match(1)}")
end

# The section map at the top of gos.sh must list exactly the section headers
# that exist, in order, so it stays a usable index.
map_sections = gos_sh.scan(/^#   (Helpers|Go downloads feed|Commands|Entrypoint) /).flatten
real_sections = gos_sh.scan(/^# [^A-Za-z\s]+ ([A-Za-z ]+?) [^A-Za-z\s]+$/).flatten.map(&:strip)
assert(map_sections == real_sections, "gos.sh section map #{map_sections.inspect} must match the section headers #{real_sections.inspect}")

# Every user-facing variable gos.sh reads must be in the environment manifest
# (gos __env), which generates the README table and the man page ENVIRONMENT
# section. Internal state variables are recognised by prefix.
env_manifest = `bash gos.sh __env`.lines.map { |line| line.split("|").first }
assert($?.success? && !env_manifest.empty?, "gos __env must print the environment manifest")
internal_prefixes = %w[GOS_AUTO_PWD GOS_AUTO_MANIFEST GOS_AUTO_INSTALLED GOS_AUTO_STATE GOS_AUTO_BIN GOS_AUTO_HINTED GOS_DIRENV_DIR GOS_DIRENV_BIN GOS_DOCTOR_ GOS_EXIT_ GOS_FEED_JSON_ GOS_FEED_PARSER GOS_LAST_ERROR GOS_OUTPUT_JSON GOS_PS_ GOS_SUDO_TARGET GOS_ACTIVATION_BACKUP GOS_REPLACEMENT_ GOS_COMPLETED_PARTIAL GOS_TMP_DIR GOS_LOCK_DIR GOS_RELEASE_REPO GOS_RELEASE_BASE_URL GOS_RELEASE_SIGNER_WORKFLOW GOS_VERSION GOS_JSON_COMMANDS GOS_PROGRESS_FD GOS_VERSIONS_MODE_EXAMPLE GOS_TEST_]
gos_sh.scan(/\$\{(GOS_[A-Z0-9_]+|NO_COLOR|TERM|XDG_[A-Z0-9_]+|GOTOOLCHAIN|GOWORK)[:}-]/).flatten.uniq.each do |name|
  next if internal_prefixes.any? { |prefix| prefix.end_with?("_") ? name.start_with?(prefix) : name == prefix }
  assert(env_manifest.include?(name), "gos.sh reads #{name} but _gos_env_manifest does not document it")
end
%w[GOS_BIN_DIR GOS_HOME GOS_WINDOWS_PACKAGE_PATH GOS_WINDOWS_PACKAGE_SHA256].each do |name|
  assert(env_manifest.include?(name), "installer variable #{name} must be in _gos_env_manifest")
end
assert(readme.include?("<!-- gos-env:begin -->"), "README configuration table must be generated from gos __env")
assert(readme.include?("## Troubleshooting"), "README must keep a Troubleshooting section")
assert(readme.include?("gos prune --rollback   # remove known cached archives"), "README uninstall must cover what gos managed, not only the command")
assert(security.include?("gh attestation verify gos.sh --repo johnny4young/gos --signer-workflow johnny4young/gos/.github/workflows/release.yml"), "SECURITY.md must show how to verify the release attestations with --signer-workflow")

# The signer workflow pinned in gos.sh must stay the workflow that attests the release.
signer_wf = gos_sh[%r{^GOS_RELEASE_SIGNER_WORKFLOW="\$\{GOS_RELEASE_REPO\}/([^"]+)"$}, 1]
assert(signer_wf, "gos.sh must define GOS_RELEASE_SIGNER_WORKFLOW under ${GOS_RELEASE_REPO}/")
signer_steps = workflows.fetch(signer_wf, {}).fetch("jobs", {}).values.flat_map { |job| job["steps"] || [] }
assert(signer_steps.any? { |step| step["uses"].to_s.start_with?("actions/attest@") },
  "GOS_RELEASE_SIGNER_WORKFLOW (#{signer_wf}) must be a workflow that attests the release with actions/attest")

# The installers run before gos.sh is trusted, so each pins the same signer itself.
installer_sh = file_text("install.sh")
installer_ps1 = file_text("install.ps1")
%w[GOS_RELEASE_REPO GOS_RELEASE_SIGNER_WORKFLOW].each do |name|
  line = gos_sh[/^#{name}=.*$/]
  assert(line && installer_sh.lines.map(&:chomp).include?(line), "install.sh must assign #{name} like gos.sh")
end
release_repo = gos_sh[/^GOS_RELEASE_REPO="([^"]+)"$/, 1]
assert(installer_ps1.include?("$GosRepo = '#{release_repo}'\n"), "install.ps1 must pin the gos.sh release repository")
assert(installer_ps1.include?("$GosSignerWorkflow = \"$GosRepo/#{signer_wf}\"\n"), "install.ps1 must pin the gos.sh signer workflow")

# install.ps1 must classify gh errors exactly as gos.sh does.
verifier = gos_sh[/^_gos_verify_release_attestation\(\) \{.*?^\}/m]
failed_branch, unavailable_branch = verifier[/case "\$gh_diag" in\n(.*?)\n    \*\)/m, 1].split(";;", 3)
markers = ->(branch) { branch.scan(/\*(?:"([^"]*)"|'([^']*)')(?=\*)/).map(&:compact).flatten }
server_error = 'http 5"[0-9][0-9]'
assert(unavailable_branch.include?(server_error), "the gos.sh classifier must treat HTTP 5xx as unavailable")
{ "failedMarkers" => markers.call(failed_branch),
  "unavailableMarkers" => markers.call(unavailable_branch.sub("*\"#{server_error}*", "")) }.each do |list, expected|
  actual = installer_ps1[/\$#{list} = @\((.*?)\)$/m, 1].to_s.scan(/'([^']*)'/).flatten
  assert(!expected.empty? && actual.sort == expected.sort, "install.ps1 $#{list} differs from gos.sh: #{(actual - expected) + (expected - actual)}")
end
assert(installer_ps1.include?("-match 'http 5[0-9]{2}'"), "install.ps1 must treat HTTP 5xx as unavailable")

verify_flags = "--repo #{release_repo} --signer-workflow #{release_repo}/#{signer_wf} --deny-self-hosted-runners"
%w[install.sh install.ps1].each do |asset|
  assert(readme.include?("gh attestation verify #{asset} #{verify_flags}"), "README must show how to verify #{asset} before running it")
  assert(security.include?("gh attestation verify #{asset} #{verify_flags}"), "SECURITY.md must show how to verify #{asset}")
end
assert(readme.include?("if ($? -and $LASTEXITCODE -eq 0) { Get-Content -Raw .\\install.ps1 | iex }"),
  "README must run install.ps1 only after gh ran and verified it")

assert(!gos_sh.include?("may not exist"),
  "download errors must give a next step (retry / gos list), not guess 'may not exist'")

puts "ok - workflow YAML and invariants"
# The GitHub Action (uses: johnny4young/gos@v1) is a composite action in this
# repository: it runs the tagged gos.sh itself. Keep it pinned, bash-only,
# injection-safe, documented, and exercised by CI on every OS.
action = YAML.load_file("action.yml")
assert(action.dig("runs", "using") == "composite", "action.yml must be a composite action")
action_steps = action.dig("runs", "steps") || []
assert(!action_steps.empty?, "action.yml must define steps")
action_steps.each do |step|
  label = step["name"] || step["id"] || step["uses"]
  assert(step["uses"] || step["shell"] == "bash", "action.yml step #{label} must run under bash")
  assert(!step["run"].to_s.include?("${{"), "action.yml step #{label} must pass expressions through env:, not into run:")
  next unless step["uses"]
  assert(step["uses"].match?(/\A[^@\s]+@[0-9a-f]{40}\z/), "action.yml must pin #{step['uses']} to a full commit SHA")
end
install_step = action_steps.find { |step| step["id"] == "install" }
assert(install_step && install_step["run"].include?('gos="${GITHUB_ACTION_PATH}/gos.sh"') && install_step["run"].include?('bash "$gos" install "$GOS_VERSION_TO_INSTALL"'), "action.yml must install through the tagged gos.sh")
go_env_step = action_steps.find { |step| step["id"] == "go-env" }
assert(go_env_step && !go_env_step.key?("if"), "action.yml must run go-env unconditionally after installation")
assert(action_steps.none? { |step| step["id"] == "go-cache-paths" }, "action.yml must reuse go-env outputs instead of duplicating cache path resolution")
cache_go_step = action_steps.find { |step| step["name"] == "Restore Go build and module caches" }
assert(cache_go_step && cache_go_step.dig("with", "path").to_s.include?("steps.go-env.outputs.go-mod-cache") && cache_go_step.dig("with", "path").to_s.include?("steps.go-env.outputs.go-cache"), "action.yml cache-go step must reuse steps.go-env outputs")
assert(cache_go_step["if"].to_s.include?("inputs.cache-go == 'true'") && go_env_step.dig("env", "INPUT_CACHE_GO") == "${{ inputs.cache-go == 'true' }}", "action.yml go-env must fail on missing cache paths only when cache-go is true")
%w[go-version go-root cache-hit go-path go-mod-cache go-cache go-env-version go-toolchain sumdb-signature].each do |name|
  assert(action.fetch("outputs").key?(name), "action.yml must declare the #{name} output")
end
assert(action.dig("inputs", "verify-sumdb", "default") == "false", "action.yml verify-sumdb must default to false")
assert(action.dig("inputs", "require-sumdb-signature", "default") == "false", "action.yml require-sumdb-signature must default to false")
assert(action.dig("outputs", "sumdb-signature", "value") == "${{ steps.install.outputs.sumdb-signature }}", "action.yml must expose the sumdb-signature output from install")
verify_step = action_steps.find { |step| step["id"] == "verify" }
assert(verify_step, "action.yml verify step must declare id: verify")
assert(verify_step["if"].to_s.include?("inputs.verify == 'true'") && verify_step["if"].to_s.include?("steps.install.outputs.installation-verified != 'true'"), "action.yml verify step must skip when install already ran full verify")
assert(verify_step.dig("env", "INSTALL_SUMDB_RAN") == "${{ steps.install.outputs.sumdb-ran }}", "action.yml verify step must receive INSTALL_SUMDB_RAN from install")
assert(verify_step["run"].to_s.include?("unset GOS_VERIFY GOS_REQUIRE_SUMDB_SIGNATURE"), "action.yml verify step must unset both GOS_VERIFY and GOS_REQUIRE_SUMDB_SIGNATURE when sumdb already ran")
support_step = action_steps.find { |step| step["id"] == "support" }
assert(support_step && support_step["run"].include?("check --json") && support_step["run"].include?("INPUT_FAIL_ON_UNSUPPORTED"), "action.yml must check Go support status and honor fail-on-unsupported")
assert(action.dig("inputs", "fail-on-unsupported", "default") == "false", "action.yml fail-on-unsupported must default to false")
assert(action.dig("inputs", "latest-patch", "default") == "false", "action.yml latest-patch must default to false")
assert(action.dig("outputs", "supported", "value") == "${{ steps.support.outputs.supported }}", "action.yml must expose the supported output")
assert(action.dig("outputs", "patch-behind", "value") == "${{ steps.support.outputs.patch-behind }}", "action.yml must expose the patch-behind output")
action_inputs = action.fetch("inputs").keys
action_inputs.each do |name|
  assert(readme.include?("`#{name}`"), "README must document the action input #{name}")
end
action.fetch("outputs").each_key do |name|
  assert(readme.include?("`#{name}`"), "README must document the action output #{name}")
end
assert(readme.include?("uses: johnny4young/gos@v1"), "README must show the action usage")
ci_action_job = ci_jobs.fetch("action") { fail!("ci.yml must exercise the action") }
assert(ci_action_job.dig("strategy", "matrix", "os") == ci_jobs.fetch("smoke").dig("strategy", "matrix", "os"), "the action job must run on the same OS matrix as the smoke job")
assert(ci_action_job.dig("strategy", "fail-fast") == false, "the action job must not fail fast")
assert((ci_action_job["steps"] || []).any? { |step| step["uses"] == "./" && step.dig("with", "verify") == "true" && step.dig("with", "verify-sumdb") == "true" }, "the action job must use the local action with verify and verify-sumdb enabled")
assert((ci_action_job["steps"] || []).any? { |step| step["uses"] == "./" && step.dig("with", "install-dir").to_s.include?("runner.temp") }, "action CI must exercise a custom native runner path")
ci_action_env = (ci_action_job["steps"] || []).flat_map { |step| (step["env"] || {}).values.map(&:to_s) }.join("\n")
%w[go-path go-mod-cache go-cache go-env-version go-toolchain sumdb-signature].each do |name|
  assert(ci_action_env.include?("steps.setup.outputs.#{name}"), "action CI must verify the #{name} output")
end
ci_noop_step = (ci_action_job["steps"] || []).find { |step| step["id"] == "setup-noop" }
assert(ci_noop_step && ci_noop_step["uses"] == "./" && ci_noop_step.dig("with", "verify-sumdb") == "true", "action CI must exercise the already-installed no-op sumdb re-run")
assert(ci_action_env.include?("steps.setup-noop.outputs.sumdb-signature"), "action CI must verify the no-op re-run sumdb-signature output")
%w[pwsh cmd].each do |shell|
  assert((ci_action_job["steps"] || []).any? { |step| step["shell"] == shell && step["run"].to_s.include?("gos version") }, "Windows action CI must exercise gos from #{shell}")
end
major_tag_step = release_jobs.fetch("release").fetch("steps").find { |step| step["name"] == "Move the major version tag" }
assert(major_tag_step, "release job must move the major version tag for uses: johnny4young/gos@v1")
assert(major_tag_step["if"].to_s.include?("is_prerelease != 'true'"), "the major tag must only follow stable releases")
assert(major_tag_step["run"].include?('git tag -f "$major" "$GITHUB_SHA"'), "the major tag must point at the validated release commit")
assert(major_tag_step.dig("env", "GH_TOKEN") == "${{ secrets.GITHUB_TOKEN }}", "the major tag step must give gh the job token")
assert(
  major_tag_step["run"].lines.map(&:strip).include?(%q(git -c credential.helper= -c credential.helper='!gh auth git-credential' push -f origin "refs/tags/${major}")),
  "the major tag push must take its credential from gh, since the checkout persists none"
)

# Shared Windows PowerShell helpers duplicated between install.ps1 and
# packaging/windows/uninstall.ps1 must stay identical so receipt/registry logic never drifts.
install_ps1 = file_text("install.ps1")
uninstall_ps1 = file_text("packaging/windows/uninstall.ps1")
%w[Send-EnvironmentChange Open-UserEnvironmentKey Get-GosOwnedFiles].each do |fn|
  pattern = /^function #{Regexp.escape(fn)} \{.*?^\}/m
  in_install = install_ps1[pattern]
  in_uninstall = uninstall_ps1[pattern]
  assert(!in_install.nil?, "install.ps1 missing PowerShell helper #{fn}")
  assert(!in_uninstall.nil?, "packaging/windows/uninstall.ps1 missing PowerShell helper #{fn}")
  norm_install = in_install.gsub(/'Gos(Installer|Uninstaller)'/, "'GosNamespace'")
  norm_uninstall = in_uninstall.gsub(/'Gos(Installer|Uninstaller)'/, "'GosNamespace'")
  assert(norm_install == norm_uninstall, "PowerShell helper #{fn} drifted between install.ps1 and packaging/windows/uninstall.ps1")
end
RUBY

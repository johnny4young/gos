# Contributing to gos

Thanks for helping improve `gos`. This project is a small Bash-based Go
toolchain installer, so the highest-value contributions are reliable fixes,
clear reproductions, safer install behavior, and docs that prevent users from
copying unsafe commands.

## Ways to Help

- Report install, rollback, checksum, PATH, or platform detection bugs.
- Improve macOS, Linux, Windows, Git Bash, WSL, Zsh, Fish, and PowerShell
  compatibility.
- Add focused tests for installer transactions, checksums, packaging, and
  release workflow behavior.
- Improve docs for first-time users and package manager installs.
- Pick issues labeled `good first issue` or `help wanted`.

## Before Opening an Issue

Run:

```bash
gos doctor
gos version
go version
```

For install bugs, include:

- OS and architecture (`uname -s`, `uname -m`, or Windows version)
- shell (`bash --version`, Git Bash, WSL, PowerShell, etc.)
- install method (`curl | bash`, Homebrew, PowerShell, git clone)
- `GOS_HOME`, `GOS_INSTALL_DIR`, `GOS_CACHE_DIR`, and relevant PATH entries if customized
- exact command, expected behavior, and observed output
- whether `GOS_REQUIRE_CHECKSUM` or `GOS_ALLOW_UNVERIFIED` was set

Do not paste secrets, private paths, or sensitive vulnerability details into a
public issue. Use the process in [SECURITY.md](SECURITY.md) for security
reports.

## Development Setup

Clone the repo and run the script from the checkout:

```bash
git clone https://github.com/johnny4young/gos.git
cd gos
./gos.sh version
./gos.sh help
```

Most tests use fake commands in a temporary PATH and do not touch your real Go
installation.

## Command and Completion Surfaces

Public commands are listed in one place: `_gos_command_manifest` in `gos.sh`.
When you add, rename, remove, or reword a command, update that manifest first
and then regenerate the derived surfaces:

```bash
scripts/sync-command-surfaces.bash --write
```

That command keeps the README Usage table, Bash fallback completions, Fish and
Zsh command descriptions, and embedded completion blocks in sync. Before you
commit, verify the generated files are current:

```bash
scripts/sync-command-surfaces.bash --check
bash tests/completions.bash
```

## Validation

Run the focused checks for your change:

```bash
bash -n gos.sh install.sh
bash tests/install-transaction.bash
bash tests/checksum.bash
scripts/run-tests.bash            # every suite, in parallel; add a suite by adding a file
bash tests/detection.bash
```

Before opening a pull request, run the broader local suite when possible:

```bash
scripts/validate-local.bash
```

The local validation script runs command-surface checks, workflow YAML parse
checks, Bash syntax checks, the repository Bash test suite, `./gos.sh version`
and `./gos.sh help` CLI smoke checks, `git diff --check`, and optional
ShellCheck/shfmt/zsh/Fish/PowerShell checks when those tools are installed.
Ruby is required for the workflow YAML parse checks. Use
`scripts/validate-local.bash --required-only` when you need only the required
gates without optional local tooling.
Use `scripts/validate-local.bash --strict` before opening a pull request when
you want CI parity: it fails instead of skipping when one of those optional
tools is missing locally, because CI treats every one of them as required.

Read [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) first: it maps `gos.sh`,
explains the install transaction and the command manifest, and lists the
portability rules below in full.

gos targets bash 3.2 (the stock `/bin/bash` on macOS), so avoid bash 4+
constructs such as `mapfile`, `declare -A`, `${var^^}`, and unguarded
`"${array[@]}"` on possibly-empty arrays under `set -u` (use
`${array[@]:+"${array[@]}"}`).

The Ubuntu smoke job enforces that floor: its `Bash 3.2 compatibility` step
runs every suite with Bash 3.2 built from source. It does not cover Apple's
Bash build or BSD `sed`, `tar` and `mktemp`, so on a Mac run
`PATH="/bin:$PATH" scripts/validate-local.bash` before a release. The prefix
picks `/bin/bash` over a Homebrew Bash; the BSD tools come from `/usr/bin`
unless GNU `gnubin` directories precede it.

## Optional suite observations

Use `scripts/run-tests.bash --jobs 2 --summary /tmp/gos-suite-summary.json` to
record per-suite whole-second durations, pass/partial/fail/OS-skip status, exit status,
host/target OS, Bash version and source HEAD/dirty state. It adds no runtime
dependency and does not change test criteria or the portable wave scheduler.
The summary is written atomically even when a child fails; missing/corrupt
status, duration or log evidence fails closed. Exported sources have a null HEAD.
CI retains separate current-Bash and Bash 3.2 observations from Linux.
Compare unchanged source/fixtures and matching runner/interpreter classes before
proposing scheduling changes; these coarse measurements are not a claimed saving.

A suite with a skipped assertion is reported as `partial`, separately from
fully passed suites and file-level OS skips. The optional summary includes
`skippedAssertions`; a nonzero child exit remains `failed`. Local runs may omit
optional parsers, while every CI OS claiming JSON helper assertions requires
`jq` or `python3`; full schema validation still requires Python on its existing
non-Windows lanes. The Windows-excluded schema suite stays excluded. Product
execution still does not require either parser.

Every environment-dependent skip in a suite (missing fish/zsh/pwsh/`script`,
no PTY harness, no real symlinks, mode bits not enforced, no reachable tag,
running as root for the protected-parent install cases) goes through
`skip_assertion` from `tests/lib.bash`, never a bare `ok -` line. The runner
names partial suites at the end of every run and in the GitHub job summary.
Pass `--fail-on-partial` to make partial coverage fail the run; CI does not,
because hosted runners legitimately lack some shells.

## Pull Request Guidelines

- Keep changes focused and explain the user-visible behavior.
- Add or update tests for installer, rollback, checksum, or release behavior.
- Update README, SECURITY, RELEASING, packaging docs, or changelog text when the
  behavior users rely on changes.
- Avoid live installs in tests unless they are explicitly isolated.
- Preserve the release-asset install path as the trusted default; raw `main`
  URLs are for development testing only.

CI cancels superseded runs of the same pull request. Separate PRs remain
independent, including stacked PRs targeting non-default branches. Pushes to
main use one group per commit and are never cancelled, so every merged commit
keeps a complete result. This does not change the serialized, non-cancelling
live canary or release lane.

## Community Standards

Participation in this project is covered by the
[Code of Conduct](CODE_OF_CONDUCT.md).

# Working on gos

Read [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) before changing `gos.sh`: it maps the file, the install transaction and the output contracts. [CONTRIBUTING.md](CONTRIBUTING.md) covers setup and pull requests; [RELEASING.md](RELEASING.md) covers releases.

## Checks

While iterating, run the suite for what you changed, for example:

```bash
bash tests/detection.bash
```

Before a pull request:

```bash
scripts/validate-local.bash
```

It skips ShellCheck, shfmt, zsh, Fish or PowerShell when they are not installed; `--strict` fails instead. After changing a workflow, run `actionlint` too: CI does, this script does not.

## Constraints

- `gos.sh` stays one Bash script with no dependencies to install, because people pipe it to `bash` and should be able to read it first. `jq` and `python3` are optional: every feed path needs its fallback.
- Bash 3.2 is the floor, because macOS ships it and CI runs the suites with it. No `mapfile`, `declare -A`, `${var^^}` or `local -n`; expand a possibly empty array as `${arr[@]:+"${arr[@]}"}`. Also avoid GNU-only flags such as `sed -i`, `sort -V` and `readlink -f`.
- Never compare unbounded numbers from manifests or environment variables with shell `[ -gt ]`/`[ -eq ]` (use `_gos_decimal_is_greater` or normalized string comparison), and strip and test CRLF (`\r`) on every path that reads `jq` or `python3` output.
- Commands and `GOS_*` variables are declared in `_gos_command_manifest` and `_gos_env_manifest`. Help, the README tables, the man page and the completions are generated from them: edit the manifest, then run `scripts/sync-command-surfaces.bash --write`. Per-command flags in the three completion files are written by hand.
- Agent usage steps live only in `skills/gos/SKILL.md`; the README links to it.
- stdout is data and stderr is diagnostics. JSON fields are only ever added, and `docs/schema/` describes them.
- Tests use fake commands on a temporary `PATH`; they never install a real Go or reach go.dev. A new `tests/*.bash` file is picked up by itself. Skip through `skip_assertion` in `tests/lib.bash`, so the runner reports the suite as partial.
- The release workflow writes the version in `gos.sh` and the package metadata. Don't edit versions or checksums by hand.
- Add a bullet under `## [Unreleased]` in `CHANGELOG.md` for a change users can see.

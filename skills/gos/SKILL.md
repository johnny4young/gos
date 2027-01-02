---
name: gos
description: Inspect, run and switch Go versions with the gos CLI. Use when a task depends on which Go version is active or required (go.mod, go.work, .go-version, .tool-versions), when a command must run under another Go version or several, or when a gos command fails.
---

# gos

Check `command -v gos` first. If it is missing, tell the user and point to
<https://github.com/johnny4young/gos#installation>; do not install it without being asked.
The installed gos may be older than this file: `gos help <command>` is the reference for what it accepts.

## Inspect (offline, changes nothing)

```bash
gos status --json        # active Go, project pin, install_dir, layout
gos use --print --json   # the version this project asks for
gos doctor --json        # diagnosis when something looks wrong
```

`gos check --json` also asks go.dev for newer releases.

A `layout` of `symlink` with a `layout_target` ending in `go<version>` is a side-by-side setup whose
`GOS_VERSIONS_DIR` this shell lacks: set it to the parent of `layout_target` for every later gos command.

## Run a command with the right Go

```bash
gos run -- go test ./...
gos each 1.24,1.25 -- go test ./...
```

Prefer these to switching: the active Go does not change. They download a version that is missing, and they need
side-by-side mode (macOS, Linux or WSL). If `layout` is still not `side-by-side`, override it on the command itself:

```bash
env -u GOS_INSTALL_DIR -u GOS_VERSIONS_DIR GOS_HOME="$HOME/.gos" gos run -- go test ./...
```

## Change the active Go

Only when the user asks. `gos use` follows the project; `gos install <version>` takes an explicit one. Add `--json`
(`gos use --json`) to get one JSON document saying what changed. That flag and exit 6 need a gos newer than 1.14.0:
with an older one, drop `--json`, and a `sudo` failure exits 1.

- If the parent directory of `install_dir` is not writable, gos calls `sudo`, which cannot ask for a password without
  a terminal. Ask the user to run the command, or to switch to a user-owned `GOS_HOME`: unset any overriding
  `GOS_INSTALL_DIR` or `GOS_VERSIONS_DIR`, then run `export GOS_HOME="$HOME/.gos"` and `eval "$(gos env)"`, in each
  call if every call starts a fresh shell.
- Exit 6 means gos needed `sudo` to take its lock and could not use it: apply the same fix.
- Exit 5 means the lock is taken. Retry a few times, but if `lock` or `versions_lock` in `gos status --json` has a
  `state` other than `held`, stop and show the user what gos printed. Never delete the lock.
- Exit 4 means a download could not be verified: stop and report it. Never set `GOS_ALLOW_UNVERIFIED`.
- `GOS_REQUIRE_CHECKSUM=feed` makes verification stricter.
- After any failure or interruption, run `gos status --json` before retrying: the new Go may already be active.

JSON fields: <https://github.com/johnny4young/gos/blob/main/docs/schema/README.md>

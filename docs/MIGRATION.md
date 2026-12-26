# Migrating to gos

This guide covers switching from common Go installation setups to `gos` without
losing your existing projects, caches, or rollback safety.

## Choosing the right layout first

Before installing Go with `gos`, pick one of two layouts:

- **Side-by-side (recommended for multi-repo setups, no `sudo`):** set
  `GOS_HOME="$HOME/.gos"` in your shell profile. Every Go version stays under
  `~/.gos/versions/go<version>` and `~/.gos/go` symlinks to the active one.
- **Single directory (default):** leave `GOS_HOME` unset to manage
  `/usr/local/go` directly (the same location as official go.dev tarballs).

```bash
# Example: side-by-side setup in ~/.zshrc or ~/.bashrc
export GOS_HOME="$HOME/.gos"
eval "$(gos env)"
# Optional: switch automatically on cd when the project's Go is already installed
eval "$(gos env --auto)"
```

## From manual `/usr/local/go` tarballs

No cleanup is needed first. `gos` manages `/usr/local/go` by default, backs up
your existing tree to `/usr/local/go.gos-rollback` before activating the new
one, and lets you revert with `gos rollback`.

```bash
gos latest
gos doctor
```

If you prefer moving to a rootless side-by-side setup instead:

```bash
export GOS_HOME="$HOME/.gos"
gos latest
eval "$(gos env)"
# Once `gos doctor` reports path-order ok, remove the old copy if no longer needed:
sudo rm -rf /usr/local/go
```

## From Homebrew `go`

Homebrew places `go` under `/opt/homebrew/bin/go` (Apple Silicon) or
`/usr/local/bin/go` (Intel), which often sits ahead of `/usr/local/go/bin` on
`PATH`.

1. Install `gos` and your target Go version:

   ```bash
   brew install johnny4young/tap/gos
   export GOS_HOME="$HOME/.gos"   # add to your shell profile
   gos latest
   eval "$(gos env)"              # add to your shell profile after Homebrew shellenv
   ```

2. Verify `gos`-managed Go wins on `PATH`:

   ```bash
   gos doctor
   ```

3. Remove Homebrew's Go formula if nothing else depends on it:

   ```bash
   brew uninstall go
   ```

## From `gvm`

`gvm` hooks into your shell via `~/.gvm/scripts/gvm` and manages its own
`GOROOT` and `GOPATH` exports.

1. Remove the `source "$HOME/.gvm/scripts/gvm"` line from your shell profile.
2. Add `gos` setup (`export GOS_HOME="$HOME/.gos"` and `eval "$(gos env)"`),
   then open a new shell and verify `GOROOT` is no longer forced to `~/.gvm`:

   ```bash
   unset GOROOT
   gos latest
   gos doctor
   ```

3. Once verified, remove `~/.gvm` if you no longer need its stored toolchains.

## From `asdf` or `mise`

`gos` reads `.tool-versions` (`go` and `golang` entries), `.go-version`,
`go.work`, and `go.mod`, so existing team repositories keep working without
renaming version files.

- **Keeping `asdf`/`mise` for other languages (Node, Python, Rust):** remove
  only the Go plugin (`asdf plugin remove golang` or `mise uninstall go` /
  remove `go` from `mise.toml`) and put `eval "$(gos env)"` after your
  `asdf`/`mise` activation in your shell profile so `gos`-managed `go` comes
  first on `PATH`.
- **Per-project auto-switching:** add `eval "$(gos env --auto)"` (or
  `gos env --auto --fish | source`) after `gos env`. The hook stays offline and
  adjusts only the current shell's `PATH` when the pinned version is installed.
- **One-off commands without switching:** use `gos run -- go test ./...` or
  `gos each 1.24,1.25 -- go test ./...`.

## From `actions/setup-go` (GitHub Actions)

`uses: johnny4young/gos@v1` reads `.go-version`, `.tool-versions`, `go.work`,
and `go.mod` with the same resolver you run locally and verifies every archive
against the official `go.dev` checksum feed.

Before:

```yaml
- uses: actions/setup-go@v5
  with:
    go-version-file: go.mod
    cache: true
```

After:

```yaml
- uses: johnny4young/gos@v1
  with:
    cache-go: 'true'
```

Common input equivalents:

| `actions/setup-go` | `johnny4young/gos@v1` | Notes |
|---|---|---|
| `go-version: '1.25'` | `go-version: '1.25'` | Resolves to the newest `1.25.x` patch. |
| `go-version-file: go.mod` | *(automatic)* | Reads `.go-version`, `.tool-versions`, `go.work`, or `go.mod` in `project-dir`. |
| `cache: true` | `cache-go: 'true'` | Caches `GOMODCACHE` and `GOCACHE`; archive caching (`cache: 'true'`) is on by default. |
| `cache-dependency-path` | `cache-dependency-path` | Same glob syntax (default `**/go.sum`). |
| *(not available)* | `verify: 'true'` | Re-verifies every extracted file against the official archive. |
| *(not available)* | `fail-on-unsupported: 'true'` | Fails when the Go minor no longer receives security patches. |

## When another tool fits better

- **Managing many languages in one config file:** `mise` or `asdf` is built for
  polyglot toolchains; `gos` is intentionally Go-only.
- **Zero global switcher needed when Go 1.21+ is already installed:** Go's
  built-in `GOTOOLCHAIN=auto` handles per-module upgrades on its own. `gos`
  complements it by installing the bootstrap Go, switching down or globally,
  testing matrices (`gos each` / `gos bisect`), and verifying toolchains
  (`gos verify`, `GOS_VERIFY=sumdb`).

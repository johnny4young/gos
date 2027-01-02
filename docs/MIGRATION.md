# Migrating to gos

How to switch from another Go setup. [Install gos](../README.md#installation)
first. The shell commands are for macOS, Linux, BSD and WSL.

## Choose a layout

- **Default:** gos manages `/usr/local/go`, where the official go.dev tarballs
  go. It keeps one Go at a time, plus a rollback copy.
- **Side-by-side (no `sudo`):** set `GOS_HOME` to keep every version under
  `~/.gos/versions` and switch instantly. `gos run`, `gos each`, `gos bisect`
  and auto-switching need this layout.

For side-by-side, add this to `~/.zshrc` or `~/.bashrc`:

```bash
export GOS_HOME="$HOME/.gos"
eval "$(gos env)"
# Optional: switch on cd when the project's Go is already installed
eval "$(gos env --auto)"
```

In fish, add this to `~/.config/fish/config.fish`:

```fish
set -gx GOS_HOME "$HOME/.gos"
gos env --fish | source
gos env --auto --fish | source   # optional
```

## From a manual `/usr/local/go` tarball

No cleanup is needed. With the default layout, when gos replaces your Go it keeps
the old tree at `/usr/local/go.gos-rollback`, and `gos rollback` restores it.

```bash
gos latest
gos doctor
```

To move to side-by-side instead, add the profile lines above, open a new shell,
then run:

```bash
gos latest
gos doctor
```

Once `gos doctor` reports `path-order` as ok, you no longer need the old
`/usr/local/go`. Remove it with `sudo` if nothing else uses it.

## From Homebrew `go`

1. Add the side-by-side lines to your profile, after `brew shellenv` so that
   gos comes first on `PATH`. Open a new shell.
2. Install Go and check which one wins:

   ```bash
   gos latest
   gos doctor
   ```

3. Remove the formula if nothing else depends on it:

   ```bash
   brew uninstall go
   ```

## From `gvm`

1. Remove the `source "$HOME/.gvm/scripts/gvm"` line from your shell profile,
   add the gos setup and open a new shell.
2. Check that `echo "$GOROOT"` no longer points into `~/.gvm`, then run
   `gos latest` and `gos doctor`.

`~/.gvm/pkgsets` holds gvm's `GOPATH` directories, which may contain your source
code and `go install`ed binaries. Copy what you need before removing `~/.gvm`.

## From `asdf` or `mise`

gos reads `.go-version`, `.tool-versions` (`go` and `golang` entries), `go.work`
and `go.mod`. It does not read `mise.toml`: run `gos pin <version>` in projects
that declare Go only there.

You can keep either tool for other languages. Stop it from managing Go, and put
the gos lines after its activation in your shell profile.

- **asdf:** this also deletes every Go version the plugin installed.

  ```bash
  asdf plugin remove golang
  ```

- **mise:** remove its Go versions, then ignore the Go entries that shared
  project files still list.

  ```bash
  mise uninstall --all go
  mise settings add disable_tools go
  ```

## From `actions/setup-go`

Before:

```yaml
- uses: actions/setup-go@v7
  with:
    go-version-file: go.mod
```

After:

```yaml
- uses: johnny4young/gos@v1
  with:
    cache-go: 'true'
```

What changes (all inputs are in the [README](../README.md#github-actions)):

| `actions/setup-go` | `johnny4young/gos@v1` |
|---|---|
| `go-version: '1.25'` | Same input; installs the newest `1.25.x` patch. |
| `stable`, `1.25.x` or semver ranges | Use `latest`, a minor (`1.25`) or an exact version. |
| `go-version-file` | No such input. With `go-version` empty, gos searches from `project-dir` upward; `.go-version` and `.tool-versions` can win over `go.mod`. |
| `cache` (on by default) | `cache-go: 'true'` caches modules and build output (off by default). |
| `GOTOOLCHAIN=local` exported (v6 and later) | Not set. Add it under `env:` if your jobs rely on it. |

## When another tool fits better

- For many languages in one config file, use `mise` or `asdf`; gos only manages Go.
- If you already have Go 1.21+ and only need newer toolchains per module,
  `GOTOOLCHAIN` may be enough. See
  [gos and GOTOOLCHAIN](../README.md#gos-and-gotoolchain).

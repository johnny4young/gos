<p align="center">
  <h1 align="center">gos</h1>
  <p align="center">
    <strong>Install and switch Go versions in seconds. One script. Zero dependencies.</strong>
  </p>
  <p align="center">
    <a href="https://github.com/johnny4young/gos/releases"><img src="https://img.shields.io/github/v/release/johnny4young/gos" alt="GitHub Release"></a>
    <a href="https://github.com/johnny4young/gos/blob/main/LICENSE"><img src="https://img.shields.io/github/license/johnny4young/gos" alt="License"></a>
    <a href="https://github.com/johnny4young/gos/actions/workflows/ci.yml"><img src="https://github.com/johnny4young/gos/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
    <a href="https://github.com/johnny4young/gos/actions/workflows/canary.yml"><img src="https://github.com/johnny4young/gos/actions/workflows/canary.yml/badge.svg" alt="Canary"></a>
    <a href="https://scorecard.dev/viewer/?uri=github.com/johnny4young/gos"><img src="https://api.securityscorecards.dev/projects/github.com/johnny4young/gos/badge" alt="OpenSSF Scorecard"></a>
    <img src="https://img.shields.io/badge/platform-macOS%20%7C%20Linux%20%7C%20Windows%20%7C%20BSD-blue" alt="Platform">
    <img src="https://img.shields.io/badge/shell-bash-green" alt="Shell">
    <a href="https://github.com/johnny4young/gos/stargazers"><img src="https://img.shields.io/github/stars/johnny4young/gos?style=social" alt="Stars"></a>
  </p>
</p>

---

<p align="center">
  <img src="docs/demo.png" alt="gos installing Go 1.24.0 with a verified checksum, running a command with a side-by-side version, and showing the offline status dashboard" width="776">
</p>

---

## Why gos?

You're on Go 1.19. Your project needs 1.22. You just want to switch — not install a version manager that itself needs managing.

**gos** (Go Switch) is a single Bash script that installs and switches Go versions. That's it. No runtimes, no plugins, no config files. It downloads the official binary from [go.dev](https://go.dev/dl/), puts it in place, and gets out of your way.

```bash
gos latest        # installs the latest stable Go
gos install 1.21  # installs a specific version
gos use           # installs the version requested by the current project
gos doctor        # checks your local setup
gos current       # shows what you're running
```

Compare that to the manual way: visit go.dev, find the right archive for your OS and arch, download it, remove the old install, extract, verify. **gos does all of that in one command.**

Works on **macOS**, **Linux**, **BSD**, and **Windows** (via Git Bash or WSL). Auto-detects your OS and CPU architecture. Requires nothing but `curl` and `bash`.

### gos and GOTOOLCHAIN

Since Go 1.21, the `go` command can download a newer toolchain **per module**
when a `go.mod` asks for one (`GOTOOLCHAIN`). That is great for forward
compatibility, but it is a different job than gos does, and the two compose:

- GOTOOLCHAIN needs a Go **already installed** (1.21+) to work at all — gos
  installs that first Go, on a machine that has none.
- GOTOOLCHAIN only ever switches **up** automatically, and only inside a
  module. It doesn't change the `go` on your `PATH`, so `go version` in an
  empty directory still reports whatever you installed — gos is what sets that.
- Downloaded toolchains pile up in the module cache with no per-version cleanup
  (only `go clean -modcache`, all-or-nothing). gos keeps versions side by side
  with `gos list --installed`, `gos uninstall`, and `gos prune`.
- gos verifies every download against go.dev's published checksums, just as the
  `go` command verifies toolchains through the checksum database — so you lose
  no integrity by using gos to manage the global toolchain.

`gos doctor` checks that `go version` succeeds and identifies a valid local
toolchain. A failed executable or malformed version response is a problem in
both text and JSON reports and exits `1`; check PATH and repair or reinstall
the reported runtime before trying again. Stable, prerelease, development and
vendor-suffixed versions, experiment metadata, and Windows CRLF output are
accepted. This is a runtime diagnostic, not an integrity check; use `gos verify`
for archive-backed integrity verification. It does not download a toolchain.

Run `gos doctor` and it will tell you when `GOTOOLCHAIN` is active (either via
the environment variable or via `go.env` / `go env -w` when `GOTOOLCHAIN` is
unset) so the interaction is never a surprise.

Gos identifies installed versions and validates installs with `GOTOOLCHAIN=local`,
so those checks report the bundled binary and never auto-download another Go.
User commands launched by `gos run` keep your `GOTOOLCHAIN` setting unchanged.
`gos each` and `gos bisect` default to `GOTOOLCHAIN=local` so each tested
version actually runs that Go binary instead of letting Go 1.21+'s `go.env`
`GOTOOLCHAIN=auto` silently switch versions:

- `--toolchain=local` (or `--toolchain local`) forces `GOTOOLCHAIN=local` even
  if `GOTOOLCHAIN` is exported in the caller's environment.
- `--toolchain=inherit` (or `--toolchain inherit`) leaves the caller's
  `GOTOOLCHAIN` untouched.
- When `--toolchain` is omitted and the caller explicitly exported a non-local
  `GOTOOLCHAIN`, `each` and `bisect` honor that exported value and print a
  one-time warning on stderr; otherwise they export `GOTOOLCHAIN=local`.
- Under effective `local` policy, Go 1.21+ versions strictly lower than the
  project's minimum are skipped cleanly (`each` marks them skipped without
  failing a run where at least one version ran and passed, and exits `1` if
  every requested version is skipped; `bisect` stops with an error when `--good`
  or `--bad` is below it, and skips versions in between without running them).
  The minimum is the `go` directive (ignoring `toolchain`) of the applicable
  `go.work` (honoring `GOWORK`) or, without a workspace, of the nearest `go.mod`.
  There is none when `GO111MODULE=off` is exported.

User commands launched by `gos run`, `gos each`, and `gos bisect` also retain
Bash-imported exported caller values, including names such as `version`
and `cmd`; gos removes `GOROOT` and prepends the selected Go `bin` directory to `PATH`.
GOS-owned configuration/state (`GOS_*`, `_GOS_*`, `_gos_*`) keeps the manager's values;
caller-supplied internal cleanup paths are never restored.
`gos each` requires a nonempty, literal comma-separated version list: wildcard patterns,
empty entries and malformed versions are usage errors before any child runs.

With an explicit `GOS_ARCH`, `gos run`, `gos each`, and `gos bisect` still install
missing versions, but never replace one installed for another architecture: they
exit `2` before running any command and print the `GOS_ARCH=<arch> gos install <version>`
that replaces it. That install, like `gos use` and `gos latest`, also activates the version.

---

## Table of Contents

- [Quick Start](#quick-start)
- [Features](#features)
- [Prerequisites](#prerequisites)
- [Installation](#installation)
  - [curl | bash](#curl--bash)
  - [Homebrew](#homebrew-macos--linux)
  - [PowerShell](#powershell-windows)
  - [Windows Package Managers](#windows-package-managers)
  - [Git Clone](#git-clone)
  - [GitHub Actions](#github-actions)
  - [Manual Shell Config](#manual-shell-configuration)
- [Usage](#usage)
  - [Agent-ready CLI](#agent-ready-cli)
- [Shell Completions](#shell-completions)
- [Exit codes](#exit-codes)
- [Configuration](#configuration)
- [How It Works](#how-it-works)
- [Uninstallation](#uninstallation)
- [Performance](#performance)
- [Troubleshooting](#troubleshooting)
- [Security](#security)
- [Contributing](#contributing)
- [Releasing](#releasing)
- [License](#license)

---

## Quick Start

```bash
# Install gos
curl -fsSL https://github.com/johnny4young/gos/releases/latest/download/install.sh | bash

# Install the latest stable Go
gos latest

# Add Go to your PATH (fish: gos env --fish | source)
eval "$(gos env)"
```

Add the last line to your shell profile too, after any other Go setup.

---

## Features

- **One command to latest Go** — `gos latest` fetches and installs the newest stable release (add `--pre` for betas and RCs)
- **Pin any version** — `gos install 1.21.6` gets exactly what you need; `gos install 1.21` resolves to the newest patch release; `gos install latest` delegates to `gos latest`
- **Run without switching** — `gos run 1.21 go test ./...` runs a command with a side-by-side Go version without changing the active one; `gos run -- go test ./...` uses the project's pinned version
- **Project-aware switching** — `gos use` reads `.go-version`, `.tool-versions`, `go.work` (honoring `GOWORK`), and `go.mod` (the newer of `toolchain` and `go`) (or switches directly with `gos use 1.24.1` / `gos use latest`); `gos use --print` resolves without installing and `gos pin` records the active version
- **Update checks** — `gos check` reports whether newer stable Go or `gos` releases are available without installing anything, and flags Go minors that no longer receive security patches
- **Doctor diagnostics** — `gos doctor` checks Go, support status (using cached feed metadata offline), PATH, permissions, checksum tools, and extraction tools; `gos doctor --fix` applies only safe, non-destructive fixes
- **Offline status dashboard** — `gos status` summarizes the active Go, support status (when feed metadata is cached), project manifest, rollback (and its version), cache size, crash residue, and lock state without network access
- **Cache and rollback** — verified archives are cached, `gos rollback` restores the previous install, and `gos prune` reclaims the disk space; `--dry-run` previews every removal first
- **Concurrent-operation guard** — mutating commands take a portable `.gos-lock` so overlapping installs fail fast instead of racing, and shared-cache downloads coordinate per archive
- **Side-by-side versions (opt-in)** — set `GOS_HOME="$HOME/.gos"` (or `GOS_VERSIONS_DIR`) and every version stays installed without `sudo`; switching becomes an instant symlink flip, with `gos list --installed`, `gos uninstall`, and `gos uninstall --inactive` bulk cleanup
- **One-screen version overview** — `gos list --minor` keeps only the newest release per minor instead of the full 300-line history, and `gos list --supported` narrows remote or `--installed` lists to Go's two security-supported stable release lines
- **Shell setup in one line** — `eval "$(gos env)"` puts the managed Go on PATH
- **Opt-in auto-switching** — `eval "$(gos env --auto)"` switches this shell to installed project versions as you `cd`, without changing global symlinks or clobbering `PATH` additions
- **Self-updating and clean removal** — `gos self-update` upgrades gos from the latest verified release, and `gos self-uninstall [--dry-run] [--all]` removes gos artifacts safely
- **Mirror support** — `GOS_DOWNLOAD_MIRROR` downloads archives from an HTTPS mirror while still verifying official go.dev checksums
- **TTY download progress** — interactive installs show archive progress while pipes, CI, and JSON stay quiet
- **Resumable downloads** — an interrupted archive download resumes from where it stopped instead of restarting the whole transfer
- **Test and bisect across versions** — `gos each 1.22,1.23,1.24 -- go test ./...` runs a command across side-by-side versions, and `gos bisect --good 1.22 --bad 1.24 -- go test ./...` binary-searches for the first failing Go release
- **TTY diagnostics styling** — interactive `gos doctor` plus stderr `Error:`/`Warning:` lines use color and symbols; pipes, `NO_COLOR`, `GOS_NO_COLOR=1`, and JSON stay plain
- **Agent-ready machine-readable output** — `--json` is available across 16 public commands (`latest`, `install`, `rollback`, `use`, `check`, `current`, `list`, `platforms`, `status`, `which`, `verify`, `self-verify`, `env`, `doctor`, `prune`, `version`) plus CLI introspection (`__commands`, `__env`); every document has a CI-validated [JSON Schema](docs/schema/README.md) with no daemon, plugins, or MCP server required (see [Agent-ready CLI](#agent-ready-cli))
- **Helpful when you mistype** — unknown commands suggest close matches (`gos isntall` → `install`), and `<command> --help` or `gos help <command>` shows one command's usage
- **Auto-detects everything** — OS (`darwin`, `linux`, `windows`, plus FreeBSD/OpenBSD/NetBSD/DragonFly) and architecture (`amd64`, `arm64`, `armv6l`, `386`, `riscv64`, `loong64`, `ppc64le`, `ppc64`, `s390x`)
- **Cross-platform** — macOS, Linux, BSD, and Windows (Git Bash / WSL)
- **Zero dependencies** — just `curl` and `bash`, both pre-installed on most systems
- **Shell completions** — tab-completion for Bash, Zsh, and Fish, including dynamic installed/cached version suggestions; `gos completions <shell>` prints them and `gos completions <shell> --install` writes them to the standard per-user directory
- **Man page** — a `gos.1` man page ships with the Homebrew install, so `man gos` documents every command
- **Lightweight** — single shell script, no compilation, no runtime

---

## Prerequisites

| Requirement | Notes |
|---|---|
| `bash` | Pre-installed on macOS and Linux. Use [Git Bash](https://gitforwindows.org/) on Windows. |
| `curl` or `wget` | `curl` is pre-installed on most systems. `wget` is used as fallback. |
| `tar` / `unzip` | `tar` for macOS/Linux, `unzip` for Windows. |
| `sudo` | Required for the default install path (`/usr/local/go`). Not needed if you set `GOS_HOME` or override `GOS_INSTALL_DIR`. |
| `sha256sum`, `shasum`, `sha256`, or `cksum` | Computes the SHA256 of downloads (coreutils on Linux, Perl `shasum` on macOS, `sha256 -q` on FreeBSD/OpenBSD/DragonFly, `cksum -a sha256 -q` on NetBSD). Missing verification fails closed (exit `4`) by default unless `GOS_ALLOW_UNVERIFIED=1` is set. |
| `jq` or `python3` (optional) | Parses the go.dev feed for checksums and platform lists; without them gos scrapes the feed and verifies through the `.sha256` companion file. With `GOS_VERIFY=sumdb`, `python3` also checks the sumdb signature. On macOS, `python3` comes with the Command Line Tools (`xcode-select --install`). |

> **Windows users:** install with PowerShell or Git Bash. The installed `gos`
> command runs through Git Bash today, so install [Git for Windows](https://gitforwindows.org/)
> or use WSL before running `gos`.

---

## Installation

Choose the method that fits your setup.

### curl | bash

The fastest way to get started:

```bash
curl -fsSL https://github.com/johnny4young/gos/releases/latest/download/install.sh | bash
```

This downloads the latest published `gos` release and places it in `/usr/local/bin`.
The release installer pins the downloaded script to the release asset checksum.
You can customize the location. The installer creates the target directory when
possible:

```bash
curl -fsSL https://github.com/johnny4young/gos/releases/latest/download/install.sh | GOS_BIN_DIR="$HOME/.local/bin" bash
```

#### Verify before running

With the [GitHub CLI](https://cli.github.com), check that the release workflow
built the installer before you run it:

```bash
curl -fsSLO https://github.com/johnny4young/gos/releases/latest/download/install.sh \
  && gh attestation verify install.sh --repo johnny4young/gos --signer-workflow johnny4young/gos/.github/workflows/release.yml --deny-self-hosted-runners \
  && bash install.sh
```

Without a `gh auth login` session, set `GH_HOST=github.com` first
(`$env:GH_HOST = 'github.com'` in PowerShell). When `gh` is available, the
installer also verifies the `gos` it downloads; see [SECURITY.md](SECURITY.md)
for what each check proves.

#### Development version

If you intentionally want the unreleased development version from `main`, use
the raw GitHub installer instead. This skips the release-pinned checksum path and
should only be used for testing unreleased changes.

```bash
curl -fsSL https://raw.githubusercontent.com/johnny4young/gos/main/install.sh | bash
```

### Homebrew (macOS / Linux)

```bash
brew install johnny4young/tap/gos
```

To upgrade when a new version is released:

```bash
brew upgrade gos
```

> The formula lives in the [johnny4young/homebrew-tap](https://github.com/johnny4young/homebrew-tap) tap and is updated automatically on each release. If you previously installed from the old `johnny4young/gos` tap, Homebrew migrates you to the new tap automatically on your next `brew update` — nothing to do.

### PowerShell (Windows)

PowerShell is the primary Windows install path:

```powershell
irm https://github.com/johnny4young/gos/releases/latest/download/install.ps1 | iex
```

To verify the installer before running it, with the GitHub CLI:

```powershell
irm https://github.com/johnny4young/gos/releases/latest/download/install.ps1 -OutFile install.ps1 -ErrorAction Stop
gh attestation verify install.ps1 --repo johnny4young/gos --signer-workflow johnny4young/gos/.github/workflows/release.yml --deny-self-hosted-runners
if ($? -and $LASTEXITCODE -eq 0) { Get-Content -Raw .\install.ps1 | iex }
```

The installer places `gos` in `%LOCALAPPDATA%\Programs\gos`, adds that directory
to your user `PATH`, verifies the release package checksum when installed from a
release asset, and warns if Git Bash is not available. It does not install Go;
after installing `gos`, run `gos latest` or `gos install <version>` when you want
to install a Go toolchain.

To update `gos`, run the same PowerShell installer again:

```powershell
irm https://github.com/johnny4young/gos/releases/latest/download/install.ps1 | iex
```

The installer stages replacement files before updating an existing installation
and restores the previous files if replacement fails. If restoration also
fails, the error names the retained recovery directory. Existing unrelated
files, including a pre-existing `LICENSE`, are preserved. Re-running the
installer also refreshes the current process's `PATH` when the user registry
already contains the installation directory.

For development testing from `main`:

```powershell
irm https://raw.githubusercontent.com/johnny4young/gos/main/install.ps1 | iex
```

### Windows Package Managers

Chocolatey and Winget are planned package-manager channels for Windows users,
but PowerShell is the canonical Windows installer first. Their metadata is
maintained under `packaging/` so future package-manager submissions can reuse
the same Windows release asset.

The public `choco install` and `winget install` commands are intentionally not
listed here yet. They should be added only after the packages are accepted by
their registries, so users do not copy commands that fail. Until then, use the
PowerShell installer, Git Bash, or WSL.

### Git Clone

```bash
git clone https://github.com/johnny4young/gos.git ~/.gos
ln -sf "$HOME/.gos/gos.sh" "$HOME/.gos/gos"
```

Then add to your shell profile (see [Manual Shell Configuration](#manual-shell-configuration)):

```bash
export PATH="$HOME/.gos:$PATH"
```

### GitHub Actions

`uses: johnny4young/gos@v1` installs the Go version your project asks for, verified against go.dev, with the same script and resolver you run locally:

```yaml
steps:
  - uses: actions/checkout@v7
  - uses: johnny4young/gos@v1 # reads .go-version, .tool-versions, go.work, or go.mod
  - run: go test ./...
```

| Input | Default | What it does |
|---|---|---|
| `go-version` | *(project file)* | Exact version (`1.26.1`, `1.28rc1`, or `1.28.0-rc.1`), a minor (`1.26` installs its newest patch), or `latest`. |
| `project-dir` | `.` | Where `.go-version`, `.tool-versions`, `go.work`, or `go.mod` is read when `go-version` is empty. |
| `install-dir` | `~/.gos/go` | Installation directory (GOROOT); its basename must contain `go`. |
| `cache` | `true` | Cache the verified archive in `~/.cache/gos` with `actions/cache`, keyed by version, OS, and architecture. |
| `cache-go` | `false` | Also cache Go's `GOMODCACHE` and `GOCACHE` with `actions/cache`, keyed by `cache-dependency-path`. Fails the job when the toolchain cannot report a non-empty `GOMODCACHE` and `GOCACHE` (so Go 1.15 or newer); `GOCACHE=off` caches only `GOMODCACHE`. |
| `cache-dependency-path` | `**/go.sum` | Glob path(s) hashed for the `cache-go` key. |
| `verify` | `false` | Run `gos verify` after installing: every file the official archive ships is compared with the installed copy. |
| `require-checksum` | `feed` | `GOS_REQUIRE_CHECKSUM` policy; `feed` refuses to install anything the go.dev feed cannot vouch for. |
| `fail-on-unsupported` | `false` | Fail the job when the installed Go minor no longer receives security patches (outside the two newest stable release lines). |
| `verify-sumdb` | `false` | Verify the installed Go toolchain (Go 1.21+) against `sum.golang.org` and `proxy.golang.org` (`GOS_VERIFY=sumdb`). |
| `require-sumdb-signature` | `false` | Fail with exit `4` when `python3` cannot verify the sumdb Ed25519 signature and Merkle inclusion proof (`GOS_REQUIRE_SUMDB_SIGNATURE=1`); requires `verify-sumdb: 'true'` or ambient `GOS_VERIFY=sumdb`. |
| `latest-patch` | `false` | Install the newest patch of the minor declared by a `go.mod` or `go.work` `go X.Y.Z` line. Ignored for `go-version`, `toolchain`, `.go-version`, and `.tool-versions`. |

| Output | What it contains |
|---|---|
| `go-version` | Installed Go version without the `go` prefix (for example `1.26.1`). |
| `go-root` | Installation directory (`GOROOT`), in the runner's native path syntax. |
| `cache-hit` | `true` when the archive came from `actions/cache`; empty when `cache` is `false`. |
| `go-path` | `GOPATH` reported by the installed toolchain (`GOTOOLCHAIN=local`), in native path syntax; empty when unset. |
| `go-mod-cache` | `GOMODCACHE` reported by the installed toolchain (`GOTOOLCHAIN=local`), in native path syntax; empty when unavailable (Go < 1.15). |
| `go-cache` | `GOCACHE` reported by the installed toolchain (`GOTOOLCHAIN=local`), in native path syntax; empty when `GOCACHE=off` or unavailable. |
| `go-env-version` | `GOVERSION` reported by the installed toolchain (`GOTOOLCHAIN=local`, for example `go1.26.1`); empty when unavailable (Go < 1.16). |
| `go-toolchain` | `GOTOOLCHAIN` setting reported by `go env` without triggering a download or resolving against `go.mod` (for example `auto` or `local`); empty when unavailable (Go < 1.21). |
| `supported` | Whether the installed Go minor still receives security patches: `true`, `false`, or `unknown`. |
| `sumdb-signature` | Sumdb Ed25519 signature and Merkle inclusion-proof verification status: `verified`, `unchecked`, or `skipped`. |
| `patch-behind` | Whether a newer stable patch exists for the installed Go minor: `true`, `false`, or `unknown` (`unknown` when the feed is unavailable or lists no stable release of the installed minor, as it covers only the supported lines). |

When `verify-sumdb: 'true'` (or ambient `GOS_VERIFY=sumdb`) is combined with `verify: 'true'`, sumdb verification runs once during install and is skipped during the post-install `gos verify` archive check. When the requested version is already the `go` on `PATH` from `install-dir`, `verify-sumdb: 'true'` runs `gos verify` once to verify the existing tree before exposing paths or outputs.

A `go env` query that fails (for example a relative `GOPATH`) leaves its output empty and adds a `::warning::` annotation; only `cache-go: 'true'` turns a failed `GOMODCACHE` or `GOCACHE` query into a job failure. Values containing a line break always fail the step.

Using the outputs in later steps (for custom caches, linters, or `GOPATH/bin`):

```yaml
steps:
  - uses: actions/checkout@v7
  - id: go
    uses: johnny4young/gos@v1
  - name: Inspect Go environment
    env:
      GO_PATH: ${{ steps.go.outputs.go-path }}
      GO_MOD_CACHE: ${{ steps.go.outputs.go-mod-cache }}
      GO_CACHE: ${{ steps.go.outputs.go-cache }}
      GO_ENV_VERSION: ${{ steps.go.outputs.go-env-version }}
      GO_TOOLCHAIN: ${{ steps.go.outputs.go-toolchain }}
    run: |
      printf 'GOVERSION=%s GOTOOLCHAIN=%s\n' "$GO_ENV_VERSION" "$GO_TOOLCHAIN"
      printf 'GOPATH=%s\nGOMODCACHE=%s\nGOCACHE=%s\n' "$GO_PATH" "$GO_MOD_CACHE" "$GO_CACHE"
```

When the installed minor no longer receives security patches, the action emits a `::warning` annotation (pointing at the project manifest when applicable), or fails with `::error` when `fail-on-unsupported` is `true`. When a `go X.Y.Z` directive in `go.mod` or `go.work` installs an older patch of a supported minor, the action keeps the declared version and emits a `::warning` annotation pointing at that file; set `latest-patch: true` to install the newest patch of that minor instead, or pin the exact version in `.go-version` to keep it without the warning. The action exports `GOROOT` in native path syntax and keeps `GOS_INSTALL_DIR`/`GOS_CACHE_DIR` aligned with its installation and archive cache. Native Windows paths are accepted for `install-dir`. Both `go` and `gos` are on `PATH` afterwards, so later steps can run `gos verify`, `gos status`, or `gos each 1.25,1.26 -- go test ./...`. The action installs through Git Bash on Windows and provides launchers for subsequent Bash, PowerShell, and cmd steps. CI exercises a custom installation path on all three runner OSes and native PowerShell/cmd invocation on Windows.

Why not `actions/setup-go`? It also reads `.go-version` and `.tool-versions`, but it does not verify the checksum of what it downloads ([actions/setup-go#678](https://github.com/actions/setup-go/issues/678)) and resolves versions through an intermediate manifest repository. gos verifies every archive against the go.dev feed and resolves the version with the same code path as your laptop, so "what I tested locally is what CI runs" is something you can check with `gos verify` rather than assume.

### Manual Shell Configuration

Homebrew installs completion files automatically. For `curl | bash`,
PowerShell, Windows package-manager, or git-clone installs, use the embedded
completion scripts printed by `gos completions <shell>`.

If you installed via git clone, keep the cloned command on `PATH` first:

```bash
export PATH="$HOME/.gos:$PATH"
```

Then install the completion script for your shell:

```bash
gos completions bash --install   # or zsh, or fish
```

Or load the generated script directly from your shell config:

**Bash** (`~/.bashrc`):

```bash
mkdir -p "${XDG_CACHE_HOME:-$HOME/.cache}/gos"
gos completions bash > "${XDG_CACHE_HOME:-$HOME/.cache}/gos/gos.bash"
source "${XDG_CACHE_HOME:-$HOME/.cache}/gos/gos.bash"
```

**Zsh** (`~/.zshrc`):

```zsh
mkdir -p "${ZDOTDIR:-$HOME}/.zsh/completions"
gos completions zsh > "${ZDOTDIR:-$HOME}/.zsh/completions/_gos"
fpath=("${ZDOTDIR:-$HOME}/.zsh/completions" $fpath)
autoload -Uz compinit && compinit
```

**Fish** (`~/.config/fish/config.fish`):

```fish
gos completions fish | source
```

After editing, reload your shell:

```bash
source ~/.bashrc   # or ~/.zshrc
exec fish          # for Fish
```

---

## Usage

Bare `gos` prints a three-line status (active Go, project version or no manifest found, next step); `gos help` lists every command by group and `gos help <command>` shows one usage line.

<!-- gos-commands:begin -->
| Command | Description |
|---|---|
| `gos latest [--pre] [--json]` | Install the latest stable Go version (or newest pre-release with `--pre`) |
| `gos install <version> [--from-file <archive> [--sha256 <hex>]] [--json]` | Install a specific Go version, optionally from a local archive (air-gapped) verified by an explicit digest |
| `gos rollback [--dry-run] [--json]` | Restore the previous Go installation, if available; `--dry-run` only previews the swap |
| `gos uninstall <version or --inactive> [--dry-run]` | Remove an installed version (side-by-side mode); `--inactive` removes all but the active and rollback |
| `gos use [--print] [version or path] [--json]` | Switch to a version or install the Go version from `.go-version`, `.tool-versions`, `go.work`, or `go.mod`; `--print` only resolves it |
| `gos pin [version]` | Write `.go-version` in the current directory (active version by default) |
| `gos run [version] [--] <command> [args...]` | Run a command with a side-by-side Go version without activating it globally; a bare -- uses the project version |
| `gos each [--toolchain <local/inherit>] <v1,v2,...> [--] <command> [args...]` | Run a command against several side-by-side Go versions and report a pass/fail summary (defaults to GOTOOLCHAIN=local) |
| `gos bisect --good <v1> --bad <v2> [--pre] [--toolchain <local/inherit>] [--] <command> [args...]` | Binary search Go versions in side-by-side mode to find the first release where a command fails (defaults to GOTOOLCHAIN=local) |
| `gos check [--json]` | Check whether newer stable Go or gos releases are available (no install) |
| `gos current [--json]` | Show the currently active Go version |
| `gos list [--installed] [--minor] [--supported] [--json]` | List available Go versions (or locally installed ones); `--minor` keeps the newest per minor, `--supported` limits to security-supported lines |
| `gos platforms [version] [--json]` | List supported OS/arch archives for a Go version |
| `gos status [--json]` | Show an offline dashboard for gos and the active Go |
| `gos which [version] [--json]` | Show the active or side-by-side Go binary path |
| `gos verify [version] [--json]` | Re-verify an installed Go file by file against the official go.dev archive and its checksum |
| `gos prune [--rollback] [--dry-run] [--json]` | Remove cached Go archives; `--rollback` also removes the rollback copy, `--dry-run` only previews |
| `gos doctor [--fix] [--json]` | Diagnose gos, Go, PATH, and local tool dependencies; `--fix` creates safe missing directories and prints the shell setup line |
| `gos env [--fish] [--auto] [--direnv] [--json]` | Print the PATH setup line, per-shell auto-switch hook, or direnv helper |
| `gos completions <shell> [--install]` | Print a Bash, Zsh, or Fish completion script (or install it with `--install`) |
| `gos self-update` | Update gos itself to the latest verified release |
| `gos self-verify [--json]` | Verify the running gos script against its release checksums and build attestation |
| `gos self-uninstall [--dry-run] [--all]` | Remove gos cache, completions, and script safely (add `--all` to also remove managed Go toolchains) |
| `gos version [--json]` | Show gos version |
| `gos help [command]` | Show this help message, or usage for one command |
<!-- gos-commands:end -->

### Examples

```bash
$ gos latest
Fetching latest stable Go version...
Latest: go1.24.1
Current: go1.22.0 -> go1.24.1
Downloading go1.24.1.darwin-arm64.tar.gz...
Checksum verified.
Extracting...
Backing up existing Go installation...
Activating new Go installation...
Rollback available: gos rollback
Done! go version go1.24.1 darwin/arm64

$ gos install 1.21.6
Downloading go1.21.6.linux-amd64.tar.gz...
Checksum verified.
Extracting...
Backing up existing Go installation...
Activating new Go installation...
Rollback available: gos rollback
Done! go version go1.21.6 linux/amd64

$ gos run 1.21.6 go version
go version go1.21.6 darwin/arm64

$ gos use
Using Go 1.21.6 from /path/to/project/.go-version
Already on Go 1.21.6, nothing to do.

$ gos use 1.24.1          # switch directly to a version (installs if missing)
$ gos latest --pre        # install the newest release, including betas and RCs
$ gos bisect --good 1.23.0 --bad 1.24.1 -- go test ./...

$ gos current
go1.24.1

$ gos status
Active:       go1.24.1
Go path:      /usr/local/go/bin/go (managed)
Install dir:  /usr/local/go
Layout:       flat
Project:      go1.24.1 (/path/to/project/.go-version, matches active)
Rollback:     available
Cache:        1 archive(s), 70.0 MiB in /Users/alice/.cache/gos
gos:          v1.9.0

$ gos which
/usr/local/go/bin/go

$ gos list
Fetching available Go versions...
go1.22.5
go1.23.2
go1.24rc1
go1.24.1

$ gos doctor --fix
ok - platform: detected darwin/arm64 (macOS 15.3) from Darwin/arm64
ok - install-dir: /usr/local/go can be created or updated
ok - go: /usr/local/go/bin/go reports: go version go1.24.1 darwin/arm64
...
fix - shell setup: export PATH='/usr/local/go/bin':"$PATH"

$ gos check
Checking for Go updates...
Latest:  go1.24.1
Current: go1.24.0
Update available. Install it with: gos latest
gos v1.10.0 is available. Update with: gos self-update

$ gos check --json
{"current":"go1.24.0","latest":"go1.24.1","up_to_date":false,"supported":true,"latest_patch":"go1.24.1","patch_behind":true,"gos":{"current":"v1.9.0","latest":"v1.10.0","up_to_date":false}}

$ gos current --json
{"found":true,"version":"1.24.1","current":"go1.24.1","supported":true}

$ gos status --json
{"active":"go1.24.1","supported":true,"source":"managed","go_path":"/usr/local/go/bin/go","install_dir":"/usr/local/go","layout":"flat","layout_target":null,"project":{"version":"go1.24.1","source":"/path/to/project/.go-version","matches_active":true},"rollback_available":true,"cache":{"dir":"/Users/alice/.cache/gos","archives":1,"bytes":73400320},"gos_version":"1.9.0"}

$ gos self-update
Checking for the latest gos release...
Checksum verified.
gos updated: v1.9.0 -> v1.10.0
```

### Project-aware versions

`gos use`, `gos use --print`, `gos run --`, `gos status`, `gos doctor`, the
GitHub Action, and the auto-switch hooks search from the project directory
upward using the following precedence:

| Priority | Source | Notes |
|---|---|---|
| 1 | `.go-version` | Nearest file at or closer than `go.work` / `go.mod`. An explicit `GOWORK` file limits which pins count (see below). |
| 2 | `.tool-versions` | Entries named `golang` or `go`; files that only list other languages are skipped. Same reach as `.go-version`. |
| 3 | `go.work` (`GOWORK`) | The newer of `toolchain goX.Y.Z` and `go X.Y`, as in `go`; wins over child `go.mod` when a workspace applies. |
| 4 | `go.mod` | The newer of `toolchain goX.Y.Z` and `go X.Y`, as in `go`; also used as fallback when `go.work` has no version directive. |

An explicit Go entry with a missing or invalid version fails instead of silently
selecting a different toolchain.

CLI commands, the GitHub Action `go-version` input, `.go-version`, and
`.tool-versions` accept both Go's native pre-release spelling (`1.28rc1`,
`1.28beta1`) and SemVer forms (`1.28.0-rc.1`, `1.28-rc.1`, `1.28.0-beta.1`),
storing and reporting them in canonical Go form (`1.28rc1`); `go.mod` and
`go.work` keep Go's own version syntax.

**`GOWORK` handling** matches `go` workspace discovery:

- `GOWORK=off` disables workspace lookup so resolution falls back to `go.mod` (or closer pins).
- Unset, empty, or `GOWORK=auto` walks upward from the project directory for `go.work`.
- Any other value must be an absolute path to a workspace file and is used when readable; `go` rejects relative values, so `gos` ignores them.

When `GOWORK` names a workspace file that provides a version, a pin (`.go-version`,
or a Go entry in `.tool-versions`) wins over it only from these directories:

| Project | Pins that win over `GOWORK` |
|---|---|
| Has a `go.mod` in this directory or above | Pins at or below the nearest `go.mod`, up to the workspace file's directory when the project is inside it. |
| No `go.mod` | Pins in the current directory only; a pin in a parent directory loses to `GOWORK`. |

```bash
gos pin 1.24.1   # writes .go-version
gos use          # installs/switches to that version
```

### Agent-ready CLI

Coding agents (Claude Code, Codex, and custom automation) can drive `gos` directly through its `--json` contract without running a daemon, requiring a plugin, or configuring a separate MCP server. All 16 JSON-capable public commands — plus `gos __commands --json` and `gos __env --json` for surface discovery — emit a single JSON document validated in CI against strict [JSON Schemas](docs/schema/README.md), with typed [exit codes](#exit-codes) (`0`–`6`) and structured `{"error":{"code":"...","message":"..."}}` output on stdout whenever a command fails.

Read-only commands (`status`, `current`, `which`, `use --print`, `list`, `platforms`, `check`, `doctor`, `verify`, `self-verify`, `env`, `version`, and `prune --dry-run`) never modify your active toolchain; mutating commands (`install`, `latest`, `use`, `rollback`, `uninstall`, `prune`) take `.gos-lock` so concurrent agents fail fast with exit `5` instead of racing, and fail with exit `6` when writing the lock needs `sudo` and `sudo` fails or is unavailable (the JSON error document with `"code":"lock"` or `"code":"permission"` is emitted whenever `--json` is passed; `uninstall` does not take `--json`). After any failure or interruption (`SIGINT`/`SIGTERM` emit no JSON document, and some post-switch errors can happen after the new Go is already active), run `gos status --json` before retrying.

Step-by-step agent usage lives in [skills/gos/SKILL.md](skills/gos/SKILL.md) for any coding agent. For Claude Code, you can optionally install that guide as a skill:

```text
/plugin marketplace add johnny4young/gos
/plugin install gos@gos
```

The plugin adds only that guide: no hook, no pre-approved permissions, and it does not install `gos`.

---

## Shell Completions

Shell completions are included for Bash, Zsh, and Fish. Homebrew installs
completion files automatically; other install methods can install them into
your shell's standard user directory with one command:

```bash
gos completions bash --install   # or zsh, or fish
```

For manual loading from your rc file, see [Manual Shell Configuration](#manual-shell-configuration).

---

## Exit codes

Every failure exits non-zero; the code tells scripts what kind:

| Code | Meaning |
|---|---|
| `0` | Success |
| `1` | Generic failure (installation, activation, or an unexpected state) |
| `2` | Invalid arguments or configuration (unknown option, bad version, unsafe `GOS_*` value, Go release requiring a newer macOS version without `GOS_ALLOW_UNSUPPORTED_OS=1`, or a `GOS_ARCH` that `gos run`/`each`/`bisect` cannot use because the version is installed for another architecture) |
| `3` | A download or feed fetch failed (network, go.dev, or the mirror unavailable) |
| `4` | A checksum or release could not be verified (mismatch, missing checksum metadata or SHA256 tool without `GOS_ALLOW_UNVERIFIED=1`, unverifiable self-update) |
| `5` | Another gos holds the mutation lock |
| `6` | Writing the mutation lock (or its parent directory) requires `sudo`, which failed or is unavailable |

With `--json`, a failed command prints one `{"error":{"code":"usage|network|verification|lock|permission|failure","message":"..."}}` document on stdout (the human message still goes to stderr), so a parser never sees an empty stdout. `gos doctor --json` keeps printing its own report and exits `1` when it finds problems; invalid doctor arguments still produce a usage error document. JSON flags on supported commands are recognized before argument/configuration validation regardless of flag order. `gos run` passes through its child command's exit status and arguments (including the child's `--json`); `gos each` keeps exit `1` when any version fails.

## Configuration

<!-- gos-env:begin -->
| Variable | Read by | Default | Description |
|---|---|---|---|
| `GOS_INSTALL_DIR` | `gos` | `/usr/local/go` | Where Go gets installed. Override to install without sudo. Path basename must contain "go". |
| `GOS_VERSIONS_DIR` | `gos` | unset | Opt-in side-by-side layout (e.g. $HOME/.gos/versions). Each version installs to $GOS\_VERSIONS\_DIR/go&lt;version&gt; and GOS\_INSTALL\_DIR becomes a symlink to the active one, so switching is instant. The versions root must not be /, equal to, or inside GOS\_INSTALL\_DIR. Requires symlink support (macOS, Linux, WSL). |
| `GOS_CACHE_DIR` | `gos` | `$XDG_CACHE_HOME/gos` or `$HOME/.cache/gos` | Where verified Go archives, resumable partial downloads, and discovery-only feed metadata are cached. Must be an absolute path. Clear it with gos prune. |
| `GOS_ARCH` | `gos` | `auto-detected` | Override the target Go architecture (amd64, arm64, 386, armv6l, ppc64le, ppc64, s390x, riscv64, loong64). By default gos detects the architecture from uname -m, and selects arm64 on macOS when running under Rosetta 2, or amd64 on Apple Silicon for Go releases before 1.16, which have no arm64 build. When set, gos install, gos use and gos latest replace an installed version of another architecture, while gos run, gos each and gos bisect refuse it with exit 2. |
| `GOS_DOWNLOAD_MIRROR` | `gos` | unset | HTTPS base URL to download Go archives from (e.g. https://golang.google.cn/dl behind restrictive networks). Checksums are still resolved from go.dev, and mirror downloads fail closed when they cannot be verified. Must not contain a query, fragment, or spaces; a user:password@ is visible to other local users in ps. |
| `GOS_REQUIRE_CHECKSUM` | `gos`, `install.sh`, `install.ps1` | unset | Checksum verification is fail-closed by default in gos. Set to 1 to enforce strict verification explicitly (disallowing GOS\_ALLOW\_UNVERIFIED=1) and to make unpinned install.sh/install.ps1 runs fail closed. Set to feed to additionally require the digest to come from the go.dev downloads feed (cross-origin), rejecting the same-origin .sha256 fallback. |
| `GOS_ALLOW_UNVERIFIED` | `gos` | unset | Set to 1 to allow installing an archive when checksum metadata or a local SHA256 tool is unavailable. Cannot be combined with GOS\_REQUIRE\_CHECKSUM; never applies to GOS\_DOWNLOAD\_MIRROR, gos verify, or gos self-update. |
| `GOS_VERIFY` | `gos` | unset | Optional independent toolchain verification mode for Go 1.21+. Set to sumdb to fetch the h1: dirhash over HTTPS from sum.golang.org and verify the proxy.golang.org toolchain module zip and extracted files byte-for-byte before activation and during gos verify. With python3, also checks the Ed25519 signature of sum.golang.org and that the record is in the signed tree; without it, gos says that the signature was not checked. Fails closed with exit 4 on any mismatch or fetch error. |
| `GOS_REQUIRE_SUMDB_SIGNATURE` | `gos` | unset | Set to 1 to fail with exit 4 when GOS\_VERIFY=sumdb cannot check the sumdb signature because python3 is missing or does not work. Exits 2 when GOS\_VERIFY is not sumdb. Unset or 0 continues without that check. |
| `GOS_SUMDB_URL` | `gos` | `https://sum.golang.org` | HTTPS base URL for the Go checksum database, or a mirror of sum.golang.org that also serves /tile/, queried when GOS\_VERIFY=sumdb. Must not contain credentials; put them in ~/.netrc. |
| `GOS_GOPROXY_URL` | `gos` | `https://proxy.golang.org` | HTTPS base URL for the Go module proxy used to download golang.org/toolchain module zips when GOS\_VERIFY=sumdb (unaffected by GOS\_DOWNLOAD\_MIRROR). Must not contain credentials; put them in ~/.netrc. |
| `GOS_ALLOW_UNSUPPORTED_OS` | `gos` | unset | Set to 1 to bypass macOS minimum-version checks when resolving latest or installing Go releases that require a newer macOS version. Set to 0 or leave unset to enforce them. |
| `GOS_REQUIRE_ATTESTATION` | `gos`, `install.sh`, `install.ps1` | unset | Set to 1 to require GitHub release build attestation verification (via gh attestation verify pinned to johnny4young/gos/.github/workflows/release.yml) during gos self-update, gos self-verify, and installs with install.sh or install.ps1. When unset or 0, unavailable attestation verification warns during self-update and installs and reports unavailable in self-verify. An explicit verification failure always aborts: gos exits 4, install.sh exits 1, and install.ps1 stops with an error. Setting 1 also makes unpinned installers from main fail, and checks a local install.ps1 package, which is otherwise not checked. |
| `GOS_FEED_TTL` | `gos` | `600` | Non-negative integer seconds that discovery commands (list, platforms, check, bare-minor resolution, shell completion suggestions) may reuse cached feed metadata. Set to 0 to disable. Invalid values fail before remote discovery and are reported by gos doctor; checksum verification always fetches fresh metadata. |
| `GOS_LOCK_WAIT` | `gos` | `0` | Non-negative integer seconds mutating commands wait for each held mutation lock (per lock, not per command) before failing with exit 5. Set to 0 (default) to fail fast; stale and foreign-host locks always fail fast. Invalid values fail with exit 2 and are reported by gos doctor. |
| `GOS_AUTO_SWITCH` | `gos` | unset | Set to 0 to pause the gos env --auto hook in this shell and the shells it starts: at the next prompt the project's Go leaves PATH, and the version activated with gos use applies. Unset it, or set it to 1, to resume. |
| `GOS_NO_COLOR` | `gos` | unset | Set to 1 to disable interactive color and symbol styling. |
| `NO_COLOR` | `gos` | unset | The standard no-color convention: when set to a non-empty value, color and symbols are disabled (same as GOS\_NO\_COLOR=1). |
| `TERM` | `gos` | from the terminal | TERM=dumb disables color and symbols; output is never colored when it is not a terminal or under --json. |
| `GOTOOLCHAIN` | `gos` | unset | Read by gos doctor (which also probes go env GOTOOLCHAIN when unset) and by gos each/bisect (which default to GOTOOLCHAIN=local unless GOTOOLCHAIN is explicitly exported non-local or --toolchain=inherit is passed). |
| `GO111MODULE` | `gos` | unset | When off, gos each and gos bisect apply no minimum version from go.work or go.mod, because go reads neither file. |
| `GOWORK` | `gos` | `auto` | Controls go.work discovery during project version resolution, auto-switching, and the minimum version for gos each and gos bisect (off disables workspaces, unset or auto walks upward for go.work, an absolute file path selects that workspace file when readable; relative values are ignored, as go rejects them). |
| `XDG_CACHE_HOME` | `gos` | `$HOME/.cache` | Base of the default GOS\_CACHE\_DIR. |
| `XDG_DATA_HOME` | `gos` | `$HOME/.local/share` | Where gos completions bash --install and zsh --install write their files (bash-completion/completions/gos, zsh/site-functions/\_gos). |
| `XDG_CONFIG_HOME` | `gos` | `$HOME/.config` | Where gos completions fish --install writes fish/completions/gos.fish. |
| `GOS_BIN_DIR` | `install.sh` | `/usr/local/bin` | Where the gos command is installed by install.sh. Missing custom directories are created when possible. |
| `GOS_HOME` | `gos`, `install.ps1`, `packaging/windows/uninstall.ps1` | `%LOCALAPPDATA%\Programs\gos` | On Unix (when set, e.g. $HOME/.gos), derives GOS\_INSTALL\_DIR=$GOS\_HOME/go, GOS\_VERSIONS\_DIR=$GOS\_HOME/versions (side-by-side mode), and GOS\_CACHE\_DIR=$GOS\_HOME/cache unless individually overridden. On Windows, sets where install.ps1 puts gos and what uninstall.ps1 removes. |
| `GOS_WINDOWS_PACKAGE_PATH` | `install.ps1` | unset | Install from a local gos-windows.zip instead of downloading it (same as -PackagePath). |
| `GOS_WINDOWS_PACKAGE_SHA256` | `install.ps1` | unset | Expected SHA256 of a local package given with GOS\_WINDOWS\_PACKAGE\_PATH (same as -ExpectedSha256); without it the local package is installed unverified with a warning. |
<!-- gos-env:end -->

Example — install Go in your home directory with side-by-side versions (no sudo needed):

```bash
export GOS_HOME="$HOME/.gos"
gos latest
```

Or override only `GOS_INSTALL_DIR` for a single-version user install:

```bash
export GOS_INSTALL_DIR="$HOME/.go"
gos latest
```

Add the export to your shell profile to make it permanent, or generate the
PATH line with `gos env`:

```bash
eval "$(gos env)"          # bash / zsh
gos env --fish | source    # fish
```

For per-shell project auto-switching, enable the hook explicitly after setting
`GOS_HOME` or `GOS_VERSIONS_DIR`:

```bash
eval "$(gos env --auto)"        # bash / zsh
gos env --auto --fish | source  # fish
```

If your profile also has the plain `gos env` line, put it before the `--auto` line.

The hook is offline and only changes the current shell's `PATH` when the
project version is already installed under `GOS_VERSIONS_DIR` (or
`$GOS_HOME/versions`). A bare minor
such as `go 1.24` in `go.mod` or `go.work` selects the newest installed `go1.24.x`, or
an rc or beta when no stable patch is installed. An installed release with exactly
that name, such as `go1.20`, comes first. If the version is missing, it prints a one-line
hint to run `gos use`; it never edits shell startup files or repoints the
global `GOS_INSTALL_DIR` symlink.

To pause the hook temporarily (for example, to run `gos use <version>` inside a
pinned project), run `export GOS_AUTO_SWITCH=0` (`set -gx GOS_AUTO_SWITCH 0` in
Fish). At the next prompt the project's Go leaves `PATH` and the version
activated with `gos use` applies. Resume with `unset GOS_AUTO_SWITCH`
(`set -e GOS_AUTO_SWITCH` in Fish) or `export GOS_AUTO_SWITCH=1`.

If you use [direnv](https://direnv.net/), install the `use_gos` helper instead of the prompt hook:

```bash
mkdir -p ~/.config/direnv/lib
gos env --direnv > ~/.config/direnv/lib/gos.sh
```

Then put `use gos` in a project's `.envrc` and run `direnv allow`. Like the hook,
`use_gos` stays offline, needs `GOS_HOME` or `GOS_VERSIONS_DIR`, and prints a hint
when it finds no usable version file or the version is not installed. direnv reloads
the project when a version file, here or in a parent directory, or the set of
installed versions changes.

Use the hook or direnv, not both: each restores `PATH` on its own, so a project's Go
can stay on `PATH` after you leave it. To keep the hook line in your shell profile,
add `export GOS_AUTO_SWITCH=0` before it. That variable pauses only the hook, not
`use gos`.

> **Note:** For safety, `GOS_INSTALL_DIR` must have at least 2 path components and the basename must contain "go" (e.g. `mygo`, `golang`, `.go` all work). System-critical paths like `/usr` or `/etc` are rejected.

### Side-by-side versions

By default gos keeps exactly one Go under `GOS_INSTALL_DIR` and swaps it in
place. Set `GOS_HOME` (or `GOS_VERSIONS_DIR` directly) to keep every installed
version and switch instantly:

```bash
export GOS_HOME="$HOME/.gos"   # sets GOS_INSTALL_DIR, GOS_VERSIONS_DIR, and GOS_CACHE_DIR

gos install 1.24.0    # installs to ~/.gos/versions/go1.24.0, links ~/.gos/go
gos latest            # installs the newest release side by side and re-links
gos use 1.24.0        # instant: just repoints the symlink, no download
gos list --installed  # go1.24.0, go1.25.1, ...
gos uninstall 1.24.0  # removes an inactive version
```

If you prefer separate paths instead of `GOS_HOME`, set `GOS_INSTALL_DIR` and
`GOS_VERSIONS_DIR` as siblings (e.g. `$HOME/.gos/go` and `$HOME/.gos/versions`).
`GOS_INSTALL_DIR` becomes a symlink to the active version, so your PATH entry
(`$GOS_INSTALL_DIR/bin`) never changes. `gos use` gains the same instant
switching for project versions that are already installed. Requires a
filesystem with symlinks (macOS, Linux, BSD, WSL — not Git Bash).

Keep `GOS_INSTALL_DIR` and `GOS_VERSIONS_DIR` as siblings.
gos rejects root-level version directories and any versions root equal to or
inside the active install slot, because activation moves that slot atomically.

Multiple `GOS_INSTALL_DIR` roots on one host can share one `GOS_VERSIONS_DIR`:
mutating commands serialize via `$GOS_VERSIONS_DIR/.gos-lock` (fail-fast exit
`5` by default, or set `GOS_LOCK_WAIT=<seconds>` to wait for each locally held
lock in parallel CI matrices). Lock staleness is judged by pid and host on the
local machine (locks from another host are reported as `unknown`), so do not
share a tree or `GOS_CACHE_DIR` across containers or hosts.
Note that `gos uninstall` and `gos uninstall --inactive` only know about the
invoking root's active and rollback symlinks, so running `gos uninstall --inactive`
from one root will remove versions that another root still uses.

---

### Air-gapped installs

`--from-file` also replaces an already installed version, so it can repair a tree reported as damaged by `gos verify`. The local archive is snapshotted before hashing; its staged Go version and platform must match the request before caching or activation.

Hosts without access to go.dev can install from an archive copied over by hand. `gos install` takes the same version plus the archive, and applies the same trust rules as a download:

```bash
# On a connected machine: fetch the archive and its official digest
curl -fsSLO https://go.dev/dl/go1.26.1.linux-amd64.tar.gz
curl -fsSL https://go.dev/dl/go1.26.1.linux-amd64.tar.gz.sha256

# On the air-gapped host
gos install 1.26.1 --from-file ./go1.26.1.linux-amd64.tar.gz --sha256 <digest>
```

- `--sha256` is the digest gos verifies the file against; with it, nothing is fetched from the network.
- Without `--sha256`, gos looks the digest up in the go.dev feed like a normal install. If checksum metadata or a SHA256 tool is unavailable, the install fails closed (exit `4`) by default unless `GOS_ALLOW_UNVERIFIED=1` is explicitly set (disallowed alongside `GOS_REQUIRE_CHECKSUM`).
- The exact version must be given (`1.26.1`, not `1.26`), the archive must match the running OS and architecture (on Apple Silicon, an archive still named `go<version>.darwin-amd64.tar.gz` works too; set `GOS_ARCH` if it was renamed), and a verified archive is copied into `GOS_CACHE_DIR` for later reuse.

### Proxies

gos delegates downloads to `curl`, or `wget` when curl is absent. Set `https_proxy` and `no_proxy` for portable HTTPS proxy configuration. curl also supports `HTTPS_PROXY`, `ALL_PROXY`/`all_proxy` fallback, and `NO_PROXY`; HTTP-only proxy variables do not select a proxy for gos's HTTPS endpoints. `gos doctor` reports the applicable variable name, never its potentially secret value. This is a configuration hint, not proof that a request used the proxy: exclusions and downloader configuration may override it. For integrity, use a trusted digest or `GOS_REQUIRE_CHECKSUM=feed`; a proxy trusted by your TLS configuration that rewrites both metadata and archives is outside that checksum trust boundary.

## How It Works

1. Queries the [official Go downloads API](https://go.dev/dl/?mode=json) for available versions
2. Detects your OS via `uname -s` and architecture via `uname -m`
3. Downloads the matching archive from `https://go.dev/dl/`, resuming an interrupted transfer instead of restarting it
4. Verifies the SHA256 checksum fail-closed against the Go downloads feed (uses `jq` or `python3`) — checking the small default feed first and only fetching the full history for older versions — with the archive's published `.sha256` companion file as a fallback when the feed cannot be parsed
5. Snapshots a cached archive into private staging and verifies it before reuse, without re-downloading
6. Pre-inspects archive entries against path traversal, absolute paths, escaping symlinks, and (in `.tar.gz` archives) setuid or setgid modes, then extracts into a temporary staging directory
7. Validates the staged `go/bin/go` before touching `$GOS_INSTALL_DIR`
8. Backs up the previous Go installation, activates the staged version, and rolls back automatically if activation fails
9. Keeps the previous install available for `gos rollback`
10. Confirms with `go version`

The default layout uses a real Go directory; opt-in side-by-side mode uses an
activation symlink. Neither mode uses shims. When the target needs `sudo`
(such as the default `/usr/local/go`), or gos runs as root in any directory, the
installed tree is owned by root and readable by every account, like a manual
`sudo tar -C /usr/local -xzf`. Without root, it stays owned by your user under
`GOS_HOME` or any other directory you can write to.

To install in a home directory, run gos as that user. If root installs there,
other accounts cannot modify root's files, but the owner of the parent directory
can still replace the whole tree, and may need `sudo` to update it.

`gos doctor`, `gos rollback`, and `gos install`, `gos use` or `gos latest` with a
version that is already installed warn when that Go is in a protected directory
that belongs to root, but its own directory, `bin` or `bin/go` belongs to another
account or is writable by group or others. They do not check a Go inside another
user's directory, other files, the target of a symlinked `bin` or `bin/go`, or
whether others can write the parent directory, and the `gos env --auto` hook does
not check at all. The printed command fixes the owner
and permissions but keeps the contents: if another account may have changed that
Go, remove its directory and install the version again.

---

## Uninstallation

Preview and remove `gos` (cache, installed completions, and the script itself) in one command:

```bash
gos self-uninstall --dry-run   # preview what will be removed
gos self-uninstall             # remove gos cache, completions, and script (keeps Go toolchains)
gos self-uninstall --all       # also remove managed Go installations, rollback, and versions
```

`gos self-uninstall` never blindly deletes shared directories and refuses to delete scripts managed by Homebrew or a system package manager, or inside a git checkout (saying why instead). For manual step-by-step removal, follow the checklist below.

### Optional: remove managed Go data first

Removing the `gos` command does **not** remove Go or its cache. If you want
those removed too, do this **before** uninstalling the command. Restore the
same `GOS_*` and XDG overrides used for installation; an unset variable cannot
recover an old custom location. Stop running Go/gos processes first.

In Bash or Zsh, inspect the effective locations and preview the cleanup:

```bash
# gos-uninstall:preview
# Strip trailing slashes so rm removes an activation symlink, not its target.
gos_install_dir="${GOS_INSTALL_DIR:-/usr/local/go}"
gos_install_dir="${gos_install_dir%/}"
gos_versions_dir="${GOS_VERSIONS_DIR:-}"
gos_versions_dir="${gos_versions_dir%/}"
gos_cache_dir="${GOS_CACHE_DIR:-${XDG_CACHE_HOME:-${HOME:-/tmp}/.cache}/gos}"
printf 'Active Go: %s\nVersions (empty = disabled): %s\nCache: %s\n' \
  "$gos_install_dir" "$gos_versions_dir" "$gos_cache_dir"
gos status
gos prune --rollback --dry-run
```

**Stop if a command fails or any path is unexpected.** Only continue after
confirming these are the Go-specific locations you want to delete, not shared
data directories. The following commands prompt before deleting installations;
use `sudo` only for a confirmed root-owned Go path if permission is denied.

```bash
# gos-uninstall:data
gos prune --rollback   # remove known cached archives, feed metadata, rollback, and residue (crash backups are kept if the active Go is broken)
rm -ri -- "$gos_install_dir"
if [ -n "$gos_versions_dir" ]; then
  rm -ri -- "$gos_versions_dir"
fi
# Remove only an empty cache directory; leave any unrelated contents intact.
if [ -d "$gos_cache_dir" ]; then
  rmdir -- "$gos_cache_dir"
fi
# Remove only the three files written by gos completions --install.
rm -i -- "${XDG_DATA_HOME:-$HOME/.local/share}/bash-completion/completions/gos" \
  "${XDG_DATA_HOME:-$HOME/.local/share}/zsh/site-functions/_gos" \
  "${XDG_CONFIG_HOME:-$HOME/.config}/fish/completions/gos.fish"
```

Missing completion files need no cleanup. A non-empty cache directory is left
for manual inspection rather than recursively deleting unrelated files.
If the active Go cannot report its version, prune keeps crash-recovery copies
(`$gos_install_dir.gos-backup.*`, `.gos-current.*`) and names each one; inspect
them and remove any you no longer need with `rm -ri`. An install that needed
`sudo` or ran as root can also leave a root-owned `*.gos-staging.*` directory
next to its target when it is killed (`SIGKILL`), the power fails or its
`sudo rm -rf` fails. It never holds recovery state, so prune removes it even if
the active Go is broken; to keep the rollback copy, remove only that directory
with `sudo rm -rf` once no gos is running. A staging directory that gos cannot
remove, or that sits in a read-only shared versions tree it cannot lock, stays
with a warning, and the command still exits `0`.

### Remove the gos command

Choose the method you originally used:

**If installed via curl | bash:**

```bash
rm -i -- "${GOS_BIN_DIR:-/usr/local/bin}/gos"
# If this confirmed command path is root-owned, repeat with sudo.
```

**If installed via Homebrew:**

```bash
brew uninstall gos
brew untap johnny4young/tap
```

**If installed via PowerShell on Windows:**

```powershell
$gosHome = $env:GOS_HOME
if ([string]::IsNullOrWhiteSpace($gosHome)) {
  $gosHome = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'Programs\gos'
}
# If you installed with -InstallDir, set $gosHome to that original directory.
& (Join-Path $gosHome 'uninstall.ps1') -InstallDir $gosHome
```

The uninstaller removes only files owned by the Windows installer and removes
the directory only when it is empty. It refuses unrecognized or linked targets
and leaves unrelated files and subdirectories in place. Older installations
without an ownership receipt are recognized by their gos scripts; their
pre-existing `LICENSE` is retained because its ownership is ambiguous.

**If installed via git clone:** inspect your original clone location and any
uncommitted work before removing it (the quick-start example uses `$HOME/.gos`).
Do not remove that directory wholesale if you keep unrelated files there.

Finally, remove the gos-related `PATH`, `source`, and auto-switch hook lines
from your shell config and open a new terminal.

---

## Performance

Local commands avoid unnecessary subprocesses and network calls. Reproduce these numbers in an isolated temporary directory without touching your Go installation with `bash scripts/bench.bash`:

*Measured 2026-11-29 on macOS (arm64, `/bin/bash` 3.2.57, 15 runs per command):*

| Operation | Median |
|---|---:|
| `gos version` | 21.6 ms |
| `gos __project-version` | 32.1 ms |
| `gos current` | 40.0 ms |
| `gos status` | 87.5 ms |
| `gos status --json` | 85.5 ms |
| `gos install <installed>` (side-by-side switch) | 212.3 ms |
| Warm `gos env --auto` prompt (`go.mod` 10 lines) | 0.8 ms |
| Warm `gos env --auto` prompt (`go.mod` 500 lines) | 12.4 ms |
| Warm `gos env --auto` prompt (`go.mod` 1,000 lines) | 23.4 ms |

---

## Troubleshooting

`gos doctor` checks local platform, paths, tools, checksum policy, install
state, and active project manifest resolution, with suggested fixes; `gos doctor --json` exposes those diagnostics to
scripts. It does not test network reachability or the Windows launcher. Use the symptom-specific checks below for those cases.

| Symptom | Cause | Fix |
|---|---|---|
| `command not found: go` after `gos latest` | `$GOS_INSTALL_DIR/bin` is not on `PATH` | Run `eval "$(gos env)"` (fish: `gos env --fish \| source`) and add it to your shell profile |
| `go version` still shows the old Go after `gos install` | Another Go is earlier on `PATH` (Homebrew, a manual install) | `gos which` shows which binary wins; put `$GOS_INSTALL_DIR/bin` first, or `eval "$(gos env)"` |
| An editor or desktop app cannot find Go, but `go version` works in a terminal | Apps opened from the Dock or a launcher may not get the `PATH` from your shell profile, and may not look in a custom install directory | In the app's settings, select the `go` binary inside the directory that `gos env` prints, or that directory's parent if it asks for `GOROOT`. With `GOS_HOME="$HOME/.gos"` they are `~/.gos/go/bin/go` and `~/.gos/go`, and stay the same when you switch versions |
| `Error: another gos operation is running` | A previous gos was interrupted, or one is running | `gos status` and `gos doctor` show the lock path, host, and pid; set `GOS_LOCK_WAIT=<seconds>` to wait for concurrent local operations, or remove `${GOS_INSTALL_DIR:-/usr/local/go}.gos-lock` (`$GOS_VERSIONS_DIR/.gos-lock` in side-by-side mode) only after verifying no gos operation is running (strip any trailing slash from the path first) |
| `Residue:` in `gos status`, or `Orphaned backup found` / `Orphaned staging directory found` in `gos prune` | An install was interrupted, or could not remove its staging directory with `sudo` | If the install was killed, first remove the stale lock that `gos doctor` names. `gos prune --rollback` removes staging directories (one that it cannot remove stays, with a warning and exit `0`), and removes backups only after the active binary successfully reports its local Go version; repair a broken active install first (`gos prune --rollback` also discards the rollback copy, so use `gos rollback` before pruning if that copy is your working Go; to remove only staging directories and keep that copy, run the `sudo rm -rf` command that `gos prune` prints for each one) |
| `Staging:` in `gos status` | A protected install is running, or was killed and left a lock that gos cannot tell from a live one (no pid, a reused pid, another host, or unreadable) | `gos prune --rollback --dry-run` names the directory, `<target>.gos-staging.<pid>`. If no gos operation is running, remove its lock (`<target>.gos-lock`, or `.gos-lock` in the same directory), then run `gos prune --rollback` |
| `Rollback: broken link` | The side-by-side version the rollback pointed at was uninstalled | `gos prune --rollback`; the next install creates a new rollback |
| `gos self-update` refuses: Homebrew, `managed by a system package manager`, or a git checkout | Whatever installed that script also updates it | Use the command it prints, or update the package or checkout. If you copied `gos` to `/usr/bin` by hand, remove it and run the [installer](#curl--bash) with `GOS_BIN_DIR=/usr/local/bin` |
| Password prompt on every install | `GOS_INSTALL_DIR` is root-owned (`/usr/local/go`) | Set `GOS_INSTALL_DIR` under your home directory; gos only escalates for the directory it writes |
| `writing there needs sudo, which failed or is not available` (exit 6) | Target directory requires `sudo`, but `sudo` is absent or could not authenticate (non-interactive shell, agent, CI) | Set `export GOS_HOME="$HOME/.gos"` and `eval "$(gos env)"` to install in a user-owned directory, or run `gos` from a terminal where `sudo` can prompt |
| `checksum verification required ...` / `refusing to install unverified archive` (exit 4) | Checksum metadata or a local SHA256 tool is missing (fail-closed by default), or `GOS_REQUIRE_CHECKSUM` is enforced | Install `jq` or `python3` plus `sha256sum`/`shasum`/`sha256`/`cksum`, pass `--sha256` for offline `--from-file`, or explicitly set `GOS_ALLOW_UNVERIFIED=1` when `GOS_REQUIRE_CHECKSUM` is unset |
| `could not fetch ...` (exit 3) | go.dev, the mirror, or a proxy is unreachable | Check `HTTPS_PROXY`; `GOS_DOWNLOAD_MIRROR` moves only archive downloads, metadata always comes from go.dev |
| No network at all | Air-gapped host | Copy the archive over and run `gos install <version> --from-file <archive> --sha256 <digest>` (see [Air-gapped installs](#air-gapped-installs)) |
| `gos requires Git Bash` on Windows | Only the WSL launcher `bash.exe` is installed | Install Git for Windows, or run gos inside WSL |
| `go 1.24` in `go.mod` or `go.work` but the hook says it is not installed | No `go1.24.x` is installed | `gos use` installs one |
| `GOTOOLCHAIN` warning in `gos doctor` | The Go toolchain may run a per-module version instead of the one on `PATH` | Expected; set `GOTOOLCHAIN=local` to always use the managed Go |
| `go-arch` warning in `gos doctor` (Apple Silicon) | An `amd64` Go was installed earlier under Rosetta 2 | Reinstall native `arm64` Go with `GOS_ARCH=arm64 gos install <version>` |
| `go1.21.6 under ... is amd64, but GOS_ARCH=arm64` (exit 2) | `gos run`, `gos each`, or `gos bisect` found that version installed for another architecture, and they never replace it | Unset `GOS_ARCH` to use the installed one, or run the printed `GOS_ARCH=arm64 gos install 1.21.6` to replace and activate it |
| `go1.27.5 requires macOS 13 or later` (exit 2) | The requested Go release dropped support for your macOS version | Upgrade macOS, run `gos latest` to pick the newest compatible Go release, or set `GOS_ALLOW_UNSUPPORTED_OS=1` to force installation |

## Security

Security reporting instructions, supported versions, and installer trust
assumptions are documented in [SECURITY.md](SECURITY.md). Do not open public
issues for sensitive vulnerability details.

### Verifying what you run

Two commands re-check what is already on disk against the published sources of truth:

```bash
# Compare every file the official go1.26.1 archive ships with the installed copy
gos verify            # the managed Go
gos verify 1.25.3     # any side-by-side version

# Compare the running gos script with the checksums (and build attestation) of its release
gos self-verify
```

`gos verify` obtains the archive the same way an install does (cache first, checksum from the go.dev feed), extracts it to a temporary directory, and lists every shipped file that is modified or missing; extra files the install gained (build caches) are ignored. Set `GOS_VERIFY=sumdb` (Go 1.21+) to additionally cross-check toolchains (when `install`/`latest`/`use` download one, before activation or caching, and during `gos verify`, which then also flags extra files under `bin/`, `src/`, `lib/` and `pkg/tool/`; versions already on disk are activated as is) by fetching the `h1:` digest over HTTPS from `GOS_SUMDB_URL` (`sum.golang.org` by default) and verifying the `GOS_GOPROXY_URL` (`proxy.golang.org`, unaffected by `GOS_DOWNLOAD_MIRROR`) `golang.org/toolchain@v0.0.1-go<version>.<os>-<arch>` module zip and extracted files byte for byte. With `python3`, `gos` also checks that `sum.golang.org` signed the response (Ed25519) and that the record is in the signed tree, so `GOS_SUMDB_URL` must be `sum.golang.org` or a mirror that relays its signature and serves `/tile/`; a private database signed with its own key is rejected. Without a working `python3` it says that the signature was not checked, and the hash relies on HTTPS to `GOS_SUMDB_URL`; set `GOS_REQUIRE_SUMDB_SIGNATURE=1` to fail with exit `4` instead. The database's second signature (ML-DSA-44) is not checked. Both URLs reject an embedded user, password, or token with exit `2`, because `ps` would show them to other local users; for a private sumdb or proxy, add a `machine <host> login <user> password <token>` line to `~/.netrc` and run `chmod 600 ~/.netrc`. `gos self-verify` fetches the `checksums.txt` of the release matching the running version, and, when the GitHub CLI is installed and authenticated, also runs `gh attestation verify` pinned to `johnny4young/gos/.github/workflows/release.yml`. `gos self-update` runs the same release attestation check after verifying `checksums.txt` and before replacing the script (warning when `gh` is unavailable unless `GOS_REQUIRE_ATTESTATION=1` is set). Verification failures exit `4`, and `verify`/`self-verify` support `--json`.

---

## Contributing

Start with [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) for a map of the
script, the install transaction, and the bash 3.2 rules.

Contributions are welcome. Start with [CONTRIBUTING.md](CONTRIBUTING.md) for
setup, issue reporting, validation commands, and pull request expectations.

Community support options are documented in [SUPPORT.md](SUPPORT.md), and all
participation follows the [Code of Conduct](CODE_OF_CONDUCT.md).

Please open an issue or discussion first for major changes so the approach can
be reviewed before implementation.

## Releasing

Maintainer release steps are documented in [RELEASING.md](RELEASING.md). Use it
to keep GitHub release assets, Homebrew, PowerShell, package metadata, README
install commands, and changelog links in sync.

## Maintenance backlog

[docs/BACKLOG.md](docs/BACKLOG.md) is the single active repository backlog. Historical
release changes remain in CHANGELOG.md; contracts and runbooks stay in their existing docs.

---

## License

This project is licensed under the [MIT License](LICENSE).

---

<p align="center">
  Built for Go developers who'd rather write code than manage installations.
</p>
